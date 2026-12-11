import 'dart:async';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/lib.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/services/electrum_client.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';

/// What the electrum history says about a candidate's tx (B3.3/B3.5, the
/// O2 rule): present confirmed -> graduate; present in the mempool -> stay
/// pending; present in NEITHER -> evicted, dropped.
enum CandidateObservation { confirmed, pending, evicted }

CandidateObservation classifyHistory(
    List<ElectrumHistoryEntry> history, String txid) {
  for (final entry in history) {
    if (entry.txHash == txid) {
      return entry.isMempool
          ? CandidateObservation.pending
          : CandidateObservation.confirmed;
    }
  }
  return CandidateObservation.evicted;
}

/// Phase-3 confirmation tracking (B3.6-B3.8, the B8.2 hard gate): the
/// electrum leg that turns mempool candidates into owned outputs.
///
/// On candidate creation the monitor subscribes the electrum scripthash of
/// that candidate's own output script (B3.7 — one subscription per
/// candidate; each derived output carries its own tweak, so per-candidate
/// is the granularity). Only `pending` candidates are subscribed; the live
/// subscription set is exactly the pending set, rebuilt from
/// `frigate_candidates` on every connect/reconnect (the table is the source
/// of truth, never in-memory state). Hard cap of 1024 concurrent
/// subscriptions; candidates beyond the cap are reconciled per block via
/// `get_history` until a slot frees (B3.7 fallback).
///
/// On a scripthash status change the monitor reads `get_history` and
/// applies the O2 rule ([classifyHistory]): a candidate whose tx is
/// confirmed graduates — the output is written into `owned_outputs` via the
/// normal confirmed-state path and the row is marked `confirmed` (B3.3,
/// electrum confirmation alone is the graduation condition; the scanner's
/// later `Confirmed` re-report is a dedupe input, never a second state
/// creation, B3.4). A candidate whose tx is in neither the confirmed
/// history nor the mempool is evicted → `dropped` (B3.5/B3.8). A new-block
/// notification additionally reconciles over-cap and stale (>10 min)
/// pending candidates (B3.8 timeout path).
class FrigateConfirmationMonitor {
  /// B3.7: hard cap on concurrent scripthash subscriptions (spec constant).
  /// Tests may lower it via the [FrigateConfirmationMonitor.maxSubscriptions]
  /// constructor parameter to exercise the over-cap polling fallback.
  static const int maxSubscriptionsDefault = 1024;

  /// B3.8: pending candidates older than this are reconciled on every new
  /// electrum block (fallback for missed notifications).
  static const Duration staleReconcileAge = Duration(minutes: 10);

  final FrigateCandidatesRepository _candidatesRepository;
  final OwnedOutputsRepository _ownedOutputsRepository;
  final TransactionsRepository _transactionsRepository;

  /// test seam (and rig wiring): builds the electrum client for an endpoint.
  final Future<ElectrumClient> Function(String endpoint)? clientFactory;

  /// Called after the candidate registry changed (pending balance / line).
  final void Function()? onChanged;

  /// Called when a candidate graduated into `owned_outputs` (B3.3) — the
  /// wallet state refreshes its confirmed balance from the repository.
  final void Function()? onGraduated;

  /// Hard cap of concurrent scripthash subscriptions (B3.7): defaults to
  /// [maxSubscriptionsDefault] (1024); lower it in tests to exercise the
  /// over-cap per-block polling fallback cheaply.
  final int maxSubscriptions;

  /// Delay before a reconnect attempt after a disconnect (B3.7 rebuild).
  final Duration reconnectDelay;

  /// test seam: deterministic clock for the B3.8 staleness check.
  final int Function()? nowMillis;

  /// Cadence of the notification-independent B3.8 sweep: every [sweepInterval]
  /// the stale pending set is reconciled (and the connection re-armed if it
  /// dropped) even when no block notification arrives — the headers
  /// notification stream is NOT a liveness signal.
  final Duration sweepInterval;

  /// The single-writer guard (B2.8): when set, the graduation/eviction
  /// writes below go through [WriterLease.ensureOwnership] so a live foreign
  /// writer can never mutate `owned_outputs`/`frigate_candidates`
  /// concurrently (B2.3). Null only in unit tests without a writer.
  final WriterLease? writerLease;

  ElectrumClient? _client;
  StreamSubscription<ElectrumNotification>? _notificationSub;
  Timer? _reconnectTimer;
  Timer? _sweepTimer;
  bool _sweepInFlight = false;

  /// When the in-flight sweep tick started — the B3.8 sweep-liveness
  /// watchdog: a tick still in flight a full sweep interval later is wedged
  /// in practice, and the guard must reset (loudly) instead of stranding
  /// the sweep silently forever.
  DateTime? _sweepInFlightSince;
  int _connectAttempt = 0;
  bool _stopped = false;
  bool _connecting = false;
  String? _endpoint;

  /// Scripthashes currently subscribed on the live connection.
  final Set<String> _subscribed = {};

  /// Pending candidates beyond the subscription cap (B3.7): reconciled via
  /// get_history per block instead of held subscriptions.
  List<FrigateCandidate> _polled = const [];

  FrigateConfirmationMonitor({
    FrigateCandidatesRepository? candidatesRepository,
    OwnedOutputsRepository? ownedOutputsRepository,
    TransactionsRepository? transactionsRepository,
    this.clientFactory,
    this.onChanged,
    this.onGraduated,
    this.maxSubscriptions = maxSubscriptionsDefault,
    this.reconnectDelay = const Duration(seconds: 5),
    this.sweepInterval = const Duration(seconds: 60),
    this.nowMillis,
    this.writerLease,
  })  : _candidatesRepository =
            candidatesRepository ?? FrigateCandidatesRepository.instance,
        _ownedOutputsRepository =
            ownedOutputsRepository ?? OwnedOutputsRepository.instance,
        _transactionsRepository =
            transactionsRepository ?? TransactionsRepository.instance;

  /// Start the monitor against the configured electrum endpoint (B3.6):
  /// the wallet's configured electrum-compatible API URL (settings key
  /// `frigateelectrumurl`; a self-hosted electrs is the advanced override
  /// value). Without a configured endpoint the monitor falls back to the
  /// frigate backend URL itself — interim default (owner decision, proper
  /// hardening deferred to R7): the frigate endpoint IS an electrum
  /// endpoint, the B5.1 probe handshakes `server.version` against the same
  /// host:port, so the frigate URL is reused until a dedicated endpoint
  /// key/UI exists.
  ///
  /// B8.2 HARD GATE: the monitor never runs without the electrum path. If
  /// neither the override nor a frigate URL resolves, [start] THROWS — a
  /// hard failure at the API boundary, not a logged skip — so no code path
  /// can reach a running monitor with a missing electrum path (the old
  /// breach: receipts found only after restart). The B3.6 soft leg ("with
  /// neither configured the monitor does not start, candidates stay
  /// pending") lives at the wiring level: FrigateSubscriptionController
  /// does not start the monitor without a configured frigate URL.
  /// Declaring the endpoint UI is R7 (same pattern as the frigate URL key).
  Future<void> start({String? endpoint}) async {
    _stopped = false;
    _endpoint =
        endpoint ?? await SettingsRepository.instance.getFrigateElectrumUrl();
    if (_endpoint == null || _endpoint!.isEmpty) {
      final frigateUrl = await SettingsRepository.instance.getFrigateUrl();
      if (frigateUrl != null && frigateUrl.isNotEmpty) {
        _endpoint = frigateUrl;
        Logger().i('frigate confirmation tracking: no electrum endpoint '
            'configured, defaulting to the frigate backend endpoint '
            '$frigateUrl (interim until the R7 electrum endpoint UI)');
      }
    }
    if (_endpoint == null || _endpoint!.isEmpty) {
      // B8.2 hard gate: refuse to run phase 3 without the electrum path.
      throw StateError(
          'B8.2 hard gate: frigate confirmation monitor started without a '
          'resolved electrum endpoint (frigateelectrumurl or frigateurl); '
          'the confirmation monitor never ships without the electrum path');
    }
    _startSweepTimer();
    // Fire-and-forget: a hung initial connect must never leave start() (and
    // with it the whole service) suspended — the sweep re-arm below owns
    // recovery, exactly as it does for a connection lost later on.
    unawaited(_connectAndSubscribe());
  }

  /// Notification-independent B3.8 fallback: a periodic sweep reconciles the
  /// stale pending set (and re-arms the connection when it dropped) even when
  /// no block notification arrives. The headers notification stream is NOT a
  /// liveness signal: on the device (2026-11-30) a wedged notification leg
  /// left a confirmed payment pending 17+ minutes while the monitor believed
  /// it was connected, because [blockchain.headers.subscribe] was the only
  /// stale-reconcile trigger.
  void _startSweepTimer() {
    _sweepTimer?.cancel();
    _sweepTimer = Timer.periodic(sweepInterval, (_) {
      if (_stopped) return;
      if (_sweepInFlight) {
        final since = _sweepInFlightSince;
        if (since != null &&
            DateTime.now().difference(since) <= sweepInterval) {
          // Normal overlap suppression: the previous tick is still running.
          return;
        }
        // A tick still in flight a full sweep interval later is wedged in
        // practice (real reconciles complete in well under one interval —
        // the client timeout bounds them). Resetting loudly beats
        // stranding the sweep silently forever: this silent strand was the
        // only guard that reproduces the 2026-11-30 clean-stack signature
        // (zero monitor lines for 30+ minutes, candidate stuck pending).
        Logger().e('frigate confirmation monitor: sweep tick in flight for '
            '>= one full sweep interval — treating it as wedged, resetting '
            'the in-flight guard and running a fresh tick (B3.8 sweep '
            'liveness)');
        _sweepInFlight = false;
      }
      _sweepInFlight = true;
      _sweepInFlightSince = DateTime.now();
      unawaited(_sweepTick().whenComplete(() {
        _sweepInFlight = false;
        _sweepInFlightSince = null;
      }));
    });
  }

  /// Re-arms the connection from the sweep. A connect still in flight a full
  /// sweep interval after it started is wedged in practice (real connects
  /// complete in well under one interval — the client timeout bounds them),
  /// and a stuck `_connecting` flag must never be permanent: this is the
  /// silent-strand shape the 2026-11-30 device stall exposed.
  Future<void> _sweepTick() async {
    if (_client == null) {
      if (_connecting) {
        Logger()
            .w('frigate confirmation monitor: connect still in flight at sweep '
                'time — resetting the wedged _connecting guard (B3.8 sweep '
                're-arm)');
        _connecting = false;
      }
      Logger()
          .w('frigate confirmation monitor: sweep tick without a live electrum '
              'client; re-arming the connection (B3.8 sweep)');
      await _connectAndSubscribe();
      return;
    }
    await _reconcileStale();
  }

  Future<void> stop() async {
    _stopped = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _sweepTimer?.cancel();
    _sweepTimer = null;
    await _notificationSub?.cancel();
    _notificationSub = null;
    await _client?.close();
    _client = null;
    _subscribed.clear();
    _polled = const [];
  }

  /// Called on candidate creation (B3.7): subscribe any not-yet-subscribed
  /// pending candidate. Cheap no-op when nothing new is pending.
  ///
  /// B3.7 one-event-loop-turn duty: when no client is live, the register
  /// call TRIGGERS the connect instead of silently deferring to the
  /// periodic sweep — the connect's trailing [_syncSubscriptions] subscribes
  /// the pending set as soon as the connection is up. The sweep stays the
  /// fallback, never the path (the 2026-11-30 stall shape).
  Future<void> registerCandidates() async {
    if (_stopped) {
      Logger().i('frigate confirmation monitor: candidate registration '
          'skipped — monitor stopped');
      return;
    }
    if (_client == null) {
      if (_connecting) {
        Logger().i('frigate confirmation monitor: candidate registration '
            'while a connect is in flight — the connect\u2019s trailing '
            'subscription sync covers the new candidates (B3.7); if that '
            'connect fails, its failure log + reconnect timer retry and the '
            'periodic sweep is the backstop (B3.8)');
      } else {
        Logger().w('frigate confirmation monitor: candidate registration '
            'with no live electrum client — triggering a connect now (B3.7; '
            'the periodic sweep stays the fallback)');
        unawaited(_connectAndSubscribe());
      }
      return;
    }
    await _syncSubscriptions();
  }

  Future<ElectrumClient> _buildClient() async {
    final factory = clientFactory;
    if (factory != null) return factory(_endpoint!);
    return ElectrumClient.connect(_endpoint!);
  }

  Future<void> _connectAndSubscribe() async {
    if (_stopped) return;
    if (_connecting) {
      // Loud no-op guard: a wedged `_connecting` flag must never silently
      // strand the monitor in "believes it is connecting" forever.
      Logger().w('frigate confirmation monitor: connect skipped while another '
          'connect is already in flight (possible wedged _connecting guard)');
      return;
    }
    if (_endpoint == null) {
      Logger().w('frigate confirmation monitor: connect skipped — no electrum '
          'endpoint resolved');
      return;
    }
    _connecting = true;
    final attempt = ++_connectAttempt;
    try {
      final client = await _buildClient();
      if (_stopped) {
        await client.close();
        return;
      }
      if (attempt != _connectAttempt) {
        // A newer connect attempt superseded this one (e.g. the sweep
        // re-armed past a wedged attempt that only resolved later):
        // never clobber the live client with a surplus one — close it.
        Logger()
            .w('frigate confirmation monitor: surplus connect resolved after a '
                'newer attempt; closing it');
        await client.close();
        return;
      }
      _client = client;
      _subscribed.clear();
      unawaited(client.done.then((_) {
        if (identical(_client, client) && !_stopped) {
          Logger().w(
              'frigate confirmation electrum connection lost; reconnecting (B3.7 rebuild)');
          _onConnectionLost();
        }
      }));
      _notificationSub =
          client.notifications.listen(_onNotification, onError: (Object e) {
        Logger().w('frigate confirmation electrum stream error: $e');
      }, onDone: () {
        if (identical(_client, client) && !_stopped) _onConnectionLost();
      });
      // No headers subscription on blindbit-compat servers that lack it;
      // wrap in a guarded call so the core path still works.
      try {
        await client.subscribeHeaders();
      } catch (e) {
        Logger().i('electrum headers.subscribe unavailable: $e');
      }
      // Rebuild the subscription set FROM THE TABLE (B3.7).
      await _syncSubscriptions();
      Logger().i('frigate confirmation tracking connected to $_endpoint '
          '(${_subscribed.length} subscribed, ${_polled.length} polled)');
    } catch (e) {
      Logger().w('frigate confirmation electrum connect failed: $e');
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _onConnectionLost() {
    _client = null;
    _subscribed.clear();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_stopped || _reconnectTimer != null) return;
    _reconnectTimer = Timer(reconnectDelay, () {
      _reconnectTimer = null;
      if (!_stopped) _connectAndSubscribe();
    });
  }

  /// Rebuild the subscription set from the candidate table (B3.7): the live
  /// set is exactly the pending set (bounded by [maxSubscriptions]); the
  /// remainder is reconciled per block.
  Future<void> _syncSubscriptions() async {
    final client = _client;
    if (client == null || _stopped) {
      if (!_stopped) {
        Logger()
            .w('frigate confirmation monitor: subscription sync skipped — no '
                'live electrum client');
      } else {
        Logger().i('frigate confirmation monitor: subscription sync skipped '
            '— monitor stopped');
      }
      return;
    }
    try {
      final pending = await _candidatesRepository.getPendingCandidates();
      final bounded = pending.take(maxSubscriptions).toList();
      _polled = pending.skip(maxSubscriptions).toList();

      final targetScripts = <String>{};
      var newSubscriptions = 0;
      for (final candidate in bounded) {
        final scripthash =
            electrumScripthash(Uint8List.fromList(candidate.script));
        targetScripts.add(scripthash);
        if (_subscribed.contains(scripthash)) continue;
        await client.subscribeScripthash(scripthash);
        _subscribed.add(scripthash);
        newSubscriptions++;
        // The subscribe response already reflects any history that exists —
        // reconcile immediately so a candidate created after its tx was
        // mined (or while the monitor was down) still graduates.
        await _reconcileScripthash(scripthash);
      }
      if (newSubscriptions > 0) {
        Logger().i('frigate confirmation monitor: subscribed '
            '$newSubscriptions new scripthash(es) (B3.7)');
      }

      // Prune subscriptions whose candidates are no longer pending.
      for (final scripthash in _subscribed.toList()) {
        if (!targetScripts.contains(scripthash)) {
          await client.unsubscribeScripthash(scripthash);
          _subscribed.remove(scripthash);
        }
      }

      // Over-cap candidates are polled, not subscribed (B3.7 fallback).
      for (final candidate in _polled) {
        await _reconcileCandidate(candidate);
      }
    } on StateError {
      _onConnectionLost();
    } catch (e) {
      Logger().w('frigate confirmation subscription sync failed: $e');
    }
  }

  void _onNotification(ElectrumNotification notification) {
    switch (notification.method) {
      case 'blockchain.scripthash.subscribe':
        final scripthash = notification.params.first as String?;
        if (scripthash != null) {
          unawaited(_reconcileScripthash(scripthash));
        }
      case 'blockchain.headers.subscribe':
        unawaited(_reconcileStale());
      default:
        break;
    }
  }

  /// Reconcile every pending candidate mapped to [scripthash] (B3.8).
  Future<void> _reconcileScripthash(String scripthash) async {
    final client = _client;
    if (client == null || _stopped) {
      if (!_stopped) {
        Logger().w('frigate confirmation monitor: scripthash reconcile '
            'skipped for $scripthash — no live electrum client');
      }
      return;
    }
    try {
      final pending = await _candidatesRepository.getPendingCandidates();
      for (final candidate in pending) {
        if (electrumScripthash(Uint8List.fromList(candidate.script)) !=
            scripthash) {
          continue;
        }
        await _reconcileCandidate(candidate, client: client);
      }
    } on StateError {
      _onConnectionLost();
    } catch (e) {
      Logger().w('frigate confirmation reconcile failed for $scripthash: $e');
    }
  }

  /// B3.8 timeout path: on a new block, reconcile over-cap (polled) pending
  /// candidates and subscribed pendings older than [staleReconcileAge].
  Future<void> _reconcileStale() async {
    final client = _client;
    if (client == null || _stopped) {
      if (!_stopped) {
        Logger().w('frigate confirmation monitor: stale reconcile skipped — '
            'no live electrum client');
      }
      return;
    }
    try {
      final now = nowMillis?.call() ?? DateTime.now().millisecondsSinceEpoch;
      for (final candidate in _polled.toList()) {
        await _reconcileCandidate(candidate, client: client);
      }
      final pending = await _candidatesRepository.getPendingCandidates();
      for (final candidate in pending) {
        if (now - candidate.firstSeen < staleReconcileAge.inMilliseconds) {
          continue;
        }
        await _reconcileCandidate(candidate, client: client);
      }
    } catch (e) {
      Logger().w('frigate confirmation stale reconcile failed: $e');
    }
  }

  /// Apply the O2 decision for one candidate against the electrum history.
  Future<void> _reconcileCandidate(
    FrigateCandidate candidate, {
    ElectrumClient? client,
  }) async {
    final active = client ?? _client;
    if (active == null || _stopped) {
      if (active == null && !_stopped) {
        Logger().w('frigate confirmation monitor: reconcile skipped for '
            '${candidate.txid}x${candidate.vout} — no live electrum client');
      }
      return;
    }

    // Re-read the row: it may have graduated/dropped/been re-pended since
    // the triggering event (the registry mirrors current observation).
    final row = await _candidatesRepository.getCandidate(
        candidate.txid, candidate.vout);
    if (row == null || row.status != FrigateCandidateStatus.pending) return;

    final history = await active
        .getHistory(electrumScripthash(Uint8List.fromList(row.script)));
    switch (classifyHistory(history, row.txid)) {
      case CandidateObservation.confirmed:
        // The confirmed history entry carries the confirmation height —
        // the graduation needs it for the transactions parent row.
        final height =
            history.firstWhere((entry) => entry.txHash == row.txid).height;
        await _graduate(row, confirmationHeight: height);
      case CandidateObservation.pending:
        break; // still in the mempool — keep watching
      case CandidateObservation.evicted:
        await _drop(row);
    }
  }

  /// Graduation (B3.3): the output is derived and written into
  /// `owned_outputs` via the normal confirmed-state path (INSERT OR FAIL —
  /// a re-delivered graduation or the scanner's later Confirmed re-report
  /// dedupes on the outpoint, B3.4), and the candidate row is marked
  /// `confirmed`. Electrum confirmation alone is the graduation condition.
  ///
  /// FK ORDER (787 regression): `owned_outputs` REFERENCES
  /// `transactions(txid)` (migration 001) and the real DB runs with
  /// `PRAGMA foreign_keys = ON` — the parent row MUST be written first,
  /// exactly as the sibling confirmed path
  /// [FrigateEventHandler._recordConfirmedReceipts] does
  /// (addIncomingTransaction -> insertOutput). The electrum history carries
  /// the confirmation height; the blockhash is unknown on this leg (the
  /// column is nullable). A FAILED output insert (and the outpoint still
  /// absent — not a B3.4 dedupe) must NOT confirm the candidate: the row
  /// stays pending so the next reconcile retries the write.
  Future<void> _graduate(
    FrigateCandidate candidate, {
    required int confirmationHeight,
  }) async {
    // B2.8: the lease check sits inside the sync-state write path.
    await writerLease?.ensureOwnership();
    await _transactionsRepository.addIncomingTransaction(
      txid: candidate.txid,
      confirmationHeight: confirmationHeight,
      confirmationBlockhash: null,
    );
    final inserted = await _ownedOutputsRepository.insertOutput(
      output: OwnedOutput(
        outpoint: OutPoint(txid: candidate.txid, vout: candidate.vout),
        tweak: U8Array32(candidate.tweak),
        amount: Amount(field0: BigInt.from(candidate.amountSat)),
        script: Uint8List.fromList(candidate.script),
      ),
    );
    if (!inserted) {
      // INSERT OR FAIL dedupe (B3.4): an outpoint that is already present
      // (the scanner's Confirmed leg won the race) is not a failure. A
      // genuinely failed state write must not confirm the candidate.
      final existing = await _ownedOutputsRepository.getOutputAmount(
          OutPoint(txid: candidate.txid, vout: candidate.vout));
      if (existing == null) {
        Logger().e('frigate graduation: owned_outputs insert failed for '
            '${candidate.txid}x${candidate.vout} — candidate left pending '
            'for retry');
        return;
      }
    }
    await _candidatesRepository.markConfirmed(candidate.txid, candidate.vout);
    final scripthash = electrumScripthash(Uint8List.fromList(candidate.script));
    await _client?.unsubscribeScripthash(scripthash);
    _subscribed.remove(scripthash);
    Logger()
        .i('frigate graduation: ${candidate.txid}x${candidate.vout} confirmed '
            'via electrum notification (B3.3)');
    onChanged?.call();
    onGraduated?.call();
  }

  /// Eviction (B3.5/B3.8): the tx is in neither the confirmed history nor
  /// the mempool — mark the candidate `dropped` and unsubscribe. Dropped
  /// leaves no trace in balance; a re-delivered mempool entry re-pends the
  /// row via the phase-2 upsert path.
  Future<void> _drop(FrigateCandidate candidate) async {
    // B2.8: the lease check sits inside the sync-state write path.
    await writerLease?.ensureOwnership();
    await _candidatesRepository.markDropped(candidate.txid, candidate.vout);
    final scripthash = electrumScripthash(Uint8List.fromList(candidate.script));
    await _client?.unsubscribeScripthash(scripthash);
    _subscribed.remove(scripthash);
    Logger().i(
        'frigate candidate dropped (evicted): ${candidate.txid}x${candidate.vout} '
        '(B3.5/B3.8)');
    onChanged?.call();
  }
}
