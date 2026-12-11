// Regression contract test for t_bea8a8b8 (device finding, commit
// 5cd82a88): a payment pushed to a HELD frigate subscription recorded the
// candidate (mempool-leg log + DB row) but the home screen's unconfirmed
// line never appeared live — only after an app relaunch. The live update
// rides on onEventProcessed (the fg-service wiring pings the main isolate
// with {bgKeyFrigateRefresh: true}, B2.2), which the stream listener fires
// AFTER handleEvent + refresh. Any throw in that awaited chain silently
// killed the ping for the event — and for every later event — with no
// logcat evidence (unhandled zone error, I/flutter at best).
//
// Contract pinned here (the observable, not the internals):
//   1. a healthy Unconfirmed event fires onEventProcessed exactly once and
//      the state reflects the pending candidate (the live-update path);
//   2. a stage failure AFTER the DB write (the real scenario: the candidate
//      row is committed, then refresh throws) must still fire
//      onEventProcessed — the main isolate re-reads the DB and the line
//      appears — and the error must NOT escape to the zone unhandled;
//   3. a Tip's live-tip forward fires even when a later stage fails.
import 'dart:async';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/frigate_event.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/lib.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/frigate_event_handler.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

const _txid =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

final _hash64 = 'ab' * 32;

OwnedOutput _output({int vout = 0, int amountSat = 1500}) => OwnedOutput(
      outpoint: OutPoint(txid: _txid, vout: vout),
      tweak: U8Array32(Uint8List.fromList(List.filled(32, 7))),
      amount: Amount(field0: BigInt.from(amountSat)),
      script: Uint8List.fromList([0x51, 0x20]),
    );

/// A FrigateState whose DB re-read fails — the stage-failure stand-in for
/// the real scenario (candidate committed, refresh throws).
class _ThrowingRefreshState extends FrigateState {
  @override
  Future<void> refresh() async {
    throw StateError('refresh boom (t_bea8a8b8 stage failure)');
  }
}

/// Runs [body] in a guarded zone, capturing anything that escapes the
/// event pipeline — on the fixed code nothing must escape (the pipeline
/// contains + logs stage failures itself).
Future<List<Object>> _captureZone(Future<void> Function() body) async {
  final errors = <Object>[];
  await runZonedGuarded(body, (e, st) => errors.add(e));
  return errors;
}

void main() {
  // the controller constructor builds a FrigateWarningGate, which touches
  // SettingsRepository.instance (SharedPreferencesAsync) at first access
  SharedPreferencesAsyncPlatform.instance =
      InMemorySharedPreferencesAsync.empty();
  group('FrigateSubscriptionController.processEvent — live-update ping', () {
    late Database db;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('PRAGMA foreign_keys = ON');
      await applyMigrations(db);
      FrigateCandidatesRepository.testDatabaseOverride = () async => db;
    });

    tearDown(() async {
      FrigateCandidatesRepository.testDatabaseOverride = null;
      await db.close();
    });

    FrigateEventHandler handler() => FrigateEventHandler(
          candidatesRepository: FrigateCandidatesRepository.instance,
          // deterministic first_seen for assertions
          nowMillis: () => 1700000000000,
        );

    test('1. healthy Unconfirmed event: ping fires once, state updates',
        () async {
      var pings = 0;
      final state = FrigateState();
      final controller = FrigateSubscriptionController(
        frigateState: state,
        handler: handler(),
        onEventProcessed: () => pings++,
      );

      await controller.processEvent(FrigateEventDto.unconfirmed(
        txid: _txid,
        outputs: [_output(vout: 0, amountSat: 1500)],
      ));

      expect(pings, 1);
      expect(state.pendingBalanceSat, 1500);
      final candidate = await FrigateCandidatesRepository.instance
          .getCandidate(_txid, 0);
      expect(candidate, isNotNull);
      expect(candidate!.status.name, 'pending');
    });

    test(
        '2. stage failure after the DB write: ping STILL fires, nothing '
        'escapes to the zone (t_bea8a8b8: the unconfirmed line must go '
        'live even when a pipeline stage throws)', () async {
      var pings = 0;
      final controller = FrigateSubscriptionController(
        frigateState: _ThrowingRefreshState(),
        handler: handler(),
        onEventProcessed: () => pings++,
      );

      final errors = await _captureZone(() async {
        unawaited(controller.processEvent(FrigateEventDto.unconfirmed(
          txid: _txid,
          outputs: [_output(vout: 0, amountSat: 1500)],
        )));
        // the pipeline is local async — a short real delay is enough for
        // every stage (write + throwing refresh + ping) to settle
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });

      expect(pings, 1,
          reason: 'onEventProcessed (the B2.2 live-update ping) must fire '
              'even when a stage throws AFTER the DB write — otherwise the '
              'unconfirmed line never appears live (t_bea8a8b8)');
      final row = await db.query('frigate_candidates',
          where: 'txid = ?', whereArgs: [_txid]);
      expect(row, hasLength(1),
          reason: 'the candidate write itself must not be lost');
      expect(errors, isEmpty,
          reason: 'a stage failure must be contained and logged by the '
              'pipeline, never escape unhandled (the 2026-12-01 finding was '
              'invisible in logcat for exactly this reason)');
    });

    test(
        '3. Tip: the live-tip forward fires even when a later stage fails',
        () async {
      var pings = 0;
      final tips = <int>[];
      final controller = FrigateSubscriptionController(
        frigateState: _ThrowingRefreshState(),
        handler: handler(),
        onEventProcessed: () => pings++,
        onTip: tips.add,
      );

      final errors = await _captureZone(() async {
        unawaited(controller.processEvent(FrigateEventDto.tip(
          height: 17282,
          hash: _hash64,
        )));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });

      expect(tips, [17282]);
      expect(errors, isEmpty);
    });
  });
}
