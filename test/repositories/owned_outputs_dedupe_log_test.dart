import 'dart:typed_data';

import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/lib.dart' show U8Array32;
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_candidates_test.dart' show applyMigrations;

/// F-coldstart secondary (t_71c0301f) — a replayed graduation re-delivers an
/// outpoint already in `owned_outputs`; INSERT OR FAIL (the B3.4 dedupe)
/// throws UNIQUE constraint failed and the catch block logged it at ERROR
/// level on every re-subscribe of a frozen-mempool payment ('Failed to
/// insert output: DatabaseException(UNIQUE constraint failed:
/// owned_outputs.txid, owned_outputs.vout)', tx6 2026-12-02 16:11:41.412).
/// Exactly-once is HELD (row written once, no UI duplication) — the noise
/// is the defect: the dedupe path must log at INFO and say why, and only a
/// REAL state-write failure keeps its ERROR log.
const _txidA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Database db;
  setUp(() async {
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('PRAGMA foreign_keys = ON');
    await applyMigrations(db);
    OwnedOutputsRepository.testDatabaseOverride = () async => db;
  });

  tearDown(() async {
    OwnedOutputsRepository.testDatabaseOverride = null;
    await db.close();
  });

  OwnedOutput makeOutput({String txid = _txidA, int vout = 0}) {
    return OwnedOutput(
      outpoint: OutPoint(txid: txid, vout: vout),
      tweak: U8Array32(Uint8List.fromList(List.filled(32, 2))),
      amount: Amount(field0: BigInt.from(100000)),
      script: Uint8List.fromList([0x51, 0x20]),
    );
  }

  group(
      'F-coldstart secondary — replayed-graduation dedupe is not E-level noise',
      () {
    test(
        'a duplicate outpoint insert returns false, logs INFO dedupe, never ERROR',
        () async {
      // confirmed receipt path: transactions row first (FK), then output.
      await db.insert('transactions', {
        'txid': _txidA,
        'confirmation_height': 900,
        'confirmation_blockhash':
            '0000000000000000000000000000000000000000000000000000000000000001',
      });
      expect(
          await OwnedOutputsRepository.instance
              .insertOutput(output: makeOutput()),
          isTrue);

      final memory = MemoryOutput();
      final logger = Logger(
        output: memory,
        level: Level.trace,
        printer: PrettyPrinter(methodCount: 0, colors: false),
      );

      final inserted = await OwnedOutputsRepository.instance
          .insertOutput(output: makeOutput(), logger: logger);

      expect(inserted, isFalse, reason: 'B3.4 dedupe — exactly-once held');
      final errorEvents = memory.buffer
          .where((e) => e.level == Level.error || e.level == Level.fatal)
          .toList();
      expect(errorEvents, isEmpty,
          reason: 'a replayed graduation (frozen-mempool replay on every '
              're-subscribe) must not log at ERROR level');
      expect(
          memory.buffer.any((e) =>
              e.level == Level.info && e.origin.message.contains('dedupe')),
          isTrue,
          reason: 'the dedupe path must say why the insert was skipped');
    });

    test('a REAL failure (not dedupe) still logs at ERROR', () async {
      final memory = MemoryOutput();
      final logger = Logger(
        output: memory,
        level: Level.trace,
        printer: PrettyPrinter(methodCount: 0, colors: false),
      );

      // FK violation: owned_outputs.txid references transactions.txid —
      // inserting an output with no transactions row is a real failure.
      final inserted = await OwnedOutputsRepository.instance
          .insertOutput(output: makeOutput(txid: 'ff' * 32), logger: logger);

      expect(inserted, isFalse, reason: 'FK violation — insert must fail');
      expect(
          memory.buffer.any((e) =>
              e.level == Level.error &&
              e.origin.message.contains('Failed to insert output')),
          isTrue,
          reason: 'non-dedupe write failures keep their ERROR log');
    });
  });
}
