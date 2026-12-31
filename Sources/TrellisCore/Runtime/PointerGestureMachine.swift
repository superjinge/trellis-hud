import Foundation

public struct PointerPoint: Sendable, Equatable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct PointerSize: Sendable, Equatable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct PointerRect: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var origin: PointerPoint {
        PointerPoint(x: x, y: y)
    }

    public var size: PointerSize {
        PointerSize(width: width, height: height)
    }
}

public struct ResizeEdges: OptionSet, Sendable, Equatable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let left = ResizeEdges(rawValue: 1 << 0)
    public static let right = ResizeEdges(rawValue: 1 << 1)
    public static let bottom = ResizeEdges(rawValue: 1 << 2)
    public static let top = ResizeEdges(rawValue: 1 << 3)
}

public enum PointerCursorKind: Sendable, Equatable {
    case resizeLeftRight
    case resizeUpDown
    case resizeDiagonal
}

/// Exclusive pointer gesture state preventing simultaneous edge-pill dragging and workbench resizing.
public enum PointerGesture: Sendable, Equatable {
    case idle
    case pillPressPending(startMouse: PointerPoint, startOrigin: PointerPoint)
    case pillDragging(startMouse: PointerPoint, startOrigin: PointerPoint)
    case windowResizing(edges: ResizeEdges, startMouse: PointerPoint, startFrame: PointerRect)
}

public struct PointerHitContext: Sendable, Equatable {
    public var isEdgePillDraggable: Bool
    public var isWorkbenchResizable: Bool
    public var allowTopEdgeResize: Bool
    public var boundsSize: PointerSize
    public var resizeHitInset: Double
    public var cornerHitInset: Double
    public var dragThreshold: Double

    public init(
        isEdgePillDraggable: Bool = false,
        isWorkbenchResizable: Bool = false,
        allowTopEdgeResize: Bool = false,
        boundsSize: PointerSize,
        resizeHitInset: Double = 7.0,
        cornerHitInset: Double = 14.0,
        dragThreshold: Double = 4.0
    ) {
        self.isEdgePillDraggable = isEdgePillDraggable
        self.isWorkbenchResizable = isWorkbenchResizable
        self.allowTopEdgeResize = allowTopEdgeResize
        self.boundsSize = boundsSize
        self.resizeHitInset = resizeHitInset
        self.cornerHitInset = cornerHitInset
        self.dragThreshold = dragThreshold
    }
}

public enum PointerEvent: Sendable, Equatable {
    case mouseMoved(localPoint: PointerPoint, context: PointerHitContext)
    case mouseExited
    case mouseDown(localPoint: PointerPoint, screenPoint: PointerPoint, windowFrame: PointerRect, context: PointerHitContext)
    case mouseDragged(screenPoint: PointerPoint, minSize: PointerSize, maxSize: PointerSize, dragThreshold: Double)
    case mouseUp(currentWindowSize: PointerSize)
    case cancel
}

public enum PointerEffect: Sendable, Equatable {
    case consumeEvent
    case setWindowOrigin(PointerPoint)
    case setWindowFrame(PointerRect)
    case setCursor(PointerCursorKind?)
    case notifyResizeStateChanged(Bool)
    case notifyPillTapped
    case notifyPillDragEnded
    case notifyWorkbenchResized(PointerSize)
}

/// Pure, Foundation-only reducer governing edge-pill drag/tap disambiguation,
/// borderless edge/corner resizing (including symmetric top corners), and cancellation.
public enum PointerGestureMachine: Sendable {
    public static func resizeEdges(at point: PointerPoint, context: PointerHitContext) -> ResizeEdges {
        guard context.isWorkbenchResizable,
              context.boundsSize.width > 40,
              context.boundsSize.height > 40 else {
            return []
        }

        let width = context.boundsSize.width
        let height = context.boundsSize.height
        let edge = context.resizeHitInset
        let corner = context.cornerHitInset

        let inBottomRight = point.x >= width - corner && point.y <= corner
        let inBottomLeft = point.x <= corner && point.y <= corner
        if inBottomRight { return [.right, .bottom] }
        if inBottomLeft { return [.left, .bottom] }

        if context.allowTopEdgeResize {
            let inTopRight = point.x >= width - corner && point.y >= height - corner
            let inTopLeft = point.x <= corner && point.y >= height - corner
            if inTopRight { return [.right, .top] }
            if inTopLeft { return [.left, .top] }
        }

        var edges: ResizeEdges = []
        if point.x <= edge { edges.insert(.left) }
        if point.x >= width - edge { edges.insert(.right) }
        if point.y <= edge { edges.insert(.bottom) }
        if context.allowTopEdgeResize && point.y >= height - edge { edges.insert(.top) }
        return edges
    }

    public static func cursorKind(for edges: ResizeEdges) -> PointerCursorKind? {
        guard !edges.isEmpty else { return nil }
        let horizontal = edges.contains(.left) || edges.contains(.right)
        let vertical = edges.contains(.top) || edges.contains(.bottom)
        if horizontal && vertical {
            return .resizeDiagonal
        }
        if horizontal {
            return .resizeLeftRight
        }
        return .resizeUpDown
    }

    public static func reduce(
        gesture: inout PointerGesture,
        event: PointerEvent
    ) -> [PointerEffect] {
        switch event {
        case .mouseMoved(let localPoint, let context):
            switch gesture {
            case .idle:
                let edges = resizeEdges(at: localPoint, context: context)
                return [.setCursor(cursorKind(for: edges))]
            case .windowResizing(let edges, _, _):
                return [.setCursor(cursorKind(for: edges))]
            case .pillPressPending, .pillDragging:
                return []
            }

        case .mouseExited:
            if case .windowResizing = gesture {
                return []
            }
            return [.setCursor(nil)]

        case .mouseDown(let localPoint, let screenPoint, let windowFrame, let context):
            if context.isEdgePillDraggable {
                gesture = .pillPressPending(startMouse: screenPoint, startOrigin: windowFrame.origin)
                return [.consumeEvent, .setCursor(nil)]
            }
            let edges = resizeEdges(at: localPoint, context: context)
            if !edges.isEmpty {
                gesture = .windowResizing(edges: edges, startMouse: screenPoint, startFrame: windowFrame)
                return [
                    .consumeEvent,
                    .notifyResizeStateChanged(true),
                    .setCursor(cursorKind(for: edges)),
                ]
            }
            return []

        case .mouseDragged(let screenPoint, let minSize, let maxSize, let dragThreshold):
            switch gesture {
            case .idle:
                return []

            case .pillPressPending(let startMouse, let startOrigin):
                let dx = screenPoint.x - startMouse.x
                let dy = screenPoint.y - startMouse.y
                guard hypot(dx, dy) >= dragThreshold else {
                    return [.consumeEvent]
                }
                gesture = .pillDragging(startMouse: startMouse, startOrigin: startOrigin)
                let origin = PointerPoint(
                    x: (startOrigin.x + dx).rounded(),
                    y: (startOrigin.y + dy).rounded()
                )
                return [.consumeEvent, .setWindowOrigin(origin)]

            case .pillDragging(let startMouse, let startOrigin):
                let dx = screenPoint.x - startMouse.x
                let dy = screenPoint.y - startMouse.y
                let origin = PointerPoint(
                    x: (startOrigin.x + dx).rounded(),
                    y: (startOrigin.y + dy).rounded()
                )
                return [.consumeEvent, .setWindowOrigin(origin)]

            case .windowResizing(let edges, let startMouse, let startFrame):
                let dx = screenPoint.x - startMouse.x
                let dy = screenPoint.y - startMouse.y
                var frame = startFrame

                if edges.contains(.right) {
                    let targetW = min(max(startFrame.width + dx, minSize.width), maxSize.width)
                    frame.width = targetW.rounded()
                } else if edges.contains(.left) {
                    let targetW = min(max(startFrame.width - dx, minSize.width), maxSize.width)
                    let deltaW = targetW - startFrame.width
                    frame.x = (startFrame.x - deltaW).rounded()
                    frame.width = targetW.rounded()
                }

                if edges.contains(.top) {
                    let targetH = min(max(startFrame.height + dy, minSize.height), maxSize.height)
                    frame.height = targetH.rounded()
                } else if edges.contains(.bottom) {
                    let targetH = min(max(startFrame.height - dy, minSize.height), maxSize.height)
                    let deltaH = targetH - startFrame.height
                    frame.y = (startFrame.y - deltaH).rounded()
                    frame.height = targetH.rounded()
                }

                return [.consumeEvent, .setWindowFrame(frame)]
            }

        case .mouseUp(let currentWindowSize):
            switch gesture {
            case .idle:
                return []
            case .pillPressPending:
                gesture = .idle
                return [.consumeEvent, .notifyPillTapped]
            case .pillDragging:
                gesture = .idle
                return [.consumeEvent, .notifyPillDragEnded]
            case .windowResizing:
                gesture = .idle
                return [
                    .consumeEvent,
                    .notifyResizeStateChanged(false),
                    .setCursor(nil),
                    .notifyWorkbenchResized(currentWindowSize),
                ]
            }

        case .cancel:
            let wasResizing: Bool
            if case .windowResizing = gesture {
                wasResizing = true
            } else {
                wasResizing = false
            }
            gesture = .idle
            return wasResizing
                ? [.notifyResizeStateChanged(false), .setCursor(nil)]
                : [.setCursor(nil)]
        }
    }
}
