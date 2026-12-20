import AppKit
import Foundation

@main
struct MenuBarStateChecks {
    static func main() throws {
        for schedule in [false, true] {
            for pairs in [false, true] {
                assert(SyncMenuBarState.resolve(scheduleEnabled: schedule, hasEnabledPairs: pairs,
                                                uiBusy: true, workerRunning: false) == .syncing)
                assert(SyncMenuBarState.resolve(scheduleEnabled: schedule, hasEnabledPairs: pairs,
                                                uiBusy: false, workerRunning: true) == .syncing)
                let idle = SyncMenuBarState.resolve(scheduleEnabled: schedule, hasEnabledPairs: pairs,
                                                    uiBusy: false, workerRunning: false)
                assert(idle == (schedule && pairs ? .enabled : .disabled))
            }
        }
        assert(SyncMenuBarState.resolve(scheduleEnabled: true, hasEnabledPairs: true,
                                       uiBusy: false, workerRunning: false, hasIssues: true) == .attention)
        assert(SyncMenuBarState.resolve(scheduleEnabled: false, hasEnabledPairs: true,
                                       uiBusy: false, workerRunning: false, hasIssues: true) == .attention)
        assert(SyncMenuBarState.resolve(scheduleEnabled: true, hasEnabledPairs: true,
                                       uiBusy: true, workerRunning: false, hasIssues: true) == .syncing)
        assert(SyncMenuBarState.resolve(scheduleEnabled: true, hasEnabledPairs: true,
                                       uiBusy: false, workerRunning: false, hasIssues: true,
                                       hasPendingDownloads: true) == .attention)
        assert(SyncMenuBarState.resolve(scheduleEnabled: true, hasEnabledPairs: true,
                                       uiBusy: true, workerRunning: false,
                                       hasPendingDownloads: true) == .syncing)
        var config = SyncConfig()
        config.scheduleMode = "interval"
        config.intervalHours = 12
        let binary = "/Applications/PathSync.app/Contents/MacOS/PathSync"
        let scheduled = schedulePropertyList(config, binary: binary)
        assert(scheduled["AssociatedBundleIdentifiers"] as? [String] == ["com.ensom.ResearchSync"])
        assert(scheduled["StartInterval"] as? Int == 43200)
        assert(scheduled["ProgramArguments"] as? [String] == [binary, "--sync"])
        assert(!scheduleNeedsIdentityMigration(scheduled, binary: binary))
        assert(scheduleNeedsIdentityMigration(["ProgramArguments": ["/old/ResearchSync", "--sync"]], binary: binary))
        config.scheduleMode = "daily"
        config.dailyHour = 7
        config.dailyMinute = 25
        assert(schedulePropertyList(config, binary: binary)["StartCalendarInterval"] as? [String: Int] == ["Hour": 7, "Minute": 25])
        config.pairs = [SyncPair(name: "Test", localPath: "/preview/local", cloudPath: "/preview/cloud", enabled: true)]
        let model = SyncModel(testConfig: config)
        assert(model.menuBarState == .enabled)
        model.statusKey = "error"
        assert(model.menuBarState == .attention)
        model.statusKey = "ready"
        let pair = config.pairs[0]
        let progressModel = SyncModel(testConfig: config, workerRunning: true)
        var progressItem = SyncPairProgress(id: pair.id)
        progressItem.stage = .files; progressItem.processed = 128; progressItem.total = 256
        progressModel.syncProgress = SyncProgressSnapshot(runID: UUID().uuidString, pairs: [progressItem])
        assert(progressModel.isPairSyncActive(pair), "background workers must expose live pair progress")
        assert(progressModel.progressForPair(pair)?.fraction == 0.5)
        progressItem.state = .completed
        progressModel.syncProgress?.pairs = [progressItem]
        assert(!progressModel.isPairSyncActive(pair), "finished pairs must stop spinning while other pairs run")
        var failed = SyncHistoryRecord(id: 1, startedAt: Date(), pairName: pair.name,
                                      direction: "双向合并", sourcePath: pair.localPath,
                                      destinationPath: pair.cloudPath, isPreview: false)
        failed.finishedAt = Date()
        failed.exitCode = 2
        failed.counts = ["failed": 4]
        model.history = [failed]
        assert(model.menuBarState == .attention, "an unrelated ready status must not hide a failed folder")
        var timedOut = failed
        timedOut.counts = [:]
        timedOut.events = []
        timedOut.exitCode = 1
        model.history = [timedOut]
        assert(model.menuBarState == .attention)
        assert(model.pairStatus(pair).text == model.t("pairLastFailed"), "timeout without per-file counts must not be shown as Synced")
        assert(model.menuBarIssueSummary?.contains(pair.name) == true)
        var pending = timedOut
        pending.exitCode = 0
        pending.counts = ["pending_delete": 1]
        model.history = [pending]
        assert(model.menuBarState == .attention)
        assert(model.pairStatus(pair).text == model.t("pairNeedsAttention"))
        var recovered = failed
        recovered.exitCode = 0
        recovered.counts = [:]
        model.history = [recovered, failed]
        assert(model.menuBarState == .enabled, "a newer successful run clears the old warning")
        assert(model.pairStatus(pair).text == model.t("pairSynced"))
        assert(model.menuBarIssueSummary == nil)
        var stopped = recovered; stopped.exitCode = 130; stopped.counts = ["stopped": 1]
        assert(syncStatusResult(stopped) == "stopped")
        assert(syncStatusResult(recovered) == "ok")
        assert(syncStatusResult(failed) == "incomplete")
        assert(syncStatusResult(nil) == "never")
        var awaiting = recovered; awaiting.exitCode = 2
        awaiting.output = "FAILED\ta.txt\t仅在线文件未下载\nfailed=1 online_only=1"
        awaiting.finishParsing()
        assert(syncStatusResult(awaiting) == "pending_download")
        var deferred = recovered
        deferred.counts = ["failed": 0, "pending_download": 2]
        model.history = [deferred]
        assert(syncStatusResult(deferred) == "pending_download")
        assert(model.menuBarState == .waiting)
        assert(model.statusHeadline == "等待 OneDrive 下载")
        assert(model.syncStatusNote?.contains("2 个文件") == true)
        assert(model.pairStatus(pair).text == "等待 OneDrive 下载")
        deferred.counts["failed"] = 1
        model.history = [deferred]
        assert(syncStatusResult(deferred) == "incomplete" && model.menuBarState == .attention)
        model.history = [stopped]
        assert(model.menuBarState == .enabled)
        assert(model.pairStatus(pair).text == "已停止")
        assert(model.statusHeadline == "同步已停止")
        model.stoppingSync = true
        assert(model.statusHeadline == "正在停止…")
        model.stoppingSync = false
        let truncated = parseSyncHistory("2026-11-07T14:55:26Z 失败 [Test]：uploaded=0 failed=14448 online_only=14448")
        assert(truncated.count == 1 && truncated[0].needsAttention)
        model.history = truncated
        assert(model.menuBarState == .attention, "a truncated error log must retain its warning after restart")
        let background = SyncModel(testConfig: config, workerRunning: true)
        var inFlight = failed; inFlight.finishedAt = nil; inFlight.exitCode = nil
        background.history = [inFlight]
        assert(background.isPairSyncActive(pair))
        assert(background.pairStatus(pair).text == background.t("pairSyncing"))
        assert(background.pairFootnote(pair) == background.t("pairSyncing"))
        background.history = [failed]
        assert(!background.isPairSyncActive(pair))
        assert(background.pairStatus(pair).text == background.t("pairLastFailed"))
        model.history = []
        model.config.enabled = false
        assert(model.hasUnsavedChanges)
        assert(model.menuBarState == .enabled, "an unsaved draft must not claim the installed schedule is off")
        for state in SyncMenuBarState.allCases {
            assert(menuBarIcon(for: state).isTemplate)
            assert(menuBarIcon(for: state).size == NSSize(width: 22, height: 18))
        }
        assert(menuBarIcon(for: .syncing, phase: 0).tiffRepresentation !=
               menuBarIcon(for: .syncing, phase: 1).tiffRepresentation,
               "the syncing badge must have distinct animation frames")

        // Exercise a real lock held by a separate worker, without touching the
        // user's sync lock or launching a file synchronization.
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("worker.lock").path
        assert(!syncIsRunning(at: path))
        let worker = Process()
        let ready = Pipe()
        let release = Pipe()
        worker.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        worker.arguments = ["-c", "import fcntl,sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); print('READY',flush=True); sys.stdin.read()", path]
        worker.standardOutput = ready
        worker.standardInput = release
        try worker.run()
        assert(ready.fileHandleForReading.readData(ofLength: 6) == Data("READY\n".utf8))
        assert(syncIsRunning(at: path))
        assert(SyncMenuBarState.resolve(scheduleEnabled: true, hasEnabledPairs: true,
                                       uiBusy: false, workerRunning: syncIsRunning(at: path)) == .syncing)
        try release.fileHandleForWriting.close()
        worker.waitUntilExit()
        assert(worker.terminationStatus == 0)
        assert(!syncIsRunning(at: path))
        if CommandLine.arguments.contains("--live-read-only") {
            let live = SyncModel(testConfig: try loadConfig())
            live.history = try readSyncHistory(at: logPath)
            assert(live.history.contains { $0.needsAttention })
            assert(live.menuBarState == .attention)
            print("Installed configuration and actual truncated log resolve to: " + live.menuBarState.rawValue)
        }
        print("Five icon states, failure recovery, saved settings, native template sizes and external-worker lock checks passed.")
    }
}
