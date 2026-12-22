//! Coordination between sync interrupts and running scans.
//!
//! A single boolean flag is not enough to stop a sync reliably. The caller
//! decides to sync, then dispatches `sync_to_height` to a worker thread. If an
//! interrupt lands in between, and the scan then resets the flag to `true`
//! when it starts, the interrupt is lost and the scan runs anyway.
//!
//! [`SyncGate`] fixes this with an epoch counter. Callers read the current
//! epoch *before* deciding to sync and hand it to the scan. Every interrupt
//! bumps the epoch, so a scan whose epoch is no longer current refuses to
//! start, and a scan that is already running stops emitting state updates.
//! The epoch check and the emission happen under the same lock that
//! [`SyncGate::interrupt`] takes, so once `interrupt` returns, no stale scan
//! can deliver another state update.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};

pub(crate) struct SyncGate {
    epoch: Mutex<u64>,
    keep_syncing: &'static AtomicBool,
}

impl SyncGate {
    pub(crate) const fn new(keep_syncing: &'static AtomicBool) -> Self {
        Self {
            epoch: Mutex::new(0),
            keep_syncing,
        }
    }

    fn lock(&self) -> MutexGuard<'_, u64> {
        // The guarded value is a plain counter: a panic while holding the lock
        // cannot leave it in an inconsistent state, so recover from poisoning.
        self.epoch.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The flag handed to the scanner. It is cleared on every interrupt.
    pub(crate) fn keep_syncing(&self) -> &'static AtomicBool {
        self.keep_syncing
    }

    /// The current epoch. Read this before deciding to sync.
    pub(crate) fn epoch(&self) -> u64 {
        *self.lock()
    }

    /// Stops the running scan, and invalidates every epoch read so far.
    pub(crate) fn interrupt(&self) {
        let mut epoch = self.lock();
        *epoch = epoch.wrapping_add(1);
        self.keep_syncing.store(false, Ordering::SeqCst);
    }

    /// Arms the scanner flag for a scan started at `epoch`.
    ///
    /// Returns `false`, leaving the flag untouched, when an interrupt has
    /// happened since `epoch` was read: the scan must not start.
    pub(crate) fn begin(&self, epoch: u64) -> bool {
        let current = self.lock();
        if *current != epoch {
            return false;
        }
        self.keep_syncing.store(true, Ordering::SeqCst);
        true
    }

    /// Runs `f` only if no interrupt has happened since `epoch` was read.
    ///
    /// The lock is held while `f` runs, so an interrupt either happens
    /// before `f` (and `f` is skipped) or waits until `f` has finished.
    pub(crate) fn run_if_current<R>(&self, epoch: u64, f: impl FnOnce() -> R) -> Option<R> {
        let current = self.lock();
        if *current != epoch {
            return None;
        }
        Some(f())
    }
}

pub(crate) static KEEP_SYNCING: AtomicBool = AtomicBool::new(true);

pub(crate) static SYNC_GATE: SyncGate = SyncGate::new(&KEEP_SYNCING);

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::thread;

    fn new_gate() -> SyncGate {
        SyncGate::new(Box::leak(Box::new(AtomicBool::new(true))))
    }

    #[test]
    fn begin_succeeds_without_interrupt() {
        let gate = new_gate();
        let epoch = gate.epoch();
        assert!(gate.begin(epoch));
        assert!(gate.keep_syncing().load(Ordering::SeqCst));
    }

    #[test]
    fn interrupt_before_begin_is_not_lost() {
        // This is the race the gate exists for: the interrupt arrives after
        // the caller read the epoch, but before the scan started.
        let gate = new_gate();
        let epoch = gate.epoch();
        gate.interrupt();
        assert!(!gate.begin(epoch));
        assert!(!gate.keep_syncing().load(Ordering::SeqCst));
    }

    #[test]
    fn interrupt_clears_flag_of_running_scan() {
        let gate = new_gate();
        let epoch = gate.epoch();
        assert!(gate.begin(epoch));
        gate.interrupt();
        assert!(!gate.keep_syncing().load(Ordering::SeqCst));
    }

    #[test]
    fn new_epoch_can_sync_after_interrupt() {
        let gate = new_gate();
        gate.interrupt();
        let epoch = gate.epoch();
        assert!(gate.begin(epoch));
        assert!(gate.keep_syncing().load(Ordering::SeqCst));
    }

    #[test]
    fn stale_scan_cannot_emit_after_interrupt() {
        let gate = new_gate();
        let stale = gate.epoch();
        assert!(gate.begin(stale));
        assert_eq!(gate.run_if_current(stale, || 1), Some(1));

        gate.interrupt();
        assert_eq!(gate.run_if_current(stale, || 2), None);

        // a newer scan re-arming the shared flag must not revive the stale one
        let fresh = gate.epoch();
        assert!(gate.begin(fresh));
        assert_eq!(gate.run_if_current(stale, || 3), None);
        assert_eq!(gate.run_if_current(fresh, || 4), Some(4));
    }

    #[test]
    fn interrupt_waits_for_emission_in_progress() {
        let gate: &'static SyncGate = Box::leak(Box::new(new_gate()));
        let epoch = gate.epoch();
        let emitted = Arc::new(AtomicBool::new(false));

        let (inside_tx, inside_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();

        let emitted_clone = emitted.clone();
        let scan = thread::spawn(move || {
            gate.run_if_current(epoch, || {
                inside_tx.send(()).unwrap();
                release_rx.recv().unwrap();
                emitted_clone.store(true, Ordering::SeqCst);
            })
        });

        inside_rx.recv().unwrap();
        let interrupter = thread::spawn(move || {
            gate.interrupt();
        });
        release_tx.send(()).unwrap();

        interrupter.join().unwrap();
        // interrupt only returns after the emission finished
        assert!(emitted.load(Ordering::SeqCst));
        assert_eq!(scan.join().unwrap(), Some(()));
        assert_eq!(gate.run_if_current(epoch, || ()), None);
    }
}
