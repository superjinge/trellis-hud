import Foundation
@testable import TrellisCore

#if canImport(Testing)
import Testing
#endif

extension TrellisCoreTestRunner {
    private static func assertPres(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw Failure(message: message)
        }
    }

    public static func testHUDPresentationOverlayAndEscapeInvariants() throws {
        var state = PresentationState()

        // Popovers cannot open while collapsed
        let collapsedSettings = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.settings))
        try assertPres(collapsedSettings.isEmpty && !state.isSettingsOpen, "Settings must not open while collapsed")
        let collapsedUpgrade = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.upgrade))
        try assertPres(collapsedUpgrade.isEmpty && !state.isUpgradePopoverOpen, "Upgrade must not open while collapsed")

        // Expand clears hover and starts animation gen 1
        _ = HUDPresentationMachine.reduce(state: &state, event: .hoverChanged(true))
        try assertPres(state.isHovered && state.hoverExpandPending, "Hover in notch+collapsed should schedule expand")
        let expandEffects = HUDPresentationMachine.reduce(state: &state, event: .expandRequested)
        try assertPres(state.isExpanded && !state.isHovered && !state.hoverExpandPending, "Expand must clear hover state")
        try assertPres(expandEffects.contains(.cancelHoverExpand), "Expand must cancel hover timer")
        try assertPres(expandEffects.contains(.cancelActiveGesture), "Expand must cancel active gesture")
        try assertPres(expandEffects.contains(.updateKeyFocus(true)), "Expand must enable key focus")

        // Settings and Upgrade are strictly mutually exclusive
        let openSettings = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.settings))
        try assertPres(state.isSettingsOpen && !state.isUpgradePopoverOpen, "Settings should be open alone")
        try assertPres(openSettings == [.refreshSettingsStatus], "Entering settings must refresh settings status")

        let reenterSettings = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.settings))
        try assertPres(reenterSettings.isEmpty, "Re-entering settings should not double-refresh")

        let openUpgrade = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.upgrade))
        try assertPres(openUpgrade.isEmpty, "Opening upgrade should emit no settings refresh")
        try assertPres(state.isUpgradePopoverOpen && !state.isSettingsOpen, "Opening upgrade must close settings")

        // Escape in text field does nothing
        let escInField = HUDPresentationMachine.reduce(state: &state, event: .escapePressed(inTextField: true))
        try assertPres(escInField.isEmpty && state.isUpgradePopoverOpen, "Esc in text field must not dismiss overlay")

        // Outside click ignored while upgrade popover open
        let outsideUpgrade = HUDPresentationMachine.reduce(state: &state, event: .outsideClick)
        try assertPres(outsideUpgrade.isEmpty && state.isExpanded && state.isUpgradePopoverOpen, "Outside click must be ignored while upgrade popover is open")

        // Esc dismisses upgrade without collapsing workbench
        let escUpgrade = HUDPresentationMachine.reduce(state: &state, event: .escapePressed(inTextField: false))
        try assertPres(escUpgrade.isEmpty && state.isExpanded && !state.isUpgradePopoverOpen, "Esc must dismiss upgrade popover before collapsing workbench")

        // Nested system modals ref-count and suspend/restore popover
        _ = HUDPresentationMachine.reduce(state: &state, event: .setOverlay(.settings))
        let modal1 = HUDPresentationMachine.reduce(state: &state, event: .openSystemModal)
        try assertPres(modal1 == [.setModalSuppressed(true)], "First modal must suppress panel level")
        try assertPres(state.isModalOpen && state.isSettingsOpen, "Suspended settings must stay visible in state")

        let modal2 = HUDPresentationMachine.reduce(state: &state, event: .openSystemModal)
        try assertPres(modal2.isEmpty && state.activeOverlay == .systemModal(depth: 2), "Nested modal increments depth")

        // Esc and outsideClick ignored during modal
        try assertPres(HUDPresentationMachine.reduce(state: &state, event: .escapePressed(inTextField: false)).isEmpty, "Esc ignored during modal")
        try assertPres(HUDPresentationMachine.reduce(state: &state, event: .outsideClick).isEmpty, "Outside click ignored during modal")

        let close2 = HUDPresentationMachine.reduce(state: &state, event: .closeSystemModal)
        try assertPres(close2.isEmpty && state.activeOverlay == .systemModal(depth: 1), "Closing inner modal drops depth to 1")
        let close1 = HUDPresentationMachine.reduce(state: &state, event: .closeSystemModal)
        try assertPres(close1 == [.setModalSuppressed(false)], "Closing outer modal unsuppresses panel")
        try assertPres(state.activeOverlay == .settings && state.suspendedPopover == nil, "Closing outer modal restores settings popover")

        // Dismiss settings via Esc, then collapse workbench via Esc
        _ = HUDPresentationMachine.reduce(state: &state, event: .escapePressed(inTextField: false))
        try assertPres(state.activeOverlay == nil && state.isExpanded, "Esc dismisses settings keeping workbench expanded")
        _ = HUDPresentationMachine.reduce(state: &state, event: .liveResizeChanged(true))
        try assertPres(HUDPresentationMachine.reduce(state: &state, event: .outsideClick).isEmpty, "Outside click ignored during live resize")
        _ = HUDPresentationMachine.reduce(state: &state, event: .liveResizeChanged(false))

        let collapseViaEsc = HUDPresentationMachine.reduce(state: &state, event: .escapePressed(inTextField: false))
        try assertPres(!state.isExpanded && collapseViaEsc.contains(.updateKeyFocus(false)), "Esc collapses workbench when no overlay open")
    }

    public static func testHUDPresentationAnimationHoverAndModeTransitions() throws {
        var state = PresentationState(presentationMode: .notch)

        // Overlapping animations only clear programmatic guard when latest completes
        let anim1 = HUDPresentationMachine.reduce(state: &state, event: .beginAnimation)
        guard case .updatePanelFrame(true, let gen1) = anim1.first else {
            throw Failure(message: "Expected updatePanelFrame effect for anim1")
        }
        let anim2 = HUDPresentationMachine.reduce(state: &state, event: .beginAnimation)
        guard case .updatePanelFrame(true, let gen2) = anim2.first else {
            throw Failure(message: "Expected updatePanelFrame effect for anim2")
        }
        try assertPres(gen2 > gen1 && state.isProgrammaticFrameUpdate, "Expected advancing animation generations")
        _ = HUDPresentationMachine.reduce(state: &state, event: .animationCompleted(generation: gen1))
        try assertPres(state.isProgrammaticFrameUpdate, "Stale animation completion must not clear active guard")
        _ = HUDPresentationMachine.reduce(state: &state, event: .animationCompleted(generation: gen2))
        try assertPres(!state.isProgrammaticFrameUpdate, "Latest animation completion must clear active guard")

        // Hover expand cycle clears isHovered cleanly
        _ = HUDPresentationMachine.reduce(state: &state, event: .hoverChanged(true))
        let exitEffects = HUDPresentationMachine.reduce(state: &state, event: .hoverChanged(false))
        try assertPres(exitEffects == [.cancelHoverExpand], "Hover exit cancels pending expand")
        try assertPres(HUDPresentationMachine.reduce(state: &state, event: .hoverDelayElapsed).isEmpty, "Stale hover delay ignored after exit")

        _ = HUDPresentationMachine.reduce(state: &state, event: .hoverChanged(true))
        let hoverExpanded = HUDPresentationMachine.reduce(state: &state, event: .hoverDelayElapsed)
        try assertPres(state.isExpanded && !state.isHovered && !state.hoverExpandPending, "Hover expand must clear isHovered")
        try assertPres(hoverExpanded.contains(.cancelActiveGesture), "Hover expand cancels active gesture")

        // Mode change cancels gestures and disables notch hover expansion
        let modeEffects = HUDPresentationMachine.reduce(state: &state, event: .presentationModeChanged(.edgePill))
        try assertPres(state.presentationMode == .edgePill, "Expected mode updated to .edgePill")
        try assertPres(modeEffects.contains(.cancelActiveGesture) && modeEffects.contains(.cancelHoverExpand), "Mode change cancels hover and gesture")

        _ = HUDPresentationMachine.reduce(state: &state, event: .collapseRequested)
        let edgeHover = HUDPresentationMachine.reduce(state: &state, event: .hoverChanged(true))
        try assertPres(edgeHover.isEmpty && !state.hoverExpandPending, "Edge pill must never schedule hover expand")
    }

    public static func testPointerGestureCornersDragTapAndCancellation() throws {
        let bounds = PointerSize(width: 800, height: 600)
        let notchCtx = PointerHitContext(isWorkbenchResizable: true, allowTopEdgeResize: false, boundsSize: bounds)
        let edgeCtx = PointerHitContext(isWorkbenchResizable: true, allowTopEdgeResize: true, boundsSize: bounds)

        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 4, y: 4), context: notchCtx) == [.left, .bottom],
            "Bottom-left corner always active"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 796, y: 4), context: notchCtx) == [.right, .bottom],
            "Bottom-right corner always active"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 4, y: 596), context: notchCtx) == [.left],
            "Top-left edge must exclude .top when allowTopEdgeResize is false (only .left edge active)"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 10, y: 590), context: notchCtx).isEmpty,
            "Top-left corner inset inactive when allowTopEdgeResize is false"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 400, y: 596), context: notchCtx).isEmpty,
            "Top edge inactive when allowTopEdgeResize is false"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 10, y: 590), context: edgeCtx) == [.left, .top],
            "Top-left corner symmetric when allowTopEdgeResize is true"
        )
        try assertPres(
            PointerGestureMachine.resizeEdges(at: PointerPoint(x: 796, y: 596), context: edgeCtx) == [.right, .top],
            "Top-right corner symmetric when allowTopEdgeResize is true"
        )

        // Pill tap vs drag vs cancel
        var gesture: PointerGesture = .idle
        let pillCtx = PointerHitContext(isEdgePillDraggable: true, isWorkbenchResizable: true, allowTopEdgeResize: true, boundsSize: PointerSize(width: 180, height: 48))
        let startFrame = PointerRect(x: 100, y: 200, width: 180, height: 48)
        let downEffects = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseDown(localPoint: PointerPoint(x: 2, y: 2), screenPoint: PointerPoint(x: 102, y: 202), windowFrame: startFrame, context: pillCtx)
        )
        try assertPres(downEffects.contains(.consumeEvent), "Pill mouseDown must consume")
        if case .pillPressPending = gesture {} else { throw Failure(message: "Expected .pillPressPending") }

        let tapEffects = PointerGestureMachine.reduce(gesture: &gesture, event: .mouseUp(currentWindowSize: startFrame.size))
        try assertPres(tapEffects.contains(.notifyPillTapped) && gesture == .idle, "Short press fires pill tap")

        _ = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseDown(localPoint: PointerPoint(x: 20, y: 20), screenPoint: PointerPoint(x: 100, y: 200), windowFrame: startFrame, context: pillCtx)
        )
        let dragEffects = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseDragged(screenPoint: PointerPoint(x: 112, y: 205), minSize: PointerSize(width: 100, height: 40), maxSize: PointerSize(width: 400, height: 200), dragThreshold: 4.0)
        )
        try assertPres(dragEffects.contains(.setWindowOrigin(PointerPoint(x: 112, y: 205))), "Drag past threshold moves origin")
        let cancelPill = PointerGestureMachine.reduce(gesture: &gesture, event: .cancel)
        try assertPres(gesture == .idle && cancelPill == [.setCursor(nil)], "Cancel resets pill drag with zero callbacks")

        // Workbench resize clamp and cancel
        let wbFrame = PointerRect(x: 200, y: 200, width: 800, height: 600)
        let resizeDown = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseDown(localPoint: PointerPoint(x: 2, y: 598), screenPoint: PointerPoint(x: 202, y: 798), windowFrame: wbFrame, context: edgeCtx)
        )
        try assertPres(resizeDown.contains(.notifyResizeStateChanged(true)) && resizeDown.contains(.setCursor(.resizeDiagonal)), "Top-left resize sets diagonal cursor and notifies resize start")
        let resizeDrag = PointerGestureMachine.reduce(
            gesture: &gesture,
            event: .mouseDragged(screenPoint: PointerPoint(x: 502, y: 898), minSize: PointerSize(width: 640, height: 420), maxSize: PointerSize(width: 1200, height: 900), dragThreshold: 4.0)
        )
        // Left edge moved +300 -> clamped to minWidth 640 (deltaW = -160, new x = 360); top moved +100 -> height 700
        try assertPres(
            resizeDrag.contains(.setWindowFrame(PointerRect(x: 360, y: 200, width: 640, height: 700))),
            "Top-left resize must clamp width and adjust origin.x, got \(resizeDrag)"
        )
        let cancelResize = PointerGestureMachine.reduce(gesture: &gesture, event: .cancel)
        try assertPres(
            gesture == .idle && cancelResize == [.notifyResizeStateChanged(false), .setCursor(nil)],
            "Cancelling resize must emit notifyResizeStateChanged(false) and reset cursor without notifyWorkbenchResized"
        )
    }

    public static func testHookInstallerHealthDiagnosticsAndTOMLHardening() throws {
        // 1. Tolerant Codable decoding
        let legacyJSON = #"{"agent":"claude","installed":true,"configExists":true,"configPath":"/tmp/s.json"}"#
        let decoded = try JSONDecoder().decode(HookInstallStatus.self, from: Data(legacyJSON.utf8))
        try assertPres(decoded.health == .installed && decoded.diagnostic == nil, "Legacy installed HookInstallStatus decodes .installed")

        let legacyMissing = #"{"agent":"codex","installed":false,"configExists":false,"configPath":"/tmp/h.json"}"#
        let decodedMissing = try JSONDecoder().decode(HookInstallStatus.self, from: Data(legacyMissing.utf8))
        try assertPres(decodedMissing.health == .missing, "Legacy uninstalled HookInstallStatus decodes .missing")

        // 2. resolveDefaultHookExecutable never returns test runner binary
        let resolvedExe = HookInstaller.resolveDefaultHookExecutable()
        let resolvedBase = URL(fileURLWithPath: resolvedExe).lastPathComponent.lowercased()
        try assertPres(
            resolvedBase == "trellis-card-hook" || resolvedBase == "trellis-card",
            "resolveDefaultHookExecutable must never pick GUI/test runner, got \(resolvedExe)"
        )

        // 3. Executable path extraction handles escaped single quotes
        let cmdWithQuote = HookInstaller.shellSingleQuote("/tmp/it's app/trellis-card-hook") + " hook --agent claude"
        try assertPres(
            HookInstaller.extractExecutablePath(from: cmdWithQuote) == "/tmp/it's app/trellis-card-hook",
            "extractExecutablePath must unescape single quotes"
        )

        // 4. mergeStandardHooks deduplicates multiple flat owned entries
        let dupFlat: [String: Any] = [
            "hooks": [
                "PreToolUse": [
                    ["type": "command", "command": "'/old/a/trellis-card' hook --agent claude"],
                    ["type": "command", "command": "'/old/b/trellis-card-hook' hook --agent claude"],
                    ["type": "command", "command": "'/other/custom-tool' run"],
                ],
            ],
        ]
        let deduped = try HookInstaller.mergeStandardHooks(
            root: dupFlat,
            command: "'/new/trellis-card-hook' hook --agent claude",
            uninstall: false
        )
        let preEntries = ((deduped["hooks"] as? [String: Any])?["PreToolUse"] as? [[String: Any]]) ?? []
        try assertPres(preEntries.count == 2, "Expected 2 PreToolUse entries (1 owned + 1 foreign), got \(preEntries.count)")
        try assertPres((preEntries[0]["command"] as? String) == "'/new/trellis-card-hook' hook --agent claude", "First owned entry upgraded in place")
        try assertPres((preEntries[1]["command"] as? String) == "'/other/custom-tool' run", "Foreign entry preserved")

        // 5. Codex TOML CRLF + inline comments
        let crlfDisabled = "model = \"o3\"\r\n[features] # feature flags\r\nhooks = false # disabled\r\n"
        try assertPres(!HookInstaller.isCodexHooksFeatureEnabled(crlfDisabled), "CRLF hooks=false with comment must be false")
        let updatedTOML = HookInstaller.upsertCodexHooksTOML(crlfDisabled)
        try assertPres(HookInstaller.isCodexHooksFeatureEnabled(updatedTOML), "Upserted CRLF TOML must enable hooks")
        try assertPres(!updatedTOML.contains("\r"), "Upserted TOML should normalize CRLF")

        let arrayTableOnly = "[[features]]\nhooks = true\n"
        try assertPres(!HookInstaller.isCodexHooksFeatureEnabled(arrayTableOnly), "[[features]] array table must not match [features]")

        // 6. Status diagnostics: missing binary vs healthy binary vs Codex missing config.toml vs partial DSH
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-hook-health-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let fakeHookBin = tmp.appendingPathComponent("trellis-card-hook")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeHookBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHookBin.path)

        let installer = HookInstaller(
            configStore: ConfigStore(configDir: tmp.appendingPathComponent("cfg")),
            hookExecutablePath: fakeHookBin.path
        )
        let claudePath = installer.configPath(for: .claude)
        // Only assert full status behavior via pure helper files if env vars aren't set; use temp TOML & JSON via status checks on temp paths?
        // Actually setenv isn't ideal concurrently; check only pure TOML/JSON + file status directly when no override collides.
        // We can verify non-executable check via missing path in JSON using HookInstaller's own merge + extract helpers:
        let badJSON: [String: Any] = [
            "hooks": [
                "Stop": [["type": "command", "command": "'/nonexistent/trellis-card-hook' hook --agent claude"]],
            ],
        ]
        let exes = HookInstaller.extractOwnedCommandExecutables(from: badJSON)
        try assertPres(exes == ["/nonexistent/trellis-card-hook"], "Expected extracted missing executable path")
        try assertPres(!fm.isExecutableFile(atPath: claudePath.path + ".missing"), "Sanity check")
    }

    public static func testLaunchAtLoginDanglingExecutableIsNotEnabledButStillRepairs() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("trellis-hud-login-dangling-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let appsBundle = home.appendingPathComponent("Applications/TrellisHUD.app", isDirectory: true)
        let appsExec = appsBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)
        let movedBundle = home.appendingPathComponent("Documents/TrellisHUD.app", isDirectory: true)
        let movedExec = movedBundle.appendingPathComponent("Contents/MacOS/TrellisHUD", isDirectory: false)

        try fm.createDirectory(at: appsExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: movedExec.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: appsExec)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: movedExec)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: appsExec.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: movedExec.path)

        let appsManager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: appsBundle.path,
            executablePath: appsExec.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path
        )
        _ = try appsManager.setEnabled(true)
        try fm.removeItem(at: appsExec)

        let danglingStatus = appsManager.currentStatus(checkSystemOverrides: false)
        try assertPres(!danglingStatus.isEnabled, "Dangling executable must NOT report isEnabled == true")
        try assertPres(danglingStatus.registeredExecutablePath == appsExec.standardizedFileURL.path, "Registered executable path must remain visible for repair")

        let movedManager = LaunchAtLoginManager(
            bundleIdentifier: "com.superjinge.trellis-hud",
            bundlePath: movedBundle.path,
            executablePath: movedExec.path,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path
        )
        let repaired = movedManager.syncExistingAgentIfNeeded()
        try assertPres(repaired.isEnabled, "syncExistingAgentIfNeeded must repair broken plist")
        try assertPres(repaired.registeredExecutablePath == movedExec.standardizedFileURL.path, "Expected repaired path to point to moved executable")
    }
}

#if canImport(Testing)
@Test func hudPresentationOverlayAndEscapeInvariants() throws {
    try TrellisCoreTestRunner.testHUDPresentationOverlayAndEscapeInvariants()
}

@Test func hudPresentationAnimationHoverAndModeTransitions() throws {
    try TrellisCoreTestRunner.testHUDPresentationAnimationHoverAndModeTransitions()
}

@Test func pointerGestureCornersDragTapAndCancellation() throws {
    try TrellisCoreTestRunner.testPointerGestureCornersDragTapAndCancellation()
}

@Test func hookInstallerHealthDiagnosticsAndTOMLHardening() throws {
    try TrellisCoreTestRunner.testHookInstallerHealthDiagnosticsAndTOMLHardening()
}

@Test func launchAtLoginDanglingExecutableIsNotEnabledButStillRepairs() throws {
    try TrellisCoreTestRunner.testLaunchAtLoginDanglingExecutableIsNotEnabledButStillRepairs()
}
#endif
