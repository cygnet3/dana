// t_6eac146a (t_197eac90 criterion 2, F-R12b silent-success class): the
// apply OUTCOME must cross the isolate boundary.
//
// Before this fix the service received `{bgKeyApplyBackend: true}`, ran
// the swap fire-and-forget (`unawaited(_applyBackend())`), and a failed
// swap — e.g. the M-a scanner-drain timeout that leaves the slot EMPTY —
// only produced a log line. The main isolate had already been told the
// request was "delivered" and the screen popped: the exact silent-success
// the finding records (request 23:56:28.817, BG failure 23:56:38.832, UI
// silent).
//
// Pinned here: whatever the apply does, the service MUST deliver
// `{bgKeyApplyBackendResult: <bool>}` to the main isolate — false for a
// failed/thrown swap, true for a completed one. The message is asserted
// on the same IsolateNameServer port the plugin's sendDataToMain uses
// (mirrored in fg_service_ping.dart), like sync_task_handler_wake_test.
//
// RED against the base: the real apply body runs, sends nothing, and the
// outcome message never arrives.
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:danawallet/constants.dart';
import 'package:danawallet/services/sync_host.dart';
import 'package:danawallet/services/sync_task_handler.dart';
import 'package:flutter_test/flutter_test.dart';

// private to flutter_foreground_task: the IsolateNameServer name
// deliverToMain sends under.
const _bridgePortName = 'flutter_foreground_task/isolateComPort';

/// Subclass seam: replaces the host swap so the outcome wire can be
/// asserted without the Rust bridge.
///
/// NOTE: deliberately no @override — against the pre-fix base the base
/// class has no applyToHost() to override, so this method is simply never
/// called and the REAL apply body runs (sending nothing): exactly the red
/// behavior this file pins. With the fix landed it overrides the seam.
class _OutcomeHandler extends SynchronizationTaskHandler {
  _OutcomeHandler({this.failure});

  /// When non-null, the swap fails with this object (the drain-timeout
  /// failure is the live one from t_197eac90).
  final Object? failure;

  // No @override on purpose (see the class comment): on the pre-fix base
  // there is nothing to override.
  // ignore: annotate_overrides
  Future<void> applyToHost() async {
    if (failure != null) throw failure!;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final bridgeMessages = <Object>[];
  ReceivePort? bridgePort;

  setUp(() {
    IsolateNameServer.removePortNameMapping(_bridgePortName);
    bridgePort = ReceivePort();
    bridgeMessages.clear();
    IsolateNameServer.registerPortWithName(
        bridgePort!.sendPort, _bridgePortName);
    bridgePort!.listen((data) => bridgeMessages.add(data));
  });

  tearDown(() {
    IsolateNameServer.removePortNameMapping(_bridgePortName);
    bridgePort?.close();
    bridgePort = null;
  });

  /// Polls until [cond] holds; fails with [reason] after 5 s.
  Future<void> waitFor(bool Function() cond, {required String reason}) async {
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (!cond()) {
      if (DateTime.now().isAfter(end)) {
        fail('$reason within 5s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// dsh m-5: count, not presence — the outcome must arrive EXACTLY once.
  int outcomeCount(bool applied) => bridgeMessages
      .where((m) => m is Map && m[bgKeyApplyBackendResult] == applied)
      .length;

  test(
      'a FAILED host apply (scanner drain timeout) reports its outcome '
      'to the main isolate', () async {
    final handler = _OutcomeHandler(
        failure: SyncDrainTimeoutException(
            message: 'scanner drain timed out — swap failed, slot left empty',
            duration: const Duration(seconds: 10)));

    handler.onReceiveData({bgKeyApplyBackend: true});

    await waitFor(() => outcomeCount(false) >= 1,
        reason: 'the failed swap never reported its outcome to the main '
            'isolate — the UI cannot surface what it is never told');
    expect(outcomeCount(false), 1,
        reason: 'exactly one outcome message, never a double report');
  });

  test('a successful host apply reports its outcome to the main isolate',
      () async {
    final handler = _OutcomeHandler();

    handler.onReceiveData({bgKeyApplyBackend: true});

    await waitFor(() => outcomeCount(true) >= 1,
        reason: 'the completed swap never reported its outcome to the main '
            'isolate — the screen cannot pop on a confirmed apply');
    expect(outcomeCount(true), 1,
        reason: 'exactly one outcome message, never a double report');
  });
}
