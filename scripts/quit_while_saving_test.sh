#!/usr/bin/env bash
# Quit during a save that never ends: runs MSR_UI_SCENARIO=quit-while-saving
# once per quit path. Each run starts a recording with the fake recorder,
# stops it into a save that never returns, quits, and must exit by itself.
# The app is then launched once more on the same folder: it must recover the
# recording, whole, and leave no session record or capture file behind.
#
# Paths:
#   notice         "Quit…" in the still-saving notice
#   late-quit      Quit from the menu once the notice shows
#   late-key-quit  ⌘Q (a key event) once the notice shows
#   second-quit    Quit at once (it waits for the save and is handed back
#                  when the notice shows), then Quit again
#   key-quit       as second-quit, the second one as a ⌘Q key event
#   early-second-quit  the second Quit arrives while the first is pending
#   slow-save      the save only takes a few seconds: one Quit, handed back
#                  when the notice shows; the app must quit by itself when
#                  the save is done, with the recording already saved
# A path with "+library" appended (e.g. notice+library) also takes the
# library lock for good and leaves editor text unsaved before quitting: one
# recording is saved normally first, so two are expected afterwards.
#
# Usage: scripts/quit_while_saving_test.sh [path…]   (default: all)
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

# Nothing is sent to a provider. Placeholder keys keep the app from reading
# the Keychain, whose access prompt blocks unsigned debug builds.
key_env=(ELEVENLABS_API_KEY=msr-quit-placeholder OPENAI_API_KEY=msr-quit-placeholder
         DEEPSEEK_API_KEY=msr-quit-placeholder)

paths=("$@")
(( ${#paths[@]} )) || paths=(notice late-quit late-key-quit second-quit key-quit early-second-quit slow-save
                           notice+library late-quit+library key-quit+library early-second-quit+library)
status=0

for path in "${paths[@]}"; do
  quit_path="${path%+library}"
  if [[ "$path" == *+library ]]; then hold_library=1; hold_stop=2; expected=2; else hold_library=0; hold_stop=1; expected=1; fi
  hold_seconds=""
  [[ "$quit_path" == slow-save ]] && hold_seconds=3
  folder="$WORK/$path/library"
  app_tmp="$WORK/$path/tmp"
  mkdir -p "$folder" "$app_tmp"
  : >"$folder/.msr-fixture"
  log="$WORK/$path/quit.log"

  set +e
  perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' 60 \
    env TMPDIR="$app_tmp/" "${key_env[@]}" \
    MSR_RECORDINGS_FOLDER="$folder" MSR_FAKE_RECORDER_CLIP="$CLIP" MSR_FAKE_RECORDER_HOLD_STOP="$hold_stop" \
    MSR_UI_SCENARIO=quit-while-saving MSR_UI_SCENARIO_QUIT_PATH="$quit_path" MSR_UI_SCENARIO_QUIT_ANSWER=quit \
    MSR_UI_SCENARIO_HOLD_LIBRARY="$hold_library" MSR_FAKE_RECORDER_HOLD_SECONDS="$hold_seconds" \
    "$BINARY" >"$log" 2>&1
  quit_status=$?
  set -e
  grep '^{"quit"' "$log" || true

  reasons=()
  (( quit_status == 0 )) || reasons+=("the app exited with status $quit_status")
  grep -q '"quit":"error"' "$log" && reasons+=("the scenario reported an error")
  grep -q '"secondQuitEnded":false' "$log" && reasons+=("the second Quit did not end the app")
  if [[ "$quit_path" == slow-save ]]; then
    grep -q '"quitsWhenSaved":true' "$log" || reasons+=("the Quit was not handed back while the save ran")
    ls "$folder"/.session-*.json >/dev/null 2>&1 && reasons+=("the app quit before the save was done")
  else
    ls "$folder"/.session-*.json >/dev/null 2>&1 || reasons+=("no session record was left for recovery")
  fi

  # The next launch: recovery runs at startup; a snapshot run exits by itself.
  set +e
  perl -e 'alarm shift @ARGV; exec @ARGV or die "exec: $!"' 60 \
    env TMPDIR="$app_tmp/" "${key_env[@]}" \
    MSR_RECORDINGS_FOLDER="$folder" MSR_UI_SNAPSHOT_PATH="$WORK/$path/after.png" \
    "$BINARY" >"$WORK/$path/relaunch.log" 2>&1
  relaunch_status=$?
  set -e
  (( relaunch_status == 0 )) || reasons+=("the relaunch exited with status $relaunch_status")

  recordings=$(find "$folder" -maxdepth 1 -name '*.m4a' ! -name '.*' | wc -l | tr -d ' ')
  leftovers=$(find "$folder" -maxdepth 1 \( -name '.session-*.json' -o -name '.in-progress-*' -o -name '..in-progress-*' -o -name '.final-*' \) | wc -l | tr -d ' ')
  [[ "$recordings" == "$expected" ]] || reasons+=("$recordings recordings after the relaunch, expected $expected")
  [[ "$leftovers" == 0 ]] || reasons+=("$leftovers session or capture files left after the relaunch")
  [[ -d "$folder/recovery-failed" ]] && reasons+=("something was moved to recovery-failed")
  while IFS= read -r audio; do
    cmp -s "$audio" "$CLIP" || reasons+=("the audio of $(basename "$audio") differs from what was captured")
  done < <(find "$folder" -maxdepth 1 -name '*.m4a' ! -name '.*')

  if (( ${#reasons[@]} )); then
    status=1
    printf 'FAIL %s: %s\n' "$path" "$(IFS=';'; echo "${reasons[*]}")"
    tail -5 "$log" | cut -c1-200
  else
    printf 'PASS %s: quit by itself, the recording was recovered whole\n' "$path"
  fi
done
exit $status
