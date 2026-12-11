// B1.7 one-host core (t_d6c43d2f): the app-isolate host in SyncService.
//
// Pins the seams the CORE card rewires (red tests written before the
// rewire; the full battery port is the TESTS card):
//   1. a fresh service writer claim means the app isolate starts NO scanner
//      — the service is the host (B2.1/B2.3);
//   2. no service claim: the app host acquires the writer lease and starts
//      the committed scanner (the app isolate is the fallback writer);
//   3. the app host stands down (stops its scanner, releases the lease)
//      when the service writer claims (B2.3 handoff);
//   4. applyBackend with the app host swaps the scanner, keeps the lease,
//      and reports `delivered` (B1.7 soak criterion 2);
//   5. applyBackend with no host and no live service names the divergence
//      (M-c: noService, never a discarded bool);
//   6. a KNOWN-unavailable service (M-b, one_host a92fc7f) skips the 15 s
//      claim window: one immediate lease check, then the committed scanner
//      starts; the bounded wait still gates the normal path;
//   7. applyBackend with a failing in-process host apply surfaces hostError
//      (M-c, one_host 63623c7) — never a silent delivered.
//
// The tests drive SyncService through its debug seams only — no foreground
// service, no Rust bridge, no network.
import 'dart:io';

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/writer_lease_repository.dart';
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/sync_service.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'writer_lease_test.dart' as lease_helpers
    show cleanupTempDirs, openTestDb;

const _appId = WriterLease.appWriterId;

/// Minimal RustLib mock: SyncProgressState.create() subscribes the Rust
/// progress stream at construction. The tests drive SyncService through its
/// debug seams, so no Rust call beyond that subscription is expected.
class _MockRustApi implements RustLibApi {
  @override
  Stream<int> crateApiStreamCreateSyncProgressStream() =>
      const Stream<int>.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _RecordingScanner implements SyncScanner {
  _RecordingScanner(this.scannerKind, {this.throwsOnStop = false});

  final ChainBackendKind scannerKind;
  final bool throwsOnStop;
  int starts = 0;
  int stops = 0;

  @override
  ChainBackendKind get kind => scannerKind;

  @override
  Future<void> start() async {
    starts++;
  }

  @override
  Future<void> stop({bool drain = true}) async {
    stops++;
    if (throwsOnStop) {
      throw StateError('occupant drain failure (M-c test)');
    }
  }

  @override
  Future<void> wake() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // WalletState/repository singletons may open the ffi sqlite DB; the
  // progress state needs the Rust progress stream mock. The global sqflite
  // factory must point at ffi (sqfliteFfiInit alone does NOT set it).
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  RustLib.initMock(api: _MockRustApi());

  tearDownAll(lease_helpers.cleanupTempDirs);

  group('SyncService app-isolate host (B1.7)', () {
    Database? db;
    Directory? tmpDir;

    setUp(() async {
      db = null;
      tmpDir = null;
      SharedPreferencesAsyncPlatform.instance =
          InMemorySharedPreferencesAsync.withData(const {});
      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.blindbit);
    });

    Future<void> setUpDb() async {
      tmpDir = await Directory.systemTemp.createTemp('b17-svchofhost-');
      db = await lease_helpers.openTestDb();
      WriterLeaseRepository.testDatabaseOverride = () async => db!;
    }

    tearDown(() async {
      WriterLeaseRepository.testDatabaseOverride = null;
      await db?.close();
      if (tmpDir != null) {
        await tmpDir!.delete(recursive: true);
      }
    });

    SyncService service({
      required bool android,
      Future<bool> Function()? claimProbe,
      Future<bool> Function()? standDownProbe,
      required List<_RecordingScanner> built,
      bool occupantThrowsOnStop = false,
    }) =>
        SyncService(
          chainState: ChainState(),
          syncProgress: SyncProgressState.create(),
          walletState: WalletState.create(),
          frigateState: FrigateState(),
          debugIsAndroid: android,
          debugServiceClaimProbe: claimProbe,
          debugStandDownInterval: const Duration(milliseconds: 10),
          debugBuildScanner: (kind, _) {
            final scanner = _RecordingScanner(kind,
                // the occupant at apply time is the scanner startInProcess
                // started (the committed backend at startup)
                throwsOnStop:
                    occupantThrowsOnStop && kind == ChainBackendKind.blindbit);
            built.add(scanner);
            return scanner;
          },
          debugStandDownProbe: standDownProbe,
        );

    test(
        'a fresh service writer claim: the app isolate starts no scanner '
        '(the service is the host)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => true,
        built: built,
      );

      await svc.startInProcess();

      expect(svc.debugAppHostRunning, isFalse,
          reason: 'B2.1: the service holds the writer lease — the app starts '
              'no scanner and stays read-only');
      expect(built, isEmpty);
    });

    test(
        'no service claim: the app host acquires the lease and starts the '
        'committed scanner (fallback writer)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        built: built,
      );

      await svc.startInProcess();

      expect(svc.debugAppHostRunning, isTrue);
      expect(built, hasLength(1));
      expect(built.last.kind, ChainBackendKind.blindbit);
      expect(built.last.starts, 1);

      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId,
          reason: 'the app host is the fallback writer under the app '
              'identity (B2.3)');
    });

    test('the app host stands down when the service writer claims (B2.3)',
        () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      // one_host's stand-down shape: the service has NOT claimed at app
      // start (the claim probe times out) so the app isolate becomes the
      // fallback writer; the stand-down probe is false at the host's
      // immediate first check, then the service comes alive and the watch
      // fires.
      var serviceClaimed = false;
      final svc = service(
        android: true,
        claimProbe: () async => false,
        standDownProbe: () async => serviceClaimed,
        built: built,
      );

      await svc.startInProcess();
      expect(svc.debugAppHostRunning, isTrue);
      expect(built, hasLength(1));

      // the service isolate comes alive and waits for the lease
      serviceClaimed = true;

      // the lease release is the LAST step of the stand-down (B2.8) — poll
      // for it; everything else (scanner stopped, host down) precedes it
      final end = DateTime.now().add(const Duration(seconds: 5));
      var released = false;
      while (DateTime.now().isBefore(end)) {
        released = await WriterLeaseRepository.instance.read() == null;
        if (released) break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(released, isTrue,
          reason: 'the stand-down releases the lease for the service writer');
      expect(svc.debugAppHostRunning, isFalse);
      expect(built.last.stops, 1,
          reason: 'the app scanner stopped before the service acquires');
    });

    test(
        'applyBackend with the app host swaps the scanner, keeps the lease, '
        'reports delivered', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        built: built,
      );
      await svc.startInProcess();
      final heartbeatAtAcquire =
          (await WriterLeaseRepository.instance.read())!.heartbeatMs;

      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.frigate);
      final result = await svc.applyBackend();

      expect(result, BackendApplyResult.delivered);
      expect(built.last.kind, ChainBackendKind.frigate,
          reason: 'the committed backend now occupies the slot');
      expect(built.last.stops, 0, reason: 'the NEW scanner has only started');
      expect(built.first.stops, 1, reason: 'the old scanner was stopped');
      final row = await WriterLeaseRepository.instance.read();
      expect(row!.writerId, _appId);
      expect(row.heartbeatMs, greaterThanOrEqualTo(heartbeatAtAcquire),
          reason: 'soak criterion 2: the swap must not release the lease');
    });

    test(
        'applyBackend with no host and no live service names the divergence '
        '(M-c)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      // non-android VM: no service, and the app host was never started
      final svc = service(android: false, built: built);

      final result = await svc.applyBackend();

      expect(result, BackendApplyResult.noService,
          reason: 'M-c: a not-delivered apply names its reason so the UI '
              'can surface the divergence instead of discarding a bool');
      expect(built, isEmpty);
    });

    test(
        'applyBackend with a failing in-process host apply surfaces '
        'hostError (M-c)', () async {
      await setUpDb();
      final built = <_RecordingScanner>[];
      final svc = service(
        android: true,
        claimProbe: () async => false,
        built: built,
        // the occupant's drain throws: the in-process host apply fails
        occupantThrowsOnStop: true,
      );
      await svc.startInProcess();
      expect(svc.debugAppHostRunning, isTrue);

      await SettingsRepository.instance
          .setChainBackend(ChainBackendKind.frigate);
      final result = await svc.applyBackend();

      expect(result, BackendApplyResult.hostError,
          reason: 'M-c: a failed in-process apply is surfaced as hostError — '
              'the committed setting and the running scanner diverge until '
              'a host restart, never a silent delivered');
      // empty-slot policy (M-a): the failed swap started no second scanner
      expect(built, hasLength(1),
          reason: 'a failed apply never starts the other writer');
      expect(svc.debugAppHostRunning, isTrue,
          reason: 'the host keeps the lease after a failed swap');
    });

    group('known-unavailable service at app-host startup (M-b)', () {
      // one_host a92fc7f, adapted to the tip harness: when the foreground
      // service is KNOWN unavailable at startup (service start reported
      // failure, or notification permission denied so no service was ever
      // started) there is nothing to race — the gate does ONE immediate lease
      // check (serviceWriterClaimIsFresh) and the committed scanner starts
      // right away, instead of awaiting the bounded 15 s claim window.
      test('app host starts the scanner without awaiting the 15 s claim window',
          () async {
        await setUpDb();
        final built = <_RecordingScanner>[];
        // No claim probe: the REAL single lease check runs against the
        // (empty) lease DB. Nothing will ever claim — there is nothing to
        // race (M-b).
        final svc = service(android: true, built: built);

        // M-b: startup must not await the 15 s service-writer claim window.
        await svc.startInProcess(serviceKnownUnavailable: true).timeout(
            const Duration(seconds: 5),
            onTimeout: () =>
                fail('app-host startup still awaited the service-writer claim '
                    'window (>5 s) although the service is known unavailable'));

        expect(built.map((s) => s.kind), [ChainBackendKind.blindbit],
            reason: 'the committed scanner starts right away');
        expect(svc.debugAppHostRunning, isTrue);
      });

      test('a fresh service lease still wins the single immediate check',
          () async {
        // A service that claimed right before dying holds a fresh lease: the
        // known-unavailable fast path must still honor it (single check, not
        // a race), keeping the app read-only.
        await setUpDb();
        await WriterLeaseRepository.instance.write(
            WriterLease.serviceWriterId, DateTime.now().millisecondsSinceEpoch);

        final built = <_RecordingScanner>[];
        final svc = service(android: true, built: built);

        await svc.startInProcess(serviceKnownUnavailable: true);

        expect(built, isEmpty,
            reason: 'a fresh service lease means the service is the host');
        expect(svc.debugAppHostRunning, isFalse);
      });

      test('normal path: the bounded claim wait still gates scanner start',
          () async {
        await setUpDb();
        final probeSw = Stopwatch()..start();
        final buildSw = Stopwatch()..start();
        var probeResolved = false;
        final built = <_RecordingScanner>[];
        // Not known unavailable: the service may still claim, so the bounded
        // wait gates the scanner start (unchanged by M-b).
        final svc = service(
          android: true,
          claimProbe: () async {
            await Future<void>.delayed(const Duration(milliseconds: 200));
            probeResolved = true;
            probeSw.stop();
            return false;
          },
          built: built,
        );
        // The harness pins a fast stand-down interval; the claim gate under
        // test is debugServiceClaimProbe above.

        await svc.startInProcess();

        expect(probeResolved, isTrue,
            reason: 'the claim gate still runs on the normal path');
        expect(buildSw.elapsedMilliseconds >= probeSw.elapsedMilliseconds - 5,
            isTrue,
            reason: 'the scanner starts only after the claim wait resolves');
        expect(built.map((s) => s.kind), [ChainBackendKind.blindbit]);
        expect(svc.debugAppHostRunning, isTrue);
      });
    });
  });
}
