// Frigate scanner stop leg.
//
// t_197eac90 — the backend-swap drain. The soak at 4ea91c9a showed a
// frigate→blindbit save whose drain hung past the host's 10 s bound:
// stopSubscription() awaited the confirmation monitor's electrum teardown
// BEFORE stopping the Rust-held subscription, so a wedged electrum close
// stalled the whole swap (M-a: swap failed, slot left empty), and the stale
// stop leg it eventually fired killed the newborn subscription of the NEXT
// swap 3 ms after it started.
//
// t_86680077 — pending amount persists on the main screen after a
// frigate→blindbit switch. stop() tore the subscription down but never
// dropped the pending claims, so the B4.1 line ghosted until the next app
// restart. The drop runs after the Rust stop and the bounded monitor
// teardown, while the writer lease is still held.
//
// ignore_for_file: unimplemented_noSuchMethod

import 'dart:async';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/frigate_confirmation_monitor.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/services/frigate_warning_gate.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

class _RecordingRustApi implements RustLibApi {
  /// Call-order trace across both seams (Rust stop legs and the monitor).
  final List<String> trace = [];
  int unconditionalStops = 0;
  final List<int> epochStops = [];

  /// Epochs for which the guarded stop reports "not the held instance"
  /// (stale teardown leg — the Rust guard's no-op path).
  final Set<int> staleEpochs = {};

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {
    unconditionalStops++;
    trace.add('rust-unconditional-stop');
  }

  @override
  Future<bool> crateApiWalletFrigateStopFrigateSubscriptionIfEpoch(
      {required int epoch}) async {
    epochStops.add(epoch);
    trace.add('rust-epoch-stop:$epoch');
    return !staleEpochs.contains(epoch);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Monitor whose stop() never completes — the wedged electrum close the
/// device showed during the failed frigate→blindbit swap.
class _HangingMonitor implements FrigateConfirmationMonitor {
  bool stopCalled = false;

  @override
  Future<void> stop() async {
    stopCalled = true;
    await Completer<void>().future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

const _txid =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

FrigateCandidate candidate({
  String txid = _txid,
  int vout = 0,
  int amountSat = 500000,
}) {
  return FrigateCandidate(
    txid: txid,
    vout: vout,
    tweak: Uint8List.fromList(List.filled(32, 7)),
    script: Uint8List.fromList([0x51, 0x20, 0xaa]),
    amountSat: amountSat,
    firstSeen: 1000,
    source: 'frigate-mempool',
  );
}

FrigateSubscriptionController _drainController({
  FrigateConfirmationMonitor? confirmationMonitor,
}) {
  return FrigateSubscriptionController(
    frigateState: FrigateState(),
    confirmationMonitor: confirmationMonitor ?? _HangingMonitor(),
    warningGate: FrigateWarningGate(
      getUrl: () async => null,
      isPublic: () async => false,
      isAcked: () async => true,
    ),
    stopLegTimeout: const Duration(milliseconds: 100),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  final api = _RecordingRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    Logger.level = Level.off;
  });

  late Database db;

  setUp(() async {
    api.trace.clear();
    api.unconditionalStops = 0;
    api.epochStops.clear();
    api.staleEpochs.clear();
    db = await databaseFactory.openDatabase(inMemoryDatabasePath);
    await applyMigrations(db);
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;
  });

  tearDown(() async {
    await db.close();
    FrigateCandidatesRepository.testDatabaseOverride = null;
  });

  test('stop leg: Rust subscription stops FIRST and the swap drain '
      'completes despite a wedged monitor stop (t_197eac90)', () async {
    final controller = _drainController();

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.unconditionalStops, 1,
        reason: 'the Rust-held subscription must be stopped by the stop leg '
            'itself, not left hanging behind the monitor teardown');
    expect(api.trace.first, 'rust-unconditional-stop',
        reason: 'the Rust stop must come BEFORE the monitor teardown so a '
            'wedged electrum close can never stall the swap');
  });

  test('epoch-owning controller stops through the guarded teardown and '
      'never falls back to the unconditional stop (t_f676e7eb)', () async {
    final controller = _drainController();
    controller.ownedEpochForTest = 42;

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.epochStops, [42]);
    expect(api.unconditionalStops, 0,
        reason: 'an epoch-owning controller must never use the unconditional '
            'stop — it does not own a subscription it cannot name');
  });

  test('a stale teardown leg (guard says not-held) is a no-op, never a '
      'fallback kill (t_f676e7eb)', () async {
    final controller = _drainController();
    controller.ownedEpochForTest = 42;
    api.staleEpochs.add(42);

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.epochStops, [42]);
    expect(api.unconditionalStops, 0,
        reason: 'a stale leg must be a logged no-op — falling back to the '
            'unconditional stop would kill the newborn subscription');
  });

  test('an epoch-less controller keeps the legacy unconditional stop',
      () async {
    final controller = _drainController();

    await controller.stopSubscription().timeout(const Duration(seconds: 5));

    expect(api.unconditionalStops, 1);
    expect(api.epochStops, isEmpty);
  });

  test('stop() drops the pending claims, clears the B4.1 line and fires '
      'the B2.2 ping (t_86680077)', () async {
    final repo = FrigateCandidatesRepository.instance;
    final frigateState = FrigateState();
    await repo.upsertCandidate(candidate());
    await repo.upsertCandidate(candidate(vout: 1, amountSat: 123456));
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 623456,
        reason: 'precondition: the B4.1 line renders the seeded pending set');

    var pings = 0;
    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
      onEventProcessed: () => pings++,
    );

    await controller.stop();

    expect(await repo.getPendingCandidates(), isEmpty,
        reason: 'leaving the frigate path drops its unconfirmed claims '
            '(B3.5 semantics; a re-subscribe re-pends them, B3.4 upsert)');
    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'the B4.1 line must clear on the switch teardown — no '
            'frigate event can clear it anymore, the blindbit path never '
            'touches it');
    expect(pings, 1,
        reason: 'the B2.2 ping must fire so the main isolate re-reads the '
            'dropped registry (the subscription lives in the service, B2.1)');
    expect(api.unconditionalStops, 1,
        reason: 'the Rust-held subscription is still torn down');
  });

  test('a late service snapshot cannot re-seed the cleared line '
      '(t_e1a23b52 guard pattern, t_86680077)', () async {
    final repo = FrigateCandidatesRepository.instance;
    final frigateState = FrigateState();
    await repo.upsertCandidate(candidate());
    await frigateState.refresh();
    expect(frigateState.pendingBalanceSat, 500000);

    final controller = FrigateSubscriptionController(
      frigateState: frigateState,
    );
    await controller.stop();
    expect(frigateState.pendingBalanceSat, isNull);

    // A late in-flight service ping (snapshot + registry re-read) after the
    // teardown: the snapshot carries no pending leg (t_e1a23b52) and the
    // re-read hits the dropped registry — the line must stay cleared.
    frigateState
      ..applySnapshot(const {
        'frigateBarVisible': false,
        'frigateBarProgress': null,
        'frigateUnreachable': false,
        'frigateWarningPending': false,
      })
      ..catchUpBarVisible = true;
    await frigateState.refresh();

    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'a stale snapshot must not re-seed the pending line');
  });
}
