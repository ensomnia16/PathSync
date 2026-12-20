import AppKit
import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications

private let logLock = NSLock()

/// Folder pairs run in parallel; each message, including multi-line output,
/// is appended as one contiguous write so the history parser can pair it.
func appendLog(_ message: String) {
    logLock.lock()
    defer { logLock.unlock() }
    try? fm.createDirectory(atPath: supportDirectory, withIntermediateDirectories: true)
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if !fm.fileExists(atPath: logPath) { fm.createFile(atPath: logPath, contents: nil) }
    if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }
}

/// True while another process or thread holds the sync lock. Takes nothing.
func syncIsRunning(at path: String = supportDirectory + "/sync.lock") -> Bool {
    let lockFD = open(path, O_RDWR)
    guard lockFD >= 0 else { return false }
    defer { close(lockFD) }
    guard flock(lockFD, LOCK_SH | LOCK_NB) == 0 else { return true }
    flock(lockFD, LOCK_UN)
    return false
}

extension SyncHistoryRecord {
    func matches(_ pair: SyncPair, among pairs: [SyncPair]) -> Bool {
        (sourcePath == pair.localPath && destinationPath == pair.cloudPath)
            || (sourcePath == pair.cloudPath && destinationPath == pair.localPath)
            || (sourcePath.isEmpty && destinationPath.isEmpty && pairName == pair.name
                && pairs.filter { $0.name == pair.name }.count == 1)
    }
}

func latestSyncRecord(_ pair: SyncPair, in history: [SyncHistoryRecord], pairs: [SyncPair]) -> SyncHistoryRecord? {
    history.first { !$0.isPreview && $0.matches(pair, among: pairs) }
}

/// The --status report for Shortcuts and scripts: read-only JSON.
func syncStatusResult(_ record: SyncHistoryRecord?) -> String {
    guard let record else { return "never" }
    if record.finishedAt == nil { return "incomplete" }
    if record.awaitingDownloadOnly { return "pending_download" }
    if record.incompleteOrFailed { return "incomplete" }
    if record.stopped { return "stopped" }
    return record.needsAttention ? "attention" : "ok"
}

func syncStatusJSON(_ config: SyncConfig) -> String {
    let history = (try? readSyncHistory(at: logPath)) ?? []
    let formatter = ISO8601DateFormatter()
    let pairs: [[String: Any]] = config.pairs.map { pair in
        let record = latestSyncRecord(pair, in: history, pairs: config.pairs)
        let result = syncStatusResult(record)
        var entry: [String: Any] = [
            "id": pair.id.uuidString, "name": pair.name, "enabled": pair.enabled,
            "direction": pair.scheduledDirection, "lastResult": result,
            "pendingConflicts": (try? pendingConflicts(for: pair).count) ?? 0,
            "pendingDownloads": record?.counts["pending_download", default: 0] ?? 0
        ]
        if let record { entry["lastSync"] = formatter.string(from: record.finishedAt ?? record.startedAt) }
        return entry
    }
    let running = syncIsRunning()
    var report: [String: Any] = ["running": running, "scheduledSync": config.enabled, "pairs": pairs]
    if running, let control = SyncRunControl.active(),
       let snapshot = SyncProgressSnapshot.read(runID: control.runID, at: syncProgressPath),
       let encoded = try? JSONEncoder().encode(snapshot),
       let value = try? JSONSerialization.jsonObject(with: encoded) { report["progress"] = value }
    let data = (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

func withSyncLock<T>(_ body: () throws -> T) throws -> T {
    try fm.createDirectory(atPath: supportDirectory, withIntermediateDirectories: true)
    let lockFD = open(supportDirectory + "/sync.lock", O_CREAT | O_RDWR, 0o600)
    guard lockFD >= 0 else { throw NSError(domain: appID, code: 5, userInfo: [NSLocalizedDescriptionKey: "无法创建同步锁。"]) }
    defer { close(lockFD) }
    guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
        throw NSError(domain: appID, code: 6, userInfo: [NSLocalizedDescriptionKey: "已有同步任务正在运行。"])
    }
    return try body()
}

struct SyncRunControl: Codable, Equatable {
    let runID: String
    let pid: Int32
    static var activePath: String { supportDirectory + "/active-sync.json" }
    static var stopPath: String { supportDirectory + "/stop-sync.json" }

    static func active(at path: String = activePath) -> SyncRunControl? {
        guard let data = fm.contents(atPath: path),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              UUID(uuidString: value.runID) != nil, value.pid > 0 else { return nil }
        return value
    }

    static func begin() throws -> SyncRunControl {
        let value = SyncRunControl(runID: UUID().uuidString, pid: getpid())
        try JSONEncoder().encode(value).write(to: URL(fileURLWithPath: activePath), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activePath)
        return value
    }

    var stopRequested: Bool {
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--download-resume-token"), args.indices.contains(index + 1),
           !fm.fileExists(atPath: args[index + 1]) { return true }
        return Self.active(at: Self.stopPath)?.runID == runID
    }

    func requestStop() throws {
        guard syncIsRunning(), Self.active() == self else {
            throw NSError(domain: appID, code: 21, userInfo: [NSLocalizedDescriptionKey: "这个同步任务已经结束。"])
        }
        try JSONEncoder().encode(self).write(to: URL(fileURLWithPath: Self.stopPath), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.stopPath)
    }

    func finish() {
        if Self.active() == self { try? fm.removeItem(atPath: Self.activePath) }
        if Self.active(at: Self.stopPath) == self { try? fm.removeItem(atPath: Self.stopPath) }
    }
}

func syncStoppedError() -> NSError {
    NSError(domain: appID, code: 130, userInfo: [NSLocalizedDescriptionKey: "同步已停止，已完成的文件已保留；下次同步继续处理剩余文件。"])
}

func refreshSavedOneDriveRules(at path: String = defaultConfigPath) throws -> SyncConfig {
    try withSyncLock {
        let current = try loadConfig(path)
        let shared = try OneDriveRules.read(current).config
        try saveConfig(shared, at: path)
        return shared
    }
}

func syncFilterArguments(_ pair: SyncPair, excludeLatex: Bool) -> [String] {
    var arguments = ["--shared-excludes"]
    // All user exclusions are explicit patterns from the root policy. Legacy
    // switches are rejected while loading, rather than silently hiding files.
    // Keep rules starting with '-' from being interpreted as command options.
    arguments += pair.excludePatterns.map { "--exclude=" + $0 }
    return arguments
}

func centralFilterArguments(_ pair: SyncPair, config: SyncConfig) throws -> [String] {
    let effective = try OneDriveRules.read(config, requiring: [pair.id]).config
    guard let resolved = effective.pairs.first(where: { $0.id == pair.id }) else {
        throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "找不到指定路径组。"])
    }
    return try syncFilterArguments(resolved, excludeLatex: effective.excludeLatexIntermediates) + cloudOnlyArguments(resolved)
}

private func syncOne(_ pair: SyncPair, direction: SyncDirection, excludeLatex: Bool,
                     conflictPolicy: String, backupRetentionDays: Int, dryRun: Bool,
                     plan: Bool = false, deletionID: String? = nil, backupArguments: [String] = [], language: String,
                     checkCloud: Bool = false, oneDriveRoot: String = "",
                     control: SyncRunControl? = nil, progressStore: SyncProgressStore? = nil,
                     progress: ((UUID, String) -> Void)?) throws -> String {
    if control?.stopRequested == true { throw syncStoppedError() }
    if checkCloud, let problem = cloudPrecheckProblem(pair, language: language) {
        // Logged as a run so History shows the skipped pair and its reason.
        appendLog("\(dryRun ? "预览" : "开始") [\(pair.name)] \(direction.label)：\(pair.localPath) → \(pair.cloudPath)")
        throw NSError(domain: appID, code: 19, userInfo: [NSLocalizedDescriptionKey: problem])
    }
    let (local, cloud) = try validatedPaths(pair)
    // A preview never moves files: it plans against an empty baseline instead,
    // which is what the real sync uses after retiring the stale state.
    var statePath = mergeStatePath(pair)
    if dryRun {
        if try mergeStateIsStale(pair) {
            statePath = supportDirectory + "/merge-state/preview-" + UUID().uuidString.lowercased() + ".json"
        }
    } else {
        try retireStaleMergeState(pair)
    }
    let (source, destination) = direction == .download ? (cloud, local) : (local, cloud)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
    var arguments = [helper, local, cloud, statePath, "--direction", direction.rawValue,
                     "--conflict-policy", conflictPolicy,
                     "--backup-retention-days", String(backupRetentionDays)]
    arguments += syncFilterArguments(pair, excludeLatex: excludeLatex)
    arguments += try cloudOnlyArguments(pair)
    let authHelper = OneDriveConnection.helper
    if !oneDriveRoot.isEmpty, cloud.hasPrefix(oneDriveRoot + "/"), OneDriveConnection.shouldUseCloudIndex {
        arguments += ["--graph-auth-helper", authHelper.path, "--onedrive-root", oneDriveRoot]
    }
    if let deletionID, !dryRun { arguments += ["--confirmed-deletions", deletionID] }
    if dryRun { arguments.append("--dry-run") }
    else {
        arguments += ["--download-online-content", "--defer-online-downloads"]
        if !pathSyncUIPreview {
            let configIndex = CommandLine.arguments.firstIndex(of: "--config")
            let downloadConfig = configIndex.flatMap { $0 + 1 < CommandLine.arguments.count ? CommandLine.arguments[$0 + 1] : nil }
                ?? defaultConfigPath
            arguments += ["--download-config", downloadConfig, "--download-pair", pair.id.uuidString]
        }
    }
    if dryRun && plan { arguments.append("--plan-json") }
    if let control { arguments += ["--run-id", control.runID, "--stop-file", SyncRunControl.stopPath] }
    if let index = CommandLine.arguments.firstIndex(of: "--download-resume-token"),
       CommandLine.arguments.indices.contains(index + 1) {
        arguments += ["--resume-token", CommandLine.arguments[index + 1]]
    }
    arguments += backupArguments
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    appendLog("\(dryRun ? "预览" : "开始") [\(pair.name)] \(direction.label)：\(source) → \(destination)")
    try process.run()
    let activityLock = NSLock()
    var lastActivity = Date()
    var inactivityTimedOut = false
    let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    watchdog.schedule(deadline: .now() + 30, repeating: 30)
    watchdog.setEventHandler {
        activityLock.lock()
        let stalled = Date().timeIntervalSince(lastActivity) >= 180
        if stalled { inactivityTimedOut = true }
        activityLock.unlock()
        if stalled && process.isRunning { process.terminate() }
    }
    watchdog.resume()
    defer { watchdog.cancel() }
    var collected = Data()
    var lineBuffer = Data()
    var progressItem = SyncPairProgress(id: pair.id)
    while true {
        let chunk = output.fileHandleForReading.availableData
        if chunk.isEmpty { break }
        activityLock.lock()
        lastActivity = Date()
        activityLock.unlock()
        collected.append(chunk)
        lineBuffer.append(chunk)
        while let newline = lineBuffer.firstIndex(of: 10) {
            let line = String(decoding: lineBuffer[..<newline], as: UTF8.self)
            lineBuffer.removeSubrange(...newline)
            let fields = line.split(separator: "\t")
            if progressItem.consume(fields) {
                progressStore?.update(progressItem)
                progress?(pair.id, progressItem.message(pairName: pair.name, language: language))
            }
        }
    }
    let result = String(decoding: collected, as: UTF8.self)
        .components(separatedBy: "\n")
        .filter { !$0.hasPrefix("PROGRESS\t") }
        .joined(separator: "\n")
    process.waitUntilExit()
    appendLog("结束 [\(pair.name)]，退出码 \(process.terminationStatus)：\(strippingSyncPlan(result).trimmingCharacters(in: .whitespacesAndNewlines))")
    if process.terminationStatus == 130 { throw syncStoppedError() }
    activityLock.lock()
    let stalled = inactivityTimedOut
    activityLock.unlock()
    if stalled {
        throw NSError(domain: appID, code: 15, userInfo: [NSLocalizedDescriptionKey:
            "「\(pair.name)」连续 3 分钟未收到 OneDrive 文件系统响应，已停止本次运行；其他路径继续同步。"])
    }
    // A preview that finds conflicts or unreadable files exits with 2, yet its
    // plan is complete and is exactly what the person needs to see.
    let completePreview = dryRun && plan && process.terminationStatus == 2 && parseSyncPlan(result) != nil
    guard process.terminationStatus == 0 || completePreview else {
        let summary = syncIssueSummary(strippingSyncPlan(result), language: language)
        throw NSError(domain: appID, code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "「\(pair.name)」未完全成功：\(summary)。详情见同步记录。"])
    }
    // Keep file names in local History, without bloating the CLI or notifications.
    return result.components(separatedBy: "\n").filter {
        !$0.hasPrefix("UPLOAD\t") && !$0.hasPrefix("DOWNLOAD\t")
    }.joined(separator: "\n")
}

func resolvePendingConflict(_ pair: SyncPair, config: SyncConfig, name: String, choice: String,
                            retentionDays: Int = 15, backupArguments: [String] = []) throws -> String {
    guard ["local", "cloud", "both", "newest", "restore-tree", "delete-tree"].contains(choice) else {
        throw NSError(domain: appID, code: 11, userInfo: [NSLocalizedDescriptionKey: "无效的冲突处理方式。"])
    }
    return try withSyncLock {
        let filters = try centralFilterArguments(pair, config: config)
        let (local, cloud) = try validatedPaths(pair)
        let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [helper, local, cloud, mergeStatePath(pair), "--resolve", name,
                             "--choice", choice, "--backup-retention-days", String(retentionDays)]
            + backupArguments + filters
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        appendLog("开始 [\(pair.name)] 手动处理：\(local) → \(cloud)")
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        appendLog("结束 [\(pair.name)]，退出码 \(process.terminationStatus)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard process.terminationStatus == 0 else {
            throw NSError(domain: appID, code: 12, userInfo: [NSLocalizedDescriptionKey: "「\(name)」处理失败：\(result.trimmingCharacters(in: .whitespacesAndNewlines))"])
        }
        return result
    }
}

func acknowledgePreservedConflict(_ pair: SyncPair, config: SyncConfig, name: String,
                                  backupArguments: [String] = []) throws -> String {
    try withSyncLock {
        let filters = try centralFilterArguments(pair, config: config)
        let (local, cloud) = try validatedPaths(pair)
        let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [helper, local, cloud, mergeStatePath(pair), "--acknowledge", name]
            + backupArguments + filters
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        appendLog("开始 [\(pair.name)] 手动处理：\(local) → \(cloud)")
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        appendLog("结束 [\(pair.name)]，退出码 \(process.terminationStatus)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard process.terminationStatus == 0 else {
            throw NSError(domain: appID, code: 12, userInfo: [NSLocalizedDescriptionKey: result.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return result
    }
}

func resolvePreservedNewest(_ pair: SyncPair, config: SyncConfig, name: String, retentionDays: Int,
                            backupArguments: [String] = []) throws -> String {
    try withSyncLock {
        let filters = try centralFilterArguments(pair, config: config)
        let (local, cloud) = try validatedPaths(pair)
        let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [helper, local, cloud, mergeStatePath(pair), "--review-newest", name,
                             "--backup-retention-days", String(retentionDays)] + backupArguments + filters
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        appendLog("开始 [\(pair.name)] 手动处理：\(local) → \(cloud)")
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        appendLog("结束 [\(pair.name)]，退出码 \(process.terminationStatus)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard process.terminationStatus == 0 else {
            throw NSError(domain: appID, code: 14, userInfo: [NSLocalizedDescriptionKey: result.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return result
    }
}

func restoreSavedBackup(_ pair: SyncPair, config: SyncConfig, id: String, retentionDays: Int,
                        backupArguments: [String] = []) throws -> String {
    try withSyncLock {
        let filters = try centralFilterArguments(pair, config: config)
        let (local, cloud) = try validatedPaths(pair)
        let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [helper, local, cloud, mergeStatePath(pair), "--restore", id,
                             "--backup-retention-days", String(retentionDays)] + backupArguments + filters
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        appendLog("开始 [\(pair.name)] 恢复备份：\(local) → \(cloud)")
        try process.run()
        let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        appendLog("结束 [\(pair.name)]，退出码 \(process.terminationStatus)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
        guard process.terminationStatus == 0 else {
            throw NSError(domain: appID, code: 13, userInfo: [NSLocalizedDescriptionKey: result.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return result
    }
}

/// Total size of backups still kept beside the merge state.
func localBackupBytes(_ pairs: [SyncPair]) -> Int64 {
    var total: Int64 = 0
    for folder in pairs.flatMap(localBackupFolders) {
        guard let items = fm.enumerator(at: URL(fileURLWithPath: folder),
                                        includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { continue }
        for case let item as URL in items {
            let values = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
    }
    return total
}

/// Copies every local backup to the chosen backup folder, verifies it, then
/// removes the local copy. Returns how many backups moved and how many remain.
func moveLocalBackups(_ config: SyncConfig) throws -> (moved: Int, remaining: Int) {
    guard config.backupBaseFolder != nil else { return (0, 0) }
    try validatedBackupLocation(config)
    return try withSyncLock {
        var moved = 0
        var remaining = 0
        for pair in config.pairs where !pair.localPath.isEmpty && !pair.cloudPath.isEmpty
            && localBackupFolders(pair).contains(where: { fm.fileExists(atPath: $0) }) {
            let helper = (Bundle.main.resourceURL ?? URL(fileURLWithPath: supportDirectory)).appendingPathComponent("sync_merge.py").path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [helper, pair.localPath, pair.cloudPath, mergeStatePath(pair), "--shared-excludes",
                                 "--migrate-backups"] + config.backupArguments(pair)
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            appendLog("移动备份 [\(pair.name)]，退出码 \(process.terminationStatus)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
            func count(_ key: String) -> Int {
                result.components(separatedBy: key + "=").dropFirst().compactMap { Int($0.prefix(while: \.isNumber)) }.first ?? 0
            }
            if process.terminationStatus != 0 && count("backups_pending") == 0 {
                let message = result.split(separator: "\n").last.map(String.init) ?? "退出码 \(process.terminationStatus)"
                throw NSError(domain: appID, code: 18, userInfo: [NSLocalizedDescriptionKey: "「\(pair.name)」的备份未能移动：\(message)"])
            }
            moved += count("backups_moved")
            remaining += count("backups_pending")
        }
        return (moved, remaining)
    }
}

/// Pairs never share or nest a directory (validatedPairSet), and each keeps its
/// own merge state and backups, so a few can run at once under the global lock.
let maxParallelPairs = 3

func selectedPairs(_ config: SyncConfig, pairID: UUID?) -> [SyncPair] {
    config.pairs.filter { pairID == nil ? $0.enabled : $0.id == pairID }
}

/// Checked under the global sync lock, so a cancelled continuation cannot start
/// later merely because another sync held the lock when the user clicked Stop.
func validateDownloadResume(_ config: SyncConfig, pairID: UUID?, direction: SyncDirection?) throws {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: "--download-resume-token") else { return }
    guard args.indices.contains(index + 1) else { throw syncStoppedError() }
    let token = URL(fileURLWithPath: args[index + 1]).standardizedFileURL
    let folder = URL(fileURLWithPath: supportDirectory + "/download-queue").standardizedFileURL
    guard token.deletingLastPathComponent() == folder,
          token.lastPathComponent.hasPrefix("resume-"),
          let info = try? fm.attributesOfItem(atPath: token.path),
          info[.type] as? FileAttributeType == .typeRegular,
          (info[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
          let size = info[.size] as? NSNumber, size.intValue < 4096,
          let data = fm.contents(atPath: token.path), data.count < 4096,
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let pairID, let pair = config.pairs.first(where: { $0.id == pairID }), pair.enabled,
          value["pair"]?.lowercased() == pairID.uuidString.lowercased(),
          let roots = try? validatedPaths(pair),
          value["localRoot"] == roots.0, value["cloudRoot"] == roots.1,
          value["direction"] == direction?.rawValue,
          let configIndex = args.firstIndex(of: "--config"), args.indices.contains(configIndex + 1),
          value["config"] == args[configIndex + 1] else { throw syncStoppedError() }
}

private func runPairs(_ config: SyncConfig, pairID: UUID?, direction: SyncDirection?,
                      dryRun: Bool, plan: Bool,
                      confirmed: SyncConfig? = nil, deletionIDs: [UUID: String] = [:], cacheAt: String? = nil,
                      progress: ((UUID, String) -> Void)?) throws
    -> (config: SyncConfig, results: [(SyncPair, Result<String, Error>)]) {
    guard !selectedPairs(config, pairID: pairID).isEmpty else {
        throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "没有可同步的路径。"])
    }
    for pair in selectedPairs(config, pairID: pairID) { _ = try validatedCloudOnlyPaths(pair.cloudOnlyPaths) }
    return try withSyncLock {
        try validateDownloadResume(config, pairID: pairID, direction: direction)
        let control = try SyncRunControl.begin()
        defer { control.finish() }
        try validatedPairSet(config.pairs, including: pairID)
        let shared = try OneDriveRules.read(config, requiring: Set(selectedPairs(config, pairID: pairID).map(\.id)))
        let effective = shared.config
        let selected = selectedPairs(effective, pairID: pairID)
        let progressStore = SyncProgressStore(runID: control.runID, pairIDs: selected.map(\.id), path: syncProgressPath)
        defer { progressStore.finish() }
        if let confirmed, selected != selectedPairs(confirmed, pairID: pairID) ||
            effective.excludeLatexIntermediates != confirmed.excludeLatexIntermediates ||
            effective.oneDriveRulesManagedPaths != confirmed.oneDriveRulesManagedPaths {
            throw NSError(domain: appID, code: 20, userInfo: [NSLocalizedDescriptionKey:
                uiText("oneDriveRulesPreviewChanged", language: config.language)])
        }
        if let cacheAt, !dryRun, effective != config, try loadConfig(cacheAt) == config {
            try saveConfig(effective, at: cacheAt)
        }
        var results = [Result<String, Error>?](repeating: nil, count: selected.count)
        let resultsLock = NSLock()
        let slots = DispatchSemaphore(value: maxParallelPairs)
        let group = DispatchGroup()
        for (index, pair) in selected.enumerated() {
            slots.wait()
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    slots.signal()
                    group.leave()
                }
                let chosen = direction ?? SyncDirection(rawValue: pair.scheduledDirection) ?? .upload
                let result = Result {
                    try syncOne(pair, direction: chosen,
                                excludeLatex: effective.excludeLatexIntermediates,
                                conflictPolicy: config.conflictPolicy,
                                backupRetentionDays: config.backupRetentionDays,
                                dryRun: dryRun, plan: plan, deletionID: deletionIDs[pair.id],
                                backupArguments: config.backupArguments(pair), language: config.language,
                                checkCloud: config.checkCloudBeforeSync, oneDriveRoot: config.oneDriveRoot,
                                control: control, progressStore: progressStore,
                                progress: progress)
                }
                switch result {
                case .success(let output):
                    progressStore.complete(pair.id, state: summedCounts(output)["pending_download", default: 0] > 0
                        ? .pendingDownload : .completed)
                case .failure(let error): progressStore.complete(pair.id, state: (error as NSError).code == 130 ? .stopped : .incomplete)
                }
                if case .failure(let error) = result {
                    appendLog("\((error as NSError).code == 130 ? "停止" : "失败") [\(pair.name)]：\(error.localizedDescription)")
                }
                resultsLock.lock()
                results[index] = result
                resultsLock.unlock()
            }
        }
        group.wait()
        return (effective, zip(selected, results.compactMap { $0 }).map { ($0, $1) })
    }
}

@discardableResult
func runSync(_ config: SyncConfig, pairID: UUID? = nil, direction: SyncDirection? = nil,
             dryRun: Bool = false, confirmed: SyncConfig? = nil, deletionIDs: [UUID: String] = [:], cacheAt: String? = nil,
             progress: ((UUID, String) -> Void)? = nil) throws -> String {
    let results = try runPairs(config, pairID: pairID, direction: direction,
                               dryRun: dryRun, plan: false, confirmed: confirmed, deletionIDs: deletionIDs, cacheAt: cacheAt,
                               progress: progress).results
    var outputs: [String] = []
    var errors: [String] = []
    var stopped = false
    for (pair, result) in results {
        switch result {
        case .success(let output): outputs.append("[\(pair.name)] \(output)")
        case .failure(let error):
            if (error as NSError).code == 130 { stopped = true }
            else { errors.append(error.localizedDescription) }
        }
    }
    if !errors.isEmpty {
        throw NSError(domain: appID, code: 8, userInfo: [NSLocalizedDescriptionKey: "\(results.count - errors.count)/\(results.count) 组完成；\(errors.joined(separator: "；"))"])
    }
    if stopped { throw syncStoppedError() }
    return outputs.joined(separator: "\n")
}

/// Runs each selected pair with --dry-run --plan-json. Nothing in either folder
/// or in the merge state is written; only the sync log records the preview.
func previewSync(_ config: SyncConfig, pairID: UUID? = nil,
                 progress: ((UUID, String) -> Void)? = nil) throws -> SyncPreview {
    let snapshot = try runPairs(config, pairID: pairID, direction: nil,
                                dryRun: true, plan: true, progress: progress)
    let pairs = snapshot.results.map { pair, result in
        let direction = SyncDirection(rawValue: pair.scheduledDirection) ?? .upload
        switch result {
        case .success(let output):
            let plan = parseSyncPlan(output)
            return PairPreview(pairID: pair.id, pairName: pair.name, direction: direction.rawValue,
                               plan: plan, error: plan == nil ? strippingSyncPlan(output) : nil)
        case .failure(let error):
            return PairPreview(pairID: pair.id, pairName: pair.name, direction: direction.rawValue,
                               plan: nil, error: uiError(error, language: config.language))
        }
    }
    return SyncPreview(scope: pairID, createdAt: Date(), pairs: pairs, config: snapshot.config)
}

func schedulePropertyList(_ config: SyncConfig, binary: String) -> [String: Any] {
    var plist: [String: Any] = [
        "Label": appID, "ProgramArguments": [binary, "--sync"], "RunAtLoad": false,
        "AssociatedBundleIdentifiers": [appID],
        "StandardOutPath": supportDirectory + "/launchd.out.log",
        "StandardErrorPath": supportDirectory + "/launchd.err.log"
    ]
    if config.scheduleMode == "daily" {
        plist["StartCalendarInterval"] = ["Hour": min(23, max(0, config.dailyHour)),
                                         "Minute": min(59, max(0, config.dailyMinute))]
    } else { plist["StartInterval"] = config.boundedIntervalHours * 3600 }
    return plist
}

func scheduleNeedsIdentityMigration(_ plist: [String: Any], binary: String) -> Bool {
    let identifiers = plist["AssociatedBundleIdentifiers"] as? [String]
        ?? (plist["AssociatedBundleIdentifiers"] as? String).map { [$0] } ?? []
    return (plist["ProgramArguments"] as? [String])?.first != binary || !identifiers.contains(appID)
}

func installSchedule(_ config: SyncConfig) throws {
    guard !pathSyncUIPreview else { return }
    try fm.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
    let binary = Bundle.main.executablePath ?? CommandLine.arguments[0]
    let domain = "gui/\(getuid())"
    let old = Process()
    old.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    old.arguments = ["bootout", domain, agentPath]
    old.standardOutput = Pipe()
    old.standardError = Pipe()
    try? old.run()
    old.waitUntilExit()
    if !config.enabled {
        try? fm.removeItem(atPath: agentPath)
        return
    }
    let plist = schedulePropertyList(config, binary: binary)
    let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try plistData.write(to: URL(fileURLWithPath: agentPath), options: .atomic)
    let start = Process()
    start.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    start.arguments = ["bootstrap", domain, agentPath]
    let errors = Pipe()
    start.standardError = errors
    try start.run()
    let errorData = errors.fileHandleForReading.readDataToEndOfFile()
    start.waitUntilExit()
    guard start.terminationStatus == 0 else {
        throw NSError(domain: appID, code: Int(start.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "定时任务安装失败：\(String(decoding: errorData, as: UTF8.self))"])
    }
}

/// Adds up the key=value summary lines that every pair prints at the end of a run.
func summedCounts(_ output: String) -> [String: Int] {
    var total: [String: Int] = [:]
    for line in output.split(separator: "\n") where line.contains("uploaded=") {
        for word in line.split(separator: " ") {
            let parts = word.split(separator: "=", maxSplits: 1)
            if parts.count == 2, let value = Int(parts[1]) {
                total[String(parts[0].split(separator: "]").last ?? parts[0]).trimmingCharacters(in: .whitespaces), default: 0] += value
            }
        }
    }
    return total
}
