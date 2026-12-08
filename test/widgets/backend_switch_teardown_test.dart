// t_86680077 — the backend switch teardown. When the user switches
// frigate→blindbit, the old screen stopped the frigate subscription with a
// direct app-isolate controller.stop() — which stops the RUST half only.
// The subscription lives in the foreground-service isolate (B2.1): the
// service's writer (and its phase-3 confirmation monitor's electrum leg)
// survived the switch and kept writing sync state on a blindbit backend.
//
// M-c / one-host supersedes that screen seam: the screen never stops the
// controller. It sends one applyBackend to the lease-holding host, which
// swaps scanners (and drops the pending line inside stopSubscription). A
// not-delivered apply stays on screen with the divergence message instead
// of falling back to an in-process stop.
//
// t_b4992a7d (regression vs 67b6bfe2): on the noService outcome nobody
// holds the writer lease — no host, no foreground service — so the swap's
// pending-claim drop (t_86680077 semantics) never runs and the B4.1 line
// ghosts until app restart. The screen now runs the eviction semantics
// directly on noService (WITHOUT touching any subscription or the lease).
// Live-writer outcomes (hostError/failed/timeout) keep the line: the
// lease-holding writer owns the pending claims (B2.3).

import 'dart:io';
import 'package:danawallet/repositories/database_helper.dart';
import 'dart:typed_data';

import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/screens/settings/chainbackend/chain_backend_screen.dart';
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Applies the real migration assets from the repo (same recipe as
/// test/repositories/frigate_candidates_test.dart).
Future<void> applyMigrations(Database db) async {
  final dir = Directory('assets/sql/migrations');
  final files = dir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    final sql = await f.readAsString();
    for (final stmt in splitSqlStatements(sql)) {
      await db.execute(stmt);
    }
  }
}

const _pendingTxid =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';

/// Controller stub: the screen must not touch stop() on a backend switch.
class _RecordingController extends FrigateSubscriptionController {
  _RecordingController({FrigateState? frigateState})
      : super(frigateState: frigateState ?? FrigateState());

  int stopCalls = 0;

  @override
  Future<void> stop() async {
    stopCalls++;
  }
}

/// ChainState stub: the real connect() dials the blindbit server — the
/// switch teardown decision under test sits behind it.
class _FakeChainState extends ChainState {
  @override
  Future<bool> updateBlindbitUrl(String newUrl) async => true;

  @override
  Future<bool> resetBlindbitUrl() async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  setUp(() async {
    await SharedPreferencesAsync().clear();
  });

  // dsh nit-3 (t_b4992a7d): the DB override must never leak across tests —
  // tests 1-2 run the DB-less path and would hit a stale override against a
  // closed database if an expectation between seeding and cleanup throws.
  tearDown(() {
    FrigateCandidatesRepository.testDatabaseOverride = null;
  });

  /// Wallet on frigate (the repro precondition), then switch to blindbit.
  /// With [pressSave] the save tap runs inside the caller's own runAsync
  /// (real-async DB cleanup in the screen hangs a FakeAsync pumpAndSettle,
  /// see the confirm_wallet_deletion_test zone note).
  Future<_RecordingController> saveBlindbitSwitch(
    WidgetTester tester, {
    required BackendApplyResult result,
    required void Function() onApply,
    _RecordingController? controller,
    bool pressSave = true,
  }) async {
    await SettingsRepository.instance
        .setChainBackend(ChainBackendKind.frigate);
    await SettingsRepository.instance.setFrigateUrl('frigate.lan:50002');

    final actualController = controller ?? _RecordingController();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: MultiProvider(providers: [
      Provider<FrigateSubscriptionController>.value(value: actualController),
      ChangeNotifierProvider<ChainState>.value(value: _FakeChainState()),
    ], child: ChainBackendScreen(
        probe: (url) async {},
        applyBackend: () async {
          onApply();
          return result;
        })))));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Blindbit'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'blindbit.example:8001');
    if (pressSave) {
      await tester.tap(find.text('Save backend'));
      await tester.pumpAndSettle();
    }

    return actualController;
  }

  testWidgets(
      'frigate→blindbit switch asks the host to swap and never stops the '
      'app-isolate controller (t_86680077)', (tester) async {
    var applyCalls = 0;
    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.delivered,
      onApply: () => applyCalls++,
    );

    expect(applyCalls, 1,
        reason: 'the subscription lives in the lease-holding host (B2.1) — '
            'a Rust-level stop alone leaves the service writer and its '
            'confirmation monitor alive on a blindbit backend (t_86680077)');
    expect(controller.stopCalls, 0,
        reason: 'a direct in-process stop alongside the live service writer '
            'is a two-writer violation (B2.3)');
    expect(await SettingsRepository.instance.getChainBackend(),
        ChainBackendKind.blindbit,
        reason: 'the switch itself committed — the host re-evaluation '
            'must see it and not restart frigate');
    expect(find.byType(ChainBackendScreen), findsNothing);
  });

  testWidgets(
      'frigate→blindbit switch with a not-delivered apply does not fall '
      'back to an in-process controller stop (t_86680077, M-c)',
      (tester) async {
    var applyCalls = 0;
    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.noService,
      onApply: () => applyCalls++,
    );

    expect(applyCalls, 1);
    expect(controller.stopCalls, 0,
        reason: 'the screen no longer stops the controller when the host '
            'did not take the swap — that fallback was the two-writer hole');
    expect(await SettingsRepository.instance.getChainBackend(),
        ChainBackendKind.blindbit,
        reason: 'the save is committed before the apply');
    expect(find.byType(ChainBackendScreen), findsOneWidget);
    expect(find.text(backendApplyDivergenceMessage), findsOneWidget);
  });

  testWidgets(
      'frigate→blindbit save with no service and no host drops the B4.1 '
      'pending line (t_b4992a7d — regression vs 67b6bfe2)', (tester) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    final frigateState = FrigateState();
    late Database db;
    late Directory tmpDir;

    // Real-async DB setup inside runAsync (FakeAsync zone caveat, see
    // test/screens/confirm_wallet_deletion_test.dart).
    await tester.runAsync(() async {
      tmpDir = await Directory.systemTemp.createTemp('t_b4992a7d-');
      db = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db');
      await db.execute('PRAGMA foreign_keys = ON');
      await applyMigrations(db);
      FrigateCandidatesRepository.testDatabaseOverride = () async => db;
      // Seed the ghost: one pending candidate, line live on the state.
      await FrigateCandidatesRepository.instance.upsertCandidate(
        FrigateCandidate(
          txid: _pendingTxid,
          vout: 0,
          tweak: Uint8List.fromList(List.filled(32, 7)),
          script: Uint8List.fromList([0x51, 0x20]),
          amountSat: 5000,
          firstSeen: 1700000000000,
          source: 'frigate-mempool',
        ),
      );
      await frigateState.refresh();
    });
    expect(frigateState.pendingBalanceSat, 5000,
        reason: 'the repro precondition: the B4.1 line is live before the '
            'save');

    var applyCalls = 0;
    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.noService,
      onApply: () => applyCalls++,
      controller: _RecordingController(frigateState: frigateState),
      pressSave: false,
    );

    // The save tap AND the wait for the registry drain both run in real
    // async (the screen's DB cleanup cannot progress under a FakeAsync
    // pumpAndSettle) — the drain is the completion signal, independent of
    // the UI pump.
    await tester.runAsync(() async {
      await tester.tap(find.text('Save backend'));
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        if (frigateState.pendingBalanceSat == null &&
            (await FrigateCandidatesRepository.instance
                    .getPendingCandidates())
                .isEmpty) {
          break;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(applyCalls, 1);
    expect(controller.stopCalls, 0,
        reason: 'the eviction must run WITHOUT stopping any subscription — '
            'no live writer exists on noService, but the screen must never '
            'regress to the t_86680077 pre-fix stop fallback (B2.3)');
    final pendingAfter = await tester.runAsync(() =>
        FrigateCandidatesRepository.instance.getPendingCandidates());
    expect(pendingAfter, isEmpty,
        reason: 'the t_86680077 eviction semantics must run on the '
            'no-delivery path: the registry rows cannot survive the '
            'frigate→blindbit save when nobody holds the lease');
    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'the B4.1 pending line must clear on screen — the ghost '
            'until app restart is the regression');
    expect(find.byType(ChainBackendScreen), findsOneWidget);
    expect(find.text(backendApplyDivergenceMessage), findsOneWidget,
        reason: 'the divergence message stays: the swap itself was NOT '
            'delivered, only the stale pending claims are cleared');

    await tester.runAsync(() async {
      await db.close();
      await tmpDir.delete(recursive: true);
    });
  });

  testWidgets(
      'frigate→blindbit save with a live-writer outcome keeps the pending '
      'line (t_b4992a7d — B2.3: the lease-holding writer owns the claims)',
      (tester) async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;

    final frigateState = FrigateState();
    late Database db;
    late Directory tmpDir;

    await tester.runAsync(() async {
      tmpDir = await Directory.systemTemp.createTemp('t_b4992a7d-');
      db = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db');
      await db.execute('PRAGMA foreign_keys = ON');
      await applyMigrations(db);
      FrigateCandidatesRepository.testDatabaseOverride = () async => db;
      await FrigateCandidatesRepository.instance.upsertCandidate(
        FrigateCandidate(
          txid: _pendingTxid,
          vout: 0,
          tweak: Uint8List.fromList(List.filled(32, 7)),
          script: Uint8List.fromList([0x51, 0x20]),
          amountSat: 5000,
          firstSeen: 1700000000000,
          source: 'frigate-mempool',
        ),
      );
      await frigateState.refresh();
    });

    final controller = await saveBlindbitSwitch(
      tester,
      result: BackendApplyResult.hostError,
      onApply: () {},
      controller: _RecordingController(frigateState: frigateState),
    );

    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(controller.stopCalls, 0,
        reason: 'a live-writer outcome must never regress to the '
            'pre-t_86680077 stop fallback either (B2.3)');
    final pendingAfter = await tester.runAsync(() =>
        FrigateCandidatesRepository.instance.getPendingCandidates());
    expect(pendingAfter, hasLength(1),
        reason: 'the registry must be UNTOUCHED under a live-writer '
            'outcome — the screen did not even try to evict (dsh m-2): '
            'the lease-holding writer owns the pending claims');
    expect(frigateState.pendingBalanceSat, 5000,
        reason: 'hostError means a writer may still hold the lease with a '
            'live frigate scanner — the screen must not drop ITS pending '
            'claims under it (B2.3); the divergence message tells the user '
            'to retry instead');
    expect(find.text(backendApplyDivergenceMessage), findsOneWidget);

    await tester.runAsync(() async {
      await db.close();
      await tmpDir.delete(recursive: true);
    });
  });
}
