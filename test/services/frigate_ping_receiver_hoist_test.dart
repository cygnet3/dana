import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// F-coldstart (t_71c0301f) — the B2.2 service-ping receiver must be
/// registered UNCONDITIONALLY at main-isolate startup on Android, BEFORE the
/// `if (walletLoaded)` branch.
///
/// A main isolate that boots wallet-less (fresh install, post data-clear,
/// intro screen) never enters the walletLoaded branch; when the user then
/// creates a wallet and switches to frigate in the SAME process, every
/// service->main frigate-refresh ping is dropped receive-side for the
/// isolate's lifetime (send side is healthy: deliverToMain finds a
/// registered SendPort) and the unconfirmed line never renders live until
/// the app is reopened. Device evidence 2026-12-02: pid 4609 booted
/// wallet-less, B3.1 committed tx6/tx7 candidates, zero
/// 'frigate: service ping received' lines.
///
/// main() is not unit-testable (RustLib.init, platform channels), so this
/// pins the source contract on lib/main.dart: exactly one
/// `registerFrigatePingReceiver` call site, hoisted before the wallet
/// branch, still inside the Android guard.
void main() {
  final mainDotDart = File('lib/main.dart').readAsStringSync();

  final calls = RegExp(r'registerFrigatePingReceiver\(frigateState\)')
      .allMatches(mainDotDart)
      .toList();

  test('main.dart registers the frigate ping receiver exactly once', () {
    expect(calls, hasLength(1),
        reason: 'the B2.2 receiver must have exactly one registration site');
  });

  test('the registration is hoisted BEFORE the walletLoaded branch', () {
    final branchIndex = mainDotDart.indexOf('if (walletLoaded)');
    expect(branchIndex, greaterThan(0), reason: 'wallet branch missing');
    expect(calls.single.start, lessThan(branchIndex),
        reason: 'a main isolate that boots wallet-less must already have '
            'the B2.2 receiver registered before any wallet can exist');
  });

  test('the registration is NOT inside the walletLoaded branch', () {
    final branchStart = mainDotDart.indexOf('if (walletLoaded)');
    // The wallet branch's closing else is the OUTER one at two-space
    // indent ('\n  } else {'); the inner addressRegistrationNeeded else
    // sits at four-space indent — dsh review (t_71c0301f): searching for
    // the bare '}' + ' else' marker lands on the inner else first and
    // under-covers the branch, so anchor on the indent.
    final branchEnd = mainDotDart.indexOf('\n  } else {', branchStart);
    expect(branchEnd, greaterThan(branchStart),
        reason: 'walletLoaded branch shape changed — re-pin this test');
    final branchBody = mainDotDart.substring(branchStart, branchEnd);
    expect(branchBody.contains('registerFrigatePingReceiver'), isFalse,
        reason: 'the receiver must not depend on a wallet being loaded');
  });

  test('the registration keeps the Android guard', () {
    final guardStart =
        mainDotDart.lastIndexOf('if (Platform.isAndroid)', calls.single.start);
    expect(guardStart, greaterThanOrEqualTo(0),
        reason: 'the receiver registration must stay Android-guarded '
            '(no foreground service / B2.2 hop on other platforms)');
    var depth = 0;
    for (var i = guardStart; i < calls.single.start; i++) {
      if (mainDotDart.codeUnitAt(i) == 0x7B) {
        depth++; // {
      } else if (mainDotDart.codeUnitAt(i) == 0x7D) {
        depth--; // }
      }
    }
    expect(depth, greaterThan(0),
        reason: 'the call site must sit inside the Platform.isAndroid guard');
  });
}
