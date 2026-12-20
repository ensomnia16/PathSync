import AppKit
import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications

func mergeStatePath(_ pair: SyncPair) -> String {
    supportDirectory + "/merge-state/" + pair.id.uuidString.lowercased() + ".json"
}

func localBackupFolders(_ pair: SyncPair) -> [String] {
    let stem = URL(fileURLWithPath: mergeStatePath(pair)).deletingPathExtension().path
    return [stem + "-backups", stem + "-conflict-backups"]
}

/// A saved backup lives in the chosen backup folder, or beside the merge state
/// while that folder was unavailable.
private func backupDirectory(_ pair: SyncPair, id: String, config: SyncConfig) -> String? {
    guard id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else { return nil }
    var candidates = [localBackupFolders(pair)[0] + "/" + id]
    if let remote = config.remoteBackupDirectory(pair) { candidates.insert(remote + "/backups/" + id, at: 0) }
    return candidates.first { fm.fileExists(atPath: $0 + "/manifest.json") }
}

func backupAvailable(_ pair: SyncPair, id: String, config: SyncConfig) -> Bool {
    guard let root = backupDirectory(pair, id: id, config: config) else { return false }
    let manifest = URL(fileURLWithPath: root + "/manifest.json")
    let content = root + "/content"
    guard fm.fileExists(atPath: content),
          let data = try? Data(contentsOf: manifest),
          let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          record["id"] as? String == id,
          let created = record["createdAtEpoch"] as? Double,
          let days = record["retentionDays"] as? Int else { return false }
    return Date().timeIntervalSince1970 - created < Double(days * 86400)
}

func backupContentURL(_ pair: SyncPair, id: String, name: String, config: SyncConfig) -> URL? {
    guard backupAvailable(pair, id: id, config: config),
          let root = backupDirectory(pair, id: id, config: config) else { return nil }
    let manifest = URL(fileURLWithPath: root + "/manifest.json")
    guard let data = try? Data(contentsOf: manifest),
          let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          record["name"] as? String == name else { return nil }
    return URL(fileURLWithPath: root + "/content")
}

struct SyncPair: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String = "新路径"
    var localPath: String = ""
    var cloudPath: String = ""
    var scheduledDirection: String = "merge"
    var enabled: Bool = false
    var syncCodexFiles = true
    var syncClaudeFiles = true
    var syncTemporaryFiles = false
    /// Transient filters resolved from the OneDrive root document, never saved locally.
    var excludeRules = ""
    /// Device-local residency preferences, independent of shared exclusions.
    var cloudOnlyPaths: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, name, localPath, cloudPath, scheduledDirection, enabled
        case syncCodexFiles, syncClaudeFiles, syncTemporaryFiles, excludeRules, cloudOnlyPaths
    }

    /// The rule lines that sync_merge.py receives as --exclude.
    var excludePatterns: [String] {
        excludeRules.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    init(id: UUID = UUID(), name: String = "新路径", localPath: String = "", cloudPath: String = "",
         scheduledDirection: String = "merge", enabled: Bool = false,
         syncCodexFiles: Bool = true, syncClaudeFiles: Bool = true, syncTemporaryFiles: Bool = false,
         excludeRules: String = "", cloudOnlyPaths: [String] = []) {
        self.id = id
        self.name = name
        self.localPath = localPath
        self.cloudPath = cloudPath
        self.scheduledDirection = scheduledDirection
        self.enabled = enabled
        self.syncCodexFiles = syncCodexFiles
        self.syncClaudeFiles = syncClaudeFiles
        self.syncTemporaryFiles = syncTemporaryFiles
        self.excludeRules = excludeRules
        self.cloudOnlyPaths = cloudOnlyPaths
    }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        id = try data.decode(UUID.self, forKey: .id)
        name = try data.decode(String.self, forKey: .name)
        localPath = try data.decode(String.self, forKey: .localPath)
        cloudPath = try data.decode(String.self, forKey: .cloudPath)
        scheduledDirection = try data.decode(String.self, forKey: .scheduledDirection)
        enabled = try data.decode(Bool.self, forKey: .enabled)
        cloudOnlyPaths = try data.decodeIfPresent([String].self, forKey: .cloudOnlyPaths) ?? []
        // Legacy filter fields are ignored. OneDriveRules.read supplies them.
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(id, forKey: .id)
        try data.encode(name, forKey: .name)
        try data.encode(localPath, forKey: .localPath)
        try data.encode(cloudPath, forKey: .cloudPath)
        try data.encode(scheduledDirection, forKey: .scheduledDirection)
        try data.encode(enabled, forKey: .enabled)
        try data.encode(cloudOnlyPaths, forKey: .cloudOnlyPaths)
    }

    var isUnusedDefaultPlaceholder: Bool {
        name == "新路径" && localPath.isEmpty && cloudPath.isEmpty &&
            scheduledDirection == "merge" && !enabled && cloudOnlyPaths.isEmpty
    }
}

struct SyncConfig: Codable, Equatable {
    static let intervalHourRange = 1...168

    var pairs: [SyncPair] = []
    var intervalHours = 24
    var boundedIntervalHours: Int {
        min(Self.intervalHourRange.upperBound, max(Self.intervalHourRange.lowerBound, intervalHours))
    }
    var scheduleMode = "daily"
    var dailyHour = 23
    var dailyMinute = 0
    var excludeLatexIntermediates = true
    var conflictPolicy = "keep-both"
    var backupRetentionDays = 15
    var enabled = true
    var language = "zh-Hans"
    var notificationMode = "off"
    var checkForUpdates = true
    var autoInstallUpdates = false
    var oneDriveRoot = ""
    var oneDriveRulesManagedPaths: Set<String> = []
    /// "local" (beside the merge state), "icloud" or "folder" (backupFolder).
    var backupLocation = "local"
    var backupFolder = ""
    /// Before each sync, skip pairs whose cloud provider folder is offline.
    var checkCloudBeforeSync = true

    enum CodingKeys: String, CodingKey {
        case pairs, intervalHours, nightlyAt23, scheduleMode, dailyHour, dailyMinute
        case excludeLatexIntermediates, conflictPolicy, backupRetentionDays, enabled, language, notificationMode
        case checkForUpdates, autoInstallUpdates, oneDriveRoot
        case oneDriveRulesManagedPaths
        case backupLocation, backupFolder, checkCloudBeforeSync
        case source, destination, scheduledDirection
    }

    init() {}

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        intervalHours = try data.decodeIfPresent(Int.self, forKey: .intervalHours) ?? 24
        let oldNightly = try data.decodeIfPresent(Bool.self, forKey: .nightlyAt23) ?? true
        scheduleMode = try data.decodeIfPresent(String.self, forKey: .scheduleMode) ?? (oldNightly ? "daily" : "interval")
        dailyHour = try data.decodeIfPresent(Int.self, forKey: .dailyHour) ?? 23
        dailyMinute = try data.decodeIfPresent(Int.self, forKey: .dailyMinute) ?? 0
        // LaTeX filtering is resolved only from the OneDrive root document.
        conflictPolicy = try data.decodeIfPresent(String.self, forKey: .conflictPolicy) ?? "keep-both"
        backupRetentionDays = try data.decodeIfPresent(Int.self, forKey: .backupRetentionDays) ?? 15
        enabled = try data.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        language = try data.decodeIfPresent(String.self, forKey: .language) ?? "zh-Hans"
        notificationMode = try data.decodeIfPresent(String.self, forKey: .notificationMode) ?? "off"
        checkForUpdates = try data.decodeIfPresent(Bool.self, forKey: .checkForUpdates) ?? true
        autoInstallUpdates = try data.decodeIfPresent(Bool.self, forKey: .autoInstallUpdates) ?? false
        oneDriveRoot = try data.decodeIfPresent(String.self, forKey: .oneDriveRoot) ?? ""
        oneDriveRulesManagedPaths = Set(try data.decodeIfPresent([String].self, forKey: .oneDriveRulesManagedPaths) ?? [])
        backupLocation = try data.decodeIfPresent(String.self, forKey: .backupLocation) ?? "local"
        backupFolder = try data.decodeIfPresent(String.self, forKey: .backupFolder) ?? ""
        checkCloudBeforeSync = try data.decodeIfPresent(Bool.self, forKey: .checkCloudBeforeSync) ?? true
        if let saved = try data.decodeIfPresent([SyncPair].self, forKey: .pairs) {
            pairs = saved.filter { !$0.isUnusedDefaultPlaceholder }
        } else {
            let local = try data.decodeIfPresent(String.self, forKey: .source) ?? ""
            let cloud = try data.decodeIfPresent(String.self, forKey: .destination) ?? ""
            let direction = try data.decodeIfPresent(String.self, forKey: .scheduledDirection) ?? "upload"
            pairs = [SyncPair(name: "已导入路径", localPath: local, cloudPath: cloud,
                              scheduledDirection: direction, enabled: !local.isEmpty && !cloud.isEmpty)]
        }
        inferOneDriveRootIfNeeded()
    }

    mutating func inferOneDriveRootIfNeeded() {
        guard oneDriveRoot.isEmpty else { return }
        let roots = Set(pairs.compactMap { inferredOneDriveRoot($0.cloudPath) })
        if roots.count == 1 { oneDriveRoot = roots.first ?? "" }
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(pairs, forKey: .pairs)
        try data.encode(intervalHours, forKey: .intervalHours)
        try data.encode(scheduleMode, forKey: .scheduleMode)
        try data.encode(dailyHour, forKey: .dailyHour)
        try data.encode(dailyMinute, forKey: .dailyMinute)
        try data.encode(conflictPolicy, forKey: .conflictPolicy)
        try data.encode(backupRetentionDays, forKey: .backupRetentionDays)
        try data.encode(enabled, forKey: .enabled)
        try data.encode(language, forKey: .language)
        try data.encode(notificationMode, forKey: .notificationMode)
        try data.encode(checkForUpdates, forKey: .checkForUpdates)
        try data.encode(autoInstallUpdates, forKey: .autoInstallUpdates)
        try data.encode(oneDriveRoot, forKey: .oneDriveRoot)
        if !oneDriveRulesManagedPaths.isEmpty {
            try data.encode(oneDriveRulesManagedPaths.sorted(), forKey: .oneDriveRulesManagedPaths)
        }
        try data.encode(backupLocation, forKey: .backupLocation)
        try data.encode(backupFolder, forKey: .backupFolder)
        try data.encode(checkCloudBeforeSync, forKey: .checkCloudBeforeSync)
    }
}

extension SyncConfig {
    /// The existing folder that receives backups, or nil to keep them on this Mac.
    var backupBaseFolder: String? {
        switch backupLocation {
        case "icloud":
            return fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true).path
        case "folder": return backupFolder.isEmpty ? nil : backupFolder
        default: return nil
        }
    }

    /// The folder shown to the person and checked against every sync path.
    var backupDisplayFolder: String? {
        guard let base = backupBaseFolder else { return nil }
        return backupLocation == "icloud" ? base + "/PathSync/Backups" : base
    }

    func backupSubpath(_ pair: SyncPair) -> String {
        let id = pair.id.uuidString.lowercased()
        return backupLocation == "icloud" ? "PathSync/Backups/" + id : id
    }

    func remoteBackupDirectory(_ pair: SyncPair) -> String? {
        backupBaseFolder.map { $0 + "/" + backupSubpath(pair) }
    }

    func backupArguments(_ pair: SyncPair) -> [String] {
        guard let base = backupBaseFolder else { return [] }
        return ["--backup-root", base, "--backup-subpath", backupSubpath(pair)]
    }
}

func validatedBackupLocation(_ config: SyncConfig) throws {
    guard ["local", "icloud", "folder"].contains(config.backupLocation) else {
        throw NSError(domain: appID, code: 16, userInfo: [NSLocalizedDescriptionKey: "未知的备份位置。"])
    }
    if config.backupLocation == "folder" && config.backupFolder.isEmpty {
        throw NSError(domain: appID, code: 16, userInfo: [NSLocalizedDescriptionKey: "请选择用于存放备份的文件夹。"])
    }
    guard let folder = config.backupDisplayFolder else { return }
    let backups = URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksInPath().path
    for pair in config.pairs {
        for path in [pair.localPath, pair.cloudPath] where !path.isEmpty {
            let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            if backups == root || backups.hasPrefix(root + "/") || root.hasPrefix(backups + "/") {
                throw NSError(domain: appID, code: 17, userInfo: [NSLocalizedDescriptionKey:
                    "备份位置不能位于「\(pair.name)」的同步路径内，也不能包含它：\(root)"])
            }
        }
    }
}

func isSafeRelativePath(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 4_096 && !value.hasPrefix("/") &&
    !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0.isEmpty || $0 == "." || $0 == ".."
    }) && !value.contains("\0")
}

func inferredOneDriveRoot(_ path: String) -> String? {
    guard !path.isEmpty else { return nil }
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let parts = url.pathComponents
    guard let index = parts.firstIndex(where: { $0.hasPrefix("OneDrive-") }),
          index >= 3, parts[index - 2] == "Library", parts[index - 1] == "CloudStorage" else {
        return nil
    }
    return NSString.path(withComponents: Array(parts[...index]))
}

enum SyncDirection: String {
    case upload, download, merge
    var label: String {
        switch self {
        case .upload: return "本地 → 云端"
        case .download: return "云端 → 本地"
        case .merge: return "双向合并"
        }
    }
}

func loadConfig(_ path: String = defaultConfigPath) throws -> SyncConfig {
    if !fm.fileExists(atPath: path) { return SyncConfig() }
    return try JSONDecoder().decode(SyncConfig.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
}

func saveConfig(_ config: SyncConfig, at path: String = defaultConfigPath) throws {
    let url = URL(fileURLWithPath: path)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(config)
    if fm.fileExists(atPath: path) {
        let previous = try Data(contentsOf: url)
        if previous == data { return }
        let backups = url.deletingLastPathComponent().appendingPathComponent("config-backups", isDirectory: true)
        try fm.createDirectory(at: backups, withIntermediateDirectories: true)
        let snapshot = backups.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.lowercased()).json")
        try previous.write(to: snapshot, options: .atomic)
        let files = try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.contentModificationDateKey])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for stale in files.dropFirst(20) { try? fm.removeItem(at: stale) }
    }
    try data.write(to: url, options: .atomic)
}

struct ConfigSnapshot: Identifiable {
    let url: URL
    let date: Date
    var id: String { url.path }
}

func configSnapshots(at path: String = defaultConfigPath) -> [ConfigSnapshot] {
    let folder = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("config-backups")
    let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap { url in
        guard (try? loadConfig(url.path)) != nil else { return nil }
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return ConfigSnapshot(url: url, date: date)
    }.sorted { $0.date > $1.date }
}

func validatedPaths(_ pair: SyncPair) throws -> (String, String) {
    guard !pair.localPath.trimmingCharacters(in: .whitespaces).isEmpty,
          !pair.cloudPath.trimmingCharacters(in: .whitespaces).isEmpty else {
        throw NSError(domain: appID, code: 1, userInfo: [NSLocalizedDescriptionKey: "「\(pair.name)」需要选择本地和云端目录。"])
    }
    let local = URL(fileURLWithPath: pair.localPath).standardizedFileURL.resolvingSymlinksInPath().path
    let cloud = URL(fileURLWithPath: pair.cloudPath).standardizedFileURL.resolvingSymlinksInPath().path
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: local, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw NSError(domain: appID, code: 2, userInfo: [NSLocalizedDescriptionKey: "本地目录不存在：\(local)"])
    }
    isDirectory = false
    guard fm.fileExists(atPath: cloud, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw NSError(domain: appID, code: 3, userInfo: [NSLocalizedDescriptionKey: "云端目录不存在：\(cloud)"])
    }
    guard local != cloud, !local.hasPrefix(cloud + "/"), !cloud.hasPrefix(local + "/") else {
        throw NSError(domain: appID, code: 4, userInfo: [NSLocalizedDescriptionKey: "同一组路径不能相同或互相包含。"])
    }
    return (local, cloud)
}

func validatedPairSet(_ pairs: [SyncPair], including selectedID: UUID? = nil) throws {
    var roots: [(name: String, path: String)] = []
    for pair in pairs where pair.enabled || pair.id == selectedID {
        let local: String
        let cloud: String
        if selectedID == nil || pair.id == selectedID {
            (local, cloud) = try validatedPaths(pair)
        } else {
            guard !pair.localPath.isEmpty, !pair.cloudPath.isEmpty else { continue }
            local = URL(fileURLWithPath: pair.localPath).standardizedFileURL.resolvingSymlinksInPath().path
            cloud = URL(fileURLWithPath: pair.cloudPath).standardizedFileURL.resolvingSymlinksInPath().path
        }
        for candidate in [local, cloud] {
            if let other = roots.first(where: { existing in
                candidate == existing.path || candidate.hasPrefix(existing.path + "/") ||
                    existing.path.hasPrefix(candidate + "/")
            }) {
                throw NSError(domain: appID, code: 14, userInfo: [NSLocalizedDescriptionKey:
                    "「\(pair.name)」与「\(other.name)」的同步目录重叠：\(candidate)。请只保留一组覆盖此目录。"])
            }
            roots.append((pair.name, candidate))
        }
    }
}

struct PendingConflict: Identifiable {
    let name: String
    let localBytes: Int64
    let cloudBytes: Int64
    let sidecar: String?
    let localMissing: Bool
    let cloudMissing: Bool
    let isTree: Bool
    let blockedByTree: String?
    var id: String { name }
    var isReview: Bool { sidecar != nil }
}

private struct StoredConflict: Decodable {
    let local: [Int64]?
    let cloud: [Int64]?
    let status: String?
    let sidecar: String?
    let kind: String?
}

private struct ConflictState: Decodable {
    let local: String
    let cloud: String
    let conflicts: [String: StoredConflict]?
}

/// Moves aside a merge state left over from the pair's previous roots when it holds no conflicts,
/// so editing a pair's paths starts a fresh baseline instead of failing the consistency check.
/// States that still hold conflicts are kept and keep failing, so no conflict record is lost.
/// The File Provider folder (e.g. "OneDrive-Personal") that holds a path, if any.
func cloudStorageProvider(_ path: String) -> String? {
    let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
    guard let index = parts.firstIndex(of: "CloudStorage"), index >= 2,
          parts[index - 1] == "Library", parts.indices.contains(index + 1) else { return nil }
    return parts[index + 1]
}

func oneDriveIsRunning() -> Bool {
    NSWorkspace.shared.runningApplications.contains { app in
        (app.bundleIdentifier ?? "").hasPrefix("com.microsoft.OneDrive")
            || app.localizedName == "OneDrive"
    }
}

/// Lists a folder on a background thread, so an offline provider cannot hang the sync.
func folderResponds(_ path: String, within seconds: Double = 20) -> Bool {
    let done = DispatchSemaphore(value: 0)
    let result = NSLock()
    var listed = false
    DispatchQueue.global(qos: .utility).async {
        let ok = (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
        result.lock(); listed = ok; result.unlock()
        done.signal()
    }
    guard done.wait(timeout: .now() + seconds) == .success else { return false }
    result.lock(); defer { result.unlock() }
    return listed
}

/// Explains why a pair should be skipped before syncing, or nil when it can run.
/// A skipped pair is never scanned, so an offline provider cannot read as deletions.
func cloudPrecheckProblem(_ pair: SyncPair, language: String,
                          isOneDriveRunning: () -> Bool = oneDriveIsRunning,
                          responds: (String) -> Bool = { folderResponds($0) }) -> String? {
    for path in [pair.cloudPath, pair.localPath] {
        guard let provider = cloudStorageProvider(path) else { continue }
        if provider.hasPrefix("OneDrive") && !isOneDriveRunning() {
            return String(format: uiText("precheckNotRunning", language: language), pair.name)
        }
        if !responds(path) {
            return String(format: uiText("precheckNoResponse", language: language), pair.name, provider)
        }
    }
    return nil
}

/// Whether the merge state belongs to the pair's previous roots and can be retired.
/// Throws when it still holds conflicts. Reads only.
func mergeStateIsStale(_ pair: SyncPair) throws -> Bool {
    let path = mergeStatePath(pair)
    guard fm.fileExists(atPath: path) else { return false }
    let state = try JSONDecoder().decode(ConflictState.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let local = URL(fileURLWithPath: pair.localPath).standardizedFileURL.resolvingSymlinksInPath().path
    let cloud = URL(fileURLWithPath: pair.cloudPath).standardizedFileURL.resolvingSymlinksInPath().path
    guard state.local != local || state.cloud != cloud else { return false }
    var isDirectory: ObjCBool = false
    guard (state.conflicts ?? [:]).isEmpty,
          fm.fileExists(atPath: local, isDirectory: &isDirectory), isDirectory.boolValue,
          fm.fileExists(atPath: cloud, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw NSError(domain: appID, code: 10, userInfo: [NSLocalizedDescriptionKey:
            "「\(pair.name)」的路径与冲突记录不一致：记录对应 \(state.local)，当前为 \(local)。请先在原路径处理完冲突，或检查路径配置。"])
    }
    return true
}

func retireStaleMergeState(_ pair: SyncPair) throws {
    guard try mergeStateIsStale(pair) else { return }
    let path = mergeStatePath(pair)
    let local = URL(fileURLWithPath: pair.localPath).standardizedFileURL.resolvingSymlinksInPath().path
    let previous = (try? JSONDecoder().decode(ConflictState.self,
                                              from: Data(contentsOf: URL(fileURLWithPath: path))))?.local ?? ""
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
    let retired = URL(fileURLWithPath: path).deletingPathExtension().path + ".retired-\(stamp).json"
    try fm.moveItem(atPath: path, toPath: retired)
    appendLog("「\(pair.name)」路径已从 \(previous) 改为 \(local)，旧合并状态已移至 \(retired)")
}

/// Reads only: a stale state without conflicts lists nothing and is retired by the next real sync.
func pendingConflicts(for pair: SyncPair) throws -> [PendingConflict] {
    if try mergeStateIsStale(pair) { return [] }
    let path = mergeStatePath(pair)
    guard fm.fileExists(atPath: path) else { return [] }
    let state = try JSONDecoder().decode(ConflictState.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let records = state.conflicts ?? [:]
    let treeNames = records.compactMap { name, record in record.kind == "tree" ? name : nil }
    return records.map { name, record in
        PendingConflict(name: name, localBytes: record.local?.first ?? 0,
                        cloudBytes: record.cloud?.first ?? 0,
                        sidecar: record.status == "preserved" ? record.sidecar : nil,
                        localMissing: record.local == nil, cloudMissing: record.cloud == nil,
                        isTree: record.kind == "tree",
                        blockedByTree: treeNames.first { name.hasPrefix($0 + "/") })
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
}
