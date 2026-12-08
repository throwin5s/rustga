import Foundation

/// A chapter the last library update found and the series' earlier list did not
/// hold. The History tab shows these, so the count an update reports has
/// somewhere to point.
struct NewChapter: Codable, Identifiable, Hashable {
    let id: String
    let seriesID: String
    let sourceID: UInt64
    let manga: Manga
    let chapter: Chapter
    let foundAt: Date
}

/// Refreshes every saved series' chapter list in one pass, so new chapters show
/// up across the library without opening each series.
///
/// Rate limits are the point of this shape: one series is asked for at a time,
/// and a source that starts refusing is left alone for the rest of the run
/// rather than asked for every title it hosts. Each source already waits
/// between its own requests, so the reader keeps only a short gap between
/// series instead of adding a second, longer wait on top of that.
@MainActor
final class LibraryUpdater: ObservableObject {
    static let shared = LibraryUpdater()

    /// A run in flight, what it has reached, and how much it will visit.
    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    /// The last run's result, shown under the Library's shelf picker.
    @Published private(set) var report: String?
    /// Bumped when a run ends, so the Library reads the new lists.
    @Published private(set) var generation = 0
    /// What the last finished run found, newest first, kept for History.
    @Published private(set) var newChapters: [NewChapter] = []

    private var task: Task<Void, Never>?

    /// The gap between two series. The sources themselves wait between the
    /// requests they make, so this is a short breather, not the rate limit.
    private static let pause = Duration.milliseconds(100)
    /// Refusals in a row from one source that end its part of this run.
    private static let refusalsBeforeGivingUp = 2
    /// A launch or a return to the app updates the library once the last run is
    /// this old. A manual run still works at any time.
    private static let autoInterval: TimeInterval = 6 * 60 * 60
    private static let lastRunKey = "libraryUpdateLastRun"
    private static let foundKey = "libraryUpdateFound"
    /// Bounds what History keeps, so a long-lived library cannot grow it
    /// without end.
    private static let foundLimit = 300

    init() {
        guard let data = UserDefaults.standard.data(forKey: Self.foundKey),
              let stored = try? JSONDecoder().decode([NewChapter].self, from: data)
        else { return }
        newChapters = stored
    }

    /// Starts a run over the saved series as they are now. One run at a time;
    /// asking again while one is going does nothing.
    func start(entries: [SavedManga]) {
        guard task == nil, !entries.isEmpty else { return }
        running = true
        done = 0
        total = entries.count
        report = nil
        task = Task { await run(entries) }
    }

    /// Runs by itself after a launch or when the app comes back if the last run
    /// is old enough, so the library stays fresh without a tap.
    func autoUpdate(entries: [SavedManga]) {
        guard task == nil, !entries.isEmpty else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastRunKey)
        guard last == 0 || Date().timeIntervalSince1970 - last >= Self.autoInterval else { return }
        start(entries: entries)
    }

    /// Stops the run once the request already in flight returns.
    func stop() {
        task?.cancel()
    }

    private func run(_ entries: [SavedManga]) async {
        var newCount = 0
        var missed = 0
        /// Sources that refused this run, and how many times each has in a row.
        var refused: Set<UInt64> = []
        var refusals: [UInt64: Int] = [:]
        var found: [NewChapter] = []

        for entry in entries {
            guard !Task.isCancelled else { break }
            guard !refused.contains(entry.sourceID) else {
                missed += 1
                done += 1
                continue
            }
            let previous = await SourceCache.shared.value([Chapter].self, for: "chapters:\(entry.id)")
            do {
                let loaded = try await Task.detached(priority: .utility) {
                    try Core.chapters(sourceID: entry.sourceID, manga: entry.manga)
                }.value
                await SourceCache.shared.store(loaded, for: "chapters:\(entry.id)")
                if let previous {
                    let known = Set(previous.map(\.readingKey))
                    let fresh = loaded.filter { !known.contains($0.readingKey) }
                    newCount += fresh.count
                    let stamp = Date()
                    found.append(contentsOf: fresh.map { chapter in
                        NewChapter(id: "\(entry.id):\(chapter.readingKey)", seriesID: entry.id,
                                   sourceID: entry.sourceID, manga: entry.manga, chapter: chapter,
                                   foundAt: stamp)
                    })
                }
                refusals[entry.sourceID] = 0
            } catch {
                missed += 1
                let count = refusals[entry.sourceID, default: 0] + 1
                refusals[entry.sourceID] = count
                if count >= Self.refusalsBeforeGivingUp {
                    refused.insert(entry.sourceID)
                }
            }
            done += 1
            guard !Task.isCancelled, done < total else { break }
            try? await Task.sleep(for: Self.pause)
        }

        let visited = done
        running = false
        task = nil
        if Task.isCancelled {
            report = "Stopped after \(visited) of \(total) series."
        } else {
            var line = "Updated \(visited) series"
            if newCount > 0 {
                line += " · \(newCount) new chapter\(newCount == 1 ? "" : "s")"
            }
            if missed > 0 {
                line += " · \(missed) could not be updated"
            }
            report = line + "."
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastRunKey)
            store(found)
        }
        generation += 1
    }

    /// Keeps the newest findings for History, replacing the previous run's: a
    /// chapter is new only against the list before this run.
    private func store(_ found: [NewChapter]) {
        let newest = found.sorted { $0.chapter.uploadedAt > $1.chapter.uploadedAt }
        let kept = Array(newest.prefix(Self.foundLimit))
        newChapters = kept
        guard let data = try? JSONEncoder().encode(kept) else { return }
        UserDefaults.standard.set(data, forKey: Self.foundKey)
    }
}
