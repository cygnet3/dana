import 'package:danawallet/data/models/recommended_fee_model.dart';
import 'package:danawallet/extensions/date_time.dart';
import 'package:danawallet/extensions/network.dart';
import 'package:danawallet/generated/rust/api/chain.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/repositories/mempool_api_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/services/chain_poller.dart';
import 'package:flutter/material.dart';
import 'package:logger/logger.dart';

class ChainState extends ChangeNotifier {
  ChainPoller? _foregroundChainPoller;

  // Indicates whether the chainstate is initialized.
  // Once initialized we can check for the availability.
  // We treat these as two separate states, because we want to allow
  // a case where the app is unable to sync the chain (e.g. when there is no internet).
  Network? _network;

  // indicates whether the chain is 'available'
  String? _blindbitUrl;
  int? _tip;

  /// B4.5: the highest tip forwarded by the backend's scanner session
  /// ([applyServiceTip]). The blindbit poll ([updateChainTip]) never
  /// regresses the displayed tip below this floor.
  int? _serviceTipFloor;

  /// Which scanner the UI should treat as the chain-tip source (B5.5).
  /// The sync host updates this when the committed backend changes.
  /// Independent of the B4.5 floor above: the floor guards tip regression,
  /// this names the tip SOURCE (Blindbit poll vs Frigate subscription).
  ChainBackendKind _scanBackend = ChainBackendKind.blindbit;

  ChainBackendKind get scanBackend => _scanBackend;

  void setScanBackend(ChainBackendKind kind) {
    if (_scanBackend == kind) return;
    _scanBackend = kind;
    notifyListeners();
  }

  bool get initiated =>
      _network != null &&
      _foregroundChainPoller != null &&
      _blindbitUrl != null;

  bool get available => initiated && _tip != null;

  ChainState();

  void initialize(Network network, String blindbitUrl) {
    Logger().i('Initializing chain state');
    Logger().i('Network: $network');
    // network is not yet verified in this state, it gets verified in 'connect'
    _network = network;
    _blindbitUrl = blindbitUrl;
    _foregroundChainPoller = ChainPoller(chainState: this);
  }

  /// B4.5 (defect C, 2026-11-30 clean-stack run): adopt a tip forwarded from
  /// the backend's scanner session — the fg-service isolate via
  /// [SyncService] IPC, or the in-process writer directly. The UI tip must
  /// track the LIVE chain without an app restart; the periodic blindbit
  /// poll never regresses below the last forwarded scanner tip (its source
  /// may lag the scanner — on the rig it sat at the wallet's birthday
  /// checkpoint for hours while the scanner advanced per block).
  void applyServiceTip(int height) {
    if (height <= 0) {
      Logger().w('service tip rejected: $height is not a block height');
      return;
    }
    final floor = _serviceTipFloor;
    if (floor != null && height <= floor) {
      // monotonic: an out-of-order/lower scanner tip never regresses the UI
      return;
    }
    _serviceTipFloor = height;
    if (!initiated || (_tip != null && height <= _tip!)) {
      // the poller picks the floor up on its next tick; nothing to notify
      return;
    }
    _tip = height;
    Logger().i('tip from backend session: $_tip');
    notifyListeners();
  }

  void startChainPoller(bool immediate,
      {Future<void> Function()? onTipUpdated,
      bool Function()? shouldSkipTick}) {
    if (_foregroundChainPoller != null) {
      _foregroundChainPoller!.onTipUpdated = onTipUpdated;
      _foregroundChainPoller!.shouldSkipTick = shouldSkipTick;
      _foregroundChainPoller!.start();
      if (immediate) {
        _foregroundChainPoller!.triggerImmediateUpdate();
      }
    } else {
      throw Exception(
          'Attempted to start chain poller, but chain state is not initialized');
    }
  }

  /// Try connecting to blindbit service
  Future<bool> connect({String? newUrl}) async {
    if (!initiated) {
      return false;
    }

    String url;

    if (newUrl != null) {
      url = newUrl;
    } else {
      url = _blindbitUrl!;
    }

    Logger().i('Connecting to blindbit: $url');
    try {
      final correctNetwork =
          await checkNetwork(blindbitUrl: url, network: _network!);

      if (correctNetwork) {
        Logger().i('Network correct');
        final tip = await getChainHeight(blindbitUrl: url);

        Logger().i('Successfully connected to blindbit, current tip: $tip');
        if (newUrl != null) {
          // if attempting to update, store the new url
          _blindbitUrl = url;
        }
        _tip = tip;
        notifyListeners();
        return true;
      } else {
        Logger().w('Wrong network');
        return false;
      }
    } catch (e) {
      Logger().w('Connection to blindbit failed: $e');
      return false;
    }
  }

  Future<bool> reconnect() async {
    if (initiated) {
      return await connect();
    } else {
      Logger().w("Attempted to reconnect, but chain state is not initiated!");
      return false;
    }
  }

  void stopChainPoller() {
    _foregroundChainPoller?.stop();
  }

  void reset() {
    _foregroundChainPoller?.stop();
    _foregroundChainPoller = null;
    _tip = null;
    _serviceTipFloor = null;
    _blindbitUrl = null;
    _network = null;
    _scanBackend = ChainBackendKind.blindbit;
  }

  int get tip {
    if (available) {
      return _tip!;
    } else {
      throw Exception('Attempted to get chain tip, but chain is unavailable');
    }
  }

  Network get network {
    if (initiated) {
      return _network!;
    } else {
      throw Exception('Attempted to get current network without initializing');
    }
  }

  Future<bool> updateChainTip() async {
    if (!available) {
      Logger().w('Cannot update chain tip: chain state not available');
      return false;
    }

    try {
      _tip = await getChainHeight(blindbitUrl: _blindbitUrl!);
      // B4.5: the poll's source may lag the scanner session (the rig's
      // blindbit sat at the birthday checkpoint while the frigate scanner
      // advanced per block) — never regress below the forwarded scanner tip.
      final floor = _serviceTipFloor;
      if (floor != null && _tip! < floor) {
        _tip = floor;
      }
      Logger().i('updating tip: $_tip');
      notifyListeners();
      return true;
    } catch (e) {
      Logger().e('Failed to update chain tip: $e');
      _tip = null;
      notifyListeners();
      return false;
    }
  }

  Future<bool> resetBlindbitUrl() async {
    Logger().i('Resetting blindbit url');
    _blindbitUrl = network.defaultBlindbitUrl;
    return await reconnect();
  }

  Future<bool> updateBlindbitUrl(String newUrl) async {
    Logger().i('Updating blindbit url');
    Logger().i('Old blindbit url: $_blindbitUrl');
    Logger().i('New blindbit url: $newUrl');
    return await connect(newUrl: newUrl);
  }

  Future<RecommendedFeeResponse> getCurrentFeeRates() async {
    if (network == Network.regtest) {
      // for regtest, we always return 1 sat/vb
      return RecommendedFeeResponse(
          nextBlockFee: 1, halfHourFee: 1, hourFee: 1, dayFee: 1);
    } else {
      final mempoolApiRepository = MempoolApiRepository(network: network);
      final response = await mempoolApiRepository.getCurrentFeeRate();
      return response;
    }
  }

  Future<int> getBlockHeightFromDate(DateTime date) async {
    final mempoolApiRepository = MempoolApiRepository(network: network);
    final block =
        await mempoolApiRepository.getBlockFromTimestamp(date.toSeconds());
    return block.height;
  }
}
