import Darwin
import Foundation

// MARK: - Launch at Login Models

public enum LaunchAtLoginError: Error, LocalizedError, Sendable, Equatable {
    case notBundledApp
    case executableNotFound(String)
    case serializationFailed(String)
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notBundledApp:
            return "Launch at login is only available when running from a packaged .app bundle."
        case .executableNotFound(let path):
            return "App executable not found at \(path)."
        case .serializationFailed(let detail):
            return "Failed to encode LaunchAgent plist: \(detail)"
        case .ioFailed(let detail):
            return detail
        }
    }
}

public struct LaunchAtLoginStatus: Sendable, Equatable {
    public var isSupported: Bool
    public var isEnabled: Bool
    public var plistPath: String?
    public var registeredExecutablePath: String?
    public var currentExecutablePath: String?
    public var isInApplicationsFolder: Bool
    public var isDisabledBySystem: Bool

    /// True when login startup is enabled from outside `/Applications` (or `~/Applications`),
    /// where macOS TCC folder permissions (e.g. `~/Documents` or `~/Downloads`) can block `launchd`.
    public var needsRelocationWarning: Bool {
        isSupported && isEnabled && !isInApplicationsFolder
    }

    public init(
        isSupported: Bool = false,
        isEnabled: Bool = false,
        plistPath: String? = nil,
        registeredExecutablePath: String? = nil,
        currentExecutablePath: String? = nil,
        isInApplicationsFolder: Bool = false,
        isDisabledBySystem: Bool = false
    ) {
        self.isSupported = isSupported
        self.isEnabled = isEnabled
        self.plistPath = plistPath
        self.registeredExecutablePath = registeredExecutablePath
        self.currentExecutablePath = currentExecutablePath
        self.isInApplicationsFolder = isInApplicationsFolder
        self.isDisabledBySystem = isDisabledBySystem
    }
}

// MARK: - User LaunchAgent Manager

/// Manages macOS launch-at-login via a per-user `LaunchAgent` plist in `~/Library/LaunchAgents/`.
///
/// Why LaunchAgent instead of `SMAppService.mainApp`:
/// Locally built / open-source builds of `TrellisHUD.app` are ad-hoc signed (`codesign --sign -`).
/// On macOS 13+, `SMAppService.mainApp.register()` succeeds silently for ad-hoc bundles but is
/// frequently dropped by `BackgroundTaskManagementAgent` after reboot or bundle rebuilds (cdhash change).
/// A standard user LaunchAgent with `AssociatedBundleIdentifiers` integrates with System Settings →
/// Login Items and remains reliable across ad-hoc rebuilds and upgrades.
public struct LaunchAtLoginManager: Sendable {
    public let bundleIdentifier: String?
    public let bundlePath: String
    public let executablePath: String?
    public let launchAgentsDirectory: URL
    public let homeDirectoryPath: String

    private let enableLaunchdOverride: (@Sendable (String) -> Void)?
    private let queryLaunchdDisabledState: (@Sendable (String) -> Bool?)?

    public init(
        bundleIdentifier: String?,
        bundlePath: String,
        executablePath: String?,
        launchAgentsDirectory: URL,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path,
        enableLaunchdOverride: (@Sendable (String) -> Void)? = nil,
        queryLaunchdDisabledState: (@Sendable (String) -> Bool?)? = nil
    ) {
        let trimmedId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bundleIdentifier = (trimmedId?.isEmpty == false) ? trimmedId : nil
        self.bundlePath = Self.normalizePath(bundlePath)
        self.executablePath = executablePath.map { Self.normalizePath($0) }
        self.launchAgentsDirectory = launchAgentsDirectory
        self.homeDirectoryPath = Self.normalizePath(homeDirectoryPath)
        self.enableLaunchdOverride = enableLaunchdOverride
        self.queryLaunchdDisabledState = queryLaunchdDisabledState
    }

    public static func live(bundle: Bundle = .main) -> LaunchAtLoginManager {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        return LaunchAtLoginManager(
            bundleIdentifier: bundle.bundleIdentifier,
            bundlePath: bundle.bundlePath,
            executablePath: bundle.executablePath,
            launchAgentsDirectory: launchAgents,
            homeDirectoryPath: home.path,
            enableLaunchdOverride: { label in
                let domainTarget = "gui/\(getuid())/\(label)"
                let result = SubprocessRunner.run(
                    executable: "/bin/launchctl",
                    arguments: ["enable", domainTarget],
                    timeoutSeconds: 2.0
                )
                if !result.succeeded {
                    let detail = result.timedOut ? "timed out" : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    fputs("[TrellisHUD] launchctl enable \(domainTarget) failed (exit \(result.exitCode)): \(detail)\n", stderr)
                }
            },
            queryLaunchdDisabledState: { label in
                let domain = "gui/\(getuid())"
                let result = SubprocessRunner.run(
                    executable: "/bin/launchctl",
                    arguments: ["print-disabled", domain],
                    timeoutSeconds: 2.0
                )
                guard result.succeeded else { return nil }
                return Self.parseLaunchctlDisabledState(output: result.stdout, label: label)
            }
        )
    }

    // MARK: Capabilities & Paths

    public var plistURL: URL? {
        guard let bundleIdentifier else { return nil }
        return launchAgentsDirectory.appendingPathComponent("\(bundleIdentifier).plist", isDirectory: false)
    }

    /// True only when running from a packaged `.app` bundle with a valid bundle identifier and executable.
    public var isSupported: Bool {
        guard bundleIdentifier != nil,
              bundlePath.hasSuffix(".app"),
              let executablePath,
              !executablePath.isEmpty else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: executablePath)
    }

    public var isInApplicationsFolder: Bool {
        Self.isPathInApplications(bundlePath, homeDirectoryPath: homeDirectoryPath)
    }

    // MARK: Status & Control

    public func currentStatus(checkSystemOverrides: Bool = true) -> LaunchAtLoginStatus {
        let supported = isSupported
        let plistPath = plistURL?.path
        let registered = readRegisteredAgent()

        var disabledBySystem = false
        if checkSystemOverrides,
           registered != nil,
           let bundleIdentifier,
           let disabled = queryLaunchdDisabledState?(bundleIdentifier) {
            disabledBySystem = disabled
        }

        let executableExists = registered.map {
            FileManager.default.isExecutableFile(atPath: $0.executablePath)
        } ?? false
        let enabled = (registered != nil) && executableExists && !disabledBySystem

        return LaunchAtLoginStatus(
            isSupported: supported,
            isEnabled: enabled,
            plistPath: plistPath,
            registeredExecutablePath: registered?.executablePath,
            currentExecutablePath: executablePath,
            isInApplicationsFolder: isInApplicationsFolder,
            isDisabledBySystem: disabledBySystem
        )
    }

    /// Enables or disables launch at login by writing or removing the LaunchAgent plist.
    ///
    /// Importantly:
    /// - Enabling never invokes `launchctl bootstrap`, preventing `RunAtLoad` from spawning a duplicate
    ///   instance while the app is already running; it only clears any prior `disabled` override via
    ///   `launchctl enable`.
    /// - Disabling removes the plist without calling `launchctl bootout`, preventing `launchd` from
    ///   terminating the currently running app if this process was originally launched at login.
    @discardableResult
    public func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
        guard let bundleIdentifier, let plistURL else {
            throw LaunchAtLoginError.notBundledApp
        }

        let fm = FileManager.default
        if enabled {
            guard bundlePath.hasSuffix(".app") else {
                throw LaunchAtLoginError.notBundledApp
            }
            guard let executablePath, !executablePath.isEmpty, fm.isExecutableFile(atPath: executablePath) else {
                throw LaunchAtLoginError.executableNotFound(executablePath ?? bundlePath)
            }

            try writePlist(bundleIdentifier: bundleIdentifier, executablePath: executablePath, to: plistURL)
            enableLaunchdOverride?(bundleIdentifier)
            return currentStatus(checkSystemOverrides: true)
        } else {
            if fm.fileExists(atPath: plistURL.path) {
                do {
                    try fm.removeItem(at: plistURL)
                } catch {
                    throw LaunchAtLoginError.ioFailed(error.localizedDescription)
                }
            }
            return currentStatus(checkSystemOverrides: false)
        }
    }

    /// Repairs an existing LaunchAgent plist on app launch if the app was moved/reinstalled
    /// (for example, moving from `build/TrellisHUD.app` into `/Applications/TrellisHUD.app`),
    /// while refusing to let a temporary dev build clobber a valid `/Applications` registration.
    @discardableResult
    public func syncExistingAgentIfNeeded() -> LaunchAtLoginStatus {
        let status = currentStatus(checkSystemOverrides: true)
        guard let registeredExec = status.registeredExecutablePath,
              !status.isDisabledBySystem,
              isSupported,
              let bundleIdentifier,
              let plistURL,
              let currentExec = executablePath,
              !Self.pathsEquivalent(registeredExec, currentExec) else {
            return status
        }

        let registeredExists = FileManager.default.isExecutableFile(atPath: registeredExec)
        let registeredInApps = Self.isPathInApplications(registeredExec, homeDirectoryPath: homeDirectoryPath)

        // Never let a dev copy outside /Applications overwrite a valid /Applications registration.
        if registeredExists && registeredInApps && !isInApplicationsFolder {
            return status
        }

        do {
            try writePlist(bundleIdentifier: bundleIdentifier, executablePath: currentExec, to: plistURL)
            return currentStatus(checkSystemOverrides: true)
        } catch {
            return status
        }
    }

    // MARK: Plist & launchctl Parsing Helpers

    public static func makePlistDictionary(
        bundleIdentifier: String,
        executablePath: String
    ) -> [String: Any] {
        [
            "AssociatedBundleIdentifiers": bundleIdentifier,
            "Label": bundleIdentifier,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "Program": executablePath,
            "RunAtLoad": true,
        ]
    }

    /// Parses `launchctl print-disabled gui/<uid>` output for a given service label.
    /// Returns `true` if explicitly `disabled`, `false` if explicitly `enabled`, or `nil` if absent.
    public static func parseLaunchctlDisabledState(output: String, label: String) -> Bool? {
        let targetToken = "\"\(label)\""
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix(targetToken) else { continue }
            guard let arrowRange = line.range(of: "=>") else { continue }
            let value = line[arrowRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if value == "disabled" || value == "true" {
                return true
            }
            if value == "enabled" || value == "false" {
                return false
            }
        }
        return nil
    }

    public static func isPathInApplications(_ path: String, homeDirectoryPath: String) -> Bool {
        let normalized = normalizePath(path)
        let resolved = resolvedPath(path)
        let userAppsURL = URL(fileURLWithPath: ConfigStore.expandHome(homeDirectoryPath))
            .appendingPathComponent("Applications")
        let userApps = normalizePath(userAppsURL.path)
        let resolvedUserApps = resolvedPath(userAppsURL.path)
        let resolvedSystemApps = resolvedPath("/Applications")

        func matchesRoot(_ candidate: String, _ root: String) -> Bool {
            candidate == root || candidate.hasPrefix(root + "/")
        }

        return matchesRoot(normalized, "/Applications")
            || matchesRoot(resolved, "/Applications")
            || matchesRoot(resolved, resolvedSystemApps)
            || matchesRoot(normalized, userApps)
            || matchesRoot(resolved, resolvedUserApps)
    }

    private static func pathsEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        normalizePath(lhs) == normalizePath(rhs) || resolvedPath(lhs) == resolvedPath(rhs)
    }

    private static func resolvedPath(_ rawPath: String) -> String {
        let expanded = ConfigStore.expandHome(rawPath)
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    // MARK: Private Helpers

    private struct RegisteredAgent {
        let executablePath: String
    }

    private func readRegisteredAgent() -> RegisteredAgent? {
        guard let bundleIdentifier, let plistURL else { return nil }
        guard FileManager.default.fileExists(atPath: plistURL.path),
              let data = try? Data(contentsOf: plistURL),
              let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = raw as? [String: Any] else {
            return nil
        }

        guard let label = dict["Label"] as? String, label == bundleIdentifier else {
            return nil
        }
        guard (dict["RunAtLoad"] as? Bool) == true else {
            return nil
        }

        let program: String?
        if let direct = dict["Program"] as? String, !direct.isEmpty {
            program = direct
        } else if let args = dict["ProgramArguments"] as? [String], let first = args.first, !first.isEmpty {
            program = first
        } else {
            program = nil
        }

        guard let program else { return nil }
        return RegisteredAgent(executablePath: Self.normalizePath(program))
    }

    private func writePlist(
        bundleIdentifier: String,
        executablePath: String,
        to url: URL
    ) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: launchAgentsDirectory, withIntermediateDirectories: true)
        } catch {
            throw LaunchAtLoginError.ioFailed(error.localizedDescription)
        }

        let dict = Self.makePlistDictionary(
            bundleIdentifier: bundleIdentifier,
            executablePath: executablePath
        )

        let data: Data
        do {
            data = try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml,
                options: 0
            )
        } catch {
            throw LaunchAtLoginError.serializationFailed(error.localizedDescription)
        }

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw LaunchAtLoginError.ioFailed(error.localizedDescription)
        }
    }

    private static func normalizePath(_ rawPath: String) -> String {
        let expanded = ConfigStore.expandHome(rawPath)
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }
}
