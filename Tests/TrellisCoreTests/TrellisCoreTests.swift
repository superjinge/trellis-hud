import Foundation
import SQLite3
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

/// Standalone test suite runnable via both `swift test` (Swift Testing) and direct `swiftc` harnesses.
public enum TrellisCoreTestRunner {
    public struct Failure: Error, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testTaskRecordDecodesCanonicalAndLegacySubtasks() throws {
        let canonicalJSON = """
        {
          "id": "11-05-demo",
          "name": "11-05-demo",
          "title": "Canonical v0.7 Task",
          "description": "Tests string[] subtasks",
          "status": "in_progress",
          "priority": "P1",
          "branch": "feat/demo",
          "base_branch": "main",
          "worktree_path": "/tmp/wt-demo",
          "commit": "abc1234",
          "pr_url": "https://github.com/org/repo/pull/42",
          "subtasks": ["Step A", "Step B"],
          "children": ["11-05-child"],
          "parent": null,
          "relatedFiles": ["Sources/App.swift"],
          "notes": "Ship cleanly",
          "meta": { "tickets": 2 },
          "workflow": "custom-tdd"
        }
        """
        let canonical = try JSONDecoder().decode(TaskRecord.self, from: Data(canonicalJSON.utf8))
        try expect(canonical.subtasks.count == 2, "Expected 2 canonical subtasks")
        try expect(canonical.subtasks[0].name == "Step A", "Expected canonical subtask name Step A")
        try expect(canonical.subtasks[0].status == nil, "Canonical string subtask should have nil status")
        try expect(canonical.worktreePath == "/tmp/wt-demo", "Expected worktreePath")
        try expect(canonical.prUrl == "https://github.com/org/repo/pull/42", "Expected prUrl")
        try expect(canonical.workflow == "custom-tdd", "Expected workflow")

        let legacyJSON = """
        {
          "id": "01-legacy",
          "title": "Legacy Task",
          "status": "in_progress",
          "subtasks": [
            {"name": "Done step", "status": "completed"},
            {"name": "Open step", "status": "pending"}
          ]
        }
        """
        let legacy = try JSONDecoder().decode(TaskRecord.self, from: Data(legacyJSON.utf8))
        try expect(legacy.subtasks.count == 2, "Expected 2 legacy subtasks")
        try expect(legacy.subtasks[0].isCompleted == true, "Expected legacy subtask 0 completed")
        try expect(legacy.subtasks[1].isCompleted == false, "Expected legacy subtask 1 pending")
    }

    public static func testAppLanguageConfigTolerantDecode() throws {
        let missingLangJSON = #"{"roots":["/tmp/a"],"initialized":true}"#
        let decodedDefault = try JSONDecoder().decode(HUDConfig.self, from: Data(missingLangJSON.utf8))
        try expect(decodedDefault.language == .system, "Missing language field should default to .system")

        let zhJSON = #"{"language":"zh-Hans"}"#
        let decodedZh = try JSONDecoder().decode(HUDConfig.self, from: Data(zhJSON.utf8))
        try expect(decodedZh.language == .zhHans, "Expected .zhHans language")

        let enJSON = #"{"language":"en"}"#
        let decodedEn = try JSONDecoder().decode(HUDConfig.self, from: Data(enJSON.utf8))
        try expect(decodedEn.language == .en, "Expected .en language")
    }

    public static func testMarkdownChecklistParserHandlesSectionsCodeFencesAndACs() throws {
        let md = """
        # Implementation Plan

        ## 1. Core Parser
        - [x] 1.1 Parse checkboxes
        - [X] 1.2 Preserve sections
        * [ ] 1.3 Handle edge cases

        ```markdown
        - [x] This is inside a code fence and must be ignored
        ```

        ## Acceptance Criteria
        - [x] AC1 Unit tests pass
        - [ ] AC2 Zero warnings
        """

        let items = MarkdownChecklistParser.parseChecklists(markdown: md, sourceFile: "implement.md")
        try expect(items.count == 5, "Expected 5 checklist items, got \(items.count)")
        try expect(items[0].section == "1. Core Parser", "Expected section 1. Core Parser")
        try expect(items[0].isCompleted == true, "Item 0 completed")
        try expect(items[1].isCompleted == true, "Item 1 completed")
        try expect(items[2].isCompleted == false, "Item 2 incomplete")
        try expect(items[3].section == "Acceptance Criteria", "Expected AC section")
        try expect(items[3].text == "AC1 Unit tests pass", "Expected AC1 text")
        try expect(items[4].isCompleted == false, "Item 4 incomplete")
    }

    public static func testFrontmatterPathExtractorParsesBlockFlowAndBraceGlobs() throws {
        let blockSpec = """
        ---
        name: cli-backend
        paths:
          - packages/cli/src/**
          - "Sources/TrellisCore/*.swift" # inline comment
        ---
        # Guidelines
        """
        try expect(
            MarkdownChecklistParser.extractFrontmatterPaths(markdown: blockSpec)
                == ["packages/cli/src/**", "Sources/TrellisCore/*.swift"],
            "Block frontmatter paths mismatch"
        )

        let flowSpec = """
        ---
        paths: [src/**/*.{ts,tsx}, 'test/*.test.js', "docs/{api,guides}/**.md"]
        ---
        # Content
        """
        let extracted = MarkdownChecklistParser.extractFrontmatterPaths(markdown: flowSpec)
        try expect(
            extracted == ["src/**/*.{ts,tsx}", "test/*.test.js", "docs/{api,guides}/**.md"],
            "Brace glob flow frontmatter paths mismatch: \(extracted)"
        )
        try expect(
            SpecAndGitAnalyzer.matchesGlob(pattern: "src/**/*.{ts,tsx}", path: "src/components/Button.tsx"),
            "Brace glob should match .tsx"
        )
        try expect(
            SpecAndGitAnalyzer.matchesGlob(pattern: "src/**/*.{ts,tsx}", path: "src/index.ts"),
            "Brace glob should match .ts"
        )
        try expect(
            !SpecAndGitAnalyzer.matchesGlob(pattern: "src/**/*.{ts,tsx}", path: "src/index.js"),
            "Brace glob should not match .js"
        )
    }

    public static func testProjectScannerDiscoversTasksSymlinkGuardAndTaskDirectoryPath() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-scan-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let repo = tmp.appendingPathComponent("demo-repo", isDirectory: true)
        let activeTask = repo.appendingPathComponent(".trellis/tasks/11-27-build-hud", isDirectory: true)
        let archivedTask = repo.appendingPathComponent(".trellis/tasks/archive/2026-11/11-01-old", isDirectory: true)
        let bootstrapTask = repo.appendingPathComponent(".trellis/tasks/00-bootstrap-guidelines", isDirectory: true)
        let workflowsDir = repo.appendingPathComponent(".trellis/workflows", isDirectory: true)
        let outsideSecret = tmp.appendingPathComponent("secret.txt")

        try FileManager.default.createDirectory(at: activeTask.appendingPathComponent("research"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archivedTask, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bootstrapTask, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workflowsDir, withIntermediateDirectories: true)
        try "TOP_SECRET_DATA".write(to: outsideSecret, atomically: true, encoding: .utf8)

        try """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        - 1.1 Requirement exploration `[required · repeatable]`
        ### Phase 2: Execute
        - 2.1 Implement `[required · repeatable]`
        - 2.2 Quality check `[required · repeatable]`
        ### Phase 3: Finish
        - 3.4 Commit changes `[required · once]`
        - 3.5 Wrap-up reminder
        """.write(to: workflowsDir.appendingPathComponent("custom-tdd.md"), atomically: true, encoding: .utf8)

        // Create a symlink inside activeTask pointing outside activeTask (must be blocked by loadTaskDocument).
        let escapeSymlink = activeTask.appendingPathComponent("escape.md")
        try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideSecret)

        try """
        {"id":"build-hud","title":"Build HUD","status":"in_progress","priority":"P0","subtasks":["Phase A"],"workflow":"custom-tdd"}
        """.write(to: activeTask.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)

        try """
        # Build HUD

        - Status: in_progress

        Build a crisp native Swift HUD with real checklists.

        ## Acceptance Criteria
        - [x] AC1 Compiles cleanly
        - [ ] AC2 Ships bundle
        """.write(to: activeTask.appendingPathComponent("prd.md"), atomically: true, encoding: .utf8)

        try """
        ## Steps
        - [x] Step 1
        - [x] Step 2
        - [ ] Step 3
        """.write(to: activeTask.appendingPathComponent("implement.md"), atomically: true, encoding: .utf8)

        try """
        {"_example": "seed line"}
        {"file": ".trellis/spec/cli/backend/rules.md", "reason": "Follow backend rules"}
        """.write(to: activeTask.appendingPathComponent("implement.jsonl"), atomically: true, encoding: .utf8)

        try """
        {"id":"old","title":"Archived Task","status":"completed"}
        """.write(to: archivedTask.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)

        try """
        {"id":"00-bootstrap-guidelines","title":"Bootstrap","status":"in_progress"}
        """.write(to: bootstrapTask.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)

        let discovered = ProjectScanner.discoverProjects(roots: [tmp.path], maxDepth: 3)
        try expect(discovered.count == 1, "Expected 1 discovered project")
        try expect(discovered[0].name == "demo-repo", "Expected demo-repo")
        try expect(discovered[0].activeTaskCount == 1, "Expected 1 active task")
        try expect(discovered[0].archivedTaskCount == 1, "Expected 1 archived task")

        let active = ProjectScanner.scanActiveTasks(projectPath: repo.path)
        try expect(active.count == 1, "Expected 1 active task snapshot")
        let task = active[0]
        try expect(task.phase == .execute, "Expected execute phase, got \(task.phase)")
        try expect(task.record.workflow == "custom-tdd", "Expected workflow custom-tdd, got \(task.record.workflow ?? "nil")")
        try expect(task.workflowDefinition.id == "custom-tdd", "Expected parsed workflow definition id custom-tdd")
        try expect(task.workflowDefinition.isParsedFromFile == true, "Expected workflow parsed from file")
        try expect(task.completedChecklistCount == 3, "Expected 3 completed checklist items")
        try expect(task.totalChecklistCount == 5, "Expected 5 total checklist items")
        try expect(abs(task.progress - 0.6) < 0.001, "Expected 0.6 honest progress")
        try expect(task.artifacts.implContextCount == 1, "Expected 1 real impl context entry")
        try expect(task.excerpt.contains("Build a crisp native Swift HUD"), "Expected PRD excerpt")
        try expect(
            task.taskDirectoryPath == ConfigStore.normalizePath(activeTask.path),
            "Active TaskSnapshot.taskDirectoryPath mismatch: \(task.taskDirectoryPath)"
        )

        // Safe document loader allows internal files and rejects traversal AND escaping symlinks
        try expect(ProjectScanner.loadTaskDocument(taskDir: activeTask.path, relativePath: "prd.md") != nil, "Load prd.md")
        try expect(ProjectScanner.loadTaskDocument(taskDir: activeTask.path, relativePath: "../task.json") == nil, "Reject .. traversal")
        try expect(ProjectScanner.loadTaskDocument(taskDir: activeTask.path, relativePath: "/etc/passwd") == nil, "Reject absolute path")
        try expect(ProjectScanner.loadTaskDocument(taskDir: activeTask.path, relativePath: "escape.md") == nil, "Reject symlink escaping taskDir")

        let archived = ProjectScanner.scanArchivedTasks(projectPath: repo.path)
        try expect(archived.count == 1, "Expected 1 archived task")
        try expect(archived[0].archived == true, "Archived flag true")
        try expect(archived[0].phase == .archive, "Archived phase")
        try expect(archived[0].dir == "archive/2026-11/11-01-old", "Archived relative dir")
        try expect(
            archived[0].taskDirectoryPath == ConfigStore.normalizePath(archivedTask.path),
            "Archived TaskSnapshot.taskDirectoryPath mismatch: \(archived[0].taskDirectoryPath)"
        )
    }

    public static func testSpecAnalyzerHandlesThreeLevelMonorepoGlobAndCJKGitPaths() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-spec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let backendDir = tmp.appendingPathComponent(".trellis/spec/cli/backend", isDirectory: true)
        let frontendDir = tmp.appendingPathComponent(".trellis/spec/frontend", isDirectory: true)
        try FileManager.default.createDirectory(at: backendDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: frontendDir, withIntermediateDirectories: true)

        try """
        ---
        paths:
          - packages/cli/src/**/*.ts
          - Sources/TrellisCore/Scanner/*.swift
        ---
        # CLI Backend Rules
        Rule 1: Always validate inputs.
        Rule 2: Keep pure reducers deterministic.
        Rule 3: Never swallow IO errors silently.
        Rule 4: Return Sendable structs across boundaries.
        Rule 5: Guard path traversal on all file reads.
        """.write(to: backendDir.appendingPathComponent("rules.md"), atomically: true, encoding: .utf8)

        try """
        # Component Guidelines

        <!-- Fill me -->

        (To be filled by the team)
        """.write(to: frontendDir.appendingPathComponent("component-guidelines.md"), atomically: true, encoding: .utf8)

        let modified = [
            "packages/cli/src/commands/mem.ts",
            "Sources/TrellisCore/Scanner/ProjectScanner.swift",
            "README.md",
        ]
        let specs = SpecAndGitAnalyzer.scanSpecs(
            projectPath: tmp.path,
            modifiedFiles: modified,
            referencedSpecPaths: [".trellis/spec/cli/backend/rules.md"]
        )

        try expect(specs.count == 2, "Expected 2 specs")
        guard let cliSpec = specs.first(where: { $0.relativePath == ".trellis/spec/cli/backend/rules.md" }) else {
            throw Failure(message: "Missing 3-level cliSpec")
        }
        try expect(cliSpec.packageName == "cli", "Expected packageName cli")
        try expect(cliSpec.layer == "backend", "Expected layer backend")
        try expect(cliSpec.isEmptyTemplate == false, "cliSpec should not be empty template")
        try expect(cliSpec.referencedByTaskCount == 1, "Expected 1 ref")
        try expect(
            cliSpec.matchedModifiedFiles == ["packages/cli/src/commands/mem.ts", "Sources/TrellisCore/Scanner/ProjectScanner.swift"],
            "Unexpected matchedModifiedFiles"
        )

        guard let emptySpec = specs.first(where: { $0.name == "component-guidelines" }) else {
            throw Failure(message: "Missing 2-level emptySpec")
        }
        try expect(emptySpec.packageName == nil, "2-level spec should have nil packageName")
        try expect(emptySpec.layer == "frontend", "2-level spec should have layer frontend")
        try expect(emptySpec.isEmptyTemplate == true, "Placeholder spec should be empty template")

        // Verify CJK UTF-8 git paths are NOT octal-escaped (`-c core.quotepath=false`)
        let initRes = SubprocessRunner.run(executable: "/usr/bin/git", arguments: ["init"], currentDirectory: tmp.path)
        if initRes.succeeded {
            let docsDir = tmp.appendingPathComponent("文档", isDirectory: true)
            try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
            try "中文测试".write(to: docsDir.appendingPathComponent("设计说明.md"), atomically: true, encoding: .utf8)
            let status = SpecAndGitAnalyzer.captureGitStatus(projectPath: tmp.path)
            let hasUnescapedCJK = status.modifiedPaths.contains { $0.contains("文档") }
            try expect(hasUnescapedCJK, "Expected unescaped CJK path in git status, got \(status.modifiedPaths)")
        }
    }

    public static func testChannelReaderReducesWorkersThreadsBroadcastAndPendingMessages() throws {
        let jsonl = """
        {"seq":1,"ts":"2026-11-27T07:00:00Z","kind":"create","by":"main","type":"forum","description":"Review swarm","cwd":"/repo/demo","task":"11-27-demo"}
        {"seq":2,"ts":"2026-11-27T07:00:01Z","kind":"channel","by":"main","action":"title","title":"HUD Review"}
        {"seq":3,"ts":"2026-11-27T07:00:02Z","kind":"spawned","by":"main","as":"reviewer","provider":"codex","agent":"trellis-check","inboxPolicy":"explicitOnly"}
        {"seq":4,"ts":"2026-11-27T07:00:02.500Z","kind":"spawned","by":"main","as":"watcher","provider":"claude","inboxPolicy":"broadcastAndExplicit"}
        {"seq":5,"ts":"2026-11-27T07:00:03Z","kind":"message","by":"main","to":"reviewer","text":"Please audit Scanner"}
        {"seq":6,"ts":"2026-11-27T07:00:04Z","kind":"turn_started","by":"supervisor:reviewer","worker":"reviewer","turnId":"t1","inputSeq":5}
        {"seq":7,"ts":"2026-11-27T07:00:05Z","kind":"message","by":"main","to":"reviewer","text":"Also check glob matching"}
        {"seq":8,"ts":"2026-11-27T07:00:05Z","kind":"message","by":"main","text":"Broadcast update for all"}
        {"seq":9,"ts":"2026-11-27T07:00:05Z","kind":"message","by":"watcher","text":"Watcher self-broadcast must not count"}
        {"seq":10,"ts":"2026-11-27T07:00:06Z","kind":"thread","by":"main","action":"opened","thread":"t-old","title":"Glob edge cases","labels":["scanner"]}
        {"seq":11,"ts":"2026-11-27T07:00:07Z","kind":"thread","by":"reviewer","action":"comment","thread":"t-old","text":"Looks solid!"}
        {"seq":12,"ts":"2026-11-27T07:00:08Z","kind":"thread","by":"main","action":"rename","thread":"t-old","newThread":"t-glob"}
        {corrupted json line should be skipped gracefully
        """

        let info = ChannelReader.parseChannelEvents(
            jsonlContent: jsonl,
            name: "review",
            scope: .project,
            projectKey: "-repo-demo",
            dirPath: "/tmp/channels/-repo-demo/review"
        )

        try expect(info.type == .forum, "Expected forum channel")
        try expect(info.title == "HUD Review", "Expected channel title")
        try expect(info.taskRef == "11-27-demo", "Expected taskRef")
        try expect(info.lastSeq == 12, "Expected lastSeq 12")
        try expect(info.workers.count == 2, "Expected 2 workers")

        guard let reviewer = info.workers.first(where: { $0.workerId == "reviewer" }),
              let watcher = info.workers.first(where: { $0.workerId == "watcher" })
        else {
            throw Failure(message: "Missing expected workers")
        }

        try expect(reviewer.lifecycle == .running, "Expected running reviewer")
        try expect(reviewer.activity == .midTurn, "Expected midTurn reviewer")
        try expect(reviewer.pendingMessageCount == 1, "Expected 1 explicit pending message for reviewer, got \(reviewer.pendingMessageCount)")
        try expect(watcher.pendingMessageCount == 1, "Expected 1 broadcast pending message for watcher (excluding self), got \(watcher.pendingMessageCount)")

        try expect(info.threads.count == 1, "Expected 1 thread")
        try expect(info.threads[0].thread == "t-glob", "Expected renamed thread key")
        try expect(info.threads[0].aliases == ["t-old"], "Expected alias t-old")
        try expect(info.threads[0].comments == 1, "Expected 1 comment")
        try expect(info.recentMessages.count >= 4, "Expected >=4 recent messages")
    }

    public static func testMemoryReaderScansJournalsAndSearchesAntigravitySessions() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-mem-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let devDir = tmp.appendingPathComponent("repo/.trellis/workspace/alice", isDirectory: true)
        try FileManager.default.createDirectory(at: devDir, withIntermediateDirectories: true)

        try """
        # Journal - alice

        ## Session 1: Initial Setup
        Bootstrapped repo.

        ## Session 2: Swift Scanner Implementation
        Implemented ProjectScanner, ChannelReader, and glob matching.
        """.write(to: devDir.appendingPathComponent("journal-1.md"), atomically: true, encoding: .utf8)

        let journals = MemoryReader.scanJournals(projectPath: tmp.appendingPathComponent("repo").path)
        try expect(journals.count == 1, "Expected 1 journal")
        try expect(journals[0].developer == "alice", "Expected developer alice")
        try expect(journals[0].indexNumber == 1, "Expected indexNumber 1")
        try expect(journals[0].latestHeading == "Session 2: Swift Scanner Implementation", "Expected latestHeading")
        try expect(journals[0].preview.contains("ProjectScanner"), "Expected preview text")

        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        let logDir = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-123/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let repoPath = ConfigStore.normalizePath(tmp.appendingPathComponent("repo").path)
        try """
        {"type":"USER_INPUT","created_at":"2026-11-27T07:00:00Z","cwd":"\(repoPath)","content":"<USER_REQUEST>Design the Trellis Swift HUD notch controller</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-11-27T07:00:05Z","content":"Using NSPanel with safeAreaInsets for native notch alignment."}
        """.write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let found = MemoryReader.searchMemory(
            query: "notch NSPanel",
            projectPath: repoPath,
            limit: 10,
            homeDirectory: fakeHome.path,
            preferCLI: false
        )
        try expect(found.count == 1, "Expected 1 matching Antigravity session")
        try expect(found[0].platform == .antigravity, "Expected antigravity platform")
        try expect(found[0].title == "Design the Trellis Swift HUD notch controller", "Expected session title")
        try expect(found[0].matchCount >= 2, "Expected >=2 token matches")
    }

    public static func testHookEventParserTimestampsAndArchiveSkip() throws {
        // Archive path must not resolve "archive" as an active task id
        try expect(
            HookEventParser.extractTaskDir(from: "cat /repo/.trellis/tasks/archive/2026-11/old/prd.md") == nil,
            "extractTaskDir must skip 'archive' segment"
        )
        try expect(
            HookEventParser.extractTaskDir(from: "edit /repo/.trellis/tasks/11-27-live/prd.md") == "11-27-live",
            "extractTaskDir should extract active task dir"
        )

        // Millisecond timestamp in hook payload should normalize to Unix seconds
        let payload = """
        {
          "session_id": "s-ms",
          "cwd": "/tmp/demo",
          "event_name": "PreToolUse",
          "tool_name": "Read",
          "timestamp": 1732690000123
        }
        """
        let event = try HookEventParser.parsePayload(
            payload,
            overrides: HookOverrides(agent: "claude")
        )
        try expect(event.timestamp == 1_732_690_000, "Expected ms timestamp normalized to seconds, got \(event.timestamp)")
    }

    public static func testSubprocessRunnerLargeOutputDoesNotDeadlock() throws {
        // Emit >128 KB to stdout AND >128 KB to stderr simultaneously to prove pipe draining never deadlocks.
        let result = SubprocessRunner.run(
            executable: "/usr/bin/python3",
            arguments: ["-c", "import sys; sys.stdout.write('A'*140000); sys.stderr.write('B'*140000)"],
            timeoutSeconds: 5.0,
            maxOutputBytes: 200_000
        )
        try expect(result.succeeded, "SubprocessRunner large output failed or timed out: timedOut=\(result.timedOut) code=\(result.exitCode)")
        try expect(result.stdout.count == 140_000, "Expected 140000 stdout bytes, got \(result.stdout.count)")
        try expect(result.stderr.count == 140_000, "Expected 140000 stderr bytes, got \(result.stderr.count)")
    }

    public static func testNotchEarWidthClampsNonFiniteAndOutOfRange() throws {
        try expect(NotchEarWidth.clamp(.nan) == NotchEarWidth.defaultPoints, "NaN should fall back to the default")
        try expect(NotchEarWidth.clamp(.infinity) == NotchEarWidth.defaultPoints, "+Inf should fall back to the default")
        try expect(NotchEarWidth.clamp(-.infinity) == NotchEarWidth.defaultPoints, "-Inf should fall back to the default")
        try expect(NotchEarWidth.clamp(10) == NotchEarWidth.minimumPoints, "Below minimum should clamp to 72")
        try expect(NotchEarWidth.clamp(1_000) == NotchEarWidth.maximumPoints, "Above maximum should clamp to 160")
        try expect(NotchEarWidth.clamp(120) == 120, "In-range width should be unchanged")
        try expect(NotchEarWidth.clamp(NotchEarWidth.defaultPoints) == 96, "Default should stay 96")
    }

    public static func testWorkspaceSelectionKeepsLiveProjectDuringStaleRefresh() throws {
        let discovered = ["/repo/alpha", "/repo/beta"]
        let resolved = WorkspaceSelectionPolicy.resolvedProjectPath(
            scanPreferred: "/repo/alpha",
            livePreferred: "/repo/beta",
            discoveredPaths: discovered
        )
        try expect(
            resolved == "/repo/beta",
            "An in-flight refresh must not overwrite a newer project selection, got \(resolved ?? "nil")"
        )
    }

    public static func testWorkspaceSelectionNormalizesPreferredPath() throws {
        let discovered = ["/repo/alpha", "/repo/beta"]
        let resolved = WorkspaceSelectionPolicy.resolvedProjectPath(
            scanPreferred: "/repo/alpha/",
            livePreferred: "/repo/alpha/",
            discoveredPaths: discovered
        )
        try expect(
            resolved == "/repo/alpha",
            "Trailing slash should still match the discovered project, got \(resolved ?? "nil")"
        )
    }

    public static func testProjectDetailsRefreshKeepsSelectedTask() throws {
        let resolved = WorkspaceSelectionPolicy.resolvedTaskId(
            preferred: "p::task-b",
            availableIds: ["p::task-a", "p::task-b"]
        )
        try expect(
            resolved == "p::task-b",
            "Refreshing a project must not snap back to the first task, got \(resolved ?? "nil")"
        )
    }

    public static func testAutoFollowDoesNotStealWhileInspecting() throws {
        let shouldFollow = WorkspaceSelectionPolicy.shouldFollowHookFocus(
            autoFollowFocus: true,
            isInspecting: true,
            currentProjectPath: "/repo/alpha",
            hookProjectPath: "/repo/beta",
            knownProjectPaths: ["/repo/alpha", "/repo/beta"]
        )
        try expect(!shouldFollow, "Inspecting a task must pin the selected project")
    }

    public static func testAutoFollowStealsWhenAmbient() throws {
        let shouldFollow = WorkspaceSelectionPolicy.shouldFollowHookFocus(
            autoFollowFocus: true,
            isInspecting: false,
            currentProjectPath: "/repo/alpha",
            hookProjectPath: "/repo/beta",
            knownProjectPaths: ["/repo/alpha", "/repo/beta"]
        )
        try expect(shouldFollow, "Collapsed HUD may follow agent focus")
    }

    public static func testNotchHUDFollowsMouseOntoSecondaryDisplay() throws {
        let screens = [
            HUDScreenCandidate(id: "notch", hasHardwareNotch: true),
            HUDScreenCandidate(id: "external", hasHardwareNotch: false),
        ]
        let target = HUDScreenPolicy.targetScreenID(
            mode: .notch,
            mouseScreenID: "external",
            panelScreenID: "notch",
            screens: screens
        )
        try expect(
            target == "external",
            "Notch mode should follow the pointer onto a secondary display, got \(target ?? "nil")"
        )
    }

    public static func testNotchHUDStaysOnSecondaryWhenPointerIsThere() throws {
        let screens = [
            HUDScreenCandidate(id: "notch", hasHardwareNotch: true),
            HUDScreenCandidate(id: "external", hasHardwareNotch: false),
        ]
        let target = HUDScreenPolicy.targetScreenID(
            mode: .notch,
            mouseScreenID: "external",
            panelScreenID: "external",
            screens: screens
        )
        try expect(
            target == "external",
            "Notch mode should remain on the secondary display while the pointer is there, got \(target ?? "nil")"
        )
    }

    public static func testSimulatedNotchCutoutMatchesHardwareShape() throws {
        let simulated = NotchHUDMetrics.cutout(
            hasHardwareNotch: false,
            hardwareWidth: 0,
            hardwareHeight: 28
        )
        try expect(simulated.width == 180, "Secondary displays should get a 180pt simulated cutout, got \(simulated.width)")
        try expect(simulated.height == 32, "Simulated notch height should be 32, got \(simulated.height)")

        let hardware = NotchHUDMetrics.cutout(
            hasHardwareNotch: true,
            hardwareWidth: 185,
            hardwareHeight: 37
        )
        try expect(hardware.width == 185, "Hardware cutout width should be preserved, got \(hardware.width)")
        try expect(hardware.height == 37, "Hardware cutout height should be preserved, got \(hardware.height)")
    }

    public static func testWorkflowResolverPrefersTaskThenDeveloperThenConfig() throws {
        try expect(
            ProjectScanner.resolveWorkflow(
                taskWorkflow: "custom-tdd",
                developerWorkflow: "dev-wf",
                configWorkflow: "cfg"
            ) == "custom-tdd",
            "Task workflow should win"
        )
        try expect(
            ProjectScanner.resolveWorkflow(
                taskWorkflow: "  ",
                developerWorkflow: "dev-wf",
                configWorkflow: "cfg"
            ) == "dev-wf",
            "Blank task workflow should fall back to .developer"
        )
        try expect(
            ProjectScanner.resolveWorkflow(
                taskWorkflow: nil,
                developerWorkflow: nil,
                configWorkflow: "cfg"
            ) == "cfg",
            "Config default_workflow should be last fallback"
        )
        try expect(
            ProjectScanner.resolveWorkflow(
                taskWorkflow: "bad workflow",
                developerWorkflow: nil,
                configWorkflow: nil
            ) == nil,
            "Invalid workflow ids must be rejected"
        )

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-wf-\(UUID().uuidString)")
        let trellisDir = tmp.appendingPathComponent(".trellis")
        try fm.createDirectory(at: trellisDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let cfgPath = trellisDir.appendingPathComponent("config.yaml")

        try "default_workflow: tdd # team default\n".write(to: cfgPath, atomically: true, encoding: .utf8)
        try expect(
            ProjectScanner.readConfigDefaultWorkflow(projectPath: tmp.path) == "tdd",
            "Inline comment should be stripped from unquoted default_workflow"
        )

        try "default_workflow: \"deep-craft\" # quoted with comment\n".write(to: cfgPath, atomically: true, encoding: .utf8)
        try expect(
            ProjectScanner.readConfigDefaultWorkflow(projectPath: tmp.path) == "deep-craft",
            "Inline comment should be stripped from quoted default_workflow"
        )

        try "default_workflow: # comment only\n".write(to: cfgPath, atomically: true, encoding: .utf8)
        try expect(
            ProjectScanner.readConfigDefaultWorkflow(projectPath: tmp.path) == nil,
            "Comment-only default_workflow should resolve to nil"
        )

        try "default_workflow: bad#id\n".write(to: cfgPath, atomically: true, encoding: .utf8)
        try expect(
            ProjectScanner.readConfigDefaultWorkflow(projectPath: tmp.path) == nil,
            "Unspaced # in workflow id should be rejected"
        )
    }

    public static func testEdgePillStaysOnPanelScreen() throws {
        let screens = [
            HUDScreenCandidate(id: "notch", hasHardwareNotch: true),
            HUDScreenCandidate(id: "external", hasHardwareNotch: false),
        ]
        let target = HUDScreenPolicy.targetScreenID(
            mode: .edgePill,
            mouseScreenID: "notch",
            panelScreenID: "external",
            screens: screens
        )
        try expect(
            target == "external",
            "Edge pill should stay on the screen where the user placed it, got \(target ?? "nil")"
        )
    }

    public static func testMermaidRenderSignalIgnoresStaleTokensAndEmptyDiagrams() throws {
        let ready = MermaidRenderSignalParser.parse(
            type: "ready", width: 0, height: 0, message: "", token: 0, activeToken: 4
        )
        try expect(ready == .ready, "Boot ready is not tied to a render token")

        let stale = MermaidRenderSignalParser.parse(
            type: "size", width: 400, height: 300, message: "", token: 2, activeToken: 4
        )
        try expect(stale == .ignore, "A timed-out render must not complete the next diagram")

        let empty = MermaidRenderSignalParser.parse(
            type: "size", width: 8, height: 8, message: "", token: 4, activeToken: 4
        )
        try expect(empty == .failed("empty diagram"), "An empty diagram is a failure, not a snapshot")

        let ok = MermaidRenderSignalParser.parse(
            type: "size", width: 729, height: 803, message: "", token: 4, activeToken: 4
        )
        try expect(ok == .diagram(width: 729, height: 803), "A matching size message should snapshot")

        let failed = MermaidRenderSignalParser.parse(
            type: "error", width: 0, height: 0, message: "  scale failed  ", token: 4, activeToken: 4
        )
        try expect(failed == .failed("scale failed"), "Script failure should surface the trimmed message")

        let blankError = MermaidRenderSignalParser.parse(
            type: "error", width: 0, height: 0, message: "   ", token: 4, activeToken: 4
        )
        try expect(blankError == .failed("render failed"), "A blank error still fails the render")
    }

    public static func testWorkflowParserParsesReviewFirstStepsAndFlowSummary() throws {
        let markdown = """
        # Development Workflow

        ## Phase Index

        ```
        ### Phase 99: Ignored Inside Fence
        - 9.9 Fake step
        ```

        ### Phase 1: Plan
        - 1.0 Create task `[required · once]` (only after task-creation consent)
        - 1.1 Requirement exploration `[required · repeatable]` (`prd.md`)
        - 1.2 Research `[optional · repeatable]`
        - 1.3 Configure context `[required · once]`
        - 1.4 Activate task `[required · once]`

        [workflow-state:planning]
        - 1.9 Should be ignored inside workflow-state block
        [/workflow-state:planning]

        ### Phase 2: Execute
        - 2.1 Implement `[required · repeatable]`
        - 2.2a Expert code review `[required · repeatable]` (`code-review-expert` skill; main session; review-first)
        - 2.2b Quality check `[required · repeatable]` (`trellis-check`; spec + lint + self-fix)
        - 2.3 Rollback `[on demand]`

        [workflow-state:in_progress]
        Flow: `trellis-implement` -> `code-review-expert` (2.2a) -> `trellis-check` (2.2b) -> `trellis-update-spec` -> commit (Phase 3.4) -> `/trellis:finish-work`.
        [/workflow-state:in_progress]

        ### Phase 3: Finish
        - 3.2 Debug retrospective `[on demand]`
        - 3.3 Spec update `[required · once]`
        - 3.4 Commit changes `[required · once]`
        - 3.5 Wrap-up reminder
        - 3.6 文档补齐（按需询问） `[required · once]`

        [trellis-continuation]
        - 3.9 Ignored inside continuation block
        [/trellis-continuation]

        ## Phase 1: Plan
        #### 1.0 Detailed body
        """

        let def = WorkflowParser.parseWorkflow(
            markdown: markdown,
            workflowId: "review-first",
            sourcePath: ".trellis/workflows/review-first.md"
        )
        try expect(def.isParsedFromFile == true, "Expected isParsedFromFile true")
        try expect(def.phases.count == 3, "Expected 3 phases, got \(def.phases.count)")
        try expect(def.phases[0].mappedPhase == .plan, "Phase 1 maps to .plan")
        try expect(def.phases[1].mappedPhase == .execute, "Phase 2 maps to .execute")
        try expect(def.phases[2].mappedPhase == .finish, "Phase 3 maps to .finish")
        try expect(
            def.phases[1].steps.map(\.id) == ["2.1", "2.2a", "2.2b", "2.3"],
            "Unexpected Phase 2 steps: \(def.phases[1].steps.map(\.id))"
        )
        try expect(def.phases[1].steps[1].title == "Expert code review", "Expected 2.2a title")
        try expect(def.phases[1].steps[1].requirement == .required, "Expected 2.2a required")
        try expect(def.phases[1].steps[1].isRepeatable == true, "Expected 2.2a repeatable")
        try expect(def.phases[1].steps[3].requirement == .onDemand, "Expected 2.3 onDemand")
        try expect(
            def.phases[2].steps.map(\.id) == ["3.2", "3.3", "3.4", "3.5", "3.6"],
            "Unexpected Phase 3 steps: \(def.phases[2].steps.map(\.id))"
        )
        try expect(def.phases[2].steps[4].title == "文档补齐（按需询问）", "Expected 3.6 Chinese title")
        try expect(
            def.inProgressFlowSummary?.contains("code-review-expert") == true,
            "Expected inProgressFlowSummary to contain code-review-expert"
        )
    }

    public static func testWorkflowResolutionFallsBackOnMissingVariantAndWarns() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-wf-resolve-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let trellisDir = tmp.appendingPathComponent(".trellis", isDirectory: true)
        try FileManager.default.createDirectory(at: trellisDir, withIntermediateDirectories: true)
        try """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        ### Phase 2: Execute
        - 2.1 Implement `[required · repeatable]`
        ### Phase 3: Finish
        - 3.4 Commit changes `[required · once]`
        """.write(to: trellisDir.appendingPathComponent("workflow.md"), atomically: true, encoding: .utf8)

        let missingPin = WorkflowParser.resolveWorkflowDefinition(
            projectPath: tmp.path,
            taskWorkflow: "does-not-exist",
            developerWorkflow: nil,
            configWorkflow: nil
        )
        try expect(missingPin.definition.id == nil, "Missing pin should fall back to global workflow (id == nil)")
        try expect(missingPin.definition.sourcePath == ".trellis/workflow.md", "Expected global sourcePath")
        try expect(missingPin.warning != nil, "Missing per-task pin must emit a warning")

        let missingDefault = WorkflowParser.resolveWorkflowDefinition(
            projectPath: tmp.path,
            taskWorkflow: nil,
            developerWorkflow: "ghost-personal",
            configWorkflow: "ghost-team"
        )
        try expect(missingDefault.definition.id == nil, "Missing defaults should fall back to global workflow")
        try expect(missingDefault.warning == nil, "Missing personal/team defaults should fall back silently")
    }

    public static func testGitSignalsPromoteCommittedCleanTaskToFinishAndEvaluateSteps() throws {
        let reviewFirstDef = WorkflowParser.parseWorkflow(
            markdown: """
            ## Phase Index
            ### Phase 1: Plan
            - 1.0 Create task `[required · once]`
            - 1.1 Requirement exploration `[required · repeatable]`
            - 1.2 Research `[optional · repeatable]`
            - 1.3 Configure context `[required · once]`
            - 1.4 Activate task `[required · once]`
            ### Phase 2: Execute
            - 2.1 Implement `[required · repeatable]`
            - 2.2a Expert code review `[required · repeatable]`
            - 2.2b Quality check `[required · repeatable]`
            - 2.3 Rollback `[on demand]`
            ### Phase 3: Finish
            - 3.2 Debug retrospective `[on demand]`
            - 3.3 Spec update `[required · once]`
            - 3.4 Commit changes `[required · once]`
            - 3.5 Wrap-up reminder
            - 3.6 文档补齐（按需询问） `[required · once]`
            """,
            workflowId: "review-first",
            sourcePath: ".trellis/workflows/review-first.md"
        )

        let record = TaskRecord(
            id: "yhis-2618",
            title: "YHIS-2618",
            status: "in_progress",
            branch: "feature/YHIS-2618",
            baseBranch: "dev_i18n",
            workflow: "review-first"
        )
        let baseTask = TaskSnapshot(
            projectName: "his_v5",
            projectPath: "/tmp/his_v5",
            dir: "12-09-yhis-2618",
            archived: false,
            record: record,
            phase: .execute,
            workflowDefinition: reviewFirstDef,
            artifacts: TaskArtifacts(
                hasPrd: true,
                hasDesign: true,
                hasImplement: true,
                hasImplContextManifest: true,
                hasCheckContextManifest: true,
                implContextCount: 10,
                checkContextCount: 6
            )
        )

        let cleanGit = GitStatusSnapshot(
            projectPath: "/tmp/his_v5",
            branch: "feature/YHIS-2618",
            upstream: "origin/dev_i18n",
            ahead: 2,
            behind: 0,
            changes: []
        )
        let cleanEnriched = ProjectScanner.applyGitSignals(
            to: [baseTask],
            gitStatus: cleanGit,
            branchCommitCounts: ["dev_i18n..feature/YHIS-2618": 2]
        )[0]
        try expect(cleanEnriched.phase == .finish, "Committed clean branch should promote to .finish, got \(cleanEnriched.phase)")
        try expect(cleanEnriched.committedOnBranchCount == 2, "Expected 2 committed commits")
        try expect(cleanEnriched.isTaskBranchClean == true, "Expected clean task branch")

        let cleanStates = WorkflowParser.evaluateStepStates(for: cleanEnriched)
        try expect(cleanStates["1.4"] == .done, "Phase 1 steps should be done")
        try expect(cleanStates["2.2a"] == .done, "Phase 2.2a should be done once in Finish")
        try expect(cleanStates["3.4"] == .done, "3.4 Commit changes should be done")
        try expect(cleanStates["3.5"] == .active, "3.5 Wrap-up should be active")
        try expect(cleanStates["3.6"] == .pending, "3.6 should remain honestly pending")

        let dirtyGit = GitStatusSnapshot(
            projectPath: "/tmp/his_v5",
            branch: "feature/YHIS-2618",
            upstream: "origin/dev_i18n",
            ahead: 2,
            behind: 0,
            changes: [GitFileChange(path: "src/Foo.java", kind: .modified)]
        )
        let dirtyEnriched = ProjectScanner.applyGitSignals(
            to: [baseTask],
            gitStatus: dirtyGit,
            branchCommitCounts: ["dev_i18n..feature/YHIS-2618": 2]
        )[0]
        try expect(dirtyEnriched.phase == .execute, "Dirty branch should stay in .execute, got \(dirtyEnriched.phase)")
        try expect(dirtyEnriched.isTaskBranchClean == false, "Expected dirty task branch")

        // Different checked-out branch -> isTaskBranchClean must stay nil (never falsely dirty) and warning must survive
        var warnedTask = baseTask
        warnedTask.workflowDefinition.warning = "Custom workflow warning"
        let otherBranchGit = GitStatusSnapshot(
            projectPath: "/tmp/his_v5",
            branch: "dev_i18n",
            changes: [GitFileChange(path: "other.txt", kind: .modified)]
        )
        let otherBranchEnriched = ProjectScanner.applyGitSignals(
            to: [warnedTask],
            gitStatus: otherBranchGit,
            branchCommitCounts: ["dev_i18n..feature/YHIS-2618": 2]
        )[0]
        try expect(otherBranchEnriched.isTaskBranchClean == nil, "Other checked-out branch must leave isTaskBranchClean nil")
        try expect(otherBranchEnriched.phase == .execute, "Unchecked-out branch must not auto-promote to finish")
        try expect(otherBranchEnriched.phaseWarning == "Custom workflow warning", "Workflow warning must survive applyGitSignals")

        // Review custom status should highlight 2.2a instead of 2.1
        var reviewTask = baseTask
        reviewTask.record.status = "review"
        let reviewStates = WorkflowParser.evaluateStepStates(for: reviewTask)
        try expect(reviewStates["2.1"] == .done, "Review status should treat 2.1 as done")
        try expect(reviewStates["2.2a"] == .active, "Review status should highlight 2.2a")

        // Duplicate phase numbers produce unique IDs
        let dupDef = WorkflowParser.parseWorkflow(
            markdown: """
            ## Phase Index
            ### Phase 2: Build
            - 2.1 Build `[required · once]`
            ### Phase 2: Verify
            - 2.2 Verify `[required · once]`
            """,
            workflowId: "dup",
            sourcePath: ".trellis/workflows/dup.md"
        )
        try expect(Set(dupDef.phases.map(\.id)).count == 2, "Duplicate phase numbers must yield unique IDs")

        let (inlinePlanPhase, inlinePlanWarn) = ProjectScanner.inferWorkflowPhase(
            status: "planning",
            archived: false,
            artifacts: TaskArtifacts(hasPrd: true, hasImplContextManifest: false, hasCheckContextManifest: false),
            checklist: []
        )
        try expect(inlinePlanPhase == .plan, "Expected .plan")
        try expect(inlinePlanWarn == nil, "Inline planning without jsonl manifests should not warn")

        try expect(SpecAndGitAnalyzer.isSafeGitRef("feature/YHIS-2618") == true, "Valid feature branch")
        try expect(SpecAndGitAnalyzer.isSafeGitRef("--all") == false, "Reject leading dash")
        try expect(SpecAndGitAnalyzer.isSafeGitRef("main..dev") == false, "Reject range syntax")
        try expect(SpecAndGitAnalyzer.isSafeGitRef("bad branch") == false, "Reject spaces")
    }

    public static func testAntigravityHookInstallerPathAndPayloadParsing() throws {
        let installer = HookInstaller(hookExecutablePath: "/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook")
        let agyPath = installer.configPath(for: .antigravity).path
        try expect(
            agyPath.hasSuffix("/.gemini/config/hooks.json"),
            "Antigravity global hook config must be ~/.gemini/config/hooks.json, got \(agyPath)"
        )

        // Antigravity stdout response policy: PreToolUse must emit {"decision":"ask"} (never {} which fails closed)
        try expect(
            HookResponsePolicy.stdoutResponse(agent: "antigravity", eventName: "PreToolUse") == #"{"decision":"ask"}"#,
            "Antigravity PreToolUse must emit decision=ask"
        )
        try expect(
            HookResponsePolicy.stdoutResponse(agent: "antigravity", eventName: "PostToolUse") == "{}",
            "Antigravity PostToolUse must emit {}"
        )
        try expect(
            HookResponsePolicy.stdoutResponse(agent: "antigravity", eventName: "Stop") == "{}",
            "Antigravity Stop must emit {}"
        )
        try expect(
            HookResponsePolicy.stdoutResponse(agent: "cursor", eventName: "preToolUse") == "{}",
            "Cursor hooks must emit {}"
        )
        try expect(
            HookResponsePolicy.stdoutResponse(agent: "claude", eventName: "PreToolUse") == nil,
            "Claude hooks should emit nothing on stdout"
        )
        try expect(
            HookResponsePolicy.inferEventName(overrides: HookOverrides(agent: "antigravity"), rawInput: #"{"toolCall":{"name":"read_file"}}"#) == "PreToolUse",
            "Missing hookEventName with toolCall must infer PreToolUse"
        )

        // Antigravity merged hooks must omit PreToolUse (a monitoring HUD must never gate or auto-allow tools)
        // and pass explicit --event flags on passive observer hooks.
        let agyHooks = try HookInstaller.mergeAntigravityHooks(
            root: [:],
            command: "'/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook' hook --agent antigravity",
            uninstall: false
        )
        let agyGroup = agyHooks["trellis-hud"] as? [String: Any]
        try expect(
            agyGroup?["PreToolUse"] == nil,
            "Antigravity HUD hooks must NOT register PreToolUse"
        )
        let agyPostToolGroups = agyGroup?["PostToolUse"] as? [[String: Any]]
        let agyPostToolCmd = ((agyPostToolGroups?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String) ?? ""
        try expect(agyPostToolCmd.contains("--event PostToolUse"), "Antigravity PostToolUse command must include --event PostToolUse")

        // Standard hook merge must not attach wildcard hook into a narrow matcher group and must upgrade later groups
        let narrowPlusLegacy: [String: Any] = [
            "hooks": [
                "PreToolUse": [
                    ["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/local/bin/other-hook"]]],
                    ["matcher": "*", "hooks": [["type": "command", "command": "\"/Applications/Trellis-Card.app/Contents/MacOS/trellis-card\" hook --agent claude"]]],
                ],
            ],
        ]
        let upgradedStd = try HookInstaller.mergeStandardHooks(
            root: narrowPlusLegacy,
            command: "'/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook' hook --agent claude",
            uninstall: false
        )
        let stdPre = ((upgradedStd["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]]) ?? []
        try expect(stdPre.count == 2, "Expected 2 matcher groups preserved")
        let bashHooks = (stdPre[0]["hooks"] as? [[String: Any]]) ?? []
        let starHooks = (stdPre[1]["hooks"] as? [[String: Any]]) ?? []
        try expect(bashHooks.count == 1, "Narrow Bash matcher must remain untouched")
        try expect(starHooks.count == 1 && (starHooks[0]["command"] as? String)?.contains("trellis-card-hook") == true, "Wildcard matcher must upgrade legacy trellis-card command")

        let narrowOnly: [String: Any] = [
            "hooks": [
                "PreToolUse": [
                    ["matcher": "Bash", "hooks": [["type": "command", "command": "/usr/local/bin/other-hook"]]],
                ],
            ],
        ]
        let appendedStd = try HookInstaller.mergeStandardHooks(
            root: narrowOnly,
            command: "'/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook' hook --agent claude",
            uninstall: false
        )
        let appendedPre = ((appendedStd["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]]) ?? []
        try expect(appendedPre.count == 2, "Should create new '*' matcher group instead of attaching to narrow 'Bash' group")
        try expect((appendedPre[1]["matcher"] as? String) == "*", "New group must have '*' matcher")

        // Updating legacy cursor hook must replace old trellis-card binary path in place
        let legacyCursor: [String: Any] = [
            "version": 1,
            "hooks": [
                "preToolUse": [
                    ["command": "\"/Applications/Trellis-Card.app/Contents/MacOS/trellis-card\" hook --agent cursor", "timeout": 30],
                ],
            ],
        ]
        let mergedCursor = try HookInstaller.mergeCursorHooks(
            root: legacyCursor,
            command: "'/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook' hook --agent cursor",
            uninstall: false
        )
        let preTool = ((mergedCursor["hooks"] as? [String: Any])?["preToolUse"] as? [[String: Any]]) ?? []
        try expect(preTool.count == 1, "Expected 1 cursor preToolUse entry after upgrade, got \(preTool.count)")
        try expect(
            (preTool[0]["command"] as? String)?.contains("trellis-card-hook") == true,
            "Legacy trellis-card command must be upgraded to trellis-card-hook"
        )

        // Antigravity PreToolUse payload uses nested toolCall.name/args and workspacePaths
        let agyPayload = """
        {
          "conversationId": "conv-agy-1",
          "workspacePaths": ["/tmp/demo-agy"],
          "hookEventName": "PreToolUse",
          "lastUserInput": "Check why HUD has no live data",
          "toolCall": {
            "id": "toolu_01",
            "name": "run_command",
            "args": {
              "CommandLine": "git status"
            }
          }
        }
        """
        let event = try HookEventParser.parsePayload(agyPayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(event.sessionId == "conv-agy-1", "Expected conversationId")
        try expect(event.eventName == "PreToolUse", "Expected PreToolUse")
        try expect(event.toolName == "run_command", "Expected nested toolCall.name run_command, got \(event.toolName ?? "nil")")
        try expect(event.toolInput?.command == "git status", "Expected nested CommandLine, got \(event.toolInput?.command ?? "nil")")
        try expect(event.activity == "git status", "Expected activity git status, got \(event.activity ?? "nil")")
    }

    public static func testMemoryReaderExtractsQuotedAntigravityCwdAndPiTranscript() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-mem2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let repoDir = tmp.appendingPathComponent("his_v5", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir.appendingPathComponent(".trellis"), withIntermediateDirectories: true)
        let repoPath = ConfigStore.normalizePath(repoDir.path)

        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        let agyDir = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-quoted/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: agyDir, withIntermediateDirectories: true)

        let bigSystem = String(repeating: "x", count: 60_000)
        let agyTranscript = """
        {"type":"USER_INPUT","created_at":"2026-12-10T02:00:00Z","content":"<USER_REQUEST>排查 HIS 套餐外加项</USER_REQUEST><ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"}
        {"type":"SYSTEM_MESSAGE","created_at":"2026-12-10T02:00:01Z","content":"\(bigSystem)"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-10T02:00:02Z","content":"开始排查代码","tool_calls":[{"name":"read_file","args":{"Path":"\\"\(repoPath)/src/App.java\\""}}]}
        """
        try agyTranscript.write(to: agyDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        var encodedRepo = repoPath
        if encodedRepo.hasPrefix("/") { encodedRepo.removeFirst() }
        encodedRepo = "--" + encodedRepo.replacingOccurrences(of: "/", with: "-") + "--"
        let piDir = fakeHome.appendingPathComponent(".pi/agent/sessions/\(encodedRepo)", isDirectory: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
        let piTranscript = """
        {"type":"session","version":3,"id":"pi-sess-1","timestamp":"2026-12-09T06:00:00Z","cwd":"\(repoPath)"}
        {"type":"message","id":"m1","message":{"role":"user","content":[{"type":"text","text":"请帮我检查 Pi 会话预览"}]}}
        {"type":"message","id":"m2","message":{"role":"assistant","content":[{"type":"thinking","thinking":"internal"},{"type":"text","text":"好的，我来检查。"}]}}
        """
        try piTranscript.write(to: piDir.appendingPathComponent("2026-12-09_pi-sess-1.jsonl"), atomically: true, encoding: .utf8)

        let sessions = MemoryReader.scanLocalSessions(projectPath: repoPath, limit: 10, homeDirectory: fakeHome.path)
        try expect(sessions.count == 2, "Expected 2 local sessions (Antigravity + Pi), got \(sessions.count)")

        guard let agy = sessions.first(where: { $0.platform == .antigravity }),
              let pi = sessions.first(where: { $0.platform == .pi }) else {
            throw Failure(message: "Missing expected Antigravity or Pi session")
        }
        try expect(agy.title == "排查 HIS 套餐外加项", "Expected cleaned Antigravity title, got \(agy.title ?? "nil")")
        try expect(pi.title == "请帮我检查 Pi 会话预览", "Expected Pi fallback title from first user message, got \(pi.title ?? "nil")")
        try expect(!pi.excerpts.isEmpty, "Expected Pi initial excerpts to be populated")

        let agyTurns = MemoryReader.loadSessionExcerpts(for: agy)
        try expect(agyTurns.count == 2, "Expected 2 Antigravity dialogue turns, got \(agyTurns.count)")
        let piTurns = MemoryReader.loadSessionExcerpts(for: pi)
        try expect(piTurns.count == 2, "Expected 2 Pi dialogue turns, got \(piTurns.count)")
        try expect(piTurns[1].snippet == "好的，我来检查。", "Expected Pi assistant text without thinking block")

        // Verify maxTurns preserves the latest turns rather than dropping the tail
        let latestOne = MemoryReader.loadSessionExcerpts(for: pi, maxTurns: 1)
        try expect(latestOne.count == 1 && latestOne[0].snippet == "好的，我来检查。", "maxTurns must retain the most recent turn")
    }

    public static func testMemoryReaderAntigravityMultiWorkspaceSubagentFilterAndDotTrellisRoot() throws {
        MemoryReader.clearCache()
        defer { MemoryReader.clearCache() }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-agy-db-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let repoA = tmp.appendingPathComponent("his_v5", isDirectory: true)
        let repoB = tmp.appendingPathComponent("his-deploy-docs", isDirectory: true)
        let repoC = tmp.appendingPathComponent("unrelated-repo", isDirectory: true)
        try fm.createDirectory(at: repoA.appendingPathComponent(".trellis/.git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoB.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoC.appendingPathComponent(".git"), withIntermediateDirectories: true)

        let normA = ConfigStore.normalizePath(repoA.path)
        let normB = ConfigStore.normalizePath(repoB.path)
        let normC = ConfigStore.normalizePath(repoC.path)

        let docsFile = repoB.appendingPathComponent("deploy.md")
        let noiseFile = repoC.appendingPathComponent("noise.txt")
        let dotTrellisTaskFile = repoA.appendingPathComponent(".trellis/tasks/demo/design.md")
        try "# Deploy\n".write(to: docsFile, atomically: true, encoding: .utf8)
        try "noise\n".write(to: noiseFile, atomically: true, encoding: .utf8)
        try fm.createDirectory(at: dotTrellisTaskFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# Design\n".write(to: dotTrellisTaskFile, atomically: true, encoding: .utf8)

        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        let agyRoot = fakeHome.appendingPathComponent(".gemini/antigravity", isDirectory: true)
        let brainRoot = agyRoot.appendingPathComponent("brain", isDirectory: true)
        try fm.createDirectory(at: brainRoot, withIntermediateDirectories: true)

        func writeTranscript(_ convId: String, lines: [String]) throws {
            let logsDir = brainRoot.appendingPathComponent("\(convId)/.system_generated/logs", isDirectory: true)
            try fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(
                to: logsDir.appendingPathComponent("transcript.jsonl"),
                atomically: true,
                encoding: .utf8
            )
        }

        // 1. Multi-workspace session whose transcript only reads repoB & repoC, but DB binds [repoA, repoB]
        try writeTranscript("conv-multi", lines: [
            #"{"type":"USER_INPUT","created_at":"2026-12-28T02:24:33Z","content":"<USER_REQUEST>Review 2889 deploy docs</USER_REQUEST>"}"#,
            """
            {"type":"PLANNER_RESPONSE","created_at":"2026-12-28T02:25:00Z","content":"Checking deploy docs.","tool_calls":[{"name":"read_file","args":{"Path":"\(docsFile.path)"}},{"name":"read_file","args":{"Path":"\(noiseFile.path)"}}]}
            """,
        ])

        // 2. DB-marked subagent (even if it has USER_INPUT, must be filtered out)
        try writeTranscript("conv-sub-db", lines: [
            #"{"type":"USER_INPUT","created_at":"2026-12-28T04:12:00Z","content":"<USER_REQUEST>Subagent brief</USER_REQUEST>"}"#,
        ])

        // 3. Non-DB subagent / empty-dialogue session touching repoA/.trellis (no USER_INPUT)
        try writeTranscript("conv-sub-nodb", lines: [
            #"{"type":"SYSTEM_MESSAGE","created_at":"2026-12-28T04:13:00Z","content":"<SYSTEM_MESSAGE>Swarm worker</SYSTEM_MESSAGE>"}"#,
            """
            {"type":"PLANNER_RESPONSE","created_at":"2026-12-28T04:14:00Z","tool_calls":[{"name":"read_file","args":{"Path":"\(dotTrellisTaskFile.path)"}}]}
            """,
        ])

        // 4. Normal top-level session not in DB, touching repoA/.trellis/.git
        try writeTranscript("conv-dot-trellis", lines: [
            #"{"type":"USER_INPUT","created_at":"2026-12-28T04:15:00Z","content":"<USER_REQUEST>Inspect .trellis task</USER_REQUEST>"}"#,
            """
            {"type":"PLANNER_RESPONSE","created_at":"2026-12-28T04:16:00Z","content":"Reading task design.","tool_calls":[{"name":"read_file","args":{"Path":"\(dotTrellisTaskFile.path)"}}]}
            """,
        ])

        // Seed WAL-mode conversation_summaries.db and close cleanly (like antigravity-cli without -wal/-shm)
        let dbPath = agyRoot.appendingPathComponent("conversation_summaries.db").path
        var db: OpaquePointer?
        try expect(sqlite3_open(dbPath, &db) == SQLITE_OK && db != nil, "Failed to create test SQLite DB")
        let wsJson = String(data: try JSONSerialization.data(withJSONObject: [
            URL(fileURLWithPath: normA).absoluteString,
            URL(fileURLWithPath: normB).absoluteString,
        ]), encoding: .utf8)!
        let escWs = wsJson.replacingOccurrences(of: "'", with: "''")
        let setupSQL = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id TEXT PRIMARY KEY,
            title TEXT NOT NULL DEFAULT '',
            workspace_uris TEXT NOT NULL DEFAULT '[]',
            parent_conversation_id TEXT NOT NULL DEFAULT '',
            nesting_depth INTEGER NOT NULL DEFAULT 0
        );
        INSERT INTO conversation_summaries VALUES ('conv-multi', 'Deploy Docs Review', '\(escWs)', '', 0);
        INSERT INTO conversation_summaries VALUES ('conv-sub-db', '', '\(escWs)', 'conv-multi', 1);
        """
        try expect(sqlite3_exec(db, setupSQL, nil, nil, nil) == SQLITE_OK, "Failed to seed conversation_summaries.db")
        sqlite3_close(db)

        // Verify repoA finds conv-multi (with cwd == normA) and conv-dot-trellis (with cwd == normA, NOT .trellis)
        let sessionsA = MemoryReader.scanLocalSessions(projectPath: normA, limit: 20, homeDirectory: fakeHome.path)
        let idsA = Set(sessionsA.map(\.id))
        try expect(idsA == Set(["conv-multi", "conv-dot-trellis"]), "Expected conv-multi & conv-dot-trellis for repoA, got \(idsA)")
        try expect(sessionsA.first(where: { $0.id == "conv-multi" })?.cwd == normA, "Multi-workspace session must resolve cwd to repoA when scanning repoA")
        try expect(sessionsA.first(where: { $0.id == "conv-dot-trellis" })?.cwd == normA, "Standalone .trellis/.git must normalize cwd to repoA")

        // Immediately scan repoB (tests cache isolation): conv-multi must now report cwd == normB
        let sessionsB = MemoryReader.scanLocalSessions(projectPath: normB, limit: 20, homeDirectory: fakeHome.path)
        try expect(sessionsB.map(\.id) == ["conv-multi"], "Expected only conv-multi for repoB, got \(sessionsB.map(\.id))")
        try expect(sessionsB.first?.cwd == normB, "Multi-workspace session must resolve cwd to repoB when scanning repoB")

        // Unrelated repoC must NOT pick up conv-multi despite its stray read_file
        let sessionsC = MemoryReader.scanLocalSessions(projectPath: normC, limit: 20, homeDirectory: fakeHome.path)
        try expect(sessionsC.isEmpty, "Expected 0 sessions for unrelated repoC, got \(sessionsC.map(\.id))")

        // Corrupt DB must degrade silently back to JSONL voting without crashing
        MemoryReader.clearCache()
        try "corrupt-sqlite-bytes".write(toFile: dbPath, atomically: true, encoding: .utf8)
        let degradedA = MemoryReader.scanLocalSessions(projectPath: normA, limit: 20, homeDirectory: fakeHome.path)
        try expect(degradedA.map(\.id) == ["conv-dot-trellis"], "Corrupt DB fallback should keep conv-dot-trellis and drop subagents, got \(degradedA.map(\.id))")
    }

    public static func testLaunchAtLoginManagerWriteReadAndDisablePlist() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-login-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let appBundle = home.appendingPathComponent("Applications/TrellisHUD.app", isDirectory: true)
        let execURL = appBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)
        try fm.createDirectory(at: execURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        final class FlagBox: @unchecked Sendable {
            var enabledLabel: String?
        }
        let spy = FlagBox()

        let manager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: appBundle.path,
            executablePath: execURL.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path,
            enableLaunchdOverride: { label in spy.enabledLabel = label },
            queryLaunchdDisabledState: { _ in false }
        )

        let initial = manager.currentStatus()
        try expect(initial.isSupported == true, "Expected packaged app to support launch at login")
        try expect(initial.isEnabled == false, "Expected launch at login disabled initially")
        try expect(initial.isInApplicationsFolder == true, "Expected ~/Applications app to be recognized as in Applications")
        try expect(initial.needsRelocationWarning == false, "Expected no relocation warning in Applications")

        let enabled = try manager.setEnabled(true)
        try expect(enabled.isEnabled == true, "Expected launch at login enabled after setEnabled(true)")
        try expect(spy.enabledLabel == "com.superjinge.trellis-hud", "Expected launchctl enable override to be called")
        try expect(enabled.registeredExecutablePath == execURL.standardizedFileURL.path, "Expected registered executable path to match")

        guard let plistURL = manager.plistURL else {
            throw Failure(message: "Missing plistURL")
        }
        let plistData = try Data(contentsOf: plistURL)
        let raw = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)
        guard let dict = raw as? [String: Any] else {
            throw Failure(message: "LaunchAgent plist did not decode to dictionary")
        }
        try expect((dict["Label"] as? String) == "com.superjinge.trellis-hud", "Expected Label key")
        try expect((dict["AssociatedBundleIdentifiers"] as? String) == "com.superjinge.trellis-hud", "Expected AssociatedBundleIdentifiers key")
        try expect((dict["Program"] as? String) == execURL.standardizedFileURL.path, "Expected Program key")
        try expect((dict["RunAtLoad"] as? Bool) == true, "Expected RunAtLoad = true")
        try expect((dict["LimitLoadToSessionType"] as? String) == "Aqua", "Expected Aqua session type")
        try expect((dict["ProcessType"] as? String) == "Interactive", "Expected Interactive process type")

        let disabled = try manager.setEnabled(false)
        try expect(disabled.isEnabled == false, "Expected launch at login disabled after setEnabled(false)")
        try expect(!fm.fileExists(atPath: plistURL.path), "Expected plist to be removed on disable")
    }

    public static func testLaunchAtLoginManagerGuardsRawBinaryAndSyncsMovedApp() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-login-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)

        // 1. Raw executable must not be supported
        let rawManager = LaunchAtLoginManager(
            bundleIdentifier: nil,
            bundlePath: tmp.appendingPathComponent("TrellisHUD").path,
            executablePath: tmp.appendingPathComponent("TrellisHUD").path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path
        )
        try expect(rawManager.isSupported == false, "Raw binary should not support launch at login")
        var threwNotBundled = false
        do {
            _ = try rawManager.setEnabled(true)
        } catch LaunchAtLoginError.notBundledApp {
            threwNotBundled = true
        }
        try expect(threwNotBundled, "Expected LaunchAtLoginError.notBundledApp for raw binary")

        // 2. Dev copy outside Applications warns about relocation
        let devBundle = home.appendingPathComponent("Documents/build/TrellisHUD.app", isDirectory: true)
        let devExec = devBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)
        try fm.createDirectory(at: devExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: devExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: devExec.path)

        let devManager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: devBundle.path,
            executablePath: devExec.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path
        )
        let devEnabled = try devManager.setEnabled(true)
        try expect(devEnabled.needsRelocationWarning == true, "Expected relocation warning outside Applications")

        // 3. Launching installed ~/Applications copy automatically upgrades the plist path
        let appsBundle = home.appendingPathComponent("Applications/TrellisHUD.app", isDirectory: true)
        let appsExec = appsBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)
        try fm.createDirectory(at: appsExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: appsExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appsExec.path)

        let appsManager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: appsBundle.path,
            executablePath: appsExec.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path
        )
        let syncedApps = appsManager.syncExistingAgentIfNeeded()
        try expect(syncedApps.registeredExecutablePath == appsExec.standardizedFileURL.path, "Expected Applications copy to upgrade plist path")
        try expect(syncedApps.needsRelocationWarning == false, "Expected no relocation warning after sync to Applications")

        // 4. Subsequent dev build launch must NOT overwrite valid Applications registration
        let devSynced = devManager.syncExistingAgentIfNeeded()
        try expect(devSynced.registeredExecutablePath == appsExec.standardizedFileURL.path, "Dev copy must not clobber valid Applications registration")

        // 5. If Applications binary disappears, syncing repairs the broken plist path
        try fm.removeItem(at: appsExec)
        let repaired = devManager.syncExistingAgentIfNeeded()
        try expect(repaired.registeredExecutablePath == devExec.standardizedFileURL.path, "Missing registered binary should be repaired on sync")
    }

    public static func testLaunchAtLoginManagerParsesLaunchctlDisabledState() throws {
        let sample = """
        disabled services = {
            "com.superjinge.trellis-hud.helper" => disabled
            "com.superjinge.trellis-hud" => disabled
            "com.example.other" => enabled
        }
        """
        try expect(
            LaunchAtLoginManager.parseLaunchctlDisabledState(output: sample, label: "com.superjinge.trellis-hud") == true,
            "Expected exact label disabled match"
        )
        try expect(
            LaunchAtLoginManager.parseLaunchctlDisabledState(output: sample, label: "com.example.other") == false,
            "Expected enabled match"
        )
        try expect(
            LaunchAtLoginManager.parseLaunchctlDisabledState(output: sample, label: "com.superjinge.trellis") == nil,
            "Prefix must not match distinct label"
        )

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-login-disabled-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        let launchAgents = tmp.appendingPathComponent("LaunchAgents", isDirectory: true)
        let appBundle = tmp.appendingPathComponent("Applications/TrellisHUD.app", isDirectory: true)
        let execURL = appBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)
        try fm.createDirectory(at: execURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let manager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: appBundle.path,
            executablePath: execURL.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: tmp.path,
            queryLaunchdDisabledState: { _ in true }
        )
        let status = try manager.setEnabled(true)
        try expect(status.isDisabledBySystem == true, "Expected isDisabledBySystem = true when launchd reports disabled")
        try expect(status.isEnabled == false, "Expected isEnabled = false when blocked by System Settings override")
    }

    public static func runAll() throws {
        try testTaskRecordDecodesCanonicalAndLegacySubtasks()
        try testAppLanguageConfigTolerantDecode()
        try testMarkdownChecklistParserHandlesSectionsCodeFencesAndACs()
        try testFrontmatterPathExtractorParsesBlockFlowAndBraceGlobs()
        try testProjectScannerDiscoversTasksSymlinkGuardAndTaskDirectoryPath()
        try testSpecAnalyzerHandlesThreeLevelMonorepoGlobAndCJKGitPaths()
        try testChannelReaderReducesWorkersThreadsBroadcastAndPendingMessages()
        try testMemoryReaderScansJournalsAndSearchesAntigravitySessions()
        try testHookEventParserTimestampsAndArchiveSkip()
        try testSubprocessRunnerLargeOutputDoesNotDeadlock()
        try testNotchEarWidthClampsNonFiniteAndOutOfRange()
        try testWorkspaceSelectionKeepsLiveProjectDuringStaleRefresh()
        try testWorkspaceSelectionNormalizesPreferredPath()
        try testProjectDetailsRefreshKeepsSelectedTask()
        try testAutoFollowDoesNotStealWhileInspecting()
        try testAutoFollowStealsWhenAmbient()
        try testNotchHUDFollowsMouseOntoSecondaryDisplay()
        try testNotchHUDStaysOnSecondaryWhenPointerIsThere()
        try testSimulatedNotchCutoutMatchesHardwareShape()
        try testWorkflowResolverPrefersTaskThenDeveloperThenConfig()
        try testEdgePillStaysOnPanelScreen()
        try testMermaidRenderSignalIgnoresStaleTokensAndEmptyDiagrams()
        try testWorkflowParserParsesReviewFirstStepsAndFlowSummary()
        try testWorkflowResolutionFallsBackOnMissingVariantAndWarns()
        try testGitSignalsPromoteCommittedCleanTaskToFinishAndEvaluateSteps()
        try testAntigravityHookInstallerPathAndPayloadParsing()
        try testMemoryReaderExtractsQuotedAntigravityCwdAndPiTranscript()
        try testMemoryReaderAntigravityMultiWorkspaceSubagentFilterAndDotTrellisRoot()
        try testLaunchAtLoginManagerWriteReadAndDisablePlist()
        try testLaunchAtLoginManagerGuardsRawBinaryAndSyncsMovedApp()
        try testLaunchAtLoginManagerParsesLaunchctlDisabledState()
        try testSpecBudgetLimitsAndOversizedEvaluation()
        try testTrellisVersionDriftComparisonAndBannerExtraction()
        try testCLIResolverSemVerSortAndStrictConflictExtraction()
        try testVerifyOnlyWorkflowPlanningStepsAndNoFalseContextWarning()
        try testWorktreeGitSignalsAndGovernanceIntegration()
        try testAntigravityAndPiEndToEndParsingAndMemoryScoping()
        try testWorktreeResolverDualRootSymlinkDiscoveryConfigAndBoundary()
        try testWorktreeResolverSubmoduleExclusionAndMissingCommonDirFallback()
        try testWorktreeFamilyRealGitWorktree()
        try testHookEventParserLinkedWorktreeAndToolClassification()
        try testMemoryReaderAggregatesLinkedWorktreeSessions()
        try testTaskHierarchyDisplayStatusAndParentChildLinks()
        try testTaskActionRunnerSpecCheckAndWorkflowCheckFallbacks()
        try testBridgeTemplatesFindTrellisRootWithNode()
        try testTaskHierarchyOrderingSignalsWorkflowAndConcurrency()
        try testStartCommitSharedBranchChecklistAndSelectionPolicy()
        try testWorkspaceChangeClassifierScopesAndBatchMerging()
        try testWorkspaceRefreshPlanRoutingSelectedAndOtherProjects()
        try testWorkspacePerProjectScopeIsolationMergingAndDottedTaskDirs()
        try testProjectScannerArchiveCacheHitInvalidationAndEviction()
        try testMermaidRenderMachineIgnoresStaleTokensAndStrayReady()
        try testMermaidRenderMachineCancellationAndImmediateFailures()
        try testMermaidRenderMachineScriptMissingAndProcessTermination()
        try testMermaidRenderMachineProcessTerminationResetsToColdAndReboots()
        try testSessionRegistryStaleGraceWindowAndSameSecondOrdering()
        try testFocusEngineHoldClockAntiPingPongAndNoSplitBrain()
        try testSpecBudgetsInlineCommentsConfigStoreAndArchiveSafety()
        try testTaskActionRunnerRejectsArchiveWithoutNoCommitSupport()
        try testGoldenFixturesStayInSyncWithSiblingTrellisRepo()
        try testGoldenTaskHierarchyContract()
        try testGoldenTaskLifecycleContract()
        try testGoldenWorktreeRootsContract()
        try testGoldenHookEventsContract()
        try testGoldenWorkflowSelectionAndUTF8Contract()
        try testGoldenSessionLifecycleContract()
        try testGoldenChannelWorkerContract()
        try testWorkflowParserHardeningAndLifecycleAndGitSubmoduleRejection()
        try testChannelReaderBoundedLogBoundaryCases()
        try testHUDPresentationOverlayAndEscapeInvariants()
        try testHUDPresentationAnimationHoverAndModeTransitions()
        try testPointerGestureCornersDragTapAndCancellation()
        try testHookInstallerHealthDiagnosticsAndTOMLHardening()
        try testLaunchAtLoginDanglingExecutableIsNotEnabledButStillRepairs()
        try testChannelReaderForumAliasesStatusEventsAndTimeline()
        try testChannelReaderSidecarGhostDetectionAndLogTailParsing()
        try testTaskActionRunnerChannelCLIBuildersMatchTrellisCLI()
        try testWorkspaceChangeClassifierDetectsChannelSidecars()
        try testContextManifestsAndTaskExecutionProjectorIsolation()
        try testDocumentLoaderStateTransitionsAndStaleRejection()
        try testPendingIncrementalRefreshAndCancellationMatrix()
        try testProjectScopedMutationMutualExclusion()
        try testToastQueueErrorPriorityAndCollapsedDeferral()
    }

    public static func testSpecBudgetLimitsAndOversizedEvaluation() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-spec-budget-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let specDir = tmp.appendingPathComponent(".trellis/spec/backend", isDirectory: true)
        try FileManager.default.createDirectory(at: specDir, withIntermediateDirectories: true)

        try """
        context_injection:
          max_file_bytes: 500 # hard cap
        spec_injection:
          max_spec_chars: 200
        """.write(
            to: tmp.appendingPathComponent(".trellis/config.yaml"),
            atomically: true,
            encoding: .utf8
        )

        let limits = SpecAndGitAnalyzer.readSpecBudgetLimits(projectPath: tmp.path)
        try expect(limits.hardMaxBytes == 500, "Expected hardMaxBytes=500, got \(limits.hardMaxBytes)")
        try expect(limits.softMaxChars == 200, "Expected softMaxChars=200, got \(limits.softMaxChars)")

        try ("# Small\n" + String(repeating: "a", count: 80)).write(
            to: specDir.appendingPathComponent("small.md"),
            atomically: true,
            encoding: .utf8
        )
        try ("---\nname: soft\n---\n\n# Soft\n" + String(repeating: "b", count: 240) + "\n").write(
            to: specDir.appendingPathComponent("soft.md"),
            atomically: true,
            encoding: .utf8
        )
        try ("# Huge\n" + String(repeating: "c", count: 550)).write(
            to: specDir.appendingPathComponent("huge.md"),
            atomically: true,
            encoding: .utf8
        )

        let specs = SpecAndGitAnalyzer.scanSpecs(projectPath: tmp.path)
        let byName = Dictionary(uniqueKeysWithValues: specs.map { ($0.name, $0) })
        try expect(byName["small"]?.budgetStatus == .ok, "small.md must be ok")
        try expect(byName["soft"]?.budgetStatus == .softOversized, "soft.md must be softOversized")
        try expect(byName["soft"]?.lineCount == 6, "soft.md physical lineCount must include frontmatter & blank lines without trailing-LF off-by-one (got \(byName["soft"]?.lineCount ?? -1))")
        try expect(byName["huge"]?.budgetStatus == .oversized, "huge.md must be oversized")
        try expect((byName["huge"]?.byteSize ?? 0) > 500, "huge.md must record UTF-8 byteSize")

        try expect(SpecAndGitAnalyzer.countPhysicalLines("") == 0, "Empty string has 0 lines")
        try expect(SpecAndGitAnalyzer.countPhysicalLines("a") == 1, "Single line without LF has 1 line")
        try expect(SpecAndGitAnalyzer.countPhysicalLines("a\n") == 1, "Single line with trailing LF has 1 line")
        try expect(SpecAndGitAnalyzer.countPhysicalLines("a\r\nb\r\n") == 2, "CRLF lines match physical count")
        try expect(
            SpecDocument(relativePath: "a.md", absolutePath: "/a.md", name: "a", category: "c", charCount: 850).formattedCharCount == "850 ch",
            "formattedCharCount below 1000 must show raw count"
        )
        try expect(
            SpecDocument(relativePath: "b.md", absolutePath: "/b.md", name: "b", category: "c", charCount: 10277).formattedCharCount == "10.3k ch",
            "formattedCharCount >= 1000 must format as k ch"
        )

        let prompt = SpecAndGitAnalyzer.buildSpecCleanupPrompt(specs: specs, projectName: "demo", limits: limits)
        try expect(prompt.contains(".trellis/spec/backend/huge.md"), "Cleanup prompt must list oversized spec")
        try expect(prompt.contains(".trellis/spec/backend/soft.md"), "Cleanup prompt must list soft-oversized spec")
        try expect(prompt.contains("/ 6L)"), "Cleanup prompt must report exact physical line count")
    }

    public static func testTrellisVersionDriftComparisonAndBannerExtraction() throws {
        let bannerOutput = """
        ⚠️  Trellis update available: 0.6.14 → 0.7.1-personal.4
           Run: trellis update

        0.7.1-personal.4
        """
        try expect(
            TrellisVersionComparator.extractVersion(from: bannerOutput) == "0.7.1-personal.4",
            "Must extract final semver token ignoring update banner"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "0.6.14", cliVersion: "0.7.1-personal.4") == .outdated,
            "0.6.14 vs 0.7.1-personal.4 must be outdated"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "0.7.1-personal.4", cliVersion: "0.7.1-personal.4") == .upToDate,
            "Identical versions must be upToDate"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "0.7.1-personal.3", cliVersion: "0.7.1-personal.4") == .outdated,
            "Prerelease 3 vs 4 must be outdated"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "0.8.0", cliVersion: "0.7.1-personal.4") == .ahead,
            "Newer workspace version must be ahead"
        )

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-ver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent(".trellis/tasks", isDirectory: true),
            withIntermediateDirectories: true
        )
        try "0.6.14\n".write(
            to: tmp.appendingPathComponent(".trellis/.version"),
            atomically: true,
            encoding: .utf8
        )
        let info = ProjectScanner.scanProjectInfo(projectPath: tmp.path)
        try expect(info.trellisVersion == "0.6.14", "ProjectInfo must read .trellis/.version")

        let dryRunOutput = """
          Modified by you (need your decision):
            ? .trellis/config.yaml
            ? AGENTS.md
          ✓ Created: .cursor/skills/trellis-update-spec/SKILL.md.new
        """
        let conflicts = TaskActionRunner.extractConflictPaths(from: dryRunOutput)
        try expect(
            conflicts == [".trellis/config.yaml", "AGENTS.md", ".cursor/skills/trellis-update-spec/SKILL.md"],
            "Must extract both `?` and `✓ Created: *.new` conflict paths, got \(conflicts)"
        )
        let mergePrompt = TaskActionRunner.buildMergeNewFilesPrompt(projectName: "his_v5", conflictPaths: conflicts)
        try expect(mergePrompt.contains("`.trellis/config.yaml` ↔ `.trellis/config.yaml.new`"), "Merge prompt must pair original and .new")
        try expect(mergePrompt.contains("AGENTS.md.new"), "Merge prompt must include AGENTS.md.new")

        let batchItems = [
            BatchProjectUpdateItem(
                projectName: "clean-repo",
                projectPath: "/tmp/clean-repo",
                fromVersion: "0.6.14",
                state: .succeededClean,
                conflictPaths: []
            ),
            BatchProjectUpdateItem(
                projectName: "his_v5",
                projectPath: "/tmp/his_v5",
                fromVersion: "0.7.1-personal.4",
                state: .succeededWithNewFiles,
                conflictPaths: [".trellis/config.yaml", "AGENTS.md"]
            ),
        ]
        let batchPrompt = TaskActionRunner.buildBatchMergeNewFilesPrompt(items: batchItems)
        try expect(!batchPrompt.contains("clean-repo"), "Batch prompt should omit clean repos with zero .new files")
        try expect(batchPrompt.contains("his_v5"), "Batch prompt must include repos with .new files")
        try expect(batchPrompt.contains(".trellis/config.yaml.new"), "Batch prompt must include absolute .new path")
    }

    public static func testCLIResolverSemVerSortAndStrictConflictExtraction() throws {
        // 1. Numeric SemVer sorting for nvm Node version directories (v25 > v22 > v18 > v9 > v8)
        let sortedVersions = TrellisCLIResolver.sortNodeVersionNamesDescending([
            "v9.11.2", "v25.2.1", "v22.1.0", "v18.20.4", "v8.17.0", ".DS_Store",
        ])
        try expect(
            sortedVersions == ["v25.2.1", "v22.1.0", "v18.20.4", "v9.11.2", "v8.17.0"],
            "Expected numeric descending nvm sort, got \(sortedVersions)"
        )

        // 2. Strict TrellisVersionComparator parsing (reject malformed core tokens, handle +build and v-prefix)
        try expect(
            TrellisVersionComparator.compare(projectVersion: "1.foo.2", cliVersion: "1.2.0") == .differentChannel,
            "Malformed non-numeric version segment must not coerce to 1.2.0"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "0.7.1+build.5", cliVersion: "0.7.1") == .upToDate,
            "SemVer build metadata must be stripped during comparison"
        )
        try expect(
            TrellisVersionComparator.compare(projectVersion: "v0.7.1-personal.6", cliVersion: "0.7.1-personal.6") == .upToDate,
            "Matching prereleases differing only by leading v must be upToDate"
        )
        try expect(
            TrellisVersionComparator.extractVersion(from: "0.7.1-personal.6+abc123\n") == "0.7.1-personal.6+abc123",
            "extractVersion should accept SemVer +build metadata"
        )

        // 3. Strict separation between preview modified paths and created `.new` paths
        let mixedDryRun = """
          Files to delete:
            ? .claude/commands/old.md (modified, skipped)

          Shadowed legacy Antigravity skills cleanup (.agent/skills/ → .agents/skills/):
            ? .agent/skills/trellis-check/ (contains modified or custom files, skipped — merge into .agents/skills/ manually)

          Modified by you (need your decision):
            ? .trellis/config.yaml
            ? AGENTS.md

          Config sections to add:
            + "Spec Injection (Soft Cap)" → .trellis/config.yaml
        """
        let previewPaths = TaskActionRunner.extractModifiedPreviewPaths(from: mixedDryRun)
        try expect(
            previewPaths == [".trellis/config.yaml", "AGENTS.md"],
            "extractModifiedPreviewPaths must ignore skipped delete/legacy lines, got \(previewPaths)"
        )
        let dryRunCreatedNew = TaskActionRunner.extractCreatedNewFilePaths(from: mixedDryRun)
        try expect(
            dryRunCreatedNew.isEmpty,
            "Dry-run output must yield zero created .new files, got \(dryRunCreatedNew)"
        )

        let createNewOutput = """
          ✓ Created: .trellis/config.yaml.new
          ✓ Created: .trellis/scripts/brand-new.py
          ✓ Created: AGENTS.md.new
        """
        let createdNew = TaskActionRunner.extractCreatedNewFilePaths(from: createNewOutput)
        try expect(
            createdNew == [".trellis/config.yaml", "AGENTS.md"],
            "extractCreatedNewFilePaths must strictly capture only *.new entries, got \(createdNew)"
        )
    }

    public static func testVerifyOnlyWorkflowPlanningStepsAndNoFalseContextWarning() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-verify-only-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let workflowsDir = tmp.appendingPathComponent(".trellis/workflows", isDirectory: true)
        let verifyTaskDir = tmp.appendingPathComponent(".trellis/tasks/12-18-e2e-verify", isDirectory: true)
        let verifyNoPrdDir = tmp.appendingPathComponent(".trellis/tasks/12-18-e2e-noprd", isDirectory: true)
        let reviewTaskDir = tmp.appendingPathComponent(".trellis/tasks/12-18-dev-task", isDirectory: true)
        try FileManager.default.createDirectory(at: workflowsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: verifyTaskDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: verifyNoPrdDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: reviewTaskDir, withIntermediateDirectories: true)

        let verifyOnlyMD = """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create verification task `[required · once]`
        - 1.1 Define verification checklist `[required · once]`
        - 1.4 Activate task `[required · once]`
        ### Phase 2: Verify
        - 2.1 Execute E2E verification `[required · repeatable]`
        - 2.2 Optional minor test-fixture / mock fix `[on demand]`
        ### Phase 3: Finish
        - 3.1 Capture test knowledge `[required · once]`
        - 3.2 Archive & record session `[required · once]`
        """
        let reviewFirstMD = """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        - 1.1 Requirement exploration `[required · repeatable]`
        - 1.3 Configure context `[required · once]`
        - 1.4 Activate task `[required · once]`
        ### Phase 2: Execute
        - 2.1 Implement `[required · repeatable]`
        - 2.2a Expert code review `[required · repeatable]`
        ### Phase 3: Finish
        - 3.4 Commit changes `[required · once]`
        """
        try verifyOnlyMD.write(to: workflowsDir.appendingPathComponent("verify-only.md"), atomically: true, encoding: .utf8)
        try reviewFirstMD.write(to: workflowsDir.appendingPathComponent("review-first.md"), atomically: true, encoding: .utf8)

        let parsedVerify = WorkflowParser.parseWorkflow(
            markdown: verifyOnlyMD,
            workflowId: "verify-only",
            sourcePath: ".trellis/workflows/verify-only.md"
        )
        let parsedReview = WorkflowParser.parseWorkflow(
            markdown: reviewFirstMD,
            workflowId: "review-first",
            sourcePath: ".trellis/workflows/review-first.md"
        )
        try expect(parsedVerify.requiresContextCuration == false, "verify-only must not require context curation")
        try expect(parsedVerify.phases[1].mappedPhase == .execute, "Phase 2: Verify must map to .execute")
        try expect(parsedReview.requiresContextCuration == true, "review-first must require context curation")

        // Fail-safe & untagged/optional 1.3 edge cases for requiresContextCuration
        let untagged13Def = WorkflowParser.parseWorkflow(
            markdown: """
            ## Phase Index
            ### Phase 1: Plan
            - 1.0 Create task
            - 1.3 Configure context
            - 1.4 Activate task
            """,
            workflowId: "untagged",
            sourcePath: ".trellis/workflows/untagged.md"
        )
        try expect(untagged13Def.requiresContextCuration == true, "Untagged 1.3 (.info) must require context curation")

        let optional13Def = WorkflowParser.parseWorkflow(
            markdown: """
            ## Phase Index
            ### Phase 1: Plan
            - 1.0 Create task `[required · once]`
            - 1.3 Configure context `[optional · once]`
            - 1.4 Activate task `[required · once]`
            """,
            workflowId: "optional-13",
            sourcePath: ".trellis/workflows/optional-13.md"
        )
        try expect(optional13Def.requiresContextCuration == false, "Optional 1.3 must not require context curation")

        let emptyPlanDef = WorkflowDefinition(
            id: "empty-plan",
            sourcePath: ".trellis/workflows/empty-plan.md",
            phases: [WorkflowPhaseDefinition(number: 1, title: "Plan", mappedPhase: .plan, steps: [])],
            isParsedFromFile: true
        )
        try expect(emptyPlanDef.requiresContextCuration == true, "Empty Phase 1 must fail-safe to requiring context curation")

        // Seed empty implement.jsonl / check.jsonl (as task.py create does when subagent platforms exist)
        for dir in [verifyTaskDir, verifyNoPrdDir, reviewTaskDir] {
            try "".write(to: dir.appendingPathComponent("implement.jsonl"), atomically: true, encoding: .utf8)
            try "".write(to: dir.appendingPathComponent("check.jsonl"), atomically: true, encoding: .utf8)
        }
        try #"{"id":"e2e-verify","title":"E2E Verify","status":"planning","workflow":"verify-only"}"#
            .write(to: verifyTaskDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)
        try "# E2E Checklist\n- [ ] AC1\n"
            .write(to: verifyTaskDir.appendingPathComponent("prd.md"), atomically: true, encoding: .utf8)

        try #"{"id":"e2e-noprd","title":"E2E No PRD","status":"planning","workflow":"verify-only"}"#
            .write(to: verifyNoPrdDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)

        try #"{"id":"dev-task","title":"Dev Task","status":"planning","workflow":"review-first"}"#
            .write(to: reviewTaskDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)
        try "# Dev PRD\n"
            .write(to: reviewTaskDir.appendingPathComponent("prd.md"), atomically: true, encoding: .utf8)

        let scanned = ProjectScanner.scanActiveTasks(projectPath: tmp.path)
        guard let verifyTask = scanned.first(where: { $0.record.id == "e2e-verify" }),
              let verifyNoPrd = scanned.first(where: { $0.record.id == "e2e-noprd" }),
              let reviewTask = scanned.first(where: { $0.record.id == "dev-task" })
        else {
            throw Failure(message: "Missing scanned tasks")
        }

        try expect(verifyTask.phase == .plan, "verify-only planning task should be in .plan")
        try expect(verifyTask.phaseWarning == nil, "verify-only with empty jsonl must not warn, got \(verifyTask.phaseWarning ?? "nil")")
        let verifyStates = WorkflowParser.evaluateStepStates(for: verifyTask)
        try expect(verifyStates["1.0"] == .done, "verify-only 1.0 should be done")
        try expect(verifyStates["1.1"] == .done, "verify-only 1.1 should be done when prd.md exists")
        try expect(verifyStates["1.4"] == .active, "verify-only 1.4 should be active even with empty jsonl, got \(String(describing: verifyStates["1.4"]))")

        let noPrdStates = WorkflowParser.evaluateStepStates(for: verifyNoPrd)
        try expect(noPrdStates["1.1"] == .active, "verify-only without prd.md should highlight 1.1")
        try expect(noPrdStates["1.4"] == .pending, "verify-only without prd.md should keep 1.4 pending")

        try expect(reviewTask.phase == .plan, "review-first planning task should be in .plan")
        try expect(reviewTask.phaseWarning?.contains("implement.jsonl") == true, "review-first with empty jsonl must still warn")
        let reviewStates = WorkflowParser.evaluateStepStates(for: reviewTask)
        try expect(reviewStates["1.3"] == .active, "review-first 1.3 should be active")
        try expect(reviewStates["1.4"] == .pending, "review-first 1.4 should wait for 1.3")
    }

    public static func testWorktreeGitSignalsAndGovernanceIntegration() throws {
        // 1. Pure reducer: independent main repo vs worktree vs missing worktree
        let mainPath = "/tmp/his_v5"
        let wtPath = "/tmp/his_v5-worktrees/YHIS-2740"
        let missingWtPath = "/tmp/his_v5-worktrees/YHIS-MISSING"

        let mainDirtyGit = GitStatusSnapshot(
            projectPath: mainPath,
            branch: "dev_i18n",
            changes: [GitFileChange(path: "main-only.txt", kind: .modified)]
        )
        let wtCleanGit = GitStatusSnapshot(
            projectPath: wtPath,
            branch: "feature/YHIS-2740",
            isWorktree: true,
            worktreePath: wtPath,
            changes: []
        )

        let wtTask = TaskSnapshot(
            projectName: "his_v5",
            projectPath: mainPath,
            dir: "12-17-yhis-2740",
            record: TaskRecord(
                id: "yhis-2740",
                title: "YHIS-2740",
                status: "in_progress",
                branch: "feature/YHIS-2740",
                baseBranch: "dev_i18n",
                worktreePath: wtPath
            ),
            phase: .execute,
            worktreeExists: true
        )
        let mainTask = TaskSnapshot(
            projectName: "his_v5",
            projectPath: mainPath,
            dir: "12-17-main",
            record: TaskRecord(
                id: "main-task",
                title: "Main Task",
                status: "in_progress",
                branch: "dev_i18n"
            ),
            phase: .execute
        )
        let missingWtTask = TaskSnapshot(
            projectName: "his_v5",
            projectPath: mainPath,
            dir: "12-17-missing-wt",
            record: TaskRecord(
                id: "missing-wt",
                title: "Missing WT",
                status: "in_progress",
                branch: "dev_i18n",
                worktreePath: missingWtPath
            ),
            phase: .execute,
            worktreeExists: false
        )

        let normWt = ConfigStore.normalizePath(wtPath)
        let reduced = ProjectScanner.applyGitSignals(
            to: [wtTask, mainTask, missingWtTask],
            gitStatus: mainDirtyGit,
            branchCommitCounts: ["\(normWt)::dev_i18n..feature/YHIS-2740": 2],
            worktreeGitStatuses: [wtPath: wtCleanGit]
        )
        try expect(reduced[0].phase == .finish, "Clean committed worktree task must promote to .finish, got \(reduced[0].phase)")
        try expect(reduced[0].isTaskBranchClean == true, "Worktree task should see clean worktree")
        try expect(reduced[0].committedOnBranchCount == 2, "Worktree task should see 2 commits")
        try expect(reduced[1].isTaskBranchClean == false, "Main checkout task should still see dirty main repo")
        try expect(reduced[1].phase == .execute, "Dirty main task must remain in .execute")
        try expect(reduced[2].isTaskBranchClean == nil, "Missing worktree task must not inherit main repo cleanliness")

        // 2. Real git repo + linked git worktree end-to-end test
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-worktree-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wtDir = tmp.appendingPathComponent("wt-feature", isDirectory: true)
        try FileManager.default.createDirectory(at: mainRepo, withIntermediateDirectories: true)

        func runGit(_ args: [String], cwd: String) throws {
            let res = SubprocessRunner.run(executable: "/usr/bin/git", arguments: args, currentDirectory: cwd, timeoutSeconds: 5.0)
            guard res.succeeded else {
                throw Failure(message: "git \(args.joined(separator: " ")) failed: \(res.stderr)")
            }
        }

        try runGit(["init", "-b", "main"], cwd: mainRepo.path)
        try runGit(["config", "user.email", "test@example.com"], cwd: mainRepo.path)
        try runGit(["config", "user.name", "Test User"], cwd: mainRepo.path)
        let mainSrcDir = mainRepo.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: mainSrcDir, withIntermediateDirectories: true)
        try "class OrderService {}\n".write(to: mainSrcDir.appendingPathComponent("OrderService.java"), atomically: true, encoding: .utf8)
        try runGit(["add", "src/OrderService.java"], cwd: mainRepo.path)
        try runGit(["commit", "-m", "initial"], cwd: mainRepo.path)
        try runGit(["worktree", "add", "-b", "feature/wt-test", wtDir.path, "main"], cwd: mainRepo.path)

        // Create .trellis/spec ONLY in mainRepo (gitignored/untracked, absent from linked worktree)
        let specDir = mainRepo.appendingPathComponent(".trellis/spec/backend", isDirectory: true)
        let taskDir = mainRepo.appendingPathComponent(".trellis/tasks/12-18-wt-task", isDirectory: true)
        try FileManager.default.createDirectory(at: specDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: taskDir, withIntermediateDirectories: true)
        try """
        ---
        paths:
          - src/**/*.java
        ---
        # Java Rules
        Rule 1
        Rule 2
        Rule 3
        Rule 4
        Rule 5
        """.write(to: specDir.appendingPathComponent("rules.md"), atomically: true, encoding: .utf8)

        // Modify tracked file in linked worktree
        let wtSrcDir = wtDir.appendingPathComponent("src", isDirectory: true)
        try "class OrderService { void run() {} }\n".write(to: wtSrcDir.appendingPathComponent("OrderService.java"), atomically: true, encoding: .utf8)

        let govDirty = SpecAndGitAnalyzer.analyzeGovernance(
            projectPath: mainRepo.path,
            gitPath: wtDir.path
        )
        try expect(govDirty.gitStatus.isWorktree == true, "Expected worktree git status")
        try expect(govDirty.gitStatus.branch == "feature/wt-test", "Expected feature/wt-test branch, got \(govDirty.gitStatus.branch ?? "nil")")
        try expect(govDirty.gitStatus.modifiedPaths.contains("src/OrderService.java"), "Expected worktree modified file")
        try expect(govDirty.specs.count == 1, "Specs must still load from mainRepo/.trellis/spec")
        try expect(
            govDirty.specs[0].matchedModifiedFiles == ["src/OrderService.java"],
            "Main repo specs must match worktree modified files, got \(govDirty.specs[0].matchedModifiedFiles)"
        )

        // Missing explicit gitPath must NOT fall back to mainRepo
        let missingWorktree = tmp.appendingPathComponent("does-not-exist").path
        let govMissing = SpecAndGitAnalyzer.analyzeGovernance(
            projectPath: mainRepo.path,
            gitPath: missingWorktree
        )
        try expect(govMissing.gitStatus.isValidRepository == false, "Missing explicit gitPath must remain invalid, not fall back to mainRepo")
        try expect(govMissing.gitStatus.isWorktree == false, "Missing explicit gitPath must report isWorktree == false")
        try expect(govMissing.gitStatus.changes.isEmpty, "Missing explicit gitPath must report empty changes")
        try expect(
            govMissing.gitStatus.projectPath == ConfigStore.normalizePath(missingWorktree),
            "Missing explicit gitPath must preserve requested path, got \(govMissing.gitStatus.projectPath)"
        )
        try expect(govMissing.specs.count == 1 && govMissing.specs[0].matchedModifiedFiles.isEmpty, "Missing worktree must not match mainRepo dirty files")

        // Existing non-git directory must NOT fall back to mainRepo
        let nonGitDir = tmp.appendingPathComponent("plain-notes-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: nonGitDir, withIntermediateDirectories: true)
        let govNonGit = SpecAndGitAnalyzer.analyzeGovernance(
            projectPath: mainRepo.path,
            gitPath: nonGitDir.path
        )
        try expect(govNonGit.gitStatus.isValidRepository == false, "Non-git explicit gitPath must remain invalid, not fall back to mainRepo")
        try expect(govNonGit.gitStatus.isWorktree == false, "Non-git explicit gitPath must report isWorktree == false")
        try expect(govNonGit.gitStatus.changes.isEmpty, "Non-git explicit gitPath must report empty changes")
        try expect(
            govNonGit.gitStatus.projectPath == ConfigStore.normalizePath(nonGitDir.path),
            "Non-git explicit gitPath must report non-git path, got \(govNonGit.gitStatus.projectPath)"
        )

        let mainGitStatus = SpecAndGitAnalyzer.captureGitStatus(projectPath: mainRepo.path)
        let nonGitTask = TaskSnapshot(
            projectName: "main-repo",
            projectPath: mainRepo.path,
            dir: "12-18-non-git-wt",
            record: TaskRecord(
                id: "non-git-wt",
                title: "Non-Git WT",
                status: "in_progress",
                worktreePath: nonGitDir.path,
                commit: "abc1234"
            ),
            phase: .execute,
            worktreeExists: true
        )
        let nonGitEnriched = ProjectScanner.enrichTasksWithGit([nonGitTask], gitStatus: mainGitStatus, projectPath: mainRepo.path)
        try expect(nonGitEnriched[0].isTaskBranchClean == nil, "Non-git worktree must leave isTaskBranchClean nil, not falsely clean")

        // Verify applyGitSignals directly ignores an invalid non-git GitStatusSnapshot
        let invalidSnapshot = GitStatusSnapshot(projectPath: nonGitDir.path)
        try expect(invalidSnapshot.isValidRepository == false, "Empty GitStatusSnapshot without branch/detached HEAD must be invalid")
        let directApplied = ProjectScanner.applyGitSignals(
            to: [nonGitTask],
            gitStatus: mainGitStatus,
            worktreeGitStatuses: [nonGitDir.path: invalidSnapshot]
        )
        try expect(directApplied[0].isTaskBranchClean == nil, "applyGitSignals must ignore invalid non-git snapshot")

        // Commit in worktree while leaving mainRepo dirty on main
        try runGit(["add", "src/OrderService.java"], cwd: wtDir.path)
        try runGit(["commit", "-m", "feat: add order service"], cwd: wtDir.path)
        try "dirty\n".write(to: mainRepo.appendingPathComponent("dirty-main.txt"), atomically: true, encoding: .utf8)

        // Task uses relative worktree_path `../wt-feature`
        try """
        {
          "id": "wt-task",
          "title": "Worktree Task",
          "status": "in_progress",
          "branch": "feature/wt-test",
          "base_branch": "main",
          "worktree_path": "../wt-feature"
        }
        """.write(to: taskDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)

        let scanned = ProjectScanner.scanActiveTasks(projectPath: mainRepo.path)
        try expect(scanned.count == 1, "Expected 1 scanned worktree task")
        try expect(scanned[0].worktreeExists == true, "Relative worktree_path must resolve as existing")
        try expect(
            scanned[0].existingWorktreePath == ConfigStore.normalizePath(wtDir.path),
            "existingWorktreePath mismatch: \(scanned[0].existingWorktreePath ?? "nil")"
        )

        let mainStatus = SpecAndGitAnalyzer.captureGitStatus(projectPath: mainRepo.path)
        let enriched = ProjectScanner.enrichTasksWithGit(scanned, gitStatus: mainStatus, projectPath: mainRepo.path)
        try expect(enriched[0].committedOnBranchCount == 1, "Expected 1 commit ahead on worktree branch, got \(enriched[0].committedOnBranchCount)")
        try expect(enriched[0].isTaskBranchClean == true, "Expected clean worktree branch even when main repo is dirty")
        try expect(enriched[0].phase == .finish, "Clean committed worktree task should promote to .finish, got \(enriched[0].phase)")
    }

    public static func testAntigravityAndPiEndToEndParsingAndMemoryScoping() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-agy-pi-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            MemoryReader.clearCache()
            try? fm.removeItem(at: tmp)
        }

        let plainRepo = tmp.appendingPathComponent("plain-repo", isDirectory: true)
        let repoA = tmp.appendingPathComponent("repo-a", isDirectory: true)
        let repoB = tmp.appendingPathComponent("repo-b", isDirectory: true)
        try fm.createDirectory(at: plainRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: repoA.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repoB.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)

        // 1. Multi-workspace Antigravity: non-Trellis ws[0] + Trellis ws[1] selects ws[1]
        let pickTrellisPayload = """
        {
          "conversationId": "agy-mw-1",
          "hookEventName": "PreInvocation",
          "workspacePaths": ["\(plainRepo.path)", "\(repoA.path)"]
        }
        """
        let pickTrellis = try HookEventParser.parsePayload(pickTrellisPayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(
            pickTrellis.project == ConfigStore.normalizePath(repoA.path),
            "Expected Trellis workspace repoA, got \(pickTrellis.project)"
        )

        // 2. Multi-workspace Antigravity: target file path in ws[1] wins over Trellis ws[0]
        let fileInB = repoB.appendingPathComponent("Sources/App.swift").path
        let targetBPayload = """
        {
          "conversationId": "agy-mw-2",
          "hookEventName": "PostToolUse",
          "workspacePaths": ["\(repoA.path)", "\(repoB.path)"],
          "toolCall": { "name": "edit_file", "args": { "Path": "\(fileInB)" } }
        }
        """
        let targetB = try HookEventParser.parsePayload(targetBPayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(
            targetB.project == ConfigStore.normalizePath(repoB.path),
            "Expected target file workspace repoB, got \(targetB.project)"
        )

        // 3. Antigravity invoke_subagent + swarm & Pi trellis_subagent classification/descriptions
        let invokePayload = """
        {
          "conversationId": "agy-sub-1",
          "hookEventName": "PostToolUse",
          "workspacePaths": ["\(repoA.path)"],
          "toolCall": {
            "name": "invoke_subagent",
            "args": { "TypeName": "trellis-check", "Role": "Quality Reviewer", "Prompt": "Review diff" }
          }
        }
        """
        let invokeEvt = try HookEventParser.parsePayload(invokePayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(invokeEvt.action == .check, "invoke_subagent trellis-check should classify as .check, got \(String(describing: invokeEvt.action))")
        try expect(invokeEvt.toolInput?.description == "Quality Reviewer (trellis-check)", "Unexpected invoke description: \(String(describing: invokeEvt.toolInput?.description))")

        let swarmPayload = """
        {
          "conversationId": "agy-swarm-1",
          "hookEventName": "PostToolUse",
          "workspacePaths": ["\(repoA.path)"],
          "toolCall": {
            "name": "swarm",
            "args": { "action": "add", "name": "impl-1", "brief": "Implement fix" }
          }
        }
        """
        let swarmEvt = try HookEventParser.parsePayload(swarmPayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(swarmEvt.action == .swarm, "swarm should classify as .swarm")
        try expect(swarmEvt.toolInput?.description == "swarm add: impl-1", "Unexpected swarm description: \(String(describing: swarmEvt.toolInput?.description))")

        let piSubPayload = """
        {
          "session_id": "pi-sub-1",
          "hook_event_name": "PreToolUse",
          "cwd": "\(repoA.path)",
          "tool_name": "trellis_subagent",
          "tool_input": { "agent": "implement", "prompt": "Write code" }
        }
        """
        let piSubEvt = try HookEventParser.parsePayload(piSubPayload, overrides: HookOverrides(agent: "pi"))
        try expect(piSubEvt.action == .implement, "trellis_subagent implement should classify as .implement, got \(String(describing: piSubEvt.action))")

        // 4. PostToolUse is_error: true marks activity .failed while keeping session .working;
        //    nested tool_response.is_error also parses; terminal Stop with is_error marks .failed;
        //    same-second non-terminal event must NOT overwrite Stop.
        let errPayload = """
        {
          "session_id": "pi-err-1",
          "hook_event_name": "PostToolUse",
          "cwd": "\(repoA.path)",
          "tool_name": "bash",
          "tool_response": { "is_error": true }
        }
        """
        let errEvt = try HookEventParser.parsePayload(errPayload, overrides: HookOverrides(agent: "pi"), now: 1_700_000_010)
        try expect(errEvt.isError == true, "Expected nested tool_response.is_error == true")
        var registry = SessionRegistry()
        registry.apply(errEvt)
        try expect(registry.sessions["pi-err-1"]?.status == .working, "Transient PostToolUse error must keep session .working")
        try expect(registry.recentActivities.last?.outcome == .failed, "Transient PostToolUse error must mark activity .failed")

        let stopErrEvt = HookEvent(
            sessionId: "pi-err-1",
            agentKind: "pi",
            project: repoA.path,
            eventName: "Stop",
            isError: true,
            timestamp: 1_700_000_012
        )
        registry.apply(stopErrEvt)
        try expect(registry.sessions["pi-err-1"]?.status == .failed, "Terminal Stop with isError must derive .failed")

        let latePreEvt = HookEvent(
            sessionId: "pi-err-1",
            agentKind: "pi",
            project: repoA.path,
            eventName: "PreToolUse",
            toolName: "bash",
            timestamp: 1_700_000_012
        )
        try expect(registry.apply(latePreEvt) == false, "Same-second non-terminal event must not overwrite Stop")
        try expect(registry.sessions["pi-err-1"]?.status == .failed, "Session status must remain .failed after rejected same-second event")

        // Non-swarm manage_task with {action, name} must NOT be labeled "swarm ..."
        let manageTaskPayload = """
        {
          "conversationId": "agy-mt-1",
          "workspacePaths": ["file://\(repoA.path)", "file://\(repoB.path)"],
          "hookEventName": "PreToolUse",
          "toolCall": {
            "name": "manage_task",
            "args": { "action": "kill", "name": "bg-1" }
          }
        }
        """
        let mtEvt = try HookEventParser.parsePayload(manageTaskPayload, overrides: HookOverrides(agent: "antigravity"))
        try expect(mtEvt.toolInput?.description == nil, "Non-swarm manage_task must not synthesize swarm description, got \(mtEvt.toolInput?.description ?? "nil")")

        // Legacy HookEvent JSON without isError still decodes
        let legacyJSON = #"{"sessionId":"s1","project":"/tmp","eventName":"Stop","timestamp":100}"#
        let decodedLegacy = try JSONDecoder().decode(HookEvent.self, from: Data(legacyJSON.utf8))
        try expect(decodedLegacy.isError == false, "Legacy HookEvent should default isError to false")

        // 5. MemoryReader.scanPiSessions: direct --<encoded-cwd>-- scoping past >60 unrelated sessions,
        //    empty-session skip (even with explicitTitle), symlinked project dir, ~ expansion honoring homeDirectory,
        //    and injected environment dictionary (zero global setenv/unsetenv races).
        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        let defaultSessions = fakeHome.appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        let customGlobalDir = fakeHome.appendingPathComponent(".pi/agent/custom-sessions", isDirectory: true)
        let customProjectDir = repoA.appendingPathComponent(".pi/local-sessions", isDirectory: true)
        let tildeAgentDir = fakeHome.appendingPathComponent("alt-pi-agent", isDirectory: true)
        try fm.createDirectory(at: defaultSessions, withIntermediateDirectories: true)
        try fm.createDirectory(at: customGlobalDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: customProjectDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tildeAgentDir.appendingPathComponent("sessions"), withIntermediateDirectories: true)

        // Write 65 newer unrelated sessions so naive global prefix(60) would drop repoA's session
        let unrelatedDir = defaultSessions.appendingPathComponent("--tmp-unrelated-noise--", isDirectory: true)
        try fm.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        let newerDate = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<65 {
            let f = unrelatedDir.appendingPathComponent("2026-12-01_noise-\(i).jsonl")
            let content = """
            {"type":"session","id":"noise-\(i)","cwd":"/tmp/unrelated-noise","timestamp":"2026-12-01T00:00:00Z"}
            {"type":"message","message":{"role":"user","content":"noise \(i)"}}
            """
            try content.write(to: f, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: newerDate], ofItemAtPath: f.path)
        }

        let normRepoA = ConfigStore.normalizePath(repoA.path)
        var strippedRepoA = normRepoA
        if strippedRepoA.hasPrefix("/") { strippedRepoA.removeFirst() }
        let encodedRepoA = "--" + strippedRepoA.replacingOccurrences(of: "/", with: "-") + "--"
        let targetPiDir = defaultSessions.appendingPathComponent(encodedRepoA, isDirectory: true)
        try fm.createDirectory(at: targetPiDir, withIntermediateDirectories: true)

        let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
        let validTarget = targetPiDir.appendingPathComponent("2025-01-01_target-ok.jsonl")
        try """
        {"type":"session","id":"target-ok","cwd":"\(normRepoA)","timestamp":"2025-01-01T00:00:00Z"}
        {"type":"session_info","name":"Keep Me"}
        {"type":"session_info","name":"   "}
        {"type":"message","message":{"role":"user","content":"Real prompt"}}
        """.write(to: validTarget, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: validTarget.path)

        let emptyTarget = targetPiDir.appendingPathComponent("2025-01-01_target-empty.jsonl")
        try """
        {"type":"session","id":"target-empty","cwd":"\(normRepoA)","timestamp":"2025-01-01T00:00:00Z"}
        {"type":"session_info","name":"Title Only Empty"}
        """.write(to: emptyTarget, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: newerDate], ofItemAtPath: emptyTarget.path)

        // Symlinked repo path variant
        let symlinkRepoA = tmp.appendingPathComponent("repo-a-link", isDirectory: false)
        try fm.createSymbolicLink(atPath: symlinkRepoA.path, withDestinationPath: repoA.path)
        var lexSym = URL(fileURLWithPath: symlinkRepoA.path).standardizedFileURL.path
        if lexSym.hasPrefix("/") { lexSym.removeFirst() }
        let encodedSym = "--" + lexSym.replacingOccurrences(of: "/", with: "-") + "--"
        let symPiDir = defaultSessions.appendingPathComponent(encodedSym, isDirectory: true)
        try fm.createDirectory(at: symPiDir, withIntermediateDirectories: true)
        try """
        {"type":"session","id":"from-symlink-dir","cwd":"\(symlinkRepoA.path)","timestamp":"2026-01-15T00:00:00Z"}
        {"type":"message","message":{"role":"user","content":"Symlinked repo session"}}
        """.write(to: symPiDir.appendingPathComponent("s.jsonl"), atomically: true, encoding: .utf8)

        // Global and project settings.json custom sessionDir entries (using ~ for global to test homeDirectory honoring)
        try #"{"sessionDir":"~/.pi/agent/custom-sessions"}"#.write(
            to: fakeHome.appendingPathComponent(".pi/agent/settings.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{"sessionDir":"local-sessions"}"#.write(
            to: repoA.appendingPathComponent(".pi/settings.json"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {"type":"session","id":"from-global-custom","cwd":"\(normRepoA)","timestamp":"2026-02-01T00:00:00Z"}
        {"type":"message","message":{"role":"user","content":"Global custom root session"}}
        """.write(to: customGlobalDir.appendingPathComponent("g.jsonl"), atomically: true, encoding: .utf8)
        try """
        {"type":"session","id":"from-proj-custom","cwd":"\(normRepoA)","timestamp":"2026-03-01T00:00:00Z"}
        {"type":"message","message":{"role":"user","content":"Project custom root session"}}
        """.write(to: customProjectDir.appendingPathComponent("p.jsonl"), atomically: true, encoding: .utf8)

        let piSessions = MemoryReader.scanLocalSessions(
            projectPath: symlinkRepoA.path,
            limit: 20,
            homeDirectory: fakeHome.path,
            environment: [:]
        ).filter { $0.platform == .pi }
        let ids = Set(piSessions.map(\.id))
        try expect(ids.contains("target-ok"), "Expected target-ok past 65 unrelated sessions, got \(ids)")
        try expect(piSessions.first(where: { $0.id == "target-ok" })?.title == "Keep Me", "Empty session_info must not wipe title")
        try expect(!ids.contains("target-empty"), "Zero-dialogue Pi session must be skipped even with explicitTitle")
        try expect(ids.contains("from-symlink-dir"), "Expected session from lexical symlink --<encoded-cwd>-- dir, got \(ids)")
        try expect(ids.contains("from-global-custom"), "Expected global settings.json ~/ sessionDir session")
        try expect(ids.contains("from-proj-custom"), "Expected project .pi/settings.json sessionDir session")

        // Verify PI_CODING_AGENT_DIR="~/alt-pi-agent" honors homeDirectory override (not real $HOME)
        let altPiDir = tildeAgentDir.appendingPathComponent("sessions/\(encodedRepoA)", isDirectory: true)
        try fm.createDirectory(at: altPiDir, withIntermediateDirectories: true)
        try """
        {"type":"session","id":"from-tilde-env","cwd":"\(normRepoA)","timestamp":"2026-04-01T00:00:00Z"}
        {"type":"message","message":{"role":"user","content":"Tilde env session"}}
        """.write(to: altPiDir.appendingPathComponent("t.jsonl"), atomically: true, encoding: .utf8)
        let envSessions = MemoryReader.scanLocalSessions(
            projectPath: repoA.path,
            limit: 20,
            homeDirectory: fakeHome.path,
            environment: ["PI_CODING_AGENT_DIR": "~/alt-pi-agent"]
        ).filter { $0.platform == .pi }
        try expect(envSessions.contains(where: { $0.id == "from-tilde-env" }), "PI_CODING_AGENT_DIR=~/... must expand against homeDirectory")
    }

    public static func testWorkflowParserHardeningAndLifecycleAndGitSubmoduleRejection() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-sm04-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        // 1. Unclosed [workflow-state:...] and [trellis-continuation] emit warnings, merged on fallback
        let unclosedStateMd = """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        [workflow-state:in_progress]
        Flow: Implement -> Check
        """
        let unclosedStateDef = WorkflowParser.parseWorkflow(
            markdown: unclosedStateMd,
            workflowId: "broken-state",
            sourcePath: ".trellis/workflows/broken-state.md"
        )
        try expect(
            unclosedStateDef.warning?.contains("Unclosed [workflow-state:in_progress]") == true,
            "Expected unclosed workflow-state warning, got \(String(describing: unclosedStateDef.warning))"
        )
        try expect(unclosedStateDef.inProgressFlowSummary == "Implement -> Check", "Flow summary should still parse")

        let unclosedContMd = """
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        [trellis-continuation]
        Continue working
        """
        let unclosedContDef = WorkflowParser.parseWorkflow(
            markdown: unclosedContMd,
            workflowId: "broken-cont",
            sourcePath: ".trellis/workflows/broken-cont.md"
        )
        try expect(
            unclosedContDef.warning?.contains("Unclosed [trellis-continuation]") == true,
            "Expected unclosed continuation warning, got \(String(describing: unclosedContDef.warning))"
        )

        let wfProject = tmp.appendingPathComponent("wf-proj", isDirectory: true)
        try fm.createDirectory(at: wfProject.appendingPathComponent(".trellis", isDirectory: true), withIntermediateDirectories: true)
        try unclosedStateMd.write(
            to: wfProject.appendingPathComponent(".trellis/workflow.md"),
            atomically: true,
            encoding: .utf8
        )
        let (mergedDef, mergedWarn) = WorkflowParser.resolveWorkflowDefinition(
            projectPath: wfProject.path,
            taskWorkflow: "missing-pin",
            developerWorkflow: nil,
            configWorkflow: nil
        )
        try expect(
            mergedWarn?.contains("missing-pin") == true && mergedWarn?.contains("Unclosed [workflow-state:in_progress]") == true,
            "Expected merged pin + parse warning, got \(String(describing: mergedWarn))"
        )
        try expect(mergedDef.warning == mergedWarn, "Definition warning must match returned warning")

        // 2. WorkflowParser UTF-8 safe truncation across >512 KiB CJK boundary
        let bigWfProject = tmp.appendingPathComponent("big-wf-proj", isDirectory: true)
        try fm.createDirectory(at: bigWfProject.appendingPathComponent(".trellis", isDirectory: true), withIntermediateDirectories: true)
        let header = """
        ---
        require_context_manifests: false
        ---
        ## Phase Index
        ### Phase 1: Plan
        - 1.0 Create task `[required · once]`
        [workflow-state:in_progress]
        Flow:
        """
        let padCount = (512 * 1024) - header.utf8.count - 1
        let filler = String(repeating: "a", count: padCount) + "你好世界"
        try Data((header + filler).utf8).write(to: bigWfProject.appendingPathComponent(".trellis/workflow.md"))
        let (bigDef, _) = WorkflowParser.resolveWorkflowDefinition(
            projectPath: bigWfProject.path,
            taskWorkflow: nil,
            developerWorkflow: nil,
            configWorkflow: nil
        )
        try expect(bigDef.capabilities.requireContextManifests == false, "Big workflow frontmatter must still parse")
        try expect(bigDef.inProgressFlowSummary != nil, "Big workflow should still parse inProgressFlowSummary")
        try expect(
            !(bigDef.inProgressFlowSummary?.contains("\u{FFFD}") ?? true),
            "UTF-8 truncation at 512 KiB must not emit replacement char U+FFFD"
        )

        // 3. recordCommit with nil cleanliness stays .execute and keeps step 3.4 .active
        let (unknownCleanPhase, _) = ProjectScanner.inferWorkflowPhase(
            status: "in_progress",
            archived: false,
            artifacts: TaskArtifacts(hasPrd: true),
            checklist: [],
            recordCommit: "abc1234",
            isTaskBranchClean: nil
        )
        try expect(unknownCleanPhase == .execute, "recordCommit with nil cleanliness must stay .execute, got \(unknownCleanPhase)")

        let (cleanPhase, _) = ProjectScanner.inferWorkflowPhase(
            status: "in_progress",
            archived: false,
            artifacts: TaskArtifacts(hasPrd: true),
            checklist: [],
            recordCommit: "abc1234",
            isTaskBranchClean: true
        )
        try expect(cleanPhase == .finish, "recordCommit with clean branch must promote to .finish, got \(cleanPhase)")

        let unknownCleanFinishTask = TaskSnapshot(
            projectName: "demo",
            projectPath: tmp.path,
            dir: "12-31-commit-nil",
            record: TaskRecord(id: "12-31-commit-nil", title: "Commit Nil", status: "in_progress", commit: "abc1234"),
            phase: .finish,
            isTaskBranchClean: nil
        )
        try expect(
            WorkflowParser.evaluateStepStates(for: unknownCleanFinishTask)["3.4"] == .active,
            "Step 3.4 must stay .active when record.commit exists with nil cleanliness"
        )
        var cleanFinishTask = unknownCleanFinishTask
        cleanFinishTask.isTaskBranchClean = true
        try expect(
            WorkflowParser.evaluateStepStates(for: cleanFinishTask)["3.4"] == .done,
            "Step 3.4 must be .done when record.commit exists and branch is clean"
        )

        // 4. Unified umbrella check in evaluateStepStates (whitespace children vs reverse parent link)
        let whitespaceChildTask = TaskSnapshot(
            projectName: "demo",
            projectPath: tmp.path,
            dir: "12-31-ws-parent",
            record: TaskRecord(id: "12-31-ws-parent", title: "WS", status: "planning", children: ["   ", ""]),
            phase: .plan,
            artifacts: TaskArtifacts(hasPrd: true, hasImplContextManifest: true, hasCheckContextManifest: true)
        )
        try expect(
            WorkflowParser.evaluateStepStates(for: whitespaceChildTask)["1.3"] == .active,
            "Whitespace-only children must not be treated as umbrella"
        )

        let reverseParentTask = TaskSnapshot(
            projectName: "demo",
            projectPath: tmp.path,
            dir: "12-31-rev-parent",
            record: TaskRecord(id: "12-31-rev-parent", title: "Rev Parent", status: "planning", children: []),
            phase: .plan,
            artifacts: TaskArtifacts(hasPrd: true, hasImplContextManifest: true, hasCheckContextManifest: true)
        )
        let reverseChildTask = TaskSnapshot(
            projectName: "demo",
            projectPath: tmp.path,
            dir: "12-31-rev-child",
            record: TaskRecord(id: "12-31-rev-child", title: "Rev Child", status: "planning", parent: "12-31-rev-parent"),
            phase: .plan
        )
        let revSteps = WorkflowParser.evaluateStepStates(for: reverseParentTask, allTasks: [reverseParentTask, reverseChildTask])
        try expect(revSteps["1.3"] == .optional, "Reverse parent link must mark umbrella step 1.3 .optional")
        try expect(revSteps["1.4"] == .active, "Reverse parent link must mark umbrella step 1.4 .active")

        // 5. SpecAndGitAnalyzer.captureGitStatus rejects git submodule `.git` file
        let superRepo = tmp.appendingPathComponent("super-repo", isDirectory: true)
        let subRepo = superRepo.appendingPathComponent("sub", isDirectory: true)
        let subGitDir = superRepo.appendingPathComponent(".git/modules/sub", isDirectory: true)
        try fm.createDirectory(at: superRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: subRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: subGitDir.deletingLastPathComponent(), withIntermediateDirectories: true)

        func runGit(_ args: [String], cwd: String) throws {
            let res = SubprocessRunner.run(executable: "/usr/bin/git", arguments: args, currentDirectory: cwd, timeoutSeconds: 5.0)
            guard res.succeeded else {
                throw Failure(message: "git \(args.joined(separator: " ")) failed: \(res.stderr)")
            }
        }

        try runGit(["init", "-b", "main"], cwd: superRepo.path)
        try runGit(["init", "--separate-git-dir", subGitDir.path, "-b", "main"], cwd: subRepo.path)
        // Rewrite to the relative submodule pointer layout (`gitdir: ../.git/modules/sub`).
        try "gitdir: ../.git/modules/sub\n".write(
            to: subRepo.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        let subStatus = SpecAndGitAnalyzer.captureGitStatus(projectPath: subRepo.path)
        try expect(subStatus.isValidRepository == true, "Submodule fixture should be a valid git repository")
        try expect(subStatus.isWorktree == false, "Submodule must NOT be classified as a linked worktree")
        try expect(subStatus.worktreePath == nil, "Submodule must have nil worktreePath")
    }
}

#if canImport(Testing)
@Test func taskRecordDecodesCanonicalAndLegacySubtasks() throws {
    try TrellisCoreTestRunner.testTaskRecordDecodesCanonicalAndLegacySubtasks()
}

@Test func appLanguageConfigTolerantDecode() throws {
    try TrellisCoreTestRunner.testAppLanguageConfigTolerantDecode()
}

@Test func markdownChecklistParserHandlesSectionsCodeFencesAndACs() throws {
    try TrellisCoreTestRunner.testMarkdownChecklistParserHandlesSectionsCodeFencesAndACs()
}

@Test func frontmatterPathExtractorParsesBlockFlowAndBraceGlobs() throws {
    try TrellisCoreTestRunner.testFrontmatterPathExtractorParsesBlockFlowAndBraceGlobs()
}

@Test func projectScannerDiscoversTasksSymlinkGuardAndTaskDirectoryPath() throws {
    try TrellisCoreTestRunner.testProjectScannerDiscoversTasksSymlinkGuardAndTaskDirectoryPath()
}

@Test func specAnalyzerHandlesThreeLevelMonorepoGlobAndCJKGitPaths() throws {
    try TrellisCoreTestRunner.testSpecAnalyzerHandlesThreeLevelMonorepoGlobAndCJKGitPaths()
}

@Test func channelReaderReducesWorkersThreadsBroadcastAndPendingMessages() throws {
    try TrellisCoreTestRunner.testChannelReaderReducesWorkersThreadsBroadcastAndPendingMessages()
}

@Test func memoryReaderScansJournalsAndSearchesAntigravitySessions() throws {
    try TrellisCoreTestRunner.testMemoryReaderScansJournalsAndSearchesAntigravitySessions()
}

@Test func hookEventParserTimestampsAndArchiveSkip() throws {
    try TrellisCoreTestRunner.testHookEventParserTimestampsAndArchiveSkip()
}

@Test func subprocessRunnerLargeOutputDoesNotDeadlock() throws {
    try TrellisCoreTestRunner.testSubprocessRunnerLargeOutputDoesNotDeadlock()
}

@Test func notchEarWidthClampsNonFiniteAndOutOfRange() throws {
    try TrellisCoreTestRunner.testNotchEarWidthClampsNonFiniteAndOutOfRange()
}

@Test func workspaceSelectionKeepsLiveProjectDuringStaleRefresh() throws {
    try TrellisCoreTestRunner.testWorkspaceSelectionKeepsLiveProjectDuringStaleRefresh()
}

@Test func workspaceSelectionNormalizesPreferredPath() throws {
    try TrellisCoreTestRunner.testWorkspaceSelectionNormalizesPreferredPath()
}

@Test func projectDetailsRefreshKeepsSelectedTask() throws {
    try TrellisCoreTestRunner.testProjectDetailsRefreshKeepsSelectedTask()
}

@Test func autoFollowDoesNotStealWhileInspecting() throws {
    try TrellisCoreTestRunner.testAutoFollowDoesNotStealWhileInspecting()
}

@Test func autoFollowStealsWhenAmbient() throws {
    try TrellisCoreTestRunner.testAutoFollowStealsWhenAmbient()
}

@Test func notchHUDFollowsMouseOntoSecondaryDisplay() throws {
    try TrellisCoreTestRunner.testNotchHUDFollowsMouseOntoSecondaryDisplay()
}

@Test func notchHUDStaysOnSecondaryWhenPointerIsThere() throws {
    try TrellisCoreTestRunner.testNotchHUDStaysOnSecondaryWhenPointerIsThere()
}

@Test func simulatedNotchCutoutMatchesHardwareShape() throws {
    try TrellisCoreTestRunner.testSimulatedNotchCutoutMatchesHardwareShape()
}

@Test func workflowResolverPrefersTaskThenDeveloperThenConfig() throws {
    try TrellisCoreTestRunner.testWorkflowResolverPrefersTaskThenDeveloperThenConfig()
}

@Test func edgePillStaysOnPanelScreen() throws {
    try TrellisCoreTestRunner.testEdgePillStaysOnPanelScreen()
}

@Test func mermaidRenderSignalIgnoresStaleTokensAndEmptyDiagrams() throws {
    try TrellisCoreTestRunner.testMermaidRenderSignalIgnoresStaleTokensAndEmptyDiagrams()
}

@Test func workflowParserParsesReviewFirstStepsAndFlowSummary() throws {
    try TrellisCoreTestRunner.testWorkflowParserParsesReviewFirstStepsAndFlowSummary()
}

@Test func workflowResolutionFallsBackOnMissingVariantAndWarns() throws {
    try TrellisCoreTestRunner.testWorkflowResolutionFallsBackOnMissingVariantAndWarns()
}

@Test func gitSignalsPromoteCommittedCleanTaskToFinishAndEvaluateSteps() throws {
    try TrellisCoreTestRunner.testGitSignalsPromoteCommittedCleanTaskToFinishAndEvaluateSteps()
}

@Test func antigravityHookInstallerPathAndPayloadParsing() throws {
    try TrellisCoreTestRunner.testAntigravityHookInstallerPathAndPayloadParsing()
}

@Test func memoryReaderExtractsQuotedAntigravityCwdAndPiTranscript() throws {
    try TrellisCoreTestRunner.testMemoryReaderExtractsQuotedAntigravityCwdAndPiTranscript()
}

@Test func memoryReaderAntigravityMultiWorkspaceSubagentFilterAndDotTrellisRoot() throws {
    try TrellisCoreTestRunner.testMemoryReaderAntigravityMultiWorkspaceSubagentFilterAndDotTrellisRoot()
}

@Test func launchAtLoginManagerWriteReadAndDisablePlist() throws {
    try TrellisCoreTestRunner.testLaunchAtLoginManagerWriteReadAndDisablePlist()
}

@Test func launchAtLoginManagerGuardsRawBinaryAndSyncsMovedApp() throws {
    try TrellisCoreTestRunner.testLaunchAtLoginManagerGuardsRawBinaryAndSyncsMovedApp()
}

@Test func launchAtLoginManagerParsesLaunchctlDisabledState() throws {
    try TrellisCoreTestRunner.testLaunchAtLoginManagerParsesLaunchctlDisabledState()
}

@Test func specBudgetLimitsAndOversizedEvaluation() throws {
    try TrellisCoreTestRunner.testSpecBudgetLimitsAndOversizedEvaluation()
}

@Test func trellisVersionDriftComparisonAndBannerExtraction() throws {
    try TrellisCoreTestRunner.testTrellisVersionDriftComparisonAndBannerExtraction()
}

@Test func cliResolverSemVerSortAndStrictConflictExtraction() throws {
    try TrellisCoreTestRunner.testCLIResolverSemVerSortAndStrictConflictExtraction()
}

@Test func verifyOnlyWorkflowPlanningStepsAndNoFalseContextWarning() throws {
    try TrellisCoreTestRunner.testVerifyOnlyWorkflowPlanningStepsAndNoFalseContextWarning()
}

@Test func worktreeGitSignalsAndGovernanceIntegration() throws {
    try TrellisCoreTestRunner.testWorktreeGitSignalsAndGovernanceIntegration()
}

@Test func antigravityAndPiEndToEndParsingAndMemoryScoping() throws {
    try TrellisCoreTestRunner.testAntigravityAndPiEndToEndParsingAndMemoryScoping()
}

@Test func workflowParserHardeningAndLifecycleAndGitSubmoduleRejection() throws {
    try TrellisCoreTestRunner.testWorkflowParserHardeningAndLifecycleAndGitSubmoduleRejection()
}
#endif
