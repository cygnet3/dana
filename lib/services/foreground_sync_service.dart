import 'dart:async';
import 'dart:io';

import 'package:danawallet/constants.dart';
import 'package:danawallet/generated/rust/api/wallet/frigate.dart'
    as frigate_api;
import 'package:danawallet/services/backend_apply_result.dart';
import 'package:danawallet/services/sync_task_handler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// Outcome of a wallet start request against the platform foreground
/// service (B2.1): a live service is re-attached, never started twice.
enum ForegroundServiceStart { started, attached, failed }

/// Seam between the wallet and the platform foreground-service plugin.
/// The default adapter talks to flutter_foreground_task; unit tests
/// inject a counting fake via [ForegroundSyncService.serviceAdapter]
/// (see test/services/foreground_service_lifecycle_test.dart).
abstract interface class ForegroundServiceAdapter {
  /// Whether the foreground service is currently running.
  Future<bool> isRunning();

  /// Starts the service with the wallet's sync notification.
  /// Returns true when the service ends up running.
  Future<bool> startService();

  /// Stops the service. Only called after a live [isRunning] probe.
  Future<void> stopService();

  /// Sends a wire command to the task handler (e.g. bgKeyApplyBackend).
  Future<void> sendDataToTask(Map<String, Object?> data);
}

class _PluginForegroundServiceAdapter implements ForegroundServiceAdapter {
  const _PluginForegroundServiceAdapter();

  @override
  Future<bool> isRunning() => FlutterForegroundTask.isRunningService;

  @override
  Future<bool> startService() async {
    final appInfo = await PackageInfo.fromPlatform();

    final result = await FlutterForegroundTask.startService(
      serviceId: 1000,
      notificationTitle: appInfo.appName,
      notificationText: ForegroundSyncService._foregroundNotificationText,
      callback: startCallback,
    );

    if (result is ServiceRequestFailure) {
      Logger().w(
        'Failed to start Android foreground service: ${result.error}',
      );
    }

    return result is ServiceRequestSuccess;
  }

  @override
  Future<void> stopService() => FlutterForegroundTask.stopService();

  @override
  Future<void> sendDataToTask(Map<String, Object?> data) async {
    FlutterForegroundTask.sendDataToTask(data);
  }
}

class ForegroundSyncService {
  static const String _notificationChannelId = 'dana_sync';
  static const String _notificationChannelName = 'Dana background sync';
  static const String _notificationChannelDescription =
      'Keeps your wallet up to date in the background';
  static const String _foregroundNotificationText =
      'Keeping your wallet up to date';

  static ForegroundServiceAdapter _adapter =
      const _PluginForegroundServiceAdapter();

  /// Test seam: replace the platform adapter with a counting fake so
  /// lifecycle calls (started/attached) can be asserted without a device.
  @visibleForTesting
  static set serviceAdapter(ForegroundServiceAdapter adapter) =>
      _adapter = adapter;

  @visibleForTesting
  static void resetServiceAdapter() {
    _adapter = const _PluginForegroundServiceAdapter();
    // dsh M-3: the apply-outcome waiters belong to the replaced adapter's
    // service — a reset must not leak them across suites.
    _pendingApplyOutcomes.clear();
  }

  /// Call once at app startup, before runApp().
  static void initialize() {
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: _notificationChannelId,
        channelName: _notificationChannelName,
        channelDescription: _notificationChannelDescription,
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(),
      foregroundTaskOptions: synchronizationTaskOptions,
    );
  }

  /// Start the foreground service. Safe to call even if already running:
  /// a live service is re-attached ([ForegroundServiceStart.attached]),
  /// never started a second time. Does not block startup — await this
  /// fire-and-forget with unawaited().
  static Future<ForegroundServiceStart> start() async {
    if (await _adapter.isRunning()) {
      Logger().i('Android foreground service already running — re-attaching');
      return ForegroundServiceStart.attached;
    }

    final started = await _adapter.startService();

    if (started) {
      Logger().i('Android foreground service started');
      return ForegroundServiceStart.started;
    }

    return ForegroundServiceStart.failed;
  }

  static Future<void> stop() async {
    if (!await _adapter.isRunning()) return;
    await _adapter.stopService();
    Logger().i('Android foreground service stopped');
  }

  /// Ask the live foreground service to apply the committed backend.
  /// The service host stops its current scanner and starts the one the
  /// settings now name. Returns [BackendApplyResult.delivered] only once
  /// the service CONFIRMED the swap completed (t_6eac146a: the outcome
  /// travels back over bgKeyApplyBackendResult and is awaited here — a
  /// request that was received but whose swap failed returns
  /// [BackendApplyResult.failed], never a silent success). A not-delivered
  /// result names the reason (M-c: the caller surfaces the divergence,
  /// never silently drops it). Supersedes R11's requestFrigateRestart
  /// (owner ruling 2026-12-06): the swap covers both save directions, and
  /// a blindbit save now reaches the service too.
  static Future<BackendApplyResult> requestApplyBackend() async {
    if (!(debugIsAndroidOverride || Platform.isAndroid)) {
      return BackendApplyResult.noService;
    }
    if (!await _adapter.isRunning()) {
      return BackendApplyResult.noService;
    }
    _ensureApplyOutcomeCallback();
    final id = _nextApplyRequestId++;
    final outcome = Completer<bool>();
    _pendingApplyOutcomes[id] = outcome;
    // dsh m-3: the isRunning probe above narrows but cannot close the
    // window of a service dying between probe and send; a send-side drop
    // is absorbed by the outcome wait below and surfaces as failed.
    await _adapter
        .sendDataToTask({bgKeyApplyBackend: true, bgKeyApplyBackendId: id});
    final applied =
        await outcome.future.timeout(applyOutcomeWait, onTimeout: () {
      _pendingApplyOutcomes.remove(id);
      return false;
    });
    if (applied) {
      Logger().i('applyBackend outcome from the service: swap applied');
    } else {
      Logger().w('applyBackend outcome from the service: swap FAILED');
    }
    return applied ? BackendApplyResult.delivered : BackendApplyResult.failed;
  }

  /// Requests awaiting the service's swap outcome, keyed by request id
  /// (dsh B-1: overlapping applies each get their own completer — a newer
  /// request can neither clobber an older one nor inherit its outcome, and
  /// a stale message can never misroute).
  static final Map<int, Completer<bool>> _pendingApplyOutcomes = {};
  static int _nextApplyRequestId = 0;
  static bool _applyOutcomeCallbackRegistered = false;

  /// How long the request waits for the service's swap outcome before it
  /// gives up and reports [BackendApplyResult.failed]. Generous relative
  /// to the host's 10 s drain timeout (M-a) so an honest slow swap is
  /// never misreported; the screen's default apply timeout (20 s, dsh
  /// M-1) is the LOOSER bound, so this backstop fires first on a wedged
  /// apply. Test seam: shorten it.
  @visibleForTesting
  static Duration applyOutcomeWait = const Duration(seconds: 15);

  /// Test seam: forces the Android foreground-service path off-device
  /// (mirrors [SyncOrchestrator.debugIsAndroidOverride]).
  @visibleForTesting
  static bool debugIsAndroidOverride = false;

  /// One shared main-isolate receiver for the service's swap outcome
  /// (t_6eac146a). The plugin fans each received data message out to every
  /// registered callback (a List, not a single slot), so this coexists
  /// with registerFrigatePingReceiver's callback.
  static void _ensureApplyOutcomeCallback() {
    if (_applyOutcomeCallbackRegistered) return;
    _applyOutcomeCallbackRegistered = true;
    FlutterForegroundTask.addTaskDataCallback(handleApplyOutcomeData);
  }

  /// Apply-outcome leg of the service→main data contract: resolves the
  /// request whose id matches the echoed bgKeyApplyBackendId. Exposed for
  /// the adapter fake (foreground_service_lifecycle_test.dart), which
  /// stands in for the live service.
  @visibleForTesting
  static void handleApplyOutcomeData(Object data) {
    if (data is! Map || !data.containsKey(bgKeyApplyBackendResult)) return;
    // dsh m-2: a malformed payload is logged and dropped, never silently
    // read as a failure (house style: ChainTipWire.tryFromWire).
    final applied = data[bgKeyApplyBackendResult];
    if (applied is! bool) {
      Logger().w('applyBackend outcome with non-bool payload dropped: $data');
      return;
    }
    final id = data[bgKeyApplyBackendId];
    final pending = (id is int) ? _pendingApplyOutcomes.remove(id) : null;
    if (pending == null) {
      // dsh M-4: a stale or unknown outcome (service restart replay,
      // already-timed-out request) is named in the log, never misrouted.
      Logger().w('applyBackend outcome for unknown/timed-out request id $id '
          'dropped (outcome: $applied)');
      return;
    }
    if (!pending.isCompleted) pending.complete(applied);
  }
}

/// Wallet-reset teardown (t_113b55d2): a wallet reset or seed restore must
/// tear down the live frigate subscription, not leave it for the B1.3 wake
/// guard to swallow. The subscription's Rust half lives in process-wide
/// statics behind the fg-service isolate and SURVIVES the DB wipe; if it is
/// still held from the pre-reset checkpoint, the new wallet's
/// re-subscribe-from-0 is classified as a warm wake and dropped, and nothing
/// before the old checkpoint is ever replayed while the wallet looks healthy.
///
/// Both legs are unconditional:
///  - the platform foreground service is stopped regardless of the
///    orchestrator's `_running` bookkeeping (after an app restart the
///    orchestrator is not tracking the still-running service, and B2.1
///    re-attach would keep the stale writer);
///  - the Rust-held subscription is stopped from this isolate as
///    belt-and-braces (the static is process-wide, so this kills it even if
///    a surviving isolate's controller object lingers).
///
/// Idempotent: both stops no-op when there is nothing left to stop.
Future<void> teardownFrigateSyncStack() async {
  await ForegroundSyncService.stop();
  await frigate_api.stopFrigateSubscription();
}
