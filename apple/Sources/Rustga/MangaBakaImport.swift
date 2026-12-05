import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - Report

/// One thing an import could not decide on its own, kept so it can be shown
/// and retried instead of being silently skipped.
struct BakaIssue: Codable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case unmatched, ambiguous, conflict, chaptersUnavailable, progressBeyond
        case noNumberedChapters, merged, sourceFailed, deferred, libraryUnreadable

        var label: String {
            switch self {
            case .unmatched: return "Not found in your sources"
            case .ambiguous: return "Several possible matches"
            case .conflict: return "Linked to a different MangaBaka series"
            case .chaptersUnavailable: return "Chapter list could not be read"
            case .progressBeyond: return "MangaBaka is ahead of the source's chapters"
            case .noNumberedChapters: return "No numbered chapters to mark"
            case .merged: return "Merged into another MangaBaka series"
            case .sourceFailed: return "A source request failed"
            case .deferred: return "Postponed to a later run"
            case .libraryUnreadable: return "Your MangaBaka library could not be read"
            }
        }
    }

    let kind: Kind
    let bakaID: Int
    let title: String
    var detail: String
    var candidates: [String] = []

    var id: String { "\(kind.rawValue)-\(bakaID)" }
}

/// What happened to one MangaBaka series in one run.
struct BakaOutcome: Codable, Identifiable {
    enum Action: String, Codable {
        case imported, updated, unchanged, skippedNovel, skippedMerged
        case unmatched, ambiguous, conflict, failed
    }

    let bakaID: Int
    let title: String
    var localTitle: String?
    var action: Action
    var chaptersMarked: Int = 0
    var chaptersAlreadyRead: Int = 0
    var unnumberedSkipped: Int = 0
    var detail: String?
    /// The series' page on MangaBaka, when the record named one.
    var siteURL: String? = nil

    var id: Int { bakaID }
}

struct IssueGroup: Identifiable {
    let kind: BakaIssue.Kind
    let issues: [BakaIssue]

    var id: String { kind.rawValue }
}

/// Everything one import run did, and everything it could not do.
struct MangaBakaImportReport: Codable {
    var startedAt: Date
    var finishedAt: Date?
    var mode: String
    var preview: Bool
    var cancelled = false
    var cursorState = ""
    var backupFolder: String?
    var notes: [String] = []
    var outcomes: [BakaOutcome] = []
    var issues: [BakaIssue] = []

    var checked: Int { outcomes.count }
    var imported: Int { count(.imported) }
    var updated: Int { count(.updated) }
    var upToDate: Int { count(.unchanged) }
    var skipped: Int { count(.skippedNovel) + count(.skippedMerged) }
    var chaptersMarked: Int { outcomes.reduce(0) { $0 + $1.chaptersMarked } }
    var chaptersAlreadyRead: Int { outcomes.reduce(0) { $0 + $1.chaptersAlreadyRead } }

    var groups: [IssueGroup] {
        BakaIssue.Kind.allCases.compactMap { kind in
            let rows = issues.filter { $0.kind == kind }
            return rows.isEmpty ? nil : IssueGroup(kind: kind, issues: rows)
        }
    }

    private func count(_ action: BakaOutcome.Action) -> Int {
        outcomes.filter { $0.action == action }.count
    }

    var headline: String {
        var parts = [preview ? "Preview" : "Import"]
        parts.append(preview ? "\(imported) to add" : "\(imported) added")
        parts.append("\(updated) updated")
        parts.append("\(chaptersMarked) chapters marked read")
        if !issues.isEmpty { parts.append("\(issues.count) issues") }
        return parts.joined(separator: " · ")
    }

    /// The report as plain text, for Copy Report.
    var text: String {
        var lines: [String] = []
        lines.append("MangaBaka import \(preview ? "(preview, nothing was changed)" : "")")
        lines.append("Started \(startedAt.formatted(date: .abbreviated, time: .shortened))")
        lines.append("Mode: \(mode). \(cursorState)")
        if let backupFolder { lines.append("Backup: \(backupFolder)") }
        lines.append(preview
            ? "Checked \(checked), would add \(imported), would update \(updated), already up to date \(upToDate), skipped \(skipped)."
            : "Checked \(checked), added \(imported), updated \(updated), already up to date \(upToDate), skipped \(skipped).")
        lines.append("Chapters marked read this run: \(chaptersMarked); already read: \(chaptersAlreadyRead).")
        if cancelled { lines.append("The run was stopped and can be resumed by running it again.") }
        for note in notes { lines.append("Note: \(note)") }
        if !issues.isEmpty {
            lines.append("")
            lines.append("Issues")
            for group in groups {
                lines.append("\(group.kind.label) (\(group.issues.count))")
                for issue in group.issues {
                    var line = "  • \(issue.title) — \(issue.detail)"
                    if !issue.candidates.isEmpty { line += " [\(issue.candidates.joined(separator: "; "))]" }
                    lines.append(line)
                }
            }
        }
        lines.append("")
        lines.append("Series")
        for outcome in outcomes {
            var line = "  \(outcome.title): \(outcome.action.rawValue)"
            if let local = outcome.localTitle { line += " → \(local)" }
            if outcome.chaptersMarked > 0 { line += ", \(outcome.chaptersMarked) newly read" }
            if let detail = outcome.detail { line += " (\(detail))" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Stored state

private struct BakaImportState: Codable {
    var version = 1
    var account: String?
    var cursor: String?
    /// Where the next run starts retrying the series this one could not place.
    var retryRotation: Int?
    var lastAutomaticRun: Date?
    var report: MangaBakaImportReport?
}

/// The Settings toggle for the launch-time import. An automatic run writes to
/// the library, so the importer reads the toggle itself rather than trusting
/// that only the UI honours it. Absent means on, matching the toggle's default.
enum BakaAutoImport {
    static let key = "mangaBakaAutoImport"

    static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: key) as? Bool) ?? true
    }
}

enum BakaRunMode: String {
    case automatic, manual, preview
}

// MARK: - Matching types

private struct LocalSeries {
    let key: String
    let sourceID: UInt64
    let manga: Manga

    var titles: [String] { [manga.title] + manga.altTitles }
    var normalizedTitles: Set<String> {
        Set(titles.map(MangaBaka.normalized).filter { !$0.isEmpty })
    }
}

/// Every series the reader has, indexed for matching without guessing: a title
/// two series share is left out rather than resolved arbitrarily.
private struct LocalIndex {
    private var byKey: [String: LocalSeries] = [:]
    private var byTitle: [String: String] = [:]
    private var byLink: [Int: String] = [:]
    private var links: [String: Int] = [:]

    init(rows: [LibraryStore.SeriesRow], links: [String: Int]) {
        var ambiguous: Set<String> = []
        for row in rows {
            let local = LocalSeries(key: row.series, sourceID: row.sourceID, manga: row.manga)
            byKey[row.series] = local
            for name in local.normalizedTitles {
                if let existing = byTitle[name], existing != row.series { ambiguous.insert(name) }
                byTitle[name] = row.series
            }
        }
        for name in ambiguous { byTitle[name] = nil }
        for (key, id) in links where byKey[key] != nil {
            self.links[key] = id
            if byLink[id] == nil { byLink[id] = key }
        }
    }

    enum Match {
        case linked(LocalSeries)
        case titled(LocalSeries)
        case conflict(Int, LocalSeries)
        case none
    }

    func match(_ row: MangaBakaLibraryRow) -> Match {
        if let key = byLink[row.id], let local = byKey[key] { return .linked(local) }
        for name in [row.title] + row.altTitles {
            let key = MangaBaka.normalized(name)
            guard !key.isEmpty, let localKey = byTitle[key], let local = byKey[localKey] else { continue }
            if let existing = links[localKey], existing != row.id { return .conflict(existing, local) }
            return .titled(local)
        }
        return .none
    }

    func linkedID(for key: String) -> Int? { links[key] }

    mutating func setLink(_ id: Int, for key: String) {
        links[key] = id
        if byLink[id] == nil { byLink[id] = key }
    }

    /// A series just added by this run, so later entries can match it.
    mutating func add(_ local: LocalSeries, link: Int) {
        byKey[local.key] = local
        setLink(link, for: local.key)
        for name in local.normalizedTitles where byTitle[name] == nil {
            byTitle[name] = local.key
        }
    }
}

/// A MangaBaka series as the matcher needs it, from its full record when that
/// can be read: links name the sites a series is readable on, and authors and
/// the publication year tell two same-named series apart.
private struct BakaRemote {
    let id: Int
    let title: String
    let titles: [BakaTitle]
    let authors: [String]
    let year: Int?
    let links: [BakaLink]
    let progress: Double?
    let canonicalURL: String?

    var wanted: Set<String> {
        var names = Set(([title] + titles.map(\.title)).map(MangaBaka.normalized).filter { !$0.isEmpty })
        if names.isEmpty { names.insert(MangaBaka.normalized(title)) }
        return names
    }
}

/// The chapters a MangaBaka progress number covers. Pure, so the rule that
/// marks chapters read can be tested without a network, a source or a library.
enum BakaMapping {
    struct Plan {
        var keys: Set<String> = []
        var furthest: Chapter?
        /// Chapters the source lists without a number, which cannot be matched
        /// to a progress number and are therefore never marked.
        var unnumbered: Int = 0
        /// Set when MangaBaka is past the highest chapter the source lists.
        var beyondHighest: Double?
    }

    static func plan(chapters: [Chapter], progress: Double?) -> Plan {
        var plan = Plan()
        plan.unnumbered = chapters.filter { $0.number == nil }.count
        guard let progress, progress > 0, !chapters.isEmpty else { return plan }
        let numbered = chapters.filter { $0.number != nil }
        let covered = numbered.filter { chapter in
            guard let number = chapter.number else { return false }
            return Double(number) <= progress + 0.0001
        }
        plan.keys = Set(covered.map(\.readingKey))
        plan.furthest = covered.max { ($0.number ?? 0) < ($1.number ?? 0) }
        if let highest = numbered.compactMap(\.number).max(),
           progress > Double(highest) + 0.0001 {
            plan.beyondHighest = Double(highest)
        }
        return plan
    }
}

/// One scored search hit, in the form the decision rule works on.
struct BakaScored: Equatable {
    let title: String
    let sourceName: String
    let url: String
    let score: Int
}

enum BakaPick: Equatable {
    case winner(BakaScored)
    case ambiguous([String])
    case none
}

/// Deciding between search hits. A guess is never written: a second hit close
/// to the best one turns the result into a question, unless exactly one of the
/// close hits is confirmed by author or year.
enum BakaMatching {
    static let threshold = 85

    static func pick(_ scored: [BakaScored], agreed: Set<String>) -> BakaPick {
        guard let top = scored.max(by: { $0.score < $1.score }),
              top.score >= threshold else { return .none }
        let rivals = scored.filter {
            $0.url != top.url && $0.score >= threshold && $0.score > top.score - 10
        }
        guard !rivals.isEmpty else { return .winner(top) }

        var strong: [BakaScored] = agreed.contains(top.url) ? [top] : []
        for rival in rivals where agreed.contains(rival.url) { strong.append(rival) }
        if strong.count == 1, let only = strong.first { return .winner(only) }
        let names = ([top] + rivals).prefix(3).map { "\($0.title) · \($0.sourceName)" }
        return .ambiguous(Array(names))
    }

    /// Whether any of `titles` is one of `wanted`. A title that differs only in
    /// where a romanized name was split is the same title: MangaBaka writes
    /// "Sagaksagak Romance" where a source writes "Sagak Sagak Romance", and
    /// comparing the words as written calls those different series.
    static func titleAgrees(_ titles: [String], wanted: Set<String>) -> Bool {
        titles.contains { title in wanted.contains { sameTitle(title, $0) } }
    }

    static func sameTitle(_ lhs: String, _ rhs: String) -> Bool {
        let a = MangaBaka.normalized(lhs)
        let b = MangaBaka.normalized(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        return a.replacingOccurrences(of: " ", with: "")
            == b.replacingOccurrences(of: " ", with: "")
    }

    /// How many title words two names share, for naming near misses in the
    /// report. Capped well below `threshold`, so a weak hit can only ever be a
    /// suggestion and is never imported.
    static func nearMiss(_ names: [String], _ wanted: Set<String>) -> Int {
        var best = 0
        for name in names {
            let words = Set(MangaBaka.normalized(name).split(separator: " ")
                .map(String.init).filter { $0.count > 2 })
            guard !words.isEmpty else { continue }
            for target in wanted {
                let other = Set(MangaBaka.normalized(target).split(separator: " ")
                    .map(String.init).filter { $0.count > 2 })
                guard !other.isEmpty else { continue }
                let shared = words.intersection(other).count
                guard shared > 0 else { continue }
                let share = Double(shared) / Double(max(words.count, other.count))
                best = max(best, Int((share * 70).rounded()))
            }
        }
        return min(best, capped)
    }

    /// The highest a near miss can score, still far from `threshold`.
    static let capped = 70
}

/// Whether a hand-picked series may take a MangaBaka link. Neither side may
/// already point somewhere else, so a pick can never silently move a link that
/// is already carrying the reader's progress.
enum BakaLinkCheck: Equatable {
    case ok
    case seriesLinkedTo(Int)
    case bakaLinkedTo(String)

    static func check(links: [String: Int], key: String, bakaID: Int) -> BakaLinkCheck {
        if let other = links[key], other != bakaID { return .seriesLinkedTo(other) }
        if let owner = links.first(where: { $0.value == bakaID })?.key, owner != key {
            return .bakaLinkedTo(owner)
        }
        return .ok
    }
}

/// Where a series might be in a shipped source, with the score it earned.
private struct Candidate {
    let sourceID: UInt64
    let manga: Manga
    let score: Int
}

private struct Budget {
    var newSeries: Int
    var searches: Int

    var exhausted: Bool { newSeries <= 0 || searches <= 0 }
}

private enum SearchResult {
    case found(sourceID: UInt64, manga: Manga)
    case ambiguous([String])
    case conflict(Int)
    /// Nothing confident was found; the strings are the near misses, if any.
    case none([String])
    case deferred
    case failed(String)
}

/// Copying the library files aside before a run writes to them. Pure file
/// work, so the backup can be tested without a network or a MangaBaka account.
enum BakaBackup {
    @discardableResult
    static func copy(files: [URL], into folder: URL, stamp: String) -> Bool {
        let target = folder.appendingPathComponent(stamp, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            var copied = 0
            for file in files {
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let destination = target.appendingPathComponent(file.lastPathComponent)
                try FileManager.default.copyItem(at: file, to: destination)
                copied += 1
            }
            return copied > 0
        } catch {
            return false
        }
    }
}

/// A recorded remote side for the import: what MangaBaka's read endpoints
/// would answer, and the source answers a run needs to mark or add chapters.
/// Loaded only when `RUSTGA_BAKA_FIXTURE` names a file, so an ordinary launch
/// never looks at it and takes exactly the same path as before.
struct BakaFixture: Decodable {
    struct Row: Decodable {
        let id: Int
        let title: String
        let titles: [BakaTitle]
        let type: String?
        let progress: Double?
        let state: String?
        let canonicalURL: String?

        enum CodingKeys: String, CodingKey {
            case id, title, titles, type, progress, state
            case canonicalURL = "canonical_url"
        }

        var libraryRow: MangaBakaLibraryRow {
            MangaBakaLibraryRow(id: id, title: title, titles: titles, type: type,
                                progress: progress, state: state, canonicalURL: canonicalURL)
        }
    }

    struct ChapterList: Decodable {
        let manga: String
        let chapters: [Chapter]
    }

    struct SearchAnswer: Decodable {
        let query: String
        let results: [Manga]
    }

    struct DetailAnswer: Decodable {
        let url: String
        let manga: Manga
    }

    let account: String
    var links: [String: Int] = [:]
    let library: [Row]
    var series: [String: BakaSeries] = [:]
    var chapters: [ChapterList] = []
    var search: [SearchAnswer] = []
    var details: [DetailAnswer] = []

    enum CodingKeys: String, CodingKey {
        case account, links, library, series, chapters, search, details
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        account = try container.decode(String.self, forKey: .account)
        library = try container.decode([Row].self, forKey: .library)
        links = try container.decodeIfPresent([String: Int].self, forKey: .links) ?? [:]
        series = try container.decodeIfPresent([String: BakaSeries].self, forKey: .series) ?? [:]
        chapters = try container.decodeIfPresent([ChapterList].self, forKey: .chapters) ?? []
        search = try container.decodeIfPresent([SearchAnswer].self, forKey: .search) ?? []
        details = try container.decodeIfPresent([DetailAnswer].self, forKey: .details) ?? []
    }

    /// The fixture named by the environment, if any, read once per launch.
    static let active: BakaFixture? = {
        guard let path = ProcessInfo.processInfo.environment["RUSTGA_BAKA_FIXTURE"],
              !path.isEmpty,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(BakaFixture.self, from: data)
    }()

    func fullSeries(_ id: Int) -> BakaSeries? { series[String(id)] }

    func chapters(for manga: Manga) -> [Chapter]? {
        chapters.first { $0.manga == manga.id }?.chapters
    }

    func searchResults(_ query: String) -> [Manga]? {
        let wanted = MangaBaka.normalized(query)
        return search.first { MangaBaka.normalized($0.query) == wanted }?.results
    }

    func details(for url: String) -> Manga? {
        details.first { $0.url == url }?.manga
    }
}

/// The importer's only door to MangaBaka. It has read methods and nothing
/// else, so an import can never change the reader's MangaBaka account. A
/// fixture, when one is loaded, stands in for the network.
private struct BakaReader {
    let tracking: TrackingStore

    func library() async -> [MangaBakaLibraryRow]? {
        if let fixture = BakaFixture.active { return fixture.library.map(\.libraryRow) }
        return await tracking.mangaBakaLibraryRows()
    }

    func changes(cursor: String?) async -> BakaChangesPage? {
        if BakaFixture.active != nil {
            return BakaChangesPage(data: [], pagination: BakaChangesPage.Pagination(cursor: "fixture-cursor",
                                                                                    more: false))
        }
        return await tracking.mangaBakaChangesPage(cursor: cursor)
    }

    func fullSeries(_ id: Int) async -> BakaSeries? {
        if let fixture = BakaFixture.active { return fixture.fullSeries(id) }
        return try? await MangaBaka.fullSeries(id)
    }
}

// MARK: - Importer

/// Imports the reader's MangaBaka library into the local one without ever
/// removing anything: series are added, links are written, and chapters up to
/// the recorded progress are marked read. It only ever reads MangaBaka; the
/// upload direction lives in `MangaBakaSync`.
@MainActor
final class MangaBakaImporter: ObservableObject {
    static let shared = MangaBakaImporter()

    private(set) var tracking: TrackingStore?
    private(set) var libraryStore: LibraryStore?
    private(set) var sources: [SourceRow] = []

    @Published private(set) var busy = false
    @Published private(set) var status: String?
    @Published private(set) var report: MangaBakaImportReport?
    @Published private(set) var lastAutomaticRun: Date?
    /// A series opened for the reader to place by hand, and why the last pick
    /// could not be linked.
    @Published private(set) var matching: BakaMatchRequest?
    @Published private(set) var matchMessage: String?

    private var work: Task<Void, Never>?
    private var state = BakaImportState()
    private var loaded = false
    /// Called after a run finishes, so a diagnostic launch can record the
    /// report without the UI.
    var completion: ((MangaBakaImportReport) -> Void)?

    /// The default check interval, so opening the app repeatedly does not
    /// spend the source search budget on the same misses.
    static let automaticInterval: TimeInterval = 30 * 60

    private var folder: URL { RustgaFiles.directory }

    private var stateFile: URL { folder.appendingPathComponent("mangabaka-import.json") }
    private var backupsFolder: URL { folder.appendingPathComponent("backups", isDirectory: true) }

    func configure(tracking: TrackingStore, libraryStore: LibraryStore, sources: [SourceRow]) {
        self.tracking = tracking
        self.libraryStore = libraryStore
        if !sources.isEmpty { self.sources = sources }
        loadStateIfNeeded()
    }

    func cancel() {
        work?.cancel()
        status = "Stopping…"
    }

    /// Runs on launch and foreground, at most once per `automaticInterval`, and
    /// only when automatic import is switched on and there is something worth
    /// checking.
    func autoImportIfDue(preferredSource: UInt64) {
        guard !busy, BakaAutoImport.enabled(), let tracking,
              tracking.isMangaBakaConnected, !sources.isEmpty else { return }
        if let last = lastAutomaticRun,
           Date().timeIntervalSince(last) < Self.automaticInterval { return }
        run(mode: .automatic, preferredSource: preferredSource)
    }

    func run(mode: BakaRunMode, preferredSource: UInt64) {
        guard !busy, tracking != nil, libraryStore != nil else { return }
        busy = true
        status = mode == .preview ? "Previewing…" : "Starting…"
        work = Task { [weak self] in
            guard let self else { return }
            let result = await self.perform(mode: mode, preferredSource: preferredSource,
                                            only: nil, widened: false)
            self.finish(result)
        }
    }

    /// Re-runs one series that could not be matched, with wider queries: every
    /// known title, the author, and the full MangaBaka record for its links.
    func retry(bakaID: Int, preferredSource: UInt64) {
        guard !busy, tracking != nil, libraryStore != nil else { return }
        busy = true
        status = "Searching again…"
        work = Task { [weak self] in
            guard let self else { return }
            let result = await self.perform(mode: .manual, preferredSource: preferredSource,
                                            only: [bakaID], widened: true)
            self.finish(result)
        }
    }

    // MARK: Picking by hand

    /// Opens the picker for a series the import could not place, so the reader
    /// can find it under any name they know instead of waiting for a match.
    func beginMatch(_ issue: BakaIssue) {
        matchMessage = nil
        matching = BakaMatchRequest(bakaID: issue.bakaID, title: issue.title)
        Task { [weak self] in
            guard let self else { return }
            let rows: [MangaBakaLibraryRow]?
            if let fixture = BakaFixture.active {
                rows = fixture.library.map(\.libraryRow)
            } else {
                rows = await self.tracking?.mangaBakaLibraryRows()
            }
            guard let row = rows?.first(where: { $0.id == issue.bakaID }),
                  self.matching?.bakaID == row.id else { return }
            self.matching = BakaMatchRequest(bakaID: row.id, title: row.title,
                                             altTitles: row.altTitles, progress: row.progress,
                                             siteURL: row.canonicalURL)
        }
    }

    func cancelMatch() {
        matching = nil
        matchMessage = nil
    }

    /// Links a series the reader picked by hand. The link is written only when
    /// neither side is already linked to something else, and chapters are
    /// merged as a union, so nothing read here is ever lost.
    func resolveMatch(_ request: BakaMatchRequest, sourceID: UInt64, manga: Manga) async {
        guard let tracking, let libraryStore else { return }
        matchMessage = nil
        let detailed = await details(sourceID, manga) ?? manga
        let key = "\(sourceID):\(detailed.id)"
        let rows = libraryStore.rows()
        let links = BakaFixture.active?.links
            ?? tracking.mangaBakaLinks(for: rows.map(\.series))
        switch BakaLinkCheck.check(links: links, key: key, bakaID: request.bakaID) {
        case .ok:
            break
        case .seriesLinkedTo(let other):
            matchMessage = "\(detailed.title) is already linked to MangaBaka series \(other). Pick another series or clear that link first; nothing was changed."
            return
        case .bakaLinkedTo(let owner):
            let name = rows.first { $0.series == owner }?.manga.title ?? "another series"
            matchMessage = "\(request.title) is already linked to \(name). Nothing was changed."
            return
        }

        let list = await chapters(for: LocalSeries(key: key, sourceID: sourceID, manga: detailed))
        let plan = BakaMapping.plan(chapters: list, progress: request.progress)
        let already = libraryStore.entry(sourceID: sourceID, manga: detailed)?.completedChapters ?? []
        let newly = plan.keys.subtracting(already)
        let saved = libraryStore.isSaved(sourceID: sourceID, manga: detailed)

        if let furthest = plan.furthest, !plan.keys.isEmpty {
            libraryStore.mergeRead(sourceID: sourceID, manga: detailed,
                                   chapter: furthest, chapterKeys: plan.keys)
        }
        if !saved { libraryStore.toggleBookmark(sourceID: sourceID, manga: detailed) }
        if BakaFixture.active == nil {
            tracking.saveMangaBakaLink(request.bakaID, title: request.title, series: key)
        }
        libraryStore.flush()

        var detail = "Picked by hand"
        if let progress = request.progress, progress > 0, plan.furthest == nil {
            detail += "; MangaBaka is at chapter \(progress) but this source has no numbered chapters that far"
        }
        if plan.unnumbered > 0 { detail += "; \(plan.unnumbered) unnumbered chapters skipped" }
        if list.isEmpty { detail += "; no chapter list could be read, so nothing was marked" }
        let outcome = BakaOutcome(bakaID: request.bakaID, title: request.title,
                                  localTitle: detailed.title,
                                  action: saved ? (newly.isEmpty ? .unchanged : .updated) : .imported,
                                  chaptersMarked: newly.count,
                                  chaptersAlreadyRead: plan.keys.intersection(already).count,
                                  unnumberedSkipped: plan.unnumbered, detail: detail,
                                  siteURL: request.siteURL)

        if var report {
            report.issues.removeAll { issue in
                issue.bakaID == request.bakaID
                    && [.unmatched, .ambiguous, .sourceFailed].contains(issue.kind)
            }
            report.outcomes.removeAll { $0.bakaID == request.bakaID }
            report.outcomes.insert(outcome, at: 0)
            self.report = report
            state.report = report
            saveState()
        }
        matching = nil
    }

    private func finish(_ result: MangaBakaImportReport) {
        report = result
        lastAutomaticRun = state.lastAutomaticRun
        state.report = result
        saveState()
        status = nil
        busy = false
        work = nil
        completion?(result)
    }

    // MARK: Run

    private func perform(mode: BakaRunMode, preferredSource: UInt64, only: Set<Int>?,
                         widened: Bool) async -> MangaBakaImportReport {
        var report = MangaBakaImportReport(startedAt: Date(), mode: mode.rawValue,
                                           preview: mode == .preview)
        guard let tracking, let libraryStore else {
            report.notes.append("The app was still starting; nothing was read.")
            report.finishedAt = Date()
            return report
        }
        let fixture = BakaFixture.active
        let account = fixture?.account ?? (tracking.isMangaBakaConnected ? tracking.mangaBakaAccountID : nil)
        guard let account else {
            report.notes.append("Sign in to MangaBaka first.")
            report.issues.append(BakaIssue(kind: .libraryUnreadable, bakaID: 0,
                                           title: "MangaBaka", detail: "No account is connected."))
            report.finishedAt = Date()
            return report
        }
        if let previous = state.account, previous != account {
            state.cursor = nil
            report.notes.append("A different MangaBaka account is signed in, so the import ledger started fresh. Nothing local was removed.")
        }
        state.account = account
        let reader = BakaReader(tracking: tracking)

        // Series the last run could not place are retried on every run, even a
        // run that finds no changes: an import that quietly stops trying is how
        // a series in MangaBaka stays missing from the library for good.
        let unresolved = BakaRetry.unresolved(in: state.report)

        // An automatic run first asks whether anything changed; an unchanged
        // library costs one request instead of a full read.
        var changed: Set<Int>?
        var nextCursor = state.cursor
        if mode == .automatic, only == nil, let cursor = state.cursor {
            status = "Checking MangaBaka for changes…"
            if let feed = await readChanges(reader: reader, from: cursor, report: &report) {
                changed = feed.ids
                nextCursor = feed.cursor ?? cursor
                if feed.ids.isEmpty, unresolved.isEmpty {
                    report.cursorState = "No changes since the last visit"
                    report.finishedAt = Date()
                    state.lastAutomaticRun = Date()
                    return report
                }
            } else {
                report.notes.append("The change feed could not be read, so the whole library was checked instead.")
                state.cursor = nil
                nextCursor = nil
            }
        }

        status = "Reading your MangaBaka library…"
        guard let rows = await reader.library() else {
            report.notes.append("Could not read your MangaBaka library. Check your connection and try again.")
            report.issues.append(BakaIssue(kind: .libraryUnreadable, bakaID: 0,
                                           title: "MangaBaka", detail: "The library request failed."))
            report.finishedAt = Date()
            return report
        }
        if rows.isEmpty {
            report.notes.append("Your MangaBaka library is empty.")
            report.cursorState = "Empty library"
            report.finishedAt = Date()
            return report
        }

        // A cursor for the next automatic run; preview leaves it untouched.
        if mode != .preview, only == nil, state.cursor == nil {
            nextCursor = await bootstrapCursor(reader: reader) ?? nextCursor
            report.notes.append(nextCursor == nil
                ? "Could not store a change cursor, so later runs will read the whole library."
                : "Stored a change cursor; later runs will ask only for changes.")
        }
        report.cursorState = mode == .preview
            ? "Preview, cursor unchanged"
            : (state.cursor == nil ? "Full check" : (changed == nil ? "Full check" : "Changes only"))

        var targets = rows
        if let only {
            targets = rows.filter { only.contains($0.id) }
        } else if let changed {
            targets = rows.filter { changed.contains($0.id) }
        }
        // Retries start where the last run stopped, a few at a time, so a long
        // backlog cannot leave the rows at the end of it unsearched forever.
        var retries: Set<Int> = []
        if mode != .preview, only == nil, !unresolved.isEmpty {
            let known = Set(targets.map(\.id))
            let open = unresolved.filter { !known.contains($0) }
            let (ids, next) = BakaRetry.take(open, from: state.retryRotation ?? 0, limit: 6)
            state.retryRotation = next
            for id in ids {
                guard let row = rows.first(where: { $0.id == id }) else { continue }
                targets.append(row)
                retries.insert(id)
            }
        }

        if mode != .preview, report.backupFolder == nil {
            report.backupFolder = backupLibrary(libraryStore)
        }

        let localRows = libraryStore.rows()
        var index = LocalIndex(rows: localRows,
                               links: fixture?.links ?? tracking.mangaBakaLinks(for: localRows.map(\.series)))
        var chapterCache: [String: [Chapter]] = [:]
        var budget = Budget(newSeries: 12, searches: 40)

        for (offset, row) in targets.enumerated() {
            if Task.isCancelled {
                report.cancelled = true
                report.notes.append("Stopped after \(offset) of \(targets.count) series. Running again continues.")
                break
            }
            status = "\(row.title) · \(offset + 1) of \(targets.count)"

            if row.type == "novel" {
                report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                   action: .skippedNovel,
                                                   detail: "Novels cannot be read in Rustga"))
                continue
            }
            if row.state == "merged" {
                report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                   action: .skippedMerged,
                                                   detail: "MangaBaka folded this into another series; the local copy and link were left alone"))
                report.issues.append(BakaIssue(kind: .merged, bakaID: row.id, title: row.title,
                                               detail: "MangaBaka merged this series into another one. Nothing local was changed."))
                continue
            }

            switch index.match(row) {
            case .conflict(let other, let local):
                report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title, action: .conflict,
                                                   detail: "The local series is linked to MangaBaka series \(other)"))
                report.issues.append(BakaIssue(kind: .conflict, bakaID: row.id, title: row.title,
                                               detail: "This local series is already linked to MangaBaka series \(other). Nothing was changed.",
                                               candidates: ["\(local.manga.title) · \(sourceName(local.sourceID))"]))

            case .linked(let local), .titled(let local):
                if index.linkedID(for: local.key) == nil, mode != .preview {
                    if fixture == nil {
                        tracking.saveMangaBakaLink(row.id, title: row.title, series: local.key)
                    }
                    index.setLink(row.id, for: local.key)
                }
                let result = await mark(row: row, local: local, cache: &chapterCache,
                                        mode: mode, libraryStore: libraryStore)
                report.outcomes.append(result.outcome)
                report.issues.append(contentsOf: result.issues)

            case .none:
                if budget.exhausted {
                    let deferred = Self.deferred(row)
                    report.outcomes.append(deferred.outcome)
                    report.issues.append(deferred.issue)
                    continue
                }
                status = "Searching for \(row.title) · \(offset + 1) of \(targets.count)"
                let remote = await lookup(reader: reader, row: row)
                // A retried row asks by every name and the author at once, so
                // the first search is also the widest one.
                switch await findInSources(remote, preferredSource: preferredSource,
                                           widened: widened || retries.contains(row.id),
                                           budget: &budget) {
                case .found(let sourceID, let manga):
                    let result = await add(sourceID: sourceID, manga: manga, remote: remote,
                                           mode: mode, cache: &chapterCache, index: &index,
                                           libraryStore: libraryStore, tracking: tracking)
                    budget.newSeries -= 1
                    report.outcomes.append(result.outcome)
                    report.issues.append(contentsOf: result.issues)

                case .ambiguous(let names):
                    report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                       action: .ambiguous,
                                                       detail: "Several possible matches; nothing was added"))
                    report.issues.append(BakaIssue(kind: .ambiguous, bakaID: row.id, title: row.title,
                                                   detail: "More than one source series could be this one. Nothing was added.",
                                                   candidates: names))

                case .conflict(let other):
                    report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                       action: .conflict,
                                                       detail: "The best match is linked to MangaBaka series \(other)"))
                    report.issues.append(BakaIssue(kind: .conflict, bakaID: row.id, title: row.title,
                                                   detail: "The best match is already linked to MangaBaka series \(other). Nothing was changed."))

                case .deferred:
                    let deferred = Self.deferred(row)
                    report.outcomes.append(deferred.outcome)
                    report.issues.append(deferred.issue)

                case .failed(let text):
                    report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                       action: .failed, detail: text))
                    report.issues.append(BakaIssue(kind: .sourceFailed, bakaID: row.id,
                                                   title: row.title, detail: text))

                case .none(let candidates):
                    report.outcomes.append(BakaOutcome(bakaID: row.id, title: row.title,
                                                       action: .unmatched,
                                                       detail: "No confident match in any source"))
                    report.issues.append(BakaIssue(kind: .unmatched, bakaID: row.id, title: row.title,
                                                   detail: "No source has a title that matches well enough to add it safely. It is retried on later runs, or you can pick it by hand.",
                                                   candidates: candidates))
                }
            }
        }

        if mode != .preview {
            libraryStore.flush()
            // A stopped run keeps its old cursor, so the series it never
            // reached are still in the next run's change set.
            if !report.cancelled { state.cursor = nextCursor }
            if mode == .automatic { state.lastAutomaticRun = Date() }
        }
        report.finishedAt = Date()
        return report
    }

    /// A row left for the next run because this run's search budget is used.
    private static func deferred(_ row: MangaBakaLibraryRow)
        -> (outcome: BakaOutcome, issue: BakaIssue) {
        (BakaOutcome(bakaID: row.id, title: row.title, action: .unmatched,
                     detail: "Deferred: this run's search budget is used"),
         BakaIssue(kind: .deferred, bakaID: row.id, title: row.title,
                   detail: "Postponed to a later run; nothing was changed."))
    }

    // MARK: Marking

    private func mark(row: MangaBakaLibraryRow, local: LocalSeries,
                      cache: inout [String: [Chapter]], mode: BakaRunMode,
                      libraryStore: LibraryStore) async -> (outcome: BakaOutcome, issues: [BakaIssue]) {
        let list: [Chapter]
        if let cached = cache[local.key] {
            list = cached
        } else {
            list = await chapters(for: local)
            cache[local.key] = list
        }
        var issues: [BakaIssue] = []
        guard !list.isEmpty else {
            issues.append(BakaIssue(kind: .chaptersUnavailable, bakaID: row.id, title: row.title,
                                    detail: "\(local.manga.title) returned no chapters, so nothing was marked read."))
            return (BakaOutcome(bakaID: row.id, title: row.title, localTitle: local.manga.title,
                                action: .unchanged, detail: "No chapter list",
                                siteURL: row.canonicalURL), issues)
        }

        let plan = BakaMapping.plan(chapters: list, progress: row.progress)
        let unnumbered = plan.unnumbered
        guard let progress = row.progress, progress > 0 else {
            return (BakaOutcome(bakaID: row.id, title: row.title, localTitle: local.manga.title,
                                action: .unchanged, unnumberedSkipped: unnumbered,
                                detail: "No chapter progress recorded on MangaBaka",
                                siteURL: row.canonicalURL), issues)
        }

        guard let furthest = plan.furthest else {
            issues.append(BakaIssue(kind: .noNumberedChapters, bakaID: row.id, title: row.title,
                                    detail: "MangaBaka is at chapter \(progress), but \(local.manga.title) has no numbered chapters that far."))
            return (BakaOutcome(bakaID: row.id, title: row.title, localTitle: local.manga.title,
                                action: .unchanged, unnumberedSkipped: unnumbered,
                                detail: "No numbered chapters within progress",
                                siteURL: row.canonicalURL), issues)
        }

        let keys = plan.keys
        let existing = libraryStore.entry(sourceID: local.sourceID, manga: local.manga)?
            .completedChapters ?? []
        let newly = keys.subtracting(existing).count
        let already = keys.intersection(existing).count

        if let highest = plan.beyondHighest {
            issues.append(BakaIssue(kind: .progressBeyond, bakaID: row.id, title: row.title,
                                    detail: "MangaBaka is at chapter \(progress); \(local.manga.title) only lists up to \(highest). The chapters it does list were marked."))
        }

        if mode != .preview, newly > 0 {
            libraryStore.mergeRead(sourceID: local.sourceID, manga: local.manga,
                                   chapter: furthest, chapterKeys: keys)
        }

        var detail: String?
        if unnumbered > 0 { detail = "\(unnumbered) unnumbered chapters skipped" }
        if mode == .preview, newly > 0 {
            detail = [detail, "preview: nothing written"].compactMap { $0 }.joined(separator: "; ")
        }
        let outcome = BakaOutcome(bakaID: row.id, title: row.title, localTitle: local.manga.title,
                                  action: newly > 0 ? .updated : .unchanged,
                                  chaptersMarked: newly, chaptersAlreadyRead: already,
                                  unnumberedSkipped: unnumbered, detail: detail,
                                  siteURL: row.canonicalURL)
        return (outcome, issues)
    }

    // MARK: Adding

    private func add(sourceID: UInt64, manga: Manga, remote: BakaRemote, mode: BakaRunMode,
                     cache: inout [String: [Chapter]],                      index: inout LocalIndex,
                     libraryStore: LibraryStore,
                     tracking: TrackingStore) async -> (outcome: BakaOutcome, issues: [BakaIssue]) {
        let detailed = await details(sourceID, manga) ?? manga
        let key = "\(sourceID):\(detailed.id)"
        if let existing = index.linkedID(for: key), existing != remote.id {
            return (BakaOutcome(bakaID: remote.id, title: remote.title, localTitle: detailed.title,
                                action: .conflict,
                                detail: "This source series is linked to MangaBaka series \(existing)"),
                    [BakaIssue(kind: .conflict, bakaID: remote.id, title: remote.title,
                               detail: "\(detailed.title) is already linked to MangaBaka series \(existing). Nothing was added.")])
        }

        let local = LocalSeries(key: key, sourceID: sourceID, manga: detailed)
        let list = await chapters(for: local)
        cache[key] = list
        var issues: [BakaIssue] = []
        var marked = 0
        let plan = BakaMapping.plan(chapters: list, progress: remote.progress)
        let unnumbered = plan.unnumbered

        if let progress = remote.progress, progress > 0 {
            if let furthest = plan.furthest {
                marked = plan.keys.count
                if mode != .preview {
                    libraryStore.mergeRead(sourceID: sourceID, manga: detailed,
                                           chapter: furthest, chapterKeys: plan.keys)
                }
            } else {
                issues.append(BakaIssue(kind: .noNumberedChapters, bakaID: remote.id, title: remote.title,
                                        detail: "MangaBaka is at chapter \(progress), but this source lists no numbered chapters that far."))
            }
        }
        if list.isEmpty {
            issues.append(BakaIssue(kind: .chaptersUnavailable, bakaID: remote.id, title: remote.title,
                                    detail: "The source returned no chapters; the series was still added."))
        }

        if mode != .preview {
            if !libraryStore.isSaved(sourceID: sourceID, manga: detailed) {
                libraryStore.toggleBookmark(sourceID: sourceID, manga: detailed)
            }
            if BakaFixture.active == nil {
                tracking.saveMangaBakaLink(remote.id, title: remote.title, series: key)
            }
            index.add(local, link: remote.id)
        }

        let detail = mode == .preview ? "preview: would be added" : nil
        return (BakaOutcome(bakaID: remote.id, title: remote.title, localTitle: detailed.title,
                            action: .imported, chaptersMarked: marked,
                            unnumberedSkipped: unnumbered, detail: detail,
                            siteURL: remote.canonicalURL), issues)
    }

    // MARK: MangaBaka reads

    private func readChanges(reader: BakaReader, from cursor: String,
                             report: inout MangaBakaImportReport) async -> (ids: Set<Int>, cursor: String?)? {
        guard let first = await reader.changes(cursor: cursor) else { return nil }
        var ids: Set<Int> = []
        var next = first.pagination.cursor
        var more = first.pagination.more ?? false
        apply(first.data, to: &ids, report: &report)
        var pages = 0
        while more, pages < 20, let current = next,
              let page = await reader.changes(cursor: current) {
            pages += 1
            apply(page.data, to: &ids, report: &report)
            more = page.pagination.more ?? false
            next = page.pagination.cursor
        }
        return (ids, next)
    }

    private func apply(_ items: [BakaChange], to ids: inout Set<Int>,
                       report: inout MangaBakaImportReport) {
        for item in items where item.type == "entry" {
            guard let id = item.current.seriesID else { continue }
            ids.insert(id)
            if item.action == "delete" {
                report.notes.append("MangaBaka removed series \(id) from your library; the local copy was kept.")
            }
        }
    }

    /// Walks the change feed from the start once, so later runs can ask only
    /// for what changed. The feed is the documented place to get this cursor.
    private func bootstrapCursor(reader: BakaReader) async -> String? {
        var cursor: String? = nil
        var pages = 0
        while pages < 50 {
            guard let page = await reader.changes(cursor: cursor) else { return nil }
            pages += 1
            cursor = page.pagination.cursor
            if page.pagination.more != true { break }
        }
        return cursor
    }

    private func lookup(reader: BakaReader, row: MangaBakaLibraryRow) async -> BakaRemote {
        if let full = await reader.fullSeries(row.id) {
            return BakaRemote(id: row.id, title: row.title,
                              titles: full.titles,
                              authors: full.authors ?? [],
                              year: full.year,
                              links: full.links ?? [],
                              progress: row.progress,
                              canonicalURL: full.canonicalURL ?? row.canonicalURL)
        }
        return BakaRemote(id: row.id, title: row.title,
                          titles: row.titles,
                          authors: [], year: nil, links: [], progress: row.progress,
                          canonicalURL: row.canonicalURL)
    }

    // MARK: Searching

    private func findInSources(_ remote: BakaRemote, preferredSource: UInt64,
                               widened: Bool, budget: inout Budget) async -> SearchResult {
        guard !sources.isEmpty else { return .deferred }
        var ordered = sources.filter { !$0.browseOnly }
        if let preferred = ordered.first(where: { $0.id == preferredSource }) {
            ordered = [preferred] + ordered.filter { $0.id != preferred.id }
        }
        let wanted = remote.wanted
        guard !wanted.isEmpty else { return .none([]) }

        // The links MangaBaka already has: the most exact match there is.
        if let found = await linkedPage(remote, in: ordered, wanted: wanted) {
            return .found(sourceID: found.0, manga: found.1)
        }

        var candidates: [Candidate] = []
        var failure: String?
        for source in ordered {
            for query in queries(remote, source: source, widened: widened) {
                if Task.isCancelled { return .deferred }
                guard budget.searches > 0 else { return await decide(candidates, remote: remote) }
                budget.searches -= 1
                guard let results = await search(source.id, query) else {
                    failure = "\(source.name) did not answer the search for “\(query)”."
                    continue
                }
                for manga in results {
                    let score = self.score(manga, remote: remote, wanted: wanted)
                    if score > 0 {
                        candidates.append(Candidate(sourceID: source.id, manga: manga, score: score))
                    }
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
        let decided = await decide(candidates, remote: remote)
        if case .none = decided, let failure { return .failed(failure) }
        return decided
    }

    /// One confident winner, or nothing. The rule itself is `BakaMatching`;
    /// this only reads the details that can confirm a close call.
    private func decide(_ candidates: [Candidate], remote: BakaRemote) async -> SearchResult {
        let scored = candidates.map {
            BakaScored(title: $0.manga.title, sourceName: sourceName($0.sourceID),
                       url: $0.manga.url, score: $0.score)
        }
        var agreed: Set<String> = []
        let close = Set(scored.filter { $0.score >= BakaMatching.threshold - 10 }
            .sorted { $0.score > $1.score }.prefix(3).map(\.url))
        for candidate in candidates where close.contains(candidate.manga.url) {
            if let detail = await details(candidate.sourceID, candidate.manga),
               authorAgrees(detail, remote) || yearAgrees(detail, remote) {
                agreed.insert(candidate.manga.url)
            }
        }
        switch BakaMatching.pick(scored, agreed: agreed) {
        case .winner(let item):
            guard let match = candidates.first(where: { $0.manga.url == item.url }) else { return .none([]) }
            return .found(sourceID: match.sourceID, manga: match.manga)
        case .ambiguous(let names):
            return .ambiguous(names)
        case .none:
            // Plausible but not confident: name them in the report, never add
            // one. `nearMiss` keeps these below the confidence threshold, and
            // repeated hits are named once.
            var names: [String] = []
            for item in scored.sorted(by: { $0.score > $1.score }) {
                let name = "\(item.title) · \(item.sourceName)"
                if !names.contains(name) { names.append(name) }
                if names.count == 3 { break }
            }
            return .none(names)
        }
    }

    private func score(_ manga: Manga, remote: BakaRemote, wanted: Set<String>) -> Int {
        let names = ([manga.title] + manga.altTitles).map(MangaBaka.normalized).filter { !$0.isEmpty }
        var score = 0
        if BakaMatching.titleAgrees(names, wanted: wanted) {
            score = 100
        } else if qualifies(names, wanted) {
            score = 85
        } else {
            score = BakaMatching.nearMiss(names, wanted)
        }
        guard score > 0 else { return 0 }
        if authorAgrees(manga, remote) { score += 12 }
        if yearAgrees(manga, remote) { score += 8 }
        return score
    }

    private func authorAgrees(_ manga: Manga, _ remote: BakaRemote) -> Bool {
        guard let local = manga.author?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !local.isEmpty, !remote.authors.isEmpty else { return false }
        let words = local.split(separator: " ").map(String.init).filter { $0.count >= 4 }
        for author in remote.authors {
            let remoteWords = Set(author.lowercased().split(separator: " ").map(String.init))
            if !remoteWords.isDisjoint(with: words) { return true }
        }
        return false
    }

    private func yearAgrees(_ manga: Manga, _ remote: BakaRemote) -> Bool {
        guard let local = manga.year, let remoteYear = remote.year else { return false }
        return abs(local - remoteYear) <= 1
    }

    /// Titles that name the same series once punctuation and case are gone,
    /// allowing a trailing release qualifier such as "Official" or "Colored".
    private func qualifies(_ names: [String], _ wanted: Set<String>) -> Bool {
        for name in names {
            for target in wanted {
                if name.hasPrefix(target), qualifierOnly(String(name.dropFirst(target.count))) { return true }
                if target.hasPrefix(name), qualifierOnly(String(target.dropFirst(name.count))) { return true }
            }
        }
        return false
    }

    private func qualifierOnly(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespaces).split(separator: " ")
        let allowed: Set<String> = [
            "official", "colored", "coloured", "color", "colour", "full", "webtoon",
            "uncensored", "censored", "remastered", "remake", "edition",
        ]
        return !words.isEmpty && words.allSatisfy { allowed.contains(String($0)) }
    }

    /// A MangaBaka link that points at a page on a site this app ships: open
    /// that page through the source and keep it only when the title agrees.
    private func linkedPage(_ remote: BakaRemote, in sources: [SourceRow],
                            wanted: Set<String>) async -> (UInt64, Manga)? {
        for link in remote.links {
            guard let string = link.url, let url = URL(string: string),
                  let host = url.host?.lowercased() else { continue }
            guard let source = sources.first(where: { sameSite(host, $0.baseUrl) }) else { continue }
            let stub = Manga.stub(url: string, title: remote.title, cover: nil)
            guard let detailed = await details(source.id, stub) else { continue }
            if BakaMatching.titleAgrees([detailed.title] + detailed.altTitles, wanted: wanted) {
                return (source.id, detailed)
            }
        }
        return nil
    }

    private func sameSite(_ host: String, _ base: String) -> Bool {
        guard let baseHost = URL(string: base)?.host?.lowercased() else { return false }
        let a = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let b = baseHost.hasPrefix("www.") ? String(baseHost.dropFirst(4)) : baseHost
        return a == b || a.hasSuffix("." + b) || b.hasSuffix("." + a)
    }

    /// The source's own language first, then every title MangaBaka knows. A
    /// widened run also asks the author, which is what finds a series whose
    /// title was translated differently.
    private func queries(_ remote: BakaRemote, source: SourceRow, widened: Bool) -> [String] {
        let language = source.lang.lowercased()
        // A source written in Japanese is likeliest to list the romaji or
        // native title, so its own language's titles are asked first.
        let byLanguage = remote.titles
            .filter { !language.isEmpty && $0.language.lowercased().hasPrefix(language) }
            .map(\.title)
        var ordered: [String] = []
        if widened { ordered += remote.authors }
        ordered += byLanguage + remote.titles.map(\.title) + [remote.title]
        var queries: [String] = []
        let cap = widened ? 5 : 3
        for title in ordered {
            guard queries.count < cap else { break }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !queries.contains(where: { MangaBaka.normalized($0) == MangaBaka.normalized(trimmed) }) {
                queries.append(trimmed)
            }
        }
        return queries
    }

    private func sourceName(_ id: UInt64) -> String {
        sources.first { $0.id == id }?.name ?? "source \(id)"
    }

    private func search(_ sourceID: UInt64, _ query: String) async -> [Manga]? {
        if let fixture = BakaFixture.active { return fixture.searchResults(query) ?? [] }
        return await Task.detached(priority: .userInitiated) {
            try? Core.search(sourceID: sourceID, query: query)
        }.value
    }

    private func details(_ sourceID: UInt64, _ manga: Manga) async -> Manga? {
        if let fixture = BakaFixture.active { return fixture.details(for: manga.url) }
        return await Task.detached(priority: .userInitiated) {
            try? Core.details(sourceID: sourceID, manga: manga)
        }.value
    }

    private func chapters(for local: LocalSeries) async -> [Chapter] {
        if let fixture = BakaFixture.active { return fixture.chapters(for: local.manga) ?? [] }
        return await Task.detached(priority: .userInitiated) {
            (try? Core.chapters(sourceID: local.sourceID, manga: local.manga)) ?? []
        }.value
    }

    // MARK: Backups and state

    /// Copies both library files before a run writes anything, so a bad pass
    /// can always be undone by hand. The newest five are kept.
    private func backupLibrary(_ libraryStore: LibraryStore) -> String? {
        let stamp = Self.stampFormatter.string(from: Date())
        guard BakaBackup.copy(files: libraryStore.files, into: backupsFolder, stamp: stamp) else {
            return nil
        }
        pruneBackups()
        return stamp
    }

    private func pruneBackups() {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let folders = (try? FileManager.default.contentsOfDirectory(at: backupsFolder,
                                                                    includingPropertiesForKeys: keys))?
            .filter { (try? $0.resourceValues(forKeys: Set(keys)))?.isDirectory == true }
            .sorted { $0.lastPathComponent > $1.lastPathComponent } ?? []
        for folder in folders.dropFirst(5) {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private func loadStateIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: stateFile),
              let decoded = try? JSONDecoder().decode(BakaImportState.self, from: data) else { return }
        state = decoded
        report = decoded.report
        lastAutomaticRun = decoded.lastAutomaticRun
    }

    private func saveState() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }
}

// MARK: - Report view

struct MangaBakaReportView: View {
    @ObservedObject var importer: MangaBakaImporter
    var preferredSource: UInt64
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if let report = importer.report {
                    List {
                        Section {
                            Text(report.headline).font(.headline)
                            Text("Started \(report.startedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("Checked \(report.checked) · added \(report.imported) · updated \(report.updated) · up to date \(report.upToDate) · skipped \(report.skipped) · chapters marked \(report.chaptersMarked)")
                                .font(.caption).foregroundStyle(.secondary)
                            if let finished = report.finishedAt {
                                Text("Took \(max(1, Int(finished.timeIntervalSince(report.startedAt))))s")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if let backup = report.backupFolder {
                                Text("Backup before writing: \(backup)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(report.cursorState).font(.caption).foregroundStyle(.secondary)
                            if report.preview {
                                Text("Preview: nothing was changed in your library.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if report.cancelled {
                                Text("Stopped partway. Run it again to continue.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                        }
                        if importer.busy {
                            Section {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(importer.status ?? "Working…")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Spacer(minLength: 8)
                                    Button("Cancel") { importer.cancel() }
                                }
                            }
                        }
                        if !report.notes.isEmpty {
                            Section("Notes") {
                                ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
                                    Text(note).font(.caption)
                                }
                            }
                        }
                        if !report.issues.isEmpty {
                            Section("Issues (\(report.issues.count))") {
                                ForEach(report.groups) { group in
                                    DisclosureGroup("\(group.kind.label) · \(group.issues.count)") {
                                        ForEach(group.issues) { issue in
                                            VStack(alignment: .leading, spacing: 6) {
                                                Text(issue.title).font(.subheadline)
                                                Text(issue.detail)
                                                    .font(.caption).foregroundStyle(.secondary)
                                                if !issue.candidates.isEmpty {
                                                    ForEach(issue.candidates, id: \.self) { name in
                                                        Text("· \(name)")
                                                            .font(.caption2).foregroundStyle(.secondary)
                                                    }
                                                }
                                                if issue.kind == .unmatched || issue.kind == .ambiguous
                                                    || issue.kind == .sourceFailed {
                                                    Button("Find it by hand…") {
                                                        importer.beginMatch(issue)
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .font(.caption)
                                                }
                                                if issue.kind == .unmatched || issue.kind == .ambiguous {
                                                    Button("Search sources again") {
                                                        importer.retry(bakaID: issue.bakaID,
                                                                       preferredSource: preferredSource)
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .font(.caption)
                                                    .disabled(importer.busy)
                                                }
                                            }
                                            .padding(.vertical, 2)
                                        }
                                    }
                                }
                            }
                        }
                        Section("Series checked") {
                            ForEach(report.outcomes) { outcome in
                                VStack(alignment: .leading, spacing: 3) {
                                    if let site = outcome.siteURL.flatMap(URL.init(string:)) {
                                        Link(outcome.title, destination: site).font(.subheadline)
                                    } else {
                                        Text(outcome.title).font(.subheadline)
                                    }
                                    Text(line(for: outcome))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("No import yet",
                                           systemImage: "arrow.triangle.2.circlepath",
                                           description: Text("Run an import or a preview to see what it did here."))
                }
            }
            .navigationTitle("MangaBaka Import Report")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(copied ? "Copied" : "Copy Report") {
                        guard let report = importer.report else { return }
                        Self.copy(report.text)
                        copied = true
                    }
                    .disabled(importer.report == nil)
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { importer.matching != nil },
            set: { if !$0 { importer.cancelMatch() } }
        )) {
            if let request = importer.matching {
                MangaBakaMatchView(importer: importer, request: request)
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 520)
        #endif
    }

    private func line(for outcome: BakaOutcome) -> String {
        var parts: [String] = [outcome.action.rawValue]
        if let local = outcome.localTitle { parts.append("→ \(local)") }
        if outcome.chaptersMarked > 0 { parts.append("\(outcome.chaptersMarked) newly read") }
        if outcome.chaptersAlreadyRead > 0 { parts.append("\(outcome.chaptersAlreadyRead) already read") }
        if outcome.unnumberedSkipped > 0 { parts.append("\(outcome.unnumberedSkipped) unnumbered skipped") }
        if let detail = outcome.detail { parts.append(detail) }
        return parts.joined(separator: " · ")
    }

    private static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

/// A launch diagnostic: one preview against the real account, its report
/// written to the named file. It exists so an import can be checked without
/// the UI; a preview writes nothing to the library.
@MainActor
enum BakaDiagnostic {
    static func start(reportPath: String) {
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["RUSTGA_BAKA_RUN"].flatMap(BakaRunMode.init(rawValue:)) ?? .preview
        let sources = (try? Core.sources()) ?? []
        let importer = MangaBakaImporter.shared
        importer.configure(tracking: TrackingStore(), libraryStore: .shared, sources: sources)
        importer.completion = { report in
            try? report.text.write(toFile: reportPath, atomically: true, encoding: .utf8)
            guard environment["RUSTGA_BAKA_EXIT"] == "1" else { return }
            // The library writes land off the main thread; give them a moment
            // so the files on disk match what the run did.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }
        }
        importer.run(mode: mode, preferredSource: sources.first?.id ?? 0)
    }
}

// MARK: - Picking by hand

/// Handing out the series a run could not place: a few at a time, starting
/// where the last run stopped, so every unresolved series is retried before any
/// of them is tried twice.
enum BakaRetry {
    /// The series a run could not place, in a stable order. Merged series,
    /// conflicts and chapter-list problems are decisions rather than misses, so
    /// they are left out.
    static func unresolved(in report: MangaBakaImportReport?) -> [Int] {
        Array(Set((report?.issues ?? []).compactMap { issue -> Int? in
            switch issue.kind {
            case .unmatched, .ambiguous, .sourceFailed, .deferred: return issue.bakaID
            default: return nil
            }
        })).sorted()
    }

    static func take(_ ids: [Int], from start: Int, limit: Int) -> (ids: [Int], next: Int) {
        guard !ids.isEmpty, limit > 0 else { return ([], 0) }
        let offset = ((start % ids.count) + ids.count) % ids.count
        let rotated = Array(ids[offset...] + ids[..<offset])
        let taken = Array(rotated.prefix(limit))
        return (taken, (offset + taken.count) % ids.count)
    }
}

/// A series the import could not place, opened for the reader to pick by hand.
struct BakaMatchRequest: Identifiable {
    let bakaID: Int
    let title: String
    var altTitles: [String] = []
    var progress: Double?
    var siteURL: String?

    var id: Int { bakaID }
}

/// Search the reading sources by any name the reader knows, then link the one
/// they choose. Nothing is guessed here: the picked series is the link.
struct MangaBakaMatchView: View {
    @ObservedObject var importer: MangaBakaImporter
    let request: BakaMatchRequest

    @State private var query: String
    @State private var hits: [Hit] = []
    @State private var searching = false
    @State private var failures: [String] = []
    @State private var working = false

    private struct Hit: Identifiable {
        let source: SourceRow
        let manga: Manga
        var id: String { "\(source.id):\(manga.id)" }
    }

    init(importer: MangaBakaImporter, request: BakaMatchRequest) {
        self.importer = importer
        self.request = request
        _query = State(initialValue: request.title)
    }

    private var readable: [SourceRow] {
        importer.sources.filter { !$0.browseOnly }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Search a reading source", text: $query)
                        .onSubmit { Task { await search() } }
                    Button("Search") { Task { await search() } }
                        .disabled(searching || query.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let progress = request.progress, progress > 0 {
                        Text("MangaBaka is at chapter \(progress.rounded() == progress ? String(Int(progress)) : String(progress)). Picking a series marks chapters up to it read; chapters already read here stay read, and nothing here is removed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Link “\(request.title)”")
                } footer: {
                    Text("Search by any name the series goes by; a source may list it under a different title.")
                        .font(.caption)
                }

                if !request.altTitles.isEmpty {
                    Section("Names MangaBaka knows") {
                        ForEach(Array(request.altTitles.prefix(8)), id: \.self) { name in
                            Button(name) {
                                query = name
                                Task { await search() }
                            }
                            .font(.caption)
                        }
                    }
                }

                if let message = importer.matchMessage {
                    Section {
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                }

                Section("Results") {
                    if searching {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Searching reading sources…").font(.caption)
                        }
                    }
                    ForEach(hits) { hit in
                        Button { Task { await choose(hit) } } label: { row(hit) }
                            .disabled(working)
                    }
                    if hits.isEmpty, !searching {
                        Text("No reading source has “\(query)”.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if !failures.isEmpty {
                        Text("Couldn’t search: \(failures.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Link by hand")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { importer.cancelMatch() }
                }
                if let site = request.siteURL.flatMap(URL.init(string:)) {
                    ToolbarItem(placement: .primaryAction) {
                        Link("MangaBaka", destination: site)
                    }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 620, minHeight: 520)
        #endif
        .task { await search() }
    }

    private func row(_ hit: Hit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(hit.manga.title).font(.subheadline)
            HStack(spacing: 6) {
                Text(hit.source.name)
                if let author = hit.manga.author { Text("· \(author)") }
                if working { ProgressView().controlSize(.mini) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func choose(_ hit: Hit) async {
        working = true
        await importer.resolveMatch(request, sourceID: hit.source.id, manga: hit.manga)
        working = false
    }

    private func search() async {
        guard !searching else { return }
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else {
            hits = []
            return
        }
        searching = true
        failures = []
        var found: [Hit] = []
        for source in readable {
            if Task.isCancelled { break }
            let results = await Task.detached(priority: .userInitiated) {
                try? Core.search(sourceID: source.id, query: wanted)
            }.value
            guard let results else {
                failures.append(source.name)
                continue
            }
            found += results.map { Hit(source: source, manga: $0) }
        }
        hits = found.sorted { lhs, rhs in
            let left = rank(lhs.manga), right = rank(rhs.manga)
            if left != right { return left < right }
            return lhs.manga.title.localizedStandardCompare(rhs.manga.title) == .orderedAscending
        }
        searching = false
    }

    private func rank(_ manga: Manga) -> Int {
        let names = [manga.title] + manga.altTitles
        if names.contains(where: { BakaMatching.sameTitle($0, request.title) }) { return 0 }
        let wanted = MangaBaka.normalized(request.title)
        if names.contains(where: { name in
            let other = MangaBaka.normalized(name)
            return !other.isEmpty && !wanted.isEmpty && (other.hasPrefix(wanted) || wanted.hasPrefix(other))
        }) { return 1 }
        return 2
    }
}
