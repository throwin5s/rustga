import AuthenticationServices
import CryptoKit
import Security
import SwiftUI

private enum Tracker: String, CaseIterable, Identifiable {
    case aniList = "AniList", mangaBaka = "MangaBaka"
    var id: String { rawValue }
    var docs: URL {
        URL(string: self == .aniList ? "https://docs.anilist.co/guide/auth/" : "https://mangabaka.org/developers/guides/sign-in-with-oauth")!
    }
}

private struct TrackerAccount: Codable {
    let token: String
    let id: String
    let name: String
}

private struct TrackerTitle: Codable, Identifiable {
    let id: Int
    let title: String
    let detail: String
}

private enum TrackerError: LocalizedError {
    case rejected(Int), invalid, keychain, disconnected
    var errorDescription: String? {
        switch self {
        case .rejected(401), .rejected(403): return "Access was rejected. Reconnect in Settings → Tracking Accounts."
        case .rejected(429): return "The service is rate limiting requests. Try again later."
        case .rejected(let status): return "The service returned HTTP \(status)."
        case .invalid: return "The service returned an unexpected response."
        case .keychain: return "Rustga couldn’t update the Keychain."
        case .disconnected: return "This account is no longer connected."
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

    static func request(_ url: URL, token: String? = nil, body: Any? = nil) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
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
            let data = try await request(url(endpoint, ["series_id": String(series)]), token: account.token)
            let entries = try JSONDecoder().decode(Envelope<[Entry]>.self, from: data).data
            guard chapter > (entries.first?.progress_chapter ?? 0) else { return }
            guard stillConnected() else { throw TrackerError.disconnected }
            var entry: [String: Any] = ["series_id": series, "progress_chapter": chapter]
            if entries.isEmpty { entry["state"] = "reading" }
            let written = try await request(URL(string: endpoint)!, token: account.token, body: [entry])
            guard try JSONDecoder().decode(Envelope<[Written]>.self, from: written).data.first?.series_id == series else { throw TrackerError.invalid }
        }
    }
}

@MainActor
final class TrackingStore: ObservableObject {
    @Published private var accounts: [Tracker: TrackerAccount] = [:]
    @Published private var links: [String: TrackerTitle] = [:]
    @Published private(set) var syncMessages: [String: String] = [:]
    private var pending: Task<Void, Never>?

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

    fileprivate func connect(_ tracker: Tracker, token: String) async throws {
        let account = try await TrackerAPI.account(tracker, token: token)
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
    }

    fileprivate func disconnect(_ tracker: Tracker) throws {
        let status = SecItemDelete(keychainQuery(tracker) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TrackerError.keychain }
        accounts[tracker] = nil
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

    func sync(series: String, chapter: Double, only provider: String? = nil) {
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
                } catch {
                    if current() { syncMessages[statusKey] = "Sync failed: \(error.localizedDescription)" }
                }
            }
        }
    }

    fileprivate func message(_ tracker: Tracker, series: String) -> String? {
        guard let account = accounts[tracker] else { return nil }
        return syncMessages[key(tracker, series, account: account)]
    }
}

struct TrackingAccountsView: View {
    @ObservedObject var tracking: TrackingStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                ForEach(Tracker.allCases) { tracker in
                    TrackingAccountRow(tracking: tracking, tracker: tracker)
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
                Text("Connected as \(name)")
                Button("Disconnect", role: .destructive) {
                    do { try tracking.disconnect(tracker); error = nil }
                    catch { self.error = error.localizedDescription }
                }
            } else {
                Link("Developer setup instructions", destination: tracker.docs)
                if tracker == .aniList {
                    Text("Register an AniList application with the redirect https://anilist.co/api/v2/oauth/pin. Authorize it, then paste the access token shown by AniList into Rustga only.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Register a public Native App with redirect \(TrackerAPI.callback). No client secret is needed. Reconnect when access expires.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField("Application client ID", text: $clientID)
                if tracker == .aniList {
                    let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !id.isEmpty {
                        Link("Authorize on AniList", destination: TrackerAPI.url("https://anilist.co/api/v2/oauth/authorize",
                                                                                 ["client_id": id, "response_type": "token"]))
                    }
                    SecureField("Access token", text: $token)
                }
                Button(busy ? "Connecting…" : "Connect \(tracker.rawValue)", action: connect)
                    .disabled(busy || (tracker == .aniList ? token : clientID).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                Text("Connect in Settings → Tracking Accounts.").foregroundStyle(.secondary)
            } else if let linked = tracking.linked(tracker, series: series) {
                Text(linked.title).font(.headline)
                if let status = tracking.message(tracker, series: series) { Text(status).font(.caption) }
                if let completed {
                    Button("Sync progress now") { tracking.sync(series: series, chapter: completed, only: tracker.rawValue) }
                        .disabled(tracking.message(tracker, series: series) == "Syncing…")
                }
                Button("Unlink series", role: .destructive) { tracking.link(nil, tracker: tracker, series: series) }
            } else {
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
