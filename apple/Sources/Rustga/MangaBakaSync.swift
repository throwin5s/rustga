import SwiftUI

/// Uploads the reader's own library to MangaBaka.
///
/// Linking saved and read series and raising MangaBaka to any chapter read
/// further here; a saved series with no progress becomes a plan-to-read entry.
/// This direction only ever raises progress, never lowers it, and never
/// changes the state of an entry MangaBaka already has. Importing lives in
/// `MangaBakaImport` and only ever reads MangaBaka.
@MainActor
final class MangaBakaSync: ObservableObject {
    let tracking: TrackingStore
    let libraryStore: LibraryStore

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

    init(tracking: TrackingStore, libraryStore: LibraryStore) {
        self.tracking = tracking
        self.libraryStore = libraryStore
    }

    func cancel() {
        work?.cancel()
        status = "Stopping…"
    }

    func uploadLibrary() {
        guard !busy else { return }
        busy = true
        summary = nil
        status = "Starting…"
        work = Task {
            await runUpload()
            if Task.isCancelled {
                summary = "Stopped. Run it again to continue."
            }
            status = nil
            busy = false
            work = nil
        }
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

    // MARK: Library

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
}

/// The import and upload controls, shown under the MangaBaka account.
struct MangaBakaSyncView: View {
    @ObservedObject var tracking: TrackingStore
    @ObservedObject var libraryStore: LibraryStore
    @ObservedObject var importer: MangaBakaImporter
    let sources: [SourceRow]
    @AppStorage("discoverPreferredSource") private var preferredSource = ""
    @AppStorage(BakaAutoImport.key) private var autoImport = true
    @StateObject private var sync: MangaBakaSync
    @State private var showReport = false

    init(tracking: TrackingStore, libraryStore: LibraryStore,
         importer: MangaBakaImporter, sources: [SourceRow]) {
        self.tracking = tracking
        self.libraryStore = libraryStore
        self.importer = importer
        self.sources = sources
        _sync = StateObject(wrappedValue: MangaBakaSync(tracking: tracking,
                                                        libraryStore: libraryStore))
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

    private var sourceID: UInt64 { UInt64(preferredSource) ?? 0 }

    var body: some View {
        Section("MangaBaka library") {
            Text("Import adds MangaBaka series you do not have yet from \(preferredName) (or another source when it has no match) and marks every chapter MangaBaka has recorded as read. It only reads MangaBaka, only adds on your side, and lists anything it could not do in the report, where you can pick that series by hand. A series it misses is tried again on the next run. Upload sends saved series and any chapter you have read further here.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle("Import automatically", isOn: $autoImport)
            Text("Checks when the app opens or comes back to the front, at most every 30 minutes. Chapters already read here are never removed.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                importer.run(mode: .preview, preferredSource: sourceID)
            } label: {
                Label("Preview import (no changes)", systemImage: "eye")
            }
            .disabled(importer.busy || sync.busy)

            Button {
                importer.run(mode: .manual, preferredSource: sourceID)
            } label: {
                Label("Import from MangaBaka", systemImage: "square.and.arrow.down")
            }
            .disabled(importer.busy || sync.busy)

            Button {
                sync.uploadLibrary()
            } label: {
                Label("Upload to MangaBaka", systemImage: "square.and.arrow.up")
            }
            .disabled(importer.busy || sync.busy)

            if importer.busy || sync.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(importer.busy ? (importer.status ?? "Working…") : (sync.status ?? "Working…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Button("Cancel") {
                        if importer.busy { importer.cancel() } else { sync.cancel() }
                    }
                }
            } else if let summary = sync.summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let report = importer.report {
                Button {
                    showReport = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.headline)
                        Text("Last run \(report.startedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .sheet(isPresented: $showReport) {
            MangaBakaReportView(importer: importer, preferredSource: sourceID)
        }
    }
}
