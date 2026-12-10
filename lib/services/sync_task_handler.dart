import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:danawallet/data/enums/sync_enums.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/services/fg_service_ping.dart';
import 'package:danawallet/services/frigate_subscription_controller.dart';
import 'package:danawallet/services/service_liveness.dart';
import 'package:danawallet/services/sync_engine.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';

final ForegroundTaskOptions synchronizationTaskOptions = ForegroundTaskOptions(
  eventAction:
      ForegroundTaskEventAction.repeat(const Duration(hours: 1).inMilliseconds),
  autoRunOnBoot: false,
  autoRunOnMyPackageReplaced: false,
  allowWakeLock: false,
  allowWifiLock: false,
);

@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(SynchronizationTaskHandler());
}

class SynchronizationTaskHandler extends TaskHandler {
  Future<void>? _initFuture;
  SyncHost? _host;
  int? _startHeight;
  int? _endHeight;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // First guard against accidental double calls
    if (_host != null) {
      Logger().e('[BG] service already started, skipping');
      return;
    }

    Logger().i('[BG] service started (starter: ${starter.name})');
    try {
      await _ensureInit();
    } catch (e) {
      Logger()
          .e('[BG] Rust library failed to initialize — stopping service: $e');
      deliverToMain({bgKeyFatalError: true});
      await FlutterForegroundTask.stopService();
      return;
    }

    _host = SyncHost(
      lease: WriterLease(writerId: WriterLease.serviceWriterId),
      buildScanner: _buildScanner,
      // Retry with backoff (review blocker B1): the acquisition attempt at
      // service start is no longer the service's only chance for its whole
      // lifetime. Unbounded — a live service never gives up its one slot;
      // when the app host observes our liveness marker it stands down and
      // releases the lease, and the next retry acquires it (B2.3 handoff).
      acquirePolicy: const LeaseAcquirePolicy(
        initialDelay: Duration(seconds: 5),
        backoffMultiplier: 2,
        maxDelay: Duration(seconds: 15),
      ),
      onAcquireBlocked: (attempt) async {
        Logger().w('[BG] writer lease held by a live writer — acquisition '
            'attempt $attempt blocked, retrying (B2.3)');
        await ServiceLiveness.mark();
      },
    );
    final acquired = await _host!.start();
    if (!acquired) {
      Logger().w('[BG] writer lease still held after the retry budget — '
          'service starts no scanner (B2.3)');
    }
  }

  SyncScanner _buildScanner(ChainBackendKind kind, WriterLease lease) {
    switch (kind) {
      case ChainBackendKind.blindbit:
        return BlindbitScanner(SyncEngine(
          logTag: 'BG',
          writerLease: lease,
          onSyncStarted: (start, end) {
            _startHeight = start;
            _endHeight = end;
            deliverToMain({
              bgKeyStartHeight: start,
              bgKeyEndHeight: end,
            });
          },
          onSyncComplete: (ok) {
            _startHeight = null;
            _endHeight = null;
            deliverToMain({bgKeyComplete: ok});
          },
          onStateUpdated: (refreshKind) async =>
              deliverToMain({bgKeyRefresh: refreshKind.wireName}),
        ));
      case ChainBackendKind.frigate:
        final serviceFrigateState = FrigateState();
        return FrigateScanner(FrigateSubscriptionController(
          frigateState: serviceFrigateState,
          writerLease: lease,
          // graduation moved satoshis into owned_outputs — the app refreshes
          // the confirmed balance from the repository. NOTE: the kind is
          // [RefreshKind.full] or the balance never repaints after a
          // phase-2/history write (lastSyncOnly skips the DB re-read).
          onGraduated: () =>
              deliverToMain({bgKeyRefresh: RefreshKind.full.wireName}),
          // every processed event may have changed the candidate registry —
          // the app re-reads it from the DB (B2.2) and applies the lifecycle
          // snapshot (bar/banner, B4.3/B4.4).
          onEventProcessed: () => deliverToMain(
              {bgKeyFrigateRefresh: true, ...serviceFrigateState.snapshot()}),
          // B4.5 (defect C): the scanner's live tip must reach the main
          // isolate's ChainState — the home screen renders from ChainState,
          // which only hears the (possibly stale) blindbit poll otherwise.
          onTip: (height) => deliverToMain({bgKeyChainTip: height}),
        ));
    }
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    Logger().i('[BG] heartbeat $timestamp');
    unawaited(_onRepeatEventAsync());
  }

  Future<void> _onRepeatEventAsync() async {
    await _ensureInit();
    await _onWake();
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    Logger().i('[BG] service destroyed (isTimeout: $isTimeout)');
    // Graceful release: the writer lease is cleared so the next writer
    // proceeds immediately (B2.8). An abrupt reclaim skips the drain and
    // leaves the lease to go stale (B2.5).
    await _host?.stop(drain: !isTimeout);
    _host = null;
    _startHeight = null;
    _endHeight = null;
  }

  @override
  void onReceiveData(Object data) {
    if (data is Map) {
      if (data[bgKeySync] == true) {
        unawaited(_onWake());
      } else if (data[bgKeyInterrupt] == true) {
        Logger().i('[BG] interrupt requested');
        SpWallet.interruptSync();
        // onSyncComplete fires naturally once interruptSync() takes effect,
        // which delivers bgKeyComplete to the main isolate and resolves its
        // completer.
      } else if (data[bgKeyApplyBackend] == true) {
        Logger().i('[BG] apply backend requested by the main isolate');
        unawaited(_applyBackend(data[bgKeyApplyBackendId] as int?));
      } else {
        Logger().e('[BG] invalid data received: $data');
      }
    } else {
      Logger().e('[BG] invalid data received: $data');
    }
  }

  /// B1.7: a saved backend reaches the lease-holding host — the service
  /// stops its current scanner (drain bounded by the host, M-a) and starts
  /// the one the freshly committed settings name, WITHOUT releasing the
  /// writer lease (soak criterion 2). applyBackend supersedes R11's
  /// requestFrigateRestart wire contract (owner ruling 2026-12-06): the
  /// swap covers both save directions and coexistence of the two commands
  /// would be an unsafe double-trigger race on the single subscription
  /// controller.
  ///
  /// t_6eac146a (F-R12b silent-success): whatever the swap does, its
  /// OUTCOME is delivered back to the main isolate
  /// ({bgKeyApplyBackendResult: bool}) — a request that was received but
  /// whose swap then failed (drain timeout, empty slot) must be surfaceable
  /// by the UI, never vanish into a log line.
  Future<void> _applyBackend(int? requestId) async {
    bool applied;
    try {
      await applyToHost();
      applied = true;
    } catch (e) {
      Logger().e('[BG] apply backend failed: $e');
      applied = false;
    }
    // Echo the request id (dsh B-1/M-4) so the main isolate can route the
    // outcome to exactly the request that sent it; deliverToMain's result
    // is observed (dsh n-1) — a dropped outcome is named, never silent.
    final sent = deliverToMain(requestId == null
        ? {bgKeyApplyBackendResult: applied}
        : {
            bgKeyApplyBackendResult: applied,
            bgKeyApplyBackendId: requestId,
          });
    if (!sent) {
      Logger().w('[BG] apply backend outcome NOT delivered to the main '
          'isolate (main-isolate port missing) — the UI will surface the '
          'divergence from its own apply timeout');
    }
  }

  /// The swap itself. Test seam: the apply-outcome wire test subclasses the
  /// handler and replaces this (no @override on the pre-fix base — there
  /// the real body runs and sends nothing, which is the pinned red).
  Future<void> applyToHost() async {
    await _ensureInit();
    _startHeight = null;
    _endHeight = null;
    final host = _host;
    if (host == null || !host.isRunning) {
      throw StateError('no running sync host to apply the backend swap to');
    }
    await host.applyBackend();
  }

  Future<void> _ensureInit() {
    // FRB forbids initializing twice (it throws "Should not initialize
    // flutter_rust_bridge twice"); skip when the entrypoint is already up
    // instead of crashing the service.
    if (RustLib.instance.initialized) {
      return Future.value();
    }
    _initFuture ??= RustLib.init();
    return _initFuture!;
  }

  Future<void> _onWake() async {
    final scanner = _host?.scanner;
    if (scanner is BlindbitScanner &&
        scanner.isSyncing &&
        _startHeight != null &&
        _endHeight != null) {
      Logger().i('[BG] sync already running, re-sending progress state');
      deliverToMain({
        bgKeyStartHeight: _startHeight,
        bgKeyEndHeight: _endHeight,
      });
      return;
    }
    Logger().i('[BG] sync triggered by main isolate');
    await _ensureInit();
    await _host?.wake();
  }
}
