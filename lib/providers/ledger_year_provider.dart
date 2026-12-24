import 'package:flutter/foundation.dart';

import 'dart:async';

import '../database/app_database.dart';
class LedgerYearProvider extends ChangeNotifier {
  final AppDatabase _database;
  bool _isDisposed = false;
  StreamSubscription<DataChange>? _dbSub;

  LedgerYearProvider({
    AppDatabase? database,
  }) : _database = database ?? AppDatabase.instance {
    _dbSub = _database.onDataChangedDetailed.listen((DataChange change) {
      // Years only ever change through the ledger-years table (every year
      // mutation also reloads explicitly). Entry, customer, snapshot and
      // settings writes must not rebuild every shell widget watching this
      // provider on each save.
      final table = change.table;
      if (table != null && table != DatabaseHelper.ledgerYearsTable) {
        return;
      }
      _scheduleReload();
    });
  }

  List<int> _years = <int>[];
  List<int>? _yearsView;
  Timer? _reloadDebounce;
  int _activeYear = DateTime.now().year;
  bool _isLoading = false;
  String? _errorMessage;
  // Data version the years above were loaded at, used to drop redundant
  // debounced reloads when the explicit load already covered the change.
  int _loadedDataVersion = -1;

  List<int> get years =>
      _yearsView ??= List<int>.unmodifiable(_years);
  int get activeYear => _activeYear;
  bool get isLoading => _isLoading;
  String? get errorMessage => _errorMessage;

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
      loadYears();
    });
  }

  Future<void> loadYears() async {
    final loadedVersion = _database.dataVersion;
    _setLoading(true);

    try {
      final years = await _database.getLedgerYears();
      _activeYear = _database.activeYear;
      _years = years.contains(_activeYear)
          ? List<int>.unmodifiable(years)
          : List<int>.unmodifiable(
              <int>[_activeYear, ...years]
                ..sort((int a, int b) => b.compareTo(a)),
            );
      _yearsView = null;
      _loadedDataVersion = loadedVersion;
      _errorMessage = null;
    } catch (_) {
      _errorMessage = 'Unable to load years.';
    } finally {
      _setLoading(false);
    }
  }

  Future<bool> addAndSelectYear(int year) async {


    if (!_isValidYear(year)) {
      _errorMessage = 'Enter a valid year.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.addLedgerYear(year);
      await _database.setActiveYear(year);
      await loadYears();
      return true;
    } catch (_) {
      _errorMessage = 'Unable to add year.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> selectYear(int year) async {


    if (!_isValidYear(year)) {
      _errorMessage = 'Enter a valid year.';
      _notifyListeners();
      return false;
    }

    if (year == _activeYear) {
      return true;
    }

    _setLoading(true);

    try {
      await _database.setActiveYear(year);
      await loadYears();
      return true;
    } catch (_) {
      _errorMessage = 'Unable to open year.';
      _setLoading(false);
      return false;
    }
  }

  Future<bool> deleteYear(int year) async {


    if (!_isValidYear(year)) {
      _errorMessage = 'Enter a valid year.';
      _notifyListeners();
      return false;
    }

    if (_years.length <= 1) {
      _errorMessage = 'Cannot delete the only active year.';
      _notifyListeners();
      return false;
    }

    _setLoading(true);

    try {
      await _database.deleteLedgerYear(year);
      await loadYears();
      return true;
    } catch (_) {
      _errorMessage = 'Unable to delete year.';
      _setLoading(false);
      return false;
    }
  }

  bool _isValidYear(int year) {
    return year >= 1900 && year <= 9999;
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
