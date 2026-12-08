use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use anyhow::Result;
use flutter_rust_bridge::BaseAsyncRuntime;
use frigate_scanner::FrigateScanner;
use futures::{Stream, StreamExt as _};
use lazy_static::lazy_static;
use log::{info, warn};
use spdk_wallet::bitcoin::absolute::Height;
use spdk_wallet::bitcoin::secp256k1::SecretKey;
use spdk_wallet::bitcoin::{OutPoint, ScriptBuf};
use spdk_wallet::silentpayments::receiving::Receiver;

use super::SpWallet;
use crate::api::structs::frigate_event::{map_frigate_event, FrigateEventDto};
use crate::api::structs::owned_output::OwnedOutput;
use crate::stream::send_frigate_event;

/// Delay before a re-subscribe attempt after the subscription ends (B2.4).
const RECONNECT_DELAY: Duration = Duration::from_secs(5);

/// Outcome of forwarding one subscription's event stream.
#[derive(Debug, PartialEq)]
pub(crate) enum PumpOutcome {
    /// The connection ended (a `Disconnected` event arrived or the stream
    /// ended). The supervisor re-subscribes from the committed checkpoint
    /// (B2.4). `CaughtUp` never produces this outcome (B2.6).
    Disconnected(String),
}

/// Forward a frigate subscription's events across the FRB stream.
///
/// The pump is the B2.6 guarantee holder: `CaughtUp` is forwarded like any
/// other event and the loop KEEPS RUNNING afterwards (the mempool leg must
/// continue); only a `Disconnected` event or the end of the stream ends it.
/// Every event is mapped through [`map_frigate_event`] and handed to `emit`
/// (in production, the FRB sink; in tests, a capture buffer).
pub(crate) async fn forward_events<S, F>(events: &mut S, emit: &mut F) -> PumpOutcome
where
    S: Stream<Item = frigate_scanner::FrigateEvent> + Unpin,
    F: FnMut(FrigateEventDto),
{
    let started = std::time::Instant::now();
    let mut confirmed_receipts: u64 = 0;
    while let Some(event) = events.next().await {
        match event {
            frigate_scanner::FrigateEvent::Disconnected(reason) => {
                emit(frigate_scanner::FrigateEvent::Disconnected(reason.clone()).into());
                return PumpOutcome::Disconnected(reason);
            }
            frigate_scanner::FrigateEvent::Confirmed(ref result) => {
                confirmed_receipts += 1;
                if confirmed_receipts == 1 || confirmed_receipts.is_multiple_of(50) {
                    info!(
                        "frigate history progress: {confirmed_receipts} confirmed receipt(s) replayed, latest at height {} ({:?} since subscribe)",
                        result.blkheight.to_consensus_u32(),
                        started.elapsed()
                    );
                }
                emit(map_frigate_event(event));
            }
            frigate_scanner::FrigateEvent::CaughtUp => {
                info!(
                    "frigate history progress: caught up — {confirmed_receipts} confirmed receipt(s) replayed in {:?}",
                    started.elapsed()
                );
                emit(map_frigate_event(event));
            }
            other => emit(map_frigate_event(other)),
        }
    }
    let reason = "frigate event stream ended".to_owned();
    emit(map_frigate_event(
        frigate_scanner::FrigateEvent::Disconnected(reason.clone()),
    ));
    PumpOutcome::Disconnected(reason)
}

/// Everything one subscription attempt needs. Rebuilt identically on every
/// re-subscribe: history replays from the SAME committed checkpoint, already
/// confirmed outputs are re-reported and deduped Dart-side (B2.4, B3.4).
struct SubscriptionArgs {
    host_url: String,
    start_height: u32,
    scan_key: SecretKey,
    receiver: Receiver,
    labels: Option<Vec<u32>>,
    /// Owned outputs known when the subscription (re)starts — re-subscribed
    /// for spend monitoring so pre-checkpoint spends still surface (B1.4's
    /// shared confirmed-state layer; the frigate path never writes `lastscan`).
    previous_outputs: HashMap<ScriptBuf, HashSet<OutPoint>>,
}

/// The wallet identity a subscription is bound to: server, checkpoint and
/// scan identity (the receiver derives from the scan key + labels, so those
/// two pin it). A wake whose target differs from the held subscription's —
/// a wallet reset re-subscribing from checkpoint 0, a seed restore, a
/// re-scan, a backend URL change — is NOT a warm wake.
#[derive(Clone, Debug, PartialEq)]
struct WalletTarget {
    host_url: String,
    start_height: u32,
    scan_key: SecretKey,
    labels: Option<Vec<u32>>,
}

impl WalletTarget {
    fn of(args: &SubscriptionArgs) -> Self {
        Self {
            host_url: args.host_url.clone(),
            start_height: args.start_height,
            scan_key: args.scan_key,
            labels: args.labels.clone(),
        }
    }
}

/// Outcome of the B1.3 wake guard for an incoming start request.
#[derive(Debug, PartialEq)]
pub(crate) enum WakeDecision {
    /// Nothing held — start a fresh subscription.
    Start,
    /// A subscription is held for the SAME wallet target — a warm wake;
    /// keep it (B1.3 no-op).
    Keep,
    /// A subscription is held for a DIFFERENT wallet target — tear it down
    /// and re-subscribe (wallet reset / seed-restore path, t_113b55d2).
    Supersede,
}

/// B1.3 wake-guard decision: classify an incoming start request against the
/// currently held subscription. A wake may only be swallowed as a no-op when
/// the held subscription matches the requested wallet target; a reset's
/// re-subscribe-from-0 against a subscription still held from the pre-reset
/// checkpoint must supersede, never be silently dropped (t_113b55d2).
fn decide_wake(held: Option<&WalletTarget>, incoming: &WalletTarget) -> WakeDecision {
    match held {
        None => WakeDecision::Start,
        Some(current) if *current == *incoming => WakeDecision::Keep,
        Some(_) => WakeDecision::Supersede,
    }
}

struct SubscriptionState {
    /// The wallet target the held subscription was started for — the wake
    /// guard compares it against every incoming request (t_113b55d2).
    target: WalletTarget,
    task: tokio::task::JoinHandle<()>,
    /// This instance's epoch (t_f676e7eb) — the token a teardown leg must
    /// present to stop it; a stale leg's epoch no longer matches.
    epoch: u32,
}

impl SubscriptionState {
    fn alive(&self) -> bool {
        !self.task.is_finished()
    }
}

/// Monotonic instance id of the held subscription (t_f676e7eb). Bumped
/// every time a NEW subscription instance is created (a Start or Supersede
/// wake); a warm wake (Keep) leaves the held instance's epoch standing.
/// Teardown legs carry the epoch they own: a stop for a STALE epoch — e.g.
/// a dying service isolate's late `onDestroy` stop landing after the
/// reset/restore path already re-subscribed — is a logged no-op, closing
/// the stop-vs-start race that killed the newborn checkpoint-0
/// subscription 14 ms after start (zombie commit cadence, wallet empty).
static FRIGATE_EPOCH: AtomicU32 = AtomicU32::new(0);

lazy_static! {
    static ref FRIGATE_SUBSCRIPTION: Mutex<Option<SubscriptionState>> = Mutex::new(None);
}

impl SpWallet {
    /// Start the held frigate subscription from the wallet's committed
    /// checkpoint (B1.2). A wake on a wallet whose subscription is alive is
    /// only a no-op when the wallet target is unchanged (B1.3 warm wake);
    /// a wake with a CHANGED target — a wallet reset re-subscribing from
    /// checkpoint 0 while the old subscription is still held (t_113b55d2),
    /// a seed restore, a backend URL change — tears the held subscription
    /// down and re-subscribes from the requested checkpoint. The supervisor
    /// holds the subscription across `CaughtUp` (B2.6) and re-subscribes
    /// with the same checkpoint on any disconnect (B2.4).
    pub async fn start_frigate_subscription(
        &self,
        host_url: String,
        start_height: u32,
        owned_outputs: Vec<OwnedOutput>,
        labels: Option<Vec<u32>>,
    ) -> Result<()> {
        let start = Height::from_consensus(start_height)?;
        let args = SubscriptionArgs {
            host_url: host_url.clone(),
            start_height: start.to_consensus_u32(),
            scan_key: self.client.scan_key(),
            receiver: self.client.receiver(),
            labels,
            previous_outputs: build_previous_outputs(owned_outputs),
        };
        let target = WalletTarget::of(&args);

        // Decide + tear down under the lock; the bounded wait for the old
        // supervisor's termination happens OUTSIDE — the MutexGuard is not
        // Send, and the wait must not hold the slot lock anyway.
        let old_task: Option<tokio::task::JoinHandle<()>> = {
            let mut state = FRIGATE_SUBSCRIPTION.lock().unwrap();
            // Only an ALIVE held subscription participates in the wake guard; a
            // finished/aborted one falls through to a fresh start (old B1.3
            // semantics — the slot is overwritten either way).
            let held = state.as_ref().filter(|s| s.alive()).map(|s| &s.target);
            match decide_wake(held, &target) {
                WakeDecision::Keep => {
                    let held_height = held.map(|t| t.start_height).unwrap_or_default();
                    info!(
                        "frigate subscription already alive from checkpoint {held_height}; wake with an identical wallet target is a no-op (B1.3) — the requested re-subscribe from {start_height} was swallowed by the warm-wake guard"
                    );
                    return Ok(());
                }
                WakeDecision::Supersede => {
                    let held_height = held.map(|t| t.start_height).unwrap_or_default();
                    info!(
                        "frigate wake with a changed wallet target (held from checkpoint {held_height}, requested {start_height}): tearing down the held subscription and re-subscribing (wallet reset / seed-restore path, t_113b55d2)"
                    );
                    state.take().map(|current| {
                        current.task.abort();
                        current.task
                    })
                }
                WakeDecision::Start => None,
            }
        };
        // t_f676e7eb: a Start/Supersede wake mints a NEW subscription
        // instance — bump the epoch so stale teardown legs (a dying
        // isolate's late stop for the OLD epoch) cannot kill the newborn.
        // A Keep wake returned above: the held instance's epoch stands.
        let epoch = FRIGATE_EPOCH.fetch_add(1, Ordering::Relaxed) + 1;
        if let Some(old_task) = old_task {
            // The old supervisor, and the socket its stream holds, should be
            // gone BEFORE the new subscription starts: a task still being
            // cancelled holds its socket while the new scan replays
            // (t_845f1919 wedge discrimination). Bounded wait — abort lands
            // at the task's next await point, so termination is best-effort,
            // not a hard guarantee; a stuck teardown is logged loudly, not
            // fatal (a duplicate SpSubscribe for the same scan key is handled
            // by the server as a replacement).
            match tokio::time::timeout(Duration::from_secs(5), old_task).await {
                Ok(_) => info!(
                    "frigate supersede: old supervisor terminated cleanly before re-subscribe"
                ),
                Err(_) => warn!(
                    "frigate supersede: old supervisor did not terminate within 5s; continuing (abort was requested)"
                ),
            }
        }

        // The FRB handler runtime is process-wide, so the supervisor outlives
        // the isolate that started it. Spawning on it (rather than
        // `tokio::spawn`) also works when there is no current runtime: a sync
        // caller, or a test runtime that is not this one.
        let task = crate::frb_generated::FLUTTER_RUST_BRIDGE_HANDLER
            .async_runtime()
            .spawn(supervise_subscription(args));
        info!("frigate subscription held from checkpoint height {start_height}");
        // Last-writer-wins on the slot: between the teardown above and this
        // re-lock a concurrent wake could interleave; single-writer on the
        // Dart side makes that theoretical today (t_845f1919).
        *FRIGATE_SUBSCRIPTION.lock().unwrap() = Some(SubscriptionState {
            target,
            task,
            epoch,
        });
        Ok(())
    }
}

/// Stop the held subscription, if any. Aborting the supervisor drops the
/// event stream, which closes the connection.
pub fn stop_frigate_subscription() {
    let mut state = FRIGATE_SUBSCRIPTION.lock().unwrap();
    if let Some(current) = state.take() {
        current.task.abort();
        info!("frigate subscription stopped");
    }
}

/// Whether a subscription is currently held (alive).
pub fn is_frigate_subscription_running() -> bool {
    let state = FRIGATE_SUBSCRIPTION.lock().unwrap();
    state.as_ref().is_some_and(|s| s.alive())
}

/// The epoch a caller captured when it (re)started the held subscription
/// (t_f676e7eb). Dart teardown legs pass it to
/// [`stop_frigate_subscription_if_epoch`]; only a leg whose epoch still
/// matches the held instance may tear it down.
pub fn frigate_subscription_epoch() -> u32 {
    FRIGATE_EPOCH.load(Ordering::Relaxed)
}

/// Stop the held subscription ONLY if it is still the instance `epoch` was
/// captured for (t_f676e7eb). Returns whether it stopped. A stale teardown
/// leg — the dying service isolate's late `onDestroy` stop landing after
/// the reset/restore path's wake already superseded and re-subscribed — is
/// a logged no-op, never a kill of the newborn subscription.
pub fn stop_frigate_subscription_if_epoch(epoch: u32) -> bool {
    let mut state = FRIGATE_SUBSCRIPTION.lock().unwrap();
    match state.as_ref().map(|s| s.epoch) {
        Some(held) if held == epoch => {
            let current = state
                .take()
                .expect("epoch match guarantees a held subscription");
            current.task.abort();
            info!("frigate subscription stopped (epoch {epoch} matched — owned teardown)");
            true
        }
        held => {
            info!(
                "frigate stop request for epoch {epoch} ignored — held epoch is {held:?} (stale teardown leg, t_f676e7eb)"
            );
            false
        }
    }
}

/// Keep a subscription alive until the task is aborted: connect, subscribe
/// from the committed checkpoint, forward events; on any disconnect,
/// re-subscribe after a short delay (B2.4). `CaughtUp` never ends the loop
/// (B2.6). Stopping aborts this task, which drops the in-flight stream.
async fn supervise_subscription(args: SubscriptionArgs) {
    let mut attempt: u64 = 0;
    loop {
        match run_subscription(&args).await {
            Ok(()) => break,
            Err(reason) => {
                attempt += 1;
                warn!(
                    "frigate subscription ended ({reason}); re-subscribing from checkpoint (attempt {attempt}) (B2.4)"
                );
                tokio::time::sleep(RECONNECT_DELAY).await;
            }
        }
    }
    info!("frigate supervisor exiting");
}

/// One subscription attempt: connect (handshake with `server.version` as the
/// FIRST message is handled inside the fixed scanner's client), subscribe with
/// `start_height` = the committed checkpoint, forward the event stream.
async fn run_subscription(args: &SubscriptionArgs) -> Result<(), String> {
    let start = Height::from_consensus(args.start_height).map_err(|e| e.to_string())?;
    let scanner = FrigateScanner::new(
        args.host_url.clone(),
        args.scan_key,
        args.receiver.clone(),
        args.labels.clone(),
        args.previous_outputs.clone(),
    )
    .await
    .map_err(|e| format!("frigate connect failed: {e}"))?;

    let mut handle = scanner.start(start);
    let outcome = {
        let mut emit = |dto: FrigateEventDto| {
            // A closed sink means the main isolate died (app closed while the
            // service kept running); the sink is replaced on the next
            // createFrigateEventStream() call. Keep the subscription held.
            if let Err(e) = send_frigate_event(dto) {
                warn!("frigate event sink unavailable: {e}");
            }
        };
        forward_events(&mut handle, &mut emit).await
    };
    drop(handle); // closes this attempt's connection

    match outcome {
        PumpOutcome::Disconnected(reason) => Err(reason),
    }
}

/// Owned outputs grouped by script for the scanner's spend monitoring.
fn build_previous_outputs(
    owned_outputs: Vec<OwnedOutput>,
) -> HashMap<ScriptBuf, HashSet<OutPoint>> {
    let mut map: HashMap<ScriptBuf, HashSet<OutPoint>> = HashMap::new();
    for output in owned_outputs {
        let script = ScriptBuf::from_bytes(output.script);
        let outpoint: OutPoint = output.outpoint.into();
        map.entry(script).or_default().insert(outpoint);
    }
    map
}

#[cfg(test)]
mod tests {
    use std::str::FromStr;

    use futures::stream;

    use spdk_wallet::bitcoin::BlockHash;

    use super::*;

    const BLOCK_HASH_HEX: &str = "0000000000000000000000000000000000000000000000000000000000000001";

    fn tip(height: u32) -> frigate_scanner::FrigateEvent {
        frigate_scanner::FrigateEvent::Tip {
            height: Height::from_consensus(height).unwrap(),
            hash: BlockHash::from_str(BLOCK_HASH_HEX).unwrap(),
        }
    }

    fn disconnected(reason: &str) -> frigate_scanner::FrigateEvent {
        frigate_scanner::FrigateEvent::Disconnected(reason.to_owned())
    }

    fn collect_dtos(
        events: Vec<frigate_scanner::FrigateEvent>,
    ) -> (PumpOutcome, Vec<FrigateEventDto>) {
        let mut emitted: Vec<FrigateEventDto> = Vec::new();
        let mut stream_events = stream::iter(events);
        let outcome = futures::executor::block_on(forward_events(&mut stream_events, &mut |dto| {
            emitted.push(dto)
        }));
        (outcome, emitted)
    }

    /// B2.6: after `CaughtUp` the pump keeps running — events arriving after
    /// the catch-up marker are still forwarded, and the pump only ends when
    /// the connection actually ends.
    #[tokio::test]
    async fn pump_continues_after_caught_up() {
        let (outcome, emitted) = collect_dtos(vec![
            tip(100),
            frigate_scanner::FrigateEvent::CaughtUp,
            tip(101),
        ]);

        assert!(
            matches!(outcome, PumpOutcome::Disconnected(_)),
            "stream ended normally -> supervisor will re-subscribe"
        );
        assert_eq!(
            emitted.len(),
            4,
            "CaughtUp must not stop the pump (B2.6); the stream end synthesizes a Disconnected DTO (B4.4)"
        );
        assert!(matches!(emitted[1], FrigateEventDto::CaughtUp));
        match &emitted[2] {
            FrigateEventDto::Tip { height, .. } => assert_eq!(*height, 101),
            other => panic!("expected post-catch-up Tip, got {other:?}"),
        }
        assert!(
            matches!(&emitted[3], FrigateEventDto::Disconnected { .. }),
            "stream end must surface the disconnect to the Dart side (B4.4)"
        );
    }

    /// A `Disconnected` event ends the pump, carries the reason to the
    /// supervisor, and nothing is forwarded after it. R3 (B4.4): the
    /// `Disconnected` is ALSO emitted as a DTO so the Dart side can show the
    /// unreachable banner — before the pump returns.
    #[tokio::test]
    async fn pump_stops_on_disconnected() {
        let (outcome, emitted) =
            collect_dtos(vec![tip(100), disconnected("connection reset"), tip(101)]);

        assert_eq!(
            outcome,
            PumpOutcome::Disconnected("connection reset".into())
        );
        assert_eq!(emitted.len(), 2, "Tip + the Disconnected DTO (B4.4)");
        match &emitted[0] {
            FrigateEventDto::Tip { height, .. } => assert_eq!(*height, 100),
            other => panic!("expected Tip before the disconnect, got {other:?}"),
        }
        match &emitted[1] {
            FrigateEventDto::Disconnected { reason } => {
                assert_eq!(reason, "connection reset")
            }
            other => panic!("expected Disconnected DTO, got {other:?}"),
        }
    }

    /// R3 (B4.4): a stream that ends WITHOUT an explicit `Disconnected`
    /// event (e.g. the scanner worker dropped) must still surface a
    /// `Disconnected` DTO — the supervisor will retry, and the UI must know
    /// the backend went away.
    #[tokio::test]
    async fn pump_emits_disconnected_dto_when_stream_ends() {
        let (outcome, emitted) = collect_dtos(vec![tip(100)]);

        assert!(matches!(outcome, PumpOutcome::Disconnected(_)));
        assert_eq!(emitted.len(), 2, "Tip + the synthesized Disconnected DTO");
        assert!(matches!(emitted[1], FrigateEventDto::Disconnected { .. }));
    }

    // ---- B1.3 wake-guard decision (t_113b55d2) ----

    fn wallet_target(height: u32) -> WalletTarget {
        WalletTarget {
            host_url: "127.0.0.1:50002".to_owned(),
            start_height: height,
            scan_key: SecretKey::from_slice(&[0x2a; 32]).unwrap(),
            labels: None,
        }
    }

    /// t_113b55d2 regression: a wallet reset re-subscribes from checkpoint 0
    /// while the fg-service isolate's subscription is still held from the
    /// pre-reset checkpoint. The wake guard must classify this as SUPERSEDE
    /// (tear down + re-subscribe), never as a warm-wake no-op — the no-op
    /// swallowed the reset and nothing before the old checkpoint was ever
    /// replayed.
    #[test]
    fn wake_guard_supersedes_reset_resubscribe_from_zero() {
        let held = wallet_target(13578);
        let incoming = wallet_target(0);
        assert_eq!(
            decide_wake(Some(&held), &incoming),
            WakeDecision::Supersede,
            "a re-subscribe from a different checkpoint must supersede the held subscription, not be swallowed (t_113b55d2)"
        );
    }

    /// The B1.3 warm-wake no-op is preserved for an identical wallet target:
    /// same server, checkpoint, scan key and labels.
    #[test]
    fn wake_guard_keeps_identical_warm_wake() {
        let held = wallet_target(13578);
        assert_eq!(
            decide_wake(Some(&held), &wallet_target(13578)),
            WakeDecision::Keep
        );
    }

    /// Nothing held — the request starts a fresh subscription.
    #[test]
    fn wake_guard_starts_when_nothing_held() {
        assert_eq!(decide_wake(None, &wallet_target(0)), WakeDecision::Start);
    }

    /// A backend URL change is a changed wallet target, not a warm wake.
    #[test]
    fn wake_guard_supersedes_on_server_change() {
        let held = wallet_target(100);
        let mut incoming = wallet_target(100);
        incoming.host_url = "10.0.0.8:50002".to_owned();
        assert_eq!(decide_wake(Some(&held), &incoming), WakeDecision::Supersede);
    }

    /// A different scan key is a different wallet identity (seed restore /
    /// different wallet) — never a warm wake, even at the same checkpoint.
    #[test]
    fn wake_guard_supersedes_on_wallet_identity_change() {
        let held = wallet_target(100);
        let mut incoming = wallet_target(100);
        incoming.scan_key = SecretKey::from_slice(&[0x2b; 32]).unwrap();
        assert_eq!(decide_wake(Some(&held), &incoming), WakeDecision::Supersede);
    }

    /// Rig probe (NOT a unit test): on the regtest rig the subscription must
    /// reach CaughtUp and REMAIN HELD after it (B2.6). Run on the code host:
    ///   cargo test --lib rig_subscription -- --ignored --nocapture
    #[tokio::test]
    #[ignore = "requires the regtest rig (frigate on 127.0.0.1:50002)"]
    async fn rig_subscription_reaches_caughtup_and_stays_held() {
        use std::collections::HashMap;

        use spdk_wallet::bitcoin::Network;
        use spdk_wallet::client::{SpClient, SpendKey};

        let _ = simplelog::WriteLogger::init(
            log::LevelFilter::Info,
            simplelog::Config::default(),
            std::io::stdout(),
        );

        let scan_sk = SecretKey::from_slice(&[0x2a; 32]).unwrap();
        let spend_sk = SecretKey::from_slice(&[0x2b; 32]).unwrap();
        let client = SpClient::new(scan_sk, SpendKey::Secret(spend_sk), Network::Regtest).unwrap();
        let receiver = client.receiver();

        let scanner = FrigateScanner::new(
            "127.0.0.1:50002".to_owned(),
            scan_sk,
            receiver,
            None,
            HashMap::new(),
        )
        .await
        .expect("connect to regtest frigate");

        let mut handle = scanner.start(Height::from_consensus(0).unwrap());

        // First event is the current tip.
        let first = tokio::time::timeout(std::time::Duration::from_secs(30), handle.next())
            .await
            .expect("tip within 30s")
            .expect("event stream open");
        assert!(matches!(first, frigate_scanner::FrigateEvent::Tip { .. }));

        // The historical leg replays from height 0 and must reach CaughtUp.
        loop {
            let ev = tokio::time::timeout(std::time::Duration::from_secs(300), handle.next())
                .await
                .expect("event within 5 min")
                .expect("stream open before CaughtUp");
            match ev {
                frigate_scanner::FrigateEvent::CaughtUp => break,
                frigate_scanner::FrigateEvent::Disconnected(reason) => {
                    panic!("disconnected before CaughtUp: {reason}")
                }
                _ => {}
            }
        }
        info!("RIG PROBE: CaughtUp reached");

        // B2.6: the subscription is still held after CaughtUp — the worker is
        // still alive, so the stream must not end. A None here is a violation;
        // a timeout (pending) or another arriving event is proof it is held.
        match tokio::time::timeout(std::time::Duration::from_secs(5), handle.next()).await {
            Err(_elapsed) => {
                info!("RIG PROBE: stream still pending after CaughtUp — subscription held (B2.6)")
            }
            Ok(Some(ev)) => {
                info!("RIG PROBE: event after CaughtUp: {ev:?} — subscription held (B2.6)")
            }
            Ok(None) => panic!("subscription dropped after CaughtUp (B2.6 violation)"),
        }
    }

    // ---- t_845f1919: reset supersede → scan-from-0 must not wedge ----

    /// bitcoin-cli against the regtest rig (test-only helper).
    fn btc_cli(args: &[&str]) -> String {
        let out = std::process::Command::new("bitcoin-cli")
            .arg("-datadir=/home/hermes/regtest-frigate/bitcoind")
            .args(args)
            .output()
            .expect("bitcoin-cli spawn");
        assert!(
            out.status.success(),
            "bitcoin-cli {args:?} failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        String::from_utf8_lossy(&out.stdout).trim().to_string()
    }

    /// Wait for the next `CaughtUp` on the test tap, failing with a bounded,
    /// explicit error. The pre-fix wedge shows up as a stall: no events at
    /// all, ~100% CPU, no CaughtUp (t_845f1919).
    async fn next_caught_up(
        rx: &mut futures::channel::mpsc::UnboundedReceiver<FrigateEventDto>,
        per_event_budget: std::time::Duration,
        label: &str,
    ) {
        loop {
            match tokio::time::timeout(per_event_budget, rx.next()).await {
                Err(_) => panic!(
                    "{label}: no event within {per_event_budget:?} — scan stalled (t_845f1919 wedge)"
                ),
                Ok(None) => panic!("{label}: event stream ended before CaughtUp"),
                Ok(Some(dto)) => match dto {
                    FrigateEventDto::CaughtUp => {
                        info!("RIG t_845f1919: {label}: CaughtUp");
                        return;
                    }
                    FrigateEventDto::Disconnected { reason } => {
                        panic!("{label}: disconnected before CaughtUp: {reason}")
                    }
                    other => info!("RIG t_845f1919: {label}: event {other:?}"),
                },
            }
        }
    }

    /// t_845f1919 regression (rig, NOT a unit test): the wallet-reset
    /// supersede — teardown of the held subscription + re-subscribe from 0
    /// IN THE SAME PROCESS — must reach `CaughtUp`. Owner-device evidence
    /// (ae8520ab): the pre-fix from-0 leg wedges at ~100% CPU with zero
    /// progress for 17+ minutes, while a FRESH process doing the identical
    /// subscribe-from-0 completes in ~240 ms — the hang is bound to
    /// post-teardown in-process state.
    ///
    /// Run on the code host with the rig up:
    ///   cargo test --lib rig_reset_supersede -- --ignored --nocapture
    #[tokio::test]
    #[ignore = "requires the regtest rig (frigate on 127.0.0.1:50002, sp-pay, bitcoind)"]
    async fn rig_reset_supersede_catches_up_in_process() {
        use crate::api::structs::network::Network as ApiNetwork;
        use crate::api::wallet::{ApiScanKey, ApiSpendKey};
        use crate::stream::set_test_event_tap;
        use spdk_wallet::client::SpendKey;

        let _ = simplelog::WriteLogger::init(
            log::LevelFilter::Info,
            simplelog::Config::default(),
            std::io::stdout(),
        );

        // Wallet identity: reuse the rig_b81-funded wallets so the from-0
        // replay has CONFIRMED, already-indexed history (production repro:
        // the wedged replay carried 1 receipt). R84_RUN selects which
        // funded run key; funding a fresh key here would lag frigate's
        // index and replay zero history.
        let run: u8 = std::env::var("R84_RUN")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(1);
        let scan_sk = SecretKey::from_slice(&[0xA0u8.wrapping_add(run); 32]).unwrap();
        let spend_sk = SecretKey::from_slice(&[0xB0u8.wrapping_add(run); 32]).unwrap();

        let miner_addr = btc_cli(&["-rpcwallet=miner", "getnewaddress", "", "bech32"]);
        btc_cli(&["-rpcwallet=miner", "generatetoaddress", "1", &miner_addr]);
        let tip: u32 = btc_cli(&["getblockcount"]).parse().expect("tip height");
        info!("RIG t_845f1919: rig_b81 wallet (run {run}), mined to tip {tip}");

        // Observe the forwarded DTOs via the test tap (no FRB sink here).
        let (tap_tx, mut tap_rx) = futures::channel::mpsc::unbounded::<FrigateEventDto>();
        set_test_event_tap(Some(tap_tx));

        let wallet = SpWallet::new(
            ApiScanKey(scan_sk),
            ApiSpendKey(SpendKey::Secret(spend_sk)),
            ApiNetwork::Regtest,
        )
        .expect("wallet");

        // Leg 1 (pre-reset): subscription held from the current tip — must
        // catch up (production: 160 ms tail scan, then held).
        wallet
            .start_frigate_subscription("127.0.0.1:50002".to_owned(), tip, vec![], None)
            .await
            .expect("pre-reset subscription");
        next_caught_up(
            &mut tap_rx,
            std::time::Duration::from_secs(60),
            "pre-reset (held from tip)",
        )
        .await;

        // Leg 2 (reset): supersede → re-subscribe from 0 IN THE SAME
        // PROCESS. This is where production wedges; a fresh process doing
        // the identical subscribe-from-0 completes in ~240 ms.
        wallet
            .start_frigate_subscription("127.0.0.1:50002".to_owned(), 0, vec![], None)
            .await
            .expect("reset re-subscribe from 0");
        // A hypothetical regression of decide_wake to Keep would still see
        // CaughtUp here (from the still-held tip subscription) — assert the
        // supersede actually took: the slot now holds a from-0 target.
        {
            let state = FRIGATE_SUBSCRIPTION.lock().unwrap();
            let held = state.as_ref().expect("slot holds the new subscription");
            assert_eq!(
                held.target.start_height, 0,
                "supersede must re-subscribe from 0"
            );
        }

        // Leg 3 (t_f676e7eb): the dying isolate's stale teardown leg must
        // not kill the newborn from-0 subscription — a stop for the
        // PRE-supersede epoch is a logged no-op and the scan still runs.
        assert!(
            !stop_frigate_subscription_if_epoch(frigate_subscription_epoch() - 1),
            "stale teardown leg must be a no-op (t_f676e7eb)"
        );

        next_caught_up(
            &mut tap_rx,
            std::time::Duration::from_secs(60),
            "post-reset scan-from-0",
        )
        .await;

        set_test_event_tap(None);
        info!("RIG t_845f1919: supersede + scan-from-0 caught up in-process — no wedge");
    }

    // ---- t_f676e7eb: stale teardown leg vs the newborn subscription ----

    /// Wallet with a throwaway identity for supervisor-slot tests.
    fn race_wallet(run: u8) -> SpWallet {
        use crate::api::structs::network::Network as ApiNetwork;
        use crate::api::wallet::{ApiScanKey, ApiSpendKey};
        use spdk_wallet::client::SpendKey;

        SpWallet::new(
            ApiScanKey(SecretKey::from_slice(&[0xC0u8.wrapping_add(run); 32]).unwrap()),
            ApiSpendKey(SpendKey::Secret(
                SecretKey::from_slice(&[0xD0u8.wrapping_add(run); 32]).unwrap(),
            )),
            ApiNetwork::Regtest,
        )
        .expect("wallet")
    }

    /// t_f676e7eb regression (unit): the reset/restore race. The dying
    /// service isolate's late teardown stop lands AFTER the reset path's
    /// wake already superseded and re-subscribed — on the owner device that
    /// killed the newborn subscription 14 ms after start (zombie commit
    /// cadence, no history replay, wallet empty). An epoch-carrying stop
    /// for a STALE epoch must be a no-op; only the stop carrying the
    /// CURRENT epoch may tear the held subscription down.
    ///
    /// Single test fn: both phases share the process-wide supervisor slot.
    /// The URL refuses connections instantly, so each supervisor parks in
    /// its reconnect backoff — alive, held, no rig needed.
    #[tokio::test]
    async fn stale_epoch_stop_cannot_kill_superseding_subscription() {
        let url = "127.0.0.1:1".to_owned();
        let wallet = race_wallet(1);

        // Phase 1 — the race: subscription A (pre-reset), then the reset
        // wake superseding it with subscription B from checkpoint 0.
        wallet
            .start_frigate_subscription(url.clone(), 9404, vec![], None)
            .await
            .expect("subscription A");
        let epoch_a = frigate_subscription_epoch();

        wallet
            .start_frigate_subscription(url.clone(), 0, vec![], None)
            .await
            .expect("subscription B");
        let epoch_b = frigate_subscription_epoch();
        assert_ne!(
            epoch_a, epoch_b,
            "a superseding wake must create a NEW subscription instance (new epoch)"
        );

        // The stale teardown leg: the dying isolate's stop for epoch A.
        assert!(
            !stop_frigate_subscription_if_epoch(epoch_a),
            "a stale-epoch stop must be a no-op, not a kill"
        );
        assert!(
            is_frigate_subscription_running(),
            "the newborn subscription must survive the stale teardown leg"
        );

        // The legitimate teardown: the current epoch stops the held instance.
        assert!(stop_frigate_subscription_if_epoch(epoch_b));
        assert!(!is_frigate_subscription_running());

        // Phase 2 — nothing held: any epoch stop is a no-op.
        assert!(!stop_frigate_subscription_if_epoch(epoch_b));

        // Phase 3 — warm wake: re-subscribe, then repeat the identical
        // request. The second is a Keep (B1.3): no new instance, the epoch
        // stands, and the owned stop still tears the held instance down.
        wallet
            .start_frigate_subscription(url.clone(), 0, vec![], None)
            .await
            .expect("subscription C");
        let epoch_c = frigate_subscription_epoch();

        wallet
            .start_frigate_subscription(url.clone(), 0, vec![], None)
            .await
            .expect("warm wake");
        assert_eq!(
            frigate_subscription_epoch(),
            epoch_c,
            "a warm wake must not mint a new subscription instance (B1.3 no-op)"
        );
        assert!(stop_frigate_subscription_if_epoch(epoch_c));
        assert!(!is_frigate_subscription_running());
    }
}
