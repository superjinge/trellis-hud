import Foundation

/// A display the HUD can attach to. IDs must match `NSScreen` identifiers used by the app shell.
public struct HUDScreenCandidate: Sendable, Equatable {
    public let id: String
    public let hasHardwareNotch: Bool

    public init(id: String, hasHardwareNotch: Bool) {
        self.id = id
        self.hasHardwareNotch = hasHardwareNotch
    }
}

/// Chooses which screen hosts the HUD.
/// Notch mode follows the pointer so the same mode can sit on the built-in cutout or a secondary display.
public enum HUDScreenPolicy {
    public static func targetScreenID(
        mode: PresentationMode,
        mouseScreenID: String?,
        panelScreenID: String?,
        screens: [HUDScreenCandidate]
    ) -> String? {
        let ids = Set(screens.map(\.id))
        func valid(_ id: String?) -> String? {
            guard let id, ids.contains(id) else { return nil }
            return id
        }

        switch mode {
        case .notch:
            return valid(mouseScreenID) ?? valid(panelScreenID) ?? screens.first?.id
        case .edgePill:
            return valid(panelScreenID) ?? valid(mouseScreenID) ?? screens.first?.id
        }
    }
}
