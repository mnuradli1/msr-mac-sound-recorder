import AppKit
import Foundation
import UniformTypeIdentifiers
import MSRCore
import MSRServices

// MARK: - 1.5 distribution: update check and diagnostics export

extension AppViewModel {
    /// Called once from `bootstrap()`: starts the status-message log and, when
    /// enabled and due, an automatic update check in the background (never
    /// awaited, so launch is not blocked; silent unless a newer version exists).
    /// - Parameter isolatedHost: a test host with an overridden library folder.
    func startDistributionServices(isolatedHost: Bool) {
        distribution.attach(statusMessages: $statusMessage, recordings: $recordings)
        showSnapshotUpdateNoticeIfRequested()
        guard distribution.automaticCheckIsDue(
            enabled: settings.automaticUpdateCheck,
            isolatedHost: isolatedHost,
            environment: ProcessInfo.processInfo.environment
        ) else { return }
        // Counted when attempted, so an offline Mac does not retry every launch.
        distribution.markAutomaticCheck()
        distribution.run { [weak self] in await self?.checkForUpdates(userInitiated: false) }
    }

    /// Snapshot hook: `MSR_UI_SNAPSHOT_UPDATE_NOTICE=available|uptodate|failed`
    /// shows that update banner (a stubbed result; no network) and fills the
    /// Settings → Advanced result line. Only with `MSR_UI_SNAPSHOT_PATH`.
    private func showSnapshotUpdateNoticeIfRequested() {
        guard UISnapshotCapture.isRequested,
              let kind = ProcessInfo.processInfo.environment["MSR_UI_SNAPSHOT_UPDATE_NOTICE"] else { return }
        let current = distribution.currentVersion
        let latest = ReleaseInfo(
            tagName: "v1.5A",
            htmlURL: URL(string: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.5A")!,
            dmgURL: URL(string: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/v1.5A/MSR-Meeting-Recorder-1.5A.dmg")!
        )
        let result: Result<UpdateCheckOutcome, UpdateCheckError> = switch kind {
        case "uptodate": .success(.upToDate(current: current, latest: latest))
        case "failed": .failure(.rateLimited)
        default: .success(.updateAvailable(current: AppVersion(current) == nil ? "1.4B" : current, latest: latest))
        }
        guard let notice = updateNotice(for: result, userInitiated: true) else { return }
        distribution.updateNotice = notice
        distribution.lastUpdateResult = notice.message
    }

    /// "Check for Updates…" and Settings → Advanced → Check now.
    func checkForUpdatesFromMenu() {
        distribution.run { [weak self] in await self?.checkForUpdates(userInitiated: true) }
    }

    /// Asks GitHub for the latest release (or uses the walkthrough/test stub)
    /// and reports it. User-initiated checks always show the result (up to
    /// date, new version, failure); automatic ones only a newer version.
    func checkForUpdates(userInitiated: Bool) async {
        if userInitiated {
            distribution.lastUpdateResult = L("Checking for updates…")
        }
        guard let result = await distribution.fetchOutcome() else { return }
        guard let notice = updateNotice(for: result, userInitiated: userInitiated) else { return }
        distribution.updateNotice = notice
        distribution.lastUpdateResult = notice.message
        statusMessage = notice.message
    }

    /// The banner for a check result; `nil` when an automatic check has
    /// nothing to say (up to date, version unknown, or a failure).
    func updateNotice(for result: Result<UpdateCheckOutcome, UpdateCheckError>, userInitiated: Bool) -> UpdateNotice? {
        switch result {
        case let .success(.updateAvailable(current, latest)):
            return UpdateNotice(
                severity: .info,
                message: L("MSR %@ is available (you have %@).", latest.displayVersion, current),
                downloadURL: latest.downloadURL,
                releaseNotesURL: latest.htmlURL
            )
        case let .success(.upToDate(current, _)):
            guard userInitiated else { return nil }
            return UpdateNotice(severity: .success, message: L("You're up to date (MSR %@).", current))
        case let .success(.currentVersionUnknown(current, latest)):
            guard userInitiated else { return nil }
            return UpdateNotice(
                severity: .info,
                message: L("The latest release is MSR %@; this build (%@) cannot be compared.", latest.displayVersion, current),
                downloadURL: latest.downloadURL,
                releaseNotesURL: latest.htmlURL
            )
        case let .failure(error):
            guard userInitiated else { return nil }
            return UpdateNotice(
                severity: .warning,
                message: L("Update check failed: %@", updateErrorMessage(error)),
                releaseNotesURL: UpdateChecker.releasesPage
            )
        }
    }

    private func updateErrorMessage(_ error: UpdateCheckError) -> String {
        switch error {
        case .rateLimited: L("GitHub's update-check limit was reached. Try again in an hour.")
        case .releasesNotPublic: L("Releases are not public, so updates cannot be checked.")
        case let .httpStatus(code): L("GitHub answered with HTTP %@.", String(code))
        case .malformedResponse: L("GitHub's answer could not be read.")
        case let .network(detail): L("Could not reach GitHub (%@).", detail)
        }
    }

    // MARK: Diagnostics

    /// "Export Diagnostics…": asks where to save, then writes the zip off the
    /// main actor. Works during a recording (it reads only in-memory state,
    /// sidecar-free file sizes and the crash-log folder).
    func exportDiagnosticsWithSavePanel() {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = Self.diagnosticsFileName(at: Date())
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.exportDiagnostics(to: url)
            } catch {
                // Reported by `exportDiagnostics(to:)`.
            }
        }
    }

    nonisolated static func diagnosticsFileName(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "MSR-Diagnostics-\(formatter.string(from: date)).zip"
    }

    /// Testable entry point (no save panel): writes the diagnostics zip to
    /// `destination` and reports the outcome in the status bar and a notice.
    /// - Returns: the archive's entry names.
    @discardableResult
    func exportDiagnostics(to destination: URL, crashLogFolder: URL? = nil) async throws -> [String] {
        guard distribution.beginDiagnosticsExport() else {
            statusMessage = L("Diagnostics are already being exported.")
            return []
        }
        defer { distribution.endDiagnosticsExport() }
        statusMessage = L("Exporting diagnostics…")
        let input = diagnosticsInput(crashLogFolder: crashLogFolder ?? CrashLogService.logFolder)
        do {
            let names = try await DiagnosticsBundle.write(input, to: destination)
            let message = L("Diagnostics saved: %@", destination.lastPathComponent)
            statusMessage = message
            activityNotice = ActivityNotice(severity: .success, message: message)
            return names
        } catch {
            let message = L("Diagnostics export failed: %@", error.localizedDescription)
            statusMessage = message
            activityNotice = ActivityNotice(severity: .error, message: message)
            throw error
        }
    }

    /// The notes folder (an Obsidian vault) by name and full path.
    private var notesFolderTerms: [String] {
        guard let folder = notesSync.folderURL else { return [] }
        return [folder.lastPathComponent, folder.path]
    }

    /// Captures what the bundle reports, on the main actor, from memory only.
    func diagnosticsInput(crashLogFolder: URL, now: Date = Date()) -> DiagnosticsInput {
        // Titles seen earlier in this run too (renamed or deleted since).
        var terms: [String] = Array(distribution.seenRecordingTerms)
        let template = settings.notesFileNameTemplate
        let recordingEntries: [DiagnosticsInput.Recording] = recordings.map { recording in
            terms.append(contentsOf: DistributionController.sensitiveTerms(for: recording))
            // The note file name (template applied, cut to 120 characters).
            terms.append(NotesFileNameTemplate.resolve(template, title: recording.displayName, date: recording.startedAt))
            if let path = notesSync.record(for: recording.id)?.relativePath {
                terms.append((path as NSString).lastPathComponent)
                terms.append(((path as NSString).lastPathComponent as NSString).deletingPathExtension)
            }
            let facts = recordingRowFacts[recording.id]
            return DiagnosticsInput.Recording(
                id: recording.id,
                audioURL: recording.audioURL,
                durationSeconds: recording.durationSeconds,
                hasTranscript: facts?.hasTranscript ?? false,
                hasSummary: facts?.hasSummary ?? false,
                isImported: recording.isImported,
                isRecovered: recording.isRecovered,
                audioRemoved: !recording.hasAudio
            )
        }
        for job in transcriptionJobs {
            terms.append(job.recordingName)
            terms.append(job.audioFileName)
            terms.append((job.audioFileName as NSString).deletingPathExtension)
            if let transcript = job.transcriptFileName {
                terms.append(transcript)
                terms.append((transcript as NSString).deletingPathExtension)
            }
        }
        let health: [DiagnosticsInput.HealthItem] = setupHealthItems.map { item in
            DiagnosticsInput.HealthItem(id: item.id, title: item.title, detail: item.detail, severity: "\(item.severity)")
        }
        var credentials: [String: Bool] = [:]
        for credential in CredentialProvider.allCases {
            credentials[credential.rawValue] = hasSavedCredential(credential)
        }
        return DiagnosticsInput(
            generatedAt: now,
            app: DiagnosticsInput.App(
                version: distribution.currentVersion,
                build: distribution.buildNumber,
                commit: distribution.commit
            ),
            settingsJSON: (try? JSONEncoder().encode(settings)) ?? Data("{}".utf8),
            credentialsAvailable: credentials,
            sessionState: String(describing: workflowState),
            networkAvailable: networkAvailable,
            setupHealth: health,
            jobs: transcriptionJobs,
            recordings: recordingEntries,
            statusMessages: distribution.statusLog.entries,
            sensitiveTerms: terms + notesFolderTerms,
            sensitiveFolders: [recordingsFolderURL.path, settings.recordingsFolderPath, notesSync.folderURL?.path].compactMap { $0 },
            crashLogFolder: crashLogFolder,
            homeDirectory: NSHomeDirectory()
        )
    }
}
