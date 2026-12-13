import Combine
import Foundation
import RustgaCore

struct SourceRow: Decodable, Identifiable, Hashable {
    let id: UInt64
    let name: String
    let lang: String
    /// The site's root, which is the page a site check is run on.
    let baseUrl: String
    /// The source serves listings only; open its titles on the website.
    let browseOnly: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, lang
        case baseUrl = "base_url"
        case browseOnly = "browse_only"
    }
}

/// One named shelf from a source that publishes several homepage feeds.
struct MangaSection: Codable, Identifiable {
    let title: String
    let mangas: [Manga]

    var id: String { title }
}

/// One listing page, with the source's own signal that another page exists.
struct MangaPage: Codable {
    let mangas: [Manga]
    let hasNextPage: Bool

    enum CodingKeys: String, CodingKey {
        case mangas
        case hasNextPage = "has_next_page"
    }
}

/// Mirrors the core's `Manga`. It round-trips: the core needs the whole struct
/// back for `details` and `chapters`, because a source may key on more than url.
struct Manga: Codable, Identifiable, Hashable {
    let url: String
    let title: String
    var thumbnailURL: String?
    var author: String?
    var artist: String?
    var description: String?
    var genre: String?
    var tags: [String]?
    var status: String
    var demographic: String?
    var year: Int?
    var endYear: Int?
    var altTitles: [String]
    /// The series' English name, when the source lists one apart from `title`.
    var englishTitle: String? = nil

    var id: String { url }

    var genreTags: [String] {
        var seen: Set<String> = []
        let genres = (genre ?? "").split(separator: ",").map(String.init)
        return (genres + (tags ?? []))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    enum CodingKeys: String, CodingKey {
        case url, title, author, artist, description, genre, tags, status, demographic, year
        case thumbnailURL = "thumbnail_url"
        case endYear = "end_year"
        case altTitles = "alt_titles"
        case englishTitle = "english_title"
    }
}

extension Manga {
    /// A series known only by its page URL and name, for a title read before it
    /// was saved; opening it fills the rest in from the source.
    static func stub(url: String, title: String, cover: String?, author: String? = nil) -> Manga {
        Manga(url: url, title: title, thumbnailURL: cover, author: author, artist: nil,
              description: nil, genre: nil, tags: nil, status: "", demographic: nil,
              year: nil, endYear: nil, altTitles: [])
    }
}

struct Chapter: Codable, Identifiable, Hashable {
    let url: String
    var name: String
    var number: Float?
    var scanlator: String?
    var uploadedAt: Int

    var id: String { url }

    var isCombinedRelease: Bool {
        name.range(
            of: #"^\s*(?:(?:chapters?|chs?\.?)\s*[:#]?\s*)?#?\d+(?:\.\d+)?\s*(?:[+&–—-]|and\b)\s*#?\d+(?:\.\d+)?\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    // Numbered releases share completion; unnumbered entries are distinct.
    var readingKey: String { number.map { "number:\($0 == 0 ? 0 : $0)" } ?? "url:\(url)" }

    enum CodingKeys: String, CodingKey {
        case url, name, scanlator
        case number = "chapter_number"
        case uploadedAt = "uploaded_at"
    }
}

struct Page: Codable, Identifiable, Hashable {
    let index: Int
    let url: String
    var imageURL: String?

    var id: String { "\(index)-\(url)" }

    enum CodingKeys: String, CodingKey {
        case index, url
        case imageURL = "image_url"
    }
}

/// A bookmark keeps the source as well as the series so it can reopen from any tab.
struct SavedManga: Codable, Identifiable {
    let sourceID: UInt64
    let manga: Manga

    var id: String { "\(sourceID):\(manga.id)" }
}

/// `library.json`, in the shape the core writes, so the desktop host and this
/// app share one library instead of keeping two.
private struct LibraryFile: Codable {
    struct Entry: Codable {
        var source: UInt64
        var manga: Manga
        var added_at: Int
    }

    var entries: [Entry]
}

/// Writes the reader's files off the main thread, one snapshot at a time, and
/// drops a snapshot a newer one has already replaced. Encoding the whole
/// history on the main actor was a hitch on every page turn.
private actor LibraryWriter {
    struct Snapshot {
        let sequence: Int
        let history: [ReadingProgress]
        let library: LibraryFile
        let historyFile: URL
        let libraryFile: URL
    }

    private var written = 0
    private let encoder = JSONEncoder()

    func write(_ snapshot: Snapshot) {
        guard snapshot.sequence > written else { return }
        written = snapshot.sequence
        guard let history = try? encoder.encode(snapshot.history),
              let library = try? encoder.encode(snapshot.library) else { return }
        try? history.write(to: snapshot.historyFile, options: .atomic)
        try? library.write(to: snapshot.libraryFile, options: .atomic)
    }
}

/// The reader's own data: where each series was left and which chapters are
/// done, plus the saved-series list.
///
/// Kept in files beside the core's downloads rather than in `UserDefaults`:
/// the history grows with every page turn, and decoding a blob that size on
/// every view update was the app's most expensive per-page work. Views read
/// the decoded arrays; a change is written once, a moment later.
/// Where the reader's own files live. A launch can point this at a copy
/// (`RUSTGA_DATA_DIR`) so an import can be tried without touching the real
/// library; ordinary launches never set it.
enum RustgaFiles {
    static var directory: URL {
        if let path = ProcessInfo.processInfo.environment["RUSTGA_DATA_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Rustga", isDirectory: true)
    }
}

@MainActor
final class LibraryStore: ObservableObject {
    /// One store for the whole app, so two windows cannot hold different
    /// copies of the same history and overwrite each other's writes.
    static let shared = LibraryStore()

    @Published private(set) var history: [ReadingProgress] = []
    @Published private(set) var saved: [SavedManga] = []
    /// The series whose set of read chapters changed last, with a counter so a
    /// second change to the same series is still a change. The host re-reads
    /// only this series' cached chapter list for its catch-up point.
    @Published private(set) var readChange: ReadChange?

    struct ReadChange: Equatable {
        let series: String
        let count: Int
    }

    private var readChanges = 0

    private let historyFile: URL
    private let savedFile: URL
    /// Where bookmarks lived before the core's `library.json` was shared.
    private let legacySavedFile: URL
    private var saveTask: Task<Void, Never>?
    private let writer = LibraryWriter()
    private var sequence = 0

    /// Keys the history and the library were kept under before they became
    /// files, read once so an update keeps what was already there.
    private static let legacyHistory = "readingHistory"
    private static let legacySaved = "savedManga"

    init() {
        let directory = RustgaFiles.directory
        historyFile = directory.appendingPathComponent("reading-history.json")
        savedFile = directory.appendingPathComponent("library.json")
        legacySavedFile = directory.appendingPathComponent("saved-manga.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var migrated = false
        if let stored = Self.read([ReadingProgress].self, at: historyFile) {
            history = stored
            // The file is the record now; the old default is dead data.
            UserDefaults.standard.removeObject(forKey: Self.legacyHistory)
        } else if let legacy = UserDefaults.standard.data(forKey: Self.legacyHistory) {
            if let decoded = try? JSONDecoder().decode([ReadingProgress].self, from: legacy) {
                history = decoded
                UserDefaults.standard.removeObject(forKey: Self.legacyHistory)
                migrated = true
            } else {
                // Keep the unreadable original rather than dropping a history
                // this version cannot decode.
                try? legacy.write(
                    to: directory.appendingPathComponent("reading-history.unreadable.json"),
                    options: .atomic
                )
            }
        }

        if let stored = Self.read(LibraryFile.self, at: savedFile) {
            saved = stored.entries.map { SavedManga(sourceID: $0.source, manga: $0.manga) }
            UserDefaults.standard.removeObject(forKey: Self.legacySaved)
        } else if let legacy = Self.read([SavedManga].self, at: legacySavedFile) {
            saved = legacy
            try? FileManager.default.removeItem(at: legacySavedFile)
            UserDefaults.standard.removeObject(forKey: Self.legacySaved)
            migrated = true
        } else if let legacy = UserDefaults.standard.data(forKey: Self.legacySaved) {
            if let decoded = try? JSONDecoder().decode([SavedManga].self, from: legacy) {
                saved = decoded
                UserDefaults.standard.removeObject(forKey: Self.legacySaved)
                migrated = true
            } else {
                try? legacy.write(
                    to: directory.appendingPathComponent("saved-manga.unreadable.json"),
                    options: .atomic
                )
            }
        }
        if migrated { flush() }
    }

    /// The history entry for one series, if it has been opened.
    func entry(sourceID: UInt64, manga: Manga) -> ReadingProgress? {
        history.first { $0.matches(sourceID: sourceID, manga: manga) }
    }

    func isSaved(sourceID: UInt64, manga: Manga) -> Bool {
        let id = SavedManga(sourceID: sourceID, manga: manga).id
        return saved.contains { $0.id == id }
    }

    /// Adds or removes one series from the saved list.
    func toggleBookmark(sourceID: UInt64, manga: Manga) {
        let entry = SavedManga(sourceID: sourceID, manga: manga)
        if let index = saved.firstIndex(where: { $0.id == entry.id }) {
            saved.remove(at: index)
            // A series that left the library takes its shelves with it.
            CategoryStore.shared.prune(keeping: Set(saved.map(\.id)))
        } else {
            saved.insert(entry, at: 0)
        }
        scheduleSave()
    }

    /// Saves a series that is already in the library again, so a page opened
    /// before its details arrived can store what it learned about the series.
    func refreshSaved(sourceID: UInt64, manga: Manga) {
        let entry = SavedManga(sourceID: sourceID, manga: manga)
        guard let index = saved.firstIndex(where: { $0.id == entry.id }) else { return }
        guard saved[index].manga != manga else { return }
        saved[index] = entry
        scheduleSave()
    }

    /// One page turn, or the end of a chapter. The series moves to the top of
    /// Continue Reading; finishing a chapter also marks it read.
    func record(sourceID: UInt64, manga: Manga, chapter: Chapter, pageIndex: Int,
                downloaded: Bool, finished: Bool) {
        let previous = entry(sourceID: sourceID, manga: manga)
        var completed = previous?.completedChapters
        if finished {
            var keys = completed ?? []
            keys.insert(chapter.readingKey)
            completed = keys
        }
        let progress = ReadingProgress(
            sourceID: sourceID,
            manga: manga,
            chapter: chapter,
            pageIndex: pageIndex,
            downloaded: downloaded,
            completedChapters: completed
        )
        guard previous != progress else { return }
        history.removeAll { $0.matches(sourceID: sourceID, manga: manga) }
        history.insert(progress, at: 0)
        if completed != previous?.completedChapters {
            noteReadChange(progress.id)
        }
        scheduleSave()
    }

    /// Marks one chapter read or unread by hand from the series page. A series
    /// with no history yet gets an entry at the end of the list, so marking an
    /// old chapter does not push it into Continue Reading.
    func setRead(_ chapter: Chapter, read: Bool, sourceID: UInt64, manga: Manga) {
        let previous = entry(sourceID: sourceID, manga: manga)
        var keys = previous?.completedChapters ?? []
        if read {
            keys.insert(chapter.readingKey)
        } else {
            keys.remove(chapter.readingKey)
        }
        // A series with no history has nothing to unmark, and a mark that
        // changes no key must not add an entry or save the store again.
        if previous == nil && !read { return }
        if keys == (previous?.completedChapters ?? []) { return }
        let progress = ReadingProgress(
            sourceID: sourceID,
            manga: manga,
            chapter: previous?.chapter ?? chapter,
            pageIndex: previous?.pageIndex ?? 0,
            downloaded: previous?.downloaded ?? false,
            completedChapters: keys
        )
        if let index = history.firstIndex(where: { $0.matches(sourceID: sourceID, manga: manga) }) {
            history[index] = progress
        } else {
            history.append(progress)
        }
        if keys != (previous?.completedChapters ?? []) {
            noteReadChange(progress.id)
        }
        scheduleSave()
    }

    /// Marks a run of chapters read or unread in one change, for the series
    /// page's "mark previous" and its selection mode.
    func setRead(_ chapters: [Chapter], read: Bool, sourceID: UInt64, manga: Manga) {
        guard !chapters.isEmpty else { return }
        let previous = entry(sourceID: sourceID, manga: manga)
        var keys = previous?.completedChapters ?? []
        for chapter in chapters {
            if read {
                keys.insert(chapter.readingKey)
            } else {
                keys.remove(chapter.readingKey)
            }
        }
        // Same as the single chapter: nothing to unmark without an entry, and
        // no change means no new history entry and no save.
        if previous == nil && !read { return }
        if keys == (previous?.completedChapters ?? []) { return }
        let progress = ReadingProgress(
            sourceID: sourceID,
            manga: manga,
            chapter: previous?.chapter ?? chapters[0],
            pageIndex: previous?.pageIndex ?? 0,
            downloaded: previous?.downloaded ?? false,
            completedChapters: keys
        )
        if let index = history.firstIndex(where: { $0.matches(sourceID: sourceID, manga: manga) }) {
            history[index] = progress
        } else {
            history.append(progress)
        }
        if keys != (previous?.completedChapters ?? []) {
            noteReadChange(progress.id)
        }
        scheduleSave()
    }

    /// Saves a series imported from a tracker at the chapter the tracker has
    /// reached, marking everything up to it read. Merging is a union: chapters
    /// already read here stay read, and the reader is never moved backwards.
    func mergeRead(sourceID: UInt64, manga: Manga, chapter: Chapter,
                   chapterKeys keys: Set<String>) {
        let previous = entry(sourceID: sourceID, manga: manga)
        let progress = ReadingProgress.merged(previous: previous, sourceID: sourceID, manga: manga,
                                              chapter: chapter, chapterKeys: keys)
        if let index = history.firstIndex(where: { $0.matches(sourceID: sourceID, manga: manga) }) {
            history[index] = progress
        } else {
            // A newly imported series joins the end of the history rather than
            // the top, because it was not read here.
            history.append(progress)
        }
        if progress.completedChapters != previous?.completedChapters {
            noteReadChange(progress.id)
        }
        scheduleSave()
    }

    /// Says which series just had chapters marked read or unread, so the host
    /// can keep that series' catch-up point right without sweeping the whole
    /// library for it.
    private func noteReadChange(_ series: String) {
        readChanges += 1
        readChange = ReadChange(series: series, count: readChanges)
    }

    /// Forgets where every series was left; saved series stay.
    func clearHistory() {
        history = []
        flush()
    }

    /// One row per saved or read series, most recently read first. Tracking and
    /// the MangaBaka sync both read the library through this, so they cannot
    /// disagree about what it holds.
    func rows() -> [SeriesRow] {
        var seen: Set<String> = []
        var rows: [SeriesRow] = []
        for progress in history {
            let id = "\(progress.sourceID):\(progress.manga.id)"
            guard seen.insert(id).inserted else { continue }
            rows.append(SeriesRow(
                series: id,
                sourceID: progress.sourceID,
                manga: progress.manga,
                completed: Self.lastCompleted(progress.completedChapters),
                saved: isSaved(sourceID: progress.sourceID, manga: progress.manga)
            ))
        }
        for entry in saved {
            guard seen.insert(entry.id).inserted else { continue }
            let progress = history.first {
                $0.sourceID == entry.sourceID && $0.manga.id == entry.manga.id
            }
            rows.append(SeriesRow(
                series: entry.id,
                sourceID: entry.sourceID,
                manga: entry.manga,
                completed: Self.lastCompleted(progress?.completedChapters),
                saved: true
            ))
        }
        return rows
    }

    /// One series as the library knows it, in the form tracking needs.
    struct SeriesRow {
        let series: String
        let sourceID: UInt64
        let manga: Manga
        let completed: Double?
        let saved: Bool
    }

    /// The highest chapter number in a set of completed reading keys.
    static func lastCompleted(_ keys: Set<String>?) -> Double? {
        keys?.compactMap { key -> Double? in
            guard key.hasPrefix("number:") else { return nil }
            return Double(key.dropFirst("number:".count))
        }
        .filter { $0.isFinite && $0 > 0 && $0 <= 10_000 }
        .max()
    }

    /// The files this store owns, so an import can copy them before writing.
    var files: [URL] { [historyFile, savedFile] }

    /// Writes both files now, off the main thread. The debounced save calls
    /// this, and so does the app as it quits, so a quick quit loses no page.
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        sequence += 1
        let snapshot = LibraryWriter.Snapshot(
            sequence: sequence,
            history: history,
            library: LibraryFile(entries: saved.map {
                LibraryFile.Entry(source: $0.sourceID, manga: $0.manga, added_at: 0)
            }),
            historyFile: historyFile,
            libraryFile: savedFile
        )
        Task { await writer.write(snapshot) }
    }

    /// A page turn is not worth a write of its own; the last one wins.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private static func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

/// Local reading position for one series, including the exact release.
struct ReadingProgress: Codable, Equatable, Identifiable {
    let sourceID: UInt64
    let manga: Manga
    let chapter: Chapter
    let pageIndex: Int
    let downloaded: Bool
    // Optional so histories written by earlier versions still decode.
    var completedChapters: Set<String>? = nil

    var id: String { "\(sourceID):\(manga.id)" }

    func matches(sourceID: UInt64, manga: Manga) -> Bool {
        self.sourceID == sourceID && self.manga.id == manga.id
    }

    /// The state after importing chapters: the union of what was already read
    /// and what the tracker says, and the further of the two positions. It can
    /// only add chapters and move forward, never remove or move back.
    static func merged(previous: ReadingProgress?, sourceID: UInt64, manga: Manga,
                       chapter: Chapter, chapterKeys keys: Set<String>) -> ReadingProgress {
        let before = previous?.completedChapters ?? []
        let merged = before.union(keys)
        // A merge can only add. If this ever trips, a caller is replacing
        // history rather than importing into it.
        assert(merged.isSuperset(of: before), "mergeRead removed completed chapters")

        var keepPosition = false
        if let previous {
            if let old = previous.chapter.number, let new = chapter.number {
                keepPosition = old >= new
            } else if previous.chapter.number != nil {
                keepPosition = true
            }
        }
        return ReadingProgress(
            sourceID: sourceID,
            manga: manga,
            chapter: keepPosition ? previous!.chapter : chapter,
            pageIndex: keepPosition ? previous!.pageIndex : 0,
            downloaded: previous?.downloaded ?? false,
            completedChapters: merged
        )
    }

    func chapter(in chapters: [Chapter]) -> Chapter? {
        if let exact = chapters.first(where: { $0.id == chapter.id }) { return exact }
        guard let number = chapter.number else { return nil }
        return chapters.first { $0.number == number }
    }

    func page(in pages: [Page]) -> Page? {
        pages.first { $0.index == pageIndex } ?? pages.last(where: { $0.index < pageIndex }) ?? pages.first
    }
}

/// The scanlator picked on a series page, kept per series so its chapters open
/// from that group instead of asking again.
enum SeriesReleasePreference {
    private static let key = "seriesPreferredScanlators"

    static func scanlator(for series: String) -> String? {
        guard let stored = UserDefaults.standard.dictionary(forKey: key),
              let name = stored[series] as? String else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func set(_ scanlator: String?, for series: String) {
        var stored = UserDefaults.standard.dictionary(forKey: key) ?? [:]
        let trimmed = scanlator?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard stored.removeValue(forKey: series) != nil else { return }
        } else {
            guard stored[series] as? String != trimmed else { return }
            stored[series] = trimmed
        }
        UserDefaults.standard.set(stored, forKey: key)
    }
}

/// One series with the chapters the core has saved for it.
struct DownloadedManga: Decodable, Identifiable {
    let manga: Manga
    let chapters: [Chapter]

    var id: String { manga.url }
}

/// A download's last progress line; `running` goes false when it settles.
struct DownloadStatus: Decodable {
    let running: Bool
    let progress: Double?
    let message: String
    let error: String?
}

private struct Reply<T: Decodable>: Decodable {
    let ok: Bool
    let data: T?
    let error: String?
}

enum CoreError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

struct Recommendation: Decodable, Identifiable {
    let title: String
    let quote: String?
    let why: String?
    var id: String { title }
}

struct DiscoverAI: Encodable {
    let base_url: String
    let model: String
    let key: String
}

enum Core {
    static func discover(text: String, ai: DiscoverAI?) throws -> [Recommendation] {
        try text.withCString { thread in
            if let ai {
                return try encodeJSON(ai).withCString { try decode(rustga_discover_json(thread, $0)) }
            }
            return try decode(rustga_discover_json(thread, nil))
        }
    }

    static func sources() throws -> [SourceRow] {
        try decode(rustga_sources_json())
    }

    /// Hands a source the cookies and user agent a WebKit challenge pass produced.
    static func setSitePass(sourceID: UInt64, cookie: String, userAgent: String) {
        cookie.withCString { pass in
            userAgent.withCString { agent in
                rustga_set_source_pass(sourceID, pass, agent)
            }
        }
    }

    /// Points every source at a FlareSolverr-compatible challenge service, or
    /// clears it with an empty endpoint.
    static func setSolver(endpoint: String, key: String) {
        endpoint.withCString { url in
            key.withCString { token in
                rustga_set_solver(url, token)
            }
        }
    }

    /// One popular page, including whether another page can be fetched.
    /// Blocks; call from a background task.
    static func popularPage(sourceID: UInt64, page: Int64 = 1) throws -> MangaPage {
        try decode(rustga_popular_page_json(sourceID, page))
    }

    /// Named homepage shelves; empty for sources that publish a single feed.
    /// `window` indexes `windows(sourceID:)`. Blocks; call from a background task.
    static func sections(sourceID: UInt64, window: Int = 0) throws -> [MangaSection] {
        try decode(rustga_sections_json(sourceID, UInt64(max(0, window))))
    }

    /// Ranked time windows the shelves can be read over, labelled as the site
    /// labels them; empty for a source with one fixed window.
    static func windows(sourceID: UInt64) throws -> [String] {
        try decode(rustga_windows_json(sourceID))
    }

    /// Blocks; call from a background task.
    static func search(sourceID: UInt64, query: String, page: Int64 = 1) throws -> [Manga] {
        try searchPage(sourceID: sourceID, query: query, page: page).mangas
    }

    /// One search page, including whether another page can be fetched.
    /// Blocks; call from a background task.
    static func searchPage(sourceID: UInt64, query: String, page: Int64 = 1) throws -> MangaPage {
        try query.withCString { try decode(rustga_search_page_json(sourceID, $0, page)) }
    }

    static func details(sourceID: UInt64, manga: Manga) throws -> Manga {
        try withJSON(manga) { try decode(rustga_details_json(sourceID, $0)) }
    }

    static func chapters(sourceID: UInt64, manga: Manga) throws -> [Chapter] {
        try withJSON(manga) { try decode(rustga_chapters_json(sourceID, $0)) }
    }

    static func pages(sourceID: UInt64, chapter: Chapter) throws -> [Page] {
        try withJSON(chapter) { try decode(rustga_pages_json(sourceID, $0)) }
    }

    static func image(sourceID: UInt64, page: Page) throws -> Data {
        try withJSON(page) { request in
            let buffer = rustga_image(sourceID, request)
            defer { rustga_buffer_free(buffer) }
            if let error = buffer.error {
                throw CoreError.message(String(cString: error))
            }
            guard let bytes = buffer.data else {
                throw CoreError.message("the core returned no image")
            }
            return Data(bytes: bytes, count: buffer.len)
        }
    }

    /// Starts a background download in the core and returns its job id.
    /// Poll `downloadStatus` until it reports `running == false`.
    static func startDownload(sourceID: UInt64, manga: Manga, chapters: [Chapter]) throws -> UInt64 {
        let mangaJSON = try encodeJSON(manga)
        let chaptersJSON = try encodeJSON(chapters)
        return try mangaJSON.withCString { mangaPointer in
            try chaptersJSON.withCString { chaptersJSONPointer in
                try decode(
                    rustga_download_start_json(sourceID, mangaPointer, chaptersJSONPointer)
                )
            }
        }
    }

    static func downloadStatus(job: UInt64) throws -> DownloadStatus {
        try decode(rustga_download_status_json(job))
    }

    static func cancelDownload(job: UInt64) {
        rustga_download_cancel(job)
    }

    static func releaseDownload(job: UInt64) {
        rustga_download_release(job)
    }

    /// Blocking disk read; call from a background task.
    static func downloads(sourceID: UInt64) throws -> [DownloadedManga] {
        try decode(rustga_downloads_json(sourceID))
    }

    private static func decode<T: Decodable>(_ pointer: UnsafeMutablePointer<CChar>?) throws -> T {
        guard let pointer else { throw CoreError.message("the core returned nothing") }
        defer { rustga_string_free(pointer) }
        let reply = try JSONDecoder().decode(Reply<T>.self, from: Data(String(cString: pointer).utf8))
        guard reply.ok, let data = reply.data else {
            throw CoreError.message(reply.error ?? "the core reported an unknown error")
        }
        return data
    }

    private static func withJSON<T>(
        _ value: some Encodable,
        _ body: (UnsafePointer<CChar>) throws -> T
    ) throws -> T {
        try encodeJSON(value).withCString { try body($0) }
    }

    private static func encodeJSON(_ value: some Encodable) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CoreError.message("could not encode the request")
        }
        return json
    }
}
