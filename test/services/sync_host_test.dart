// B1.7 one-host core battery (t_d6c43d2f core + t_e2ff3e99 tests card):
// SyncHost lease lifecycle, ported from one_host 63623c75 onto the tip
// seams. The §11 B1.7 row cites four scenario names from this file
// verbatim:
//   - startup constructs only the committed scanner
//   - applyBackend stops the occupant before starting the other and does
//     not release the lease
//   - a live service lease keeps the app host from starting a scanner
//   - a Blindbit write throws when a foreign lease is fresh
//
// What is pinned here:
//   1. start() acquires the writer lease and starts exactly the committed
//      scanner (one scan slot, B1.7);
//   2. start() stays read-only (no scanner, lease untouched) when a live
//      foreign writer holds the lease (B2.3);
//   3. applyBackend() stops the occupant before starting the other and does
//      not release the lease (soak criterion 2: a settings save must not
//      release the writer lease); a wake goes to the occupant only;
//   4. a drain that outlives drainTimeout FAILS the swap (M-a): the slot is
//      left empty, the lease stays held, no second writer is ever started
//      over a possibly-still-writing scan;
//   5. stop() is the only path that releases the lease (B2.8);
//   6. the app-host stand-down: the service writer's claim stops the
//      scanner and releases the lease so the service's acquisition retry
//      succeeds (B2.3 handoff);
//   7. the retry policy: blocked acquisitions retry with backoff per
//      LeaseAcquirePolicy and onAcquireBlocked sees every attempt; a
//      blocked service host starts no scanner;
//   8. the app-isolate gate: a live service lease keeps the app host from
//      starting a scanner (B1.7 composition);
//   9. the sync-state write path throws WriterLeaseLostException when a
//      foreign lease is fresh and refuses to advance lastscan (B2.8).
//
// ignore_for_file: unimplemented_noSuchMethod
import 'dart:async';
import 'dart:io';

import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/state_update.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:danawallet/repositories/writer_lease_repository.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/sync_engine.dart';
import 'package:danawallet/services/sync_service.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'writer_lease_test.dart' as lease_helpers
    show cleanupTempDirs, openTestDb;

const _serviceId = WriterLease.serviceWriterId;
const _appId = WriterLease.appWriterId;
const _keyNetwork = 'network';
const _keyScanSk = 'scansk';
const _keySpendKey = 'spendkey';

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

class _FakeWallet implements SpWallet {
  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RustApi implements RustLibApi {
  @override
  Stream<int> crateApiStreamCreateSyncProgressStream() =>
      const Stream<int>.empty();

  @override
  Stream<StateUpdate> crateApiStreamCreateSyncResultStream() =>
      const Stream<StateUpdate>.empty();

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
      _FakeWallet();

  @override
  Future<bool> crateApiChainCheckNetwork(
          {required String blindbitUrl, required Network network}) async =>
      true;

  @override
  Future<int> crateApiChainGetChainHeight(
          {required String blindbitUrl}) async =>
      50;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Recording SyncScanner fake: counts lifecycle calls, records a shared
/// ordered timeline ('<kind>.start' / '<kind>.stop-begin' /
/// '<kind>.stop-end' / '<kind>.wake'), and can park stop() (the drain) on a
/// completer to simulate an in-flight scan Rust refuses to interrupt.
class _RecordingScanner implements SyncScanner {
  _RecordingScanner(this.scannerKind, [this.timeline]);

  final ChainBackendKind scannerKind;
  int starts = 0;
  int wakes = 0;
  int stops = 0;

  /// Shared ordered lifecycle timeline across scanners (may be null).
  final List<String>? timeline;

  /// When set and not completed, stop() blocks on it (a drain in flight).
  Completer<void>? stopGate;

  @override
  ChainBackendKind get kind => scannerKind;

  @override
  Future<void> start() async {
    starts++;
    timeline?.add('${scannerKind.name}.start');
  }

  @override
  Future<void> stop({bool drain = true}) async {
    stops++;
    timeline?.add('${scannerKind.name}.stop-begin');
    final gate = stopGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    timeline?.add('${scannerKind.name}.stop-end');
  }

  @override
  Future<void> wake() async {
    wakes++;
    timeline?.add('${scannerKind.name}.wake');
  }
}

/// The scanners a host built, in build order (last = current occupant).
typedef _BuiltScanners = List<_RecordingScanner>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // the lease rows land in an ffi sqlite file DB (see writer_lease_test);
  // the global sqflite factory must point at ffi for any code path that
  // reaches DatabaseHelper (sqfliteFfiInit alone does NOT set it)
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  RustLib.initMock(api: _RustApi());

  tearDownAll(lease_helpers.cleanupTempDirs);

  // ONE shared in-memory prefs store for the whole suite (one_host shape):
  // the repository singletons capture their platform wrapper on FIRST use,
  // so a store swapped mid-run does NOT retarget them (e.g. WalletState
  // construction in the app-isolate-host group pins WalletRepository to
  // whatever store was live then). Every test re-seeds what it needs.
  final sharedPrefs = InMemorySharedPreferencesAsync.withData(const {});

  setUp(() async {
    SharedPreferencesAsyncPlatform.instance = sharedPrefs;
    await SharedPreferencesAsync().clear();
    await SharedPreferencesAsync().setString(_keyNetwork, 'regtest');
  });

  group('SyncHost (B1.7 one writer, one scanner)', () {
    Database? db;
    Directory? tmpDir;
    // deterministic clock, advanced explicitly by the tests
    int clockMs = 1700000000000;

    setUp(() async {
      clockMs = 1700000000000;
      db = null;
      tmpDir = null;
      // the committed backend the host reads in _occupy
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.blindbit);
    });

    Future<void> setUpDb() async {
      tmpDir = await Directory.systemTemp.createTemp('b17-host-');
      db = await lease_helpers.openTestDb();
      WriterLeaseRepository.testDatabaseOverride = () async => db!;
    }

    Future<void> seedForeignLiveLease() async {
      await WriterLeaseRepository.instance
          .write(_serviceId, clockMs - 1000); // fresh heartbeat 1 s ago
    }

    Future<(SyncHost, _BuiltScanners)> makeHost({
      WriterLease? lease,
      LeaseAcquirePolicy? acquirePolicy,
      Future<void> Function(int attempt)? onAcquireBlocked,
      Future<bool> Function()? standDownProbe,
      void Function()? onStandDown,
      Duration standDownInterval = const Duration(seconds: 5),
      Duration drainTimeout = const Duration(seconds: 10),
      List<String>? timeline,
    }) async {
      final built = <_RecordingScanner>[];
      final host = SyncHost(
        lease: lease ??
            WriterLease(
              writerId: _appId,
              nowMillis: () => clockMs,
            ),
        buildScanner: (kind, _) {
          final scanner = _RecordingScanner(kind, timeline);
          built.add(scanner);
          return scanner;
        },
        acquirePolicy: acquirePolicy,
        onAcquireBlocked: onAcquireBlocked,
        standDownProbe: standDownProbe,
        onStandDown: onStandDown,
        standDownInterval: standDownInterval,
        drainTimeout: drainTimeout,
      );
      return (host, built);
    }

    tearDown(() async {
      WriterLeaseRepository.testDatabaseOverride = null;
      await db?.close();
      if (tmpDir != null) {
        await tmpDir!.delete(recursive: true);
      }
    });

    test('startup constructs only the committed scanner', () async {
      await setUpDb();

      final (host, built) = await makeHost();
      expect(await host.start(), isTrue);
      expect(host.isRunning, isTrue);
      expect(host.scanner, isNotNull);
      expect(host.scanner!.kind, ChainBackendKind.blindbit);
      expect(built, hasLength(1),
          reason: 'B1.7: exactly one scanner — only the committed one');
      expect(built.last.starts, 1);

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the host holds the writer lease while it runs');
    });

    test('a live foreign writer holds the lease — start starts no scanner',
        () async {
      await setUpDb();
      await seedForeignLiveLease();

      final (host, built) = await makeHost();
      expect(await host.start(), isFalse,
          reason: 'B2.3: one-shot acquisition without a policy stays '
              'read-only when a live writer holds the lease');
      expect(host.isRunning, isFalse);
      expect(host.scanner, isNull);
      expect(built, isEmpty,
          reason: 'no scanner is ever built without the lease');

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _serviceId,
          reason: 'the foreign lease must not be overwritten');
    });

    test(
        'applyBackend stops the occupant before starting the other and '
        'does not release the lease', () async {
      await setUpDb();

      final timeline = <String>[];
      final (host, built) = await makeHost(timeline: timeline);
      expect(await host.start(), isTrue);
      final heartbeatAtAcquire =
          (await WriterLeaseRepository.instance.read())!.heartbeatMs;

      // park the occupant's drain: the swap must WAIT for it
      built.first.stopGate = Completer<void>();

      // the user saved a different backend
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.frigate);
      final apply = host.applyBackend();

      final end = DateTime.now().add(const Duration(seconds: 5));
      while (!timeline.contains('blindbit.stop-begin')) {
        if (DateTime.now().isAfter(end)) {
          fail('apply did not begin stopping the occupant');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(timeline.contains('frigate.start'), isFalse,
          reason: 'the next scanner must not start before stop finishes');
      expect(await WriterLeaseRepository.instance.read(), isNotNull,
          reason: 'the lease stays held while the occupant drains');

      built.first.stopGate!.complete();
      await apply;

      expect(timeline, [
        'blindbit.start',
        'blindbit.stop-begin',
        'blindbit.stop-end',
        'frigate.start',
      ]);
      expect(built, hasLength(2));
      expect(built.last.kind, ChainBackendKind.frigate,
          reason: 'the committed backend now occupies the slot');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'a backend swap keeps the writer lease (soak criterion 2)');
      expect(row.heartbeatMs, greaterThanOrEqualTo(heartbeatAtAcquire));

      await host.wake();
      expect(
          timeline.where((entry) => entry.endsWith('.wake')), ['frigate.wake'],
          reason: 'a wake goes to the occupant only');
    });

    test('a drain that outlives drainTimeout FAILS the swap (M-a)', () async {
      await setUpDb();

      final (host, built) =
          await makeHost(drainTimeout: const Duration(milliseconds: 50));
      expect(await host.start(), isTrue);
      // park the drain: the scan never honours the interrupt
      built.last.stopGate = Completer<void>();

      await expectLater(
        host.applyBackend(),
        throwsA(isA<SyncDrainTimeoutException>()),
        reason: 'M-a: a timed-out drain is a FAILED swap, never a proceed — '
            'the host must not start another writer over a scan that may '
            'still be writing',
      );
      expect(host.scanner, isNull,
          reason: 'empty-slot policy: no scanner runs after a failed swap');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the lease stays held after a failed swap');

      // unblock the parked drain so nothing dangles past the test
      built.last.stopGate!.complete();
    });

    test('stop is the only path that releases the lease', () async {
      await setUpDb();

      final (host, _) = await makeHost();
      expect(await host.start(), isTrue);
      await host.stop();

      expect(host.isRunning, isFalse);
      expect(await WriterLeaseRepository.instance.read(), isNull,
          reason: 'B2.8: graceful stop clears the lease so the next writer '
              'proceeds immediately');
    });

    test('the app host stands down when the service writer claims (B2.3)',
        () async {
      await setUpDb();

      var stoodDown = false;
      final (host, built) = await makeHost(
        standDownProbe: () async => true,
        onStandDown: () => stoodDown = true,
        standDownInterval: const Duration(milliseconds: 10),
      );
      expect(await host.start(), isTrue);

      // onStandDown fires AFTER stop() completes (lease released) — poll for
      // the callback, not for host.stoodDown (set before the stop awaits)
      final end = DateTime.now().add(const Duration(seconds: 5));
      while (!stoodDown && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(host.stoodDown, isTrue, reason: 'the service claim was observed');
      expect(stoodDown, isTrue);
      expect(host.isRunning, isFalse);
      expect(built.last.stops, 1,
          reason: 'the app scanner stopped so the service acquisition '
              'retry succeeds (B2.3 handoff)');
      expect(await WriterLeaseRepository.instance.read(), isNull,
          reason: 'the lease was released for the service writer');
    });

    test('the retry policy re-attempts a blocked acquisition with backoff',
        () async {
      await setUpDb();
      await seedForeignLiveLease();

      final attempts = <int>[];
      final (host, built) = await makeHost(
        acquirePolicy: const LeaseAcquirePolicy(
          maxAttempts: 3,
          initialDelay: Duration(milliseconds: 1),
          backoffMultiplier: 2,
          maxDelay: Duration(milliseconds: 5),
        ),
        onAcquireBlocked: (attempt) async {
          attempts.add(attempt);
        },
      );

      expect(await host.start(), isFalse,
          reason: 'the retry budget is exhausted against a live writer');
      expect(attempts, [1, 2, 3],
          reason: 'onAcquireBlocked fires after every blocked attempt — the '
              'service host uses it to mark its liveness');
      expect(host.isRunning, isFalse);
      expect(built, isEmpty,
          reason: 'a blocked service host must not start a scanner');
    });
  });

  group('app isolate host', () {
    test('a live service lease keeps the app host from starting a scanner',
        () async {
      final built = <ChainBackendKind>[];
      final service = SyncService(
        chainState: ChainState(),
        frigateState: FrigateState(),
        syncProgress: SyncProgressState.create(),
        walletState: WalletState.create(),
        debugIsAndroid: true,
        debugServiceClaimProbe: () async => true,
        debugBuildScanner: (kind, _) {
          built.add(kind);
          return _RecordingScanner(kind);
        },
      );

      await service.startInProcess();

      expect(built, isEmpty,
          reason: 'B1.7: the service is the host — the app isolate starts '
              'no scanner and stays read-only');
      expect(service.debugIsAndroid, isTrue);
      expect(service.debugAppHostRunning, isFalse);
    });
  });

  group('Blindbit writer lease', () {
    late Database db;
    late Directory tmpDir;
    var now = 1700000000000;

    setUp(() async {
      await SharedPreferencesAsync().clear();
      await SharedPreferencesAsync().setString(_keyNetwork, 'regtest');
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.blindbit);
      FlutterSecureStorage.setMockInitialValues(const {
        _keyScanSk: 'encoded-scan-key',
        _keySpendKey: 'encoded-spend-key',
      });

      tmpDir = await Directory.systemTemp.createTemp('b17-lease-');
      db = await lease_helpers.openTestDb();
      WriterLeaseRepository.testDatabaseOverride = () async => db;
      now = 1700000000000;
      await WriterLeaseRepository.instance
          .write(WriterLease.serviceWriterId, now);
    });

    tearDown(() async {
      WriterLeaseRepository.testDatabaseOverride = null;
      await db.close();
      await tmpDir.delete(recursive: true);
    });

    test('a Blindbit write throws when a foreign lease is fresh', () async {
      final engine = SyncEngine(
        writerLease: WriterLease(
          writerId: WriterLease.appWriterId,
          nowMillis: () => now,
        ),
        onSyncStarted: (_, __) {},
        onSyncComplete: (_) {},
        onStateUpdated: (_) async {},
      );

      // explicit try/catch rather than expectLater(future, throwsA): the
      // binding's future matcher reported a normal completion even though
      // trySync rethrows (verified by probe) — assert the throw directly.
      Object? caught;
      try {
        await engine.trySync();
      } on WriterLeaseLostException catch (e) {
        caught = e;
      }
      expect(caught, isA<WriterLeaseLostException>(),
          reason: 'B2.8: the sync-state write path refuses to write over a '
              'fresh foreign lease');
      expect(await WalletRepository.instance.readLastSync(), isNull,
          reason: 'the refused write must not advance lastscan');
      engine.dispose();
    });
  });
}
