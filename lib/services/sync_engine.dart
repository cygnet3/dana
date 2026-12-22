import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:danawallet/extensions/date_time.dart';
import 'package:danawallet/extensions/network.dart';
import 'package:danawallet/extensions/outpoint.dart';
import 'package:danawallet/generated/rust/api/chain.dart';
import 'package:danawallet/generated/rust/api/stream.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/state_update.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/repositories/mempool_api_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:logger/logger.dart';

/// Thrown inside [SyncEngine.trySync] to unwind once [SyncEngine.stop] has
/// been called.
class _SyncStopped implements Exception {}

/// Platform-agnostic sync core.
///
/// Owns the [createSyncResultStream] subscription and the [trySync] logic.
/// All platform-specific side effects (IPC messages, progress bar updates,
/// UI state refreshes) are injected as callbacks so this class stays free of
/// Flutter and android-plugin dependencies and can run safely in both the
/// main isolate and a background isolate.
///
/// Call [stop] before wiping or resetting wallet data. Once it completes, the
/// engine will not write to storage again.
class SyncEngine {
  /// Called just before [wallet.syncToHeight] begins.
  final void Function(int startHeight, int endHeight) onSyncStarted;

  /// Called when [wallet.syncToHeight] finishes or throws. [success] is false
  /// on error so callers can deactivate progress indicators in both cases.
  final void Function(bool success) onSyncComplete;

  /// Called after each [StateUpdate] to refresh UI state from the DB.
  final Future<void> Function(bool lastSyncOnly) onStateUpdated;

  final String _logTag;

  bool _isSyncing = false;
  bool get isSyncing => _isSyncing;
  Completer<void>? _idleCompleter;

  bool _stopped = false;

  /// Whether [stop] or [dispose] has been called. A stopped engine never
  /// syncs or writes to storage again.
  bool get isStopped => _stopped;

  /// Tail of the queue of [StateUpdate]s being written to storage.
  Future<void> _pendingResults = Future.value();

  late final StreamSubscription<StateUpdate> _syncResultSubscription;

  final OwnedOutputsRepository _ownedOutputsRepository;
  final TransactionsRepository _transactionsRepository;
  final WalletRepository _walletRepository;
  final SettingsRepository _settingsRepository;
  final Future<int> Function(Network network)? _resolveBirthdayHeight;

  /// The repositories and [resolveBirthdayHeight] default to the app's real
  /// implementations. They can be replaced in tests.
  SyncEngine({
    required this.onSyncStarted,
    required this.onSyncComplete,
    required this.onStateUpdated,
    String logTag = 'sync',
    OwnedOutputsRepository? ownedOutputsRepository,
    TransactionsRepository? transactionsRepository,
    WalletRepository? walletRepository,
    SettingsRepository? settingsRepository,
    Future<int> Function(Network network)? resolveBirthdayHeight,
  })  : _logTag = logTag,
        _ownedOutputsRepository =
            ownedOutputsRepository ?? OwnedOutputsRepository.instance,
        _transactionsRepository =
            transactionsRepository ?? TransactionsRepository.instance,
        _walletRepository = walletRepository ?? WalletRepository.instance,
        _settingsRepository = settingsRepository ?? SettingsRepository.instance,
        _resolveBirthdayHeight = resolveBirthdayHeight {
    _syncResultSubscription =
        createSyncResultStream().listen(_enqueueSyncResult);
  }

  /// Results are written one at a time, in the order Rust sent them. Handling
  /// them concurrently could let an older update overwrite lastSync after a
  /// newer one, and [stop] could not tell when the last write has finished.
  void _enqueueSyncResult(StateUpdate event) {
    _pendingResults = _pendingResults
        .then((_) => _onSyncResult(event))
        .catchError((Object e, StackTrace st) {
      Logger().e('[$_logTag] failed to process sync result: $e',
          error: e, stackTrace: st);
    });
  }

  Future<void> _onSyncResult(StateUpdate event) async {
    if (_stopped) {
      Logger().i(
          '[$_logTag] engine stopped, dropping sync result for block ${event.blkheight}');
      return;
    }

    // Process found outputs (new UTXOs we own)
    for (final found in event.foundOutputs) {
      // first, insert the transaction data in the known transactions table
      await _transactionsRepository.addIncomingTransaction(
        txid: found.outpoint.txid,
        confirmationHeight: event.blkheight,
        confirmationBlockhash: event.blkhash,
      );

      // Insert output into database
      await _ownedOutputsRepository.insertOutput(output: found);
    }

    List<OutPoint> unknownSpends = [];

    // Process found inputs (our UTXOs being spent)
    for (final outpoint in event.foundInputs) {
      // Try to confirm an outgoing transaction
      final confirmed =
          await _transactionsRepository.confirmOutgoingTransaction(
        confirmedOutpointTxid: outpoint.txid,
        confirmedOutpointVout: outpoint.vout,
        confirmationHeight: event.blkheight,
        confirmationBlockhash: event.blkhash,
      );

      // this output does not have an associated transaction
      // this can occur if a user imported their seed phrase in multiple wallets
      // generally we should discourage this, but it's inevitable that it will happen
      if (!confirmed) {
        unknownSpends.add(outpoint);
      }
    }

    if (unknownSpends.isNotEmpty) {
      Logger().w(
          "Unknown spends detected, marking the following outpoints as spent: ${unknownSpends.toDisplayString()}");
      await _transactionsRepository.addOutgoingTransaction(
        spentOutpoints: unknownSpends,
        recipients: [],
        txid: null,
        confirmationHeight: event.blkheight,
        confirmationBlockhash: event.blkhash,
      );
    }

    await _walletRepository.saveLastSync(event.blkheight);

    if (event.foundOutputs.isNotEmpty || event.foundInputs.isNotEmpty) {
      await onStateUpdated(false);
    } else {
      await onStateUpdated(true);
    }
  }

  /// Unwinds [trySync] if [stop] has been called. Call it right before every
  /// write, with no `await` in between, so that no write starts after [stop].
  void _throwIfStopped() {
    if (_stopped) throw _SyncStopped();
  }

  Future<void> trySync() async {
    if (_stopped) {
      Logger().i('[$_logTag] engine stopped, skipping');
      return;
    }
    if (_isSyncing) {
      Logger().i('[$_logTag] sync already in progress, skipping');
      return;
    }
    _isSyncing = true;

    // Read the sync epoch before doing anything else. If [stop] interrupts
    // the sync from here on, Rust will refuse to start the scan, even when the
    // interrupt lands after syncToHeight has been called.
    final epoch = SpWallet.syncEpoch();
    var started = false;

    try {
      final wallet = await _walletRepository.readWallet();
      if (wallet == null) {
        Logger().i('[$_logTag] no wallet, skipping');
        return;
      }

      final network = await _walletRepository.readNetwork();
      final blindbitUrl = await _settingsRepository.getBlindbitUrl() ??
          network.defaultBlindbitUrl;

      final correctNetwork =
          await checkNetwork(blindbitUrl: blindbitUrl, network: network);
      if (!correctNetwork) {
        Logger().w('[$_logTag] wrong network, skipping');
        return;
      }

      final tip = await getChainHeight(blindbitUrl: blindbitUrl);
      var lastSync = await _walletRepository.readLastSync();

      if (lastSync == null) {
        lastSync = await _heightFromBirthday(network);
        // The wallet may have been wiped while the birthday was resolved.
        // Writing now would leave a stale lastSync behind for the next wallet.
        _throwIfStopped();
        await _walletRepository.saveLastSync(lastSync);
        Logger()
            .i('[$_logTag] initialized lastSync to birthday height $lastSync');
      }

      if (lastSync >= tip) {
        Logger().i('[$_logTag] up to date (lastSync=$lastSync tip=$tip)');
        return;
      }

      final dustLimit =
          await _settingsRepository.getDustLimit() ?? defaultDustLimit;

      _throwIfStopped();
      Logger().i('[$_logTag] syncing $lastSync -> $tip');
      onSyncStarted(lastSync + 1, tip);
      started = true;

      final unconfirmedSpentOutpoints =
          await _transactionsRepository.getUnconfirmedSpentOutpoints();
      final unspentOutpoints =
          await _ownedOutputsRepository.getUnspentOutpoints();
      final ownedOutpoints = [
        ...unconfirmedSpentOutpoints,
        ...unspentOutpoints
      ];

      _throwIfStopped();
      await wallet.syncToHeight(
          fromHeight: lastSync + 1,
          toHeight: tip,
          blindbitUrl: blindbitUrl,
          dustLimit: BigInt.from(dustLimit),
          ownedOutpoints: ownedOutpoints,
          epoch: epoch);

      if (_stopped) {
        Logger().i('[$_logTag] sync interrupted');
      } else {
        Logger().i('[$_logTag] sync complete, tip=$tip');
      }
      onSyncComplete(true);
    } on _SyncStopped {
      Logger().i('[$_logTag] sync stopped before completion');
      if (started) onSyncComplete(false);
    } catch (e) {
      Logger().e('[$_logTag] sync error: $e');
      onSyncComplete(false);
    } finally {
      _isSyncing = false;
      _idleCompleter?.complete();
      _idleCompleter = null;
    }
  }

  /// Waits until any active [trySync] call has fully unwound, including its
  /// [onSyncComplete] callback. Returns immediately if idle.
  ///
  /// [timeout] guards against Rust taking too long to honour an interrupt.
  Future<void> waitForIdle({
    Duration timeout = const Duration(seconds: 5),
  }) {
    if (!_isSyncing) return Future.value();
    _idleCompleter ??= Completer<void>();
    return _idleCompleter!.future.timeout(timeout, onTimeout: () {});
  }

  /// Stops this engine for good, and interrupts the running sync, if any.
  ///
  /// Unless [wait] is false, the returned future completes once the running
  /// [trySync] has unwound and the sync result being written (if any) has
  /// been stored. From then on, the engine writes nothing more to storage:
  /// [trySync] returns immediately and later sync results are dropped.
  ///
  /// [timeout] bounds each of the two waits. Even when it expires, the engine
  /// does not start any new write after this call.
  ///
  /// Calling [stop] again is safe: it only waits again.
  Future<void> stop({
    bool wait = true,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (!_stopped) {
      _stopped = true;
      // Interrupt even when idle: this also cancels a scan that trySync has
      // prepared but Rust has not started yet. Only do it once: the interrupt
      // is process-wide, so repeating it later could cancel a sync started
      // by another engine in the meantime.
      SpWallet.interruptSync();
    }
    if (!wait) return;

    await waitForIdle(timeout: timeout);
    await _pendingResults.timeout(timeout, onTimeout: () {
      Logger().w('[$_logTag] timed out waiting for sync results to be stored');
    });
  }

  Future<int> _heightFromBirthday(Network network) async {
    final override = _resolveBirthdayHeight;
    if (override != null) return override(network);

    final birthday = await _walletRepository.readBirthday() ?? defaultBirthday;
    final mempoolApi = MempoolApiRepository(network: network);
    final block = await mempoolApi.getBlockFromTimestamp(birthday.toSeconds());
    return block.height;
  }

  void dispose() {
    _stopped = true;
    _syncResultSubscription.cancel();
  }
}
