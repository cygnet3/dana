// t_845f1919 side defect: resetToBirthday() must clear the per-wallet
// derived `frigate_candidates` registry. Owner-device DB pull (ae8520ab,
// 2026-12-02): after a reset, owned_outputs/transactions were empty while
// frigate_candidates still held the PREVIOUS wallet's confirmed 100000-sat
// and pending 50000-sat candidates — a ghost balance the moment the
// replay's graduation consumes them.
import 'dart:io';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/generated/rust/api/structs/network.dart';
import 'package:danawallet/generated/rust/api/structs/silent_payment_code.dart';
import 'package:danawallet/generated/rust/api/wallet.dart';
import 'package:danawallet/generated/rust/frb_generated.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/repositories/owned_outputs_repository.dart';
import 'package:danawallet/repositories/transactions_repository.dart';
import 'package:danawallet/states/wallet_state.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../services/frigate_event_handler_test.dart' show applyMigrations;

// storage keys (private constants in the repositories)
const _keyNetwork = 'network';
const _keyLastSync = 'lastscan';
const _keyScanSk = 'scansk';
const _keySpendKey = 'spendkey';

class _FakeScanKey implements ApiScanKey {
  @override
  String encode() => 'fake-scan-key';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;
}

class _FakeSpendKey implements ApiSpendKey {
  @override
  String encode() => 'fake-spend-key';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;
}

class _FakePaymentCode implements SilentPaymentCode {
  @override
  String encode() => 'sprt1qfakepaymentcode';

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Stand-in for the Rust SpWallet opaque: serves fake payment codes so
/// WalletState.initialize() can populate its payment-code fields without
/// the native library.
class _FakeSpWallet implements SpWallet {
  final _FakePaymentCode receiving = _FakePaymentCode();
  final _FakePaymentCode change = _FakePaymentCode();

  @override
  SilentPaymentCode getReceivingAddress() => receiving;

  @override
  SilentPaymentCode getChangeAddress() => change;

  @override
  void dispose() {}

  @override
  bool get isDisposed => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Recording flutter_rust_bridge api mock: everything the reset/refresh
/// path touches is served here.
class _RecordingRustApi implements RustLibApi {
  final _FakeSpWallet wallet = _FakeSpWallet();

  @override
  ApiScanKey crateApiWalletApiScanKeyDecode({required String encoded}) =>
      _FakeScanKey();

  @override
  ApiSpendKey crateApiWalletApiSpendKeyDecode({required String encoded}) =>
      _FakeSpendKey();

  @override
  SpWallet crateApiWalletSpWalletNew({
    required ApiScanKey scanKey,
    required ApiSpendKey spendKey,
    required Network network,
  }) =>
      wallet;

  @override
  Amount crateApiStructsAmountAmountZero() => Amount(field0: BigInt.zero);

  @override
  Stream<int> crateApiStreamCreateSyncProgressStream() =>
      const Stream<int>.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final api = _RecordingRustApi();

  setUpAll(() {
    RustLib.initMock(api: api);
    sqfliteFfiInit();
  });

  late Database db;
  late Directory tmpDir;
  late WalletState walletState;

  setUp(() async {
    // in-memory prefs: a wallet exists, lastSync = 100, network = regtest.
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData(const {
      _keyNetwork: 'regtest',
      _keyLastSync: 100,
    });

    FlutterSecureStorage.setMockInitialValues(const {
      _keyScanSk: 'encoded-scan-key',
      _keySpendKey: 'encoded-spend-key',
    });

    // a unique temp FILE per test (single-instance ':memory:' caveat).
    tmpDir = await Directory.systemTemp.createTemp('reset-candidates-');
    db = await databaseFactoryFfi.openDatabase('${tmpDir.path}/test.db');
    await db.execute('PRAGMA foreign_keys = ON');
    await applyMigrations(db);
    OwnedOutputsRepository.testDatabaseOverride = () async => db;
    TransactionsRepository.testDatabaseOverride = () async => db;
    FrigateCandidatesRepository.testDatabaseOverride = () async => db;

    walletState = WalletState.create();
    expect(await walletState.initialize(), isTrue,
        reason: 'the seeded wallet must initialize');
  });

  tearDown(() async {
    OwnedOutputsRepository.testDatabaseOverride = null;
    TransactionsRepository.testDatabaseOverride = null;
    FrigateCandidatesRepository.testDatabaseOverride = null;
    await db.close();
    await tmpDir.delete(recursive: true);
  });

  Future<void> seedCandidate(
      String txid, int vout, int sats, FrigateCandidateStatus status) async {
    await FrigateCandidatesRepository.instance.upsertCandidate(
      FrigateCandidate(
        txid: txid,
        vout: vout,
        tweak: Uint8List.fromList(List.filled(32, 7)),
        script: Uint8List.fromList([0x51, 0x20]),
        amountSat: sats,
        firstSeen: 1700000000000,
        source: 'test',
        status: status,
      ),
    );
  }

  test(
      'resetToBirthday clears frigate_candidates (t_845f1919 ghost candidates)',
      () async {
    // the pre-reset ghost state the owner DB showed: one confirmed
    // 100000-sat candidate, one pending 50000-sat candidate.
    await seedCandidate('aa' * 32, 0, 100000, FrigateCandidateStatus.confirmed);
    await seedCandidate('bb' * 32, 1, 50000, FrigateCandidateStatus.pending);
    expect(await FrigateCandidatesRepository.instance.getPendingBalance(),
        50000);
    expect(
        await FrigateCandidatesRepository.instance.getCandidate('aa' * 32, 0),
        isNotNull);

    await walletState.resetToBirthday();

    expect(
        await FrigateCandidatesRepository.instance.getPendingBalance(), 0,
        reason: 'a reset wallet must not inherit the previous wallet\'s '
            'candidate state (ghost-balance risk)');
    expect(
        await FrigateCandidatesRepository.instance.getCandidate('aa' * 32, 0),
        isNull);
    expect(
        await FrigateCandidatesRepository.instance.getCandidate('bb' * 32, 1),
        isNull);
  });
}
