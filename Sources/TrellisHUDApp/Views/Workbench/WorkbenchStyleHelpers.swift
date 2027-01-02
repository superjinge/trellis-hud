import AppKit
import Foundation
import SwiftUI
import TrellisCore

// MARK: - Shared Native Visual Helpers (Zero Per-Render Formatter Allocations)

@MainActor
enum HUDVisuals {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    private static let yearMonthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        return f
    }()

    static func semanticColor(
        light: (CGFloat, CGFloat, CGFloat),
        dark: (CGFloat, CGFloat, CGFloat)
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
            let isDark = (match == .darkAqua || match == .vibrantDark)
            let rgb = isDark ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1.0)
        })
    }

    static let inkGreen  = semanticColor(light: (0.08, 0.50, 0.24), dark: (0.30, 0.85, 0.48))
    static let inkTeal   = semanticColor(light: (0.06, 0.46, 0.43), dark: (0.30, 0.84, 0.78))
    static let inkAmber  = semanticColor(light: (0.71, 0.33, 0.04), dark: (1.00, 0.72, 0.22))
    static let inkOrange = semanticColor(light: (0.76, 0.25, 0.05), dark: (1.00, 0.62, 0.24))
    static let inkBlue   = semanticColor(light: (0.11, 0.31, 0.85), dark: (0.40, 0.68, 1.00))
    static let inkRed    = semanticColor(light: (0.73, 0.11, 0.11), dark: (0.98, 0.40, 0.42))
    static let inkPurple = semanticColor(light: (0.43, 0.16, 0.85), dark: (0.74, 0.54, 1.00))

    static func color(for status: RuntimeStatus) -> Color {
        switch status {
        case .waitingPermission: return inkAmber
        case .waitingQuestion: return inkAmber
        case .failed: return inkRed
        case .working: return inkBlue
        case .done: return inkGreen
        case .stale: return .secondary
        case .idle: return .secondary
        }
    }

    static func icon(for status: RuntimeStatus) -> String {
        switch status {
        case .waitingPermission: return "hand.raised.fill"
        case .waitingQuestion: return "questionmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .working: return "bolt.fill"
        case .done: return "checkmark.circle.fill"
        case .stale: return "clock.badge.exclamationmark"
        case .idle: return "moon.zzz"
        }
    }

    static func color(for outcome: ActivityOutcome) -> Color {
        switch outcome {
        case .running: return inkBlue
        case .succeeded: return inkGreen
        case .failed: return inkRed
        case .waiting: return inkAmber
        case .info: return .secondary
        }
    }

    static func color(for lifecycle: ChannelWorkerLifecycle) -> Color {
        switch lifecycle {
        case .starting: return inkBlue
        case .running: return inkGreen
        case .done: return .secondary
        case .error, .crashed: return inkRed
        case .killed: return inkOrange
        }
    }

    static func color(for changeKind: GitChangeKind) -> Color {
        switch changeKind {
        case .added: return inkGreen
        case .modified: return inkOrange
        case .deleted: return inkRed
        case .renamed: return inkBlue
        case .untracked: return .secondary
        case .conflicted: return inkRed
        }
    }

    static func shortBadge(for changeKind: GitChangeKind) -> String {
        switch changeKind {
        case .added: return "A"
        case .modified: return "M"
        case .deleted: return "D"
        case .renamed: return "R"
        case .untracked: return "?"
        case .conflicted: return "U"
        }
    }

    static func icon(for agent: AgentKind) -> String {
        switch agent {
        case .claude: return "sparkles"
        case .codex: return "terminal"
        case .cursor: return "cursorarrow.rays"
        case .pi: return "pi"
        case .opencode: return "chevron.left.forwardslash.chevron.right"
        case .dsh: return "cpu"
        case .antigravity: return "atom"
        case .unknown: return "circle.grid.2x2"
        }
    }

    static func displayName(for platform: MemoryPlatform, l10n: L10n) -> String {
        switch platform {
        case .antigravity: return "Antigravity"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .devin: return "Devin"
        case .grok: return "Grok"
        case .opencode: return "OpenCode"
        case .pi: return "Pi"
        case .zcode: return "Zcode"
        case .unknown: return l10n.t("Other", "其他")
        }
    }

    static func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }

    static func shortTime(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    static func shortDate(_ date: Date?) -> String {
        guard let date, date != .distantPast else { return "—" }
        return dateTimeFormatter.string(from: date)
    }

    static func yearMonth(_ date: Date) -> String {
        yearMonthFormatter.string(from: date)
    }

    static func relativeTime(_ date: Date?, l10n: L10n) -> String {
        guard let date, date != .distantPast else { return "—" }
        return l10n.relativeTime(date)
    }

    static func duration(ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let total = Double(ms) / 1000.0
        if total < 60 { return String(format: "%.1fs", total) }
        let mins = Int(total) / 60
        let secs = Int(total) % 60
        return String(format: "%d:%02d", mins, secs)
    }

    static func elapsedMMSS(since start: Date, now: Date = Date()) -> String {
        let secs = max(0, Int(now.timeIntervalSince(start)))
        let mins = secs / 60
        let rem = secs % 60
        return String(format: "%02d:%02d", mins, rem)
    }

    static func byteSize(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.2f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

// MARK: - Zero-Layout-Shift Label (Reserves Semibold Width Across Selection Changes)

struct StableWeightLabel: View {
    let text: String
    var fontSize: CGFloat = 11.5
    var isSelected: Bool
    var design: Font.Design = .default
    var lineLimit: Int = 1

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .semibold, design: design))
            .lineLimit(lineLimit)
            .hidden()
            .overlay(alignment: .center) {
                Text(text)
                    .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium, design: design))
                    .lineLimit(lineLimit)
            }
    }
}

// MARK: - Primary Gate Button Style (Stays Vivid Even Inside Non-Activating NSPanel)

struct PrimaryGateButtonStyle: ButtonStyle {
    var tint: Color = .accentColor
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? Color.white : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isEnabled ? tint.opacity(configuration.isPressed ? 0.82 : 1.0) : Color.primary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isEnabled ? Color.white.opacity(0.16) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

// MARK: - Vivid Progress Bar (Retains Tint Inside Non-Activating NSPanel)

struct HUDProgressBar: View {
    let value: Double
    let total: Double
    var tint: Color = .accentColor
    var height: CGFloat = 5

    private var fraction: CGFloat {
        guard total > 0 else { return 0 }
        return CGFloat(min(max(value / total, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .circular)
                    .fill(Color.primary.opacity(0.10))
                if fraction > 0 {
                    Capsule(style: .circular)
                        .fill(tint)
                        .frame(width: max(height, geo.size.width * fraction))
                }
            }
        }
        .frame(height: height)
    }
}

// MARK: - Collapsible Rich Markdown Box (Prevents Long Dispatch Prompt Walls)

struct CollapsibleMarkdownBox: View {
    let markdown: String
    let isChinese: Bool
    var maxCollapsedLines: Int = 10
    var maxCollapsedChars: Int = 560
    var linkContextId: String? = nil
    var onOpenURL: ((URL) -> Bool)? = nil

    @State private var isExpanded = false

    private var lineCount: Int {
        max(1, markdown.components(separatedBy: .newlines).count)
    }

    private var previewText: String {
        let lines = markdown.components(separatedBy: .newlines)
        var collected: [String] = []
        var chars = 0
        for line in lines {
            if collected.count >= maxCollapsedLines || (chars + line.count > maxCollapsedChars && collected.count >= 4) {
                break
            }
            collected.append(line)
            chars += line.count + 1
        }
        if collected.isEmpty {
            return String(markdown.prefix(maxCollapsedChars)) + "…"
        }
        let joined = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? String(markdown.prefix(maxCollapsedChars)) + "…" : joined
    }

    private var hiddenLineCount: Int {
        max(0, lineCount - max(1, previewText.components(separatedBy: .newlines).count))
    }

    private var shouldOfferCollapse: Bool {
        let hiddenChars = markdown.count - previewText.count
        return hiddenLineCount >= 3 || (hiddenLineCount >= 2 && hiddenChars >= 240)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if shouldOfferCollapse && !isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    MarkdownRendererView(
                        markdown: previewText,
                        collapseSectionsByDefault: false,
                        isChinese: isChinese,
                        linkContextId: linkContextId.map { "\($0)::preview" },
                        onOpenURL: onOpenURL
                    )
                    .equatable()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: 0.80),
                                .init(color: .black.opacity(0.38), location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            } else {
                MarkdownRendererView(
                    markdown: markdown,
                    collapseSectionsByDefault: false,
                    isChinese: isChinese,
                    linkContextId: linkContextId,
                    onOpenURL: onOpenURL
                )
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if shouldOfferCollapse {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(isExpanded
                            ? (isChinese ? "收起内容" : "Collapse")
                            : (isChinese ? "展开全文（还有 \(hiddenLineCount) 行）" : "Show all (\(hiddenLineCount) more lines)"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                }
                .buttonStyle(InteractiveSurfaceButtonStyle(cornerRadius: 4, baseFill: Color.accentColor.opacity(0.08)))
            }
        }
    }
}

// MARK: - Shared Task Document Ordering (Used by DocsSpecTabView & HistoryTabView)

struct TaskDocTabItem: Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    let label: String
    let icon: String
}

func orderedTaskDocs(for task: TaskSnapshot, l10n: L10n) -> [TaskDocTabItem] {
    let paths = task.artifacts.documentPaths
    var ordered: [TaskDocTabItem] = []
    var consumed = Set<String>()

    func appendIfPresent(_ target: String, label: String, icon: String) {
        if let match = paths.first(where: { $0.lowercased() == target.lowercased() }) {
            ordered.append(.init(path: match, label: label, icon: icon))
            consumed.insert(match)
        }
    }

    appendIfPresent("prd.md", label: l10n.t("PRD", "需求 PRD"), icon: "doc.text.fill")
    appendIfPresent("design.md", label: l10n.t("Design", "设计"), icon: "rectangle.3.group")
    appendIfPresent("implement.md", label: l10n.t("Implement", "实施计划"), icon: "hammer")

    let researchDocs = paths.filter {
        !consumed.contains($0) && $0.lowercased().contains("research")
    }.sorted()
    for doc in researchDocs {
        let shortName = URL(fileURLWithPath: doc).deletingPathExtension().lastPathComponent
        let base = l10n.t("Research", "调研")
        let label = researchDocs.count == 1 ? base : "\(base): \(shortName)"
        ordered.append(.init(path: doc, label: label, icon: "magnifyingglass.circle"))
        consumed.insert(doc)
    }

    for doc in paths where !consumed.contains(doc) {
        ordered.append(.init(path: doc, label: doc, icon: "doc.plaintext"))
    }

    return ordered
}

// MARK: - Full-Bounds Hit-Testable Interactive Button Style (Fixes Dead Click Zones)

struct InteractiveSurfaceButtonStyle: ButtonStyle {
    var isSelected: Bool = false
    var isCapsule: Bool = false
    var cornerRadius: CGFloat = 7
    var baseFill: Color = .clear
    var selectedFill: Color = Color.accentColor.opacity(0.18)
    var selectedBorder: Color = .clear

    func makeBody(configuration: Configuration) -> some View {
        InteractiveSurfaceButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            isCapsule: isCapsule,
            cornerRadius: cornerRadius,
            baseFill: baseFill,
            selectedFill: selectedFill,
            selectedBorder: selectedBorder
        )
    }
}

private struct InteractiveSurfaceButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isSelected: Bool
    let isCapsule: Bool
    let cornerRadius: CGFloat
    let baseFill: Color
    let selectedFill: Color
    let selectedBorder: Color

    @State private var isHovered = false

    var body: some View {
        let fill: Color = {
            if configuration.isPressed {
                return isSelected ? selectedFill.opacity(1.25) : Color.primary.opacity(0.14)
            }
            if isSelected {
                return selectedFill
            }
            if isHovered {
                return Color.primary.opacity(0.09)
            }
            return baseFill
        }()

        Group {
            if isCapsule {
                configuration.label
                    .background(fill, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(isSelected ? selectedBorder : Color.clear, lineWidth: 0.75)
                    )
                    .contentShape(Capsule())
            } else {
                configuration.label
                    .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(isSelected ? selectedBorder : Color.clear, lineWidth: 0.75)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        .opacity(configuration.isPressed ? 0.85 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Reusable Native Card & Pill Components (Generic, High-Contrast)

struct WorkbenchCard<Trailing: View, Content: View>: View {
    let title: String?
    let systemImage: String?
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        title: String,
        systemImage: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(spacing: 6) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    trailing()
                }
            }
            if Content.self != EmptyView.self {
                content()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(nsColor: .controlBackgroundColor).opacity(0.82),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.75)
        )
    }
}

extension WorkbenchCard where Content == EmptyView {
    init(
        title: String,
        systemImage: String? = nil,
        @ViewBuilder headerTrailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = headerTrailing
        self.content = { EmptyView() }
    }
}

extension WorkbenchCard where Trailing == EmptyView {
    init(
        title: String? = nil,
        systemImage: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.trailing = { EmptyView() }
        self.content = content
    }
}

struct StatusPill: View {
    let text: String
    var color: Color = .secondary
    var systemImage: String? = nil

    private var adaptiveInk: Color {
        if color == .green { return HUDVisuals.inkGreen }
        if color == .teal { return HUDVisuals.inkTeal }
        if color == .orange { return HUDVisuals.inkOrange }
        if color == .blue { return HUDVisuals.inkBlue }
        if color == .red { return HUDVisuals.inkRed }
        if color == .purple { return HUDVisuals.inkPurple }
        if color == .accentColor { return HUDVisuals.inkBlue }
        return color
    }

    var body: some View {
        HStack(spacing: 3.5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(adaptiveInk)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2.5)
        .background(adaptiveInk.opacity(0.13), in: Capsule(style: .circular))
    }
}

struct EmptyStatePlaceholder: View {
    let systemImage: String
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.88))
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }
        }
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Draggable & Collapsible Split View

struct DraggableSplitView<Sidebar: View, Detail: View>: View {
    @AppStorage private var storedWidth: Double
    let minWidth: CGFloat
    let maxWidth: CGFloat
    @Binding var isSidebarCollapsed: Bool
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let detail: () -> Detail

    @State private var dragStartWidth: CGFloat?
    @State private var isHoveringDivider = false
    @GestureState private var isGestureDragging = false
    @State private var cursorPushed = false
    @State private var cursorOwnerId = UUID()

    private var cursorOwner: String { "split-divider-\(cursorOwnerId.uuidString)" }
    private var isDraggingDivider: Bool { isGestureDragging }

    init(
        storageKey: String,
        defaultWidth: CGFloat = 220,
        minWidth: CGFloat = 170,
        maxWidth: CGFloat = 360,
        isSidebarCollapsed: Binding<Bool>,
        @ViewBuilder sidebar: @escaping () -> Sidebar,
        @ViewBuilder detail: @escaping () -> Detail
    ) {
        self._storedWidth = AppStorage(wrappedValue: Double(defaultWidth), storageKey)
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self._isSidebarCollapsed = isSidebarCollapsed
        self.sidebar = sidebar
        self.detail = detail
    }

    private var clampedWidth: CGFloat {
        min(max(CGFloat(storedWidth), minWidth), maxWidth)
    }

    var body: some View {
        HStack(spacing: 0) {
            if !isSidebarCollapsed {
                sidebar()
                    .frame(width: clampedWidth)
                    .frame(maxHeight: .infinity)

                splitDivider
            }

            detail()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .coordinateSpace(name: "DraggableSplitSpace")
        .onChange(of: isSidebarCollapsed) { _, collapsed in
            if collapsed {
                resetDividerInteraction()
            }
        }
        .onChange(of: isGestureDragging) { _, dragging in
            if !dragging {
                dragStartWidth = nil
            }
            updateResizeCursor()
        }
        .onDisappear {
            resetDividerInteraction()
        }
    }

    private var splitDivider: some View {
        ZStack {
            Rectangle()
                .fill(
                    (isHoveringDivider || isDraggingDivider)
                        ? Color.accentColor.opacity(0.75)
                        : Color(nsColor: .separatorColor).opacity(0.55)
                )
                .frame(width: (isHoveringDivider || isDraggingDivider) ? 2 : 1)
        }
        .frame(width: 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHoveringDivider = hovering
            updateResizeCursor()
        }
        .onDisappear {
            resetDividerInteraction()
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("DraggableSplitSpace"))
                .updating($isGestureDragging) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = clampedWidth
                    }
                    let base = dragStartWidth ?? clampedWidth
                    let proposed = min(max(base + value.translation.width, minWidth), maxWidth)
                    storedWidth = Double(proposed)
                    updateResizeCursor()
                }
                .onEnded { _ in
                    dragStartWidth = nil
                    updateResizeCursor()
                }
        )
    }

    private func resetDividerInteraction() {
        dragStartWidth = nil
        isHoveringDivider = false
        popCursorIfNeeded()
    }

    private func updateResizeCursor() {
        let shouldShow = isHoveringDivider || isDraggingDivider
        if shouldShow && !cursorPushed {
            HUDCursorStack.set(.resizeLeftRight, owner: cursorOwner)
            cursorPushed = true
        } else if !shouldShow && cursorPushed {
            HUDCursorStack.clear(owner: cursorOwner)
            cursorPushed = false
        }
    }

    private func popCursorIfNeeded() {
        if cursorPushed {
            HUDCursorStack.clear(owner: cursorOwner)
            cursorPushed = false
        }
    }
}

// MARK: - Coordinated Single-Frame Cursor Stack (prevents cross-view NSCursor LIFO corruption)

@MainActor
enum HUDCursorStack {
    private static var entries: [(owner: String, cursor: NSCursor)] = []
    private static var hasPushed = false

    static func set(_ cursor: NSCursor, owner: String) {
        entries.removeAll { $0.owner == owner }
        entries.append((owner: owner, cursor: cursor))
        sync()
    }

    static func clear(owner: String) {
        let before = entries.count
        entries.removeAll { $0.owner == owner }
        guard entries.count != before else { return }
        sync()
    }

    private static func sync() {
        if let top = entries.last {
            if hasPushed {
                top.cursor.set()
            } else {
                top.cursor.push()
                hasPushed = true
            }
        } else if hasPushed {
            NSCursor.pop()
            hasPushed = false
        }
    }
}

// MARK: - Shared Breathing Status LED (TimelineView-driven, zero Task.sleep races)

struct StatusPulseIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let color: Color
    let isBreathing: Bool
    var dotSize: CGFloat = 6.5
    var haloSize: CGFloat = 12
    var minHaloOpacity: Double = 0.12
    var maxHaloOpacity: Double = 0.42
    var minScale: CGFloat = 0.85
    var maxScale: CGFloat = 1.2

    var body: some View {
        let shouldAnimate = isBreathing && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { context in
            let wave: Double = {
                guard shouldAnimate else { return isBreathing ? 0.45 : 0 }
                let t = context.date.timeIntervalSinceReferenceDate
                return (sin(t * (.pi * 2.0 / 2.8)) + 1.0) * 0.5
            }()
            ZStack {
                Circle()
                    .fill(color.opacity(isBreathing ? (minHaloOpacity + (maxHaloOpacity - minHaloOpacity) * wave) : 0))
                    .frame(width: haloSize, height: haloSize)
                    .scaleEffect(shouldAnimate ? (minScale + (maxScale - minScale) * CGFloat(wave)) : 1.0)
                Circle()
                    .fill(color)
                    .frame(width: dotSize, height: dotSize)
            }
            .frame(width: haloSize, height: haloSize)
        }
    }
}

// MARK: - Subtle Bottom-Right Window Resize Grip Affordance

struct FlowLayoutChips: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 600
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(usedWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + rowSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

struct ResizeGripAffordance: View {
    var body: some View {
        Color.clear
            .frame(width: 12, height: 12)
            .allowsHitTesting(false)
    }
}
