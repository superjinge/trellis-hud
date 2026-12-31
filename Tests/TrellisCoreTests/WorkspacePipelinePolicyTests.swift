import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertPipe(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testDocumentLoaderStateTransitionsAndStaleRejection() throws {
        var loader = DocumentLoaderState()

        // Nil taskDir never sticks loading
        let nilGen = loader.beginLoad(path: "prd.md", taskDir: nil, silentIfSamePath: false)
        try assertPipe(nilGen == nil && !loader.isLoading && loader.phase == .idle, "Nil taskDir must settle to .idle")
        try assertPipe(loader.selectedPath == "prd.md", "Selected path should be preserved")

        // A -> B -> A race rejects stale completions
        guard let genA1 = loader.beginLoad(path: "prd.md", taskDir: "/repo/task-a", silentIfSamePath: false) else {
            throw Failure(message: "Expected genA1")
        }
        try assertPipe(loader.isLoading, "Should be loading genA1")
        guard let genB = loader.beginLoad(path: "design.md", taskDir: "/repo/task-b", silentIfSamePath: false) else {
            throw Failure(message: "Expected genB")
        }
        guard let genA2 = loader.beginLoad(path: "prd.md", taskDir: "/repo/task-a", silentIfSamePath: false) else {
            throw Failure(message: "Expected genA2")
        }
        try assertPipe(!loader.completeLoad(generation: genA1, path: "prd.md", taskDir: "/repo/task-a", content: "stale-A1"), "Stale genA1 must be rejected")
        try assertPipe(!loader.completeLoad(generation: genB, path: "design.md", taskDir: "/repo/task-b", content: "stale-B"), "Stale genB must be rejected")
        try assertPipe(loader.completeLoad(generation: genA2, path: "prd.md", taskDir: "/repo/task-a", content: "fresh-A2"), "Active genA2 must be accepted")
        try assertPipe(loader.content == "fresh-A2" && !loader.isLoading && !loader.isMissing, "Loaded content must match fresh-A2")

        // Silent reload preserves existing .loaded phase
        guard let genSilent = loader.beginLoad(path: "prd.md", taskDir: "/repo/task-a", silentIfSamePath: true) else {
            throw Failure(message: "Expected genSilent")
        }
        try assertPipe(!loader.isLoading && loader.content == "fresh-A2", "Silent reload must preserve loaded content without spinner")

        // Empty string is .loaded, nil is .missing
        try assertPipe(loader.completeLoad(generation: genSilent, path: "prd.md", taskDir: "/repo/task-a", content: ""), "Empty content completes load")
        try assertPipe(!loader.isMissing && loader.content == "", "Empty string must be .loaded, not .missing")

        guard let genMissing = loader.beginLoad(path: "absent.md", taskDir: "/repo/task-a", silentIfSamePath: false) else {
            throw Failure(message: "Expected genMissing")
        }
        try assertPipe(loader.completeLoad(generation: genMissing, path: "absent.md", taskDir: "/repo/task-a", content: nil), "Missing load completes")
        try assertPipe(loader.isMissing && loader.content == "", "nil content must produce .missing")
        try assertPipe(loader.lastLoadedTaskDir == "/repo/task-a", "lastLoadedTaskDir tracks taskDir for .missing")

        // reset() invalidates in-flight load
        guard let genBeforeReset = loader.beginLoad(path: "prd.md", taskDir: "/repo/task-a", silentIfSamePath: false) else {
            throw Failure(message: "Expected genBeforeReset")
        }
        loader.reset()
        try assertPipe(loader.phase == .idle && loader.selectedPath == nil && !loader.isLoading, "reset() returns to .idle")
        try assertPipe(!loader.completeLoad(generation: genBeforeReset, path: "prd.md", taskDir: "/repo/task-a", content: "late"), "Completion after reset must be rejected")

        // setLoadingOverride(true) keeps activeGeneration aligned with phase
        loader.selectedPath = "override.md"
        loader.setLoadingOverride(true)
        try assertPipe(loader.isLoading && loader.activeGeneration == loader.nextGeneration, "setLoadingOverride(true) must align activeGeneration with phase")
        try assertPipe(loader.completeLoad(generation: loader.nextGeneration, path: "override.md", taskDir: "", content: "ok"), "Completion matching override generation must succeed")
    }

    public static func testPendingIncrementalRefreshAndCancellationMatrix() throws {
        var pending = PendingIncrementalRefresh()
        pending.enqueue(WorkspaceRefreshPlan(refreshActiveTasks: true, refreshSidebarProjectPaths: ["/repo/a"]))
        pending.enqueue(WorkspaceRefreshPlan(refreshArchivedTasks: true, refreshSpecsAndGit: true, markHistoryDirty: true, refreshHistory: true, refreshSidebarProjectPaths: ["/repo/b"]))

        try assertPipe(pending.plan.refreshActiveTasks, "Merged plan must keep refreshActiveTasks")
        try assertPipe(pending.plan.refreshArchivedTasks, "Merged plan must keep refreshArchivedTasks")
        try assertPipe(pending.plan.refreshSpecsAndGit, "Merged plan must keep refreshSpecsAndGit")
        try assertPipe(pending.plan.markHistoryDirty && pending.plan.refreshHistory, "Merged plan must keep history flags")
        try assertPipe(pending.plan.refreshSidebarProjectPaths == ["/repo/a", "/repo/b"], "Merged plan must union sidebar paths")

        let selectedTaken = pending.takeSelectedProjectPlan()
        try assertPipe(selectedTaken?.refreshActiveTasks == true && selectedTaken?.refreshArchivedTasks == true, "takeSelectedProjectPlan returns accumulated flags")
        try assertPipe(pending.takeSelectedProjectPlan() == nil, "Second takeSelectedProjectPlan is nil")
        try assertPipe(pending.plan.refreshSidebarProjectPaths == ["/repo/a", "/repo/b"], "takeSelectedProjectPlan must preserve sidebar paths")

        let sidebars = pending.takeSidebarPaths()
        try assertPipe(sidebars == ["/repo/a", "/repo/b"] && pending.isEmpty, "takeSidebarPaths drains sidebar queue")

        let detailsCancel = RefreshCancellationSet.tasksToCancel(for: .projectDetails)
        try assertPipe(detailsCancel.contains(.refreshAll), "projectDetails must cancel refreshAll")

        let incCancel = RefreshCancellationSet.tasksToCancel(for: .incremental(WorkspaceRefreshPlan(refreshActiveTasks: true)))
        try assertPipe(incCancel.contains(.refreshAll) && incCancel.contains(.incremental) && incCancel.contains(.runtimeSession) && incCancel.contains(.git), "incremental active must cancel refreshAll, incremental, runtimeSession, and git")

        let selectCancel = RefreshCancellationSet.tasksToCancel(for: .selectProject)
        let allSlots: RefreshCancellationSet = [.refreshAll, .projectDetail, .incremental, .runtimeSession, .git, .sidebar, .document]
        try assertPipe(selectCancel == allSlots, "selectProject must cancel ALL tasks including .document")
    }

    public static func testProjectScopedMutationMutualExclusion() throws {
        var mutations = ProjectScopedMutationState()
        guard let archiveGen = mutations.begin(.taskAction(.archive, projectPath: "/repo/a/", taskId: "task-1")) else {
            throw Failure(message: "Expected archive mutation to acquire lock")
        }
        try assertPipe(mutations.begin(.singleUpgrade(.safeCreateNew, projectPath: "/repo/a")) == nil, "Upgrade must be blocked while archive is running")
        try assertPipe(mutations.begin(.batchUpgrade(projectPaths: ["/repo/a", "/repo/b"])) == nil, "Batch upgrade must be blocked while archive is running")
        try assertPipe(mutations.begin(.specCheck(projectPath: "/repo/a")) == nil, "Spec check must be blocked while archive is running")
        try assertPipe(mutations.begin(.workflowCheck(projectPath: "/repo/a")) == nil, "Workflow check must be blocked while archive is running")
        try assertPipe(!mutations.finish(generation: archiveGen + 99), "Mismatched generation must not release lock")
        try assertPipe(!mutations.isIdle, "Lock remains held after mismatched finish")
        try assertPipe(mutations.finish(generation: archiveGen) && mutations.isIdle, "Matching generation releases lock")

        guard let upgradeGen = mutations.begin(.singleUpgrade(.safeSkip, projectPath: "/repo/b")) else {
            throw Failure(message: "Expected upgrade to acquire lock after archive finishes")
        }
        mutations.cancel()
        try assertPipe(mutations.isIdle, "cancel() resets to .idle")
        guard let newGen = mutations.begin(.specCheck(projectPath: "/repo/b")) else {
            throw Failure(message: "Expected specCheck after cancel")
        }
        try assertPipe(!mutations.finish(generation: upgradeGen), "Cancelled mutation cannot release newer lock")
        try assertPipe(mutations.finish(generation: newGen) && mutations.isIdle, "Current specCheck releases lock")
    }

    public static func testToastQueueErrorPriorityAndCollapsedDeferral() throws {
        var queue = ToastQueueState(isDisplayVisible: false)
        let info1 = ToastEntry(message: "Saved", isError: false)
        try assertPipe(queue.enqueue(info1), "First info toast becomes current")
        try assertPipe(queue.dismissDurationSeconds == nil, "Timer must not run while HUD is collapsed")

        try assertPipe(queue.setDisplayVisible(true), "Expanding with active toast notifies timer reschedule")
        try assertPipe(queue.dismissDurationSeconds == 2.2, "Info toast uses 2.2s timer when visible")

        let err1 = ToastEntry(message: "Archive failed", isError: true)
        try assertPipe(queue.enqueue(err1) && queue.current == err1, "Error toast immediately replaces info toast")
        try assertPipe(queue.dismissDurationSeconds == 4.5, "Error toast uses 4.5s timer when visible")

        let info2 = ToastEntry(message: "Refreshed", isError: false)
        try assertPipe(!queue.enqueue(info2), "Info toast must NOT clobber active error toast")
        try assertPipe(queue.current == err1 && queue.pendingInfo == info2, "Info toast queued in pendingInfo")

        try assertPipe(queue.dismissCurrent(id: UUID()) == nil && queue.current == err1, "Mismatched id must not dismiss error")
        let promoted = queue.dismissCurrent(id: err1.id)
        try assertPipe(promoted == info2 && queue.current == info2 && queue.pendingInfo == nil, "Dismissing error promotes pending info toast")
        try assertPipe(queue.dismissDurationSeconds == 2.2, "Promoted info toast gets 2.2s duration")

        try assertPipe(queue.setDisplayVisible(false) && queue.dismissDurationSeconds == nil, "Collapsing stops active toast timer")
    }
}

#if canImport(Testing)
@Test func documentLoaderStateTransitionsAndStaleRejection() throws {
    try TrellisCoreTestRunner.testDocumentLoaderStateTransitionsAndStaleRejection()
}

@Test func pendingIncrementalRefreshAndCancellationMatrix() throws {
    try TrellisCoreTestRunner.testPendingIncrementalRefreshAndCancellationMatrix()
}

@Test func projectScopedMutationMutualExclusion() throws {
    try TrellisCoreTestRunner.testProjectScopedMutationMutualExclusion()
}

@Test func toastQueueErrorPriorityAndCollapsedDeferral() throws {
    try TrellisCoreTestRunner.testToastQueueErrorPriorityAndCollapsedDeferral()
}
#endif
