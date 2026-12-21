#!/usr/bin/env bash
# Quit during a save that never ends: runs MSR_UI_SCENARIO=quit-while-saving
# once per quit path (the still-saving notice's "Quit…", a Quit from the menu
# after the notice, and a second Quit while the first one waits). Each run
# starts a recording with the fake recorder, stops it into a save that never
# returns, quits, and must exit by itself. The app is then launched once more
# on the same folder: it must recover exactly one recording, whole, and leave
# no session record or capture file behind.
#
# Usage: scripts/quit_while_saving_test.sh [path…]   (default: all three)
#
# Environment:
#   MSR_QUIT_SKIP_BUILD   set to skip `swift build`
#
# Never touches the real library: the app runs with MSR_RECORDINGS_FOLDER and
# a private TMPDIR. Exits non-zero if any path fails.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLIP="$ROOT_DIR/Tests/Fixtures/meeting-en.m4a"
BINARY="$ROOT_DIR/.build/debug/MSRMeetingRecorder"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/msr-quit-saving.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if [[ -z "${MSR_QUIT_SKIP_BUILD:-}" ]]; then
  (cd "$ROOT_DIR" && swift build >/dev/null)
fi

paths=("$@")
(( ${#paths[@]} )) || paths=(notice late-quit second-quit)
status=0

for path in "${paths[@]}"; do
  folder="$WORK/$path/library"
  app_tmp="$WORK/$path/tmp"
  mkdir -p "$folder" "$app_tmp"
  : >"$folder/.msr-fixture"
  log="$WORK/$path/quit.log"

  set +e
  perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' 60 \
    env TMPDIR="$app_tmp/" ELEVENLABS_API_KEY= OPENAI_API_KEY= DEEPSEEK_API_KEY= \
    MSR_RECORDINGS_FOLDER="$folder" MSR_FAKE_RECORDER_CLIP="$CLIP" MSR_FAKE_RECORDER_HOLD_STOP=1 \
    MSR_UI_SCENARIO=quit-while-saving MSR_UI_SCENARIO_QUIT_PATH="$path" MSR_UI_SCENARIO_QUIT_ANSWER=quit \
    "$BINARY" >"$log" 2>&1
  quit_status=$?
  set -e
  grep '^{"quit"' "$log" || true

  reasons=()
  (( quit_status == 0 )) || reasons+=("the app exited with status $quit_status")
  grep -q '"quit":"error"' "$log" && reasons+=("the scenario reported an error")
  grep -q '"secondQuitEnded":false' "$log" && reasons+=("the second Quit did not end the app")
  ls "$folder"/.session-*.json >/dev/null 2>&1 || reasons+=("no session record was left for recovery")

  # The next launch: recovery runs at startup; a snapshot run exits by itself.
  set +e
  perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' 60 \
    env TMPDIR="$app_tmp/" ELEVENLABS_API_KEY= OPENAI_API_KEY= DEEPSEEK_API_KEY= \
    MSR_RECORDINGS_FOLDER="$folder" MSR_UI_SNAPSHOT_PATH="$WORK/$path/after.png" \
    "$BINARY" >"$WORK/$path/relaunch.log" 2>&1
  relaunch_status=$?
  set -e
  (( relaunch_status == 0 )) || reasons+=("the relaunch exited with status $relaunch_status")

  recordings=$(find "$folder" -maxdepth 1 -name '*.m4a' ! -name '.*' | wc -l | tr -d ' ')
  leftovers=$(find "$folder" -maxdepth 1 \( -name '.session-*.json' -o -name '.in-progress-*' -o -name '..in-progress-*' -o -name '.final-*' \) | wc -l | tr -d ' ')
  [[ "$recordings" == 1 ]] || reasons+=("$recordings recordings after the relaunch, expected 1")
  [[ "$leftovers" == 0 ]] || reasons+=("$leftovers session or capture files left after the relaunch")
  [[ -d "$folder/recovery-failed" ]] && reasons+=("something was moved to recovery-failed")
  if [[ "$recordings" == 1 ]]; then
    audio=$(find "$folder" -maxdepth 1 -name '*.m4a' ! -name '.*')
    cmp -s "$audio" "$CLIP" || reasons+=("the recovered audio differs from what was captured")
  fi

  if (( ${#reasons[@]} )); then
    status=1
    printf 'FAIL %s: %s\n' "$path" "$(IFS=';'; echo "${reasons[*]}")"
    tail -5 "$log" | cut -c1-200
  else
    printf 'PASS %s: quit by itself, one recording recovered whole\n' "$path"
  fi
done
exit $status
