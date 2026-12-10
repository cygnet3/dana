use std::collections::HashMap;

use flutter_rust_bridge::frb;

use crate::api::structs::amount::Amount;
use crate::api::structs::outpoint::OutPoint;

use anyhow::Result;
use spdk_wallet::bitcoin::secp256k1::Scalar;
use spdk_wallet::bitcoin::{ScriptBuf, TxOut};

#[derive(Debug, Clone)]
#[frb]
pub struct OwnedOutput {
    pub outpoint: OutPoint,
    pub tweak: [u8; 32],
    pub amount: Amount,
    pub script: Vec<u8>,
    pub label: Option<[u8; 32]>,
}

/// The wallet's native UTXO map, as used by the coin-selection and
/// transaction-construction functions.
pub(crate) type WalletUtxos =
    HashMap<spdk_wallet::bitcoin::OutPoint, spdk_wallet::scanner::DiscoveredOutput>;

impl OwnedOutput {
    /// Convert to the wallet's native UTXO representation.
    pub(crate) fn try_into_utxo(
        self,
    ) -> Result<(
        spdk_wallet::bitcoin::OutPoint,
        spdk_wallet::scanner::DiscoveredOutput,
    )> {
        let label = match self.label {
            Some(l) => Some(Scalar::from_be_bytes(l)?.into()),
            None => None,
        };
        let output = spdk_wallet::scanner::DiscoveredOutput {
            tweak: Scalar::from_be_bytes(self.tweak)?,
            txout: TxOut {
                value: self.amount.into(),
                script_pubkey: ScriptBuf::from_bytes(self.script),
            },
            label,
        };
        Ok((self.outpoint.into(), output))
    }

    /// Convert a list of owned outputs into the wallet's native UTXO map.
    pub(crate) fn try_into_utxos(owned_outputs: Vec<Self>) -> Result<WalletUtxos> {
        owned_outputs
            .into_iter()
            .map(|o| o.try_into_utxo())
            .collect()
    }

    /// Map the wallet's native UTXO map into owned outputs for the wire
    /// (borrow-side inverse of [`OwnedOutput::try_into_utxos`]: that one
    /// consumes and can fail, this one borrows and is infallible).
    ///
    /// Deterministic order: HashMap iteration order must not leak into the
    /// event stream (stable wire shape for tests and consumers).
    pub(crate) fn from_utxo_map(map: &WalletUtxos) -> Vec<Self> {
        let mut mapped: Vec<OwnedOutput> = map
            .iter()
            .map(|(outpoint, output)| OwnedOutput {
                outpoint: (*outpoint).into(),
                tweak: output.tweak.to_be_bytes(),
                amount: output.txout.value.into(),
                script: output.txout.script_pubkey.to_bytes(),
                label: output.label.as_ref().map(|l| l.as_inner().to_be_bytes()),
            })
            .collect();
        mapped.sort_by(|a, b| {
            (&a.outpoint.txid, a.outpoint.vout).cmp(&(&b.outpoint.txid, b.outpoint.vout))
        });
        mapped
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::str::FromStr;

    use spdk_wallet::bitcoin::secp256k1::Scalar;
    use spdk_wallet::bitcoin::{Amount, OutPoint, ScriptBuf, Txid};
    use spdk_wallet::scanner::DiscoveredOutput;

    use super::*;

    fn utxo(txid_hex: &str, vout: u32, value_sat: u64) -> (OutPoint, DiscoveredOutput) {
        (
            OutPoint {
                txid: Txid::from_str(txid_hex).unwrap(),
                vout,
            },
            DiscoveredOutput {
                txout: TxOut {
                    value: Amount::from_sat(value_sat),
                    // a minimal valid p2tr script: OP_1 <32 bytes>
                    script_pubkey: ScriptBuf::from_hex(
                        "51200102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
                    )
                    .unwrap(),
                },
                tweak: Scalar::from_be_bytes([0x42; 32]).unwrap(),
                label: None,
            },
        )
    }

    #[test]
    fn from_utxo_map_orders_deterministically() {
        let mut map = HashMap::new();
        // inserted out of order on purpose: HashMap iteration order must not
        // leak into the event stream (stable wire shape for tests/consumers).
        let (op1, out1) = utxo(
            "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16",
            0,
            21_000,
        );
        let (op2, out2) = utxo(
            "a1075db55d416d3ca199f55b9345e16c5cf302fc80e9d5fbf5d48d0000000000",
            3,
            5_000,
        );
        let (op3, out3) = utxo(
            "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16",
            2,
            700,
        );
        map.insert(op1, out1);
        map.insert(op2, out2);
        map.insert(op3, out3);

        let outs = OwnedOutput::from_utxo_map(&map);

        let keys: Vec<(String, u32)> = outs
            .iter()
            .map(|o| (o.outpoint.txid.clone(), o.outpoint.vout))
            .collect();
        assert_eq!(
            keys,
            vec![
                (
                    "a1075db55d416d3ca199f55b9345e16c5cf302fc80e9d5fbf5d48d0000000000".to_string(),
                    3
                ),
                (
                    "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16".to_string(),
                    0
                ),
                (
                    "f4184fc596403b9d638783cf57adfe4c75c605f6356fbc91338530e9831e9e16".to_string(),
                    2
                ),
            ]
        );
        assert_eq!(outs.len(), 3);
    }
}
