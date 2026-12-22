import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/services/sync_engine.dart';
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
  SyncEngine? _engine;
  // set once the main isolate asked us to stop, or the service is destroyed
  bool _stopRequested = false;
  int? _startHeight;
  int? _endHeight;

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    // First guard against accidental double calls
    if (_engine != null) {
      Logger().e('[BG] service already started, skipping');
      return;
    }

    Logger().i('[BG] service started (starter: ${starter.name})');
    try {
      await _ensureInit();
    } catch (e) {
      Logger()
          .e('[BG] Rust library failed to initialize — stopping service: $e');
      FlutterForegroundTask.sendDataToMain({bgKeyFatalError: true});
      await FlutterForegroundTask.stopService();
      return;
    }
    if (_stopRequested) {
      // a stop request arrived while the Rust library was initializing
      Logger().i('[BG] stop requested during startup, not starting sync');
      return;
    }
    _engine = SyncEngine(
      logTag: 'BG',
      onSyncStarted: (start, end) {
        _startHeight = start;
        _endHeight = end;
        FlutterForegroundTask.sendDataToMain({
          bgKeyStartHeight: start,
          bgKeyEndHeight: end,
        });
      },
      onSyncComplete: (ok) {
        _startHeight = null;
        _endHeight = null;
        FlutterForegroundTask.sendDataToMain({bgKeyComplete: ok});
      },
      onStateUpdated: (lastSyncOnly) async =>
          FlutterForegroundTask.sendDataToMain({bgKeyRefresh: lastSyncOnly}),
    );
    unawaited(_engine!.trySync());
  }

  @override
  void onRepeatEvent(DateTime timestamp) {
    Logger().i('[BG] heartbeat $timestamp');
    unawaited(_onRepeatEventAsync());
  }

  Future<void> _onRepeatEventAsync() async {
    await _ensureInit();
    unawaited(_engine?.trySync());
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    Logger().i('[BG] service destroyed (isTimeout: $isTimeout)');
    _stopRequested = true;
    // Usually the engine was already stopped through bgKeyStop, and this only
    // waits. Otherwise, wait for trySync to drain so its onSyncComplete
    // callback sends bgKeyComplete to the main isolate before we cancel the
    // subscription in dispose(). This also prevents a double bgKeyComplete.
    // Not waiting on timeout: the OS is reclaiming the service immediately
    // and IPC delivery is not guaranteed; the main isolate's
    // waitForCompletion timeout will deactivate the progress bar on its own.
    await _engine?.stop(wait: !isTimeout);
    _engine?.dispose();
    _engine = null;
    _startHeight = null;
    _endHeight = null;
  }

  @override
  void onReceiveData(Object data) {
    if (data is Map) {
      if (data[bgKeySync] == true) {
        unawaited(_onReceiveSyncRequest());
      } else if (data[bgKeyStop] == true) {
        unawaited(_onStopRequest());
      } else {
        Logger().e('[BG] invalid data received: $data');
      }
    } else {
      Logger().e('[BG] invalid data received: $data');
    }
  }

  Future<void> _onStopRequest() async {
    Logger().i('[BG] stop requested');
    _stopRequested = true;
    // Stopping makes trySync unwind and fire onSyncComplete, which sends
    // bgKeyComplete to the main isolate before the bgKeyStopped below.
    await _engine?.stop();
    FlutterForegroundTask.sendDataToMain({bgKeyStopped: true});
  }

  Future<void> _ensureInit() {
    _initFuture ??= RustLib.init();
    return _initFuture!;
  }

  Future<void> _onReceiveSyncRequest() async {
    if (_engine?.isSyncing == true &&
        _startHeight != null &&
        _endHeight != null) {
      Logger().i('[BG] sync already running, re-sending progress state');
      FlutterForegroundTask.sendDataToMain({
        bgKeyStartHeight: _startHeight,
        bgKeyEndHeight: _endHeight,
      });
    } else {
      Logger().i('[BG] sync triggered by main isolate');
      await _ensureInit();
      unawaited(_engine?.trySync());
    }
  }
}
