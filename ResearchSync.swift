import AppKit
import Foundation
import SwiftUI
import ServiceManagement
import UserNotifications

let appID = "com.ensom.ResearchSync"
let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser.path
#if PATHSYNC_UI_PREVIEW
let pathSyncUIPreview = true
#else
let pathSyncUIPreview = false
#endif

let supportDirectory = home + "/Library/Application Support/" + (pathSyncUIPreview ? "PathSync UIPreview" : "ResearchSync")
let defaultConfigPath = supportDirectory + "/config.json"
let syncProgressPath = supportDirectory + "/sync-progress.json"
let logPath = supportDirectory + "/sync.log"
let agentPath = home + "/Library/LaunchAgents/" + appID + ".plist"

private let previewDemoRoot = URL(fileURLWithPath: supportDirectory).appendingPathComponent("Demo")

func isPathSyncPreviewSample(_ pair: SyncPair) -> Bool {
    guard pathSyncUIPreview else { return false }
    return [(pair.localPath, "Mac"), (pair.cloudPath, "Cloud")].allSatisfy { path, name in
        let expected = previewDemoRoot.appendingPathComponent(name).path
        return path == expected && URL(fileURLWithPath: path).resolvingSymlinksInPath().path == expected
    }
}

#if PATHSYNC_UI_PREVIEW
private func preparePreviewFolders() throws {
    try withSyncLock {
        guard !fm.fileExists(atPath: defaultConfigPath) else { return }
        let local = previewDemoRoot.appendingPathComponent("Mac")
        let cloud = previewDemoRoot.appendingPathComponent("Cloud")
        for folder in [local, cloud] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for (folder, name) in [(local, "From Mac"), (cloud, "From Cloud")] {
            let file = folder.appendingPathComponent(name + ".txt")
            if !fm.fileExists(atPath: file.path) {
                try (name + "\n").write(to: file, atomically: true, encoding: .utf8)
            }
        }
        var config = SyncConfig()
        config.language = "system"
        config.enabled = false
        config.checkForUpdates = false
        let name = uiText("previewDemoFolder", language: config.language)
        config.pairs = [SyncPair(name: name, localPath: local.path, cloudPath: cloud.path, enabled: true)]
        try saveConfig(config)
    }
}
#endif

#if !APP_TESTS
@main
struct ResearchSyncApp: App {
    @StateObject private var model: SyncModel
    @NSApplicationDelegateAdaptor(PathSyncAppDelegate.self) private var appDelegate

    init() {
        let args = CommandLine.arguments
        if args.contains("--test-notification") {
            do {
                try postIconTestNotification(language: (try? loadConfig())?.language ?? "zh-Hans")
                print("Test notification accepted; no files were synchronized.")
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if args.contains("--install") {
            guard !pathSyncUIPreview else { fputs("PathSync Preview only supports manual sync.\n", stderr); exit(1) }
            do {
                let config = try loadConfig()
                for pair in config.pairs { _ = try validatedCloudOnlyPaths(pair.cloudOnlyPaths) }
                try validatedPairSet(config.pairs)
                try validatedBackupLocation(config)
                for pair in config.pairs where pair.enabled {
                    _ = try pendingConflicts(for: pair)
                }
                try saveConfig(config)
                try installSchedule(config)
                print("定时任务已安装：\(agentPath)")
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if let resolution = args.firstIndex(of: "--resolve") {
            do {
                guard args.indices.contains(resolution + 1),
                      let choiceIndex = args.firstIndex(of: "--choice"), args.indices.contains(choiceIndex + 1),
                      let pairIndex = args.firstIndex(of: "--pair"), args.indices.contains(pairIndex + 1),
                      let id = UUID(uuidString: args[pairIndex + 1]) else {
                    throw NSError(domain: appID, code: 11, userInfo: [NSLocalizedDescriptionKey: "解决冲突需要 --resolve 路径、--choice local|cloud|both|newest 和 --pair UUID。"])
                }
                let configPath: String
                if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
                else { configPath = defaultConfigPath }
                let config = try loadConfig(configPath)
                guard let pair = config.pairs.first(where: { $0.id == id }) else {
                    throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "找不到指定路径组。"])
                }
                print(try resolvePendingConflict(pair, config: config, name: args[resolution + 1],
                                                 choice: args[choiceIndex + 1],
                                                 retentionDays: config.backupRetentionDays,
                                                 backupArguments: config.backupArguments(pair)))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if let review = args.firstIndex(of: "--acknowledge") {
            do {
                guard args.indices.contains(review + 1),
                      let pairIndex = args.firstIndex(of: "--pair"), args.indices.contains(pairIndex + 1),
                      let id = UUID(uuidString: args[pairIndex + 1]) else {
                    throw NSError(domain: appID, code: 11, userInfo: [NSLocalizedDescriptionKey: "确认版本需要 --acknowledge 路径和 --pair UUID。"])
                }
                let configPath: String
                if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
                else { configPath = defaultConfigPath }
                let config = try loadConfig(configPath)
                guard let pair = config.pairs.first(where: { $0.id == id }) else {
                    throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "找不到指定路径组。"])
                }
                print(try acknowledgePreservedConflict(pair, config: config, name: args[review + 1],
                                                       backupArguments: config.backupArguments(pair)))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if let selection = args.firstIndex(of: "--review-newest") {
            do {
                guard args.indices.contains(selection + 1),
                      let pairIndex = args.firstIndex(of: "--pair"), args.indices.contains(pairIndex + 1),
                      let id = UUID(uuidString: args[pairIndex + 1]) else {
                    throw NSError(domain: appID, code: 14, userInfo: [NSLocalizedDescriptionKey: "按日期处理保留版本需要 --review-newest 路径和 --pair UUID。"])
                }
                let configPath: String
                if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
                else { configPath = defaultConfigPath }
                let config = try loadConfig(configPath)
                guard let pair = config.pairs.first(where: { $0.id == id }) else {
                    throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "找不到指定路径组。"])
                }
                print(try resolvePreservedNewest(pair, config: config, name: args[selection + 1],
                                                 retentionDays: config.backupRetentionDays,
                                                 backupArguments: config.backupArguments(pair)))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if let restoration = args.firstIndex(of: "--restore-backup") {
            do {
                guard args.indices.contains(restoration + 1),
                      let pairIndex = args.firstIndex(of: "--pair"), args.indices.contains(pairIndex + 1),
                      let id = UUID(uuidString: args[pairIndex + 1]) else {
                    throw NSError(domain: appID, code: 13, userInfo: [NSLocalizedDescriptionKey: "恢复备份需要 --restore-backup ID 和 --pair UUID。"])
                }
                let configPath: String
                if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
                else { configPath = defaultConfigPath }
                let config = try loadConfig(configPath)
                guard let pair = config.pairs.first(where: { $0.id == id }) else {
                    throw NSError(domain: appID, code: 7, userInfo: [NSLocalizedDescriptionKey: "找不到指定路径组。"])
                }
                print(try restoreSavedBackup(pair, config: config, id: args[restoration + 1],
                                             retentionDays: config.backupRetentionDays,
                                             backupArguments: config.backupArguments(pair)))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if args.contains("--status") || args.contains("--refresh-onedrive-rules") {
            let configPath: String
            if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
            else { configPath = defaultConfigPath }
            do {
                let config = try args.contains("--status") ? loadConfig(configPath) : refreshSavedOneDriveRules(at: configPath)
                print(syncStatusJSON(config))
                exit(0)
            } catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
        }
        if args.contains("--sync") || args.contains("--dry-run") || args.contains("--push") || args.contains("--pull") || args.contains("--merge") {
            let configPath: String
            if let index = args.firstIndex(of: "--config"), args.indices.contains(index + 1) { configPath = args[index + 1] }
            else { configPath = defaultConfigPath }
            do {
                let config = try loadConfig(configPath)
                let direction: SyncDirection? = args.contains("--merge") ? .merge :
                    (args.contains("--pull") ? .download : (args.contains("--push") ? .upload : nil))
                let id: UUID?
                if let index = args.firstIndex(of: "--pair"), args.indices.contains(index + 1) { id = UUID(uuidString: args[index + 1]) }
                else { id = nil }
                let dryRun = args.contains("--dry-run")
                let output = try runSync(config, pairID: id, direction: direction,
                                         dryRun: dryRun, cacheAt: configPath) { _, message in
                    fputs(message + "\n", stderr)
                }
                if !dryRun { postSyncNotification(config: config, output: output, failed: false) }
                print(output)
                exit(0)
            } catch {
                let stopped = (error as NSError).code == 130
                if args.contains("--download-resume-token"), (error as NSError).code == 6 { exit(75) }
                if !stopped, !args.contains("--dry-run"), let config = try? loadConfig(configPath) {
                    postSyncNotification(config: config, output: "", failed: true)
                }
                fputs(error.localizedDescription + "\n", stderr)
                exit(stopped ? 130 : 1)
            }
        }
        #if PATHSYNC_UI_PREVIEW
        do { try preparePreviewFolders() }
        catch { NSLog("PathSync Preview: could not create sample folders: %@", error.localizedDescription) }
        #endif
        let model = SyncModel()
        URLCommandRouter.model = model
        self._model = StateObject(wrappedValue: model)
        UNUserNotificationCenter.current().delegate = syncNotificationDelegate
    }

    var body: some Scene {
        Window(pathSyncUIPreview ? model.appDisplayName : "路径同步", id: "main") { ContentView(model: model) }
            .windowStyle(.titleBar)
            .windowResizability(.contentMinSize)
            .defaultSize(width: 1020, height: 710)
            .commands {
                CommandMenu(usesEnglish(model.config.language) ? "Go" : "前往") {
                    ForEach(Array(["overview", "tasks", "issues", "history", "backups", "storage", "rules", "settings"].enumerated()), id: \.offset) { index, route in
                        Button(model.t(route)) {
                            model.page = route
                            URLCommandRouter.openMainWindow?()
                        }.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                    }
                }
            }
    }
}
#endif
