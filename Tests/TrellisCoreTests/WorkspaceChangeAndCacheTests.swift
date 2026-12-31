import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertPolicy(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testWorkspaceChangeClassifierScopesAndBatchMerging() throws {
        let channelsRoot = "/tmp/fake-home/.trellis/channels"
        let projA = "/tmp/workspace/alpha"
        let projB = "/tmp/workspace/beta"

        let sessionBatch = WorkspaceChangeClassifier.classify(
            paths: ["\(projA)/.trellis/.runtime/sessions/s1.json"],
            channelsRoot: channelsRoot
        )
        try assertPolicy(sessionBatch.scope == [.runtimeSession], "Expected .runtimeSession only, got \(sessionBatch.scope)")
        try assertPolicy(sessionBatch.affectedProjectPaths == [ConfigStore.normalizePath(projA)], "Expected projA root")

        let currentTaskBatch = WorkspaceChangeClassifier.classify(
            paths: ["\(projA)/.trellis/.current-task"],
            channelsRoot: channelsRoot
        )
        try assertPolicy(currentTaskBatch.scope == [.runtimeSession], "Expected .current-task to map to .runtimeSession")

        let archiveBatch = WorkspaceChangeClassifier.classify(
            paths: [
                "\(projA)/.trellis/tasks/archive/2026-12/12-01-old/prd.md",
                "\(projA)/.trellis/tasks/archive/2026-12/12-02-dir",
            ],
            channelsRoot: channelsRoot
        )
        try assertPolicy(archiveBatch.scope == [.archivedTasks], "Expected .archivedTasks, got \(archiveBatch.scope)")

        let activeBatch = WorkspaceChangeClassifier.classify(
            paths: [
                "\(projB)/.trellis/tasks/12-31-live/task.json",
                "\(projB)/.trellis/workflows/tdd.md",
                "\(projB)/.trellis/config.yaml",
            ],
            channelsRoot: channelsRoot
        )
        try assertPolicy(activeBatch.scope == [.activeTasks], "Expected .activeTasks, got \(activeBatch.scope)")
        try assertPolicy(activeBatch.affectedProjectPaths == [ConfigStore.normalizePath(projB)], "Expected projB root")

        let specBatch = WorkspaceChangeClassifier.classify(
            paths: ["\(projA)/.trellis/spec/backend/index.md"],
            channelsRoot: channelsRoot
        )
        try assertPolicy(specBatch.scope == [.specs], "Expected .specs")

        let journalBatch = WorkspaceChangeClassifier.classify(
            paths: ["\(projA)/.trellis/workspace/dev/journal-1.md"],
            channelsRoot: channelsRoot
        )
        try assertPolicy(journalBatch.scope == [.journals], "Expected .journals")

        let channelBatch = WorkspaceChangeClassifier.classify(
            paths: ["\(channelsRoot)/team/events.jsonl"],
            channelsRoot: channelsRoot
        )
        try assertPolicy(channelBatch.scope == [.channels], "Expected .channels")
        try assertPolicy(channelBatch.affectedProjectPaths.isEmpty, "Global channel event should not attach a project root")

        let noiseBatch = WorkspaceChangeClassifier.classify(
            paths: [
                "\(projA)/.trellis/tasks/12-31-live/.DS_Store",
                "\(projA)/.trellis/tasks/12-31-live/note.tmp",
                "\(projA)/Sources/App.swift",
            ],
            channelsRoot: channelsRoot
        )
        try assertPolicy(noiseBatch.isEmpty, "Noise and non-.trellis paths should produce empty batch")

        let merged = sessionBatch.merging(specBatch).merging(activeBatch).merging(channelBatch)
        try assertPolicy(
            merged.scope == [.runtimeSession, .specs, .activeTasks, .channels],
            "Merged scope mismatch: \(merged.scope)"
        )
        try assertPolicy(
            merged.affectedProjectPaths == [ConfigStore.normalizePath(projA), ConfigStore.normalizePath(projB)],
            "Merged affected projects mismatch"
        )
    }

    public static func testWorkspaceRefreshPlanRoutingSelectedAndOtherProjects() throws {
        let projA = ConfigStore.normalizePath("/tmp/workspace/alpha")
        let projB = ConfigStore.normalizePath("/tmp/workspace/beta")

        // Channels only
        let channelPlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.channels], affectedProjectPaths: []),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(channelPlan.refreshChannels && !channelPlan.refreshProjects && !channelPlan.refreshActiveTasks, "Channel-only plan mismatch")

        // Runtime session only on selected project
        let sessionPlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.runtimeSession], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: true
        )
        try assertPolicy(sessionPlan.refreshRuntimeSessionOnly, "Expected refreshRuntimeSessionOnly")
        try assertPolicy(
            !sessionPlan.refreshProjects
                && !sessionPlan.refreshActiveTasks
                && !sessionPlan.refreshArchivedTasks
                && !sessionPlan.refreshSpecsAndGit
                && !sessionPlan.refreshChannels
                && !sessionPlan.refreshHistory
                && sessionPlan.refreshSidebarProjectPaths.isEmpty,
            "Runtime session change must skip all heavy refreshes"
        )

        // Specs only on selected project
        let specPlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.specs], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(specPlan.refreshSpecsAndGit && !specPlan.refreshActiveTasks && !specPlan.refreshArchivedTasks, "Specs-only plan mismatch")

        // Journals respect selectedTabIsHistory
        let journalClosed = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.journals], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(journalClosed.markHistoryDirty && !journalClosed.refreshHistory, "Journals with closed History tab should only mark dirty")

        let journalOpen = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.journals], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: true
        )
        try assertPolicy(journalOpen.markHistoryDirty && journalOpen.refreshHistory, "Journals with open History tab should refresh history")

        // Active tasks on selected project skip archive rescan unless .archivedTasks also set
        let activePlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.activeTasks, .runtimeSession], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(
            activePlan.refreshActiveTasks
                && activePlan.refreshSpecsAndGit
                && !activePlan.refreshArchivedTasks
                && !activePlan.refreshRuntimeSessionOnly
                && activePlan.refreshSidebarProjectPaths == [projA],
            "Active task plan mismatch: \(activePlan)"
        )

        // Archived tasks on selected project mark history dirty and refresh archive + sidebar
        let archivePlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.archivedTasks], affectedProjectPaths: [projA]),
            selectedProjectPath: projA,
            selectedTabIsHistory: true
        )
        try assertPolicy(
            archivePlan.refreshArchivedTasks
                && archivePlan.markHistoryDirty
                && archivePlan.refreshHistory
                && !archivePlan.refreshActiveTasks
                && archivePlan.refreshSidebarProjectPaths == [projA],
            "Archived task plan mismatch: \(archivePlan)"
        )

        // Non-selected project runtimeSession/specs/journals are ignored
        let otherNoise = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.runtimeSession, .specs, .journals], affectedProjectPaths: [projB]),
            selectedProjectPath: projA,
            selectedTabIsHistory: true
        )
        try assertPolicy(otherNoise.isEmpty, "Non-selected runtime/spec/journal events should be ignored")

        // Non-selected project active/archive only refreshes that sidebar project
        let otherTasks = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.activeTasks], affectedProjectPaths: [projB]),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(
            otherTasks.refreshSidebarProjectPaths == [projB]
                && !otherTasks.refreshActiveTasks
                && !otherTasks.refreshSpecsAndGit
                && !otherTasks.refreshProjects,
            "Non-selected active task change should only refresh sidebar entry"
        )

        // Discovery triggers full refresh
        let discoveryPlan = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.discovery, .channels], affectedProjectPaths: []),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(discoveryPlan.refreshProjects && discoveryPlan.refreshChannels, "Discovery plan mismatch")

        // Defensive fallback: workspace flag without project root
        let orphanWorkspace = WorkspaceChangeClassifier.planRefresh(
            batch: WorkspaceChangeBatch(scope: [.activeTasks], affectedProjectPaths: []),
            selectedProjectPath: projA,
            selectedTabIsHistory: false
        )
        try assertPolicy(orphanWorkspace.refreshProjects, "Workspace event without project root should fall back to refreshProjects")
    }

    public static func testProjectScannerArchiveCacheHitInvalidationAndEviction() throws {
        ProjectScanner.clearArchiveCache()
        defer { ProjectScanner.clearArchiveCache() }

        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("trellis-hud-archive-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let taskOneDir = tmp.appendingPathComponent(".trellis/tasks/archive/2026-12/12-01-one", isDirectory: true)
        let taskOneResearch = taskOneDir.appendingPathComponent("research", isDirectory: true)
        let taskTwoDir = tmp.appendingPathComponent(".trellis/tasks/archive/2026-12/12-02-two", isDirectory: true)
        try fm.createDirectory(at: taskOneResearch, withIntermediateDirectories: true)
        try fm.createDirectory(at: taskTwoDir, withIntermediateDirectories: true)

        let taskOneJSON = """
        {"id":"12-01-one","name":"12-01-one","title":"Task One","description":"desc","status":"completed","completedAt":"2026-12-01"}
        """
        let taskTwoJSON = """
        {"id":"12-02-two","name":"12-02-two","title":"Task Two","description":"desc","status":"completed","completedAt":"2026-12-02"}
        """
        let prdOne = taskOneDir.appendingPathComponent("prd.md")
        let researchNote = taskOneResearch.appendingPathComponent("note.md")
        try taskOneJSON.write(to: taskOneDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)
        try "# Task One\nAlpha line\n".write(to: prdOne, atomically: true, encoding: .utf8)
        try "initial research\n".write(to: researchNote, atomically: true, encoding: .utf8)
        try taskTwoJSON.write(to: taskTwoDir.appendingPathComponent("task.json"), atomically: true, encoding: .utf8)
        try "# Task Two\nBeta line\n".write(to: taskTwoDir.appendingPathComponent("prd.md"), atomically: true, encoding: .utf8)

        // Initial scan populates cache
        let first = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(first.count == 2, "Expected 2 archived tasks, got \(first.count)")
        try assertPolicy(first.first(where: { $0.record.id == "12-01-one" })?.excerpt.contains("Alpha line") == true, "Expected Alpha line excerpt")

        // Second scan hits cache and produces identical snapshots
        let second = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(second == first, "Cache hit should return identical snapshots")

        // In-place edit changing content size AND mtime invalidates entry
        try "# Task One\nUpdated longer gamma line\n".write(to: prdOne, atomically: false, encoding: .utf8)
        let bumpedDate = Date().addingTimeInterval(10)
        try fm.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: prdOne.path)
        let third = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(
            third.first(where: { $0.record.id == "12-01-one" })?.excerpt.contains("gamma line") == true,
            "Size + mtime change on prd.md should invalidate cached snapshot"
        )

        // Same-size edit with bumped mtime also invalidates entry
        let sameSizeContent = "# Task One\nUpdated longer delta line\n" // same byte length as gamma!
        try sameSizeContent.write(to: prdOne, atomically: false, encoding: .utf8)
        try fm.setAttributes([.modificationDate: bumpedDate.addingTimeInterval(10)], ofItemAtPath: prdOne.path)
        let fourth = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(
            fourth.first(where: { $0.record.id == "12-01-one" })?.excerpt.contains("delta line") == true,
            "Same-size mtime change on prd.md should invalidate cached snapshot"
        )

        // Research file change invalidates entry (updates mtime)
        let oldResearchMtime = fourth.first(where: { $0.record.id == "12-01-one" })?.mtime ?? .distantPast
        let newResearchTime = bumpedDate.addingTimeInterval(30)
        try "updated research content here\n".write(to: researchNote, atomically: false, encoding: .utf8)
        try fm.setAttributes([.modificationDate: newResearchTime], ofItemAtPath: researchNote.path)
        let fifth = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        let updatedResearchMtime = fifth.first(where: { $0.record.id == "12-01-one" })?.mtime ?? .distantPast
        try assertPolicy(updatedResearchMtime > oldResearchMtime, "research/*.md edit should invalidate archive cache")

        // Workflow configuration change invalidates workflowCacheKey
        let workflowsDir = tmp.appendingPathComponent(".trellis/workflows", isDirectory: true)
        try fm.createDirectory(at: workflowsDir, withIntermediateDirectories: true)
        try "# Custom\n".write(to: workflowsDir.appendingPathComponent("custom.md"), atomically: true, encoding: .utf8)
        try "default_workflow: custom\n".write(to: tmp.appendingPathComponent(".trellis/config.yaml"), atomically: true, encoding: .utf8)
        let sixth = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(
            sixth.allSatisfy { $0.workflowDefinition.id == "custom" },
            "Changing default_workflow should invalidate cached archived snapshots"
        )

        // Deleted task directory is evicted
        try fm.removeItem(at: taskTwoDir)
        let seventh = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(seventh.count == 1 && seventh[0].record.id == "12-01-one", "Deleted archive task should be evicted")

        // Explicit cache reset reloads cleanly
        ProjectScanner.clearArchiveCache()
        let eighth = ProjectScanner.scanArchivedTasks(projectPath: tmp.path)
        try assertPolicy(eighth == seventh, "Reload after clearArchiveCache should stay identical")
    }

    public static func testWorkspacePerProjectScopeIsolationMergingAndDottedTaskDirs() throws {
        let channelsRoot = "/tmp/fake-home/.trellis/channels"
        let projA = ConfigStore.normalizePath("/tmp/workspace/alpha")
        let projB = ConfigStore.normalizePath("/tmp/workspace/beta")

        // Dotted task folder names must classify as .activeTasks while .tmp files remain ignored.
        let dottedBatch = WorkspaceChangeClassifier.classify(
            paths: [
                "\(projA)/.trellis/tasks/12-31-v0.8-fix",
                "\(projA)/.trellis/tasks/12-31-v0.8-fix/note.tmp",
            ],
            channelsRoot: channelsRoot
        )
        try assertPolicy(
            dottedBatch.scopesByProject[projA] == [.activeTasks],
            "Dotted task directory must classify as .activeTasks, got \(dottedBatch.scopesByProject)"
        )

        // Combined batch: Project A has .activeTasks, Project B has .runtimeSession.
        let combined = WorkspaceChangeClassifier.classify(
            paths: [
                "\(projA)/.trellis/tasks/12-31-live/task.json",
                "\(projB)/.trellis/.runtime/sessions/s1.json",
            ],
            channelsRoot: channelsRoot
        )
        try assertPolicy(combined.scopesByProject[projA] == [.activeTasks], "Expected projA .activeTasks")
        try assertPolicy(combined.scopesByProject[projB] == [.runtimeSession], "Expected projB .runtimeSession")

        // When Project B is selected, only .runtimeSession runs for B and sidebar updates for A.
        let planForB = WorkspaceChangeClassifier.planRefresh(
            batch: combined,
            selectedProjectPath: projB,
            selectedTabIsHistory: false
        )
        try assertPolicy(planForB.refreshRuntimeSessionOnly, "Selected projB should get refreshRuntimeSessionOnly")
        try assertPolicy(!planForB.refreshActiveTasks && !planForB.refreshSpecsAndGit, "projA .activeTasks must not reload selected projB details")
        try assertPolicy(planForB.refreshSidebarProjectPaths == [projA], "Expected only projA sidebar refresh, got \(planForB.refreshSidebarProjectPaths)")

        // When merging a runtime-session-only plan with an active-tasks plan, heavy refresh wins.
        let runtimePlan = WorkspaceRefreshPlan(refreshRuntimeSessionOnly: true)
        let activePlan = WorkspaceRefreshPlan(refreshActiveTasks: true, refreshSpecsAndGit: true, refreshSidebarProjectPaths: [projA])
        let mergedPlan = runtimePlan.merging(activePlan)
        try assertPolicy(mergedPlan.refreshActiveTasks && mergedPlan.refreshSpecsAndGit, "Merged plan must keep active + specs refresh")
        try assertPolicy(!mergedPlan.refreshRuntimeSessionOnly, "Merged plan must clear refreshRuntimeSessionOnly when heavy refresh is present")
        try assertPolicy(mergedPlan.refreshSidebarProjectPaths == [projA], "Merged plan must union sidebar project paths")
    }
}

#if canImport(Testing)
@Test func workspaceChangeClassifierScopesAndBatchMerging() throws {
    try TrellisCoreTestRunner.testWorkspaceChangeClassifierScopesAndBatchMerging()
}

@Test func workspaceRefreshPlanRoutingSelectedAndOtherProjects() throws {
    try TrellisCoreTestRunner.testWorkspaceRefreshPlanRoutingSelectedAndOtherProjects()
}

@Test func projectScannerArchiveCacheHitInvalidationAndEviction() throws {
    try TrellisCoreTestRunner.testProjectScannerArchiveCacheHitInvalidationAndEviction()
}

@Test func workspacePerProjectScopeIsolationMergingAndDottedTaskDirs() throws {
    try TrellisCoreTestRunner.testWorkspacePerProjectScopeIsolationMergingAndDottedTaskDirs()
}
#endif
