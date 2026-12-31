import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertGolden(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    private static var goldenFixturesDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/golden", isDirectory: true)
    }

    private static func loadGoldenJSON(_ name: String) throws -> [String: Any] {
        let url = goldenFixturesDir.appendingPathComponent(name)
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(message: "Invalid JSON object in \(name)")
        }
        guard (obj["schemaVersion"] as? Int) == 1 else {
            throw Failure(message: "Unexpected schemaVersion in \(name)")
        }
        return obj
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Asserts mirrored golden fixtures match sibling `../Trellis/contracts/golden/` byte-for-byte
    /// whenever the sibling repository (or `TRELLIS_GOLDEN_DIR`) is present.
    public static func testGoldenFixturesStayInSyncWithSiblingTrellisRepo() throws {
        let fm = FileManager.default
        let envOverride = ProcessInfo.processInfo.environment["TRELLIS_GOLDEN_DIR"]
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let siblingDir = envOverride.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? repoRoot.deletingLastPathComponent().appendingPathComponent("Trellis/contracts/golden", isDirectory: true)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: siblingDir.path, isDirectory: &isDir), isDir.boolValue else {
            return
        }

        let localFiles = try fm.contentsOfDirectory(atPath: goldenFixturesDir.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        let siblingFiles = try fm.contentsOfDirectory(atPath: siblingDir.path)
            .filter { $0.hasSuffix(".json") }
            .sorted()
        try assertGolden(localFiles == siblingFiles, "Golden fixture file set drifted: local=\(localFiles) sibling=\(siblingFiles)")

        for name in localFiles {
            let localBytes = try Data(contentsOf: goldenFixturesDir.appendingPathComponent(name))
            let siblingBytes = try Data(contentsOf: siblingDir.appendingPathComponent(name))
            try assertGolden(localBytes == siblingBytes, "Golden fixture drifted byte-for-byte: \(name)")
        }
    }

    public static func testGoldenTaskHierarchyContract() throws {
        let obj = try loadGoldenJSON("task-hierarchy-v1.json")
        let project = "/tmp/golden-hierarchy"

        // 1. displayStatus, effectivePhase, and childrenProgress
        let displayCases = obj["displayStatusCases"] as? [[String: Any]] ?? []
        try assertGolden(!displayCases.isEmpty, "Missing displayStatusCases")
        for c in displayCases {
            let id = c["id"] as? String ?? "?"
            let p = c["parent"] as? [String: Any] ?? [:]
            let parentDir = p["dir"] as? String ?? ""
            let parentStatus = p["status"] as? String ?? "planning"
            let parentChildren = p["children"] as? [String] ?? []
            let parentSnap = TaskSnapshot(
                projectName: "demo",
                projectPath: project,
                dir: parentDir,
                archived: p["archived"] as? Bool ?? false,
                record: TaskRecord(id: parentDir, title: parentDir, status: parentStatus, children: parentChildren)
            )
            var allTasks = [parentSnap]
            for ch in c["children"] as? [[String: Any]] ?? [] {
                let chDir = ch["dir"] as? String ?? ""
                let chArchived = ch["archived"] as? Bool ?? false
                let snapDir = chArchived ? "archive/2026-12/\(chDir)" : chDir
                allTasks.append(
                    TaskSnapshot(
                        projectName: "demo",
                        projectPath: project,
                        dir: snapDir,
                        archived: chArchived,
                        record: TaskRecord(
                            id: chDir,
                            title: chDir,
                            status: ch["status"] as? String ?? "planning",
                            parent: ch["parent"] as? String
                        )
                    )
                )
            }
            let gotStatus = TaskHierarchy.displayStatus(for: parentSnap, allTasks: allTasks)
            let expectedStatus = c["expectedDisplayStatus"] as? String ?? ""
            try assertGolden(gotStatus == expectedStatus, "\(id): expected displayStatus=\(expectedStatus), got \(gotStatus)")

            let (gotPhase, _) = TaskHierarchy.effectivePhaseAndWarning(for: parentSnap, allTasks: allTasks)
            let expectedPhaseRaw = c["expectedEffectivePhase"] as? String ?? ""
            try assertGolden(gotPhase.rawValue == expectedPhaseRaw, "\(id): expected phase=\(expectedPhaseRaw), got \(gotPhase.rawValue)")

            let gotProgress = TaskHierarchy.childrenProgress(for: parentSnap, in: allTasks)
            let expectedCompleted = c["expectedCompleted"] as? Int ?? -1
            let expectedTotal = c["expectedTotal"] as? Int ?? -1
            try assertGolden(
                gotProgress == TaskChildrenProgress(completed: expectedCompleted, total: expectedTotal),
                "\(id): expected progress \(expectedCompleted)/\(expectedTotal), got \(String(describing: gotProgress))"
            )
        }

        // 2. Umbrella empty-manifest warning suppression
        if let umbrella = obj["umbrellaWarningSuppression"] as? [String: Any],
           let warnText = umbrella["warningText"] as? String,
           let expectSuppressed = umbrella["expectSuppressedForUmbrella"] as? Bool {
            let parentSnap = TaskSnapshot(
                projectName: "demo",
                projectPath: project,
                dir: "12-90-umbrella",
                record: TaskRecord(id: "12-90-umbrella", title: "Umbrella", status: "planning", children: ["12-91-c"]),
                phase: .plan,
                phaseWarning: warnText
            )
            let (_, gotWarning) = TaskHierarchy.effectivePhaseAndWarning(for: parentSnap, allTasks: [parentSnap])
            try assertGolden((gotWarning == nil) == expectSuppressed, "Umbrella warning suppression mismatch: \(String(describing: gotWarning))")
        }

        // 3. Cycle safety
        let cycleCases = obj["cycleCases"] as? [[String: Any]] ?? []
        for cc in cycleCases {
            let id = cc["id"] as? String ?? "?"
            let nodes = (cc["nodes"] as? [[String: Any]] ?? []).map { n in
                let dir = n["dir"] as? String ?? ""
                return TaskSnapshot(
                    projectName: "demo",
                    projectPath: project,
                    dir: dir,
                    record: TaskRecord(
                        id: dir,
                        title: dir,
                        status: n["status"] as? String ?? "planning",
                        children: n["children"] as? [String] ?? [],
                        parent: n["parent"] as? String
                    )
                )
            }
            let ordered = TaskHierarchy.orderedForDisplay(nodes).map(\.dir).sorted()
            let expected = (cc["expectedAllDirs"] as? [String] ?? []).sorted()
            try assertGolden(ordered == expected, "\(id): expected \(expected), got \(ordered)")
        }
    }

    public static func testGoldenWorktreeRootsContract() throws {
        let obj = try loadGoldenJSON("worktree-roots-v1.json")
        let fm = FileManager.default

        for layout in obj["layouts"] as? [[String: Any]] ?? [] {
            let id = layout["id"] as? String ?? "?"
            let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-golden-wt-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: tmp) }
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

            for d in layout["dirs"] as? [String] ?? [] {
                try fm.createDirectory(at: tmp.appendingPathComponent(d, isDirectory: true), withIntermediateDirectories: true)
            }
            for (rel, content) in layout["files"] as? [String: String] ?? [:] {
                let url = tmp.appendingPathComponent(rel)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try content.write(to: url, atomically: true, encoding: .utf8)
            }
            for (rel, target) in layout["symlinks"] as? [String: String] ?? [:] {
                let url = tmp.appendingPathComponent(rel)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target)
            }

            for q in layout["queries"] as? [[String: Any]] ?? [] {
                let qPath = q["path"] as? String ?? ""
                let resolved = WorktreeResolver.resolveTrellisProject(for: tmp.appendingPathComponent(qPath).path)
                let expCode = q["expectedCodeRoot"] as? String
                let expTrellis = q["expectedTrellisRoot"] as? String
                let expLinked = q["expectedIsLinkedWorktree"] as? Bool ?? false
                if let expCode, let expTrellis {
                    let expected = ResolvedTrellisProject(
                        codeRoot: ConfigStore.normalizePath(tmp.appendingPathComponent(expCode).path),
                        trellisRoot: ConfigStore.normalizePath(tmp.appendingPathComponent(expTrellis).path),
                        isLinkedWorktree: expLinked
                    )
                    try assertGolden(resolved == expected, "\(id):\(qPath): expected \(expected), got \(String(describing: resolved))")
                } else {
                    try assertGolden(resolved == nil, "\(id):\(qPath): expected nil, got \(String(describing: resolved))")
                }
            }
        }

        for b in obj["familyBoundaryCases"] as? [[String: Any]] ?? [] {
            let family = b["family"] as? [String] ?? []
            let candidate = b["candidate"] as? String ?? ""
            let expected = b["expected"] as? Bool ?? false
            let got = WorktreeResolver.isPath(candidate, inFamily: family)
            try assertGolden(got == expected, "familyBoundary(\(candidate), \(family)): expected \(expected), got \(got)")
        }
    }

    public static func testGoldenHookEventsContract() throws {
        let obj = try loadGoldenJSON("hook-events-v1.json")

        for c in obj["stdoutPolicyCases"] as? [[String: Any]] ?? [] {
            let agent = c["agent"] as? String
            let event = c["event"] as? String
            let expected = c["expected"] as? String
            let got = HookResponsePolicy.stdoutResponse(agent: agent, eventName: event)
            try assertGolden(got == expected, "stdoutPolicy(\(agent ?? "nil"), \(event ?? "nil")): expected \(expected ?? "nil"), got \(got ?? "nil")")
        }

        for c in obj["classifyToolCases"] as? [[String: Any]] ?? [] {
            let toolName = c["toolName"] as? String ?? ""
            let command = c["command"] as? String ?? ""
            let skill = c["skill"] as? String ?? ""
            let subagent = c["subagentType"] as? String
            let expected = c["expected"] as? String
            let input = subagent.map { ToolActivityInput(subagentType: $0) }
            let got = HookEventParser.classifyTool(toolName: toolName, command: command, skill: skill, toolInput: input)?.rawValue
            try assertGolden(got == expected, "classifyTool(\(toolName), \(command), \(skill)): expected \(expected ?? "nil"), got \(got ?? "nil")")
        }

        for c in obj["extractTaskDirCases"] as? [[String: Any]] ?? [] {
            let text = c["text"] as? String ?? ""
            let expected = c["expected"] as? String
            let got = HookEventParser.extractTaskDir(from: text)
            try assertGolden(got == expected, "extractTaskDir(\(text)): expected \(expected ?? "nil"), got \(got ?? "nil")")
        }

        for c in obj["timestampCases"] as? [[String: Any]] ?? [] {
            let raw = (c["raw"] as? NSNumber)?.int64Value ?? 0
            let expected = (c["expectedSeconds"] as? NSNumber)?.int64Value ?? 0
            let payload = #"{"session_id":"s1","cwd":"/tmp","timestamp":\#(raw)}"#
            let ev = try HookEventParser.parsePayload(payload)
            try assertGolden(ev.timestamp == expected, "timestamp(\(raw)): expected \(expected), got \(ev.timestamp)")
        }

        for c in obj["multiWorkspaceSelectionCases"] as? [[String: Any]] ?? [] {
            let id = c["id"] as? String ?? "?"
            let roots = c["workspaceRoots"] as? [String] ?? []
            let fp = c["filePath"] as? String
            let cmd = c["command"] as? String ?? ""
            let expectedSuffix = c["expectedRootSuffix"] as? String ?? ""
            var payload: [String: Any] = [
                "session_id": "s1",
                "workspace_roots": roots,
                "tool_name": fp != nil ? "Edit" : "Bash",
            ]
            var toolInput: [String: Any] = [:]
            if let fp { toolInput["file_path"] = fp }
            if !cmd.isEmpty { toolInput["command"] = cmd }
            payload["tool_input"] = toolInput
            let data = try JSONSerialization.data(withJSONObject: payload)
            let ev = try HookEventParser.parsePayload(String(decoding: data, as: UTF8.self))
            try assertGolden(ev.project.hasSuffix(expectedSuffix), "\(id): expected project suffix \(expectedSuffix), got \(ev.project)")
        }
    }

    public static func testGoldenWorkflowSelectionAndUTF8Contract() throws {
        let obj = try loadGoldenJSON("workflow-selection-v1.json")
        let fm = FileManager.default

        for c in obj["precedenceCases"] as? [[String: Any]] ?? [] {
            let id = c["id"] as? String ?? "?"
            let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-golden-wf-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: tmp) }
            let workflowsDir = tmp.appendingPathComponent(".trellis/workflows", isDirectory: true)
            try fm.createDirectory(at: workflowsDir, withIntermediateDirectories: true)

            for v in c["existingVariants"] as? [String] ?? [] {
                try "# \(v)\n".write(to: workflowsDir.appendingPathComponent("\(v).md"), atomically: true, encoding: .utf8)
            }
            if c["hasGlobalWorkflow"] as? Bool == true {
                try "# global\n".write(to: tmp.appendingPathComponent(".trellis/workflow.md"), atomically: true, encoding: .utf8)
            }
            let configYaml = c["configYaml"] as? String ?? ""
            try configYaml.write(to: tmp.appendingPathComponent(".trellis/config.yaml"), atomically: true, encoding: .utf8)
            let configWf = ProjectScanner.readConfigDefaultWorkflow(projectPath: tmp.path)
            let (def, warn) = WorkflowParser.resolveWorkflowDefinition(
                projectPath: tmp.path,
                taskWorkflow: c["taskWorkflow"] as? String,
                developerWorkflow: c["developerWorkflow"] as? String,
                configWorkflow: configWf
            )
            let expId = c["expectedId"] as? String
            let expSource = c["expectedSourcePath"] as? String ?? ""
            let expWarn = c["expectWarning"] as? Bool ?? false
            try assertGolden(def.id == expId, "\(id): expected id \(expId ?? "nil"), got \(def.id ?? "nil")")
            try assertGolden(def.sourcePath == expSource, "\(id): expected sourcePath \(expSource), got \(def.sourcePath)")
            try assertGolden((warn != nil) == expWarn, "\(id): expected warn=\(expWarn), got \(String(describing: warn))")
        }

        for bc in obj["specBudgetCases"] as? [[String: Any]] ?? [] {
            let id = bc["id"] as? String ?? "?"
            let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-golden-budget-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: tmp) }
            try fm.createDirectory(at: tmp.appendingPathComponent(".trellis", isDirectory: true), withIntermediateDirectories: true)
            try (bc["configYaml"] as? String ?? "").write(to: tmp.appendingPathComponent(".trellis/config.yaml"), atomically: true, encoding: .utf8)
            let limits = SpecAndGitAnalyzer.readSpecBudgetLimits(projectPath: tmp.path)
            let expHard = bc["expectedHardMaxBytes"] as? Int ?? -1
            let expSoft = bc["expectedSoftMaxChars"] as? Int ?? -1
            try assertGolden(
                limits.hardMaxBytes == expHard && limits.softMaxChars == expSoft,
                "\(id): expected (\(expHard), \(expSoft)), got (\(limits.hardMaxBytes), \(limits.softMaxChars))"
            )
        }

        for uc in obj["utf8TruncationCases"] as? [[String: Any]] ?? [] {
            let id = uc["id"] as? String ?? "?"
            let input = uc["input"] as? String ?? ""
            let cap = uc["cap"] as? Int ?? 0
            let expectedHex = uc["expectedHex"] as? String ?? ""
            let truncated = ProjectScanner.truncateUTF8(Data(input.utf8), maxBytes: cap)
            let gotHex = hexString(truncated)
            try assertGolden(gotHex == expectedHex, "utf8(\(id)): expected \(expectedHex), got \(gotHex)")
            try assertGolden(String(data: truncated, encoding: .utf8) != nil, "utf8(\(id)): invalid UTF-8 output")
        }
    }

    public static func testGoldenSessionLifecycleContract() throws {
        let obj = try loadGoldenJSON("session-lifecycle-v1.json")

        // 1. Stale grace window & recovery
        for sc in obj["staleGraceCases"] as? [[String: Any]] ?? [] {
            let id = sc["id"] as? String ?? "?"
            let activeTimeout = (sc["activeTimeoutSeconds"] as? NSNumber)?.doubleValue ?? 300
            let registeredTimeout = (sc["registeredTimeoutSeconds"] as? NSNumber)?.doubleValue ?? 90
            var registry = SessionRegistry(
                activeTimeoutSeconds: activeTimeout,
                registeredTimeoutSeconds: registeredTimeout
            )

            let initObj = sc["initialEvent"] as? [String: Any] ?? [:]
            let sessionId = initObj["sessionId"] as? String ?? "s"
            registry.apply(HookEvent(
                sessionId: sessionId,
                agentKind: initObj["agentKind"] as? String ?? "unknown",
                project: initObj["project"] as? String ?? "/tmp",
                eventName: initObj["eventName"] as? String ?? "PreToolUse",
                timestamp: (initObj["timestamp"] as? NSNumber)?.int64Value ?? 0
            ))

            if let checks = sc["checks"] as? [[String: Any]] {
                for chk in checks {
                    let nowTs = (chk["now"] as? NSNumber)?.doubleValue ?? 0
                    _ = registry.prune(now: Date(timeIntervalSince1970: nowTs))
                    let expectedRetained = chk["expectedRetained"] as? Bool ?? false
                    let session = registry.sessions[sessionId]
                    try assertGolden((session != nil) == expectedRetained, "\(id)@\(nowTs): retained mismatch")
                    if let expectedStatus = chk["expectedStatus"] as? String {
                        try assertGolden(session?.status.rawValue == expectedStatus, "\(id)@\(nowTs): status expected \(expectedStatus), got \(session?.status.rawValue ?? "nil")")
                    }
                    if let expectedStaleSince = (chk["expectedStaleSince"] as? NSNumber)?.doubleValue {
                        try assertGolden(session?.staleSince == Date(timeIntervalSince1970: expectedStaleSince), "\(id)@\(nowTs): staleSince mismatch")
                    } else {
                        try assertGolden(session?.staleSince == nil, "\(id)@\(nowTs): expected nil staleSince")
                    }
                }
            } else if let staleAt = (sc["staleAt"] as? NSNumber)?.doubleValue,
                      let recObj = sc["recoveryEvent"] as? [String: Any] {
                _ = registry.prune(now: Date(timeIntervalSince1970: staleAt))
                registry.apply(HookEvent(
                    sessionId: recObj["sessionId"] as? String ?? sessionId,
                    agentKind: recObj["agentKind"] as? String ?? "unknown",
                    project: recObj["project"] as? String ?? "/tmp",
                    eventName: recObj["eventName"] as? String ?? "PostToolUse",
                    timestamp: (recObj["timestamp"] as? NSNumber)?.int64Value ?? 0
                ))
                let session = registry.sessions[sessionId]
                let expectedStatus = sc["expectedStatus"] as? String ?? ""
                try assertGolden(session?.status.rawValue == expectedStatus, "\(id): expected \(expectedStatus), got \(session?.status.rawValue ?? "nil")")
                try assertGolden(session?.staleSince == nil, "\(id): expected staleSince cleared")
            }
        }

        // 2. Same-second ordering
        for oc in obj["sameSecondOrderingCases"] as? [[String: Any]] ?? [] {
            let id = oc["id"] as? String ?? "?"
            let first = oc["firstEvent"] as? [String: Any] ?? [:]
            let second = oc["secondEvent"] as? [String: Any] ?? [:]
            var registry = SessionRegistry()
            registry.apply(HookEvent(
                sessionId: "s-ord",
                agentKind: "claude",
                project: "/tmp/golden-session",
                eventName: first["eventName"] as? String ?? "Stop",
                isError: first["isError"] as? Bool ?? false,
                timestamp: (first["timestamp"] as? NSNumber)?.int64Value ?? 0
            ))
            let accepted = registry.apply(HookEvent(
                sessionId: "s-ord",
                agentKind: "claude",
                project: "/tmp/golden-session",
                eventName: second["eventName"] as? String ?? "PreToolUse",
                isError: second["isError"] as? Bool ?? false,
                timestamp: (second["timestamp"] as? NSNumber)?.int64Value ?? 0
            ))
            let expAccepted = oc["expectedSecondAccepted"] as? Bool ?? false
            let expStatus = oc["expectedStatus"] as? String ?? ""
            let expEvent = oc["expectedEventName"] as? String ?? ""
            try assertGolden(accepted == expAccepted, "\(id): accepted expected \(expAccepted), got \(accepted)")
            try assertGolden(registry.sessions["s-ord"]?.status.rawValue == expStatus, "\(id): status expected \(expStatus), got \(registry.sessions["s-ord"]?.status.rawValue ?? "nil")")
            try assertGolden(registry.sessions["s-ord"]?.eventName == expEvent, "\(id): eventName expected \(expEvent), got \(registry.sessions["s-ord"]?.eventName ?? "nil")")
        }

        // 3. Status derivation & outcome
        for dc in obj["statusDerivationCases"] as? [[String: Any]] ?? [] {
            let id = dc["id"] as? String ?? "?"
            var registry = SessionRegistry()
            registry.apply(HookEvent(
                sessionId: "s-der",
                agentKind: "claude",
                project: "/tmp/golden-session",
                eventName: dc["eventName"] as? String ?? "",
                isError: dc["isError"] as? Bool ?? false,
                timestamp: 100
            ))
            let expStatus = dc["expectedStatus"] as? String ?? ""
            let expOutcome = dc["expectedOutcome"] as? String ?? ""
            try assertGolden(registry.sessions["s-der"]?.status.rawValue == expStatus, "\(id): status expected \(expStatus)")
            try assertGolden(registry.recentActivities.last?.outcome.rawValue == expOutcome, "\(id): outcome expected \(expOutcome)")
        }

        // 4. taskId update semantics
        for tc in obj["taskIdUpdateCases"] as? [[String: Any]] ?? [] {
            let id = tc["id"] as? String ?? "?"
            var registry = SessionRegistry()
            registry.apply(HookEvent(
                sessionId: "s-task",
                agentKind: "claude",
                project: "/tmp/golden-session",
                taskId: tc["initialTaskId"] as? String,
                eventName: "PreToolUse",
                timestamp: 100
            ))
            let nextTaskId: String? = (tc["nextTaskId"] is NSNull) ? nil : (tc["nextTaskId"] as? String)
            registry.apply(HookEvent(
                sessionId: "s-task",
                agentKind: "claude",
                project: "/tmp/golden-session",
                taskId: nextTaskId,
                eventName: "PostToolUse",
                timestamp: 101
            ))
            let expTaskId: String? = (tc["expectedTaskId"] is NSNull) ? nil : (tc["expectedTaskId"] as? String)
            try assertGolden(registry.sessions["s-task"]?.taskId == expTaskId, "\(id): expected taskId \(expTaskId ?? "nil"), got \(registry.sessions["s-task"]?.taskId ?? "nil")")
        }

        // 5. Focus cases
        if let focus = obj["focusCases"] as? [String: Any] {
            if let hold = focus["holdClock"] as? [String: Any] {
                let acq = Date(timeIntervalSince1970: (hold["currentAcquiredAt"] as? NSNumber)?.doubleValue ?? 0)
                let changed = Date(timeIntervalSince1970: (hold["currentLastChangedAt"] as? NSNumber)?.doubleValue ?? 0)
                let holdNow = Date(timeIntervalSince1970: (hold["holdCheckNow"] as? NSNumber)?.doubleValue ?? 0)
                let relNow = Date(timeIntervalSince1970: (hold["releaseCheckNow"] as? NSNumber)?.doubleValue ?? 0)
                let cur = FocusEngine.TaskCandidate(
                    task: TaskSnapshot(projectName: "a", projectPath: "/tmp/a", dir: "12-01-a", record: TaskRecord(id: "12-01-a", title: "A", status: "in_progress"), mtime: changed),
                    session: nil,
                    status: .working,
                    score: 500,
                    lastChangedAt: changed
                )
                let chal = FocusEngine.TaskCandidate(
                    task: TaskSnapshot(projectName: "b", projectPath: "/tmp/b", dir: "12-02-b", record: TaskRecord(id: "12-02-b", title: "B", status: "in_progress"), mtime: changed),
                    session: nil,
                    status: .working,
                    score: 500,
                    lastChangedAt: changed
                )
                let gotHold = FocusEngine.shouldHoldFocus(current: cur, candidate: chal, now: holdNow, focusAcquiredAt: acq)
                let gotRel = FocusEngine.shouldHoldFocus(current: cur, candidate: chal, now: relNow, focusAcquiredAt: acq)
                try assertGolden(gotHold == (hold["expectedHold"] as? Bool ?? true), "holdClock expectedHold mismatch")
                try assertGolden(gotRel == (hold["expectedRelease"] as? Bool ?? false), "holdClock expectedRelease mismatch")
            }

            if let eq = focus["equalScoreAntiPingPong"] as? [String: Any] {
                let curDir = eq["currentDir"] as? String ?? "12-01-a"
                let chalDir = eq["challengerDir"] as? String ?? "12-02-b"
                let taskCur = TaskSnapshot(projectName: "a", projectPath: "/tmp/a", dir: curDir, record: TaskRecord(id: curDir, title: "A", status: "in_progress"), mtime: Date(timeIntervalSince1970: 100))
                let taskChal = TaskSnapshot(projectName: "b", projectPath: "/tmp/b", dir: chalDir, record: TaskRecord(id: chalDir, title: "B", status: "in_progress"), mtime: Date(timeIntervalSince1970: 120))
                var reg = SessionRegistry()
                reg.apply(HookEvent(sessionId: "sa", project: "/tmp/a", taskId: curDir, eventName: "PreToolUse", timestamp: 100))
                reg.apply(HookEvent(sessionId: "sb", project: "/tmp/b", taskId: chalDir, eventName: "PreToolUse", timestamp: 120))
                let snap = FocusEngine.buildFocusSnapshot(
                    tasks: [taskCur, taskChal],
                    registry: reg,
                    previousFocusKey: taskCur.id,
                    now: Date(timeIntervalSince1970: 120),
                    focusAcquiredAt: Date(timeIntervalSince1970: 100)
                )
                try assertGolden(snap.focusedTaskKey == taskCur.id, "equalScoreAntiPingPong should keep \(taskCur.id), got \(snap.focusedTaskKey ?? "nil")")
            }

            if let urg = focus["urgentSessionNoSplitBrain"] as? [String: Any] {
                let projA = urg["projectA"] as? String ?? "/tmp/golden-focus-a"
                let projB = urg["projectB"] as? String ?? "/tmp/golden-focus-b"
                let sB = urg["sessionBId"] as? String ?? "s-urgent-b"
                let taskA = TaskSnapshot(projectName: "a", projectPath: projA, dir: "12-01-a", record: TaskRecord(id: "12-01-a", title: "A", status: "in_progress"))
                var reg = SessionRegistry()
                reg.apply(HookEvent(sessionId: "s-a", project: projA, taskId: "12-01-a", eventName: "PreToolUse", timestamp: 100))
                reg.apply(HookEvent(sessionId: sB, project: projB, eventName: "permission_request", timestamp: 101))
                let snap = FocusEngine.buildFocusSnapshot(tasks: [taskA], registry: reg, previousFocusKey: taskA.id, now: Date(timeIntervalSince1970: 105))
                try assertGolden(snap.status.rawValue == (urg["expectedStatus"] as? String), "urgent status mismatch")
                try assertGolden(snap.focusedTaskKey == nil, "urgent unlinked session must clear focusedTaskKey")
                try assertGolden(snap.focusedProjectPath == ConfigStore.normalizePath(projB), "urgent project path mismatch")
                try assertGolden(snap.focusedSessionId == sB, "urgent session id mismatch")
            }

            for tp in focus["taskStatusPriority"] as? [[String: Any]] ?? [] {
                let id = tp["id"] as? String ?? "?"
                let recStatus = tp["recordStatus"] as? String ?? "planning"
                let task = TaskSnapshot(projectName: "a", projectPath: "/tmp/a", dir: "12-01-t", record: TaskRecord(id: "12-01-t", title: "T", status: recStatus))
                let session: AgentSessionState? = (tp["sessionStatus"] as? String).flatMap { RuntimeStatus(rawValue: $0) }.map {
                    AgentSessionState(sessionId: "st", agent: .claude, projectPath: "/tmp/a", status: $0)
                }
                let got = FocusEngine.deriveTaskStatus(task: task, session: session).rawValue
                let exp = tp["expectedStatus"] as? String ?? ""
                try assertGolden(got == exp, "\(id): expected \(exp), got \(got)")
            }
        }
    }
}

#if canImport(Testing)
@Test func goldenFixturesStayInSyncWithSiblingTrellisRepo() throws {
    try TrellisCoreTestRunner.testGoldenFixturesStayInSyncWithSiblingTrellisRepo()
}

@Test func goldenTaskHierarchyContract() throws {
    try TrellisCoreTestRunner.testGoldenTaskHierarchyContract()
}

@Test func goldenWorktreeRootsContract() throws {
    try TrellisCoreTestRunner.testGoldenWorktreeRootsContract()
}

@Test func goldenHookEventsContract() throws {
    try TrellisCoreTestRunner.testGoldenHookEventsContract()
}

@Test func goldenWorkflowSelectionAndUTF8Contract() throws {
    try TrellisCoreTestRunner.testGoldenWorkflowSelectionAndUTF8Contract()
}

@Test func goldenSessionLifecycleContract() throws {
    try TrellisCoreTestRunner.testGoldenSessionLifecycleContract()
}
#endif
