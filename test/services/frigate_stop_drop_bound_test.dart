// frigate stop: the pending-claim drop leg must be bounded.
//
// t_f8f9860c — stopSubscription() bounds the event-stream cancel and the
// monitor teardown with stopLegTimeout (t_197eac90), but the t_86680077
// pending-claim drop (getPendingCandidates + per-candidate markDropped)
// runs unbounded in a plain try/catch-log. A wedged registry write hangs
// the whole stop — and with it the SyncHost swap drain and SyncHost.stop()
// (service shutdown, stand-down, timeout reclaim) — past every bound.
//
// The repro uses the testDatabaseOverride seam (NOT an `implements`
// double of the repository): a real FrigateCandidatesRepository whose
// database answers getPendingCandidates but whose markDropped write never
// completes. Red on the pre-fix base (stopSubscription never returns),
// green once the drop leg is wrapped in stopLegTimeout like its siblings.
//
// ignore_for_file: unimplemented_noSuchMethod

import 'dart:async';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

class _NoopRustApi implements RustLibApi {
  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A real database shape whose `update` never completes — the wedged
/// sqlite write. Reads delegate to the underlying database so
/// getPendingCandidates still answers; only the drop write hangs.
class _HangingUpdateDatabase implements Database {
  _HangingUpdateDatabase(this._real);

  final Database _real;

  @override
  Future<List<Map<String, Object?>>> query(String table,
      {bool? distinct,
      List<String>? columns,
      String? where,
      List<Object?>? whereArgs,
      String? groupBy,
      String? having,
      String? orderBy,
      int? limit,
      int? offset}) {
    return _real.query(table,
        distinct: distinct,
        columns: columns,
        where: where,
        whereArgs: whereArgs,
        groupBy: groupBy,
        having: having,
        orderBy: orderBy,
        limit: limit,
        offset: offset);
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql,
      [List<Object?>? arguments]) {
    return _real.rawQuery(sql, arguments);
  }

  @override
  Future<int> update(String table, Map<String, Object?> values,
      {String? where,
      List<Object?>? whereArgs,
      ConflictAlgorithm? conflictAlgorithm}) {
    // wedged write: never completes, never errors
    return Completer<int>().future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const _txid =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() {
    RustLib.initMock(api: _NoopRustApi());
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    Logger.level = Level.off;
  });

  late Database db;

  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await applyMigrations(db);
    // seed through the REAL database first, then swap in the wedged double:
    // reads (getPendingCandidates) delegate to the real db, writes hang.
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;
    await FrigateCandidatesRepository.instance.upsertCandidate(FrigateCandidate(
      txid: _txid,
      vout: 0,
      tweak: Uint8List.fromList(List.filled(32, 7)),
      script: Uint8List.fromList([0x51, 0x20, 0xaa]),
      amountSat: 500000,
      firstSeen: 1000,
      source: 'frigate-mempool',
    ));
    FrigateCandidatesRepository.testDatabaseOverride =
        () async => _HangingUpdateDatabase(db);
  });

  tearDown(() async {
    await db.close();
    FrigateCandidatesRepository.testDatabaseOverride = null;
  });

  test(
      'stop leg: a wedged registry write cannot stall stopSubscription '
      'past stopLegTimeout — the stop returns and the B2.2 ping still '
      'fires (t_f8f9860c)', () async {
    final frigateState = FrigateState();
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 500000,
        reason: 'precondition: the pending candidate is seeded');

    var pings = 0;
    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
      stopLegTimeout: const Duration(milliseconds: 100),
      onEventProcessed: () => pings++,
    );

    await controller.stopSubscription().timeout(const Duration(seconds: 5),
        onTimeout: () => fail('stopSubscription never returned — the '
            'unbounded pending-claim drop leg stalled the stop past 5 s '
            '(t_f8f9860c: the drain bound is defeated)'));

    expect(pings, 1,
        reason: 'the refresh + B2.2 ping still run after the drop leg '
            'detached at the bound (same shape as the t_197eac90 legs)');
  });
}
