import AppKit
import SwiftUI

extension ContentView {
    private var dailyTime: Binding<Date> {
        Binding(get: {
            var parts = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            parts.hour = model.config.dailyHour
            parts.minute = model.config.dailyMinute
            return Calendar.current.date(from: parts) ?? Date()
        }, set: { value in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: value)
            model.config.dailyHour = parts.hour ?? 23
            model.config.dailyMinute = parts.minute ?? 0
        })
    }

    var settingsForm: some View {
        VStack(spacing: 0) {
            Picker(t("settings"), selection: $preference) {
                Text(t("general")).tag("general")
                Text("OneDrive").tag("drive")
                Text(t("policy")).tag("policy")
                Text(t("notifications")).tag("notifications")
                Text(t("diagnostics")).tag("diagnostics")
                Text(t("updatesAbout")).tag("updatesAbout")
            }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 20).padding(.top, 12)
            settingsBody
        }
    }

    private var settingsBody: some View {
        Form {
            if preference == "policy" {
                if !pathSyncUIPreview {
                    Section {
                        Toggle(t("background"), isOn: $model.config.enabled)
                        Group {
                            Picker(t("runMode"), selection: $model.config.scheduleMode) {
                                Text(t("daily")).tag("daily")
                                Text(t("interval")).tag("interval")
                            }
                            .pickerStyle(.segmented)
                            if model.config.scheduleMode == "daily" {
                                DatePicker(t("runTime"), selection: dailyTime, displayedComponents: .hourAndMinute)
                                    .datePickerStyle(.field)
                            } else {
                                Stepper(value: $model.config.intervalHours, in: SyncConfig.intervalHourRange) {
                                    LabeledContent(t("intervalHours"), value: "\(model.config.intervalHours) \(t("hours"))")
                                }
                            }
                        }
                        .disabled(!model.config.enabled)
                    } header: {
                        Text(t("schedule"))
                    } footer: {
                        Text(t("backgroundHint") + " "
                             + (model.config.scheduleMode == "daily" ? t("dailyHint") : String(
                                 format: t("intervalRangeHint"), SyncConfig.intervalHourRange.lowerBound,
                                 SyncConfig.intervalHourRange.upperBound)))
                    }

                }

            }
            if preference == "drive" {
                oneDriveRulesSection
                Section {
                    Toggle(t("checkCloud"), isOn: $model.config.checkCloudBeforeSync)
                    if !pathSyncUIPreview {
                        LabeledContent(model.config.language == "en" ? "OneDrive metadata index" : "OneDrive 元数据索引") {
                            HStack {
                                Text(model.oneDriveConnected ? (model.config.language == "en" ? "Connected" : "已连接") : (model.config.language == "en" ? "Not connected" : "尚未连接"))
                                    .foregroundStyle(.secondary)
                                Button(model.config.language == "en" ? "Connect read-only…" : "连接只读查询…") { model.connectOneDrive() }
                                    .disabled(model.oneDriveConnecting || model.busy)
                                if model.oneDriveConnecting { ProgressView().controlSize(.small) }
                            }
                        }
                        if let error = model.oneDriveConnectionError { Text(error).foregroundStyle(.orange) }
                        Text(model.config.language == "en" ? "First connection uses rclone’s Microsoft OAuth app with Files.Read and offline_access. Credentials stay in this Mac’s Keychain. Background sync refreshes silently; it never opens a browser." : "首次连接通过 rclone 的微软授权应用申请 Files.Read 及 offline_access。登录凭据仅存这台 Mac 的钥匙串。后续后台自动续期，不打开浏览器。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(t("checkCloudHint"))
                }

            }
            if preference == "policy" {
                Section {
                    Picker(t("conflictHandling"), selection: $model.config.conflictPolicy) {
                        Text(t("autoKeepBoth")).tag("keep-both")
                        Text(t("askForConflicts")).tag("ask")
                        Text(t("keepNewest")).tag("newest")
                    }
                    .pickerStyle(.menu)
                    Stepper(value: $model.config.backupRetentionDays, in: 1...365) {
                        LabeledContent(t("backupRetention"),
                                       value: "\(model.config.backupRetentionDays) \(t("days"))")
                    }
                    backupLocationRows
                } header: {
                    Text(t("conflictsAndBackups"))
                } footer: {
                    Text(t("conflictPolicyHint") + " " + t("backupHint"))
                }

            }
            if preference == "notifications" {
                Section {
                    Picker(t("notifications"), selection: Binding(
                        get: { model.config.notificationMode },
                        set: { model.chooseNotificationMode($0) }
                    )) {
                        Text(t("notificationsOff")).tag("off")
                        Text(t("notificationsIssues")).tag("issues")
                        Text(t("notificationsAll")).tag("all")
                    }
                    .pickerStyle(.menu)
                } footer: { Text(t("notificationHint")) }
            }
            if preference == "general" {
                Section {
                    Picker(t("language"), selection: $model.config.language) {
                        Text(t("systemLanguage")).tag("system")
                        Text(t("chinese")).tag("zh-Hans")
                        Text(t("english")).tag("en")
                    }
                    .pickerStyle(.menu)
                    if !pathSyncUIPreview {
                        Toggle(t("launchAtLogin"), isOn: Binding(
                            get: { model.launchAtLoginStatus == .enabled || model.launchAtLoginStatus == .requiresApproval },
                            set: { model.setLaunchAtLogin($0) }
                        ))
                        if model.launchAtLoginStatus == .requiresApproval {
                            Label(t("launchAtLoginApproval"), systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        }
                        if let error = model.launchAtLoginError {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text(t("general"))
                }
            }
            if preference == "diagnostics" {
                diagnosticsSection
                configRollbackSection
            }
            if preference == "updatesAbout" {
                if !pathSyncUIPreview { updatesSection }
                aboutSection
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.refreshLaunchAtLogin()
            model.refreshLocalBackupSize()
        }
    }

    @ViewBuilder
    var backupLocationRows: some View {
        Picker(t("backupLocation"), selection: $model.config.backupLocation) {
            Label(t("backupLocal"), systemImage: "laptopcomputer").tag("local")
            Label(t("backupICloud"), systemImage: "icloud").tag("icloud")
            Label(t("backupFolderOption"), systemImage: "folder").tag("folder")
        }
        .pickerStyle(.menu)
        if model.config.backupLocation == "folder" {
            LabeledContent(t("backupFolderOption")) {
                Text(model.config.backupFolder.isEmpty ? t("backupFolderMissing") : abbreviatedPath(model.config.backupFolder))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(model.config.backupFolder.isEmpty ? Color.orange : Color.secondary)
                    .help(model.config.backupFolder)
                Button(t("backupFolderChoose")) { model.chooseBackupFolder() }
            }
        } else if let folder = model.config.backupDisplayFolder {
            LabeledContent(t("backupICloud")) {
                Text(abbreviatedPath(folder)).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
        }
        if model.config.backupLocation != "local" {
            Text(t("backupLocationHint")).font(.caption).foregroundStyle(.secondary)
        }
        if model.savedConfig.backupBaseFolder != nil {
            HStack {
                Button {
                    model.moveExistingBackups()
                } label: {
                    if let size = model.localBackupSize, size > 0 {
                        Text(String(format: t("backupMoveSize"),
                                    ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))
                    } else {
                        Text(t("backupMove"))
                    }
                }
                .disabled(model.hasUnsavedChanges || model.busy || model.backupMoveBusy || model.localBackupSize == 0)
                if model.backupMoveBusy { ProgressView().controlSize(.small) }
                Spacer()
            }
            if model.hasUnsavedChanges {
                Text(t("backupMoveNeedsSave")).font(.caption).foregroundStyle(.secondary)
            } else if let message = model.backupMoveMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else if model.localBackupSize == 0 {
                Text(t("backupNoneLocal")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var updatesSection: some View {
            Section {
                HStack(spacing: 10) {
                    updateStatusIcon.frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(updateStatusText)
                        Text(lastCheckedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let release = model.availableRelease {
                        if let downloadURL = release.downloadURL {
                            Button(t("updateReleaseNotes")) { NSWorkspace.shared.open(release.pageURL) }
                            if release.signatureURL != nil {
                                Button(t("updateInstall")) { model.installAvailableUpdate() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(model.busy || model.hasUnsavedChanges || model.updateInstallBusy)
                            } else {
                                Button(t("updateDownload")) { NSWorkspace.shared.open(downloadURL) }
                                    .buttonStyle(.borderedProminent)
                            }
                        } else {
                            Button(t("updateReleaseNotes")) { NSWorkspace.shared.open(release.pageURL) }
                                .buttonStyle(.borderedProminent)
                        }
                    } else {
                        Button(t("checkForUpdatesButton")) { model.checkForUpdates() }
                            .disabled(model.update == .checking)
                    }
                }
                if let release = model.availableRelease {
                    if !release.notes.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(release.notes.enumerated()), id: \.offset) { _, note in
                                Text("• " + note)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    switch model.updateInstallPhase {
                    case .downloading: Label(t("updateDownloading"), systemImage: "arrow.down.circle")
                    case .verifying: Label(t("updateVerifying"), systemImage: "checkmark.shield")
                    case .replacing: Label(t("updateReplacing"), systemImage: "arrow.triangle.2.circlepath")
                    case .failed(let message): Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    case .idle: EmptyView()
                    }
                    Text(t(release.signatureURL == nil ? "updateManualHint" : "updateInstallHint"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(t("updateScopeHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle(t("autoCheckUpdates"), isOn: $model.config.checkForUpdates)
                Toggle(t("autoInstallUpdates"), isOn: Binding(
                    get: { model.config.autoInstallUpdates },
                    set: { enabled in
                        model.config.autoInstallUpdates = enabled
                        if enabled { model.config.checkForUpdates = true }
                    }))
            } header: {
                Text(t("updates"))
            } footer: {
                Text(t("autoCheckHint"))
            }
    }

    private var aboutSection: some View {
        Section {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.appDisplayName).font(.headline)
                    Text("\(t("version")) \(model.currentVersion)").foregroundStyle(.secondary)
                    Text(t("aboutSubtitle")).font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent(t("source")) {
                Link("github.com/ensomnia16/PathSync", destination: URL(string: "https://github.com/ensomnia16/PathSync")!)
            }
            LabeledContent(t("author")) {
                Link("ensomnia16", destination: URL(string: "https://github.com/ensomnia16")!)
            }
        } header: {
            Text(t("about"))
        }
    }

    private func relativeText(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = model.displayLocale
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    // MARK: - About and updates

    private var updateStatusText: String {
        switch model.update {
        case .idle: return t("updateNotChecked")
        case .checking: return t("updateChecking")
        case .upToDate(let release): return String(format: t("updateUpToDate"), release.version)
        case .aheadOfRelease(let release): return String(format: t("updateAheadOfRelease"),
                                                          model.currentVersion, release.version)
        case .failed: return t("updateFailed")
        case .available(let release): return String(format: t("updateAvailable"), release.version)
        }
    }

    @ViewBuilder
    private var updateStatusIcon: some View {
        switch model.update {
        case .checking: ProgressView().controlSize(.small)
        case .upToDate: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .aheadOfRelease: Image(systemName: "checkmark.circle.fill").foregroundStyle(.blue)
        case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .available: Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
        case .idle: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
    }

    private var lastCheckedText: String {
        guard let checked = model.lastUpdateCheck else {
            return "\(t("updateLastChecked")) \(t("never"))"
        }
        let when = abs(Date().timeIntervalSince(checked)) < 60 ? t("justNow") : relativeText(checked)
        return "\(t("updateLastChecked")) \(when)"
    }


    var rulesFileLocation: some View {
        LabeledContent(t("rulesFile")) {
            Text(OneDriveRules.filename)
                .foregroundStyle(.secondary).textSelection(.enabled)
            Button(t("revealRulesFile")) {
                if let url = OneDriveRules.configurationURL(model.config) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            .disabled(OneDriveRules.configurationURL(model.config) == nil)
        }
    }

    var oneDriveRulesSection: some View {
        Section {
            LabeledContent(t("oneDriveRoot")) {
                Text(model.config.oneDriveRoot.isEmpty ? "—" : abbreviatedPath(model.config.oneDriveRoot))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .help(model.config.oneDriveRoot)
                Button(t("chooseOneDriveRoot")) { model.chooseOneDriveRoot() }
            }
            rulesFileLocation
        } header: {
            Text(t("oneDriveRulesTitle"))
        } footer: {
            Text(t("oneDriveRootHint"))
        }
    }

    var configRollbackSection: some View {
            Section {
                if model.configBackups.isEmpty {
                    Text(t("configNoBackups")).foregroundStyle(.secondary)
                }
                ForEach(model.configBackups.prefix(5)) { snapshot in
                    HStack {
                        Text(snapshot.date, style: .date)
                        Text(snapshot.date, style: .time).foregroundStyle(.secondary)
                        Spacer()
                        Button(t("configLoadBackup")) { model.restoreConfigSnapshot(snapshot) }
                    }
                }
            } header: {
                Text(t("configRollback"))
            } footer: {
                Text(t("configRollbackHint"))
            }
    }

}
