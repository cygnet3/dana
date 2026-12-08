import 'package:danawallet/extensions/api_amount.dart';
import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/lib.dart';
import 'package:danawallet/repositories/database_helper.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';
import 'package:sqflite/sqflite.dart';

class OwnedOutputsRepository {
  // private constructor
  OwnedOutputsRepository._();

  // singleton
  static final instance = OwnedOutputsRepository._();

  /// test seam: when set, unit tests source the database from here instead of
  /// the DatabaseHelper singleton (which needs the asset bundle).
  @visibleForTesting
  static Future<Database> Function()? testDatabaseOverride;

  Future<Database> get _db async {
    final override = testDatabaseOverride;
    if (override != null) {
      return override();
    }
    return DatabaseHelper.instance.database;
  }

  /// reset all owned outputs
  /// note: this function is redundant in most cases, since resetting the transactions with cascade delete the owned outputs
  Future<void> reset() async {
    final db = await _db;
    await db.rawDelete('DELETE FROM owned_outputs');
  }

  /// Get total balance of unspent outputs in satoshis.
  Future<Amount> getUnspentBalance() async {
    final db = await _db;
    final result = await db.rawQuery('''
      SELECT COALESCE(SUM(o.amount_sat), 0) as total
      FROM owned_outputs o
      LEFT JOIN tx_spent_outpoints s ON s.outpoint_txid = o.txid AND s.outpoint_vout = o.vout
      WHERE s.transaction_id IS NULL
    ''');
    return Amount(field0: BigInt.from(result.first['total'] as int));
  }

  /// Get all unspent outputs for spending.
  Future<List<OwnedOutput>> getUnspentOutputs() async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT o.*
      FROM owned_outputs o
      LEFT JOIN tx_spent_outpoints s ON s.outpoint_txid = o.txid AND s.outpoint_vout = o.vout
      WHERE s.transaction_id IS NULL
    ''');

    final result = <OwnedOutput>[];
    for (final row in rows) {
      final labelbytes = row['label'] as Uint8List?;
      U8Array32? label;
      if (labelbytes != null) {
        label = U8Array32(labelbytes);
      }

      result.add(OwnedOutput(
        outpoint:
            OutPoint(txid: row['txid'] as String, vout: row['vout'] as int),
        tweak: U8Array32(row['tweak'] as Uint8List),
        amount: AmountExtension.fromDbValue(row['amount_sat']),
        script: row['script'] as Uint8List,
        label: label,
      ));
    }
    return result;
  }

  /// Get all unspent outpoints to pass to the scanner (so it can detect spends).
  Future<List<OutPoint>> getUnspentOutpoints() async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT o.txid, o.vout
      FROM owned_outputs o
      LEFT JOIN tx_spent_outpoints s ON s.outpoint_txid = o.txid AND s.outpoint_vout = o.vout
      WHERE s.transaction_id IS NULL
    ''');

    return rows
        .map((row) =>
            OutPoint(txid: row['txid'] as String, vout: row['vout'] as int))
        .toList();
  }

  /// Get amount for a specific outpoint.
  Future<int?> getOutputAmount(OutPoint outpoint) async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT amount_sat FROM owned_outputs 
      WHERE txid = ? AND vout = ?
    ''', [outpoint.txid, outpoint.vout]);

    if (rows.isEmpty) return null;
    return rows.first['amount_sat'] as int;
  }

  /// Insert a new output (during scanning).
  /// Inserts an owned output (INSERT OR FAIL on the outpoint — the B3.4
  /// dedupe: a re-delivered output inserts nothing a second time). Returns
  /// true when the row was inserted; false on ANY failure — a duplicate
  /// outpoint (dedupe, harmless) or a real state-write failure. Callers
  /// that must not confirm derived state on a failed write check the
  /// result (the graduation path); a swallowed failure used to confirm the
  /// candidate anyway and the sats stayed invisible (FK 787 regression).
  Future<bool> insertOutput({
    required OwnedOutput output,
    Logger? logger,
  }) async {
    final log = logger ?? Logger();
    final db = await _db;
    try {
      Uint8List? label;
      if (output.label != null) {
        label = Uint8List.fromList(output.label!);
      }

      final rowid = await db.rawInsert('''
        INSERT OR FAIL INTO owned_outputs (
          txid, vout, tweak, amount_sat, script, label
        ) VALUES (?, ?, ?, ?, ?, ?)
      ''', [
        output.outpoint.txid,
        output.outpoint.vout,
        Uint8List.fromList(output.tweak),
        output.amount.toSat(),
        output.script,
        label,
      ]);
      return rowid > 0;
    } catch (e) {
      if (e.toString().contains('UNIQUE constraint failed')) {
        // F-coldstart secondary (t_71c0301f): a replayed graduation
        // re-delivers an outpoint already owned — INSERT OR FAIL threw
        // UNIQUE constraint failed, which is the B3.4 dedupe doing its
        // job (exactly-once held), not a write failure. Frozen-mempool
        // payments replay on every re-subscribe, so this was E-level
        // noise on every replay. INFO, with the reason.
        log.i('insertOutput: outpoint ${output.outpoint} already owned '
            '— B3.4 dedupe (exactly-once held), not an error');
      } else {
        log.e("Failed to insert output: $e");
        log.e("Output: ${output.toString()}");
      }
      return false;
    }
  }

  /// Delete outputs above a certain blockheight (for resetToHeight).
  Future<void> deleteOutputsAboveHeight(int height) async {
    final db = await _db;
    await db.rawDelete('''
      DELETE FROM owned_outputs
      WHERE blockheight > ?
    ''', [height]);
  }
}
