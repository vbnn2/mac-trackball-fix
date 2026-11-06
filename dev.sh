#!/bin/bash
#
# dev.sh — build/run/test helper for mac-trackball-fix
#
# The Helper is the process that actually does the input remapping. It lives inside
# the main app bundle and is normally registered by the GUI through SMAppService.
# The default run flow preserves that real app/helper lifecycle.
#
# Usage: ./dev.sh <command>
#   build     Build the app (embeds the Helper)
#   run       Build, launch the GUI, and restart its launchd-managed Helper
#   run-helper  Build and run only the embedded Helper in the foreground (advanced)
#   app       Build and launch only the main app GUI
#   test      Build + run the "Tests" scratch app (there is NO unit test suite)
#   scroll-tests  Run deterministic scroll policy regressions
#   install   Build, then copy the app to /Applications (stable path for permissions)
#   publish-check  Validate Developer ID and notarization prerequisites
#   publish   Archive, notarize, staple, verify, and package an arm64 Release build
#   stop      Kill any running Helper / app instances
#   logs      Stream the App's + Helper's own logs live (MMF_LOG_ALL=1 to include system logs)
#   logs-dump [since]  Show past logs (default 15m). Sparse: os_log doesn't persist info/debug.
#   logs-record  Keep the latest 2,000 MFSCROLL events in a background rolling capture
#   logs-record-snapshot  Refresh the readable log without stopping the recorder
#   logs-record-stop  Stop background recording and print the saved file path
#   ring-capture-report [file]  Summarize raw-HID/CG pairing from a scroll capture
#   ring-engine [legacy|ring-shadow|ring-live]  Show/set the Debug helper engine for its next restart
#   clean     Wipe DerivedData for this project

set -euo pipefail

PROJECT="Mouse Fix.xcodeproj"
APP_SCHEME="App"            # scheme name; builds the "Mac Mouse Fix" target
APP_NAME="Mac Mouse Fix"    # product name (.app on disk)
HELPER_NAME="Mac Mouse Fix Helper"
HELPER_LABEL="com.pixeption.mac-mouse-fix.helper"
TEST_SCHEME="Tests"
CONFIG="${CONFIG:-Debug}"
DESTINATION="platform=macOS,arch=arm64"
ARCH_SETTINGS=("ARCHS=arm64" "ONLY_ACTIVE_ARCH=YES")
RELEASE_SCHEME="App - Release"
SCROLL_LOG_FILE="${MMF_SCROLL_LOG_FILE:-/tmp/mac-trackball-fix-scroll.log}"
SCROLL_LOG_LABEL="com.pixeption.mac-trackball-fix.scroll-log"
SCROLL_LOG_LIMIT=2000
SCROLL_LOG_SEGMENT_SIZE=100

cd "$(dirname "$0")"
DEV_SCRIPT_PATH="$PWD/$(basename "$0")"

set_scroll_log_paths() {
  SCROLL_LOG_SEGMENT_PREFIX="${SCROLL_LOG_FILE}.segment"
  SCROLL_LOG_STATUS_FILE="${SCROLL_LOG_FILE}.recorder-status"
}
set_scroll_log_paths

die() {
  echo "!! $*" >&2
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

clear_scroll_log_segments() {
  local segment
  for segment in "$SCROLL_LOG_SEGMENT_PREFIX".*; do
    [ -f "$segment" ] && rm -f "$segment"
  done
  return 0
}

snapshot_scroll_log() {
  local snapshot_file="${SCROLL_LOG_FILE}.snapshot.$$"
  local segments=("$SCROLL_LOG_SEGMENT_PREFIX".*)
  local segment

  # Never replace a readable capture with an empty file when the recorder has stopped or failed before creating
  # its first segment. This is especially important because the readable snapshot may be the only copy left after
  # a reproduction session.
  if [ ! -e "${segments[0]}" ]; then
    echo "!! No rolling log segments were found; keeping the existing snapshot unchanged" >&2
    return 1
  fi

  {
    # The zero-padded sequence numbers make shell glob order chronological.
    for segment in "${segments[@]}"; do
      # A live recorder may rotate the oldest segment after the glob expands.
      [ -f "$segment" ] && /bin/cat "$segment" || true
    done
  } | /usr/bin/tail -n "$SCROLL_LOG_LIMIT" > "$snapshot_file"

  /bin/mv -f "$snapshot_file" "$SCROLL_LOG_FILE"
}

store_scroll_log_stream() {
  local segments=("$SCROLL_LOG_SEGMENT_PREFIX".*)
  local current_segment sequence_text sequence_number segment_event_count oldest_sequence oldest_segment line

  if [ -e "${segments[0]}" ]; then
    current_segment="${segments[${#segments[@]} - 1]}"
    sequence_text="${current_segment##*.}"
    sequence_number=$((10#$sequence_text))
    segment_event_count="$(wc -l < "$current_segment" | tr -d ' ')"
  else
    sequence_number=0
    printf -v current_segment '%s.%012d' "$SCROLL_LOG_SEGMENT_PREFIX" "$sequence_number"
    : > "$current_segment"
    segment_event_count=0
  fi

  while IFS= read -r line; do
    # `log stream` also emits headers and dropped-message notices. They are useful on a terminal,
    # but only actual MFSCROLL telemetry counts toward this bounded diagnostic capture.
    case "$line" in
      *"] MFSCROLL_"*) ;;
      *) continue ;;
    esac

    if [ "$segment_event_count" -ge "$SCROLL_LOG_SEGMENT_SIZE" ]; then
      sequence_number=$((sequence_number + 1))
      printf -v current_segment '%s.%012d' "$SCROLL_LOG_SEGMENT_PREFIX" "$sequence_number"
      : > "$current_segment"
      segment_event_count=0

      # Keep one overlap segment while the newest segment fills. The snapshot's tail then contains
      # exactly the newest 2,000 events instead of dropping up to 99 events at a chunk boundary.
      # Physical storage remains bounded to at most 2,100 short telemetry lines.
      oldest_sequence=$((sequence_number - (SCROLL_LOG_LIMIT / SCROLL_LOG_SEGMENT_SIZE) - 1))
      if [ "$oldest_sequence" -ge 0 ]; then
        printf -v oldest_segment '%s.%012d' "$SCROLL_LOG_SEGMENT_PREFIX" "$oldest_sequence"
        rm -f "$oldest_segment"
      fi
    fi

    printf '%s\n' "$line" >> "$current_segment"
    segment_event_count=$((segment_event_count + 1))
  done
}

# Ask xcodebuild where the products actually land, rather than hardcoding the
# DerivedData hash (it changes if the project path changes).
build_dir() {
  xcodebuild -project "$PROJECT" -scheme "$APP_SCHEME" -configuration "$CONFIG" \
    -destination "$DESTINATION" "${ARCH_SETTINGS[@]}" \
    -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}'
}

APP_PATH() { echo "$(build_dir)/$APP_NAME.app"; }
HELPER_BIN() { echo "$(APP_PATH)/Contents/Library/LoginItems/$HELPER_NAME.app/Contents/MacOS/$HELPER_NAME"; }

do_build() {
  echo "==> Building '$APP_SCHEME' ($CONFIG)…"
  # The App scheme has the Helper as a dependency and embeds it, so this builds both.
  set +e
  xcodebuild -project "$PROJECT" -scheme "$APP_SCHEME" -configuration "$CONFIG" \
    -destination "$DESTINATION" "${ARCH_SETTINGS[@]}" build \
    | grep -E "error:|warning: (unused|unin)|BUILD (SUCCEEDED|FAILED)"
  local build_status=${PIPESTATUS[0]}
  set -e
  [ "$build_status" -eq 0 ] || die "Build failed"
  [ -x "$(HELPER_BIN)" ] || die "Build did not produce a Helper binary"
}

do_scroll_tests() {
  require_command clang
  require_command python3

  local test_dir
  test_dir="$(mktemp -d)"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/ScrollCadencePolicyTests.c \
    -o "$test_dir/scroll-cadence-tests"
  "$test_dir/scroll-cadence-tests"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/DisplayLinkLifecyclePolicyTests.c \
    -o "$test_dir/display-link-lifecycle-tests"
  "$test_dir/display-link-lifecycle-tests"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/ScrollOutputPolicyTests.c \
    -o "$test_dir/scroll-output-tests"
  "$test_dir/scroll-output-tests"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/RingInputCorrelatorTests.c \
    -o "$test_dir/ring-input-correlator-tests"
  "$test_dir/ring-input-correlator-tests"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/RingMotionModelTests.c \
    -o "$test_dir/ring-motion-model-tests"
  "$test_dir/ring-motion-model-tests"

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/RingMotionReplay.c \
    -o "$test_dir/ring-motion-replay"
  "$test_dir/ring-motion-replay" Tests/ScrollTraces/*.jsonl

  clang -std=c11 -Wall -Wextra -Werror \
    Tests/VolumeStepFilterTests.c \
    -o "$test_dir/volume-step-filter-tests"
  "$test_dir/volume-step-filter-tests"

  python3 Tests/RingCaptureAnalyzerTests.py

  rm -rf "$test_dir"
}

do_stop() {
  echo "==> Stopping running instances…"
  # Match on the binary name; -f so we catch the DerivedData path too.
  pkill -f "$HELPER_NAME" 2>/dev/null || true
  pkill -f "/$APP_NAME.app/Contents/MacOS/" 2>/dev/null || true
  sleep 0.3
}

do_run_app() {
  do_build
  do_stop
  echo "==> Launching the app and restarting its embedded Helper…"
  echo "    The GUI owns the launchd service; this command does not need to stay open."
  open -n "$(APP_PATH)" --args --dev-restart-helper
  echo "==> Launched. Use './dev.sh logs' in another terminal for live logs."
}

require_direct_helper_slot() {
  local service_target="gui/$(id -u)/$HELPER_LABEL"

  # A registered Helper is KeepAlive. Killing its process in do_stop() only makes launchd immediately respawn it,
  # after which the direct DerivedData Helper crashes because both instances claim the same CFMessagePort name.
  if launchctl print "$service_target" >/dev/null 2>&1; then
    echo "!! The normal launchd-managed Helper is still enabled." >&2
    echo "   It must be disabled before the development Helper can run." >&2
    echo >&2
    echo "   Recommended:" >&2
    echo "     1. Open Mac Mouse Fix." >&2
    echo "     2. Turn off 'Enable Mac Mouse Fix'." >&2
    echo "     3. Run './dev.sh run-helper' again, in the foreground." >&2
    echo >&2
    echo "   Temporary command-line alternative:" >&2
    echo "     launchctl bootout \"$service_target\"" >&2
    echo >&2
    echo "   Re-enable the normal Helper in the GUI after development." >&2
    exit 1
  fi
}

PUBLISH_IDENTITY_RESOLVED=""
PUBLISH_TEAM_ID_RESOLVED=""

resolve_publish_credentials() {
  require_command security
  require_command xcodebuild
  require_command xcrun
  require_command codesign
  require_command spctl
  require_command ditto
  require_command lipo
  require_command plutil
  require_command shasum

  local identities requested_identity
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  requested_identity="${DEVELOPER_ID_APPLICATION:-}"

  if [ -n "$requested_identity" ]; then
    printf '%s\n' "$identities" | grep -F "$requested_identity" >/dev/null \
      || die "Developer ID identity not found in the keychain: $requested_identity"
    PUBLISH_IDENTITY_RESOLVED="$requested_identity"
  else
    PUBLISH_IDENTITY_RESOLVED="$(
      printf '%s\n' "$identities" \
        | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' \
        | head -n 1
    )"
  fi

  if [ -z "$PUBLISH_IDENTITY_RESOLVED" ]; then
    die "No 'Developer ID Application' signing identity found. Install its certificate and private key, or set DEVELOPER_ID_APPLICATION to its exact keychain identity."
  fi

  PUBLISH_TEAM_ID_RESOLVED="${PUBLISH_TEAM_ID:-}"
  if [ -z "$PUBLISH_TEAM_ID_RESOLVED" ]; then
    PUBLISH_TEAM_ID_RESOLVED="$(
      printf '%s\n' "$PUBLISH_IDENTITY_RESOLVED" \
        | sed -n 's/.*(\([A-Z0-9][A-Z0-9]*\))$/\1/p'
    )"
  fi
  [ -n "$PUBLISH_TEAM_ID_RESOLVED" ] \
    || die "Could not derive the Apple Developer Team ID. Set PUBLISH_TEAM_ID explicitly."

  [ -n "${NOTARY_PROFILE:-}" ] || die "NOTARY_PROFILE is required. Create one with: xcrun notarytool store-credentials mac-trackball-fix --apple-id <apple-id> --team-id $PUBLISH_TEAM_ID_RESOLVED"
}

do_publish_check() {
  resolve_publish_credentials

  echo "==> Publish prerequisites found"
  echo "    Scheme: $RELEASE_SCHEME"
  echo "    Architecture: arm64"
  echo "    Signing identity: $PUBLISH_IDENTITY_RESOLVED"
  echo "    Team ID: $PUBLISH_TEAM_ID_RESOLVED"
  echo "    Notary profile: $NOTARY_PROFILE"
  echo
  echo "    Note: the Keychain profile is validated by Apple when notarization is submitted."
}

do_publish() {
  resolve_publish_credentials

  local timestamp publish_dir archive_path archive_app
  local main_binary helper_binary version build_number safe_version
  local submission_zip final_zip notary_result notary_status submission_id
  local notary_exit checksum_file

  timestamp="$(date '+%Y%m%d-%H%M%S')"
  publish_dir="${PUBLISH_DIR:-$PWD/dist/publish-$timestamp}"
  archive_path="$publish_dir/$APP_NAME.xcarchive"
  archive_app="$archive_path/Products/Applications/$APP_NAME.app"

  mkdir -p "$publish_dir"

  echo "==> Archiving '$RELEASE_SCHEME' (Release, arm64)…"
  xcodebuild -project "$PROJECT" -scheme "$RELEASE_SCHEME" -configuration Release \
    -destination "$DESTINATION" "${ARCH_SETTINGS[@]}" \
    -archivePath "$archive_path" \
    "CODE_SIGN_STYLE=Manual" \
    "CODE_SIGN_IDENTITY=$PUBLISH_IDENTITY_RESOLVED" \
    "DEVELOPMENT_TEAM=$PUBLISH_TEAM_ID_RESOLVED" \
    "OTHER_CODE_SIGN_FLAGS=--timestamp" \
    archive | tee "$publish_dir/archive.log"

  [ -d "$archive_app" ] || die "Archive did not contain $APP_NAME.app"

  main_binary="$archive_app/Contents/MacOS/$APP_NAME"
  helper_binary="$archive_app/Contents/Library/LoginItems/$HELPER_NAME.app/Contents/MacOS/$HELPER_NAME"
  [ "$(lipo -archs "$main_binary")" = "arm64" ] || die "Main app is not arm64-only"
  [ "$(lipo -archs "$helper_binary")" = "arm64" ] || die "Helper is not arm64-only"

  echo "==> Verifying Developer ID signatures…"
  codesign --verify --deep --strict --verbose=2 "$archive_app"
  codesign --display --verbose=4 "$archive_app" 2>"$publish_dir/codesign.txt"
  grep -F "Authority=Developer ID Application:" "$publish_dir/codesign.txt" >/dev/null \
    || die "Archive is not signed with a Developer ID Application certificate"

  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$archive_app/Contents/Info.plist")"
  build_number="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$archive_app/Contents/Info.plist")"
  safe_version="$(printf '%s' "$version" | tr ' /' '--' | tr -cd '[:alnum:]._-')"

  submission_zip="$publish_dir/$APP_NAME-notary-upload.zip"
  final_zip="$publish_dir/$APP_NAME-$safe_version-$build_number-arm64.zip"
  notary_result="$publish_dir/notary-result.json"

  echo "==> Packaging notarization upload…"
  ditto -c -k --sequesterRsrc --keepParent "$archive_app" "$submission_zip"

  echo "==> Submitting to Apple notary service…"
  set +e
  xcrun notarytool submit "$submission_zip" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait \
    --timeout "${NOTARY_TIMEOUT:-30m}" \
    --output-format json \
    --no-progress | tee "$notary_result"
  notary_exit=${PIPESTATUS[0]}
  set -e

  notary_status="$(plutil -extract status raw -o - "$notary_result" 2>/dev/null || true)"
  submission_id="$(plutil -extract id raw -o - "$notary_result" 2>/dev/null || true)"

  if [ "$notary_exit" -ne 0 ] || [ "$notary_status" != "Accepted" ]; then
    if [ -n "$submission_id" ]; then
      xcrun notarytool log "$submission_id" "$publish_dir/notary-log.json" \
        --keychain-profile "$NOTARY_PROFILE" || true
    fi
    die "Notarization failed with status '${notary_status:-unknown}'. See $notary_result"
  fi

  echo "==> Stapling and validating notarization ticket…"
  xcrun stapler staple -v "$archive_app"
  xcrun stapler validate -v "$archive_app"

  echo "==> Running final signature and Gatekeeper checks…"
  codesign --verify --deep --strict --verbose=2 "$archive_app"
  spctl --assess --type execute --verbose=4 "$archive_app"

  echo "==> Creating final distributable ZIP…"
  ditto -c -k --sequesterRsrc --keepParent "$archive_app" "$final_zip"
  checksum_file="$final_zip.sha256"
  shasum -a 256 "$final_zip" >"$checksum_file"

  echo
  echo "==> Publish artifact ready"
  echo "    App: $archive_app"
  echo "    ZIP: $final_zip"
  echo "    SHA-256: $checksum_file"
  echo "    Notary submission: $submission_id"
}

case "${1:-run}" in
  build)
    do_build
    echo "==> App: $(APP_PATH)"
    ;;

  run)
    do_run_app
    ;;

  run-helper)
    # Must run in the FOREGROUND. UNIXSignals.m:133 asserts that SIGTERM's previous
    # disposition is SIG_DFL, and deliberately rejects SIG_IGN too. Bash sets SIGINT/SIGQUIT
    # to SIG_IGN for backgrounded jobs, and exec inherits that -> instant assertion failure:
    #   Assertion failed: (!signal_handler_did_exist), UNIXSignals.m, line 133
    # So `./dev.sh run-helper &` will crash. Run it in its own terminal instead.
    require_direct_helper_slot
    do_build
    # Re-check after the build in case the GUI registered the service while xcodebuild was running.
    require_direct_helper_slot
    do_stop
    echo "==> Running Helper (Ctrl-C to stop)"
    echo "    $(HELPER_BIN)"
    echo "    NOTE: needs Accessibility permission — grant it to this binary when prompted."
    echo "    NOTE: run this in the foreground; './dev.sh run-helper &' trips an assert in UNIXSignals.m."
    echo
    exec "$(HELPER_BIN)"
    ;;

  app)
    do_build
    do_stop
    echo "==> Launching app GUI…"
    open "$(APP_PATH)"
    ;;

  test)
    # There is NO XCTest suite in this project. The "Tests" target is a scratch *app*
    # (product-type.application, see Tests/main.m) used to poke at APIs by hand — so it
    # gets Run, not Tested. `xcodebuild test` fails with "not configured for the test
    # action", which is expected, not a misconfiguration to fix.
    echo "==> Building + running the 'Tests' scratch app…"
    echo "    (This project has no unit tests; this is a manual playground target.)"
    xcodebuild -project "$PROJECT" -scheme "$TEST_SCHEME" -configuration "$CONFIG" \
      -destination "$DESTINATION" "${ARCH_SETTINGS[@]}" build \
      | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true
    open "$(build_dir)/$TEST_SCHEME.app"
    ;;

  scroll-tests)
    do_scroll_tests
    ;;

  install)
    do_build
    do_stop
    echo "==> Installing to /Applications…"
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$(APP_PATH)" /Applications/
    echo "==> Installed. Launching…"
    open "/Applications/$APP_NAME.app"
    ;;

  publish-check)
    do_publish_check
    ;;

  publish)
    do_publish
    ;;

  logs)
    # How MMF logging actually works (the CocoaLumberjack setup in Logging.m is dead code,
    # sitting inside an `#if 0`; kMFOSLogSubsystem is never registered):
    #   Logging.h:49-52 redefines DDLogError/Warn/Info/Debug to os_log_with_type(OS_LOG_DEFAULT,…).
    #   OS_LOG_DEFAULT carries NO subsystem and NO category, so there is nothing app-specific to
    #   filter on — `--predicate 'subsystem == "com.nuebling.mac-mouse-fix"'` matches zero lines
    #   from this build. (It DOES match the official MMF release, which still uses Lumberjack —
    #   an easy way to get fooled into reading another copy's logs.)
    #
    # Hence filter on senderImagePath: the image that emitted the line. MMF's own DDLog calls come
    # from the MMF binary; CoreFoundation/AppKit/XPC noise comes from their own dylibs. This keeps
    # ~600 real lines instead of ~3-10k, and beats `NOT subsystem BEGINSWITH "com.apple"`, which
    # still lets libsystem_info et al. through.
    #
    # `--level debug` is REQUIRED: without it os_log drops info+debug, which is nearly all of
    # MMF's logging (DDLogInfo/DDLogDebug), leaving an almost-empty stream.
    #
    # Note on <private>: os_log redacts %@ arguments, so many lines read "Set remaps to: <private>".
    # To unredact (needs root, resets on reboot):
    #     sudo log config --mode "private_data:on"
    if [ "${MMF_LOG_ALL:-0}" = "1" ]; then
      PREDICATE='process CONTAINS "Mac Mouse Fix"'
      echo "==> Streaming ALL logs from the MMF processes, incl. system frameworks (noisy)…"
    else
      PREDICATE='senderImagePath CONTAINS "Mac Mouse Fix"'
      echo "==> Streaming MMF's own logs (App + Helper). Ctrl-C to stop…"
      echo "    (MMF_LOG_ALL=1 ./dev.sh logs  to also include system framework logs)"
    fi
    echo
    exec log stream --level debug --style compact --predicate "$PREDICATE"
    ;;

  logs-dump)
    # Past logs rather than a live stream. os_log does NOT persist info/debug to disk, so this
    # shows far less than `logs` does live — a fallback for "it already broke and I had no
    # stream running", not a replacement.
    SINCE="${2:-15m}"
    echo "==> Dumping MMF logs from the last $SINCE…"
    echo "    NOTE: os_log doesn't persist info/debug, so this is sparse by design."
    echo "    For the full picture run './dev.sh logs' in another tab and reproduce the issue."
    echo
    exec log show --last "$SINCE" --info --debug --style compact \
      --predicate 'senderImagePath CONTAINS "Mac Mouse Fix"'
    ;;

  logs-record)
    scroll_log_target="gui/$(id -u)/$SCROLL_LOG_LABEL"
    if launchctl print "$scroll_log_target" >/dev/null 2>&1; then
      die "Scroll logging is already running: $SCROLL_LOG_FILE"
    fi

    : > "$SCROLL_LOG_FILE"
    : > "$SCROLL_LOG_STATUS_FILE"
    clear_scroll_log_segments
    # launchctl owns the recorder so it survives after this script or a coding-agent
    # command session exits. A plain background/nohup process can be reaped with its shell.
    launchctl submit -l "$SCROLL_LOG_LABEL" \
      -o "$SCROLL_LOG_STATUS_FILE" \
      -e "$SCROLL_LOG_STATUS_FILE" \
      -- "$DEV_SCRIPT_PATH" logs-record-worker "$SCROLL_LOG_FILE"
    sleep 0.5
    launchctl print "$scroll_log_target" >/dev/null 2>&1 \
      || die "Log recorder failed to start. See: $SCROLL_LOG_STATUS_FILE"

    echo "==> Recording the latest $SCROLL_LOG_LIMIT MFSCROLL events in the background"
    echo "    Snapshot: $SCROLL_LOG_FILE"
    echo "    Run './dev.sh logs-record-snapshot' to refresh it without stopping"
    echo "    Run './dev.sh logs-record-stop' when the long-running capture is no longer needed"
    ;;

  logs-record-worker)
    # Internal launchd entry point. The explicit path argument preserves MMF_SCROLL_LOG_FILE,
    # since `launchctl submit` does not reliably forward the caller's complete environment.
    SCROLL_LOG_FILE="${2:-$SCROLL_LOG_FILE}"
    set_scroll_log_paths
    # MFSCROLL telemetry uses info level, so recording it does not globally enable
    # the helper's numerous unrelated per-frame debug traces.
    /usr/bin/log stream --level info --style compact \
      --predicate 'senderImagePath CONTAINS "Mac Mouse Fix Helper" AND eventMessage CONTAINS "MFSCROLL_"' \
      | store_scroll_log_stream
    ;;

  logs-record-filter)
    # Internal test entry point: accepts `log stream`-style lines on stdin.
    store_scroll_log_stream
    ;;

  logs-record-snapshot)
    snapshot_scroll_log
    echo "==> Refreshed rolling scroll log snapshot"
    echo "    File: $SCROLL_LOG_FILE"
    echo "    Events: $(wc -l < "$SCROLL_LOG_FILE" | tr -d ' ') (maximum $SCROLL_LOG_LIMIT)"
    ;;

  logs-record-stop)
    scroll_log_target="gui/$(id -u)/$SCROLL_LOG_LABEL"
    if ! launchctl print "$scroll_log_target" >/dev/null 2>&1; then
      die "No background scroll log recorder was found"
    fi
    launchctl bootout "$scroll_log_target"
    snapshot_scroll_log
    echo "==> Scroll log recording stopped"
    echo "    File: $SCROLL_LOG_FILE"
    echo "    Events: $(wc -l < "$SCROLL_LOG_FILE" | tr -d ' ') (maximum $SCROLL_LOG_LIMIT)"
    ;;

  ring-capture-report)
    capture_file="${2:-$SCROLL_LOG_FILE}"
    require_command python3
    python3 Tests/ring_capture_analyzer.py "$capture_file"
    ;;

  ring-engine)
    ring_engine="${2:-}"
    if [ -z "$ring_engine" ]; then
      configured_engine="$(defaults read "$HELPER_LABEL" MFRingScrollEngine 2>/dev/null || true)"
      echo "${configured_engine:-legacy}"
      exit 0
    fi
    case "$ring_engine" in
      legacy|ring-shadow|ring-live) ;;
      *) die "Engine must be legacy, ring-shadow, or ring-live" ;;
    esac
    defaults write "$HELPER_LABEL" MFRingScrollEngine "$ring_engine"
    echo "==> Debug ring engine set to: $ring_engine"
    echo "    Restart with './dev.sh run' for the immutable startup selection to take effect"
    [ "$ring_engine" != "ring-live" ] \
      || echo "    ring-live is TB800-only, independent Wheel/Raw-Pan, Regular custom-acceleration-only"
    ;;

  stop)
    do_stop
    ;;

  clean)
    echo "==> Cleaning…"
    xcodebuild -project "$PROJECT" -scheme "$APP_SCHEME" clean >/dev/null
    rm -rf ~/Library/Developer/Xcode/DerivedData/Mouse_Fix-*
    echo "==> Clean."
    ;;

  *)
    awk '
      NR < 3 { next }
      !/^#/ { exit }
      { sub(/^# ?/, ""); print }
    ' "$0"
    exit 1
    ;;
esac
