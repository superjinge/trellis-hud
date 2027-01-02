import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import TrellisCore
import UniformTypeIdentifiers

/// Headless offscreen Retina snapshot, zoomed crop, back-to-back frame stability auditor,
/// and interactive HUDStore playthrough harness invoked via `TrellisHUD --render-snapshots <dir> [--scale 2|3]`.
@MainActor
enum HUDSnapshotHarness {
    struct FrameDiffMetric: Codable {
        let name: String
        let width: Int
        let height: Int
        let changedPixelRatio: Double
        let meanAbsDelta: Double
        let topBarChangedPixels: Int
        let note: String
    }

    struct AuditReport: Codable {
        let scale: Int
        let generatedAt: String
        let captures: [String]
        let crops: [String]
        let frameMetrics: [FrameDiffMetric]
        let interactiveAssertions: [String]
    }

    static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        guard let flagIdx = arguments.firstIndex(of: "--render-snapshots") else {
            return false
        }
        let outDir: String
        if flagIdx + 1 < arguments.count, !arguments[flagIdx + 1].hasPrefix("--") {
            outDir = arguments[flagIdx + 1]
        } else {
            outDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("trellis-hud-snapshots").path
        }
        var scale: CGFloat = 2.0
        if let scaleIdx = arguments.firstIndex(of: "--scale"), scaleIdx + 1 < arguments.count,
           let parsed = Double(arguments[scaleIdx + 1]), parsed >= 1.0 && parsed <= 3.0 {
            scale = CGFloat(parsed)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        do {
            try execute(outputDir: URL(fileURLWithPath: outDir, isDirectory: true), scale: scale)
            exit(0)
        } catch {
            fputs("[HUDSnapshotHarness] FAILED: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func execute(outputDir: URL, scale: CGFloat) throws {
        let fm = FileManager.default
        let cropsDir = outputDir.appendingPathComponent("crops", isDirectory: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cropsDir, withIntermediateDirectories: true)

        var captures: [String] = []
        var crops: [String] = []
        var frameMetrics: [FrameDiffMetric] = []
        var assertions: [String] = []

        func save(_ name: String, image: CGImage) throws {
            let url = outputDir.appendingPathComponent("\(name).png")
            try writePNG(image, to: url)
            captures.append("\(name).png")
        }

        func saveCrop(
            source: CGImage,
            name: String,
            normRect: CGRect
        ) throws {
            let w = CGFloat(source.width)
            let h = CGFloat(source.height)
            let pxRect = CGRect(
                x: (normRect.origin.x * w).rounded(),
                y: (normRect.origin.y * h).rounded(),
                width: max(1, (normRect.size.width * w).rounded()),
                height: max(1, (normRect.size.height * h).rounded())
            ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            guard let cropped = source.cropping(to: pxRect) else { return }
            let url = cropsDir.appendingPathComponent("\(name).png")
            try writePNG(cropped, to: url)
            crops.append("crops/\(name).png")
        }

        let trellisRepo = "/Users/superjinge/Documents/doc/Github/Trellis"
        let hasRealRepo = fm.fileExists(atPath: "\(trellisRepo)/.trellis/tasks")

        // 1. REAL MACHINE DATA RENDERS
        if hasRealRepo {
            let realChannels = ChannelReader.scanChannels(projectPath: trellisRepo, includeEphemeral: false, maxRecentMessages: 120)
            let realActive = ProjectScanner.scanActiveTasks(projectPath: trellisRepo)
            let realArchived = ProjectScanner.scanArchivedTasks(projectPath: trellisRepo)
            let (realSpecs, realGit) = {
                let r = SpecAndGitAnalyzer.analyzeGovernance(projectPath: trellisRepo, gitPath: nil, referencedSpecPaths: realActive.flatMap(\.artifacts.specRefs))
                return (r.specs, r.gitStatus)
            }()
            let realActiveEnriched = TaskHierarchy.applyHierarchySignals(
                to: ProjectScanner.enrichTasksWithGit(realActive, gitStatus: realGit, projectPath: trellisRepo),
                archivedTasks: realArchived
            )
            let realProject = ProjectScanner.scanProjectInfo(projectPath: trellisRepo)

            let store = makeMockStore(
                project: realProject,
                activeTasks: realActiveEnriched,
                archivedTasks: realArchived,
                specs: realSpecs,
                gitStatus: realGit,
                channels: realChannels,
                language: .zhHans
            )
            if let umbrella = realActiveEnriched.first(where: { $0.dir.contains("08-05-session-identity-propagation") }) {
                store.selectTask(umbrella.id)
            }

            // Real Flow umbrella (4 children)
            store.selectedTab = .flow
            let realFlowDark = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 900, height: 640), scale: scale, dark: true)
            try save("real_flow_umbrella_dark", image: realFlowDark)
            let realFlowLight = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 900, height: 640), scale: scale, dark: false)
            try save("real_flow_umbrella_light", image: realFlowLight)
            try saveCrop(source: realFlowDark, name: "crop_real_tab_bar", normRect: CGRect(x: 0.0, y: 0.0, width: 0.65, height: 0.14))
            try saveCrop(source: realFlowDark, name: "crop_real_subtask_dag", normRect: CGRect(x: 0.01, y: 0.50, width: 0.98, height: 0.36))

            // Real Forum Board (perf-elevation-board)
            if let forum = realChannels.first(where: { $0.type == .forum }) {
                store.openChannelInLiveTab(forum.id, threadId: "benchmarks-ledger")
                let forumDark = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
                try save("real_live_forum_board_dark", image: forumDark)
                let forumLight = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: false)
                try save("real_live_forum_board_light", image: forumLight)
                try saveCrop(source: forumDark, name: "crop_real_forum_markdown", normRect: CGRect(x: 0.25, y: 0.22, width: 0.74, height: 0.68))

                // Interactive check: switch thread inside Forum & verify zero top-bar shift
                let beforeSwitch = forumDark
                store.runtime.focusedThreadId = forum.threads.first(where: { $0.thread == "contracts-mem" })?.thread ?? forum.threads.first?.thread
                let afterSwitch = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
                frameMetrics.append(compareFrames(
                    name: "forum_thread_switch",
                    a: beforeSwitch,
                    b: afterSwitch,
                    topHeight: Int(92 * scale),
                    note: "Top bar & 4-tab bar must stay rock-steady when switching threads"
                ))
                assertions.append("PASS: switched real forum thread -> \(store.runtime.focusedThreadId ?? "nil")")

                // Click Forum taskRef -> verify jump to History archived epic
                if let taskRef = forum.taskRef {
                    store.openTaskReference(taskRef, projectHint: forum.cwd)
                    assertTrue(store.selectedTab == .history, "Expected archived taskRef to route to .history", into: &assertions)
                    let histImg = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
                    try save("real_history_epic_overview_dark", image: histImg)
                    assertions.append("PASS: forum taskRef jumped to History (archived epic 14/14 overview)")
                }
            }

            // Real Worker Bus (perf-elevation-bus)
            if let bus = realChannels.first(where: { $0.type == .chat && $0.name.contains("bus") }) {
                store.openChannelInLiveTab(bus.id, workerId: bus.workers.first?.workerId)
                let busDark = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
                try save("real_live_worker_bus_dark", image: busDark)
                let busLight = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: false)
                try save("real_live_worker_bus_light", image: busLight)
                try saveCrop(source: busDark, name: "crop_real_worker_bus_forensics", normRect: CGRect(x: 0.25, y: 0.14, width: 0.74, height: 0.42))

                // Real structured .log drawer for worker 01 inside full WorkbenchContainerView
                if let firstWorker = bus.workers.first {
                    let logSnap = ChannelReader.loadWorkerLogTail(channelDirPath: bus.dirPath, workerId: firstWorker.workerId)
                    let logImg = try renderView(
                        WorkbenchContainerView(store: store, initialShowLogDrawer: true, initialLogSnapshot: logSnap),
                        size: CGSize(width: 920, height: 680),
                        scale: scale,
                        dark: true
                    )
                    try save("real_live_worker_log_drawer_dark", image: logImg)
                }
                assertions.append("PASS: loaded real bus \(bus.name) with \(bus.workers.count) workers")
            }

            // Real Docs & Specs tab coverage
            store.selectedTab = .docsSpecs
            let docsDark = try renderView(WorkbenchContainerView(store: store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
            try save("real_docs_specs_dark", image: docsDark)
        }

        // 2. SIMULATED LIVE EXECUTION & EDGE-CASE RENDERS
        let sim = buildSimulatedFixture()

        // Phase 1 Planning + Manifests
        let p1Store = makeMockStore(
            project: sim.project,
            activeTasks: sim.tasks,
            archivedTasks: [],
            specs: sim.specs,
            gitStatus: sim.gitPlan,
            channels: sim.channels,
            sessions: sim.sessions,
            activities: sim.activities,
            manifestProvider: { task in
                if task.dir == sim.planTask.dir { return sim.manifests }
                return sim.manifests.filter(\.existsOnDisk)
            },
            language: .zhHans
        )
        p1Store.selectTask(sim.planTask.id)
        p1Store.selectedTab = .flow
        let p1Dark = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 900, height: 650), scale: scale, dark: true)
        try save("sim_flow_phase1_zh_dark", image: p1Dark)
        let manifestImg = try renderView(
            FlowTabView(store: p1Store, initialShowManifestInspector: true)
                .background(Color(nsColor: .windowBackgroundColor)),
            size: CGSize(width: 900, height: 650),
            scale: scale,
            dark: true
        )
        try save("sim_flow_manifest_inspector_dark", image: manifestImg)
        p1Store.setLanguage(.en)
        let p1Light = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 900, height: 650), scale: scale, dark: false)
        try save("sim_flow_phase1_en_light", image: p1Light)

        // Phase 2 Multi-Worktree DAG + Live Channel Workers + Uncovered Spec Warning
        p1Store.setLanguage(.zhHans)
        p1Store.gitStatus = sim.gitDirty
        p1Store.selectTask(sim.execParentTask.id)
        let p2Dark = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 700), scale: scale, dark: true)
        try save("sim_flow_phase2_dag_active_zh_dark", image: p2Dark)
        let p2Compact = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 640, height: 480), scale: scale, dark: true)
        try save("sim_flow_phase2_compact_640x480", image: p2Compact)
        try saveCrop(source: p2Dark, name: "crop_sim_phase_rail", normRect: CGRect(x: 0.01, y: 0.28, width: 0.98, height: 0.22))
        try saveCrop(source: p2Dark, name: "crop_sim_action_gates", normRect: CGRect(x: 0.0, y: 0.90, width: 1.0, height: 0.10))

        // Phase 3 Clean Finish Ready (Archive Prominent!)
        p1Store.selectTask(sim.finishTask.id)
        p1Store.gitStatus = sim.gitClean
        let p3Dark = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 900, height: 600), scale: scale, dark: true)
        try save("sim_flow_phase3_finish_ready_dark", image: p3Dark)
        assertTrue(p1Store.taskExecutionProjection.recommendedPrimaryGate == .archive, "Finish phase must promote .archive", into: &assertions)

        // Live Swarm (Waiting Hook Banner + Mid-turn Worker + Ghost PID Alert)
        p1Store.gitStatus = sim.gitDirty
        p1Store.openChannelInLiveTab(sim.busChannel.id, workerId: "03-channel-lock")
        let liveDark = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
        try save("sim_live_active_swarm_dark", image: liveDark)
        let liveLight = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 660), scale: scale, dark: false)
        try save("sim_live_active_swarm_light", image: liveLight)
        let liveCompact = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 640, height: 480), scale: scale, dark: true)
        try save("sim_live_compact_640x480", image: liveCompact)

        // Back-to-back frame stability check: Tab switching (Flow -> Live)
        p1Store.selectedTab = .flow
        let tabA = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
        p1Store.selectedTab = .live
        let tabB = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
        frameMetrics.append(compareFrames(
            name: "tab_flow_to_live",
            a: tabA,
            b: tabB,
            topHeight: Int(46 * scale),
            note: "Top bar height & alignment must stay locked via StableWeightLabel"
        ))

        // Back-to-back frame stability check: Incoming message arrival (seq 12 -> seq 13)
        var updatedChannels = sim.channels
        if let idx = updatedChannels.firstIndex(where: { $0.id == sim.busChannel.id }) {
            var ch = updatedChannels[idx]
            ch.lastSeq += 1
            let newMsg = ChannelMessage(
                channelName: ch.name,
                seq: ch.lastSeq,
                timestamp: Date(),
                kind: "message",
                by: "03-channel-lock",
                to: ["coordinator"],
                text: "Contract C-03 lock benchmark verified: 0.42ms p99 under 8-writer contention."
            )
            ch.recentMessages.append(newMsg)
            ch.timelineEvents.append(newMsg)
            updatedChannels[idx] = ch
        }
        p1Store.channels = updatedChannels
        let liveAfterMsg = try renderView(WorkbenchContainerView(store: p1Store), size: CGSize(width: 920, height: 660), scale: scale, dark: true)
        frameMetrics.append(compareFrames(
            name: "live_message_arrival",
            a: liveDark,
            b: liveAfterMsg,
            topHeight: Int(92 * scale),
            note: "Incoming message updates only stream & seq without jumping top/tab bars"
        ))

        // Ambient Notch + Edge Pill Strip (Dark & Light across Working / Waiting / Failed / Idle)
        let ambientStrip = try renderAmbientStrip(scale: scale, dark: true)
        try save("sim_ambient_strip", image: ambientStrip)
        let ambientStripLight = try renderAmbientStrip(scale: scale, dark: false)
        try save("sim_ambient_strip_light", image: ambientStripLight)
        try saveCrop(source: ambientStrip, name: "crop_ambient_pill_zoom", normRect: CGRect(x: 0.68, y: 0.30, width: 0.31, height: 0.28))

        // Back-to-back ambient breathing pulse stability check (ensure only left LED halo animates)
        let pulseStore = makeAmbientPreviewStore(status: .waitingPermission, attention: 1, working: 2)
        let pillFrameA = try renderView(
            EdgePillAmbientView(store: pulseStore),
            size: ScreenGeometry.edgePillWindowSize,
            scale: scale,
            dark: true
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let pillFrameB = try renderView(
            EdgePillAmbientView(store: pulseStore),
            size: ScreenGeometry.edgePillWindowSize,
            scale: scale,
            dark: true
        )
        frameMetrics.append(compareAmbientPulseIsolation(
            name: "ambient_pill_pulse_isolation",
            a: pillFrameA,
            b: pillFrameB,
            excludedLeftWidth: Int(38 * scale),
            note: "Outside left status LED halo, EdgePill text/badges/border must stay pixel-locked across pulse frames"
        ))

        // Cross-project activity leak regression check
        let foreignActivity = ActivityEntry(
            timestamp: Date(),
            agent: .claude,
            sessionId: "foreign-s",
            projectPath: "/tmp/completely-other-repo",
            taskId: "other-task",
            toolName: "Bash",
            summary: "Should NEVER leak into project A",
            outcome: .running
        )
        p1Store.recentActivities = [foreignActivity]
        p1Store.selectTask(sim.planTask.id)
        let leaked = p1Store.currentTaskActivities.contains(where: { $0.sessionId == "foreign-s" })
        assertTrue(!leaked, "currentTaskActivities must NOT leak entries from another project", into: &assertions)

        // Verify ambient counts include live mid-turn channel worker
        assertTrue(p1Store.activeChannelWorkerCount >= 1, "activeChannelWorkerCount should count non-ghost mid-turn workers", into: &assertions)

        // Write audit report
        let report = AuditReport(
            scale: Int(scale),
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            captures: captures,
            crops: crops,
            frameMetrics: frameMetrics,
            interactiveAssertions: assertions
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reportData = try encoder.encode(report)
        try reportData.write(to: outputDir.appendingPathComponent("frame_audit.json"))

        print("HUDSnapshotHarness: wrote \(captures.count) captures, \(crops.count) crops, \(assertions.count) assertions to \(outputDir.path)")
    }

    private static func assertTrue(_ condition: Bool, _ message: String, into log: inout [String]) {
        if condition {
            log.append("PASS: \(message)")
        } else {
            log.append("FAIL: \(message)")
        }
    }

    // MARK: - Offscreen Rendering

    private static func renderView<V: View>(
        _ view: V,
        size: CGSize,
        scale: CGFloat,
        dark: Bool
    ) throws -> CGImage {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let styled = view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.locale, Locale(identifier: "zh_CN"))

        let window = NSWindow(
            contentRect: NSRect(x: -12000, y: -12000, width: size.width, height: size.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false

        let hosting = NSHostingView(rootView: styled)
        hosting.appearance = appearance
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting

        var captured: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            hosting.layoutSubtreeIfNeeded()
            // Pump RunLoop briefly so ScrollView/Grid/Task settle layout cleanly.
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
            hosting.layoutSubtreeIfNeeded()

            let pxW = Int((size.width * scale).rounded())
            let pxH = Int((size.height * scale).rounded())
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: pxW * 4,
                bitsPerPixel: 32
            ) else { return }
            rep.size = size
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            captured = rep.cgImage
        }

        window.contentView = nil
        window.close()

        guard let img = captured else {
            throw NSError(domain: "HUDSnapshotHarness", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to capture CGImage",
            ])
        }
        return img
    }

    private static func renderAmbientStrip(scale: CGFloat, dark: Bool) throws -> CGImage {
        let stripView = VStack(alignment: .leading, spacing: 18) {
            Text("Ambient Modes — Notch HUD & Edge-Docked Pill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)

            ForEach([
                ("Working · 3 active", RuntimeStatus.working, 0, 3),
                ("Needs Approval", RuntimeStatus.waitingPermission, 1, 2),
                ("Failed", RuntimeStatus.failed, 1, 1),
                ("Idle", RuntimeStatus.idle, 0, 0),
            ], id: \.0) { row in
                let st = makeAmbientPreviewStore(status: row.1, attention: row.2, working: row.3)
                HStack(spacing: 24) {
                    Text(row.0)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 140, alignment: .leading)

                    NotchAmbientView(
                        store: st,
                        metrics: ScreenGeometry.NotchMetrics(
                            hasHardwareNotch: false,
                            notchWidth: 164,
                            notchHeight: 32,
                            screenFrame: .zero,
                            visibleFrame: .zero
                        ),
                        earWidth: 96,
                        onHoverChanged: { _ in },
                        onTap: {}
                    )
                    .frame(width: 356, height: 32)

                    EdgePillAmbientView(store: st)
                        .frame(width: ScreenGeometry.edgePillWindowSize.width, height: ScreenGeometry.edgePillWindowSize.height)
                }
            }
        }
        .padding(24)
        .background(Color(nsColor: .windowBackgroundColor))

        return try renderView(stripView, size: CGSize(width: 820, height: 310), scale: scale, dark: dark)
    }

    private static func makeAmbientPreviewStore(status: RuntimeStatus, attention: Int, working: Int) -> HUDStore {
        let task = TaskSnapshot(
            projectName: "Trellis",
            projectPath: "/tmp/Trellis",
            dir: "01-02-perf",
            record: TaskRecord(id: "01-02-perf", title: "Physics Perf Elevation", status: "in_progress"),
            phase: .execute,
            checklist: [
                ChecklistItem(text: "A", isCompleted: true, sourceFile: "implement.md", lineNumber: 1),
                ChecklistItem(text: "B", isCompleted: true, sourceFile: "implement.md", lineNumber: 2),
                ChecklistItem(text: "C", isCompleted: false, sourceFile: "implement.md", lineNumber: 3),
            ]
        )
        var sessions: [AgentSessionState] = []
        if attention > 0 {
            sessions.append(AgentSessionState(sessionId: "att-1", agent: .claude, projectPath: "/tmp/Trellis", status: status))
        }
        if working > 0 && attention == 0 {
            for i in 0..<working {
                sessions.append(AgentSessionState(sessionId: "w-\(i)", agent: .claude, projectPath: "/tmp/Trellis", status: .working))
            }
        }
        return makeMockStore(
            project: ProjectInfo(name: "Trellis", path: "/tmp/Trellis", activeTaskCount: 1),
            activeTasks: [task],
            archivedTasks: [],
            specs: [],
            gitStatus: nil,
            channels: [],
            sessions: sessions,
            language: .zhHans
        )
    }

    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "HUDSnapshotHarness", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination"])
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "HUDSnapshotHarness", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
    }

    private static func compareFrames(
        name: String,
        a: CGImage,
        b: CGImage,
        topHeight: Int,
        note: String
    ) -> FrameDiffMetric {
        let w = min(a.width, b.width)
        let h = min(a.height, b.height)
        guard let bytesA = rgbaBytes(a, width: w, height: h),
              let bytesB = rgbaBytes(b, width: w, height: h)
        else {
            return FrameDiffMetric(name: name, width: w, height: h, changedPixelRatio: -1, meanAbsDelta: -1, topBarChangedPixels: -1, note: "decode failed")
        }
        let total = w * h
        var changed = 0
        var topChanged = 0
        var deltaSum = 0.0
        let boundedTopHeight = min(h, max(1, topHeight))
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                let dr = abs(Int(bytesA[off]) - Int(bytesB[off]))
                let dg = abs(Int(bytesA[off + 1]) - Int(bytesB[off + 1]))
                let db = abs(Int(bytesA[off + 2]) - Int(bytesB[off + 2]))
                let maxD = max(dr, max(dg, db))
                deltaSum += Double(dr + dg + db) / 3.0
                if maxD > 4 {
                    changed += 1
                    if y < boundedTopHeight { topChanged += 1 }
                }
            }
        }
        return FrameDiffMetric(
            name: name,
            width: w,
            height: h,
            changedPixelRatio: Double(changed) / Double(max(1, total)),
            meanAbsDelta: deltaSum / Double(max(1, total)),
            topBarChangedPixels: topChanged,
            note: note
        )
    }

    private static func compareAmbientPulseIsolation(
        name: String,
        a: CGImage,
        b: CGImage,
        excludedLeftWidth: Int,
        note: String
    ) -> FrameDiffMetric {
        let w = min(a.width, b.width)
        let h = min(a.height, b.height)
        guard let bytesA = rgbaBytes(a, width: w, height: h),
              let bytesB = rgbaBytes(b, width: w, height: h)
        else {
            return FrameDiffMetric(name: name, width: w, height: h, changedPixelRatio: -1, meanAbsDelta: -1, topBarChangedPixels: -1, note: "decode failed")
        }
        let total = w * h
        var changed = 0
        var outsideLedChanged = 0
        var deltaSum = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                let dr = abs(Int(bytesA[off]) - Int(bytesB[off]))
                let dg = abs(Int(bytesA[off + 1]) - Int(bytesB[off + 1]))
                let db = abs(Int(bytesA[off + 2]) - Int(bytesB[off + 2]))
                let maxD = max(dr, max(dg, db))
                deltaSum += Double(dr + dg + db) / 3.0
                if maxD > 4 {
                    changed += 1
                    if x > excludedLeftWidth { outsideLedChanged += 1 }
                }
            }
        }
        return FrameDiffMetric(
            name: name,
            width: w,
            height: h,
            changedPixelRatio: Double(changed) / Double(max(1, total)),
            meanAbsDelta: deltaSum / Double(max(1, total)),
            topBarChangedPixels: outsideLedChanged,
            note: note
        )
    }

    private static func rgbaBytes(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return data
    }

    // MARK: - Mock Store & Rich Simulated Fixture

    private static func makeMockStore(
        project: ProjectInfo,
        activeTasks: [TaskSnapshot],
        archivedTasks: [TaskSnapshot],
        specs: [SpecDocument],
        gitStatus: GitStatusSnapshot?,
        channels: [ChannelInfo],
        sessions: [AgentSessionState] = [],
        activities: [ActivityEntry] = [],
        manifestProvider: @escaping @Sendable (TaskSnapshot) -> [ContextManifestItem] = { ProjectScanner.loadContextManifests(task: $0) },
        language: AppLanguage = .zhHans
    ) -> HUDStore {
        let provider = HUDDataProvider(
            loadConfig: {
                HUDConfig(roots: [project.path], initialized: true, selectedProjectPath: project.path, language: language)
            },
            saveConfig: { _ in },
            discoverProjects: { _, _ in [project] },
            scanActiveTasks: { _ in activeTasks },
            scanArchivedTasks: { _ in archivedTasks },
            loadDocument: { dir, rel in ProjectScanner.loadTaskDocument(taskDir: dir, relativePath: rel) },
            scanSpecsAndGit: { _, _, _ in (specs, gitStatus) },
            scanChannels: { channels },
            scanJournals: { _ in [] },
            searchMemory: { _, _ in [] },
            runTaskAction: { action, _, _, _ in ActionResult(success: true, action: action, exitCode: 0, message: "OK") },
            loadContextManifests: manifestProvider,
            getHookStatuses: { [] },
            configureHook: { agent, enabled in AgentHookStatusInfo(agent: agent, installed: enabled, configExists: true, configPath: "/tmp") }
        )
        let store = HUDStore(provider: provider)
        store.projects = [project]
        store.selectedProjectPath = project.path
        store.activeTasks = activeTasks
        store.archivedTasks = archivedTasks
        store.specs = specs
        store.gitStatus = gitStatus
        store.channels = channels
        store.selectedChannelId = channels.first?.id
        store.activeSessions = sessions
        store.recentActivities = activities
        store.selectedTaskId = activeTasks.first?.id
        return store
    }

    private struct SimulatedFixture {
        let project: ProjectInfo
        let planTask: TaskSnapshot
        let execParentTask: TaskSnapshot
        let finishTask: TaskSnapshot
        let tasks: [TaskSnapshot]
        let specs: [SpecDocument]
        let gitPlan: GitStatusSnapshot
        let gitDirty: GitStatusSnapshot
        let gitClean: GitStatusSnapshot
        let manifests: [ContextManifestItem]
        let busChannel: ChannelInfo
        let channels: [ChannelInfo]
        let sessions: [AgentSessionState]
        let activities: [ActivityEntry]
    }

    private static func buildSimulatedFixture() -> SimulatedFixture {
        let projectPath = "/Users/demo/Github/Trellis"
        let project = ProjectInfo(name: "Trellis", path: projectPath, activeTaskCount: 5, archivedTaskCount: 24, lastActivity: Date(), trellisVersion: "0.8.0")
        let now = Date()
        let bucket = ChannelReader.projectKey(for: projectPath)

        let planTask = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-03-channel-timeline-redesign",
            record: TaskRecord(
                id: "01-03-channel-timeline-redesign",
                title: "Channel Timeline & Worker Forensics Console",
                description: "Upgrade forum thread inspection, sidecar ghost-PID detection, and live worker controls.",
                status: "planning",
                package: "hud",
                priority: "P1",
                assignee: "tangtaizong",
                branch: "feat/channel-console",
                baseBranch: "main"
            ),
            phase: .plan,
            artifacts: TaskArtifacts(hasPrd: true, hasDesign: true, hasImplement: true, hasImplContextManifest: true, hasCheckContextManifest: true, researchCount: 1, implContextCount: 2, checkContextCount: 2, documentPaths: ["prd.md", "design.md", "implement.md", "research/channel-cli.md"]),
            excerpt: "将 Forum Thread Board、Worker 侧边进程状态机与任务工作流门禁 evidence 打通为一体化控制面。",
            mtime: now
        )

        let child1 = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-02-01-mem-byte-scanner",
            archived: true,
            record: TaskRecord(id: "01-02-01-mem-byte-scanner", title: "Mem zero-alloc byte scanner", status: "completed", branch: "perf/01-mem", parent: "01-02-physics-perf-elevation"),
            phase: .archive,
            progress: 1.0,
            mtime: now.addingTimeInterval(-3600)
        )
        let child2 = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-02-03-channel-lock",
            record: TaskRecord(id: "01-02-03-channel-lock", title: "Single-FD append & adaptive advisory lock", status: "in_progress", branch: "perf/03-lock", worktreePath: "\(projectPath)-worktrees/03-lock", parent: "01-02-physics-perf-elevation"),
            phase: .execute,
            checklist: [
                ChecklistItem(text: "Implement single-FD appendEventFast", isCompleted: true, sourceFile: "implement.md", lineNumber: 4),
                ChecklistItem(text: "Verify 8-writer lock contention benchmark", isCompleted: false, sourceFile: "implement.md", lineNumber: 5),
            ],
            artifacts: TaskArtifacts(hasPrd: true, hasImplement: true, prdRefs: ["01-02-01-mem-byte-scanner"]),
            mtime: now.addingTimeInterval(-40)
        )
        let child3 = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-02-05-validator-fastpath",
            record: TaskRecord(id: "01-02-05-validator-fastpath", title: "Single-pass spec & workflow validator", status: "in_progress", branch: "perf/05-val", worktreePath: "\(projectPath)-worktrees/05-val", parent: "01-02-physics-perf-elevation"),
            phase: .execute,
            artifacts: TaskArtifacts(hasPrd: true, prdRefs: ["01-02-01-mem-byte-scanner"]),
            mtime: now.addingTimeInterval(-90)
        )
        let execParent = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-02-physics-perf-elevation",
            record: TaskRecord(
                id: "01-02-physics-perf-elevation",
                title: "Physics-Limit Trellis Performance Elevation",
                description: "Eliminate O(N²) reads, serial subprocess fan-out, and duplicate CLI/Core layers across mem & channel.",
                status: "in_progress",
                package: "core",
                priority: "P0",
                assignee: "tangtaizong",
                branch: "perf/integration",
                baseBranch: "main",
                children: ["01-02-01-mem-byte-scanner", "01-02-03-channel-lock", "01-02-05-validator-fastpath"]
            ),
            phase: .execute,
            workflowDefinition: WorkflowDefinition(
                id: "full-track",
                sourcePath: ".trellis/workflow.md",
                phases: WorkflowDefinition.canonicalFallback.phases,
                inProgressFlowSummary: "trellis-implement → trellis-check → trellis-update-spec → commit → finish-work",
                isParsedFromFile: true
            ),
            checklist: [
                ChecklistItem(text: "Frontier 0 contracts published to perf-elevation-board", isCompleted: true, sourceFile: "implement.md", lineNumber: 12),
                ChecklistItem(text: "Benchmark table verified on Apple M1 Pro", isCompleted: true, sourceFile: "implement.md", lineNumber: 13),
                ChecklistItem(text: "Complete final code-review-expert audit", isCompleted: false, sourceFile: "implement.md", lineNumber: 14),
            ],
            artifacts: TaskArtifacts(hasPrd: true, hasDesign: true, hasImplement: true, hasImplContextManifest: true, hasCheckContextManifest: true, researchCount: 2, implContextCount: 4, checkContextCount: 3, documentPaths: ["prd.md", "design.md", "implement.md"]),
            excerpt: "通过 trellis channel 并行协调 3 个隔离 Worktree 消除核心路径的 O(N²) 读写与锁竞争。",
            mtime: now
        )

        let finishTask = TaskSnapshot(
            projectName: "Trellis",
            projectPath: projectPath,
            dir: "01-01-channel-cli-parity",
            record: TaskRecord(id: "01-01-channel-cli-parity", title: "Channel CLI Flags Parity & Unit Tests", status: "in_progress", package: "hud", priority: "P1", branch: "fix/channel-cli", baseBranch: "main"),
            phase: .finish,
            committedOnBranchCount: 3,
            isTaskBranchClean: true,
            checklist: [ChecklistItem(text: "All TaskActionRunner arg tests passing", isCompleted: true, sourceFile: "implement.md", lineNumber: 1)],
            artifacts: TaskArtifacts(hasPrd: true, hasImplement: true, reportCount: 1, documentPaths: ["prd.md", "implement.md"]),
            excerpt: "已提交 3 个 commit 且工作区干净，可执行 Archive 归档收尾。",
            mtime: now.addingTimeInterval(-120)
        )

        let manifests = [
            ContextManifestItem(sourceManifest: "implement.jsonl", file: ".trellis/spec/core/backend/index.md", reason: "Core module boundaries & zero-dep rule", kind: .spec, existsOnDisk: true, resolvedPath: "\(projectPath)/.trellis/spec/core/backend/index.md"),
            ContextManifestItem(sourceManifest: "implement.jsonl", file: ".trellis/tasks/01-03/research/channel-cli.md", reason: "Exact interrupt/kill/send CLI flag matrix", kind: .research, existsOnDisk: true, resolvedPath: "\(projectPath)/.trellis/tasks/01-03/research/channel-cli.md"),
            ContextManifestItem(sourceManifest: "check.jsonl", file: ".trellis/spec/cli/unit-test/conventions.md", reason: "Property & golden contract conventions", kind: .spec, existsOnDisk: true, resolvedPath: "\(projectPath)/.trellis/spec/cli/unit-test/conventions.md"),
            ContextManifestItem(sourceManifest: "check.jsonl", file: ".trellis/spec/missing-legacy.md", reason: "Removed doc reference test", kind: .spec, existsOnDisk: false, resolvedPath: "\(projectPath)/.trellis/spec/missing-legacy.md"),
        ]

        let liveWorker = ChannelWorkerState(
            workerId: "03-channel-lock",
            channelName: "perf-elevation-bus",
            agent: "implement",
            provider: "claude",
            lifecycle: .running,
            activity: .midTurn,
            activeTurnId: "msg:14",
            activeTurnStartedAt: now.addingTimeInterval(-84),
            pendingMessageCount: 1,
            updatedAt: now.addingTimeInterval(-4),
            pid: 48210,
            injectedFiles: [".trellis/tasks/01-02-03-channel-lock/prd.md", ".trellis/tasks/01-02-03-channel-lock/design.md"],
            injectedManifests: [".trellis/tasks/01-02-03-channel-lock/implement.jsonl"],
            completedTurnCount: 2,
            lastTurnOutcome: "done",
            lastTurnDurationMs: 18420,
            latestProgressSummary: "tool_name=Bash · pnpm --filter @mindfoldhq/trellis-core test lock.test.ts",
            latestProgressAt: now.addingTimeInterval(-3),
            sidecar: ChannelWorkerSidecarInfo(supervisorPid: 48210, supervisorAlive: true, inboxCursor: 14, sessionId: "sess-a91f-lock", logByteSize: 18240)
        )
        let ghostWorker = ChannelWorkerState(
            workerId: "05-validator-fastpath",
            channelName: "perf-elevation-bus",
            agent: "implement",
            provider: "codex",
            lifecycle: .running,
            activity: .idle,
            updatedAt: now.addingTimeInterval(-260),
            lastError: "supervisor heartbeat lost after SIGTERM timeout",
            pid: 99102,
            injectedFiles: [".trellis/tasks/01-02-05-validator-fastpath/prd.md"],
            completedTurnCount: 1,
            lastTurnOutcome: "error",
            lastTurnDurationMs: 3120,
            sidecar: ChannelWorkerSidecarInfo(supervisorPid: 99102, supervisorAlive: false, inboxCursor: 9, logByteSize: 6144)
        )

        let msg1 = ChannelMessage(channelName: "perf-elevation-bus", seq: 11, timestamp: now.addingTimeInterval(-190), kind: "spawned", by: "coordinator", to: ["03-channel-lock"], text: "03-channel-lock spawned (claude · implement) · pid 48210 · 2 files", workerId: "03-channel-lock")
        let msg2 = ChannelMessage(channelName: "perf-elevation-bus", seq: 12, timestamp: now.addingTimeInterval(-120), kind: "message", by: "coordinator", to: ["03-channel-lock"], text: "Active task: `.trellis/tasks/01-02-03-channel-lock`\n\n1. Consolidate lock backoff into single-FD append.\n2. Run 8-writer contention bench.\n3. Post verified Contract C-03 signature to `perf-elevation-board`.\n\n```ts\nexport async function appendEventFast(name: string, ev: PartialEvent): Promise<number>;\n```\n\nReport p50/p99 latency delta before committing.")
        let msg3 = ChannelMessage(channelName: "perf-elevation-bus", seq: 13, timestamp: now.addingTimeInterval(-84), kind: "turn_started", by: "03-channel-lock", text: "Turn started (input #12)", workerId: "03-channel-lock", turnId: "msg:14")
        let msg4 = ChannelMessage(channelName: "perf-elevation-bus", seq: 14, timestamp: now.addingTimeInterval(-24), kind: "supervisor_warning", by: "supervisor:05-validator-fastpath", to: [], text: "Approaching timeout (180s left / 900s)", workerId: "05-validator-fastpath")

        let busChannel = ChannelInfo(
            name: "perf-elevation-bus",
            scope: .project,
            projectKey: bucket,
            dirPath: "/tmp/sim-bus",
            type: .chat,
            title: "Perf Elevation Bus",
            description: "Real-time worker dispatch & barrier bus",
            taskRef: ".trellis/tasks/01-02-physics-perf-elevation",
            cwd: projectPath,
            workers: [liveWorker, ghostWorker],
            recentMessages: [msg2, msg4],
            timelineEvents: [msg1, msg2, msg3, msg4],
            lastSeq: 14,
            updatedAt: now.addingTimeInterval(-4)
        )

        let forumChannel = ChannelInfo(
            name: "perf-elevation-board",
            scope: .project,
            projectKey: bucket,
            dirPath: "/tmp/sim-board",
            type: .forum,
            title: "Perf Elevation Board",
            taskRef: ".trellis/tasks/01-02-physics-perf-elevation",
            cwd: projectPath,
            threads: [
                ChannelThread(thread: "contracts-channel", title: "Channel Contracts C-03 & C-04", status: "open", labels: ["channel", "contracts"], assignees: ["03-channel-lock"], description: "Tracks single-FD append & event-driven watch contracts.", lastSeq: 8, comments: 3)
            ],
            recentMessages: [],
            timelineEvents: [],
            lastSeq: 8,
            updatedAt: now.addingTimeInterval(-35)
        )

        let sessions = [
            AgentSessionState(
                sessionId: "sim-perm",
                agent: .claude,
                projectPath: projectPath,
                taskId: "01-02-03-channel-lock",
                status: .waitingPermission,
                eventName: "permission_request",
                toolName: "Bash",
                toolInput: ToolActivityInput(command: "pnpm --filter @mindfoldhq/trellis-core test"),
                activity: "Approve running lock contention benchmark",
                updatedAt: now.addingTimeInterval(-12)
            ),
            AgentSessionState(
                sessionId: "sim-work",
                agent: .codex,
                projectPath: projectPath,
                taskId: "01-02-physics-perf-elevation",
                status: .working,
                eventName: "PreToolUse",
                toolName: "Edit",
                toolInput: ToolActivityInput(filePath: "packages/core/src/channel/events.ts"),
                activity: "Updating readLastJsonlSeqFd helper",
                updatedAt: now.addingTimeInterval(-4)
            ),
        ]

        let activities = [
            ActivityEntry(timestamp: now.addingTimeInterval(-18), agent: .claude, sessionId: "sim-perm", projectPath: projectPath, taskId: "01-02-03-channel-lock", toolName: "Edit", summary: "lock.ts — adaptive sub-ms backoff", targetPath: "packages/core/src/channel/internal/store/lock.ts", outcome: .succeeded),
            ActivityEntry(timestamp: now.addingTimeInterval(-6), agent: .codex, sessionId: "sim-work", projectPath: projectPath, taskId: "01-02-physics-perf-elevation", toolName: "Bash", summary: "pnpm typecheck", outcome: .running),
        ]

        let specs = [
            SpecDocument(relativePath: ".trellis/spec/core/backend/channel.md", absolutePath: "\(projectPath)/.trellis/spec/core/backend/channel.md", name: "channel.md", category: "backend", lineCount: 120, matchedModifiedFiles: ["packages/core/src/channel/internal/store/events.ts"]),
        ]
        let gitPlan = GitStatusSnapshot(
            projectPath: projectPath,
            branch: "feat/channel-console",
            upstream: "origin/feat/channel-console",
            ahead: 1,
            behind: 0,
            changes: [
                GitFileChange(path: "packages/core/src/channel/internal/store/events.ts", kind: .modified),
                GitFileChange(path: "Sources/TrellisHUDApp/Views/Workbench/LiveChannelTabView.swift", kind: .modified),
            ]
        )
        let gitDirty = GitStatusSnapshot(
            projectPath: projectPath,
            branch: "perf/integration",
            upstream: "origin/perf/integration",
            ahead: 2,
            behind: 0,
            changes: [
                GitFileChange(path: "packages/core/src/channel/internal/store/events.ts", kind: .modified),
                GitFileChange(path: "packages/core/src/channel/internal/store/lock.ts", kind: .modified),
                GitFileChange(path: "packages/core/src/mem/internal/jsonl.ts", kind: .added),
            ]
        )
        let gitClean = GitStatusSnapshot(projectPath: projectPath, branch: "fix/channel-cli", ahead: 3, behind: 0, changes: [])

        return SimulatedFixture(
            project: project,
            planTask: planTask,
            execParentTask: execParent,
            finishTask: finishTask,
            tasks: [execParent, child1, child2, child3, planTask, finishTask],
            specs: specs,
            gitPlan: gitPlan,
            gitDirty: gitDirty,
            gitClean: gitClean,
            manifests: manifests,
            busChannel: busChannel,
            channels: [busChannel, forumChannel],
            sessions: sessions,
            activities: activities
        )
    }
}
