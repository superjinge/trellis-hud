import CoreGraphics
import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertMermaid(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testMermaidRenderMachineIgnoresStaleTokensAndStrayReady() throws {
        var state = RendererState()

        let enqueue1 = MermaidRenderMachine.reduce(
            state: &state,
            event: .enqueue(key: "k1", source: "graph TD; A-->B", theme: "default")
        )
        try assertMermaid(state.phase == .bootingScript, "Expected .bootingScript, got \(state.phase)")
        try assertMermaid(enqueue1.contains(.loadScript), "Expected .loadScript effect")

        // Late ready before webView boot must be ignored.
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0)).isEmpty,
            "Ready during .bootingScript must be ignored"
        )

        let loaded = MermaidRenderMachine.reduce(state: &state, event: .scriptLoaded(html: "<html></html>"))
        try assertMermaid(state.phase == .bootingWebView, "Expected .bootingWebView, got \(state.phase)")
        try assertMermaid(loaded.contains(.openWebView(html: "<html></html>")), "Expected .openWebView")

        let ready = MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0))
        guard case .renderingJS(let token1, let key1) = state.phase, key1 == "k1" else {
            throw Failure(message: "Expected .renderingJS for k1, got \(state.phase)")
        }
        try assertMermaid(state.booted, "Expected booted = true")
        try assertMermaid(
            ready.contains(.evaluateJS(token: token1, source: "graph TD; A-->B", theme: "default")),
            "Expected .evaluateJS for token \(token1)"
        )

        // Stray ready during active render must be ignored.
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0)).isEmpty,
            "Stray ready during .renderingJS must be ignored"
        )

        // Enqueue k2 behind k1, then time out k1.
        try assertMermaid(
            MermaidRenderMachine.reduce(
                state: &state,
                event: .enqueue(key: "k2", source: "graph TD; C-->D", theme: "dark")
            ).isEmpty,
            "Second job should queue while k1 is rendering"
        )
        let timedOut = MermaidRenderMachine.reduce(state: &state, event: .timedOut(token: token1))
        try assertMermaid(timedOut.contains(.failJob(key: "k1", message: "timed out")), "k1 should fail with timeout")
        try assertMermaid(timedOut.contains(.destroyWebView), "Timeout should destroy WebView")
        try assertMermaid(state.phase == .bootingScript, "Queued k2 should trigger reboot, got \(state.phase)")

        // Reboot for k2
        _ = MermaidRenderMachine.reduce(state: &state, event: .scriptLoaded(html: "<html></html>"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0))
        guard case .renderingJS(let token2, let key2) = state.phase, key2 == "k2" else {
            throw Failure(message: "Expected .renderingJS for k2, got \(state.phase)")
        }
        try assertMermaid(token2 != token1, "Each job must get a unique monotonically increasing token")

        // Late callbacks from timed-out token1 must all be no-ops.
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .jsError(token: token1, message: "late err")).isEmpty,
            "Late jsError from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .jsEvaluateFailed(token: token1, message: "late eval")).isEmpty,
            "Late jsEvaluateFailed from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .jsSize(token: token1, size: CGSize(width: 200, height: 200))).isEmpty,
            "Late jsSize from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .settleElapsed(token: token1)).isEmpty,
            "Late settleElapsed from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .snapshotReady(token: token1)).isEmpty,
            "Late snapshotReady from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .snapshotFailed(token: token1, message: "late snap")).isEmpty,
            "Late snapshotFailed from token1 must be ignored"
        )
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .timedOut(token: token1)).isEmpty,
            "Late timedOut from token1 must be ignored"
        )

        // Happy path for k2
        let sized = MermaidRenderMachine.reduce(
            state: &state,
            event: .jsSize(token: token2, size: CGSize(width: 320, height: 180))
        )
        try assertMermaid(sized.contains(.scheduleSettle(token: token2, size: CGSize(width: 320, height: 180))), "Expected settle")

        let settled = MermaidRenderMachine.reduce(state: &state, event: .settleElapsed(token: token2))
        try assertMermaid(settled.contains(.takeSnapshot(token: token2, size: CGSize(width: 320, height: 180))), "Expected snapshot")

        // Stray ready during snapshotting must be ignored.
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0)).isEmpty,
            "Stray ready during .snapshotting must be ignored"
        )

        let resolved = MermaidRenderMachine.reduce(state: &state, event: .snapshotReady(token: token2))
        try assertMermaid(resolved.contains(.resolveJob(key: "k2", token: token2)), "Expected resolveJob for k2")
        try assertMermaid(resolved.contains(.scheduleIdleTeardown), "Idle queue should schedule teardown")
        try assertMermaid(state.phase == .warmIdle, "Expected .warmIdle after completion")

        // Stray ready during warmIdle must be ignored.
        try assertMermaid(
            MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0)).isEmpty,
            "Stray ready during .warmIdle must be ignored"
        )

        let teardown = MermaidRenderMachine.reduce(state: &state, event: .idleTeardownFired)
        try assertMermaid(teardown == [.destroyWebView], "Idle teardown should destroy webView")
        try assertMermaid(state.phase == .cold && !state.booted, "Expected cold unbooted state after teardown")
    }

    public static func testMermaidRenderMachineCancellationAndImmediateFailures() throws {
        var state = RendererState(phase: .warmIdle, booted: true)

        // Enqueue k1 (active) + k2 (queued, 2 waiters) + k3 (queued, 1 waiter)
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k1", source: "s1", theme: "default"))
        guard case .renderingJS(let token1, "k1") = state.phase else {
            throw Failure(message: "Expected k1 rendering")
        }
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k2", source: "s2", theme: "default"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k2", source: "s2", theme: "default"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k3", source: "s3", theme: "default"))

        // Cancelling one of two waiters keeps k2 queued.
        let keepK2 = MermaidRenderMachine.reduce(state: &state, event: .cancelWaiter(key: "k2", waiterId: "w1"))
        try assertMermaid(keepK2.isEmpty, "Cancelling 1 of 2 waiters must keep k2 queued")
        try assertMermaid(state.queue.map(\.key) == ["k2", "k3"], "k2 must remain in queue")

        // Cancelling the sole waiter removes k3 from queue immediately.
        let dropK3 = MermaidRenderMachine.reduce(state: &state, event: .cancelWaiter(key: "k3", waiterId: "w3"))
        try assertMermaid(dropK3 == [.failJob(key: "k3", message: "render cancelled")], "k3 must fail as cancelled")
        try assertMermaid(state.queue.map(\.key) == ["k2"], "k3 must be removed from queue")

        // Cancelling the last waiter of k2 removes k2 too.
        let dropK2 = MermaidRenderMachine.reduce(state: &state, event: .cancelWaiter(key: "k2", waiterId: "w2"))
        try assertMermaid(dropK2 == [.failJob(key: "k2", message: "render cancelled")], "k2 must fail as cancelled")
        try assertMermaid(state.queue.isEmpty, "Queue should be empty")

        // Immediate jsEvaluateFailed (e.g. webView == nil) fails immediately without waiting for timeout.
        let evalFail = MermaidRenderMachine.reduce(
            state: &state,
            event: .jsEvaluateFailed(token: token1, message: "renderer closed")
        )
        try assertMermaid(evalFail.contains(.cancelTimeout(token: token1)), "Eval fail must cancel timeout")
        try assertMermaid(evalFail.contains(.failJob(key: "k1", message: "renderer closed")), "Eval fail must surface message")
        try assertMermaid(state.phase == .warmIdle, "Expected .warmIdle after immediate eval fail")

        // Empty diagram (<24px) fails without destroying warm WebView.
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k4", source: "s4", theme: "default"))
        guard case .renderingJS(let token4, "k4") = state.phase else {
            throw Failure(message: "Expected k4 rendering")
        }
        let tiny = MermaidRenderMachine.reduce(
            state: &state,
            event: .jsSize(token: token4, size: CGSize(width: 10, height: 10))
        )
        try assertMermaid(tiny.contains(.failJob(key: "k4", message: "empty diagram")), "Tiny diagram must fail")
        try assertMermaid(!tiny.contains(.destroyWebView), "Tiny diagram should preserve warm WebView")
    }

    public static func testMermaidRenderMachineScriptMissingAndProcessTermination() throws {
        var state = RendererState()
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k1", source: "s1", theme: "default"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "k2", source: "s2", theme: "default"))
        let missing = MermaidRenderMachine.reduce(state: &state, event: .scriptMissing)
        try assertMermaid(state.phase == .cold && state.queue.isEmpty, "scriptMissing must reset to cold and clear queue")
        try assertMermaid(missing.contains(.failJob(key: "k1", message: "engine missing")), "k1 should fail engine missing")
        try assertMermaid(missing.contains(.failJob(key: "k2", message: "engine missing")), "k2 should fail engine missing")

        // Process termination during active render fails active job, destroys webView, and reboots for queued job.
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "a", source: "sa", theme: "default"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .scriptLoaded(html: "<html></html>"))
        _ = MermaidRenderMachine.reduce(state: &state, event: .webViewReady(token: 0))
        _ = MermaidRenderMachine.reduce(state: &state, event: .enqueue(key: "b", source: "sb", theme: "default"))
        let crashed = MermaidRenderMachine.reduce(state: &state, event: .processTerminated)
        try assertMermaid(crashed.contains(.destroyWebView), "Crash must destroy webView")
        try assertMermaid(
            crashed.contains(.failJob(key: "a", message: "renderer process terminated")),
            "Active job must fail on crash"
        )
        try assertMermaid(state.phase == .bootingScript && state.queue.map(\.key) == ["b"], "Queued job b must trigger reboot")
    }

    public static func testMermaidRenderMachineProcessTerminationResetsToColdAndReboots() throws {
        // Termination during .renderingJS with empty queue resets booted=false and phase=.cold so next enqueue reboots.
        var renderState = RendererState(phase: .warmIdle, booted: true)
        _ = MermaidRenderMachine.reduce(
            state: &renderState,
            event: .enqueue(key: "r1", source: "graph TD; A-->B", theme: "default")
        )
        guard case .renderingJS = renderState.phase else {
            throw Failure(message: "Expected .renderingJS for r1")
        }
        let termRender = MermaidRenderMachine.reduce(state: &renderState, event: .processTerminated)
        try assertMermaid(termRender.contains(.destroyWebView), "Termination during rendering must destroy WebView")
        try assertMermaid(
            termRender.contains(.failJob(key: "r1", message: "renderer process terminated")),
            "Active render job must fail on process termination"
        )
        try assertMermaid(!renderState.booted && renderState.phase == .cold, "Termination during rendering must reset to cold unbooted state")

        let reboot1 = MermaidRenderMachine.reduce(
            state: &renderState,
            event: .enqueue(key: "r2", source: "graph TD; B-->C", theme: "default")
        )
        try assertMermaid(renderState.phase == .bootingScript && reboot1.contains(.loadScript), "Next enqueue after termination must reboot")

        // Termination during .snapshotting with empty queue also resets booted=false and phase=.cold and allows clean reboot.
        var snapState = RendererState(phase: .warmIdle, booted: true)
        _ = MermaidRenderMachine.reduce(
            state: &snapState,
            event: .enqueue(key: "s1", source: "graph TD; X-->Y", theme: "default")
        )
        guard case .renderingJS(let snapToken, "s1") = snapState.phase else {
            throw Failure(message: "Expected .renderingJS for s1")
        }
        _ = MermaidRenderMachine.reduce(state: &snapState, event: .jsSize(token: snapToken, size: CGSize(width: 200, height: 120)))
        _ = MermaidRenderMachine.reduce(state: &snapState, event: .settleElapsed(token: snapToken))
        guard case .snapshotting = snapState.phase else {
            throw Failure(message: "Expected .snapshotting for s1")
        }
        let termSnap = MermaidRenderMachine.reduce(state: &snapState, event: .processTerminated)
        try assertMermaid(termSnap.contains(.destroyWebView), "Termination during snapshotting must destroy WebView")
        try assertMermaid(
            termSnap.contains(.failJob(key: "s1", message: "renderer process terminated")),
            "Active snapshot job must fail on process termination"
        )
        try assertMermaid(!snapState.booted && snapState.phase == .cold, "Termination during snapshotting must reset to cold unbooted state")

        let reboot2 = MermaidRenderMachine.reduce(
            state: &snapState,
            event: .enqueue(key: "s2", source: "graph TD; Y-->Z", theme: "default")
        )
        try assertMermaid(snapState.phase == .bootingScript && reboot2.contains(.loadScript), "Next enqueue after snapshot termination must reboot")
    }
}

#if canImport(Testing)
@Test func mermaidRenderMachineIgnoresStaleTokensAndStrayReady() throws {
    try TrellisCoreTestRunner.testMermaidRenderMachineIgnoresStaleTokensAndStrayReady()
}

@Test func mermaidRenderMachineCancellationAndImmediateFailures() throws {
    try TrellisCoreTestRunner.testMermaidRenderMachineCancellationAndImmediateFailures()
}

@Test func mermaidRenderMachineScriptMissingAndProcessTermination() throws {
    try TrellisCoreTestRunner.testMermaidRenderMachineScriptMissingAndProcessTermination()
}

@Test func mermaidRenderMachineProcessTerminationResetsToColdAndReboots() throws {
    try TrellisCoreTestRunner.testMermaidRenderMachineProcessTerminationResetsToColdAndReboots()
}
#endif
