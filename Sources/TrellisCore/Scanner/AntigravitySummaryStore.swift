import Foundation
import os
import SQLite3

internal struct AntigravitySummaryMeta: Sendable, Equatable {
    var workspaces: [String]
    var parentId: String?
    var nestingDepth: Int
    var title: String?

    var isSubagent: Bool {
        if let parentId, !parentId.isEmpty {
            return true
        }
        return nestingDepth > 0
    }
}

/// Read-only, stamp-cached metadata catalog backed by Antigravity's `conversation_summaries.db`.
/// Degrades silently to an empty catalog if the database is absent, locked, corrupt, or schema-drifted.
internal enum AntigravitySummaryStore: Sendable {
    private struct DBFileStamp: Equatable, Sendable {
        let mainMtime: Date?
        let mainSize: UInt64
        let walMtime: Date?
        let walSize: UInt64
    }

    private struct CachedCatalog: Sendable {
        let stamp: DBFileStamp
        let catalog: [String: AntigravitySummaryMeta]
    }

    private static let maxCacheEntries = 32
    private static let catalogCache = OSAllocatedUnfairLock(initialState: [String: CachedCatalog]())

    static func clearCache() {
        catalogCache.withLock { $0.removeAll() }
    }

    static func loadCatalog(forBrainRoot brainRoot: String) -> [String: AntigravitySummaryMeta] {
        let dbPath = URL(fileURLWithPath: brainRoot)
            .deletingLastPathComponent()
            .appendingPathComponent("conversation_summaries.db", isDirectory: false)
            .path

        let fm = FileManager.default
        guard fm.fileExists(atPath: dbPath) else {
            return [:]
        }

        let stamp = readStamp(dbPath: dbPath, fileManager: fm)
        if let cached = cachedCatalog(dbPath: dbPath, stamp: stamp) {
            return cached
        }

        guard let loaded = queryCatalog(dbPath: dbPath, hasActiveWal: stamp.walSize > 0) else {
            return [:]
        }

        storeCatalog(dbPath: dbPath, stamp: stamp, catalog: loaded)
        return loaded
    }

    // MARK: - Cache & Stamp

    private static func readStamp(dbPath: String, fileManager fm: FileManager) -> DBFileStamp {
        let mainAttrs = try? fm.attributesOfItem(atPath: dbPath)
        let mainMtime = mainAttrs?[.modificationDate] as? Date
        let mainSize = (mainAttrs?[.size] as? NSNumber)?.uint64Value ?? 0

        let walPath = dbPath + "-wal"
        let walAttrs = try? fm.attributesOfItem(atPath: walPath)
        let walMtime = walAttrs?[.modificationDate] as? Date
        let walSize = (walAttrs?[.size] as? NSNumber)?.uint64Value ?? 0

        return DBFileStamp(
            mainMtime: mainMtime,
            mainSize: mainSize,
            walMtime: walMtime,
            walSize: walSize
        )
    }

    private static func cachedCatalog(dbPath: String, stamp: DBFileStamp) -> [String: AntigravitySummaryMeta]? {
        catalogCache.withLock { cache in
            guard let entry = cache[dbPath], entry.stamp == stamp else { return nil }
            return entry.catalog
        }
    }

    private static func storeCatalog(
        dbPath: String,
        stamp: DBFileStamp,
        catalog: [String: AntigravitySummaryMeta]
    ) {
        catalogCache.withLock { cache in
            if cache.count >= maxCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[dbPath] = CachedCatalog(stamp: stamp, catalog: catalog)
        }
    }

    // MARK: - SQLite Read-Only Query

    private static func queryCatalog(
        dbPath: String,
        hasActiveWal: Bool
    ) -> [String: AntigravitySummaryMeta]? {
        // Use immutable=1 when there is no active WAL so WAL-flagged DBs without -wal/-shm
        // (such as antigravity-cli/conversation_summaries.db) still open read-only cleanly.
        let fileUri = URL(fileURLWithPath: dbPath).absoluteString
        let uriString = hasActiveWal ? "\(fileUri)?mode=ro" : "\(fileUri)?mode=ro&immutable=1"

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uriString, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        if hasActiveWal {
            sqlite3_busy_timeout(db, 200)
        }

        let summaryCols = tableColumns(db: db, tableName: "conversation_summaries")
        guard summaryCols.contains("conversation_id") else {
            return nil
        }

        let hasWorkspaces = summaryCols.contains("workspace_uris")
        let hasParent = summaryCols.contains("parent_conversation_id")
        let hasDepth = summaryCols.contains("nesting_depth")
        let hasTitle = summaryCols.contains("title")

        var selectCols = ["conversation_id"]
        if hasWorkspaces { selectCols.append("workspace_uris") }
        if hasParent { selectCols.append("parent_conversation_id") }
        if hasDepth { selectCols.append("nesting_depth") }
        if hasTitle { selectCols.append("title") }

        let sql = "SELECT \(selectCols.joined(separator: ", ")) FROM conversation_summaries"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var catalog: [String: AntigravitySummaryMeta] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let id = readTextColumn(stmt, index: 0), !id.isEmpty else { continue }
                var colIdx: Int32 = 1

                var workspaces: [String] = []
                if hasWorkspaces {
                    if let rawWs = readTextColumn(stmt, index: colIdx) {
                        workspaces = parseWorkspaceUris(rawWs)
                    }
                    colIdx += 1
                }

                var parentId: String?
                if hasParent {
                    if let rawParent = readTextColumn(stmt, index: colIdx), !rawParent.isEmpty {
                        parentId = rawParent
                    }
                    colIdx += 1
                }

                var nestingDepth = 0
                if hasDepth {
                    if sqlite3_column_type(stmt, colIdx) == SQLITE_INTEGER {
                        nestingDepth = Int(sqlite3_column_int64(stmt, colIdx))
                    }
                    colIdx += 1
                }

                var title: String?
                if hasTitle {
                    if let rawTitle = readTextColumn(stmt, index: colIdx), !rawTitle.isEmpty {
                        title = rawTitle
                    }
                    colIdx += 1
                }

                catalog[id] = AntigravitySummaryMeta(
                    workspaces: workspaces,
                    parentId: parentId,
                    nestingDepth: nestingDepth,
                    title: title
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                return nil
            }
        }

        let parentCols = tableColumns(db: db, tableName: "conversation_parents")
        if parentCols.contains("conversation_id") && parentCols.contains("parent_id") {
            let parentSql = "SELECT conversation_id, parent_id FROM conversation_parents"
            var parentStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, parentSql, -1, &parentStmt, nil) == SQLITE_OK, let parentStmt {
                defer { sqlite3_finalize(parentStmt) }
                while sqlite3_step(parentStmt) == SQLITE_ROW {
                    guard let childId = readTextColumn(parentStmt, index: 0), !childId.isEmpty,
                          let parentId = readTextColumn(parentStmt, index: 1), !parentId.isEmpty
                    else { continue }

                    if var existing = catalog[childId] {
                        if existing.parentId == nil || existing.parentId?.isEmpty == true {
                            existing.parentId = parentId
                            catalog[childId] = existing
                        }
                    } else {
                        catalog[childId] = AntigravitySummaryMeta(
                            workspaces: [],
                            parentId: parentId,
                            nestingDepth: 1,
                            title: nil
                        )
                    }
                }
            }
        }

        return catalog
    }

    private static func tableColumns(db: OpaquePointer, tableName: String) -> Set<String> {
        let sql = "PRAGMA table_info(\(tableName))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var cols = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = readTextColumn(stmt, index: 1), !name.isEmpty {
                cols.insert(name)
            }
        }
        return cols
    }

    private static func readTextColumn(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index)
        else { return nil }
        let trimmed = String(cString: ptr).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parseWorkspaceUris(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return [] }

        var out: [String] = []
        var seen = Set<String>()
        for entry in arr {
            guard let uri = entry as? String else { continue }
            let cleanUri = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanUri.lowercased().hasPrefix("file:"),
                  let url = URL(string: cleanUri),
                  url.isFileURL
            else { continue }
            let normalized = ConfigStore.normalizePath(url.path)
            if !normalized.isEmpty && seen.insert(normalized).inserted {
                out.append(normalized)
            }
        }
        return out
    }
}
