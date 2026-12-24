import 'dart:async';
import 'package:material_ui/material_ui.dart';

import '../database/app_database.dart';
import '../models/customer.dart';

import '../models/entry.dart';
import '../models/snapshot_opening_balance.dart';
import '../utils/number_format_utils.dart' as number_format_utils;

enum LedgerDateFilter { all, today, thisWeek, thisMonth, customRange }

class LedgerProvider extends ChangeNotifier {
  static const String _openingBalanceDescription = 'Opening Balance';

  final AppDatabase _database;
  bool _isDisposed = false;
  StreamSubscription<DataChange>? _dbSub;
  final Customer _customer;
  String _customerName;
  String _customerAddress;
  String _customerPhone;
  bool _isStockLedger;
  bool _useWeight;

  LedgerProvider({
    required Customer customer,
    AppDatabase? database,
  }) : _customer = customer,
       _customerName = customer.name,
       _customerAddress = customer.address,
       _customerPhone = customer.phone,
       _isStockLedger = customer.isStockLedger,
       _useWeight = customer.useWeight,
       _database = database ?? AppDatabase.instance {
    _dbSub = _database.onDataChangedDetailed.listen((DataChange change) {
      if (!_isAffectedBy(change)) {
        return;
      }
      _scheduleReload();
    });
  }

  /// Whether [change] can alter this customer's ledger view.
  ///
  /// Writes scoped to another customer are ignored, so opening many ledgers
  /// in one session no longer makes every cached ledger re-query on each new
  /// entry. Anything the scope of which is unknown still reloads.
  bool _isAffectedBy(DataChange change) {
    final table = change.table;
    if (table == null) {
      return true;
    }
    if (table == DatabaseHelper.entriesTable ||
        table == DatabaseHelper.customersTable) {
      final changedCustomerId = change.customerId;
      return changedCustomerId == null || changedCustomerId == _customer.id;
    }
    if (table == DatabaseHelper.appSettingsTable) {
      return _isAffectedBySetting(change.settingKey);
    }
    // Year and snapshot tables never feed a single customer's ledger view.
    return false;
  }

  /// Settings that reach this ledger's data: the active year (opening
  /// balances are stored per year) and this customer's opening-balance rows.
  /// Everything else — remembered page number, last selected date, sidebar
  /// notes, PIN/biometrics, company profile — is never read here.
  bool _isAffectedBySetting(String? key) {
    if (key == null || key == 'activeYear') {
      return true;
    }
    if (!key.startsWith('ledgerOpening')) {
      return false;
    }
    // `ledgerOpeningDebit:<year>:<customerId>` and the credit/bags variants.
    final parts = key.split(':');
    if (parts.length != 3) {
      return true;
    }
    final changedCustomerId = int.tryParse(parts[2]);
    if (changedCustomerId == null) {
      return true;
    }
    return changedCustomerId == _customer.id;
  }

  List<Entry> _entries = <Entry>[];
  List<Entry> _visibleEntries = <Entry>[];
  List<Entry>? _entriesView;
  Timer? _reloadDebounce;
  SnapshotOpeningBalance _openingBalance = SnapshotOpeningBalance(
    debit: 0,
    credit: 0,
  );
  bool _isLoading = false;
  int _loadGeneration = 0;
  // Data version the entries above were loaded at, used to drop redundant
  // debounced reloads when an explicit load already covered the change.
  int _loadedDataVersion = -1;
  String? _errorMessage;
  LedgerDateFilter _activeFilter = LedgerDateFilter.all;
  DateTimeRange? _customRange;

  Customer get customer => Customer(
    id: _customer.id,
    name: _customerName,
    address: _customerAddress,
    phone: _customerPhone,
    isStockLedger: _isStockLedger,
    useWeight: _useWeight,
  );

  set customer(Customer value) {
    _customerName = value.name;
    _customerAddress = value.address;
    _customerPhone = value.phone;
    _isStockLedger = value.isStockLedger;
    _useWeight = value.useWeight;
    notifyListeners();
  }
  String get customerName => _customerName;
  String get customerAddress => _customerAddress;
  String get customerPhone => _customerPhone;
  LedgerDateFilter get activeFilter => _activeFilter;
  DateTimeRange? get customRange => _customRange;
  List<Entry> get entries =>
      _entriesView ??= List<Entry>.unmodifiable(_visibleEntries);
  SnapshotOpeningBalance get openingBalance => _openingBalance;
  bool get hasOpeningBalance => _openingBalance.hasValue;
  bool get isStockLedger => _isStockLedger;
  bool get useWeight => _useWeight;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;

  // Roll-ups of [_entries] + [_openingBalance], recomputed only when either
  // changes. Every rebuild of a ledger screen reads all four totals, so
  // folding the entry list again on each build made long ledgers increasingly
  // expensive to repaint.
  double _totalDebitValue = 0;
  double _totalCreditValue = 0;
  double _totalBuyBagsValue = 0;
  double _totalSellBagsValue = 0;

  double get totalDebit => _totalDebitValue;

  double get totalCredit => _totalCreditValue;

  double get finalBalance => totalDebit - totalCredit;

  double get totalBuyBags => _totalBuyBagsValue;

  double get totalSellBags => _totalSellBagsValue;

  double get finalRemainingBags => totalBuyBags - totalSellBags;

  void _recomputeTotals() {
    _totalDebitValue = _entries.fold<double>(
      0,
      (double sum, Entry entry) => sum + entry.debit,
    );
    _totalDebitValue += _openingBalance.debit;
    _totalCreditValue = _entries.fold<double>(
      0,
      (double sum, Entry entry) => sum + entry.credit,
    );
    _totalCreditValue += _openingBalance.credit;
    _totalBuyBagsValue = _entries.fold<double>(
      0,
      (double sum, Entry entry) => sum + (double.tryParse(entry.buyBags) ?? 0),
    );
    _totalBuyBagsValue += _openingBalance.buyBags;
    _totalSellBagsValue = _entries.fold<double>(
      0,
      (double sum, Entry entry) => sum + (double.tryParse(entry.sellBags) ?? 0),
    );
    _totalSellBagsValue += _openingBalance.sellBags;
  }

  String get activeFilterLabel {
    final range = _resolveActiveRange();
    final label = switch (_activeFilter) {
      LedgerDateFilter.all => 'All Entries',
      LedgerDateFilter.today => 'Today',
      LedgerDateFilter.thisWeek => 'This Week',
      LedgerDateFilter.thisMonth => 'This Month',
      LedgerDateFilter.customRange => 'Custom Range',
    };

    if (range == null) {
      return label;
    }

    return '$label (${_formatDate(range.start)} - ${_formatDate(range.end)})';
  }

  void _scheduleReload() {
    if (_isDisposed) {
      return;
    }
    final pendingVersion = _database.dataVersion;
    _reloadDebounce?.cancel();
    _reloadDebounce = Timer(const Duration(milliseconds: 150), () {
      if (!_isDisposed) {
        // An explicit load (the one that follows every save) already picked
        // up this database state, so a second full re-query would only
        // duplicate work and rebuild the screen again.
        if (_loadedDataVersion >= pendingVersion) {
          return;
        }
        loadEntries();
      }
    });
  }

  Future<void> loadEntries() async {
    final generation = ++_loadGeneration;
    final loadedVersion = _database.dataVersion;
    if (_customer.id == null) {
      _errorMessage = 'Customer record is invalid.';
      _notifyListeners();
      return;
    }

    _setLoading(true);

    try {
      // Sync customer details to ensure settings like Stock Ledger mode persist correctly
      final customerData = await _database.getCustomer(_customer.id!);
      if (generation != _loadGeneration) return;
      if (customerData != null) {
        _customerName = customerData['name'] as String? ?? _customerName;
        _customerAddress = customerData['address'] as String? ?? _customerAddress;
        _customerPhone = customerData['phone'] as String? ?? _customerPhone;
        _isStockLedger = (customerData['isStockLedger'] as int? ?? 0) == 1;
        _useWeight = (customerData['useWeight'] as int? ?? 0) == 1;
      }

      final range = _resolveActiveRange();
      final rows = range == null
          ? await _database.getEntriesByCustomer(_customer.id!)
          : await _database.getEntriesByDateRange(
              customerId: _customer.id!,
              startDate: range.start.toIso8601String(),
              endDate: range.end.toIso8601String(),
            );
      if (generation != _loadGeneration) return;
      final openingBalance = await _database.getCustomerLedgerOpeningBalance(
        _customer.id!,
      );
      if (generation != _loadGeneration) return;
      final loadedEntries = <Entry>[];
      for (var index = 0; index < rows.length; index++) {
        loadedEntries.add(Entry.fromMap(rows[index]));
        if ((index + 1) % 500 == 0) {
          // Let loading indicators and user input continue to render while a
          // large ledger is converted from database rows.
          await Future<void>.delayed(Duration.zero);
          if (generation != _loadGeneration) return;
        }
      }
      _entries = List<Entry>.unmodifiable(loadedEntries);
      _openingBalance =
          openingBalance ?? SnapshotOpeningBalance(debit: 0, credit: 0);
      _recomputeTotals();
      _rebuildVisibleEntries();
      _loadedDataVersion = loadedVersion;
      _errorMessage = null;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.loadEntries failed: $error');
      debugPrint('$stackTrace');
      if (generation == _loadGeneration) {
        _errorMessage = 'Unable to load ledger entries.';
      }
    } finally {
      if (generation == _loadGeneration) _setLoading(false);
    }
  }

  Future<void> applyFilter(
    LedgerDateFilter filter, {
    DateTimeRange? customRange,
  }) async {
    _activeFilter = filter;
    if (filter == LedgerDateFilter.customRange) {
      _customRange = customRange;
    }
    await loadEntries();
  }

  Future<void> toggleStockLedger() async {
    if (_customer.id == null) return;
    
    _isStockLedger = !_isStockLedger;
    _notifyListeners();
    
    try {
      await _database.updateCustomerStockMode(_customer.id!, _isStockLedger);
    } catch (e) {
      debugPrint('Failed to persist stock ledger mode: $e');
    }
  }

  Future<void> toggleStockWeight() async {
    if (_customer.id == null) return;
    
    _useWeight = !_useWeight;
    _notifyListeners();
    
    try {
      await _database.updateCustomerWeightMode(_customer.id!, _useWeight);
    } catch (e) {
      debugPrint('Failed to persist weight mode: $e');
    }
  }

  Future<bool> setOpeningBalance({
    required double debit,
    required double credit,
    double buyBags = 0,
    double sellBags = 0,
  }) async {

    if (_customer.id == null) {
      _errorMessage = 'Customer record is invalid.';
      _notifyListeners();
      return false;
    }

    if (debit < 0 || credit < 0 || buyBags < 0 || sellBags < 0) {
      _errorMessage = 'Amounts cannot be negative.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      if (debit == 0 && credit == 0 && buyBags == 0 && sellBags == 0) {
        await _database.clearCustomerLedgerOpeningBalance(_customer.id!);
      } else {
        await _database.setCustomerLedgerOpeningBalance(
          customerId: _customer.id!,
          debit: debit,
          credit: credit,
          buyBags: buyBags,
          sellBags: sellBags,
        );
      }

      _openingBalance = SnapshotOpeningBalance(
        debit: debit,
        credit: credit,
        buyBags: buyBags,
        sellBags: sellBags,
      );
      _recomputeTotals();
      _rebuildVisibleEntries();
      _errorMessage = null;
      _setLoading(false);
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.setOpeningBalance failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to save opening balance.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> addEntry({
    required DateTime entryDate,
    required String pageNo,
    required String description,
    required double debit,
    required double credit,
  }) async {

    if (_customer.id == null) {
      _errorMessage = 'Customer record is invalid.';
      _notifyListeners();
      return false;
    }

    if (debit < 0 || credit < 0) {
      _errorMessage = 'Amounts cannot be negative.';
      _notifyListeners();
      return false;
    }

    if (debit == 0 && credit == 0) {
      _errorMessage = 'Enter a debit or credit amount.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.addEntry(
        customerId: _customer.id!,
        entryDate: entryDate.toIso8601String(),
        createdAt: DateTime.now().toIso8601String(),
        pageNo: pageNo,
        description: description.trim(),
        debit: debit,
        credit: credit,
      );
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.addEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to save ledger entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> addStockEntry({
    required DateTime entryDate,
    required String pageNo,
    required String description,
    required String buyBags,
    required double buyAmount,
    required String sellBags,
    required double sellAmount,
  }) async {
    if (_customer.id == null) {
      _errorMessage = 'Customer record is invalid.';
      _notifyListeners();
      return false;
    }

    if (buyAmount < 0 || sellAmount < 0) {
      _errorMessage = 'Values cannot be negative.';
      _notifyListeners();
      return false;
    }

    if (buyBags.trim().isEmpty && buyAmount == 0 && sellBags.trim().isEmpty && sellAmount == 0) {
      _errorMessage = 'Enter at least one value.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.addStockEntry(
        customerId: _customer.id!,
        entryDate: entryDate.toIso8601String(),
        createdAt: DateTime.now().toIso8601String(),
        pageNo: pageNo,
        description: description.trim(),
        buyBags: buyBags,
        buyAmount: buyAmount,
        sellBags: sellBags,
        sellAmount: sellAmount,
      );
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.addStockEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to save ledger entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> updateEntry({
    required Entry entry,
    required DateTime entryDate,
    required String pageNo,
    required String description,
    required double debit,
    required double credit,
  }) async {

    if (entry.id == null) {
      _errorMessage = 'Entry record is invalid.';
      _notifyListeners();
      return false;
    }

    if (debit < 0 || credit < 0) {
      _errorMessage = 'Amounts cannot be negative.';
      _notifyListeners();
      return false;
    }

    if (debit == 0 && credit == 0) {
      _errorMessage = 'Enter a debit or credit amount.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.updateEntry(
        id: entry.id!,
        entryDate: entryDate.toIso8601String(),
        pageNo: pageNo,
        description: description.trim(),
        debit: debit,
        credit: credit,
      );
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.updateEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to update ledger entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> updateStockEntry({
    required Entry entry,
    required DateTime entryDate,
    required String pageNo,
    required String description,
    required String buyBags,
    required double buyAmount,
    required String sellBags,
    required double sellAmount,
  }) async {
    if (entry.id == null) {
      _errorMessage = 'Entry record is invalid.';
      _notifyListeners();
      return false;
    }

    if (buyAmount < 0 || sellAmount < 0) {
      _errorMessage = 'Values cannot be negative.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.updateStockEntry(
        id: entry.id!,
        entryDate: entryDate.toIso8601String(),
        pageNo: pageNo,
        description: description.trim(),
        buyBags: buyBags,
        buyAmount: buyAmount,
        sellBags: sellBags,
        sellAmount: sellAmount,
      );
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.updateStockEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to update ledger entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> transferEntry({
    required Entry entry,
    required int newCustomerId,
  }) async {

    if (entry.id == null) {
      _errorMessage = 'Entry record is invalid.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.transferEntry(
        entryId: entry.id!,
        newCustomerId: newCustomerId,
      );
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.transferEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to transfer entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> deleteEntry(Entry entry) async {

    if (entry.id == null) {
      _errorMessage = 'Entry record is invalid.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.deleteEntry(entry.id!);
      await loadEntries();
      return true;
    } catch (error, stackTrace) {
      debugPrint('LedgerProvider.deleteEntry failed: $error');
      debugPrint('$stackTrace');
      _errorMessage = 'Unable to delete ledger entry.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> updateCustomerProfile({
    required String name,
    String address = '',
    String phone = '',
  }) async {

    if (_customer.id == null) {
      _errorMessage = 'Customer record is invalid.';
      _notifyListeners();
      return false;
    }

    final trimmedName = name.trim();
    if (trimmedName.isEmpty) {
      _errorMessage = 'Customer name is required.';
      _notifyListeners();
      return false;
    }

    if (await _database.customerNameExists(
      trimmedName,
      excludingCustomerId: _customer.id,
    )) {
      _errorMessage = 'A customer named "$trimmedName" already exists.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.updateCustomer(
        id: _customer.id!,
        name: trimmedName,
        address: address,
        phone: phone,
      );
      _customerName = trimmedName;
      _customerAddress = address.trim();
      _customerPhone = phone.trim();
      _errorMessage = null;
      _setLoading(false);
      return true;
    } catch (_) {
      _errorMessage = 'Unable to update customer details.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> updateCustomerName(
    String name, {
    String address = '',
    String phone = '',
  }) {
    return updateCustomerProfile(name: name, address: address, phone: phone);
  }

  Future<bool> updateCustomerNameWithDetails(
    String name,
    String address,
    String phone,
  ) {
    return updateCustomerProfile(name: name, address: address, phone: phone);
  }

  bool isOpeningBalanceEntry(Entry entry) {
    return entry.id == null &&
        entry.description == _openingBalanceDescription &&
        entry.entryDate == '-' &&
        entry.createdAt == '-';
  }

  double calculateBalance(Entry entry) => entry.debit - entry.credit;

  String formatAmount(double amount) =>
      number_format_utils.formatAmount(amount);

  String formatBalance(double balance) =>
      number_format_utils.formatBalance(balance);

  String formatBags(double bags) {
    if (_isStockLedger && _useWeight) {
      return number_format_utils.formatWeight(bags);
    }
    return number_format_utils.formatBags(bags);
  }

  DateTimeRange? _resolveActiveRange() {
    final now = DateTime.now();

    switch (_activeFilter) {
      case LedgerDateFilter.all:
        return null;
      case LedgerDateFilter.today:
        final start = DateTime(now.year, now.month, now.day);
        final end = start
            .add(const Duration(days: 1))
            .subtract(const Duration(milliseconds: 1));
        return DateTimeRange(start: start, end: end);
      case LedgerDateFilter.thisWeek:
        final start = DateTime(
          now.year,
          now.month,
          now.day,
        ).subtract(Duration(days: now.weekday - 1));
        final end = start
            .add(const Duration(days: 7))
            .subtract(const Duration(milliseconds: 1));
        return DateTimeRange(start: start, end: end);
      case LedgerDateFilter.thisMonth:
        final start = DateTime(now.year, now.month, 1);
        final nextMonth = DateTime(now.year, now.month + 1, 1);
        final end = nextMonth.subtract(const Duration(milliseconds: 1));
        return DateTimeRange(start: start, end: end);
      case LedgerDateFilter.customRange:
        return _customRange;
    }
  }

  String _formatDate(DateTime date) {
    final month = date.month.toString().padLeft(2, '0');
    final day = date.day.toString().padLeft(2, '0');
    return '${date.year}-$month-$day';
  }

  void _rebuildVisibleEntries() {
    if (!_openingBalance.hasValue) {
      _visibleEntries = List<Entry>.from(_entries, growable: false);
      _entriesView = null;
      return;
    }

    _entriesView = null;
    _visibleEntries = <Entry>[
      ..._entries,
      Entry(
        customerId: _customer.id ?? 0,
        entryDate: '-',
        createdAt: '-',
        pageNo: '',
        description: _openingBalanceDescription,
        debit: _openingBalance.debit,
        credit: _openingBalance.credit,
        buyBags: _openingBalance.buyBags == 0 ? '' : _openingBalance.buyBags.toString(),
        sellBags: _openingBalance.sellBags == 0 ? '' : _openingBalance.sellBags.toString(),
      ),
    ];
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
