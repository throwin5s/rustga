import CryptoKit
import Foundation

/// What a source answered recently, kept on disk so a screen opens on the last
/// answer instead of on a spinner while the same answer is fetched again.
///
/// The reader always asks the source again; this only fills the gap. Keys name
/// the kind of answer and what it was for — `details:<source>:<url>`,
/// `popular:<source>`, `sections:<source>:<window>` — and each answer is one
/// JSON file named by its digest.
actor SourceCache {
    static let shared = SourceCache()

    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        directory = base.appendingPathComponent("rustga-source-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The answer stored for `key`, or nil when there is none this version can
    /// read; an unreadable file is dropped so it is fetched once more.
    func value<T: Decodable>(_ type: T.Type, for key: String) -> T? {
        let url = file(for: key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let value = try? decoder.decode(type, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return value
    }

    func store<T: Encodable>(_ value: T, for key: String) {
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: file(for: key), options: .atomic)
        trim()
    }

    /// Forgets every answer, for the settings screen's cache button.
    func clear() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Files kept before the oldest are dropped. This is a cache, not the
    /// library: a few hundred answers cover every screen the reader opens.
    private static let maxFiles = 400

    private func trim() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ), files.count > Self.maxFiles else { return }
        let oldest = files.sorted {
            let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date.distantPast
            let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? Date.distantPast
            return left < right
        }
        for file in oldest.prefix(files.count - Self.maxFiles) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func file(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest)
    }
}
