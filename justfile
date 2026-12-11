default: run

# use fvm if available, else use flutter directly
flutter := if `which fvm 2> /dev/null || true` != "" { "fvm flutter" }  else { "flutter" }

# target platform that is automatically chosen when using 'flutter run'
platform := `fvm flutter devices --machine | jq .[0].targetPlatform`

git_hash := `git rev-parse HEAD`

prepare:
    just gen
    {{flutter}} pub get

run flags="":
    #!/bin/sh
    flags={{flags}}
    flags="$flags --flavor local"
    flags="$flags --dart-define=GIT_HASH={{git_hash}}"
    {{flutter}} run $flags

run-release:
    just run --release

format:
    fvm dart format ./lib

gen:
    cd rust && just gen

inspect-db:
    #!/bin/sh
    case {{platform}} in
        "android-arm64")
          adb exec-out run-as dev.silentpayments.danawallet.local dd if=/data/user/0/dev.silentpayments.danawallet.local/databases/dana.db > /tmp/dana.db
          sqlite3 /tmp/dana.db
        ;;
        "linux-x64")
          sqlite3 ~/.dana/dana.db
        ;;
        *) echo "unknown platform: {{platform}}"
    esac

# §11 <-> harness sync checker (t_153dce14): verifies every COVERED row in
# docs/BEHAVIOR.md cites a live harness stage or existing test at the current
# tip. Additive review-gate check, deterministic, grep-level (no git history):
# exit 1 + per-row report on any dangling citation (missing file, renamed or
# removed stage, missing test/group name); it never edits the doc.
# Unit tests: python3 scripts/test_verify_behavior_coverage.py
check-behavior-coverage:
    python3 scripts/verify_behavior_coverage.py
    # [ut-enforcement: control-freshness — delete to roll back]
    python3 scripts/pin_control_assertions.py check
    # [ut-enforcement: evidence-verifier — delete to roll back]
    python3 scripts/verify_user_test_evidence.py --self-test
    # [ut-enforcement: checklist — delete to roll back]
    python3 scripts/check_user_test_checklist.py --self-test
