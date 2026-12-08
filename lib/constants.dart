import 'package:danawallet/data/enums/amount_display_unit.dart';
import 'package:danawallet/data/enums/fiat_currency.dart';
import 'package:flutter/services.dart';

// The default blindbit backend used
const String defaultMainnet = "https://silentpayments.dev/blindbit/mainnet";
const String defaultTestnet = "https://silentpayments.dev/blindbit/testnet";
const String defaultSignet = "https://silentpayments.dev/blindbit/signet";
const String defaultRegtest = "https://silentpayments.dev/blindbit/regtest";

// The default block explorer base URL per network (null for regtest)
const String defaultBlockExplorerMainnet = "https://mempool.space";
const String defaultBlockExplorerTestnet = "https://mempool.space/testnet";
const String defaultBlockExplorerSignet = "https://mempool.space/signet";

// Default birthday, this value is based on the first Dana release
final DateTime defaultBirthday = DateTime.utc(2025, 6, 1);

// minimum birthday allowed during recovery. This value is set to the moment BIP352 got merged,
// see: https://github.com/bitcoin/bips/pull/1458
final DateTime minimumAllowedBirthday = DateTime.utc(2024, 5, 8);

// default dust limit. this is used in syncing, as well as sending
// for syncing, amounts < dust limit will be ignored
// for sending, the user needs to send a minimum of >= dust
const int defaultDustLimit = 600;

// default fiat currency
const FiatCurrency defaultCurrency = FiatCurrency.usd;

// Exchange rate older than this is considered stale in the spend flow.
const Duration staleExchangeRateThreshold = Duration(hours: 1);

// colors
const Color danaBlue = Color.fromARGB(255, 10, 109, 214);

// number of decimals in 1 btc
const int bitcoinUnits = 8;
// String that displays when amount is hidden
const String hideAmountFormat = "*****";

// the in-production name server, only used on live flavors with mainnet
const String nameServerLive = "https://nameserver.danawallet.app/v1";
// name server for other flavors that use mainnet
const String nameServerDevMainnet =
    "https://main.dev.nameserver.danawallet.app/v1";
// name server for other flavors that user testnet/signet
const String nameServerDevTestnet =
    "https://test.dev.nameserver.danawallet.app/v1";

// Cloudflare DNS-over-HTTPS JSON API used for BIP-353 TXT lookups
const String dnsOverHttpsEndpoint = "https://cloudflare-dns.com/dns-query";

// Message keys sent to the main isolate from the foreground sync service.
const String bgKeyStartHeight = 'startHeight';
const String bgKeyEndHeight = 'endHeight';
const String bgKeyComplete = 'complete';
const String bgKeyRefresh = 'refresh';

/// Typed refresh request crossing the foreground-service -> main isolate
/// boundary on [bgKeyRefresh]. Replaces the untyped bool that previously
/// rode this key: sender and receiver could attach different meanings to
/// the same bool across the Map<String, dynamic> boundary — the root
/// cause class of the 4494028 stale-balance bug.
enum RefreshKind {
  /// Re-read owned outputs, history and balance from the DB (full repaint;
  /// what frigate graduation must request).
  full,

  /// Skip the DB re-read; only the in-memory last-sync state is refreshed.
  lastSyncOnly;

  /// Wire encoding across the isolate boundary: enums are not sendable
  /// across isolate ports, so the kind travels as its name string inside
  /// the message map.
  String get wireName {
    switch (this) {
      case RefreshKind.full:
        return 'full';
      case RefreshKind.lastSyncOnly:
        return 'lastSyncOnly';
    }
  }

  /// Parses a wire payload; returns null for anything that is not a valid
  /// kind name (untyped payloads from a stale sender are dropped, never
  /// misinterpreted as a kind).
  static RefreshKind? tryFromWire(Object? raw) {
    if (raw is! String) return null;
    for (final kind in RefreshKind.values) {
      if (kind.wireName == raw) return kind;
    }
    return null;
  }
}

const String bgKeyInterrupt = 'interrupt';
const String bgKeyFatalError = 'fatalError';

/// The foreground service processed a frigate event and wrote sync state —
/// the app re-reads the registry/balance from the DB (B2.2: the app READS
/// existing state, it does not rescan).
const String bgKeyFrigateRefresh = 'frigateRefresh';

/// The foreground service forwards the scanner's live chain tip on this key
/// (B4.5, defect C of the 2026-11-30 clean-stack run): the subscription and
/// its `Tip` events live in the service isolate (B2.1), but the UI tip lives
/// in the main isolate's ChainState — without this message the home-screen
/// tip stays at whatever the blindbit poll last reported (on the rig: the
/// wallet's birthday checkpoint, 13k blocks behind).
const String bgKeyChainTip = 'chainTip';

/// Typed wire contract for the [bgKeyChainTip] payload (the RefreshKind
/// pattern): the tip height crosses the isolate boundary as a positive int.
/// [tryFromWire] returns null for anything else — a wrong-typed or
/// non-positive payload from a stale sender is dropped loudly, never
/// misinterpreted as a tip height.
final class ChainTipWire {
  static int? tryFromWire(Object? raw) {
    if (raw is! int) return null;
    if (raw <= 0) return null;
    return raw;
  }
}

// Message keys sent to the background sync service from the main isolate.
const String bgKeySync = 'sync';

/// B1.7: main isolate -> foreground service: apply the committed chain
/// backend — the service host stops its current scanner and starts the one
/// the freshly committed settings name, WITHOUT releasing the writer lease.
/// Supersedes R11's bgKeyRestartFrigate (owner ruling 2026-12-06): the swap
/// covers both save directions and coexistence of the two commands would be
/// an unsafe double-trigger race on the single subscription controller.
const String bgKeyApplyBackend = 'applyBackend';

/// t_6eac146a (F-R12b silent-success): background service -> main isolate:
/// the requested apply FINISHED. Value is a bool — true when the scanner
/// swap completed, false when it failed (e.g. the M-a drain timeout leaves
/// the slot empty). Without this message a "delivered" request whose swap
/// then fails is invisible to the UI.
const String bgKeyApplyBackendResult = 'applyBackendResult';

/// Correlates an apply request with its outcome (dsh B-1/M-4, t_6eac146a):
/// the send carries the request id, the outcome echoes it. An outcome
/// whose id is unknown or already timed out is logged and dropped — it can
/// never resolve the wrong request.
const String bgKeyApplyBackendId = 'applyBackendId';

// Enforce english convention for amounts inputs
const String decimalSeparator = '.';
const String groupSeparator = ',';

// Amount display symbols
// ₿ is U+20BF, a standard Unicode character — no custom font needed
const String btcSymbol = '₿';
// Satoshi symbol glyphs live in the SatoshiSymbol font (Private Use Area)
// U+E007 = satoshisymbol-solid, U+E000 = satoshisymbol-outline
const String satSymbol = '\uE007';
const String satSymbolOutline = '\uE000';
const String satFontFamily = 'SatoshiSymbol';

const AmountDisplayUnit defaultAmountDisplayUnit = AmountDisplayUnit.btc;
