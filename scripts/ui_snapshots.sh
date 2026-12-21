#!/usr/bin/env bash
# Captures MSR UI snapshots against a fixture library (no screen recording needed).
#
# Usage: scripts/ui_snapshots.sh <prefix> [shot ...]
#   prefix  file prefix, e.g. "before" or "after" -> artifacts/ui-<prefix>-<shot>.png
#   shot    any of the names listed in SHOTS below (default: all)
#
# Environment:
#   MSR_UI_FIXTURE      fixture folder (default: a fresh temp folder per run, removed
#                       afterwards, so parallel runs never share or wipe one)
#   MSR_UI_OUT_DIR      output folder (default: <repo>/artifacts)
#   MSR_UI_SKIP_BUILD   set to skip `swift build`
#   MSR_UI_SNAPSHOT_LANGUAGE  en|id|ms|es|de|system: UI language for every shot (default en)
#
# Each shot launches the app briefly; its window appears on screen, captures
# itself via UISnapshotCapture and quits.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PREFIX="${1:?usage: scripts/ui_snapshots.sh <prefix> [shot ...]}"
shift || true

TMP_ROOT="${TMPDIR:-/tmp}"
if [[ -n "${MSR_UI_FIXTURE:-}" ]]; then
  FIXTURE="$MSR_UI_FIXTURE"
else
  WORK="$(mktemp -d "${TMP_ROOT%/}/msr-ui-snapshots.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  FIXTURE="$WORK/fixture"
fi
EMPTY_FIXTURE="${FIXTURE%/}-empty"
OUT_DIR="${MSR_UI_OUT_DIR:-$ROOT_DIR/artifacts}"
mkdir -p "$OUT_DIR"

if [[ ! -d "$FIXTURE" ]]; then
  "$ROOT_DIR/scripts/make_ui_fixture.sh" "$FIXTURE"
elif [[ ! -f "$FIXTURE/.msr-fixture" ]]; then
  # The app refuses snapshot runs on a folder without the fixture sentinel
  # (AutomatedRunGuard); never stamp a folder this script did not create.
  echo "Refusing: $FIXTURE exists but is not a fixture made by make_ui_fixture.sh (no .msr-fixture)." >&2
  exit 1
fi
if [[ -d "$EMPTY_FIXTURE" && ! -f "$EMPTY_FIXTURE/.msr-fixture" && -n "$(ls -A "$EMPTY_FIXTURE")" ]]; then
  echo "Refusing: $EMPTY_FIXTURE exists, is not empty and has no .msr-fixture sentinel." >&2
  exit 1
fi
mkdir -p "$EMPTY_FIXTURE"
touch "$EMPTY_FIXTURE/.msr-fixture"

# name|folder(fixture/empty)|key=value env pairs separated by spaces
SHOTS=(
  "light-review|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=review"
  "dark-review|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=review"
  "light-notes|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes"
  "dark-notes|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes"
  "light-notes-speaker-popover|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_TRANSCRIPT_MODE=read MSR_UI_SNAPSHOT_SPEAKER_POPOVER=0 MSR_UI_SNAPSHOT_SPEAKER_DRAFT=Sarah"
  "light-notes-edit|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_TRANSCRIPT_MODE=edit"
  "light-export|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=export"
  "dark-export|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=export"
  "light-warning|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=3 MSR_UI_SNAPSHOT_TAB=review"
  "dark-failed-job|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=2 MSR_UI_SNAPSHOT_TAB=notes"
  "light-min-size|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_SIZE=980x640"
  "dark-billing-pause|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_BILLING_PAUSE=1"
  "light-billing-pause-min|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_BILLING_PAUSE=1 MSR_UI_SNAPSHOT_SIZE=980x640 MSR_UI_SNAPSHOT_LANGUAGE=de"
  "dark-queue-offline|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_QUEUE_HOLD=offline"
  "light-queue-retry|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_QUEUE_HOLD=retry MSR_UI_SNAPSHOT_LANGUAGE=id"
  "light-queue-storage-min|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_QUEUE_HOLD=storage MSR_UI_SNAPSHOT_SIZE=980x640 MSR_UI_SNAPSHOT_LANGUAGE=de"
  "light-queue-key-min|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=1 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_QUEUE_HOLD=key MSR_UI_SNAPSHOT_SIZE=980x640 MSR_UI_SNAPSHOT_LANGUAGE=de"
  "light-ready|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=none"
  "light-empty|empty|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=none"
  "dark-empty|empty|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=none"
  "light-notes-find|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_FIND=release"
  "dark-notes-search-highlight|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SEARCH=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes"
  "light-notes-replace|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_FIND=release MSR_UI_SNAPSHOT_FIND_MODE=replace MSR_UI_SNAPSHOT_REPLACE=launch"
  "light-search|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SEARCH=review MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=review"
  "light-settings|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general"
  "dark-settings|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general"
  "light-settings-capture|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general MSR_UI_SNAPSHOT_RECORDING_QUALITY=voice MSR_UI_SNAPSHOT_EXCLUDED_APPS=com.apple.finder,com.apple.Music,com.example.not-installed"
  "dark-settings-capture|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general MSR_UI_SNAPSHOT_RECORDING_QUALITY=voice MSR_UI_SNAPSHOT_EXCLUDED_APPS=com.apple.finder,com.apple.Music,com.example.not-installed"
  "light-settings-transcription|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=transcription"
  "dark-settings-transcription|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=transcription"
  "light-settings-transcription-keys|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=transcription MSR_UI_SNAPSHOT_SETTINGS_SCROLL=bottom"
  "light-busy-min|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_BUSY=summary,folder MSR_UI_SNAPSHOT_SIZE=980x640 MSR_UI_SNAPSHOT_LANGUAGE=de"
  "dark-busy|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_BUSY=summary,folder MSR_UI_SNAPSHOT_LANGUAGE=id"
  "light-saving-long|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_BUSY=saving"
  "dark-recovery-skip-min|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_BUSY=recovery MSR_UI_SNAPSHOT_SIZE=980x640 MSR_UI_SNAPSHOT_LANGUAGE=id"
  "light-settings-notes-busy|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general MSR_UI_SNAPSHOT_SETTINGS_SCROLL=bottom MSR_UI_SNAPSHOT_NOTES_FOLDER=${EMPTY_FIXTURE} MSR_UI_SNAPSHOT_BUSY=notes MSR_UI_SNAPSHOT_LANGUAGE=de"
  "light-settings-notes|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=general MSR_UI_SNAPSHOT_SETTINGS_SCROLL=bottom MSR_UI_SNAPSHOT_NOTES_FOLDER=${EMPTY_FIXTURE}"
  "light-settings-advanced|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=advanced"
  "light-settings-health|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=settings MSR_UI_SNAPSHOT_SETTINGS_TAB=health"
  "light-quick-recorder|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_WINDOW=quick"
  "dark-quick-recorder|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_WINDOW=quick"
  "dark-quick-recorder-recording|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_WINDOW=quick MSR_UI_SNAPSHOT_QUICK_RECORDING=4"
  "light-onboarding-step1|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_ONBOARDING=1 MSR_UI_SNAPSHOT_ONBOARDING_STEP=1"
  "light-onboarding-step2|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_ONBOARDING=1 MSR_UI_SNAPSHOT_ONBOARDING_STEP=2"
  "light-onboarding-step3|fixture|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_ONBOARDING=1 MSR_UI_SNAPSHOT_ONBOARDING_STEP=3"
  "dark-onboarding-step4|fixture|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_ONBOARDING=1 MSR_UI_SNAPSHOT_ONBOARDING_STEP=4"
  "light-storage-no-audio|storage|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=review"
  "dark-storage-no-audio|storage|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=review"
  "light-storage-retention-notice|storage|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_TAB=notes MSR_UI_SNAPSHOT_RETENTION_DAYS=2"
  "light-storage-retention-review|storage|MSR_UI_SNAPSHOT_APPEARANCE=light MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_RETENTION_DAYS=2 MSR_UI_SNAPSHOT_RETENTION_REVIEW=1"
  "dark-storage-retention-review|storage|MSR_UI_SNAPSHOT_APPEARANCE=dark MSR_UI_SNAPSHOT_SELECT=0 MSR_UI_SNAPSHOT_RETENTION_DAYS=2 MSR_UI_SNAPSHOT_RETENTION_REVIEW=1"
)

# A copy of the fixture for the storage shots (issue #11): the newest
# recording's audio removed ("Delete Audio, Keep Notes"), and transcripts on
# two older recordings so a retention pass has candidates. Never touches $FIXTURE.
STORAGE_FIXTURE="${FIXTURE%/}-storage"
make_storage_fixture() {
  rm -rf "$STORAGE_FIXTURE"
  cp -R "$FIXTURE" "$STORAGE_FIXTURE"
  local sync="$STORAGE_FIXTURE/recording-6f1c2a8e4b3d4e5f9a1b2c3d4e5f6a01"
  rm -f "$sync.m4a" "$sync.waveform"
  sed -i '' -e 's/^  "audioFileName" :/  "audioRemovedAt" : "'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'",\
  "audioFileName" :/' "$sync.json"
  printf '%s' "Thanks for joining. We talked about note taking during meetings." \
    > "$STORAGE_FIXTURE/recording-3d4e5f6a7b8c4d9e8f0a1b2c3d4e5f05.transcript.txt"
}

if [[ -z "${MSR_UI_SKIP_BUILD:-}" ]]; then
  (cd "$ROOT_DIR" && swift build --product MSRMeetingRecorder >/dev/null)
fi
BIN_DIR="$(cd "$ROOT_DIR" && swift build --show-bin-path)"
BINARY="$BIN_DIR/MSRMeetingRecorder"
# SwiftUI `Text` looks its strings up in Bundle.main, which for a bare debug
# executable is its folder; put the *.lproj tables there (as package_app.sh does
# in Contents/Resources) so MSR_UI_SNAPSHOT_LANGUAGE shows translated UI.
for localization in "$BIN_DIR"/MSRMacSoundRecorder_MSRMeetingRecorder.bundle/*.lproj; do
  [[ -d "$localization" ]] || continue
  rm -rf "$BIN_DIR/$(basename "$localization")"
  cp -R "$localization" "$BIN_DIR/"
done
# English unless asked otherwise, so shots do not follow the Mac's language.
export MSR_UI_SNAPSHOT_LANGUAGE="${MSR_UI_SNAPSHOT_LANGUAGE:-en}"

wanted=("$@")
for shot in "${SHOTS[@]}"; do
  IFS='|' read -r name folder pairs <<<"$shot"
  if (( ${#wanted[@]} > 0 )); then
    match=0
    for w in "${wanted[@]}"; do [[ "$w" == "$name" ]] && match=1; done
    (( match )) || continue
  fi
  target="$FIXTURE"
  [[ "$folder" == "empty" ]] && target="$EMPTY_FIXTURE"
  if [[ "$folder" == "storage" ]]; then make_storage_fixture; target="$STORAGE_FIXTURE"; fi
  output="$OUT_DIR/ui-$PREFIX-$name.png"
  rm -f "$output"
  log="$(mktemp -t msr-ui-snapshot)"
  # shellcheck disable=SC2086
  env MSR_RECORDINGS_FOLDER="$target" MSR_UI_SNAPSHOT_PATH="$output" $pairs "$BINARY" >"$log" 2>&1 &
  pid=$!
  # Watchdog: never let a stuck launch (e.g. a system prompt) block the loop.
  for _ in $(seq 1 40); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    echo "MSR snapshot: $name timed out" >&2
  fi
  wait "$pid" 2>/dev/null || true
  grep "MSR snapshot" "$log" || echo "MSR snapshot: no output for $name" >&2
  rm -f "$log"
done
