import Foundation

public enum HookInstallHealth: String, Sendable, Codable, Equatable {
    case installed
    case missing
    case degraded
}

public struct HookInstallStatus: Sendable, Codable, Equatable, Identifiable {
    public var id: String { agent.rawValue }
    public var agent: AgentKind
    public var installed: Bool
    public var configExists: Bool
    public var configPath: String
    public var health: HookInstallHealth
    public var diagnostic: String?

    public init(
        agent: AgentKind,
        installed: Bool,
        configExists: Bool,
        configPath: String,
        health: HookInstallHealth? = nil,
        diagnostic: String? = nil
    ) {
        self.agent = agent
        self.installed = installed
        self.configExists = configExists
        self.configPath = configPath
        self.health = health ?? (installed ? .installed : .missing)
        self.diagnostic = diagnostic
    }

    private enum CodingKeys: String, CodingKey {
        case agent, installed, configExists, configPath, health, diagnostic
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let agent = try c.decode(AgentKind.self, forKey: .agent)
        let installed = try c.decode(Bool.self, forKey: .installed)
        let configExists = try c.decode(Bool.self, forKey: .configExists)
        let configPath = try c.decode(String.self, forKey: .configPath)
        let health = try c.decodeIfPresent(HookInstallHealth.self, forKey: .health)
            ?? (installed ? .installed : .missing)
        let diagnostic = try c.decodeIfPresent(String.self, forKey: .diagnostic)
        self.init(
            agent: agent,
            installed: installed,
            configExists: configExists,
            configPath: configPath,
            health: health,
            diagnostic: diagnostic
        )
    }
}

/// Installs, uninstalls, and inspects observability hooks/bridges for all 7 supported AI coding agents:
/// Claude Code, Codex, Cursor, Pi, OpenCode, DeepSeek Harness (DSH), and Antigravity.
public struct HookInstaller: Sendable {
    public static let supportedAgents: [AgentKind] = [
        .claude, .codex, .cursor, .pi, .opencode, .dsh, .antigravity,
    ]

    private static let claudeCodexEvents = [
        "SessionStart",
        "UserPromptSubmit",
        "PreToolUse",
        "PermissionRequest",
        "PostToolUse",
        "Stop",
    ]

    private static let cursorEvents = [
        "sessionStart",
        "preToolUse",
        "beforeShellExecution",
        "stop",
        "sessionEnd",
    ]

    private static let cursorPreToolMatcher = "Shell|Read|Write|Grep|Delete|Task|Edit|MCP"
    private static let antigravityHookKey = "trellis-hud"

    public let configStore: ConfigStore
    public let hookExecutablePath: String

    public init(configStore: ConfigStore = ConfigStore(), hookExecutablePath: String? = nil) {
        self.configStore = configStore
        self.hookExecutablePath = hookExecutablePath ?? Self.resolveDefaultHookExecutable()
    }

    public static func resolveDefaultHookExecutable() -> String {
        let fm = FileManager.default
        let current = Bundle.main.bundleURL
        let bundleHelper = current.appendingPathComponent("Contents/Helpers/trellis-card-hook").path
        if fm.isExecutableFile(atPath: bundleHelper) {
            return bundleHelper
        }
        if let argv0 = ProcessInfo.processInfo.arguments.first, !argv0.isEmpty {
            let argvURL = URL(fileURLWithPath: argv0).standardizedFileURL
            let siblingHelper = argvURL
                .deletingLastPathComponent()
                .appendingPathComponent("trellis-card-hook")
                .path
            if fm.isExecutableFile(atPath: siblingHelper) {
                return siblingHelper
            }
            let base = argvURL.lastPathComponent.lowercased()
            if (base == "trellis-card-hook" || base == "trellis-card"),
               fm.isExecutableFile(atPath: argvURL.path) {
                return argvURL.path
            }
        }
        let installedHelper = "/Applications/TrellisHUD.app/Contents/Helpers/trellis-card-hook"
        if fm.isExecutableFile(atPath: installedHelper) {
            return installedHelper
        }
        return "/usr/local/bin/trellis-card-hook"
    }

    public static func extractExecutablePath(from command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let exePath: String
        if trimmed.hasPrefix("'") {
            var idx = trimmed.index(after: trimmed.startIndex)
            var result = ""
            var closed = false
            while idx < trimmed.endIndex {
                let ch = trimmed[idx]
                if ch == "'" {
                    let rest = trimmed[trimmed.index(after: idx)...]
                    if rest.hasPrefix("\\''") {
                        result.append("'")
                        idx = trimmed.index(idx, offsetBy: 4)
                        continue
                    }
                    closed = true
                    break
                }
                result.append(ch)
                idx = trimmed.index(after: idx)
            }
            guard closed, !result.isEmpty else { return nil }
            exePath = result
        } else if trimmed.hasPrefix("\"") {
            var idx = trimmed.index(after: trimmed.startIndex)
            var result = ""
            var closed = false
            while idx < trimmed.endIndex {
                let ch = trimmed[idx]
                if ch == "\\", trimmed.index(after: idx) < trimmed.endIndex {
                    let next = trimmed.index(after: idx)
                    result.append(trimmed[next])
                    idx = trimmed.index(after: next)
                    continue
                }
                if ch == "\"" {
                    closed = true
                    break
                }
                result.append(ch)
                idx = trimmed.index(after: idx)
            }
            guard closed, !result.isEmpty else { return nil }
            exePath = result
        } else {
            guard let hookRange = trimmed.range(of: " hook ") else { return nil }
            let raw = String(trimmed[..<hookRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { return nil }
            exePath = raw
        }

        let base = URL(fileURLWithPath: exePath).lastPathComponent.lowercased()
        guard base == "trellis-card" || base == "trellis-card-hook" || base == "trellis-hud" else {
            return nil
        }
        return exePath
    }

    public static func extractOwnedCommandExecutables(from value: Any) -> [String] {
        var found: [String] = []
        collectOwnedExecutables(from: value, into: &found)
        return found
    }

    private static func collectOwnedExecutables(from value: Any, into results: inout [String]) {
        if let dict = value as? [String: Any] {
            if let cmd = dict["command"] as? String, isOwnedCommand(cmd),
               let exe = extractExecutablePath(from: cmd) {
                results.append(exe)
            }
            for nested in dict.values {
                collectOwnedExecutables(from: nested, into: &results)
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                collectOwnedExecutables(from: item, into: &results)
            }
        }
    }

    public static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func isOwnedCommand(_ command: String) -> Bool {
        let unescaped = command
            .replacingOccurrences(of: "'\\''", with: "'")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
        guard let hookRange = unescaped.range(of: " hook ") else { return false }
        let exePath = String(unescaped[..<hookRange.lowerBound])
        let base = URL(fileURLWithPath: exePath).lastPathComponent.lowercased()
        return base == "trellis-card"
            || base == "trellis-card-hook"
            || base == "trellis-hud"
    }

    public func configPath(for agent: AgentKind) -> URL {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch agent {
        case .claude:
            if let p = env["TRELLIS_CARD_CLAUDE_CONFIG"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".claude/settings.json")
        case .codex:
            if let p = env["TRELLIS_CARD_CODEX_CONFIG"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".codex/hooks.json")
        case .cursor:
            if let p = env["TRELLIS_CARD_CURSOR_CONFIG"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".cursor/hooks.json")
        case .pi:
            if let p = env["TRELLIS_CARD_PI_EXTENSIONS_FILE"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".pi/agent/extensions/trellis-card.ts")
        case .opencode:
            if let p = env["TRELLIS_CARD_OPENCODE_PLUGIN_FILE"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".config/opencode/plugins/trellis-card.js")
        case .dsh:
            if let p = env["TRELLIS_CARD_DSH_DIR"] { return URL(fileURLWithPath: p, isDirectory: true) }
            return configStore.configDir.appendingPathComponent("agents/dsh-trellis-bridge", isDirectory: true)
        case .antigravity:
            if let p = env["TRELLIS_CARD_ANTIGRAVITY_CONFIG"] { return URL(fileURLWithPath: p) }
            return home.appendingPathComponent(".gemini/config/hooks.json")
        case .unknown:
            return configStore.configDir.appendingPathComponent("hooks.json")
        }
    }

    public func hookCommand(for agent: AgentKind) -> String {
        "\(Self.shellSingleQuote(hookExecutablePath)) hook --agent \(agent.rawValue)"
    }

    public func status(for agent: AgentKind) -> HookInstallStatus {
        let path = configPath(for: agent)
        let fm = FileManager.default
        switch agent {
        case .pi, .opencode:
            let exists = fm.fileExists(atPath: path.path)
            return HookInstallStatus(
                agent: agent,
                installed: exists,
                configExists: exists,
                configPath: path.path,
                health: exists ? .installed : .missing,
                diagnostic: nil
            )
        case .dsh:
            let pkgExists = fm.fileExists(atPath: path.appendingPathComponent("package.json").path)
            let mounted = isDSHMountedInProfile()
            if pkgExists && mounted {
                return HookInstallStatus(
                    agent: agent,
                    installed: true,
                    configExists: true,
                    configPath: path.path,
                    health: .installed,
                    diagnostic: nil
                )
            }
            if pkgExists != mounted {
                let reason = pkgExists
                    ? "DSH bridge files exist but plugin is not mounted in web profile."
                    : "DSH plugin is mounted in web profile but bridge files are missing."
                return HookInstallStatus(
                    agent: agent,
                    installed: false,
                    configExists: pkgExists,
                    configPath: path.path,
                    health: .degraded,
                    diagnostic: reason
                )
            }
            return HookInstallStatus(
                agent: agent,
                installed: false,
                configExists: false,
                configPath: path.path,
                health: .missing,
                diagnostic: nil
            )
        case .claude, .codex, .cursor, .antigravity:
            let exists = fm.fileExists(atPath: path.path)
            guard exists else {
                return HookInstallStatus(
                    agent: agent,
                    installed: false,
                    configExists: false,
                    configPath: path.path,
                    health: .missing,
                    diagnostic: nil
                )
            }
            guard let data = try? Data(contentsOf: path),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                return HookInstallStatus(
                    agent: agent,
                    installed: false,
                    configExists: true,
                    configPath: path.path,
                    health: .degraded,
                    diagnostic: "Invalid JSON in hook configuration."
                )
            }
            guard Self.containsOwnedCommand(obj) else {
                return HookInstallStatus(
                    agent: agent,
                    installed: false,
                    configExists: true,
                    configPath: path.path,
                    health: .missing,
                    diagnostic: nil
                )
            }
            let ownedExecutables = Self.extractOwnedCommandExecutables(from: obj)
            if let missingExe = ownedExecutables.first(where: { !fm.isExecutableFile(atPath: $0) }) {
                return HookInstallStatus(
                    agent: agent,
                    installed: false,
                    configExists: true,
                    configPath: path.path,
                    health: .degraded,
                    diagnostic: "Hook executable not found or not executable: \(missingExe)"
                )
            }
            if agent == .codex {
                let tomlURL = codexConfigTOMLURL()
                let tomlText = (try? String(contentsOf: tomlURL, encoding: .utf8)) ?? ""
                if !Self.isCodexHooksFeatureEnabled(tomlText) {
                    return HookInstallStatus(
                        agent: agent,
                        installed: false,
                        configExists: true,
                        configPath: path.path,
                        health: .degraded,
                        diagnostic: "Codex hooks.json is registered but [features] hooks = true is missing in config.toml."
                    )
                }
            }
            return HookInstallStatus(
                agent: agent,
                installed: true,
                configExists: true,
                configPath: path.path,
                health: .installed,
                diagnostic: nil
            )
        case .unknown:
            return HookInstallStatus(
                agent: agent,
                installed: false,
                configExists: false,
                configPath: path.path,
                health: .missing,
                diagnostic: nil
            )
        }
    }

    public func allStatuses() -> [HookInstallStatus] {
        Self.supportedAgents.map { status(for: $0) }
    }

    @discardableResult
    public func install(agent: AgentKind, uninstall: Bool = false) throws -> URL {
        let targetPath = configPath(for: agent)
        switch agent {
        case .pi:
            try writeStandaloneTemplate(relativePath: "pi_bridge.ts", to: targetPath, uninstall: uninstall)
            return targetPath
        case .opencode:
            try writeStandaloneTemplate(relativePath: "opencode_plugin.js", to: targetPath, uninstall: uninstall)
            return targetPath
        case .dsh:
            if uninstall {
                try uninstallDSHBridge(at: targetPath)
            } else {
                try installDSHBridge(at: targetPath)
            }
            return targetPath
        case .claude, .codex, .cursor, .antigravity:
            let command = hookCommand(for: agent)
            let (loaded, existed) = try loadJSONObject(at: targetPath)
            let updated: [String: Any]
            switch agent {
            case .cursor:
                updated = try Self.mergeCursorHooks(root: loaded, command: command, uninstall: uninstall)
            case .antigravity:
                updated = try Self.mergeAntigravityHooks(root: loaded, command: command, uninstall: uninstall)
            default:
                updated = try Self.mergeStandardHooks(root: loaded, command: command, uninstall: uninstall)
            }
            if !uninstall || existed {
                try writeJSONAtomic(updated, to: targetPath)
            }
            if agent == .codex && !uninstall {
                try enableCodexHooksFeature()
            }
            if agent == .antigravity && ProcessInfo.processInfo.environment["TRELLIS_CARD_ANTIGRAVITY_CONFIG"] == nil {
                cleanupLegacyAntigravityConfig()
            }
            return targetPath
        case .unknown:
            throw NSError(domain: "HookInstaller", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Unsupported agent kind: unknown",
            ])
        }
    }

    // MARK: - JSON Merge Logic (Pure & Testable)

    public static func mergeStandardHooks(
        root: [String: Any],
        command: String,
        uninstall: Bool
    ) throws -> [String: Any] {
        var result = root
        var hooks = (result["hooks"] as? [String: Any]) ?? [:]
        if uninstall {
            for (key, value) in hooks {
                let cleaned = removeOwnedCommands(from: value)
                if let arr = cleaned as? [Any], arr.isEmpty {
                    hooks.removeValue(forKey: key)
                } else {
                    hooks[key] = cleaned
                }
            }
            result["hooks"] = hooks
            return result
        }

        for event in claudeCodexEvents {
            let entries = (hooks[event] as? [Any]) ?? []
            var updatedEntries: [Any] = []
            var replacedOwned = false
            var wildcardGroupIndex: Int?

            for entry in entries {
                if var entryObj = entry as? [String: Any],
                   let nested = entryObj["hooks"] as? [Any] {
                    let matcher = (entryObj["matcher"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if wildcardGroupIndex == nil && (matcher.isEmpty || matcher == "*") {
                        wildcardGroupIndex = updatedEntries.count
                    }
                    var updatedNested: [Any] = []
                    for item in nested {
                        if var dict = item as? [String: Any],
                           let cmd = dict["command"] as? String,
                           isOwnedCommand(cmd) {
                            if !replacedOwned {
                                dict["command"] = command
                                updatedNested.append(dict)
                                replacedOwned = true
                            }
                            continue
                        }
                        updatedNested.append(item)
                    }
                    entryObj["hooks"] = updatedNested
                    updatedEntries.append(entryObj)
                } else if var dict = entry as? [String: Any],
                          let cmd = dict["command"] as? String,
                          isOwnedCommand(cmd) {
                    if !replacedOwned {
                        dict["command"] = command
                        updatedEntries.append(dict)
                        replacedOwned = true
                    }
                    continue
                } else {
                    updatedEntries.append(entry)
                }
            }

            if !replacedOwned {
                if let targetIdx = wildcardGroupIndex,
                   var entryObj = updatedEntries[targetIdx] as? [String: Any],
                   var nested = entryObj["hooks"] as? [Any] {
                    nested.append(["type": "command", "command": command])
                    entryObj["hooks"] = nested
                    updatedEntries[targetIdx] = entryObj
                } else {
                    updatedEntries.append([
                        "matcher": "*",
                        "hooks": [["type": "command", "command": command]],
                    ])
                }
            }
            hooks[event] = updatedEntries
        }
        result["hooks"] = hooks
        return result
    }

    public static func mergeCursorHooks(
        root: [String: Any],
        command: String,
        uninstall: Bool
    ) throws -> [String: Any] {
        var result = root
        if result["version"] == nil {
            result["version"] = 1
        }
        var hooks = (result["hooks"] as? [String: Any]) ?? [:]
        if uninstall {
            for (key, value) in hooks {
                let cleaned = removeOwnedCommands(from: value)
                if let arr = cleaned as? [Any], arr.isEmpty {
                    hooks.removeValue(forKey: key)
                } else {
                    hooks[key] = cleaned
                }
            }
            result["hooks"] = hooks
            return result
        }

        for event in cursorEvents {
            var entries = (hooks[event] as? [Any]) ?? []
            var updatedExisting = false
            for idx in entries.indices {
                if var dict = entries[idx] as? [String: Any],
                   let cmd = dict["command"] as? String,
                   isOwnedCommand(cmd) {
                    dict["command"] = command
                    if event == "preToolUse", dict["matcher"] == nil {
                        dict["matcher"] = cursorPreToolMatcher
                    }
                    entries[idx] = dict
                    updatedExisting = true
                }
            }
            if !updatedExisting {
                var hookEntry: [String: Any] = ["command": command, "timeout": 30]
                if event == "preToolUse" {
                    hookEntry["matcher"] = cursorPreToolMatcher
                }
                entries.append(hookEntry)
            }
            hooks[event] = entries
        }
        result["hooks"] = hooks
        return result
    }

    /// Antigravity global `~/.gemini/config/hooks.json` uses top-level named groups:
    /// `{ "trellis-hud": { "enabled": true, "SessionStart": [...], "PreInvocation": [...], "PostToolUse": [...], "Stop": [...] } }`.
    ///
    /// Deliberately omits `PreToolUse`: Antigravity `PreToolUse` is a permission gate whose required `decision`
    /// has no neutral passthrough (`allow` would bypass host approval policies; `ask` forces prompts on `*`).
    /// `PostToolUse` already delivers full `toolCall` metadata with passive `{}` responses.
    public static func mergeAntigravityHooks(
        root: [String: Any],
        command: String,
        uninstall: Bool
    ) throws -> [String: Any] {
        var result = root
        if uninstall {
            result.removeValue(forKey: antigravityHookKey)
            for (key, value) in result {
                if containsOwnedCommand(value) {
                    result[key] = removeOwnedCommands(from: value)
                }
            }
            return result
        }

        func cmdEntry(for event: String) -> [String: Any] {
            [
                "type": "command",
                "command": "\(command) --event \(event)",
                "timeout": 10,
            ]
        }

        result[antigravityHookKey] = [
            "enabled": true,
            "SessionStart": [cmdEntry(for: "SessionStart")],
            "PreInvocation": [cmdEntry(for: "PreInvocation")],
            "PostToolUse": [
                [
                    "matcher": "*",
                    "hooks": [cmdEntry(for: "PostToolUse")],
                ],
            ],
            "Stop": [cmdEntry(for: "Stop")],
        ]
        return result
    }

    public static func containsOwnedCommand(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            if let cmd = dict["command"] as? String, isOwnedCommand(cmd) {
                return true
            }
            return dict.values.contains { containsOwnedCommand($0) }
        }
        if let arr = value as? [Any] {
            return arr.contains { containsOwnedCommand($0) }
        }
        return false
    }

    public static func removeOwnedCommands(from value: Any) -> Any {
        if var dict = value as? [String: Any] {
            if let hooks = dict["hooks"] {
                dict["hooks"] = removeOwnedCommands(from: hooks)
            }
            return dict
        }
        if let arr = value as? [Any] {
            var filtered: [Any] = []
            for item in arr {
                if let dict = item as? [String: Any],
                   let cmd = dict["command"] as? String,
                   isOwnedCommand(cmd) {
                    continue
                }
                let cleaned = removeOwnedCommands(from: item)
                // Strip empty wrapper objects like `{"matcher": "*", "hooks": []}` left behind after uninstall.
                if let cleanedDict = cleaned as? [String: Any],
                   let nestedHooks = cleanedDict["hooks"] as? [Any],
                   nestedHooks.isEmpty,
                   containsOwnedCommand(item) {
                    continue
                }
                filtered.append(cleaned)
            }
            return filtered
        }
        return value
    }

    // MARK: - Codex TOML, Standalone Templates & DSH

    /// Removes legacy `~/.agents/hooks.json` `trellis-hud` entries written by earlier versions
    /// before Antigravity global hooks moved to `~/.gemini/config/hooks.json`.
    private func cleanupLegacyAntigravityConfig() {
        let legacyURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agents/hooks.json")
        guard FileManager.default.fileExists(atPath: legacyURL.path),
              let (loaded, _) = try? loadJSONObject(at: legacyURL),
              loaded[Self.antigravityHookKey] != nil || Self.containsOwnedCommand(loaded),
              let cleaned = try? Self.mergeAntigravityHooks(root: loaded, command: "", uninstall: true) else {
            return
        }
        if cleaned.isEmpty {
            try? FileManager.default.removeItem(at: legacyURL)
        } else {
            try? writeJSONAtomic(cleaned, to: legacyURL)
        }
    }

    private func codexConfigTOMLURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let p = env["TRELLIS_CARD_CODEX_CONFIG_TOML"] {
            return URL(fileURLWithPath: p)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    }

    private func enableCodexHooksFeature() throws {
        let tomlURL = codexConfigTOMLURL()
        let existing: String
        if FileManager.default.fileExists(atPath: tomlURL.path) {
            existing = try String(contentsOf: tomlURL, encoding: .utf8)
        } else {
            existing = ""
        }
        let updated = Self.upsertCodexHooksTOML(existing)
        try writeDataAtomic(Data(updated.utf8), to: tomlURL)
    }

    private static func stripTOMLInlineComment(_ rawLine: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var result = ""
        for ch in rawLine {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                result.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                break
            }
            result.append(ch)
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    public static func isCodexHooksFeatureEnabled(_ content: String) -> Bool {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inFeatures = false

        for rawLine in lines {
            let clean = stripTOMLInlineComment(rawLine)
            guard !clean.isEmpty else { continue }
            if clean.hasPrefix("[") && clean.hasSuffix("]") {
                inFeatures = (clean == "[features]")
                continue
            }
            if inFeatures, let eq = clean.firstIndex(of: "=") {
                let lhs = clean[..<eq].trimmingCharacters(in: .whitespaces)
                let rhs = clean[clean.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
                if lhs == "hooks" {
                    return rhs == "true"
                }
            }
        }
        return false
    }

    public static func upsertCodexHooksTOML(_ content: String) -> String {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var inFeatures = false
        var featuresHeaderIdx: Int?
        var hooksLineIdx: Int?

        for (idx, rawLine) in lines.enumerated() {
            let clean = stripTOMLInlineComment(rawLine)
            guard !clean.isEmpty else { continue }
            if clean.hasPrefix("[") && clean.hasSuffix("]") {
                inFeatures = (clean == "[features]")
                if inFeatures { featuresHeaderIdx = idx }
                continue
            }
            if inFeatures, let eq = clean.firstIndex(of: "=") {
                let lhs = clean[..<eq].trimmingCharacters(in: .whitespaces)
                if lhs == "hooks" {
                    hooksLineIdx = idx
                    break
                }
            }
        }

        if let idx = hooksLineIdx {
            lines[idx] = "hooks = true"
        } else if let headerIdx = featuresHeaderIdx {
            lines.insert("hooks = true", at: headerIdx + 1)
        } else {
            if normalized.isEmpty {
                lines = ["[features]", "hooks = true"]
            } else {
                if !normalized.hasSuffix("\n") {
                    lines.append("")
                }
                lines.append("[features]")
                lines.append("hooks = true")
            }
        }
        return lines.joined(separator: "\n") + (lines.last?.isEmpty == true ? "" : "\n")
    }

    private func writeStandaloneTemplate(relativePath: String, to targetPath: URL, uninstall: Bool) throws {
        let fm = FileManager.default
        if uninstall {
            if fm.fileExists(atPath: targetPath.path) {
                try fm.removeItem(at: targetPath)
            }
            return
        }
        let content = try loadBundledTemplate(relativePath: relativePath)
        try writeDataAtomic(content, to: targetPath)
    }

    /// Resolves template assets across app bundles, helper-relative paths, and repo dev trees.
    /// `Resources/templates` is the single source of truth.
    public static func locateTemplatesDirectory() -> URL? {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        var candidates: [URL] = []

        if let override = env["TRELLIS_HUD_TEMPLATES_DIR"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: ConfigStore.expandHome(override), isDirectory: true))
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("templates", isDirectory: true))
            candidates.append(resURL.appendingPathComponent("Templates", isDirectory: true))
        }
        if let exeArg = ProcessInfo.processInfo.arguments.first {
            let exeURL = URL(fileURLWithPath: exeArg).standardizedFileURL.resolvingSymlinksInPath()
            let exeDir = exeURL.deletingLastPathComponent()
            // Contents/MacOS/TrellisHUD or Contents/Helpers/trellis-card-hook -> Contents/Resources/templates
            candidates.append(exeDir.deletingLastPathComponent().appendingPathComponent("Resources/templates", isDirectory: true))
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("Resources/templates", isDirectory: true))

        for dir in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue {
                return dir
            }
        }
        return nil
    }

    private func loadBundledTemplate(relativePath: String) throws -> Data {
        if let root = Self.locateTemplatesDirectory() {
            let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return try Data(contentsOf: fileURL)
            }
        }
        throw NSError(domain: "HookInstaller", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Bundled template not found: \(relativePath)",
        ])
    }

    private func installDSHBridge(at dir: URL) throws {
        let fm = FileManager.default
        let existedBefore = fm.fileExists(atPath: dir.path)
        do {
            try fm.createDirectory(at: dir.appendingPathComponent("src", isDirectory: true), withIntermediateDirectories: true)
            for rel in ["package.json", "cordis.patch.yml", "src/index.js", "src/lib.js"] {
                let data = try loadBundledTemplate(relativePath: "dsh/\(rel)")
                try writeDataAtomic(data, to: dir.appendingPathComponent(rel))
            }
            _ = try runDSHPlugin(args: ["add", "link:\(dir.path)"])
        } catch {
            if !existedBefore {
                try? fm.removeItem(at: dir)
            }
            throw error
        }
    }

    private func uninstallDSHBridge(at dir: URL) throws {
        _ = try? runDSHPlugin(args: ["remove", "dsh-trellis-bridge"])
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    private func isDSHMountedInProfile() -> Bool {
        let env = ProcessInfo.processInfo.environment
        let manifestURL: URL
        if let override = env["TRELLIS_CARD_DSH_PROFILE_MANIFEST"] {
            manifestURL = URL(fileURLWithPath: override)
        } else {
            manifestURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".dsh/profiles/web/package.json")
        }
        guard let data = try? Data(contentsOf: manifestURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dsh = obj["dsh"] as? [String: Any],
              let profile = dsh["profile"] as? [String: Any],
              let bundles = profile["bundles"] as? [String] else {
            return false
        }
        return bundles.contains("dsh-trellis-bridge")
    }

    private func runDSHPlugin(args: [String]) throws -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/dsh",
            "/usr/local/bin/dsh",
            "/usr/bin/dsh",
            "\(home)/.local/bin/dsh",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw NSError(domain: "HookInstaller", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "dsh CLI not found. Install DeepSeek Harness first.",
            ])
        }
        let result = SubprocessRunner.run(
            executable: bin,
            arguments: ["plugin", "--profile", "web"] + args,
            environment: TaskActionRunner.augmentedEnvironment(),
            timeoutSeconds: 15.0
        )
        guard result.succeeded else {
            let reason = result.timedOut ? "timed out" : "\(result.stderr)\(result.stdout)"
            throw NSError(domain: "HookInstaller", code: Int(result.exitCode), userInfo: [
                NSLocalizedDescriptionKey: "dsh plugin failed: \(reason)",
            ])
        }
        return result.stdout
    }

    private func loadJSONObject(at url: URL) throws -> ([String: Any], Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ([:], false)
        }
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "HookInstaller", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Hook config root must be a JSON object: \(url.path)",
            ])
        }
        return (obj, true)
    }

    private func writeJSONAtomic(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try writeDataAtomic(data, to: url)
    }

    private func writeDataAtomic(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}
