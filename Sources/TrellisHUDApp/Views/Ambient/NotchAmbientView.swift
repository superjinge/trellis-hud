import SwiftUI
import TrellisCore

/// Sleek matte-black notch-hugging ambient HUD surface (Mode 1: True Notch HUD).
/// Hardware screens hug the camera cutout; other displays use the same wings around a simulated top-center notch.
public struct NotchAmbientView: View {
    public let store: HUDStore
    public let metrics: ScreenGeometry.NotchMetrics
    public let earWidth: CGFloat
    public let onHoverChanged: (Bool) -> Void
    public let onTap: () -> Void

    public init(
        store: HUDStore,
        metrics: ScreenGeometry.NotchMetrics,
        earWidth: CGFloat,
        onHoverChanged: @escaping (Bool) -> Void,
        onTap: @escaping () -> Void
    ) {
        self.store = store
        self.metrics = metrics
        self.earWidth = earWidth
        self.onHoverChanged = onHoverChanged
        self.onTap = onTap
    }

    public var body: some View {
        hardwareNotchLayout
            .contentShape(Rectangle())
            .onHover { hovering in
                onHoverChanged(hovering)
            }
            .onTapGesture {
                onTap()
            }
    }

    // MARK: Hardware Notch Ears Layout

    private var hardwareNotchLayout: some View {
        let earFlare: CGFloat = 7
        let bottomRadius: CGFloat = 11

        return HStack(spacing: 0) {
            // Left ear: breathing status LED + real workflow phase
            HStack(spacing: 5.5) {
                statusDot
                Text(store.ambientPhaseLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(phaseTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .frame(width: earWidth, alignment: .leading)

            // Hardware notch dead-zone spacer
            Color.clear
                .frame(width: metrics.notchWidth)

            // Right ear: compact task code + attention pill / active count / short slug
            HStack(spacing: 5) {
                Spacer(minLength: 0)
                if store.attentionCount > 0 {
                    if let code = shortTaskCode {
                        Text(code)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                    attentionPill
                } else if store.activeAgentCount > 0 {
                    if let code = shortTaskCode {
                        Text(code)
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                    HStack(spacing: 3) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(statusColor)
                        Text("\(store.activeAgentCount)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.92))
                    }
                } else {
                    Text(shortTaskCode ?? store.ambientTaskTitle)
                        .font(.system(size: 10, weight: .medium, design: shortTaskCode != nil ? .monospaced : .default))
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.leading, 6)
            .padding(.trailing, 14)
            .frame(width: earWidth, alignment: .trailing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            NotchWingShape(earFlare: earFlare, bottomRadius: bottomRadius)
                .fill(Color.black)
        )
        .overlay(
            NotchWingBorderShape(earFlare: earFlare, bottomRadius: bottomRadius)
                .stroke(borderColor, style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round))
        )
    }

    private var shortTaskCode: String? {
        guard let dir = store.selectedTask?.dir, !dir.isEmpty else { return nil }
        let slug = (dir as NSString).lastPathComponent
        let parts = slug.split(separator: "-")
        if parts.count >= 2, parts[0].allSatisfy(\.isNumber), parts[1].allSatisfy(\.isNumber) {
            return "\(parts[0])-\(parts[1])"
        }
        if slug.count <= 10 { return slug }
        return String(slug.prefix(10))
    }

    // MARK: Subcomponents

    private var statusDot: some View {
        StatusPulseIndicator(
            color: statusColor,
            isBreathing: isBreathing,
            dotSize: 6.5,
            haloSize: 12,
            minHaloOpacity: 0.12,
            maxHaloOpacity: 0.42,
            minScale: 0.85,
            maxScale: 1.2
        )
    }

    private var attentionPill: some View {
        HStack(spacing: 3) {
            Image(systemName: store.globalStatus == .failed ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                .font(.system(size: 9, weight: .bold))
            Text("\(store.attentionCount)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(Color.black)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .circular)
                .fill(statusColor)
        )
    }

    private var isBreathing: Bool {
        switch store.globalStatus {
        case .working, .waitingPermission, .waitingQuestion, .failed:
            return true
        case .done, .stale, .idle:
            return false
        }
    }

    private var statusColor: Color {
        switch store.globalStatus {
        case .waitingPermission, .waitingQuestion:
            return Color(red: 1.0, green: 0.72, blue: 0.22)
        case .failed:
            return Color(red: 0.98, green: 0.36, blue: 0.38)
        case .working:
            return Color(red: 0.28, green: 0.84, blue: 0.62)
        case .done:
            return Color(red: 0.36, green: 0.76, blue: 0.98)
        case .stale, .idle:
            return Color.white.opacity(0.45)
        }
    }

    private var phaseTextColor: Color {
        store.globalStatus.isAttentionRequired ? statusColor : .white.opacity(0.92)
    }

    private var borderColor: Color {
        if store.globalStatus.isAttentionRequired {
            return statusColor.opacity(0.55)
        }
        return store.isHovered ? Color.white.opacity(0.22) : Color.white.opacity(0.10)
    }
}

/// Top-flush silhouette with concave top outer ears and softly rounded bottom corners matching MacBook Pro notch hardware.
private struct NotchWingShape: Shape {
    var earFlare: CGFloat
    var bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let flare = min(earFlare, min(rect.width / 8, rect.height / 2))
        let br = min(bottomRadius, min((rect.width - flare * 2) / 2, rect.height - flare))
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - flare, y: rect.minY + flare),
            control: CGPoint(x: rect.maxX - flare, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - flare, y: rect.maxY - br))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - flare - br, y: rect.maxY),
            control: CGPoint(x: rect.maxX - flare, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + flare + br, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + flare, y: rect.maxY - br),
            control: CGPoint(x: rect.minX + flare, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + flare, y: rect.minY + flare))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.minY),
            control: CGPoint(x: rect.minX + flare, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// Open U-shaped contour border along ears, sides, and bottom only — never draws a seam along the top screen edge.
private struct NotchWingBorderShape: Shape {
    var earFlare: CGFloat
    var bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: 0.45, dy: 0)
        let maxY = rect.maxY - 0.45
        let flare = min(earFlare, min(r.width / 8, maxY / 2))
        let br = min(bottomRadius, min((r.width - flare * 2) / 2, maxY - flare))
        var path = Path()
        path.move(to: CGPoint(x: r.maxX, y: r.minY + 0.5))
        path.addQuadCurve(
            to: CGPoint(x: r.maxX - flare, y: r.minY + flare),
            control: CGPoint(x: r.maxX - flare, y: r.minY + 0.5)
        )
        path.addLine(to: CGPoint(x: r.maxX - flare, y: maxY - br))
        path.addQuadCurve(
            to: CGPoint(x: r.maxX - flare - br, y: maxY),
            control: CGPoint(x: r.maxX - flare, y: maxY)
        )
        path.addLine(to: CGPoint(x: r.minX + flare + br, y: maxY))
        path.addQuadCurve(
            to: CGPoint(x: r.minX + flare, y: maxY - br),
            control: CGPoint(x: r.minX + flare, y: maxY)
        )
        path.addLine(to: CGPoint(x: r.minX + flare, y: r.minY + flare))
        path.addQuadCurve(
            to: CGPoint(x: r.minX, y: r.minY + 0.5),
            control: CGPoint(x: r.minX + flare, y: r.minY + 0.5)
        )
        return path
    }
}
