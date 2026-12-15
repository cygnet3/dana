import 'dart:async';

import 'package:danawallet/generated/rust/api/stream.dart';
import 'package:danawallet/generated/rust/api/structs/frigate_event.dart';
import 'package:danawallet/generated/rust/api/wallet/frigate.dart'
    as frigate_api;
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:danawallet/services/frigate_confirmation_monitor.dart';
import 'package:danawallet/services/frigate_event_handler.dart';
import 'package:danawallet/services/frigate_warning_gate.dart';
import 'package:danawallet/services/writer_lease.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';

/// Owns the app-side leg of the held frigate subscription (phase 2) and the
/// phase-3 confirmation monitor.
///
/// Starts the Rust-held subscription from the wallet's committed checkpoint
/// (B1.2) when a frigate URL is configured, and listens to the frigate event
/// stream. Every event is handed to [FrigateEventHandler], which writes the
/// mempool leg into `frigate_candidates` (B3.1); the [FrigateState] is
/// refreshed after each event so the unconfirmed balance line tracks the
/// registry (B4.1).
///
/// Phase 3 (B3.6-B3.8, the B8.2 hard gate): alongside the subscription the
/// [FrigateConfirmationMonitor] holds the electrum leg — it subscribes the
/// pending candidates' scripthashes (B3.7), and on confirmation
/// notifications graduates them into `owned_outputs` (B3.3) via
/// [onGraduated] (the confirmed balance refreshes from the repository);
/// evicted mempool txs drop their candidate (B3.5/B3.8).
///
/// Idempotent: a second start while the stream is already owned is a no-op
/// (mirrors B1.3 on the Rust side, which holds a single subscription).
///
/// Single-writer placement (R6, B2.1/B2.3/B2.8): with a [writerLease] set,
/// [start] takes over writing only when the lease is free or stale — the
/// staleness observation IS the confirmation that the previous writer (the
/// foreground service) is down. While a live writer holds the lease, start()
/// refuses and the caller stays read-only (the app READS existing state, it
/// does not rescan, B2.2). The foreground service passes the
/// [WriterLease.serviceWriterId] lease; the app isolate passes
/// [WriterLease.appWriterId] as the in-process fallback/takeover writer.
class FrigateSubscriptionController {
  late final FrigateEventHandler _handler;
  final FrigateState _frigateState;
  final FrigateConfirmationMonitor _monitor;
  final WriterLease? writerLease;

  /// B5.2-B5.4: the public-warning gate deciding whether the subscription
  /// may start. Since owner ruling R12 (2026-11-18) the warning normally
  /// fires at SAVE time in ChainBackendScreen; this gate remains only as
  /// the migration path for installs whose public unacked URL predates the
  /// ruling (injectable for tests; defaults to the real repositories).
  final FrigateWarningGate warningGate;

  /// Called after every processed event — the foreground-service wiring
  /// pings the main isolate so the UI re-reads the DB (B2.2).
  final void Function()? onEventProcessed;

  /// B4.5: called for every well-formed scanner `Tip` with its height — the
  /// fg-service wiring forwards it to the main isolate ({bgKeyChainTip: h});
  /// the in-process wiring applies it to ChainState directly. Malformed
  /// tips never reach this callback (the B5.5 payload guard is reused).
  final void Function(int height)? _onTip;
  StreamSubscription<FrigateEventDto>? _events;
  bool _starting = false;

  /// The epoch of the subscription instance this controller (re)started
  /// (t_f676e7eb, ported to the one-host lineage by t_197eac90), captured
  /// after each successful start. The controller's teardown leg presents
  /// this token to the Rust guard: a stop for a STALE epoch — a dying
  /// service isolate's late stop landing after a newer wake already
  /// re-subscribed, or the failed swap's delayed stop leg — is a no-op, so
  /// the stop-vs-start race can no longer kill the newborn subscription.
  /// Null when this controller never started one (legacy unconditional
  /// stop preserved for that case).
  int? _ownedEpoch;

  /// Bound on each non-critical teardown leg of [stopSubscription] (the
  /// event-stream cancel, the confirmation monitor's electrum teardown and
  /// the registry pending-claim drop; t_197eac90, t_f8f9860c). The device
  /// showed a wedged electrum close stalling the
  /// whole backend swap past the host's 10 s drain bound (M-a: swap failed,
  /// slot left empty). The Rust-held subscription stop is NOT bounded — it
  /// is synchronous and runs FIRST, before any leg that can hang.
  final Duration stopLegTimeout;

  /// Test seam: the epoch of the instance this controller (re)started,
  /// without driving a full [start]. Never set outside tests.
  @visibleForTesting
  set ownedEpochForTest(int? value) => _ownedEpoch = value;

  FrigateSubscriptionController({
    required FrigateState frigateState,
    FrigateEventHandler? handler,
    FrigateConfirmationMonitor? confirmationMonitor,
    this.writerLease,
    FrigateWarningGate? warningGate,
    this.stopLegTimeout = const Duration(seconds: 5),

    /// Called when a candidate graduated into `owned_outputs` (B3.3) — the
    /// app refreshes the confirmed balance from the repository.
    void Function()? onGraduated,

    /// Called after every processed event (used by the foreground-service
    /// wiring to ping the main isolate so the UI refreshes from the DB).
    this.onEventProcessed,

    /// B4.5: called for every well-formed scanner `Tip` (see [onTip]).
    void Function(int height)? onTip,
  })  : _frigateState = frigateState,
        _onTip = onTip,
        _monitor = confirmationMonitor ??
            FrigateConfirmationMonitor(
              onGraduated: onGraduated,
              // t_86680077: a graduation/drop changed the candidate registry
              // (markConfirmed/markDropped commit BEFORE this callback) —
              // the same B2.2 refresh path a scanner event gets must fire,
              // even when no scanner event follows (the owner repro's
              // graduation landed after the subscription stopped): without
              // it the B4.1 line ghosts until the next app restart.
              onChanged: () {
                unawaited(frigateState.refresh());
                onEventProcessed?.call();
              },
              writerLease: writerLease,
            ),
        warningGate = warningGate ?? FrigateWarningGate() {
    _handler = handler ??
        FrigateEventHandler(
          writerLease: writerLease,
          onChanged: () {
            unawaited(frigateState.refresh());
          },
          onCandidatesRecorded: () {
            // Phase 3 (B3.7): subscribe the new candidates' scripthashes.
            unawaited(_monitor.registerCandidates());
          },
          // R3: history-leg receipts also land in `owned_outputs` — the
          // confirmed balance refreshes through the same channel as a
          // phase-3 graduation.
          onConfirmed: onGraduated,
        );
  }

  bool get isRunning => _events != null;

  /// Test seam: the owned confirmation monitor — its onChanged/onGraduated
  /// wiring IS the registry-change refresh contract (t_86680077).
  @visibleForTesting
  FrigateConfirmationMonitor get confirmationMonitor => _monitor;

  /// Start the subscription and become the sync-state writer. Returns true
  /// when the subscription is running (we hold the writer lease), false when
  /// it was not started (no wallet, no backend URL, or a live foreign writer
  /// holds the lease — read-only mode, B2.2/B2.3).
  Future<bool> start() async {
    if (_events != null || _starting) return isRunning;
    _starting = true;
    try {
      final wallet = await WalletRepository.instance.readWallet();
      if (wallet == null) {
        Logger().i('frigate: no wallet, subscription not started');
        return false;
      }

      final settings = SettingsRepository.instance;
      if (await settings.getChainBackend() != ChainBackendKind.frigate) {
        Logger()
            .i('frigate: chain backend is Blindbit, subscription not started');
        return false;
      }

      final hostUrl = await settings.getFrigateUrl();
      if (hostUrl == null || hostUrl.isEmpty) {
        Logger()
            .i('frigate: no backend URL configured, subscription not started');
        return false;
      }

      // B5.2-B5.4: the one-time public warning. Since ruling R12 the
      // warning fires at SAVE time, so this gate only trips for state saved
      // before the ruling: a public unacked URL still blocks the first
      // public sync and fires the warning exactly once (B5.4), in both the
      // app isolate and the foreground-service path (B2.2 snapshot flag).
      // A private URL proceeds untouched (the gate probes nothing).
      final decision = await warningGate.evaluate();
      switch (decision) {
        case FrigateGateDecision.proceed:
          break;
        case FrigateGateDecision.warningRequired:
        case FrigateGateDecision.warningHold:
          _frigateState.setPublicWarningPending(true);
          return false;
      }

      // Single-writer handoff (B2.3/B2.8): acquire the writer lease BEFORE
      // any subscription state is touched. A live foreign writer (the
      // foreground service) keeps us read-only; a stale lease IS the
      // confirmation that the previous writer is down — we take over.
      if (writerLease != null && !await writerLease!.tryAcquire()) {
        Logger().i('frigate: writer lease held by a live writer — '
            'staying read-only (B2.2/B2.3)');
        return false;
      }

      // start_height = the committed checkpoint (B1.2); a fresh wallet that
      // never synced replays from 0.
      final startHeight = await WalletRepository.instance.readLastSync() ?? 0;
      final ownedOutputs =
          await OwnedOutputsRepository.instance.getUnspentOutputs();

      // Single owner of the frigate event stream (one sink on the Rust side).
      // The per-event pipeline lives in [processEvent]; the listener only
      // detaches it (the stream must never wait on a stage).
      _events = createFrigateEventStream().listen((event) {
        unawaited(processEvent(event));
      });

      await wallet.startFrigateSubscription(
        hostUrl: hostUrl,
        startHeight: startHeight,
        ownedOutputs: ownedOutputs,
      );
      // t_f676e7eb: capture the epoch AFTER the Rust wake guard ran — a
      // superseding wake minted a NEW instance (new epoch), a warm wake
      // kept the held instance's; either way this is the instance this
      // controller's teardown leg may stop.
      _ownedEpoch = await frigate_api.frigateSubscriptionEpoch();
      await _frigateState.refresh();
      // t_113b55d2 log-hygiene: this line must not claim success — the Rust
      // wake guard (B1.3) may legitimately keep or supersede the held
      // subscription, and it logs the ACTUAL effect. Requested ≠ started.
      Logger().i('frigate subscription start requested from checkpoint height '
          '$startHeight (B1.2) — actual effect logged Rust-side (B1.3)');

      // Phase 3 (B8.2 hard gate): the electrum confirmation path runs
      // whenever the frigate path runs. The frigate URL was required above,
      // so the monitor's endpoint resolution cannot come up empty here —
      // and if it ever did, monitor.start() THROWS (B8.2 hard gate: never
      // run without the electrum path) and the failed-start cleanup below
      // tears the subscription back down.
      await _monitor.start();
      return true;
    } catch (e) {
      Logger().e('frigate subscription failed to start: $e');
      // B4.4: a failed start means the backend (or its connection) is
      // unreachable — the banner shows and clears on the next successful
      // interaction.
      _frigateState.markUnreachable();
      await _events?.cancel();
      _events = null;
      // never wedge the lease on a failed start (B2.8)
      await writerLease?.release();
      rethrow;
    } finally {
      _starting = false;
    }
  }

  /// One frigate event through the full pipeline: lifecycle (bar/banner,
  /// B4.3/B4.4), live-tip forward (B4.5), the sync-state write
  /// ([FrigateEventHandler]), and the state refresh. Fired detached by the
  /// stream listener above; public as the test seam for the isolate-boundary
  /// ping contract (mirrors SyncService.handleServiceData).
  ///
  /// t_bea8a8b8 (device finding, 2026-12-01): the LIVE unconfirmed-balance
  /// update rides entirely on [onEventProcessed] — the fg-service wiring
  /// pings the main isolate ({bgKeyFrigateRefresh: true}, B2.2) and the app
  /// re-reads the registry from the DB. A throw in any awaited stage used to
  /// kill the pipeline body BEFORE the ping (an async listener body has no
  /// error route: the failure escaped to the zone unhandled — invisible in
  /// release logcat), so the unconfirmed line never went live even though
  /// the candidate row was committed. Contract now: a stage failure is
  /// contained, logged loudly, and the ping STILL fires — the write of this
  /// event may already be committed, and the main isolate's re-read is the
  /// only thing that makes it visible. The stream itself keeps running
  /// (B2.6 semantics: one failed event never ends the mempool leg).
  @visibleForTesting
  Future<void> processEvent(FrigateEventDto event) async {
    try {
      // B4.3/B4.4: the catch-up bar and the unreachable banner track the
      // subscription lifecycle (Tip/Confirmed/CaughtUp/Disconnected).
      _frigateState.applyLifecycle(event);
      // B4.5 (defect C, 2026-11-30 clean-stack run): forward the scanner's
      // LIVE tip to the caller — the fg-service wiring ships it to the
      // main isolate ({bgKeyChainTip: h}), the in-process wiring applies it
      // to ChainState directly. Well-formed tips only: the B5.5 payload
      // guard is reused so a foreign/malformed tip never crosses this seam.
      if (event case FrigateEventDto_Tip(:final height, :final hash)
          when FrigateState.validateTip(height, hash) == null) {
        _onTip?.call(height);
      }
      await _handler.handleEvent(event);
      await _frigateState.refresh();
    } catch (e, st) {
      Logger().e('frigate: event pipeline failed for ${event.runtimeType} '
          '— the event is NOT lost (writes committed so far stand), the '
          'live-update ping below still fires: $e\n$st');
    } finally {
      onEventProcessed?.call();
    }
  }

  /// End the subscription WITHOUT touching the writer lease. The SyncHost
  /// scanner (B1.7) uses this: a backend swap must stop the occupant while
  /// the lease stays held (soak criterion 2) — the host releases the lease
  /// itself, only via [stop] (B2.8).
  ///
  /// t_197eac90 ordering: the Rust-held subscription stops FIRST — it is
  /// synchronous and cannot hang, and stopping it before any awaitable leg
  /// closes the stale-stop window (a delayed leg landing after a newer wake
  /// re-subscribed killed the newborn subscription 3 ms after start on the
  /// device). The event-stream cancel, the monitor's electrum teardown and
  /// the registry pending-claim drop are each bounded by [stopLegTimeout]:
  /// a wedged leg may never again stall a backend swap past the host's
  /// drain bound (M-a).
  Future<void> stopSubscription() async {
    // t_f676e7eb: an epoch-owning controller stops ONLY the subscription
    // instance it (re)started — a stale teardown leg can no longer kill a
    // subscription a newer wake created. A controller that never captured
    // an epoch keeps the legacy unconditional stop.
    final ownedEpoch = _ownedEpoch;
    if (ownedEpoch != null) {
      final stopped =
          await frigate_api.stopFrigateSubscriptionIfEpoch(epoch: ownedEpoch);
      if (!stopped) {
        Logger().i('frigate stop: held subscription is not the instance '
            'this controller started (epoch $ownedEpoch) — stale teardown '
            'leg ignored (t_f676e7eb)');
      }
    } else {
      await frigate_api.stopFrigateSubscription();
    }

    try {
      await _events?.cancel().timeout(stopLegTimeout);
    } on TimeoutException {
      Logger().w('frigate stop: event-stream cancel did not finish within '
          '${stopLegTimeout.inSeconds}s — detaching anyway (t_197eac90); '
          'an in-flight event handler may still complete in the background');
    }
    _events = null;

    try {
      await _monitor.stop().timeout(stopLegTimeout);
    } on TimeoutException {
      Logger().w('frigate stop: confirmation monitor teardown did not finish '
          'within ${stopLegTimeout.inSeconds}s — proceeding anyway '
          '(t_197eac90); a wedged electrum close must never stall a backend '
          'swap (the monitor is flagged stopped and its timers are dead)');
    }

    // t_86680077 (backend switch): leaving the frigate path drops the
    // path's unconfirmed claims (B3.5 eviction semantics — a re-subscribe
    // re-delivers the mempool snapshot and re-pends them via the B3.4
    // upsert). Without this the registry rows AND the in-memory
    // pendingBalanceSat survive the switch: no frigate event can clear
    // them anymore (the subscription is gone) and the blindbit path never
    // touches the B4.1 line, so the pending balance ghosts on the main
    // screen until the next app restart (owner repro 2026-12-07). Runs
    // after the Rust stop and the bounded monitor teardown, while the
    // writer lease is still held (B2.8) — stopSubscription does not
    // release it; the host does, only via [stop]. The refresh + B2.2 ping
    // below re-read the now-clean registry — the t_e1a23b52 guard pattern
    // (no pending leg re-seeds the line).
    await dropPendingClaims();
  }

  /// t_b4992a7d: the t_86680077 pending-claim eviction semantics, callable
  /// WITHOUT a live subscription or a writer lease. Drops every pending
  /// frigate candidate (B3.5 eviction — a re-subscribe re-pends them via
  /// the B3.4 upsert), re-reads the registry into FrigateState and fires
  /// the B2.2 onEventProcessed ping. The screen runs this directly on a
  /// noService apply outcome, where nobody holds the writer lease and no
  /// frigate event could ever clear the B4.1 line again.
  ///
  /// Both legs are failure-contained (the processEvent contract pattern):
  /// a missing database or a wedged refresh logs loudly and never blocks
  /// the caller — the eviction is best-effort UI hygiene, not a sync
  /// write. Does NOT touch the subscription, the confirmation monitor or
  /// the writer lease (a live writer keeps ownership of its claims, B2.3).
  ///
  /// Deliberate invariant (dsh review m-1, t_b4992a7d): unlike the other
  /// sync-state write sites, there is NO writerLease.ensureOwnership()
  /// guard here — and there must not be one. The only sanctioned caller
  /// context is a noService apply outcome, where the lease is UNHELD by
  /// definition (no host, no service): with a released lease renew()
  /// silently re-writes an app-writer row (claims the writer identity,
  /// no throw), and with any foreign row — fresh or stale, renew() has no
  /// staleness check — it throws WriterLeaseLostException. Either way the
  /// eviction never runs in exactly the case that needs it. If a future
  /// caller wants this under a live writer, that is an owner ruling
  /// first — not a silent widening of this seam.
  Future<void> dropPendingClaims() async {
    try {
      // t_f8f9860c: the drop loop is the one teardown leg that touches the
      // registry — bound it like the sibling stop legs (t_197eac90): a
      // wedged sqlite write must never stall stopSubscription (and with it
      // the SyncHost swap drain / SyncHost.stop) past stopLegTimeout. The
      // detached leg may still complete its write in the background; the
      // refresh + B2.2 ping below re-read whatever state actually landed.
      await _dropPendingRows().timeout(stopLegTimeout);
    } on TimeoutException {
      Logger().w('frigate stop: dropping pending candidates did not finish '
          'within ${stopLegTimeout.inSeconds}s — detaching anyway '
          '(t_f8f9860c); a wedged registry write must never stall a '
          'backend swap past the drain bound');
    } catch (e) {
      Logger().e('frigate stop: dropping pending candidates failed: $e');
    }
    try {
      await _frigateState.refresh();
    } catch (e) {
      Logger().e('frigate stop: FrigateState refresh failed: $e');
    }
    onEventProcessed?.call();
  }

  /// The registry-write core of [dropPendingClaims], extracted so the
  /// caller can bound it with [stopLegTimeout] (t_f8f9860c).
  Future<void> _dropPendingRows() async {
    final candidatesRepository = FrigateCandidatesRepository.instance;
    for (final candidate in await candidatesRepository.getPendingCandidates()) {
      await candidatesRepository.markDropped(candidate.txid, candidate.vout);
    }
  }

  Future<void> stop() async {
    await stopSubscription();
    // graceful release: the next writer takes over without waiting for
    // staleness (B2.8)
    await writerLease?.release();
  }
}
