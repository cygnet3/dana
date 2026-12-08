// Wallet-reset frigate teardown (t_113b55d2).
//
// A wallet reset wipes the DB but the Rust-held frigate subscription lives
// in process-wide statics behind the fg-service isolate and SURVIVES the
// wipe. If the reset does not tear the stack down, the new wallet's
// re-subscribe-from-0 is classified as a warm wake by the B1.3 guard and
// swallowed — nothing before the pre-reset checkpoint is ever replayed while
// the wallet looks healthy (device-verified 2026-11-30, card t_113b55d2).
//
// teardownFrigateSyncStack() (lib/services/foreground_sync_service.dart) is
// the reset path's unconditional teardown. Pinned here, on the injected
// ForegroundServiceAdapter seam and a recording RustLib mock, never on log
// text:
//   1. a LIVE foreground service is stopped exactly once and the Rust-held
//      subscription stop is invoked;
//   2. with NO service live the platform stop is skipped (the isRunning
//      probe) but the Rust stop is STILL invoked — the reset must not depend
//      on the orchestrator's bookkeeping to clear the subscription static;
//   3. teardown is idempotent — a second call over a stopped stack stops
//      nothing again.
//
// ignore_for_file: unimplemented_noSuchMethod

import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/services/foreground_sync_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Recording flutter_rust_bridge api mock: serves the one call the teardown
/// makes (stopFrigateSubscription); anything else is a bug.
class _TeardownRustApi implements RustLibApi {
  int frigateStopCalls = 0;

  void reset() => frigateStopCalls = 0;

  @override
  Future<void> crateApiWalletFrigateStopFrigateSubscription() async {
    frigateStopCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Test seam: counts the platform stop requests the teardown issues.
class _CountingServiceAdapter implements ForegroundServiceAdapter {
  int stopServiceCalls = 0;

  /// Whether the (fake) platform currently has the service running.
  bool serviceLive = false;

  @override
  Future<bool> isRunning() async => serviceLive;

  @override
  Future<bool> startService() async {
    serviceLive = true;
    return true;
  }

  @override
  Future<void> stopService() async {
    stopServiceCalls++;
    serviceLive = false;
  }

  @override
  Future<void> sendDataToTask(Map<String, Object?> data) async {
    // The teardown tests never drive the apply wire; record nothing.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final api = _TeardownRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
  });

  late _CountingServiceAdapter adapter;

  setUp(() {
    api.reset();
    adapter = _CountingServiceAdapter();
    ForegroundSyncService.serviceAdapter = adapter;
  });

  tearDown(() {
    ForegroundSyncService.resetServiceAdapter();
  });

  test(
      'a live foreground service is stopped and the Rust subscription '
      'torn down', () async {
    adapter.serviceLive = true;

    await teardownFrigateSyncStack();

    expect(adapter.stopServiceCalls, 1,
        reason: 'the live service must be stopped exactly once');
    expect(adapter.serviceLive, isFalse);
    expect(api.frigateStopCalls, 1,
        reason: 'the Rust-held subscription must be stopped (t_113b55d2)');
  });

  test(
      'no live service: the platform stop is skipped but the Rust '
      'subscription is still stopped', () async {
    adapter.serviceLive = false;

    await teardownFrigateSyncStack();

    expect(adapter.stopServiceCalls, 0,
        reason: 'ForegroundSyncService.stop() probes isRunning first — '
            'nothing to stop');
    expect(api.frigateStopCalls, 1,
        reason: 'the Rust static survives the DB wipe behind a possibly '
            'still-running isolate — the stop is unconditional (t_113b55d2)');
  });

  test('teardown is idempotent', () async {
    adapter.serviceLive = true;

    await teardownFrigateSyncStack();
    await teardownFrigateSyncStack();

    expect(adapter.stopServiceCalls, 1,
        reason: 'the second teardown finds nothing running');
    expect(api.frigateStopCalls, 2,
        reason: 'the Rust stop is always invoked and harmless when idle');
  });
}
