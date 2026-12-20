import AppKit
import SwiftUI

extension SyncModel {
    func t(_ key: String) -> String { uiText(key, language: config.language) }

    var displayLocale: Locale { Locale(identifier: usesEnglish(config.language) ? "en" : "zh-Hans") }

    func displayName(_ pair: SyncPair) -> String {
        pair.name.isEmpty ? t("unnamed") : pair.name
    }

    func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = displayLocale
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = Calendar.current.isDateInToday(date) ? .none : .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    var scheduleSummary: String {
        if config.scheduleMode == "daily" {
            return "\(t("scheduleSummaryDaily")) \(String(format: "%02d:%02d", config.dailyHour, config.dailyMinute))"
        }
        return "\(t("scheduleSummaryInterval")) \(config.intervalHours) \(t("hours"))"
    }

    /// Next run of the saved schedule, or why there is none.
    var nextRunValue: String {
        if pathSyncUIPreview { return t("previewManualSync") }
        guard savedConfig.enabled else { return t("scheduleOff") }
        guard savedConfig.scheduleMode == "daily" else { return scheduleSummary }
        var parts = DateComponents()
        parts.hour = savedConfig.dailyHour
        parts.minute = savedConfig.dailyMinute
        guard let next = Calendar.current.nextDate(after: Date(), matching: parts, matchingPolicy: .nextTime) else {
            return scheduleSummary
        }
        let formatter = DateFormatter()
        formatter.locale = displayLocale
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: next)
    }

    var enabledPairCount: Int { config.pairs.filter(\.enabled).count }

    var appDisplayName: String { t(pathSyncUIPreview ? "previewAppName" : "appName") }
    var lastSyncValue: String { lastSyncDate.map(shortDate) ?? t("never") }
    var canRunAll: Bool { canRun && hasEnabledPairs }

    var syncStatusNote: String? {
        if isSyncActive { return statusDetail }
        if hasUnsavedChanges { return t("menubarSaveHint") }
        if let issue = menuBarIssueSummary { return issue }
        if hasPendingDownloads {
            let count = savedConfig.pairs.filter(\.enabled).reduce(0) {
                $0 + (lastRecord(for: $1)?.counts["pending_download"] ?? lastRecord(for: $1)?.counts["online_only"] ?? 0)
            }
            return config.language == "en"
                ? "\(count) files are waiting for OneDrive. Other files were processed; local sync resumes automatically after downloading finishes."
                : "\(count) 个文件等待 OneDrive 下载；其他文件已处理，下载完成后会自动继续同步到本地。"
        }
        return nil
    }

    var syncStatusSymbol: String {
        if statusKey == "error" { return "xmark.octagon.fill" }
        if conflictCount > 0 || menuBarState == .attention { return "exclamationmark.triangle.fill" }
        if !hasEnabledPairs { return "folder.badge.plus" }
        if hasPendingDownloads { return "hourglass" }
        return "checkmark.circle.fill"
    }

    var syncStatusColor: Color {
        if isSyncActive { return .accentColor }
        if statusKey == "error" { return .red }
        if conflictCount > 0 || menuBarState == .attention { return .orange }
        return !hasEnabledPairs || hasPendingDownloads ? .secondary : .green
    }

    var hasPendingDownloads: Bool {
        savedConfig.pairs.contains { $0.enabled && lastRecord(for: $0)?.awaitingDownloadOnly == true }
    }

    var statusHeadline: String {
        if stoppingSync { return t("stoppingSync") }
        if isSyncActive && syncProgress?.pairs.contains(where: { $0.state == .active && $0.stage == .cloudIndex && $0.retryAttempt != nil }) == true {
            return usesEnglish(config.language) ? "Retrying OneDrive…" : "正在重试 OneDrive…"
        }
        if isSyncActive { return t(statusKey == "previewing" ? "previewing" : "syncing") }
        if conflictCount > 0 { return String(format: t("conflictCountShort"), conflictCount) }
        if !hasEnabledPairs { return t("menubarNoPairs") }
        if menuBarState == .attention { return t("menubarStateAttention") }
        if hasPendingDownloads { return config.language == "en" ? "Waiting for OneDrive download" : "等待 OneDrive 下载" }
        if savedConfig.pairs.contains(where: { $0.enabled && lastRecord(for: $0)?.stopped == true }) {
            return config.language == "en" ? "Sync stopped" : "同步已停止"
        }
        if savedConfig.pairs.filter(\.enabled).allSatisfy({ syncStatusResult(lastRecord(for: $0)) == "ok" }) {
            return usesEnglish(config.language) ? "All enabled folders synced" : "所有已启用文件夹均已同步"
        }
        return t("statusReady")
    }

    func isPairSyncActive(_ pair: SyncPair) -> Bool {
        guard isSyncActive else { return false }
        if let progress = progressForPair(pair) { return progress.state == .active }
        if syncingPairIDs.contains(pair.id) { return true }
        guard let record = lastRecord(for: pair) else { return false }
        return record.finishedAt == nil
    }

    func progressForPair(_ pair: SyncPair) -> SyncPairProgress? {
        guard isSyncActive else { return nil }
        return syncProgress?.pairs.first { $0.id == pair.id }
    }

    func pairStatus(_ pair: SyncPair) -> (text: String, color: Color) {
        if !pair.enabled { return (t("disabled"), .secondary) }
        if pair.localPath.isEmpty || pair.cloudPath.isEmpty { return (t("pairNotConfigured"), .secondary) }
        if isPairSyncActive(pair) {
            return (t(statusKey == "previewing" ? "previewing" : "pairSyncing"), .accentColor)
        }
        if let count = conflictsByPair[pair.id]?.count, count > 0 {
            return (String(format: t("pairConflictsShort"), count), .orange)
        }
        if let record = lastRecord(for: pair) {
            if record.awaitingDownloadOnly { return (config.language == "en" ? "Waiting for OneDrive" : "等待 OneDrive 下载", .secondary) }
            if record.incompleteOrFailed { return (t("pairLastFailed"), .red) }
            if record.needsAttention { return (t("pairNeedsAttention"), .orange) }
            if record.stopped { return (config.language == "en" ? "Stopped" : "已停止", .secondary) }
        }
        guard lastRecord(for: pair) != nil else { return (t("never"), .secondary) }
        return (t("pairSynced"), .green)
    }

    var menuBarIssueSummary: String? {
        guard menuBarState == .attention else { return nil }
        if statusKey == "error" { return statusDetail ?? t("error") }
        if let historyError { return historyError }
        if hasBackgroundDownloadIssues {
            return config.language == "en"
                ? "Some OneDrive downloads could not finish. Sync again to retry; completed files are kept."
                : "部分 OneDrive 下载暂未成功；再次同步可重试，已完成的文件会保留。"
        }
        if conflictCount > 0 { return String(format: t("conflictCountShort"), conflictCount) }
        let affected = savedConfig.pairs.filter { $0.enabled && lastRecord(for: $0)?.needsAttention == true }
        guard !affected.isEmpty else { return nil }
        let names = affected.map(\.name).joined(separator: config.language == "en" ? ", " : "、")
        let failed = affected.contains { lastRecord(for: $0)?.incompleteOrFailed == true }
        return names + (config.language == "en" ? (failed ? ": last sync incomplete" : ": needs attention") : (failed ? "：上次同步未完成" : "：有待处理事项"))
    }

    /// "已同步 · 16:05" for menu rows, "双向合并 · 上次同步 16:05" for cards.
    func pairDetail(_ pair: SyncPair) -> String {
        if isPairSyncActive(pair) { return pairProgress[pair.id] ?? t("pairSyncing") }
        let status = pairStatus(pair).text
        guard pair.enabled, let date = lastSync(for: pair) else { return status }
        return "\(status) · \(shortDate(date))"
    }

    func pairFootnote(_ pair: SyncPair) -> String {
        if isPairSyncActive(pair) { return pairProgress[pair.id] ?? t("pairSyncing") }
        let direction = t(pair.scheduledDirection)
        guard let date = lastSync(for: pair) else { return "\(direction) · \(t("lastSync")) \(t("never"))" }
        return "\(direction) · \(t("lastSync")) \(shortDate(date))"
    }

    var canRun: Bool { !isSyncActive && !hasUnsavedChanges }

    func canRun(_ pair: SyncPair) -> Bool {
        canRun && !pair.localPath.isEmpty && !pair.cloudPath.isEmpty
    }

    var resultBanner: String? {
        guard let counts = lastRunCounts, statusKey == "doneAll" || statusKey == "donePair" else { return nil }
        var parts = [("uploaded", "countUploaded"), ("downloaded", "countDownloaded"),
                     ("deleted", "countDeleted"), ("kept_both", "countKeptBoth"), ("failed", "countFailed")]
            .compactMap { key, text in counts[key, default: 0] > 0 ? String(format: t(text), counts[key]!) : nil }
        if counts["pending_download", default: 0] > 0 {
            parts.append(config.language == "en" ? "\(counts["pending_download"]!) waiting for OneDrive" : "\(counts["pending_download"]!) 个文件等待 OneDrive 下载")
        }
        if parts.isEmpty { return t("resultNoChanges") }
        return String(format: t("resultBanner"), parts.joined(separator: usesEnglish(config.language) ? ", " : "，"))
    }

    /// Every pending conflict, grouped by folder pair in sidebar order.
    var allConflicts: [(pair: SyncPair, conflict: PendingConflict)] {
        config.pairs.flatMap { pair in (conflictsByPair[pair.id] ?? []).map { (pair, $0) } }
    }

    func canDiff(_ conflict: PendingConflict) -> Bool {
        !conflict.isTree && !conflict.localMissing && !conflict.cloudMissing
            && diffableExtensions.contains((conflict.name as NSString).pathExtension.lowercased())
    }

    /// Compares the main file with the preserved copy, or the local with the cloud version.
    func showDiff(_ conflict: PendingConflict, in pair: SyncPair) {
        let left = URL(fileURLWithPath: pair.localPath).appendingPathComponent(conflict.name)
        let right = conflict.sidecar.map { URL(fileURLWithPath: pair.localPath).appendingPathComponent($0) }
            ?? URL(fileURLWithPath: pair.cloudPath).appendingPathComponent(conflict.name)
        let leftTitle = conflict.sidecar == nil ? t("historyCurrentLocal") : t("viewMainFile")
        let rightTitle = conflict.sidecar ?? t("historyCurrentCloud")
        let language = config.language
        DispatchQueue.global(qos: .userInitiated).async {
            let result = makeLatexDiff(left: left, right: right, leftTitle: leftTitle,
                                       rightTitle: rightTitle, language: language)
            DispatchQueue.main.async { self.diffResult = result }
        }
    }
}
