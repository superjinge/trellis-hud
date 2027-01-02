import Darwin
import Foundation
import os

/// Thread-safe, allocation-light ISO8601 date parser shared by `ChannelReader` and `MemoryReader`.
internal enum ISO8601FastParser: Sendable {
    private final class Formatters: @unchecked Sendable {
        let withFractional: ISO8601DateFormatter
        let standard: ISO8601DateFormatter

        init() {
            let f1 = ISO8601DateFormatter()
            f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.withFractional = f1

            let f2 = ISO8601DateFormatter()
            f2.formatOptions = [.withInternetDateTime]
            self.standard = f2
        }
    }

    private static let lock = OSAllocatedUnfairLock(initialState: Formatters())

    /// Fast lock-free parser for standard RFC3339 timestamps (`YYYY-MM-DDTHH:MM:SS[.fff](Z|±HH:MM)`),
    /// with a thread-safe cached `ISO8601DateFormatter` fallback for non-standard variants.
    static func parse(_ value: String) -> Date? {
        if let fast = parseRFC3339Fast(value) {
            return fast
        }
        return lock.withLock { formatters in
            if let d = formatters.withFractional.date(from: value) {
                return d
            }
            return formatters.standard.date(from: value)
        }
    }

    private static func parseRFC3339Fast(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        guard bytes.count >= 20 else { return nil }
        guard bytes[4] == 45, bytes[7] == 45, (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58
        else { return nil }

        guard let year = parseDigits(bytes, 0, 4),
              let month = parseDigits(bytes, 5, 2),
              let day = parseDigits(bytes, 8, 2),
              let hour = parseDigits(bytes, 11, 2),
              let minute = parseDigits(bytes, 14, 2),
              let second = parseDigits(bytes, 17, 2)
        else { return nil }

        var idx = 19
        var fractionalSeconds = 0.0
        if idx < bytes.count && bytes[idx] == 46 { // '.'
            idx += 1
            var scale = 0.1
            var digits = 0
            while idx < bytes.count, bytes[idx] >= 48 && bytes[idx] <= 57 {
                if digits < 9 {
                    fractionalSeconds += Double(bytes[idx] - 48) * scale
                    scale *= 0.1
                }
                digits += 1
                idx += 1
            }
            if digits == 0 { return nil }
        }

        guard idx < bytes.count else { return nil }
        var tzOffsetSeconds = 0
        let tzMarker = bytes[idx]
        if tzMarker == 90 || tzMarker == 122 { // 'Z' or 'z'
            guard idx + 1 == bytes.count else { return nil }
        } else if tzMarker == 43 || tzMarker == 45 { // '+' or '-'
            let sign = tzMarker == 43 ? 1 : -1
            idx += 1
            guard idx + 5 == bytes.count, bytes[idx + 2] == 58,
                  let tzHour = parseDigits(bytes, idx, 2),
                  let tzMin = parseDigits(bytes, idx + 3, 2)
            else { return nil }
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMin * 60)
        } else {
            return nil
        }

        var tmVal = tm()
        tmVal.tm_year = Int32(year - 1900)
        tmVal.tm_mon = Int32(month - 1)
        tmVal.tm_mday = Int32(day)
        tmVal.tm_hour = Int32(hour)
        tmVal.tm_min = Int32(minute)
        tmVal.tm_sec = Int32(second)

        let epoch = timegm(&tmVal)
        guard epoch != -1 || (year == 1969 && month == 12 && day == 31) else { return nil }
        return Date(timeIntervalSince1970: Double(epoch - tzOffsetSeconds) + fractionalSeconds)
    }

    private static func parseDigits(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> Int? {
        var acc = 0
        for i in offset..<(offset + count) {
            let b = bytes[i]
            guard b >= 48 && b <= 57 else { return nil }
            acc = acc * 10 + Int(b - 48)
        }
        return acc
    }
}

/// Reads and reduces Trellis multi-agent channel event logs (`~/.trellis/channels/<project>/<channel>/events.jsonl`)
/// into `ChannelInfo`, `ChannelWorkerState`, `ChannelThread`, and `ChannelMessage`.
///
/// Mirrors the exact reduction semantics of `Trellis/packages/core/src/channel/internal/store/`.
public enum ChannelReader: Sendable {
    public static let globalProjectKey = "_global"
    /// Maximum tail slice read from `events.jsonl` to keep memory bounded on long-lived channels.
    private static let maxTailBytes: UInt64 = 2 * 1024 * 1024
    /// Chunk size used when streaming prefix control events from logs larger than `maxTailBytes`.
    private static let prefixScanChunkSize = 64 * 1024
    /// Control event kinds retained from the prefix of logs larger than `maxTailBytes`.
    private static let prefixControlKinds: Set<String> = [
        "create",
        "channel",
        "context",
        "spawned",
        "killed",
        "done",
        "error",
        "turn_started",
        "turn_finished",
        "interrupted",
        "interrupt_requested",
        "thread",
    ]
    /// Fast UTF-8 substring markers corresponding to `prefixControlKinds` (skip bulky `progress`/`message` lines without JSON decoding).
    private static let prefixControlMarkers: [String] = prefixControlKinds.map { "\"\($0)\"" }
    /// Interrupt outcomes that leave the worker's active turn running (`mid-turn`).
    private static let nonAbortingInterruptOutcomes: Set<String> = ["failed", "unsupported", "queued"]

    /// Resolves the root directory for Trellis channel stores (`$TRELLIS_CHANNEL_ROOT` or `~/.trellis/channels`).
    public static func defaultChannelRoot(homeDirectory: String? = nil) -> String {
        if let env = ProcessInfo.processInfo.environment["TRELLIS_CHANNEL_ROOT"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath).standardizedFileURL.path
        }
        let home = homeDirectory ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent(".trellis/channels")
    }

    /// Derives the Trellis channel project bucket key from an absolute project path.
    /// Resolves symlinks so macOS `/var` ↔ `/private/var` and symlinked repos match Node's realpath resolution.
    /// Mirrors `Trellis/packages/core/src/channel/internal/store/paths.ts::projectKey`.
    public static func projectKey(for projectPath: String) -> String {
        let abs = URL(fileURLWithPath: (projectPath as NSString).expandingTildeInPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        return sanitizeProjectKey(abs)
    }

    private static func sanitizeProjectKey(_ abs: String) -> String {
        var out = ""
        out.reserveCapacity(abs.count)
        for ch in abs {
            if ch == "/" || ch == "\\" || ch == "_" {
                out.append("-")
            } else if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-") {
                out.append(ch)
            } else {
                out.append("-")
            }
        }
        return out
    }

    /// Scans Trellis channels for a specific project (plus `_global`), or across all project buckets when `projectPath == nil`.
    /// Gracefully returns `[]` if the directory does not exist or contains malformed lines.
    public static func scanChannels(
        projectPath: String? = nil,
        channelRoot: String? = nil,
        includeEphemeral: Bool = false,
        maxRecentMessages: Int = 50
    ) -> [ChannelInfo] {
        let root = channelRoot ?? defaultChannelRoot()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let bucketNames: [String]
        if let projectPath {
            let normalizedKey = projectKey(for: projectPath)
            let rawStdPath = URL(fileURLWithPath: (projectPath as NSString).expandingTildeInPath)
                .standardizedFileURL
                .path
            let rawKey = sanitizeProjectKey(rawStdPath)
            var seen = Set<String>()
            var ordered: [String] = []
            for candidate in [normalizedKey, rawKey, globalProjectKey] where seen.insert(candidate).inserted {
                ordered.append(candidate)
            }
            bucketNames = ordered
        } else {
            guard let entries = try? fm.contentsOfDirectory(atPath: root) else { return [] }
            bucketNames = entries.filter { !$0.hasPrefix(".") && $0 != "_legacy" }
        }

        var channels: [ChannelInfo] = []
        for bucket in bucketNames {
            let bucketDir = (root as NSString).appendingPathComponent(bucket)
            var bIsDir: ObjCBool = false
            guard fm.fileExists(atPath: bucketDir, isDirectory: &bIsDir), bIsDir.boolValue else {
                continue
            }
            guard let channelDirs = try? fm.contentsOfDirectory(atPath: bucketDir) else { continue }
            let scope: ChannelScope = bucket == globalProjectKey ? .global : .project

            for channelName in channelDirs where !channelName.hasPrefix(".") {
                let dirPath = (bucketDir as NSString).appendingPathComponent(channelName)
                let eventsFile = (dirPath as NSString).appendingPathComponent("events.jsonl")
                guard fm.fileExists(atPath: eventsFile),
                      let content = readBoundedEventsLog(path: eventsFile)
                else { continue }

                var (info, isEphemeral) = parseChannelEventsWithEphemeralFlag(
                    jsonlContent: content,
                    name: channelName,
                    scope: scope,
                    projectKey: bucket,
                    dirPath: dirPath,
                    maxRecentMessages: maxRecentMessages
                )
                if !info.workers.isEmpty {
                    info.workers = info.workers.map { worker in
                        var copy = worker
                        copy.sidecar = readWorkerSidecar(channelDirPath: dirPath, workerId: worker.workerId)
                        return copy
                    }
                }
                if isEphemeral && !includeEphemeral && info.activeWorkers.isEmpty {
                    continue
                }
                channels.append(info)
            }
        }

        return channels.sorted { lhs, rhs in
            let lDate = lhs.updatedAt ?? .distantPast
            let rDate = rhs.updatedAt ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.name < rhs.name
        }
    }

    /// Reduces raw `events.jsonl` content into a `ChannelInfo` snapshot.
    /// Malformed JSONL lines are skipped safely without throwing.
    public static func parseChannelEvents(
        jsonlContent: String,
        name: String,
        scope: ChannelScope = .project,
        projectKey: String,
        dirPath: String,
        maxRecentMessages: Int = 50
    ) -> ChannelInfo {
        parseChannelEventsWithEphemeralFlag(
            jsonlContent: jsonlContent,
            name: name,
            scope: scope,
            projectKey: projectKey,
            dirPath: dirPath,
            maxRecentMessages: maxRecentMessages
        ).info
    }

    // MARK: - Bounded File Reading

    internal static func readBoundedEventsLog(path: String, maxTailBytes: UInt64 = maxTailBytes) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return try? String(contentsOfFile: path, encoding: .utf8)
        }

        if fileSize <= maxTailBytes {
            return try? String(contentsOfFile: path, encoding: .utf8)
        }

        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let tailOffset = fileSize - maxTailBytes
        var retainedPrefixLines: [String] = []
        var lineBuffer = Data()
        var currentLineStart: UInt64 = 0
        var scannedOffset: UInt64 = 0
        var tailBoundaryOffset: UInt64 = tailOffset
        var foundBoundary = false

        while !foundBoundary {
            guard let chunk = try? handle.read(upToCount: prefixScanChunkSize), !chunk.isEmpty else {
                tailBoundaryOffset = currentLineStart
                foundBoundary = true
                break
            }

            var chunkCursor = chunk.startIndex
            while let nlIdx = chunk[chunkCursor...].firstIndex(of: 0x0A) {
                let lineEnd = scannedOffset + UInt64(chunk.distance(from: chunk.startIndex, to: nlIdx))
                if lineEnd >= tailOffset {
                    // Never tear or skip a line straddling `tailOffset`; let the tail slice own it verbatim.
                    tailBoundaryOffset = currentLineStart
                    foundBoundary = true
                    break
                }

                lineBuffer.append(contentsOf: chunk[chunkCursor..<nlIdx])
                if !lineBuffer.isEmpty, let line = retainPrefixControlLineIfNeeded(lineBuffer) {
                    retainedPrefixLines.append(line)
                }
                lineBuffer.removeAll(keepingCapacity: lineBuffer.count <= prefixScanChunkSize)

                let nextIdx = chunk.index(after: nlIdx)
                currentLineStart = lineEnd + 1
                chunkCursor = nextIdx
            }

            if !foundBoundary {
                let remaining = chunk[chunkCursor...]
                if !remaining.isEmpty {
                    lineBuffer.append(contentsOf: remaining)
                }
                scannedOffset += UInt64(chunk.count)
                if scannedOffset >= fileSize {
                    tailBoundaryOffset = currentLineStart
                    foundBoundary = true
                }
            }
        }

        do {
            try handle.seek(toOffset: tailBoundaryOffset)
        } catch {
            return retainedPrefixLines.isEmpty ? nil : retainedPrefixLines.joined(separator: "\n")
        }

        let tailData = (try? handle.readToEnd()) ?? Data()
        let tailText = String(decoding: tailData, as: UTF8.self)

        if retainedPrefixLines.isEmpty {
            return tailText
        }
        return retainedPrefixLines.joined(separator: "\n") + "\n" + tailText
    }

    private static func retainPrefixControlLineIfNeeded(_ lineData: Data) -> String? {
        let raw = String(decoding: lineData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        guard prefixControlMarkers.contains(where: { raw.contains($0) }) else {
            return nil
        }
        guard let jsonData = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let kind = obj["kind"] as? String,
              prefixControlKinds.contains(kind)
        else {
            return nil
        }
        return raw
    }

    // MARK: - Event Reduction

    private struct RawEvent {
        let seq: Int
        let tsString: String?
        let tsDate: Date?
        let kind: String
        let by: String
        let to: [String]
        let origin: String?
        let dict: [String: Any]
    }

    private struct WorkerAccumulator {
        var state: ChannelWorkerState
        var consumedInputSeq: Int
    }

    private struct ThreadAccumulator {
        var thread: String
        var title: String?
        var status: String = "open"
        var labels: [String] = []
        var assignees: [String] = []
        var description: String?
        var summary: String?
        var contextMap: [String: ChannelContextEntry] = [:]
        var openedAt: Date?
        var updatedAt: Date?
        var lastSeq: Int = 0
        var comments: Int = 0
    }

    private static func parseChannelEventsWithEphemeralFlag(
        jsonlContent: String,
        name: String,
        scope: ChannelScope,
        projectKey: String,
        dirPath: String,
        maxRecentMessages: Int
    ) -> (info: ChannelInfo, isEphemeral: Bool) {
        var events: [RawEvent] = []
        for rawLine in jsonlContent.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = obj["kind"] as? String
            else { continue }

            let seq = intValue(obj["seq"]) ?? (events.count + 1)
            let tsString = obj["ts"] as? String
            let tsDate = tsString.flatMap(ISO8601FastParser.parse)
            let by = (obj["by"] as? String) ?? "unknown"
            let to = parseToTargets(obj["to"])
            let origin = obj["origin"] as? String

            events.append(
                RawEvent(
                    seq: seq,
                    tsString: tsString,
                    tsDate: tsDate,
                    kind: kind,
                    by: by,
                    to: to,
                    origin: origin,
                    dict: obj
                )
            )
        }

        // 1. Reduce channel metadata
        var channelType: ChannelType = .chat
        var title: String?
        var description: String?
        var taskRef: String?
        var cwd: String?
        var labels: [String] = []
        var contextMap: [String: ChannelContextEntry] = [:]
        var isEphemeral = false
        var lastSeq = 0
        var updatedAt: Date?

        for ev in events {
            if ev.seq > lastSeq { lastSeq = ev.seq }
            if let d = ev.tsDate, updatedAt == nil || d > updatedAt! {
                updatedAt = d
            }

            switch ev.kind {
            case "create":
                if let rawType = ev.dict["type"] as? String, rawType == "forum" {
                    channelType = .forum
                } else {
                    channelType = .chat
                }
                if let desc = ev.dict["description"] as? String { description = desc }
                if let task = ev.dict["task"] as? String { taskRef = task }
                if let dir = ev.dict["cwd"] as? String { cwd = dir }
                if let lbls = ev.dict["labels"] as? [String] { labels = lbls }
                if let eph = ev.dict["ephemeral"] as? Bool { isEphemeral = eph }
                let initial = parseContextEntries(ev.dict["context"]) ?? parseContextEntries(ev.dict["linkedContext"])
                contextMap.removeAll()
                for entry in initial ?? [] {
                    contextMap[contextKey(entry)] = entry
                }
            case "context":
                if (ev.dict["target"] as? String) == "channel",
                   let entries = parseContextEntries(ev.dict["context"])
                {
                    let action = ev.dict["action"] as? String
                    if action == "add" {
                        for entry in entries { contextMap[contextKey(entry)] = entry }
                    } else if action == "delete" {
                        for entry in entries { contextMap.removeValue(forKey: contextKey(entry)) }
                    }
                }
            case "channel":
                if (ev.dict["action"] as? String) == "title" {
                    if let next = ev.dict["title"] as? String, !next.isEmpty {
                        title = next
                    } else {
                        title = nil
                    }
                }
            default:
                break
            }
        }

        // 2. Reduce threads (with rename alias flattening)
        let (threads, threadAliasMap) = reduceThreadsWithAliases(events: events)

        // 3. Reduce workers + O(events) pending inbox counts
        let workers = reduceWorkers(events: events, channelName: name)

        // 4. Collect recent human-visible messages and bounded unified timeline events
        var messages: [ChannelMessage] = []
        var timeline: [ChannelMessage] = []
        for ev in events {
            if let msg = toChannelMessage(ev, channelName: name, threadAliasMap: threadAliasMap) {
                messages.append(msg)
                timeline.append(msg)
            } else if let lifeEv = toTimelineLifecycleEvent(ev, channelName: name) {
                timeline.append(lifeEv)
            }
        }
        if maxRecentMessages > 0 && messages.count > maxRecentMessages {
            messages = Array(messages.suffix(maxRecentMessages))
        }
        let timelineCap = max(200, maxRecentMessages * 3)
        if timeline.count > timelineCap {
            timeline = Array(timeline.suffix(timelineCap))
        }

        let info = ChannelInfo(
            name: name,
            scope: scope,
            projectKey: projectKey,
            dirPath: dirPath,
            type: channelType,
            title: title,
            description: description,
            taskRef: taskRef,
            cwd: cwd,
            labels: labels,
            context: Array(contextMap.values),
            workers: workers,
            threads: threads,
            recentMessages: messages,
            timelineEvents: timeline,
            lastSeq: lastSeq,
            updatedAt: updatedAt
        )
        return (info, isEphemeral)
    }

    private static func reduceThreadsWithAliases(events: [RawEvent]) -> (threads: [ChannelThread], resolveMap: [String: String]) {
        var aliasToCurrent: [String: String] = [:]
        var aliasesByCurrent: [String: Set<String>] = [:]

        func resolve(_ key: String) -> String {
            var cur = aliasToCurrent[key] ?? key
            var seen = Set<String>()
            while let next = aliasToCurrent[cur], seen.insert(cur).inserted {
                cur = next
            }
            return cur
        }

        for ev in events where ev.kind == "thread" && (ev.dict["action"] as? String) == "rename" {
            guard let oldKey = ev.dict["thread"] as? String,
                  let newKey = (ev.dict["newThread"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !oldKey.isEmpty, !newKey.isEmpty, oldKey != newKey
            else { continue }

            let oldCurrent = resolve(oldKey)
            let targetCurrent = resolve(newKey)
            if oldCurrent == targetCurrent { continue }

            var moving = aliasesByCurrent.removeValue(forKey: oldCurrent) ?? []
            moving.insert(oldCurrent)

            var targetSet = aliasesByCurrent[targetCurrent] ?? []
            for alias in moving {
                if alias != targetCurrent { targetSet.insert(alias) }
                aliasToCurrent[alias] = targetCurrent
            }
            aliasesByCurrent[targetCurrent] = targetSet
        }

        var flattenedResolveMap: [String: String] = [:]
        for key in aliasToCurrent.keys {
            flattenedResolveMap[key] = resolve(key)
        }

        var states: [String: ThreadAccumulator] = [:]
        for ev in events {
            if ev.kind == "thread", let rawThread = ev.dict["thread"] as? String, !rawThread.isEmpty {
                let canonical = resolve(rawThread)
                var acc = states[canonical] ?? ThreadAccumulator(thread: canonical, lastSeq: ev.seq)
                if let d = ev.tsDate {
                    acc.updatedAt = d
                    if acc.openedAt == nil { acc.openedAt = d }
                }
                acc.lastSeq = ev.seq

                switch ev.dict["action"] as? String {
                case "opened":
                    acc.status = (ev.dict["status"] as? String) ?? "open"
                    if let t = ev.dict["title"] as? String { acc.title = t }
                    if let d = ev.dict["description"] as? String { acc.description = d }
                    if let lbls = ev.dict["labels"] as? [String] { acc.labels = lbls }
                    if let ass = ev.dict["assignees"] as? [String] { acc.assignees = ass }
                    if let entries = parseContextEntries(ev.dict["context"]) ?? parseContextEntries(ev.dict["linkedContext"]) {
                        acc.contextMap.removeAll()
                        for entry in entries { acc.contextMap[contextKey(entry)] = entry }
                    }
                case "comment":
                    acc.comments += 1
                case "status":
                    if let st = ev.dict["status"] as? String { acc.status = st }
                case "labels":
                    if let lbls = ev.dict["labels"] as? [String] { acc.labels = lbls }
                case "assignees":
                    if let ass = ev.dict["assignees"] as? [String] { acc.assignees = ass }
                case "summary":
                    if let sum = ev.dict["summary"] as? String { acc.summary = sum }
                case "processed":
                    acc.status = (ev.dict["status"] as? String) ?? "processed"
                default:
                    break
                }
                states[canonical] = acc
            } else if ev.kind == "context",
                      (ev.dict["target"] as? String) == "thread",
                      let rawThread = ev.dict["thread"] as? String,
                      let entries = parseContextEntries(ev.dict["context"])
            {
                let canonical = resolve(rawThread)
                guard var acc = states[canonical] else { continue }
                let action = ev.dict["action"] as? String
                if action == "add" {
                    for entry in entries { acc.contextMap[contextKey(entry)] = entry }
                } else if action == "delete" {
                    for entry in entries { acc.contextMap.removeValue(forKey: contextKey(entry)) }
                }
                if let d = ev.tsDate { acc.updatedAt = d }
                acc.lastSeq = ev.seq
                states[canonical] = acc
            }
        }

        let threads = states.values.map { acc in
            ChannelThread(
                thread: acc.thread,
                title: acc.title,
                status: acc.status,
                labels: acc.labels,
                assignees: acc.assignees,
                description: acc.description,
                summary: acc.summary,
                context: Array(acc.contextMap.values),
                openedAt: acc.openedAt,
                updatedAt: acc.updatedAt,
                lastSeq: acc.lastSeq,
                comments: acc.comments,
                aliases: Array(aliasesByCurrent[acc.thread] ?? []).sorted()
            )
        }.sorted { lhs, rhs in
            (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
        }
        return (threads, flattenedResolveMap)
    }

    private static func reduceWorkers(events: [RawEvent], channelName: String) -> [ChannelWorkerState] {
        var accMap: [String: WorkerAccumulator] = [:]

        for ev in events {
            guard let ident = identifyWorker(ev) else { continue }
            let existedBefore = accMap[ident.id] != nil
            var acc: WorkerAccumulator
            if let existing = accMap[ident.id] {
                acc = existing
            } else {
                guard ident.canCreate else { continue }
                acc = WorkerAccumulator(
                    state: ChannelWorkerState(
                        workerId: ident.id,
                        channelName: channelName,
                        lifecycle: .running,
                        activity: .idle,
                        pendingMessageCount: 0,
                        inboxPolicy: .explicitOnly,
                        updatedAt: ev.tsDate ?? Date(),
                        lastSeq: ev.seq
                    ),
                    consumedInputSeq: 0
                )
            }

            // Terminal-state absorption: once terminal, ignore all events except respawn (`spawned`)
            // and `killed` refining a supervisor `error` into `crashed`/`killed`.
            if acc.state.isTerminal {
                let isRespawn = ev.kind == "spawned"
                let isKilledRefinement = ev.kind == "killed" && acc.state.lifecycle == .error
                if !isRespawn && !isKilledRefinement {
                    continue
                }
            }

            if let d = ev.tsDate { acc.state.updatedAt = d }
            acc.state.lastSeq = ev.seq

            switch ev.kind {
            case "spawned":
                acc.state.lifecycle = .running
                acc.state.activity = .idle
                acc.state.activeTurnId = nil
                acc.state.activeTurnStartedAt = nil
                acc.state.exitCode = nil
                acc.state.signal = nil
                acc.state.reason = nil
                acc.state.lastError = nil
                acc.state.latestProgressSummary = nil
                acc.state.latestProgressAt = nil
                acc.state.supervisorWarning = nil
                acc.state.spawnedAt = ev.tsDate
                acc.state.idleSince = ev.tsDate
                acc.state.startedBy = ev.by
                acc.state.pid = intValue(ev.dict["pid"])
                acc.state.injectedFiles = (ev.dict["files"] as? [String]) ?? []
                acc.state.injectedManifests = (ev.dict["manifests"] as? [String]) ?? []
                if existedBefore {
                    acc.consumedInputSeq = max(0, ev.seq - 1)
                    acc.state.completedTurnCount = 0
                    acc.state.lastTurnOutcome = nil
                    acc.state.lastTurnDurationMs = nil
                }
                if let provider = ev.dict["provider"] as? String { acc.state.provider = provider }
                if let agent = ev.dict["agent"] as? String { acc.state.agent = agent }
                if let rawPolicy = ev.dict["inboxPolicy"] as? String,
                   let policy = ChannelInboxPolicy(rawValue: rawPolicy)
                {
                    acc.state.inboxPolicy = policy
                }
            case "progress":
                if let summary = summarizeProgressDetail(ev.dict["detail"] as? [String: Any]) {
                    acc.state.latestProgressSummary = summary
                    acc.state.latestProgressAt = ev.tsDate
                }
            case "supervisor_warning":
                acc.state.supervisorWarning = formatSupervisorWarning(ev.dict)
            case "turn_started":
                acc.state.activity = .midTurn
                acc.state.activeTurnId = ev.dict["turnId"] as? String
                acc.state.activeTurnStartedAt = ev.tsDate
                acc.state.idleSince = nil
                acc.state.supervisorWarning = nil
                if let inputSeq = intValue(ev.dict["inputSeq"]), inputSeq > acc.consumedInputSeq {
                    acc.consumedInputSeq = inputSeq
                }
            case "turn_finished":
                if isStaleTurnEvent(ev, activeTurnId: acc.state.activeTurnId) { break }
                acc.state.activity = .idle
                acc.state.activeTurnId = nil
                acc.state.activeTurnStartedAt = nil
                acc.state.idleSince = ev.tsDate
                acc.state.completedTurnCount += 1
                if let outcome = ev.dict["outcome"] as? String, !outcome.isEmpty {
                    acc.state.lastTurnOutcome = outcome
                }
                if let dur = intValue(ev.dict["duration_ms"]) {
                    acc.state.lastTurnDurationMs = dur
                }
            case "interrupted":
                if isStaleTurnEvent(ev, activeTurnId: acc.state.activeTurnId) { break }
                let outcome = ev.dict["outcome"] as? String
                if let outcome, nonAbortingInterruptOutcomes.contains(outcome) {
                    // Interrupt did not abort the active turn (`failed` / `unsupported` / `queued`).
                    break
                }
                acc.state.activity = .idle
                acc.state.activeTurnId = nil
                acc.state.activeTurnStartedAt = nil
                acc.state.idleSince = ev.tsDate
                acc.state.lastTurnOutcome = outcome ?? "interrupted"
            case "done":
                if let dur = intValue(ev.dict["duration_ms"]) {
                    acc.state.lastTurnDurationMs = dur
                }
                if (ev.dict["synthesized"] as? Bool) == true {
                    acc.state.activity = .idle
                    acc.state.activeTurnId = nil
                    acc.state.activeTurnStartedAt = nil
                    acc.state.lifecycle = .done
                    acc.state.exitCode = intValue(ev.dict["exit_code"]) ?? acc.state.exitCode
                    acc.state.idleSince = nil
                    acc.state.lastTurnOutcome = "done"
                } else {
                    if isStaleTurnEvent(ev, activeTurnId: acc.state.activeTurnId) { break }
                    acc.state.activity = .idle
                    acc.state.activeTurnId = nil
                    acc.state.activeTurnStartedAt = nil
                    acc.state.idleSince = ev.tsDate
                    acc.state.lastTurnOutcome = "done"
                }
            case "error":
                if let dur = intValue(ev.dict["duration_ms"]) {
                    acc.state.lastTurnDurationMs = dur
                }
                if (ev.dict["synthesized"] as? Bool) == true || ev.by.hasPrefix("supervisor:") {
                    acc.state.activity = .idle
                    acc.state.activeTurnId = nil
                    acc.state.activeTurnStartedAt = nil
                    if let msg = ev.dict["message"] as? String { acc.state.lastError = msg }
                    acc.state.lifecycle = .error
                    acc.state.exitCode = intValue(ev.dict["exit_code"]) ?? acc.state.exitCode
                    acc.state.signal = (ev.dict["exit_signal"] as? String) ?? acc.state.signal
                    acc.state.idleSince = nil
                    acc.state.lastTurnOutcome = "error"
                } else {
                    if isStaleTurnEvent(ev, activeTurnId: acc.state.activeTurnId) { break }
                    acc.state.activity = .idle
                    acc.state.activeTurnId = nil
                    acc.state.activeTurnStartedAt = nil
                    if let msg = ev.dict["message"] as? String { acc.state.lastError = msg }
                    acc.state.idleSince = ev.tsDate
                    acc.state.lastTurnOutcome = "error"
                }
            case "killed":
                let reason = ev.dict["reason"] as? String
                acc.state.lifecycle = reason == "crash" ? .crashed : .killed
                acc.state.activity = .idle
                acc.state.activeTurnId = nil
                acc.state.activeTurnStartedAt = nil
                acc.state.idleSince = nil
                acc.state.reason = reason ?? acc.state.reason
                acc.state.signal = (ev.dict["signal"] as? String) ?? acc.state.signal
            default:
                break
            }

            accMap[ident.id] = acc
        }

        // Single linear pass over events for pendingMessageCount (O(events + workers log events)).
        var workers = Array(accMap.values)
        var activeIndexById: [String: Int] = [:]
        var broadcastWorkerIndices: [Int] = []
        for idx in workers.indices {
            if workers[idx].state.isTerminal {
                workers[idx].state.pendingMessageCount = 0
            } else {
                activeIndexById[workers[idx].state.workerId] = idx
                if workers[idx].state.inboxPolicy == .broadcastAndExplicit {
                    broadcastWorkerIndices.append(idx)
                }
            }
        }

        if !activeIndexById.isEmpty {
            var allBroadcastSeqs: [Int] = []
            var broadcastSeqsBySender: [String: [Int]] = [:]

            for ev in events where ev.kind == "message" {
                if !ev.to.isEmpty {
                    var countedTargets = Set<String>()
                    for target in ev.to where target != ev.by && countedTargets.insert(target).inserted {
                        if let idx = activeIndexById[target], ev.seq > workers[idx].consumedInputSeq {
                            workers[idx].state.pendingMessageCount += 1
                        }
                    }
                } else if !broadcastWorkerIndices.isEmpty {
                    allBroadcastSeqs.append(ev.seq)
                    if activeIndexById[ev.by] != nil {
                        broadcastSeqsBySender[ev.by, default: []].append(ev.seq)
                    }
                }
            }

            if !allBroadcastSeqs.isEmpty {
                allBroadcastSeqs.sort()
                for key in broadcastSeqsBySender.keys {
                    broadcastSeqsBySender[key]?.sort()
                }
                for idx in broadcastWorkerIndices {
                    let threshold = workers[idx].consumedInputSeq
                    let totalAfter = countGreater(inSorted: allBroadcastSeqs, than: threshold)
                    let selfAfter = broadcastSeqsBySender[workers[idx].state.workerId]
                        .map { countGreater(inSorted: $0, than: threshold) } ?? 0
                    workers[idx].state.pendingMessageCount += max(0, totalAfter - selfAfter)
                }
            }
        }

        return workers.map(\.state).sorted { $0.workerId < $1.workerId }
    }

    private static func isStaleTurnEvent(_ ev: RawEvent, activeTurnId: String?) -> Bool {
        guard let evTurnId = ev.dict["turnId"] as? String, let activeTurnId else { return false }
        return evTurnId != activeTurnId
    }

    private static func countGreater(inSorted array: [Int], than value: Int) -> Int {
        var lo = 0
        var hi = array.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if array[mid] <= value {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return array.count - lo
    }

    private static func identifyWorker(_ ev: RawEvent) -> (id: String, canCreate: Bool)? {
        switch ev.kind {
        case "spawned":
            guard let id = ev.dict["as"] as? String, !id.isEmpty else { return nil }
            return (id, true)
        case "turn_started", "turn_finished", "interrupt_requested", "interrupted", "progress", "supervisor_warning":
            guard let id = ev.dict["worker"] as? String, !id.isEmpty else { return nil }
            return (id, false)
        case "killed":
            if let explicit = (ev.dict["worker"] as? String) ?? (ev.dict["as"] as? String), !explicit.isEmpty {
                return (explicit, true)
            }
            if ev.by.hasPrefix("supervisor:") {
                return (String(ev.by.dropFirst("supervisor:".count)), true)
            }
            return (ev.by, false)
        case "done", "error":
            if let explicit = (ev.dict["worker"] as? String) ?? (ev.dict["as"] as? String), !explicit.isEmpty {
                return (explicit, true)
            }
            if ev.by.hasPrefix("supervisor:") {
                return (String(ev.by.dropFirst("supervisor:".count)), true)
            }
            return (ev.by, false)
        default:
            return nil
        }
    }

    private static func toChannelMessage(
        _ ev: RawEvent,
        channelName: String,
        threadAliasMap: [String: String]
    ) -> ChannelMessage? {
        let ts = ev.tsDate ?? Date()
        switch ev.kind {
        case "message":
            let text = (ev.dict["text"] as? String) ?? ""
            let rawThread = ev.dict["thread"] as? String
            let resolvedThread = rawThread.map { threadAliasMap[$0] ?? $0 }
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: text,
                thread: resolvedThread,
                origin: ev.origin,
                durationMs: intValue(ev.dict["duration_ms"])
            )
        case "thread":
            let action = ev.dict["action"] as? String
            let status = ev.dict["status"] as? String
            let rawThread = ev.dict["thread"] as? String
            let resolvedThread = rawThread.map { threadAliasMap[$0] ?? $0 }
            let explicitText = (ev.dict["text"] as? String)
                ?? (ev.dict["summary"] as? String)
                ?? (ev.dict["title"] as? String)
            let text: String
            if let explicitText, !explicitText.isEmpty {
                text = explicitText
            } else if action == "status", let status, !status.isEmpty {
                text = "Status changed to \(status)"
            } else if action == "rename", let next = ev.dict["newThread"] as? String, !next.isEmpty {
                text = "Renamed thread to \(next)"
            } else if action == "labels", let labels = ev.dict["labels"] as? [String] {
                text = labels.isEmpty ? "Cleared labels" : "Labels: \(labels.joined(separator: ", "))"
            } else if action == "assignees", let assignees = ev.dict["assignees"] as? [String] {
                text = assignees.isEmpty ? "Cleared assignees" : "Assignees: \(assignees.joined(separator: ", "))"
            } else if action == "processed" {
                text = "Marked processed"
            } else {
                return nil
            }
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: text,
                thread: resolvedThread,
                origin: ev.origin,
                threadAction: action,
                threadStatus: status
            )
        case "error", "supervisor_warning":
            let text = ev.kind == "supervisor_warning"
                ? formatSupervisorWarning(ev.dict)
                : ((ev.dict["message"] as? String) ?? (ev.dict["reason"] as? String) ?? ev.kind)
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: text,
                thread: nil,
                origin: ev.origin,
                workerId: (ev.dict["worker"] as? String) ?? (ev.by.hasPrefix("supervisor:") ? String(ev.by.dropFirst("supervisor:".count)) : nil),
                durationMs: intValue(ev.dict["duration_ms"])
            )
        case "undeliverable":
            let target = (ev.dict["targetWorker"] as? String) ?? "unknown"
            let reason = (ev.dict["reason"] as? String) ?? "undeliverable"
            let msgSeq = intValue(ev.dict["messageSeq"])
            let seqNote = msgSeq.map { " (#\($0))" } ?? ""
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: [target],
                text: "Undeliverable message\(seqNote) to \(target): \(reason)",
                thread: nil,
                origin: ev.origin,
                workerId: target
            )
        default:
            return nil
        }
    }

    private static func toTimelineLifecycleEvent(_ ev: RawEvent, channelName: String) -> ChannelMessage? {
        let ts = ev.tsDate ?? Date()
        switch ev.kind {
        case "spawned":
            let worker = (ev.dict["as"] as? String) ?? ev.by
            let provider = (ev.dict["provider"] as? String) ?? "agent"
            let agent = ev.dict["agent"] as? String
            let pid = intValue(ev.dict["pid"])
            let fileCount = (ev.dict["files"] as? [String])?.count ?? 0
            var parts = ["\(worker) spawned (\(provider)"]
            if let agent, !agent.isEmpty { parts[0] += " · \(agent)" }
            parts[0] += ")"
            if let pid { parts.append("pid \(pid)") }
            if fileCount > 0 { parts.append("\(fileCount) files") }
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: [worker],
                text: parts.joined(separator: " · "),
                origin: ev.origin,
                workerId: worker
            )
        case "turn_started":
            let worker = (ev.dict["worker"] as? String) ?? ev.by
            let inputSeq = intValue(ev.dict["inputSeq"])
            let detail = inputSeq.map { "input #\($0)" }
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: "Turn started\(detail.map { " (\($0))" } ?? "")",
                origin: ev.origin,
                workerId: worker,
                turnId: ev.dict["turnId"] as? String,
                detailSummary: detail
            )
        case "turn_finished":
            let worker = (ev.dict["worker"] as? String) ?? ev.by
            let outcome = (ev.dict["outcome"] as? String) ?? "done"
            let dur = intValue(ev.dict["duration_ms"])
            let durNote = dur.map { " · \(formatDurationMs($0))" } ?? ""
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: "Turn finished (\(outcome))\(durNote)",
                origin: ev.origin,
                workerId: worker,
                turnId: ev.dict["turnId"] as? String,
                outcome: outcome,
                durationMs: dur
            )
        case "done":
            let worker = (ev.dict["worker"] as? String) ?? (ev.dict["as"] as? String) ?? ev.by
            let dur = intValue(ev.dict["duration_ms"])
            let durNote = dur.map { " · \(formatDurationMs($0))" } ?? ""
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: "Done\(durNote)",
                origin: ev.origin,
                workerId: worker,
                outcome: "done",
                durationMs: dur
            )
        case "killed":
            let worker = (ev.dict["worker"] as? String) ?? (ev.dict["as"] as? String) ?? ev.by
            let reason = (ev.dict["reason"] as? String) ?? "killed"
            let signal = ev.dict["signal"] as? String
            let sigNote = signal.map { " (\($0))" } ?? ""
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: [worker],
                text: "Killed \(worker): \(reason)\(sigNote)",
                origin: ev.origin,
                workerId: worker,
                outcome: reason
            )
        case "interrupt_requested":
            let worker = (ev.dict["worker"] as? String) ?? ev.by
            let msg = (ev.dict["message"] as? String) ?? "Interrupt requested"
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: [worker],
                text: msg,
                origin: ev.origin,
                workerId: worker,
                turnId: ev.dict["turnId"] as? String
            )
        case "interrupted":
            let worker = (ev.dict["worker"] as? String) ?? ev.by
            let outcome = (ev.dict["outcome"] as? String) ?? "interrupted"
            let msg = (ev.dict["message"] as? String) ?? "Interrupted (\(outcome))"
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: msg,
                origin: ev.origin,
                workerId: worker,
                turnId: ev.dict["turnId"] as? String,
                outcome: outcome
            )
        case "progress":
            guard let summary = summarizeProgressDetail(ev.dict["detail"] as? [String: Any]) else {
                return nil
            }
            let worker = (ev.dict["worker"] as? String) ?? ev.by
            return ChannelMessage(
                channelName: channelName,
                seq: ev.seq,
                timestamp: ts,
                kind: ev.kind,
                by: ev.by,
                to: ev.to,
                text: summary,
                origin: ev.origin,
                workerId: worker,
                detailSummary: summary
            )
        default:
            return nil
        }
    }

    private static func summarizeProgressDetail(_ detail: [String: Any]?) -> String? {
        guard let detail, !detail.isEmpty else { return nil }
        var parts: [String] = []
        for key in ["tool_name", "tool", "cmd", "status", "action"] {
            if let value = detail[key] {
                let raw = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    let clipped = raw.count > 64 ? String(raw.prefix(63)) + "…" : raw
                    parts.append(key == "status" || key == "action" ? clipped : "\(key)=\(clipped)")
                }
            }
        }
        if let delta = detail["text_delta"] as? String {
            let oneLine = delta.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !oneLine.isEmpty {
                let clipped = oneLine.count > 56 ? String(oneLine.prefix(55)) + "…" : oneLine
                parts.append(clipped)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func formatSupervisorWarning(_ dict: [String: Any]) -> String {
        let reason = (dict["reason"] as? String) ?? "warning"
        if reason == "approaching_timeout", let rem = intValue(dict["remaining_ms"]) {
            let remSec = max(1, (rem + 500) / 1000)
            if let total = intValue(dict["timeout_ms"]) {
                return "Approaching timeout (\(remSec)s left / \(max(1, (total + 500) / 1000))s)"
            }
            return "Approaching timeout (\(remSec)s left)"
        }
        return (dict["message"] as? String) ?? reason
    }

    private static func formatDurationMs(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        let totalSec = Double(ms) / 1000.0
        if totalSec < 60 { return String(format: "%.1fs", totalSec) }
        let mins = Int(totalSec) / 60
        let secs = Int(totalSec) % 60
        return String(format: "%dm%02ds", mins, secs)
    }

    // MARK: - Worker Sidecars & Log Forensics

    private static func isSafeWorkerId(_ workerId: String) -> Bool {
        let trimmed = workerId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == workerId,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              trimmed != "."
        else { return false }
        return true
    }

    private static func jailedSidecarURL(baseURL: URL, basePrefix: String, fileName: String) -> URL? {
        let candidate = baseURL.appendingPathComponent(fileName)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        guard candidate.path.hasPrefix(basePrefix) else { return nil }
        return candidate
    }

    private static func isProcessAlive(_ pid: Int) -> Bool {
        guard pid > 0, pid <= Int(Int32.max) else { return false }
        if Darwin.kill(pid_t(pid), 0) == 0 {
            return true
        }
        return errno == EPERM
    }

    private static func readSmallTextFile(_ path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size <= 4096,
              let text = try? String(contentsOfFile: path, encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func readWorkerSidecar(channelDirPath: String, workerId: String) -> ChannelWorkerSidecarInfo? {
        guard isSafeWorkerId(workerId) else { return nil }
        let fm = FileManager.default
        let baseURL = URL(fileURLWithPath: channelDirPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        func jailedPath(_ suffix: String) -> String? {
            jailedSidecarURL(baseURL: baseURL, basePrefix: basePrefix, fileName: "\(workerId).\(suffix)")?.path
        }

        let supPid = jailedPath("pid").flatMap(readSmallTextFile).flatMap(Int.init)
        let workerPid = jailedPath("worker-pid").flatMap(readSmallTextFile).flatMap(Int.init)
        let inboxCursor = jailedPath("inbox-cursor").flatMap(readSmallTextFile).flatMap(Int.init)
        let sessionId = jailedPath("session-id").flatMap(readSmallTextFile)
        let threadId = jailedPath("thread-id").flatMap(readSmallTextFile)

        var logPath: String?
        var logByteSize: UInt64?
        if let logFilePath = jailedPath("log"), fm.fileExists(atPath: logFilePath) {
            logPath = logFilePath
            if let attrs = try? fm.attributesOfItem(atPath: logFilePath),
               let sz = (attrs[.size] as? NSNumber)?.uint64Value {
                logByteSize = sz
            }
        }

        if supPid == nil && workerPid == nil && inboxCursor == nil && sessionId == nil && threadId == nil && logPath == nil {
            return nil
        }

        return ChannelWorkerSidecarInfo(
            supervisorPid: supPid,
            supervisorAlive: supPid.map(isProcessAlive),
            workerPid: workerPid,
            workerAlive: workerPid.map(isProcessAlive),
            inboxCursor: inboxCursor,
            sessionId: sessionId,
            threadId: threadId,
            logPath: logPath,
            logByteSize: logByteSize
        )
    }

    /// Reads a UTF-8 safe tail of `<channelDirPath>/<workerId>.log` and parses supervisor lines,
    /// Claude `stream-json` events, Codex JSON lines, and plain stderr into structured entries.
    public static func loadWorkerLogTail(
        channelDirPath: String,
        workerId: String,
        maxBytes: Int = 48 * 1024,
        maxEntries: Int = 60
    ) -> ChannelWorkerLogSnapshot {
        guard isSafeWorkerId(workerId) else {
            return ChannelWorkerLogSnapshot()
        }
        let fm = FileManager.default
        let baseURL = URL(fileURLWithPath: channelDirPath, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        guard let candidateURL = jailedSidecarURL(baseURL: baseURL, basePrefix: basePrefix, fileName: "\(workerId).log"),
              fm.fileExists(atPath: candidateURL.path),
              let attrs = try? fm.attributesOfItem(atPath: candidateURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return ChannelWorkerLogSnapshot()
        }

        let boundedMax = max(1024, maxBytes)
        let truncated = fileSize > UInt64(boundedMax)
        let rawData: Data
        if truncated, let handle = FileHandle(forReadingAtPath: candidateURL.path) {
            defer { try? handle.close() }
            let startOffset = fileSize - UInt64(boundedMax)
            do {
                try handle.seek(toOffset: startOffset)
                rawData = (try handle.readToEnd()) ?? Data()
            } catch {
                return ChannelWorkerLogSnapshot(byteSize: fileSize, truncated: true)
            }
        } else {
            rawData = (try? Data(contentsOf: candidateURL)) ?? Data()
        }

        // Advance past any partial leading UTF-8 continuation bytes & torn first line when truncated.
        var slice = rawData
        if truncated {
            var idx = slice.startIndex
            while idx < slice.endIndex && (slice[idx] & 0xC0) == 0x80 {
                idx = slice.index(after: idx)
            }
            if let firstNL = slice[idx...].firstIndex(of: 0x0A) {
                slice = Data(slice[slice.index(after: firstNL)...])
            } else {
                slice = Data(slice[idx...])
            }
        }
        let rawTail = String(decoding: slice, as: UTF8.self)
        let rawLines = rawTail.components(separatedBy: .newlines)

        var rawEntries: [ChannelWorkerLogEntry] = []
        for (idx, line) in rawLines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if let entry = parseWorkerLogLine(trimmed, index: idx) {
                rawEntries.append(entry)
            }
        }
        var entries: [ChannelWorkerLogEntry] = []
        var pendingHook: (entry: ChannelWorkerLogEntry, count: Int)?
        func flushPendingHook() {
            guard let pending = pendingHook else { return }
            if pending.count > 1 {
                entries.append(ChannelWorkerLogEntry(
                    id: pending.entry.id,
                    kind: pending.entry.kind,
                    summary: "\(pending.entry.summary) ×\(pending.count)",
                    detail: pending.entry.detail,
                    isError: pending.entry.isError
                ))
            } else {
                entries.append(pending.entry)
            }
            pendingHook = nil
        }
        for entry in rawEntries {
            if entry.kind == "hook" {
                if let pending = pendingHook,
                   pending.entry.summary == entry.summary,
                   pending.entry.isError == entry.isError {
                    pendingHook = (pending.entry, pending.count + 1)
                } else {
                    flushPendingHook()
                    pendingHook = (entry, 1)
                }
            } else {
                flushPendingHook()
                entries.append(entry)
            }
        }
        flushPendingHook()
        if maxEntries > 0 && entries.count > maxEntries {
            entries = Array(entries.suffix(maxEntries))
        }

        return ChannelWorkerLogSnapshot(
            entries: entries,
            rawTail: rawTail,
            byteSize: fileSize,
            truncated: truncated
        )
    }

    private static func parseWorkerLogLine(_ trimmed: String, index: Int) -> ChannelWorkerLogEntry? {
        if trimmed.hasPrefix("[supervisor]") {
            let body = String(trimmed.dropFirst("[supervisor]".count)).trimmingCharacters(in: .whitespaces)
            let isErr = body.lowercased().contains("error") || body.lowercased().contains("killed") || body.lowercased().contains("failed")
            return ChannelWorkerLogEntry(
                id: "sup-\(index)",
                kind: "supervisor",
                summary: body,
                isError: isErr
            )
        }

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let type = obj["type"] as? String {
            switch type {
            case "system":
                let subtype = (obj["subtype"] as? String) ?? "system"
                if subtype == "hook_started" { return nil }
                if subtype == "hook_response" {
                    let exitCode = intValue(obj["exit_code"]) ?? 0
                    let name = (obj["hook_name"] as? String) ?? "hook"
                    return ChannelWorkerLogEntry(
                        id: "sys-\(index)",
                        kind: "hook",
                        summary: "\(name) (\(obj["outcome"] as? String ?? "done"), exit \(exitCode))",
                        detail: (obj["stderr"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                        isError: exitCode != 0
                    )
                }
                if subtype == "init" {
                    let model = (obj["model"] as? String) ?? ""
                    let cwd = (obj["cwd"] as? String) ?? ""
                    let summary = ["init", model, cwd].filter { !$0.isEmpty }.joined(separator: " · ")
                    return ChannelWorkerLogEntry(id: "init-\(index)", kind: "init", summary: summary)
                }
                return ChannelWorkerLogEntry(id: "sys-\(index)", kind: subtype, summary: subtype)

            case "assistant":
                let isErr = (obj["error"] != nil) || (obj["is_api_error_message"] as? Bool == true)
                let msg = obj["message"] as? [String: Any]
                let contents = (msg?["content"] as? [[String: Any]]) ?? []
                var parts: [String] = []
                for block in contents {
                    if let t = block["type"] as? String {
                        if t == "text", let text = block["text"] as? String, !text.isEmpty {
                            parts.append(text)
                        } else if t == "tool_use", let name = block["name"] as? String {
                            parts.append("tool: \(name)")
                        }
                    }
                }
                let summary = parts.joined(separator: " · ")
                guard !summary.isEmpty else { return nil }
                let clipped = summary.count > 220 ? String(summary.prefix(219)) + "…" : summary
                return ChannelWorkerLogEntry(
                    id: "ast-\(index)",
                    kind: isErr ? "error" : "assistant",
                    summary: clipped,
                    detail: summary.count > 220 ? summary : nil,
                    isError: isErr
                )

            case "result":
                let isErr = (obj["is_error"] as? Bool) == true
                let dur = intValue(obj["duration_ms"]).map(formatDurationMs)
                let status = (obj["api_error_status"]).map { "HTTP \($0)" }
                let resultText = (obj["result"] as? String) ?? ""
                let meta = [isErr ? "error" : "ok", status, dur].compactMap { $0 }.joined(separator: " · ")
                let summary = resultText.isEmpty ? "result: \(meta)" : "[\(meta)] \(resultText)"
                let clipped = summary.count > 220 ? String(summary.prefix(219)) + "…" : summary
                return ChannelWorkerLogEntry(
                    id: "res-\(index)",
                    kind: isErr ? "error" : "result",
                    summary: clipped,
                    detail: summary.count > 220 ? summary : nil,
                    isError: isErr
                )

            default:
                let msg = (obj["message"] as? String) ?? (obj["text"] as? String) ?? ""
                let isErr = type.contains("error") || type.contains("fail")
                return ChannelWorkerLogEntry(
                    id: "ev-\(index)",
                    kind: type,
                    summary: msg.isEmpty ? type : msg,
                    isError: isErr
                )
            }
        }

        let lower = trimmed.lowercased()
        let isErr = lower.contains("error") || lower.contains("failed") || lower.contains("fatal")
        let clipped = trimmed.count > 220 ? String(trimmed.prefix(219)) + "…" : trimmed
        return ChannelWorkerLogEntry(
            id: "raw-\(index)",
            kind: isErr ? "stderr" : "line",
            summary: clipped,
            detail: trimmed.count > 220 ? trimmed : nil,
            isError: isErr
        )
    }

    private static func parseToTargets(_ raw: Any?) -> [String] {
        if let single = raw as? String, !single.isEmpty { return [single] }
        if let arr = raw as? [String] { return arr.filter { !$0.isEmpty } }
        return []
    }

    private static func parseContextEntries(_ raw: Any?) -> [ChannelContextEntry]? {
        guard let arr = raw as? [[String: Any]] else { return nil }
        var out: [ChannelContextEntry] = []
        for item in arr {
            guard let type = item["type"] as? String else { continue }
            if type == "file", let p = item["path"] as? String, !p.isEmpty {
                out.append(.file(path: p))
            } else if type == "raw", let t = item["text"] as? String, !t.isEmpty {
                out.append(.raw(text: t))
            }
        }
        return out
    }

    private static func contextKey(_ entry: ChannelContextEntry) -> String {
        switch entry {
        case .file(let path): return "file:\(path)"
        case .raw(let text): return "raw:\(text)"
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
