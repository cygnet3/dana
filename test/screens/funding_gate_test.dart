// F-fundscreen — the funding-screen gate must treat an unconfirmed push as
// wallet activity.
//
// Owner live repro (2026-12-02, Pixel 10 Pro, frozen regtest chain): a fresh
// wallet sitting on the fund-your-wallet screen received a mempool push
// (candidate recorded, B2.2 ping/snapshot applied, B3.7 monitor subscribed)
// and NOTHING changed on screen — no pending amount, no transition to the
// main wallet screen. The gate was keyed on confirmed balance and
// transaction history only; the frigate pending balance (B4.1) never
// counted.
//
// The pinned contract:
//   (a) base behavior: zero balance + no history + no pending candidates
//       → the placeholder shows;
//   (b) confirmed funds or transaction history → the main screen (unchanged);
//   (c) F-fundscreen: a pending unconfirmed push (pendingBalanceSat > 0)
//       is wallet activity → the main screen, which renders the pending
//       amount through the B4.1 unconfirmed balance line;
//   (d) a null pending (no candidates) and a 0-sat pending are NOT activity
//       — neither may push a genuinely empty wallet off the placeholder
//       (a 0-sat line on the main screen would render "+0 unconfirmed").
import 'package:danawallet/generated/rust/api/structs/amount.dart';
import 'package:danawallet/screens/wallet/funding_gate.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('F-fundscreen: funding-screen gate', () {
    test('(a) base: zero balance, no history, no pending → placeholder', () {
      expect(showsFundingScreen(Amount(field0: BigInt.zero), false, null),
          isTrue);
    });

    test('(b) confirmed funds → main screen', () {
      expect(
          showsFundingScreen(
              Amount(field0: BigInt.from(500000)), false, null),
          isFalse);
    });

    test('(b) transaction history → main screen', () {
      expect(showsFundingScreen(Amount(field0: BigInt.zero), true, null),
          isFalse);
    });

    test('(c) F-fundscreen: a pending unconfirmed push is wallet activity', () {
      expect(
          showsFundingScreen(
              Amount(field0: BigInt.zero), false, 500000),
          isFalse,
          reason:
              'an unconfirmed push must move the user to the main screen, '
              'where the B4.1 unconfirmed balance line renders the amount');
    });

    test('(d) no pending (null) and a 0-sat pending are not activity', () {
      expect(showsFundingScreen(Amount(field0: BigInt.zero), false, null),
          isTrue);
      expect(showsFundingScreen(Amount(field0: BigInt.zero), false, 0),
          isTrue,
          reason:
              'a 0-sat pending must not push an empty wallet off the '
              'placeholder (and must not render "+0 unconfirmed")');
    });
  });
}
