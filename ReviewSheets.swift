import AppKit
import SwiftUI

/// Planned changes of one folder pair, as rows of symbol, count and file names.
private struct PairPlanRows: View {
    let preview: PairPreview
    let model: SyncModel
    let compact: Bool

    private static let order: [(action: String, symbol: String, color: Color)] = [
        ("upload", "arrow.up.circle", .blue), ("download", "arrow.down.circle", .green),
        ("delete", "trash", .red), ("newest", "clock.arrow.circlepath", .purple),
        ("keep_both", "doc.on.doc", .orange), ("conflict", "exclamationmark.triangle", .orange),
        ("review", "hourglass", .orange), ("online", "icloud.and.arrow.down", .teal),
        ("skip", "arrow.right.circle", .secondary), ("failed", "xmark.octagon", .red)
    ]

    func t(_ key: String) -> String { model.t(key) }

    private func label(_ item: SyncPlanItem) -> String {
        guard item.action == "delete" else { return item.name }
        let side = t(item.side == "local" ? "planDeleteLocal" : "planDeleteCloud")
        return "\(item.name)（\(side)）"
    }

    private func names(_ items: [SyncPlanItem]) -> String {
        let limit = compact ? 2 : 6
        var text = items.prefix(limit).map(label).joined(separator: "、")
        if items.count > limit { text += " … " + String(format: t("previewMore"), items.count - limit) }
        return text
    }

    var body: some View {
        if let error = preview.error {
            Label(error, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .font(.callout)
        } else if preview.isEmpty {
            Label(t("previewNoChanges"), systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 5) {
                ForEach(Self.order, id: \.action) { row in
                    let items = preview.items(row.action)
                    if !items.isEmpty {
                        GridRow {
                            Label("\(t("plan_" + row.action)) \(items.count)", systemImage: row.symbol)
                                .foregroundStyle(row.color)
                                .lineLimit(1)
                                .fixedSize()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(names(items))
                                    .foregroundStyle(.primary)
                                    .lineLimit(compact ? 1 : 3)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                if row.action == "delete" && !compact {
                                    Text(t("planBackedUp")).font(.caption).foregroundStyle(.secondary)
                                }
                                if !compact && items.count > 6 {
                                    DisclosureGroup(String(format: t("previewShowAll"), items.count)) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                                                Text(label(item)).font(.caption).textSelection(.enabled)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .font(.caption)
                                }
                            }
                        }
                    }
                }
            }
            .font(compact ? .caption : .callout)
            if let online = preview.plan?.counts["online_only"], online > 0 {
                Label(String(format: t("previewOnline"), online), systemImage: "icloud.and.arrow.down")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !compact, let skipped = preview.plan?.counts["skipped"], skipped > 0 {
                Text(String(format: t("previewSkipped"), skipped))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The confirmation sheet in the main window. Confirming runs the same scope.
struct SyncPreviewSheet: View {
    @ObservedObject var model: SyncModel
    let preview: SyncPreview
    @UIState private var reviewDeletes = false
    private var deletionCount: Int { preview.pairs.reduce(0) { $0 + $1.items("delete").count } }
    @Environment(\.dismiss) private var dismiss

    func t(_ key: String) -> String { model.t(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("previewTitle")).font(.title2.bold())
                Text(t("previewHint")).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(preview.pairs) { pair in
                        GroupBox {
                            PairPlanRows(preview: pair, model: model, compact: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(4)
                        } label: {
                            Text("\(pair.pairName) · \(t(pair.direction))").font(.headline)
                        }
                    }
                }
            }
            HStack {
                Text(String(format: t("previewMade"), model.shortDate(preview.createdAt)))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(t("cancel")) {
                    model.preview = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button(t("previewConfirm")) {
                    if preview.pairs.contains(where: { $0.plan?.bulk == true }) {
                        reviewDeletes = true
                    } else {
                        model.confirmPreview()
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canRun || preview.pairs.allSatisfy { $0.error != nil })
            }
        }
        .padding(20)
        .frame(width: 600, height: 520)
        .confirmationDialog(t("bulkReview"), isPresented: $reviewDeletes, titleVisibility: .visible) {
            Button(t("previewConfirm"), role: .destructive) { model.confirmPreview(); dismiss() }
            Button(t("cancel"), role: .cancel) {}
        } message: {
            Text(usesEnglish(model.config.language)
                ? "This plan deletes \(deletionCount) files. Review each destination before proceeding."
                : "本次将删除 \(deletionCount) 个文件，请先核对预览中的路径和删除方向。")
        }
    }
}

private final class ConflictActionState: ObservableObject {
    @Published var confirmsTreeDeletion = false
}

/// One pending conflict with the quick actions that fit it.
struct ConflictRow: View {
    @ObservedObject var model: SyncModel
    let pair: SyncPair
    let conflict: PendingConflict
    let compact: Bool
    var showsPairName = true
    @StateObject private var actionState = ConflictActionState()

    func t(_ key: String) -> String { model.t(key) }

    private var kindText: String {
        if conflict.isTree { return t("conflictKindTree") }
        if conflict.isReview { return t("conflictKindReview") }
        if conflict.localMissing || conflict.cloudMissing { return t("conflictKindDelete") }
        return t("conflictKindPending")
    }

    private func reveal(_ root: String, _ name: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root).appendingPathComponent(name)])
    }

    private var blocked: Bool { conflict.blockedByTree != nil }

    @ViewBuilder
    private var locateMenu: some View {
        Menu {
            if conflict.isTree {
                Button(t("viewLocal")) { reveal(pair.localPath, conflict.name) }
                Button(t("viewCloud")) { reveal(pair.cloudPath, conflict.name) }
            } else if let sidecar = conflict.sidecar {
                Button(t("viewMainFile")) { reveal(pair.localPath, conflict.name) }
                Button(t("viewReviewCopy")) { reveal(pair.localPath, sidecar) }
            } else {
                Button(t("viewLocal")) { reveal(pair.localPath, conflict.name) }
                    .disabled(conflict.localMissing)
                Button(t("viewCloud")) { reveal(pair.cloudPath, conflict.name) }
                    .disabled(conflict.cloudMissing)
            }
        } label: {
            if conflict.isTree { Text(t("showInFinder")) } else { Image(systemName: "folder") }
        }
        .help(t("showInFinder"))
        .fixedSize()
    }

    @ViewBuilder
    private var actions: some View {
        if conflict.isTree {
            Menu(t("resolve")) {
                Button(t("restoreConflictFolder")) {
                    model.resolveConflict(conflict.name, choice: "restore-tree", in: pair)
                }
                Button(t("deleteConflictFolder"), role: .destructive) {
                    actionState.confirmsTreeDeletion = true
                }
            }
            .disabled(!model.canRun || blocked)
            locateMenu
        } else if conflict.isReview {
            if model.canDiff(conflict) {
                Button(t("viewDiff")) { model.showDiff(conflict, in: pair) }
            }
            Button(t("useNewerShort")) { model.chooseNewestForReview(conflict.name, in: pair) }
                .disabled(model.busy || blocked)
                .help(t("chooseNewest"))
            Button(compact ? t("markReviewedShort") : t("confirmReviewed")) {
                model.acknowledgeConflict(conflict.name, in: pair)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy || blocked)
            locateMenu
        } else {
            if model.canDiff(conflict) {
                Button(t("viewDiff")) { model.showDiff(conflict, in: pair) }
            }
            Menu(t("resolve")) {
                Button(conflict.localMissing ? t("keepDeletion") : (conflict.cloudMissing ? t("restoreConflictFile") : t("useLocal"))) {
                    model.resolveConflict(conflict.name, choice: "local", in: pair)
                }
                Button(conflict.cloudMissing ? t("keepDeletion") : (conflict.localMissing ? t("restoreConflictFile") : t("useCloud"))) {
                    model.resolveConflict(conflict.name, choice: "cloud", in: pair)
                }
                if !conflict.localMissing && !conflict.cloudMissing {
                    Button(t("chooseNewest")) { model.resolveConflict(conflict.name, choice: "newest", in: pair) }
                    Button(t("keepBoth")) { model.resolveConflict(conflict.name, choice: "both", in: pair) }
                }
            }
            .fixedSize()
            .disabled(!model.canRun || blocked)
            locateMenu
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: conflict.isTree ? "folder.badge.questionmark" : "doc.on.doc")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(conflict.name)
                        .fontWeight(.semibold)
                        .lineLimit(compact ? 1 : 2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(showsPairName ? "\(model.displayName(pair)) · \(kindText)" : kindText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if blocked {
                        Text(t("childBlockedByTree")).font(.caption).foregroundStyle(.orange)
                    }
                }
                if !compact {
                    Spacer(minLength: 12)
                    HStack(spacing: 6) { actions }
                        .controlSize(.small)
                }
            }
            if compact {
                HStack(spacing: 6) { actions }
                    .controlSize(.small)
            }
        }
        .confirmationDialog(t("deleteConflictFolder"), isPresented: $actionState.confirmsTreeDeletion,
                            titleVisibility: .visible) {
            Button(t("deleteConflictFolder"), role: .destructive) {
                model.resolveConflict(conflict.name, choice: "delete-tree", in: pair)
            }
            Button(t("cancel"), role: .cancel) {}
        } message: {
            Text(conflict.name + "\n" + t("deleteConflictFolderHint"))
        }
    }
}
