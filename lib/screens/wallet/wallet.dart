import 'package:bitcoin_ui/bitcoin_ui.dart';
import 'package:danawallet/constants.dart';
import 'package:danawallet/data/enums/amount_display_unit.dart';
import 'package:danawallet/data/models/bip353_address.dart';
import 'package:danawallet/data/models/contact.dart';
import 'package:danawallet/extensions/api_amount.dart';
import 'package:danawallet/extensions/payment_code.dart';
import 'package:danawallet/extensions/network.dart';
import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/data/models/recorded_transaction.dart';
import 'package:danawallet/global_functions.dart';
import 'package:danawallet/screens/home/user_overview.dart';
import 'package:danawallet/widgets/sheets/app_bottom_sheet_shell.dart';
import 'package:danawallet/widgets/wallet/unconfirmed_balance_line.dart';
import 'package:danawallet/widgets/sheets/sheet_handle_bar.dart';
import 'package:danawallet/widgets/sheets/show_app_bottom_sheet.dart';
import 'package:danawallet/screens/spend/choose_recipient.dart';
import 'package:danawallet/screens/home/wallet/transaction_details.dart';
import 'package:danawallet/states/chain_state.dart';
import 'package:danawallet/states/contacts_state.dart';
import 'package:danawallet/states/display_preferences_state.dart';
import 'package:danawallet/states/fiat_exchange_rate_state.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/states/sync_progress_state.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:danawallet/widgets/alerts/inline_warning_banner.dart';
import 'package:danawallet/widgets/buttons/footer/footer_button.dart';
import 'package:danawallet/widgets/skeletons/main_screen_skeleton.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

class WalletScreen extends StatefulWidget {
  const WalletScreen({super.key});

  @override
  WalletScreenState createState() => WalletScreenState();
}

class WalletScreenState extends State<WalletScreen> {
  bool hideAmount = false;

  Widget buildSyncProgress(double? syncProgress) {
    return Row(
      children: [
        if (syncProgress != null)
          SizedBox(
              width: 40,
              child: Text('${(syncProgress * 100.0).toStringAsFixed(0)} %',
                  textAlign: TextAlign.right,
                  style: BitcoinTextStyle.body5(Bitcoin.neutral7))),
        const SizedBox(
          width: 5,
        ),
        Expanded(
          child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                valueColor: AlwaysStoppedAnimation(Bitcoin.blue),
                backgroundColor: Bitcoin.neutral4,
                value: syncProgress,
                minHeight: 6.0,
              )),
        ),
        const SizedBox(
          width: 20,
        ),
        Image(
          width: 20.0,
          image: const AssetImage("icons/2.0x/caret_right.png",
              package: "bitcoin_ui"),
          color: Bitcoin.neutral7,
        )
      ],
    );
  }

  Widget buildOfflineStatus(ChainState chainState) {
    return InlineWarningBanner(
      icon: Icons.cloud_off,
      message: 'Sync offline - balance may be outdated',
      actionLabel: 'Retry',
      onActionPressed: () => _retryChainConnection(chainState),
    );
  }

  /// B4.4: explicit banner while the frigate backend is unreachable — no
  /// crash, no data loss, no silent fallback; clears on the next successful
  /// interaction (the subscription's first live event after recovery).
  Widget buildFrigateUnreachableBanner() {
    return const InlineWarningBanner(
      icon: Icons.cloud_off,
      message: 'Frigate unreachable — will retry',
    );
  }

  Future<void> _retryChainConnection(ChainState chainState) async {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation(Bitcoin.white),
              ),
            ),
            const SizedBox(width: 12),
            const Text('Retrying connection...'),
          ],
        ),
        duration: const Duration(seconds: 2),
      ),
    );

    final success = await chainState.reconnect();

    if (!mounted) return;

    ScaffoldMessenger.of(context).clearSnackBars();

    if (success) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(Icons.check_circle, color: Bitcoin.green, size: 16),
              const SizedBox(width: 8),
              const Text('Successfully reconnected!'),
            ],
          ),
          backgroundColor: Bitcoin.green.withValues(alpha: 0.1),
          duration: const Duration(seconds: 3),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Row(
            children: [
              Icon(Icons.error_outline, color: Bitcoin.orange, size: 16),
              const SizedBox(width: 8),
              const Text('Still unable to connect. Please try again later.'),
            ],
          ),
          backgroundColor: Bitcoin.red.withValues(alpha: 0.8),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Widget buildAmountDisplay(
      Amount amount,
      FiatExchangeRateState exchangeRate,
      AmountDisplayUnit bitcoinUnit,
      DisplayPreferencesState displayPreference) {
    String btcAmount =
        hideAmount ? hideAmountFormat : amount.display(bitcoinUnit);

    String fiatAmount = hideAmount
        ? hideAmountFormat
        : exchangeRate.displayFiat(amount, displayPreference.fiatCurrency);

    return GestureDetector(
      onTap: () => setState(() {
        hideAmount = !hideAmount;
      }),
      child: Column(
        children: [
          Text(
            btcAmount,
            style: BitcoinTextStyle.body1(Bitcoin.neutral8).apply(
                fontSizeDelta: 3,
                fontFeatures: [const FontFeature.slashedZero()]),
          ),
          Text(
            fiatAmount,
            style: BitcoinTextStyle.body3(Bitcoin.neutral6)
                .apply(fontFeatures: [const FontFeature.slashedZero()]),
          ),
        ],
      ),
    );
  }

  ListTile toListTile(
      RecordedTransaction tx,
      FiatExchangeRateState exchangeRate,
      AmountDisplayUnit bitcoinUnit,
      DisplayPreferencesState displayPreference) {
    Color? color;
    String amount;
    String amountprefix;
    String amountFiat;
    Widget? leadingWidget;
    String? title = tx.note?.trimLeft();
    String date;

    final contactsState = Provider.of<ContactsState>(context);

    switch (tx) {
      case RecordedTransactionIncoming incoming:
        title ??= 'Incoming';
        date = incoming.confirmationHeight?.toString() ?? 'Unconfirmed';
        color = Bitcoin.green;
        amount = hideAmount
            ? hideAmountFormat
            : incoming.amount.display(bitcoinUnit);
        amountprefix = '+';
        amountFiat = hideAmount
            ? hideAmountFormat
            : exchangeRate.displayFiat(
                incoming.amount, displayPreference.fiatCurrency);
        leadingWidget = Image(
            image: const AssetImage("icons/receive.png", package: "bitcoin_ui"),
            color: Bitcoin.neutral3Dark);
      case RecordedTransactionOutgoing outgoing:
        final recipient = outgoing.recipients.isNotEmpty
            ? outgoing.recipients[0].paymentCode
            : null;
        if (recipient != null) {
          final silentPaymentCode = recipient.silentPaymentCode();
          if (silentPaymentCode != null) {
            final contact =
                contactsState.getContactByPaymentCode(silentPaymentCode);
            if (contact != null) {
              leadingWidget = contact.avatar(20);
              title = contact.displayName;
            }
          }
          // if not a known contact, use a chunked payment code format
          title ??= recipient.chunked(
              context, BitcoinTextStyle.body4(Bitcoin.black), 0.53);
        } else {
          // outgoing transactions with no recipients are send-to-self transactions
          title ??= "Send-to-Self";
        }
        leadingWidget ??= Image(
            image: const AssetImage("icons/send.png", package: "bitcoin_ui"),
            color: Bitcoin.neutral3Dark);
        date = outgoing.confirmationHeight?.toString() ?? 'Unconfirmed';
        if (outgoing.confirmationHeight == null) {
          color = Bitcoin.neutral4;
        } else {
          color = Bitcoin.red;
        }
        amount = hideAmount
            ? hideAmountFormat
            : outgoing.totalOutgoing().display(bitcoinUnit);
        amountprefix = '-';
        amountFiat = hideAmount
            ? hideAmountFormat
            : exchangeRate.displayFiat(
                outgoing.totalOutgoing(), displayPreference.fiatCurrency);
      case RecordedTransactionUnknownOutgoing unknown:
        title ??= "Unknown";
        date = unknown.confirmationHeight.toString();
        color = Bitcoin.red;
        amount =
            hideAmount ? hideAmountFormat : unknown.amount.display(bitcoinUnit);
        amountprefix = '-';
        amountFiat = hideAmount
            ? hideAmountFormat
            : exchangeRate.displayFiat(
                unknown.amount, displayPreference.fiatCurrency);
        leadingWidget = Image(
            image: const AssetImage("icons/send.png", package: "bitcoin_ui"),
            color: Bitcoin.neutral3Dark);
    }
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: leadingWidget,
      title: Row(
        children: [
          if (tx.note != null)
            Padding(
                padding: const EdgeInsetsGeometry.only(right: 2),
                child: Icon(Icons.sticky_note_2_outlined,
                    color: Colors.grey[600])),
          Expanded(
              child: Text(
            title,
            overflow: TextOverflow.fade,
            maxLines: 1,
            style: BitcoinTextStyle.body4(Bitcoin.black),
          )),
          Text('$amountprefix $amount', style: BitcoinTextStyle.body4(color)),
        ],
      ),
      subtitle: Row(
        children: [
          Text(date, style: BitcoinTextStyle.body5(Bitcoin.neutral7)),
          const Spacer(),
          Text(amountFiat, style: BitcoinTextStyle.body5(Bitcoin.neutral7)),
        ],
      ),
      onTap: () {
        goToScreen(context, TransactionDetailsScreen(transactionId: tx.id));
      },
    );
  }

  void _showFullTransactionHistory(
      List<RecordedTransaction> transactions,
      FiatExchangeRateState exchangeRate,
      AmountDisplayUnit bitcoinUnit,
      DisplayPreferencesState displayPreference) {
    showAppBottomSheet(
      context: context,
      builder: (context) => DraggableScrollableSheet(
        initialChildSize: 0.9,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        builder: (context, scrollController) => Container(
          decoration: BoxDecoration(
            color: Theme.of(context).scaffoldBackgroundColor,
            borderRadius: AppBottomSheetShell.borderRadius,
          ),
          child: Column(
            children: [
              const SheetHandleBar(margin: EdgeInsets.only(top: 12)),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'All transactions',
                      style: BitcoinTextStyle.body2(Bitcoin.neutral8)
                          .apply(fontWeightDelta: 2),
                    ),
                    GestureDetector(
                      onTap: () => Navigator.pop(context),
                      child: Icon(Icons.close, color: Bitcoin.neutral7),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              // Transaction list
              Expanded(
                child: transactions.isEmpty
                    ? Center(
                        child: Text('No transactions yet.',
                            style: BitcoinTextStyle.body3(Bitcoin.neutral6)))
                    : ListView.separated(
                        controller: scrollController,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        separatorBuilder: (BuildContext context, int index) =>
                            const Divider(),
                        itemCount: transactions.length,
                        itemBuilder: (context, index) {
                          return toListTile(transactions[index], exchangeRate,
                              bitcoinUnit, displayPreference);
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildTransactionHistory(
      List<RecordedTransaction> transactions,
      FiatExchangeRateState exchangeRate,
      AmountDisplayUnit bitcoinUnit,
      DisplayPreferencesState displayPreference) {
    if (transactions.isEmpty) {
      return Center(
          child: Text('No transactions yet.',
              style: BitcoinTextStyle.body3(Bitcoin.neutral6)));
    }

    final preview = transactions.take(3).toList();
    final remaining = transactions.length - preview.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Recent transactions',
          style: BitcoinTextStyle.body2(Bitcoin.neutral8)
              .apply(fontWeightDelta: 2),
        ),
        ...List.generate(preview.length, (index) {
          return Column(
            children: [
              if (index > 0) const Divider(height: 1),
              toListTile(
                  preview[index], exchangeRate, bitcoinUnit, displayPreference),
            ],
          );
        }),
        if (remaining > 0) ...[
          const Divider(height: 1),
          GestureDetector(
            onTap: () => _showFullTransactionHistory(
                transactions, exchangeRate, bitcoinUnit, displayPreference),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                'See $remaining more ${remaining == 1 ? 'entry' : 'entries'}',
                style: BitcoinTextStyle.body4(Bitcoin.blue),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget buildBottomButtons(String address) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 0, vertical: 5),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          Expanded(
            child: FooterButton(
              prefixImage:
                  const AssetImage("icons/send.png", package: "bitcoin_ui"),
              title: 'Pay',
              onPressed: () =>
                  goToScreen(context, const ChooseRecipientScreen()),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildAddressBox(String label, String address, bool isDanaAddress) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: BitcoinTextStyle.body4(Bitcoin.neutral7),
        ),
        const SizedBox(height: 8),
        GestureDetector(
          onTap: () {
            Clipboard.setData(ClipboardData(text: address));
            HapticFeedback.lightImpact();
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Row(
                  children: [
                    Icon(Icons.check_circle, color: Bitcoin.white, size: 16),
                    const SizedBox(width: 8),
                    const Text('Address copied to clipboard'),
                  ],
                ),
                backgroundColor: Bitcoin.green.withValues(alpha: 0.8),
                duration: const Duration(seconds: 2),
              ),
            );
          },
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Bitcoin.neutral3,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              children: [
                Expanded(
                  child: isDanaAddress
                      ? Bip353Address.fromString(address).asRichText(15.0)
                      : addressAsRichText(address, 14.0),
                ),
                const SizedBox(width: 8),
                Icon(Icons.copy, size: 16, color: Bitcoin.neutral7),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget buildFundingScreen(String silentPaymentAddress, String? danaAddress,
      SyncProgressState syncProgress, ChainState chainState) {
    final frigateState = Provider.of<FrigateState>(context);
    return Column(
      children: [
        // Show sync progress when actively scanning
        Visibility(
            visible: syncProgress.isSyncing,
            maintainAnimation: true,
            maintainSize: true,
            maintainState: true,
            child: buildSyncProgress(syncProgress.progress)),
        // frigate catch-up progress (B4.3): indeterminate until the scanner
        // reports progress, hidden at CaughtUp, never interpolated
        Visibility(
            visible: frigateState.catchUpBarVisible,
            maintainAnimation: true,
            maintainSize: true,
            maintainState: true,
            child: buildSyncProgress(frigateState.catchUpProgress)),
        // Show offline status when chain sync has connection issues
        Visibility(
            visible: !chainState.available,
            maintainAnimation: true,
            maintainSize: true,
            maintainState: true,
            child: buildOfflineStatus(chainState)),
        // frigate backend unreachable (B4.4)
        Visibility(
            visible: frigateState.backendUnreachable,
            maintainAnimation: true,
            maintainSize: true,
            maintainState: true,
            child: buildFrigateUnreachableBanner()),
        const SizedBox(height: 20.0),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 4.0),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  // Icon: arrow down in a box, blue
                  Container(
                    width: 80,
                    height: 80,
                    decoration: BoxDecoration(
                      color: Bitcoin.blue.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Center(
                      child: Image(
                        width: 40,
                        height: 40,
                        image: const AssetImage("icons/receive.png",
                            package: "bitcoin_ui"),
                        color: Bitcoin.blue,
                      ),
                    ),
                  ),
                  const SizedBox(height: 24),
                  // Title
                  Text(
                    'Fund your wallet',
                    style: BitcoinTextStyle.body1(Bitcoin.neutral8).apply(
                      fontSizeDelta: 2,
                      fontWeightDelta: 2,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  // Subtitle
                  Text(
                    'Your balance is 0 at the moment. Share your Dana address and get donations or fund your wallet to donate to others',
                    style: BitcoinTextStyle.body3(Bitcoin.neutral7),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 32),
                  // Dana address box (if available)
                  if (danaAddress != null) ...[
                    buildAddressBox('Your Dana Address', danaAddress, true),
                    const SizedBox(height: 20),
                  ],
                  // Silent payment address box, only show this if dana address is not present
                  if (danaAddress == null)
                    buildAddressBox('Your Silent Payment Address',
                        silentPaymentAddress, false),
                  const SizedBox(height: 24),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  AppBar buildAppBar(Contact youContact, Color networkColor) {
    return AppBar(
      toolbarHeight: 70,
      leading: isLiveEnv
          ? null
          : Center(
              child: Image(
              width: 45.0,
              height: 45.0,
              fit: BoxFit.fitHeight,
              image: const AssetImage("icons/3.0x/bitcoin_circle.png",
                  package: "bitcoin_ui"),
              color: networkColor,
            )),
      forceMaterialTransparency: true,
      title: Row(
        children: [
          const Spacer(),
          GestureDetector(
              onTap: () => showAppBottomSheet(
                  context: context,
                  builder: (_) => AppBottomSheetShell(
                        child: UserOverviewScreen(
                          youContact: youContact,
                        ),
                      )),
              child: Center(child: youContact.avatar(20))),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final walletState = Provider.of<WalletState>(context);
    final contacts = Provider.of<ContactsState>(context, listen: false);
    final exchangeRate = Provider.of<FiatExchangeRateState>(context);
    final syncProgress = Provider.of<SyncProgressState>(context);
    final chainState = Provider.of<ChainState>(context);
    final displayPreference = Provider.of<DisplayPreferencesState>(context);
    final frigateState = Provider.of<FrigateState>(context);
    final danaAddress = walletState.danaAddress;

    final youContact = contacts.getYouContact();

    Amount amount = walletState.amount + walletState.unconfirmedChange;

    bool isBalanceZero = amount.field0 == BigInt.zero;

    // Check if there's transaction history
    bool hasTransactionHistory = walletState.transactions.isNotEmpty;

    bool hasPendingTransactions = (frigateState.pendingBalanceSat != null &&
        frigateState.pendingBalanceSat! > 0);

    // Show funding screen only while the wallet is empty: zero balance, no
    // transaction history and no pending frigate candidates (F-fundscreen:
    // an unconfirmed push is wallet activity — the main screen renders it
    // through the B4.1 unconfirmed balance line).
    bool showFundingScreen =
        isBalanceZero && !hasTransactionHistory && !hasPendingTransactions;

    return MainScreenSkeleton(
      appBar: buildAppBar(youContact, walletState.network.toColor),
      body: showFundingScreen
          ? buildFundingScreen(
              walletState.receivePaymentCode.encode(),
              danaAddress?.toString(),
              syncProgress,
              chainState,
            )
          : Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Show sync progress when actively scanning
                Visibility(
                    visible: syncProgress.isSyncing,
                    maintainAnimation: true,
                    maintainSize: true,
                    maintainState: true,
                    child: buildSyncProgress(syncProgress.progress)),
                // Show offline status when chain sync has connection issues
                Visibility(
                    visible: !chainState.available,
                    maintainAnimation: true,
                    maintainSize: true,
                    maintainState: true,
                    child: buildOfflineStatus(chainState)),
                // frigate catch-up progress (B4.3): indeterminate until the
                // scanner reports progress, hidden at CaughtUp, never
                // interpolated
                Visibility(
                    visible: frigateState.catchUpBarVisible,
                    maintainAnimation: true,
                    maintainSize: true,
                    maintainState: true,
                    child: buildSyncProgress(frigateState.catchUpProgress)),
                // frigate backend unreachable (B4.4)
                Visibility(
                    visible: frigateState.backendUnreachable,
                    maintainAnimation: true,
                    maintainSize: true,
                    maintainState: true,
                    child: buildFrigateUnreachableBanner()),
                const SizedBox(height: 20.0),
                buildAmountDisplay(amount, exchangeRate,
                    displayPreference.amountDisplayUnit, displayPreference),
                // frigate unconfirmed balance (B4.1): absent when there are
                // no pending candidates; informational only (B4.2/B6.1).
                UnconfirmedBalanceLine(
                  pendingBalanceSat: frigateState.pendingBalanceSat,
                  unit: displayPreference.amountDisplayUnit,
                  hideAmount: hideAmount,
                ),
                const SizedBox(height: 20.0),
                const Spacer(),
                buildTransactionHistory(walletState.transactions, exchangeRate,
                    displayPreference.amountDisplayUnit, displayPreference),
                buildBottomButtons(walletState.receivePaymentCode.encode()),
                const SizedBox(
                  height: 20.0,
                ),
              ],
            ),
    );
  }
}
