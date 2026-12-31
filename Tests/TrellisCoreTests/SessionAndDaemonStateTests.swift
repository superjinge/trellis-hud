import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertDaemon(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testSessionRegistryStaleGraceWindowAndSameSecondOrdering() throws {
        var registry = SessionRegistry(activeTimeoutSeconds: 300, registeredTimeoutSeconds: 90)
        let project = "/tmp/daemon-session-proj"

        registry.apply(HookEvent(
            sessionId: "s1",
            agentKind: "claude",
            project: project,
            taskId: "12-01-task",
            eventName: "PreToolUse",
            timestamp: 1000
        ))

        // At 1300 (age 300 == activeTimeoutSeconds), session stays working.
        try assertDaemon(
            !registry.prune(now: Date(timeIntervalSince1970: 1300)),
            "Session at exact activeTimeoutSeconds should stay active"
        )
        try assertDaemon(registry.sessions["s1"]?.status == .working, "Expected working")

        // At 1301, enters .stale and records staleSince = 1301.
        try assertDaemon(
            registry.prune(now: Date(timeIntervalSince1970: 1301)),
            "Session exceeding activeTimeoutSeconds should become stale"
        )
        try assertDaemon(registry.sessions["s1"]?.status == .stale, "Expected .stale")
        try assertDaemon(
            registry.sessions["s1"]?.staleSince == Date(timeIntervalSince1970: 1301),
            "Expected staleSince = 1301"
        )

        // Survives throughout registeredTimeoutSeconds (90s) after staleSince.
        try assertDaemon(
            !registry.prune(now: Date(timeIntervalSince1970: 1391)),
            "Stale session must survive full registeredTimeoutSeconds grace window"
        )
        try assertDaemon(registry.sessions["s1"] != nil, "Session must still exist at staleSince + 90s")

        // Pruned only after staleSince + registeredTimeoutSeconds.
        try assertDaemon(
            registry.prune(now: Date(timeIntervalSince1970: 1392)),
            "Stale session should prune after grace window expires"
        )
        try assertDaemon(registry.sessions["s1"] == nil, "Expected session removed")

        // Recovery clears staleSince, empty taskId clears taskId, permission_completed is .done.
        registry.apply(HookEvent(
            sessionId: "s2",
            agentKind: "codex",
            project: project,
            taskId: "12-02-task",
            eventName: "PreToolUse",
            timestamp: 2000
        ))
        _ = registry.prune(now: Date(timeIntervalSince1970: 2305))
        try assertDaemon(registry.sessions["s2"]?.staleSince != nil, "Expected staleSince set")

        let acceptedStart = registry.apply(HookEvent(
            sessionId: "s2",
            agentKind: "codex",
            project: project,
            taskId: "",
            eventName: "permission_completed",
            timestamp: 2310
        ))
        try assertDaemon(acceptedStart, "permission_completed should be accepted")
        try assertDaemon(registry.sessions["s2"]?.status == .done, "permission_completed must classify as .done")
        try assertDaemon(registry.sessions["s2"]?.staleSince == nil, "New event must clear staleSince")
        try assertDaemon(registry.sessions["s2"]?.taskId == nil, "Explicit empty taskId must clear taskId")

        // Same-second UserPromptSubmit supersedes terminal Stop while late PreToolUse is rejected.
        let latePre = registry.apply(HookEvent(
            sessionId: "s2",
            agentKind: "codex",
            project: project,
            eventName: "PreToolUse",
            timestamp: 2310
        ))
        try assertDaemon(!latePre, "Same-second PreToolUse must not overwrite terminal event")

        let promptStart = registry.apply(HookEvent(
            sessionId: "s2",
            agentKind: "codex",
            project: project,
            eventName: "UserPromptSubmit",
            timestamp: 2310
        ))
        try assertDaemon(promptStart, "Same-second UserPromptSubmit must start new turn after terminal event")
        try assertDaemon(registry.sessions["s2"]?.status == .working, "Expected .working after UserPromptSubmit")

        // Legacy AgentSessionState JSON without staleSince decodes cleanly.
        let legacyJSON = """
        {
          "sessionId": "legacy-1",
          "agent": "claude",
          "projectPath": "/tmp/a",
          "status": "working",
          "eventName": "PreToolUse",
          "startedAt": 1000,
          "updatedAt": 1005,
          "recentActivities": []
        }
        """
        let decoded = try JSONDecoder().decode(AgentSessionState.self, from: Data(legacyJSON.utf8))
        try assertDaemon(decoded.staleSince == nil, "Legacy AgentSessionState JSON should decode staleSince as nil")
    }

    public static func testFocusEngineHoldClockAntiPingPongAndNoSplitBrain() throws {
        let base = Date(timeIntervalSince1970: 1_000)
        let projA = "/tmp/focus-a"
        let projB = "/tmp/focus-b"

        let taskA = TaskSnapshot(
            projectName: "a",
            projectPath: projA,
            dir: "12-01-a",
            record: TaskRecord(id: "12-01-a", title: "A", status: "in_progress"),
            mtime: base.addingTimeInterval(7)
        )
        let taskB = TaskSnapshot(
            projectName: "b",
            projectPath: projB,
            dir: "12-02-b",
            record: TaskRecord(id: "12-02-b", title: "B", status: "in_progress"),
            mtime: base.addingTimeInterval(7)
        )

        var registry = SessionRegistry()
        registry.apply(HookEvent(
            sessionId: "sa",
            agentKind: "claude",
            project: projA,
            taskId: "12-01-a",
            eventName: "PreToolUse",
            timestamp: 1_007
        ))
        registry.apply(HookEvent(
            sessionId: "sb",
            agentKind: "codex",
            project: projB,
            taskId: "12-02-b",
            eventName: "PreToolUse",
            timestamp: 1_007
        ))

        // Equal score never ping-pongs even after hold window elapses.
        let equalSnap = FocusEngine.buildFocusSnapshot(
            tasks: [taskA, taskB],
            registry: registry,
            previousFocusKey: taskA.id,
            now: base.addingTimeInterval(20),
            focusAcquiredAt: base
        )
        try assertDaemon(equalSnap.focusedTaskKey == taskA.id, "Equal score challenger must not steal focus")

        // focusAcquiredAt decouples hold clock from lastChangedAt.
        let doneTaskA = TaskSnapshot(
            projectName: "a",
            projectPath: projA,
            dir: "12-01-a",
            record: TaskRecord(id: "12-01-a", title: "A", status: "completed"),
            mtime: base.addingTimeInterval(7)
        )
        let currentCand = FocusEngine.TaskCandidate(
            task: doneTaskA,
            session: nil,
            status: .done,
            score: 300,
            lastChangedAt: base.addingTimeInterval(7)
        )
        let challengerCand = FocusEngine.TaskCandidate(
            task: taskB,
            session: registry.sessions["sb"],
            status: .working,
            score: 500,
            lastChangedAt: base.addingTimeInterval(7)
        )
        try assertDaemon(
            FocusEngine.shouldHoldFocus(
                current: currentCand,
                candidate: challengerCand,
                now: base.addingTimeInterval(2),
                focusAcquiredAt: base
            ),
            "Should hold .done focus when focusAcquiredAt age <= 3s"
        )
        try assertDaemon(
            !FocusEngine.shouldHoldFocus(
                current: currentCand,
                candidate: challengerCand,
                now: base.addingTimeInterval(4),
                focusAcquiredAt: base
            ),
            "Should release .done focus when focusAcquiredAt age > 3s even if lastChangedAt is recent"
        )

        // Urgent session on another project aligns focused target (zero split-brain).
        var urgentRegistry = SessionRegistry()
        urgentRegistry.apply(HookEvent(
            sessionId: "sa",
            agentKind: "claude",
            project: projA,
            taskId: "12-01-a",
            eventName: "PreToolUse",
            timestamp: 1_001
        ))
        urgentRegistry.apply(HookEvent(
            sessionId: "sb-urgent",
            agentKind: "codex",
            project: projB,
            eventName: "permission_request",
            timestamp: 1_002
        ))
        let urgentSnap = FocusEngine.buildFocusSnapshot(
            tasks: [taskA],
            registry: urgentRegistry,
            previousFocusKey: taskA.id,
            now: base.addingTimeInterval(5)
        )
        try assertDaemon(urgentSnap.status == .waitingPermission, "Expected global waitingPermission status")
        try assertDaemon(urgentSnap.focusedSessionId == "sb-urgent", "Focused session must match urgent session")
        try assertDaemon(
            urgentSnap.focusedProjectPath == ConfigStore.normalizePath(projB),
            "Focused project must match urgent session project"
        )
        try assertDaemon(urgentSnap.focusedTaskKey == nil, "Unlinked urgent session must clear focusedTaskKey")

        // Live session overrides task.isDone and record.status check is case-insensitive.
        try assertDaemon(
            FocusEngine.deriveTaskStatus(task: doneTaskA, session: registry.sessions["sa"]) == .working,
            "Active working session must override task.isDone"
        )
        let upperFailed = TaskSnapshot(
            projectName: "a",
            projectPath: projA,
            dir: "12-03-fail",
            record: TaskRecord(id: "12-03-fail", title: "Fail", status: "FAILED")
        )
        try assertDaemon(
            FocusEngine.deriveTaskStatus(task: upperFailed, session: nil) == .failed,
            "Uppercase FAILED record status must derive .failed"
        )
    }

    public static func testSpecBudgetsInlineCommentsConfigStoreAndArchiveSafety() throws {
        // 1. CJK softMaxChars is NOT clamped to hardMaxBytes.
        let limits = SpecBudgetLimits(hardMaxBytes: 500, softMaxChars: 9_400)
        try assertDaemon(limits.hardMaxBytes == 500, "Expected hardMaxBytes = 500")
        try assertDaemon(limits.softMaxChars == 9_400, "softMaxChars must not be clamped to hardMaxBytes")

        // 2. Inline HTML comments do not drop substantive spec lines.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-daemon-fixes-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let specDir = tmp.appendingPathComponent(".trellis/spec/backend", isDirectory: true)
        try fm.createDirectory(at: specDir, withIntermediateDirectories: true)
        let specContent = """
        # Rules
        Rule 1 <!-- inline note -->
        Rule 2 <!-- another -->
        Rule 3 <!-- keep -->
        Rule 4 <!-- keep -->
        Rule 5 <!-- keep -->
        """
        try specContent.write(to: specDir.appendingPathComponent("rules.md"), atomically: true, encoding: .utf8)
        let specs = SpecAndGitAnalyzer.scanSpecs(projectPath: tmp.path)
        try assertDaemon(
            specs.first?.isEmptyTemplate == false,
            "Substantive lines with inline HTML comments must not be marked empty template"
        )

        // 3. ConfigStore clamps edgeVerticalRatio (including NaN/Inf) and serializes RMW safely.
        let configDir = tmp.appendingPathComponent("hud-config", isDirectory: true)
        let store = ConfigStore(configDir: configDir)
        let invalid = HUDConfig(edgeVerticalRatio: .nan)
        try store.save(invalid)
        let reloadedNaN = try store.loadStrict()
        try assertDaemon(reloadedNaN.edgeVerticalRatio == 0.35, "NaN edgeVerticalRatio must sanitize to 0.35")

        try store.save(HUDConfig(edgeVerticalRatio: 5.0))
        try assertDaemon(try store.loadStrict().edgeVerticalRatio == 0.92, "High ratio must clamp to 0.92")
        try store.save(HUDConfig(edgeVerticalRatio: -2.0))
        try assertDaemon(try store.loadStrict().edgeVerticalRatio == 0.08, "Low ratio must clamp to 0.08")

        // Concurrent addRoot calls must not lose updates.
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "config.rmw.test", attributes: .concurrent)
        for i in 0..<8 {
            let rootDir = tmp.appendingPathComponent("root-\(i)", isDirectory: true)
            try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
            group.enter()
            queue.async {
                _ = try? store.addRoot(rootDir.path)
                group.leave()
            }
        }
        group.wait()
        let finalConfig = try store.loadStrict()
        try assertDaemon(finalConfig.roots.count == 8, "Expected all 8 roots preserved under locked RMW, got \(finalConfig.roots.count)")

        // 4. TaskActionRunner never drops --no-commit when archiving.
        try assertDaemon(
            TaskActionRunner.archiveFlagProfiles.allSatisfy { $0.contains("--no-commit") },
            "Every archive flag profile must preserve --no-commit"
        )
        try assertDaemon(
            !TaskActionRunner.archiveFlagProfiles.contains([]),
            "Archive flag profiles must never include empty [] fallback"
        )

        // 5. HookEventParser prefers .runtime/sessions project task over stale .current-task
        //    and enforces delimiter-safe session stem matching.
        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        let taskA = repo.appendingPathComponent(".trellis/tasks/12-01-current", isDirectory: true)
        let taskB = repo.appendingPathComponent(".trellis/tasks/12-02-runtime", isDirectory: true)
        let sessionsDir = repo.appendingPathComponent(".trellis/.runtime/sessions", isDirectory: true)
        try fm.createDirectory(at: taskA, withIntermediateDirectories: true)
        try fm.createDirectory(at: taskB, withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try "12-01-current\n".write(to: repo.appendingPathComponent(".trellis/.current-task"), atomically: true, encoding: .utf8)
        try #"{"current_task":"12-02-runtime","last_seen_at":"2026-12-31T00:00:00Z"}"#.write(
            to: sessionsDir.appendingPathComponent("claude_abc123.json"),
            atomically: true,
            encoding: .utf8
        )
        // Session "123" must NOT falsely suffix-match "claude_abc123.json"; should fall back to runtimeTaskForProject.
        let parsedOther = try HookEventParser.parsePayload(
            #"{"session_id":"123","cwd":"\#(repo.path)","hook_event_name":"PreToolUse"}"#
        )
        try assertDaemon(
            parsedOther.taskId == "12-02-runtime",
            "Expected runtimeTaskForProject (12-02-runtime) ahead of .current-task, got \(parsedOther.taskId ?? "nil")"
        )
        // Matching session with deleted task dir must be ignored.
        try #"{"current_task":"12-99-missing","last_seen_at":"2026-12-31T01:00:00Z"}"#.write(
            to: sessionsDir.appendingPathComponent("claude_dead.json"),
            atomically: true,
            encoding: .utf8
        )
        let parsedDead = try HookEventParser.parsePayload(
            #"{"session_id":"dead","cwd":"\#(repo.path)","hook_event_name":"PreToolUse"}"#
        )
        try assertDaemon(
            parsedDead.taskId == "12-02-runtime",
            "Missing task dir in runtime session must be skipped, got \(parsedDead.taskId ?? "nil")"
        )

        // Path-traversal current_task values must be rejected rather than leaving `.trellis/tasks/`.
        try #"{"current_task":"12-../../.runtime","last_seen_at":"2026-12-31T02:00:00Z"}"#.write(
            to: sessionsDir.appendingPathComponent("claude_traversal.json"),
            atomically: true,
            encoding: .utf8
        )
        let parsedTraversal = try HookEventParser.parsePayload(
            #"{"session_id":"traversal","cwd":"\#(repo.path)","hook_event_name":"PreToolUse"}"#
        )
        try assertDaemon(
            parsedTraversal.taskId == "12-02-runtime",
            "Traversal current_task must be rejected, got \(parsedTraversal.taskId ?? "nil")"
        )

        // 6. UnixSocketProtocol.drainQueue discards corrupt JSON and invalid UTF-8 cleanly while delivering valid events.
        let inbox = tmp.appendingPathComponent("inbox", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let validEvt = HookEvent(sessionId: "q1", project: repo.path, eventName: "Stop", timestamp: 42)
        try assertDaemon(UnixSocketProtocol.enqueue(validEvt, queueDir: inbox), "Expected enqueue success")
        try "{not-valid-json".write(
            to: inbox.appendingPathComponent("9998-corrupt.json"),
            atomically: true,
            encoding: .utf8
        )
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(
            to: inbox.appendingPathComponent("9999-invalid-utf8.json")
        )
        let drained = UnixSocketProtocol.drainQueue(dir: inbox)
        try assertDaemon(drained.count == 1 && drained[0].sessionId == "q1", "Expected 1 valid drained event")
        let remaining = (try? fm.contentsOfDirectory(atPath: inbox.path)) ?? []
        try assertDaemon(remaining.isEmpty, "Inbox should be empty after draining valid, corrupt JSON, and invalid UTF-8, got \(remaining)")
    }

    public static func testTaskActionRunnerRejectsArchiveWithoutNoCommitSupport() throws {
        let box = LockedProfilesBox()
        let resultBox = LockedResultBox()
        let sem = DispatchSemaphore(value: 0)
        Task {
            let res = await TaskActionRunner.runArchiveWithFallback { flags in
                box.append(flags)
                return ActionResult(
                    success: false,
                    action: .archive,
                    exitCode: 2,
                    stderr: "error: unrecognized arguments: \(flags.joined(separator: " "))",
                    message: "unrecognized arguments"
                )
            }
            resultBox.set(res)
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 5) == .success, let result = resultBox.get() else {
            throw Failure(message: "Timed out waiting for runArchiveWithFallback")
        }
        let seenProfiles = box.get()
        try assertDaemon(!result.success, "Archive must fail when task.py does not support --no-commit")
        try assertDaemon(
            result.message.contains("--no-commit"),
            "Failure message should explain missing --no-commit support, got \(result.message)"
        )
        try assertDaemon(
            seenProfiles == [["--no-commit", "--skip-branch-validation"], ["--no-commit"]],
            "Expected only --no-commit fallback profiles, got \(seenProfiles)"
        )
    }

    private final class LockedResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ActionResult?

        func set(_ item: ActionResult) {
            lock.lock()
            value = item
            lock.unlock()
        }

        func get() -> ActionResult? {
            lock.lock()
            let copy = value
            lock.unlock()
            return copy
        }
    }

    private final class LockedProfilesBox: @unchecked Sendable {
        private let lock = NSLock()
        private var profiles: [[String]] = []

        func append(_ item: [String]) {
            lock.lock()
            profiles.append(item)
            lock.unlock()
        }

        func get() -> [[String]] {
            lock.lock()
            let copy = profiles
            lock.unlock()
            return copy
        }
    }
}

#if canImport(Testing)
@Test func sessionRegistryStaleGraceWindowAndSameSecondOrdering() throws {
    try TrellisCoreTestRunner.testSessionRegistryStaleGraceWindowAndSameSecondOrdering()
}

@Test func focusEngineHoldClockAntiPingPongAndNoSplitBrain() throws {
    try TrellisCoreTestRunner.testFocusEngineHoldClockAntiPingPongAndNoSplitBrain()
}

@Test func specBudgetsInlineCommentsConfigStoreAndArchiveSafety() throws {
    try TrellisCoreTestRunner.testSpecBudgetsInlineCommentsConfigStoreAndArchiveSafety()
}

@Test func taskActionRunnerRejectsArchiveWithoutNoCommitSupport() throws {
    try TrellisCoreTestRunner.testTaskActionRunnerRejectsArchiveWithoutNoCommitSupport()
}
#endif
