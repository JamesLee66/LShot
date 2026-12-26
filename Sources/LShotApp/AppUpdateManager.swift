import Foundation
import Combine
import AppKit
import SwiftUI
import Darwin
import LShotCore
import LShotOverlay

/// Coordinates automatic (startup + 24h background) & manual GitHub Release checks,
/// pre-download directory write permission verification & elevation, live-progress DMG download,
/// SHA-256 integrity check, silent DMG mount + atomic bundle replacement, and automatic relaunch.
@MainActor
public final class AppUpdateManager: NSObject, ObservableObject {
    public static let shared = AppUpdateManager()

    public enum InstallPhase: Equatable {
        case idle
        case authorizing
        case downloading(progress: Double, detail: String)
        case verifying
        case installing
        case failed(String)
    }

    @Published public private(set) var isChecking: Bool = false
    @Published public private(set) var availableRelease: GitHubReleaseInfo?
    @Published public private(set) var installPhase: InstallPhase = .idle

    private var cancellables = Set<AnyCancellable>()
    private var startupWorkItem: DispatchWorkItem?
    private var periodicTimer: Timer?
    private var activeCheckTask: Task<Void, Never>?
    private var activeCheckTrigger: UpdateCheckTrigger?
    private var activeInstallTask: Task<Void, Never>?
    private var activeDownloader: DMGProgressDownloader?
    private var updateWindow: NSWindow?

    public override init() {
        super.init()
        NotificationCenter.default.publisher(for: .lshotLanguageDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshWindowLocalization()
            }
            .store(in: &cancellables)
    }

    public var currentVersionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
    }

    /// Starts observing `AppSettings.shared.autoCheckUpdatesEnabled` and schedules startup + 24h checks when enabled.
    public func startLifecycleMonitoring() {
        AppSettings.shared.$autoCheckUpdatesEnabled
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                if enabled {
                    self?.scheduleAutomaticChecks()
                } else {
                    self?.cancelAutomaticChecks()
                }
            }
            .store(in: &cancellables)
    }

    private func scheduleAutomaticChecks() {
        cancelAutomaticChecks()

        let startupWork = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                guard UpdateCheckPolicy.shouldRunAutomaticCheck(
                    autoCheckEnabled: AppSettings.shared.autoCheckUpdatesEnabled,
                    isOnboardingVisible: OnboardingWizardController.shared.isWindowVisible
                ) else {
                    return
                }
                self.checkForUpdates(trigger: .automatic)
            }
        }
        self.startupWorkItem = startupWork
        DispatchQueue.main.asyncAfter(
            deadline: .now() + UpdateCheckPolicy.startupDelaySeconds,
            execute: startupWork
        )

        let timer = Timer.scheduledTimer(
            withTimeInterval: UpdateCheckPolicy.automaticIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                guard UpdateCheckPolicy.shouldRunAutomaticCheck(
                    autoCheckEnabled: AppSettings.shared.autoCheckUpdatesEnabled,
                    isOnboardingVisible: OnboardingWizardController.shared.isWindowVisible
                ) else {
                    return
                }
                self.checkForUpdates(trigger: .automatic)
            }
        }
        timer.tolerance = 300
        self.periodicTimer = timer
    }

    private func cancelAutomaticChecks() {
        startupWorkItem?.cancel()
        startupWorkItem = nil
        periodicTimer?.invalidate()
        periodicTimer = nil
        if activeCheckTrigger == .automatic {
            activeCheckTask?.cancel()
            activeCheckTask = nil
            activeCheckTrigger = nil
            isChecking = false
        }
    }

    // MARK: - Check for Updates (Automatic & Manual)

    public func checkForUpdates(trigger: UpdateCheckTrigger) {
        if trigger == .automatic && !AppSettings.shared.autoCheckUpdatesEnabled {
            return
        }

        if isChecking {
            // Allow an explicit manual click to supersede an in-flight background automatic check.
            if trigger == .manual && activeCheckTrigger == .automatic {
                activeCheckTask?.cancel()
                activeCheckTask = nil
            } else {
                return
            }
        }

        isChecking = true
        activeCheckTrigger = trigger
        let localVer = currentVersionString

        activeCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.isChecking = false
                    self.activeCheckTrigger = nil
                    self.activeCheckTask = nil
                }
            }

            do {
                let release = try await Self.fetchLatestReleaseFromGitHub(currentVersion: localVer)
                try Task.checkCancellation()

                AppSettings.shared.lastUpdateCheckTimestamp = Date().timeIntervalSince1970

                let outcome = UpdateCheckPolicy.evaluate(
                    release: release,
                    currentVersionString: localVer,
                    trigger: trigger,
                    skippedVersionString: AppSettings.shared.skippedUpdateVersion
                )

                switch outcome {
                case let .updateAvailable(info):
                    self.presentUpdateWindow(for: info)

                case let .upToDate(cur):
                    if trigger == .manual {
                        self.presentUpToDateAlert(version: cur.normalizedString)
                    }

                case .skippedByUser, .ignoredDraftOrPrerelease:
                    if trigger == .manual {
                        self.presentUpToDateAlert(version: localVer)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if trigger == .manual {
                    self.presentCheckFailedAlert(error: error)
                }
            }
        }
    }

    private nonisolated static func fetchLatestReleaseFromGitHub(currentVersion: String) async throws -> GitHubReleaseInfo {
        var req = URLRequest(
            url: GitHubReleaseParser.latestReleaseEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 15
        )
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("LShot/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(
                domain: "com.lshot.updater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }
        return try GitHubReleaseParser.parseRelease(from: data)
    }

    // MARK: - Update Window Presentation & User Actions

    public func presentUpdateWindow(for release: GitHubReleaseInfo) {
        availableRelease = release
        if case .failed = installPhase {
            installPhase = .idle
        }

        if let existing = updateWindow {
            refreshWindowLocalization()
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 450),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = LocalizationManager.shared.tr(.updateWindowTitle)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: UpdatePromptView(manager: self))
        win.center()
        self.updateWindow = win

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func remindLater() {
        guard !isBusyInstalling else { return }
        updateWindow?.close()
    }

    public func skipAvailableVersion() {
        guard !isBusyInstalling, let rel = availableRelease else { return }
        AppSettings.shared.skippedUpdateVersion = rel.version.normalizedString
        updateWindow?.close()
    }

    public func openReleaseOnGitHub() {
        let url = availableRelease?.htmlURL ?? GitHubReleaseParser.releasesPageURL
        NSWorkspace.shared.open(url)
    }

    public func cancelActiveDownload() {
        activeDownloader?.cancel()
        activeDownloader = nil
        activeInstallTask?.cancel()
        activeInstallTask = nil
        installPhase = .idle
    }

    public var isBusyInstalling: Bool {
        switch installPhase {
        case .authorizing, .downloading, .verifying, .installing:
            return true
        case .idle, .failed:
            return false
        }
    }

    // MARK: - Pre-Download Write Permission Check -> Download -> SHA-256 -> Silent Mount & Swap -> Relaunch

    public func startInAppUpdate() {
        guard !isBusyInstalling, let release = availableRelease else { return }
        guard let dmgAsset = release.dmgAsset else {
            openReleaseOnGitHub()
            return
        }

        let targetAppURL = InstallDirectoryPermissionProbe.resolveTargetAppURL()
        let l10n = LocalizationManager.shared

        // STEP 1 (PRE-DOWNLOAD): Verify write permission on target directory & app bundle BEFORE downloading 1 byte.
        let needsElevation = !InstallDirectoryPermissionProbe.hasWriteAccess(forTargetAppURL: targetAppURL)
        if needsElevation {
            let prompt = NSAlert()
            prompt.alertStyle = .informational
            prompt.messageText = l10n.tr(.updatePermPromptTitle)
            prompt.informativeText = l10n.tr(.updatePermPromptMessageFormat, targetAppURL.deletingLastPathComponent().path)
            prompt.addButton(withTitle: l10n.tr(.updatePermPromptAuthorize))
            prompt.addButton(withTitle: l10n.tr(.actionCancel))

            NSApp.activate(ignoringOtherApps: true)
            let choice = prompt.runModal()
            guard choice == .alertFirstButtonReturn else {
                installPhase = .failed(l10n.tr(.updatePermCancelledMessage))
                return
            }
        }

        activeInstallTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if needsElevation {
                self.installPhase = .authorizing
                let authorized = await Self.requestWriteAuthorizationBeforeDownload(forTargetAppURL: targetAppURL)
                guard !Task.isCancelled else { return }
                guard authorized && InstallDirectoryPermissionProbe.hasWriteAccess(forTargetAppURL: targetAppURL) else {
                    self.installPhase = .failed(LocalizationManager.shared.tr(.updatePermCancelledMessage))
                    return
                }
            }

            let stagingDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("com.lshot.update-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

            do {
                // STEP 2: Resolve expected SHA-256 (preferring .sha256 sidecar asset, falling back to GitHub asset.digest)
                var expectedSHA256 = release.expectedSHA256FromAssetDigest
                if let shaAsset = release.sha256Asset {
                    if let sidecarText = try? await Self.downloadSmallText(from: shaAsset.browserDownloadURL),
                       let parsed = GitHubReleaseParser.parseSHA256Hex(from: sidecarText, expectedFilename: dmgAsset.name) {
                        expectedSHA256 = parsed
                    }
                }
                try Task.checkCancellation()

                // STEP 3: Download DMG with live progress bar
                self.installPhase = .downloading(progress: 0.0, detail: "0%")
                let downloader = DMGProgressDownloader { [weak self] fraction, writtenBytes, totalBytes in
                    Task { @MainActor in
                        guard let self else { return }
                        let detail = Self.formatDownloadProgress(
                            fraction: fraction,
                            written: writtenBytes,
                            total: totalBytes > 0 ? totalBytes : dmgAsset.size
                        )
                        self.installPhase = .downloading(progress: max(0, min(1, fraction)), detail: detail)
                    }
                }
                self.activeDownloader = downloader
                let stagedDMGURL = stagingDir.appendingPathComponent(dmgAsset.name)
                try await downloader.download(from: dmgAsset.browserDownloadURL, destinationURL: stagedDMGURL)
                self.activeDownloader = nil
                try Task.checkCancellation()

                // STEP 4: Verify SHA-256 integrity
                self.installPhase = .verifying
                if let expectedHex = expectedSHA256 {
                    let matches = try await Task.detached(priority: .userInitiated) {
                        try SHA256ChecksumVerifier.verify(fileURL: stagedDMGURL, expectedHex: expectedHex)
                    }.value
                    guard matches else {
                        try? FileManager.default.removeItem(at: stagingDir)
                        self.installPhase = .failed(LocalizationManager.shared.tr(.updateErrorChecksumMismatch))
                        return
                    }
                }
                try Task.checkCancellation()

                // STEP 5: Mount DMG silently, validate new .app signature, atomically swap bundle, and relaunch
                self.installPhase = .installing
                try await Task.detached(priority: .userInitiated) {
                    try Self.mountVerifyAndReplaceApp(dmgURL: stagedDMGURL, targetAppURL: targetAppURL)
                }.value

                try? FileManager.default.removeItem(at: stagingDir)
                Self.relaunchUpdatedApplication(at: targetAppURL)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: stagingDir)
                self.installPhase = .idle
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                let msg = LocalizationManager.shared.tr(.updateErrorInstallFailedFormat, error.localizedDescription)
                self.installPhase = .failed(msg)
            }
        }
    }

    // MARK: - Pre-Download Administrator Write Elevation

    private nonisolated static func requestWriteAuthorizationBeforeDownload(forTargetAppURL targetAppURL: URL) async -> Bool {
        let uid = Darwin.getuid()
        let gid = Darwin.getgid()
        let username = NSUserName()
        let parentPath = targetAppURL.deletingLastPathComponent().path
        let appPath = targetAppURL.path

        let qParent = shellSingleQuoted(parentPath)
        let qApp = shellSingleQuoted(appPath)
        let qAclEntry = shellSingleQuoted("user:\(username) allow list,search,add_file,add_subdirectory,delete_child")

        let shellCmd = """
        mkdir -p \(qParent) && \
        (chmod +a \(qAclEntry) \(qParent) 2>/dev/null || chmod u+w,g+w \(qParent)) && \
        if [ -e \(qApp) ]; then chown -R \(uid):\(gid) \(qApp) && chmod -R u+rwX \(qApp); fi
        """

        let appleScriptEscaped = shellCmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", "do shell script \"\(appleScriptEscaped)\" with administrator privileges"]
                proc.standardOutput = Pipe()
                proc.standardError = Pipe()
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    continuation.resume(returning: proc.terminationStatus == 0)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    private nonisolated static func shellSingleQuoted(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Silent DMG Mount, Bundle Verification, Atomic Swap & Relaunch

    private nonisolated static func mountVerifyAndReplaceApp(dmgURL: URL, targetAppURL: URL) throws {
        let attachOut = try runProcess(
            executable: "/usr/bin/hdiutil",
            arguments: ["attach", "-nobrowse", "-readonly", "-noverify", "-plist", dmgURL.path]
        )

        guard let plist = try PropertyListSerialization.propertyList(from: attachOut, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw NSError(
                domain: "com.lshot.updater",
                code: 101,
                userInfo: [NSLocalizedDescriptionKey: "Unable to mount downloaded DMG volume."]
            )
        }

        var detached = false
        defer {
            if !detached {
                _ = try? runProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force", "-quiet"])
            }
        }

        let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(
            at: mountURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        guard let mountedAppURL = contents.first(where: { $0.lastPathComponent == "LShot.app" })
                ?? contents.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(
                domain: "com.lshot.updater",
                code: 102,
                userInfo: [NSLocalizedDescriptionKey: "No .app bundle found inside mounted DMG."]
            )
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        let stagedAppURL = parentDir.appendingPathComponent(".LShot-staged-\(UUID().uuidString).app", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: stagedAppURL)
        }

        _ = try runProcess(executable: "/usr/bin/ditto", arguments: [mountedAppURL.path, stagedAppURL.path])
        _ = try? runProcess(executable: "/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedAppURL.path])
        _ = try runProcess(executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", stagedAppURL.path])

        // Detach read-only DMG cleanly before swapping
        _ = try? runProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", mountPoint, "-force", "-quiet"])
        detached = true

        if FileManager.default.fileExists(atPath: targetAppURL.path) {
            _ = try FileManager.default.replaceItemAt(targetAppURL, withItemAt: stagedAppURL)
        } else {
            try FileManager.default.moveItem(at: stagedAppURL, to: targetAppURL)
        }
    }

    private nonisolated static func runProcess(executable: String, arguments: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(
                domain: "com.lshot.updater",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "\(URL(fileURLWithPath: executable).lastPathComponent) exited with \(proc.terminationStatus)" : errText]
            )
        }
        return outData
    }

    private static func relaunchUpdatedApplication(at targetAppURL: URL) {
        DesktopClutterHider.shared.setHidden(false)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", targetAppURL.path]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private nonisolated static func downloadSmallText(from url: URL) async throws -> String {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("LShot-Updater", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func formatDownloadProgress(fraction: Double, written: Int64, total: Int64) -> String {
        let pct = Int((max(0, min(1, fraction)) * 100).rounded())
        if total > 0 {
            let writtenMB = Double(written) / (1024.0 * 1024.0)
            let totalMB = Double(total) / (1024.0 * 1024.0)
            return String(format: "%.1f / %.1f MB (%d%%)", writtenMB, totalMB, pct)
        }
        let writtenMB = Double(written) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", writtenMB)
    }

    // MARK: - Alerts & Helpers

    private func presentUpToDateAlert(version: String) {
        let l10n = LocalizationManager.shared
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = l10n.tr(.updateUpToDateTitle)
        alert.informativeText = l10n.tr(.updateUpToDateMessageFormat, version)
        alert.addButton(withTitle: l10n.tr(.actionClose))
        alert.runModal()
    }

    private func presentCheckFailedAlert(error: Error) {
        let l10n = LocalizationManager.shared
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n.tr(.updateCheckFailedTitle)
        alert.informativeText = l10n.tr(.updateCheckFailedMessageFormat, error.localizedDescription)
        alert.addButton(withTitle: l10n.tr(.actionClose))
        alert.addButton(withTitle: l10n.tr(.updateActionViewOnGitHub))
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(GitHubReleaseParser.releasesPageURL)
        }
    }

    private func refreshWindowLocalization() {
        updateWindow?.title = LocalizationManager.shared.tr(.updateWindowTitle)
    }
}

// MARK: - URLSession Live Progress Downloader

private final class DMGProgressDownloader: NSObject, URLSessionDownloadDelegate {
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var destinationURL: URL?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var lastReportedTime: CFAbsoluteTime = 0

    init(onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func download(from url: URL, destinationURL: URL) async throws {
        self.destinationURL = destinationURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        self.session = urlSession

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("LShot-Updater", forHTTPHeaderField: "User-Agent")

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.continuation = cont
                let dlTask = urlSession.downloadTask(with: req)
                self.task = dlTask
                dlTask.resume()
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let fraction = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0.0
        if now - lastReportedTime >= 0.05 || fraction >= 1.0 {
            lastReportedTime = now
            onProgress(fraction, totalBytesWritten, totalBytesExpectedToWrite)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        defer { session.finishTasksAndInvalidate() }
        guard let cont = continuation else { return }
        continuation = nil

        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            cont.resume(throwing: NSError(
                domain: "com.lshot.updater",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            ))
            return
        }

        guard let dst = destinationURL else {
            cont.resume(throwing: URLError(.cannotCreateFile))
            return
        }

        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: location, to: dst)
            onProgress(1.0, (try? FileManager.default.attributesOfItem(atPath: dst.path)[.size] as? Int64) ?? 0, 0)
            cont.resume(returning: ())
        } catch {
            cont.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        guard let error, let cont = continuation else { return }
        continuation = nil
        if (error as NSError).code == NSURLErrorCancelled {
            cont.resume(throwing: CancellationError())
        } else {
            cont.resume(throwing: error)
        }
    }
}

// MARK: - SwiftUI Update Prompt Window View

private struct UpdatePromptView: View {
    @ObservedObject var manager: AppUpdateManager
    @ObservedObject private var l10n = LocalizationManager.shared

    var body: some View {
        let _ = l10n.revision
        let release = manager.availableRelease
        let latestVersion = release?.version.normalizedString ?? manager.currentVersionString

        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack(alignment: .center, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)
                    .shadow(color: .black.opacity(0.16), radius: 8, y: 3)

                VStack(alignment: .leading, spacing: 5) {
                    Text(l10n.tr(.updateAvailableTitleFormat, latestVersion))
                        .font(.system(size: 19, weight: .bold))

                    Text(l10n.tr(.updateVersionComparisonFormat, manager.currentVersionString, latestVersion))
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Release Notes Box
            VStack(alignment: .leading, spacing: 6) {
                Text(l10n.tr(.updateReleaseNotesHeader))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    let notes = (release?.releaseNotes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    Text(notes.isEmpty ? l10n.tr(.updateReleaseNotesEmpty) : notes)
                        .font(.system(size: 12.5))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                )
            }

            // Live Progress / Error Banner
            progressOrErrorSection

            Divider()

            // Footer Action Buttons
            footerActions
        }
        .padding(22)
        .frame(width: 560, height: 450)
    }

    @ViewBuilder
    private var progressOrErrorSection: some View {
        switch manager.installPhase {
        case .idle:
            EmptyView()

        case .authorizing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l10n.tr(.updateStatusAuthorizing))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }

        case let .downloading(progress, detail):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(l10n.tr(.updateStatusDownloadingFormat, detail))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                    Spacer()
                }
                ProgressView(value: progress, total: 1.0)
                    .progressViewStyle(.linear)
            }

        case .verifying:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l10n.tr(.updateStatusVerifying))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }

        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l10n.tr(.updateStatusInstalling))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

        case let .failed(message):
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.system(size: 13))
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private var footerActions: some View {
        HStack(spacing: 10) {
            Button(l10n.tr(.updateActionSkipVersion)) {
                manager.skipAvailableVersion()
            }
            .buttonStyle(.bordered)
            .disabled(manager.isBusyInstalling)

            Button(l10n.tr(.updateActionViewOnGitHub)) {
                manager.openReleaseOnGitHub()
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)

            Spacer()

            if case .downloading = manager.installPhase {
                Button(l10n.tr(.actionCancel)) {
                    manager.cancelActiveDownload()
                }
                .buttonStyle(.bordered)
            } else {
                Button(l10n.tr(.updateActionRemindLater)) {
                    manager.remindLater()
                }
                .buttonStyle(.bordered)
                .disabled(manager.isBusyInstalling)

                Button(l10n.tr(.updateActionUpdateNow)) {
                    manager.startInAppUpdate()
                }
                .buttonStyle(.borderedProminent)
                .disabled(manager.isBusyInstalling)
            }
        }
    }
}
