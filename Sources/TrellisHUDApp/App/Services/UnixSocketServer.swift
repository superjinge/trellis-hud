import Darwin
import Foundation
import os
import TrellisCore

/// POSIX `AF_UNIX` stream socket server + event-driven inbox fallback watcher.
/// Delegates FNV-1a socket hashing, `0600` owner-only permissions, NDJSON decoding, and inbox draining
/// directly to `TrellisCore.ConfigStore` & `TrellisCore.UnixSocketProtocol`.
public final class HUDUnixSocketServer: @unchecked Sendable {
    private enum ServerLifecycle {
        case stopped
        case running
    }

    private struct WatchedInbox {
        let url: URL
        let source: DispatchSourceFileSystemObject
        let fd: Int32
    }

    private static let maxClientPayloadBytes = 2 * 1024 * 1024 // 2 MiB safety cap

    private let queue = DispatchQueue(label: "com.superjinge.trellis-hud.ipc.accept", qos: .userInitiated)
    private let clientReadQueue = DispatchQueue(
        label: "com.superjinge.trellis-hud.ipc.client-read",
        qos: .utility,
        attributes: .concurrent
    )
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let socketPaths: [String]
    private let inboxDirs: [URL]
    private let onEvents: @Sendable ([HookEvent]) -> Void
    private let stoppedFlag = OSAllocatedUnfairLock(initialState: true)

    private var lifecycle: ServerLifecycle = .stopped
    private var acceptSources: [DispatchSourceRead] = []
    private var boundSocketPaths: Set<String> = []
    private var inboxWatchers: [String: WatchedInbox] = [:]
    private var fallbackTimer: DispatchSourceTimer?

    public init(
        socketPaths: [String]? = nil,
        inboxDirs: [URL]? = nil,
        onEvents: @escaping @Sendable ([HookEvent]) -> Void
    ) {
        self.socketPaths = socketPaths ?? Self.defaultSocketPaths()
        self.inboxDirs = inboxDirs ?? Self.defaultInboxDirs()
        self.onEvents = onEvents
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    /// Computes both `Application Support/trellis-card` (canonical macOS `ConfigStore`) and `~/.config/trellis-card`
    /// socket paths via `TrellisCore.ConfigStore.socketPath(for:)` so legacy & new hooks both deliver cleanly.
    /// Also includes resolved-symlink variants when they differ from raw paths (preserving wire compatibility).
    public static func defaultSocketPaths() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            ConfigStore.defaultConfigDir().path,
            home.appendingPathComponent("Library/Application Support/trellis-card").path,
            home.appendingPathComponent(".config/trellis-card").path,
        ]
        var result: [String] = []
        var seen = Set<String>()
        for dir in candidates {
            let rawSock = ConfigStore.socketPath(for: dir)
            if seen.insert(rawSock).inserted {
                result.append(rawSock)
            }
            let rawTrimmed = dir.hasSuffix("/") && dir.count > 1 ? String(dir.dropLast()) : dir
            let resolvedDir = ConfigStore.normalizePath(dir)
            if resolvedDir != rawTrimmed {
                let resolvedSock = ConfigStore.socketPath(for: resolvedDir)
                if seen.insert(resolvedSock).inserted {
                    result.append(resolvedSock)
                }
            }
        }
        return result
    }

    public static func defaultInboxDirs() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let urls = [
            ConfigStore.defaultConfigDir().appendingPathComponent("inbox", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/trellis-card/inbox", isDirectory: true),
            home.appendingPathComponent(".config/trellis-card/inbox", isDirectory: true),
        ]
        var unique: [URL] = []
        var seen = Set<String>()
        for url in urls where seen.insert(ConfigStore.normalizePath(url.path)).inserted {
            unique.append(url)
        }
        return unique
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopLocked()
            self.lifecycle = .running
            self.stoppedFlag.withLock { $0 = false }
            for path in self.socketPaths {
                self.bindSocketLocked(at: path)
            }
            self.drainInboxesLocked()
            self.startInboxWatchersLocked()
        }
    }

    /// Safe to invoke from any queue, including `deinit` running on `self.queue` (avoids `queue.sync` deadlock).
    public func stop() {
        stoppedFlag.withLock { $0 = true }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopLocked()
        } else {
            queue.sync {
                stopLocked()
            }
        }
    }

    private func stopLocked() {
        lifecycle = .stopped
        stoppedFlag.withLock { $0 = true }

        fallbackTimer?.cancel()
        fallbackTimer = nil

        // Every FD is closed exclusively inside its DispatchSource cancel handler to prevent FD-reuse UB.
        for watcher in inboxWatchers.values {
            watcher.source.cancel()
        }
        inboxWatchers.removeAll()

        for source in acceptSources {
            source.cancel()
        }
        acceptSources.removeAll()

        for path in boundSocketPaths {
            unlink(path)
        }
        boundSocketPaths.removeAll()
    }

    private func bindSocketLocked(at path: String) {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        unlink(path)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            return
        }

        // Restrict socket permissions strictly to the current user (0600)
        UnixSocketProtocol.setOwnerOnlyPermissions(socketPath: path)
        boundSocketPaths.insert(path)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnectionsLocked(serverFD: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()

        acceptSources.append(source)
    }

    private func acceptPendingConnectionsLocked(serverFD: Int32) {
        guard lifecycle == .running else { return }
        while lifecycle == .running {
            var clientAddr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &len)
                }
            }
            if clientFD < 0 {
                break
            }
            let deliver = onEvents
            let stopped = stoppedFlag
            clientReadQueue.async {
                Self.readClientPayload(fd: clientFD, stoppedFlag: stopped, onEvents: deliver)
            }
        }
    }

    private static func readClientPayload(
        fd: Int32,
        stoppedFlag: OSAllocatedUnfairLock<Bool>,
        onEvents: @escaping @Sendable ([HookEvent]) -> Void
    ) {
        defer { Darwin.close(fd) }
        guard !stoppedFlag.withLock({ $0 }) else { return }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !stoppedFlag.withLock({ $0 }) {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                let remaining = maxClientPayloadBytes - data.count
                if remaining <= 0 { break }
                data.append(contentsOf: buffer[0..<min(count, remaining)])
                if data.count >= maxClientPayloadBytes { break }
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }

        guard !stoppedFlag.withLock({ $0 }),
              let text = String(data: data, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        var events: [HookEvent] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let event = try? UnixSocketProtocol.decodeEvent(trimmed) {
                events.append(event)
            }
        }
        guard !events.isEmpty, !stoppedFlag.withLock({ $0 }) else { return }
        onEvents(events)
    }

    private func startInboxWatchersLocked() {
        reattachMissingVnodeWatchersLocked()
        // Low-power 3-second fallback handles inboxes created after startup without disturbing healthy watchers.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(3), repeating: .seconds(3), leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self, self.lifecycle == .running else { return }
            self.drainInboxesLocked()
            self.reattachMissingVnodeWatchersLocked()
        }
        timer.resume()
        fallbackTimer = timer
    }

    private func attachVnodeWatcherLocked(for dir: URL, key: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return
        }
        let fd = Darwin.open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.lifecycle == .running else { return }
            let flags = source?.data ?? []
            if flags.contains(.delete) || flags.contains(.rename) {
                var watchedStat = stat()
                var pathStat = stat()
                let probeFD = Darwin.open(dir.path, O_EVTONLY)
                defer {
                    if probeFD >= 0 {
                        Darwin.close(probeFD)
                    }
                }
                let sameInode = probeFD >= 0
                    && Darwin.fstat(fd, &watchedStat) == 0
                    && Darwin.fstat(probeFD, &pathStat) == 0
                    && (pathStat.st_mode & S_IFMT) == S_IFDIR
                    && watchedStat.st_dev == pathStat.st_dev
                    && watchedStat.st_ino == pathStat.st_ino
                if !sameInode {
                    if let removed = self.inboxWatchers.removeValue(forKey: key) {
                        removed.source.cancel()
                    }
                    self.reattachMissingVnodeWatchersLocked()
                    self.drainInboxesLocked()
                    return
                }
            }
            self.drainInboxesLocked()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.resume()
        inboxWatchers[key] = WatchedInbox(url: dir, source: source, fd: fd)
    }

    private func reattachMissingVnodeWatchersLocked() {
        guard lifecycle == .running else { return }
        for dir in inboxDirs {
            let key = ConfigStore.normalizePath(dir.path)
            guard inboxWatchers[key] == nil else { continue }
            attachVnodeWatcherLocked(for: dir, key: key)
        }
    }

    private func drainInboxesLocked() {
        guard lifecycle == .running else { return }
        var collected: [HookEvent] = []
        for dir in inboxDirs {
            let events = UnixSocketProtocol.drainQueue(dir: dir)
            if !events.isEmpty {
                collected.append(contentsOf: events)
            }
        }
        guard !collected.isEmpty, lifecycle == .running, !stoppedFlag.withLock({ $0 }) else { return }
        onEvents(collected)
    }
}
