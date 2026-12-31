import CoreGraphics
import Foundation

/// A queued Mermaid diagram rendering request.
public struct MermaidRenderJob: Sendable, Equatable {
    public let key: String
    public let source: String
    public let theme: String

    public init(key: String, source: String, theme: String) {
        self.key = key
        self.source = source
        self.theme = theme
    }
}

/// Explicit lifecycle phase for the offscreen `WKWebView` Mermaid renderer.
public enum RendererPhase: Sendable, Equatable {
    case cold
    case bootingScript
    case bootingWebView
    case warmIdle
    case renderingJS(token: Int, key: String)
    case settling(token: Int, key: String, size: CGSize)
    case snapshotting(token: Int, key: String, size: CGSize)

    public var activeToken: Int? {
        switch self {
        case .renderingJS(let token, _),
             .settling(let token, _, _),
             .snapshotting(let token, _, _):
            return token
        case .cold, .bootingScript, .bootingWebView, .warmIdle:
            return nil
        }
    }

    public var activeKey: String? {
        switch self {
        case .renderingJS(_, let key),
             .settling(_, let key, _),
             .snapshotting(_, let key, _):
            return key
        case .cold, .bootingScript, .bootingWebView, .warmIdle:
            return nil
        }
    }
}

/// Pure, Foundation-only state snapshot of the offscreen Mermaid render queue and lifecycle.
public struct RendererState: Sendable, Equatable {
    public var phase: RendererPhase
    public var nextToken: Int
    public var bootToken: Int
    public var queue: [MermaidRenderJob]
    public var waiterCounts: [String: Int]
    public var booted: Bool

    public init(
        phase: RendererPhase = .cold,
        nextToken: Int = 1,
        bootToken: Int = 0,
        queue: [MermaidRenderJob] = [],
        waiterCounts: [String: Int] = [:],
        booted: Bool = false
    ) {
        self.phase = phase
        self.nextToken = nextToken
        self.bootToken = bootToken
        self.queue = queue
        self.waiterCounts = waiterCounts
        self.booted = booted
    }

    mutating func allocateToken() -> Int {
        let token = nextToken
        nextToken += 1
        return token
    }
}

/// Every external input and async callback accepted by `MermaidRenderMachine`.
/// Async callbacks carry the `token` allocated when the corresponding step started;
/// mismatched tokens are silently ignored so late callbacks never corrupt newer jobs.
public enum RendererEvent: Sendable, Equatable {
    case enqueue(key: String, source: String, theme: String)
    case cancelWaiter(key: String, waiterId: String)
    case scriptLoaded(html: String)
    case scriptMissing
    case webViewReady(token: Int)
    case jsSize(token: Int, size: CGSize)
    case jsError(token: Int, message: String)
    case jsEvaluateFailed(token: Int, message: String)
    case settleElapsed(token: Int)
    case snapshotReady(token: Int)
    case snapshotFailed(token: Int, message: String)
    case timedOut(token: Int)
    case processTerminated
    case idleTeardownFired
}

/// Side effects emitted by `MermaidRenderMachine.reduce(state:event:)` for the `WKWebView` adapter to execute.
public enum RendererEffect: Sendable, Equatable {
    case loadScript
    case openWebView(html: String)
    case evaluateJS(token: Int, source: String, theme: String)
    case scheduleSettle(token: Int, size: CGSize)
    case takeSnapshot(token: Int, size: CGSize)
    case armTimeout(token: Int, phase: RendererPhase)
    case cancelTimeout(token: Int)
    case scheduleIdleTeardown
    case destroyWebView
    case resolveJob(key: String, token: Int)
    case failJob(key: String, message: String)
}

/// Pure, side-effect-free reducer governing the offscreen Mermaid `WKWebView` lifecycle.
public enum MermaidRenderMachine: Sendable {
    public static let minimumDimensionPoints: CGFloat = 24

    public static func reduce(state: inout RendererState, event: RendererEvent) -> [RendererEffect] {
        switch event {
        case .enqueue(let key, let source, let theme):
            state.waiterCounts[key, default: 0] += 1
            if state.phase.activeKey == key || state.queue.contains(where: { $0.key == key }) {
                return []
            }
            state.queue.append(MermaidRenderJob(key: key, source: source, theme: theme))
            return pump(state: &state, scheduleIdleWhenEmpty: false)

        case .cancelWaiter(let key, _):
            guard let count = state.waiterCounts[key], count > 0 else {
                return []
            }
            if count > 1 {
                state.waiterCounts[key] = count - 1
                return []
            }
            state.waiterCounts.removeValue(forKey: key)

            if let queuedIndex = state.queue.firstIndex(where: { $0.key == key }) {
                state.queue.remove(at: queuedIndex)
                return [.failJob(key: key, message: "render cancelled")]
            }

            if let token = state.phase.activeToken, state.phase.activeKey == key {
                state.phase = .warmIdle
                return [.cancelTimeout(token: token), .failJob(key: key, message: "render cancelled")]
                    + pump(state: &state, scheduleIdleWhenEmpty: true)
            }
            return []

        case .scriptLoaded(let html):
            guard state.phase == .bootingScript else { return [] }
            let previousBootToken = state.bootToken
            let nextBootToken = state.allocateToken()
            state.bootToken = nextBootToken
            state.phase = .bootingWebView
            return [
                .cancelTimeout(token: previousBootToken),
                .openWebView(html: html),
                .armTimeout(token: nextBootToken, phase: .bootingWebView),
            ]

        case .scriptMissing:
            guard state.phase == .bootingScript else { return [] }
            return failBoot(state: &state, message: "engine missing")

        case .webViewReady(let token):
            // Stray "ready" messages are only valid while actively booting the WebView.
            guard state.phase == .bootingWebView, (token == 0 || token == state.bootToken) else {
                return []
            }
            let finishedBootToken = state.bootToken
            state.booted = true
            state.phase = .warmIdle
            return [.cancelTimeout(token: finishedBootToken)]
                + pump(state: &state, scheduleIdleWhenEmpty: true)

        case .jsSize(let token, let size):
            guard case .renderingJS(let activeToken, let key) = state.phase, token == activeToken else {
                return []
            }
            guard size.width >= minimumDimensionPoints, size.height >= minimumDimensionPoints else {
                return failActiveJob(
                    state: &state,
                    token: token,
                    key: key,
                    message: "empty diagram",
                    invalidateWebView: false
                )
            }
            state.phase = .settling(token: token, key: key, size: size)
            return [.cancelTimeout(token: token), .scheduleSettle(token: token, size: size)]

        case .jsError(let token, let message):
            let clean = normalizedMessage(message, fallback: "render failed")
            if case .renderingJS(let activeToken, let key) = state.phase, token == activeToken {
                return failActiveJob(
                    state: &state,
                    token: token,
                    key: key,
                    message: clean,
                    invalidateWebView: false
                )
            }
            if state.phase == .bootingWebView, (token == 0 || token == state.bootToken) {
                return failBoot(state: &state, message: clean)
            }
            return []

        case .jsEvaluateFailed(let token, let message):
            guard case .renderingJS(let activeToken, let key) = state.phase, token == activeToken else {
                return []
            }
            let clean = normalizedMessage(message, fallback: "render failed")
            return failActiveJob(
                state: &state,
                token: token,
                key: key,
                message: clean,
                invalidateWebView: false
            )

        case .settleElapsed(let token):
            guard case .settling(let activeToken, let key, let size) = state.phase, token == activeToken else {
                return []
            }
            let nextPhase: RendererPhase = .snapshotting(token: token, key: key, size: size)
            state.phase = nextPhase
            return [.takeSnapshot(token: token, size: size), .armTimeout(token: token, phase: nextPhase)]

        case .snapshotReady(let token):
            guard case .snapshotting(let activeToken, let key, _) = state.phase, token == activeToken else {
                return []
            }
            state.waiterCounts.removeValue(forKey: key)
            state.phase = .warmIdle
            return [.cancelTimeout(token: token), .resolveJob(key: key, token: token)]
                + pump(state: &state, scheduleIdleWhenEmpty: true)

        case .snapshotFailed(let token, let message):
            guard case .snapshotting(let activeToken, let key, _) = state.phase, token == activeToken else {
                return []
            }
            let clean = normalizedMessage(message, fallback: "snapshot failed")
            return failActiveJob(
                state: &state,
                token: token,
                key: key,
                message: clean,
                invalidateWebView: false
            )

        case .timedOut(let token):
            if state.phase == .bootingScript || state.phase == .bootingWebView {
                guard token == state.bootToken else { return [] }
                return failBoot(state: &state, message: "timed out")
            }
            if let activeToken = state.phase.activeToken,
               let activeKey = state.phase.activeKey,
               token == activeToken {
                return failActiveJob(
                    state: &state,
                    token: token,
                    key: activeKey,
                    message: "timed out",
                    invalidateWebView: true
                )
            }
            return []

        case .processTerminated:
            switch state.phase {
            case .cold:
                return []
            case .bootingScript, .bootingWebView:
                return failBoot(state: &state, message: "renderer process terminated")
            case .warmIdle:
                state.booted = false
                state.phase = .cold
                return [.destroyWebView]
            case .renderingJS(let token, let key),
                 .settling(let token, let key, _),
                 .snapshotting(let token, let key, _):
                return failActiveJob(
                    state: &state,
                    token: token,
                    key: key,
                    message: "renderer process terminated",
                    invalidateWebView: true
                )
            }

        case .idleTeardownFired:
            guard state.phase == .warmIdle, state.queue.isEmpty else {
                return []
            }
            state.booted = false
            state.phase = .cold
            return [.destroyWebView]
        }
    }

    // MARK: - Private Helpers

    private static func pump(state: inout RendererState, scheduleIdleWhenEmpty: Bool) -> [RendererEffect] {
        guard !state.queue.isEmpty else {
            return (scheduleIdleWhenEmpty && state.phase == .warmIdle) ? [.scheduleIdleTeardown] : []
        }

        switch state.phase {
        case .cold:
            let bootToken = state.allocateToken()
            state.bootToken = bootToken
            state.phase = .bootingScript
            return [.loadScript, .armTimeout(token: bootToken, phase: .bootingScript)]
        case .warmIdle:
            let job = state.queue.removeFirst()
            let token = state.allocateToken()
            let nextPhase: RendererPhase = .renderingJS(token: token, key: job.key)
            state.phase = nextPhase
            return [
                .evaluateJS(token: token, source: job.source, theme: job.theme),
                .armTimeout(token: token, phase: nextPhase),
            ]
        case .bootingScript, .bootingWebView, .renderingJS, .settling, .snapshotting:
            return []
        }
    }

    private static func failBoot(state: inout RendererState, message: String) -> [RendererEffect] {
        let expiredBootToken = state.bootToken
        let pendingJobs = state.queue
        let waiterKeys = Array(state.waiterCounts.keys)
        state.queue.removeAll()
        state.waiterCounts.removeAll()
        state.booted = false
        state.phase = .cold

        var effects: [RendererEffect] = [
            .cancelTimeout(token: expiredBootToken),
            .destroyWebView,
        ]
        var emittedKeys = Set<String>()
        for job in pendingJobs where emittedKeys.insert(job.key).inserted {
            effects.append(.failJob(key: job.key, message: message))
        }
        for key in waiterKeys where emittedKeys.insert(key).inserted {
            effects.append(.failJob(key: key, message: message))
        }
        return effects
    }

    private static func failActiveJob(
        state: inout RendererState,
        token: Int,
        key: String,
        message: String,
        invalidateWebView: Bool
    ) -> [RendererEffect] {
        state.waiterCounts.removeValue(forKey: key)
        var effects: [RendererEffect] = [
            .cancelTimeout(token: token),
            .failJob(key: key, message: message),
        ]
        if invalidateWebView {
            state.booted = false
            state.phase = .cold
            effects.append(.destroyWebView)
            if !state.queue.isEmpty {
                effects.append(contentsOf: pump(state: &state, scheduleIdleWhenEmpty: false))
            }
        } else {
            state.phase = .warmIdle
            effects.append(contentsOf: pump(state: &state, scheduleIdleWhenEmpty: true))
        }
        return effects
    }

    private static func normalizedMessage(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}
