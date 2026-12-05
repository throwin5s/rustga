import Foundation
import XCTest
@testable import Rustga

/// The rules the MangaBaka import depends on, proven without a network, a
/// MangaBaka account or the reader's real library.
final class BakaImportTests: XCTestCase {
    private func manga(_ title: String = "Test Series") -> Manga {
        Manga.stub(url: "https://example.com/series", title: title, cover: nil)
    }

    private func chapter(_ number: Float?, url: String? = nil) -> Chapter {
        let label: String
        if let number {
            label = "\(number)"
        } else {
            label = "unnumbered"
        }
        return Chapter(url: url ?? "https://example.com/ch/\(label)",
                       name: "Chapter \(label)",
                       number: number,
                       scanlator: nil,
                       uploadedAt: 0)
    }

    private func numbers(_ range: ClosedRange<Int>) -> [Chapter] {
        range.map { chapter(Float($0)) }
    }

    // MARK: Hole filling

    /// Read 1–5 and 7–10 here, MangaBaka at 10: chapter 6 is the hole that the
    /// old furthest-read check never filled.
    func testHoleInReadChaptersIsFilled() {
        let chapters = numbers(1...10)
        let previous = ReadingProgress(
            sourceID: 7,
            manga: manga(),
            chapter: chapter(10),
            pageIndex: 4,
            downloaded: false,
            completedChapters: Set((1...5).map { chapter(Float($0)).readingKey }
                                   + (7...10).map { chapter(Float($0)).readingKey })
        )
        XCTAssertFalse(previous.completedChapters!.contains(chapter(6).readingKey))

        let plan = BakaMapping.plan(chapters: chapters, progress: 10)
        XCTAssertEqual(plan.keys.count, 10)
        XCTAssertEqual(plan.furthest?.number, 10)
        XCTAssertNil(plan.beyondHighest)

        let merged = ReadingProgress.merged(previous: previous, sourceID: 7, manga: manga(),
                                            chapter: plan.furthest!, chapterKeys: plan.keys)
        XCTAssertTrue(merged.completedChapters!.contains(chapter(6).readingKey),
                      "chapter 6 must be marked read")
        XCTAssertEqual(merged.completedChapters!.count, 10)
        // The position does not move back or lose its page.
        XCTAssertEqual(merged.chapter.number, 10)
        XCTAssertEqual(merged.pageIndex, 4)
    }

    /// Unnumbered chapters cannot be matched to a progress number, and progress
    /// past the last chapter is reported rather than silently ignored.
    func testUnnumberedAndBeyondLastChapterAreReported() {
        let chapters = numbers(1...5) + [chapter(nil, url: "https://example.com/ch/extra")]
        let plan = BakaMapping.plan(chapters: chapters, progress: 12)
        XCTAssertEqual(plan.unnumbered, 1)
        XCTAssertEqual(plan.keys.count, 5)
        XCTAssertEqual(plan.beyondHighest, 5)
        XCTAssertEqual(plan.furthest?.number, 5)
    }

    /// Fractional chapters are covered by their own number, not rounded.
    func testFractionalChaptersCountedOnce() {
        let chapters = [chapter(10.0), chapter(10.5), chapter(11.0)]
        let plan = BakaMapping.plan(chapters: chapters, progress: 10.5)
        XCTAssertEqual(plan.keys.count, 2)
        XCTAssertEqual(plan.furthest?.number, 10.5)
        XCTAssertNil(plan.beyondHighest)
    }

    /// No progress recorded, or zero, marks nothing.
    func testNoProgressMarksNothing() {
        XCTAssertTrue(BakaMapping.plan(chapters: numbers(1...5), progress: nil).keys.isEmpty)
        XCTAssertTrue(BakaMapping.plan(chapters: numbers(1...5), progress: 0).keys.isEmpty)
        XCTAssertEqual(BakaMapping.plan(chapters: numbers(1...5), progress: nil).unnumbered, 0)
    }

    // MARK: Union-only merge

    func testMergeOnlyAddsAndNeverMovesBack() {
        let previous = ReadingProgress(
            sourceID: 3,
            manga: manga(),
            chapter: chapter(10),
            pageIndex: 3,
            downloaded: true,
            completedChapters: ["number:9.0"]
        )
        let merged = ReadingProgress.merged(previous: previous, sourceID: 3, manga: manga(),
                                            chapter: chapter(4),
                                            chapterKeys: ["number:6.0", "number:9.0"])
        XCTAssertEqual(merged.completedChapters, ["number:6.0", "number:9.0"])
        XCTAssertEqual(merged.chapter.number, 10)
        XCTAssertEqual(merged.pageIndex, 3)
        XCTAssertTrue(merged.downloaded)
    }

    func testMergeMovesForwardWhenImportIsFurther() {
        let previous = ReadingProgress(
            sourceID: 3,
            manga: manga(),
            chapter: chapter(4),
            pageIndex: 8,
            downloaded: false,
            completedChapters: ["number:1.0"]
        )
        let merged = ReadingProgress.merged(previous: previous, sourceID: 3, manga: manga(),
                                            chapter: chapter(12), chapterKeys: ["number:12.0"])
        XCTAssertEqual(merged.chapter.number, 12)
        XCTAssertEqual(merged.pageIndex, 0)
        XCTAssertEqual(merged.completedChapters, ["number:1.0", "number:12.0"])
    }

    func testMergeWithNoHistoryStartsAtImportedChapter() {
        let merged = ReadingProgress.merged(previous: nil, sourceID: 9, manga: manga(),
                                            chapter: chapter(6), chapterKeys: ["number:6.0"])
        XCTAssertEqual(merged.chapter.number, 6)
        XCTAssertEqual(merged.completedChapters, ["number:6.0"])
    }

    // MARK: Refusing to guess

    func testAmbiguousTitleIsNotPicked() {
        let a = BakaScored(title: "Blue Lock", sourceName: "Source A", url: "a", score: 100)
        let b = BakaScored(title: "Blue Lock", sourceName: "Source B", url: "b", score: 100)
        XCTAssertEqual(BakaMatching.pick([a, b], agreed: []),
                       .ambiguous(["Blue Lock · Source A", "Blue Lock · Source B"]))
    }

    func testOnlyOneConfirmedRivalWins() {
        let a = BakaScored(title: "Blue Lock", sourceName: "Source A", url: "a", score: 100)
        let b = BakaScored(title: "Blue Lock", sourceName: "Source B", url: "b", score: 92)
        XCTAssertEqual(BakaMatching.pick([a, b], agreed: ["b"]), .winner(b))
        XCTAssertEqual(BakaMatching.pick([a, b], agreed: ["a", "b"]),
                       .ambiguous(["Blue Lock · Source A", "Blue Lock · Source B"]))
    }

    func testWeakOrSingleMatch() {
        let weak = BakaScored(title: "Blue Lock", sourceName: "A", url: "w", score: 84)
        XCTAssertEqual(BakaMatching.pick([weak], agreed: []), .none)
        let strong = BakaScored(title: "Blue Lock", sourceName: "A", url: "s", score: 100)
        XCTAssertEqual(BakaMatching.pick([strong], agreed: []), .winner(strong))
        XCTAssertEqual(BakaMatching.pick([], agreed: []), .none)
    }

    func testCloseSecondWithoutConfirmationIsAmbiguous() {
        let top = BakaScored(title: "Frieren", sourceName: "A", url: "a", score: 100)
        let rival = BakaScored(title: "Frieren: Beyond Journey's End", sourceName: "B", url: "b", score: 96)
        XCTAssertEqual(BakaMatching.pick([top, rival], agreed: []),
                       .ambiguous(["Frieren · A", "Frieren: Beyond Journey's End · B"]))
    }

    /// A MangaBaka link on a site we ship is only used when the page it opens
    /// really is that series.
    func testLinkPageTitleMustAgree() {
        let wanted: Set<String> = [MangaBaka.normalized("One Piece")]
        XCTAssertTrue(BakaMatching.titleAgrees(["One Piece"], wanted: wanted))
        XCTAssertFalse(BakaMatching.titleAgrees(["One Piece Novel: Z"], wanted: wanted),
                       "a spin-off title must not satisfy the link")
    }

    // MARK: Backup

    func testBackupCopiesBothLibraryFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("baka-backup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let library = root.appendingPathComponent("library.json")
        let history = root.appendingPathComponent("reading-history.json")
        let libraryBytes = Data("{\"entries\":[]}".utf8)
        let historyBytes = Data("[{\"page\":3}]".utf8)
        try libraryBytes.write(to: library)
        try historyBytes.write(to: history)

        let backups = root.appendingPathComponent("backups", isDirectory: true)
        XCTAssertTrue(BakaBackup.copy(files: [library, history], into: backups, stamp: "20260101-120000"))

        let folder = backups.appendingPathComponent("20260101-120000", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("library.json")), libraryBytes)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("reading-history.json")), historyBytes)
    }

    func testBackupRefusesWhenNothingToCopy() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("baka-backup-empty-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing.json")
        XCTAssertFalse(BakaBackup.copy(files: [missing], into: root, stamp: "s"))
    }

    // MARK: The importer only reads MangaBaka

    func testImporterReachesNoWriteEndpoint() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // RustgaTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // apple
            .appendingPathComponent("Sources/Rustga/MangaBakaImport.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let forbidden = ["uploadMangaBaka", "mangaBakaWrite", "httpMethod",
                         "URLRequest", "insert_only", "insertOnly", "advance("]
        for name in forbidden {
            XCTAssertFalse(text.contains(name),
                           "the importer must not reach a MangaBaka write path: \(name)")
        }
    }

    /// A record captured from the public MangaBaka API, so the fields the
    /// import relies on are proven against the shape the server really sends.
    func testRealSeriesRecordDecodes() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let data = try Data(contentsOf: here.appendingPathComponent("Fixtures/series-8445.json"))
        struct Envelope<T: Decodable>: Decodable { let data: T }
        let series = try JSONDecoder().decode(Envelope<BakaSeries>.self, from: data).data
        XCTAssertEqual(series.id, 8445)
        XCTAssertEqual(series.state, "active")
        XCTAssertEqual(series.type, "manga")
        XCTAssertEqual(series.canonicalURL, "https://mangabaka.org/manga/8445/See-You-Again-Tomorrow-Mr-Policeman")
        XCTAssertTrue(series.titles.contains { $0.language == "en" && $0.title == "I Got You, Policeman" })
        XCTAssertEqual(series.links?.count, 1)
        XCTAssertEqual(series.links?.first?.url, "https://mangaplaza.com/title/0303011132")
        XCTAssertEqual(series.links?.first?.type, "webplatform")
        XCTAssertEqual(series.links?.first?.nameDisplay, "MangaPlaza")
        XCTAssertEqual(series.authors, ["Mojio Ikejiri"] as [String]?)
    }

    /// The fixture remote side is inert without its variable, and decodes the
    /// answers the import reads through.
    func testFixtureRemoteSide() throws {
        XCTAssertNil(BakaFixture.active, "a launch without RUSTGA_BAKA_FIXTURE loads no fixture")
        let json = """
        {"account":"fixture","links":{"1:https://example.com/a":42},
         "library":[{"id":7,"title":"Test Series","titles":[{"language":"en","title":"Test Series","is_primary":true}],"progress":4,"state":"active"}],
         "chapters":[{"manga":"https://example.com/a","chapters":[{"url":"https://example.com/a/1","name":"1","chapter_number":1,"uploaded_at":0}]}],
         "search":[{"query":"Test Series","results":[]}],
         "details":[{"url":"https://example.com/a","manga":{"url":"https://example.com/a","title":"Test Series","status":"","alt_titles":[]}}]}
        """
        let fixture = try JSONDecoder().decode(BakaFixture.self, from: Data(json.utf8))
        XCTAssertEqual(fixture.account, "fixture")
        XCTAssertEqual(fixture.library.first?.progress, 4)
        XCTAssertEqual(fixture.links["1:https://example.com/a"], 42)
        let local = Manga.stub(url: "https://example.com/a", title: "Test Series", cover: nil)
        XCTAssertEqual(fixture.chapters(for: local)?.count, 1)
        XCTAssertEqual(fixture.details(for: "https://example.com/a")?.title, "Test Series")
        XCTAssertEqual(fixture.searchResults("test series")?.count, 0)
    }

    /// Automatic import is on unless the reader has switched it off, and the
    /// importer reads that setting before a launch-time run writes anything.
    func testAutoImportToggleDefaultsOnAndCanBeOff() {
        let suite = "baka-auto-import-\(UUID().uuidString)"
        let defaults = try! XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(BakaAutoImport.enabled(defaults))
        defaults.set(false, forKey: BakaAutoImport.key)
        XCTAssertFalse(BakaAutoImport.enabled(defaults))
        defaults.set(true, forKey: BakaAutoImport.key)
        XCTAssertTrue(BakaAutoImport.enabled(defaults))
    }

    /// A near miss is named in the report but can never be imported: its score
    /// stays below the confidence threshold, so `pick` still decides nothing.
    func testNearMissIsNamedButNeverWins() {
        let wanted: Set<String> = ["solo leveling ragnarok"]
        let weak = BakaMatching.nearMiss(["Solo Leveling Ragnarok Side Story"], wanted)
        XCTAssertGreaterThan(weak, 0)
        XCTAssertLessThan(weak, BakaMatching.threshold)
        XCTAssertLessThanOrEqual(BakaMatching.nearMiss(["Solo Leveling"], wanted), BakaMatching.capped)
        XCTAssertEqual(BakaMatching.nearMiss(["Something Else Entirely"], wanted), 0)

        let scored = [BakaScored(title: "Solo Leveling Ragnarok Side Story",
                                 sourceName: "MangaDot",
                                 url: "https://example.com/a",
                                 score: weak)]
        guard case .none = BakaMatching.pick(scored, agreed: []) else {
            return XCTFail("a near miss must not become a match")
        }
    }

    /// MangaBaka and a source often disagree about where a romanized name is
    /// split into words. Those are the same title, and an exact compare that
    /// misses them leaves a real series unmatched forever.
    func testRomanizedNameSplitDifferentlyIsTheSameTitle() {
        XCTAssertTrue(BakaMatching.sameTitle("Sagaksagak Romance", "Sagak Sagak Romance"))
        XCTAssertTrue(BakaMatching.titleAgrees(["사각사각 로맨스"], wanted: ["사각사각 로맨스"]))
        XCTAssertTrue(BakaMatching.titleAgrees(["Draw ing Romance"], wanted: ["Drawing Romance"]))
        XCTAssertFalse(BakaMatching.sameTitle("Drawing Romance", "Drawing Romances"))
        XCTAssertFalse(BakaMatching.sameTitle("", "Drawing Romance"))
    }

    /// Retries walk the whole unresolved list before any series is tried twice,
    /// so a backlog can never starve the rows at its end.
    func testRetryWalksEveryUnresolvedSeriesBeforeRepeating() {
        let ids = [11, 22, 33, 44, 55]
        var taken: [Int] = []
        var next = 0
        for _ in 0..<3 {
            let step = BakaRetry.take(ids, from: next, limit: 2)
            taken += step.ids
            next = step.next
        }
        XCTAssertEqual(Set(taken), Set(ids), "every unresolved series is retried")
        XCTAssertEqual(Array(taken.prefix(5)).count, Set(taken.prefix(5)).count)
        XCTAssertEqual(BakaRetry.take([], from: 4, limit: 2).ids, [])
        XCTAssertEqual(BakaRetry.take(ids, from: 0, limit: 0).ids, [])
    }

    /// A row postponed for budget is as unresolved as a miss, or a backlog
    /// would forget the rows that never got their search. Decisions such as a
    /// merge or a conflict are not misses and are never retried.
    func testPostponedRowsAreRetriedAndDecisionsAreNot() {
        var report = MangaBakaImportReport(startedAt: Date(), mode: "automatic", preview: false)
        report.issues = [
            BakaIssue(kind: .unmatched, bakaID: 3, title: "A", detail: ""),
            BakaIssue(kind: .ambiguous, bakaID: 1, title: "B", detail: ""),
            BakaIssue(kind: .deferred, bakaID: 2, title: "C", detail: ""),
            BakaIssue(kind: .sourceFailed, bakaID: 4, title: "D", detail: ""),
            BakaIssue(kind: .merged, bakaID: 5, title: "E", detail: ""),
            BakaIssue(kind: .conflict, bakaID: 6, title: "F", detail: ""),
            BakaIssue(kind: .progressBeyond, bakaID: 7, title: "G", detail: ""),
        ]
        XCTAssertEqual(BakaRetry.unresolved(in: report), [1, 2, 3, 4])
        XCTAssertEqual(BakaRetry.unresolved(in: nil), [])
    }

    /// A hand pick can never move an existing link, in either direction: the
    /// series' own progress and the MangaBaka entry both stay where they are.
    func testHandPickRefusesToMoveAnExistingLink() {
        let links = ["1:https://example.com/a": 10, "1:https://example.com/b": 20]
        XCTAssertEqual(BakaLinkCheck.check(links: links, key: "1:https://example.com/a", bakaID: 10), .ok)
        XCTAssertEqual(BakaLinkCheck.check(links: links, key: "1:https://example.com/c", bakaID: 30), .ok)
        XCTAssertEqual(BakaLinkCheck.check(links: links, key: "1:https://example.com/a", bakaID: 11),
                       .seriesLinkedTo(10))
        XCTAssertEqual(BakaLinkCheck.check(links: links, key: "1:https://example.com/c", bakaID: 10),
                       .bakaLinkedTo("1:https://example.com/a"))
    }
}
