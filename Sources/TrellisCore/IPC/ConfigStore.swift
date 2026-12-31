import Darwin
import Foundation

// `struct flock` in Darwin shadows the `flock(2)` C function in Swift; bind it directly.
@_silgen_name("flock")
private func trellisFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Manages HUD configuration, socket path derivation, and inbox queue paths.
/// Wire- and path-compatible with `trellis-card` (`~/Library/Application Support/trellis-card/`).
public struct ConfigStore: Sendable {
    public let configDir: URL

    public init(configDir: URL? = nil) {
        if let configDir {
            self.configDir = configDir
        } else {
            self.configDir = Self.defaultConfigDir()
        }
    }

    public static func defaultConfigDir() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["TRELLIS_HUD_CONFIG_DIR"] ?? env["TRELLIS_CARD_CONFIG_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: expandHome(override), isDirectory: true)
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            return appSupport.appendingPathComponent("trellis-card", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/trellis-card", isDirectory: true)
    }

    public var configFileURL: URL {
        configDir.appendingPathComponent("config.json", isDirectory: false)
    }

    public var inboxDirURL: URL {
        configDir.appendingPathComponent("inbox", isDirectory: true)
    }

    /// Exact FNV-1a 64-bit socket path matching `trellis-card/src-tauri/src/config.rs::socket_path()`.
    public var socketPath: String {
        Self.socketPath(for: configDir.path)
    }

    public static func socketPath(for configDirPath: String) -> String {
        let normalized = configDirPath.hasSuffix("/") && configDirPath.count > 1
            ? String(configDirPath.dropLast())
            : configDirPath
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "/tmp/trellis-card-%016llx.sock", hash)
    }

    public static func expandHome(_ rawPath: String) -> String {
        if rawPath == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if rawPath.hasPrefix("~/") {
            let suffix = String(rawPath.dropFirst(2))
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(suffix).path
        }
        return rawPath
    }

    public static func normalizePath(_ rawPath: String) -> String {
        let expanded = expandHome(rawPath)
        let url = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
        let path = url.path
        if path.count > 1 && path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    /// Resolves a potentially relative or `~`-prefixed path against `baseDir` and normalizes it.
    /// Returns `nil` when `rawPath` is nil or whitespace-only.
    public static func resolvePath(_ rawPath: String?, relativeTo baseDir: String) -> String? {
        guard let trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let expanded = expandHome(trimmed)
        if expanded.hasPrefix("/") {
            return normalizePath(expanded)
        }
        let normalizedBase = normalizePath(baseDir)
        let joined = URL(fileURLWithPath: normalizedBase, isDirectory: true)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
        return normalizePath(joined)
    }

    /// Non-throwing read for UI startup: falls back to `HUDConfig()` if absent or corrupt.
    public func load() -> HUDConfig {
        (try? loadStrict()) ?? HUDConfig()
    }

    public static func clampEdgeVerticalRatio(_ value: Double) -> Double {
        guard value.isFinite else { return 0.35 }
        return min(max(value, 0.08), 0.92)
    }

    private static func sanitize(_ config: HUDConfig) -> HUDConfig {
        var copy = config
        copy.edgeVerticalRatio = clampEdgeVerticalRatio(config.edgeVerticalRatio)
        return copy
    }

    private func withConfigLock<T>(_ body: () throws -> T) throws -> T {
        let fm = FileManager.default
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        let lockPath = configDir.appendingPathComponent(".config.lock", isDirectory: false).path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
        guard fd >= 0 else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "Failed to open config lock at \(lockPath)"]
            )
        }
        defer { Darwin.close(fd) }
        var rc: Int32 = -1
        repeat {
            rc = trellisFlock(fd, LOCK_EX)
        } while rc != 0 && errno == EINTR
        if rc == 0 {
            defer { _ = trellisFlock(fd, LOCK_UN) }
            return try body()
        }
        let lockErr = errno
        if lockErr == ENOTSUP || lockErr == EOPNOTSUPP {
            return try body()
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(lockErr),
            userInfo: [NSLocalizedDescriptionKey: "Failed to acquire config lock at \(lockPath)"]
        )
    }

    /// Strict read used before mutating writes so transient I/O errors or corrupt JSON
    /// are never silently overwritten with empty defaults.
    public func loadStrict() throws -> HUDConfig {
        let fm = FileManager.default
        let primary = configFileURL
        let fallback = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/trellis-card/config.json", isDirectory: false)

        let sourceURL: URL
        if fm.fileExists(atPath: primary.path) {
            sourceURL = primary
        } else if fm.fileExists(atPath: fallback.path) {
            sourceURL = fallback
        } else {
            return HUDConfig()
        }

        let data = try Data(contentsOf: sourceURL)
        return Self.sanitize(try JSONDecoder().decode(HUDConfig.self, from: data))
    }

    public func save(_ config: HUDConfig) throws {
        try withConfigLock {
            try saveUnlocked(config)
        }
    }

    private func saveUnlocked(_ config: HUDConfig) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Self.sanitize(config))
        try data.write(to: configFileURL, options: .atomic)
    }

    @discardableResult
    public func addRoot(_ path: String) throws -> HUDConfig {
        try withConfigLock {
            var config = try loadStrict()
            let normalized = Self.normalizePath(path)
            config.initialized = true
            if !config.roots.contains(where: { Self.normalizePath($0) == normalized }) {
                config.roots.append(normalized)
            }
            try saveUnlocked(config)
            return config
        }
    }

    @discardableResult
    public func removeRoot(_ path: String) throws -> HUDConfig {
        try withConfigLock {
            var config = try loadStrict()
            let normalized = Self.normalizePath(path)
            config.roots.removeAll { $0 == path || Self.normalizePath($0) == normalized }
            try saveUnlocked(config)
            return config
        }
    }

    @discardableResult
    public func registerDynamicProject(_ path: String) throws -> Bool {
        let normalizedInput = Self.normalizePath(path)
        let resolvedRoot = WorktreeResolver.resolveTrellisProject(for: normalizedInput)?.trellisRoot ?? normalizedInput
        let normalized = Self.normalizePath(resolvedRoot)
        let tasksDir = URL(fileURLWithPath: normalized).appendingPathComponent(".trellis/tasks", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: tasksDir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return try withConfigLock {
            var config = try loadStrict()
            if config.dynamicProjects.contains(where: { Self.normalizePath($0) == normalized }) {
                return false
            }
            config.dynamicProjects.append(normalized)
            try saveUnlocked(config)
            return true
        }
    }
}
