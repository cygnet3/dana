import 'dart:async';
import 'package:danawallet/constants.dart';
import 'package:danawallet/data/models/bip353_address.dart';
import 'package:danawallet/exceptions.dart';
import 'package:danawallet/extensions/bip321_uri.dart';
import 'package:danawallet/extensions/date_time.dart';
import 'package:danawallet/extensions/network.dart';
import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/input_selection.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/recipient.dart';
import 'package:danawallet/generated/rust/api/structs/silent_payment_code.dart';
import 'package:danawallet/generated/rust/api/structs/unsigned_transaction.dart';
import 'package:danawallet/data/models/recorded_transaction.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/api/wallet/coin_selection.dart';
import 'package:danawallet/generated/rust/api/wallet/setup.dart';
import 'package:danawallet/repositories/mempool_api_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:danawallet/services/bip353_resolver.dart';
import 'package:danawallet/services/dana_address_service.dart';
import 'package:danawallet/utils/coin_selection.dart';
import 'package:flutter/material.dart';
import 'package:logger/logger.dart';

class WalletState extends ChangeNotifier {
  final walletRepository = WalletRepository.instance;
  final ownedOutputsRepository = OwnedOutputsRepository.instance;
  final transactionsRepository = TransactionsRepository.instance;

  // variables that never change (unless wallet is reset)
  late Network network;
  late SilentPaymentCode receivePaymentCode;
  late SilentPaymentCode changePaymentCode;
  DateTime? birthday; // birthday may not be known
  bool hasSeedPhrase = false;

  // variables that change
  late Amount amount;
  late Amount unconfirmedChange;
  late int? lastSync;

  // Cached data from SQLite (updated via _updateWalletState)
  late List<OwnedOutput> unspentOutputs;
  late List<OutPoint> outpointsToScan;
  late List<RecordedTransaction> transactions;

  // this variable may change in some exceptional cases
  Bip353Address? danaAddress;

  bool _initialized = false;

  // private constructor
  WalletState._();

  static WalletState create() {
    final instance = WalletState._();
    return instance;
  }

  Future<bool> initialize() async {
    _initialized = false;

    // we check if wallet data is present in database
    final wallet = await walletRepository.readWallet();

    // if not present, we have no wallet and return false
    if (wallet == null) {
      return false;
    }

    // since the wallet data is present, the following items must also be present
    network = await walletRepository.readNetwork();
    birthday = await _getBirthday();
    hasSeedPhrase = await walletRepository.hasSeedPhrase();
    danaAddress = await walletRepository.readDanaAddress();

    // we calculate these based on our wallet data (scan key, spend key, network)
    receivePaymentCode = wallet.getReceivingAddress();
    changePaymentCode = wallet.getChangeAddress();

    await _updateWalletState();

    // All late fields are now populated; stream events can be processed safely.
    _initialized = true;

    return true;
  }

  Future<void> refreshAfterSync({bool lastSyncOnly = false}) async {
    if (!_initialized) return;
    await _updateWalletState(lastSyncOnly: lastSyncOnly);
    notifyListeners();
  }

  Future<void> reset() async {
    _initialized = false;
    danaAddress = null;
    hasSeedPhrase = false;
    await transactionsRepository.reset();
    // this is redudant, but we do it to be sure
    await ownedOutputsRepository.reset();
    await walletRepository.reset();
  }

  Future<void> restoreWallet(
      Network network, String mnemonic, DateTime? birthday) async {
    await _restoreWallet(
      WalletSetupArgs(
          setupType: WalletSetupType.mnemonic(mnemonic), network: network),
      network,
      birthday,
    );
  }

  Future<void> restoreWalletFromDescriptor(
      Network network, String descriptor, DateTime? birthday) async {
    await _restoreWallet(
      WalletSetupArgs(
          setupType: WalletSetupType.descriptor(descriptor), network: network),
      network,
      birthday,
    );
  }

  Future<void> _restoreWallet(
      WalletSetupArgs args, Network network, DateTime? birthday) async {
    _initialized = false;
    final setupResult = SpWallet.setupWallet(setupArgs: args);
    final wallet = await walletRepository.setupWallet(
        setupResult, network, birthday, null);

    // fill current state variables
    receivePaymentCode = wallet.getReceivingAddress();
    changePaymentCode = wallet.getChangeAddress();
    this.birthday = birthday;
    this.network = network;
    hasSeedPhrase = setupResult.mnemonic != null;

    // lastSync will be initialized by chainState synchronization service
    lastSync = null;

    await _updateWalletState();
    _initialized = true;
  }

  Future<void> createNewWallet(Network network, int? currentTip) async {
    _initialized = false;
    final now = DateTime.now().toUtc();

    final args = WalletSetupArgs(
        setupType: const WalletSetupType.newWallet(), network: network);
    final setupResult = SpWallet.setupWallet(setupArgs: args);
    final wallet = await walletRepository.setupWallet(
        setupResult, network, now, currentTip);

    // fill current state variables
    receivePaymentCode = wallet.getReceivingAddress();
    changePaymentCode = wallet.getChangeAddress();
    birthday = now;
    hasSeedPhrase = setupResult.mnemonic != null;
    this.network = network;
    lastSync = currentTip;

    await _updateWalletState();
    _initialized = true;
  }

  Future<SpWallet> getWalletFromSecureStorage() async {
    final wallet = await walletRepository.readWallet();
    if (wallet != null) {
      return wallet;
    } else {
      throw Exception("No wallet in storage");
    }
  }

  Future<String?> getSeedPhraseFromSecureStorage() async {
    return await walletRepository.readSeedPhrase();
  }

  Future<DateTime?> _getBirthday() async {
    final storedBirthday = await walletRepository.readBirthday();
    if (storedBirthday == null) {
      // birthday is unknown (not provided during wallet recovery)
      return null;
    }

    if (storedBirthday.isAfter(minimumAllowedBirthday)) {
      // This is a timestamp, we can use it directly
      return storedBirthday;
    } else {
      // if the birthday is older than the minimum allowed birthday,
      // this value must be from an earlier version where we stored the birthday as a block height.
      // to fix this, we convert the stored birthday back to an integer,
      // and fetch the date from that block
      final blockHeight = storedBirthday.toSeconds();
      try {
        final mempoolApi = MempoolApiRepository(network: network);
        final block = await mempoolApi.getBlockForHash(
            await mempoolApi.getBlockHashForHeight(blockHeight));
        final newBirthday = block.timestamp.toDate();
        Logger().i("Resolved block height $blockHeight to date $newBirthday");
        // store converted birthday in persistent storage before returning
        await walletRepository.saveBirthday(newBirthday);
        return newBirthday;
      } catch (e) {
        Logger()
            .w("Error resolving block height $blockHeight to timestamp: $e");
        return null;
      }
    }
  }

  Future<void> resetToBirthday() async {
    await transactionsRepository.reset();

    // owned outputs should be deleted automatically, but we do it explicitly to be sure
    await ownedOutputsRepository.reset();

    // the sync service will handle setting the lastSync to the birthday height
    await walletRepository.saveLastSync(null);

    await _updateWalletState();
    notifyListeners();
  }

  Future<void> resetToSyncHeight(int height) async {
    await transactionsRepository.deleteTransactionsAboveHeight(height);
    // note: owned outputs are deleted automatically when their corresponding transactions are dropped

    await walletRepository.saveLastSync(height);

    await _updateWalletState();
    notifyListeners();
  }

  Future<void> _updateWalletState({bool lastSyncOnly = false}) async {
    lastSync = await walletRepository.readLastSync();

    if (lastSyncOnly) {
      return;
    }

    // Get cached data from SQLite
    amount = await ownedOutputsRepository.getUnspentBalance();

    // fetch the unconfirmed change from the transaction history
    // in the future, we probably want to save change outputs in owned_outputs before they are confirmed
    // in that case, we can get the unconfirmed change from the owned outputs repository,
    // but for now we have to look at the transaction recipients
    unconfirmedChange = await transactionsRepository.getUnconfirmedChange(
        receivePaymentCode.encode(), changePaymentCode.encode());

    // Cache outputs for spending and scanning
    unspentOutputs = await ownedOutputsRepository.getUnspentOutputs();
    final unspentOutpoints = await ownedOutputsRepository.getUnspentOutpoints();
    final unconfirmedSpentOutpoints =
        await transactionsRepository.getUnconfirmedSpentOutpoints();
    outpointsToScan = [...unspentOutpoints, ...unconfirmedSpentOutpoints];

    // Cache transactions for UI
    transactions = await transactionsRepository.getAllTransactions(
        receivePaymentCode.encode(), changePaymentCode.encode());
  }

  Future<void> saveNote(int transactionId, String note) async {
    await transactionsRepository.saveNote(transactionId, note);
    await _updateWalletState();
    notifyListeners();
  }

  // A payment is treated as a drain when it (nearly) empties the wallet
  bool _isDrainPayment(Recipient recipient) {
    return recipient.amount.field0 >= amount.field0 - BigInt.from(546);
  }

  /// Propose a coin selection for a payment to [recipient] at [feerate]
  /// (sat/vB), using the default coin-selection policy.
  ///
  /// When [forceFeeRate] is set (the user explicitly chose a fee rate), the
  /// selection honoring the requested rate is preferred over a changeless
  /// one (which may exceed it).
  Future<InputSelection> proposeCoinSelection(Recipient recipient, int feerate,
      {bool forceFeeRate = false}) async {
    if (_isDrainPayment(recipient)) {
      return selectUtxosToDrain(
          ownedOutputs: unspentOutputs,
          recipientAddress: recipient.paymentCode,
          feerate: feerate.toDouble());
    }

    final selections = await selectUtxosToSpend(
        ownedOutputs: unspentOutputs,
        recipient: recipient,
        feerate: feerate.toDouble());
    return pickDefaultSelection(selections, forceFeeRate: forceFeeRate);
  }

  /// Estimate the fee options for a payment to [recipient] at an explicitly
  /// chosen [feerate] (sat/vB). See [FeeOptions] for the meaning of the
  /// returned selections.
  Future<FeeOptions> estimateFeeOptions(
      Recipient recipient, int feerate) async {
    if (_isDrainPayment(recipient)) {
      final selection = await selectUtxosToDrain(
          ownedOutputs: unspentOutputs,
          recipientAddress: recipient.paymentCode,
          feerate: feerate.toDouble());
      return FeeOptions(exact: selection);
    }

    final selections = await selectUtxosToSpend(
        ownedOutputs: unspentOutputs,
        recipients: [recipient],
        feerate: feerate.toDouble());

    return buildFeeOptions(selections, feerate);
  }

  /// Build the unsigned transaction for a previously chosen [selection]
  /// (see [proposeCoinSelection] and [estimateFeeOptions]), so the
  /// transaction signed is exactly the one whose fee was presented to the
  /// user.
  Future<SilentPaymentUnsignedTransaction> createUnsignedTxFromSelection(
      Recipient recipient, InputSelection selection) async {
    final wallet = await getWalletFromSecureStorage();

    if (_isDrainPayment(recipient)) {
      // The drain amount is only known after fee estimation: it is whatever
      // is left after paying the fee for spending all UTXOs.
      final drainRecipient =
          Recipient(paymentCode: recipient.paymentCode, amount: selection.sent);

      return wallet.createTransactionFromSelection(
          ownedOutputs: unspentOutputs,
          recipient: drainRecipient,
          selection: selection,
          network: network);
    }

    return wallet.createTransactionFromSelection(
        ownedOutputs: unspentOutputs,
        recipient: recipient,
        selection: selection,
        network: network);
  }

  Future<String> signAndBroadcastUnsignedTx(
      SilentPaymentUnsignedTransaction unsignedTx) async {
    final selectedOutputs = unsignedTx.selectedUtxos;

    List<OutPoint> selectedOutpoints =
        selectedOutputs.map((tuple) => tuple.$1).toList();

    final recipients = unsignedTx.recipients;

    final finalizedTx =
        SpWallet.finalizeTransaction(unsignedTransaction: unsignedTx);

    final wallet = await getWalletFromSecureStorage();

    final signedTx = wallet.signTransaction(unsignedTransaction: finalizedTx);

    Logger().d("signed tx: $signedTx");

    String txid;
    try {
      switch (network) {
        case Network.mainnet:
          txid = await SpWallet.broadcastTx(tx: signedTx, network: network);
          break;
        case Network.signet:
          txid = await MempoolApiRepository(network: network)
              .postTransaction(signedTx);
          break;
        case Network.regtest:
          final blindbitUrl =
              await SettingsRepository.instance.getBlindbitUrl() ??
                  Network.regtest.defaultBlindbitUrl;
          txid = await SpWallet.broadcastUsingBlindbit(
              blindbitUrl: blindbitUrl, tx: signedTx);
          break;
        default:
          throw Exception("Unsupported network");
      }
    } catch (e) {
      Logger().e('Failed to broadcast transaction: $e');
      throw Exception(
          'Unable to broadcast transaction. Please check your connection and try again.');
    }

    await transactionsRepository.addOutgoingTransaction(
      txid: txid,
      spentOutpoints: selectedOutpoints,
      recipients: recipients,
    );

    // refresh variables and notify listeners
    await _updateWalletState();
    notifyListeners();

    return txid;
  }

  Future<String?> createSuggestedUsername() async {
    // Generate an available dana address (without registering yet)
    return await DanaAddressService(network: network)
        .generateAvailableDanaAddress(
      paymentCode: receivePaymentCode,
      maxRetries: 5,
    );
  }

  Future<void> registerDanaAddress(String username) async {
    if (danaAddress != null) {
      throw Exception("Dana address already known");
    }

    Logger().i('Registering dana address with username: $username');
    final registeredAddress = await DanaAddressService(network: network)
        .registerUser(username: username, paymentCode: receivePaymentCode);

    // Registration successful
    Logger().i('Registration successful: $registeredAddress');

    // store registed address
    danaAddress = registeredAddress;

    // Persist the dana address to storage
    await walletRepository.saveDanaAddress(registeredAddress);
  }

  // Return value indicates whether the caller should be directed to the dana registration screen
  Future<bool> checkDanaAddressRegistrationNeeded() async {
    // regtest networks have no dana address support
    if (network == Network.regtest) {
      danaAddress = null;
      return false;
    }

    // load dana address from storage
    danaAddress = await walletRepository.readDanaAddress();

    // if a stored dana address was present, verify if it's still valid
    if (danaAddress != null) {
      try {
        final bip321Uri = await Bip353Resolver.resolveParsed(danaAddress!);
        final resolved = bip321Uri.reusablePaymentCodeForNetwork(network);
        if (resolved != null && receivePaymentCode.matches(other: resolved)) {
          Logger().i("Stored dana address is valid");
          return false;
        }
        Logger().w(
            "Stored dana address doesn't point to a valid payment code, removing");
        danaAddress = null;
      } on Bip353AddressNotRegisteredException {
        Logger().w("Stored dana address is no longer registered, removing");
        danaAddress = null;
      } on AmbiguousPaymentUriException {
        Logger()
            .w("Stored dana address points to multiple payment code, removing");
        danaAddress = null;
      } on Bip353ResolveException catch (e) {
        // We couldn't reach the DNS resolver, so we can't confirm either way.
        // Assume the stored address is valid for now.
        Logger().w("Could not verify dana address: $e");
        return false;
      }
    }

    // no address present in storage, this may indicate we need to register a new address
    // but first, we check if the name server already has an address for us
    Logger().i("Attempting to look up dana address");
    try {
      final lookupResult = await DanaAddressService(network: network)
          .lookupDanaAddress(receivePaymentCode);
      if (lookupResult != null) {
        Logger().i("Found dana address: $lookupResult");
        danaAddress = lookupResult;
        await walletRepository.saveDanaAddress(lookupResult);
        return false;
      } else {
        Logger().i("Did not find dana address");
        return true;
      }
    } catch (e) {
      // If we encounter an error while looking up the dana address,
      // either we don't have a working internet connection,
      // or the DNS record changed and the name server is unaware.
      // For now, we assume that the stored address is valid.
      Logger().w("Received error while looking up dana address: $e");
      return false;
    }
  }
}
