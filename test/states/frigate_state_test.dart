import 'dart:io';
import 'dart:typed_data';

import 'package:danawallet/generated/rust/api/structs/frigate_event.dart';
import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:danawallet/repositories/database_helper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Applies the real migration assets from the repo, mirroring how
/// DatabaseHelper._performMigrations executes them (alphabetical order,
/// statements split on ';').
Future<void> applyMigrations(Database db) async {
  final dir = Directory('assets/sql/migrations');
  final files = dir.listSync().whereType<File>().toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final f in files) {
    final sql = await f.readAsString();
    final statements = splitSqlStatements(sql);
    for (final stmt in statements) {
      await db.execute(stmt);
    }
  }
}

const _txidA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _txidB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

FrigateCandidate candidate({
  String txid = _txidA,
  int vout = 0,
  int amountSat = 1000,
  FrigateCandidateStatus status = FrigateCandidateStatus.pending,
}) {
  return FrigateCandidate(
    txid: txid,
    vout: vout,
    tweak: Uint8List.fromList(List.filled(32, 1)),
    script: Uint8List.fromList([0x51, 0x20]),
    amountSat: amountSat,
    firstSeen: 1700000000,
    source: 'frigate-mempool',
    status: status,
  );
}

// B5.5: well-formed 64-hex block-hash fixtures — a real session tip
// carries a 32-byte digest, and the B5.5 tip-source guard rejects
// anything else.
const _tipHashA =
    '00000000000000000000000000000000000000000000000000000000000000aa';
const _tipHashB =
    '00000000000000000000000000000000000000000000000000000000000000bb';

void main() {
  group('FrigateState', () {
    late Database db;
    final repo = FrigateCandidatesRepository.instance;
    late FrigateState state;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('PRAGMA foreign_keys = ON');
      await applyMigrations(db);
      FrigateCandidatesRepository.testDatabaseOverride = () async => db;
      state = FrigateState(candidatesRepository: repo);
    });

    tearDown(() async {
      FrigateCandidatesRepository.testDatabaseOverride = null;
      await db.close();
    });

    test('B4.1: with no candidates the unconfirmed balance is absent (null)',
        () async {
      await state.refresh();
      expect(state.pendingBalanceSat, isNull,
          reason: 'absent, not zero, when there are no candidates (B4.1)');
    });

    test('B4.1: pending candidates sum into the unconfirmed balance', () async {
      await repo.upsertCandidate(candidate(amountSat: 1500));
      await repo.upsertCandidate(candidate(txid: _txidB, amountSat: 2500));

      await state.refresh();
      expect(state.pendingBalanceSat, 4000);
    });

    test('B4.2/B3.2: only pending candidates count; confirmed/dropped never',
        () async {
      await repo.upsertCandidate(candidate(amountSat: 1500));
      await repo.upsertCandidate(candidate(
          txid: _txidB,
          amountSat: 9999,
          status: FrigateCandidateStatus.dropped));
      await repo.upsertCandidate(candidate(
          txid: _txidB,
          vout: 1,
          amountSat: 7777,
          status: FrigateCandidateStatus.confirmed));

      await state.refresh();
      expect(state.pendingBalanceSat, 1500);
    });

    test('refresh() updates after the candidate set changes', () async {
      await repo.upsertCandidate(candidate(amountSat: 1500));
      await state.refresh();
      expect(state.pendingBalanceSat, 1500);

      await repo.markConfirmed(_txidA, 0);
      await state.refresh();
      expect(state.pendingBalanceSat, isNull,
          reason: 'graduation clears the unconfirmed line (B4.2)');
    });
  });

  group('FrigateState catch-up progress bar (B4.3)', () {
    late FrigateState state;

    setUp(() {
      state = FrigateState();
    });

    test('the bar is hidden while no subscription is catching up', () {
      expect(state.catchUpBarVisible, isFalse);
      expect(state.catchUpProgress, isNull);
    });

    test('indeterminate until the first progress report; Tip shows the bar',
        () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      expect(state.catchUpBarVisible, isTrue);
      expect(state.catchUpProgress, isNull,
          reason: 'indeterminate: the scanner has reported no progress yet');
    });

    test('determinate from scanner-reported heights (Confirmed vs Tip)', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      expect(state.catchUpBarVisible, isTrue);
      expect(state.catchUpProgress, closeTo(0.5, 1e-9),
          reason: 'determinate from the scanner-reported blkheight, never '
              'interpolated');
    });

    test('a later Tip re-arms the determinate denominator', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 1000, hash: _tipHashB));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 250, blkhash: _tipHashB, foundOutputs: []));
      expect(state.catchUpProgress, closeTo(0.25, 1e-9));
    });

    test('hidden at CaughtUp, and the value is reset (never stale)', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      expect(state.catchUpBarVisible, isFalse);
      expect(state.catchUpProgress, isNull);
    });

    test('mempool (Unconfirmed) and Spent events never touch the bar', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));

      state.applyLifecycle(
          const FrigateEventDto.unconfirmed(txid: 'ff', outputs: []));
      state.applyLifecycle(const FrigateEventDto.spent(outpoints: []));

      expect(state.catchUpBarVisible, isTrue);
      expect(state.catchUpProgress, closeTo(0.5, 1e-9),
          reason: 'mempool events never touch the progress bar (B4.3)');
    });

    test('t_c38a2872: a live Tip after CaughtUp does NOT re-show the bar', () {
      // Real scanner grammar (t_c38a2872): CaughtUp fires ONCE per
      // subscription. A later Tip is a LIVE tip advance on a caught-up
      // subscription, not a new catch-up — showing the bar here wedges it
      // spinning forever (the owner's graduation finding).
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      expect(state.catchUpBarVisible, isFalse);

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 17970, hash: _tipHashB));
      expect(state.catchUpBarVisible, isFalse,
          reason: 'a post-catch-up Tip is a live tip, not catch-up (B4.3 '
              'tracks subscription catch-up ONLY)');
      expect(state.catchUpProgress, isNull);
    });

    test(
        't_c38a2872: the owner graduation sequence (Confirmed then Tip) '
        'never shows the bar after CaughtUp', () {
      // The device-captured order at graduation: the confirmed receipt's
      // Confirmed event arrives BEFORE the new block's Tip (script-hash
      // notification precedes the header notification), and _tipHeight was
      // reset at CaughtUp. Neither event may re-show the bar.
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 17969, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      expect(state.catchUpBarVisible, isFalse);

      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 17970, blkhash: _tipHashB, foundOutputs: []));
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 17970, hash: _tipHashB));
      expect(state.catchUpBarVisible, isFalse,
          reason: 'graduation on a caught-up subscription never re-shows '
              'the B4.3 bar');
    });

    test('t_c38a2872: a Confirmed after CaughtUp does not re-show the bar', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());

      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      expect(state.catchUpBarVisible, isFalse,
          reason: 'a live confirmation is not catch-up progress (B4.3)');
      expect(state.catchUpProgress, isNull);
    });

    test(
        't_c38a2872: Disconnected re-arms catch-up — the B2.4 re-subscribe '
        'replay shows the bar again, and CaughtUp hides it', () {
      // Every supervisor re-subscribe (B2.4) is preceded by a Dart-visible
      // Disconnected (explicit, or synthesized at stream end). The replay's
      // fresh Tip is genuine catch-up again.
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      state.applyLifecycle(
          const FrigateEventDto.disconnected(reason: 'connection reset'));

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      expect(state.catchUpBarVisible, isTrue);
      expect(state.catchUpProgress, isNull,
          reason: 'never interpolated across replays');

      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      expect(state.catchUpProgress, closeTo(0.5, 1e-9));

      state.applyLifecycle(const FrigateEventDto.caughtUp());
      expect(state.catchUpBarVisible, isFalse);
      expect(state.catchUpProgress, isNull);
    });

    test(
        't_c38a2872: a failed start (markUnreachable) also re-arms '
        'catch-up tracking', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      // start() failed (B4.4): no live subscription, so "caught up" is
      // meaningless — the next successful start's replay must show the bar.
      state.markUnreachable();

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      expect(state.catchUpBarVisible, isTrue,
          reason: 'the next subscription catch-up is tracked again');
    });

    test('a new history replay (re-subscribe) starts a fresh indeterminate bar',
        () {
      // t_c38a2872: the real wire grammar puts a Disconnected before every
      // re-subscribe (the pump emits it explicitly or synthesizes it at
      // stream end, B2.4/B4.4) — without it the replay Tip would be
      // indistinguishable from a live tip advance.
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      // supervisor re-subscribes from the checkpoint (B2.4)
      state.applyLifecycle(const FrigateEventDto.disconnected(
          reason: 'frigate event stream ended'));
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      expect(state.catchUpBarVisible, isTrue);
      expect(state.catchUpProgress, isNull,
          reason: 'never interpolated across replays');
    });

    test(
        't_c38a2872 (dsh review): a post-CaughtUp Tip still clears the '
        'unreachable banner (B4.4 clear is outside the catch-up guard)', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      state.applyLifecycle(
          const FrigateEventDto.disconnected(reason: 'connection reset'));
      expect(state.backendUnreachable, isTrue);

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 17970, hash: _tipHashB));
      expect(state.backendUnreachable, isFalse,
          reason: 'a live tip on a caught-up subscription is still a '
              'successful interaction (B4.4)');
    });

    test(
        't_c38a2872 (dsh review): reset() after CaughtUp re-arms catch-up '
        'tracking for the fresh wallet', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.caughtUp());
      state.reset();

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      expect(state.catchUpBarVisible, isTrue,
          reason: 'the wiped state must not swallow the next subscription '
              'catch-up');
    });

    test('snapshot round-trips the bar state across the isolate boundary', () {
      state.applyLifecycle(
          const FrigateEventDto.tip(height: 900, hash: _tipHashA));
      state.applyLifecycle(const FrigateEventDto.confirmed(
          blkheight: 450, blkhash: _tipHashA, foundOutputs: []));

      final restored = FrigateState()..applySnapshot(state.snapshot());
      expect(restored.catchUpBarVisible, state.catchUpBarVisible);
      expect(restored.catchUpProgress, state.catchUpProgress);
      expect(restored.backendUnreachable, state.backendUnreachable);
    });
  });

  group('FrigateState unreachable banner (B4.4)', () {
    late FrigateState state;

    setUp(() {
      state = FrigateState();
    });

    test('no banner while the backend is reachable', () {
      expect(state.backendUnreachable, isFalse);
    });

    test('a Disconnected event shows the banner', () {
      state.applyLifecycle(
          const FrigateEventDto.disconnected(reason: 'connection reset'));
      expect(state.backendUnreachable, isTrue);
    });

    test('the banner clears on the next successful interaction (Tip)', () {
      state.applyLifecycle(
          const FrigateEventDto.disconnected(reason: 'connection reset'));
      expect(state.backendUnreachable, isTrue);

      state.applyLifecycle(
          const FrigateEventDto.tip(height: 901, hash: _tipHashA));
      expect(state.backendUnreachable, isFalse,
          reason: 'the subscription re-delivered a live event (B4.4)');
    });

    test('a failed start marks the backend unreachable', () {
      state.markUnreachable();
      expect(state.backendUnreachable, isTrue);
    });
  });

  group('FrigateState public warning pending (B5.3)', () {
    late FrigateState state;

    setUp(() {
      state = FrigateState();
    });

    test('no warning pending by default', () {
      expect(state.publicWarningPending, isFalse);
    });

    test('pending warning shows the blocking dialog state, then clears', () {
      var notified = 0;
      state.addListener(() => notified++);

      state.setPublicWarningPending(true);
      expect(state.publicWarningPending, isTrue);
      expect(notified, 1, reason: 'the UI must react to the pending warning');

      state.setPublicWarningPending(true); // idempotent — no extra notify
      expect(notified, 1);

      state.setPublicWarningPending(false);
      expect(state.publicWarningPending, isFalse);
      expect(notified, 2);
    });

    test('snapshot round-trips the pending-warning flag across isolates', () {
      state.setPublicWarningPending(true);

      final restored = FrigateState()..applySnapshot(state.snapshot());
      expect(restored.publicWarningPending, isTrue,
          reason: 'the subscription lives in the service isolate; the '
              'blocking warning shows in the app (B2.2/B5.3)');
    });
  });
}
