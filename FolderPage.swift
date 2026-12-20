import AppKit
import SwiftUI

extension ContentView {
    // MARK: - Folder pair

    func pairPage(_ index: Int) -> some View {
        let pair = model.config.pairs[index]
        let conflicts = model.conflictsByPair[pair.id] ?? []
        return VStack(spacing: 0) {
            Picker(t("folders"), selection: $pairTab) {
                ForEach(["overview", "changesTab", "pairRules", "cloudTab", "history"], id: \.self) { Text(t($0)).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 22).padding(.top, 12)
            if pairTab == "history" || pairTab == "changesTab" {
                historyPage(model.history.filter { record in
                    record.matches(pair, among: model.config.pairs) &&
                        (pairTab == "history" || (!record.isPreview && record.hasChanges))
                }, pair: pair).id(pairTab + pair.id.uuidString)
            } else {
                pairForm(index, pair: pair, conflicts: conflicts)
            }
        }
    }

    private func pairForm(_ index: Int, pair: SyncPair, conflicts: [PendingConflict]) -> some View {
        Form {
            if pairTab == "overview" {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(pair.enabled ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            TextField(t("name"), text: $model.config.pairs[index].name,
                                      prompt: Text(t("namePlaceholder")))
                                .labelsHidden()
                                .textFieldStyle(.plain)
                                .font(.title2.weight(.semibold))
                            Text(model.pairFootnote(pair)).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 12)
                        Toggle(isOn: $model.config.pairs[index].enabled) { Text(t("enabledShort")) }
                            .toggleStyle(.switch)
                            .help(t("pairEnabled"))
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    folderRow(t("local"), icon: "laptopcomputer", path: $model.config.pairs[index].localPath) {
                        model.chooseFolder(local: true)
                    }
                    folderRow(t("cloud"), icon: "cloud", path: $model.config.pairs[index].cloudPath) {
                        model.chooseFolder(local: false)
                    }
                } header: {
                    Text(t("folders"))
                } footer: {
                    Text(t("pairSubtitle"))
                }

                Section {
                    Picker(t("direction"), selection: $model.config.pairs[index].scheduledDirection) {
                        Text(t("merge")).tag("merge")
                        Text(t("upload")).tag("upload")
                        Text(t("download")).tag("download")
                    }
                    .pickerStyle(.segmented)
                    LabeledContent(t("usingSchedule")) {
                        Button(model.scheduleSummary) { preference = "policy"; model.page = "settings" }
                            .buttonStyle(.link)
                    }
                    LabeledContent(t("runNow")) {
                        HStack(spacing: 8) {
                            Menu(t("syncOnceIn")) {
                                Button(t("merge")) { model.syncNow(.merge, pairID: pair.id) }
                                Button(t("upload")) { model.syncNow(.upload, pairID: pair.id) }
                                Button(t("download")) { model.syncNow(.download, pairID: pair.id) }
                            }
                            .fixedSize()
                            Button { model.previewNow(pairID: pair.id) } label: {
                                Label(t("preview"), systemImage: "eye")
                            }
                            Button { model.syncNow(pairID: pair.id) } label: {
                                Label(t("syncNow"), systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .disabled(!model.canRun(pair))
                    }
                } header: {
                    Text(t("directionSection"))
                } footer: {
                    Text(t(model.config.conflictPolicy == "keep-both" ? "directionHintAuto" :
                           (model.config.conflictPolicy == "newest" ? "directionHintNewest" : "directionHintAsk")))
                }

            }
            if pairTab == "pairRules" {
                Section {
                    rulesFileLocation
                    ForEach(Array(pair.excludePatterns.enumerated()), id: \.offset) { _, rule in
                        Text(rule).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    }
                    LabeledContent(t("sharedRuleCount"), value: String(pair.excludePatterns.count))
                } header: {
                    Text(t("oneDriveRulesTitle"))
                } footer: {
                    Text(t("oneDriveOnlyHint"))
                }

            }
            if pairTab == "cloudTab" {
                CloudOnlySection(model: model, pair: pair)
                    .id(pair.id)

            }
            if pairTab == "overview" {
                Section {
                    if conflicts.isEmpty {
                        Label(t("noConflicts"), systemImage: "checkmark.seal")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(conflicts) { conflict in
                            ConflictRow(model: model, pair: pair, conflict: conflict, compact: false, showsPairName: false)
                                .padding(.vertical, 4)
                        }
                    }
                } header: {
                    HStack {
                        Text(t("conflicts"))
                        if !conflicts.isEmpty { StatusBadge(text: "\(conflicts.count)", color: .orange) }
                        Spacer()
                        Button { model.refreshConflicts() } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help(t("refreshConflicts"))
                    }
                } footer: {
                    if conflicts.contains(where: \.isReview) { Text(t("conflictHint")) }
                }

                Section {
                    Button(role: .destructive) { model.confirmingRemoval = true } label: {
                        Label(t("removeFolder") + "…", systemImage: "trash")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func folderRow(_ title: String, icon: String, path: Binding<String>,
                           choose: @escaping () -> Void) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField(title, text: path, prompt: Text(t("chooseFolder")))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 240)
                Button(t("browse"), action: choose)
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path.wrappedValue))
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .help(t("revealInFinder"))
                .disabled(path.wrappedValue.isEmpty)
            }
        } label: {
            Label(title, systemImage: icon)
        }
    }

    // MARK: - Settings


}
