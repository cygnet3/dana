import 'dart:async';

import 'package:danawallet/constants.dart';
import 'package:danawallet/data/enums/sync_enums.dart';
import 'package:danawallet/extensions/date_time.dart';
import 'package:danawallet/extensions/network.dart';
import 'package:danawallet/extensions/outpoint.dart';
import 'package:danawallet/generated/rust/api/chain.dart';
import 'package:danawallet/generated/rust/api/stream.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/state_update.dart';
import 'package:danawallet/generated/rust/api/wallet/frigate.dart'
    as frigate_api;
import 'package:danawallet/repositories/mempool_api_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:logger/logger.dart';

/// Platform-agnostic sync core.
///
/// Owns the [createSyncResultStream] subscription and the [trySync] logic.
/// All platform-specific side effects (IPC messages, progress bar updates,
/// UI state refreshes) are injected as callbacks so this class stays free of
/// Flutter and android-plugin dependencies and can run safely in both the
/// main isolate and a background isolate.
class SyncEngine {
  /// Called just before [wallet.syncToHeight] begins.
  final void Function(int startHeight, int endHeight) onSyncStarted;

  /// Called when [wallet.syncToHeight] finishes or throws. [success] is false
  /// on error so callers can deactivate progress indicators in both cases.
  final void Function(bool success) onSyncComplete;

  /// Called after each [StateUpdate] to refresh UI state from the DB. The
  /// kind is typed ([RefreshKind]) so no sender can smuggle an untyped flag
  /// with ad-hoc semantics across the isolate boundary.
  final Future<void> Function(RefreshKind kind) onStateUpdated;

  /// t_f676e7eb zombie guard: fired when the committed backend is frigate
  /// but the held subscription is NOT alive. The lease holder (the fg
  /// service) must re-subscribe or release — a commit cadence that guards
  /// the blindbit fallback off a dead subscription is the zombie state the
  /// owner hit on the reset-on-frigate path.
  final Future<void> Function()? onFrigateSubscriptionDead;

  final String _logTag;

  /// Isolate handoff (B2.3 / B2.8). The host acquires it; every confirmed-state
  /// write renews it and aborts when a foreign writer holds a fresh lease.
  /// Null only for tests that drive the engine with no host.
  final WriterLease? writerLease;

  bool _isSyncing = false;
  bool get isSyncing => _isSyncing;

  /// Set by the owning scanner on stop so a scan that has not reached its
  /// first await still exits without writing.
  bool _accepting = true;
  Completer<void>? _idleCompleter;

  late final StreamSubscription _syncResultSubscription;

  final _ownedOutputsRepository = OwnedOutputsRepository.instance;
  final _transactionsRepository = TransactionsRepository.instance;
  final _walletRepository = WalletRepository.instance;

  SyncEngine({
    required this.onSyncStarted,
    required this.onSyncComplete,
    required this.onStateUpdated,
    this.onFrigateSubscriptionDead,
    this.writerLease,
    String logTag = 'sync',
  }) : _logTag = logTag {
    _syncResultSubscription = createSyncResultStream().listen((event) {
      unawaited(() async {
        try {
          await _onSyncResult(event);
        } on WriterLeaseLostException catch (e) {
          Logger().e('[$_logTag] writer lease lost during scan result: $e');
          onSyncComplete(false);
        }
      }());
    });
  }

  /// Refuse further scans. In-flight work is interrupted by the caller.
  void closeIncoming() => _accepting = false;

  Future<void> _ensureMayWrite() async {
    final lease = writerLease;
    if (lease == null) return;
    await lease.ensureOwnership();
  }

  Future<void> _onSyncResult(StateUpdate event) async {
    await _ensureMayWrite();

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

    await _ensureMayWrite();
    await _walletRepository.saveLastSync(event.blkheight);

    if (event.foundOutputs.isNotEmpty || event.foundInputs.isNotEmpty) {
      await onStateUpdated(RefreshKind.full);
    } else {
      await onStateUpdated(RefreshKind.lastSyncOnly);
    }
  }

  Future<void> trySync() async {
    if (!_accepting) return;
    if (_isSyncing) {
      Logger().i('[$_logTag] sync already in progress, skipping');
      return;
    }
    _isSyncing = true;
    var announced = false;
    try {
      final wallet = await _walletRepository.readWallet();
      if (!_accepting) return;
      if (wallet == null) {
        Logger().i('[$_logTag] no wallet, skipping');
        return;
      }

      // B1.2: the frigate path is subscription-driven end to end — NO
      // Dana-initiated batch scan. When frigate is the committed backend
      // the blindbit engine stays off; the frigate subscription (which
      // owns the writer lease, B2.3) delivers all state itself. The one-host
      // SyncHost never builds a blindbit scanner for a frigate backend, so
      // this guard is defense-in-depth for stray engine use.
      if (await SettingsRepository.instance.getChainBackend() ==
          ChainBackendKind.frigate) {
        // t_f676e7eb zombie guard: the B1.2 skip must key on a LIVE
        // subscription, not backend-kind alone. A cadence that "commits"
        // every 10 s behind a DEAD subscription (the owner's reset /
        // seed-restore zombie: the newborn subscription was killed 14 ms
        // after start, the commit loop kept running, and the B1.2 guard
        // suppressed the very fallback that would have recovered) is a
        // zombie. Signal the lease holder — IT must re-subscribe or
        // release (a held writer lease otherwise blocks every fallback,
        // B2.2/B2.3): the fg-service wiring restarts its frigate writer.
        if (!await frigate_api.isFrigateSubscriptionRunning()) {
          Logger().w('[$_logTag] frigate backend committed but NO live '
              'subscription — zombie guard, signaling the writer lease '
              'holder (t_f676e7eb)');
          await onFrigateSubscriptionDead?.call();
        }
        Logger().i('[$_logTag] frigate backend committed, blindbit scan '
            'skipped (B1.2: subscription-driven, no batch scan)');
        return;
      }

      final network = await _walletRepository.readNetwork();
      final settings = SettingsRepository.instance;
      final blindbitUrl =
          await settings.getBlindbitUrl() ?? network.defaultBlindbitUrl;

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
        await _ensureMayWrite();
        if (!_accepting) return;
        await _walletRepository.saveLastSync(lastSync);
        Logger()
            .i('[$_logTag] initialized lastSync to birthday height $lastSync');
      }

      if (lastSync >= tip) {
        Logger().i('[$_logTag] up to date (lastSync=$lastSync tip=$tip)');
        return;
      }

      await _ensureMayWrite();
      if (!_accepting) return;

      Logger().i('[$_logTag] syncing $lastSync -> $tip');

      final dustLimit = await settings.getDustLimit() ?? defaultDustLimit;

      onSyncStarted(lastSync + 1, tip);
      announced = true;

      final unconfirmedSpentOutpoints =
          await _transactionsRepository.getUnconfirmedSpentOutpoints();
      final unspentOutpoints =
          await _ownedOutputsRepository.getUnspentOutpoints();
      final ownedOutpoints = [
        ...unconfirmedSpentOutpoints,
        ...unspentOutpoints
      ];

      await wallet.syncToHeight(
          fromHeight: lastSync + 1,
          toHeight: tip,
          blindbitUrl: blindbitUrl,
          dustLimit: BigInt.from(dustLimit),
          ownedOutpoints: ownedOutpoints);

      Logger().i('[$_logTag] sync complete, tip=$tip');
      onSyncComplete(true);
    } on WriterLeaseLostException catch (e) {
      Logger().e('[$_logTag] writer lease lost — scan aborted: $e');
      onSyncComplete(false);
      rethrow;
    } catch (e) {
      Logger().e('[$_logTag] sync error: $e');
      if (announced || _accepting) onSyncComplete(false);
    } finally {
      _isSyncing = false;
      _idleCompleter?.complete();
      _idleCompleter = null;
    }
  }

  /// Waits until any active [trySync] call has fully unwound, including its
  /// [onSyncComplete] callback. Returns immediately if idle.
  ///
  /// [timeout] guards against Rust taking too long to honour [interruptSync]:
  /// on timeout this THROWS [TimeoutException] (M-a) instead of returning —
  /// a timed-out drain is a FAILED swap, never a proceed: the caller must
  /// not start another writer while the scan may still be writing.
  Future<void> waitForIdle({
    Duration timeout = const Duration(seconds: 5),
  }) {
    if (!_isSyncing) return Future.value();
    _idleCompleter ??= Completer<void>();
    return _idleCompleter!.future.timeout(timeout);
  }

  Future<int> _heightFromBirthday(Network network) async {
    // mempool.space has no regtest API. That request comes back as the
    // website HTML with status 200, so a reset throws here on every sync
    // and never records a starting height. A regtest chain is short enough
    // to scan from the genesis block.
    if (network == Network.regtest) {
      Logger().i(
          '[$_logTag] regtest has no block explorer, starting sync at height 0');
      return 0;
    }

    final birthday = await _walletRepository.readBirthday() ?? defaultBirthday;
    final mempoolApi = MempoolApiRepository(network: network);
    final block = await mempoolApi.getBlockFromTimestamp(birthday.toSeconds());
    return block.height;
  }

  void dispose() {
    _syncResultSubscription.cancel();
  }
}
