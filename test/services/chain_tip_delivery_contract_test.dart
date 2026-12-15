// Cross-isolate chain-tip delivery contract (defect C, 2026-11-30
// clean-stack run): the fg-service isolate holds the Rust scanner and its
// FrigateEvent::Tip stream, but the main isolate's ChainState never heard
// about it — on the device the home-screen tip sat at the wallet's birthday
// checkpoint (523) for hours while the same process's scanner logged
// "Chain tip advanced from 13535 to 13536" per block.
//
// What is pinned here is the CONTRACT across the isolate boundary, at both
// ends, through the REAL handlers:
//   1. WRITER side: SynchronizationTaskHandler's frigate wiring must ship
//      every well-formed scanner Tip to the main isolate as
//      {bgKeyChainTip: <height>} (bridge messages captured the same way
//      sync_task_handler_wake_test captures sendDataToMain);
//   2. CONSUMER side: SyncService._onServiceData must apply that message to
//      ChainState — the tip advances past a stale blindbit poll without an
//      app restart — and the periodic blindbit poll must never regress the
//      displayed tip below the forwarded scanner tip;
//   3. the payload is typed: wrong-typed or non-positive heights are
//      dropped, never misinterpreted (the RefreshKind contract pattern).
//
// The wire key is the literal 'chainTip' (pinned here on purpose, mirroring
// sync_service_refresh_contract_test's wire-literal convention).
//
// ignore_for_file: unimplemented_noSuchMethod
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data' show Uint32List;
import 'dart:ui' show IsolateNameServer;

import 'package:danawallet/generated/rust/api/structs/frigate_event.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/silent_payment_code.dart';
import 'package:danawallet/generated/rust/api/structs/state_update.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/repositories/writer_lease_repository.dart';
import 'package:danawallet/services/sync_service.dart';
import 'package:danawallet/services/sync_task_handler.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

// storage keys (private constants in the repositories)
const _keyChainBackend = 'chainbackend';
const _keyNetwork = 'network';
const _keyLastSync = 'lastscan';
const _keyFrigateUrl = 'frigateurl';
const _keyScanSk = 'scansk';
const _keySpendKey = 'spendkey';

// private to flutter_foreground_task: the IsolateNameServer name
// FlutterForegroundTask.sendDataToMain sends under.
const _bridgePortName = 'flutter_foreground_task/isolateComPort';

// the wire literal for the tip key, pinned independently of the constant
const _wireChainTip = 'chainTip';

// the device signature this card fixes: blindbit poll stuck at the wallet's
// birthday checkpoint while the scanner is 13k blocks ahead
const _staleBlindbitTip = 523;
const _scannerTip = 13536;
final _tipHash = 'ab' * 32;

class _FakeScanKey implements ApiScanKey {
  @override
  String encode() => 'fake-scan-key';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;
}

class _FakeSpendKey implements ApiSpendKey {
  @override
  String encode() => 'fake-spend-key';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;
}

class _FakePaymentCode implements SilentPaymentCode {
  @override
  String encode() => 'sprt1qfakepaymentcode';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Stand-in for the Rust SpWallet opaque.
class _FakeSpWallet implements SpWallet {
  int syncCalls = 0;
  int startSubscriptionCalls = 0;

  @override
  Future<void> syncToHeight({
    required int fromHeight,
    required int toHeight,
    required String blindbitUrl,
    required BigInt dustLimit,
    required List<OutPoint> ownedOutpoints,
  }) async {
    syncCalls++;
  }

  @override
  Future<void> startFrigateSubscription(
      {required String hostUrl,
      required int startHeight,
      required List<OwnedOutput> ownedOutputs,
      Uint32List? labels}) async {
    startSubscriptionCalls++;
  }

  @override
  SilentPaymentCode getReceivingAddress() => _FakePaymentCode();

  @override
  SilentPaymentCode getChangeAddress() => _FakePaymentCode();

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Recording flutter_rust_bridge api mock: the frigate event stream is a
/// test-controlled controller so the REAL handler wiring is driven end to
/// end from a scanner-emitted Tip.
class _RecordingRustApi implements RustLibApi {
  final _FakeSpWallet wallet = _FakeSpWallet();

  final StreamController<FrigateEventDto> frigateEvents =
      StreamController<FrigateEventDto>.broadcast();

  int checkNetworkCalls = 0;
  int getChainHeightCalls = 0;
  final List<String> unexpectedApiCalls = [];

  // t_197eac90 epoch-capture seam (dsh review): start() must probe the
  // Rust epoch and the epoch-owned teardown must present it.
  int frigateEpochCalls = 0;
  int stopIfEpochCalls = 0;
  final List<int> stopIfEpochEpochs = [];

  int blindbitTip = _staleBlindbitTip;

  void reset() {
    wallet.startSubscriptionCalls = 0;
    checkNetworkCalls = 0;
    getChainHeightCalls = 0;
    frigateEpochCalls = 0;
    stopIfEpochCalls = 0;
    stopIfEpochEpochs.clear();
    unexpectedApiCalls.clear();
    blindbitTip = _staleBlindbitTip;
  }

  @override
  ApiScanKey crateApiWalletApiScanKeyDecode({required String encoded}) =>
      _FakeScanKey();

  @override
  ApiSpendKey crateApiWalletApiSpendKeyDecode({required String encoded}) =>
      _FakeSpendKey();

  @override
  SpWallet crateApiWalletSpWalletNew({
    required ApiScanKey scanKey,
    required ApiSpendKey spendKey,
    required Network network,
  }) =>
      wallet;

  @override
  Stream<StateUpdate> crateApiStreamCreateSyncResultStream() =>
      const Stream<StateUpdate>.empty();

  @override
  Stream<int> crateApiStreamCreateSyncProgressStream() =>
      const Stream<int>.empty();

  @override
  Future<bool> crateApiChainCheckNetwork(
      {required String blindbitUrl, required Network network}) async {
    checkNetworkCalls++;
    return true;
  }

  @override
  Future<int> crateApiChainGetChainHeight({required String blindbitUrl}) async {
    getChainHeightCalls++;
    return blindbitTip;
  }

  @override
  Stream<FrigateEventDto> crateApiStreamCreateFrigateEventStream() =>
      frigateEvents.stream;

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {}

  // t_197eac90 zombie-guard surface (ported to the one-host lineage): the
  // wake seam and the epoch-owning teardown leg. The fake Rust side reports
  // the subscription live once this fake wallet has (re)started it — same
  // shape as the gate-test fixture (sync_engine_backend_gate_test.dart).
  @override
  Future<bool> crateApiWalletFrigateIsFrigateSubscriptionRunning() async =>
      wallet.startSubscriptionCalls > 0;

  @override
  Future<int> crateApiWalletFrigateFrigateSubscriptionEpoch() async {
    frigateEpochCalls++;
    return 1;
  }

  @override
  Future<bool> crateApiWalletFrigateStopFrigateSubscriptionIfEpoch(
      {required int epoch}) async {
    stopIfEpochCalls++;
    stopIfEpochEpochs.add(epoch);
    return wallet.startSubscriptionCalls > 0;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    Logger().e('RustLib mock: unexpected call ${invocation.memberName} '
        '(${invocation.namedArguments} / ${invocation.positionalArguments})');
    unexpectedApiCalls.add(invocation.memberName.toString());
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final api = _RecordingRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
    sqfliteFfiInit();
  });

  late Database db;
  late Directory tmpDir;

  // bridge messages the service isolate "sent to main"; the port is created
  // fresh per test (single-subscription stream)
  final bridgeMessages = <Object>[];
  ReceivePort? bridgePort;

  bool bridgeHas(bool Function(Map<Object, Object?> message) match) =>
      bridgeMessages.any((m) => m is Map && match(m.cast()));

  /// Polls until [cond] holds; fails with [reason] after [timeout].
  Future<void> waitFor(
    bool Function() cond, {
    required String reason,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final end = DateTime.now().add(timeout);
    while (!cond()) {
      if (DateTime.now().isAfter(end)) {
        fail('$reason within ${timeout.inMilliseconds} ms');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  setUp(() async {
    api.reset();

    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData(const {
      _keyNetwork: 'regtest',
      _keyLastSync: 523,
      _keyChainBackend: 'frigate',
      _keyFrigateUrl: '127.0.0.1:59999', // nothing listens there — fine:
      // the confirmation monitor's background connect failure is out of
      // scope here; the B8.2 hard gate only needs a resolvable endpoint.
    });

    FlutterSecureStorage.setMockInitialValues(const {
      _keyScanSk: 'encoded-scan-key',
      _keySpendKey: 'encoded-spend-key',
    });

    // a unique temp FILE per test, not ':memory:': the ffi factory keys
    // single-instance ':memory:' databases per isolate (see writer_lease_test).
    tmpDir = await Directory.systemTemp.createTemp('tip-delivery-');
    db = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db');
    await db.execute('PRAGMA foreign_keys = ON');
    await applyMigrations(db);
    OwnedOutputsRepository.testDatabaseOverride = () async => db;
    TransactionsRepository.testDatabaseOverride = () async => db;
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;
    WriterLeaseRepository.testDatabaseOverride = () async => db;

    bridgeMessages.clear();
    IsolateNameServer.removePortNameMapping(_bridgePortName);
    bridgePort = ReceivePort();
    expect(
        IsolateNameServer.registerPortWithName(
            bridgePort!.sendPort, _bridgePortName),
        isTrue,
        reason: 'the bridge port must be registered so sendDataToMain is '
            'observable');
    bridgePort!.listen((message) => bridgeMessages.add(message as Object));
  });

  tearDown(() async {
    IsolateNameServer.removePortNameMapping(_bridgePortName);
    bridgePort?.close();
    bridgePort = null;
    OwnedOutputsRepository.testDatabaseOverride = null;
    TransactionsRepository.testDatabaseOverride = null;
    FrigateCandidatesRepository.testDatabaseOverride = null;
    WriterLeaseRepository.testDatabaseOverride = null;
    await db.close();
    await tmpDir.delete(recursive: true);
  });

  group('writer side: the service handler ships the scanner tip', () {
    test(
        'a scanner Tip event through the real SynchronizationTaskHandler '
        'wiring reaches the main isolate as {chainTip: <height>}', () async {
      final handler = SynchronizationTaskHandler();
      await handler.onStart(DateTime.now(), TaskStarter.developer);

      // the frigate subscription started in the service isolate (B2.1)
      await waitFor(() => api.wallet.startSubscriptionCalls >= 1,
          reason: 'the frigate subscription did not start in the handler');

      // the scanner reports a new chain tip
      api.frigateEvents
          .add(FrigateEventDto.tip(height: _scannerTip, hash: _tipHash));

      await waitFor(() => bridgeHas((m) => m[_wireChainTip] == _scannerTip),
          reason:
              'the scanner tip never reached the main isolate: the fg-service '
              'wiring must forward every well-formed Tip as {chainTip: h}');
      expect(api.unexpectedApiCalls, isEmpty);

      // graceful teardown: release the writer lease and stop the monitor's
      // timers so no pending callback writes after the db closes
      await handler.onDestroy(DateTime.now(), false);

      // t_197eac90 epoch-capture seam (dsh review): start() captured the
      // Rust epoch, and the teardown leg presented THAT epoch — if the
      // capture line were dropped the guard would degenerate to the
      // legacy unconditional stop (the kill-the-newborn bug this card
      // closes) with every other assertion still passing.
      expect(api.frigateEpochCalls, greaterThanOrEqualTo(1),
          reason: 'controller.start() must capture the Rust subscription '
              'epoch (t_f676e7eb)');
      expect(api.stopIfEpochCalls, 1);
      expect(api.stopIfEpochEpochs, [1],
          reason: 'the teardown leg must present the captured epoch, not '
              'an unconditional stop');
    });
  });

  group('consumer side: SyncService applies the forwarded tip', () {
    late ChainState chainState;
    late SyncService syncService;

    setUp(() async {
      chainState = ChainState();
      chainState.initialize(Network.regtest, 'http://blindbit.invalid');
      // the blindbit poll seeds the STALE rig signature: birthday tip 523
      expect(await chainState.connect(), isTrue);
      expect(chainState.tip, _staleBlindbitTip,
          reason: 'fixture sanity: the poll starts at the stale blindbit tip');

      syncService = SyncService(
        chainState: chainState,
        frigateState: FrigateState(),
        syncProgress: SyncProgressState.create(),
        walletState: WalletState.create(),
      );
    });

    test(
        'the forwarded tip message advances ChainState past the stale '
        'blindbit poll without a restart', () async {
      var notified = Completer<void>();
      chainState.addListener(() {
        if (!notified.isCompleted) notified.complete();
      });

      // the message the service isolate sends (writer side pins the sender)
      syncService.handleServiceData({_wireChainTip: _scannerTip});
      await notified.future.timeout(const Duration(seconds: 5),
          onTimeout: () => fail('the forwarded tip never advanced ChainState'));
      await pumpEventQueue();

      expect(chainState.tip, _scannerTip,
          reason: 'the UI tip must track the scanner tip, not the stale '
              'blindbit poll');
      expect(chainState.available, isTrue);
      expect(api.unexpectedApiCalls, isEmpty,
          reason: 'the tip delivery path must not touch the Rust bridge');
    });

    test(
        'the blindbit poll never regresses the tip below the forwarded '
        'scanner tip', () async {
      syncService.handleServiceData({_wireChainTip: _scannerTip});
      await pumpEventQueue();
      expect(chainState.tip, _scannerTip);

      // the 10 s poller tick reports the stale blindbit height again
      await chainState.updateChainTip();

      expect(chainState.tip, _scannerTip,
          reason: 'a stale poll (the rig blindbit lagging 13k blocks) must '
              'not drag the UI tip back to the birthday checkpoint');
      expect(api.getChainHeightCalls, greaterThanOrEqualTo(2),
          reason: 'fixture sanity: the poll actually ran');
    });

    test('a lower scanner tip never regresses the displayed tip', () async {
      syncService.handleServiceData({_wireChainTip: _scannerTip});
      await pumpEventQueue();

      syncService.handleServiceData({_wireChainTip: _scannerTip - 6});
      await pumpEventQueue();

      expect(chainState.tip, _scannerTip, reason: 'tip adoption is monotonic');
    });

    test(
        'malformed or wrong-typed tip payloads are dropped, never '
        'misinterpreted', () async {
      syncService.handleServiceData({_wireChainTip: _scannerTip});
      await pumpEventQueue();

      for (final bad in [true, '$_scannerTip', 0, -1, 1.5, null]) {
        syncService.handleServiceData({_wireChainTip: bad});
      }
      await pumpEventQueue();

      expect(chainState.tip, _scannerTip,
          reason: 'only a positive integer height crosses the contract');
      expect(api.unexpectedApiCalls, isEmpty);
    });
  });
}
