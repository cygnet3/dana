import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:danawallet/services/foreground_sync_service.dart';
import 'package:danawallet/services/in_process_sync_service.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';

class SyncService {
  final ChainState _chainState;
  final SyncProgressState _syncProgress;
  final WalletState _walletState;

  /// Called when the background isolate sends [bgKeyFatalError]. The backend
  /// has already committed to the foreground-service path by the time this
  /// fires, so the caller must trigger a restart to recover into fallback mode.
  late Future<void> Function() onFatalError;

  bool _callbacksRegistered = false;

  // completed when the background isolate answers a [bgKeyStop] request
  Completer<void>? _backgroundStopped;

  // in case we are doing in-process syncing
  InProcessSyncService? _inProcessSyncService;

  SyncService({
    required ChainState chainState,
    required SyncProgressState syncProgress,
    required WalletState walletState,
  })  : _chainState = chainState,
        _syncProgress = syncProgress,
        _walletState = walletState;

  Future<bool> startForeground() async {
    if (!_callbacksRegistered) {
      FlutterForegroundTask.addTaskDataCallback(_onServiceData);
      _callbacksRegistered = true;
    }

    await ForegroundSyncService.start();

    if (await FlutterForegroundTask.isRunningService) {
      _chainState.startChainPoller(
        true,
        onTipUpdated: () async =>
            FlutterForegroundTask.sendDataToTask({bgKeySync: true}),
        shouldSkipTick: () => _syncProgress.isSyncing,
      );
      return true;
    }

    Logger().w('Foreground service unavailable');
    return false;
  }

  void startInProcess() {
    _inProcessSyncService = InProcessSyncService(
      syncProgress: _syncProgress,
      walletState: _walletState,
    );
    _chainState.startChainPoller(
      true,
      onTipUpdated: _inProcessSyncService!.trySync,
      shouldSkipTick: () => _syncProgress.isSyncing,
    );
    return;
  }

  void _onServiceData(Object data) {
    if (data is! Map) return;

    if (data[bgKeyFatalError] == true) {
      Logger().e('Background isolate reported a fatal error');
      unawaited(onFatalError());
    }

    if (data[bgKeyStopped] == true) {
      final stopped = _backgroundStopped;
      if (stopped != null && !stopped.isCompleted) stopped.complete();
    }

    // sync progress update
    if (data.containsKey(bgKeyStartHeight) &&
        data.containsKey(bgKeyEndHeight)) {
      int startHeight = (data[bgKeyStartHeight] as num).toInt();
      int endHeight = (data[bgKeyEndHeight] as num).toInt();
      _syncProgress.activate(startHeight, endHeight);
    } else if (data.containsKey(bgKeyComplete)) {
      bool success = data[bgKeyComplete] as bool;
      _syncProgress.deactivate(success);
    }

    // walletState update
    if (data.containsKey(bgKeyRefresh)) {
      final lastSyncOnly = data[bgKeyRefresh] as bool;
      unawaited(_walletState.refreshAfterSync(lastSyncOnly: lastSyncOnly));
    }
  }

  /// Stops syncing. Once this completes, the sync engine no longer writes to
  /// storage, so wallet data can safely be wiped or reset.
  ///
  /// Waiting for the progress bar is not enough for that: a sync that is
  /// still preparing (checking the network, resolving the birthday) has no
  /// progress bar yet, but will write lastSync once it gets there.
  Future<void> stop() async {
    _chainState.stopChainPoller();
    if (_inProcessSyncService != null) {
      await _inProcessSyncService!.stop();
      _inProcessSyncService!.dispose();
      _inProcessSyncService = null;
    } else {
      // Foreground-service path: the engine lives in the BG isolate, so ask it
      // to stop via IPC and wait for its answer before stopping the service.
      // This also lets the BG isolate finish cleanly rather than being killed
      // mid-sync.
      await _stopBackgroundEngine();
      // the engine sends bgKeyComplete before bgKeyStopped, so this normally
      // returns at once; it guards against a lost message
      await _syncProgress.waitForCompletion();
      await ForegroundSyncService.stop();
    }
  }

  Future<void> _stopBackgroundEngine() async {
    if (!await FlutterForegroundTask.isRunningService) return;

    final stopped = Completer<void>();
    _backgroundStopped = stopped;
    FlutterForegroundTask.sendDataToTask({bgKeyStop: true});
    // the BG engine bounds its own wait, this is only a fallback
    await stopped.future.timeout(const Duration(seconds: 15), onTimeout: () {
      Logger().w('Timed out waiting for the background sync engine to stop');
    });
    _backgroundStopped = null;
  }
}
