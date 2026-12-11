// Wallet-wipe resets the chain-backend config surface (t_ec217a9a, R15).
//
// OWNER RULING (2026-12-02): wiping the wallet must reset the chain backend
// setting to default. Before the ruling, SettingsRepository.resetAll()'s
// allowlist left `chainbackend`, `frigateurl`, `frigatepublic` and
// `frigateelectrumurl` on the device — so after wipe + new wallet the R13
// derivation ("frigate URL configured, backend never committed: the default
// resolves to the frigate backend") silently re-selected frigate for the NEW
// wallet, with zero user-visible setup steps. For a wallet whose frigate URL
// was declared PUBLIC that is a silent re-doxx of the fresh wallet to the
// same instance (owner clarification 2026-12-02: full clear is the safe
// default — R15).
//
// R15 semantics pinned here, at the repository getters (the same surface the
// sync engine, subscription controller and broadcast router read):
//   1. resetAll() clears the ENTIRE chain-backend config surface: the
//      committed selection, the frigate URL, the public/private declaration
//      and the frigateelectrumurl override;
//   2. post-reset fresh state derives blindbit (B1.1) — the R13 frigate
//      derivation needs a URL, and there is none anymore;
//   3. the per-wallet warning ack is still cleared (B5.4: one warning per
//      wallet) while the B8.4 disclosure record is NOT touched here — it
//      lives in FrigateDisclosureRepository and survives reset by design
//      (pinned by test/repositories/frigate_disclosure_test.dart).
//
// ignore_for_file: unimplemented_noSuchMethod

import 'package:danawallet/repositories/settings_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // SharedPreferencesAsync captures its platform instance at construction and
  // the SettingsRepository singleton builds its wrapper on first use — the
  // platform is therefore assigned ONCE here and every seed/read goes through
  // SettingsRepository.instance.prefs (the same captured store), never by
  // reassigning the platform per test (see the gate test's NOTE).
  setUpAll(() {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData(const {});
  });

  /// A wallet that had configured frigate as a PUBLIC backend and committed
  /// it, plus a used electrum override and a burned warning ack.
  setUp(() async {
    // Seeded through the repository's own setters (not raw keys) so the
    // test pins the setter/getter surface the app actually uses, then the
    // wipe clears that same surface (dsh review finding 1, t_ec217a9a).
    final settings = SettingsRepository.instance;
    final prefs = settings.prefs;
    await prefs.clear();
    await settings.setChainBackend(ChainBackendKind.frigate);
    await settings.setFrigateUrl('frigate.example:50002');
    await settings.setFrigatePublic(true);
    await settings.setFrigateElectrumUrl('electrs.example:60401');
    await settings.setBlindbitUrl('blindbit.example');
    await prefs.setBool('frigatewarningacked', true);
    await prefs.setString('unrelated_key', 'keepme');
  });

  test('wallet wipe clears the chain-backend config surface (R15): '
      'committed selection, frigate URL, declaration, electrum override',
      () async {
    final settings = SettingsRepository.instance;

    await settings.resetAll();

    expect(await settings.getFrigateUrl(), isNull,
        reason: 'a surviving frigate URL would silently re-doxx a new '
            'wallet declared public pre-wipe (R15, owner clarification)');
    expect(await settings.isFrigatePublic(), isFalse,
        reason: 'the public/private declaration is part of the cleared '
            'surface — fresh state is PRIVATE by default (B5.2)');
    expect(await settings.getFrigateElectrumUrl(), isNull,
        reason: 'the B3.6 electrum override is frigate setup config and '
            'must be re-entered deliberately');
    expect(await settings.getBlindbitUrl(), isNull,
        reason: 'the blindbit URL was already on the resetAll allowlist');
    expect(await settings.getChainBackend(), ChainBackendKind.blindbit,
        reason: 'the committed frigate selection must not survive the wipe');
  });

  test('post-reset fresh state with no URL derives blindbit — mirror of the '
      'B1.1 gate leg against the R13 frigate derivation', () async {
    final settings = SettingsRepository.instance;

    await settings.resetAll();

    // The R13 derivation ("frigate URL configured, backend never committed:
    // default resolves to frigate") must find NO URL after a wipe, so the
    // B1.1 default stands for the new wallet.
    expect(await settings.getFrigateUrl(), isNull);
    expect(await settings.getChainBackend(), ChainBackendKind.blindbit,
        reason: 'fresh state selects blindbit per B1.1 — the next sync '
            'start must resolve the default without an app restart');
  });

  test('the per-wallet warning ack is still cleared while the disclosure '
      'record surface is untouched by resetAll (B5.4/B8.4)', () async {
    final settings = SettingsRepository.instance;

    await settings.resetAll();

    // B5.4 leg, read through the SAME captured store the repository cleared:
    expect(await settings.prefs.getBool('frigatewarningacked'), isNull,
        reason: 'B5.4: the one-time public warning is PER WALLET — a new '
            'wallet is warned again');
    // The B8.4 disclosure record lives in FrigateDisclosureRepository and is
    // never cleared by resetAll (pinned by
    // test/repositories/frigate_disclosure_test.dart::entries survive wallet
    // reset). Asserted here at the settings surface: resetAll stays scoped —
    // no key outside the allowlisted set is removed.
    expect(await settings.prefs.getString('unrelated_key'), 'keepme');
  });
}
