import 'package:danawallet/data/enums/amount_display_unit.dart';
import 'package:danawallet/data/enums/fiat_currency.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _keyBlindbitUrl = "blindbiturl";
const String _keyChainBackend = "chainbackend";
const String _keyFrigateUrl = "frigateurl";
const String _keyFrigatePublic = "frigatepublic";
const String _keyFrigateElectrumUrl = "frigateelectrumurl";

/// B5.3/B5.4: the per-wallet one-time public-warning ack key. Cleared with
/// the wallet (resetAll) so a NEW wallet gets its own warning; the
/// disclosure log (in FrigateDisclosureRepository) is permanent and never
/// cleared.
const String keyFrigateWarningAcked = "frigatewarningacked";
const String _keyDustLimit = "dustlimit";
const String _keyFiatCurrency = "fiatcurrency";
const String _keyBlockExplorerUrl = "blockexplorerurl";
const String _keyAmountDisplayUnit = "amountdisplayunit";

/// Which server the chain-backend screen last committed.
///
/// Unset keeps an existing Frigate URL active, so installs that already
/// configured Frigate do not lose the subscription. Otherwise Blindbit.
enum ChainBackendKind {
  blindbit,
  frigate,
}

class SettingsRepository {
  final SharedPreferencesAsync prefs = SharedPreferencesAsync();

  // private constructor
  SettingsRepository._();

  // singleton instance
  static final instance = SettingsRepository._();

  Future<void> resetAll() async {
    // R15 (owner ruling 2026-12-02, t_ec217a9a): the chain-backend config
    // surface is cleared WITH the wallet. Before R15 the frigate keys
    // survived the wipe and the R13 derivation silently re-selected the
    // frigate backend for the NEW wallet from the surviving URL — for a URL
    // declared public (B5.2) that re-doxxes the fresh wallet to the same
    // instance with zero user-visible setup steps. Post-reset the app is
    // back at the B1.1 blindbit default; any frigate backend requires
    // deliberate re-setup. The B8.4 disclosure record (FrigateDisclosure-
    // Repository) is a different store and still survives reset by design.
    await prefs.clear(allowList: {
      _keyBlindbitUrl,
      _keyChainBackend,
      _keyFrigateUrl,
      _keyFrigatePublic,
      _keyFrigateElectrumUrl,
      _keyDustLimit,
      _keyFiatCurrency,
      _keyBlockExplorerUrl,
      _keyAmountDisplayUnit,
      // B5.4: the one-time warning is PER WALLET — a new wallet is warned
      // again. The disclosure record is permanent and never cleared here.
      keyFrigateWarningAcked,
    });
  }

  Future<void> setBlindbitUrl(String? url) async {
    if (url != null) {
      return await prefs.setString(_keyBlindbitUrl, url);
    } else {
      return await prefs.remove(_keyBlindbitUrl);
    }
  }

  Future<String?> getBlindbitUrl() async {
    return await prefs.getString(_keyBlindbitUrl);
  }

  Future<void> setChainBackend(ChainBackendKind kind) async {
    await prefs.setString(_keyChainBackend, kind.name);
  }

  /// The committed choice. A missing value follows a configured Frigate URL
  /// so a wallet that already synced through Frigate keeps doing so.
  Future<ChainBackendKind> getChainBackend() async {
    final stored = await prefs.getString(_keyChainBackend);
    if (stored == ChainBackendKind.frigate.name) {
      return ChainBackendKind.frigate;
    }
    if (stored == ChainBackendKind.blindbit.name) {
      return ChainBackendKind.blindbit;
    }
    final frigateUrl = await getFrigateUrl();
    if (frigateUrl != null && frigateUrl.isNotEmpty) {
      return ChainBackendKind.frigate;
    }
    return ChainBackendKind.blindbit;
  }

  Future<void> setFrigateUrl(String? url) async {
    if (url == null) {
      return await prefs.remove(_keyFrigateUrl);
    } else {
      return await prefs.setString(_keyFrigateUrl, url);
    }
  }

  /// Frigate backend host:port for the frigate sync path (phase 2 plumbing;
  /// the declaration/probe UI is R7 per B5.1). Null = frigate not configured.
  Future<String?> getFrigateUrl() async {
    return await prefs.getString(_keyFrigateUrl);
  }

  Future<void> setFrigatePublic(bool? isPublic) async {
    if (isPublic == null) {
      return await prefs.remove(_keyFrigatePublic);
    } else {
      return await prefs.setBool(_keyFrigatePublic, isPublic);
    }
  }

  /// B5.2: per-URL public/private declaration. Null/unset = PRIVATE —
  /// public is always opt-in, never a default or a promotion.
  Future<bool> isFrigatePublic() async {
    return await prefs.getBool(_keyFrigatePublic) ?? false;
  }

  Future<void> setFrigateElectrumUrl(String? url) async {
    if (url == null) {
      return await prefs.remove(_keyFrigateElectrumUrl);
    } else {
      return await prefs.setString(_keyFrigateElectrumUrl, url);
    }
  }

  /// Electrum-compatible API endpoint (host:port) for the phase-3
  /// confirmation tracking (B3.6): the wallet's configured blindbit
  /// electrum-compatible API, with a self-hosted electrs as the advanced
  /// override value. Declaration UI is R7 (same pattern as frigateurl).
  /// Null = phase 3 not configured.
  Future<String?> getFrigateElectrumUrl() async {
    return await prefs.getString(_keyFrigateElectrumUrl);
  }

  Future<void> setBlockExplorerUrl(String? url) async {
    if (url != null) {
      return await prefs.setString(_keyBlockExplorerUrl, url);
    } else {
      return await prefs.remove(_keyBlockExplorerUrl);
    }
  }

  Future<String?> getBlockExplorerUrl() async {
    return await prefs.getString(_keyBlockExplorerUrl);
  }

  Future<void> setDustLimit(int? value) async {
    if (value != null) {
      return await prefs.setInt(_keyDustLimit, value);
    } else {
      return await prefs.remove(_keyDustLimit);
    }
  }

  Future<int?> getDustLimit() async {
    return await prefs.getInt(_keyDustLimit);
  }

  Future<void> setFiatCurrency(FiatCurrency? currency) async {
    if (currency != null) {
      return await prefs.setString(_keyFiatCurrency, currency.name);
    } else {
      return await prefs.remove(_keyFiatCurrency);
    }
  }

  Future<FiatCurrency?> getFiatCurrency() async {
    final currency = await prefs.getString(_keyFiatCurrency);

    return currency != null ? FiatCurrency.values.byName(currency) : null;
  }

  Future<void> setAmountDisplayUnit(AmountDisplayUnit? unit) async {
    if (unit != null) {
      return await prefs.setString(_keyAmountDisplayUnit, unit.name);
    } else {
      return await prefs.remove(_keyAmountDisplayUnit);
    }
  }

  Future<AmountDisplayUnit?> getAmountDisplayUnit() async {
    final unit = await prefs.getString(_keyAmountDisplayUnit);

    return unit != null ? AmountDisplayUnit.values.byName(unit) : null;
  }
}
