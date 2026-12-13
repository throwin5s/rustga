import SwiftUI

/// Finds one title on every reading source, so a MangaBaka recommendation can
/// be opened in the app rather than only viewed.
struct SourceLookupSheet: View {
    let title: String
    /// Why the title was offered, e.g. "Because you read Frieren".
    var note: String? = nil
    /// The MangaBaka page, offered when no reading source has the title.
    var site: URL? = nil
    let sources: [SourceRow]
    /// The source the reader is browsing, searched first.
    let preferring: UInt64
    let onOpen: (UInt64, Manga) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var matches: [Match] = []
    @State private var unavailable: [String] = []
    @State private var searching = true

    private struct Match: Identifiable {
        let source: SourceRow
        let manga: Manga
        var id: String { "\(source.id):\(manga.id)" }
    }

    private var readable: [SourceRow] {
        var ordered = sources.filter { !$0.browseOnly }
        if let first = ordered.first(where: { $0.id == preferring }) {
            ordered = [first] + ordered.filter { $0.id != first.id }
        }
        return ordered
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline).lineLimit(2)
                    Text(note ?? "Reading sources")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 12)
                Button("Done") { dismiss() }
                    .buttonStyle(.glass)
            }
            .padding(.horizontal, Layout.edge)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    if searching && matches.isEmpty {
                        ProgressView("Searching reading sources…")
                            .padding(24)
                    } else if matches.isEmpty {
                        VStack(spacing: 10) {
                            Text(unavailable.count == readable.count && !readable.isEmpty
                                 ? "No reading source could be reached."
                                 : "No reading source has “\(title)”.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            if let site {
                                Link("View on MangaBaka", destination: site)
                                    .font(.callout)
                            }
                        }
                        .padding(24)
                    }
                    if !unavailable.isEmpty && !matches.isEmpty {
                        Text("Couldn’t search: \(unavailable.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, Layout.edge)
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], spacing: 6) {
                    ForEach(matches) { match in
                        Button {
                            onOpen(match.source.id, match.manga)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                CoverCard(manga: match.manga).equatable()
                                Text(match.source.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Layout.cards)
                .padding(.vertical, 16)
            }
        }
        .task(id: title) { await search() }
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 620, minHeight: 520)
        #endif
    }

    private func search() async {
        matches = []
        unavailable = []
        searching = true
        for source in readable {
            guard !Task.isCancelled else { return }
            do {
                let found = try await Task.detached(priority: .userInitiated) {
                    try Core.search(sourceID: source.id, query: title)
                }.value
                guard !Task.isCancelled else { return }
                matches += found.map { Match(source: source, manga: $0) }
            } catch {
                unavailable.append(source.name)
            }
        }
        // An exact title first, then the closest prefix, so the right series is
        // not buried under fuzzy matches.
        matches.sort { lhs, rhs in
            rank(lhs.manga) != rank(rhs.manga) ? rank(lhs.manga) < rank(rhs.manga) : lhs.manga.title < rhs.manga.title
        }
        searching = false
    }

    private func rank(_ manga: Manga) -> Int {
        let wanted = MangaBaka.normalized(title)
        let names = ([manga.title] + manga.altTitles).map(MangaBaka.normalized)
        if names.contains(wanted) { return 0 }
        if names.contains(where: { $0.hasPrefix(wanted) || wanted.hasPrefix($0) }) { return 1 }
        if names.contains(where: { $0.contains(wanted) }) { return 2 }
        return 3
    }
}
