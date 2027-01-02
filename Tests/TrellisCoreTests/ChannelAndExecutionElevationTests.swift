import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func checkElevated(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testChannelReaderForumAliasesStatusEventsAndTimeline() throws {
        let jsonl = """
        {"seq":1,"ts":"2027-01-02T08:00:00.000Z","kind":"create","by":"coordinator","type":"forum","scope":"project","task":".trellis/tasks/01-02-epic"}
        {"seq":2,"ts":"2027-01-02T08:01:00.000Z","kind":"thread","action":"opened","thread":"old-key","title":"Contract C-01","by":"coordinator","status":"open","text":"Initial spec"}
        {"seq":3,"ts":"2027-01-02T08:02:00.000Z","kind":"thread","action":"rename","thread":"old-key","newThread":"contracts-mem","by":"coordinator"}
        {"seq":4,"ts":"2027-01-02T08:03:00.000Z","kind":"thread","action":"comment","thread":"old-key","by":"worker-01","text":"Published"}
        {"seq":5,"ts":"2027-01-02T08:04:00.000Z","kind":"thread","action":"status","thread":"contracts-mem","by":"coordinator","status":"closed"}
        {"seq":6,"ts":"2027-01-02T08:05:00.000Z","kind":"thread","action":"summary","thread":"contracts-mem","by":"coordinator","summary":"Shipped C-01"}
        {"seq":7,"ts":"2027-01-02T08:06:00.000Z","kind":"spawned","as":"worker-01","provider":"claude","agent":"implement","pid":4242,"files":["prd.md"],"manifests":["implement.jsonl"],"by":"main"}
        {"seq":8,"ts":"2027-01-02T08:06:10.000Z","kind":"progress","worker":"worker-01","by":"worker-01","detail":{"tool_name":"Bash","status":"running"}}
        {"seq":9,"ts":"2027-01-02T08:06:20.000Z","kind":"supervisor_warning","worker":"worker-01","by":"supervisor:worker-01","reason":"approaching_timeout","remaining_ms":60000,"timeout_ms":300000}
        {"seq":10,"ts":"2027-01-02T08:06:30.000Z","kind":"turn_started","worker":"worker-01","inputSeq":4,"turnId":"msg:4","by":"worker-01"}
        {"seq":11,"ts":"2027-01-02T08:06:45.000Z","kind":"turn_finished","worker":"worker-01","turnId":"msg:4","outcome":"done","duration_ms":15000,"by":"worker-01"}
        """

        let info = ChannelReader.parseChannelEvents(
            jsonlContent: jsonl,
            name: "board",
            scope: .project,
            projectKey: "-tmp-proj",
            dirPath: "/tmp/board"
        )

        // All thread messages (including status-only & pre-rename messages) resolve to canonical key.
        let statusEv = info.recentMessages.first(where: { $0.seq == 5 })
        try checkElevated(statusEv != nil, "Status-only thread event must be preserved")
        try checkElevated(statusEv?.thread == "contracts-mem", "Expected canonical thread key")
        try checkElevated(statusEv?.threadAction == "status", "Expected threadAction status")
        try checkElevated(statusEv?.threadStatus == "closed", "Expected threadStatus closed")

        let preRenameMsg = info.recentMessages.first(where: { $0.seq == 2 })
        try checkElevated(preRenameMsg?.thread == "contracts-mem", "Pre-rename opened event must resolve to contracts-mem")

        // Worker metadata & turn metrics
        guard let worker = info.workers.first(where: { $0.workerId == "worker-01" }) else {
            throw Failure(message: "Missing worker-01")
        }
        try checkElevated(worker.pid == 4242, "Expected worker pid 4242")
        try checkElevated(worker.injectedFiles == ["prd.md"], "Expected injectedFiles")
        try checkElevated(worker.injectedManifests == ["implement.jsonl"], "Expected injectedManifests")
        try checkElevated(worker.latestProgressSummary?.contains("tool_name=Bash") == true, "Expected progress summary")
        try checkElevated(worker.completedTurnCount == 1, "Expected 1 completed turn")
        try checkElevated(worker.lastTurnOutcome == "done", "Expected done turn outcome")
        try checkElevated(worker.lastTurnDurationMs == 15000, "Expected 15000ms duration")

        // Timeline contains lifecycle events while recentMessages stays human-facing.
        try checkElevated(info.timelineEvents.contains(where: { $0.kind == "spawned" }), "timelineEvents should retain spawned")
        try checkElevated(info.timelineEvents.contains(where: { $0.kind == "turn_finished" }), "timelineEvents should retain turn_finished")
        try checkElevated(!info.recentMessages.contains(where: { $0.kind == "spawned" }), "recentMessages should exclude spawned lifecycle rows")
    }

    public static func testChannelReaderSidecarGhostDetectionAndLogTailParsing() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-sidecar-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Write dead PID (999999999 is guaranteed non-existent on macOS) and log file.
        try "999999999\n".write(to: tmp.appendingPathComponent("ghost-w.pid"), atomically: true, encoding: .utf8)
        try "12\n".write(to: tmp.appendingPathComponent("ghost-w.inbox-cursor"), atomically: true, encoding: .utf8)
        try "sess-xyz-123\n".write(to: tmp.appendingPathComponent("ghost-w.session-id"), atomically: true, encoding: .utf8)
        let logContent = """
        [supervisor] starting claude -p
        {"type":"system","subtype":"hook_response","hook_name":"SessionStart:startup","outcome":"success","exit_code":0}
        {"type":"system","subtype":"hook_response","hook_name":"SessionStart:startup","outcome":"success","exit_code":0}
        {"type":"system","subtype":"hook_response","hook_name":"SessionStart:startup","outcome":"success","exit_code":0}
        {"type":"system","subtype":"init","model":"claude-sonnet","cwd":"/tmp/demo"}
        {"type":"assistant","error":"authentication_failed","is_api_error_message":true,"message":{"content":[{"type":"text","text":"403 Access denied"}]}}
        {"type":"result","is_error":true,"duration_ms":777,"api_error_status":403,"result":"Failed to authenticate"}
        plain stderr warning line
        """
        try logContent.write(to: tmp.appendingPathComponent("ghost-w.log"), atomically: true, encoding: .utf8)

        let sidecar = ChannelReader.readWorkerSidecar(channelDirPath: tmp.path, workerId: "ghost-w")
        try checkElevated(sidecar?.supervisorPid == 999999999, "Expected supervisorPid")
        try checkElevated(sidecar?.supervisorAlive == false, "Expected dead supervisorAlive")
        try checkElevated(sidecar?.inboxCursor == 12, "Expected inboxCursor 12")
        try checkElevated(sidecar?.sessionId == "sess-xyz-123", "Expected sessionId")

        let ghostState = ChannelWorkerState(workerId: "ghost-w", channelName: "bus", lifecycle: .running, sidecar: sidecar)
        try checkElevated(ghostState.isGhostProcess == true, "Running worker with dead supervisor PID must be ghost")

        let doneState = ChannelWorkerState(workerId: "ghost-w", channelName: "bus", lifecycle: .done, sidecar: sidecar)
        try checkElevated(doneState.isGhostProcess == false, "Terminal worker must never be flagged ghost")

        // Path traversal & symlink escape guard
        try checkElevated(ChannelReader.readWorkerSidecar(channelDirPath: tmp.path, workerId: "../etc") == nil, "Reject traversal workerId")
        try checkElevated(ChannelReader.readWorkerSidecar(channelDirPath: tmp.path, workerId: "bad\nname") == nil, "Reject control chars in workerId")
        let outsideFile = fm.temporaryDirectory.appendingPathComponent("trellis-secret-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: outsideFile) }
        try "TOP_SECRET".write(to: outsideFile, atomically: true, encoding: .utf8)
        let symPath = tmp.appendingPathComponent("sym-w.session-id").path
        try fm.createSymbolicLink(atPath: symPath, withDestinationPath: outsideFile.path)
        try checkElevated(ChannelReader.readWorkerSidecar(channelDirPath: tmp.path, workerId: "sym-w") == nil, "Reject symlink escape in readWorkerSidecar")
        let emptyLog = ChannelReader.loadWorkerLogTail(channelDirPath: tmp.path, workerId: "../secret")
        try checkElevated(emptyLog.entries.isEmpty && emptyLog.rawTail.isEmpty, "Reject traversal in loadWorkerLogTail")

        let snap = ChannelReader.loadWorkerLogTail(channelDirPath: tmp.path, workerId: "ghost-w")
        try checkElevated(snap.entries.count == 6, "Expected 6 structured log entries (3 identical hooks coalesced), got \(snap.entries.count)")
        try checkElevated(snap.entries.contains(where: { $0.kind == "hook" && $0.summary.contains("×3") }), "Expected coalesced ×3 hook entry")
        try checkElevated(snap.entries.contains(where: { $0.kind == "error" && $0.isError && $0.summary.contains("403") }), "Expected parsed 403 error entry")
    }

    public static func testTaskActionRunnerChannelCLIBuildersMatchTrellisCLI() throws {
        let interruptArgs = TaskActionRunner.buildChannelInterruptArgs(
            channel: "bus",
            scope: .global,
            worker: "w1",
            asSender: "hud",
            textFilePath: "/tmp/msg.txt"
        )
        try checkElevated(
            interruptArgs == ["channel", "interrupt", "bus", "--as", "hud", "--to", "w1", "--scope", "global", "--text-file", "/tmp/msg.txt"],
            "Unexpected interrupt args: \(interruptArgs)"
        )

        let killArgs = TaskActionRunner.buildChannelKillArgs(
            channel: "bus",
            scope: .project,
            worker: "w1",
            force: true
        )
        try checkElevated(
            killArgs == ["channel", "kill", "bus", "--as", "w1", "--force"],
            "Unexpected kill args: \(killArgs)"
        )

        let sendArgs = TaskActionRunner.buildChannelSendArgs(
            channel: "bus",
            scope: .project,
            asSender: "hud",
            toWorkers: ["w1", "w2"],
            textFilePath: "/tmp/msg.txt"
        )
        try checkElevated(
            sendArgs == ["channel", "send", "bus", "--as", "hud", "--to", "w1,w2", "--text-file", "/tmp/msg.txt"],
            "Unexpected send args: \(sendArgs)"
        )

        let postArgs = TaskActionRunner.buildChannelPostArgs(
            channel: "board",
            scope: .global,
            asSender: "hud",
            thread: "contracts-mem",
            action: "comment",
            status: "closed",
            summary: "Done",
            textFilePath: "/tmp/c.txt"
        )
        try checkElevated(
            postArgs == ["channel", "post", "board", "comment", "--as", "hud", "--thread", "contracts-mem", "--scope", "global", "--status", "closed", "--summary", "Done", "--text-file", "/tmp/c.txt"],
            "Unexpected post args: \(postArgs)"
        )
    }

    public static func testWorkspaceChangeClassifierDetectsChannelSidecars() throws {
        let root = "/Users/demo/.trellis/channels"
        for file in [".seq", "w1.pid", "w1.worker-pid", "w1.inbox-cursor", "w1.log"] {
            let batch = WorkspaceChangeClassifier.classify(paths: ["\(root)/bucket/ch/\(file)"], channelsRoot: root)
            try checkElevated(batch.scope.contains(.channels), "Expected .channels scope for \(file)")
        }
    }

    public static func testContextManifestsAndTaskExecutionProjectorIsolation() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-proj-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let specDir = tmp.appendingPathComponent(".trellis/spec/core", isDirectory: true)
        let taskDir = tmp.appendingPathComponent(".trellis/tasks/01-02-parent", isDirectory: true)
        try fm.createDirectory(at: specDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: taskDir, withIntermediateDirectories: true)
        try "# Spec\n".write(to: specDir.appendingPathComponent("guide.md"), atomically: true, encoding: .utf8)
        let implJsonl = """
        {"file": ".trellis/spec/core/guide.md", "reason": "Core rule"}
        {"file": ".trellis/spec/core/missing.md", "reason": "Should flag missing"}
        """
        try implJsonl.write(to: taskDir.appendingPathComponent("implement.jsonl"), atomically: true, encoding: .utf8)

        let parent = TaskSnapshot(
            projectName: "proj",
            projectPath: tmp.path,
            dir: "01-02-parent",
            record: TaskRecord(id: "01-02-parent", title: "Parent", status: "in_progress", children: ["01-02-a", "01-02-b"]),
            phase: .execute,
            artifacts: TaskArtifacts(hasPrd: true, hasImplContextManifest: true, implContextCount: 2, checkContextCount: 0)
        )
        let childA = TaskSnapshot(
            projectName: "proj",
            projectPath: tmp.path,
            dir: "01-02-a",
            archived: true,
            record: TaskRecord(id: "01-02-a", title: "Child A", status: "completed", parent: "01-02-parent"),
            phase: .archive
        )
        let childB = TaskSnapshot(
            projectName: "proj",
            projectPath: tmp.path,
            dir: "01-02-b",
            record: TaskRecord(id: "01-02-b", title: "Child B", status: "in_progress", parent: "01-02-parent"),
            phase: .execute,
            artifacts: TaskArtifacts(hasPrd: true, prdRefs: ["01-02-a"])
        )

        let loaded = ProjectScanner.loadContextManifests(task: parent)
        try checkElevated(loaded.count == 2, "Expected 2 manifest items")
        try checkElevated(loaded[0].kind == .spec && loaded[0].existsOnDisk == true, "guide.md should exist as .spec")
        try checkElevated(loaded[1].existsOnDisk == false, "missing.md should flag existsOnDisk=false")

        let foreignActivity = ActivityEntry(
            timestamp: Date(),
            agent: .claude,
            sessionId: "s-foreign",
            projectPath: "/tmp/unrelated-project",
            taskId: "01-02-parent",
            toolName: "Bash",
            summary: "Foreign leak check"
        )
        let bucket = ChannelReader.projectKey(for: tmp.path)
        let linkedChannel = ChannelInfo(
            name: "parent-bus",
            scope: .project,
            projectKey: bucket,
            dirPath: "/tmp/parent-bus",
            type: .chat,
            taskRef: ".trellis/tasks/01-02-parent",
            workers: [
                ChannelWorkerState(workerId: "01-02-b", channelName: "parent-bus", lifecycle: .running, activity: .midTurn)
            ],
            recentMessages: [
                ChannelMessage(channelName: "parent-bus", seq: 1, timestamp: Date(), kind: "message", by: "coord", text: "Go!")
            ]
        )

        let proj = TaskExecutionProjector.project(
            task: parent,
            projectPath: tmp.path,
            allTasks: [parent, childA, childB],
            channels: [linkedChannel],
            activeSessions: [],
            recentActivities: [foreignActivity],
            specs: [],
            gitStatus: nil
        )
        try checkElevated(proj.linkedChannels.count == 1, "Expected 1 linked channel")
        try checkElevated(proj.subtaskItems.count == 2, "Expected 2 subtask items")
        let bItem = proj.subtaskItems.first(where: { $0.task.dir == "01-02-b" })
        try checkElevated(bItem?.dependencySlugs == ["01-02-a"], "Expected prdRefs dependency 01-02-a")
        try checkElevated(bItem?.matchedWorkers.count == 1, "Expected worker matched to child B")
        try checkElevated(!proj.executionStream.contains(where: { $0.source == .hook }), "Foreign hook activity must NOT leak")
        try checkElevated(proj.executionStream.contains(where: { $0.source == .channel }), "Linked channel event should appear in execution stream")

        // Finish-phase primary gate must be .archive
        let finishTask = TaskSnapshot(
            projectName: "proj",
            projectPath: tmp.path,
            dir: "01-03-fin",
            record: TaskRecord(id: "01-03-fin", title: "Finish", status: "in_progress"),
            phase: .finish,
            committedOnBranchCount: 2,
            isTaskBranchClean: true
        )
        let finProj = TaskExecutionProjector.project(
            task: finishTask,
            projectPath: tmp.path,
            allTasks: [finishTask],
            channels: [],
            activeSessions: [],
            recentActivities: [],
            specs: [],
            gitStatus: nil
        )
        try checkElevated(finProj.recommendedPrimaryGate == .archive, "Finish phase should recommend .archive")
    }
}

#if canImport(Testing)
@Test func channelReaderForumAliasesStatusEventsAndTimeline() throws {
    try TrellisCoreTestRunner.testChannelReaderForumAliasesStatusEventsAndTimeline()
}

@Test func channelReaderSidecarGhostDetectionAndLogTailParsing() throws {
    try TrellisCoreTestRunner.testChannelReaderSidecarGhostDetectionAndLogTailParsing()
}

@Test func taskActionRunnerChannelCLIBuildersMatchTrellisCLI() throws {
    try TrellisCoreTestRunner.testTaskActionRunnerChannelCLIBuildersMatchTrellisCLI()
}

@Test func workspaceChangeClassifierDetectsChannelSidecars() throws {
    try TrellisCoreTestRunner.testWorkspaceChangeClassifierDetectsChannelSidecars()
}

@Test func contextManifestsAndTaskExecutionProjectorIsolation() throws {
    try TrellisCoreTestRunner.testContextManifestsAndTaskExecutionProjectorIsolation()
}
#endif
