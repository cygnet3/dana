import 'package:bitcoin_ui/bitcoin_ui.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/screens/onboarding/introduction.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/contacts_state.dart';
import 'package:danawallet/states/display_preferences_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/home_state.dart';
import 'package:danawallet/services/foreground_sync_service.dart';
import 'package:danawallet/services/sync_orchestrator.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:danawallet/widgets/buttons/footer/footer_button.dart';
import 'package:danawallet/widgets/icons/circular_icon.dart';
import 'package:danawallet/widgets/skeletons/screen_skeleton.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

const Color pageColor = Colors.redAccent;

const String titleText = "Wipe wallet from this device";
const String info1Text =
    "This cannot be undone. Your recovery phrase and all other wallet data will be erased from this device.";
const String info2Text =
    "Please make sure you have backed up your seed phrase beforehand!";
const String buttonText = "Wipe wallet";

class ConfirmWalletDeletionScreen extends StatelessWidget {
  const ConfirmWalletDeletionScreen({super.key});

  Future<void> onConfirmWipeWallet(BuildContext context) async {
    final walletState = Provider.of<WalletState>(context, listen: false);
    final homeState = Provider.of<HomeState>(context, listen: false);
    final chainState = Provider.of<ChainState>(context, listen: false);
    final orchestrator = Provider.of<SyncOrchestrator>(context, listen: false);
    final contacts = Provider.of<ContactsState>(context, listen: false);
    final displayPreferences =
        Provider.of<DisplayPreferencesState>(context, listen: false);
    final frigateState = Provider.of<FrigateState>(context, listen: false);

    await orchestrator.stop();
    // t_113b55d2: the reset must tear down the frigate subscription stack
    // unconditionally — the Rust-held subscription survives the DB wipe in
    // the fg-service isolate, and a subscription still held from the
    // pre-reset checkpoint gets the new wallet's re-subscribe-from-0
    // swallowed by the B1.3 warm-wake guard (pre-reset outputs never
    // replayed). Orchestrator.stop() only covers a tracked running service;
    // this covers the rest (stale service after an app restart, and the
    // Rust static itself).
    await teardownFrigateSyncStack();
    chainState.reset();
    await walletState.reset();
    await SettingsRepository.instance.resetAll();
    contacts.reset();
    homeState.reset();
    displayPreferences.reset();
    // t_e1a23b52: the B4.1 pending line is the IN-MEMORY
    // FrigateState.pendingBalanceSat — the registry wipe in
    // WalletState.reset does not touch it, and no candidate event can ever
    // fire post-wipe for the OLD tx (the new wallet's keys never match), so
    // the ghost balance would render until the next app restart.
    frigateState.reset();

    if (context.mounted) {
      Navigator.pushReplacement(context,
          MaterialPageRoute(builder: (context) => const IntroductionScreen()));
    }
  }

  @override
  Widget build(BuildContext context) {
    const icon = CircularIcon(
        icon: Icon(
          Icons.close,
          color: Colors.white,
          size: 20,
        ),
        radius: 25,
        color: pageColor);

    final header = Text(
      titleText,
      style: BitcoinTextStyle.title3(Bitcoin.black),
    );

    final text1 = Text(
      info1Text,
      style: BitcoinTextStyle.body3(Bitcoin.neutral8),
    );

    final text2 = Text(
      info2Text,
      style: BitcoinTextStyle.body3(Bitcoin.neutral8),
    );
    final items = Column(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        icon,
        header,
        text1,
        text2,
      ],
    );

    final body = Column(children: [
      Expanded(child: items),
      const Spacer(),
    ]);

    final footer = FooterButton(
      title: buttonText,
      onPressed: () => onConfirmWipeWallet(context),
      color: pageColor,
    );

    return ScreenSkeleton(
      body: body,
      showBackButton: true,
      footer: footer,
    );
  }
}
