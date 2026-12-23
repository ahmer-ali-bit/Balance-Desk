import 'snapshot_opening_balance.dart';

class SummarySnapshot {
  const SummarySnapshot({
    this.id,
    required this.savedAt,
    required this.overallDebit,
    required this.overallCredit,
    required this.customerCount,
    this.dailyLogPageNo = '',
  });

  final int? id;
  final String savedAt;
  final double overallDebit;
  final double overallCredit;
  final int customerCount;
  final String dailyLogPageNo;

  double get finalBalance => overallDebit - overallCredit;

  factory SummarySnapshot.fromMap(Map<String, Object?> map) {
    return SummarySnapshot(
      id: map['id'] as int?,
      savedAt: map['savedAt'] as String,
      overallDebit: (map['overallDebit'] as num).toDouble(),
      overallCredit: (map['overallCredit'] as num).toDouble(),
      customerCount: map['customerCount'] as int,
      dailyLogPageNo: map['dailyLogPageNo'] as String? ?? '',
    );
  }

  Map<String, Object?> toMap() {
    return <String, Object?>{
      'id': id,
      'savedAt': savedAt,
      'overallDebit': overallDebit,
      'overallCredit': overallCredit,
      'customerCount': customerCount,
      'dailyLogPageNo': dailyLogPageNo,
    };
  }
}

/// A single Daily Log snapshot period's debit/credit totals.
///
/// [debit] and [credit] are the period's totals *including* its starting
/// balance, i.e. the ledger opening balance for the first snapshot or the
/// immediately previous snapshot's closing balance for later snapshots.
class SnapshotTotals {
  const SnapshotTotals({required this.debit, required this.credit});

  final double debit;
  final double credit;

  /// Signed close: positive is a Debit (D) balance, negative a Credit (C).
  double get balance => debit - credit;

  /// The closing balance shaped as an opening balance, used to carry the
  /// remaining balance forward into the next snapshot. Only the closing
  /// balance is carried forward, never the period's full debit/credit totals.
  SnapshotOpeningBalance get carryForward {
    if (balance > 0) {
      return SnapshotOpeningBalance(debit: balance, credit: 0);
    }
    if (balance < 0) {
      return SnapshotOpeningBalance(debit: 0, credit: balance.abs());
    }
    return const SnapshotOpeningBalance(debit: 0, credit: 0);
  }
}

/// Totals one snapshot period: its [startingBalance] plus every eligible entry
/// (each already mapped to the Daily Log debit/credit sides).
///
/// Shared by the normal snapshot-save path and the recalculation path so both
/// always produce identical totals for the same data.
SnapshotTotals computeSnapshotTotals({
  required SnapshotOpeningBalance startingBalance,
  required Iterable<({double debit, double credit})> entries,
}) {
  var debit = startingBalance.debit;
  var credit = startingBalance.credit;
  for (final entry in entries) {
    debit += entry.debit;
    credit += entry.credit;
  }
  return SnapshotTotals(debit: debit, credit: credit);
}
