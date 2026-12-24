import 'package:flutter/foundation.dart';

import 'dart:async';

import '../database/app_database.dart';
import '../models/customer.dart';
class CustomerProvider extends ChangeNotifier {
  final AppDatabase _database;
  bool _isDisposed = false;
  StreamSubscription<DataChange>? _dbSub;

  CustomerProvider({
    AppDatabase? database,
  }) : _database = database ?? AppDatabase.instance {
    _dbSub = _database.onDataChangedDetailed.listen((DataChange change) {
      // Entry writes never change the customer directory itself; skipping
      // them here keeps the list (and every shell widget watching it) from
      // rebuilding on each ledger entry the user types.
      if (change.table != null &&
          change.table != DatabaseHelper.customersTable) {
        return;
      }
      _scheduleReload();
    });
  }

  List<Customer> _customers = <Customer>[];
  List<Customer>? _customersView;
  List<Customer>? _filteredCache;
  String _filteredCacheQuery = '';
  int _customersVersion = 0;
  int _filteredCacheVersion = -1;
  int _loadGeneration = 0;
  Timer? _reloadDebounce;
  bool _isLoading = false;
  String? _errorMessage;
  String _searchQuery = '';
  // Data version the directory above was loaded at, used to drop redundant
  // debounced reloads when the explicit load already covered the change.
  int _loadedDataVersion = -1;

  List<Customer> get customers =>
      _customersView ??= List<Customer>.unmodifiable(_customers);
  List<Customer> get filteredCustomers {
    final query = _searchQuery.trim().toLowerCase();
    if (query.isEmpty) {
      return customers;
    }

    final cached = _filteredCache;
    if (cached != null &&
        _filteredCacheQuery == query &&
        _customersVersion == _filteredCacheVersion) {
      return cached;
    }

    final filtered = _customers
        .where((Customer customer) => _matchesStartingLetters(customer, query))
        .toList(growable: false);
    _filteredCache = filtered;
    _filteredCacheQuery = query;
    _filteredCacheVersion = _customersVersion;
    return filtered;
  }

  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;
  String get searchQuery => _searchQuery;

  void _scheduleReload() {
    if (_isDisposed) {
      return;
    }
    final pendingVersion = _database.dataVersion;
    _reloadDebounce?.cancel();
    _reloadDebounce = Timer(const Duration(milliseconds: 150), () {
      if (_isDisposed) {
        return;
      }
      // An explicit load already picked up this database state.
      if (_loadedDataVersion >= pendingVersion) {
        return;
      }
      loadCustomers();
    });
  }

  Future<void> loadCustomers() async {
    final generation = ++_loadGeneration;
    _setLoading(true);

    try {
      await _refreshCustomers(generation: generation);
      if (generation != _loadGeneration) return;
      _errorMessage = null;
    } catch (error, stackTrace) {
      debugPrint('CustomerProvider.loadCustomers failed: $error');
      debugPrint('$stackTrace');
      if (generation == _loadGeneration) {
        _errorMessage = 'Unable to load customers.';
      }
    } finally {
      if (generation == _loadGeneration) _setLoading(false);
    }
  }

  Future<bool> addCustomer(
    String name, {
    String address = '',
    String phone = '',
  }) async {
    final customer = await addCustomerAndReturn(
      name,
      address: address,
      phone: phone,
    );
    return customer != null;
  }

  Future<Customer?> addCustomerAndReturn(
    String name, {
    String address = '',
    String phone = '',
  }) async {

    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      _errorMessage = 'Customer name is required.';
      _notifyListeners();
      return null;
    }

    if (await _database.customerNameExists(trimmedName)) {
      _errorMessage = 'A customer named "$trimmedName" already exists.';
      _notifyListeners();
      return null;
    }

    try {
      final id = await _database.insertCustomer(
        trimmedName,
        address: address,
        phone: phone,
      );
      await _refreshCustomers();
      _errorMessage = null;
      _notifyListeners();
      return _customers.firstWhere(
        (Customer customer) => customer.id == id,
        orElse: () => Customer(
          id: id,
          name: trimmedName,
          address: address.trim(),
          phone: phone.trim(),
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('CustomerProvider.addCustomer failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to add customer.';
      _notifyListeners();
      return null;
    }
  }

  Future<Customer?> addCustomerAndReturnWithDetails(
    String name,
    String address,
    String phone,
  ) {
    return addCustomerAndReturn(name, address: address, phone: phone);
  }

  Future<void> deleteCustomer(Customer customer) async {

    if (customer.id == null) {
      return;
    }

    try {
      await _database.deleteCustomer(customer.id!);
      await _refreshCustomers();
      await _database.resetCustomerIdSequence();
      _errorMessage = null;
      _notifyListeners();
    } catch (error, stackTrace) {
      debugPrint('CustomerProvider.deleteCustomer failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to delete customer.';
      _notifyListeners();
    }
  }

  Future<bool> updateCustomerName({
    required int customerId,
    required String name,
  }) async {

    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      _errorMessage = 'Customer name is required.';
      _notifyListeners();
      return false;
    }

    if (await _database.customerNameExists(
      trimmedName,
      excludingCustomerId: customerId,
    )) {
      _errorMessage = 'A customer named "$trimmedName" already exists.';
      _notifyListeners();
      return false;
    }

    try {
      await _database.updateCustomer(id: customerId, name: trimmedName);
      await _refreshCustomers();
      _errorMessage = null;
      _notifyListeners();
      return true;
    } catch (error, stackTrace) {
      debugPrint('CustomerProvider.updateCustomerName failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to update customer name.';
      _notifyListeners();
      return false;
    }
  }

  void updateSearchQuery(String value) {
    if (_searchQuery == value) {
      return;
    }

    _searchQuery = value;
    _notifyListeners();
  }

  // Compiled once: the filter runs for every customer on each search
  // keystroke, so rebuilding the pattern per row added up quickly.
  static final RegExp _nameSplitPattern = RegExp(r'\s+');

  bool _matchesStartingLetters(Customer customer, String query) {
    final normalizedName = customer.name.trim().toLowerCase();
    final parts = normalizedName.split(_nameSplitPattern);

    return normalizedName.startsWith(query) ||
        parts.any((String part) => part.startsWith(query));
  }

  Future<void> _refreshCustomers({int? generation}) async {
    final activeGeneration = generation ?? ++_loadGeneration;
    final loadedVersion = _database.dataVersion;
    final rows = await _database.getCustomers();
    if (activeGeneration != _loadGeneration) return;

    final customers = <Customer>[];
    for (var index = 0; index < rows.length; index++) {
      customers.add(Customer.fromMap(rows[index]));
      if ((index + 1) % 500 == 0) {
        // Keep the first load responsive for large customer directories.
        await Future<void>.delayed(Duration.zero);
        if (activeGeneration != _loadGeneration) return;
      }
    }
    if (activeGeneration != _loadGeneration) return;

    // The database query already orders names case-insensitively with an ID
    // tie-breaker, so avoid sorting a potentially large directory on the UI
    // isolate.
    _customers = List<Customer>.unmodifiable(customers);
    _customersView = null;
    _filteredCache = null;
    _customersVersion++;
    _loadedDataVersion = loadedVersion;
    if (generation == null) _setLoading(false);
  }

  void _setLoading(bool value) {
    if (_isLoading == value) {
      return;
    }

    _isLoading = value;
    _notifyListeners();
  }

  void _notifyListeners() {
    if (!_isDisposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _reloadDebounce?.cancel();
    _dbSub?.cancel();
    super.dispose();
  }
}
