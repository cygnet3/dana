import 'dart:async';
import 'dart:isolate' show SendPort;
import 'dart:ui';

import 'package:danawallet/constants.dart';
import 'package:danawallet/states/frigate_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:logger/logger.dart';

/// The isolate-communication port name the flutter_foreground_task plugin
/// registers for the main isolate ([initCommunicationPort]). The constant is
/// private in the plugin (`_kPortName`) and mirrored here so the send side
/// can verify deliverability; the mirror matches the plugin's constant at
/// 9.2.1/9.2.2 (verified in the pub cache) and the deliverability tests pin
/// the contract — if a future plugin release moves its private constant,
/// the mirror (and the port registration it must equal) breaks loudly here.
const String fgMainPortName = 'flutter_foreground_task/isolateComPort';

/// Deliver a foreground-service ping to the main isolate (B2.2).
///
/// The plugin's [FlutterForegroundTask.sendDataToMain] is a SILENT no-op when
/// the main isolate's SendPort lookup misses (`sendPort?.send(data)` drops
/// the message with no log) — t_df65e851: the unconfirmed-balance line's
/// live-update ping died exactly that way, invisibly (candidate committed,
/// pipeline green, UI never updated until relaunch). Every service-isolate
/// ping MUST go through this helper: a missing port is a loud, counted
/// failure, never a silent drop.
///
/// Returns true when the message was handed to a registered SendPort, false
/// when the main isolate's port is missing (the ping was NOT delivered).
bool deliverToMain(Map<String, Object?> data, {Logger? logger}) {
  final SendPort? sendPort = IsolateNameServer.lookupPortByName(fgMainPortName);
  if (sendPort == null) {
    (logger ?? Logger()).e('fg-ping: main-isolate SendPort "$fgMainPortName" '
        'is NOT registered — ping DROPPED (the plugin no-ops silently here): '
        '$data — the app isolate must re-register via '
        'FlutterForegroundTask.initCommunicationPort()');
    return false;
  }
  sendPort.send(data);
  return true;
}

/// Register the main-isolate receiver for the service's frigate refresh ping
/// (B2.2). Extracted from main.dart as the test seam for the isolate-boundary
/// contract: a received ping applies the service's lifecycle snapshot
/// (catch-up bar / unreachable banner, B4.3/B4.4) and re-reads the candidate
/// registry from the DB — that re-read IS the unconfirmed line's live update.
///
/// The receipt is logged: together with [deliverToMain]'s send-side log the
/// B2.2 hop is observable end-to-end in logcat, so a sent-but-unreceived ping
/// can never again masquerade as a delivered one.
void registerFrigatePingReceiver(FrigateState frigateState) {
  FlutterForegroundTask.addTaskDataCallback((data) {
    if (data is Map && data[bgKeyFrigateRefresh] == true) {
      Logger().i('frigate: service ping received — applying snapshot, '
          're-reading the registry (B2.2)');
      frigateState.applySnapshot(Map<String, Object?>.from(data));
      // t_bea8a8b8: a failed live refresh must never vanish silently —
      // this re-read IS the unconfirmed line's live-update path (B2.2).
      unawaited(frigateState.refresh().catchError((Object e) {
        Logger().e('frigate: live refresh after the service ping '
            'failed: $e');
      }));
    }
  });
}
