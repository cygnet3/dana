// t_86680077 — the graduation leg of the backend-switch repro: the owner's
// confirmation was processed by the frigate confirmation monitor AFTER the
// subscription stopped (logcat 2026-12-07 13:56:23, twice). The monitor
// fires onChanged AFTER markConfirmed committed — but the controller never
// wired the monitor's onChanged to the refresh path, so the B4.1 line was
// never re-read after a graduation that no scanner event followed: the
// pending balance ghosted on the main screen. The wiring under test is the
// controller's monitor.onChanged -> FrigateState.refresh() + the B2.2 ping
// (onEventProcessed) — the same refresh path a scanner event gets.

import 'dart:typed_data';

import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

const _txid =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

FrigateCandidate _candidate() {
  return FrigateCandidate(
    txid: _txid,
    vout: 0,
    tweak: Uint8List.fromList(List.filled(32, 7)),
    script: Uint8List.fromList([0x51, 0x20, 0xaa]),
    amountSat: 500000,
    firstSeen: 1000,
    source: 'frigate-mempool',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUpAll(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  late Database db;
  late FrigateCandidatesRepository repo;
  late FrigateState frigateState;

  setUp(() async {
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await applyMigrations(db);
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;
    repo = FrigateCandidatesRepository.instance;
    frigateState = FrigateState();
  });

  tearDown(() {
    FrigateCandidatesRepository.testDatabaseOverride = null;
  });

  test('a monitor-side registry change refreshes the frigate state and '
      'fires the B2.2 ping — graduation clears the line even with no '
      'scanner event following (t_86680077)', () async {
    await repo.upsertCandidate(_candidate());
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 500000,
        reason: 'precondition: the B4.1 line renders the seeded candidate');

    var pings = 0;
    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
      onEventProcessed: () => pings++,
    );

    // The monitor fires onChanged AFTER markConfirmed committed (the
    // graduation path). The controller wiring under test must re-read the
    // registry and ping the main isolate — the same refresh path a scanner
    // event gets (B2.2), even when no scanner event follows (e.g. a
    // graduation landing after the subscription stopped — the owner repro).
    final onChanged = controller.confirmationMonitor.onChanged;
    expect(onChanged, isNotNull,
        reason: 'the default monitor must be wired to the registry-change '
            'refresh path (t_86680077)');
    await repo.markConfirmed(_txid, 0);
    onChanged!();
    await pumpEventQueue();

    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'graduation must clear the B4.1 line');
    expect(pings, 1, reason: 'the B2.2 ping must fire on registry changes');
  });
}
