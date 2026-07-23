import AppKit
import Foundation
import OSLog
import WidgetKit

@MainActor
final class QuotaRefreshController: ObservableObject {
    @Published private(set) var snapshot: QuotaSnapshot
    @Published private(set) var codexFolderURL: URL
    @Published private(set) var isRefreshing = false
    @Published var launchAtLoginEnabled: Bool

    private let folderAccess = FolderAccessManager()
    private let collector = CodexQuotaCollector(
        eventCache: RolloutParsedEventCache(),
        liveLimitProvider: CodexAppServerQuotaProvider(),
        tokenUsageProvider: CodexProfileTokenProvider()
    )
    private let activityScanner = RolloutLogScanner()
    private let store = QuotaSnapshotStore.defaultStore()
    private let logger = Logger(subsystem: "com.guohuaz.CodexQuota", category: "Refresh")
    private let widgetKind = "CodexQuotaWidget"
    private let refreshCheckInterval: TimeInterval = 5 * 60
    private let activeRefreshInterval: TimeInterval = 5 * 60
    private let idleRefreshInterval: TimeInterval = 30 * 60
    private let activeEventWindow: TimeInterval = 5 * 60
    private let refreshFeedbackDuration: TimeInterval = 4
    private let watcherDebounceSeconds: Duration = .seconds(15)
    private var timer: Timer?
    private var watchers: [FolderWatcher] = []
    private var pendingRefreshTask: Task<Void, Never>?

    init() {
        let loadedSnapshot = try? store.load().markingStaleIfNeeded()
        snapshot = loadedSnapshot ?? .placeholder()
        codexFolderURL = folderAccess.resolvedCodexFolder()
        launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
        start()
    }

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            Task { @MainActor in
                self?.logger.info("Initial refresh requested")
                await self?.refresh()
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: refreshCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshIfNeeded()
            }
        }
        rebuildWatchers()
    }

    func refreshIfNeeded(now: Date = Date()) async {
        guard shouldRunScheduledRefresh(now: now) else {
            logger.debug("Skipped scheduled refresh while Codex logs are idle")
            return
        }

        await refresh()
    }

    func refresh(showWidgetFeedback: Bool = false) async {
        guard !isRefreshing else {
            if showWidgetFeedback {
                publishRefreshFeedback(.init(state: .refreshing))
            }
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        if showWidgetFeedback {
            publishRefreshFeedback(.init(state: .refreshing))
        }

        let url = codexFolderURL
        let accessGranted = folderAccess.startAccessing(url)
        defer {
            if accessGranted {
                folderAccess.stopAccessing(url)
            }
        }

        let collector = collector
        let collected = await Task.detached(priority: .utility) {
            collector.collect(from: url)
        }.value
        var stableSnapshot = collected.preservingStableValues(from: snapshot)
        if showWidgetFeedback {
            stableSnapshot.refreshFeedback = RefreshFeedback(
                state: .succeeded,
                expiresAt: Date().addingTimeInterval(refreshFeedbackDuration)
            )
        }
        logger.info("Collected snapshot status=\(collected.status.rawValue, privacy: .public) stableStatus=\(stableSnapshot.status.rawValue, privacy: .public) files=\(collected.source.scannedFileCount) events=\(collected.source.parsedEventCount)")

        do {
            try store.save(stableSnapshot)
            snapshot = stableSnapshot.markingStaleIfNeeded()
            reloadWidgetTimelines()
            logger.info("Saved snapshot and reloaded widget timelines")
        } catch {
            if snapshot.hasDisplayableQuotaData {
                snapshot = snapshot.markingStaleIfNeeded()
            } else {
                snapshot = .error("无法写入共享快照：\(error.localizedDescription)", rootPath: url.path)
            }
            if showWidgetFeedback {
                snapshot.refreshFeedback = RefreshFeedback(
                    state: .failed,
                    expiresAt: Date().addingTimeInterval(refreshFeedbackDuration)
                )
                try? store.save(snapshot)
                reloadWidgetTimelines()
            }
            logger.error("Failed to save snapshot: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func publishRefreshFeedback(_ feedback: RefreshFeedback) {
        var feedbackSnapshot = snapshot.markingStaleIfNeeded()
        feedbackSnapshot.refreshFeedback = feedback

        do {
            try store.save(feedbackSnapshot)
            snapshot = feedbackSnapshot
            reloadWidgetTimelines()
        } catch {
            logger.error("Failed to publish refresh feedback: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func reloadWidgetTimelines() {
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
        WidgetCenter.shared.reloadAllTimelines()
    }

    private func shouldRunScheduledRefresh(now: Date) -> Bool {
        switch snapshot.status {
        case .empty, .error:
            return true
        case .ready, .stale:
            break
        }

        let snapshotAge = now.timeIntervalSince(snapshot.updatedAt)
        guard snapshotAge >= activeRefreshInterval else {
            return false
        }

        if let latestEventAt = snapshot.source.latestEventAt,
           now.timeIntervalSince(latestEventAt) <= activeEventWindow {
            return true
        }

        if hasRolloutLogChanges(since: snapshot.updatedAt, now: now) {
            return true
        }

        return snapshotAge >= idleRefreshInterval
    }

    private func hasRolloutLogChanges(since date: Date, now: Date) -> Bool {
        let url = codexFolderURL
        let accessGranted = folderAccess.startAccessing(url)
        defer {
            if accessGranted {
                folderAccess.stopAccessing(url)
            }
        }

        return activityScanner.rolloutFiles(in: url, now: now).contains { file in
            guard let modifiedAt = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else {
                return false
            }

            return modifiedAt > date
        }
    }

    func chooseCodexFolder() {
        guard let selectedURL = folderAccess.chooseCodexFolder(currentURL: codexFolderURL) else {
            return
        }
        codexFolderURL = selectedURL
        rebuildWatchers()
        Task {
            await refresh()
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLoginManager.setEnabled(enabled)
            launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
        } catch {
            launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
            snapshot = .error("无法更新开机启动：\(error.localizedDescription)", rootPath: codexFolderURL.path)
        }
    }

    func revealSnapshotInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([store.snapshotURL])
    }

    private func rebuildWatchers() {
        watchers.removeAll()
        let urls = watchedDirectories()
        for url in urls {
            if let watcher = FolderWatcher(url: url, onChange: { [weak self] in
                Task { @MainActor in
                    self?.scheduleRefreshSoon()
                }
            }) {
                watchers.append(watcher)
            }
        }
    }

    private func watchedDirectories() -> [URL] {
        let sessions = codexFolderURL.appendingPathComponent("sessions", isDirectory: true)
        let archived = codexFolderURL.appendingPathComponent("archived_sessions", isDirectory: true)
        var urls: [URL] = []
        var seen = Set<String>()

        func appendDirectory(_ url: URL) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return
            }
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted else {
                return
            }
            urls.append(url)
        }

        [codexFolderURL, sessions, archived].forEach(appendDirectory)

        if let enumerator = FileManager.default.enumerator(
            at: sessions,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let directoryURL as URL in enumerator {
                guard (try? directoryURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    continue
                }
                appendDirectory(directoryURL)
            }
        }

        return urls
    }

    private func scheduleRefreshSoon() {
        pendingRefreshTask?.cancel()
        let debounce = watcherDebounceSeconds
        pendingRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            guard let self else { return }

            if snapshot.status == .ready || snapshot.status == .stale {
                let remainingInterval = activeRefreshInterval - Date().timeIntervalSince(snapshot.updatedAt)
                if remainingInterval > 0 {
                    try? await Task.sleep(for: .seconds(remainingInterval))
                    guard !Task.isCancelled else { return }
                }
            }

            rebuildWatchers()
            await refreshIfNeeded()
        }
    }
}
