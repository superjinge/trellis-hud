import AppKit

@MainActor
private func launchTrellisHUD() {
    guard SingleInstanceGuard.acquirePrimaryOrNotifyExisting() else {
        return
    }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}

launchTrellisHUD()
