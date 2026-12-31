import Foundation
import Observation
import TrellisCore

/// Owns workspace journals, memory search state, debounced query execution, and lazy-load tracking.
@Observable
@MainActor
public final class HUDHistoryStore {
    public var journals: [WorkspaceJournal] = []
    public var memorySessions: [MemorySessionItem] = []
    public var historyQuery: String = ""
    public var completedMemoryQuery: String = ""
    public var isLoadingHistory: Bool = false

    private let provider: HUDDataProvider
    private var historyTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var historyLoadedForProject: String?
    private var historyDirty: Bool = true

    var getSelectedProjectPath: @MainActor () -> String? = { nil }
    var onArchivedTasksLoaded: (@MainActor (String?, [TaskSnapshot]) -> Void)?

    public init(provider: HUDDataProvider) {
        self.provider = provider
    }

    public func markDirty() {
        historyDirty = true
    }

    public func resetForProjectChange() {
        historyTask?.cancel()
        searchTask?.cancel()
        historyTask = nil
        searchTask = nil
        journals = []
        memorySessions = []
        completedMemoryQuery = ""
        historyDirty = true
        historyLoadedForProject = nil
        isLoadingHistory = false
    }

    public func applyLoadedSnapshot(
        journals: [WorkspaceJournal],
        memorySessions: [MemorySessionItem],
        query: String,
        projectPath: String?
    ) {
        if self.journals != journals {
            self.journals = journals
        }
        if self.memorySessions != memorySessions {
            self.memorySessions = memorySessions
        }
        completedMemoryQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        historyLoadedForProject = projectPath
        historyDirty = false
        isLoadingHistory = false
    }

    public func refreshHistoryIfNeeded(for projectPath: String?) {
        guard historyDirty || historyLoadedForProject != projectPath else { return }
        refreshHistory(for: projectPath)
    }

    public func refreshHistory(for projectPath: String?) {
        historyTask?.cancel()
        searchTask?.cancel()
        searchTask = nil
        isLoadingHistory = true
        let currentProvider = provider
        let query = historyQuery

        historyTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                let archived = projectPath.map { currentProvider.scanArchivedTasks($0) } ?? []
                let journals = projectPath.map { currentProvider.scanJournals($0) } ?? []
                let memory = currentProvider.searchMemory(query, projectPath)
                return (archived, journals, memory)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.getSelectedProjectPath() == projectPath else {
                self.isLoadingHistory = false
                return
            }

            self.onArchivedTasksLoaded?(projectPath, result.0)
            self.applyLoadedSnapshot(
                journals: result.1,
                memorySessions: result.2,
                query: query,
                projectPath: projectPath
            )
        }
    }

    public func searchHistory(_ query: String, projectPath: String?) {
        historyQuery = query
        searchTask?.cancel()
        if historyTask != nil {
            historyTask?.cancel()
            historyTask = nil
            isLoadingHistory = false
        }
        let currentProvider = provider
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let results = await Task.detached(priority: .userInitiated) {
                currentProvider.searchMemory(query, projectPath)
            }.value
            guard !Task.isCancelled, let self else { return }
            guard self.getSelectedProjectPath() == projectPath else { return }
            if self.memorySessions != results {
                self.memorySessions = results
            }
            self.completedMemoryQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    /// Loads structured conversation turns for a selected memory session on demand.
    public func loadMemorySession(for session: MemorySessionItem) async -> [MemoryExcerpt] {
        let currentProvider = provider
        return await Task.detached(priority: .userInitiated) {
            currentProvider.loadMemorySession(session)
        }.value
    }
}
