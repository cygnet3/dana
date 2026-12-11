// t_df65e851 regression contract: the service→main frigate ping (B2.2) is the
// ONLY live-update path for the unconfirmed-balance line while the foreground
// service is the writer. The plugin's FlutterForegroundTask.sendDataToMain is
// a SILENT no-op when the main isolate's SendPort lookup misses
// (`sendPort?.send(data)` drops the message unlogged) — the device finding:
// the candidate row committed, the pipeline ran green, and the line never
// appeared until relaunch. Contract pinned here:
//   1. a ping with NO registered main-isolate port is reported UNDELIVERED
//      (deliverToMain returns false) — never a silent success;
//   1b. that failure is LOUD: an error is logged (the t_df65e851 device
//      regression was silent — loudness is part of the contract);
//   2. a ping with a registered port is delivered and reported delivered;
//   3. end-to-end receive contract: a delivered ping applies the lifecycle
//      snapshot and re-reads the candidate registry — frigateState reflects
//      the pending candidate (the line's live-update path);
//   4. a ping WITHOUT the frigateRefresh key leaves frigateState untouched
//      (the receiver's guard is pinned, not incidental);
//   5. the snapshot's unreachable/warning-pending legs land (B4.4 banner).
import 'dart:isolate' show ReceivePort;
import 'dart:typed_data';
import 'dart:ui';

import 'package:danawallet/repositories/frigate_candidates_repository.dart';
import 'package:danawallet/services/fg_service_ping.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'frigate_event_handler_test.dart' show applyMigrations;

const _txid =
    'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd';

/// Counting log sink — the loudness contract (1b) needs the log OBSERVED,
/// not just emitted.
class _RecordingOutput extends LogOutput {
  final events = <OutputEvent>[];
  @override
  void output(OutputEvent event) => events.add(event);
}

void main() {
  // the receiver path touches FrigateState → repositories; the candidate
  // repository re-read runs against the in-memory DB override below.
  SharedPreferencesAsyncPlatform.instance =
      InMemorySharedPreferencesAsync.empty();

  group('deliverToMain — send-side deliverability (t_df65e851)', () {
    setUp(() {
      IsolateNameServer.removePortNameMapping(fgMainPortName);
    });

    tearDown(() {
      IsolateNameServer.removePortNameMapping(fgMainPortName);
    });

    test(
        '1. no registered main-isolate port: the ping is reported '
        'UNDELIVERED (false) — never a silent no-op', () {
      // the plugin's sendDataToMain would drop this message silently
      // (t_df65e851 device finding); the contract is a loud, counted failure.
      final delivered = deliverToMain({'frigateRefresh': true});
      expect(delivered, isFalse);
    });

    test(
        '1b. no registered main-isolate port: the failure is LOUD '
        '(an error is logged) — the regression was silent', () {
      final sink = _RecordingOutput();
      final delivered =
          deliverToMain({'frigateRefresh': true}, logger: Logger(output: sink));
      expect(delivered, isFalse);
      expect(sink.events.where((e) => e.level == Level.error), hasLength(1),
          reason: 'a dropped ping must be observable in logcat — silence is '
              'exactly the t_df65e851 failure mode');
    });

    test(
        '2. registered main-isolate port: the ping is delivered and '
        'reported delivered', () async {
      final received = <Object>[];
      final port = ReceivePort();
      port.listen((message) => received.add(message as Object));
      final registered =
          IsolateNameServer.registerPortWithName(port.sendPort, fgMainPortName);
      expect(registered, isTrue,
          reason: 'the test needs the plugin port name to be free');

      final delivered = deliverToMain(<String, Object?>{
        'frigateRefresh': true,
        'frigateUnreachable': false,
      });
      expect(delivered, isTrue);

      // let the port message land
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(received, hasLength(1));
      expect((received.single as Map)['frigateRefresh'], true);
      port.close();
    });
  });

  group('registerFrigatePingReceiver — receive-side contract (B2.2)', () {
    late Database db;

    setUp(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await db.execute('PRAGMA foreign_keys = ON');
      await applyMigrations(db);
      FrigateCandidatesRepository.testDatabaseOverride = () async => db;
      IsolateNameServer.removePortNameMapping(fgMainPortName);
      // the plugin's real main-isolate receive port — the same registration
      // ForegroundSyncService.initialize() performs at app startup
      FlutterForegroundTask.initCommunicationPort();
    });

    tearDown(() async {
      FrigateCandidatesRepository.testDatabaseOverride = null;
      IsolateNameServer.removePortNameMapping(fgMainPortName);
      await db.close();
    });

    test(
        '3. a delivered ping applies the snapshot and re-reads the registry '
        '— the unconfirmed line goes live (B2.2/B4.1)', () async {
      await FrigateCandidatesRepository.instance.upsertCandidate(
        FrigateCandidate(
          txid: _txid,
          vout: 0,
          tweak: Uint8List.fromList(List.filled(32, 7)),
          script: Uint8List.fromList([0x51, 0x20]),
          amountSat: 50000,
          firstSeen: 1700000000000,
          source: 'frigate-mempool',
        ),
      );

      final state = FrigateState();
      registerFrigatePingReceiver(state);

      final delivered = deliverToMain(<String, Object?>{
        'frigateRefresh': true,
        'frigateBarVisible': true,
        'frigateBarProgress': null,
        'frigateUnreachable': true,
        'frigateWarningPending': true,
      });
      expect(delivered, isTrue);

      // flush the port message + the receiver's async DB re-read
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(state.pendingBalanceSat, 50000,
          reason: 'the live re-read is the unconfirmed line (B4.1)');
      expect(state.catchUpBarVisible, isTrue,
          reason: 'the lifecycle snapshot rides the same ping (B4.3)');
      expect(state.backendUnreachable, isTrue,
          reason: 'the unreachable banner leg rides the same ping (B4.4)');
      expect(state.publicWarningPending, isTrue,
          reason: 'the public-warning leg rides the same ping (B4.4)');
    });

    test(
        '4. a ping WITHOUT the frigateRefresh key leaves frigateState '
        'untouched (the receiver guard is pinned, not incidental)', () async {
      await FrigateCandidatesRepository.instance.upsertCandidate(
        FrigateCandidate(
          txid: _txid,
          vout: 0,
          tweak: Uint8List.fromList(List.filled(32, 7)),
          script: Uint8List.fromList([0x51, 0x20]),
          amountSat: 50000,
          firstSeen: 1700000000000,
          source: 'frigate-mempool',
        ),
      );

      final state = FrigateState();
      registerFrigatePingReceiver(state);

      // a foreign/legacy payload: delivered to the port, ignored by the
      // receiver — and the seeded pending candidate must NOT surface.
      final delivered = deliverToMain(<String, Object?>{
        'frigateBarVisible': true,
        'frigateUnreachable': true,
        'frigateWarningPending': true,
      });
      expect(delivered, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(state.pendingBalanceSat, isNull,
          reason: 'no frigateRefresh key → no registry re-read');
      expect(state.catchUpBarVisible, isFalse);
      expect(state.backendUnreachable, isFalse);
      expect(state.publicWarningPending, isFalse);
    });
  });
}
