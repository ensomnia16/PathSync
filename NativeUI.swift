import AppKit
import SwiftUI

func directionIcon(_ direction: String) -> String {
    switch direction {
    case "upload": return "icloud.and.arrow.up"
    case "download": return "icloud.and.arrow.down"
    default: return "arrow.left.arrow.right"
    }
}

func abbreviatedPath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
}

let diffableExtensions: Set<String> = [
    "tex", "bib", "sty", "cls", "bst", "md", "markdown", "txt", "rtf", "csv", "tsv", "json", "yaml", "yml",
    "toml", "ini", "cfg", "py", "r", "m", "jl", "swift", "c", "h", "cpp", "hpp", "js", "ts", "html", "css",
    "sh", "zsh", "xml", "svg", "ipynb"
]

struct StatusBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .lineLimit(1)
    }
}

struct SyncSummaryMetric: View {
    let title: String
    let value: String
    let symbol: String

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: symbol)
                .font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.callout.weight(.semibold))
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }
}

struct SyncStatusGlyph: View {
    @ObservedObject var model: SyncModel

    var body: some View {
        Group {
            if model.isSyncActive {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: model.syncStatusSymbol)
                    .foregroundStyle(model.syncStatusColor)
            }
        }
        .accessibilityHidden(true)
    }
}

struct ContentView: View {
    @ObservedObject var model: SyncModel
    @Environment(\.openWindow) private var openWindow
    @UIState var pairTab = "overview"
    @UIState var preference = "general"
    @UIState var storagePair: SyncPair?
    var en: Bool { usesEnglish(model.config.language) }

    func t(_ key: String) -> String { model.t(key) }

    private var selectedRoute: Binding<String?> {
        Binding(get: {
            if model.page == "pair", let id = model.selectedID { return "pair:\(id.uuidString)" }
            return model.page == "about" ? "settings" : model.page
        }, set: { route in
            guard let route else { return }
            if route.hasPrefix("pair:"), let id = UUID(uuidString: String(route.dropFirst(5))) {
                model.selectedID = id
                pairTab = "overview"
                model.page = "pair"
            } else {
                model.page = route
            }
        })
    }

    private var pageTitle: String {
        switch model.page {
        case "history", "tasks", "issues", "storage", "rules", "backups": return t(model.page)
        case "settings", "about": return t("settings")
        case "pair": return model.selectedPair.map { model.displayName($0) } ?? t("folders")
        default: return t("overview")
        }
    }

    func openPair(_ pair: SyncPair) {
        pairTab = "overview"
        model.selectedID = pair.id
        model.page = "pair"
    }

    // MARK: - Layout

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
                .navigationTitle(pageTitle)
                .toolbar { toolbarContent }
        }
        .frame(minWidth: 860, minHeight: 580)
        .environment(\.locale, model.config.language == "system" ? .current : Locale(identifier: model.config.language))
        .confirmationDialog(String(format: t("removeConfirm"), model.selectedPair.map { model.displayName($0) } ?? ""),
                            isPresented: $model.confirmingRemoval) {
            Button(t("removeFolder"), role: .destructive) { model.removeSelected() }
        } message: {
            Text(t("removeConfirmHint"))
        }
        .background {
            // Separate anchors so the preview and diff sheets never replace each other.
            Color.clear.sheet(item: $model.preview) { preview in
                SyncPreviewSheet(model: model, preview: preview)
            }
            Color.clear.sheet(item: $model.diffResult) { result in
                LatexDiffSheet(result: result, language: model.config.language)
            }
        }
        .onChange(of: model.page) { route in
            if route == "about" { preference = "updatesAbout" }
        }
        .sheet(item: $storagePair) { pair in
            StorageAnalysisView(model: model, pairID: pair.id)
        }
        .onAppear {
            let action = openWindow
            URLCommandRouter.openMainWindow = {
                NSApp.setActivationPolicy(.regular)
                action(id: "main")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshState()
        }
    }

    private var sidebar: some View {
        List(selection: selectedRoute) {
            Label(t("overview"), systemImage: "square.grid.2x2")
                .tag("overview")
            Label(t("tasks"), systemImage: "arrow.up.arrow.down").tag("tasks")
                .badge(model.downloadQueue.queued + model.downloadQueue.downloading)
            Label(t("issues"), systemImage: "exclamationmark.triangle").tag("issues")
                .badge(model.hasActionableIssues ? max(1, model.affectedPairs.count) : 0)
            Section(t("folders")) {
                ForEach(model.config.pairs) { pair in
                    Label {
                        Text(model.displayName(pair))
                            .foregroundStyle(pair.enabled ? Color.primary : Color.secondary)
                    } icon: {
                        Image(systemName: directionIcon(pair.scheduledDirection))
                            .foregroundStyle(model.pairStatus(pair).color)
                    }
                    .badge(model.conflictsByPair[pair.id]?.count ?? 0)
                    .tag("pair:\(pair.id.uuidString)")
                    .help(model.pairStatus(pair).text)
                    .contextMenu {
                        Button(t("previewPair")) { model.previewNow(pairID: pair.id) }
                            .disabled(!model.canRun(pair))
                        Button(t("syncPairNow")) { model.syncNow(pairID: pair.id) }
                            .disabled(!model.canRun(pair))
                        Divider()
                        Button(t("removeFolder") + "…") {
                            openPair(pair)
                            model.confirmingRemoval = true
                        }
                    }
                }
            }
            Section(t("manage")) {
                Label(t("history"), systemImage: "clock.arrow.circlepath").tag("history")
                Label(t("backups"), systemImage: "externaldrive.badge.timemachine").tag("backups")
                Label(t("storage"), systemImage: "internaldrive").tag("storage")
                Label(t("rules"), systemImage: "line.3.horizontal.decrease.circle").tag("rules")
            }
            Section {
                Label(t("settings"), systemImage: "gearshape").tag("settings")
                    .badge(model.availableRelease == nil ? nil : Text(t("updateBadge")))
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Button { model.addPair() } label: {
                    Label(t("addFolder"), systemImage: "plus")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("n", modifiers: .command)
                Label("\(t("nextSync"))：\(model.nextRunValue)", systemImage: "calendar")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if model.isSyncActive { StopSyncButton(model: model) }
            else if model.page == "pair", let pair = model.selectedPair {
                Button { model.previewNow(pairID: pair.id) } label: {
                    Label(t("previewPair"), systemImage: "eye")
                }
                .help(t("previewHint"))
                .disabled(!model.canRun(pair))
                Button { model.syncNow(pairID: pair.id) } label: {
                    Label(t("syncPairNow"), systemImage: "arrow.triangle.2.circlepath")
                }
                .help(t("syncPairHint"))
                .disabled(!model.canRun(pair))
            } else if ["tasks", "issues"].contains(model.page) {
                Button { model.previewNow() } label: {
                    Label(t("previewAll"), systemImage: "eye")
                }
                .help(t("previewHint"))
                .disabled(!model.canRun || !model.hasEnabledPairs)
                Button { model.syncNow(all: true) } label: {
                    Label(t("syncAllNow"), systemImage: "arrow.triangle.2.circlepath")
                }
                .help(t("syncAllHint"))
                .disabled(!model.canRun || !model.hasEnabledPairs)
            }
            if model.hasUnsavedChanges {
                Button { model.save() } label: {
                    Label(t("save"), systemImage: "checkmark.circle")
                }
                .help(model.hasUnsavedChanges ? t("unsaved") : t("save"))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.isSyncActive)
            }
        }
    }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case "settings", "about":
            settingsForm
        case "history":
            historyPage(model.history)
        case "tasks": transferPage
        case "issues": issuesPage
        case "backups": backupPage
        case "storage": storagePage
        case "rules": rulesPage
        case "pair":
            if let index = model.selectedIndex {
                pairPage(index)
            } else {
                emptyState
            }
        default:
            overview
        }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            page.frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.hasUnsavedChanges || model.isSyncActive || (model.statusKey != "ready" && model.statusKey != "error" && model.statusKey != "conflictsPending") {
                Divider()
                statusBar
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.badge.plus").font(.system(size: 40))
            Text(t("empty"))
            Button(t("addFolder")) { model.addPair() }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if model.isSyncActive { ProgressView().controlSize(.small) }
            else if model.statusKey == "error" {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            } else if model.conflictCount > 0 {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else { Image(systemName: "checkmark.circle").foregroundStyle(.secondary) }
            Text(model.isSyncActive ? (model.busy ? (model.statusDetail ?? t(model.statusKey)) : t("syncing")) : (model.statusDetail ?? t(model.statusKey)))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(model.statusDetail ?? t(model.statusKey))
            Spacer()
            if model.hasUnsavedChanges {
                Circle().fill(.orange).frame(width: 6, height: 6)
                Text(t("unsaved"))

            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .frame(height: 34)
    }

    // MARK: - Overview

    var overviewHeader: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 13) {
                SyncStatusGlyph(model: model)
                    .font(.title2)
                    .frame(width: 42, height: 42)
                    .background(model.syncStatusColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text(t("syncStatus")).font(.caption).foregroundStyle(.secondary)
                    Text(model.statusHeadline).font(.title2.weight(.semibold))
                }
                Spacer(minLength: 8)
                if model.isSyncActive {
                    Button(t("tasks")) { model.page = "tasks" }
                } else {
                    HStack {
                        Button { model.previewNow() } label: { Label(t("previewAll"), systemImage: "eye") }
                        Button { model.syncNow(all: true) } label: {
                            Label(t("syncNow"), systemImage: "arrow.triangle.2.circlepath")
                        }.buttonStyle(.borderedProminent)
                    }.controlSize(.large).disabled(!model.canRunAll)
                }
            }
            if model.hasActionableIssues {
                Button { model.page = "issues" } label: {
                    Label(t("issues"), systemImage: "chevron.right.circle")
                }.buttonStyle(.link)
            } else if model.hasPendingDownloads {
                Button(t("tasks")) { model.page = "tasks" }.buttonStyle(.link)
            }
            if !model.hasActionableIssues, let note = model.syncStatusNote {
                Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(3).help(note)
            }
            if model.isSyncActive {
                SyncRunProgressView(snapshot: model.syncProgress, language: model.config.language)
            } else {
                Divider()
                HStack(alignment: .top, spacing: 12) {
                    SyncSummaryMetric(title: t("lastSync"), value: model.lastSyncValue, symbol: "clock")
                    SyncSummaryMetric(title: t("nextSync"), value: model.nextRunValue, symbol: "calendar")
                    SyncSummaryMetric(title: t("folders"), value: String(format: t("enabledCount"), model.enabledPairCount),
                                      symbol: "folder")
                }
            }
            if pathSyncUIPreview {
                Text(t("previewDemoHint")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(model.syncStatusColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    func updateBanner(_ release: AppRelease) -> some View {
        GroupBox {
            HStack(spacing: 14) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(format: t("updateAvailable"), release.version)).font(.headline)
                    Text(t(release.signatureURL == nil ? "updateManualHint" : "updateInstallHint"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Button(t("updateDetails")) { model.page = "about" }
                if release.signatureURL != nil {
                    Button(t("updateInstall")) { model.installAvailableUpdate() }
                        .disabled(model.busy || model.hasUnsavedChanges || model.updateInstallBusy)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(t("updateDownload")) { NSWorkspace.shared.open(release.downloadURL ?? release.pageURL) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(4)
        }
    }

    var pendingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(t("pendingTitle")).font(.headline)
                Spacer()
                Button { model.refreshConflicts() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(t("refreshConflicts"))
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 0) {
                    let conflicts = model.allConflicts
                    if conflicts.isEmpty {
                        Label(t("noPending"), systemImage: "checkmark.seal")
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                    ForEach(Array(conflicts.enumerated()), id: \.offset) { index, item in
                        if index > 0 { Divider() }
                        ConflictRow(model: model, pair: item.pair, conflict: item.conflict, compact: false)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.allConflicts.contains(where: { $0.conflict.isReview }) {
                Text(t("conflictHint")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

}

struct StatusDotLabelStyle: LabelStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
                .font(.system(size: 7))
                .foregroundStyle(color)
            configuration.title
        }
    }
}
typealias UIState<Value> = SwiftUI.State<Value>
