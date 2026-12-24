import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../database/app_database.dart';
import '../models/customer.dart';
import '../models/snapshot_opening_balance.dart';
import '../services/export_service.dart';
import '../services/pdf_service.dart';
import '../utils/app_colors.dart';
import '../utils/number_format_utils.dart';
import '../utils/platform_helper.dart';
import '../widgets/mobile/mobile_premium.dart';
import '../widgets/customer_search_field.dart';
import '../widgets/export_delivery_dialog.dart';
import '../widgets/shell_tab_scope.dart';
import '../widgets/summary_stat_card.dart';
import '../providers/customer_provider.dart';
import '../providers/linked_devices_provider.dart';
import 'ledger_screen.dart';
import 'package:provider/provider.dart';

class SummaryScreen extends StatefulWidget {
  const SummaryScreen({super.key});

  @override
  State<SummaryScreen> createState() => _SummaryScreenState();
}

enum _SummaryExportChoice { pdf, excel }

class _SummaryScreenState extends State<SummaryScreen> {
  final AppDatabase _database = AppDatabase.instance;
  final PdfService _pdfService = const PdfService();
  final ExportService _exportService = const ExportService();
  final ScrollController _tableVerticalController = ScrollController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  bool _isLoading = true;
  String? _errorMessage;
  _SummaryData _summaryData = const _SummaryData.empty();
  String _searchQuery = '';
  bool _showSummaryTools = false;
  bool _showSummaryTotals = false;
  // The desktop summary uses DataTable (eager layout); page rows in smaller
  // batches to keep first paint and fullscreen relayout responsive.
  static const int _summaryPageSize = 40;
  int _visibleSummaryCount = _summaryPageSize;
  StreamSubscription<void>? _dataSubscription;
  Timer? _reloadDebounce;
  int _summaryLoadGeneration = 0;
  ShellTabScope? _shellTabScope;
  bool _isTabActive = true;
  bool _reloadWhenTabActive = false;

  @override
  void initState() {
    super.initState();
    _loadSummary();
    _dataSubscription = _database.onDataChanged.listen((_) {
      if (!_isTabActive) {
        // This tab is cached but hidden: rebuilding it on every write wastes
        // frames the visible screen needs. Catch up when it is shown again.
        _reloadWhenTabActive = true;
        return;
      }
      _reloadDebounce?.cancel();
      _reloadDebounce = Timer(const Duration(milliseconds: 250), () {
        if (mounted) _loadSummary();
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
    if (active && _reloadWhenTabActive) {
      _reloadWhenTabActive = false;
      _loadSummary();
    }
  }

  @override
  void dispose() {
    _shellTabScope?.activeIndex.removeListener(_handleActiveTabChanged);
    _dataSubscription?.cancel();
    _reloadDebounce?.cancel();
    _tableVerticalController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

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

  Future<void> _loadSummary() async {
    _reloadDebounce?.cancel();
    final generation = ++_summaryLoadGeneration;
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final customerRows = await _database.getCustomers();
      final customers = <Customer>[];
      for (var index = 0; index < customerRows.length; index++) {
        customers.add(Customer.fromMap(customerRows[index]));
        if ((index + 1) % 500 == 0) {
          if (generation != _summaryLoadGeneration) return;
          await Future<void>.delayed(Duration.zero);
        }
      }

      // Single JOIN query to compute per-customer totals instead of N+1 queries
      final openingBalances = await _database.getCustomerLedgerOpeningBalances();
      final totalsRows = await _database.getCustomerEntryTotalsSince();
      final totalsByCustomer = <int, Map<String, Object?>>{};
      for (final row in totalsRows) {
        final id = row['customerId'] as int?;
        if (id != null) {
          totalsByCustomer[id] = row;
        }
      }

      final summaries = <_CustomerSummary>[];

      for (var index = 0; index < customers.length; index++) {
        if ((index + 1) % 500 == 0) {
          if (generation != _summaryLoadGeneration) return;
          await Future<void>.delayed(Duration.zero);
        }
        final customer = customers[index];
        final customerId = customer.id;
        if (customerId == null) {
          continue;
        }

        final openingBalance =
            openingBalances[customerId] ??
            const SnapshotOpeningBalance(debit: 0, credit: 0);

        final totals = totalsByCustomer[customerId];
        final totalDebit =
            ((totals?['totalDebit'] as num?)?.toDouble() ?? 0) + openingBalance.debit;
        final totalCredit =
            ((totals?['totalCredit'] as num?)?.toDouble() ?? 0) + openingBalance.credit;
        final totalBuyBags =
            ((totals?['totalBuyBags'] as num?)?.toDouble() ?? 0) + openingBalance.buyBags;
        final totalSellBags =
            ((totals?['totalSellBags'] as num?)?.toDouble() ?? 0) + openingBalance.sellBags;
        final latestPageNo = (totals?['latestPageNo'] as String?) ?? '';

        if (totalDebit == 0 &&
            totalCredit == 0 &&
            totalBuyBags == 0 &&
            totalSellBags == 0) {
          continue;
        }

        summaries.add(
          _CustomerSummary(
            customer: customer,
            pageNo: latestPageNo,
            totalDebit: totalDebit,
            totalCredit: totalCredit,
            totalBuyBags: totalBuyBags,
            totalSellBags: totalSellBags,
          ),
        );
      }
      final overallDebit = summaries.fold<double>(
        0,
        (double sum, _CustomerSummary item) => sum + item.totalDebit,
      );
      final overallCredit = summaries.fold<double>(
        0,
        (double sum, _CustomerSummary item) => sum + item.totalCredit,
      );

      if (!mounted || generation != _summaryLoadGeneration) {
        return;
      }

      setState(() {
        _summaryData = _SummaryData(
          customers: summaries,
          overallDebit: overallDebit,
          overallCredit: overallCredit,
        );
        _isLoading = false;
      });
    } catch (e) {
      if (!mounted || generation != _summaryLoadGeneration) {
        return;
      }
      setState(() {
        _isLoading = false;
        _errorMessage = 'Unable to load summary.';
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Error loading summary: $e')));
    }
  }

  Future<void> _navigateToCustomerLedger(Customer customer) async {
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
    // Reload summary when returning in case data changed
    _loadSummary();
  }

  Future<void> _exportSummaryPdf() async {
    if (!_canExport(context, listen: false)) return;
    final rows = _buildSummaryPdfRows();
    if (rows.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No customer summary to export.')),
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
          title: 'Customer Summary',
          subtitle: 'All Customers',
          headers: const <String>[
            'Sr #',
            'Customer',
            'Page No',
            'Total Debit',
            'Total Credit',
            'Balance',
          ],
          rows: rows,
          fileName: 'customer_summary.pdf',
          share: delivery == ExportDelivery.share,
          summaryItems: <({String label, String value})>[
            (
              label: 'Customer Qty',
              value: _summaryData.customers.length.toString(),
            ),
            (
              label: 'Overall Debit',
              value: _formatAmount(_summaryData.overallDebit),
            ),
            (
              label: 'Overall Credit',
              value: _formatAmount(_summaryData.overallCredit),
            ),
            (
              label: 'Final Balance',
              value: _formatBalance(_summaryData.finalBalance),
            ),
          ],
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
    } catch (e, stack) {
      debugPrint('SummaryScreen._exportSummaryPdf failed: $e');
      debugPrint('$stack');
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('PDF export failed: $e')),
      );
    }
  }

  Future<void> _exportSummaryExcel() async {
    if (!_canExport(context, listen: false)) return;
    final rows = _buildSummaryExportRows();
    if (rows.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No customer summary to export.')),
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
          fileName: 'customer_summary.csv',
          headers: const <String>[
            'Customer',
            'Page No',
            'Total Debit',
            'Total Credit',
            'Balance',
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

  Future<void> _exportSummary() async {
    if (!_canExport(context, listen: false)) return;
    final choice = await showDialog<_SummaryExportChoice>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          title: const Text('Export Summary'),
          content: const Text('Choose an export format.'),
          actions: <Widget>[
            TextButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(_SummaryExportChoice.excel),
              child: const Text('Excel / CSV'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(_SummaryExportChoice.pdf),
              child: const Text('PDF'),
            ),
          ],
        );
      },
    );

    if (!mounted || choice == null) {
      return;
    }

    if (choice == _SummaryExportChoice.pdf) {
      await _exportSummaryPdf();
    } else {
      await _exportSummaryExcel();
    }
  }

  List<List<String>> _buildSummaryExportRows() {
    if (_summaryData.customers.isEmpty) {
      return const <List<String>>[];
    }

    return <List<String>>[
      ..._summaryData.customers.map<List<String>>(
        (_CustomerSummary item) => <String>[
          item.customer.name,
          item.pageNo.isEmpty ? '-' : item.pageNo,
          _formatAmount(item.totalDebit),
          _formatAmount(item.totalCredit),
          _formatBalance(item.balance),
        ],
      ),
      <String>[
        'Overall Totals',
        '-',
        _formatAmount(_summaryData.overallDebit),
        _formatAmount(_summaryData.overallCredit),
        _formatBalance(_summaryData.finalBalance),
      ],
    ];
  }

  List<List<String>> _buildSummaryPdfRows() {
    if (_summaryData.customers.isEmpty) {
      return const <List<String>>[];
    }

    final rows = <List<String>>[];
    for (var index = 0; index < _summaryData.customers.length; index++) {
      final item = _summaryData.customers[index];
      rows.add(<String>[
        '${index + 1}',
        item.customer.name,
        item.pageNo.isEmpty ? '-' : item.pageNo,
        _formatAmount(item.totalDebit),
        _formatAmount(item.totalCredit),
        _formatBalance(item.balance),
      ]);
    }

    rows.add(<String>[
      '',
      'Overall Totals',
      '-',
      _formatAmount(_summaryData.overallDebit),
      _formatAmount(_summaryData.overallCredit),
      _formatBalance(_summaryData.finalBalance),
    ]);

    return rows;
  }

  String _formatAmount(double amount) => formatAmount(amount);

  String _formatBalance(double balance) => formatBalance(balance);

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: <LogicalKeySet, Intent>{
        LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyR):
            const ActivateIntent(),
        LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyF):
            const _SearchIntent(),
        LogicalKeySet(LogicalKeyboardKey.arrowDown): const _ScrollIntent(80),
        LogicalKeySet(LogicalKeyboardKey.arrowUp): const _ScrollIntent(-80),
      },
      child: Actions(
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<Intent>(
            onInvoke: (_) {
              if (!_isLoading) {
                _loadSummary();
              }
              return null;
            },
          ),
          _SearchIntent: CallbackAction<_SearchIntent>(
            onInvoke: (_) {
              _searchFocusNode.requestFocus();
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
              final isCompact = constraints.maxWidth < 720;
              // Match the shell: below the desktop breakpoint the app
              // shell renders the mobile layout, so the screen does too.
              final isDesktop =
                  PlatformHelper.isDesktop && constraints.maxWidth >= 980;
              final bottomPadding =
                  12.0 + MediaQuery.viewInsetsOf(context).bottom;

              if (!isDesktop) {
                return _buildPremiumMobileSummaryPage(context);
              }

              final page = SingleChildScrollView(
                controller: _tableVerticalController,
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
                    if (!isDesktop && isCompact)
                      _buildCompactSummaryControls(context)
                    else ...<Widget>[
                      _buildSummaryToolbar(isCompact: !isDesktop && isCompact),
                    ],
                    const SizedBox(height: 8),
                    _buildMainContent(
                      context,
                      compactLayout: !isDesktop && isCompact,
                    ),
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

  Widget _buildSummaryToolbar({required bool isCompact}) {
    final canEdit = _canEdit(context);
    final canExport = _canExport(context);
    if (!canEdit && !canExport) return const SizedBox.shrink();
    final isDesktop = PlatformHelper.isDesktop;
    final searchField = CustomerSearchField(
      controller: _searchController,
      focusNode: _searchFocusNode,
      hintText: 'Search customers',
      onChanged: (String value) {
        setState(() {
          _searchQuery = value;
          _visibleSummaryCount = _summaryPageSize;
        });
      },
      onClear: () {
        _searchController.clear();
        setState(() {
          _searchQuery = '';
          _visibleSummaryCount = _summaryPageSize;
        });
      },
    );
    final actionButtons = Wrap(
      spacing: 10,
      runSpacing: 10,
      children: <Widget>[
        if (canEdit)
          OutlinedButton.icon(
            onPressed: _isLoading ? null : _loadSummary,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Refresh'),
          ),
        if (canExport && isDesktop)
          OutlinedButton.icon(
            onPressed: _isLoading || _summaryData.customers.isEmpty
                ? null
                : _exportSummary,
            icon: const Icon(Icons.file_download_outlined),
            label: const Text('Export'),
          )
        else if (canExport)
          FilledButton.icon(
            onPressed: _isLoading || _summaryData.customers.isEmpty
                ? null
                : _exportSummary,
            icon: const Icon(Icons.file_download_outlined),
            label: const Text('Export'),
          ),
      ],
    );

    if (isCompact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (canEdit) searchField,
          if (canEdit) const SizedBox(height: 10),
          actionButtons,
        ],
      );
    }

    return Row(
      children: <Widget>[
        Expanded(child: searchField),
        const SizedBox(width: 12),
        actionButtons,
      ],
    );
  }

  Widget _buildPremiumMobileSummaryPage(BuildContext context) {
    final filteredCustomers = _filteredCustomers();
    final visibleCustomers = _visibleSummaryCustomers(filteredCustomers);
    final overallBalance = _summaryData.finalBalance;
    final balanceColor = AppColors.balanceColor(overallBalance);

    return SingleChildScrollView(
      controller: _tableVerticalController,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      child: MobilePremiumPage(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            MobilePremiumHeader(
              icon: Icons.analytics_rounded,
              title: 'Summary',
              subtitle: '${filteredCustomers.length} active customer totals',
              trailing: _isLoading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    )
                  : null,
              children: <Widget>[
                MobileMetricGrid(
                  columns: PlatformHelper.isMacOS ? 2 : null,
                  fullWidthIndexes: const <int>{2},
                  children: <Widget>[
                    MobileMetricTile(
                      label: 'Debit',
                      value: _formatAmount(_summaryData.overallDebit),
                      icon: Icons.south_west_rounded,
                      color: AppColors.debit,
                    ),
                    MobileMetricTile(
                      label: 'Credit',
                      value: _formatAmount(_summaryData.overallCredit),
                      icon: Icons.north_east_rounded,
                      color: AppColors.credit,
                    ),
                    MobileMetricTile(
                      label: 'Balance',
                      value: _formatBalance(overallBalance),
                      icon: Icons.account_balance_wallet_outlined,
                      color: balanceColor,
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildPremiumMobileSummaryControls(context),
            const SizedBox(height: 16),
            if (_isLoading)
              MobilePremiumPanel(
                child: const SizedBox(
                  height: 180,
                  child: Center(child: CircularProgressIndicator()),
                ),
              )
            else if (_errorMessage != null)
              MobilePremiumPanel(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    const Icon(Icons.error_outline_rounded, size: 40),
                    const SizedBox(height: 10),
                    Text(_errorMessage!, textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    if (_canEdit(context))
                      FilledButton(
                        onPressed: _loadSummary,
                        child: const Text('Retry'),
                      ),
                  ],
                ),
              )
            else ...<Widget>[
              MobileSectionHeader(
                title: 'Customer Balances',
                count: '${filteredCustomers.length}',
              ),
              const SizedBox(height: 10),
              if (filteredCustomers.isEmpty)
                MobilePremiumPanel(child: _buildEmptyState(context))
              else ...<Widget>[
                _buildPremiumMobileSummaryCards(context, visibleCustomers),
                if (visibleCustomers.length < filteredCustomers.length)
                  _buildShowMoreSummaryButton(filteredCustomers.length),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildPremiumMobileSummaryControls(BuildContext context) {
    final canEdit = _canEdit(context);
    final exportAllowed = _canExport(context);
    if (!canEdit && !exportAllowed) return const SizedBox.shrink();
    final canExport = exportAllowed &&
        !_isLoading &&
        _summaryData.customers.isNotEmpty;

    return MobilePremiumPanel(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          CustomerSearchField(
            controller: _searchController,
            focusNode: _searchFocusNode,
            hintText: 'Search customers',
            onChanged: (String value) {
              setState(() {
                _searchQuery = value;
                _visibleSummaryCount = _summaryPageSize;
              });
            },
            onClear: () {
              _searchController.clear();
              setState(() {
                _searchQuery = '';
                _visibleSummaryCount = _summaryPageSize;
              });
            },
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              if (canEdit) ...<Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _isLoading ? null : _loadSummary,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('Refresh'),
                  ),
                ),
                if (canExport) const SizedBox(width: 10),
              ],
              if (canExport)
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _exportSummary,
                    icon: const Icon(Icons.file_download_outlined),
                    label: const Text('Export'),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPremiumMobileSummaryCards(
    BuildContext context,
    List<_CustomerSummary> customers,
  ) {
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: customers.length,
      itemBuilder: (context, index) {
        return Padding(
          padding: EdgeInsets.only(
            bottom: index == customers.length - 1 ? 12 : 10,
          ),
          child: _buildPremiumMobileSummaryCard(context, customers[index]),
        );
      },
    );
  }

  Widget _buildPremiumMobileSummaryCard(
      BuildContext context,
      _CustomerSummary item,
    ) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final balanceColor = AppColors.balanceColor(item.balance);

    return MobilePremiumPanel(
      onTap: () => _navigateToCustomerLedger(item.customer),
      padding: const EdgeInsets.all(14),
      accentColor: balanceColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: colorScheme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(kMobilePremiumRadius),
                ),
                child: Center(
                  child: Text(
                    item.customer.name.trim().isEmpty
                        ? '?'
                        : item.customer.name.trim()[0].toUpperCase(),
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    item.customer.name,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Column(
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: MobileMetricTile(
                      label: item.customer.isStockLedger ? 'Buy' : 'Debit',
                      value: _formatAmount(item.totalDebit),
                      icon: Icons.south_west_rounded,
                      color: item.customer.isStockLedger
                          ? AppColors.buy
                          : AppColors.debit,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: MobileMetricTile(
                      label: item.customer.isStockLedger ? 'Sell' : 'Credit',
                      value: _formatAmount(item.totalCredit),
                      icon: Icons.north_east_rounded,
                      color: item.customer.isStockLedger
                          ? AppColors.sell
                          : AppColors.credit,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              MobileMetricTile(
                label: 'Balance',
                value: _formatBalance(item.balance),
                icon: Icons.account_balance_wallet_outlined,
                color: balanceColor,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCompactSummaryControls(BuildContext context) {
    final totalsLabel = _formatBalance(_summaryData.finalBalance);

    return Column(
      children: <Widget>[
        _buildSummaryToggleHeader(
          context,
          icon: Icons.manage_search_rounded,
          title: 'Search & Export',
          value: _searchQuery.trim().isEmpty ? 'All customers' : _searchQuery,
          expanded: _showSummaryTools,
          onTap: () {
            setState(() {
              _showSummaryTools = !_showSummaryTools;
            });
          },
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: _showSummaryTools
              ? Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: _buildSummaryToolbar(isCompact: true),
                )
              : const SizedBox.shrink(),
        ),
        const SizedBox(height: 10),
        _buildSummaryToggleHeader(
          context,
          icon: Icons.analytics_outlined,
          title: 'Totals',
          value: totalsLabel,
          expanded: _showSummaryTotals,
          onTap: () {
            setState(() {
              _showSummaryTotals = !_showSummaryTotals;
            });
          },
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: _showSummaryTotals
              ? Padding(
                  padding: const EdgeInsets.only(top: 10, bottom: 10),
                  child: _buildSummaryMetrics(
                    context,
                    overallBalance: _summaryData.finalBalance,
                  ),
                )
              : const SizedBox(height: 10),
        ),
      ],
    );
  }

  Widget _buildSummaryToggleHeader(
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
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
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

  void _scrollTable(double delta) {
    if (!_tableVerticalController.hasClients) {
      return;
    }
    final position = _tableVerticalController.position;
    final target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _tableVerticalController.animateTo(
      target,
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
    );
  }

  Widget _buildMainContent(
    BuildContext context, {
    required bool compactLayout,
  }) {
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
                ),
                const SizedBox(height: 12),
                if (_canEdit(context))
                  FilledButton(
                    onPressed: _loadSummary,
                    child: const Text('Retry'),
                  ),
              ],
            ),
          ),
        ),
      );
    }

    final overallBalance =
        _summaryData.overallDebit - _summaryData.overallCredit;

    final filteredCustomers = _filteredCustomers();
    final visibleCustomers = _visibleSummaryCustomers(filteredCustomers);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (!compactLayout) ...<Widget>[
          _buildSummaryMetrics(context, overallBalance: overallBalance),
          const SizedBox(height: 16),
        ],
        _buildSummarySectionHeader(
          context,
          count: filteredCustomers.length,
          compactLayout: compactLayout,
        ),
        SizedBox(height: compactLayout ? 10 : 12),
        filteredCustomers.isEmpty
            ? _buildEmptyState(context)
            : _buildSummaryTable(context, visibleCustomers),
        if (visibleCustomers.length < filteredCustomers.length)
          _buildShowMoreSummaryButton(filteredCustomers.length),
      ],
    );
  }

  Widget _buildSummaryMetrics(
    BuildContext context, {
    required double overallBalance,
  }) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final columns = constraints.maxWidth >= 760
            ? 3
            : constraints.maxWidth >= 480
            ? 2
            : 1;
        const spacing = 12.0;
        final width =
            (constraints.maxWidth - ((columns - 1) * spacing)) / columns;

        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: <Widget>[
            SizedBox(
              width: width,
              child: SummaryStatCard(
                label: 'Overall Debit',
                value: _formatAmount(_summaryData.overallDebit),
                stretch: true,
                height: 56,
                icon: Icons.arrow_downward_rounded,
                backgroundColor: AppColors.debit,
              ),
            ),
            SizedBox(
              width: width,
              child: SummaryStatCard(
                label: 'Overall Credit',
                value: _formatAmount(_summaryData.overallCredit),
                stretch: true,
                height: 56,
                icon: Icons.arrow_upward_rounded,
                backgroundColor: AppColors.credit,
              ),
            ),
            SizedBox(
              width: width,
              child: SummaryStatCard(
                label: 'Final Balance',
                value: _formatBalance(overallBalance),
                stretch: true,
                height: 56,
                icon: overallBalance > 0
                    ? Icons.arrow_downward_rounded
                    : (overallBalance < 0
                          ? Icons.arrow_upward_rounded
                          : Icons.account_balance_wallet_rounded),
                backgroundColor:
                    AppColors.balanceColor(overallBalance) == AppColors.debit
                    ? AppColors.debit
                    : (AppColors.balanceColor(overallBalance) ==
                              AppColors.credit
                          ? AppColors.credit
                          : Colors.grey.shade600),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSummarySectionHeader(
    BuildContext context, {
    required int count,
    bool compactLayout = false,
  }) {
    if (PlatformHelper.isDesktop && !compactLayout) {
      return Text(
        'Customers ($count)',
        style: Theme.of(
          context,
        ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w800),
      );
    }

    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
      child: Row(
        children: <Widget>[
          Text(
            'Customer Summary',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: colorScheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              '$count',
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Container(
      height: 220,
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.groups_2_outlined,
              size: 44,
              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
            ),
            const SizedBox(height: 12),
            Text(
              'No summary entries available.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Add ledger entries to see the summary.',
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryTable(
    BuildContext context,
    List<_CustomerSummary> customers,
  ) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final isCompactTable = constraints.maxWidth < 1100;
        if (isCompactTable) {
          return _buildSummaryCardList(context, customers);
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
                columnSpacing: 18,
                headingRowHeight: 56,
                dataRowMinHeight: 52,
                dataRowMaxHeight: 58,
                headingRowColor: WidgetStatePropertyAll<Color?>(
                  Theme.of(context).colorScheme.surfaceContainerHighest,
                ),
                columns: const <DataColumn>[
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.28),
                    label: Text('Customer'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.14),
                    label: Text('Page No'),
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.19),
                    label: Text('Total Debit'),
                    numeric: true,
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.19),
                    label: Text('Total Credit'),
                    numeric: true,
                  ),
                  DataColumn(
                    columnWidth: FractionColumnWidth(0.20),
                    label: Padding(
                      padding: EdgeInsets.only(left: 32),
                      child: Text('Balance'),
                    ),
                  ),
                ],
                rows: <DataRow>[
                  ...customers.map((item) {
                    return DataRow(
                      onLongPress: () =>
                          _navigateToCustomerLedger(item.customer),
                      cells: <DataCell>[
                        DataCell(
                          SizedBox(
                            width: 240,
                            child: Text(
                              item.customer.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                        DataCell(Text(item.pageNo.isEmpty ? '-' : item.pageNo)),
                        DataCell(
                          Text(
                            _formatAmount(item.totalDebit),
                            style: TextStyle(
                              color: item.customer.isStockLedger
                                  ? AppColors.buy
                                  : AppColors.debit,
                            ),
                          ),
                        ),
                        DataCell(
                          Text(
                            _formatAmount(item.totalCredit),
                            style: TextStyle(
                              color: item.customer.isStockLedger
                                  ? AppColors.sell
                                  : AppColors.credit,
                            ),
                          ),
                        ),
                        DataCell(
                          Padding(
                            padding: const EdgeInsets.only(left: 32),
                            child: Text(
                              _formatBalance(item.balance),
                              style: TextStyle(
                                color: AppColors.balanceColor(item.balance),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  }),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSummaryCardList(
    BuildContext context,
    List<_CustomerSummary> customers,
  ) {
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: customers.length,
      itemBuilder: (context, index) {
        final item = customers[index];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (index != 0) const SizedBox(height: 10),
            _buildSummaryListCard(context, item),
          ],
        );
      },
    );
  }

  Widget _buildSummaryListCard(BuildContext context, _CustomerSummary item) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final balanceColor = AppColors.balanceColor(item.balance);

    return GestureDetector(
      onLongPress: () => _navigateToCustomerLedger(item.customer),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainer,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: colorScheme.primary.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(
                    child: Text(
                      item.customer.name.trim().isEmpty
                          ? '?'
                          : item.customer.name.trim()[0].toUpperCase(),
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      item.customer.name,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    'Pg ${item.pageNo.isEmpty ? '-' : item.pageNo}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.7,
                      ),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            _buildSummaryAmountStrip(
              context,
              isStock: item.customer.isStockLedger,
              debit: _formatAmount(item.totalDebit),
              credit: _formatAmount(item.totalCredit),
              balance: _formatBalance(item.balance),
              balanceColor: balanceColor,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryAmountStrip(
    BuildContext context, {
    required bool isStock,
    required String debit,
    required String credit,
    required String balance,
    required Color balanceColor,
  }) {
    final colorScheme = Theme.of(context).colorScheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _SummaryStripItem(
              label: isStock ? 'Buy' : 'Debit',
              value: debit,
              color: isStock ? AppColors.buy : AppColors.debit,
            ),
          ),
          _summaryStripDivider(context),
          Expanded(
            child: _SummaryStripItem(
              label: isStock ? 'Sell' : 'Credit',
              value: credit,
              color: isStock ? AppColors.sell : AppColors.credit,
            ),
          ),
          _summaryStripDivider(context),
          Expanded(
            child: _SummaryStripItem(
              label: 'Balance',
              value: balance,
              color: balanceColor,
            ),
          ),
        ],
      ),
    );
  }

  Widget _summaryStripDivider(BuildContext context) {
    return Container(
      width: 1,
      height: 34,
      margin: const EdgeInsets.symmetric(horizontal: 8),
      color: Theme.of(context).colorScheme.outlineVariant,
    );
  }

  List<_CustomerSummary> _visibleSummaryCustomers(
    List<_CustomerSummary> customers,
  ) {
    return customers.length <= _visibleSummaryCount
        ? customers
        : customers.take(_visibleSummaryCount).toList(growable: false);
  }

  Widget _buildShowMoreSummaryButton(int totalCount) {
    final remaining = totalCount - _visibleSummaryCount;
    final nextCount = _visibleSummaryCount + _summaryPageSize;
    return Center(
      child: Padding(
        padding: const EdgeInsets.only(top: 10, bottom: 12),
        child: OutlinedButton.icon(
          onPressed: () => setState(() {
            _visibleSummaryCount = nextCount < totalCount
                ? nextCount
                : totalCount;
          }),
          icon: const Icon(Icons.expand_more_rounded),
          label: Text(
            'Show ${remaining < _summaryPageSize ? remaining : _summaryPageSize} more customers',
          ),
        ),
      ),
    );
  }

  List<_CustomerSummary> _filteredCustomers() {
    final raw = _searchQuery.trim();
    if (raw.isEmpty) {
      return _summaryData.customers;
    }

    // Page-number search: match the page number exactly, digit for digit.
    // No partial pageNo matching and no name fallback, so typing a page
    // number never pops up unrelated "suggestion" rows.
    final pageQuery = _asPageNumberQuery(raw);
    if (pageQuery != null) {
      return _summaryData.customers
          .where(
            (_CustomerSummary item) => item.pageNo.trim() == pageQuery,
          )
          .toList(growable: false);
    }

    final query = raw.toLowerCase();
    return _summaryData.customers
        .where(
          (_CustomerSummary item) =>
              item.customer.name.trim().toLowerCase().contains(query),
        )
        .toList(growable: false);
  }

  /// Returns the digit-only page number when [raw] is a page-number search,
  /// or null when the query should be treated as a customer-name search.
  ///
  /// A leading `#` is tolerated so both `12` and `#12` resolve to page 12.
  String? _asPageNumberQuery(String raw) {
    final normalized = raw.startsWith('#') ? raw.substring(1).trim() : raw;
    if (normalized.isEmpty) {
      return null;
    }
    for (final int rune in normalized.runes) {
      if (rune < 0x30 || rune > 0x39) {
        return null;
      }
    }
    return normalized;
  }
}

class _SummaryStripItem extends StatelessWidget {
  const _SummaryStripItem({
    required this.label,
    required this.value,
    required this.color,
  });

  final String label;
  final String value;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        const SizedBox(height: 4),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            style: theme.textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w900,
            ),
          ),
        ),
      ],
    );
  }
}

class _ScrollIntent extends Intent {
  const _ScrollIntent(this.delta);

  final double delta;
}

class _SearchIntent extends Intent {
  const _SearchIntent();
}

class _SummaryData {
  const _SummaryData({
    required this.customers,
    required this.overallDebit,
    required this.overallCredit,
  });

  const _SummaryData.empty()
    : customers = const <_CustomerSummary>[],
      overallDebit = 0,
      overallCredit = 0;

  final List<_CustomerSummary> customers;
  final double overallDebit;
  final double overallCredit;

  double get finalBalance => overallDebit - overallCredit;
}

class _CustomerSummary {
  const _CustomerSummary({
    required this.customer,
    required this.pageNo,
    required this.totalDebit,
    required this.totalCredit,
    this.totalBuyBags = 0,
    this.totalSellBags = 0,
  });

  final Customer customer;
  final String pageNo;
  final double totalDebit;
  final double totalCredit;
  final double totalBuyBags;
  final double totalSellBags;

  double get balance => totalDebit - totalCredit;
  double get remainingBags => totalBuyBags - totalSellBags;
}
