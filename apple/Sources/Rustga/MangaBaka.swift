import Foundation

/// One title MangaBaka knows by several names and languages.
struct BakaTitle: Decodable {
    let language: String
    let title: String
    let isPrimary: Bool?

    enum CodingKeys: String, CodingKey {
        case language, title
        case isPrimary = "is_primary"
    }
}

struct BakaCover: Decodable {
    let raw: String?
    let x150: String?
    let x250: String?
}

/// One place a MangaBaka series can be read, bought or looked up. Only full
/// records carry these, and a `webplatform` link is a page this app's sources
/// may already know how to open.
struct BakaLink: Decodable {
    let nameDisplay: String?
    let url: String?
    let type: String?
    let language: String?

    enum CodingKeys: String, CodingKey {
        case url, type, language
        case nameDisplay = "name_display"
    }
}

/// A series as the MangaBaka API returns it, trimmed to what the app shows.
struct BakaSeries: Decodable, Identifiable {
    let id: Int
    let titles: [BakaTitle]
    let cover: BakaCover?
    let rating: Double?
    let type: String?
    let authors: [String]?
    let canonicalURL: String?
    /// `merged` means MangaBaka folded this series into another one.
    let state: String?
    let publishedStartDate: String?
    /// Where the series can be read, bought or looked up. Lean records such as
    /// library listings leave links out; only full records have them.
    let links: [BakaLink]?

    enum CodingKeys: String, CodingKey {
        case id, titles, cover, rating, type, authors, state, links
        case canonicalURL = "canonical_url"
        case publishedStartDate = "published_start_date"
    }

    /// Lean records, such as the entries in a library listing, can leave the
    /// title list out. Decoding must still succeed for the rest of the record.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        titles = try container.decodeIfPresent([BakaTitle].self, forKey: .titles) ?? []
        cover = try container.decodeIfPresent(BakaCover.self, forKey: .cover)
        rating = try container.decodeIfPresent(Double.self, forKey: .rating)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        authors = try container.decodeIfPresent([String].self, forKey: .authors)
        canonicalURL = try container.decodeIfPresent(String.self, forKey: .canonicalURL)
        state = try container.decodeIfPresent(String.self, forKey: .state)
        publishedStartDate = try container.decodeIfPresent(String.self, forKey: .publishedStartDate)
        links = try container.decodeIfPresent([BakaLink].self, forKey: .links)
    }

    /// The English title, falling back the way the site does.
    var name: String {
        let english = titles.filter { $0.language == "en" }
        if let primary = english.first(where: { $0.isPrimary == true }) { return primary.title }
        if let any = english.first { return any.title }
        if let primary = titles.first(where: { $0.isPrimary == true }) { return primary.title }
        if let any = titles.first { return any.title }
        // A lean record with no titles still names itself in its page URL.
        if let slug = canonicalURL?.split(separator: "/").last, !slug.isEmpty {
            return slug.replacingOccurrences(of: "-", with: " ")
        }
        return "Untitled"
    }

    var thumbnail: String? { cover?.x250 ?? cover?.x150 ?? cover?.raw }

    /// The first year of publication, when MangaBaka knows it. Used only to
    /// tell two same-named series apart.
    var year: Int? {
        guard let text = publishedStartDate, text.count >= 4 else { return nil }
        return Int(text.prefix(4))
    }

    /// The title's page on MangaBaka, for a pick no reading source has.
    var site: URL? { canonicalURL.flatMap(URL.init(string:)) }
}

/// One "readers also like" hit, with how strongly MangaBaka rates the match.
struct BakaMatch: Decodable {
    let score: Double
    let series: BakaSeries
}

/// A title the app offers the reader, from MangaBaka's similar-series data.
struct BakaSuggestion: Identifiable {
    let series: BakaSeries
    /// The library series that led to it, for the "Because you read" line.
    let because: String

    var id: Int { series.id }

    /// The same title as a card the app already knows how to draw. MangaBaka
    /// is only a catalogue, so this is never opened directly; it exists for the
    /// cover and name on a recommendation card.
    var card: Manga {
        Manga.stub(
            url: "mangabaka://\(series.id)",
            title: series.name,
            cover: series.thumbnail,
            author: series.authors?.first
        )
    }
}

/// A title from the reader's own library, used to seed recommendations.
struct BakaSeed {
    let title: String
    var altTitles: [String] = []
}

/// The public MangaBaka API. None of the calls here need a token; signing in is
/// only needed to read and write the reader's own MangaBaka library (see
/// `Tracking.swift`).
enum MangaBaka {
    /// The developer settings page where a personal access token is created.
    static let tokenPage = URL(string: "https://mangabaka.org/my/settings/developer")!
    static let site = URL(string: "https://mangabaka.org")!

    private static let host = URL(string: "https://api.mangabaka.org")!
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .useProtocolCachePolicy
        // The API is CDN cached for a day on these endpoints; let URLSession
        // reuse its copy so a reopened shelf costs nothing. The cache belongs
        // in the system cache folder, not wherever the app was started from.
        let folder = try? FileManager.default.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ).appendingPathComponent("MangaBaka", isDirectory: true)
        config.urlCache = URLCache(
            memoryCapacity: 8 * 1024 * 1024,
            diskCapacity: 32 * 1024 * 1024,
            directory: folder
        )
        return URLSession(configuration: config)
    }()

    private struct Envelope<T: Decodable>: Decodable { let data: T }

    private enum Failure: Error {
        case status(Int)
        case shape
    }

    /// Search titles. Novels are left out: the app cannot read them, and safe
    /// content keeps explicit covers out of a general shelf.
    static func search(_ query: String, limit: Int = 10) async throws -> [BakaSeries] {
        let url = try endpoint("v2/series/search", [
            "q": query,
            "limit": String(limit),
            "content_rating": "safe",
            "type_not": "novel",
        ])
        let data = try await get(url)
        return try JSONDecoder().decode(Envelope<[BakaSeries]>.self, from: data).data
    }

    /// Titles MangaBaka rates as similar to one series.
    static func similar(to id: Int, limit: Int = 12) async throws -> [BakaMatch] {
        let url = try endpoint("v2/series/\(id)/similar", [
            "limit": String(limit),
            "content_rating": "safe",
        ])
        let data = try await get(url)
        return try JSONDecoder().decode(Envelope<[BakaMatch]>.self, from: data).data
    }

    /// The best series for one exact title, or nil when nothing matches well.
    /// Exact matching matters: the search endpoint is fuzzy, and linking the
    /// wrong series would send reading progress somewhere the reader never
    /// meant it to go.
    static func exactMatch(title: String, altTitles: [String] = []) async throws -> BakaSeries? {
        let wanted = Set(([title] + altTitles).map(normalized).filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        let found = try await search(title, limit: 10)
        return found.first { series in
            series.titles.contains { wanted.contains(normalized($0.title)) }
        }
    }

    /// Titles to recommend from what the reader already has.
    ///
    /// Each seed is matched to its MangaBaka series once, then that series'
    /// similar list is read. A title several seeds point at ranks above one
    /// only a single seed does, which is what makes it feel like taste rather
    /// than a random shelf.
    static func recommendations(
        seeds: [BakaSeed],
        excluding: Set<String>,
        limit: Int = 12
    ) async -> [BakaSuggestion] {
        guard !seeds.isEmpty else { return [] }

        // Resolve up to eight distinct seeds, so the shelf does not spend a
        // minute of requests on a large library. A seed that needed a search is
        // paced: the search endpoint allows a burst of five.
        var resolved: [(id: Int, title: String)] = []
        var seenIDs: Set<Int> = []
        for seed in seeds.prefix(8) {
            guard resolved.count < 5 else { break }
            guard let found = await resolvedSeries(for: seed) else { continue }
            if found.searched {
                try? await Task.sleep(for: .milliseconds(2100))
            }
            if seenIDs.insert(found.series.id).inserted {
                resolved.append((found.series.id, found.series.name))
            }
        }
        guard !resolved.isEmpty else { return [] }

        var scores: [Int: (series: BakaSeries, support: Int, score: Double, because: String)] = [:]
        for seed in resolved {
            guard let matches = try? await similar(to: seed.id) else { continue }
            for match in matches {
                guard !seenIDs.contains(match.series.id) else { continue }
                // Similar results can include novels; the app cannot read them.
                guard match.series.type != "novel" else { continue }
                guard !excluding.contains(normalized(match.series.name)) else { continue }
                let previous = scores[match.series.id]
                scores[match.series.id] = (
                    match.series,
                    (previous?.support ?? 0) + 1,
                    max(previous?.score ?? 0, match.score),
                    previous?.because ?? seed.title
                )
            }
        }

        let ranked = scores.values.sorted { lhs, rhs in
            if lhs.support != rhs.support { return lhs.support > rhs.support }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return (lhs.series.rating ?? 0) > (rhs.series.rating ?? 0)
        }

        // Spread the shelf over the reader's series instead of letting one
        // similar list fill it: at most a few picks from each seed, then a
        // backfill if the caps left room.
        let cap = max(3, limit / max(resolved.count, 1))
        var picked: [BakaSuggestion] = []
        var perSeed: [String: Int] = [:]
        var chosen: Set<Int> = []
        for item in ranked where picked.count < limit {
            let used = perSeed[item.because, default: 0]
            guard used < cap else { continue }
            perSeed[item.because] = used + 1
            chosen.insert(item.series.id)
            picked.append(BakaSuggestion(series: item.series, because: item.because))
        }
        for item in ranked where picked.count < limit {
            guard chosen.insert(item.series.id).inserted else { continue }
            picked.append(BakaSuggestion(series: item.series, because: item.because))
        }
        return picked
    }

    /// The MangaBaka series for a library title, cached across launches: a
    /// title's MangaBaka id does not change, and the search endpoint is the
    /// most rate-limited one the app uses. `searched` says whether this call
    /// spent a search, so the caller can pace the next one.
    private static func resolvedSeries(for seed: BakaSeed) async -> (series: BakaSeries, searched: Bool)? {
        let key = normalized(seed.title)
        guard !key.isEmpty else { return nil }
        if let id = await BakaIDs.shared.id(for: key) {
            if let series = try? await series(id) { return (series, false) }
        }
        let match: BakaSeries?
        do { match = try await exactMatch(title: seed.title, altTitles: seed.altTitles) }
        catch { return nil }
        guard let match else { return nil }
        await BakaIDs.shared.remember(match.id, for: key)
        return (match, true)
    }

    /// One series by id, for a seed already resolved in an earlier launch.
    static func series(_ id: Int) async throws -> BakaSeries {
        let url = try endpoint("v2/series/\(id)", ["content_rating": "safe"])
        let data = try await get(url)
        return try JSONDecoder().decode(Envelope<BakaSeries>.self, from: data).data
    }

    /// The full record, which is where links, authors and the merged state
    /// live. No content-rating filter: a series in the reader's own library
    /// must resolve whatever its rating.
    static func fullSeries(_ id: Int) async throws -> BakaSeries {
        let url = try endpoint("v2/series/\(id)", ["schema": "full"])
        let data = try await get(url)
        return try JSONDecoder().decode(Envelope<BakaSeries>.self, from: data).data
    }

    /// Lowercase letters and digits only, one space between words, so
    /// `Frieren: Beyond Journey’s End` and `frieren beyond journey's end`
    /// are the same title to the matcher.
    static func normalized(_ title: String) -> String {
        let folded = title.folding(
            options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        var words: [String] = []
        var word = ""
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                word.unicodeScalars.append(scalar)
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        if !word.isEmpty { words.append(word) }
        return words.joined(separator: " ")
    }

    private static func endpoint(_ path: String, _ items: [String: String]) throws -> URL {
        var parts = URLComponents(
            url: host.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        parts?.queryItems = items
            .sorted { $0.key < $1.key }
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = parts?.url else { throw Failure.shape }
        return url
    }

    /// Whether a failure means the search budget is spent, so a caller can stop
    /// rather than record the titles as missing.
    static func isRateLimited(_ error: Error) -> Bool {
        if case Failure.status(429) = error { return true }
        return false
    }

    private static func get(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else { throw Failure.shape }
        guard (200..<300).contains(http.statusCode) else { throw Failure.status(http.statusCode) }
        return data
    }
}

/// One item of the reader's library change feed: an entry or a list that was
/// added, changed or removed since the stored cursor.
struct BakaChange: Decodable {
    struct Current: Decodable {
        let seriesID: Int?
        let state: String?
        let progressChapter: Double?

        enum CodingKeys: String, CodingKey {
            case state
            case seriesID = "series_id"
            case progressChapter = "progress_chapter"
        }
    }

    let type: String
    let action: String
    let current: Current
}

/// One page of the change feed, with the cursor to continue from.
struct BakaChangesPage: Decodable {
    struct Pagination: Decodable {
        let cursor: String?
        let more: Bool?
    }

    let data: [BakaChange]
    let pagination: Pagination
}

/// MangaBaka ids the app has already worked out for library titles, kept in
/// `UserDefaults` so a launch does not search every title again.
actor BakaIDs {
    static let shared = BakaIDs()
    private static let storageKey = "mangaBakaSeriesIDs"
    private var ids: [String: Int]

    init() {
        ids = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: Int] ?? [:]
    }

    func id(for title: String) -> Int? { ids[title] }

    func remember(_ id: Int, for title: String) {
        guard ids[title] != id else { return }
        ids[title] = id
        UserDefaults.standard.set(ids, forKey: Self.storageKey)
    }
}
