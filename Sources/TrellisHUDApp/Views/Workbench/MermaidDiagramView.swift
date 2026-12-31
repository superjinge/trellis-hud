import AppKit
import SwiftUI
import TrellisCore
import WebKit

// MARK: - Vendored script

enum MermaidEngine {
    private static let fileName = "mermaid.min.js"
    private static let cachedScript: String? = loadScript()

    static func hasScript() -> Bool {
        scriptCandidates().contains { FileManager.default.isReadableFile(atPath: $0.path) }
    }

    static func scriptSource() -> String? {
        cachedScript
    }

    private static func loadScript() -> String? {
        guard let url = scriptCandidates().first(where: { FileManager.default.isReadableFile(atPath: $0.path) }) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func scriptCandidates() -> [URL] {
        var candidates: [URL] = []
        if let resource = Bundle.main.resourceURL {
            candidates.append(resource.appendingPathComponent("mermaid").appendingPathComponent(fileName))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("Resources/mermaid").appendingPathComponent(fileName))
        if let executable = Bundle.main.executableURL {
            var directory = executable.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(directory.appendingPathComponent("Resources/mermaid").appendingPathComponent(fileName))
                directory.deleteLastPathComponent()
            }
        }
        return candidates
    }
}

enum MermaidPage {
    /// One persistent page. The engine is parsed once; each diagram is a later `trellisRender` call.
    static func persistentHTML(script: String) -> String {
        let safeScript = script.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none';">
        <style>
          html, body { margin: 0; padding: 0; background: #ffffff; }
          body { overflow: hidden; }
          #wrap { display: block; width: max-content; margin: 0 auto; }
          svg { display: block; }
        </style>
        </head>
        <body>
        <div id="wrap"></div>
        <script>
        \(safeScript)
        </script>
        <script>
        const fontFamily = "-apple-system, BlinkMacSystemFont, 'PingFang SC', 'Hiragino Sans GB', sans-serif";
        function post(payload) {
          try { window.webkit.messageHandlers.trellis.postMessage(payload); } catch (e) {}
        }
        function backgroundFor(theme) {
          return theme === "dark" ? "#1c1c1e" : "#ffffff";
        }
        window.trellisRender = async function (code, theme, token) {
          const wrap = document.getElementById("wrap");
          if (wrap) wrap.innerHTML = "";
          try {
            const safeTheme = theme === "dark" ? "dark" : "default";
            document.body.style.background = backgroundFor(safeTheme);
            mermaid.initialize({
              startOnLoad: false,
              securityLevel: "strict",
              theme: safeTheme,
              fontFamily: fontFamily,
              flowchart: { useMaxWidth: false, htmlLabels: true }
            });
            const result = await mermaid.render("trellisDiagram" + token, code);
            if (!wrap) throw new Error("missing wrap");
            wrap.innerHTML = result.svg;
            const svg = wrap.querySelector("svg");
            if (!svg) throw new Error("no svg");
            const box = svg.viewBox && svg.viewBox.baseVal;
            const rect = svg.getBoundingClientRect();
            const width = Math.ceil((box && box.width) || rect.width || 0);
            const height = Math.ceil((box && box.height) || rect.height || 0);
            if (width < 24 || height < 24) throw new Error("empty diagram");
            svg.style.maxWidth = "none";
            svg.setAttribute("width", String(width));
            svg.setAttribute("height", String(height));
            svg.style.width = width + "px";
            svg.style.height = height + "px";
            post({ type: "size", width: width, height: height, token: token });
          } catch (err) {
            if (wrap) wrap.innerHTML = "";
            const message = (err && (err.str || err.message)) || err;
            post({ type: "error", message: String(message), token: token });
          }
        };
        try {
          mermaid.initialize({
            startOnLoad: false,
            securityLevel: "strict",
            theme: "default",
            fontFamily: fontFamily
          });
          post({ type: "ready", token: 0 });
        } catch (err) {
          post({ type: "error", message: String(err && err.message || err), token: 0 });
        }
        </script>
        </body>
        </html>
        """
    }

    static func jsonLiteral(_ value: String) -> String {
        let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")
    }
}

// MARK: - Image cache

@MainActor
enum MermaidDiagramCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 16
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    static func key(source: String, theme: String) -> String {
        theme + "\n" + source
    }

    static func image(source: String, theme: String) -> NSImage? {
        cache.object(forKey: key(source: source, theme: theme) as NSString)
    }

    static func store(_ image: NSImage, source: String, theme: String) {
        let cost = Int(max(1, image.size.width) * max(1, image.size.height) * 8)
        cache.setObject(image, forKey: key(source: source, theme: theme) as NSString, cost: cost)
    }
}

// MARK: - Shared offscreen renderer

enum MermaidRenderError: LocalizedError {
    case engineMissing
    case timedOut
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .engineMissing: return "engine missing"
        case .timedOut: return "timed out"
        case .failed(let message): return message
        }
    }
}

@MainActor
final class MermaidRenderService {
    static let shared = MermaidRenderService()

    private struct Waiter {
        let id: String
        let continuation: CheckedContinuation<NSImage, Error>
    }

    private static let maxDimensionPoints: CGFloat = 4096
    private static let maxSnapshotPixels: Double = 16_000_000
    private static let idleTeardownSeconds: Int = 300
    private static let stepTimeoutSeconds: Int = 12
    private static let settleMilliseconds: Int = 120

    private var state = RendererState()
    private var window: NSWindow?
    private var webView: WKWebView?
    private var inflight: [String: [Waiter]] = [:]
    private var jobMetaByKey: [String: (source: String, theme: String)] = [:]
    private var pendingImages: [Int: NSImage] = [:]
    private var timeoutTasks: [Int: Task<Void, Never>] = [:]
    private var settleTasks: [Int: Task<Void, Never>] = [:]
    private var idleTeardownTask: Task<Void, Never>?

    private init() {}

    func render(source: String, theme: String) async throws -> NSImage {
        let themeName = theme == "dark" ? "dark" : "default"
        if let cached = MermaidDiagramCache.image(source: source, theme: themeName) {
            return cached
        }
        let key = MermaidDiagramCache.key(source: source, theme: themeName)
        let waiterId = UUID().uuidString

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.idleTeardownTask?.cancel()
                self.idleTeardownTask = nil
                var waiters = self.inflight[key] ?? []
                let isFirst = waiters.isEmpty
                waiters.append(Waiter(id: waiterId, continuation: continuation))
                self.inflight[key] = waiters
                if isFirst {
                    self.jobMetaByKey[key] = (source: source, theme: themeName)
                }
                self.dispatch(.enqueue(key: key, source: source, theme: themeName))
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelWaiter(key: key, waiterId: waiterId)
            }
        }
    }

    private func cancelWaiter(key: String, waiterId: String) {
        guard var waiters = inflight[key],
              let idx = waiters.firstIndex(where: { $0.id == waiterId }) else {
            return
        }
        let waiter = waiters.remove(at: idx)
        if waiters.isEmpty {
            inflight.removeValue(forKey: key)
        } else {
            inflight[key] = waiters
        }
        waiter.continuation.resume(throwing: CancellationError())
        dispatch(.cancelWaiter(key: key, waiterId: waiterId))
    }

    private func dispatch(_ event: RendererEvent) {
        let effects = MermaidRenderMachine.reduce(state: &state, event: event)
        for effect in effects {
            execute(effect)
        }
    }

    private func execute(_ effect: RendererEffect) {
        switch effect {
        case .loadScript:
            Task { @MainActor in
                let html = await Task.detached(priority: .userInitiated) { () -> String? in
                    guard let script = MermaidEngine.scriptSource() else { return nil }
                    return MermaidPage.persistentHTML(script: script)
                }.value
                if let html {
                    self.dispatch(.scriptLoaded(html: html))
                } else {
                    self.dispatch(.scriptMissing)
                }
            }

        case .openWebView(let html):
            openWindow(html: html)

        case .evaluateJS(let token, let source, let theme):
            guard let webView else {
                dispatch(.processTerminated)
                return
            }
            applyChrome(theme: theme)
            let code = MermaidPage.jsonLiteral(source)
            let js = "window.trellisRender(\(code), \"\(theme)\", \(token))"
            webView.evaluateJavaScript(js) { _, error in
                guard let error else { return }
                Task { @MainActor in
                    self.dispatch(.jsEvaluateFailed(token: token, message: error.localizedDescription))
                }
            }

        case .scheduleSettle(let token, let size):
            let pointSize = clampedPointSize(for: size)
            let theme = state.phase.activeKey.flatMap { jobMetaByKey[$0]?.theme } ?? "default"
            window?.setContentSize(pointSize)
            webView?.frame = NSRect(origin: .zero, size: pointSize)
            applyChrome(theme: theme)
            window?.displayIfNeeded()
            settleTasks.removeValue(forKey: token)?.cancel()
            settleTasks[token] = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Self.settleMilliseconds))
                guard !Task.isCancelled else { return }
                self.settleTasks.removeValue(forKey: token)
                self.dispatch(.settleElapsed(token: token))
            }

        case .takeSnapshot(let token, let size):
            guard let webView else {
                dispatch(.processTerminated)
                return
            }
            let pointSize = clampedPointSize(for: size)
            let area = max(1.0, Double(pointSize.width) * Double(pointSize.height))
            let scale = min(2.0, sqrt(Self.maxSnapshotPixels / area))
            let snapshotPixelWidth = max(24.0, (Double(pointSize.width) * scale).rounded())

            let config = WKSnapshotConfiguration()
            config.rect = NSRect(origin: .zero, size: pointSize)
            config.snapshotWidth = NSNumber(value: snapshotPixelWidth)
            webView.takeSnapshot(with: config) { image, error in
                Task { @MainActor in
                    guard case .snapshotting(let activeToken, _, _) = self.state.phase,
                          activeToken == token else {
                        return
                    }
                    if let image, image.size.width > 20, image.size.height > 20 {
                        image.size = pointSize
                        self.pendingImages[token] = image
                        self.dispatch(.snapshotReady(token: token))
                    } else {
                        self.dispatch(
                            .snapshotFailed(token: token, message: error?.localizedDescription ?? "snapshot failed")
                        )
                    }
                }
            }

        case .armTimeout(let token, _):
            timeoutTasks.removeValue(forKey: token)?.cancel()
            timeoutTasks[token] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.stepTimeoutSeconds))
                guard !Task.isCancelled else { return }
                self.timeoutTasks.removeValue(forKey: token)
                self.dispatch(.timedOut(token: token))
            }

        case .cancelTimeout(let token):
            timeoutTasks.removeValue(forKey: token)?.cancel()
            settleTasks.removeValue(forKey: token)?.cancel()

        case .scheduleIdleTeardown:
            guard webView != nil else { return }
            idleTeardownTask?.cancel()
            idleTeardownTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(Self.idleTeardownSeconds))
                guard !Task.isCancelled else { return }
                self.idleTeardownTask = nil
                self.dispatch(.idleTeardownFired)
            }

        case .destroyWebView:
            destroyWindow()

        case .resolveJob(let key, let token):
            let image = pendingImages.removeValue(forKey: token)
            let meta = jobMetaByKey.removeValue(forKey: key)
            if let image {
                if let meta {
                    MermaidDiagramCache.store(image, source: meta.source, theme: meta.theme)
                }
                finish(key: key, result: .success(image))
            } else {
                finish(key: key, result: .failure(MermaidRenderError.failed("snapshot missing")))
            }

        case .failJob(let key, let message):
            jobMetaByKey.removeValue(forKey: key)
            let error: Error
            switch message {
            case "engine missing":
                error = MermaidRenderError.engineMissing
            case "timed out":
                error = MermaidRenderError.timedOut
            case "render cancelled":
                error = CancellationError()
            default:
                error = MermaidRenderError.failed(message)
            }
            finish(key: key, result: .failure(error))
        }
    }

    private func clampedPointSize(for size: CGSize) -> NSSize {
        let clampedWidth = min(max(24, size.width + 8), Self.maxDimensionPoints)
        let clampedHeight = min(max(24, size.height + 8), Self.maxDimensionPoints)
        return NSSize(width: clampedWidth, height: clampedHeight)
    }

    private func finish(key: String, result: Result<NSImage, Error>) {
        let waiters = inflight.removeValue(forKey: key) ?? []
        for waiter in waiters {
            waiter.continuation.resume(with: result)
        }
    }

    private func openWindow(html: String) {
        let controller = WKUserContentController()
        controller.add(MessageBridge.shared, name: "trellis")
        MessageBridge.shared.owner = self
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        webView.navigationDelegate = MessageBridge.shared
        webView.underPageBackgroundColor = .white
        webView.allowsMagnification = false

        let window = NSWindow(
            contentRect: NSRect(x: -32000, y: -32000, width: 900, height: 700),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.backgroundColor = .white
        window.contentView = webView
        window.orderBack(nil)
        self.window = window
        self.webView = webView
        webView.loadHTMLString(html, baseURL: nil)
    }

    fileprivate func handleWebContentProcessTerminated() {
        dispatch(.processTerminated)
    }

    private func applyChrome(theme: String) {
        let color: NSColor = theme == "dark"
            ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
            : .white
        window?.backgroundColor = color
        webView?.underPageBackgroundColor = color
    }

    fileprivate func handle(_ body: Any) {
        guard let payload = body as? [String: Any] else { return }
        let type = payload["type"] as? String ?? ""
        let token = Int(Self.number(payload["token"]))
        let activeToken = state.phase.activeToken ?? 0
        let signal = MermaidRenderSignalParser.parse(
            type: type,
            width: Self.number(payload["width"]),
            height: Self.number(payload["height"]),
            message: payload["message"] as? String ?? "",
            token: token,
            activeToken: activeToken
        )
        switch signal {
        case .ready:
            dispatch(.webViewReady(token: token))
        case .diagram(let width, let height):
            dispatch(.jsSize(token: token, size: CGSize(width: width, height: height)))
        case .failed(let message):
            dispatch(.jsError(token: token, message: message))
        case .ignore:
            break
        }
    }

    private func destroyWindow() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        for task in timeoutTasks.values { task.cancel() }
        timeoutTasks.removeAll()
        for task in settleTasks.values { task.cancel() }
        settleTasks.removeAll()
        pendingImages.removeAll()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "trellis")
        window?.orderOut(nil)
        window?.close()
        webView = nil
        window = nil
        if MessageBridge.shared.owner === self {
            MessageBridge.shared.owner = nil
        }
    }

    private static func number(_ value: Any?) -> Double {
        if let number = value as? NSNumber { return number.doubleValue }
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        return 0
    }
}

/// Bridges WKScriptMessageHandler and WKNavigationDelegate onto the main actor,
/// blocking all external navigations and surfacing WebContent crashes for clean recovery.
@MainActor
private final class MessageBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = MessageBridge()
    weak var owner: MermaidRenderService?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        owner?.handle(message.body)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        let urlString = navigationAction.request.url?.absoluteString
        let isInitialBlankLoad = navigationAction.navigationType == .other
            && (urlString == nil || urlString == "about:blank")
        return isInitialBlankLoad ? .allow : .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        owner?.handleWebContentProcessTerminated()
    }
}

// MARK: - Diagram card

struct MermaidDiagramView: View {
    let source: String
    let isChinese: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var columnWidth: CGFloat = 0
    /// 1 means “fit the reading column”. Larger values zoom in from that fit.
    @State private var zoom: Double = 1
    @State private var phase: Phase = .loading
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    private static let zoomStops: [Double] = [1, 1.25, 1.5, 2, 2.5, 3]

    private enum Phase: Equatable {
        case loading
        case ready(NSImage)
        case failed(String)
    }

    private var readyImage: NSImage? {
        if case .ready(let image) = phase {
            return image
        }
        return nil
    }

    private var isReady: Bool {
        readyImage != nil
    }

    private var themeName: String {
        colorScheme == .dark ? "dark" : "default"
    }

    private var renderKey: String {
        themeName + "\n" + source
    }

    var body: some View {
        Group {
            if case .failed(let message) = phase {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    MarkdownCodeBlockView(language: "mermaid", code: source, isChinese: isChinese)
                }
            } else {
                card
            }
        }
        .task(id: renderKey) {
            await loadDiagram()
        }
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            copied = false
        }
    }

    private func loadDiagram() async {
        if let cached = MermaidDiagramCache.image(source: source, theme: themeName) {
            phase = .ready(cached)
            return
        }
        phase = .loading
        zoom = 1
        guard MermaidEngine.hasScript() else {
            phase = .failed(isChinese
                ? "图表引擎不在应用包里，暂时显示源码。"
                : "Diagram engine is not in the app bundle. Showing the source.")
            return
        }
        do {
            let image = try await MermaidRenderService.shared.render(source: source, theme: themeName)
            guard !Task.isCancelled else { return }
            phase = .ready(image)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            phase = .failed(failureText(error.localizedDescription))
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(0.6)
            diagramContent
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: DiagramColumnWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(DiagramColumnWidthKey.self) { width in
            let next = width.rounded()
            guard next > 1, abs(next - columnWidth) >= 1 else { return }
            columnWidth = next
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.92), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private var diagramContent: some View {
        if let diagram = readyImage {
            diagramBody(diagram)
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 140)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text("mermaid")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            zoomControls
            copyButton
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
    }

    private var copyButton: some View {
        Button(action: copySource) {
            HStack(spacing: 3) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10))
                Text(copyLabel)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(copied ? Color.green : Color.primary.opacity(0.72))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
    }

    private var copyLabel: String {
        copied ? (isChinese ? "已复制" : "Copied") : (isChinese ? "复制" : "Copy")
    }

    private func fitScale(for image: NSImage) -> CGFloat {
        guard image.size.width > 1, columnWidth > 1 else { return 1 }
        return min(1, columnWidth / image.size.width)
    }

    private func diagramBody(_ image: NSImage) -> some View {
        let fit = fitScale(for: image)
        let width = max(1, image.size.width * fit * zoom)
        let height = max(1, image.size.height * fit * zoom)
        let fittedHeight = max(72, image.size.height * fit)
        let imageView = Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .frame(width: width, height: height)
            .accessibilityLabel(isChinese ? "流程图" : "Flowchart")

        return Group {
            if zoom > 1.01 {
                ScrollView([.horizontal, .vertical]) {
                    imageView
                }
                .frame(maxWidth: .infinity)
                .frame(height: min(max(fittedHeight, 180), 640))
            } else {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    imageView
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var zoomLabel: String {
        if abs(zoom - 1) < 0.02 {
            return isChinese ? "适应" : "Fit"
        }
        let basis = readyImage.map { Double(fitScale(for: $0)) } ?? 1
        return "\(Int((basis * zoom * 100).rounded()))%"
    }

    private var zoomControls: some View {
        HStack(spacing: 2) {
            zoomButton(
                systemImage: "minus.magnifyingglass",
                help: isChinese ? "缩小" : "Zoom out",
                disabled: !isReady || zoom <= 1.01
            ) {
                zoomOut()
            }
            Button {
                zoom = 1
            } label: {
                Text(zoomLabel)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary.opacity(isReady ? 0.8 : 0.35))
                    .frame(minWidth: 36)
            }
            .buttonStyle(.plain)
            .disabled(!isReady)
            .help(isChinese ? "适应阅读宽度" : "Fit to the reading width")
            zoomButton(
                systemImage: "plus.magnifyingglass",
                help: isChinese ? "放大" : "Zoom in",
                disabled: !isReady || zoom >= 2.99
            ) {
                zoomIn()
            }
        }
    }

    private func zoomButton(
        systemImage: String,
        help: String,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary.opacity(disabled ? 0.28 : 0.78))
                .frame(width: 22, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func zoomIn() {
        guard let next = Self.zoomStops.first(where: { $0 > zoom + 0.01 }) else { return }
        zoom = next
    }

    private func zoomOut() {
        guard let next = Self.zoomStops.last(where: { $0 < zoom - 0.01 }) else { return }
        zoom = next
    }

    private func failureText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let detail = firstLine.count > 160 ? String(firstLine.prefix(160)) + "…" : firstLine
        if isChinese {
            return detail.isEmpty
                ? "这张流程图渲染失败，先显示源码。"
                : "这张流程图渲染失败，先显示源码。\(detail)"
        }
        return detail.isEmpty
            ? "Couldn't render this diagram. Showing the source."
            : "Couldn't render this diagram. Showing the source. \(detail)"
    }

    private func copySource() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(source, forType: .string)
        resetTask?.cancel()
        copied = true
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

private struct DiagramColumnWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
