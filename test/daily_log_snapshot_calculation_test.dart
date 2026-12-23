import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:ledger_pro/database/app_database.dart';
import 'package:ledger_pro/models/entry.dart';
import 'package:ledger_pro/models/snapshot_opening_balance.dart';
import 'package:ledger_pro/models/summary_snapshot.dart';
import 'package:ledger_pro/services/workspace_service.dart';
import 'package:ledger_pro/utils/number_format_utils.dart';

/// Regression coverage for the Daily Log snapshot accounting rules.
///
/// The pure groups verify the shared calculation; the database group verifies
/// that saving and recalculating snapshots produce the same totals for the same
/// entries, opening balance, period date policy and filters.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('computeSnapshotTotals', () {
    test('adds the starting balance to the numeric acceptance example', () {
      final totals = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(
          debit: 5141017,
          credit: 0,
        ),
        entries: const <({double debit, double credit})>[
          (debit: 1224705, credit: 0),
          (debit: 0, credit: 799140),
        ],
      );

      expect(totals.debit, 6365722);
      expect(totals.credit, 799140);
      expect(totals.balance, 5566582);
      expect(formatBalance(totals.balance), endsWith('D'));
    });

    test('reports a Credit close for a credit-heavy period', () {
      final totals = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 0, credit: 0),
        entries: const <({double debit, double credit})>[
          (debit: 200, credit: 500),
        ],
      );

      expect(totals.balance, -300);
      expect(formatBalance(totals.balance), '300 C');
    });

    test('reports a zero close for an exactly balanced period', () {
      final totals = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 300, credit: 0),
        entries: const <({double debit, double credit})>[
          (debit: 0, credit: 300),
        ],
      );

      expect(totals.balance, 0);
      expect(formatBalance(totals.balance), '0');
    });

    test('carryForward keeps only the closing balance on its own side', () {
      final debitClose = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 1000, credit: 400),
        entries: const <({double debit, double credit})>[],
      ).carryForward;
      expect(debitClose.debit, 600);
      expect(debitClose.credit, 0);

      final creditClose = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 400, credit: 1000),
        entries: const <({double debit, double credit})>[],
      ).carryForward;
      expect(creditClose.debit, 0);
      expect(creditClose.credit, 600);

      final zeroClose = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 500, credit: 500),
        entries: const <({double debit, double credit})>[],
      ).carryForward;
      expect(zeroClose.debit, 0);
      expect(zeroClose.credit, 0);
    });
  });

  group('Entry side mapping', () {
    test('non-stock entries keep their raw debit/credit sides', () {
      const entry = Entry(
        customerId: 1,
        entryDate: '2026-01-01',
        createdAt: '2026-01-01',
        pageNo: '',
        description: '',
        debit: 10,
        credit: 4,
      );

      expect(entry.debitSide(isStockLedger: false), 10);
      expect(entry.creditSide(isStockLedger: false), 4);
    });

    test('stock entries swap to match the Daily Log display sides', () {
      // Stock ledgers store buy amounts in debit and sell amounts in credit,
      // but the Daily Log displays raw credit on the debit side.
      const entry = Entry(
        customerId: 1,
        entryDate: '2026-01-01',
        createdAt: '2026-01-01',
        pageNo: '',
        description: '',
        debit: 700,
        credit: 200,
      );

      expect(entry.debitSide(isStockLedger: true), 200);
      expect(entry.creditSide(isStockLedger: true), 700);
    });
  });

  group('Daily Log snapshot calculation (database)', () {
    late AppDatabase database;

    setUp(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;

      // Run against a dedicated workspace database so this file does not
      // collide with widget_test.dart (which uses the default DB) when the
      // suite executes test files in parallel.
      SharedPreferences.setMockInitialValues(<String, Object>{
        'app_active_workspace_id': 'snapshot_calc_test',
        'app_workspaces': jsonEncode(<Map<String, String>>[
          {'id': 'default', 'name': 'Main Workspace'},
          {'id': 'snapshot_calc_test', 'name': 'Snapshot Calculation Test'},
        ]),
      });
      await WorkspaceService.instance.initialize();

      await AppDatabase.instance.close();
      final databasePath = await AppDatabase.instance.databasePath;
      final databaseFile = File(databasePath);
      if (await databaseFile.exists()) {
        await databaseFile.delete();
      }
      await AppDatabase.instance.initialize();
      database = AppDatabase.instance;
    });

    tearDown(() async {
      await AppDatabase.instance.close();
    });

    Future<Map<String, Object?>> snapshotAt(
      String savedAt,
    ) async {
      final snapshots = await database.getAllSummarySnapshots();
      return snapshots.singleWhere((row) => row['savedAt'] == savedAt);
    }

    test('first snapshot matches the numeric acceptance example', () async {
      final customerId = await database.addCustomer('Acceptance customer');
      await database.setSnapshotOpeningBalance(debit: 5141017, credit: 0);

      const savedAt = '2026-03-01T10:00:00.000';
      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-02-10T00:00:00.000',
        createdAt: '2026-02-10T00:00:00.000',
        pageNo: '1',
        description: 'Displayed debit entry',
        debit: 1224705,
        credit: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-02-11T00:00:00.000',
        createdAt: '2026-02-11T00:00:00.000',
        pageNo: '1',
        description: 'Displayed credit entry',
        debit: 0,
        credit: 799140,
      );

      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      expect(snapshot['overallDebit'], 6365722);
      expect(snapshot['overallCredit'], 799140);
      expect(SummarySnapshot.fromMap(snapshot).finalBalance, 5566582);
    });

    test('a debit opening balance is added only to the first snapshot', () async {
      final customerId = await database.addCustomer('Debit opening');
      await database.setSnapshotOpeningBalance(debit: 1000, credit: 0);

      const firstSavedAt = '2026-01-01T12:00:00.000';
      const secondSavedAt = '2026-01-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-01-01T00:00:00.000',
        createdAt: '2026-01-01T10:00:00.000',
        pageNo: '1',
        description: 'Period 1 debit',
        debit: 500,
        credit: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-01-02T00:00:00.000',
        createdAt: '2026-01-02T10:00:00.000',
        pageNo: '1',
        description: 'Period 2 debit',
        debit: 300,
        credit: 0,
      );

      await database.recalculateAllSnapshots();

      final first = await snapshotAt(firstSavedAt);
      final second = await snapshotAt(secondSavedAt);
      // Opening (1000) + period 1 (500).
      expect(first['overallDebit'], 1500);
      expect(first['overallCredit'], 0);
      // Closing D (1500) carried forward + period 2 (300); opening not re-added.
      expect(second['overallDebit'], 1800);
      expect(second['overallCredit'], 0);
    });

    test('a credit opening balance is added only to the first snapshot', () async {
      final customerId = await database.addCustomer('Credit opening');
      await database.setSnapshotOpeningBalance(debit: 0, credit: 1000);

      const firstSavedAt = '2026-02-01T12:00:00.000';
      const secondSavedAt = '2026-02-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-02-01T00:00:00.000',
        createdAt: '2026-02-01T10:00:00.000',
        pageNo: '1',
        description: 'Period 1 credit',
        debit: 0,
        credit: 500,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-02-02T00:00:00.000',
        createdAt: '2026-02-02T10:00:00.000',
        pageNo: '1',
        description: 'Period 2 credit',
        debit: 0,
        credit: 300,
      );

      await database.recalculateAllSnapshots();

      final first = await snapshotAt(firstSavedAt);
      final second = await snapshotAt(secondSavedAt);
      expect(first['overallDebit'], 0);
      expect(first['overallCredit'], 1500);
      expect(first['overallCredit'], isNot(1800));
      expect(second['overallDebit'], 0);
      expect(second['overallCredit'], 1800);
      expect(SummarySnapshot.fromMap(second).finalBalance, -1800);
    });

    test('a previous D closing balance is carried into the next debit total', () async {
      final customerId = await database.addCustomer('Carry D');
      // No ledger opening balance: this isolates carry-forward.
      const firstSavedAt = '2026-05-01T12:00:00.000';
      const secondSavedAt = '2026-05-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-05-01T00:00:00.000',
        createdAt: '2026-05-01T10:00:00.000',
        pageNo: '1',
        description: 'Period 1',
        debit: 1000,
        credit: 400,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-05-02T00:00:00.000',
        createdAt: '2026-05-02T10:00:00.000',
        pageNo: '1',
        description: 'Period 2',
        debit: 100,
        credit: 0,
      );

      await database.recalculateAllSnapshots();

      final first = await snapshotAt(firstSavedAt);
      final second = await snapshotAt(secondSavedAt);
      expect(first['overallDebit'], 1000);
      expect(first['overallCredit'], 400);
      // Only the closing D (600) carries forward, not the 1000/400 totals.
      expect(second['overallDebit'], 700);
      expect(second['overallCredit'], 0);
    });

    test('a previous C closing balance is carried into the next credit total', () async {
      final customerId = await database.addCustomer('Carry C');
      const firstSavedAt = '2026-06-01T12:00:00.000';
      const secondSavedAt = '2026-06-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-06-01T00:00:00.000',
        createdAt: '2026-06-01T10:00:00.000',
        pageNo: '1',
        description: 'Period 1',
        debit: 400,
        credit: 1000,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-06-02T00:00:00.000',
        createdAt: '2026-06-02T10:00:00.000',
        pageNo: '1',
        description: 'Period 2',
        debit: 0,
        credit: 100,
      );

      await database.recalculateAllSnapshots();

      final first = await snapshotAt(firstSavedAt);
      final second = await snapshotAt(secondSavedAt);
      expect(SummarySnapshot.fromMap(first).finalBalance, -600);
      expect(second['overallDebit'], 0);
      expect(second['overallCredit'], 700);
    });

    test('debit-heavy, credit-heavy and balanced snapshots label D/C/zero correctly', () async {
      final savedAt = '2026-07-01T12:00:00.000';

      final heavyDebit = await database.addCustomer('Heavy debit');
      final heavyCredit = await database.addCustomer('Heavy credit');
      final balanced = await database.addCustomer('Balanced');

      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: heavyDebit,
        entryDate: '2026-06-30T00:00:00.000',
        createdAt: '2026-06-30T08:00:00.000',
        pageNo: '1',
        description: 'Debit heavy',
        debit: 500,
        credit: 200,
      );
      await database.addEntry(
        customerId: heavyCredit,
        entryDate: '2026-06-30T00:00:00.000',
        createdAt: '2026-06-30T09:00:00.000',
        pageNo: '1',
        description: 'Credit heavy',
        debit: 150,
        credit: 450,
      );
      await database.addEntry(
        customerId: balanced,
        entryDate: '2026-06-30T00:00:00.000',
        createdAt: '2026-06-30T10:00:00.000',
        pageNo: '1',
        description: 'Balanced',
        debit: 250,
        credit: 250,
      );

      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      final debit = snapshot['overallDebit'] as double;
      final credit = snapshot['overallCredit'] as double;
      // Debit 500+150+250 = 900, credit 200+450+250 = 900 -> balanced overall.
      expect(debit, 900);
      expect(credit, 900);
      expect(SummarySnapshot.fromMap(snapshot).finalBalance, 0);
      expect(formatBalance(SummarySnapshot.fromMap(snapshot).finalBalance), '0');

      // Each side in isolation must still label D / C correctly.
      final debitHeavyTotals = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 0, credit: 0),
        entries: const <({double debit, double credit})>[
          (debit: 500, credit: 200),
        ],
      );
      expect(formatBalance(debitHeavyTotals.balance), '300 D');

      final creditHeavyTotals = computeSnapshotTotals(
        startingBalance: const SnapshotOpeningBalance(debit: 0, credit: 0),
        entries: const <({double debit, double credit})>[
          (debit: 150, credit: 450),
        ],
      );
      expect(formatBalance(creditHeavyTotals.balance), '300 C');
    });

    test('stock ledger totals use the same sides the Daily Log displays', () async {
      final stockCustomerId = await database.addCustomer('Stock ledger');
      await database.updateCustomerStockMode(stockCustomerId, true);

      const savedAt = '2026-08-01T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      // Stored as debit = buy amount, credit = sell amount.
      await database.addStockEntry(
        customerId: stockCustomerId,
        entryDate: '2026-07-30T00:00:00.000',
        createdAt: '2026-07-30T10:00:00.000',
        pageNo: '1',
        description: 'Stock entry',
        buyBags: '5',
        buyAmount: 700,
        sellBags: '2',
        sellAmount: 200,
      );

      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      // Daily Log shows raw credit (200) on the debit side and raw debit (700)
      // on the credit side for stock ledgers.
      expect(snapshot['overallDebit'], 200);
      expect(snapshot['overallCredit'], 700);
    });

    test('entries hidden from the Daily Log are excluded from snapshot totals', () async {
      final customerId = await database.addCustomer('Hidden entry');
      const savedAt = '2026-09-01T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      final visibleEntryId = await database.addEntry(
        customerId: customerId,
        entryDate: '2026-08-30T00:00:00.000',
        createdAt: '2026-08-30T08:00:00.000',
        pageNo: '1',
        description: 'Visible',
        debit: 100,
        credit: 0,
      );
      final hiddenEntryId = await database.addEntry(
        customerId: customerId,
        entryDate: '2026-08-30T00:00:00.000',
        createdAt: '2026-08-30T09:00:00.000',
        pageNo: '2',
        description: 'Hidden',
        debit: 900,
        credit: 0,
      );

      await database.updateEntryDailyLogVisibility(
        entryId: hiddenEntryId,
        show: false,
      );
      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      expect(snapshot['overallDebit'], 100);
      expect(snapshot['customerCount'], 1);

      await database.updateEntryDailyLogVisibility(
        entryId: visibleEntryId,
        show: false,
      );
      await database.recalculateAllSnapshots();
      expect((await snapshotAt(savedAt))['overallDebit'], 0);
    });

    test('entries from another ledger year are excluded from snapshot totals', () async {
      final activeYearCustomerId = await database.addCustomer('Active year');
      final db = await database.database;
      final otherYearCustomerId = await db.insert('customers', <String, Object?>{
        'name': 'Other year',
        'address': '',
        'phone': '',
        'ledgerYear': database.activeYear - 5,
        'isStockLedger': 0,
        'useWeight': 0,
      });
      await db.insert('entries', <String, Object?>{
        'customerId': otherYearCustomerId,
        'entryDate': '2026-10-01T00:00:00.000',
        'createdAt': '2026-10-01T00:00:00.000',
        'pageNo': '1',
        'description': 'Foreign year',
        'debit': 999,
        'credit': 0,
        'buyBags': 0,
        'sellBags': 0,
        'dailyLogPageNo': '',
        'showInDailyLog': 1,
      });

      const savedAt = '2026-10-05T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: activeYearCustomerId,
        entryDate: '2026-10-02T00:00:00.000',
        createdAt: '2026-10-02T00:00:00.000',
        pageNo: '1',
        description: 'Active year entry',
        debit: 50,
        credit: 0,
      );

      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      expect(snapshot['overallDebit'], 50);
      expect(snapshot['customerCount'], 1);
    });

    test('snapshot period membership follows createdAt, not entryDate', () async {
      final customerId = await database.addCustomer('Date policy');
      const firstSavedAt = '2026-11-01T12:00:00.000';
      const secondSavedAt = '2026-11-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      // entryDate is late but createdAt is inside period 1.
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-12-25T00:00:00.000',
        createdAt: '2026-11-01T06:00:00.000',
        pageNo: '1',
        description: 'Period 1 by createdAt',
        debit: 100,
        credit: 0,
      );
      // entryDate is early but createdAt is inside period 2.
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-01-01T00:00:00.000',
        createdAt: '2026-11-01T18:00:00.000',
        pageNo: '1',
        description: 'Period 2 by createdAt',
        debit: 50,
        credit: 0,
      );

      await database.recalculateAllSnapshots();

      final first = await snapshotAt(firstSavedAt);
      final second = await snapshotAt(secondSavedAt);
      expect(first['overallDebit'], 100);
      // Closing D (100) carried forward + period 2 (50).
      expect(second['overallDebit'], 150);
    });

    test('saving and recalculating produce identical totals', () async {
      final customerId = await database.addCustomer('Save vs recalc');
      await database.setSnapshotOpeningBalance(debit: 900, credit: 250);
      const savedAt = '2026-04-01T09:00:00.000';
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-03-20T00:00:00.000',
        createdAt: '2026-03-20T00:00:00.000',
        pageNo: '1',
        description: 'Debit',
        debit: 700,
        credit: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-03-21T00:00:00.000',
        createdAt: '2026-03-21T00:00:00.000',
        pageNo: '1',
        description: 'Credit',
        debit: 0,
        credit: 150,
      );

      // Normal save path: compute the period then persist the snapshot.
      final openingBalance =
          await database.getSnapshotOpeningBalance() ??
          const SnapshotOpeningBalance(debit: 0, credit: 0);
      final saved = await database.computeSnapshotPeriodTotals(
        startDate: null,
        endDate: savedAt,
        startingBalance: openingBalance,
      );
      await database.addSummarySnapshot(
        savedAt: savedAt,
        overallDebit: saved.totals.debit,
        overallCredit: saved.totals.credit,
        customerCount: saved.customerCount,
      );

      // Recalculation path on the identical data.
      await database.recalculateAllSnapshots();

      final snapshot = await snapshotAt(savedAt);
      expect(saved.totals.debit, 900 + 700);
      expect(saved.totals.credit, 250 + 150);
      expect(snapshot['overallDebit'], saved.totals.debit);
      expect(snapshot['overallCredit'], saved.totals.credit);
      expect(snapshot['customerCount'], saved.customerCount);
    });

    test('deleting a snapshot does not re-add the opening balance later', () async {
      final customerId = await database.addCustomer('Delete snapshot');
      await database.setSnapshotOpeningBalance(debit: 1000, credit: 0);

      const firstSavedAt = '2026-12-01T12:00:00.000';
      const secondSavedAt = '2026-12-02T12:00:00.000';
      await database.addSummarySnapshot(
        savedAt: firstSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      final secondSnapshotId = await database.addSummarySnapshot(
        savedAt: secondSavedAt,
        overallDebit: 0,
        overallCredit: 0,
        customerCount: 0,
      );
      await database.addEntry(
        customerId: customerId,
        entryDate: '2026-12-02T00:00:00.000',
        createdAt: '2026-12-02T10:00:00.000',
        pageNo: '1',
        description: 'Only entry',
        debit: 400,
        credit: 0,
      );

      // Removing the second snapshot must not move the opening balance with it.
      await database.deleteSummarySnapshot(secondSnapshotId);
      await database.recalculateAllSnapshots();

      final snapshots = await database.getAllSummarySnapshots();
      expect(snapshots, hasLength(1));
      // Remaining snapshot is now the first, so it holds the opening balance but
      // no entries (the entry belonged to the deleted later period).
      expect(snapshots.single['overallDebit'], 1000);
      expect(snapshots.single['overallCredit'], 0);
    });
  });
}
