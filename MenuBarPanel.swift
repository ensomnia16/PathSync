import AppKit
import SwiftUI

struct MenuBarPanel: View {
    @ObservedObject var model: SyncModel
    var closeMenuBar: () -> Void = {}

    func t(_ key: String) -> String { model.t(key) }

    private func showWindow(_ page: String, pair: SyncPair? = nil) {
        if let pair { model.selectedID = pair.id }
        model.page = page
        closeMenuBar()
        NSApp.setActivationPolicy(.regular)
        URLCommandRouter.openMainWindow?()
        NSApp.activate(ignoringOtherApps: true)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 32, height: 32)
                .accessibilityHidden(true)
            Text(model.appDisplayName).font(.headline)
            Spacer()
            Button { showWindow("settings") } label: {
                Image(systemName: "gearshape").frame(width: 26, height: 25)
            }
            .buttonStyle(.borderless).help(t("settings")).accessibilityLabel(t("settings"))
        }
    }

    private var syncStatus: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                SyncStatusGlyph(model: model)
                    .font(.body.weight(.semibold)).frame(width: 18)
                Text(model.statusHeadline).font(.headline)
            }
            if !model.hasActionableIssues, let note = model.syncStatusNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).help(note)
            }
            if model.isSyncActive {
                SyncRunProgressView(snapshot: model.syncProgress, language: model.config.language)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    SyncSummaryMetric(title: t("lastSync"), value: model.lastSyncValue, symbol: "clock")
                    SyncSummaryMetric(title: t("nextSync"), value: model.nextRunValue, symbol: "calendar")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }

    private var actions: some View {
        HStack(spacing: 8) {
            if model.isSyncActive {
                Button(role: .destructive) { model.stopSync() } label: {
                    Label(t(model.stoppingSync ? "stoppingSync" : "stopSync"), systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canStopSync || model.stoppingSync)
            } else {
                Button {
                    showWindow("overview")
                    model.previewNow()
                } label: {
                    Label(t("previewAll"), systemImage: "eye")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { model.syncNow(all: true) } label: {
                    Label(t("syncNow"), systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.large)
        .disabled(!model.isSyncActive && !model.canRunAll)
    }

    private func pairRow(_ pair: SyncPair) -> some View {
        let status = model.pairStatus(pair)
        return Button { showWindow("pair", pair: pair) } label: {
            HStack(spacing: 9) {
                Image(systemName: pair.enabled ? "folder.fill" : "folder")
                    .font(.system(size: 15))
                    .foregroundStyle(pair.enabled ? Color.accentColor : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.displayName(pair)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Text(model.progressForPair(pair)?.label(language: model.config.language) ?? t(pair.scheduledDirection))
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    if model.isPairSyncActive(pair) {
                        if let value = model.progressForPair(pair)?.fraction {
                            ProgressView(value: value).progressViewStyle(.linear).frame(width: 100)
                        } else {
                            ProgressView().progressViewStyle(.linear).frame(width: 100)
                        }
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(status.text).font(.system(size: 10, weight: .medium)).foregroundStyle(status.color)
                    if pair.enabled, let date = model.lastSync(for: pair) {
                        Text(model.shortDate(date)).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).frame(height: 53)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .accessibilityLabel(model.displayName(pair) + ", " + status.text)
    }

    private var folders: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(t("folders")).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(String(format: t("enabledCount"), model.enabledPairCount))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if model.config.pairs.isEmpty {
                Text(t("menubarNoPairs")).font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.config.pairs) { pair in
                            pairRow(pair)
                            if pair.id != model.config.pairs.last?.id { Divider().padding(.leading, 49) }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: CGFloat(min(model.config.pairs.count, 5)) * 54 - 1)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.65),
                            in: RoundedRectangle(cornerRadius: 11))
                .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(0.06)))
            }
        }
    }

    @ViewBuilder private var notice: some View {
        if model.hasBackgroundDownloads && !model.isSyncActive {
            Button { model.stopBackgroundDownloads() } label: {
                Label(model.config.language == "en" ? "Stop download requests" : "停止下载请求", systemImage: "stop.circle")
            }.buttonStyle(.link).font(.caption)
        }
        if model.hasActionableIssues {
            Button { showWindow("issues") } label: {
                Label(t("issues"), systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.link).font(.caption)
        } else if let result = model.resultBanner {
            Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { showWindow("overview") } label: {
                Label(t("openMainWindow"), systemImage: "macwindow")
            }
            Spacer(minLength: 0)
            Button { showWindow("tasks") } label: {
                Image(systemName: "arrow.up.arrow.down")
            }.help(t("tasks")).accessibilityLabel(t("tasks"))
            Button { showWindow("history") } label: {
                Image(systemName: "clock.arrow.circlepath")
            }.help(t("history")).accessibilityLabel(t("history"))
            Button { NSApp.terminate(nil) } label: {
                Image(systemName: "power")
            }.help(t("menubarQuit")).accessibilityLabel(t("menubarQuit"))
                .keyboardShortcut("q")
        }
        .font(.system(size: 11)).buttonStyle(.borderless).foregroundStyle(.secondary)
    }

    static let width: CGFloat = 372

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            syncStatus
            actions
            notice
            folders
            if let release = model.availableRelease {
                Button(String(format: t("menubarUpdate"), release.version)) { showWindow("about") }
                    .buttonStyle(.link).font(.caption)
            }
            Divider()
            footer
        }
        .padding(14).frame(width: Self.width)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, model.config.language == "system" ? .current : Locale(identifier: model.config.language))
    }
}
