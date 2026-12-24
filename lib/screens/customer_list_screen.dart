import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../database/app_database.dart';
import '../models/customer.dart';
import '../providers/customer_provider.dart';
import '../providers/linked_devices_provider.dart';
import '../utils/platform_helper.dart';
import '../widgets/app_empty_state.dart';
import '../widgets/customer_search_field.dart';
import '../widgets/mobile/mobile_premium.dart';
import '../widgets/scale_down_width.dart';
import '../widgets/timeline/timeline_cards.dart';
import 'ledger_screen.dart';

class CustomerListScreen extends StatefulWidget {
  const CustomerListScreen({super.key});

  @override
  State<CustomerListScreen> createState() => _CustomerListScreenState();
}

class _CustomerListScreenState extends State<CustomerListScreen> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode searchFocusNode = FocusNode();
  final ScrollController _tableVerticalController = ScrollController();
  final AppDatabase _database = AppDatabase.instance;
  Map<int, String> _pageNoByCustomer = <int, String>{};
  // DataTable lays out every row eagerly, so keep the initial desktop batch
  // small; users can reveal more rows on demand.
  static const int _customerPageSize = 40;
  int _visibleCustomerCount = _customerPageSize;
  // Data version the page numbers above were loaded at; lets the cheap
  // re-check after returning from a ledger skip the query entirely when
  // nothing was written in between.
  int _pageNosVersion = -1;

  Future<void> _loadPageNos() async {
    final version = _database.dataVersion;
    if (_pageNosVersion >= version) {
      return;
    }
    try {
      // Page numbers only: the totals query this used to call also aggregates
      // debit/credit/bags for every customer, which is far more work than the
      // "Ledger Page" column needs.
      final rows = await _database.getCustomerLedgerPageNumbers();
      final map = <int, String>{};
      rows.forEach((int id, String pageNo) {
        final trimmed = pageNo.trim();
        if (trimmed.isNotEmpty) {
          map[id] = trimmed;
        }
      });
      if (!mounted || version < _pageNosVersion) {
        return;
      }
      setState(() {
        _pageNoByCustomer = map;
        _pageNosVersion = version;
      });
    } catch (_) {
      // Keep whatever was loaded before; the list stays usable without it.
    }
  }

  String _pageNoFor(Customer customer) {
    final id = customer.id;
    if (id == null) {
      return '';
    }
    return _pageNoByCustomer[id] ?? '';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }

      final provider = context.read<CustomerProvider>();
      if (provider.customers.isEmpty && !provider.isLoading) {
        provider.loadCustomers();
      }
      _loadPageNos();
    });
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

  @override
  void dispose() {
    _searchController.dispose();
    searchFocusNode.dispose();
    _tableVerticalController.dispose();
    super.dispose();
  }

  Future<void> _showAddCustomerDialog() async {
    final draft = await showDialog<_CustomerDraft>(
      context: context,
      builder: (BuildContext context) => const _AddCustomerDialog(),
    );

    if (!mounted || draft == null) {
      return;
    }

    final provider = context.read<CustomerProvider>();
    final newCustomer = await provider.addCustomerAndReturn(draft.name);

    if (!mounted) {
      return;
    }

    if (newCustomer != null) {
      await _openLedger(newCustomer);
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Customer added successfully.')),
      );
      return;
    }

    final message = provider.errorMessage ?? 'Unable to add customer.';
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _openLedger(Customer customer) async {
    final customerProvider = context.read<CustomerProvider>();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MultiProvider(
          providers: [
            ChangeNotifierProvider<CustomerProvider>.value(
              value: customerProvider,
            ),
          ],
          child: LedgerScreen(customer: customer),
        ),
      ),
    );
    if (!mounted) {
      return;
    }
    _loadPageNos();
  }

  Future<void> _confirmDelete(Customer customer) async {
    final shouldDelete =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext dialogContext) {
            return AlertDialog(
              title: const Text('Delete Customer'),
              content: Text('Delete ${customer.name}?'),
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

    await context.read<CustomerProvider>().deleteCustomer(customer);

    if (!mounted) {
      return;
    }
    _loadPageNos();

    final message = context.read<CustomerProvider>().errorMessage;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message ?? '${customer.name} removed.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<CustomerProvider>(
      builder: (BuildContext context, CustomerProvider provider, _) {
        final customers = provider.filteredCustomers;

        return Shortcuts(
          shortcuts: <LogicalKeySet, Intent>{
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyF):
                const ActivateIntent(),
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyN):
                const _CustomerIntent(_CustomerShortcut.add),
            LogicalKeySet(LogicalKeyboardKey.control, LogicalKeyboardKey.keyR):
                const _CustomerIntent(_CustomerShortcut.refresh),
            LogicalKeySet(LogicalKeyboardKey.arrowDown): const _ScrollIntent(
              80,
            ),
            LogicalKeySet(LogicalKeyboardKey.arrowUp): const _ScrollIntent(-80),
          },
          child: Actions(
            actions: <Type, Action<Intent>>{
              ActivateIntent: CallbackAction<Intent>(
                onInvoke: (_) {
                  searchFocusNode.requestFocus();
                  return null;
                },
              ),
              _CustomerIntent: CallbackAction<_CustomerIntent>(
                onInvoke: (_CustomerIntent intent) {
                  final canEdit = _canEdit(context, listen: false);
                  if (intent.action == _CustomerShortcut.add && canEdit) {
                    _showAddCustomerDialog();
                  } else if (intent.action == _CustomerShortcut.refresh) {
                    if (!provider.isLoading) {
                      provider.loadCustomers();
                      _loadPageNos();
                    }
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
                  final isCompact = constraints.maxWidth < 720;
                  // Match the shell: below the desktop breakpoint the app
                  // shell renders the mobile layout, so the screen does too.
                  final isDesktop =
                      PlatformHelper.isDesktop &&
                      constraints.maxWidth >= 980;
                  if (!isDesktop) {
                    return _buildPremiumMobileCustomerLayout(
                      context: context,
                      provider: provider,
                      customers: customers,
                    );
                  }

                  final pagePadding = EdgeInsets.fromLTRB(
                    isCompact ? 14 : 16,
                    12,
                    isCompact ? 14 : 16,
                    12,
                  );
                  final body = _buildDesktopCustomerBody(
                    context: context,
                    provider: provider,
                    customers: customers,
                    compactCards: !isDesktop && isCompact,
                    embedInParentScroll: !isDesktop && isCompact,
                  );

                  return Padding(
                    padding: pagePadding,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (!isDesktop) ...<Widget>[
                          _buildCustomerHero(
                            context,
                            totalCount: provider.customers.length,
                            visibleCount: customers.length,
                            isLoading: provider.isLoading,
                          ),
                          const SizedBox(height: 8),
                        ],
                        _buildCustomerToolbar(
                          context: context,
                          provider: provider,
                          isCompact: isDesktop ? false : isCompact,
                        ),
                        const SizedBox(height: 8),
                        if (isDesktop) ...<Widget>[
                          _buildDesktopDirectoryHeading(
                            context,
                            count: customers.length,
                          ),
                          const SizedBox(height: 8),
                        ],
                        Expanded(child: body),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSearchField(CustomerProvider provider) {
    return CustomerSearchField(
      controller: _searchController,
      focusNode: searchFocusNode,
      hintText: 'Search customer',
      optionsBuilder: (String query) => provider.filteredCustomers,
      onChanged: (String query) {
        setState(() => _visibleCustomerCount = _customerPageSize);
        provider.updateSearchQuery(query);
      },
      onClear: () {
        _searchController.clear();
        setState(() => _visibleCustomerCount = _customerPageSize);
        provider.updateSearchQuery('');
      },
    );
  }

  bool _canEdit(BuildContext context, {bool listen = true}) {
    return !Provider.of<LinkedDevicesProvider>(
      context,
      listen: listen,
    ).isReadOnly;
  }

  Widget _buildPremiumMobileCustomerLayout({
    required BuildContext context,
    required CustomerProvider provider,
    required List<Customer> customers,
  }) {
    final canEdit = _canEdit(context);
    final state = _buildCustomerState(provider: provider, customers: customers);
    final isLoading = provider.isLoading;

    return SingleChildScrollView(
      controller: _tableVerticalController,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      child: MobilePremiumPage(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            MobilePremiumHeader(
              icon: Icons.people_alt_outlined,
              title: 'Customers',
              subtitle: '${provider.customers.length} account${provider.customers.length == 1 ? '' : 's'}',
              trailing: isLoading ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2.2),
              ) : null,
            ),
            const SizedBox(height: 14),
            MobilePremiumPanel(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  _buildSearchField(provider),
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      if (canEdit) ...[
                        Expanded(
                          child: SizedBox(
                            height: 48,
                            child: OutlinedButton.icon(
                              onPressed: provider.isLoading
                                  ? null
                                  : () async {
                                      await provider.loadCustomers();
                                      await _loadPageNos();
                                    },
                              icon: const Icon(Icons.refresh_rounded),
                              label: const Text('Refresh'),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: SizedBox(
                            height: 48,
                            child: FilledButton.icon(
                              onPressed: _showAddCustomerDialog,
                              icon: const Icon(
                                Icons.person_add_alt_1_rounded,
                                size: 20,
                              ),
                              label: const FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  'Add Customer',
                                  maxLines: 1,
                                  softWrap: false,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            MobileSectionHeader(
              title: 'Directory',
              count: '${provider.customers.length}',
            ),
            const SizedBox(height: 10),
            if (state != null)
              MobilePremiumPanel(child: state)
            else
              _buildPremiumMobileCustomerCards(
                context: context,
                customers: customers,
                canEdit: canEdit,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildPremiumMobileCustomerCards({
    required BuildContext context,
    required List<Customer> customers,
    required bool canEdit,
  }) {
    final visibleCount = customers.length < _visibleCustomerCount
        ? customers.length
        : _visibleCustomerCount;
    final bool hasMore = visibleCount < customers.length;
    // Lazy builder instead of an eager Column so off-screen cards are not
    // materialised up front when a workspace holds many customers.
    return ListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: visibleCount + (hasMore ? 1 : 0),
      itemBuilder: (BuildContext context, int index) {
        if (index >= visibleCount) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: OutlinedButton.icon(
              onPressed: () => setState(() {
                _visibleCustomerCount += _customerPageSize;
              }),
              icon: const Icon(Icons.expand_more_rounded),
              label: Text(
                'Show ${customers.length - visibleCount < _customerPageSize ? customers.length - visibleCount : _customerPageSize} more customers',
              ),
            ),
          );
        }
        final customer = customers[index];
        return Padding(
          padding: EdgeInsets.only(
            bottom: index == visibleCount - 1 ? 12 : 10,
          ),
          child: MobilePremiumCustomerCard(
            name: customer.name,
            ledgerPageNo: _pageNoFor(customer),
            isStockLedger: customer.isStockLedger,
            onTap: () => _openLedger(customer),
            onDelete: () => _confirmDelete(customer),
            canEdit: canEdit,
          ),
        );
      },
    );
  }

  Widget _buildCustomerHero(
    BuildContext context, {
    required int totalCount,
    required int visibleCount,
    required bool isLoading,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Card(
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
        leading: CircleAvatar(
          backgroundColor: colorScheme.primaryContainer,
          foregroundColor: colorScheme.primary,
          child: const Icon(Icons.groups_2_outlined),
        ),
        title: Text(
          'Customer Directory',
          style: theme.textTheme.titleLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
        subtitle: Text(
          '$visibleCount shown from $totalCount customers',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: colorScheme.onSurfaceVariant,
          ),
        ),
        trailing: isLoading
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              )
            : null,
      ),
    );
  }

  Widget _buildCustomerToolbar({
    required BuildContext context,
    required CustomerProvider provider,
    required bool isCompact,
  }) {
    final buttons = Wrap(
      spacing: 10,
      runSpacing: 10,
      children: <Widget>[
        if (_canEdit(context)) ...[
          OutlinedButton.icon(
            onPressed: provider.isLoading
                ? null
                : () async {
                    await provider.loadCustomers();
                    await _loadPageNos();
                  },
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Refresh'),
          ),
          FilledButton.icon(
            onPressed: _showAddCustomerDialog,
            icon: const Icon(Icons.person_add_alt_1_rounded),
            label: const Text('Add Customer'),
          ),
        ],
      ],
    );

    if (isCompact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildSearchField(provider),
          const SizedBox(height: 10),
          buttons,
        ],
      );
    }

    return Row(
      children: <Widget>[
        Expanded(child: _buildSearchField(provider)),
        const SizedBox(width: 12),
        buttons,
      ],
    );
  }

  Widget _buildDesktopDirectoryHeading(
    BuildContext context, {
    required int count,
  }) {
    final colorScheme = Theme.of(context).colorScheme;

    return Row(
      children: <Widget>[
        Container(
          width: 3.5,
          height: 16,
          decoration: BoxDecoration(
            color: colorScheme.primary,
            borderRadius: BorderRadius.circular(999),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          'DIRECTORY',
          style: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w900,
                letterSpacing: 1.6,
                color: colorScheme.onSurfaceVariant,
              ),
        ),
        const SizedBox(width: 10),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
          decoration: BoxDecoration(
            color: colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '$count',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.w800,
                ),
          ),
        ),
      ],
    );
  }

  Widget? _buildCustomerState({
    required CustomerProvider provider,
    required List<Customer> customers,
  }) {
    if (provider.isLoading && provider.customers.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }

    if (provider.customers.isEmpty) {
      return AppEmptyState(
        icon: Icons.people_outline,
        title: 'No customers yet',
        message: 'Add your first customer to start managing ledgers.',
        actionLabel: _canEdit(context) ? 'Add Customer' : null,
        onAction: _canEdit(context) ? _showAddCustomerDialog : null,
      );
    }

    if (customers.isEmpty) {
      return AppEmptyState(
        icon: Icons.search_off,
        title: 'No search results',
        message: 'Try a different starting letter or clear the search filter.',
        actionLabel: 'Clear Search',
        onAction: () {
          _searchController.clear();
          provider.updateSearchQuery('');
        },
      );
    }

    return null;
  }

  Widget _buildDesktopCustomerBody({
    required BuildContext context,
    required CustomerProvider provider,
    required List<Customer> customers,
    required bool compactCards,
    required bool embedInParentScroll,
  }) {
    final state = _buildCustomerState(provider: provider, customers: customers);
    if (state != null) {
      return state;
    }

    if (compactCards) {
      return _buildCustomerCardList(
        context: context,
        customers: customers,
        embedInParentScroll: embedInParentScroll,
      );
    }

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final isCompactTable = constraints.maxWidth < 720;
        final designWidth = isCompactTable ? 700.0 : 820.0;
        final tableWidth = constraints.maxWidth < designWidth
            ? designWidth
            : constraints.maxWidth;
        final dataTextStyle = Theme.of(
          context,
        ).textTheme.bodyLarge?.copyWith(fontSize: isCompactTable ? 14 : null);
        final customerNameStyle = Theme.of(
          context,
        ).textTheme.bodyLarge?.copyWith(fontSize: isCompactTable ? 18 : null);
        final visibleCount = customers.length < _visibleCustomerCount
            ? customers.length
            : _visibleCustomerCount;

        return ScaleDownWidth(
          designWidth: designWidth,
          child: SizedBox(
            width: double.infinity,
            child: Card(
              clipBehavior: Clip.antiAlias,
              child: SizedBox(
                width: tableWidth,
                child: Scrollbar(
                  controller: _tableVerticalController,
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    controller: _tableVerticalController,
                    child: DataTable(
                      dataTextStyle: dataTextStyle,
                      horizontalMargin: isCompactTable ? 0 : 12,
                      columnSpacing: isCompactTable ? 10 : 18,
                      showCheckboxColumn: false,
                      headingRowHeight: 46,
                      dataRowMinHeight: 48,
                      dataRowMaxHeight: 54,
                      headingRowColor: WidgetStatePropertyAll<Color?>(
                        Theme.of(context).colorScheme.surfaceContainerLow,
                      ),
                      columns: <DataColumn>[
                        DataColumn(
                          columnWidth: const FractionColumnWidth(0.40),
                          label: Padding(
                            padding: EdgeInsets.only(
                              left: isCompactTable ? 0 : 12,
                            ),
                            child: Text('Customer'),
                          ),
                        ),
                        const DataColumn(
                          columnWidth: FractionColumnWidth(0.18),
                          label: Text('Ledger Page'),
                        ),
                        const DataColumn(
                          columnWidth: FractionColumnWidth(0.22),
                          label: Text('Open Ledger'),
                        ),
                        DataColumn(
                          columnWidth: const FractionColumnWidth(0.20),
                          label: Padding(
                            padding: EdgeInsets.only(
                              right: isCompactTable ? 0 : 12,
                            ),
                            child: Text('Actions'),
                          ),
                        ),
                      ],
                      rows: <DataRow>[
                        ...List<DataRow>.generate(visibleCount, (
                          int index,
                        ) {
                        final customer = customers[index];

                        return DataRow.byIndex(
                          index: index,
                          onSelectChanged: (_) => _openLedger(customer),
                          cells: <DataCell>[
                            DataCell(
                              SizedBox(
                                width: isCompactTable ? 250 : 280,
                                child: Row(
                                  children: <Widget>[
                                    Container(
                                      width: isCompactTable ? 34 : 38,
                                      height: isCompactTable ? 34 : 38,
                                      decoration: BoxDecoration(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primaryContainer,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        customer.name.isEmpty
                                            ? '?'
                                            : customer.name[0].toUpperCase(),
                                        style: TextStyle(
                                          fontFamily: 'Lato',
                                          fontSize: isCompactTable ? 14 : 15,
                                          fontWeight: FontWeight.w900,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onPrimaryContainer,
                                        ),
                                      ),
                                    ),
                                    SizedBox(width: isCompactTable ? 10 : 12),
                                    Expanded(
                                      child: Row(
                                        children: <Widget>[
                                          Flexible(
                                            child: Text(
                                              customer.name,
                                              style: customerNameStyle,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          if (customer.isStockLedger) ...[
                                            const SizedBox(width: 6),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .secondaryContainer,
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: Text(
                                                'Stock',
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .labelSmall
                                                    ?.copyWith(
                                                      color: Theme.of(
                                                        context,
                                                      ).colorScheme.secondary,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                    ),
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            DataCell(
                              Text(
                                _pageNoFor(customer).isEmpty
                                    ? '-'
                                    : _pageNoFor(customer),
                                style: const TextStyle(
                                  fontFamily: 'IBM Plex Mono',
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            DataCell(
                              TextButton.icon(
                                onPressed: () => _openLedger(customer),
                                icon: const Icon(Icons.menu_book_outlined),
                                label: const Text('View'),
                              ),
                            ),
                            DataCell(
                              _canEdit(context)
                                  ? IconButton(
                                      tooltip: 'Delete customer',
                                      onPressed: () => _confirmDelete(customer),
                                      icon: Icon(
                                        Icons.delete_outline,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .onSurfaceVariant,
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        );
                        }),
                        if (visibleCount < customers.length)
                          DataRow(
                            cells: <DataCell>[
                              DataCell(
                                TextButton.icon(
                                  onPressed: () => setState(() {
                                    _visibleCustomerCount += _customerPageSize;
                                  }),
                                  icon: const Icon(Icons.expand_more_rounded),
                                  label: Text(
                                    'Show ${customers.length - visibleCount < _customerPageSize ? customers.length - visibleCount : _customerPageSize} more customers',
                                  ),
                                ),
                              ),
                              const DataCell(SizedBox.shrink()),
                              const DataCell(SizedBox.shrink()),
                              const DataCell(SizedBox.shrink()),
                            ],
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCustomerCardList({
    required BuildContext context,
    required List<Customer> customers,
    required bool embedInParentScroll,
  }) {
    // Resolve the permission flag once instead of once per row, so a long list
    // does not register an inherited dependency for every visible card.
    final bool canEdit = _canEdit(context);
    return ListView.separated(
      controller: embedInParentScroll ? null : _tableVerticalController,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      shrinkWrap: embedInParentScroll,
      physics: embedInParentScroll
          ? const NeverScrollableScrollPhysics()
          : null,
      padding: const EdgeInsets.only(bottom: 12),
      itemBuilder: (BuildContext context, int index) {
        final customer = customers[index];

        return CustomerCompactCard(
          name: customer.name,
          ledgerPageNo: _pageNoFor(customer),
          onTap: () => _openLedger(customer),
          onDelete: () => _confirmDelete(customer),
          canEdit: canEdit,
        );
      },
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemCount: customers.length,
    );
  }
}

class _AddCustomerDialog extends StatefulWidget {
  const _AddCustomerDialog();

  @override
  State<_AddCustomerDialog> createState() => _AddCustomerDialogState();
}

class _AddCustomerDialogState extends State<_AddCustomerDialog> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _nameController = TextEditingController();

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  void _submit() {
    if (_formKey.currentState?.validate() ?? false) {
      Navigator.of(
        context,
      ).pop(_CustomerDraft(name: _nameController.text.trim()));
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('Add Customer'),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 420,
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextFormField(
                  controller: _nameController,
                  autofocus: true,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(labelText: 'Customer name'),
                  validator: (String? value) {
                    if (value == null || value.trim().isEmpty) {
                      return 'Customer name is required';
                    }
                    return null;
                  },
                  onFieldSubmitted: (_) => _submit(),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}

class _CustomerDraft {
  const _CustomerDraft({required this.name});

  final String name;
}

enum _CustomerShortcut { add, refresh }

class _CustomerIntent extends Intent {
  const _CustomerIntent(this.action);

  final _CustomerShortcut action;
}

class _ScrollIntent extends Intent {
  const _ScrollIntent(this.delta);
  final double delta;
}
