import 'dart:async';

import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/outpoint.dart';
import 'package:danawallet/generated/rust/api/structs/owned_output.dart';
import 'package:danawallet/generated/rust/api/structs/state_update.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/settings_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/repositories/wallet_repository.dart';
import 'package:danawallet/services/sync_engine.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stands in for the Rust library. The sync epoch behaves like the Rust one:
/// every interrupt bumps it.
class FakeRustApi implements RustLibApi {
  StreamController<StateUpdate> results = StreamController.broadcast();
  BigInt epoch = BigInt.zero;
  int interrupts = 0;
  int tip = 100;

  void reset() {
    results = StreamController.broadcast();
    epoch = BigInt.zero;
    interrupts = 0;
    tip = 100;
  }

  @override
  Stream<StateUpdate> crateApiStreamCreateSyncResultStream() => results.stream;

  @override
  BigInt crateApiWalletSpWalletSyncEpoch() => epoch;

  @override
  void crateApiWalletSpWalletInterruptSync() {
    interrupts++;
    epoch += BigInt.one;
  }

  @override
  Future<bool> crateApiChainCheckNetwork(
          {required String blindbitUrl, required Network network}) async =>
      true;

  @override
  Future<int> crateApiChainGetChainHeight(
          {required String blindbitUrl}) async =>
      tip;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class SyncCall {
  final int fromHeight;
  final int toHeight;
  final BigInt epoch;

  SyncCall(this.fromHeight, this.toHeight, this.epoch);
}

class FakeWallet implements SpWallet {
  final calls = <SyncCall>[];

  @override
  Future<void> syncToHeight({
    required int fromHeight,
    required int toHeight,
    required String blindbitUrl,
    required BigInt dustLimit,
    required List<OutPoint> ownedOutpoints,
    required BigInt epoch,
  }) async {
    calls.add(SyncCall(fromHeight, toHeight, epoch));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeWalletRepository implements WalletRepository {
  SpWallet? wallet;
  int? lastSync;
  final lastSyncWrites = <int?>[];
  int walletReads = 0;

  @override
  Future<SpWallet?> readWallet() async {
    walletReads++;
    return wallet;
  }

  @override
  Future<Network> readNetwork() async => Network.regtest;

  @override
  Future<int?> readLastSync() async => lastSync;

  @override
  Future<void> saveLastSync(int? lastSync) async {
    lastSyncWrites.add(lastSync);
    this.lastSync = lastSync;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeSettingsRepository implements SettingsRepository {
  @override
  Future<String?> getBlindbitUrl() async => 'http://blindbit.test';

  @override
  Future<int?> getDustLimit() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeTransactionsRepository implements TransactionsRepository {
  /// Confirming a spend at one of these heights waits for its completer.
  final confirmGates = <int, Completer<void>>{};
  final confirmed = <int>[];

  @override
  Future<List<OutPoint>> getUnconfirmedSpentOutpoints() async => [];

  @override
  Future<bool> confirmOutgoingTransaction({
    required String confirmedOutpointTxid,
    required int confirmedOutpointVout,
    required int confirmationHeight,
    required String confirmationBlockhash,
  }) async {
    await confirmGates[confirmationHeight]?.future;
    confirmed.add(confirmationHeight);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeOwnedOutputsRepository implements OwnedOutputsRepository {
  /// When set, reading the unspent outpoints waits for this to complete.
  Completer<void>? unspentGate;
  final inserted = <OwnedOutput>[];

  @override
  Future<List<OutPoint>> getUnspentOutpoints() async {
    await unspentGate?.future;
    return [];
  }

  @override
  Future<void> insertOutput({required OwnedOutput output}) async {
    inserted.add(output);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A block in which one of our outputs got spent.
StateUpdate spendAt(int height) => StateUpdate(
      blkheight: height,
      blkhash: 'hash$height',
      foundOutputs: const [],
      foundInputs: {OutPoint(txid: 'tx$height', vout: 0)},
    );

void main() {
  final rust = FakeRustApi();

  late FakeWallet wallet;
  late FakeWalletRepository walletRepository;
  late FakeTransactionsRepository transactionsRepository;
  late FakeOwnedOutputsRepository ownedOutputsRepository;
  late List<String> events;
  Completer<int>? birthdayGate;

  setUpAll(() => RustLib.initMock(api: rust));

  setUp(() {
    rust.reset();
    wallet = FakeWallet();
    walletRepository = FakeWalletRepository()..wallet = wallet;
    transactionsRepository = FakeTransactionsRepository();
    ownedOutputsRepository = FakeOwnedOutputsRepository();
    events = [];
    birthdayGate = null;
  });

  SyncEngine createEngine() => SyncEngine(
        onSyncStarted: (start, end) => events.add('started $start-$end'),
        onSyncComplete: (success) => events.add('complete $success'),
        onStateUpdated: (lastSyncOnly) async => events.add('updated'),
        walletRepository: walletRepository,
        settingsRepository: FakeSettingsRepository(),
        transactionsRepository: transactionsRepository,
        ownedOutputsRepository: ownedOutputsRepository,
        resolveBirthdayHeight: (network) =>
            birthdayGate?.future ?? Future.value(50),
      );

  /// Lets pending futures and stream events run.
  Future<void> settle() => pumpEventQueue();

  group('trySync', () {
    test('syncs from lastSync to the tip with the epoch read at its start',
        () async {
      final engine = createEngine();
      walletRepository.lastSync = 10;
      rust.epoch = BigInt.from(7);

      await engine.trySync();

      expect(wallet.calls, hasLength(1));
      expect(wallet.calls.single.fromHeight, 11);
      expect(wallet.calls.single.toHeight, 100);
      expect(wallet.calls.single.epoch, BigInt.from(7));
      expect(events, ['started 11-100', 'complete true']);
    });

    test('initializes lastSync from the birthday', () async {
      final engine = createEngine();

      await engine.trySync();

      expect(walletRepository.lastSyncWrites, [50]);
      expect(wallet.calls.single.fromHeight, 51);
    });

    test('passes the epoch from before preparing, not a later one', () async {
      // An interrupt while trySync prepares must reach Rust as a stale epoch,
      // so that Rust refuses to start the scan.
      final engine = createEngine();
      birthdayGate = Completer();

      final sync = engine.trySync();
      await settle();
      rust.crateApiWalletSpWalletInterruptSync();
      birthdayGate!.complete(50);
      await sync;

      expect(wallet.calls.single.epoch, BigInt.zero);
      expect(rust.epoch, BigInt.one);
    });
  });

  group('stop', () {
    // Regression test for https://github.com/cygnet3/dana/issues/443
    test('while resolving the birthday, leaves no lastSync behind', () async {
      final engine = createEngine();
      birthdayGate = Completer();

      final sync = engine.trySync();
      await settle();
      expect(engine.isSyncing, isTrue);

      // the user wipes the wallet while the birthday is being resolved
      final stopped = engine.stop();
      birthdayGate!.complete(50);
      await stopped;

      expect(engine.isSyncing, isFalse, reason: 'stop waits for trySync');
      expect(walletRepository.lastSyncWrites, isEmpty);
      expect(wallet.calls, isEmpty);
      expect(events, isEmpty);
      await sync;
    });

    test('after the progress bar started, does not start the scan', () async {
      final engine = createEngine();
      walletRepository.lastSync = 10;
      ownedOutputsRepository.unspentGate = Completer();

      final sync = engine.trySync();
      await settle();
      expect(events, ['started 11-100']);

      final stopped = engine.stop();
      ownedOutputsRepository.unspentGate!.complete();
      await stopped;
      await sync;

      expect(wallet.calls, isEmpty);
      // the progress bar must still be deactivated
      expect(events, ['started 11-100', 'complete false']);
    });

    test('interrupts Rust once, even when called again', () async {
      final engine = createEngine();

      await engine.stop();
      await engine.stop();

      expect(rust.interrupts, 1);
      expect(engine.isStopped, isTrue);
    });

    test('makes later trySync calls do nothing', () async {
      final engine = createEngine();

      await engine.stop();
      await engine.trySync();

      expect(walletRepository.walletReads, 0);
      expect(wallet.calls, isEmpty);
      expect(events, isEmpty);
    });

    test('drops sync results that arrive afterwards', () async {
      final engine = createEngine();
      await engine.stop();

      rust.results.add(spendAt(20));
      await settle();

      expect(transactionsRepository.confirmed, isEmpty);
      expect(walletRepository.lastSyncWrites, isEmpty);
      expect(events, isEmpty);
    });

    test('waits for the result being stored, and drops queued ones', () async {
      final engine = createEngine();
      transactionsRepository.confirmGates[20] = Completer();

      rust.results.add(spendAt(20));
      rust.results.add(spendAt(21));
      await settle();
      expect(transactionsRepository.confirmed, isEmpty);

      var stopDone = false;
      final stopped = engine.stop().then((_) => stopDone = true);
      await settle();
      expect(stopDone, isFalse, reason: 'block 20 is still being stored');

      transactionsRepository.confirmGates[20]!.complete();
      await stopped;

      // block 20 was stored completely, block 21 never touched storage
      expect(transactionsRepository.confirmed, [20]);
      expect(walletRepository.lastSyncWrites, [20]);
      expect(events, ['updated']);
    });
  });

  test('stores sync results one at a time, in order', () async {
    createEngine();
    transactionsRepository.confirmGates[20] = Completer();

    rust.results.add(spendAt(20));
    rust.results.add(spendAt(21));
    await settle();
    // block 21 must not start before block 20 is done
    expect(transactionsRepository.confirmed, isEmpty);
    expect(walletRepository.lastSyncWrites, isEmpty);

    transactionsRepository.confirmGates[20]!.complete();
    await settle();

    expect(transactionsRepository.confirmed, [20, 21]);
    expect(walletRepository.lastSyncWrites, [20, 21]);
  });
}
