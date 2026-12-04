import SwiftUI

/// Two-way sync between the reader's own library and their MangaBaka library.
///
/// Importing adds every MangaBaka series that is not here yet from the reader's
/// preferred reading source and marks the chapters MangaBaka has recorded as
/// read. Uploading links saved and read series and raises MangaBaka to any
/// chapter read further here; a saved series with no progress becomes a
/// plan-to-read entry.
///
/// Both directions only ever raise progress, never lower it, and both are
/// explicit actions: nothing here runs in the background.
@MainActor
final class MangaBakaSync: ObservableObject {
    let tracking: TrackingStore
    let libraryStore: LibraryStore
    let sources: [SourceRow]

    @Published private(set) var busy = false
    @Published private(set) var status: String?
    @Published private(set) var summary: String?

    private var work: Task<Void, Never>?

    /// One local series with the source it opens from.
    private struct Local {
        let series: TrackedSeries
        let sourceID: UInt64
        let manga: Manga
        let saved: Bool
    }

    /// A reading-source result for a MangaBaka series.
    private struct Found {
        let sourceID: UInt64
        let manga: Manga
    }

    init(tracking: TrackingStore, libraryStore: LibraryStore, sources: [SourceRow]) {
        self.tracking = tracking
        self.libraryStore = libraryStore
        self.sources = sources
    }

    func cancel() {
        work?.cancel()
        status = "Stopping…"
    }

    func importLibrary(preferredSource: UInt64) {
        start { await self.runImport(preferredSource: preferredSource) }
    }

    func uploadLibrary() {
        start { await self.runUpload() }
    }

    private func start(_ body: @escaping () async -> Void) {
        guard !busy else { return }
        busy = true
        summary = nil
        status = "Starting…"
        work = Task {
            await body()
            if Task.isCancelled {
                summary = "Stopped. Run it again to continue."
            }
            status = nil
            busy = false
            work = nil
        }
    }

    // MARK: - Import

    private func runImport(preferredSource: UInt64) async {
        guard tracking.isMangaBakaConnected else {
            summary = "Sign in to MangaBaka first."
            return
        }
        guard let remote = await tracking.mangaBakaLibraryRows() else {
            summary = "Could not read your MangaBaka library. Check your connection and try again."
            return
        }
        guard !remote.isEmpty else {
            summary = "Your MangaBaka library is empty."
            return
        }

        let local = localSeries()
        var links = tracking.mangaBakaLinks(for: local.map(\.series.series))
        var byLink: [Int: Local] = [:]
        var byTitle: [String: Local] = [:]
        for item in local {
            if let id = links[item.series.series] { byLink[id] = item }
            for name in titles(item.manga) {
                let key = MangaBaka.normalized(name)
                if !key.isEmpty, byTitle[key] == nil { byTitle[key] = item }
            }
        }

        var imported = 0
        var updated = 0
        var notFound = 0
        var failed = 0
        var missing: [String] = []

        for (index, row) in remote.enumerated() {
            if Task.isCancelled { break }
            // A MangaBaka library can hold novels; the app cannot read those.
            guard row.type != "novel" else { continue }
            status = "Checking \(row.title) · \(index + 1) of \(remote.count)"

            let match: Local?
            if let linked = byLink[row.id] {
                match = linked
            } else if let titled = matchLocal(row, in: byTitle) {
                // A local series already linked to a different MangaBaka entry
                // is not this one, even when a title looks the same.
                if let existing = links[titled.series.series], existing != row.id {
                    continue
                }
                match = titled
            } else {
                match = nil
            }
            if let match {
                if links[match.series.series] == nil {
                    tracking.saveMangaBakaLink(row.id, title: row.title, series: match.series.series)
                    byLink[row.id] = match
                }
                links[match.series.series] = row.id
                if let progress = row.progress, progress > (match.series.completed ?? 0) {
                    if await markRead(match, upTo: progress) {
                        updated += 1
                    } else {
                        failed += 1
                    }
                }
                continue
            }

            status = "Adding \(row.title) · \(index + 1) of \(remote.count)"
            guard let found = await findInSources(row, preferredSource: preferredSource) else {
                notFound += 1
                if missing.count < 5 { missing.append(row.title) }
                continue
            }

            let detailed = await details(found.sourceID, found.manga)
            let chapters = await chapterList(found.sourceID, detailed)
            let read = chaptersRead(chapters, upTo: row.progress)
            if !libraryStore.isSaved(sourceID: found.sourceID, manga: detailed) {
                libraryStore.toggleBookmark(sourceID: found.sourceID, manga: detailed)
            }
            if let furthest = furthest(read) {
                libraryStore.importProgress(
                    sourceID: found.sourceID,
                    manga: detailed,
                    chapter: furthest,
                    completed: Set(read.map(\.readingKey))
                )
            }
            let id = "\(found.sourceID):\(detailed.id)"
            tracking.saveMangaBakaLink(row.id, title: row.title, series: id)
            links[id] = row.id
            byLink[row.id] = Local(
                series: TrackedSeries(series: id, title: detailed.title,
                                      altTitles: detailed.altTitles,
                                      completed: row.progress),
                sourceID: found.sourceID,
                manga: detailed,
                saved: true
            )
            for name in titles(detailed) {
                let key = MangaBaka.normalized(name)
                if !key.isEmpty, byTitle[key] == nil {
                    byTitle[key] = byLink[row.id]
                }
            }
            imported += 1
        }

        libraryStore.flush()
        var parts = ["Imported \(imported)", "Updated \(updated)"]
        if notFound > 0 {
            let names = missing.joined(separator: ", ")
            let rest = notFound - missing.count
            parts.append(rest > 0 ? "Not found: \(names), and \(rest) more" : "Not found: \(names)")
        }
        if failed > 0 { parts.append("Could not update \(failed)") }
        summary = parts.joined(separator: " · ")
    }

    /// A MangaBaka entry already in the local library, by any of its titles.
    private func matchLocal(_ row: MangaBakaLibraryRow, in byTitle: [String: Local]) -> Local? {
        for name in [row.title] + row.altTitles {
            let key = MangaBaka.normalized(name)
            if !key.isEmpty, let match = byTitle[key] { return match }
        }
        return nil
    }

    /// Marks every chapter up to the tracker's progress read, and leaves the
    /// series sitting on that chapter rather than at its start.
    private func markRead(_ local: Local, upTo progress: Double) async -> Bool {
        let chapters = await chapterList(local.sourceID, local.manga)
        let read = chaptersRead(chapters, upTo: progress)
        guard let furthest = furthest(read) else { return false }
        libraryStore.importProgress(
            sourceID: local.sourceID,
            manga: local.manga,
            chapter: furthest,
            completed: Set(read.map(\.readingKey))
        )
        return true
    }

    // MARK: - Upload

    private func runUpload() async {
        guard tracking.isMangaBakaConnected else {
            summary = "Sign in to MangaBaka first."
            return
        }
        guard let remote = await tracking.mangaBakaLibraryRows() else {
            summary = "Could not read your MangaBaka library. Check your connection and try again."
            return
        }
        let local = localSeries()
        guard !local.isEmpty else {
            summary = "Nothing saved or read yet."
            return
        }

        var byID: [Int: MangaBakaLibraryRow] = [:]
        var byTitle: [String: Int] = [:]
        var ambiguous: Set<String> = []
        // A novel with the same title must not attract a local manga, and a
        // title shared by two entries must be searched rather than guessed.
        for row in remote where row.type != "novel" {
            byID[row.id] = row
            for name in [row.title] + row.altTitles {
                let key = MangaBaka.normalized(name)
                guard !key.isEmpty else { continue }
                if let existing = byTitle[key], existing != row.id { ambiguous.insert(key) }
                byTitle[key] = row.id
            }
        }
        for key in ambiguous { byTitle[key] = nil }

        let links = tracking.mangaBakaLinks(for: local.map(\.series.series))
        var unmatched = 0
        var failed = 0

        var updates: [Int: MangaBakaUpload] = [:]
        var newProgress: [Int: MangaBakaUpload] = [:]
        var newSaved: [Int: MangaBakaUpload] = [:]

        for (index, item) in local.enumerated() {
            if Task.isCancelled { break }
            status = "Uploading \(item.manga.title) · \(index + 1) of \(local.count)"

            var id = links[item.series.series] ?? titleMatch(item, in: byTitle)
            var foundTitle: String?
            if id == nil {
                status = "Looking up \(item.manga.title) · \(index + 1) of \(local.count)"
                let lookup = await tracking.findMangaBakaID(
                    title: item.manga.title,
                    altTitles: item.manga.altTitles
                )
                if case .found(let foundID, let title) = lookup {
                    id = foundID
                    foundTitle = title
                }
                if case .rateLimited = lookup {
                    summary = "MangaBaka is rate limiting lookups. Run the upload again in a minute."
                    return
                }
                // The search endpoint allows a burst of five; pace every lookup,
                // including one that found nothing, so a large library stays
                // inside the per-minute limit.
                try? await Task.sleep(for: .milliseconds(2100))
                if case .notFound = lookup {
                    unmatched += 1
                    continue
                }
                if case .failed = lookup {
                    failed += 1
                    continue
                }
            }
            guard let id else {
                unmatched += 1
                continue
            }

            if links[item.series.series] == nil {
                let name = foundTitle ?? byID[id]?.title ?? item.manga.title
                tracking.saveMangaBakaLink(id, title: name, series: item.series.series)
            }

            // Known entries become progress raises; entries outside the fetched
            // library are created with insert_only, which can never patch one
            // that was only beyond the page window.
            let remoteRow = byID[id]
            if let completed = item.series.completed, completed > 0 {
                if let remoteRow {
                    guard completed > (remoteRow.progress ?? 0) else { continue }
                    if (updates[id]?.chapter ?? 0) < completed {
                        updates[id] = MangaBakaUpload(id: id, chapter: completed, state: nil)
                    }
                } else if (newProgress[id]?.chapter ?? 0) < completed {
                    newProgress[id] = MangaBakaUpload(id: id, chapter: completed, state: "reading")
                }
            } else if remoteRow == nil, item.saved, newSaved[id] == nil {
                newSaved[id] = MangaBakaUpload(id: id, chapter: nil, state: "plan_to_read")
            }
        }

        var pushed = 0
        var added = 0
        let batches: [(insertOnly: Bool, rows: [MangaBakaUpload], pushesProgress: Bool)] = [
            (false, Array(updates.values), true),
            (true, Array(newProgress.values), true),
            (true, Array(newSaved.values), false),
        ]
        for batch in batches {
            for start in stride(from: 0, to: batch.rows.count, by: 100) {
                if Task.isCancelled { return }
                let chunk = Array(batch.rows[start..<min(start + 100, batch.rows.count)])
                switch await tracking.uploadMangaBaka(chunk, insertOnly: batch.insertOnly) {
                case .wrote(let result):
                    if batch.pushesProgress {
                        pushed += result.written
                    } else {
                        added += result.written
                    }
                case .rateLimited:
                    summary = "MangaBaka is rate limiting uploads. Run the upload again in a minute."
                    return
                case .failed:
                    failed += chunk.count
                }
            }
        }

        var parts = ["Pushed \(pushed) chapter updates", "Added \(added) saved series"]
        if unmatched > 0 { parts.append("\(unmatched) not found") }
        if failed > 0 { parts.append("\(failed) failed") }
        summary = parts.joined(separator: " · ")
    }

    private func titleMatch(_ item: Local, in byTitle: [String: Int]) -> Int? {
        for name in titles(item.manga) {
            let key = MangaBaka.normalized(name)
            if !key.isEmpty, let id = byTitle[key] { return id }
        }
        return nil
    }

    // MARK: - Library and sources

    /// Every saved or read series, most recently read first, with the highest
    /// chapter already read. Read through the library store, which is where
    /// tracking reads the same list, so import and upload cannot disagree
    /// about what the reader has.
    private func localSeries() -> [Local] {
        libraryStore.rows().map { row in
            Local(
                series: TrackedSeries(
                    series: row.series,
                    title: row.manga.title,
                    altTitles: row.manga.altTitles,
                    completed: row.completed
                ),
                sourceID: row.sourceID,
                manga: row.manga,
                saved: row.saved
            )
        }
    }

    private func titles(_ manga: Manga) -> [String] {
        [manga.title] + manga.altTitles
    }

    /// The chapters a chapter count covers. Unnumbered releases cannot be
    /// matched to a number, so they are left alone rather than guessed.
    private func chaptersRead(_ chapters: [Chapter], upTo progress: Double?) -> [Chapter] {
        guard let progress else { return [] }
        return chapters.filter { chapter in
            guard let number = chapter.number else { return false }
            return Double(number) <= progress
        }
    }

    private func furthest(_ chapters: [Chapter]) -> Chapter? {
        chapters.max { ($0.number ?? 0) < ($1.number ?? 0) }
    }

    /// The best reading-source match: the preferred source first, an exact
    /// title anywhere beating a prefix, and only a strong match accepted so a
    /// loose search result cannot import the wrong series.
    private func findInSources(_ row: MangaBakaLibraryRow, preferredSource: UInt64) async -> Found? {
        let wanted = ([row.title] + row.altTitles)
            .map(MangaBaka.normalized)
            .filter { $0.count >= 3 }
        guard !wanted.isEmpty, !row.title.isEmpty else { return nil }

        var ordered = sources.filter { !$0.browseOnly }
        if let preferred = ordered.first(where: { $0.id == preferredSource }) {
            ordered = [preferred] + ordered.filter { $0.id != preferred.id }
        }

        for source in ordered {
            // Try the source's own language first, then the titles it may know
            // the series by. A query with only loose results does not stop the
            // next one from finding an exact match.
            for query in queries(for: row, in: source) {
                if Task.isCancelled { return nil }
                guard let results = await search(source.id, query), !results.isEmpty else { continue }
                if let best = results.first(where: { exactTitle($0, wanted) }) {
                    return Found(sourceID: source.id, manga: best)
                }
            }
        }
        return nil
    }

    private func queries(for row: MangaBakaLibraryRow, in source: SourceRow) -> [String] {
        let language = source.lang.lowercased()
        let localized = row.titles
            .filter { !$0.language.isEmpty && $0.language.lowercased().hasPrefix(language) }
            .map(\.title)
        var queries: [String] = []
        for title in localized + [row.title] + row.titles.map(\.title) {
            guard queries.count < 3 else { break }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !queries.contains(where: { MangaBaka.normalized($0) == MangaBaka.normalized(trimmed) }) {
                queries.append(trimmed)
            }
        }
        return queries
    }

    /// Titles that name the same series once punctuation and case are gone.
    /// A trailing release qualifier such as "Official" or "Colored" is the
    /// same series; a spin-off title with its own words is not.
    private func exactTitle(_ manga: Manga, _ wanted: [String]) -> Bool {
        let names = titles(manga)
            .map(MangaBaka.normalized)
            .filter { !$0.isEmpty }
        if names.contains(where: wanted.contains) { return true }
        for name in names {
            for target in wanted {
                if name.hasPrefix(target), qualifierOnly(String(name.dropFirst(target.count))) {
                    return true
                }
                if target.hasPrefix(name), qualifierOnly(String(target.dropFirst(name.count))) {
                    return true
                }
            }
        }
        return false
    }

    private func qualifierOnly(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespaces).split(separator: " ")
        return words.isEmpty || words.allSatisfy { Self.qualifiers.contains(String($0)) }
    }

    private static let qualifiers: Set<String> = [
        "official", "colored", "coloured", "color", "colour", "full", "webtoon",
        "uncensored", "censored", "remastered", "remake", "edition",
    ]

    private func search(_ sourceID: UInt64, _ query: String) async -> [Manga]? {
        await Task.detached(priority: .userInitiated) {
            try? Core.search(sourceID: sourceID, query: query)
        }.value
    }

    private func details(_ sourceID: UInt64, _ manga: Manga) async -> Manga {
        await Task.detached(priority: .userInitiated) {
            (try? Core.details(sourceID: sourceID, manga: manga)) ?? manga
        }.value
    }

    private func chapterList(_ sourceID: UInt64, _ manga: Manga) async -> [Chapter] {
        await Task.detached(priority: .userInitiated) {
            (try? Core.chapters(sourceID: sourceID, manga: manga)) ?? []
        }.value
    }
}

/// The import and upload controls, shown under the MangaBaka account.
struct MangaBakaSyncView: View {
    @ObservedObject var tracking: TrackingStore
    @ObservedObject var libraryStore: LibraryStore
    let sources: [SourceRow]
    @AppStorage("discoverPreferredSource") private var preferredSource = ""
    @StateObject private var sync: MangaBakaSync

    init(tracking: TrackingStore, libraryStore: LibraryStore, sources: [SourceRow]) {
        self.tracking = tracking
        self.libraryStore = libraryStore
        self.sources = sources
        _sync = StateObject(wrappedValue: MangaBakaSync(
            tracking: tracking,
            libraryStore: libraryStore,
            sources: sources
        ))
    }

    /// The source import tries first: the same picker Turbo mode uses, or the
    /// first reading source when it is left on Automatic.
    private var preferredName: String {
        if let id = UInt64(preferredSource),
           let source = sources.first(where: { $0.id == id }) {
            return source.name
        }
        return sources.first { !$0.browseOnly }?.name ?? "your first reading source"
    }

    var body: some View {
        Section("MangaBaka library") {
            Text("Import adds MangaBaka series to your library from \(preferredName) (or another source when it has no match) and marks the chapters MangaBaka has recorded. Upload sends saved series and any chapter you have read further here. Either direction can take a few minutes for a large library, and both only ever raise progress.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                sync.importLibrary(preferredSource: UInt64(preferredSource) ?? 0)
            } label: {
                Label("Import from MangaBaka", systemImage: "square.and.arrow.down")
            }
            .disabled(sync.busy)
            Button {
                sync.uploadLibrary()
            } label: {
                Label("Upload to MangaBaka", systemImage: "square.and.arrow.up")
            }
            .disabled(sync.busy)
            if sync.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(sync.status ?? "Working…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Cancel") { sync.cancel() }
                }
            } else if let summary = sync.summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
