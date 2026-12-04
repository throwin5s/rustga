import AuthenticationServices
import CryptoKit
import Security
import SwiftUI

private enum Tracker: String, CaseIterable, Identifiable {
    case aniList = "AniList", mangaBaka = "MangaBaka"
    var id: String { rawValue }
}

private struct TrackerAccount: Codable {
    let token: String
    let id: String
    let name: String
    /// A MangaBaka personal access token, sent as `x-api-key`, rather than an
    /// OAuth token, which is sent as a bearer.
    var personal: Bool? = nil
}

/// One entry of the reader's own MangaBaka library, as far as linking and the
/// two-way sync need it.
private struct BakaLibraryEntry: Decodable {
    struct Entry: Decodable {
        let progress_chapter: Double?
    }

    let entry: Entry?
    let series: BakaSeries
}

/// One series in the reader's MangaBaka library, for the two-way sync.
struct MangaBakaLibraryRow: Identifiable {
    let id: Int
    let title: String
    let titles: [BakaTitle]
    let type: String?
    let progress: Double?
    /// `merged` means MangaBaka folded this series into another one.
    var state: String? = nil
    /// The series' page on MangaBaka, for the import report.
    var canonicalURL: String? = nil

    var altTitles: [String] { titles.map(\.title) }
}

/// A MangaBaka title lookup, telling a rate limit apart from a title that is
/// simply not in the catalogue.
enum MangaBakaLookup {
    case found(id: Int, title: String)
    case notFound
    case rateLimited
    case failed
}

/// One library write: a raised chapter, or a new plan-to-read entry.
struct MangaBakaUpload {
    let id: Int
    let chapter: Double?
    let state: String?

    var body: [String: Any] {
        var entry: [String: Any] = ["series_id": id]
        if let chapter { entry["progress_chapter"] = chapter }
        if let state { entry["state"] = state }
        return entry
    }
}

/// What one batch write did, from the server's per-row action.
struct MangaBakaWriteSummary {
    let created: Int
    let updated: Int
    let skipped: Int

    var written: Int { created + updated }
}

/// The result of one batch write.
enum MangaBakaWriteResult {
    case wrote(MangaBakaWriteSummary)
    case rateLimited
    case failed
}

private struct TrackerTitle: Codable, Identifiable {
    let id: Int
    let title: String
    let detail: String
}

private enum TrackerError: LocalizedError {
    case rejected(Int), invalid, keychain, disconnected, badToken
    var errorDescription: String? {
        switch self {
        case .rejected(401), .rejected(403): return "Access was rejected. Reconnect in Settings → Tracking Accounts."
        case .rejected(429): return "The service is rate limiting requests. Try again later."
        case .rejected(let status): return "The service returned HTTP \(status)."
        case .invalid: return "The service returned an unexpected response."
        case .keychain: return "Rustga couldn’t update the Keychain."
        case .disconnected: return "This account is no longer connected."
        case .badToken: return "MangaBaka rejected that token. Create a new one and paste it again."
        }
    }
}

private enum TrackerAPI {
    private static let session = URLSession(configuration: .ephemeral)
    static let callback = "rustga-tracking:/oauth"

    static func url(_ base: String, _ items: [String: String]) -> URL {
        var parts = URLComponents(string: base)!
        parts.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        return parts.url!
    }

    static func request(_ url: URL, token: String? = nil, personal: Bool = false, body: Any? = nil) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        if let token {
            // A MangaBaka personal access token travels in x-api-key; OAuth
            // tokens use the bearer header. Sending one as the other is a 401.
            if personal {
                request.setValue(token, forHTTPHeaderField: "x-api-key")
            } else {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await response(request)
    }

    private static func response(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TrackerError.invalid }
        guard (200..<300).contains(http.statusCode) else { throw TrackerError.rejected(http.statusCode) }
        return data
    }

    static func mangaBakaToken(code: String, clientID: String, verifier: String) async throws -> String {
        struct Reply: Decodable { let access_token: String }
        let form = url("https://example.com", ["grant_type": "authorization_code", "code": code,
                                               "client_id": clientID, "redirect_uri": callback, "code_verifier": verifier])
        var request = URLRequest(url: URL(string: "https://mangabaka.org/auth/oauth2/token")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = URLComponents(url: form, resolvingAgainstBaseURL: false)?.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        return try JSONDecoder().decode(Reply.self, from: await response(request)).access_token
    }

    private struct Envelope<T: Decodable>: Decodable { let data: T }

    private static func graph<T: Decodable>(_ query: String, variables: [String: Any] = [:], token: String? = nil) async throws -> T {
        let data = try await request(URL(string: "https://graphql.anilist.co")!, token: token,
                                     body: ["query": query, "variables": variables])
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let errors = object?["errors"] as? [[String: Any]], !errors.isEmpty {
            if let status = errors.first?["status"] as? Int { throw TrackerError.rejected(status) }
            throw TrackerError.invalid
        }
        return try JSONDecoder().decode(Envelope<T>.self, from: data).data
    }

    static func account(_ tracker: Tracker, token: String) async throws -> TrackerAccount {
        switch tracker {
        case .aniList:
            struct Viewer: Decodable { var id: Int; var name: String }
            struct Payload: Decodable { var Viewer: Viewer }
            let result: Payload = try await graph("{ Viewer { id name } }", token: token)
            return TrackerAccount(token: token, id: String(result.Viewer.id), name: result.Viewer.name)
        case .mangaBaka:
            struct User: Decodable { let sub: String; let name: String? }
            let data = try await request(URL(string: "https://mangabaka.org/auth/oauth2/userinfo")!, token: token)
            let user = try JSONDecoder().decode(User.self, from: data)
            return TrackerAccount(token: token, id: user.sub, name: user.name ?? tracker.rawValue)
        }
    }

    /// Signs in with a MangaBaka personal access token. The library endpoint
    /// proves the token works before it is kept; the profile endpoint then
    /// gives the account's real id and name, so links belong to this reader
    /// rather than to "a token".
    static func mangaBakaPAT(token: String) async throws -> TrackerAccount {
        do {
            _ = try await request(
                url("https://api.mangabaka.org/v2/my/library", ["limit": "1"]),
                token: token,
                personal: true
            )
        } catch TrackerError.rejected(401), TrackerError.rejected(403) {
            throw TrackerError.badToken
        }
        struct Profile: Decodable {
            let id: String
            let preferred_username: String?
            let nickname: String?
        }
        if let data = try? await request(
            url("https://api.mangabaka.org/v1/my/profile", [:]),
            token: token,
            personal: true
        ), let profile = try? JSONDecoder().decode(Envelope<Profile>.self, from: data).data {
            return TrackerAccount(
                token: token,
                id: profile.id,
                name: profile.preferred_username ?? profile.nickname ?? "MangaBaka",
                personal: true
            )
        }
        // The profile could not be read; key the links to this token instead of
        // a shared placeholder, so a second account cannot inherit them.
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        return TrackerAccount(token: token, id: "pat-\(digest.prefix(16))", name: "MangaBaka", personal: true)
    }

    /// The reader's whole MangaBaka library, several pages deep, so signing in
    /// can link every series the reader already tracks there in a few requests
    /// instead of a search per series.
    static func mangaBakaLibrary(token: String, personal: Bool) async throws -> [BakaLibraryEntry] {
        var entries: [BakaLibraryEntry] = []
        for page in 1...50 {
            let data = try await request(
                url("https://api.mangabaka.org/v2/my/library", [
                    "limit": "100",
                    "page": String(page),
                ]),
                token: token,
                personal: personal
            )
            let rows = try JSONDecoder().decode(Envelope<[BakaLibraryEntry]>.self, from: data).data
            entries += rows
            if rows.count < 100 { break }
        }
        return entries
    }

    /// One page of the reader's library change feed: what changed since a
    /// stored cursor, with the cursor to continue from. Read-only.
    static func mangaBakaChangesPage(token: String, personal: Bool,
                                     cursor: String?) async throws -> BakaChangesPage {
        var parts = URLComponents(string: "https://api.mangabaka.org/v2/my/library/changes")!
        var items = [URLQueryItem(name: "limit", value: "250")]
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        parts.queryItems = items
        let data = try await request(parts.url!, token: token, personal: personal)
        return try JSONDecoder().decode(BakaChangesPage.self, from: data)
    }

    /// Writes many library entries at once: progress raises, or new entries
    /// that must not touch one the reader already has.
    static func mangaBakaWrite(entries: [[String: Any]], insertOnly: Bool,
                               account: TrackerAccount) async throws -> MangaBakaWriteSummary {
        struct Written: Decodable {
            let series_id: Int
            let action: String
        }
        var parts = URLComponents(string: "https://api.mangabaka.org/v1/my/library/batch")!
        if insertOnly {
            parts.queryItems = [URLQueryItem(name: "insert_only", value: "true")]
        }
        let written = try await request(
            parts.url!,
            token: account.token,
            personal: account.personal == true,
            body: entries
        )
        let rows = try JSONDecoder().decode(Envelope<[Written]>.self, from: written).data
        var created = 0
        var updated = 0
        var skipped = 0
        for row in rows {
            switch row.action {
            case "created": created += 1
            case "updated": updated += 1
            default: skipped += 1
            }
        }
        return MangaBakaWriteSummary(created: created, updated: updated, skipped: skipped)
    }

    static func search(_ tracker: Tracker, title: String) async throws -> [TrackerTitle] {
        switch tracker {
        case .aniList:
            struct Titles: Decodable { let userPreferred: String; let native: String? }
            struct Media: Decodable { let id: Int; let title: Titles; let startDate: Year? }
            struct Year: Decodable { let year: Int? }
            struct Page: Decodable { let media: [Media] }
            struct Payload: Decodable { let Page: Page }
            let result: Payload = try await graph("query ($title: String!) { Page(perPage: 12) { media(type: MANGA, search: $title, isAdult: false) { id title { userPreferred native } startDate { year } } } }", variables: ["title": title])
            return result.Page.media.map { TrackerTitle(id: $0.id, title: $0.title.userPreferred,
                detail: [$0.title.native, $0.startDate?.year.map(String.init)].compactMap { $0 }.joined(separator: " · ")) }
        case .mangaBaka:
            struct Title: Decodable { let title: String; let language: String; let is_primary: Bool? }
            struct Series: Decodable { let id: Int; let titles: [Title]; let state: String; let type: String; let authors: [String]? }
            let data = try await request(url("https://api.mangabaka.org/v2/series/search", ["q": title, "limit": "12", "content_rating": "safe"]))
            let result = try JSONDecoder().decode(Envelope<[Series]>.self, from: data)
            return result.data.compactMap { series in
                guard series.state == "active", series.type != "novel", let name = (series.titles.first { $0.language == "en" && $0.is_primary == true }
                    ?? series.titles.first { $0.language == "en" } ?? series.titles.first(where: { $0.is_primary == true }) ?? series.titles.first)?.title else { return nil }
                return TrackerTitle(id: series.id, title: name, detail: (series.authors ?? []).joined(separator: ", "))
            }
        }
    }

    @MainActor
    static func advance(_ tracker: Tracker, account: TrackerAccount, series: Int, chapter: Double,
                        stillConnected: () -> Bool) async throws {
        switch tracker {
        case .aniList:
            struct Entry: Decodable { let progress: Int? }
            struct Read: Decodable { let Media: Media }
            struct Media: Decodable { let mediaListEntry: Entry? }
            struct Write: Decodable { let SaveMediaListEntry: Entry }
            let target = Int(chapter.rounded(.down))
            guard target > 0 else { return }
            let current: Read = try await graph("query ($id: Int!) { Media(id: $id, type: MANGA) { mediaListEntry { progress } } }",
                                                variables: ["id": series], token: account.token)
            guard target > (current.Media.mediaListEntry?.progress ?? 0) else { return }
            guard stillConnected() else { throw TrackerError.disconnected }
            let status = current.Media.mediaListEntry == nil ? ", status: CURRENT" : ""
            let _: Write = try await graph("mutation ($id: Int!, $progress: Int!) { SaveMediaListEntry(mediaId: $id, progress: $progress\(status)) { progress } }",
                                           variables: ["id": series, "progress": target], token: account.token)
        case .mangaBaka:
            struct Entry: Decodable { let progress_chapter: Double? }
            struct Written: Decodable { let series_id: Int }
            let endpoint = "https://api.mangabaka.org/v1/my/library/batch"
            let data = try await request(url(endpoint, ["series_id": String(series)]), token: account.token,
                                         personal: account.personal == true)
            let entries = try JSONDecoder().decode(Envelope<[Entry]>.self, from: data).data
            guard chapter > (entries.first?.progress_chapter ?? 0) else { return }
            guard stillConnected() else { throw TrackerError.disconnected }
            var entry: [String: Any] = ["series_id": series, "progress_chapter": chapter]
            if entries.isEmpty { entry["state"] = "reading" }
            let written = try await request(URL(string: endpoint)!, token: account.token,
                                            personal: account.personal == true, body: [entry])
            guard try JSONDecoder().decode(Envelope<[Written]>.self, from: written).data.first?.series_id == series else { throw TrackerError.invalid }
        }
    }
}

/// A series as the tracker linker needs it: the id the app uses, the title to
/// match on, and how far the reader has already got.
struct TrackedSeries {
    let series: String
    let title: String
    var altTitles: [String] = []
    var completed: Double? = nil
}

@MainActor
final class TrackingStore: ObservableObject {
    @Published private var accounts: [Tracker: TrackerAccount] = [:]
    @Published private var links: [String: TrackerTitle] = [:]
    @Published private(set) var syncMessages: [String: String] = [:]
    /// What the background linking pass is doing, shown in the tracking sheet.
    @Published private(set) var autoLinkStatus: String?
    private var pending: Task<Void, Never>?
    private var autoLinking = false
    /// The reader's MangaBaka library, read once per launch: linking several
    /// times a day should not re-download it each time.
    private var bakaLibrary: (account: String, rows: [BakaLibraryEntry])?
    private static let attemptedKey = "trackingAutoLinkAttempted"
    private static let backfilledKey = "trackingBackfilledChapters"

    init() {
        for tracker in Tracker.allCases {
            var query = keychainQuery(tracker)
            query[kSecReturnData as String] = true
            var value: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data {
                accounts[tracker] = try? JSONDecoder().decode(TrackerAccount.self, from: data)
            }
        }
        if let data = UserDefaults.standard.data(forKey: "trackingSeriesLinks") {
            links = (try? JSONDecoder().decode([String: TrackerTitle].self, from: data)) ?? [:]
        }
    }

    private func keychainQuery(_ tracker: Tracker) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Rustga Tracking",
         kSecAttrAccount as String: tracker.rawValue, kSecUseDataProtectionKeychain as String: true]
    }

    fileprivate func name(_ tracker: Tracker) -> String? { accounts[tracker]?.name }

    /// The services currently signed in, so the app can start linking as soon
    /// as one is connected.
    var connectedNames: [String] {
        Tracker.allCases.filter { accounts[$0] != nil }.map(\.rawValue)
    }

    fileprivate func connect(_ tracker: Tracker, token: String) async throws {
        try store(try await TrackerAPI.account(tracker, token: token), for: tracker)
    }

    /// Signs in with a MangaBaka personal access token: one paste, no
    /// application registration, and the token is checked before it is saved.
    func connectMangaBaka(token: String) async throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try store(try await TrackerAPI.mangaBakaPAT(token: trimmed), for: .mangaBaka)
    }

    private func store(_ account: TrackerAccount, for tracker: Tracker) throws {
        let data = try JSONEncoder().encode(account)
        let query = keychainQuery(tracker)
        let attributes = [kSecValueData as String: data]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            var item = query.merging(attributes) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw TrackerError.keychain }
        } else if updated != errSecSuccess { throw TrackerError.keychain }
        accounts[tracker] = account
        if tracker == .mangaBaka { bakaLibrary = nil }
    }

    fileprivate func disconnect(_ tracker: Tracker) throws {
        let status = SecItemDelete(keychainQuery(tracker) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TrackerError.keychain }
        accounts[tracker] = nil
        if tracker == .mangaBaka { bakaLibrary = nil }
    }

    private func key(_ tracker: Tracker, _ series: String, account: TrackerAccount) -> String {
        let digest = SHA256.hash(data: Data(account.id.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(tracker.rawValue):\(digest):\(series)"
    }

    fileprivate func linked(_ tracker: Tracker, series: String) -> TrackerTitle? {
        guard let account = accounts[tracker] else { return nil }
        return links[key(tracker, series, account: account)]
    }

    fileprivate func link(_ title: TrackerTitle?, tracker: Tracker, series: String) {
        guard let account = accounts[tracker] else { return }
        links[key(tracker, series, account: account)] = title
        if let data = try? JSONEncoder().encode(links) { UserDefaults.standard.set(data, forKey: "trackingSeriesLinks") }
    }

    func sync(series: String, chapter: Double, only provider: String? = nil,
              onFinish: ((String, Bool) -> Void)? = nil) {
        guard chapter.isFinite, chapter > 0, chapter <= 10_000 else { return }
        let targets = Tracker.allCases.compactMap { tracker -> (Tracker, TrackerAccount, TrackerTitle)? in
            guard provider == nil || provider == tracker.rawValue,
                  let account = accounts[tracker], let title = linked(tracker, series: series) else { return nil }
            return (tracker, account, title)
        }
        guard !targets.isEmpty else { return }
        let previous = pending
        pending = Task {
            await previous?.value
            for (tracker, account, title) in targets {
                let statusKey = key(tracker, series, account: account)
                @MainActor func current() -> Bool {
                    accounts[tracker]?.token == account.token && linked(tracker, series: series)?.id == title.id
                }
                guard current() else { continue }
                syncMessages[statusKey] = "Syncing…"
                do {
                    try await TrackerAPI.advance(tracker, account: account, series: title.id, chapter: chapter, stillConnected: current)
                    if current() { syncMessages[statusKey] = "Progress up to date" }
                    onFinish?(statusKey, true)
                } catch {
                    if current() { syncMessages[statusKey] = "Sync failed: \(error.localizedDescription)" }
                    onFinish?(statusKey, false)
                }
            }
        }
    }

    fileprivate func message(_ tracker: Tracker, series: String) -> String? {
        guard let account = accounts[tracker] else { return nil }
        return syncMessages[key(tracker, series, account: account)]
    }

    /// Links the reader's saved and read series to every connected service, so
    /// signing in is all tracking needs. MangaBaka's own library is read once
    /// and matched by title; anything it does not explain is searched for an
    /// exact title, a few at a time to stay inside the search rate limit.
    func autoLink(entries: [TrackedSeries]) {
        let local = entries.filter {
            !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let connected = Tracker.allCases.filter { accounts[$0] != nil }
        guard !local.isEmpty, !connected.isEmpty, !autoLinking else { return }
        autoLinking = true
        autoLinkStatus = "Linking your series…"
        Task {
            defer { autoLinking = false }
            var linked = 0
            for tracker in connected {
                linked += await linkMissing(tracker, local)
            }
            autoLinkStatus = linked > 0
                ? "Linked \(linked) series automatically."
                : "No new series to link."
        }
    }

    private func linkMissing(
        _ tracker: Tracker,
        _ local: [TrackedSeries]
    ) async -> Int {
        var count = 0
        if tracker == .mangaBaka, let account = accounts[tracker] {
            count += await linkFromMangaBakaLibrary(account, local)
        }
        let remaining = local.filter { linked(tracker, series: $0.series) == nil }
        var backfilled = 0
        // An exact title search for what the library did not explain. Failed
        // attempts are remembered for a week so a launch does not spend its
        // search budget on the same misses again.
        var attempted = Self.attempted()
        var recorded = false
        var searched = 0
        for entry in remaining where searched < 12 {
            let attemptKey = "\(tracker.rawValue):\(MangaBaka.normalized(entry.title))"
            if let last = attempted[attemptKey], Date().timeIntervalSince(last) < 7 * 24 * 3600 {
                continue
            }
            searched += 1
            do {
                let match = try await exactMatch(tracker, title: entry.title, altTitles: entry.altTitles)
                attempted[attemptKey] = Date()
                recorded = true
                if let match {
                    link(match, tracker: tracker, series: entry.series)
                    count += 1
                }
            } catch TrackerError.rejected(429) {
                // Out of search budget: stop, and do not remember these titles
                // as misses they never were.
                break
            } catch where MangaBaka.isRateLimited(error) {
                break
            } catch {
                continue
            }
            try? await Task.sleep(for: .milliseconds(2100))
        }
        if recorded { Self.rememberAttempts(attempted) }

        // Bring linked series up to date with chapters already read, a few per
        // pass. A marker per series lets later passes continue rather than
        // re-reading the same ones.
        for entry in local {
            guard linked(tracker, series: entry.series) != nil else { continue }
            backfill(entry, tracker: tracker, count: &backfilled)
        }
        return count
    }

    /// Links every series the reader already has on MangaBaka. One library
    /// read replaces a search per series and gets the ids exactly right.
    private func linkFromMangaBakaLibrary(
        _ account: TrackerAccount,
        _ local: [TrackedSeries]
    ) async -> Int {
        guard let library = await loadBakaLibrary(account) else { return 0 }
        var byTitle: [String: BakaSeries] = [:]
        for row in library {
            for title in row.series.titles {
                byTitle[MangaBaka.normalized(title.title)] = row.series
            }
        }
        var count = 0
        for entry in local {
            guard linked(.mangaBaka, series: entry.series) == nil else { continue }
            let names = ([entry.title] + entry.altTitles).map(MangaBaka.normalized)
            guard let series = names.lazy.compactMap({ byTitle[$0] }).first else { continue }
            link(
                TrackerTitle(id: series.id, title: series.name, detail: "MangaBaka"),
                tracker: .mangaBaka,
                series: entry.series
            )
            count += 1
        }
        return count
    }

    /// Pushes a series' last completed chapter once it is linked, a few per
    /// pass, so signing in does not leave the reader's progress behind. The
    /// pushed chapter is remembered only after the sync succeeds, so a failed
    /// one is tried again on a later pass.
    private func backfill(_ entry: TrackedSeries, tracker: Tracker, count: inout Int) {
        guard count < 12, let completed = entry.completed, completed > 0 else { return }
        var pushed = Self.backfilled()
        let key = "\(tracker.rawValue):\(entry.series)"
        guard completed > (pushed[key] ?? 0) else { return }
        pushed[key] = completed
        count += 1
        Self.rememberBackfilled(pushed)
        sync(series: entry.series, chapter: completed, only: tracker.rawValue) { [weak self] _, ok in
            guard !ok else { return }
            self?.forgetBackfill(key)
        }
    }

    /// A sync that failed should not count as pushed, so the next pass retries
    /// it.
    private func forgetBackfill(_ key: String) {
        var pushed = Self.backfilled()
        pushed[key] = nil
        Self.rememberBackfilled(pushed)
    }

    private static func backfilled() -> [String: Double] {
        guard let data = UserDefaults.standard.data(forKey: backfilledKey),
              let decoded = try? JSONDecoder().decode([String: Double].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func rememberBackfilled(_ value: [String: Double]) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: backfilledKey)
        }
    }

    /// The reader's MangaBaka library, read once per launch for automatic
    /// linking. An explicit sync reads it fresh instead.
    private func loadBakaLibrary(_ account: TrackerAccount) async -> [BakaLibraryEntry]? {
        if let cached = bakaLibrary, cached.account == account.id { return cached.rows }
        guard let rows = try? await TrackerAPI.mangaBakaLibrary(
            token: account.token,
            personal: account.personal == true
        ) else { return nil }
        bakaLibrary = (account.id, rows)
        return rows
    }

    // MARK: - Two-way library sync

    var isMangaBakaConnected: Bool { accounts[.mangaBaka] != nil }

    /// The reader's MangaBaka library as it is now, for an explicit sync.
    func mangaBakaLibraryRows() async -> [MangaBakaLibraryRow]? {
        guard let account = accounts[.mangaBaka],
              let rows = try? await TrackerAPI.mangaBakaLibrary(
                  token: account.token,
                  personal: account.personal == true
              )
        else { return nil }
        bakaLibrary = (account.id, rows)
        return rows.map { row in
            MangaBakaLibraryRow(
                id: row.series.id,
                title: row.series.name,
                titles: row.series.titles,
                type: row.series.type,
                progress: row.entry?.progress_chapter,
                state: row.series.state,
                canonicalURL: row.series.canonicalURL
            )
        }
    }

    /// The signed-in MangaBaka account, for keying the import ledger to it.
    var mangaBakaAccountID: String? { accounts[.mangaBaka]?.id }

    /// One page of the MangaBaka change feed, for the incremental import.
    func mangaBakaChangesPage(cursor: String?) async -> BakaChangesPage? {
        guard let account = accounts[.mangaBaka] else { return nil }
        return try? await TrackerAPI.mangaBakaChangesPage(
            token: account.token,
            personal: account.personal == true,
            cursor: cursor
        )
    }

    /// The MangaBaka id each local series is already linked to.
    func mangaBakaLinks(for series: [String]) -> [String: Int] {
        guard let account = accounts[.mangaBaka] else { return [:] }
        var found: [String: Int] = [:]
        for id in series {
            if let title = links[key(.mangaBaka, id, account: account)] {
                found[id] = title.id
            }
        }
        return found
    }

    /// Links an imported or uploaded local series to its MangaBaka series.
    func saveMangaBakaLink(_ id: Int, title: String, series: String) {
        link(TrackerTitle(id: id, title: title, detail: "MangaBaka"), tracker: .mangaBaka, series: series)
    }

    /// The MangaBaka series for a title that is not in the reader's library
    /// yet, used when uploading a series MangaBaka does not know about.
    func findMangaBakaID(title: String, altTitles: [String]) async -> MangaBakaLookup {
        do {
            guard let series = try await MangaBaka.exactMatch(title: title, altTitles: altTitles) else {
                return .notFound
            }
            return .found(id: series.id, title: series.name)
        } catch where MangaBaka.isRateLimited(error) {
            return .rateLimited
        } catch {
            return .failed
        }
    }

    /// Writes a batch of library entries, so uploading a whole library costs
    /// one request per hundred series instead of two per series.
    func uploadMangaBaka(_ entries: [MangaBakaUpload], insertOnly: Bool) async -> MangaBakaWriteResult {
        guard let account = accounts[.mangaBaka] else { return .failed }
        guard !entries.isEmpty else {
            return .wrote(MangaBakaWriteSummary(created: 0, updated: 0, skipped: 0))
        }
        do {
            let summary = try await TrackerAPI.mangaBakaWrite(
                entries: entries.map(\.body),
                insertOnly: insertOnly,
                account: account
            )
            bakaLibrary = nil
            return .wrote(summary)
        } catch TrackerError.rejected(let status) where status == 429 {
            return .rateLimited
        } catch {
            return .failed
        }
    }

    /// Throws on a failed request, so a network error is never mistaken for a
    /// title the service does not have.
    private func exactMatch(_ tracker: Tracker, title: String, altTitles: [String]) async throws -> TrackerTitle? {
        if tracker == .mangaBaka {
            guard let series = try await MangaBaka.exactMatch(title: title, altTitles: altTitles) else { return nil }
            return TrackerTitle(id: series.id, title: series.name, detail: "MangaBaka")
        }
        let wanted = Set(([title] + altTitles).map(MangaBaka.normalized))
        let results = try await TrackerAPI.search(tracker, title: title)
        return results.first { wanted.contains(MangaBaka.normalized($0.title)) }
    }

    /// Links one series by exact title, for the series page's one-tap option
    /// and for the moment a tracker is signed in there.
    fileprivate func linkAutomatically(
        _ tracker: Tracker,
        series: String,
        title: String,
        altTitles: [String] = [],
        completed: Double? = nil
    ) {
        guard accounts[tracker] != nil, linked(tracker, series: series) == nil else { return }
        Task {
            guard let match = try? await exactMatch(tracker, title: title, altTitles: altTitles) else { return }
            link(match, tracker: tracker, series: series)
            if let completed, completed > 0 {
                var used = 0
                backfill(
                    TrackedSeries(series: series, title: title, altTitles: altTitles, completed: completed),
                    tracker: tracker,
                    count: &used
                )
            }
        }
    }

    private static func attempted() -> [String: Date] {
        guard let data = UserDefaults.standard.data(forKey: attemptedKey),
              let decoded = try? JSONDecoder().decode([String: Date].self, from: data)
        else { return [:] }
        return decoded
    }

    private static func rememberAttempts(_ value: [String: Date]) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: attemptedKey)
        }
    }
}

/// The one-field MangaBaka sign-in: a token from an ordinary account, with no
/// application to register. Used in Settings and on a series page, so tracking
/// can start wherever the reader is.
struct MangaBakaSignIn: View {
    @ObservedObject var tracking: TrackingStore
    /// Runs after a successful sign-in, so a series page can link itself.
    var onSignedIn: (() -> Void)? = nil

    @State private var token = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Sign in with your MangaBaka account. Create a personal access token and paste it here; no application or client ID needed.")
                .font(.caption).foregroundStyle(.secondary)
            Link("Get a token from MangaBaka", destination: MangaBaka.tokenPage)
            SecureField("Personal access token (mb-…)", text: $token)
            Button(busy ? "Signing in…" : "Sign in") { signIn() }
                .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let error {
                Text(error).foregroundStyle(.red).font(.caption)
            }
        }
    }

    private func signIn() {
        busy = true
        error = nil
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            do {
                try await tracking.connectMangaBaka(token: token)
                self.token = ""
                onSignedIn?()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct TrackingAccountsView: View {
    @ObservedObject var tracking: TrackingStore
    @ObservedObject var libraryStore: LibraryStore
    @ObservedObject var importer: MangaBakaImporter
    let sources: [SourceRow]
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                ForEach(Tracker.allCases) { tracker in
                    TrackingAccountRow(tracking: tracking, tracker: tracker)
                }
                if tracking.isMangaBakaConnected {
                    MangaBakaSyncView(tracking: tracking, libraryStore: libraryStore,
                                     importer: importer, sources: sources)
                }
                if let status = tracking.autoLinkStatus {
                    Section {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Tracking Accounts")
            .toolbar { Button("Done") { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 470)
        #endif
    }
}

private struct TrackingAccountRow: View {
    @ObservedObject var tracking: TrackingStore
    let tracker: Tracker
    @Environment(\.webAuthenticationSession) private var authenticate
    @State private var clientID = ""
    @State private var token = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section(tracker.rawValue) {
            if let name = tracking.name(tracker) {
                Text("Connected to \(name)")
                Text(tracker == .mangaBaka
                     ? "Tracking is on: your saved and read series are linked automatically, and progress syncs as you read."
                     : "Progress syncs to linked series as you read.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Disconnect", role: .destructive) {
                    do { try tracking.disconnect(tracker); error = nil }
                    catch { self.error = error.localizedDescription }
                }
            } else if tracker == .mangaBaka {
                // The shortest sign-in there is: a token from an ordinary
                // MangaBaka account, with no application to register.
                MangaBakaSignIn(tracking: tracking)
                DisclosureGroup("Use OAuth with your own client ID") {
                    Text("Register a public Native App with redirect \(TrackerAPI.callback). No client secret is needed.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Application client ID", text: $clientID)
                    Button(busy ? "Connecting…" : "Connect with OAuth", action: connect)
                        .disabled(busy || clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Link("Developer setup instructions", destination: URL(string: "https://docs.anilist.co/guide/auth/")!)
                Text("Register an AniList application with the redirect https://anilist.co/api/v2/oauth/pin. Authorize it, then paste the access token shown by AniList into Rustga only.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Application client ID", text: $clientID)
                let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty {
                    Link("Authorize on AniList", destination: TrackerAPI.url("https://anilist.co/api/v2/oauth/authorize",
                                                                             ["client_id": id, "response_type": "token"]))
                }
                SecureField("Access token", text: $token)
                Button(busy ? "Connecting…" : "Connect AniList", action: connect)
                    .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        }
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                var access = token.trimmingCharacters(in: .whitespacesAndNewlines)
                if tracker == .mangaBaka {
                    let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
                    let state = UUID().uuidString
                    let verifier = UUID().uuidString + UUID().uuidString
                    let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: "=", with: "")
                    let start = TrackerAPI.url("https://mangabaka.org/auth/oauth2/authorize", ["client_id": id, "state": state,
                        "redirect_uri": TrackerAPI.callback, "response_type": "code", "scope": "openid profile library.read library.write",
                        "code_challenge": challenge, "code_challenge_method": "S256"])
                    let result = try await authenticate.authenticate(using: start, callbackURLScheme: "rustga-tracking")
                    guard result.scheme == "rustga-tracking", result.host == nil, result.path == "/oauth",
                          let items = URLComponents(url: result, resolvingAgainstBaseURL: false)?.queryItems,
                          items.filter({ $0.name == "state" }).map(\.value) == [state],
                          let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else { throw TrackerError.invalid }
                    access = try await TrackerAPI.mangaBakaToken(code: code, clientID: id, verifier: verifier)
                }
                try await tracking.connect(tracker, token: access)
                token = ""
            } catch let auth as ASWebAuthenticationSessionError where auth.code == .canceledLogin {
                return
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct SeriesTrackingView: View {
    @ObservedObject var tracking: TrackingStore
    let series: String
    let title: String
    let completed: Double?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if tracking.name(.mangaBaka) == nil {
                    Section("Start tracking") {
                        MangaBakaSignIn(tracking: tracking) {
                            tracking.linkAutomatically(.mangaBaka, series: series, title: title,
                                                       completed: completed)
                        }
                    }
                }
                ForEach(Tracker.allCases) { tracker in
                    TrackerSeriesRow(tracking: tracking, tracker: tracker, series: series, title: title, completed: completed)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Track Series")
            .toolbar { Button("Done") { dismiss() } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }
}

private struct TrackerSeriesRow: View {
    @ObservedObject var tracking: TrackingStore
    let tracker: Tracker
    let series: String
    let title: String
    let completed: Double?
    @State private var query = ""
    @State private var results: [TrackerTitle]?
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section(tracker.rawValue) {
            if tracking.name(tracker) == nil {
                Text(tracker == .mangaBaka
                     ? "Sign in above to start tracking this series."
                     : "Connect in Settings → Tracking Accounts.")
                    .foregroundStyle(.secondary)
            } else if let linked = tracking.linked(tracker, series: series) {
                Text(linked.title).font(.headline)
                if let status = tracking.message(tracker, series: series) { Text(status).font(.caption) }
                if let completed {
                    Button("Sync progress now") { tracking.sync(series: series, chapter: completed, only: tracker.rawValue) }
                        .disabled(tracking.message(tracker, series: series) == "Syncing…")
                }
                Button("Unlink series", role: .destructive) { tracking.link(nil, tracker: tracker, series: series) }
            } else {
                Button("Link automatically") {
                    tracking.linkAutomatically(tracker, series: series, title: title,
                                               completed: completed)
                }
                .disabled(busy)
                Text("Choose the exact series. Rustga sends completed chapter numbers to linked services.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Search title", text: $query).onSubmit(search)
                Button(busy ? "Searching…" : "Search \(tracker.rawValue)", action: search).disabled(busy)
                if let results {
                    if results.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                    ForEach(results) { item in
                        Button {
                            tracking.link(item, tracker: tracker, series: series)
                            self.results = nil
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                Text(item.detail.isEmpty ? "Entry \(item.id)" : "\(item.detail) · Entry \(item.id)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red).font(.caption) }
            }
        }
        .onAppear { if query.isEmpty { query = title } }
    }

    private func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !term.isEmpty else { return }
        busy = true
        error = nil
        results = nil
        Task {
            defer { busy = false }
            do { results = try await TrackerAPI.search(tracker, title: term) }
            catch { self.error = error.localizedDescription }
        }
    }
}
