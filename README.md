# MSR Mac Meeting Recorder

MSR 1.5A is a native macOS meeting-recording workbench built with SwiftUI. It records microphone audio, all Mac system audio, or both; saves automatically on sleep; and turns recordings into editable, searchable, exportable meeting notes with ElevenLabs or OpenAI for transcription and OpenAI or DeepSeek for summaries and titles.

The 1.0B sleep-safety update retains PCM audio until the final M4A is published.
See [automatic save on sleep](docs/SLEEP_SAFETY.md) for behavior, verification,
temporary storage requirements, and the physical lid-close acceptance checklist.

## Current Shape

- Native SwiftUI app target: `MSRMeetingRecorder`
- Core library/history target: `MSRCore`
- Audio/provider/local API services target: `MSRServices`
- SwiftPM unit/integration tests plus the `MSRTestRunner` E2E fake-provider harness
- Immutable recording storage with lazy migration from pre-1.0 libraries
- Review waveform, seeking, playback speeds, non-destructive trim, and selected-range transcription
- UI in English, Bahasa Indonesia, Bahasa Melayu, Español and Deutsch (Settings → General → Language), themes, menu-bar control, and Control–Option–R global recording shortcut
- TXT, Markdown, SRT, and DOCX export (DOCX is written by a small built-in ZIP writer; the app has no third-party runtime dependencies, and swift-testing is used by the test target only)
- Optional auto-transcribe after every finished recording, auto-title from the transcript, and auto-summarize
- Transcription language hint (Automatic, English, Bahasa Indonesia)
- Named speakers: click a speaker in the transcript to rename it everywhere
- One-step meeting notes (title, summary, action items, transcript) to copy or export as Markdown

The default transcription provider is ElevenLabs. Summaries and remote titles use OpenAI or DeepSeek (see API Keys).

## Auto-Transcribe and Auto-Title

Settings → Transcription & AI has two switches:

- **Auto-transcribe new recordings** (off by default): every recording you stop is queued for transcription immediately, using the selected provider's saved key. Recordings that are empty or shorter than three seconds are skipped, and the status bar says why. Imported and recovered recordings are never auto-transcribed.
- **Auto-title recordings from the transcript** (on by default): when a transcript arrives for a recording that still has its default `Meeting yyyy-MM-dd HH.mm` name, the title is replaced with one derived from the transcript. With an OpenAI or DeepSeek key the title comes from the model; without one a local heuristic picks the first substantive sentence (English and Indonesian filler is skipped). A title you typed yourself is never overwritten, even if you rename while transcription is running. Auto-titled recordings show an "Auto-titled" badge; renaming keeps your title from then on.

Both switches work with ElevenLabs or OpenAI as the transcription provider. With an OpenAI or DeepSeek key saved, the beginning of each transcript is sent to that provider to name the recording; without one the title is generated on this Mac.

**Transcription language** (Automatic by default) sends a language hint with each upload: `en` for English, `id` for Bahasa Indonesia, nothing for Automatic (the provider detects it). Pick a language when automatic detection mixes up English and Indonesian speech.

## Auto-Summarize

Settings → Transcription & AI → Summary has **Auto-summarize after transcription** (off by default). It is optional and needs an OpenAI **or** DeepSeek API key; without either key the switch is disabled and says so.

- When it is on, every transcription you queue (automatic or manual) writes a summary right after its transcript, using the **Summary provider** you picked. If that provider has no key, the other one is used when it has a key; the footer under the switch names the provider that will be used. The choice is captured when the job is queued.
- A failed summary never fails the transcription: the transcript is kept, the status bar and a dismissible notice say why ("Auto-summary failed: …"), and you can press Summarize to try again. A successful one shows "Summary ready via DeepSeek" (or OpenAI), and the Summary panel header reads "Summary · via DeepSeek" for summaries written in this session.
- Privacy: the full transcript is sent to the summary provider (OpenAI or DeepSeek). Leave the switch off, or remove the keys, to keep transcripts off those services; transcription itself still goes to the transcription provider.

The overflow menu (⋯), Recording → **Copy Meeting Notes** (⌘⇧C), and the next-step button once a summary exists copy shareable Markdown notes: title, date/duration/source, summary, action items, and the speaker-labelled transcript. Export → **Export Meeting Notes…** saves the same notes as a `.md` file.

## Save Notes to a Folder (Obsidian)

Settings → General → Notes: **Save meeting notes to a folder** (off by default) writes each meeting as `<folder>/<file name>.md`, the same Markdown as Copy Meeting Notes preceded by YAML front matter (`title`, `date`, `duration`, `source`, `speakers`, `tags: [meeting, msr]`, `msr_id`). Choose any folder; an Obsidian vault folder works. **Write notes** picks the moment: when the summary is ready (default) or as soon as the transcript is ready. **File name** uses `{date}` (`2026-12-14`), `{time}` (`09.38`) and `{title}`; the default is `{date} {time} – {title}`.

- Later summary/transcript edits, speaker renames and title changes (auto-title or rename) update the same note, matched by `msr_id`; a new title renames the file. Writes are debounced (2 s) and never touch the recording session.
- A note you changed in the folder is never overwritten: MSR writes `… (MSR update).md` next to it and says so once. A note you deleted is not recreated; ⋯ or Recording → **Save Notes to Folder** writes it again. Deleting a recording in MSR never deletes its note.
- When the folder is missing or unmounted, one notice appears and Settings shows a warning with **Retry**; pending notes are written when the folder is back. **Save All Existing Notes…** back-fills every recording that qualifies (after a confirmation with the count).
- The folder is a bookmark in the app's preferences; the recording → note map is `~/Library/Application Support/MSR Meeting Recorder/notes-sync.json`.

## Speaker Names

In Notes → Read, click a speaker chip ("Speaker 1") to name that speaker. Return saves, Escape cancels, and an empty name restores the original label. The name replaces the label everywhere in the transcript text and segments (so Edit mode, search and exports agree); the original label is kept in the recording metadata. ⋯ → **Reset speaker names** restores every original label. Re-transcribing a recording starts again from the provider's labels.

## Find and Replace in Transcripts

- **Search highlighting.** While the sidebar search has text, Notes → Read highlights every matching word in the selected transcript (case- and accent-insensitive, like the search itself), shows "1 of 12 matches" with previous/next (Recording → Find Next/Previous Match, ⌘G / ⇧⌘G), scrolls to each match, and offers a play button that seeks the audio to that passage.
- **Find in Transcript…** (⇧⌘F; ⌘F stays "Search Recordings") opens a find bar over the transcript with **Aa** (match case; off also ignores accents) and **Whole word**. Esc (or ×) closes it.
- **Find and Replace…** (⌥⌘F) switches to Edit text and adds Replace and **Replace All (n)**. Speaker name lines (`Speaker 1:`, `[00:01] Adli:`) are never changed; when the find text is a speaker's name, **Rename speaker instead** renames that speaker everywhere. **Undo Replace** takes back the last replace (one level) as long as the text has not changed since. Replacing saves through the normal transcript autosave and is unavailable while that recording is transcribing or being summarized.
- Matching runs off the main thread: on a 5-hour (~300,000-character) transcript, highlighting takes about 6 ms, find 1 ms and Replace All 5 ms (release build, Apple silicon). The sidebar rows show no snippets.

## Storage

Settings → General → Storage shows the library size, the audio share of it, the number of recordings, the free space on the recordings volume, and the recordings folder. Each sidebar row and the detail subtitle show the recording's size on disk (audio plus transcript, segments, summary, waveform and metadata files), and the sort menu has **Largest first** / **Smallest first**. Sizes come from the folder listing the library load already takes; nothing is rescanned to draw them.

- **Delete Audio, Keep Notes…** (⋯ menu, the row's context menu, or the Recording menu) removes only the audio file and its waveform cache of a recording that has a transcript. A confirmation names the recording and the space freed; there is no undo after it. The row stays with a "no audio" badge, the transcript, summary, speaker names and exports keep working, and the Review tab says when the audio was removed. Playback, trimming and (re-)transcription are disabled for it; Show in Finder reveals the transcript instead. The removal is journaled like a delete, so an interrupted one is finished on the next launch, and the metadata (`audioRemovedAt`) is always written before any audio is removed.
- **Remove audio after** (Off by default; 30, 90, 180 or 365 days) never deletes on its own. At launch and at most once a day it lists recordings older than that (counted from the end of the recording, or from the import date) that still have audio and a transcript, and are not playing, being edited, transcribed or summarized, then shows "N recordings (X GB) are older than D days. Review…". Only **Remove audio** in the review sheet removes anything, and each checked recording is checked again first.
- Older versions (1.4B and earlier) do not list recordings whose audio was removed; the notes and transcript files stay on disk. Settings saved by 1.5 stay readable by 1.4, which falls back to Newest first and the system language for the options it does not know.

Snapshot hooks: `MSR_UI_SNAPSHOT_RETENTION_DAYS=<n>` runs a retention pass (notice), `MSR_UI_SNAPSHOT_RETENTION_REVIEW=1` opens and captures the review sheet; `scripts/ui_snapshots.sh` builds a `-storage` copy of the fixture for these shots.

## Use the App While Recording

Meetings run for hours, so the whole app stays usable during a recording session (recording or paused): select, search and sort recordings, switch tabs, read and edit transcripts and summaries, transcribe, retry or cancel, summarize, copy and export, rename, delete or import other recordings. The recording bar, the floating indicator and the menu-bar quick recorder keep showing the session.

- Locked until the session is saved: the source picker, the recordings folder, and the microphone device (Settings says a different microphone applies to the next recording). Recovery of interrupted recordings also waits, so it never treats the live session's files as orphans.
- Playback works during a session. System-audio capture excludes this app's own audio, but the microphone can still hear your speakers; the first playback in a session says so ("use headphones").
- When the recording is saved, it is selected as before, unless you opened another recording or were editing during the session: then your view stays, edits are saved, and a "Recording saved: …" notice offers Open.
- Library actions report their result in the status bar and a dismissible notice; they never change the session's state.

## Capture Options: Recording Quality and Excluded Apps

Settings → General → Capture (locked during a session; changes apply to the next recording):

- **Recording quality.** Standard (default, unchanged: AAC ~245 kbps stereo, ≈ 110 MB per hour), Compact (AAC 96 kbps stereo, ≈ 43 MB per hour) or Voice (AAC 64 kbps mono with both channels mixed down, ≈ 29 MB per hour). Settings shows the size of a 2-hour meeting. Capture itself still writes sleep-safe PCM; the quality applies where the finished M4A is made (each segment at stop, segments joined after pause/resume). A session keeps the quality it started with, and crash recovery rebuilds with that quality (sessions from older versions: Standard). Compact files still get the upload compression (they measure just above its 96 kbps threshold); Voice files are uploaded as they are.
- **Exclude apps from system audio.** Add running apps or choose one from /Applications; their audio is left out of the system-audio capture (ScreenCaptureKit app exclusion, matched by exact bundle identifier). Exclusions are resolved when a recording starts or resumes: an app that is not running then is not excluded for that segment. During a session the System meter tooltip lists the active exclusions, and a saved recording shows an "Apps excluded" chip naming them. Microphone-only recordings ignore the list.

## Transcription Uploads and Retries

- **Smaller uploads.** With "Compress large/uncompressed uploads" on (default), audio is sent as mono AAC at 48 kbps when that pays off: uncompressed files always, M4A/MP3 when they are above 96 kbps and longer than 2 minutes. The app's own ~245 kbps stereo recordings shrink about 5× (a 60-minute file: about 118 MB → 22 MB, prepared in about 5 s on Apple silicon). If transcoding fails, the original file is sent. Audio beyond the provider's documented limits (ElevenLabs: under 5 GB and up to 15 hours per file; OpenAI: 25 MB) fails at once with a message saying to trim it.
- **Automatic retries, only when nothing was sent.** The app tracks how much of each upload was sent. A network failure before the upload completed (offline, host not found, DNS, or a dropped or timed-out connection mid-upload) cannot have been processed or billed: the job stays queued and is retried after 30 s, 2 min and 10 min (at most 3 times), or as soon as the network comes back or the Mac wakes. The queue row shows "Waiting for network · retrying at HH:mm". A failure after the whole upload was sent may already have been processed, and provider rejections (HTTP 4xx such as a bad key) are never retried automatically. Cancel always wins.
- **Older failures are not retried on upgrade.** Jobs that failed before 1.4B stay failed. Use **Retry all failed** in the transcription queue (or Recording → Retry All Failed Transcriptions…): it asks first, with the count and total audio duration ("Retry 21 transcriptions? About 38 hours of audio will be sent to ElevenLabs."), skips recordings whose audio is missing, and queues them one after another. Each failed row shows why it failed.

## Updates and Diagnostics

- **Check for Updates…** (app menu, or Settings → Advanced → Check now) asks GitHub's public API for the latest release (`/repos/mnuradli1/msr-mac-sound-recorder/releases/latest`: one anonymous GET, 10 s timeout, nothing about you sent) and compares its tag with the running version (`1.4A` < `1.4B` < `1.5A` < `1.10A`; a `v` prefix is ignored). A notice says you're up to date, or offers **Download** (the release's DMG in your browser) and **Release notes**; failures (offline, GitHub's hourly rate limit, releases not public) say why. **Check for updates automatically** (Settings → Advanced, off by default) runs the same check at launch at most once a day, never blocks launch, stays silent unless a newer version exists, and never runs in scenario or snapshot runs.
- **Export Diagnostics…** (app menu, or Settings → Advanced) saves one `.zip` for bug reports, also while recording: `summary.json` (app version/build, macOS version, hardware model, locale, settings without the folder bookmark or device IDs, which keys are present but never the keys), `setup-health.json`, `jobs.json` (the last 50 transcription jobs: status, provider, attempts, failure kind, error message, sizes and times; each recording is a short hash), `library.json` (counts and total sizes only), `status-messages.json` (the last 200 status-bar messages of this run, kept in memory only) and the crash logs from `~/Library/Logs/MSR`. Every text is redacted again: API keys (`sk-…`, `sk_…`), bearer tokens, home-folder paths (shown as `~`) and recording titles and file names. Audio, transcripts and summaries are never included.
- Developer hooks: walkthrough step `14-diagnostics-and-update` exports to a temporary path and checks a stubbed "up to date" result (no network); `MSR_UI_SNAPSHOT_UPDATE_NOTICE=available|uptodate|failed` shows that banner in a snapshot.

## Run

```bash
swift run MSRMeetingRecorder
```

The local API is disabled by default. Advanced settings can enable a loopback-only server on `127.0.0.1:47837`; every endpoint except `/health` requires the per-run bearer token shown there. File requests are limited to the active recordings library.

## Package as a Clickable Mac App

```bash
chmod +x scripts/package_app.sh
./scripts/package_app.sh
open dist/MSR\ Meeting\ Recorder.app
```

The script creates `dist/MSR-Meeting-Recorder-1.5A-app.zip`, `dist/MSR-Meeting-Recorder-1.5A.dmg`, SHA-256 checksums, provenance metadata, and a generated Homebrew cask. Set `APPLE_SIGNING_IDENTITY` and `APPLE_NOTARY_PROFILE` for Developer ID signing and notarization; otherwise it produces a hardened ad-hoc build.

## API Keys

Keys are never stored in source. New keys are session-only by default; enable “Remember credentials” to use the existing Keychain identifiers. Environment variables remain supported. Lookup order is: a key entered in Settings during this run, then an exported environment variable, then the Keychain. “Forget” clears the session value and the Keychain item; an exported variable still applies until you unset it.

```bash
export ELEVENLABS_API_KEY="..."
export OPENAI_API_KEY="..."     # transcription (optional), summaries, titles
export DEEPSEEK_API_KEY="..."   # summaries and titles (optional alternative to OpenAI)
swift run MSRMeetingRecorder
```

Summaries and remote titles use the selected text-model provider (OpenAI or DeepSeek). If that provider has no key, the other one is used when it has a key; with neither, summaries are unavailable and titles fall back to the on-device heuristic. DeepSeek uses `deepseek-chat` via `https://api.deepseek.com/chat/completions` (override the model with `DEEPSEEK_SUMMARY_MODEL`, like `OPENAI_SUMMARY_MODEL` for OpenAI). The DeepSeek key is stored under the Keychain account `deepseek`; the existing `elevenlabs` and `openai` accounts are unchanged.

## Verify

```bash
swift run MSRTestRunner
swift build
swift test
bash scripts/check_localization.sh
codegraph status . --json
```

`scripts/check_localization.sh` checks every `Resources/*.lproj/Localizable.strings` against English: each language must have exactly the English keys, no duplicates, and the same format specifiers (`%@`, `%lld`, `%1$@` …) per key; it warns when the Malay table looks copied from the Indonesian one. `LocalizationTests` runs the same parity checks under `swift test`. To add a language, add its `.lproj`, a case in `AppLanguage` and its code in `CFBundleLocalizations` (Config/MSRMeetingRecorder-Info.plist).

With `ELEVENLABS_API_KEY` exported, `MSR_LIVE_E2E=1 swift run MSRTestRunner` also transcribes a real speech clip (`Tests/Fixtures/meeting-en.m4a`, synthetic `say` speech; override with `MSR_LIVE_E2E_CLIP`) through ElevenLabs and checks that the recording is auto-titled (billable, one short request).

### Developer hooks

The app reads a few environment variables for scripted verification; none of them do anything in normal use:

| Variable | Effect |
|---|---|
| `MSR_RECORDINGS_FOLDER` | Use this folder as the library instead of the configured one (keeps fixtures away from real recordings). Every `MSR_UI_SCENARIO` / `MSR_UI_SNAPSHOT_PATH` run exits with status 3 unless this is set, is not `~/Music/MSR Recordings`, and contains a `.msr-fixture` sentinel file (the scripts create it). |
| `MSR_FAKE_RECORDER_CLIP` | Replace the audio recorder with one that "records" the given `.m4a` clip, so the full save → transcribe → title pipeline runs without microphone or screen permission. |
| `MSR_UI_SCENARIO=auto-transcribe` | Record for `MSR_UI_SCENARIO_SECONDS`, stop, wait for the automatic transcription, print a JSON result line to stderr, and exit non-zero on failure. Auto-summarize is switched on for the run; with an OpenAI or DeepSeek key the line's `summary` object reports `requested`, `characters`, `provider` and `error`, and a failed summary fails the run. |
| `MSR_UI_SCENARIO=ui-walkthrough` | Click through the redesigned UI via the app's own accessibility tree (rows, tabs, Read/Edit, search, inline rename, Settings toggles, transcription language, auto-summarize (flips with a summary key, otherwise must be disabled), Record → auto-transcribe, speaker rename popover and reset, Copy Meeting Notes, ⋯ and menu-bar items, delete confirmation, status bar), checking the view model and disk after each step; `ui-walkthrough-empty` checks the empty-library readiness view. One JSON line per step on stderr, exit 1 on failure. Run both with `scripts/ui_walkthrough.sh` (needs `ELEVENLABS_API_KEY`; no Accessibility permission). `MSR_UI_WALKTHROUGH_SKIP_LIVE=1` runs it without a key (placeholder keys, step 7 records but skips transcription/auto-title and reports `"skipped":true`); CI's `ui-walkthrough` job runs it that way and uploads the JSON step logs (plus a window snapshot when a scenario fails). |
| `MSR_UI_SCENARIO=soak` | Long-recording soak: `MSR_SOAK_CYCLES` (default 6) cycles of `MSR_SOAK_RECORD_SECONDS` (default 60) each, with `MSR_SOAK_PAUSE=1` (pause 3 s and resume), `MSR_SOAK_SLEEP=1` (the system-sleep save, then the wake/recovery path) `MSR_SOAK_AUTO_TRANSCRIBE=1` (auto-transcribe + auto-title, needs the key exported) and `MSR_SOAK_BROWSE=1` (mid-recording, select another recording, play it muted for 1 s and run a search; the save must keep that selection and show the "Recording saved" notice). One JSON line per cycle (resident memory, library file count, leftover `.in-progress-*`/`.final-*`/`msr-upload-*` files) and a `{"soak":"done",…}` summary on stderr; exits 1 on a failed cycle, leftover files, or RSS growth above `MSR_SOAK_MAX_GROWTH_MB` (default 60). Run it with `scripts/soak_test.sh [--minutes N] [--transcribe]` (default 20 minutes, one cycle per minute with pause + sleep; JSON lines are also written to `artifacts/soak-<date>.jsonl`; without `--transcribe` no provider is contacted). |
| `MSR_UI_SNAPSHOT_PATH` | Render the main window (or `MSR_UI_SNAPSHOT_WINDOW=settings` / `quick` for the menu-bar panel, `MSR_UI_SNAPSHOT_QUICK_RECORDING=<seconds>` to capture it while recording, `MSR_UI_SNAPSHOT_ONBOARDING=1` with `MSR_UI_SNAPSHOT_ONBOARDING_STEP=1..4` for the first-run sheet) to a PNG and quit; see `scripts/ui_snapshots.sh` for the state variables (`TAB`, `SELECT`, `APPEARANCE`, `SIZE`, …). |
| `MSR_UI_SNAPSHOT_SPEAKER_POPOVER` | With the snapshot hook: open the speaker-name popover of that transcript block (0-based) in Notes → Read; `MSR_UI_SNAPSHOT_SPEAKER_DRAFT` prefills its field. Nothing is renamed on disk. |

`scripts/make_ui_fixture.sh` builds a synthetic library (speech from `say`) for snapshots, by default in `${TMPDIR:-/tmp}/msr-ui-fixture`; `scripts/ui_snapshots.sh` writes PNGs to `artifacts/` (override with `MSR_UI_FIXTURE` / `MSR_UI_OUT_DIR`). `scripts/ui_snapshots.sh`, `scripts/ui_walkthrough.sh` and `scripts/soak_test.sh` build their fixture in a fresh temp folder per run (removed afterwards) unless a fixture folder is given, so parallel runs never share or wipe one library. An exported API key is used before the Keychain, so these runs never trigger a Keychain prompt.

For the broader package/release smoke test:

```bash
chmod +x scripts/smoke_test.sh
./scripts/smoke_test.sh
```

If `ELEVENLABS_API_KEY` or `OPENAI_API_KEY` are present in the shell environment, the smoke test also validates those provider credentials without printing the key values.

## macOS Permissions

MSR needs Microphone permission for mic recording and Screen Recording/System Audio permission for system audio capture. Permission strings are defined in `Config/MSRMeetingRecorder-Info.plist`.

## Notes

- macOS 14 supports system audio capture through ScreenCaptureKit.
- ScreenCaptureKit microphone capture is macOS 15+, so on macOS 14 the app records mic and system audio through separate native capture paths and merges them after stop.
- Custom recording folders are persisted as security-scoped bookmarks with a legacy path fallback.
- Crash diagnostics retain at most ten privacy-safe logs in `~/Library/Logs/MSR`; audio, transcripts, tokens, and API keys are never logged.
- The WSR parity audit lives in `docs/WSR_PARITY_MATRIX.md`.
