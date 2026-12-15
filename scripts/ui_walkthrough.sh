#!/usr/bin/env bash
# Accessibility-driven UI walkthrough: builds the app and a fixture library,
# runs MSR_UI_SCENARIO=ui-walkthrough (presses, selects and types through the
# app's own accessibility tree and checks the view model and disk after every
# step) and the empty-library scenario, and exits non-zero if any step failed.
#
# Usage: scripts/ui_walkthrough.sh
#
# Live mode (default) needs ELEVENLABS_API_KEY: step 7 records via the real
# Record button and transcribes once. With MSR_UI_WALKTHROUGH_SKIP_LIVE=1 (CI)
# no key is needed: placeholder keys are exported for every provider that has
# none (so the Keychain is never read), step 7 still presses Record/Stop and
# checks the saved recording but skips transcription and auto-title, and no
# request is sent to a provider. No Accessibility or Screen Recording
# permission needed; the app window appears on screen briefly and never takes
# keyboard focus. Only the app processes this script launches are ever killed.
#
# Environment:
#   MSR_UI_FIXTURE      fixture folder, wiped first (default: a fresh temp folder per
#                       run, removed afterwards: parallel runs sharing one default
#                       folder wiped each other's library mid-walkthrough)
#   MSR_UI_SKIP_BUILD   set to skip `swift build`
#   MSR_UI_WALKTHROUGH_SKIP_LIVE=1   run without a provider key (see above)
#   MSR_UI_WALKTHROUGH_TIMEOUT       seconds per scenario before the watchdog kills it (default 300)
#   MSR_UI_WALKTHROUGH_LOG_DIR       keep each scenario's full log and JSON step lines here
#   MSR_UI_WALKTHROUGH_SNAPSHOT_DIR  capture the window at the end of each scenario
#                                    (MSR_UI_SNAPSHOT_PATH); kept only when the scenario failed
#   MSR_UI_WALKTHROUGH_ONLY / MSR_UI_WALKTHROUGH_DUMP   passed through (see UIWalkthrough.swift)
#
# A host where the app cannot read its own accessibility tree reports
# {"walkthrough":"unsupported",...}; that counts as neutral (warning, exit 0).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TMP_ROOT%/}/msr-ui-walkthrough.XXXXXX")"
FIXTURE="${MSR_UI_FIXTURE:-$WORK/fixture}"
trap 'rm -rf "$WORK"' EXIT
CLIP="$ROOT_DIR/Tests/Fixtures/meeting-en.m4a"
BINARY="$ROOT_DIR/.build/debug/MSRMeetingRecorder"
TIMEOUT="${MSR_UI_WALKTHROUGH_TIMEOUT:-300}"
LOG_DIR="${MSR_UI_WALKTHROUGH_LOG_DIR:-}"
SNAPSHOT_DIR="${MSR_UI_WALKTHROUGH_SNAPSHOT_DIR:-}"

if [[ "${MSR_UI_WALKTHROUGH_SKIP_LIVE:-}" == "1" ]]; then
  for variable in ELEVENLABS_API_KEY OPENAI_API_KEY DEEPSEEK_API_KEY; do
    if [[ -z "${!variable:-}" ]]; then export "$variable=walkthrough-placeholder-key"; fi
  done
elif [[ -z "${ELEVENLABS_API_KEY:-}" ]]; then
  echo "ELEVENLABS_API_KEY is not set; the record → transcribe step needs it" >&2
  echo "(or set MSR_UI_WALKTHROUGH_SKIP_LIVE=1 to skip the live checks)." >&2
  exit 2
fi

if [[ -z "${MSR_UI_SKIP_BUILD:-}" ]]; then
  (cd "$ROOT_DIR" && swift build 2>&1 | tail -3)
fi

"$ROOT_DIR/scripts/make_ui_fixture.sh" "$FIXTURE"
EMPTY="$WORK/empty"
mkdir -p "$EMPTY"
touch "$EMPTY/.msr-fixture"  # fixture sentinel (AutomatedRunGuard)
[[ -n "$LOG_DIR" ]] && mkdir -p "$LOG_DIR"
[[ -n "$SNAPSHOT_DIR" ]] && mkdir -p "$SNAPSHOT_DIR"

warn() {
  echo "WARNING: $1" >&2
  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::warning title=UI walkthrough::$1"; fi
}

status=0
# run NAME KEY=VALUE... : launches the app with the scenario env and judges it by
# its JSON summary line (the exit code is 0 in snapshot mode, so it is not enough).
run() {
  local name="$1"; shift
  echo "== $name"
  local log; log="$(mktemp "${TMP_ROOT%/}/msr-ui-walkthrough-log.XXXXXX")"
  local snapshot=""
  local extra=()
  if [[ -n "$SNAPSHOT_DIR" ]]; then
    snapshot="$SNAPSHOT_DIR/$name.png"
    extra=(MSR_UI_SNAPSHOT_PATH="$snapshot")
  fi

  env "$@" ${extra[@]+"${extra[@]}"} "$BINARY" >"$log" 2>&1 &
  local pid=$!
  # Watchdog: kills only the PID launched above, never by process name.
  ( sleep "$TIMEOUT"; kill -TERM "$pid" 2>/dev/null && { sleep 5; kill -KILL "$pid" 2>/dev/null; } ) >/dev/null 2>&1 &
  local watchdog=$!
  local code=0
  wait "$pid" || code=$?
  kill "$watchdog" 2>/dev/null || true
  wait "$watchdog" 2>/dev/null || true

  grep -E '"step"|"walkthrough"' "$log" || true
  local summary; summary="$(grep -E '"walkthrough"' "$log" | tail -1 || true)"
  local outcome
  if [[ "$summary" == *'"walkthrough":"unsupported"'* ]]; then
    outcome=unsupported
    warn "$name not run: this host refuses accessibility requests to the app's own process ($summary)"
  elif [[ "$summary" == *'"walkthrough":"done"'* && "$summary" == *'"failed":0,'* && $code -eq 0 ]]; then
    outcome=passed
  else
    outcome=failed
    status=1
    if [[ -z "$summary" ]]; then
      echo "-- no summary line (exit $code$( ((code > 128)) && echo ", killed after ${TIMEOUT}s?")); last log lines:"
      tail -20 "$log"
    fi
  fi

  if [[ -n "$LOG_DIR" ]]; then
    cp "$log" "$LOG_DIR/$name.log"
    grep -E '"step"|"walkthrough"' "$log" >"$LOG_DIR/$name.jsonl" || true
  fi
  if [[ -n "$snapshot" && "$outcome" != failed ]]; then rm -f "$snapshot"; fi
  rm -f "$log"
}

run ui-walkthrough \
  MSR_RECORDINGS_FOLDER="$FIXTURE" MSR_FAKE_RECORDER_CLIP="$CLIP" MSR_UI_SCENARIO=ui-walkthrough
run ui-walkthrough-empty \
  MSR_RECORDINGS_FOLDER="$EMPTY" MSR_FAKE_RECORDER_CLIP="$CLIP" MSR_UI_SCENARIO=ui-walkthrough-empty

if [[ $status -eq 0 ]]; then
  echo "UI walkthrough passed"
else
  echo "UI walkthrough FAILED" >&2
fi
exit $status
