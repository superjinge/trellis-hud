import CoreServices
import Foundation
import TrellisCore

/// Native macOS FSEvents watcher with 300ms trailing debounce.
/// Watches all discovered `.trellis/` directories plus `~/.trellis/channels/` and emits granular `WorkspaceChangeBatch` values.
public final class FSEventsWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.superjinge.trellis-hud.fsevents", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let debounceInterval: TimeInterval
    private let onChange: @Sendable (WorkspaceChangeBatch) -> Void

    private var streamRef: FSEventStreamRef?
    private var watchedPaths: [String] = []
    private var pendingDebounce: DispatchWorkItem?
    private var pendingBatch: WorkspaceChangeBatch?
    private var isStopped = false
    private let channelsRoot: String

    public init(
        debounceInterval: TimeInterval = 0.30,
        channelsRoot: String? = nil,
        onChange: @escaping @Sendable (WorkspaceChangeBatch) -> Void
    ) {
        self.debounceInterval = debounceInterval
        self.channelsRoot = channelsRoot
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".trellis/channels").path
        self.onChange = onChange
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    deinit {
        stop()
    }

    /// Updates the watched directory set. Automatically includes `~/.trellis/channels/` if present.
    /// Ignored after `stop()` so shutdown races cannot resurrect a stopped stream.
    public func updatePaths(_ trellisDirs: [String]) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            var desired = Set(trellisDirs.filter { FileManager.default.fileExists(atPath: $0) })
            if FileManager.default.fileExists(atPath: self.channelsRoot) {
                desired.insert(self.channelsRoot)
            } else {
                let homeTrellis = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".trellis").path
                if FileManager.default.fileExists(atPath: homeTrellis) {
                    desired.insert(homeTrellis)
                }
            }
            let sorted = desired.sorted()
            guard sorted != self.watchedPaths else { return }
            self.watchedPaths = sorted
            self.restartStreamLocked()
        }
    }

    /// Safe to invoke from any queue, including `deinit` triggered on `self.queue` (prevents `queue.sync` deadlock).
    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopLocked()
        } else {
            queue.sync {
                stopLocked()
            }
        }
    }

    private func stopLocked() {
        isStopped = true
        watchedPaths.removeAll()
        pendingDebounce?.cancel()
        pendingDebounce = nil
        pendingBatch = nil
        tearDownStreamLocked()
    }

    private func tearDownStreamLocked() {
        guard let stream = streamRef else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        streamRef = nil
    }

    private func restartStreamLocked() {
        tearDownStreamLocked()
        guard !watchedPaths.isEmpty else { return }

        let pathsToWatch = watchedPaths as CFArray
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, clientInfo, numEvents, eventPaths, _, _ in
            guard let clientInfo else { return }
            let watcher = Unmanaged<FSEventsWatcher>.fromOpaque(clientInfo).takeUnretainedValue()
            let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            var paths: [String] = []
            paths.reserveCapacity(numEvents)
            for idx in 0..<numEvents {
                if let ptr = CFArrayGetValueAtIndex(cfArray, idx) {
                    let cfStr = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue()
                    paths.append(cfStr as String)
                }
            }
            watcher.handleRawPaths(paths)
        }

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagIgnoreSelf
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.15,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            watchedPaths.removeAll()
            return
        }
        streamRef = stream
    }

    private func handleRawPaths(_ paths: [String]) {
        guard !isStopped else { return }
        let incoming = WorkspaceChangeClassifier.classify(paths: paths, channelsRoot: channelsRoot)
        guard !incoming.isEmpty else { return }

        if let existing = pendingBatch {
            pendingBatch = existing.merging(incoming)
        } else {
            pendingBatch = incoming
        }

        pendingDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDebounce = nil
            guard !self.isStopped, let batch = self.pendingBatch else { return }
            self.pendingBatch = nil
            self.onChange(batch)
        }
        pendingDebounce = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
