import SwiftUI
import AppKit

extension ContentView {
    var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                overviewHeader
                if let result = model.resultBanner, !model.hasActionableIssues {
                    Label(result, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
                if let release = model.availableRelease { updateBanner(release) }
                HStack {
                    Text(t("syncPairs")).font(.title3.bold())
                    Spacer()
                    Button { model.page = "history" } label: {
                        Label(t("history"), systemImage: "clock.arrow.circlepath")
                    }.buttonStyle(.link)
                }
                if model.config.pairs.isEmpty {
                    Text(t("empty")).foregroundStyle(.secondary)
                }
                LazyVStack(spacing: 0) {
                    ForEach(model.config.pairs) { pair in
                        Divider()
                        folderSummary(pair)
                    }
                }
            }.padding(24)
        }
    }

    private func folderSummary(_ pair: SyncPair) -> some View {
        let state = model.pairStatus(pair)
        return HStack(spacing: 14) {
            Image(systemName: "folder.fill").font(.title).foregroundStyle(pair.enabled ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Button { openPair(pair) } label: {
                    Text(model.displayName(pair)).font(.headline).lineLimit(1)
                }.buttonStyle(.plain)
                Text(model.pairFootnote(pair)).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                Text(abbreviatedPath(pair.localPath)).lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary)
                    .help(pair.localPath + "\n" + pair.cloudPath)
                if model.isPairSyncActive(pair) {
                    SyncPairProgressView(progress: model.progressForPair(pair), language: model.config.language,
                                         fallback: model.pairProgress[pair.id])
                }
            }
            Spacer(minLength: 4)
            Label(state.text, systemImage: "circle.fill").labelStyle(StatusDotLabelStyle(color: state.color))
                .foregroundStyle(state.color).font(.callout)
            Menu {
                Button(t("editPair")) { openPair(pair) }
                Button(t("previewPair")) { model.previewNow(pairID: pair.id) }.disabled(!model.canRun(pair))
                Button(t("syncPairNow")) { model.syncNow(pairID: pair.id) }.disabled(!model.canRun(pair))
                Divider()
                Button(t("local")) { NSWorkspace.shared.open(URL(fileURLWithPath: pair.localPath)) }
                    .disabled(pair.localPath.isEmpty)
                Button(t("cloud")) { NSWorkspace.shared.open(URL(fileURLWithPath: pair.cloudPath)) }
                    .disabled(pair.cloudPath.isEmpty)
            } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(model.displayName(pair))
        }.padding(.vertical, 13)
    }

    var transferPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if model.isSyncActive {
                    SyncRunProgressView(snapshot: model.syncProgress, language: model.config.language)
                    ForEach(model.config.pairs.filter { model.isPairSyncActive($0) }) { pair in
                        Text(model.displayName(pair)).font(.headline)
                        SyncPairProgressView(progress: model.progressForPair(pair), language: model.config.language,
                                             fallback: model.pairProgress[pair.id])
                    }
                } else {
                    Label(model.hasBackgroundDownloads ? (en ? "OneDrive downloads" : "OneDrive 后台下载") :
                            (en ? "No active transfers" : "当前没有传输任务"), systemImage: "arrow.up.arrow.down")
                        .font(.title2.weight(.semibold))
                }
                HStack {
                    SyncSummaryMetric(title: en ? "Queued" : "排队中", value: "\(model.downloadQueue.queued)", symbol: "clock")
                    SyncSummaryMetric(title: en ? "Downloading" : "下载中", value: "\(model.downloadQueue.downloading)", symbol: "arrow.down.circle")
                    SyncSummaryMetric(title: en ? "Resuming" : "恢复中", value: "\(model.downloadQueue.resuming ?? 0)", symbol: "arrow.clockwise")
                    SyncSummaryMetric(title: en ? "Failed" : "失败", value: "\(model.downloadQueue.failed)", symbol: "exclamationmark.triangle")
                }.monospacedDigit()
                if model.hasBackgroundDownloads && !model.isSyncActive {
                    Button(en ? "Stop downloads" : "停止后台下载") { model.stopBackgroundDownloads() }
                }
                ForEach(Array(model.downloadQueue.errors.enumerated()), id: \.offset) { _, error in
                    Text(error).foregroundStyle(.orange).textSelection(.enabled)
                }
                Divider()
                Text(t("syncDetails")).font(.headline)
                SyncDetailsView(model: model)
            }.padding(24)
        }
    }

    var issuesPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !model.hasActionableIssues {
                    Label(en ? "Nothing needs your attention" : "没有待处理事项", systemImage: "checkmark.circle.fill")
                        .font(.title2).foregroundStyle(.green)
                }
                if let error = model.historyError { Text(error).textSelection(.enabled) }
                if model.statusKey == "error", let error = model.statusDetail {
                    if model.affectedPairs.isEmpty {
                        Text(error).textSelection(.enabled)
                    } else {
                        DisclosureGroup(en ? "Last error" : "最近一次错误") {
                            Text(error).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if model.hasActionableIssues && !oneDriveIsRunning() {
                    launchDriveButton
                }
                if model.hasBackgroundDownloadIssues {
                    Button(t("tasks")) { model.page = "tasks" }
                }
                if !model.affectedPairs.isEmpty {
                    SyncDetailsView(model: model, issuesOnly: true)
                }
                if model.conflictCount > 0 { pendingSection }
                Button(t("refreshHistory")) { model.refreshState() }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
        }
    }

    func historyPage(_ records: [SyncHistoryRecord], pair: SyncPair? = nil, backups: Bool = false) -> some View {
        HistoryPage(records: records, pairs: pair.map { [$0] } ?? model.config.pairs,
                    language: model.config.language, backupConfig: model.savedConfig,
                    error: model.historyError, refresh: model.refreshHistory,
                    restore: { pair, id in model.restoreBackup(pair: pair, id: id) },
                    canRestore: !model.hasUnsavedChanges && !model.isSyncActive, backupsOnly: backups)
    }

    var backupPage: some View {
        historyPage(model.history.filter { !$0.isPreview && $0.events.contains { $0.kind == "BACKUP" } }, backups: true)
    }

    var storagePage: some View {
        Form {
            Section {
                ForEach(model.config.pairs) { pair in
                    LabeledContent(model.displayName(pair)) {
                        Button(en ? "Analyze storage…" : "分析占用…") { storagePair = pair }
                            .disabled(!model.canRun(pair))
                    }
                }
            } footer: { Text(en ? "Select a folder to inspect local and OneDrive usage." : "按文件夹查看本地与 OneDrive 占用，并管理仅云端目录。") }
            Section { backupLocationRows } header: { Text(t("backups")) }
        }.formStyle(.grouped).onAppear { model.refreshLocalBackupSize() }
    }

    var rulesPage: some View {
        Form {
            oneDriveRulesSection
            ForEach(model.config.pairs) { pair in
                Section(model.displayName(pair)) {
                    LabeledContent(t("sharedRuleCount"), value: "\(pair.excludePatterns.count)")
                    ForEach(Array(pair.excludePatterns.enumerated()), id: \.offset) { _, rule in
                        Text(rule).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                    Button(t("cloudTab")) { openPair(pair); pairTab = "cloudTab" }
                }
            }
        }.formStyle(.grouped)
    }

    private var launchDriveButton: some View {
        Button(en ? "Launch OneDrive" : "启动 OneDrive") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.microsoft.OneDrive") {
                        NSWorkspace.shared.open(url)
                    }
                }
    }

    var diagnosticsSection: some View {
        Section {
            LabeledContent("OneDrive", value: oneDriveIsRunning() ? (en ? "Running" : "运行中") : (en ? "Not running" : "未运行"))
            if !oneDriveIsRunning() {
                launchDriveButton
            }
            Button(en ? "Reveal sync log" : "显示同步日志") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
            }
            Button(en ? "Reveal configuration" : "显示配置文件") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: defaultConfigPath)])
            }
        } header: { Text(t("diagnostics")) }
    }
}
