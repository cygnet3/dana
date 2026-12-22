use std::collections::HashSet;
use std::time::{Duration, Instant};

use anyhow::Result;
use futures::StreamExt as _;
use spdk_wallet::backend_blindbit_v1::BlindbitBackend;
use spdk_wallet::bitcoin::{absolute::Height, Amount};
use spdk_wallet::scanner::{ScanResult, Scanner as _};
use spdk_wallet::SpScanner;

use crate::api::structs::outpoint::OutPoint;
use crate::api::structs::owned_output::OwnedOutput;
use crate::api::structs::state_update::StateUpdate;
use crate::stream::{send_sync_progress, send_sync_update};
use crate::sync_gate::SYNC_GATE;

use super::SpWallet;

/// we enable cutthrough by default, no need to let the user decide
const ENABLE_CUTTHROUGH: bool = true;

const MAX_TIME_BETWEEN_UPDATES: Duration = Duration::from_secs(30);

impl SpWallet {
    /// Stops the running sync, and cancels any sync that was prepared with
    /// an epoch from [`SpWallet::sync_epoch`] but has not started yet.
    #[flutter_rust_bridge::frb(sync)]
    pub fn interrupt_sync() {
        SYNC_GATE.interrupt();
    }

    /// Returns the current sync epoch. Read it before deciding to sync and
    /// pass it to [`SpWallet::sync_to_height`]: if [`SpWallet::interrupt_sync`]
    /// is called in between, the sync will not start.
    #[flutter_rust_bridge::frb(sync)]
    pub fn sync_epoch() -> u64 {
        SYNC_GATE.epoch()
    }

    /// Scans `from_height..=to_height`, streaming results as state updates.
    ///
    /// `epoch` must come from [`SpWallet::sync_epoch`]. If an interrupt
    /// happened since then, this returns without scanning. Once an interrupt
    /// happens during the scan, no further state update is sent.
    pub async fn sync_to_height(
        &self,
        from_height: u32,
        to_height: u32,
        blindbit_url: String,
        dust_limit: u64,
        owned_outpoints: Vec<OutPoint>,
        epoch: u64,
    ) -> Result<()> {
        let backend = BlindbitBackend::new(&blindbit_url)?;

        let dust_limit = Amount::from_sat(dust_limit);

        let owned_outpoints: HashSet<spdk_wallet::bitcoin::OutPoint> =
            owned_outpoints.into_iter().map(Into::into).collect();

        let start = Height::from_consensus(from_height)?;
        let end = Height::from_consensus(to_height)?;

        let b_scan = self.get_scan_key().into();
        let sp_receiver = self.client.receiver();

        if !SYNC_GATE.begin(epoch) {
            log::info!("sync interrupted before it started, not scanning");
            return Ok(());
        }

        let scanner = SpScanner::new(
            Box::new(backend),
            b_scan,
            sp_receiver,
            owned_outpoints,
            dust_limit,
            ENABLE_CUTTHROUGH,
            SYNC_GATE.keep_syncing(),
        );

        let mut rx = scanner.scan_blocks(start..=end);

        let mut last_update = Instant::now();
        while let Some(update) = rx.next().await {
            // Emit under the gate, so an interrupt either happens before this
            // update (which is then dropped) or waits until it has been sent.
            let recorded = SYNC_GATE.run_if_current(epoch, || {
                record_block_scan_result(update, &mut last_update, end)
            });
            match recorded {
                Some(result) => result?,
                None => {
                    log::info!("sync interrupted, dropping remaining scan results");
                    break;
                }
            }
        }

        Ok(())
    }
}

fn record_block_scan_result(
    update: ScanResult,
    last_update: &mut Instant,
    final_update_height: Height,
) -> Result<()> {
    let ScanResult {
        blkheight,
        blkhash,
        discovered_inputs,
        discovered_outputs,
    } = update;

    // we send a state update in 3 cases:
    // - we have found new spent inputs or discovered outputs
    // - the maximum delay between updates has been reached
    // - we're sending the final update
    let new_discoveries = !discovered_inputs.is_empty() || !discovered_outputs.is_empty();
    let is_final_block_update = blkheight == final_update_height;
    let max_delay_reached = last_update.elapsed() > MAX_TIME_BETWEEN_UPDATES;

    if new_discoveries || is_final_block_update || max_delay_reached {
        // sending a state update always implies we are writing to persistent storage
        let update = StateUpdate {
            blkheight: blkheight.to_consensus_u32(),
            blkhash: blkhash.to_string(),
            found_outputs: discovered_outputs
                .into_iter()
                .map(|(outpoint, output)| OwnedOutput {
                    outpoint: outpoint.into(),
                    tweak: output.tweak.to_be_bytes(),
                    amount: output.txout.value.into(),
                    script: output.txout.script_pubkey.to_bytes(),
                    label: output.label.map(|l| l.as_inner().to_be_bytes()),
                })
                .collect(),
            found_inputs: discovered_inputs
                .into_iter()
                .map(|outpoint| outpoint.into())
                .collect(),
        };

        send_sync_update(update)?;

        *last_update = Instant::now();
    }

    // whether we update or not, we always notify the progress notifier
    // note: the scan progress notifyer is purely to show scan progress to the user,
    // it does not affect persistent storage
    send_sync_progress(blkheight.to_consensus_u32());

    Ok(())
}
