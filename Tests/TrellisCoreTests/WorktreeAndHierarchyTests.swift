import Foundation
import os
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertTrue(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    private static func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) throws -> T {
        let box = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let value = try await operation()
                box.withLock { $0 = .success(value) }
            } catch {
                box.withLock { $0 = .failure(error) }
            }
            semaphore.signal()
        }
        semaphore.wait()
        guard let result = box.withLock({ $0 }) else {
            throw Failure(message: "Async operation completed without a result")
        }
        return try result.get()
    }

    private static func sanitizeClaudeCwdForTest(_ cwd: String) -> String {
        var out = ""
        for ch in cwd {
            if ch == "/" || ch == "_" {
                out.append("-")
            } else {
                out.append(ch)
            }
        }
        return out
    }

    public static func testWorktreeResolverDualRootSymlinkDiscoveryConfigAndBoundary() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-wt-resolver-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wtDual = tmp.appendingPathComponent("wt-dual", isDirectory: true)
        let wtDualSubdir = wtDual.appendingPathComponent("Sources/Feature", isDirectory: true)
        let wtSymlink = tmp.appendingPathComponent("wt-symlink", isDirectory: true)
        let configDir = tmp.appendingPathComponent("hud-config", isDirectory: true)

        try fm.createDirectory(at: mainRepo.appendingPathComponent(".git/worktrees/wt1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".trellis/tasks/12-20-alpha"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wtDualSubdir, withIntermediateDirectories: true)
        try fm.createDirectory(at: wtSymlink, withIntermediateDirectories: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)

        // Dual-root linked worktree: .git file pointing to main/.git/worktrees/wt1 + commondir, NO .trellis/ in wtDual
        try "gitdir: ../main-repo/.git/worktrees/wt1\n".write(
            to: wtDual.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        try "../..\n".write(
            to: mainRepo.appendingPathComponent(".git/worktrees/wt1/commondir"),
            atomically: true,
            encoding: .utf8
        )

        // Symlinked .trellis linked worktree
        try fm.createSymbolicLink(
            at: wtSymlink.appendingPathComponent(".trellis"),
            withDestinationURL: mainRepo.appendingPathComponent(".trellis")
        )

        let normMain = ConfigStore.normalizePath(mainRepo.path)
        let normWtDual = ConfigStore.normalizePath(wtDual.path)
        let normWtSymlink = ConfigStore.normalizePath(wtSymlink.path)

        try assertTrue(
            WorktreeResolver.resolveMainWorktreeRoot(for: mainRepo.path) == nil,
            "Main repo with .git directory must return nil from resolveMainWorktreeRoot"
        )
        try assertTrue(
            WorktreeResolver.resolveMainWorktreeRoot(for: wtDual.path) == normMain,
            "Dual-root linked worktree must resolve main root"
        )

        let resolvedDual = WorktreeResolver.resolveTrellisProject(for: wtDual.path)
        try assertTrue(
            resolvedDual == ResolvedTrellisProject(codeRoot: normWtDual, trellisRoot: normMain, isLinkedWorktree: true),
            "Expected dual-root worktree to resolve to mainRoot, got \(String(describing: resolvedDual))"
        )

        let resolvedNested = WorktreeResolver.resolveTrellisProject(for: wtDualSubdir.path)
        try assertTrue(
            resolvedNested == ResolvedTrellisProject(codeRoot: normWtDual, trellisRoot: normMain, isLinkedWorktree: true),
            "Nested subdirectory inside dual-root worktree must resolve to codeRoot=wtDual, trellisRoot=mainRoot"
        )

        let resolvedSymlink = WorktreeResolver.resolveTrellisProject(for: wtSymlink.path)
        try assertTrue(
            resolvedSymlink == ResolvedTrellisProject(codeRoot: normWtSymlink, trellisRoot: normMain, isLinkedWorktree: true),
            "Symlinked .trellis worktree must resolve and deduplicate to mainRoot, got \(String(describing: resolvedSymlink))"
        )

        // ProjectScanner.discoverProjects deduplicates mainRepo + dual-root worktree + symlinked worktree to 1 project
        let discovered = ProjectScanner.discoverProjects(roots: [tmp.path], maxDepth: 3)
        try assertTrue(discovered.count == 1, "Expected exactly 1 discovered project, got \(discovered.count)")
        try assertTrue(discovered[0].path == normMain, "Expected discovered project to be mainRepo, got \(discovered[0].path)")

        // ConfigStore.registerDynamicProject resolves and deduplicates worktree paths to mainRoot
        let store = ConfigStore(configDir: configDir)
        let firstRegister = try store.registerDynamicProject(wtDual.path)
        try assertTrue(firstRegister == true, "Registering dual-root worktree path should succeed")
        let duplicateMain = try store.registerDynamicProject(mainRepo.path)
        try assertTrue(duplicateMain == false, "Registering mainRepo afterwards should deduplicate")
        let duplicateSymlink = try store.registerDynamicProject(wtSymlink.path)
        try assertTrue(duplicateSymlink == false, "Registering symlink worktree afterwards should deduplicate")
        let savedConfig = try store.loadStrict()
        try assertTrue(
            savedConfig.dynamicProjects == [normMain],
            "Expected dynamicProjects to contain only mainRoot, got \(savedConfig.dynamicProjects)"
        )

        // WorktreeResolver.isPath(_:inFamily:) directory boundary checks
        try assertTrue(
            WorktreeResolver.isPath("/tmp/repo", inFamily: ["/tmp/repo"]),
            "Exact root path must match family"
        )
        try assertTrue(
            WorktreeResolver.isPath("/tmp/repo/Sources/File.swift", inFamily: ["/tmp/repo"]),
            "Child path inside root must match family"
        )
        try assertTrue(
            !WorktreeResolver.isPath("/tmp/repo-worktrees/a", inFamily: ["/tmp/repo"]),
            "Sibling directory sharing prefix (/tmp/repo-worktrees/a) must NOT match /tmp/repo"
        )
        try assertTrue(
            !WorktreeResolver.isPath("/tmp/repo2", inFamily: ["/tmp/repo"]),
            "Sibling directory /tmp/repo2 must NOT match /tmp/repo"
        )
    }

    public static func testWorktreeResolverSubmoduleExclusionAndMissingCommonDirFallback() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-wt-edge-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let superRepo = tmp.appendingPathComponent("super-repo", isDirectory: true)
        let subModule = tmp.appendingPathComponent("sub-module", isDirectory: true)
        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wtNoCommonDir = tmp.appendingPathComponent("wt-no-commondir", isDirectory: true)
        let wtEmptyCommonDir = tmp.appendingPathComponent("wt-empty-commondir", isDirectory: true)

        try fm.createDirectory(at: superRepo.appendingPathComponent(".git/modules/sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: superRepo.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: subModule, withIntermediateDirectories: true)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".git/worktrees/wt-missing-cd"), withIntermediateDirectories: true)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".git/worktrees/wt-empty-cd"), withIntermediateDirectories: true)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wtNoCommonDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: wtEmptyCommonDir, withIntermediateDirectories: true)

        // Submodule .git file pointing to .git/modules/sub without commondir
        try "gitdir: ../super-repo/.git/modules/sub\n".write(
            to: subModule.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        try assertTrue(
            WorktreeResolver.resolveMainWorktreeRoot(for: subModule.path) == nil,
            "Submodule .git pointing to .git/modules/... must NOT resolve as linked worktree"
        )
        try assertTrue(
            WorktreeResolver.resolveTrellisProject(for: subModule.path) == nil,
            "Submodule without .trellis/tasks must return nil from resolveTrellisProject"
        )

        // Linked worktree missing commondir file falls back via /.git/worktrees/<name>
        try "gitdir: ../main-repo/.git/worktrees/wt-missing-cd\n".write(
            to: wtNoCommonDir.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        let normMain = ConfigStore.normalizePath(mainRepo.path)
        let normWtNoCommon = ConfigStore.normalizePath(wtNoCommonDir.path)
        try assertTrue(
            WorktreeResolver.resolveMainWorktreeRoot(for: wtNoCommonDir.path) == normMain,
            "Missing commondir must fall back via /.git/worktrees/<name> to mainRepo"
        )
        try assertTrue(
            WorktreeResolver.resolveTrellisProject(for: wtNoCommonDir.path)
                == ResolvedTrellisProject(codeRoot: normWtNoCommon, trellisRoot: normMain, isLinkedWorktree: true),
            "resolveTrellisProject must resolve missing-commondir worktree to mainRepo"
        )

        // Empty/whitespace commondir file must return nil rather than guessing
        try "gitdir: ../main-repo/.git/worktrees/wt-empty-cd\n".write(
            to: wtEmptyCommonDir.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        try "   \n".write(
            to: mainRepo.appendingPathComponent(".git/worktrees/wt-empty-cd/commondir"),
            atomically: true,
            encoding: .utf8
        )
        try assertTrue(
            WorktreeResolver.resolveMainWorktreeRoot(for: wtEmptyCommonDir.path) == nil,
            "Empty/whitespace commondir must return nil"
        )
    }

    public static func testWorktreeFamilyRealGitWorktree() throws {
        WorktreeResolver.clearCache()
        defer { WorktreeResolver.clearCache() }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-wt-family-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wt1 = tmp.appendingPathComponent("wt-one", isDirectory: true)
        try fm.createDirectory(at: mainRepo, withIntermediateDirectories: true)

        func runGit(_ args: [String], cwd: String) throws {
            let res = SubprocessRunner.run(executable: "/usr/bin/git", arguments: args, currentDirectory: cwd, timeoutSeconds: 5.0)
            guard res.succeeded else {
                throw Failure(message: "git \(args.joined(separator: " ")) failed: \(res.stderr)")
            }
        }

        try runGit(["init", "-b", "main"], cwd: mainRepo.path)
        try runGit(["config", "user.email", "test@example.com"], cwd: mainRepo.path)
        try runGit(["config", "user.name", "Test User"], cwd: mainRepo.path)
        try "hello\n".write(to: mainRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], cwd: mainRepo.path)
        try runGit(["commit", "-m", "initial"], cwd: mainRepo.path)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)
        try runGit(["worktree", "add", "-b", "feat/wt1", wt1.path, "main"], cwd: mainRepo.path)

        let normMain = ConfigStore.normalizePath(mainRepo.path)
        let normWt1 = ConfigStore.normalizePath(wt1.path)

        let familyFromMain = WorktreeResolver.worktreeFamily(for: mainRepo.path)
        try assertTrue(familyFromMain.first == normMain, "Expected mainRoot first in family, got \(familyFromMain)")
        try assertTrue(familyFromMain.contains(normWt1), "Expected linked worktree in family from mainRoot: \(familyFromMain)")

        let familyFromWt = WorktreeResolver.worktreeFamily(for: wt1.path)
        try assertTrue(familyFromWt.first == normMain, "Expected mainRoot first in family from wt1, got \(familyFromWt)")
        try assertTrue(familyFromWt.contains(normWt1), "Expected linked worktree in family from wt1: \(familyFromWt)")

        // Non-git symlinked .trellis checkout must be included in worktreeFamily even when mainRoot is already cached
        let wtSymlink = tmp.appendingPathComponent("wt-symlink-nongit", isDirectory: true)
        try fm.createDirectory(at: wtSymlink, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: wtSymlink.appendingPathComponent(".trellis"),
            withDestinationURL: mainRepo.appendingPathComponent(".trellis")
        )
        let normWtSymlink = ConfigStore.normalizePath(wtSymlink.path)

        let familyFromSymlinkCached = WorktreeResolver.worktreeFamily(for: wtSymlink.path)
        try assertTrue(
            familyFromSymlinkCached.contains(normMain) && familyFromSymlinkCached.contains(normWtSymlink),
            "Cached worktreeFamily(for: symlink) must include both mainRoot and symlink checkout: \(familyFromSymlinkCached)"
        )

        WorktreeResolver.clearCache()
        let familyFromSymlinkCold = WorktreeResolver.worktreeFamily(for: wtSymlink.path)
        try assertTrue(
            familyFromSymlinkCold.contains(normMain)
                && familyFromSymlinkCold.contains(normWt1)
                && familyFromSymlinkCold.contains(normWtSymlink),
            "Cold worktreeFamily(for: symlink) must include mainRoot, git worktree, and symlink checkout: \(familyFromSymlinkCold)"
        )
    }

    public static func testHookEventParserLinkedWorktreeAndToolClassification() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-hook-wt-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wtDual = tmp.appendingPathComponent("wt-dual", isDirectory: true)
        let tasksDir = mainRepo.appendingPathComponent(".trellis/tasks", isDirectory: true)
        let taskCurrent = tasksDir.appendingPathComponent("12-22-current-task", isDirectory: true)
        let taskSession = tasksDir.appendingPathComponent("12-21-session-task", isDirectory: true)
        let taskWtRef = tasksDir.appendingPathComponent("12-20-wt-ref", isDirectory: true)
        let sessionsDir = mainRepo.appendingPathComponent(".trellis/.runtime/sessions", isDirectory: true)

        try fm.createDirectory(at: mainRepo.appendingPathComponent(".git/worktrees/wt1"), withIntermediateDirectories: true)
        try fm.createDirectory(at: taskCurrent, withIntermediateDirectories: true)
        try fm.createDirectory(at: taskSession, withIntermediateDirectories: true)
        try fm.createDirectory(at: taskWtRef, withIntermediateDirectories: true)
        try fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: wtDual, withIntermediateDirectories: true)

        try "gitdir: ../main-repo/.git/worktrees/wt1\n".write(
            to: wtDual.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        try "../..\n".write(
            to: mainRepo.appendingPathComponent(".git/worktrees/wt1/commondir"),
            atomically: true,
            encoding: .utf8
        )

        let normMain = ConfigStore.normalizePath(mainRepo.path)
        let normWtDual = ConfigStore.normalizePath(wtDual.path)

        // 1. .current-task fallback resolved from mainRoot when hook cwd is dual-root worktree
        try "12-22-current-task\n".write(
            to: mainRepo.appendingPathComponent(".trellis/.current-task"),
            atomically: true,
            encoding: .utf8
        )
        let currentTaskPayload = """
        {
          "session_id": "sess-no-runtime",
          "cwd": "\(normWtDual)",
          "hook_event_name": "PreToolUse",
          "tool_name": "Read",
          "tool_input": { "file_path": "\(normWtDual)/Sources/App.swift" }
        }
        """
        let currentEvent = try HookEventParser.parsePayload(currentTaskPayload, overrides: HookOverrides(agent: "claude"))
        try assertTrue(currentEvent.project == normMain, "Expected event.project == mainRoot, got \(currentEvent.project)")
        try assertTrue(currentEvent.taskId == "12-22-current-task", "Expected .current-task fallback, got \(currentEvent.taskId ?? "nil")")

        // 2. .runtime/sessions/<session>.json lookup resolved from mainRoot
        try """
        {
          "session_id": "sess-wt",
          "current_task": ".trellis/tasks/12-21-session-task",
          "last_seen_at": "2026-12-27T12:00:00Z"
        }
        """.write(
            to: sessionsDir.appendingPathComponent("claude_sess-wt.json"),
            atomically: true,
            encoding: .utf8
        )
        let sessionPayload = """
        {
          "session_id": "sess-wt",
          "cwd": "\(normWtDual)",
          "hook_event_name": "PreToolUse",
          "tool_name": "Edit",
          "tool_input": { "file_path": "\(normWtDual)/Sources/Feature.swift" }
        }
        """
        let sessionEvent = try HookEventParser.parsePayload(sessionPayload, overrides: HookOverrides(agent: "claude"))
        try assertTrue(sessionEvent.project == normMain, "Expected event.project == mainRoot")
        try assertTrue(sessionEvent.taskId == "12-21-session-task", "Expected runtime session task, got \(sessionEvent.taskId ?? "nil")")

        // 3. tokenBelongsToProject allows .trellis/tasks/<task> referenced via linked worktree prefix
        let wtPrefixPayload = """
        {
          "session_id": "sess-no-runtime",
          "cwd": "\(normWtDual)",
          "hook_event_name": "PreToolUse",
          "tool_name": "Bash",
          "tool_input": { "command": "cat \(normWtDual)/.trellis/tasks/12-20-wt-ref/prd.md" }
        }
        """
        let wtPrefixEvent = try HookEventParser.parsePayload(wtPrefixPayload, overrides: HookOverrides(agent: "claude"))
        try assertTrue(wtPrefixEvent.project == normMain, "Expected event.project == mainRoot")
        try assertTrue(
            wtPrefixEvent.taskId == "12-20-wt-ref",
            "Expected taskId 12-20-wt-ref via linked worktree prefix, got \(wtPrefixEvent.taskId ?? "nil")"
        )

        // Unrelated project prefix must be rejected by tokenBelongsToProject;
        // fallback prefers .runtime/sessions ahead of legacy .current-task (matching ProjectScanner.resolveCurrentTaskDir).
        let otherPrefixPayload = """
        {
          "session_id": "sess-no-runtime",
          "cwd": "\(normWtDual)",
          "hook_event_name": "PreToolUse",
          "tool_name": "Bash",
          "tool_input": { "command": "cat /tmp/other-unrelated-repo/.trellis/tasks/12-20-wt-ref/prd.md" }
        }
        """
        let otherPrefixEvent = try HookEventParser.parsePayload(otherPrefixPayload, overrides: HookOverrides(agent: "claude"))
        try assertTrue(
            otherPrefixEvent.taskId == "12-21-session-task",
            "Unrelated project task reference must be ignored by tokenBelongsToProject and fall back to runtimeTaskForProject, got \(otherPrefixEvent.taskId ?? "nil")"
        )

        // 4. classifyTool maps trellis-decompose and swarm
        try assertTrue(
            HookEventParser.classifyTool(toolName: "Skill", command: "", skill: "trellis-decompose") == .decompose,
            "Expected skill trellis-decompose -> .decompose"
        )
        try assertTrue(
            HookEventParser.classifyTool(toolName: "swarm", command: "", skill: "") == .swarm,
            "Expected toolName swarm -> .swarm"
        )
    }

    public static func testMemoryReaderAggregatesLinkedWorktreeSessions() throws {
        WorktreeResolver.clearCache()
        defer { WorktreeResolver.clearCache() }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-mem-wt-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let mainRepo = tmp.appendingPathComponent("main-repo", isDirectory: true)
        let wt1 = tmp.appendingPathComponent("wt-memory", isDirectory: true)
        let fakeHome = tmp.appendingPathComponent("fake-home", isDirectory: true)
        try fm.createDirectory(at: mainRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        func runGit(_ args: [String], cwd: String) throws {
            let res = SubprocessRunner.run(executable: "/usr/bin/git", arguments: args, currentDirectory: cwd, timeoutSeconds: 5.0)
            guard res.succeeded else {
                throw Failure(message: "git \(args.joined(separator: " ")) failed: \(res.stderr)")
            }
        }

        try runGit(["init", "-b", "main"], cwd: mainRepo.path)
        try runGit(["config", "user.email", "test@example.com"], cwd: mainRepo.path)
        try runGit(["config", "user.name", "Test User"], cwd: mainRepo.path)
        try "init\n".write(to: mainRepo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runGit(["add", "README.md"], cwd: mainRepo.path)
        try runGit(["commit", "-m", "initial"], cwd: mainRepo.path)
        try fm.createDirectory(at: mainRepo.appendingPathComponent(".trellis/tasks"), withIntermediateDirectories: true)
        try runGit(["worktree", "add", "-b", "feat/mem-wt", wt1.path, "main"], cwd: mainRepo.path)

        let normWt = ConfigStore.normalizePath(wt1.path)

        // 1. Claude session in fakeHome/.claude/projects/<sanitized-wt>/
        let claudeDir = fakeHome.appendingPathComponent(".claude/projects/\(sanitizeClaudeCwdForTest(normWt))", isDirectory: true)
        try fm.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try """
        {"type":"user","cwd":"\(normWt)","timestamp":"2026-12-27T10:00:00Z","message":{"role":"user","content":"Claude linked worktree session"}}
        """.write(to: claudeDir.appendingPathComponent("claude-wt.jsonl"), atomically: true, encoding: .utf8)

        // 2. Unrelated Claude session that must NOT be aggregated
        let otherClaudeDir = fakeHome.appendingPathComponent(".claude/projects/-tmp-unrelated-repo", isDirectory: true)
        try fm.createDirectory(at: otherClaudeDir, withIntermediateDirectories: true)
        try """
        {"type":"user","cwd":"/tmp/unrelated-repo","timestamp":"2026-12-27T10:05:00Z","message":{"role":"user","content":"Unrelated session"}}
        """.write(to: otherClaudeDir.appendingPathComponent("other.jsonl"), atomically: true, encoding: .utf8)

        // 3. Pi session in fakeHome/.pi/agent/sessions/--<encoded-cwd>--/
        var encodedWt = normWt
        if encodedWt.hasPrefix("/") { encodedWt.removeFirst() }
        encodedWt = "--" + encodedWt.replacingOccurrences(of: "/", with: "-") + "--"
        let piDir = fakeHome.appendingPathComponent(".pi/agent/sessions/\(encodedWt)", isDirectory: true)
        try fm.createDirectory(at: piDir, withIntermediateDirectories: true)
        try """
        {"type":"session","id":"pi-wt-1","cwd":"\(normWt)","timestamp":"2026-12-27T10:01:00Z"}
        {"type":"message","message":{"role":"user","content":"Pi linked worktree session"}}
        """.write(to: piDir.appendingPathComponent("pi-wt.jsonl"), atomically: true, encoding: .utf8)

        // 4. Antigravity session in fakeHome/.gemini/antigravity/brain/<uuid>/.system_generated/logs/transcript.jsonl
        let agyLogDir = fakeHome.appendingPathComponent(".gemini/antigravity/brain/wt-conv-\(UUID().uuidString)/.system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: agyLogDir, withIntermediateDirectories: true)
        try """
        {"type":"USER_INPUT","created_at":"2026-12-27T10:02:00Z","cwd":"\(normWt)","content":"<USER_REQUEST>Antigravity linked worktree session</USER_REQUEST>"}
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-27T10:02:05Z","content":"Inspecting worktree."}
        """.write(to: agyLogDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        // 5. Codex session in fakeHome/.codex/sessions/2026/12/27/rollout-*.jsonl
        let codexDir = fakeHome.appendingPathComponent(".codex/sessions/2026/12/27", isDirectory: true)
        try fm.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try """
        {"timestamp":"2026-12-27T10:03:00Z","payload":{"id":"codex-wt-1","cwd":"\(normWt)"}}
        {"timestamp":"2026-12-27T10:03:01Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Codex linked worktree session"}]}}
        """.write(to: codexDir.appendingPathComponent("rollout-wt-1.jsonl"), atomically: true, encoding: .utf8)

        let sessions = MemoryReader.scanLocalSessions(
            projectPath: mainRepo.path,
            limit: 20,
            homeDirectory: fakeHome.path
        )
        let platforms = Set(sessions.map(\.platform))
        try assertTrue(sessions.count == 4, "Expected 4 aggregated worktree sessions across all platforms, got \(sessions.count): \(sessions.map(\.platform))")
        try assertTrue(
            platforms == [.claude, .pi, .antigravity, .codex],
            "Expected all 4 platforms (.claude, .pi, .antigravity, .codex), got \(platforms)"
        )
    }

    public static func testTaskHierarchyDisplayStatusAndParentChildLinks() throws {
        let project = "/tmp/hierarchy-project"
        let otherProject = "/tmp/other-project"

        // 1. Parent planning + child in_progress -> displayStatus == "active"
        let parentActive = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-00-epic",
            record: TaskRecord(
                id: "12-00-epic",
                title: "Epic Parent",
                status: "planning",
                children: ["12-01-child-active", "missing-unresolved"]
            )
        )
        let childInProgress = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-01-child-active",
            record: TaskRecord(
                id: "12-01-child-active",
                title: "Active Child",
                status: "in_progress",
                parent: "12-00-epic"
            )
        )
        let childArchivedReverse = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "archive/2026-12/12-02-child-archived",
            archived: true,
            record: TaskRecord(
                id: "12-02-child-archived",
                title: "Archived Reverse Child",
                status: "completed",
                parent: "12-00-epic"
            )
        )
        let crossProjectNoise = TaskSnapshot(
            projectName: "other",
            projectPath: otherProject,
            dir: "12-01-child-active",
            record: TaskRecord(
                id: "12-01-child-active",
                title: "Other Project Task",
                status: "in_progress",
                parent: "12-00-epic"
            )
        )

        let tasksForActiveEpic = [childArchivedReverse, parentActive, childInProgress, crossProjectNoise]
        try assertTrue(
            TaskHierarchy.displayStatus(for: parentActive, allTasks: tasksForActiveEpic) == "active",
            "Planning parent with in_progress child must display as 'active'"
        )

        // 2. Parent planning + all children planning -> displayStatus == "planning"
        let parentPlanning = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-10-plan-epic",
            record: TaskRecord(
                id: "12-10-plan-epic",
                title: "Planning Epic",
                status: "planning",
                children: ["12-11-plan-child"]
            )
        )
        let childPlanning = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-11-plan-child",
            record: TaskRecord(
                id: "12-11-plan-child",
                title: "Planning Child",
                status: "planning",
                parent: "12-10-plan-epic"
            )
        )
        try assertTrue(
            TaskHierarchy.displayStatus(for: parentPlanning, allTasks: [parentPlanning, childPlanning]) == "planning",
            "Planning parent whose children are all planning must remain 'planning'"
        )

        // Archived planning parent stays "planning", while planning parent with only archived child displays "active"
        let archivedParent = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "archive/2026-12/12-00-epic",
            archived: true,
            record: TaskRecord(id: "12-00-epic", title: "Archived Epic", status: "planning", children: ["12-01-child-active"])
        )
        try assertTrue(
            TaskHierarchy.displayStatus(for: archivedParent, allTasks: [archivedParent, childInProgress]) == "planning",
            "Archived parent must retain its stored status"
        )
        let parentWithOnlyArchivedChild = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-20-archived-child-epic",
            record: TaskRecord(id: "12-20-archived-child-epic", title: "Epic", status: "planning")
        )
        let archivedChildOnly = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "archive/2026-12/12-21-done",
            archived: true,
            record: TaskRecord(id: "12-21-done", title: "Done Child", status: "completed", parent: "12-20-archived-child-epic")
        )
        try assertTrue(
            TaskHierarchy.displayStatus(for: parentWithOnlyArchivedChild, allTasks: [parentWithOnlyArchivedChild, archivedChildOnly]) == "active",
            "Planning parent with archived child must display as 'active'"
        )

        // 3. childTasks, parentTask, childrenProgress across active + archived, reverse parent, deduplication
        let children = TaskHierarchy.childTasks(for: parentActive, in: tasksForActiveEpic)
        try assertTrue(
            children.map(\.id) == [childInProgress.id, childArchivedReverse.id],
            "Expected deduplicated [active, archived] children, got \(children.map(\.id))"
        )
        try assertTrue(
            TaskHierarchy.parentTask(for: childInProgress, in: tasksForActiveEpic)?.id == parentActive.id,
            "Expected parentTask for active child"
        )
        try assertTrue(
            TaskHierarchy.parentTask(for: childArchivedReverse, in: tasksForActiveEpic)?.id == parentActive.id,
            "Expected parentTask for archived child"
        )
        try assertTrue(
            TaskHierarchy.parentTask(for: parentActive, in: tasksForActiveEpic) == nil,
            "Root task without parent must return nil"
        )

        let progress = TaskHierarchy.childrenProgress(for: parentActive, in: tasksForActiveEpic)
        try assertTrue(
            progress == TaskChildrenProgress(completed: 1, total: 3),
            "Expected progress 1/3 (1 archived done + 1 active + 1 unresolved ref), got \(String(describing: progress))"
        )
        try assertTrue(
            TaskHierarchy.childrenProgress(for: childInProgress, in: tasksForActiveEpic) == nil,
            "Leaf task with no children or declared refs must return nil childrenProgress"
        )
    }

    public static func testTaskActionRunnerSpecCheckAndWorkflowCheckFallbacks() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-action-runner-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let modernRepo = tmp.appendingPathComponent("modern-repo", isDirectory: true)
        let legacyRepo = tmp.appendingPathComponent("legacy-repo", isDirectory: true)
        let unsupportedSpecRepo = tmp.appendingPathComponent("ancient-repo", isDirectory: true)

        for repo in [modernRepo, legacyRepo, unsupportedSpecRepo] {
            try fm.createDirectory(at: repo.appendingPathComponent(".trellis/scripts"), withIntermediateDirectories: true)
        }

        // Modern task.py supporting spec-check --drift & workflow-check
        try """
        #!/usr/bin/env python3
        import sys
        args = sys.argv[1:]
        if args == ["spec-check", "--drift"]:
            print("spec-check --drift OK")
            sys.exit(0)
        if args == ["workflow-check"]:
            print("workflow-check W01-W08 OK")
            sys.exit(0)
        sys.stderr.write(f"unexpected args: {args}\\n")
        sys.exit(2)
        """.write(
            to: modernRepo.appendingPathComponent(".trellis/scripts/task.py"),
            atomically: true,
            encoding: .utf8
        )

        // Legacy task.py rejecting --drift and workflow-check
        try """
        #!/usr/bin/env python3
        import sys
        args = sys.argv[1:]
        if args == ["spec-check", "--drift"]:
            sys.stderr.write("usage: task.py spec-check\\ntask.py: error: unrecognized arguments: --drift\\n")
            sys.exit(2)
        if args == ["spec-check"]:
            print("legacy spec-check OK")
            sys.exit(0)
        if args and args[0] == "workflow-check":
            sys.stderr.write("task.py: error: argument command: invalid choice: 'workflow-check' (choose from 'create', 'spec-check')\\n")
            sys.exit(2)
        sys.exit(2)
        """.write(
            to: legacyRepo.appendingPathComponent(".trellis/scripts/task.py"),
            atomically: true,
            encoding: .utf8
        )

        // Ancient task.py rejecting spec-check itself
        try """
        #!/usr/bin/env python3
        import sys
        sys.stderr.write("task.py: error: argument command: invalid choice: 'spec-check'\\n")
        sys.exit(2)
        """.write(
            to: unsupportedSpecRepo.appendingPathComponent(".trellis/scripts/task.py"),
            atomically: true,
            encoding: .utf8
        )

        let runner = TaskActionRunner()

        let modernSpec = try runBlocking { await runner.runSpecCheck(projectPath: modernRepo.path) }
        try assertTrue(modernSpec.success, "Modern spec-check --drift must succeed: \(modernSpec.stderr)")
        try assertTrue(modernSpec.action == .specCheck, "Expected .specCheck action")
        try assertTrue(modernSpec.stdout.contains("spec-check --drift OK"), "Expected --drift output, got \(modernSpec.stdout)")

        let modernWorkflow = try runBlocking { await runner.runWorkflowCheck(projectPath: modernRepo.path) }
        try assertTrue(modernWorkflow.success, "Modern workflow-check must succeed: \(modernWorkflow.stderr)")
        try assertTrue(modernWorkflow.action == .workflowCheck, "Expected .workflowCheck action")
        try assertTrue(modernWorkflow.stdout.contains("W01-W08 OK"), "Expected workflow-check output")

        let legacySpec = try runBlocking { await runner.runSpecCheck(projectPath: legacyRepo.path) }
        try assertTrue(legacySpec.success, "Legacy spec-check must fall back cleanly without --drift: \(legacySpec.stderr)")
        try assertTrue(legacySpec.stdout.contains("legacy spec-check OK"), "Expected fallback spec-check output")

        let legacyWorkflow = try runBlocking { await runner.runWorkflowCheck(projectPath: legacyRepo.path) }
        try assertTrue(!legacyWorkflow.success, "Legacy workflow-check must fail cleanly")
        try assertTrue(legacyWorkflow.action == .workflowCheck, "Expected .workflowCheck action")
        try assertTrue(
            legacyWorkflow.message.contains("predates workflow-check"),
            "Expected friendly upgrade message for workflow-check, got: \(legacyWorkflow.message)"
        )

        let ancientSpec = try runBlocking { await runner.runSpecCheck(projectPath: unsupportedSpecRepo.path) }
        try assertTrue(!ancientSpec.success, "Ancient spec-check must fail cleanly")
        try assertTrue(
            ancientSpec.message.contains("predates spec-check"),
            "Expected friendly upgrade message for spec-check, got: \(ancientSpec.message)"
        )

        // Exit-code-1 spec violation must NOT fall back or be misclassified as unsupported --drift
        let violationRepo = tmp.appendingPathComponent("violation-repo", isDirectory: true)
        let invocationLog = tmp.appendingPathComponent("violation-args.log")
        try fm.createDirectory(at: violationRepo.appendingPathComponent(".trellis/scripts"), withIntermediateDirectories: true)
        try """
        #!/usr/bin/env python3
        import sys
        with open(\(String(reflecting: invocationLog.path)), "a", encoding="utf-8") as fh:
            fh.write(" ".join(sys.argv[1:]) + "\\n")
        print("SPEC VIOLATION: missing required section in .trellis/spec/backend/rules.md")
        sys.exit(1)
        """.write(
            to: violationRepo.appendingPathComponent(".trellis/scripts/task.py"),
            atomically: true,
            encoding: .utf8
        )

        let violationResult = try runBlocking { await runner.runSpecCheck(projectPath: violationRepo.path) }
        try assertTrue(!violationResult.success, "Spec violation exit 1 must fail")
        try assertTrue(violationResult.exitCode == 1, "Expected exitCode 1, got \(violationResult.exitCode)")
        try assertTrue(
            violationResult.stdout.contains("SPEC VIOLATION"),
            "Expected stdout violation message preserved, got \(violationResult.stdout)"
        )
        try assertTrue(
            !violationResult.message.contains("predates spec-check"),
            "Exit-code-1 spec violation must not be misclassified as unsupported subcommand: \(violationResult.message)"
        )
        let loggedCalls = try String(contentsOf: invocationLog, encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        try assertTrue(
            loggedCalls == ["spec-check --drift"],
            "Exit-code-1 spec violation must not retry without --drift, got calls: \(loggedCalls)"
        )
    }

    public static func testBridgeTemplatesFindTrellisRootWithNode() throws {
        let env = TaskActionRunner.augmentedEnvironment()
        let nodeCandidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        var nodeExec: String? = nodeCandidates.first {
            SubprocessRunner.probeExecutable($0, arguments: ["--version"], environment: env, timeoutSeconds: 3.0)
        }
        var nodePrefixArgs: [String] = []
        if nodeExec == nil,
           SubprocessRunner.probeExecutable("/usr/bin/env", arguments: ["node", "--version"], environment: env, timeoutSeconds: 3.0) {
            nodeExec = "/usr/bin/env"
            nodePrefixArgs = ["node"]
        }
        guard let executable = nodeExec else {
            // Skip cleanly if node is not installed in the host environment.
            return
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let opencodeTemplate = repoRoot.appendingPathComponent("Resources/templates/opencode_plugin.js")
        let piTemplate = repoRoot.appendingPathComponent("Resources/templates/pi_bridge.ts")
        let fm = FileManager.default
        guard fm.fileExists(atPath: opencodeTemplate.path),
              fm.fileExists(atPath: piTemplate.path) else {
            throw Failure(message: "Bridge templates missing under \(repoRoot.path)")
        }

        let versionRes = SubprocessRunner.run(
            executable: executable,
            arguments: nodePrefixArgs + ["--version"],
            environment: env,
            timeoutSeconds: 3.0
        )
        let majorVersion = Int(
            versionRes.stdout
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "v"))
                .split(separator: ".")
                .first ?? "0"
        ) ?? 0

        let script = """
        import assert from "node:assert/strict";
        import fs from "node:fs";
        import os from "node:os";
        import path from "node:path";
        import { pathToFileURL } from "node:url";

        const opencodePath = process.argv[1];
        const piPath = process.argv[2];
        const testPi = process.argv[3] === "1";
        const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "trellis-hud-node-smoke-"));

        try {
          const mainRepo = path.join(tmpDir, "main-repo");
          const wtDual = path.join(tmpDir, "wt-dual");
          const wtDualSub = path.join(wtDual, "src", "nested");
          const wtSymlink = path.join(tmpDir, "wt-symlink");
          const wtEmptyCommon = path.join(tmpDir, "wt-empty-commondir");
          const unrelated = path.join(tmpDir, "unrelated");

          fs.mkdirSync(path.join(mainRepo, ".git", "worktrees", "wt1"), { recursive: true });
          fs.mkdirSync(path.join(mainRepo, ".git", "worktrees", "wt-empty"), { recursive: true });
          fs.mkdirSync(path.join(mainRepo, ".trellis", "tasks"), { recursive: true });
          fs.mkdirSync(wtDualSub, { recursive: true });
          fs.mkdirSync(wtSymlink, { recursive: true });
          fs.mkdirSync(wtEmptyCommon, { recursive: true });
          fs.mkdirSync(unrelated, { recursive: true });

          fs.writeFileSync(path.join(wtDual, ".git"), "gitdir: ../main-repo/.git/worktrees/wt1\\n");
          fs.writeFileSync(path.join(mainRepo, ".git", "worktrees", "wt1", "commondir"), "../..\\n");
          fs.writeFileSync(path.join(wtEmptyCommon, ".git"), "gitdir: ../main-repo/.git/worktrees/wt-empty\\n");
          fs.writeFileSync(path.join(mainRepo, ".git", "worktrees", "wt-empty", "commondir"), "   \\n");
          fs.symlinkSync(path.join(mainRepo, ".trellis"), path.join(wtSymlink, ".trellis"));

          const realMain = fs.realpathSync(mainRepo);
          const targets = [
            ["opencode_plugin.js", opencodePath, "opencode_plugin.mjs"],
          ];
          if (testPi) {
            targets.push(["pi_bridge.ts", piPath, "pi_bridge.ts"]);
          }

          for (const [label, srcPath, outName] of targets) {
            const tmpMod = path.join(tmpDir, outName);
            const raw = fs.readFileSync(srcPath, "utf8");
            fs.writeFileSync(tmpMod, raw + "\\nexport { findTrellisRoot, resolveMainWorktreeRoot };\\n");
            const mod = await import(pathToFileURL(tmpMod).href);

            assert.equal(fs.realpathSync(mod.findTrellisRoot(mainRepo)), realMain, `${label}: mainRepo`);
            assert.equal(fs.realpathSync(mod.findTrellisRoot(wtDual)), realMain, `${label}: wtDual`);
            assert.equal(fs.realpathSync(mod.findTrellisRoot(wtDualSub)), realMain, `${label}: wtDualSub`);
            assert.equal(fs.realpathSync(mod.findTrellisRoot(wtSymlink)), realMain, `${label}: wtSymlink`);
            assert.equal(mod.resolveMainWorktreeRoot(wtEmptyCommon), null, `${label}: empty commondir must return null`);
            if (label === "pi_bridge.ts") {
              assert.equal(mod.findTrellisRoot(wtEmptyCommon), "", `${label}: empty commondir must return empty string`);
              assert.equal(mod.findTrellisRoot(unrelated), "", `${label}: unrelated must return empty string`);
            } else {
              assert.equal(mod.findTrellisRoot(wtEmptyCommon), wtEmptyCommon, `${label}: empty commondir must not fall back`);
              assert.equal(mod.findTrellisRoot(unrelated), unrelated, `${label}: unrelated`);
            }
          }

          if (testPi) {
            const captureLog = path.join(tmpDir, "pi-bridge-events.jsonl");
            const fakeBin = path.join(tmpDir, "fake-card-bin.mjs");
            fs.writeFileSync(
              fakeBin,
              `#!/usr/bin/env node\nimport fs from "node:fs";\nconst chunks = [];\nfor await (const c of process.stdin) chunks.push(c);\nfs.appendFileSync(${JSON.stringify(captureLog)}, Buffer.concat(chunks).toString("utf8"));\n`,
            );
            fs.chmodSync(fakeBin, 0o755);
            const prevBin = process.env.TRELLIS_CARD_BIN;
            const prevChild = process.env.TRELLIS_SUBAGENT_CHILD;
            process.env.TRELLIS_CARD_BIN = fakeBin;

            const piMod = await import(pathToFileURL(path.join(tmpDir, "pi_bridge.ts")).href);
            // 1. Subagent child registers zero listeners
            process.env.TRELLIS_SUBAGENT_CHILD = "1";
            const childHandlers = {};
            piMod.default({ on: (ev, fn) => { childHandlers[ev] = fn; } });
            assert.deepEqual(Object.keys(childHandlers), [], "pi_bridge must ignore TRELLIS_SUBAGENT_CHILD=1");
            delete process.env.TRELLIS_SUBAGENT_CHILD;

            // 2. Main session emits Stop on agent_end, SessionEnd on session_shutdown,
            //    normalizes trellis_subagent, skips unrelated cwd, and keeps stable fallback session_id
            const handlers = {};
            piMod.default({ on: (ev, fn) => { handlers[ev] = fn; } });
            const ctxMain = { sessionManager: { getCwd: () => mainRepo } };
            const ctxUnrelated = { sessionManager: { getCwd: () => unrelated } };
            handlers.tool_call({ toolName: "trellis_subagent", input: { agent: "implement", prompt: "Do X" } }, ctxUnrelated);
            handlers.tool_call({ toolName: "trellis_subagent", input: { agent: "implement", prompt: "Do X" } }, ctxMain);
            handlers.tool_call({ toolName: "copy", input: { path: "src.txt", to: "dst.txt" } }, ctxMain);
            handlers.agent_end({}, ctxMain);
            handlers.session_shutdown({}, ctxMain);

            // Wait briefly for spawned fake binary writes to flush
            const deadline = Date.now() + 3000;
            let lines = [];
            while (Date.now() < deadline) {
              if (fs.existsSync(captureLog)) {
                lines = fs.readFileSync(captureLog, "utf8").trim().split(/\\r?\\n/).filter(Boolean);
                if (lines.length >= 4) break;
              }
              await new Promise((r) => setTimeout(r, 40));
            }
            if (prevBin === undefined) delete process.env.TRELLIS_CARD_BIN; else process.env.TRELLIS_CARD_BIN = prevBin;
            if (prevChild === undefined) delete process.env.TRELLIS_SUBAGENT_CHILD; else process.env.TRELLIS_SUBAGENT_CHILD = prevChild;

            const events = lines.map((l) => JSON.parse(l));
            assert.equal(events.length, 4, `expected 4 pi_bridge events (unrelated skipped), got ${events.length}`);
            assert.deepEqual(
              events.map((e) => e.hook_event_name),
              ["PreToolUse", "PreToolUse", "Stop", "SessionEnd"],
              "pi_bridge FIFO queue must preserve exact event order",
            );
            const [pre, copyEvt, stop, end] = events;
            assert.equal(pre.tool_input.subagentType, "implement");
            assert.equal(pre.tool_input.description, "trellis_subagent: implement");
            assert.equal(copyEvt.tool_input.filePath, "dst.txt", "copy must prefer destination 'to' over source 'path'");
            assert.equal(pre.session_id, stop.session_id, "fallback session_id must stay stable");
            assert.equal(stop.session_id, end.session_id, "fallback session_id must stay stable");
          }
        } finally {
          fs.rmSync(tmpDir, { recursive: true, force: true });
        }
        """

        let testPiFlag = majorVersion >= 23 ? "1" : "0"
        let res = SubprocessRunner.run(
            executable: executable,
            arguments: nodePrefixArgs + [
                "--input-type=module",
                "-e",
                script,
                opencodeTemplate.path,
                piTemplate.path,
                testPiFlag,
            ],
            environment: env,
            timeoutSeconds: 10.0
        )
        try assertTrue(
            res.succeeded,
            "Node bridge template smoke test failed (exit=\(res.exitCode)): \(res.stderr)\n\(res.stdout)"
        )
    }

    public static func testTaskHierarchyOrderingSignalsWorkflowAndConcurrency() throws {
        let project = "/tmp/hierarchy-ordering-project"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let manifestWarningDef = WorkflowDefinition.canonicalFallback
        var customWarnDef = WorkflowDefinition.canonicalFallback
        customWarnDef.warning = "Custom workflow warning"

        let umbrellaArtifacts = TaskArtifacts(
            hasPrd: true,
            hasImplContextManifest: true,
            hasCheckContextManifest: true,
            implContextCount: 0,
            checkContextCount: 0
        )

        // Parent A is older (t+10), Child A1 is declared first (t+20), Child A2 is declared second (t+50 -> subtree max t+50).
        // Standalone S is t+30 (between Parent A t+10 and Child A2 t+50 -> Parent A + children must sort BEFORE S).
        let parentA = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-27-parent-a",
            record: TaskRecord(
                id: "parent-a",
                title: "Parent A",
                status: "planning",
                children: ["12-27-child-a1", "12-27-child-a2"]
            ),
            phase: .plan,
            phaseWarning: "Custom workflow warning; Context manifests (implement.jsonl / check.jsonl) have no real entries",
            workflowDefinition: customWarnDef,
            artifacts: umbrellaArtifacts,
            mtime: baseDate.addingTimeInterval(10)
        )
        let childA1 = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-27-child-a1",
            record: TaskRecord(id: "child-a1", title: "Child A1", status: "in_progress", parent: "12-27-parent-a"),
            phase: .execute,
            mtime: baseDate.addingTimeInterval(20)
        )
        let childA2 = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-27-child-a2",
            record: TaskRecord(id: "child-a2", title: "Child A2", status: "review", parent: "12-27-parent-a"),
            phase: .execute,
            mtime: baseDate.addingTimeInterval(50)
        )
        let standalone = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-27-standalone",
            record: TaskRecord(id: "standalone", title: "Standalone", status: "in_progress"),
            phase: .execute,
            mtime: baseDate.addingTimeInterval(30)
        )

        // All-done umbrella parent B with archived child -> effectivePhaseAndWarning == .finish & empty manifest warning stripped
        let parentAllDone = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-26-parent-done",
            record: TaskRecord(id: "parent-done", title: "Parent Done", status: "planning", children: ["12-26-child-done"]),
            phase: .plan,
            phaseWarning: "Context manifests (implement.jsonl / check.jsonl) have no real entries",
            workflowDefinition: manifestWarningDef,
            artifacts: umbrellaArtifacts,
            mtime: baseDate.addingTimeInterval(5)
        )
        let childArchivedDone = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "archive/2026-12/12-26-child-done",
            archived: true,
            record: TaskRecord(id: "child-done", title: "Child Done", status: "completed", parent: "12-26-parent-done"),
            phase: .archive,
            mtime: baseDate.addingTimeInterval(6)
        )

        // Planning-only umbrella parent C -> .plan with manifest warning stripped
        let parentPlanOnly = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-25-parent-plan",
            record: TaskRecord(id: "parent-plan", title: "Parent Plan", status: "planning", children: ["12-25-child-plan"]),
            phase: .plan,
            phaseWarning: "Context manifests (implement.jsonl / check.jsonl) have no real entries",
            workflowDefinition: manifestWarningDef,
            artifacts: umbrellaArtifacts,
            mtime: baseDate.addingTimeInterval(1)
        )
        let childPlanOnly = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "12-25-child-plan",
            record: TaskRecord(id: "child-plan", title: "Child Plan", status: "planning", parent: "12-25-parent-plan"),
            phase: .plan,
            mtime: baseDate.addingTimeInterval(2)
        )

        let activeInput = [childA2, standalone, parentAllDone, childA1, parentPlanOnly, parentA, childPlanOnly]
        let reconciled = TaskHierarchy.applyHierarchySignals(to: activeInput, archivedTasks: [childArchivedDone])

        let expectedDirs = [
            "12-27-parent-a",
            "12-27-child-a1",
            "12-27-child-a2",
            "12-27-standalone",
            "12-26-parent-done",
            "12-25-parent-plan",
            "12-25-child-plan",
        ]
        try assertTrue(
            reconciled.map(\.dir) == expectedDirs,
            "Expected tree order \(expectedDirs), got \(reconciled.map(\.dir))"
        )

        let byDir = Dictionary(uniqueKeysWithValues: reconciled.map { ($0.dir, $0) })
        try assertTrue(byDir["12-27-parent-a"]?.phase == .execute, "Active umbrella parent must be .execute")
        try assertTrue(
            byDir["12-27-parent-a"]?.phaseWarning == "Custom workflow warning",
            "Umbrella parent must strip manifest warning while preserving workflow warning, got \(String(describing: byDir["12-27-parent-a"]?.phaseWarning))"
        )
        try assertTrue(byDir["12-26-parent-done"]?.phase == .finish, "All-done umbrella parent must be .finish")
        try assertTrue(byDir["12-26-parent-done"]?.phaseWarning == nil, "Manifest warning must be stripped for umbrella parent")
        try assertTrue(byDir["12-25-parent-plan"]?.phase == .plan, "Planning-only umbrella parent must remain .plan")
        try assertTrue(byDir["12-25-parent-plan"]?.phaseWarning == nil, "Manifest warning must be stripped even while .plan")

        // Concurrent active children count (in_progress + review, excluding planning & archived)
        let allWithArchived = reconciled + [childArchivedDone]
        try assertTrue(
            TaskHierarchy.activeChildCount(for: parentA, in: allWithArchived) == 2,
            "Expected activeChildCount == 2 for concurrent in_progress + review children"
        )
        try assertTrue(
            TaskHierarchy.activeChildCount(for: parentPlanOnly, in: allWithArchived) == 0,
            "Planning child must not count toward activeChildCount"
        )

        // WorkflowParser step 1.3 for umbrella parent: .optional instead of .active, and 1.4 becomes .active
        let umbrellaSteps = WorkflowParser.evaluateStepStates(for: byDir["12-25-parent-plan"]!)
        try assertTrue(umbrellaSteps["1.3"] == .optional, "Umbrella parent step 1.3 must be .optional when manifests empty")
        try assertTrue(umbrellaSteps["1.4"] == .active, "Umbrella parent step 1.4 must be .active once PRD exists")

        // Cycle safety: A <-> B cycle never loops and never drops nodes
        let cycA = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "cyc-a",
            record: TaskRecord(id: "cyc-a", title: "Cycle A", status: "in_progress", children: ["cyc-b"], parent: "cyc-b"),
            mtime: baseDate.addingTimeInterval(100)
        )
        let cycB = TaskSnapshot(
            projectName: "demo",
            projectPath: project,
            dir: "cyc-b",
            record: TaskRecord(id: "cyc-b", title: "Cycle B", status: "in_progress", children: ["cyc-a"], parent: "cyc-a"),
            mtime: baseDate.addingTimeInterval(90)
        )
        let cycleOrdered = TaskHierarchy.orderedForDisplay([cycB, cycA])
        try assertTrue(
            Set(cycleOrdered.map(\.dir)) == ["cyc-a", "cyc-b"] && cycleOrdered.count == 2,
            "Cycle-safe orderedForDisplay must preserve all nodes without looping, got \(cycleOrdered.map(\.dir))"
        )
    }

    public static func testStartCommitSharedBranchChecklistAndSelectionPolicy() throws {
        // 1. TaskRecord start_commit / startCommit decoding & encoding
        let snakeJson = #"{"id":"t1","status":"in_progress","start_commit":"abc1234"}"#
        let camelJson = #"{"id":"t2","status":"in_progress","startCommit":"def5678"}"#
        let snakeRecord = try JSONDecoder().decode(TaskRecord.self, from: Data(snakeJson.utf8))
        let camelRecord = try JSONDecoder().decode(TaskRecord.self, from: Data(camelJson.utf8))
        try assertTrue(snakeRecord.startCommit == "abc1234", "Must decode start_commit")
        try assertTrue(camelRecord.startCommit == "def5678", "Must decode startCommit")
        let encoded = String(data: try JSONEncoder().encode(snakeRecord), encoding: .utf8) ?? ""
        try assertTrue(encoded.contains("\"start_commit\":\"abc1234\""), "Must encode start_commit")

        // 2. Real git repo: countCommitsSince + enrichTasksWithGit + shared branch / legacy child / checklist gates
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-start-commit-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        try fm.createDirectory(at: repo, withIntermediateDirectories: true)

        func runGit(_ args: [String]) throws -> String {
            let res = SubprocessRunner.run(executable: "/usr/bin/git", arguments: args, currentDirectory: repo.path, timeoutSeconds: 5.0)
            guard res.succeeded else {
                throw Failure(message: "git \(args.joined(separator: " ")) failed: \(res.stderr)")
            }
            return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        _ = try runGit(["init", "-b", "main"])
        _ = try runGit(["config", "user.email", "test@example.com"])
        _ = try runGit(["config", "user.name", "Test User"])
        try ".trellis/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "base\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", ".gitignore", "README.md"])
        _ = try runGit(["commit", "-m", "base"])

        _ = try runGit(["checkout", "-b", "feature/shared"])
        try "prior\n".write(to: repo.appendingPathComponent("prior.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "prior.txt"])
        _ = try runGit(["commit", "-m", "prior work on branch"])
        let startSha = try runGit(["rev-parse", "HEAD"])

        try assertTrue(
            SpecAndGitAnalyzer.countCommitsSince(projectPath: repo.path, startCommit: "--all", branch: "feature/shared") == nil,
            "Unsafe startCommit ref must be rejected"
        )
        try assertTrue(
            SpecAndGitAnalyzer.countCommitsSince(projectPath: repo.path, startCommit: startSha, branch: "feature/shared") == 0,
            "Expected 0 commits since startSha before new commits"
        )

        let tasksRoot = repo.appendingPathComponent(".trellis/tasks", isDirectory: true)
        try fm.createDirectory(at: tasksRoot.appendingPathComponent("12-27-start-commit-child"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tasksRoot.appendingPathComponent("12-27-legacy-child"), withIntermediateDirectories: true)
        try fm.createDirectory(at: tasksRoot.appendingPathComponent("12-27-checklist-task"), withIntermediateDirectories: true)

        try """
        {"id":"start-commit-child","title":"Start Commit Child","status":"in_progress","branch":"feature/shared","base_branch":"main","start_commit":"\(startSha)","parent":"12-27-epic"}
        """.write(to: tasksRoot.appendingPathComponent("12-27-start-commit-child/task.json"), atomically: true, encoding: .utf8)

        try """
        {"id":"legacy-child","title":"Legacy Child","status":"in_progress","branch":"feature/shared","base_branch":"main","parent":"12-27-epic"}
        """.write(to: tasksRoot.appendingPathComponent("12-27-legacy-child/task.json"), atomically: true, encoding: .utf8)

        try """
        {"id":"checklist-task","title":"Checklist Task","status":"in_progress","branch":"feature/shared","base_branch":"main","start_commit":"\(startSha)"}
        """.write(to: tasksRoot.appendingPathComponent("12-27-checklist-task/task.json"), atomically: true, encoding: .utf8)
        try "- [ ] Pending AC\n".write(
            to: tasksRoot.appendingPathComponent("12-27-checklist-task/prd.md"),
            atomically: true,
            encoding: .utf8
        )

        let gitCleanBefore = SpecAndGitAnalyzer.captureGitStatus(projectPath: repo.path)
        let scannedBefore = ProjectScanner.scanActiveTasks(projectPath: repo.path)
        let enrichedBefore = ProjectScanner.enrichTasksWithGit(scannedBefore, gitStatus: gitCleanBefore, projectPath: repo.path)
        let beforeById = Dictionary(uniqueKeysWithValues: enrichedBefore.map { ($0.record.id, $0) })

        try assertTrue(
            beforeById["start-commit-child"]?.committedOnBranchCount == 0
                && beforeById["start-commit-child"]?.phase == .execute,
            "Task with start_commit and 0 commits since startSha must stay .execute"
        )
        try assertTrue(
            beforeById["legacy-child"]?.committedOnBranchCount == 1
                && beforeById["legacy-child"]?.phase == .execute,
            "Legacy child without start_commit sharing branch with prior commits must stay .execute"
        )

        // Add a new commit after startSha on feature/shared
        try "child work\n".write(to: repo.appendingPathComponent("child.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "child.txt"])
        _ = try runGit(["commit", "-m", "child commit"])

        let gitCleanAfter = SpecAndGitAnalyzer.captureGitStatus(projectPath: repo.path)
        let enrichedAfter = ProjectScanner.enrichTasksWithGit(scannedBefore, gitStatus: gitCleanAfter, projectPath: repo.path)
        let afterById = Dictionary(uniqueKeysWithValues: enrichedAfter.map { ($0.record.id, $0) })

        try assertTrue(
            afterById["start-commit-child"]?.committedOnBranchCount == 1
                && afterById["start-commit-child"]?.phase == .finish,
            "Child with start_commit and 1 new clean commit must promote to .finish"
        )
        try assertTrue(
            afterById["legacy-child"]?.phase == .execute,
            "Legacy child without start_commit must stay .execute even after branch commits"
        )
        try assertTrue(
            afterById["checklist-task"]?.phase == .execute,
            "Task with incomplete checklist must stay .execute even with commits since start_commit"
        )

        // Shared branch without start_commit blocks promotion even without parent; standalone task promotes
        let normRepo = ConfigStore.normalizePath(repo.path)
        let sharedA = TaskSnapshot(
            projectName: "repo",
            projectPath: normRepo,
            dir: "shared-a",
            record: TaskRecord(id: "shared-a", status: "in_progress", branch: "feature/shared", baseBranch: "main")
        )
        let sharedB = TaskSnapshot(
            projectName: "repo",
            projectPath: normRepo,
            dir: "shared-b",
            record: TaskRecord(id: "shared-b", status: "in_progress", branch: "feature/shared", baseBranch: "main")
        )
        let standaloneTask = TaskSnapshot(
            projectName: "repo",
            projectPath: normRepo,
            dir: "solo",
            record: TaskRecord(id: "solo", status: "in_progress", branch: "feature/solo", baseBranch: "main")
        )
        let sharedReduced = ProjectScanner.applyGitSignals(
            to: [sharedA, sharedB],
            gitStatus: gitCleanAfter,
            branchCommitCounts: ["main..feature/shared": 2]
        )
        try assertTrue(
            sharedReduced.allSatisfy { $0.phase == .execute },
            "Shared branch tasks without start_commit must stay .execute"
        )
        let soloReduced = ProjectScanner.applyGitSignals(
            to: [standaloneTask],
            gitStatus: GitStatusSnapshot(projectPath: normRepo, branch: "feature/solo", changes: []),
            branchCommitCounts: ["main..feature/solo": 2]
        )
        try assertTrue(
            soloReduced[0].phase == .finish,
            "Standalone task with clean committed branch and complete checklist must promote to .finish"
        )

        // 3. WorkspaceSelectionPolicy.resolvedTaskId
        let available = ["p::parent", "p::child-a", "p::child-b"]
        try assertTrue(
            WorkspaceSelectionPolicy.resolvedTaskId(preferred: "p::parent", currentTaskId: "p::child-a", availableIds: available) == "p::parent",
            "Valid preferred taskId must win over currentTaskId"
        )
        try assertTrue(
            WorkspaceSelectionPolicy.resolvedTaskId(preferred: nil, currentTaskId: "p::child-a", availableIds: available) == "p::child-a",
            "Nil preferred must fall back to valid currentTaskId"
        )
        try assertTrue(
            WorkspaceSelectionPolicy.resolvedTaskId(preferred: "p::gone", currentTaskId: "p::child-b", availableIds: available) == "p::child-b",
            "Invalid preferred must fall back to valid currentTaskId"
        )
        try assertTrue(
            WorkspaceSelectionPolicy.resolvedTaskId(preferred: "p::gone", currentTaskId: "p::also-gone", availableIds: available) == "p::parent",
            "Invalid preferred and currentTaskId must fall back to first available"
        )
    }
}

#if canImport(Testing)
@Test func worktreeResolverDualRootSymlinkDiscoveryConfigAndBoundary() throws {
    try TrellisCoreTestRunner.testWorktreeResolverDualRootSymlinkDiscoveryConfigAndBoundary()
}

@Test func worktreeResolverSubmoduleExclusionAndMissingCommonDirFallback() throws {
    try TrellisCoreTestRunner.testWorktreeResolverSubmoduleExclusionAndMissingCommonDirFallback()
}

@Test func worktreeFamilyRealGitWorktree() throws {
    try TrellisCoreTestRunner.testWorktreeFamilyRealGitWorktree()
}

@Test func hookEventParserLinkedWorktreeAndToolClassification() throws {
    try TrellisCoreTestRunner.testHookEventParserLinkedWorktreeAndToolClassification()
}

@Test func memoryReaderAggregatesLinkedWorktreeSessions() throws {
    try TrellisCoreTestRunner.testMemoryReaderAggregatesLinkedWorktreeSessions()
}

@Test func taskHierarchyDisplayStatusAndParentChildLinks() throws {
    try TrellisCoreTestRunner.testTaskHierarchyDisplayStatusAndParentChildLinks()
}

@Test func taskActionRunnerSpecCheckAndWorkflowCheckFallbacks() throws {
    try TrellisCoreTestRunner.testTaskActionRunnerSpecCheckAndWorkflowCheckFallbacks()
}

@Test func bridgeTemplatesFindTrellisRootWithNode() throws {
    try TrellisCoreTestRunner.testBridgeTemplatesFindTrellisRootWithNode()
}

@Test func taskHierarchyOrderingSignalsWorkflowAndConcurrency() throws {
    try TrellisCoreTestRunner.testTaskHierarchyOrderingSignalsWorkflowAndConcurrency()
}

@Test func startCommitSharedBranchChecklistAndSelectionPolicy() throws {
    try TrellisCoreTestRunner.testStartCommitSharedBranchChecklistAndSelectionPolicy()
}
#endif
