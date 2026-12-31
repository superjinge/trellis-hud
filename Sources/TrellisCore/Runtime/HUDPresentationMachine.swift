import Foundation

/// Mutually exclusive overlay surfaces hosted inside the expanded HUD workbench.
public enum HUDOverlay: Sendable, Equatable {
    case settings
    case upgrade
    case systemModal(depth: Int)
}

/// Complete pure presentation state for the floating HUD panel and its overlays.
public struct PresentationState: Sendable, Equatable {
    public var isExpanded: Bool
    public var isHovered: Bool
    public var activeOverlay: HUDOverlay?
    /// Preserves `.settings` or `.upgrade` while a system modal (`NSOpenPanel`) is open above it.
    public var suspendedPopover: HUDOverlay?
    public var presentationMode: PresentationMode
    public var animationGeneration: Int
    public var activeAnimationGeneration: Int?
    public var isLiveResizing: Bool
    public var hoverExpandPending: Bool

    public init(
        isExpanded: Bool = false,
        isHovered: Bool = false,
        activeOverlay: HUDOverlay? = nil,
        suspendedPopover: HUDOverlay? = nil,
        presentationMode: PresentationMode = .notch,
        animationGeneration: Int = 0,
        activeAnimationGeneration: Int? = nil,
        isLiveResizing: Bool = false,
        hoverExpandPending: Bool = false
    ) {
        self.isExpanded = isExpanded
        self.isHovered = isHovered
        self.activeOverlay = activeOverlay
        self.suspendedPopover = suspendedPopover
        self.presentationMode = presentationMode
        self.animationGeneration = animationGeneration
        self.activeAnimationGeneration = activeAnimationGeneration
        self.isLiveResizing = isLiveResizing
        self.hoverExpandPending = hoverExpandPending
    }

    public var isSettingsOpen: Bool {
        activeOverlay == .settings || suspendedPopover == .settings
    }

    public var isUpgradePopoverOpen: Bool {
        activeOverlay == .upgrade || suspendedPopover == .upgrade
    }

    public var isModalOpen: Bool {
        if case .systemModal(let depth) = activeOverlay {
            return depth > 0
        }
        return false
    }

    public var isProgrammaticFrameUpdate: Bool {
        activeAnimationGeneration != nil
    }
}

public enum PresentationEvent: Sendable, Equatable {
    case hoverChanged(Bool)
    case hoverDelayElapsed
    case expandRequested
    case collapseRequested
    case toggleExpanded
    case setOverlay(HUDOverlay?)
    case openSystemModal
    case closeSystemModal
    case escapePressed(inTextField: Bool)
    case outsideClick
    case presentationModeChanged(PresentationMode)
    case beginAnimation
    case animationCompleted(generation: Int)
    case liveResizeChanged(Bool)
}

public enum PresentationEffect: Sendable, Equatable {
    case scheduleHoverExpand
    case cancelHoverExpand
    case updatePanelFrame(animated: Bool, generation: Int)
    case updateKeyFocus(Bool)
    case cancelActiveGesture
    case setModalSuppressed(Bool)
    case refreshSettingsStatus
}

/// Pure, Foundation-only reducer governing HUD expansion, mutually exclusive overlays,
/// modal reference counting, hover delays, Escape routing, and frame animation generations.
public enum HUDPresentationMachine: Sendable {
    public static func reduce(
        state: inout PresentationState,
        event: PresentationEvent
    ) -> [PresentationEffect] {
        switch event {
        case .hoverChanged(let hovering):
            if hovering {
                guard state.presentationMode == .notch, !state.isExpanded else {
                    return []
                }
                state.isHovered = true
                state.hoverExpandPending = true
                return [.scheduleHoverExpand]
            } else {
                state.isHovered = false
                if state.hoverExpandPending {
                    state.hoverExpandPending = false
                    return [.cancelHoverExpand]
                }
                return []
            }

        case .hoverDelayElapsed:
            guard state.hoverExpandPending,
                  state.isHovered,
                  state.presentationMode == .notch,
                  !state.isExpanded else {
                return []
            }
            state.isExpanded = true
            state.isHovered = false
            state.hoverExpandPending = false
            let gen = nextAnimationGeneration(state: &state)
            return [
                .cancelActiveGesture,
                .updateKeyFocus(true),
                .updatePanelFrame(animated: true, generation: gen),
            ]

        case .expandRequested:
            if state.isExpanded {
                let hadPending = state.hoverExpandPending
                state.isHovered = false
                state.hoverExpandPending = false
                return hadPending ? [.cancelHoverExpand] : []
            }
            state.isExpanded = true
            state.isHovered = false
            state.hoverExpandPending = false
            let gen = nextAnimationGeneration(state: &state)
            return [
                .cancelHoverExpand,
                .cancelActiveGesture,
                .updateKeyFocus(true),
                .updatePanelFrame(animated: true, generation: gen),
            ]

        case .collapseRequested:
            let hasDismissableOverlay = state.activeOverlay != nil && !state.isModalOpen
            guard state.isExpanded
                || hasDismissableOverlay
                || state.suspendedPopover != nil
                || state.isHovered
                || state.hoverExpandPending
                || state.isLiveResizing else {
                return []
            }
            state.isExpanded = false
            state.isHovered = false
            state.hoverExpandPending = false
            state.isLiveResizing = false
            state.suspendedPopover = nil
            if !state.isModalOpen {
                state.activeOverlay = nil
            }
            let gen = nextAnimationGeneration(state: &state)
            return [
                .cancelHoverExpand,
                .cancelActiveGesture,
                .updateKeyFocus(false),
                .updatePanelFrame(animated: true, generation: gen),
            ]

        case .toggleExpanded:
            return reduce(state: &state, event: state.isExpanded ? .collapseRequested : .expandRequested)

        case .setOverlay(let overlay):
            if case .systemModal = state.activeOverlay {
                return []
            }
            guard let overlay else {
                state.activeOverlay = nil
                return []
            }
            switch overlay {
            case .settings:
                guard state.isExpanded else { return [] }
                let wasSettings = state.activeOverlay == .settings
                state.activeOverlay = .settings
                return wasSettings ? [] : [.refreshSettingsStatus]

            case .upgrade:
                guard state.isExpanded else { return [] }
                state.activeOverlay = .upgrade
                return []

            case .systemModal(let requestedDepth):
                guard requestedDepth > 0 else { return [] }
                return reduce(state: &state, event: .openSystemModal)
            }

        case .openSystemModal:
            if case .systemModal(let depth) = state.activeOverlay {
                state.activeOverlay = .systemModal(depth: depth + 1)
                return []
            }
            if state.activeOverlay == .settings || state.activeOverlay == .upgrade {
                state.suspendedPopover = state.activeOverlay
            }
            state.activeOverlay = .systemModal(depth: 1)
            return [.setModalSuppressed(true)]

        case .closeSystemModal:
            guard case .systemModal(let depth) = state.activeOverlay else {
                return []
            }
            if depth > 1 {
                state.activeOverlay = .systemModal(depth: depth - 1)
                return []
            }
            state.activeOverlay = state.isExpanded ? state.suspendedPopover : nil
            state.suspendedPopover = nil
            return [.setModalSuppressed(false)]

        case .escapePressed(let inTextField):
            if inTextField || state.isModalOpen {
                return []
            }
            if state.activeOverlay == .settings || state.activeOverlay == .upgrade {
                state.activeOverlay = nil
                return []
            }
            if state.isExpanded {
                return reduce(state: &state, event: .collapseRequested)
            }
            return []

        case .outsideClick:
            guard state.isExpanded, state.activeOverlay == nil, !state.isLiveResizing else {
                return []
            }
            return reduce(state: &state, event: .collapseRequested)

        case .presentationModeChanged(let mode):
            state.presentationMode = mode
            state.isHovered = false
            state.hoverExpandPending = false
            state.isLiveResizing = false
            let gen = nextAnimationGeneration(state: &state)
            return [
                .cancelHoverExpand,
                .cancelActiveGesture,
                .updatePanelFrame(animated: true, generation: gen),
            ]

        case .beginAnimation:
            let gen = nextAnimationGeneration(state: &state)
            return [.updatePanelFrame(animated: true, generation: gen)]

        case .animationCompleted(let generation):
            if state.activeAnimationGeneration == generation {
                state.activeAnimationGeneration = nil
            }
            return []

        case .liveResizeChanged(let resizing):
            state.isLiveResizing = resizing
            return []
        }
    }

    private static func nextAnimationGeneration(state: inout PresentationState) -> Int {
        state.animationGeneration += 1
        let gen = state.animationGeneration
        state.activeAnimationGeneration = gen
        return gen
    }
}
