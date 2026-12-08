// t_e1a23b52 — ghost pending balance after wallet wipe: the B4.1
// unconfirmed line is the IN-MEMORY FrigateState.pendingBalanceSat, but the
// deletion flow (confirm_wallet_deletion.dart) reset chainState,
// walletState, settings, contacts, homeState and displayPreferences — never
// FrigateState. Owner-device repro (Pixel 10 Pro, 2026-12-03): a wallet
// holding a pending 500,000-sat frigate payment was wiped; the freshly
// created new wallet STILL rendered the 500,000 sats as pending until the
// next app restart — the new wallet's keys never match the old tx, so no
// candidate event can ever fire to refresh the line (B3.1 events are the
// only live-update trigger left after the wipe; startup refresh is the only
// other one).
//
// Pinned here against the REAL deletion path (the screen's
// onConfirmWipeWallet, driven through the real wipe button):
//   1. a seeded pending candidate renders (refresh → the pending balance);
//      the whole subscription-derived UI state (bar, banner) is dirty too;
//   2. the wipe runs; the candidate registry is emptied by
//      WalletState.reset (already pinned by wallet_reset_candidates_test);
//   3. WITHOUT any candidate event and WITHOUT an app restart, the B4.1
//      line is absent (pendingBalanceSat == null) and every
//      subscription-derived flag is cleared;
//   4. the service isolate's own FrigateState cannot re-seed the stale
//      pending value through the B2.2 ping: snapshot() carries no pending
//      leg, and the receiver's registry re-read hits the wiped registry —
//      a post-wipe ping leaves the line absent (only the bar/banner legs
//      of the snapshot land).
//
// NOTE on zones: the harness touches REAL async I/O (sqflite_ffi, prefs,
// secure storage) inside testWidgets' FakeAsync zone — every such await
// must run inside tester.runAsync, or the test never completes.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/frigate_event.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/silent_payment_code.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/screens/settings/wallet/confirm_wallet_deletion.dart';
import 'package:danawallet/services/fg_service_ping.dart';
import 'package:danawallet/services/foreground_sync_service.dart';
import 'package:danawallet/services/sync_orchestrator.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/contacts_state.dart';
import 'package:danawallet/states/display_preferences_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/home_state.dart';
import 'package:danawallet/states/permission_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../services/frigate_event_handler_test.dart' show applyMigrations;

// storage keys (private constants in the repositories)
const _keyNetwork = 'network';
const _keyLastSync = 'lastscan';
const _keyScanSk = 'scansk';
const _keySpendKey = 'spendkey';

const _txid =
    'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
const _tipHash =
    '00000000000000000000000000000000000000000000000000000000000000cc';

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

/// Stand-in for the Rust SpWallet opaque: serves fake payment codes so
/// WalletState.initialize() can populate its payment-code fields without
/// the native library.
class _FakeSpWallet implements SpWallet {
  final _FakePaymentCode receiving = _FakePaymentCode();
  final _FakePaymentCode change = _FakePaymentCode();

  @override
  SilentPaymentCode getReceivingAddress() => receiving;

  @override
  SilentPaymentCode getChangeAddress() => change;

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Recording flutter_rust_bridge api mock: the wallet fakes the wipe flow
/// needs (WalletState.initialize) plus the teardown's Rust stop, counted.
class _WipeRustApi implements RustLibApi {
  int frigateStopCalls = 0;

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {
    frigateStopCalls++;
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
      _FakeSpWallet();

  @override
  Amount crateApiStructsAmountAmountZero() => Amount(field0: BigInt.zero);

  @override
  Stream<int> crateApiStreamCreateSyncProgressStream() =>
      const Stream<int>.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Test seam: the (fake) platform has no live service, so the teardown's
/// platform stop is skipped while the Rust stop still runs.
class _NoServiceAdapter implements ForegroundServiceAdapter {
  @override
  Future<bool> isRunning() async => false;

  @override
  Future<bool> startService() async => false;

  @override
  Future<void> stopService() async {}

  @override
  Future<void> sendDataToTask(Map<String, Object?> data) async {
    // No live service: the apply wire is never exercised here.
  }
}

class _NotificationGrantedPermissionState extends PermissionState {
  @override
  bool get notificationGranted => true;
}

/// Mutable harness state — real-async setup runs inside tester.runAsync in
/// each test body (the FakeAsync zone never completes bare real I/O).
late Database db;
late Directory tmpDir;
late WalletState walletState;
late ChainState chainState;
late SyncOrchestrator orchestrator;
late ContactsState contacts;
late HomeState homeState;
late DisplayPreferencesState displayPreferences;
late FrigateState frigateState;

/// Real-async harness setup: prefs/storage/DB/wallet/states, plus the
/// pending candidate seed and the FrigateState refresh that renders it.
Future<void> prepareHarness() async {
  // ONE prefs backend for the whole file: WalletRepository and
  // SettingsRepository are singletons whose SharedPreferencesAsync wrappers
  // capture the platform instance at first construction — re-seed the data
  // instead of swapping the platform between tests.
  final prefs = SharedPreferencesAsync();
  await prefs.clear();
  await prefs.setString(_keyNetwork, 'regtest');
  await prefs.setInt(_keyLastSync, 100);

  // a MUTABLE in-memory secure-storage mock: the full wipe runs
  // WalletRepository.reset → deleteAll, which a CONST mock map (unmodifiable)
  // cannot serve — the map must be growable/mutable.
  FlutterSecureStorage.setMockInitialValues({
    _keyScanSk: 'encoded-scan-key',
    _keySpendKey: 'encoded-spend-key',
  });

  // a unique temp FILE per test (single-instance ':memory:' caveat).
  tmpDir = await Directory.systemTemp.createTemp('confirm-deletion-');
  db = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db');
  await db.execute('PRAGMA foreign_keys = ON');
  await applyMigrations(db);
  OwnedOutputsRepository.testDatabaseOverride = () async => db;
  TransactionsRepository.testDatabaseOverride = () async => db;
  FrigateCandidatesRepository.testDatabaseOverride = () async => db;

  ForegroundSyncService.serviceAdapter = _NoServiceAdapter();

  walletState = WalletState.create();
  final initialized = await walletState.initialize();
  assert(initialized, 'the seeded wallet must initialize');
  chainState = ChainState();
  orchestrator = SyncOrchestrator(
    chainState: chainState,
    frigateState: FrigateState(),
    permissionState: _NotificationGrantedPermissionState(),
    syncProgress: SyncProgressState.create(),
    walletState: walletState,
  );
  contacts = ContactsState();
  homeState = HomeState();
  displayPreferences = await DisplayPreferencesState.create();
  frigateState = FrigateState();

  await FrigateCandidatesRepository.instance.upsertCandidate(
    FrigateCandidate(
      txid: _txid,
      vout: 0,
      tweak: Uint8List.fromList(List.filled(32, 7)),
      script: Uint8List.fromList([0x51, 0x20]),
      amountSat: 500000,
      firstSeen: 1700000000000,
      source: 'frigate-mempool',
    ),
  );
  await frigateState.refresh();
}

/// Synchronous seam resets (safe in the FakeAsync zone); the real-async DB
/// close + temp-dir cleanup run inside the test body's runAsync instead.
void resetSeams() {
  ForegroundSyncService.resetServiceAdapter();
  OwnedOutputsRepository.testDatabaseOverride = null;
  TransactionsRepository.testDatabaseOverride = null;
  FrigateCandidatesRepository.testDatabaseOverride = null;
  IsolateNameServer.removePortNameMapping(fgMainPortName);
}

/// Drives the REAL deletion path through the real wipe button and waits
/// until the wipe's WalletState.reset leg has emptied the candidate
/// registry — a completion signal independent of the behavior under test
/// (the in-memory FrigateState reset).
Future<void> driveWipe(WidgetTester tester) async {
  await tester.runAsync(() async {
    await tester.tap(find.text('Wipe wallet'));
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      if (await FrigateCandidatesRepository.instance.getPendingBalance() == 0) {
        break;
      }
    }
    // settle the tail of the flow (wallet/settings/contacts/home/display
    // resets — the FrigateState reset is the LAST leg)
    await Future<void>.delayed(const Duration(milliseconds: 500));
  });
}

Widget harness() => MultiProvider(
      providers: [
        Provider<SyncOrchestrator>.value(value: orchestrator),
        ChangeNotifierProvider<WalletState>.value(value: walletState),
        ChangeNotifierProvider<ChainState>.value(value: chainState),
        ChangeNotifierProvider<ContactsState>.value(value: contacts),
        ChangeNotifierProvider<HomeState>.value(value: homeState),
        ChangeNotifierProvider<DisplayPreferencesState>.value(
            value: displayPreferences),
        ChangeNotifierProvider<FrigateState>.value(value: frigateState),
      ],
      child: const MaterialApp(home: ConfirmWalletDeletionScreen()),
    );

final _wipeApi = _WipeRustApi();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    RustLib.initMock(api: _wipeApi);
    sqfliteFfiInit();
    // the wipe's ContactsState.reset touches DatabaseHelper, which uses the
    // GLOBAL sqflite factory (the repo-level test overrides bypass it) —
    // point it at the ffi implementation.
    databaseFactory = databaseFactoryFfi;
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
  });

  tearDown(resetSeams);

  testWidgets(
      'the wipe clears the ghost B4.1 pending line without an app restart',
      (tester) async {
    await tester.runAsync(prepareHarness);
    // precondition: the pending 500000-sat candidate renders (B4.1), and
    // the subscription-derived UI state is dirty exactly as the owner's
    // device was at 11:16:24 (a live subscription mid-catch-up).
    expect(frigateState.pendingBalanceSat, 500000,
        reason: 'precondition: the pending line renders for the old wallet');
    frigateState.applyLifecycle(
        const FrigateEventDto.tip(height: 17961, hash: _tipHash));
    frigateState.markUnreachable();
    expect(frigateState.catchUpBarVisible, isTrue);
    expect(frigateState.backendUnreachable, isTrue);

    await tester.pumpWidget(harness());
    await driveWipe(tester);

    expect(
        await tester.runAsync(() async {
          return FrigateCandidatesRepository.instance.getPendingBalance();
        }),
        0,
        reason: 'the wipe must have completed (WalletState.reset emptied '
            'the registry — already pinned by wallet_reset_candidates_test)');
    expect(_wipeApi.frigateStopCalls, 1,
        reason: 'the deletion flow tears down the frigate stack '
            '(t_113b55d2 contract, unchanged)');

    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'the B4.1 line must go absent with the wipe — no app '
            'restart, no candidate event (the new wallet can never produce '
            'one for the old tx)');
    expect(frigateState.catchUpBarVisible, isFalse,
        reason: 'the subscription is torn down — no stale B4.3 bar');
    expect(frigateState.catchUpProgress, isNull);
    expect(frigateState.backendUnreachable, isFalse,
        reason: 'no stale B4.4 banner either');
    expect(frigateState.publicWarningPending, isFalse,
        reason: 'the new wallet gets its own B5.3 warning at its own '
            'subscription start — never the old wallet\'s pending flag');

    await tester.runAsync(() async {
      await db.close();
      await tmpDir.delete(recursive: true);
    });
  });

  testWidgets(
      'a post-wipe service ping cannot re-seed the ghost pending value (B2.2)',
      (tester) async {
    await tester.runAsync(prepareHarness);
    expect(frigateState.pendingBalanceSat, 500000);

    // the main-isolate receiver, registered as main.dart does at startup.
    // initCommunicationPort registers the plugin's own main port under
    // fgMainPortName — deliverToMain targets that port (same harness as
    // fg_service_ping_test's receive-side group).
    FlutterForegroundTask.initCommunicationPort();
    registerFrigatePingReceiver(frigateState);

    await tester.pumpWidget(harness());
    await driveWipe(tester);
    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'precondition for this contract: the wipe cleared the line');

    // a STALE service isolate pings after the wipe: its snapshot carries
    // the lifecycle legs but NO pending leg (snapshot() never shipped
    // pendingBalanceSat), and the receiver's registry re-read hits the
    // wiped registry — the ghost must NOT come back.
    final delivered = deliverToMain(<String, Object?>{
      'frigateRefresh': true,
      'frigateBarVisible': true,
      'frigateBarProgress': null,
      'frigateUnreachable': false,
      'frigateWarningPending': false,
    });
    expect(delivered, isTrue);

    // flush the port message + the receiver's async DB re-read
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });

    expect(frigateState.catchUpBarVisible, isTrue,
        reason: 'the ping WAS processed (the snapshot leg landed) — this '
            'assertion keeps the null-pending one honest');
    expect(frigateState.pendingBalanceSat, isNull,
        reason: 'the service isolate cannot re-introduce the stale pending '
            'value through the B2.2 ping after the wipe');

    // let the receiver's unawaited registry re-read finish BEFORE the DB
    // closes (a late refresh hitting a closed DB is a logged, caught error —
    // keep the test log clean)
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.runAsync(() async {
      await db.close();
      await tmpDir.delete(recursive: true);
    });
  });
}
