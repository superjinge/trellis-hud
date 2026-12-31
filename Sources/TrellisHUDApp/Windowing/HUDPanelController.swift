import AppKit
import Observation
import SwiftUI
import TrellisCore

/// Borderless, non-activating floating `NSPanel` that never steals focus while collapsed,
/// and smoothly becomes key & resizable when expanded so buttons, menus, and text fields respond on click #1.
public final class HUDPanel: NSPanel {
    public var allowKeyFocus: Bool = false

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .none
    }
}

/// Custom `NSHostingView` that:
/// 1. Accepts first mouse click immediately (`acceptsFirstMouse -> true`) so SwiftUI buttons/tabs never drop click #1.
/// 2. Keeps its CoreAnimation layer strictly transparent (no rectangular backdrop/shadow artifacts).
/// 3. Handles collapsed Edge Pill dragging directly in AppKit screen coordinates (`NSEvent.mouseLocation`)
///    to completely eliminate SwiftUI `DragGesture` coordinate-feedback ghosting.
/// 4. Provides generous 7pt borderless edge & corner resize grab zones when the Workbench is expanded,
///    with crisp resize cursor feedback and live clamped frame resizing.
public final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    public var isEdgePillDraggable: (() -> Bool)?
    public var onEdgePillTapped: (() -> Void)?
    public var onEdgePillDragEnded: (() -> Void)?

    public var isWorkbenchResizable: (() -> Bool)?
    public var allowTopEdgeResize: (() -> Bool)?
    public var onResizeStateChanged: ((Bool) -> Void)?
    public var onWorkbenchResized: ((NSSize) -> Void)?

    private var resizeHitInset: Double { 7.0 }
    private var cornerHitInset: Double { 14.0 }
    private var dragThreshold: Double { 4.0 }

    private var gesture: PointerGesture = .idle
    private var trackingAreaRef: NSTrackingArea?
    private var pushedResizeCursor: PointerCursorKind?

    public required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isOpaque: Bool { false }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public func resetResizeCursorIfNeeded() {
        applyCursor(nil)
    }

    public func cancelActiveGesture() {
        let effects = PointerGestureMachine.reduce(gesture: &gesture, event: .cancel)
        _ = execute(effects)
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let local = convert(event.locationInWindow, from: nil)
        let effects = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseMoved(
                localPoint: PointerPoint(x: Double(local.x), y: Double(local.y)),
                context: makeHitContext()
            )
        )
        _ = execute(effects)
    }

    public override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        let effects = PointerGestureMachine.reduce(gesture: &gesture, event: .mouseExited)
        _ = execute(effects)
    }

    public override func mouseDown(with event: NSEvent) {
        if event.type == .leftMouseDown, let window {
            let local = convert(event.locationInWindow, from: nil)
            let screen = NSEvent.mouseLocation
            let wf = window.frame
            let effects = PointerGestureMachine.reduce(
                gesture: &gesture,
                event: .mouseDown(
                    localPoint: PointerPoint(x: Double(local.x), y: Double(local.y)),
                    screenPoint: PointerPoint(x: Double(screen.x), y: Double(screen.y)),
                    windowFrame: PointerRect(
                        x: Double(wf.origin.x),
                        y: Double(wf.origin.y),
                        width: Double(wf.size.width),
                        height: Double(wf.size.height)
                    ),
                    context: makeHitContext()
                )
            )
            if execute(effects) {
                return
            }
        }
        super.mouseDown(with: event)
    }

    public override func mouseDragged(with event: NSEvent) {
        if let window {
            let current = NSEvent.mouseLocation
            let minSize = window.minSize
            let maxSize = window.maxSize
            let effects = PointerGestureMachine.reduce(
                gesture: &gesture,
                event: .mouseDragged(
                    screenPoint: PointerPoint(x: Double(current.x), y: Double(current.y)),
                    minSize: PointerSize(width: Double(minSize.width), height: Double(minSize.height)),
                    maxSize: PointerSize(width: Double(maxSize.width), height: Double(maxSize.height)),
                    dragThreshold: dragThreshold
                )
            )
            if execute(effects) {
                return
            }
        }
        super.mouseDragged(with: event)
    }

    public override func mouseUp(with event: NSEvent) {
        let size = window?.frame.size ?? bounds.size
        let effects = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseUp(currentWindowSize: PointerSize(width: Double(size.width), height: Double(size.height)))
        )
        if execute(effects) {
            return
        }
        super.mouseUp(with: event)
    }

    private func makeHitContext() -> PointerHitContext {
        PointerHitContext(
            isEdgePillDraggable: isEdgePillDraggable?() == true,
            isWorkbenchResizable: isWorkbenchResizable?() == true,
            allowTopEdgeResize: allowTopEdgeResize?() == true,
            boundsSize: PointerSize(width: Double(bounds.width), height: Double(bounds.height)),
            resizeHitInset: resizeHitInset,
            cornerHitInset: cornerHitInset,
            dragThreshold: dragThreshold
        )
    }

    @discardableResult
    private func execute(_ effects: [PointerEffect]) -> Bool {
        var consumed = false
        for effect in effects {
            switch effect {
            case .consumeEvent:
                consumed = true
            case .setWindowOrigin(let origin):
                window?.setFrameOrigin(NSPoint(x: origin.x, y: origin.y))
            case .setWindowFrame(let rect):
                window?.setFrame(
                    NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height),
                    display: true
                )
            case .setCursor(let cursor):
                applyCursor(cursor)
            case .notifyResizeStateChanged(let resizing):
                onResizeStateChanged?(resizing)
            case .notifyPillTapped:
                onEdgePillTapped?()
            case .notifyPillDragEnded:
                onEdgePillDragEnded?()
            case .notifyWorkbenchResized(let size):
                onWorkbenchResized?(NSSize(width: size.width, height: size.height))
            }
        }
        return consumed
    }

    private var resizeCursorOwner: String { "hud-panel-resize" }

    private func applyCursor(_ next: PointerCursorKind?) {
        guard pushedResizeCursor != next else { return }
        guard let next else {
            HUDCursorStack.clear(owner: resizeCursorOwner)
            pushedResizeCursor = nil
            return
        }
        let cursor: NSCursor
        switch next {
        case .resizeLeftRight:
            cursor = .resizeLeftRight
        case .resizeUpDown:
            cursor = .resizeUpDown
        case .resizeDiagonal:
            cursor = .crosshair
        }
        HUDCursorStack.set(cursor, owner: resizeCursorOwner)
        pushedResizeCursor = next
    }
}

/// Observable holder for screen notch metrics so `HUDPanelController` NEVER tears down `hostingView.rootView`.
@Observable
@MainActor
private final class PanelMetricsState {
    var metrics: ScreenGeometry.NotchMetrics

    init(metrics: ScreenGeometry.NotchMetrics) {
        self.metrics = metrics
    }
}

/// Hosts the dual-mode HUD window (True Notch HUD ↔ Edge-Docked Floating Pill)
/// and coordinates smooth collapsed ↔ expanded Workbench transitions with native resizing.
@MainActor
public final class HUDPanelController: NSObject, NSWindowDelegate {
    private let store: HUDStore
    private let panel: HUDPanel
    private let metricsState: PanelMetricsState
    private let hostingView: FirstMouseHostingView<HUDRootContainerView>

    private var hoverExpandTask: Task<Void, Never>?
    private var isApplyingImmediateFrame: Bool = false
    nonisolated(unsafe) private var globalMouseMonitor: Any?
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    public init(store: HUDStore) {
        self.store = store
        let screen = ScreenGeometry.targetScreen(mode: store.presentationMode, panelScreen: nil)
            ?? NSScreen.screens.first
        let initialFrame: NSRect
        let initialMetrics: ScreenGeometry.NotchMetrics
        if let screen {
            initialFrame = ScreenGeometry.collapsedFrame(
                mode: store.presentationMode,
                anchor: store.edgeAnchor,
                verticalRatio: store.edgeVerticalRatio,
                notchEarWidth: CGFloat(store.notchEarWidth),
                on: screen
            )
            initialMetrics = ScreenGeometry.notchMetrics(for: screen)
        } else {
            let cutout = NotchHUDMetrics.cutout(
                hasHardwareNotch: false,
                hardwareWidth: 0,
                hardwareHeight: 0
            )
            initialFrame = NSRect(
                x: 200,
                y: 200,
                width: CGFloat(cutout.width + NotchEarWidth.defaultPoints * 2),
                height: CGFloat(cutout.height)
            )
            initialMetrics = ScreenGeometry.NotchMetrics(
                hasHardwareNotch: false,
                notchWidth: CGFloat(cutout.width),
                notchHeight: CGFloat(cutout.height),
                screenFrame: initialFrame,
                visibleFrame: initialFrame
            )
        }

        self.panel = HUDPanel(contentRect: initialFrame)
        self.metricsState = PanelMetricsState(metrics: initialMetrics)

        let placeholder = HUDRootContainerView(
            store: store,
            metricsState: metricsState,
            onNotchHoverChanged: { _ in },
            onAmbientTap: {}
        )
        self.hostingView = FirstMouseHostingView(rootView: placeholder)
        self.hostingView.frame = NSRect(origin: .zero, size: initialFrame.size)
        self.hostingView.autoresizingMask = [.width, .height]
        self.panel.contentView = self.hostingView

        super.init()

        self.panel.delegate = self

        // Set the permanent root view ONCE with weak-self callbacks; never reassign `rootView` again.
        self.hostingView.rootView = HUDRootContainerView(
            store: store,
            metricsState: metricsState,
            onNotchHoverChanged: { [weak self] hovering in
                self?.handleNotchHover(hovering)
            },
            onAmbientTap: { [weak self] in
                self?.store.toggleExpanded()
            }
        )

        self.hostingView.isEdgePillDraggable = { [weak self] in
            guard let self else { return false }
            return self.store.presentationMode == .edgePill && !self.store.isExpanded
        }
        self.hostingView.onEdgePillTapped = { [weak self] in
            self?.store.toggleExpanded()
        }
        self.hostingView.onEdgePillDragEnded = { [weak self] in
            self?.handlePillDragEnd()
        }
        self.hostingView.isWorkbenchResizable = { [weak self] in
            self?.store.isExpanded == true
        }
        self.hostingView.allowTopEdgeResize = { [weak self] in
            self?.store.presentationMode == .edgePill
        }
        self.hostingView.onResizeStateChanged = { [weak self] resizing in
            self?.store.dispatchPresentation(.liveResizeChanged(resizing))
        }
        self.hostingView.onWorkbenchResized = { [weak self] newSize in
            guard let self, self.store.isExpanded else { return }
            self.store.setWorkbenchSize(newSize)
        }

        bindStoreCallbacks()
        observeScreenChanges()
        panel.orderFrontRegardless()
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
    }

    public func teardown() {
        hoverExpandTask?.cancel()
        hoverExpandTask = nil
        hostingView.cancelActiveGesture()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        removeInteractionMonitors()
    }

    public func show() {
        updateMetricsForTargetScreen()
        applyPanelFrame(animated: false, generation: nil)
        panel.orderFrontRegardless()
    }

    /// Lowers the HUD panel level temporarily while a system modal (`NSOpenPanel`) is active
    /// so the file picker always appears cleanly in front of the HUD.
    public func setModalSuppressed(_ suppressed: Bool) {
        panel.level = suppressed ? .floating : .statusBar
    }

    // MARK: NSWindowDelegate

    public func windowWillStartLiveResize(_ notification: Notification) {
        store.dispatchPresentation(.liveResizeChanged(true))
    }

    public func windowDidEndLiveResize(_ notification: Notification) {
        store.dispatchPresentation(.liveResizeChanged(false))
        if store.isExpanded {
            store.setWorkbenchSize(panel.frame.size)
        }
    }

    public func windowDidResize(_ notification: Notification) {
        guard store.isExpanded,
              !store.presentationState.isProgrammaticFrameUpdate,
              !isApplyingImmediateFrame else {
            return
        }
        store.setWorkbenchSize(panel.frame.size)
    }

    // MARK: Store Wiring

    private func bindStoreCallbacks() {
        store.onPresentationEffects = { [weak self] effects in
            self?.executePresentationEffects(effects)
        }

        store.onEdgeAnchorChanged = { [weak self] _ in
            self?.store.dispatchPresentation(.beginAnimation)
        }

        store.onNotchLayoutChanged = { [weak self] in
            guard let self, !self.store.isExpanded else { return }
            self.store.dispatchPresentation(.beginAnimation)
        }
    }

    private func executePresentationEffects(_ effects: [PresentationEffect]) {
        for effect in effects {
            switch effect {
            case .scheduleHoverExpand:
                hoverExpandTask?.cancel()
                hoverExpandTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, let self else { return }
                    self.store.dispatchPresentation(.hoverDelayElapsed)
                }

            case .cancelHoverExpand:
                hoverExpandTask?.cancel()
                hoverExpandTask = nil

            case .cancelActiveGesture:
                hostingView.cancelActiveGesture()

            case .updateKeyFocus(let allowKey):
                panel.allowKeyFocus = allowKey
                updateMetricsForTargetScreen()
                updatePanelResizability(expanded: allowKey)
                if allowKey {
                    installInteractionMonitors()
                    panel.makeKeyAndOrderFront(nil)
                } else {
                    removeInteractionMonitors()
                    panel.orderFrontRegardless()
                }

            case .updatePanelFrame(let animated, let generation):
                updateMetricsForTargetScreen()
                updatePanelResizability(expanded: store.isExpanded)
                applyPanelFrame(animated: animated, generation: generation)

            case .setModalSuppressed(let suppressed):
                setModalSuppressed(suppressed)

            case .refreshSettingsStatus:
                break
            }
        }
    }

    private func updatePanelResizability(expanded: Bool) {
        if expanded {
            if !panel.styleMask.contains(.resizable) {
                panel.styleMask.insert(.resizable)
            }
            panel.minSize = ScreenGeometry.minWorkbenchSize
            if let screen = currentTargetScreen() {
                panel.maxSize = ScreenGeometry.maxWorkbenchSize(on: screen)
            }
        } else {
            if panel.styleMask.contains(.resizable) {
                panel.styleMask.remove(.resizable)
            }
            hostingView.resetResizeCursorIfNeeded()
            panel.minSize = NSSize(width: 40, height: 24)
            panel.maxSize = NSSize(width: 4000, height: 4000)
        }
    }

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.updateMetricsForTargetScreen()
                self.updatePanelResizability(expanded: self.store.isExpanded)
                self.applyPanelFrame(animated: false, generation: nil)
            }
        }
    }

    private func currentTargetScreen() -> NSScreen? {
        ScreenGeometry.targetScreen(mode: store.presentationMode, panelScreen: panel.screen)
            ?? NSScreen.screens.first
    }

    private func updateMetricsForTargetScreen() {
        guard let screen = currentTargetScreen() else { return }
        let next = ScreenGeometry.notchMetrics(for: screen)
        if metricsState.metrics != next {
            metricsState.metrics = next
        }
    }

    private func applyPanelFrame(animated: Bool, generation: Int?) {
        guard let screen = currentTargetScreen() else {
            if let generation {
                store.dispatchPresentation(.animationCompleted(generation: generation))
            }
            return
        }
        let target: NSRect
        if store.isExpanded {
            target = ScreenGeometry.expandedFrame(
                mode: store.presentationMode,
                anchor: store.edgeAnchor,
                verticalRatio: store.edgeVerticalRatio,
                preferredSize: store.workbenchSize,
                on: screen
            )
        } else {
            target = ScreenGeometry.collapsedFrame(
                mode: store.presentationMode,
                anchor: store.edgeAnchor,
                verticalRatio: store.edgeVerticalRatio,
                notchEarWidth: CGFloat(store.notchEarWidth),
                on: screen
            )
        }

        if animated {
            let capturedGeneration = generation
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(target, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    guard let self, let capturedGeneration else { return }
                    self.store.dispatchPresentation(.animationCompleted(generation: capturedGeneration))
                }
            })
        } else {
            isApplyingImmediateFrame = true
            defer { isApplyingImmediateFrame = false }
            panel.setFrame(target, display: true)
            if let generation {
                store.dispatchPresentation(.animationCompleted(generation: generation))
            }
        }
    }

    // MARK: Notch Hover (150ms anti-jitter delay via HUDPresentationMachine)

    private func handleNotchHover(_ hovering: Bool) {
        store.dispatchPresentation(.hoverChanged(hovering))
    }

    // MARK: Edge Pill Magnetic Snap (AppKit screen-space drag completes here)

    private func handlePillDragEnd() {
        guard store.presentationMode == .edgePill, !store.isExpanded else { return }
        let screen = panel.screen ?? ScreenGeometry.activeScreen() ?? NSScreen.screens.first
        guard let screen else { return }
        let (anchor, ratio) = ScreenGeometry.snapAnchor(for: panel.frame, on: screen)
        store.setEdgeVerticalRatio(ratio)
        if store.edgeAnchor != anchor {
            store.setEdgeAnchor(anchor)
        } else {
            store.dispatchPresentation(.beginAnimation)
        }
    }

    // MARK: Click-Outside & Escape Collapse Monitors

    private func isClickInsideOwnWindows(_ clickPoint: NSPoint) -> Bool {
        if panel.frame.insetBy(dx: -8, dy: -8).contains(clickPoint) {
            return true
        }
        // Ignore clicks landing inside SwiftUI popovers, NSMenu popups, or attached sheets belonging to this app
        for window in NSApp.windows where window.isVisible && window !== panel {
            if window.frame.contains(clickPoint) {
                return true
            }
        }
        return false
    }

    private func installInteractionMonitors() {
        removeInteractionMonitors()

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let clickPoint = NSEvent.mouseLocation
                if !self.isClickInsideOwnWindows(clickPoint) {
                    self.store.dispatchPresentation(.outsideClick)
                }
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let relevantModifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard event.keyCode == 53, relevantModifiers.isEmpty, Thread.isMainThread else {
                return event
            }
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                let inTextField = Self.isEditableTextResponder(self.panel.firstResponder)
                    || Self.isEditableTextResponder(NSApp.keyWindow?.firstResponder)
                return self.store.handleEscapeKey(inTextField: inTextField)
            }
            return consumed ? nil : event
        }
    }

    private static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
        (responder as? NSTextView)?.isEditable == true
    }

    private func removeInteractionMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }
}

/// Permanent root SwiftUI container hosted inside `FirstMouseHostingView` (never torn down on expand/collapse).
private struct HUDRootContainerView: View {
    let store: HUDStore
    let metricsState: PanelMetricsState
    let onNotchHoverChanged: (Bool) -> Void
    let onAmbientTap: () -> Void

    var body: some View {
        ZStack {
            if store.isExpanded {
                WorkbenchContainerView(store: store)
            } else {
                switch store.presentationMode {
                case .notch:
                    NotchAmbientView(
                        store: store,
                        metrics: metricsState.metrics,
                        earWidth: CGFloat(store.notchEarWidth),
                        onHoverChanged: onNotchHoverChanged,
                        onTap: onAmbientTap
                    )
                case .edgePill:
                    EdgePillAmbientView(store: store)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
