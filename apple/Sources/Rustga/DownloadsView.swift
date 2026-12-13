import SwiftUI

/// The core's saved library for the selected source: one row per series, with
/// the chapters that are already on disk.
struct DownloadsView: View {
    /// Every source, so the saved list can be read without leaving the tab:
    /// the Browse screen's picker is not on this one.
    let sources: [SourceRow]
    /// The picker here keeps its own copy of the source, so looking through
    /// downloads never moves the Browse tab's source or fetches a grid nobody
    /// asked for.
    let onOpen: (UInt64, Manga, Chapter, [Chapter]) -> Void
    /// The source the tab last asked for, kept so a late load can be adopted.
    private let initialSource: UInt64

    @State private var sourceID: UInt64
    @State private var items: [DownloadedManga] = []
    @State private var loading = true
    @State private var failure: String?

    init(sources: [SourceRow], initialSource: UInt64,
         onOpen: @escaping (UInt64, Manga, Chapter, [Chapter]) -> Void) {
        self.sources = sources
        self.onOpen = onOpen
        self.initialSource = initialSource
        _sourceID = State(initialValue: initialSource)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                sourcePicker
                if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else if let failure {
                    Text(failure)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else if items.isEmpty {
                    empty
                } else {
                    summary
                    ForEach(items) { item in
                        row(item)
                    }
                }
            }
            .padding([.horizontal, .bottom], Layout.edge)
        }
        .scrollIndicators(.never)
        .tabContentInsets()
        .task(id: sourceID) {
            // A tab built before the source list arrives starts at source 0.
            // Adopt a real source before loading, or its saved files stay
            // hidden behind an empty picker.
            if sourceID == 0, let adopted = adoptedSource() {
                sourceID = adopted
                return
            }
            load()
        }
        // Both the Browse tab's choice and the source list can land after this
        // tab was built, so the empty source is filled in whenever either does.
        .onChange(of: initialSource) { _, _ in adoptSourceIfNeeded() }
        .onChange(of: sources.map(\.id)) { _, _ in adoptSourceIfNeeded() }
    }

    /// The source whose downloads are listed; changing it reloads the rows.
    private var sourcePicker: some View {
        HStack(spacing: 8) {
            Text("Source")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Source", selection: $sourceID) {
                ForEach(sources) { source in
                    Text(source.browseOnly ? "\(source.name) · Web" : source.name).tag(source.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(minWidth: 118, maxWidth: 200)
            .disabled(sources.isEmpty)
            Spacer(minLength: 0)
        }
        // A caption above the cards: it steps in by the card's own padding, so
        // it lines up with the inner edge of the cards below, where the
        // chapter chips start.
        .padding(.horizontal, Layout.cardPadding)
    }

    /// The source the tab must start on: the one Browse asked for, or the
    /// first real source when that choice has not arrived yet.
    private func adoptedSource() -> UInt64? {
        if initialSource != 0 { return initialSource }
        return sources.first { !$0.browseOnly }?.id ?? sources.first?.id
    }

    private func adoptSourceIfNeeded() {
        guard sourceID == 0, let adopted = adoptedSource() else { return }
        sourceID = adopted
    }

    /// The picked source's name, for the summary line.
    private var sourceName: String {
        sources.first { $0.id == sourceID }?.name ?? ""
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Nothing saved yet")
                .font(.headline)
            Text("Open a series and press the download button beside a chapter.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, minHeight: 320)
    }

    private var summary: some View {
        HStack {
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Refresh") { load() }
                .buttonStyle(.glass)
                .font(.caption)
        }
        .padding(.horizontal, Layout.cardPadding)
        .padding(.bottom, 2)
    }

    private var subtitle: String {
        let series = items.count == 1 ? "1 series" : "\(items.count) series"
        let chapters = items.reduce(0) { $0 + $1.chapters.count }
        let saved = chapters == 1 ? "1 chapter" : "\(chapters) chapters"
        return sourceName.isEmpty ? "\(series) · \(saved)" : "\(series) · \(saved) · \(sourceName)"
    }

    private func row(_ item: DownloadedManga) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // The library appends each completed download, so the last chapter
            // is the most recent one; the chips below choose any saved chapter.
            Button {
                if let recent = item.chapters.last {
                    onOpen(sourceID, item.manga, recent, readingOrder(item.chapters))
                }
            } label: {
                HStack(alignment: .top, spacing: 14) {
                    CachedCover(url: item.manga.thumbnailURL.flatMap { URL(string: $0) })
                    .frame(width: 56, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.manga.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(2)

                        Text(item.chapters.count == 1 ? "1 chapter saved" : "\(item.chapters.count) chapters saved")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 0)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Read the most recent download")

            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(item.chapters) { chapter in
                        let name = chapter.name.isEmpty ? "Chapter" : chapter.name
                        Button {
                            onOpen(sourceID, item.manga, chapter, readingOrder(item.chapters))
                        } label: {
                            Text(name)
                                .font(.caption)
                                .lineLimit(1)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Read \(name)")
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.never)
        }
        .padding(Layout.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface()
    }

    /// Saved chapters are appended as they are downloaded; the reader needs
    /// them newest first so it can step to the following release.
    private func readingOrder(_ chapters: [Chapter]) -> [Chapter] {
        chapters.sorted {
            let left = $0.number ?? -Float.greatestFiniteMagnitude
            let right = $1.number ?? -Float.greatestFiniteMagnitude
            if left != right { return left > right }
            return $0.url < $1.url
        }
    }

    private func load() {
        guard sourceID != 0 else {
            items = []
            loading = false
            return
        }
        let sourceID = self.sourceID
        loading = true
        failure = nil
        Task {
            do {
                items = try await Task.detached(priority: .utility) {
                    try Core.downloads(sourceID: sourceID)
                }.value
            } catch let error {
                items = []
                failure = error.localizedDescription
            }
            loading = false
        }
    }
}
