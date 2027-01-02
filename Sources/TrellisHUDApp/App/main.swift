import AppKit

@MainActor
private func launchTrellisHUD() {
    if HUDSnapshotHarness.runIfRequested() {
        return
    }
    guard SingleInstanceGuard.acquirePrimaryOrNotifyExisting() else {
        return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}

launchTrellisHUD()
