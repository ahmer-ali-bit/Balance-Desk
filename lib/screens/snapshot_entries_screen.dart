import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../database/app_database.dart';
import '../models/customer.dart';
import '../models/entry.dart';
import '../models/snapshot_opening_balance.dart';
import '../models/summary_snapshot.dart';
import '../providers/customer_provider.dart';
import '../providers/linked_devices_provider.dart';
import '../services/export_service.dart';
import '../services/pdf_service.dart';
import '../utils/app_colors.dart';
import '../utils/number_format_utils.dart';
import '../utils/platform_helper.dart';
import '../widgets/export_delivery_dialog.dart';
import '../widgets/mobile/mobile_premium.dart';
import '../widgets/shell_tab_scope.dart';
import '../widgets/timeline/timeline_cards.dart';
import 'ledger_screen.dart';

class SnapshotEntriesScreen extends StatefulWidget {
  const SnapshotEntriesScreen({super.key});

  @override
  State<SnapshotEntriesScreen> createState() => _SnapshotEntriesScreenState();
}

enum _SnapshotExportChoice { pdf, excel }

enum _EntryDeletionOption { dailyLogOnly, both }

class _ScrollIntent extends Intent {
  const _ScrollIntent(this.delta);

  final double delta;
}

class _SnapshotEntriesScreenState extends State<SnapshotEntriesScreen> {
  final AppDatabase _database = AppDatabase.instance;
  final PdfService _pdfService = const PdfService();
  final ExportService _exportService = const ExportService();
  final ScrollController _entryTableVerticalController = ScrollController();
  final TextEditingController _debitOpeningBalanceController =
      TextEditingController();
  final TextEditingController _creditOpeningBalanceController =
      TextEditingController();

  List<SummarySnapshot> _snapshots = <SummarySnapshot>[];
  List<_SnapshotEntry> _entries = <_SnapshotEntry>[];
  double _entriesDebitTotal = 0;
  double _entriesCreditTotal = 0;
  SnapshotOpeningBalance? _savedOpeningBalance;
  bool _isLoading = true;
  bool _isSavingSnapshot = false;
  String? _errorMessage;
  bool _showDailyLogActions = false;
  bool _showDailyOpeningBalance = false;
  static const int _snapshotPageSize = 800;
  // Desktop timeline DataTable eagerly builds each visible row.
  static const int _timelineEntryPageSize = 40;
  int _visibleTimelineEntryCount = _timelineEntryPageSize;
  final Set<String> _expandedSnapshots = <String>{};
  String _searchQuery = '';
  Timer? _obDebounceTimer;
  Timer? _reloadDebounce;
  StreamSubscription<void>? _dataSubscription;
  int _timelineLoadGeneration = 0;
  ShellTabScope? _shellTabScope;
  bool _isTabActive = true;
  bool _reloadWhenTabActive = false;

  SummarySnapshot? get _latestSnapshot =>
      _snapshots.isEmpty ? null : _snapshots.last;

  bool _canEdit(BuildContext context, {bool listen = true}) {
    return !Provider.of<LinkedDevicesProvider>(
      context,
      listen: listen,
    ).isReadOnly;
  }

  bool _canExport(BuildContext context, {bool listen = true}) {
    return Provider.of<LinkedDevicesProvider>(
      context,
      listen: listen,
    ).canExport;
  }

  double get _openingDebitBalance =>
      double.tryParse(
        _debitOpeningBalanceController.text.trim().replaceAll(',', ''),
      ) ??
      0;
  double get _openingCreditBalance =>
      double.tryParse(
        _creditOpeningBalanceController.text.trim().replaceAll(',', ''),
      ) ??
      0;
  SnapshotOpeningBalance get _effectiveOpeningBalance => SnapshotOpeningBalance(
    debit: _openingDebitBalance,
    credit: _openingCreditBalance,
  );

  // All-time totals (opening balance + every entry). Display-only derivation
  // mirroring _buildSnapshotTotals semantics; no business logic involved.
  double get _totalDebit => _openingDebitBalance + _entriesDebitTotal;
  double get _totalCredit => _openingCreditBalance + _entriesCreditTotal;
  double get _totalBalance => _totalDebit - _totalCredit;
  bool get _hasSavedOpeningBalance => _savedOpeningBalance?.hasValue ?? false;
  bool get _hasOpeningBalance => _effectiveOpeningBalance.hasValue;

  SnapshotOpeningBalance get _currentPeriodStartingBalance {
    final latestSnapshot = _latestSnapshot;
    if (latestSnapshot == null) {
      return _effectiveOpeningBalance;
    }

    return _balanceToOpening(latestSnapshot.finalBalance);
  }

  bool get _hasCurrentPeriodEntries {
    if (_currentPeriodStartingBalance.hasValue) {
      return true;
    }

    final latestSnapshot = _latestSnapshot;
    if (latestSnapshot == null) {
      return _entries.isNotEmpty;
    }

    return _entries.any(
      (_SnapshotEntry entry) =>
          _compareMoments(entry.entry.createdAt, latestSnapshot.savedAt) > 0,
    );
  }

  @override
  void initState() {
    super.initState();
    _loadTimeline();
    _dataSubscription = _database.onDataChanged.listen((_) {
      if (_isSavingSnapshot) return;
      if (!_isTabActive) {
        // This tab is cached but hidden: rebuilding it on every write wastes
        // frames the visible screen needs. Catch up when it is shown again.
        _reloadWhenTabActive = true;
        return;
      }
      _reloadDebounce?.cancel();
      _reloadDebounce = Timer(const Duration(milliseconds: 250), () {
        if (mounted && !_isSavingSnapshot) _loadTimeline();
      });
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = ShellTabScope.maybeOf(context);
    if (scope == null || identical(scope, _shellTabScope)) {
      return;
    }
    _shellTabScope?.activeIndex.removeListener(_handleActiveTabChanged);
    _shellTabScope = scope;
    _isTabActive = scope.isActive;
    scope.activeIndex.addListener(_handleActiveTabChanged);
  }

  void _handleActiveTabChanged() {
    if (!mounted) {
      return;
    }
    final scope = _shellTabScope;
    if (scope == null) {
      return;
    }
    final active = scope.isActive;
    if (active == _isTabActive) {
      return;
    }
    _isTabActive = active;
    if (active && _reloadWhenTabActive && !_isSavingSnapshot) {
      _reloadWhenTabActive = false;
      _loadTimeline();
    }
  }

  @override
  void dispose() {
    _shellTabScope?.activeIndex.removeListener(_handleActiveTabChanged);
    _dataSubscription?.cancel();
    _reloadDebounce?.cancel();
    _entryTableVerticalController.dispose();
    _debitOpeningBalanceController.dispose();
    _creditOpeningBalanceController.dispose();
    _obDebounceTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadTimeline() async {
    _reloadDebounce?.cancel();
    final generation = ++_timelineLoadGeneration;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final snapshotRows = await _database.getSummarySnapshots();
      final openingBalance = await _database.getSnapshotOpeningBalance();
      final snapshots =
          snapshotRows
              .map<SummarySnapshot>(
                (Map<String, Object?> row) => SummarySnapshot.fromMap(row),
              )
              .toList()
            ..sort(
              (SummarySnapshot a, SummarySnapshot b) =>
                  _compareMoments(a.savedAt, b.savedAt),
            );

      final entries = await _loadEntriesPaged(
        startDate: null,
        endDate: DateTime.now().toIso8601String(),
      );
      if (!mounted || generation != _timelineLoadGeneration) return;

      var entriesDebitTotal = 0.0;
      var entriesCreditTotal = 0.0;
      for (var index = 0; index < entries.length; index++) {
        entriesDebitTotal += entries[index].debit;
        entriesCreditTotal += entries[index].credit;
        if ((index + 1) % _snapshotPageSize == 0) {
          await Future<void>.delayed(Duration.zero);
          if (!mounted || generation != _timelineLoadGeneration) return;
        }
      }

      if (!mounted || generation != _timelineLoadGeneration) {
        return;
      }

      setState(() {
        _snapshots = snapshots;
        _entries = entries;
        _entriesDebitTotal = entriesDebitTotal;
        _entriesCreditTotal = entriesCreditTotal;
        _savedOpeningBalance = openingBalance;
        _errorMessage = null;
        _isLoading = false;
      });

      _debitOpeningBalanceController.text =
          openingBalance != null && openingBalance.debit != 0
          ? _formatAmount(openingBalance.debit)
          : '';
      _creditOpeningBalanceController.text =
          openingBalance != null && openingBalance.credit != 0
          ? _formatAmount(openingBalance.credit)
          : '';
    } catch (error) {
      debugPrint('SnapshotEntriesScreen._loadTimeline failed: $error');
      if (!mounted || generation != _timelineLoadGeneration) {
        return;
      }
      setState(() {
        _errorMessage = 'Unable to load snapshot entries.';
        _isLoading = false;
      });
    }
  }

  void _debounceOpeningBalanceUpdate() {
    _obDebounceTimer?.cancel();
    _obDebounceTimer = Timer(const Duration(milliseconds: 80), () {
      if (mounted) setState(() {});
    });
  }

  Future<void> _recalculateSnapshots() async {
    if (_isLoading || _isSavingSnapshot) return;
    setState(() {
      _isLoading = true;
      _isSavingSnapshot = true;
      _errorMessage = null;
    });

    try {
      await _database.recalculateAllSnapshots(
        startingBalanceOverride: _effectiveOpeningBalance,
      );
      await _loadTimeline();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('All snapshots recalculated successfully.'),
        ),
      );
    } catch (e, stackTrace) {
      debugPrint('SnapshotEntriesScreen._recalculateSnapshots failed: $e');
      debugPrint('$stackTrace');
      if (!mounted) return;
      setState(() {
        _isLoading = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to recalculate snapshots: $e')),
      );
    } finally {
      if (mounted) setState(() => _isSavingSnapshot = false);
    }
  }

  Future<void> _saveSnapshot() async {
    if (_isLoading || _isSavingSnapshot) {
      return;
    }

    final savedAt = DateTime.now().toIso8601String();

    try {
      final entries = await _loadEntriesPaged(
        startDate: _latestSnapshot?.savedAt,
        endDate: savedAt,
      );
      final startingBalance = _currentPeriodStartingBalance;
      final snapshotTotals = _buildSnapshotTotals(
        entries: entries,
        startingBalance: startingBalance,
      );

      if (entries.isEmpty && !startingBalance.hasValue) {
        if (!mounted) {
          return;
        }

        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No new entries to snapshot.')),
        );
        return;
      }

      final pageNoController = TextEditingController();
      if (!mounted) return;
      final shouldSave = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) {
          return AlertDialog(
            title: const Text('Save Snapshot'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Enter Daily Log Page Number (Optional):'),
                const SizedBox(height: 12),
                TextField(
                  controller: pageNoController,
                  decoration: const InputDecoration(
                    labelText: 'Page No',
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.menu_book_outlined),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Save'),
              ),
            ],
          );
        },
      );

      if (!mounted) return;

      if (shouldSave != true) {
        return;
      }
      final dailyLogPageNo = pageNoController.text.trim();

      setState(() {
        _isSavingSnapshot = true;
        _errorMessage = null;
      });

      final customerIds = entries
          .map<int>((_SnapshotEntry entry) => entry.entry.customerId)
          .toSet();

      if (_latestSnapshot == null) {
        if (_effectiveOpeningBalance.hasValue) {
          await _database.setSnapshotOpeningBalance(
            debit: _effectiveOpeningBalance.debit,
            credit: _effectiveOpeningBalance.credit,
          );
          _savedOpeningBalance = _effectiveOpeningBalance;
        } else {
          await _database.clearSnapshotOpeningBalance();
          _savedOpeningBalance = null;
        }
      }

      await _database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: snapshotTotals.debit,
        overallCredit: snapshotTotals.credit,
        customerCount: customerIds.length,
        dailyLogPageNo: dailyLogPageNo,
      );

      if (dailyLogPageNo.isNotEmpty) {
        final entryIds = entries
            .map((e) => e.entry.id)
            .where((id) => id != null)
            .cast<int>()
            .toList();
        if (entryIds.isNotEmpty) {
          await _database.batchUpdateDailyLogPageNo(
            entryIds: entryIds,
            dailyLogPageNo: dailyLogPageNo,
          );
        }
      }
      if (!_hasSavedOpeningBalance) {
        _debitOpeningBalanceController.clear();
        _creditOpeningBalanceController.clear();
      }
      await _loadTimeline();

      if (!mounted) {
        return;
      }

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Snapshot row saved.')));
    } catch (error, stackTrace) {
      debugPrint('SnapshotEntriesScreen._saveSnapshot failed: $error');
      debugPrint('$stackTrace');
      if (!mounted) {
        return;
      }

      setState(() {
        _errorMessage = 'Unable to save snapshot.';
      });

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Unable to save snapshot.')));
    } finally {
      if (mounted) {
        setState(() {
          _isSavingSnapshot = false;
        });
      }
    }
  }

  bool _isUnsavedEntry(Entry entry) {
    final latestSnapshot = _latestSnapshot;
    return latestSnapshot != null &&
        _compareMoments(entry.createdAt, latestSnapshot.savedAt) > 0;
  }

  Future<void> _moveEntryToSavedSnapshot(Entry entry) async {
    if (entry.id == null ||
        !_canEdit(context, listen: false) ||
        _isLoading ||
        _isSavingSnapshot) {
      return;
    }

    final savedSnapshots = _snapshots
        .where((SummarySnapshot snapshot) => snapshot.id != null)
        .toList(growable: false)
        .reversed
        .toList(growable: false);
    if (savedSnapshots.isEmpty) return;

    final targetSnapshot = await showDialog<SummarySnapshot>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: const Text('Move to Saved Snapshot'),
        content: SizedBox(
          width: 380,
          height: 360,
          child: ListView.separated(
            itemCount: savedSnapshots.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (BuildContext context, int index) {
              final snapshot = savedSnapshots[index];
              return ListTile(
                leading: const Icon(Icons.history_rounded),
                title: Text(
                  snapshot.dailyLogPageNo.trim().isEmpty
                      ? 'Saved snapshot'
                      : 'Daily Log Page ${snapshot.dailyLogPageNo}',
                ),
                subtitle: Text(_formatDateTime(snapshot.savedAt)),
                onTap: () => Navigator.of(dialogContext).pop(snapshot),
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );

    if (targetSnapshot == null || !mounted) return;

    setState(() => _isSavingSnapshot = true);
    var entryMoved = false;
    try {
      final updatedRows = await _database.addEntryToSavedSnapshot(
        entryId: entry.id!,
        savedAt: targetSnapshot.savedAt,
        dailyLogPageNo: targetSnapshot.dailyLogPageNo,
      );
      if (updatedRows == 0) {
        throw StateError('The entry no longer exists.');
      }
      entryMoved = true;
      await _database.recalculateAllSnapshots(
        startingBalanceOverride: _effectiveOpeningBalance,
      );
      await _loadTimeline();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Entry moved into the saved snapshot.')),
      );
    } catch (error, stackTrace) {
      debugPrint('SnapshotEntriesScreen._moveEntryToSavedSnapshot failed: $error');
      debugPrint('$stackTrace');
      if (!mounted) return;
      if (entryMoved) await _loadTimeline();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            entryMoved
                ? 'Entry moved, but snapshot totals could not be refreshed.'
                : 'Unable to move entry to that snapshot.',
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _isSavingSnapshot = false);
    }
  }

  Future<void> _removeEntryFromDailyLog(Entry entry) async {
    if (entry.id == null) return;

    final option = await showDialog<_EntryDeletionOption>(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Delete Entry'),
          content: const Text(
            'Do you want to remove this entry only from Daily Logs, or delete it permanently from the Customer Ledger as well?',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.of(context).pop(_EntryDeletionOption.dailyLogOnly),
              child: const Text('Daily Logs Only'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(context).pop(_EntryDeletionOption.both),
              child: const Text('Delete Permanently'),
            ),
          ],
        );
      },
    );

    if (option == null || !mounted) return;

    try {
      if (option == _EntryDeletionOption.dailyLogOnly) {
        await _database.updateEntryDailyLogVisibility(
          entryId: entry.id!,
          show: false,
        );
      } else {
        await _database.deleteEntry(entry.id!);
      }

      await _loadTimeline();

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            option == _EntryDeletionOption.dailyLogOnly
                ? 'Entry removed from Daily Logs.'
                : 'Entry deleted permanently.',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to delete entry: $e')));
    }
  }

  // Feature 7: Edit daily log page number on a saved snapshot
  Future<void> _editSnapshotPageNo(SummarySnapshot snapshot) async {
    final controller = TextEditingController(text: snapshot.dailyLogPageNo);
    final newPageNo = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Edit DL Page Number'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Page No',
              border: OutlineInputBorder(),
              prefixIcon: Icon(Icons.menu_book_outlined),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
    controller.dispose();

    if (!mounted || newPageNo == null) return;
    final snapshotId = snapshot.id;
    if (snapshotId == null) return;

    try {
      await _database.updateSnapshotDailyLogPageNo(
        id: snapshotId,
        dailyLogPageNo: newPageNo,
      );

      // Also batch-update entries in that snapshot period with the new page no
      if (newPageNo.isNotEmpty) {
        final snapshotIndex = _snapshots.indexOf(snapshot);
        final previousSnapshot = snapshotIndex > 0
            ? _snapshots[snapshotIndex - 1]
            : null;
        final periodEntries = await _loadEntriesPaged(
          startDate: previousSnapshot?.savedAt,
          endDate: snapshot.savedAt,
        );
        final entryIds = periodEntries
            .map((e) => e.entry.id)
            .where((id) => id != null)
            .cast<int>()
            .toList();
        if (entryIds.isNotEmpty) {
          await _database.batchUpdateDailyLogPageNo(
            entryIds: entryIds,
            dailyLogPageNo: newPageNo,
          );
        }
      }

      await _loadTimeline();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            newPageNo.isEmpty
                ? 'DL page number cleared.'
                : 'DL page number updated to "$newPageNo".',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to update page number: $e')),
      );
    }
  }

  // Feature 8: Navigate to customer ledger on long-press
  Future<void> _navigateToCustomerLedger(_SnapshotEntry item) async {
    final customerId = item.entry.customerId;
    final customerRows = await _database.getCustomers();
    final customers = customerRows
        .map<Customer>((Map<String, Object?> row) => Customer.fromMap(row))
        .toList(growable: false);
    final customer = customers.cast<Customer?>().firstWhere(
      (Customer? c) => c?.id == customerId,
      orElse: () => null,
    );
    if (!mounted || customer == null) return;

    final customerProvider = context.read<CustomerProvider>();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MultiProvider(
          providers: [
            ChangeNotifierProvider<CustomerProvider>.value(
              value: customerProvider,
            ),
          ],
          child: LedgerScreen(customer: customer, autoOpenAddEntry: false),
        ),
      ),
    );
  }

  Future<List<_SnapshotEntry>> _loadEntriesPaged({
    required String? startDate,
    required String endDate,
  }) async {
    final entries = <_SnapshotEntry>[];
    var offset = 0;

    while (true) {
      final rows = await _database.getEntriesWithCustomerRangePaged(
        startDate: startDate,
        endDate: endDate,
        limit: _snapshotPageSize,
        offset: offset,
      );
      if (rows.isEmpty) {
        break;
      }

      entries.addAll(
        rows.map<_SnapshotEntry>(
          (Map<String, Object?> row) => _SnapshotEntry.fromMap(row),
        ),
      );

      if (rows.length < _snapshotPageSize) {
        break;
      }
      offset += _snapshotPageSize;
      await Future<void>.delayed(Duration.zero);
    }

    // The database query is already ordered newest-first by createdAt,
    // entryDate, and id. Reverse it to the screen's ascending order instead of
    // sorting the entire timeline synchronously on the UI isolate.
    return entries.reversed.toList(growable: false);
  }

  int _compareMoments(String left, String right) {
    final leftDate = DateTime.tryParse(left);
    final rightDate = DateTime.tryParse(right);

    if (leftDate != null && rightDate != null) {
      return leftDate.compareTo(rightDate);
    }

    return left.compareTo(right);
  }

  String _formatAmount(double amount) => formatAmount(amount);

  String _formatBalance(double balance) => formatBalance(balance);

  String _formatDate(String value) {
    final parsedDate = DateTime.tryParse(value);
    if (parsedDate == null) {
      return value;
    }

    final month = parsedDate.month.toString().padLeft(2, '0');
    final day = parsedDate.day.toString().padLeft(2, '0');
    return '${parsedDate.year}-$month-$day';
  }

  String _formatDateTime(String value) {
    final parsedDate = DateTime.tryParse(value);
    if (parsedDate == null) {
      return value;
    }

    final month = parsedDate.month.toString().padLeft(2, '0');
    final day = parsedDate.day.toString().padLeft(2, '0');
    final hour = parsedDate.hour.toString().padLeft(2, '0');
    final minute = parsedDate.minute.toString().padLeft(2, '0');
    return '${parsedDate.year}-$month-$day $hour:$minute';
  }

  String _buildExportFileName(String suffix, String ext) {
    return 'snapshot_$suffix.$ext';
  }

  List<List<String>> _buildSnapshotExportRows({
    bool includeOpeningBalance = true,
    bool includeBalanceBf = true,
  }) {
    final rows = <List<String>>[];
    var entryIndex = 0;
    // The snapshot export currently shows individual entry amounts and snapshot totals.
    // We are keeping track of indices but don't need running totals across individual rows here.

    if (includeOpeningBalance && _snapshots.isEmpty && _hasOpeningBalance) {
      final openingBalance = _effectiveOpeningBalance;
      rows.add(<String>[
        '',
        'Opening Balance',
        '-',
        'Starting amount',
        _formatAmount(openingBalance.debit),
        _formatAmount(openingBalance.credit),
        _formatBalance(openingBalance.debit - openingBalance.credit),
        '-',
      ]);
    }

    for (final snapshot in _snapshots) {
      final matchesSearch =
          _searchQuery.isEmpty ||
          snapshot.dailyLogPageNo.toLowerCase().contains(
            _searchQuery.toLowerCase(),
          );
      final snapshotEntries = <List<String>>[];

      while (entryIndex < _entries.length &&
          _compareMoments(
                _entries[entryIndex].entry.createdAt,
                snapshot.savedAt,
              ) <=
              0) {
        final entry = _entries[entryIndex];

        // Individual entries in this export view don't currently show running balance/bags in the row list
        // to maintain a clean snapshot total focus.

        snapshotEntries.add(<String>[
          (snapshotEntries.length + 1).toString(),
          entry.customerName,
          _formatDate(entry.entry.entryDate),
          _formatDescription(entry),
          _formatAmount(entry.debit),
          _formatAmount(entry.credit),
          '',
          entry.entry.pageNo.isEmpty ? '-' : entry.entry.pageNo,
        ]);
        entryIndex++;
      }

      if (matchesSearch) {
        rows.addAll(snapshotEntries);
        rows.add(<String>[
          '',
          'Snapshot Total',
          _formatDateTime(snapshot.savedAt),
          'Total',
          _formatAmount(snapshot.overallDebit),
          _formatAmount(snapshot.overallCredit),
          _formatBalance(snapshot.finalBalance),
          snapshot.dailyLogPageNo.isNotEmpty
              ? 'DL Pg ${snapshot.dailyLogPageNo}'
              : '-',
        ]);

        // Next snapshot starts fresh with its own total calculation

        final carryForward = _balanceToOpening(snapshot.finalBalance);
        if (includeBalanceBf && carryForward.hasValue) {
          rows.add(<String>[
            '',
            'Balance B/F',
            '-',
            'From previous snapshot',
            _formatAmount(carryForward.debit),
            _formatAmount(carryForward.credit),
            _formatBalance(carryForward.debit - carryForward.credit),
            '-',
          ]);
        }
      }
    }

    while (entryIndex < _entries.length) {
      final entry = _entries[entryIndex];
      rows.add(<String>[
        (rows.length + 1).toString(),
        entry.customerName,
        _formatDate(entry.entry.entryDate),
        _formatDescription(entry),
        _formatAmount(entry.debit),
        _formatAmount(entry.credit),
        '',
        entry.entry.pageNo.isEmpty ? '-' : entry.entry.pageNo,
      ]);
      entryIndex++;
    }

    return rows;
  }

  List<({String label, String value})> _buildSnapshotPdfSummaryItems() {
    final items = <({String label, String value})>[];

    var totalBuyAmt = 0.0;
    var totalSellAmt = 0.0;

    for (final entry in _entries) {
      totalBuyAmt += entry.debit;
      totalSellAmt += entry.credit;
    }

    final latestSnapshot = _latestSnapshot;
    final finalBalance =
        latestSnapshot?.finalBalance ??
        ((totalBuyAmt + _openingDebitBalance) -
            (totalSellAmt + _openingCreditBalance));

    items.add((label: 'Total Entries', value: _entries.length.toString()));
    items.add((label: 'Total Debit', value: _formatAmount(totalBuyAmt)));
    items.add((label: 'Total Credit', value: _formatAmount(totalSellAmt)));
    items.add((label: 'Net Balance', value: _formatBalance(finalBalance)));

    return items;
  }

  Future<void> _exportSnapshotPdf() async {
    if (!_canExport(context, listen: false)) return;
    final rows = _buildSnapshotExportRows(
      includeOpeningBalance: false,
      includeBalanceBf: false,
    );
    if (rows.isEmpty && !_hasOpeningBalance) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No snapshot rows to export.')),
      );
      return;
    }

    final delivery = await showExportDeliveryDialog(context);
    if (!mounted || delivery == null) return;

    try {
      final pdfResult = await withExportProgress(
        context,
        message: 'Preparing PDF…',
        task: () => _pdfService.exportSnapshotPdf(
          title: 'Daily Log Snapshot',
          subtitle: 'Daily Log',
          headers: const <String>[
            'Sr #',
            'Customer',
            'Entry Date',
            'Description',
            'Debit',
            'Credit',
            'Balance',
            'Page No',
          ],
          rows: rows,
          fileName: 'daily_log_snapshot.pdf',
          share: delivery == ExportDelivery.share,
          summaryItems: _buildSnapshotPdfSummaryItems(),
          openingBalanceRow: _hasOpeningBalance
              ? <String>[
                  '',
                  'Opening Balance',
                  '-',
                  'Starting amount',
                  _formatAmount(_effectiveOpeningBalance.debit),
                  _formatAmount(_effectiveOpeningBalance.credit),
                  _formatBalance(
                    _effectiveOpeningBalance.debit -
                        _effectiveOpeningBalance.credit,
                  ),
                  '-',
                ]
              : null,
        ),
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            pdfResult.shared
                ? 'Share menu opened.'
                : (pdfResult.isSaved
                      ? 'Saved to ${pdfResult.locationLabel}'
                      : 'Export cancelled.'),
          ),
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('PDF export failed: $error');
      debugPrint('$stackTrace');
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('PDF export failed: $error')),
      );
    }
  }

  Future<void> _exportSnapshotExcel() async {
    if (!_canExport(context, listen: false)) return;
    final rows = _buildSnapshotExportRows();
    if (rows.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No snapshot rows to export.')),
      );
      return;
    }

    final delivery = await showExportDeliveryDialog(context);
    if (!mounted || delivery == null) return;

    try {
      final csvResult = await withExportProgress(
        context,
        message: 'Preparing CSV…',
        task: () => _exportService.saveCsv(
          fileName: _buildExportFileName('export', 'csv'),
          headers: const <String>[
            'Sr #',
            'Customer',
            'Entry Date',
            'Description',
            'Debit',
            'Credit',
            'Balance',
            'Page No',
          ],
          rows: rows,
          share: delivery == ExportDelivery.share,
        ),
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            csvResult.shared
                ? 'Share menu opened.'
                : (csvResult.isSaved
                      ? 'Saved to ${csvResult.locationLabel}'
                      : 'Export cancelled.'),
          ),
        ),
      );
    } catch (_) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Unable to export Excel right now.')),
      );
    }
  }

  Future<void> _exportSnapshot() async {
    if (!_canExport(context, listen: false)) return;
    final choice = await showDialog<_SnapshotExportChoice>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Export Snapshot'),
          content: const Text('Choose an export format.'),
          actions: <Widget>[
            TextButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(_SnapshotExportChoice.excel),
              child: const Text('Excel / CSV'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(_SnapshotExportChoice.pdf),
              child: const Text('PDF'),
            ),
          ],
        );
      },
    );

    if (!mounted || choice == null) {
      return;
    }

    if (choice == _SnapshotExportChoice.pdf) {
      await _exportSnapshotPdf();
    } else {
      await _exportSnapshotExcel();
    }
  }

  SnapshotOpeningBalance _balanceToOpening(double balance) {
    if (balance > 0) {
      return SnapshotOpeningBalance(debit: balance, credit: 0);
    }
    if (balance < 0) {
      return SnapshotOpeningBalance(debit: 0, credit: balance.abs());
    }
    return const SnapshotOpeningBalance(debit: 0, credit: 0);
  }

  SnapshotTotals _buildSnapshotTotals({
    required Iterable<_SnapshotEntry> entries,
    required SnapshotOpeningBalance startingBalance,
  }) {
    return computeSnapshotTotals(
      startingBalance: startingBalance,
      entries: entries.map(
        (_SnapshotEntry entry) =>
            (debit: entry.debit, credit: entry.credit),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: <LogicalKeySet, Intent>{
        LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyS):
            const ActivateIntent(),
        LogicalKeySet(LogicalKeyboardKey.arrowDown): const _ScrollIntent(80),
        LogicalKeySet(LogicalKeyboardKey.arrowUp): const _ScrollIntent(-80),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<Intent>(
            onInvoke: (_) {
              final canEdit = _canEdit(context, listen: false);
              if (!_isLoading &&
                  !_isSavingSnapshot &&
                  _hasCurrentPeriodEntries &&
                  canEdit) {
                _saveSnapshot();
              }
              return null;
            },
          ),
          _ScrollIntent: CallbackAction<_ScrollIntent>(
            onInvoke: (_ScrollIntent intent) {
              _scrollTable(intent.delta);
              return null;
            },
          ),
        },
        child: Focus(
          autofocus: true,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final canEdit = _canEdit(context);
              // Match the shell: below the desktop breakpoint the whole
              // app (shell included) renders the mobile layout.
              final isDesktop =
                  PlatformHelper.isDesktop && constraints.maxWidth >= 980;
              final isCompact = !isDesktop && constraints.maxWidth < 760;
              final headerActions = _buildHeaderActions(
                isCompact: isCompact,
                canEdit: canEdit,
              );
              final bottomPadding =
                  12.0 + MediaQuery.viewInsetsOf(context).bottom;

              if (!isDesktop) {
                return _buildPremiumMobileDailyLogPage(
                  context,
                  canEdit: canEdit,
                );
              }

              final page = SingleChildScrollView(
                controller: _entryTableVerticalController,
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: EdgeInsets.fromLTRB(
                  isCompact ? 14 : 16,
                  12,
                  isCompact ? 14 : 16,
                  bottomPadding,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (!isDesktop) ...<Widget>[
                      _buildSnapshotHero(context, compact: isCompact),
                      SizedBox(height: isCompact ? 6 : 8),
                      if (isCompact)
                        _buildCompactDailyLogControls(
                          context,
                          headerActions: headerActions,
                        )
                      else
                        headerActions,
                    ],
                    if (isDesktop) headerActions,
                    if (isCompact) ...<Widget>[
                      const SizedBox(height: 10),
                    ] else ...<Widget>[
                      const SizedBox(height: 12),
                      if (isDesktop) ...<Widget>[
                        _buildDesktopTotalsSection(context),
                        const SizedBox(height: 12),
                      ],
                      _buildOpeningBalanceSection(context),
                      const SizedBox(height: 12),
                    ],
                    if (_snapshots.isNotEmpty) ...<Widget>[
                      _buildSearchBar(compact: isCompact),
                      const SizedBox(height: 16),
                    ],
                    _buildTimelineContent(context),
                  ],
                ),
              );
              return page;
            },
          ),
        ),
      ),
    );
  }

  void _scrollTable(double delta) {
    if (!_entryTableVerticalController.hasClients) {
      return;
    }
    final position = _entryTableVerticalController.position;
    final target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _entryTableVerticalController.animateTo(
      target,
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
    );
  }

  Widget _buildPremiumMobileDailyLogPage(
    BuildContext context, {
    required bool canEdit,
  }) {
    final openingLabel = _hasOpeningBalance
        ? _formatBalance(_effectiveOpeningBalance.finalBalance)
        : '0';

    return SingleChildScrollView(
      controller: _entryTableVerticalController,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      child: MobilePremiumPage(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildMobileTotalsSection(context),
            const SizedBox(height: 12),
            _buildDailyToggleHeader(
              context,
              icon: Icons.account_balance_wallet_outlined,
              title: 'Opening Balance',
              value: openingLabel,
              expanded: _showDailyOpeningBalance,
              onTap: () {
                setState(() {
                  _showDailyOpeningBalance = !_showDailyOpeningBalance;
                });
              },
            ),
            Column(
              children: <Widget>[
                AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOut,
                  child: _showDailyOpeningBalance
                      ? Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: _buildOpeningBalanceSection(context),
                        )
                      : const SizedBox.shrink(),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildPremiumMobileDailyActions(context, canEdit: canEdit),
            if (_snapshots.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              _buildSearchBar(compact: true),
            ],
            const SizedBox(height: 16),
            MobileSectionHeader(
              title: 'Timeline',
              count: '${_entries.length + _snapshots.length}',
            ),
            const SizedBox(height: 10),
            _buildPremiumMobileTimelineContent(context),
          ],
        ),
      ),
    );
  }

  Widget _buildPremiumMobileDailyActions(
    BuildContext context, {
    required bool canEdit,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final canExport = _canExport(context);
    if (!canEdit) {
      if (!canExport) return const SizedBox.shrink();
      return MobilePremiumPanel(
        padding: const EdgeInsets.all(14),
        child: SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: _isLoading || _isSavingSnapshot ? null : _exportSnapshot,
            icon: const Icon(Icons.file_download_outlined),
            label: const Text('Export'),
          ),
        ),
      );
    }
    final canSave =
        !_isLoading && !_isSavingSnapshot && _hasCurrentPeriodEntries;
    final canUseHistory =
        !_isLoading && !_isSavingSnapshot && _snapshots.isNotEmpty;

    Widget shrink(String text) =>
        FittedBox(fit: BoxFit.scaleDown, child: Text(text));

    Widget premiumOutlinedButton({
      required Widget icon,
      required Widget label,
      required VoidCallback? onPressed,
    }) {
      return OutlinedButton.icon(
        onPressed: onPressed,
        icon: icon,
        label: label,
        style: OutlinedButton.styleFrom(
          backgroundColor: colorScheme.surfaceContainerHigh,
          foregroundColor: colorScheme.onSurface,
          side: BorderSide(color: colorScheme.outlineVariant),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        ),
      );
    }

    return MobilePremiumPanel(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: premiumOutlinedButton(
                  onPressed: _isLoading || _isSavingSnapshot
                      ? null
                      : _loadTimeline,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: shrink('Refresh'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: premiumOutlinedButton(
                  onPressed: _isLoading || _isSavingSnapshot
                      ? null
                      : _exportSnapshot,
                  icon: const Icon(Icons.file_download_outlined, size: 18),
                  label: shrink('Export'),
                ),
              ),
              if (_snapshots.isNotEmpty && canEdit) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: premiumOutlinedButton(
                    onPressed: canUseHistory ? _recalculateSnapshots : null,
                    icon: const Icon(Icons.calculate_outlined, size: 18),
                    label: shrink('Recalc'),
                  ),
                ),
              ],
            ],
          ),
          if (_snapshots.isNotEmpty && canEdit) const SizedBox(height: 8),
          if (_snapshots.isNotEmpty && canEdit)
            Row(
              children: <Widget>[
                Expanded(
                  child: premiumOutlinedButton(
                    onPressed: canUseHistory ? _clearAllSnapshots : null,
                    icon: Icon(
                      Icons.delete_sweep_outlined,
                      size: 18,
                      color: colorScheme.error,
                    ),
                    label: Text(
                      'Clear',
                      style: TextStyle(color: colorScheme.error),
                    ),
                  ),
                ),
                if (canEdit) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: canSave ? _saveSnapshot : null,
                      icon: _isSavingSnapshot
                          ? SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: colorScheme.onPrimary,
                              ),
                            )
                          : const Icon(Icons.bookmark_add_outlined, size: 18),
                      label: shrink(_isSavingSnapshot ? 'Saving' : 'Save'),
                      style: FilledButton.styleFrom(
                        backgroundColor: colorScheme.primary,
                        foregroundColor: colorScheme.onPrimary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 14,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            )
          else if (canEdit) ...<Widget>[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: canSave ? _saveSnapshot : null,
                icon: _isSavingSnapshot
                    ? SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: colorScheme.onPrimary,
                        ),
                      )
                    : const Icon(Icons.bookmark_add_outlined, size: 18),
                label: shrink(_isSavingSnapshot ? 'Saving' : 'Save'),
                style: FilledButton.styleFrom(
                  backgroundColor: colorScheme.primary,
                  foregroundColor: colorScheme.onPrimary,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 14,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSearchBar({required bool compact}) {
    return TextField(
      decoration: InputDecoration(
        hintText: 'Search by DL Page No...',
        prefixIcon: Icon(Icons.search),
        filled: true,
        fillColor: Theme.of(context).colorScheme.surfaceContainerHighest,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
      ),
      onChanged: (String value) {
        setState(() {
          _searchQuery = value.trim();
        });
      },
    );
  }

  Widget _buildSnapshotHero(BuildContext context, {bool compact = false}) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: colorScheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(
              Icons.timeline_rounded,
              size: 24,
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Daily Logs',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${_entries.length} entries, ${_snapshots.length} snapshots',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
                  ),
                ),
              ],
            ),
          ),
          if (_isLoading || _isSavingSnapshot)
            SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colorScheme.primary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeaderActions({required bool isCompact, required bool canEdit}) {
    if (!canEdit) {
      if (!_canExport(context)) return const SizedBox.shrink();
      return OutlinedButton.icon(
        onPressed: _isLoading || _isSavingSnapshot ? null : _exportSnapshot,
        icon: const Icon(Icons.file_download_outlined),
        label: const Text('Export'),
      );
    }
    final isDesktop =
        PlatformHelper.isDesktop &&
        MediaQuery.sizeOf(context).width >= 980;
    final actions = Wrap(
      alignment: isCompact ? WrapAlignment.start : WrapAlignment.end,
      spacing: 10,
      runSpacing: 10,
      children: <Widget>[
        OutlinedButton.icon(
          onPressed: _isLoading || _isSavingSnapshot ? null : _loadTimeline,
          icon: const Icon(Icons.refresh_rounded),
          label: const Text('Refresh'),
        ),
        if (_snapshots.isNotEmpty && canEdit)
          OutlinedButton.icon(
            onPressed: _isLoading || _isSavingSnapshot
                ? null
                : _recalculateSnapshots,
            icon: const Icon(Icons.calculate_outlined),
            label: const Text('Recalculate'),
          ),
        OutlinedButton.icon(
          onPressed: _isLoading || _isSavingSnapshot ? null : _exportSnapshot,
          icon: const Icon(Icons.file_download_outlined),
          label: const Text('Export'),
        ),
        if (_snapshots.isNotEmpty && canEdit)
          TextButton.icon(
            onPressed: _isLoading || _isSavingSnapshot
                ? null
                : _clearAllSnapshots,
            icon: const Icon(Icons.delete_sweep_outlined),
            label: Text(isDesktop ? 'Clear Snapshots' : 'Clear'),
          ),
        if (canEdit)
          FilledButton.icon(
            onPressed:
                _isLoading || _isSavingSnapshot || !_hasCurrentPeriodEntries
                ? null
                : _saveSnapshot,
            icon: _isSavingSnapshot
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2.2),
                  )
                : const Icon(Icons.bookmark_add_outlined),
            label: Text(_isSavingSnapshot ? 'Saving...' : 'Save Snapshot'),
          ),
      ],
    );

    return Align(
      alignment: isCompact ? Alignment.centerLeft : Alignment.centerRight,
      child: actions,
    );
  }

  Widget _buildCompactDailyLogControls(
    BuildContext context, {
    required Widget headerActions,
  }) {
    final openingLabel = _hasOpeningBalance
        ? _formatBalance(_effectiveOpeningBalance.finalBalance)
        : '0';

    return Column(
      children: <Widget>[
        _buildDailyToggleHeader(
          context,
          icon: Icons.bolt_outlined,
          title: 'Actions',
          value: _hasCurrentPeriodEntries ? 'Ready' : 'No new entries',
          expanded: _showDailyLogActions,
          onTap: () {
            setState(() {
              _showDailyLogActions = !_showDailyLogActions;
            });
          },
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: _showDailyLogActions
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: headerActions,
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(height: 10),
        _buildDailyToggleHeader(
          context,
          icon: Icons.account_balance_wallet_outlined,
          title: 'Opening Balance',
          value: openingLabel,
          expanded: _showDailyOpeningBalance,
          onTap: () {
            setState(() {
              _showDailyOpeningBalance = !_showDailyOpeningBalance;
            });
          },
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: _showDailyOpeningBalance
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: _buildOpeningBalanceSection(context),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  Widget _buildDesktopTotalsSection(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final balance = _totalBalance;
    final balanceAccent = AppColors.balanceColor(balance);

    Widget metric({
      required String label,
      required String value,
      required IconData icon,
      required Color accent,
    }) {
      return Expanded(
        child: Container(
          decoration: BoxDecoration(
            color: colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: colorScheme.outlineVariant),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(9),
                ),
                child: Icon(icon, size: 16, color: accent),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.8,
                        fontSize: 9.5,
                      ),
                    ),
                    const SizedBox(height: 3),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        value,
                        style: const TextStyle(
                          fontFamily: 'IBM Plex Mono',
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.3,
                        ).copyWith(color: colorScheme.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }

    return SizedBox(
      height: 64,
      child: Row(
        children: <Widget>[
          metric(
            label: 'TOTAL DEBIT',
            value: _formatAmount(_totalDebit),
            icon: Icons.arrow_downward_rounded,
            accent: AppColors.debit,
          ),
          const SizedBox(width: 12),
          metric(
            label: 'TOTAL CREDIT',
            value: _formatAmount(_totalCredit),
            icon: Icons.arrow_upward_rounded,
            accent: AppColors.credit,
          ),
          const SizedBox(width: 12),
          metric(
            label: 'TOTAL BALANCE',
            value: _formatBalance(balance),
            icon: balance >= 0
                ? Icons.arrow_downward_rounded
                : Icons.arrow_upward_rounded,
            accent: balanceAccent,
          ),
        ],
      ),
    );
  }

  Widget _buildMobileTotalsSection(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final balance = _totalBalance;
    final balanceAccent = AppColors.balanceColor(balance);

    Widget metric({
      required String label,
      required String value,
      required IconData icon,
      required Color accent,
    }) {
      return Row(
        children: <Widget>[
          Icon(icon, size: 15, color: accent),
          const SizedBox(width: 9),
          Expanded(
            flex: 2,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.5,
                fontSize: 9,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 3,
            child: Align(
              alignment: Alignment.centerRight,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  value,
                  maxLines: 1,
                  softWrap: false,
                  style: const TextStyle(
                    fontFamily: 'IBM Plex Mono',
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                  ).copyWith(color: colorScheme.onSurface),
                ),
              ),
            ),
          ),
        ],
      );
    }

    return MobilePremiumPanel(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.summarize_rounded, size: 14, color: colorScheme.primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'TOTALS',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.primary,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 1.6,
                    fontSize: 10.5,
                  ),
                ),
              ),
              Flexible(
                child: Text(
                  'ALL ENTRIES · INCL. OPENING',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.4,
                    fontSize: 7.5,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          metric(
            label: 'TOTAL DEBIT',
            value: _formatAmount(_totalDebit),
            icon: Icons.arrow_downward_rounded,
            accent: AppColors.debit,
          ),
          Divider(height: 14, color: colorScheme.outlineVariant),
          metric(
            label: 'TOTAL CREDIT',
            value: _formatAmount(_totalCredit),
            icon: Icons.arrow_upward_rounded,
            accent: AppColors.credit,
          ),
          Divider(height: 14, color: colorScheme.outlineVariant),
          metric(
            label: 'TOTAL BALANCE',
            value: _formatBalance(balance),
            icon: balance >= 0
                ? Icons.arrow_downward_rounded
                : Icons.arrow_upward_rounded,
            accent: balanceAccent,
          ),
        ],
      ),
    );
  }

  Widget _buildDailyToggleHeader(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String value,
    required bool expanded,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Material(
      color: colorScheme.surfaceContainer,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: colorScheme.primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, color: colorScheme.primary, size: 18),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: Text(
                        value,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                expanded
                    ? Icons.keyboard_arrow_up_rounded
                    : Icons.keyboard_arrow_down_rounded,
                color: colorScheme.onSurfaceVariant,
                size: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOpeningBalanceSection(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final debitField = _buildOpeningBalanceField(
            controller: _debitOpeningBalanceController,
            label: 'Debit Opening Balance',
            icon: Icons.arrow_downward_rounded,
            readOnly: false,
          );
          final creditField = _buildOpeningBalanceField(
            controller: _creditOpeningBalanceController,
            label: 'Credit Opening Balance',
            icon: Icons.arrow_upward_rounded,
            readOnly: false,
          );

          if (constraints.maxWidth < 560) {
            return Column(
              children: <Widget>[
                debitField,
                const SizedBox(height: 12),
                creditField,
              ],
            );
          }

          return Row(
            children: <Widget>[
              Expanded(child: debitField),
              const SizedBox(width: 12),
              Expanded(child: creditField),
            ],
          );
        },
      ),
    );
  }

  Widget _buildOpeningBalanceField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    required bool readOnly,
  }) {
    final canEdit = _canEdit(context);
    return TextField(
      controller: controller,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      scrollPadding: const EdgeInsets.only(bottom: 180),
      readOnly: readOnly || !canEdit,
      onChanged: (readOnly || !canEdit)
          ? null
          : (_) {
              _debounceOpeningBalanceUpdate();
            },
      decoration: InputDecoration(
        labelText: label,
        hintText: '0',
        prefixIcon: Icon(icon),
      ),
    );
  }

  Widget _buildPremiumMobileTimelineContent(BuildContext context) {
    if (_isLoading) {
      return const MobilePremiumPanel(
        child: SizedBox(
          height: 180,
          child: Center(child: CircularProgressIndicator()),
        ),
      );
    }

    if (_errorMessage != null) {
      return MobilePremiumPanel(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Icon(Icons.error_outline_rounded, size: 40),
            const SizedBox(height: 10),
            Text(_errorMessage!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            if (_canEdit(context))
              FilledButton(onPressed: _loadTimeline, child: const Text('Retry')),
          ],
        ),
      );
    }

    if (_entries.isEmpty && _snapshots.isEmpty && !_hasOpeningBalance) {
      return const MobilePremiumPanel(
        child: SizedBox(
          height: 150,
          child: Center(child: Text('No customer entries yet.')),
        ),
      );
    }

    return _withMoreTimelineEntries(
      _buildPremiumMobileTimeline(context),
      totalCount: _timelineCandidateEntryCount(),
    );
  }

  Widget _buildPremiumMobileTimeline(BuildContext context) {
    final canEdit = _canEdit(context);
    final nodes = <_TimelineNode>[];
    var visibleEntriesAdded = 0;

    if (_snapshots.isEmpty) {
      var entryIdx = _entries.length - 1;
      if (_searchQuery.isEmpty) {
        for (; entryIdx >= 0 && visibleEntriesAdded < _visibleTimelineEntryCount; entryIdx--) {
          nodes.add(_TimelineNode.entry(entryIdx));
          visibleEntriesAdded++;
        }
      }
      if (_hasOpeningBalance) {
        nodes.add(const _TimelineNode.balanceCard(-1, isOpeningBalance: true));
      }
    } else {
      var entryIndex = _entries.length - 1;

      // Current entries after the newest snapshot (newest-first)
      final currentIndices = <int>[];
      while (entryIndex >= 0 &&
          _compareMoments(
                _entries[entryIndex].entry.createdAt,
                _snapshots.last.savedAt,
              ) >
              0) {
        if (_searchQuery.isEmpty &&
            currentIndices.length < _visibleTimelineEntryCount) {
          currentIndices.add(entryIndex);
        }
        entryIndex--;
      }
      if (_searchQuery.isEmpty) {
        for (var i = 0; i < currentIndices.length &&
            visibleEntriesAdded < _visibleTimelineEntryCount; i++) {
          nodes.add(_TimelineNode.entry(currentIndices[i]));
          visibleEntriesAdded++;
        }
      }

      // Snapshots from newest to oldest
      for (var i = _snapshots.length - 1; i >= 0; i--) {
        final snapshot = _snapshots[i];
        final previousSnapshot = i > 0 ? _snapshots[i - 1] : null;

        final snapshotIndices = <int>[];
        while (entryIndex >= 0 &&
            (previousSnapshot == null ||
                _compareMoments(
                      _entries[entryIndex].entry.createdAt,
                      previousSnapshot.savedAt,
                    ) >
                    0)) {
          if (_expandedSnapshots.contains(snapshot.savedAt) &&
              snapshotIndices.length <
                  _visibleTimelineEntryCount - visibleEntriesAdded) {
            snapshotIndices.add(entryIndex);
          }
          entryIndex--;
        }

        final matchesSearch =
            _searchQuery.isEmpty ||
            snapshot.dailyLogPageNo.toLowerCase().contains(
              _searchQuery.toLowerCase(),
            );

        if (matchesSearch) {
          final isExpanded = _expandedSnapshots.contains(snapshot.savedAt);
          if (isExpanded) {
            for (var j = 0; j < snapshotIndices.length &&
                visibleEntriesAdded < _visibleTimelineEntryCount; j++) {
              nodes.add(_TimelineNode.entry(snapshotIndices[j]));
              visibleEntriesAdded++;
            }
          }
          nodes.add(_TimelineNode.snapshotCard(i));

          if (previousSnapshot == null && _hasOpeningBalance) {
            nodes.add(
              const _TimelineNode.balanceCard(-1, isOpeningBalance: true),
            );
          }
        }
      }
    }

    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: nodes.length,
      itemBuilder: (context, index) {
        final node = nodes[index];
        final child = switch (node.type) {
          _TimelineNodeType.entry => _buildPremiumMobileTimelineEntry(
            context,
            _entries[node.entryIndex!],
            canEdit: canEdit,
          ),
          _TimelineNodeType.snapshotCard => _buildPremiumMobileSnapshotCard(
            context,
            _snapshots[node.snapshotIndex!],
            isExpanded: _expandedSnapshots.contains(
              _snapshots[node.snapshotIndex!].savedAt,
            ),
            canEdit: canEdit,
          ),
          _TimelineNodeType.balanceCard =>
            node.isOpeningBalance
                ? _buildPremiumMobileBalanceCard(
                    context,
                    _effectiveOpeningBalance,
                  )
                : _buildPremiumMobileBalanceCard(
                    context,
                    _balanceToOpening(
                      _snapshots[node.snapshotIndex!].finalBalance,
                    ),
                    title: 'Balance B/F',
                  ),
        };
        return Padding(
          padding: EdgeInsets.only(top: index == 0 ? 0 : 10),
          child: child,
        );
      },
    );
  }

  Widget _buildPremiumMobileTimelineEntry(
    BuildContext context,
    _SnapshotEntry item, {
    required bool canEdit,
  }) {
    return PremiumTimelineEntryCard(
      customerName: item.customerName,
      entryDate: _formatDate(item.entry.entryDate),
      description: _formatDescription(item),
      debit: item.debit,
      credit: item.credit,
      onTap: () => _navigateToCustomerLedger(item),
      onRemove: canEdit ? () => _removeEntryFromDailyLog(item.entry) : null,
      onMove: canEdit &&
          !_isLoading &&
          !_isSavingSnapshot &&
          _isUnsavedEntry(item.entry)
          ? () => _moveEntryToSavedSnapshot(item.entry)
          : null,
      canEdit: canEdit,
    );
  }

  Widget _buildPremiumMobileSnapshotCard(
    BuildContext context,
    SummarySnapshot snapshot, {
    required bool isExpanded,
    required bool canEdit,
  }) {
    final balanceColor = AppColors.balanceColor(snapshot.finalBalance);

    return PremiumSnapshotCard(
      title: 'Snapshot Total',
      snapshotDate: _formatDateTime(snapshot.savedAt),
      debit: snapshot.overallDebit,
      credit: snapshot.overallCredit,
      balance: snapshot.finalBalance,
      balanceColor: balanceColor,
      dailyLogPageNo: snapshot.dailyLogPageNo,
      canEdit: canEdit,
      isExpanded: isExpanded,
      onTap: () {
        setState(() {
          if (isExpanded) {
            _expandedSnapshots.remove(snapshot.savedAt);
          } else {
            _expandedSnapshots.add(snapshot.savedAt);
          }
        });
      },
      onEditPageNo: _isLoading || _isSavingSnapshot
          ? null
          : () => _editSnapshotPageNo(snapshot),
      onDelete: _isLoading || _isSavingSnapshot
          ? null
          : () => _deleteSnapshot(snapshot),
    );
  }

  Widget _buildPremiumMobileBalanceCard(
    BuildContext context,
    SnapshotOpeningBalance balance, {
    String title = 'Opening Balance',
  }) {
    final balanceColor = AppColors.balanceColor(balance.finalBalance);

    return PremiumBalanceCard(
      title: title,
      debit: balance.debit,
      credit: balance.credit,
      balance: balance.finalBalance,
      balanceColor: balanceColor,
    );
  }

  int _timelineCandidateEntryCount() {
    if (_snapshots.isEmpty) {
      return _searchQuery.isEmpty ? _entries.length : 0;
    }

    var count = 0;
    var entryIndex = _entries.length - 1;
    if (_searchQuery.isEmpty) {
      while (entryIndex >= 0 &&
          _compareMoments(
                _entries[entryIndex].entry.createdAt,
                _snapshots.last.savedAt,
              ) >
              0) {
        count++;
        entryIndex--;
      }
    } else {
      while (entryIndex >= 0 &&
          _compareMoments(
                _entries[entryIndex].entry.createdAt,
                _snapshots.last.savedAt,
              ) >
              0) {
        entryIndex--;
      }
    }

    for (var i = _snapshots.length - 1; i >= 0; i--) {
      final snapshot = _snapshots[i];
      final previousSnapshot = i > 0 ? _snapshots[i - 1] : null;
      final matchesSearch =
          _searchQuery.isEmpty ||
          snapshot.dailyLogPageNo.toLowerCase().contains(
            _searchQuery.toLowerCase(),
          );
      final isExpanded = _expandedSnapshots.contains(snapshot.savedAt);

      while (entryIndex >= 0 &&
          (previousSnapshot == null ||
              _compareMoments(
                    _entries[entryIndex].entry.createdAt,
                    previousSnapshot.savedAt,
                  ) >
                  0)) {
        if (isExpanded && matchesSearch) count++;
        entryIndex--;
      }
    }
    return count;
  }

  Widget _withMoreTimelineEntries(Widget timeline, {int? totalCount}) {
    final entryCount = totalCount ?? _entries.length;
    if (_visibleTimelineEntryCount >= entryCount) return timeline;

    final remaining = entryCount - _visibleTimelineEntryCount;
    final nextCount = _visibleTimelineEntryCount + _timelineEntryPageSize;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        timeline,
        const SizedBox(height: 12),
        Center(
          child: OutlinedButton.icon(
            onPressed: () => setState(() {
              _visibleTimelineEntryCount = nextCount < entryCount
                  ? nextCount
                  : entryCount;
            }),
            icon: const Icon(Icons.expand_more_rounded),
            label: Text(
              'Show ${remaining < _timelineEntryPageSize ? remaining : _timelineEntryPageSize} more entries',
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTimelineContent(BuildContext context) {
    if (_isLoading) {
      return const SizedBox(
        height: 240,
        child: Card(child: Center(child: CircularProgressIndicator())),
      );
    }

    if (_errorMessage != null) {
      return SizedBox(
        height: 260,
        child: Card(
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Icon(Icons.error_outline, size: 48),
                const SizedBox(height: 12),
                Text(
                  _errorMessage!,
                  style: Theme.of(context).textTheme.titleMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                if (_canEdit(context))
                  FilledButton(
                    onPressed: _loadTimeline,
                    child: const Text('Retry'),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    if (_entries.isEmpty && _snapshots.isEmpty) {
      if (_hasOpeningBalance) {
        return _buildEntryTable(context);
      }

      return const SizedBox(
        height: 240,
        child: Card(child: Center(child: Text('No customer entries yet.'))),
      );
    }

    return _withMoreTimelineEntries(
      _buildEntryTable(context),
      totalCount: _timelineCandidateEntryCount(),
    );
  }

  // ignore: unused_element
  Widget _buildCompactEntryCard(BuildContext context, _SnapshotEntry item) {
    final canEdit = _canEdit(context);
    return PremiumTimelineEntryCard(
      customerName: item.customerName,
      entryDate: _formatDate(item.entry.entryDate),
      description: _formatDescription(item),
      debit: item.debit,
      credit: item.credit,
      onTap: () => _navigateToCustomerLedger(item),
      onRemove: canEdit ? () => _removeEntryFromDailyLog(item.entry) : null,
      onMove: canEdit &&
          !_isLoading &&
          !_isSavingSnapshot &&
          _isUnsavedEntry(item.entry)
          ? () => _moveEntryToSavedSnapshot(item.entry)
          : null,
      canEdit: canEdit,
    );
  }

  Widget _buildCompactSnapshotCard(
    BuildContext context,
    SummarySnapshot snapshot, {
    required bool isExpanded,
  }) {
    final balanceColor = AppColors.balanceColor(snapshot.finalBalance);

    return PremiumSnapshotCard(
      title: 'Snapshot Total',
      snapshotDate: _formatDateTime(snapshot.savedAt),
      debit: snapshot.overallDebit,
      credit: snapshot.overallCredit,
      balance: snapshot.finalBalance,
      balanceColor: balanceColor,
      dailyLogPageNo: snapshot.dailyLogPageNo,
      canEdit: _canEdit(context),
      isExpanded: isExpanded,
      onTap: () {
        setState(() {
          if (isExpanded) {
            _expandedSnapshots.remove(snapshot.savedAt);
          } else {
            _expandedSnapshots.add(snapshot.savedAt);
          }
        });
      },
      onEditPageNo: _isLoading || _isSavingSnapshot
          ? null
          : () => _editSnapshotPageNo(snapshot),
      onDelete: _isLoading || _isSavingSnapshot
          ? null
          : () => _deleteSnapshot(snapshot),
    );
  }

  Widget _buildCompactBalanceCard(
    BuildContext context,
    SnapshotOpeningBalance balance, {
    String title = 'Opening Balance',
  }) {
    final balanceColor = AppColors.balanceColor(balance.finalBalance);

    return PremiumBalanceCard(
      title: title,
      debit: balance.debit,
      credit: balance.credit,
      balance: balance.finalBalance,
      balanceColor: balanceColor,
    );
  }

  Widget _buildCompactTimeline(BuildContext context) {
    final items = <Widget>[];
    var entryIndex = _entries.length - 1;
    var visibleEntryCards = 0;
    final showCurrentEntries = _searchQuery.isEmpty;

    final currentEntries = <Widget>[];
    while (entryIndex >= 0 &&
        (_snapshots.isEmpty ||
            _compareMoments(
                  _entries[entryIndex].entry.createdAt,
                  _snapshots.last.savedAt,
                ) >
                0)) {
      if (showCurrentEntries &&
          visibleEntryCards < _visibleTimelineEntryCount) {
        currentEntries.add(
          _buildCompactEntryCard(context, _entries[entryIndex]),
        );
        visibleEntryCards++;
      }
      entryIndex--;
    }
    if (showCurrentEntries) {
      items.addAll(currentEntries);
    }

    for (var i = _snapshots.length - 1; i >= 0; i--) {
      final snapshot = _snapshots[i];
      final previousSnapshot = i > 0 ? _snapshots[i - 1] : null;

      final isExpanded = _expandedSnapshots.contains(snapshot.savedAt);
      final snapshotEntries = <Widget>[];

      while (entryIndex >= 0 &&
          (previousSnapshot == null ||
              _compareMoments(
                    _entries[entryIndex].entry.createdAt,
                    previousSnapshot.savedAt,
                  ) >
                  0)) {
        if (isExpanded &&
            (_searchQuery.isEmpty ||
                snapshot.dailyLogPageNo.toLowerCase().contains(
                  _searchQuery.toLowerCase(),
                )) &&
            visibleEntryCards < _visibleTimelineEntryCount) {
          snapshotEntries.add(
            _buildCompactEntryCard(context, _entries[entryIndex]),
          );
          visibleEntryCards++;
        }
        entryIndex--;
      }

      final matchesSearch =
          _searchQuery.isEmpty ||
          snapshot.dailyLogPageNo.toLowerCase().contains(
            _searchQuery.toLowerCase(),
          );

      if (matchesSearch) {
        items.add(
          _buildCompactSnapshotCard(context, snapshot, isExpanded: isExpanded),
        );
        if (isExpanded) {
          items.addAll(snapshotEntries);
        }

        if (previousSnapshot == null && _hasOpeningBalance) {
          items.add(
            _buildCompactBalanceCard(context, _effectiveOpeningBalance),
          );
        }
      }
    }

    if (_snapshots.isEmpty && _hasOpeningBalance && _searchQuery.isEmpty) {
      items.add(_buildCompactBalanceCard(context, _effectiveOpeningBalance));
    }

    return ListView.builder(
      shrinkWrap: true,
      physics: NeverScrollableScrollPhysics(),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (index != 0) const SizedBox(height: 10),
            item,
          ],
        );
      },
    );
  }

  Widget _buildEntryTable(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final isCompactTable = constraints.maxWidth < 1100;
        if (isCompactTable) {
          return _buildCompactTimeline(context);
        }

        final dataTextStyle = Theme.of(
          context,
        ).textTheme.bodyLarge?.copyWith(fontSize: 14);

        return Card(
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
            child: ConstrainedBox(
              constraints: BoxConstraints(minWidth: constraints.maxWidth),
              child: DataTable(
                dataTextStyle: dataTextStyle,
                horizontalMargin: 12,
                columnSpacing: 16,
                headingRowHeight: 44,
                dataRowMinHeight: 46,
                dataRowMaxHeight: 54,
                headingRowColor: WidgetStatePropertyAll(
                  Theme.of(context).colorScheme.surfaceContainerLow,
                ),
                columns: const <DataColumn>[
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.15),
                    label: Text('Customer'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.12),
                    label: Text('Entry Date'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.22),
                    label: Text('Description'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.11),
                    label: Text('Debit'),
                    numeric: true,
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.11),
                    label: Text('Credit'),
                    numeric: true,
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.12),
                    label: Text('Balance'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.09),
                    label: Text('Page No'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.08),
                    label: Text('Action'),
                  ),
                ],
                rows: _buildTimelineRows(context, compact: false),
              ),
            ),
          ),
        );
      },
    );
  }

  List<DataRow> _buildTimelineRows(
    BuildContext context, {
    required bool compact,
  }) {
    final rows = <DataRow>[];
    var entryIndex = _entries.length - 1;
    var visibleEntriesBuilt = 0;
    final showCurrentEntries = _searchQuery.isEmpty;

    final currentEntries = <DataRow>[];
    while (entryIndex >= 0 &&
        (_snapshots.isEmpty ||
            _compareMoments(
                  _entries[entryIndex].entry.createdAt,
                  _snapshots.last.savedAt,
                ) >
                0)) {
      if (showCurrentEntries &&
          visibleEntriesBuilt < _visibleTimelineEntryCount) {
        currentEntries.add(
          _buildEntryRow(_entries[entryIndex], compact: compact),
        );
        visibleEntriesBuilt++;
      }
      entryIndex--;
    }
    if (showCurrentEntries) {
      rows.addAll(currentEntries);
    }

    for (var i = _snapshots.length - 1; i >= 0; i--) {
      final snapshot = _snapshots[i];
      final previousSnapshot = i > 0 ? _snapshots[i - 1] : null;

      final isExpanded = _expandedSnapshots.contains(snapshot.savedAt);
      final snapshotEntries = <DataRow>[];

      while (entryIndex >= 0 &&
          (previousSnapshot == null ||
              _compareMoments(
                    _entries[entryIndex].entry.createdAt,
                    previousSnapshot.savedAt,
                  ) >
                  0)) {
        if (isExpanded &&
            (_searchQuery.isEmpty ||
                snapshot.dailyLogPageNo.toLowerCase().contains(
                  _searchQuery.toLowerCase(),
                )) &&
            visibleEntriesBuilt < _visibleTimelineEntryCount) {
          snapshotEntries.add(
            _buildEntryRow(_entries[entryIndex], compact: compact),
          );
          visibleEntriesBuilt++;
        }
        entryIndex--;
      }

      final matchesSearch =
          _searchQuery.isEmpty ||
          snapshot.dailyLogPageNo.toLowerCase().contains(
            _searchQuery.toLowerCase(),
          );

      if (matchesSearch) {
        rows.add(
          _buildSnapshotTotalRow(
            context,
            snapshot,
            compact: compact,
            isExpanded: isExpanded,
          ),
        );
        if (isExpanded) {
          rows.addAll(snapshotEntries);
        }

        if (previousSnapshot == null && _hasOpeningBalance) {
          rows.add(_buildOpeningBalanceRow(context, compact: compact));
        }
      }
    }

    if (_snapshots.isEmpty && _hasOpeningBalance && _searchQuery.isEmpty) {
      rows.add(_buildOpeningBalanceRow(context, compact: compact));
    }

    return rows;
  }

  DataRow _buildEntryRow(_SnapshotEntry item, {required bool compact}) {
    return DataRow(
      cells: <DataCell>[
        DataCell(
          GestureDetector(
            onLongPress: () => _navigateToCustomerLedger(item),
            child: SizedBox(
              width: compact ? 160 : 200,
              child: Text(
                item.customerName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ),
        DataCell(Text(_formatDate(item.entry.entryDate))),
        DataCell(
          SizedBox(
            width: compact ? 220 : 280,
            child: Text(
              _formatDescription(item),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
        DataCell(
          Text(
            _formatEntryAmount(item.debit),
            style: TextStyle(
              color: item.isStockLedger ? AppColors.sell : AppColors.debit,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        DataCell(
          Text(
            _formatEntryAmount(item.credit),
            style: TextStyle(
              color: item.isStockLedger ? AppColors.buy : AppColors.credit,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
        const DataCell(Text('')),
        DataCell(Text(item.entry.pageNo.isEmpty ? '-' : item.entry.pageNo)),
        DataCell(
          _canEdit(context)
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (_isUnsavedEntry(item.entry))
                      IconButton(
                        tooltip: 'Move to a saved snapshot',
                        icon: const Icon(Icons.drive_file_move),
                        onPressed: _isLoading || _isSavingSnapshot
                            ? null
                            : () => _moveEntryToSavedSnapshot(item.entry),
                        visualDensity: VisualDensity.compact,
                      ),
                    IconButton(
                      tooltip: 'Delete or Remove Entry',
                      icon: const Icon(Icons.remove_circle_outline),
                      color: Theme.of(context).colorScheme.error,
                      onPressed: _isLoading || _isSavingSnapshot
                          ? null
                          : () => _removeEntryFromDailyLog(item.entry),
                      visualDensity: VisualDensity.compact,
                    ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }

  DataRow _buildSnapshotTotalRow(
    BuildContext context,
    SummarySnapshot snapshot, {
    required bool compact,
    required bool isExpanded,
  }) {
    final totalStyle = Theme.of(context).textTheme.bodyLarge?.copyWith(
      fontSize: compact ? 14 : null,
      fontWeight: FontWeight.w700,
    );

    return DataRow(
      color: WidgetStatePropertyAll<Color?>(
        Theme.of(context).colorScheme.primaryContainer,
      ),
      cells: <DataCell>[
        DataCell(
          SizedBox(
            width: compact ? 150 : 180,
            child: InkWell(
              onTap: () {
                setState(() {
                  if (isExpanded) {
                    _expandedSnapshots.remove(snapshot.savedAt);
                  } else {
                    _expandedSnapshots.add(snapshot.savedAt);
                  }
                });
              },
              child: Row(
                children: <Widget>[
                  Icon(
                    isExpanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Snapshot Total',
                      style: totalStyle,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        DataCell(Text(_formatDateTime(snapshot.savedAt), style: totalStyle)),
        DataCell(Text('Total incl. balance B/F', style: totalStyle)),
        DataCell(
          Text(
            _formatEntryAmount(snapshot.overallDebit),
            style: totalStyle?.copyWith(color: AppColors.debit),
          ),
        ),
        DataCell(
          Text(
            _formatEntryAmount(snapshot.overallCredit),
            style: totalStyle?.copyWith(color: AppColors.credit),
          ),
        ),
        DataCell(
          Text(
            _formatBalance(snapshot.finalBalance),
            style: totalStyle?.copyWith(
              color: AppColors.balanceColor(snapshot.finalBalance),
            ),
          ),
        ),
        DataCell(
          snapshot.dailyLogPageNo.isNotEmpty
              ? Text(
                  'DL Pg ${snapshot.dailyLogPageNo}',
                  style: totalStyle?.copyWith(
                    color: Theme.of(context).colorScheme.tertiary,
                  ),
                )
              : const Text('-'),
        ),
        DataCell(
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_canEdit(context))
                IconButton(
                  tooltip: snapshot.dailyLogPageNo.isEmpty
                      ? 'Add DL Page No'
                      : 'Edit DL Page No',
                  onPressed: _isLoading || _isSavingSnapshot
                      ? null
                      : () => _editSnapshotPageNo(snapshot),
                  icon: Icon(
                    snapshot.dailyLogPageNo.isEmpty
                        ? Icons.post_add_rounded
                        : Icons.edit_note_rounded,
                    size: 20,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              if (_canEdit(context))
                IconButton(
                  tooltip: 'Delete snapshot',
                  onPressed: _isLoading || _isSavingSnapshot
                      ? null
                      : () => _deleteSnapshot(snapshot),
                  icon: const Icon(Icons.delete_outline),
                  visualDensity: VisualDensity.compact,
                )
              else
                const SizedBox.shrink(),
            ],
          ),
        ),
      ],
    );
  }

  DataRow _buildOpeningBalanceRow(
    BuildContext context, {
    required bool compact,
  }) {
    final rowStyle = Theme.of(context).textTheme.bodyLarge?.copyWith(
      fontSize: compact ? 14 : null,
      fontWeight: FontWeight.w600,
    );
    final openingBalance = _effectiveOpeningBalance;

    return DataRow(
      color: WidgetStatePropertyAll<Color?>(
        Theme.of(context).colorScheme.surfaceContainerHighest,
      ),
      cells: <DataCell>[
        DataCell(Text('Opening Balance', style: rowStyle)),
        const DataCell(Text('-')),
        DataCell(Text('Starting amount', style: rowStyle)),
        DataCell(
          Text(
            _formatEntryAmount(openingBalance.debit),
            style: rowStyle?.copyWith(color: AppColors.debit),
          ),
        ),
        DataCell(
          Text(
            _formatEntryAmount(openingBalance.credit),
            style: rowStyle?.copyWith(color: AppColors.credit),
          ),
        ),
        DataCell(
          Text(
            _formatBalance(openingBalance.finalBalance),
            style: rowStyle?.copyWith(
              color: AppColors.balanceColor(openingBalance.finalBalance),
            ),
          ),
        ),
        const DataCell(Text('')), // Page No
        const DataCell(Text('')), // Action
      ],
    );
  }

  Future<void> _deleteSnapshot(SummarySnapshot snapshot) async {
    if (!_canEdit(context, listen: false)) return;

    final snapshotId = snapshot.id;
    if (snapshotId == null) {
      return;
    }

    final shouldDelete =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext dialogContext) {
            return AlertDialog(
              title: const Text('Delete Snapshot'),
              content: Text(
                'Delete snapshot from ${_formatDateTime(snapshot.savedAt)}?',
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('Delete'),
                ),
              ],
            );
          },
        ) ??
        false;

    if (!shouldDelete || !mounted) {
      return;
    }

    await _database.deleteSummarySnapshot(snapshotId);
    await _loadTimeline();

    if (!mounted) {
      return;
    }

    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Snapshot deleted.')));
  }

  Future<void> _clearAllSnapshots() async {
    if (!_canEdit(context, listen: false)) return;

    if (_snapshots.isEmpty) {
      return;
    }

    final shouldClear =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext dialogContext) {
            return AlertDialog(
              title: const Text('Clear All Snapshots'),
              content: const Text(
                'This will permanently delete all saved snapshot history.',
              ),
              actions: <Widget>[
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('Clear All'),
                ),
              ],
            );
          },
        ) ??
        false;

    if (!shouldClear || !mounted) {
      return;
    }

    await _database.clearSummarySnapshots();
    await _loadTimeline();

    if (!mounted) {
      return;
    }

    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('All snapshots cleared.')));
  }

  String _formatEntryAmount(double amount) {
    if (amount == 0) {
      return '-';
    }

    return _formatAmount(amount);
  }

  String _formatDescription(dynamic item) {
    final Entry entry = item is _SnapshotEntry ? item.entry : (item as Entry);
    final bool useWeight = item is _SnapshotEntry ? item.useWeight : false;
    final desc = entry.description.trim();
    final lowerDesc = desc.toLowerCase();
    final parts = <String>[];

    if (entry.buyBags.trim().isNotEmpty && entry.buyBags.trim() != '0') {
      final val = double.tryParse(entry.buyBags) ?? 0;
      parts.add(
        useWeight
            ? "Buy Wt: ${formatWeight(val)}"
            : "Buy: ${entry.buyBags.trim()}",
      );
    }

    final parsedSellBags = double.tryParse(entry.sellBags) ?? 0;
    if (parsedSellBags > 0 ||
        (entry.sellBags.trim().isNotEmpty && entry.sellBags.trim() != '0')) {
      final val = double.tryParse(entry.sellBags) ?? 0;
      parts.add(
        useWeight
            ? "Sell Wt: ${formatWeight(val)}"
            : "Sell: ${entry.sellBags.trim()}",
      );
    }

    if (desc.isEmpty) {
      return parts.isEmpty ? "-" : parts.join(" | ");
    }

    // If exact match, just show the auto-generated part (e.g., "Buy: 10")
    if ((lowerDesc == 'buy' || lowerDesc == 'sell') && parts.isNotEmpty) {
      return parts.join(" | ");
    }

    // Otherwise, check if keywords are in description to avoid "(Buy: 10)" duplication
    final cleanParts = <String>[];
    for (final part in parts) {
      if (part.startsWith("Buy") && lowerDesc.contains("buy")) {
        final valStr = useWeight
            ? formatWeight(double.tryParse(entry.buyBags) ?? 0)
            : entry.buyBags.trim();
        if (lowerDesc.contains(valStr)) {
          continue; // completely omit if quantity is also present
        }
        cleanParts.add(part.replaceFirst(RegExp(r'Buy( Wt)?: '), ''));
      } else if (part.startsWith("Sell") && lowerDesc.contains("sell")) {
        final valStr = useWeight
            ? formatWeight(double.tryParse(entry.sellBags) ?? 0)
            : entry.sellBags.trim();
        if (lowerDesc.contains(valStr)) {
          continue; // completely omit if quantity is also present
        }
        cleanParts.add(part.replaceFirst(RegExp(r'Sell( Wt)?: '), ''));
      } else {
        cleanParts.add(part);
      }
    }

    final bagsPart = cleanParts.join(" | ");
    return bagsPart.isEmpty ? desc : "$desc ($bagsPart)";
  }
}

enum _TimelineNodeType { entry, snapshotCard, balanceCard }

class _TimelineNode {
  const _TimelineNode(
    this.type, {
    this.entryIndex,
    this.snapshotIndex,
    this.isOpeningBalance = false,
  });

  const factory _TimelineNode.entry(int entryIndex) = _TimelineNode._entry;

  const factory _TimelineNode.snapshotCard(int snapshotIndex) =
      _TimelineNode._snapshotCard;

  const factory _TimelineNode.balanceCard(
    int snapshotIndex, {
    bool isOpeningBalance,
  }) = _TimelineNode._balanceCard;

  const _TimelineNode._entry(int entryIndex)
    : this(_TimelineNodeType.entry, entryIndex: entryIndex);

  const _TimelineNode._snapshotCard(int snapshotIndex)
    : this(_TimelineNodeType.snapshotCard, snapshotIndex: snapshotIndex);

  const _TimelineNode._balanceCard(
    int snapshotIndex, {
    bool isOpeningBalance = false,
  }) : this(
         _TimelineNodeType.balanceCard,
         snapshotIndex: snapshotIndex,
         isOpeningBalance: isOpeningBalance,
       );

  final _TimelineNodeType type;
  final int? entryIndex;
  final int? snapshotIndex;
  final bool isOpeningBalance;
}

class _SnapshotEntry {
  const _SnapshotEntry({
    required this.entry,
    required this.customerName,
    this.useWeight = false,
    this.isStockLedger = false,
  });

  final Entry entry;
  final String customerName;
  final bool useWeight;
  final bool isStockLedger;

  factory _SnapshotEntry.fromMap(Map<String, Object?> map) {
    return _SnapshotEntry(
      entry: Entry.fromMap(map),
      customerName: map['customerName'] as String? ?? '-',
      useWeight: map['useWeight'] == 1,
      isStockLedger: map['isStockLedger'] == 1,
    );
  }

  double get debit => entry.debitSide(isStockLedger: isStockLedger);
  double get credit => entry.creditSide(isStockLedger: isStockLedger);
}
