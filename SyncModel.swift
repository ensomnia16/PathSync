import AppKit
import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications

final class SyncModel: ObservableObject {
    @Published var config: SyncConfig
    @Published private(set) var savedConfig: SyncConfig
    @Published var selectedID: UUID?
    @Published var page = "overview"
    @Published var statusKey = "ready"
    @Published var statusDetail: String?
    @Published var busy = false
    @Published var stoppingSync = false
    @Published var canStopSync = false
    @Published var oneDriveConnected = OneDriveConnection.isConnected
    @Published var oneDriveConnecting = false
    @Published var oneDriveConnectionError: String?
    func connectOneDrive() {
        guard !oneDriveConnecting else { return }
        oneDriveConnecting = true; oneDriveConnectionError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let success = OneDriveConnection.perform("--connect")
            DispatchQueue.main.async {
                self.oneDriveConnecting = false
                self.oneDriveConnected = OneDriveConnection.isConnected
                if !success {
                    self.oneDriveConnectionError = self.config.language == "en" ? "Connection was cancelled or failed. Try again." : "连接已取消或未成功，请重试。"
                }
            }
        }
    }
    @Published private(set) var observedSyncRunning = false
    @Published var conflictsByPair: [UUID: [PendingConflict]] = [:]
    @Published var history: [SyncHistoryRecord] = []
    @Published var historyError: String?
    @Published var confirmingRemoval = false
    @Published var update: UpdateStatus = .idle
    @Published var updateInstallPhase: UpdateInstallPhase = .idle
    @Published var launchAtLoginStatus: SMAppService.Status = SMAppService.mainApp.status
    @Published var launchAtLoginError: String?
    @Published var lastUpdateCheck: Date?
    @Published var configBackups: [ConfigSnapshot] = configSnapshots()
    /// The latest dry-run plan; confirming it runs the real sync for the same scope.
    @Published var preview: SyncPreview? {
        didSet {
            // A dismissed preview leaves nothing to confirm.
            if preview == nil && statusKey == "previewReady" {
                statusKey = conflictCount > 0 ? "conflictsPending" : "ready"
                statusDetail = nil
            }
        }
    }
    @Published var syncingPairIDs: Set<UUID> = []
    @Published var pairProgress: [UUID: String] = [:]
    @Published var syncProgress: SyncProgressSnapshot?
    /// Summed counts of the last finished sync, for the result banner.
    @Published var lastRunCounts: [String: Int]?
    @Published var downloadQueue = BackgroundDownloadSnapshot()
    @Published var localBackupSize: Int64?
    @Published var backupMoveBusy = false
    @Published var backupMoveMessage: String?
    @Published var diffResult: LatexDiffResult?
    private let refreshQueue = DispatchQueue(label: "com.ensom.ResearchSync.refresh", qos: .utility)
    private let historyReader = SyncHistoryReader(path: logPath)
    /// Touched only on refreshQueue: merge-state files are re-read only after they change.
    private var conflictCache: [UUID: (stamp: String, conflicts: [PendingConflict])] = [:]
    private var refreshTimer: Timer?
    private var activityTimer: Timer?
    private var refreshingOneDriveRules = false
    private var rulesRefreshError: String?
    private var lastUpdateAttempt = UserDefaults.standard.object(forKey: "lastUpdateAttempt") as? Date
    private var notificationRequestID = UUID()
    init() {
        let loaded = (try? loadConfig()) ?? SyncConfig()
        config = loaded
        savedConfig = loaded
        selectedID = loaded.pairs.first?.id
        migrateScheduleIdentityIfNeeded()
        refreshConflicts()
        refreshHistory()
        if let cached = UserDefaults.standard.data(forKey: "cachedLatestRelease"),
           let release = try? JSONDecoder().decode(AppRelease.self, from: cached) {
            update = updateStatus(for: release, currentVersion: currentVersion)
            lastUpdateCheck = UserDefaults.standard.object(forKey: "lastSuccessfulUpdateCheck") as? Date
        }
        let updateErrorFile = URL(fileURLWithPath: supportDirectory + "/last-update-error.txt")
        if let message = try? String(contentsOf: updateErrorFile, encoding: .utf8) {
            updateInstallPhase = .failed(message)
        }
        DispatchQueue.main.async { self.checkForUpdates(automatic: true) }
        DispatchQueue.main.async { self.refreshOneDriveRules() }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            self?.refreshState()
            self?.refreshOneDriveRules()
            self?.checkForUpdates(automatic: true)
            self?.migrateScheduleIdentityIfNeeded()
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        refreshSyncActivity()
        let activity = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.refreshSyncActivity()
        }
        activity.tolerance = 0.3
        RunLoop.main.add(activity, forMode: .common)
        activityTimer = activity
    }

    #if APP_TESTS
    init(testConfig: SyncConfig, workerRunning: Bool = false) {
        config = testConfig
        savedConfig = testConfig
        selectedID = testConfig.pairs.first?.id
        observedSyncRunning = workerRunning
    }
    #endif

    deinit {
        refreshTimer?.invalidate()
        activityTimer?.invalidate()
    }

    var isSyncActive: Bool { busy || observedSyncRunning }
    var hasBackgroundDownloads: Bool { downloadQueue.queued + downloadQueue.downloading + (downloadQueue.resuming ?? 0) > 0 }
    var hasBackgroundDownloadIssues: Bool { hasPendingDownloads && downloadQueue.failed > 0 }

    func stopBackgroundDownloads() {
        guard let resource = Bundle.main.resourceURL else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [resource.appendingPathComponent("cloud_downloads.py").path,
                             "--stop", supportDirectory + "/download-queue"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { statusDetail = error.localizedDescription }
    }


    func stopSync() {
        if hasBackgroundDownloads { stopBackgroundDownloads() }
        guard isSyncActive, !stoppingSync, let control = SyncRunControl.active() else { return }
        do {
            try control.requestStop()
            stoppingSync = true
            statusDetail = config.language == "en" ? "Stopping… Completed files will be kept." : "正在停止…已完成的文件会保留。"
        } catch { statusDetail = uiError(error, language: config.language) }
    }

    var affectedPairs: [SyncPair] {
        savedConfig.pairs.filter { pair in
            (pair.enabled && lastRecord(for: pair)?.needsAttention == true)
                || !(conflictsByPair[pair.id] ?? []).isEmpty
        }
    }

    var hasActionableIssues: Bool {
        statusKey == "error" || historyError != nil || hasBackgroundDownloadIssues
            || !affectedPairs.isEmpty || conflictCount > 0
    }

    var menuBarState: SyncMenuBarState {
        .resolve(scheduleEnabled: savedConfig.enabled,
                 hasEnabledPairs: savedConfig.pairs.contains { $0.enabled },
                 uiBusy: busy, workerRunning: observedSyncRunning,
                 hasIssues: hasActionableIssues, hasPendingDownloads: hasPendingDownloads)
    }

    func refreshSyncActivity() {
        let downloads = BackgroundDownloadSnapshot.read(at: supportDirectory + "/download-queue/summary.json")
        if downloadQueue != downloads { downloadQueue = downloads }
        let control = SyncRunControl.active()
        let snapshot = control.flatMap { SyncProgressSnapshot.read(runID: $0.runID, at: syncProgressPath) }
        if syncProgress != snapshot { syncProgress = snapshot }
        let canStop = isSyncActive && control != nil
        let stopping = control?.stopRequested == true
        if canStopSync != canStop { canStopSync = canStop }
        if stoppingSync != stopping { stoppingSync = stopping }
        // These in-process jobs also use the lock, but are not an external
        // scheduled sync. Avoid probing while they hold it.
        guard !busy, !refreshingOneDriveRules, !backupMoveBusy else { return }
        let running = syncIsRunning()
        guard observedSyncRunning != running else { return }
        observedSyncRunning = running
        // A newer external run supersedes the GUI's previous result banner.
        lastRunCounts = nil
        if !running { stoppingSync = false; canStopSync = false; syncProgress = nil; refreshState() }
    }

    var hasUnsavedChanges: Bool { config != savedConfig }

    private func migrateScheduleIdentityIfNeeded() {
        guard !pathSyncUIPreview, !isSyncActive, !syncIsRunning(), fm.fileExists(atPath: agentPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: agentPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let binary = Bundle.main.executablePath,
              scheduleNeedsIdentityMigration(plist, binary: binary) else { return }
        do { try installSchedule(savedConfig) }
        catch { statusKey = "error"; statusDetail = uiError(error, language: config.language) }
    }

    private func refreshOneDriveRules() {
        guard !refreshingOneDriveRules, !busy, !hasUnsavedChanges,
              OneDriveRules.configured(config) else { return }
        let current = config
        refreshingOneDriveRules = true
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try refreshSavedOneDriveRules() }
            DispatchQueue.main.async {
                self.refreshingOneDriveRules = false
                guard !self.busy, self.config == current else { return }
                self.acceptRulesRefresh(result)
            }
        }
    }

    func acceptRulesRefresh(_ result: Result<SyncConfig, Error>) {
        switch result {
        case .success(let shared):
            if let previous = rulesRefreshError, statusKey == "error", statusDetail == previous {
                statusKey = "ready"
                statusDetail = nil
            }
            rulesRefreshError = nil
            guard shared != config else { return }
            config = shared
            savedConfig = shared
            preview = nil
        case .failure(let error):
            let failure = error as NSError
            if failure.domain == appID && failure.code == 6 { return }
            if isSyncActive { return }
            let detail = uiError(error, language: config.language)
            rulesRefreshError = detail
            statusKey = "error"
            statusDetail = detail
        }
    }

    func refreshLaunchAtLogin() {
        launchAtLoginStatus = SMAppService.mainApp.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        refreshLaunchAtLogin()
    }

    var hasEnabledPairs: Bool { config.pairs.contains { $0.enabled } }
    var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    var availableRelease: AppRelease? {
        if case .available(let release) = update { return release }
        return nil
    }

    var updateInstallBusy: Bool {
        switch updateInstallPhase {
        case .downloading, .verifying, .replacing: return true
        case .idle, .failed: return false
        }
    }

    func lastRecord(for pair: SyncPair) -> SyncHistoryRecord? {
        latestSyncRecord(pair, in: history, pairs: config.pairs)
    }

    var lastSyncDate: Date? {
        history.first { !$0.isPreview }.map { $0.finishedAt ?? $0.startedAt }
    }

    /// Automatic checks honour the setting and run at most once a day; manual checks always run.
    func checkForUpdates(automatic: Bool = false) {
        guard !pathSyncUIPreview, update != .checking else { return }
        if automatic {
            guard config.checkForUpdates else { return }
            let checkedVersion = UserDefaults.standard.string(forKey: "lastUpdateAttemptAppVersion")
            if checkedVersion == currentVersion, let last = lastUpdateAttempt,
               Date().timeIntervalSince(last) < 86_400 { return }
        }
        lastUpdateAttempt = Date()
        UserDefaults.standard.set(lastUpdateAttempt, forKey: "lastUpdateAttempt")
        UserDefaults.standard.set(currentVersion, forKey: "lastUpdateAttemptAppVersion")
        let previous = update
        update = .checking
        let current = currentVersion
        fetchLatestRelease { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let release):
                    self.lastUpdateCheck = Date()
                    UserDefaults.standard.set(try? JSONEncoder().encode(release), forKey: "cachedLatestRelease")
                    UserDefaults.standard.set(self.lastUpdateCheck, forKey: "lastSuccessfulUpdateCheck")
                    self.update = updateStatus(for: release, currentVersion: current)
                    if self.config.autoInstallUpdates { self.installAvailableUpdate() }
                case .failure:
                    // A silent background failure keeps whatever was known before.
                    self.update = automatic ? previous : .failed
                }
            }
        }
    }

    func installAvailableUpdate() {
        guard !pathSyncUIPreview, let release = availableRelease, release.signatureURL != nil,
              !busy, !hasUnsavedChanges else { return }
        if case .downloading = updateInstallPhase { return }
        if case .verifying = updateInstallPhase { return }
        if case .replacing = updateInstallPhase { return }
        updateInstallPhase = .downloading
        prepareUpdate(release, installedBundle: Bundle.main.bundleURL,
                      status: { phase in DispatchQueue.main.async { self.updateInstallPhase = phase } }) { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let error):
                    self.updateInstallPhase = .failed(error.localizedDescription)
                case .success(let prepared):
                    do {
                        let process = Process()
                        process.executableURL = prepared.helper
                        process.arguments = [Bundle.main.bundleURL.path, prepared.staged.path,
                                             String(getpid())]
                        process.standardOutput = FileHandle.nullDevice
                        process.standardError = FileHandle.nullDevice
                        try process.run()
                        self.updateInstallPhase = .replacing
                        NSApp.terminate(nil)
                    } catch {
                        self.updateInstallPhase = .failed(error.localizedDescription)
                    }
                }
            }
        }
    }

    var selectedIndex: Int? { config.pairs.firstIndex { $0.id == selectedID } }
    var selectedPair: SyncPair? { selectedIndex.map { config.pairs[$0] } }
    var selectedConflicts: [PendingConflict] {
        guard let selectedID else { return [] }
        return conflictsByPair[selectedID] ?? []
    }
    var conflictCount: Int { conflictsByPair.values.reduce(0) { $0 + $1.count } }

    func refreshHistory() { refreshState(conflicts: false) }
    func refreshConflicts() { refreshState(history: false) }

    /// Reads merge states and the sync log off the main thread. The log is read
    /// incrementally and a merge state is decoded again only after it changes.
    func refreshState(conflicts: Bool = true, history: Bool = true) {
        let pairs = config.pairs
        let language = config.language
        refreshQueue.async {
            var updated: [UUID: [PendingConflict]]?
            var conflictError: String?
            if conflicts {
                var found: [UUID: [PendingConflict]] = [:]
                for pair in pairs {
                    let path = mergeStatePath(pair)
                    let attributes = try? fm.attributesOfItem(atPath: path)
                    let stamp = [pair.localPath, pair.cloudPath,
                                 String(describing: attributes?[.modificationDate]),
                                 String(describing: attributes?[.size])].joined(separator: "\u{0}")
                    if let cached = self.conflictCache[pair.id], cached.stamp == stamp {
                        found[pair.id] = cached.conflicts
                        continue
                    }
                    do {
                        let current = try pendingConflicts(for: pair)
                        self.conflictCache[pair.id] = (stamp, current)
                        found[pair.id] = current
                    } catch {
                        self.conflictCache[pair.id] = nil
                        conflictError = uiError(error, language: language)
                    }
                }
                updated = found
            }
            let records = history ? Result { () throws -> [SyncHistoryRecord] in
                try self.historyReader.read().filter { record in
                    pairs.contains { record.matches($0, among: pairs) }
                }
            } : nil
            DispatchQueue.main.async {
                if let updated {
                    self.conflictsByPair = updated.filter { id, _ in self.config.pairs.contains { $0.id == id } }
                    if let conflictError {
                        self.statusKey = "error"
                        self.statusDetail = conflictError
                    } else if self.statusKey == "ready" || self.statusKey == "conflictsPending" {
                        self.statusKey = self.conflictCount > 0 ? "conflictsPending" : "ready"
                    }
                }
                switch records {
                case .success(let value)?:
                    self.history = value
                    self.historyError = nil
                case .failure(let error)?:
                    self.historyError = uiError(error, language: language)
                case nil:
                    break
                }
            }
        }
    }

    func pair(_ id: UUID) -> SyncPair? { config.pairs.first { $0.id == id } }

    func lastSync(for pair: SyncPair) -> Date? {
        lastRecord(for: pair).map { $0.finishedAt ?? $0.startedAt }
    }

    func refreshLocalBackupSize() {
        let pairs = savedConfig.pairs
        DispatchQueue.global(qos: .utility).async {
            let size = localBackupBytes(pairs)
            DispatchQueue.main.async { self.localBackupSize = size }
        }
    }

    func chooseBackupFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: config.backupFolder.isEmpty
            ? (config.oneDriveRoot.isEmpty ? home + "/Library/CloudStorage" : config.oneDriveRoot)
            : config.backupFolder)
        if panel.runModal() == .OK, let folder = panel.url?.standardizedFileURL.path {
            config.backupFolder = folder
            config.backupLocation = "folder"
        }
    }

    /// Moves backups kept on this Mac into the saved backup folder, verifying each one.
    func moveExistingBackups() {
        guard !busy, !backupMoveBusy, !hasUnsavedChanges, savedConfig.backupBaseFolder != nil else { return }
        backupMoveBusy = true
        backupMoveMessage = nil
        let current = savedConfig
        DispatchQueue.global(qos: .utility).async {
            let outcome = Result { try moveLocalBackups(current) }
            DispatchQueue.main.async {
                self.backupMoveBusy = false
                switch outcome {
                case .success(let result):
                    self.backupMoveMessage = String(format: uiText(result.remaining > 0 ? "backupsMovedPartly" : "backupsMoved",
                                                                   language: current.language),
                                                    result.moved, result.remaining)
                case .failure(let error):
                    self.backupMoveMessage = uiError(error, language: current.language)
                }
                self.refreshLocalBackupSize()
                self.refreshHistory()
            }
        }
    }

    func addPair() {
        let pair = SyncPair()
        config.pairs.append(pair)
        selectedID = pair.id
        page = "pair"
        statusKey = "chooseFoldersHint"
        statusDetail = nil
    }

    func removeSelected() {
        guard let index = selectedIndex else { return }
        config.pairs.remove(at: index)
        selectedID = config.pairs.first?.id
        page = selectedID == nil ? "overview" : "pair"
        statusKey = "removedHint"
        statusDetail = nil
        refreshConflicts()
    }

    func chooseFolder(local: Bool) {
        guard let index = selectedIndex else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let path = panel.url?.path {
            if local { config.pairs[index].localPath = path }
            else { config.pairs[index].cloudPath = path }
            refreshConflicts()
        }
    }

    func chooseOneDriveRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: config.oneDriveRoot.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.path + "/Library/CloudStorage"
            : config.oneDriveRoot)
        if panel.runModal() == .OK, let selection = panel.url?.standardizedFileURL.path {
            let root = inferredOneDriveRoot(selection) ?? selection
            if config.oneDriveRoot != root { config.oneDriveRulesManagedPaths.removeAll() }
            config.oneDriveRoot = root
        }
    }

    func restoreConfigSnapshot(_ snapshot: ConfigSnapshot) {
        do {
            var restored = try loadConfig(snapshot.url.path)
            if restored.oneDriveRoot == config.oneDriveRoot {
                restored.oneDriveRulesManagedPaths.formUnion(config.oneDriveRulesManagedPaths)
            }
            config = restored
            selectedID = restored.pairs.first?.id
            statusKey = "configBackupLoaded"
            statusDetail = nil
            refreshConflicts()
        } catch { statusKey = "error"; statusDetail = error.localizedDescription }
    }

    func chooseNotificationMode(_ mode: String) {
        notificationRequestID = UUID()
        let requestID = notificationRequestID
        guard mode != "off" else { config.notificationMode = "off"; return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            DispatchQueue.main.async {
                guard self.notificationRequestID == requestID else { return }
                if granted {
                    self.config.notificationMode = mode
                } else {
                    self.config.notificationMode = "off"
                    self.statusKey = "notificationDenied"
                    self.statusDetail = error.map { uiError($0, language: self.config.language) }
                }
            }
        }
    }

    func save() {
        do {
            config.inferOneDriveRootIfNeeded()
            if config.enabled && !config.pairs.contains(where: { $0.enabled }) {
                throw NSError(domain: appID, code: 9, userInfo: [NSLocalizedDescriptionKey: "启用后台同步前，请至少启用一组路径。"])
            }
            try validatedPairSet(config.pairs)
            for index in config.pairs.indices {
                config.pairs[index].cloudOnlyPaths = try validatedCloudOnlyPaths(config.pairs[index].cloudOnlyPaths)
            }
            try validatedBackupLocation(config)
            for pair in config.pairs where pair.enabled {
                _ = try pendingConflicts(for: pair)
            }
            config.intervalHours = config.boundedIntervalHours
            config.dailyHour = min(23, max(0, config.dailyHour))
            config.dailyMinute = min(59, max(0, config.dailyMinute))
            if !["keep-both", "ask", "newest"].contains(config.conflictPolicy) {
                config.conflictPolicy = "keep-both"
            }
            config.backupRetentionDays = min(365, max(1, config.backupRetentionDays))
            if !["off", "issues", "all"].contains(config.notificationMode) {
                config.notificationMode = "off"
            }
            config = try withSyncLock {
                // Stopping the schedule must remain possible while its rules file is unavailable.
                let shared = try config.enabled ? OneDriveRules.read(config).config : config
                for pair in shared.pairs {
                    let previous = savedConfig.pairs.first { $0.id == pair.id }
                    let paths = try cloudOnlyTransitionPaths(from: previous?.cloudOnlyPaths ?? [], to: pair.cloudOnlyPaths)
                    if let previous { try retireCloudOnlyBaselines(previous, paths: paths) }
                    if previous?.localPath != pair.localPath || previous?.cloudPath != pair.cloudPath {
                        try retireCloudOnlyBaselines(pair, paths: paths)
                    }
                }
                try saveConfig(shared)
                return shared
            }
            configBackups = configSnapshots()
            savedConfig = config
            // A plan made with other folders, directions or rules no longer applies.
            preview = nil
            try installSchedule(config)
            statusKey = config.enabled ? "savedEnabled" : "savedDisabled"
            statusDetail = nil
            refreshConflicts()
            if config.autoInstallUpdates { installAvailableUpdate() }
        } catch { statusKey = "error"; statusDetail = uiError(error, language: config.language) }
    }

    func syncNow(_ direction: SyncDirection? = nil, all: Bool = false, pairID: UUID? = nil,
                 confirmed: SyncConfig? = nil, deletionIDs: [UUID: String] = [:]) {
        let id = all ? nil : (pairID ?? selectedID)
        guard !busy, !hasUnsavedChanges, all || id != nil else { return }
        busy = true
        preview = nil
        lastRunCounts = nil
        statusKey = all ? "syncingAll" : "syncingPair"
        statusDetail = nil
        let current = config
        syncingPairIDs = Set(selectedPairs(current, pairID: id).map(\.id))
        pairProgress = [:]
        syncProgress = nil
        DispatchQueue.global(qos: .utility).async {
            let resultKey: String
            let resultDetail: String?
            var counts: [String: Int]?
            do {
                let output = try runSync(current, pairID: id, direction: direction,
                                         confirmed: confirmed, deletionIDs: deletionIDs, cacheAt: defaultConfigPath) { pairID, message in
                    DispatchQueue.main.async {
                        self.pairProgress[pairID] = message
                        self.statusDetail = message
                    }
                }
                postSyncNotification(config: current, output: output, failed: false)
                counts = summedCounts(output)
                let reviews = counts?["reviews"] ?? 0
                resultKey = all ? "doneAll" : "donePair"
                resultDetail = reviews > 0
                    ? String(format: uiText("reviewsRemain", language: current.language), reviews)
                    : nil
            } catch {
                let stopped = (error as NSError).code == 130
                if !stopped { postSyncNotification(config: current, output: "", failed: true) }
                resultKey = stopped ? "ready" : "error"
                resultDetail = uiError(error, language: current.language)
            }
            DispatchQueue.main.async {
                self.statusKey = resultKey
                self.statusDetail = resultDetail
                self.lastRunCounts = counts
                self.busy = false
                self.stoppingSync = false
                self.canStopSync = false
                self.syncingPairIDs = []
                self.pairProgress = [:]
                self.syncProgress = nil
                self.refreshState()
                self.refreshOneDriveRules()
                if self.config.autoInstallUpdates { self.installAvailableUpdate() }
            }
        }
    }

    /// Builds a dry-run plan for one pair or every enabled pair. Nothing is written.
    func previewNow(pairID: UUID? = nil) {
        guard !busy, !hasUnsavedChanges, pairID != nil || hasEnabledPairs else { return }
        busy = true
        preview = nil
        statusKey = "previewing"
        statusDetail = nil
        let current = config
        syncingPairIDs = Set(selectedPairs(current, pairID: pairID).map(\.id))
        pairProgress = [:]
        syncProgress = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Result {
                try previewSync(current, pairID: pairID) { id, message in
                    DispatchQueue.main.async {
                        self.pairProgress[id] = message
                        self.statusDetail = message
                    }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                self.syncingPairIDs = []
                self.pairProgress = [:]
                self.syncProgress = nil
                switch outcome {
                case .success(let plan):
                    self.preview = plan
                    self.statusKey = "previewReady"
                    self.statusDetail = nil
                case .failure(let error):
                    self.statusKey = (error as NSError).code == 130 ? "ready" : "error"
                    self.statusDetail = uiError(error, language: current.language)
                }
                self.refreshHistory()
            }
        }
    }

    func addCloudOnlyPath(_ text: String, pairID: UUID) {
        addCloudOnlyPaths([text], pairID: pairID)
    }

    func addCloudOnlyPaths(_ paths: [String], pairID: UUID) {
        guard !paths.isEmpty, !isSyncActive, let index = config.pairs.firstIndex(where: { $0.id == pairID }) else { return }
        do {
            config.pairs[index].cloudOnlyPaths = try validatedCloudOnlyPaths(config.pairs[index].cloudOnlyPaths + paths)
            preview = nil
            statusKey = "cloudOnlyAdded"
            statusDetail = nil
        } catch { statusKey = "error"; statusDetail = uiError(error, language: config.language) }
    }

    func removeCloudOnlyPath(_ path: String, pairID: UUID) {
        guard !isSyncActive, let index = config.pairs.firstIndex(where: { $0.id == pairID }) else { return }
        config.pairs[index].cloudOnlyPaths.removeAll { $0 == path }
        preview = nil
        statusKey = "cloudOnlyRemoved"
        statusDetail = nil
    }

    func openCloudOnlyTarget(_ path: String, pairID: UUID) {
        guard let pair = config.pairs.first(where: { $0.id == pairID }),
              !pair.cloudPath.isEmpty, let relative = try? normalizeCloudOnlyPath(path) else { return }
        let url = URL(fileURLWithPath: pair.cloudPath, isDirectory: true).appendingPathComponent(relative)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func releaseCloudOnlyPath(_ path: String, pairID: UUID) {
        guard !isSyncActive, !hasUnsavedChanges,
              let pair = config.pairs.first(where: { $0.id == pairID }), pair.cloudOnlyPaths.contains(path) else { return }
        let current = savedConfig
        busy = true
        preview = nil
        statusKey = "releasingWorkingCopy"
        statusDetail = path
        DispatchQueue.global(qos: .utility).async {
            let result = Result {
                try releaseCloudOnlyWorkingCopy(pair, relativePath: path, configuration: current) { message in
                    DispatchQueue.main.async { self.statusDetail = message }
                }
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let summary):
                    self.statusKey = "workingCopyReleased"
                    self.statusDetail = summary
                case .failure(let error):
                    self.statusKey = "error"
                    self.statusDetail = uiError(error, language: current.language)
                }
                self.refreshState()
            }
        }
    }

    func confirmPreview() {
        guard let preview, !busy else { return }
        syncNow(all: preview.scope == nil, pairID: preview.scope, confirmed: preview.config,
                deletionIDs: Dictionary(uniqueKeysWithValues: preview.pairs.map {
                    ($0.id, $0.plan?.deletionID ?? "no-preview")
                }))
    }

    func resolveConflict(_ name: String, choice: String, in target: SyncPair? = nil) {
        guard let pair = target ?? selectedPair, !busy, !hasUnsavedChanges else { return }
        let current = config
        let language = config.language
        let retentionDays = config.backupRetentionDays
        let backupArguments = config.backupArguments(pair)
        busy = true
        statusKey = "resolving"
        statusDetail = nil
        DispatchQueue.global(qos: .utility).async {
            let resultKey: String
            let resultDetail: String?
            do {
                _ = try resolvePendingConflict(pair, config: current, name: name, choice: choice,
                                               retentionDays: retentionDays,
                                               backupArguments: backupArguments)
                resultKey = choice == "both" ? "preservedReview" : "resolved"
                resultDetail = nil
            } catch {
                resultKey = "error"
                resultDetail = uiError(error, language: language)
            }
            DispatchQueue.main.async {
                self.statusKey = resultKey
                self.statusDetail = resultDetail
                self.busy = false
                self.refreshConflicts()
            }
        }
    }

    func acknowledgeConflict(_ name: String, in target: SyncPair? = nil) {
        guard let pair = target ?? selectedPair, !busy else { return }
        let current = config
        let language = config.language
        let backupArguments = config.backupArguments(pair)
        busy = true
        statusKey = "resolving"
        statusDetail = nil
        DispatchQueue.global(qos: .utility).async {
            let resultKey: String
            let resultDetail: String?
            do {
                _ = try acknowledgePreservedConflict(pair, config: current, name: name, backupArguments: backupArguments)
                resultKey = "reviewAcknowledged"
                resultDetail = nil
            } catch {
                resultKey = "error"
                resultDetail = uiError(error, language: language)
            }
            DispatchQueue.main.async {
                self.statusKey = resultKey
                self.statusDetail = resultDetail
                self.busy = false
                self.refreshConflicts()
            }
        }
    }

    func chooseNewestForReview(_ name: String, in target: SyncPair? = nil) {
        guard let pair = target ?? selectedPair, !busy else { return }
        let current = config
        let language = config.language
        let retentionDays = config.backupRetentionDays
        let backupArguments = config.backupArguments(pair)
        busy = true
        statusKey = "resolving"
        statusDetail = nil
        DispatchQueue.global(qos: .utility).async {
            let resultKey: String
            let resultDetail: String?
            do {
                _ = try resolvePreservedNewest(pair, config: current, name: name, retentionDays: retentionDays,
                                               backupArguments: backupArguments)
                resultKey = "newestResolved"
                resultDetail = nil
            } catch {
                resultKey = "error"
                resultDetail = uiError(error, language: language)
            }
            DispatchQueue.main.async {
                self.statusKey = resultKey
                self.statusDetail = resultDetail
                self.busy = false
                self.refreshConflicts()
                self.refreshHistory()
            }
        }
    }

    func restoreBackup(pair: SyncPair, id: String) {
        guard !busy, !hasUnsavedChanges else { return }
        let current = config
        let language = config.language
        let retentionDays = config.backupRetentionDays
        let backupArguments = config.backupArguments(pair)
        busy = true
        statusKey = "restoringBackup"
        statusDetail = nil
        DispatchQueue.global(qos: .utility).async {
            let resultKey: String
            let resultDetail: String?
            do {
                _ = try restoreSavedBackup(pair, config: current, id: id, retentionDays: retentionDays,
                                           backupArguments: backupArguments)
                resultKey = "backupRestored"
                resultDetail = nil
            } catch {
                resultKey = "error"
                resultDetail = uiError(error, language: language)
            }
            DispatchQueue.main.async {
                self.statusKey = resultKey
                self.statusDetail = resultDetail
                self.busy = false
                self.refreshHistory()
                self.refreshConflicts()
            }
        }
    }
}
