import SwiftUI
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Series page: details from the source, then the chapter list. Each chapter can
/// be saved through the core's download worker while the page stays responsive.
struct SeriesView: View {
    let manga: Manga
    let sourceID: UInt64
    /// Reading positions and bookmarks, shared with the rest of the app so a
    /// bookmark here shows up in the Library at once.
    @ObservedObject var library: LibraryStore
    /// The name of the source this series came from, which the library used to
    /// repeat under every cover.
    let sourceName: String?
    /// On macOS the cover is the shared element between the grid and this page.
    let hero: Namespace.ID?
    let progress: ReadingProgress?
    /// Marks one chapter read or unread; the host keeps that in the history.
    let onReadState: (Chapter, Bool) -> Void
    /// Marks a run of chapters in one change, for mark-all, mark-previous and
    /// the selection mode.
    let onReadStateMany: ([Chapter], Bool) -> Void
    let onTrack: () -> Void
    let onOpen: (Chapter, [Chapter]) -> Void
    let onBack: () -> Void
    let siteCheckVersion: Int
    let onSiteCheck: () -> Void
    /// Called when a load is refused for a site check, so the host can try the
    /// check off screen before asking the user to open it.
    let onCheckNeeded: (String) -> Void

    @State private var detail: Manga?
    @State private var chapters: [Chapter] = []
    @State private var message: String?
    @State private var loading = true
    @State private var reloading = false
    /// Keeps one release per chapter number; the alternative versions stay
    /// available by turning this off.
    @AppStorage("hideDuplicateReleases") private var hideDuplicates = true
    @AppStorage("hideCombinedChapters") private var hideCombinedChapters = true
    @AppStorage("seriesCoverArtTheme") private var coverArtTheme = false
    @State private var sortAscending = false
    @State private var descriptionExpanded = false
    /// A long title can be tapped to show all of it, and tapped again to put
    /// it back to its few lines.
    @State private var titleExpanded = false
    @State private var unreadOnly = false
    @State private var downloadedOnly = false
    @State private var loadedSavedChapters = false
    @State private var scanlatorFilter: Set<String> = []
    /// The group whose release opens for each chapter, when one was picked.
    @State private var preferredScanlator: String?
    @State private var refreshing = false
    /// Chapters picked out with "Select Chapters", and the mode itself. Read
    /// state is not a checkbox on every row: a chapter is read by reading it,
    /// or from the row's menu, the way Aidoku does it.
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var showCategories = false

    @State private var savedChapters: Set<String> = []
    /// Reading time lives in one store, shared with the stats screen, so this
    /// page follows a session that ends while it is open.
    @ObservedObject private var stats = ReadingStats.shared
    /// What the last library update found, shared the way the Library's
    /// History tab keeps it, so a found chapter can be marked on its row.
    @ObservedObject private var updater = LibraryUpdater.shared
    @State private var run: DownloadRun?
    @State private var queuedDownloads: [Chapter] = []
    @State private var failedDownloads: [Chapter] = []
    @State private var downloadNote: String?
    @State private var downloadFailure: String?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The square actions share the read button's height, so they grow with it
    /// when the text size does — up to a point, or the row becomes a circle.
    @ScaledMetric(relativeTo: .headline) private var scaledActionSize: CGFloat = 42

    private var actionSize: CGFloat { min(scaledActionSize, 56) }

    /// The chapter being saved and, once the core has started it, the job id.
    private struct DownloadRun {
        let chapterURL: String
        var job: UInt64?
        var progress: Double?
        var cancelled = false
    }

    init(
        manga: Manga,
        sourceID: UInt64,
        library: LibraryStore,
        sourceName: String? = nil,
        hero: Namespace.ID? = nil,
        progress: ReadingProgress?,
        onReadState: @escaping (Chapter, Bool) -> Void,
        onReadStateMany: @escaping ([Chapter], Bool) -> Void,
        siteCheckVersion: Int = 0,
        onSiteCheck: @escaping () -> Void = {},
        onCheckNeeded: @escaping (String) -> Void = { _ in },
        onTrack: @escaping () -> Void,
        onOpen: @escaping (Chapter, [Chapter]) -> Void,
        onBack: @escaping () -> Void
    ) {
        self.manga = manga
        self.sourceID = sourceID
        self.library = library
        self.sourceName = sourceName
        self.hero = hero
        self.progress = progress
        self.onReadState = onReadState
        self.onReadStateMany = onReadStateMany
        self.onTrack = onTrack
        self.onOpen = onOpen
        self.onBack = onBack
        self.siteCheckVersion = siteCheckVersion
        self.onSiteCheck = onSiteCheck
        self.onCheckNeeded = onCheckNeeded
    }

    private var shown: Manga { detail ?? manga }

    private var bookmark: SavedManga { SavedManga(sourceID: sourceID, manga: manga) }

    private var isSaved: Bool { library.isSaved(sourceID: sourceID, manga: manga) }

    /// Reading keys the last update run found in this series. Numbered
    /// releases share a key, so the row that is shown carries the marker
    /// whichever group it came from, and a series never scanned has none.
    private var newChapterKeys: Set<String> {
        Set(updater.newChapters
            .filter { $0.seriesID == bookmark.id }
            .map(\.chapter.readingKey))
    }

    /// Saves the series as the page shows it — with the author, description and
    /// status its details brought — not the thinner listing it was opened from.
    private func toggleBookmark() {
        library.toggleBookmark(sourceID: sourceID, manga: shown)
    }

    /// Sources can list the same chapter number from several groups. When one
    /// release is shown per number, official uploads win before scanlations.
    /// Chapters with no number are left alone because they cannot be matched
    /// reliably.
    private var visibleChapters: [Chapter] {
        let list = unreadOnly ? chapterListCandidates.filter { !hasRead($0) } : chapterListCandidates
        return (hideDuplicates ? Self.preferredReleases(list, preferring: effectivePreference) : list)
            .sorted(by: chapterOrder)
    }

    private var releases: [Chapter] {
        hideCombinedChapters ? chapters.filter { !$0.isCombinedRelease } : chapters
    }

    private var chapterListCandidates: [Chapter] {
        releases.filter { chapter in
            (!downloadedOnly || savedChapters.contains(chapter.url)) &&
                (scanlatorFilter.isEmpty || scanlatorFilter.contains(scanlatorName(chapter) ?? ""))
        }
    }

    private func hasRead(_ chapter: Chapter) -> Bool {
        progress?.completedChapters?.contains(chapter.readingKey) == true
    }


    private var nextUnreadDownload: Chapter? {
        guard loadedSavedChapters else { return nil }
        let savedKeys = Set(chapters.lazy.filter { savedChapters.contains($0.url) }.map(\.readingKey))
        let oldestFirst = Array(Self.newestFirst(Self.preferredReleases(releases, preferring: effectivePreference)).reversed())
        let start = progress.flatMap { current in
            oldestFirst.firstIndex { $0.readingKey == current.chapter.readingKey }
        } ?? oldestFirst.startIndex
        return oldestFirst[start...].first { !hasRead($0) && !savedKeys.contains($0.readingKey) }
    }

    static func preferredReleases(_ chapters: [Chapter], preferring scanlator: String? = nil) -> [Chapter] {
        let wanted = scanlator?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var best: [Float: Chapter] = [:]
        var unnumbered: [Chapter] = []
        for chapter in chapters {
            guard let number = chapter.number else {
                unnumbered.append(chapter)
                continue
            }
            if let current = best[number],
               choiceRank(current, preferring: wanted) <= choiceRank(chapter, preferring: wanted) { continue }
            best[number] = chapter
        }
        return Array(best.values) + unnumbered
    }

    /// A release from the group chosen for the series outranks every other
    /// release of the same chapter number; the automatic order decides the rest.
    private static func choiceRank(_ chapter: Chapter, preferring wanted: String?) -> Int {
        if let wanted, scanlatorName(chapter)?.lowercased() == wanted { return -1 }
        return releaseRank(chapter)
    }

    /// Releases hidden by "One release per chapter", keyed by chapter number,
    /// so each row can still offer its other versions.
    private var alternates: [Float: [Chapter]] {
        guard hideDuplicates else { return [:] }
        var groups: [Float: [Chapter]] = [:]
        for chapter in chapterListCandidates {
            guard let number = chapter.number else { continue }
            if unreadOnly && hasRead(chapter) { continue }
            groups[number, default: []].append(chapter)
        }
        var extras: [Float: [Chapter]] = [:]
        for (number, group) in groups where group.count > 1 {
            let primary = Self.preferredReleases(group, preferring: effectivePreference).first
            extras[number] = group
                .filter { $0.id != primary?.id }
                .sorted {
                    (Self.releaseRank($0), scanlatorName($0) ?? "") < (Self.releaseRank($1), scanlatorName($1) ?? "")
                }
        }
        return extras
    }

    /// The reader always needs newest-first order, regardless of how the list
    /// on this page is currently sorted.
    private var readingChapters: [Chapter] {
        let deduplicated = hideDuplicates || effectivePreference != nil
        return Self.newestFirst(deduplicated
            ? Self.preferredReleases(releases, preferring: effectivePreference)
            : releases)
    }

    private func continueReading(_ progress: ReadingProgress) {
        var reading = readingChapters.filter { $0.id != progress.chapter.id }
        if hideDuplicates, let number = progress.chapter.number {
            reading.removeAll { $0.number == number }
        }
        onOpen(progress.chapter, Self.newestFirst(reading + [progress.chapter]))
    }

    static func newestFirst(_ list: [Chapter]) -> [Chapter] {
        list.sorted {
            let left = $0.number ?? -Float.greatestFiniteMagnitude
            let right = $1.number ?? -Float.greatestFiniteMagnitude
            if left != right { return left > right }
            return $0.url < $1.url
        }
    }

    private var scanlators: [String] {
        Array(Set(chapters.compactMap { scanlatorName($0) })).sorted()
    }

    /// The stored group as the chapter list spells it, unless the list no
    /// longer has it; the automatic order is used then and the name is kept.
    private var effectivePreference: String? {
        guard let preferredScanlator else { return nil }
        return scanlators.first { $0.caseInsensitiveCompare(preferredScanlator) == .orderedSame }
    }

    private func scanlatorName(_ chapter: Chapter) -> String? { Self.scanlatorName(chapter) }

    private static func scanlatorName(_ chapter: Chapter) -> String? {
        let name = chapter.scanlator?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? nil : name
    }

    private func chapterOrder(_ left: Chapter, _ right: Chapter) -> Bool {
        let leftNumber = left.number ?? -Float.greatestFiniteMagnitude
        let rightNumber = right.number ?? -Float.greatestFiniteMagnitude
        if leftNumber != rightNumber {
            return sortAscending ? leftNumber < rightNumber : leftNumber > rightNumber
        }
        return left.url < right.url
    }

    /// Official publishers and platform uploads win over scanlations when two
    /// releases carry the same chapter number. MangaDot marks its scraped
    /// official chapters as `source=scraper` and leaves the scanlator blank;
    /// user-uploaded scanlations use `source=user`.
    private static func releaseRank(_ chapter: Chapter) -> Int {
        if chapter.url.contains("source=scraper") { return 0 }
        guard let raw = scanlatorName(chapter) else { return 3 }
        let name = raw.lowercased()
        if name == "official" || name.hasPrefix("official ") || name.hasSuffix(" official") {
            return 0
        }
        if Self.officialScanlators.contains(where: { name.contains($0) }) { return 0 }
        return 1
    }

    private static let officialScanlators = [
        "webtoon", "tapas", "mangak", "manga k", "mangaplus", "manga plus",
        "comikey", "inkr", "kodansha", "viz", "yen press",
        "seven seas", "square enix", "shueisha", "naver", "manta", "lezhin",
        "toomics", "wuxiaworld",
    ]

    var body: some View {
        ZStack(alignment: .top) {
            pageBackground.ignoresSafeArea()

            if coverArtTheme, shown.thumbnailURL != nil {
                heroBackdrop
            }

            VStack(spacing: 0) {
                header

                chapterList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground)
        .task {
            preferredScanlator = SeriesReleasePreference.scanlator(for: bookmark.id)
            await load()
        }
        .task(id: siteCheckVersion) {
            guard siteCheckVersion > 0 else { return }
            await reload()
        }
        .sheet(isPresented: $showCategories) {
            CategoryPickerView(series: bookmark.id, title: shown.title)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Back to results")
            .help("Back to results")

            Text(shown.title)
                .font(.headline)
                .lineLimit(1)
                .layoutPriority(1)

            Spacer(minLength: 8)

            if let note = downloadFailure ?? downloadNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(downloadFailure == nil ? Color.secondary : Color.red)
                    .lineLimit(1)
            }
            if !failedDownloads.isEmpty {
                Button("Retry failed", action: retryDownloads)
                    .buttonStyle(.glass)
                    .disabled(run != nil)
            }

            if selecting {
                Button("Done") {
                    selecting = false
                    selected.removeAll()
                }
                .buttonStyle(.glass)
            }

            seriesMenu
        }
        .padding(.horizontal, Layout.edge)
        #if os(iOS)
        .padding(.vertical, 6)
        #else
        .padding(.vertical, 11)
        #endif
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider().opacity(0.4)
        }
    }

    /// Everything the page can do, behind one ellipsis the way Aidoku's series
    /// page does it.
    private var seriesMenu: some View {
        Menu {
            Section {
                if isSaved {
                    Button { showCategories = true } label: {
                        Label("Edit Categories", systemImage: "folder.badge.gearshape")
                    }
                    Button(role: .destructive) { toggleBookmark() } label: {
                        Label("Remove from Library", systemImage: "bookmark.slash")
                    }
                } else {
                    Button { toggleBookmark() } label: {
                        Label("Add to Library", systemImage: "bookmark")
                    }
                }
                Button(action: onTrack) { Label("Track Series", systemImage: "link") }
            }
            if !chapters.isEmpty {
                Section {
                    Button { mark(visibleChapters, read: true) } label: {
                        Label("Mark All Read", systemImage: "checkmark.circle")
                    }
                    Button { mark(visibleChapters, read: false) } label: {
                        Label("Mark All Unread", systemImage: "circle")
                    }
                    Button {
                        selecting = true
                    } label: {
                        Label("Select Chapters", systemImage: "checklist")
                    }
                    Button { downloadAll() } label: {
                        Label("Download All", systemImage: "arrow.down.circle")
                    }
                }
                Section {
                    Button { refresh() } label: {
                        Label("Refresh Details", systemImage: "arrow.clockwise")
                    }
                    .disabled(refreshing || loading)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
        }
        .buttonStyle(.glass)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .accessibilityLabel("Series options")
        .help("Series options")
    }

    private var heroBackdrop: some View {
        CachedCover(url: shown.thumbnailURL.flatMap { URL(string: $0) })
            .frame(maxWidth: .infinity)
            .frame(height: 430)
            .scaleEffect(1.12)
            .blur(radius: 52)
            .saturation(1.45)
            .opacity(0.34)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.75), location: 0.46),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .allowsHitTesting(false)
            .ignoresSafeArea(edges: .top)
    }

    @ViewBuilder
    private var summary: some View {
        #if os(iOS)
        if coverArtTheme {
            mobileSummary
        } else {
            desktopSummary
        }
        #else
        desktopSummary
        #endif
    }

    private var desktopSummary: some View {
        VStack(alignment: .leading, spacing: 18) {
            summaryDetails(alignment: .center, spacing: 12)

            summaryTail
        }
        .padding([.horizontal, .bottom], Layout.edge)
        .padding(.top, summaryTopPadding)
    }

    private var summaryTopPadding: CGFloat {
        #if os(iOS)
        8
        #else
        Layout.edge
        #endif
    }

    private func summaryDetails(alignment: VerticalAlignment, spacing: CGFloat) -> some View {
        Group {
            // A very large text size leaves no room for a title beside the
            // cover, so the cover moves above it instead of squeezing it.
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 14) {
                    summaryCover
                    summaryTitles
                }
            } else {
                HStack(alignment: alignment, spacing: spacing) {
                    summaryCover
                    summaryTitles
                }
            }
        }
    }

    private var summaryTitles: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(shown.title)
                .font(.title2.weight(.semibold))
                .lineLimit(titleExpanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { titleExpanded.toggle() }
                }
                .help(titleExpanded ? "Show less of the title" : "Show the whole title")
                .accessibilityHint(titleExpanded ? "Tap to shorten the title" : "Tap to show the whole title")

            if let altTitlesLine {
                Text(altTitlesLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
            }

            summaryMeta(centered: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var mobileSummary: some View {
        VStack(spacing: 16) {
            summaryCover

            VStack(spacing: 10) {
                Text(shown.title)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(titleExpanded ? nil : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.2)) { titleExpanded.toggle() }
                    }
                    .accessibilityHint(titleExpanded ? "Tap to shorten the title" : "Tap to show the whole title")

                if let altTitlesLine {
                    Text(altTitlesLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .fixedSize(horizontal: false, vertical: true)
                }

                summaryMeta(centered: true)
            }
            .frame(maxWidth: .infinity)

            summaryTail
        }
        .frame(maxWidth: .infinity)
        .padding([.horizontal, .bottom], Layout.edge)
        .padding(.top, summaryTopPadding)
    }

    /// The read button and the two square actions share one row, so the control
    /// that matters most takes the room left over and the pair sits level with
    /// it instead of floating beside the title.
    private var summaryActions: some View {
        Group {
            // At accessibility sizes the squares would be pushed off the
            // screen, so the read button takes its own line.
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    readingAction
                    seriesActions
                }
            } else {
                HStack(spacing: 8) {
                    readingAction
                    seriesActions
                }
            }
        }
    }

    /// The buttons Aidoku puts under the title: the library bookmark, which is
    /// what files the series, and tracking.
    private var seriesActions: some View {
        HStack(spacing: 8) {
            Button {
                if isSaved {
                    showCategories = true
                } else {
                    toggleBookmark()
                }
            } label: {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: actionSize, height: actionSize)
                    .foregroundStyle(isSaved ? Color.white : Color.accentColor)
                    .glassEffect(
                        isSaved ? .regular.tint(.accentColor).interactive() : .regular.interactive(),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSaved ? "In the library. Opens categories" : "Add to library")
            .help(isSaved ? "In the library — opens its categories" : "Add to the library")
            .contextMenu {
                if isSaved {
                    Button { showCategories = true } label: {
                        Label("Categories", systemImage: "folder")
                    }
                    Button(role: .destructive) { toggleBookmark() } label: {
                        Label("Remove from Library", systemImage: "bookmark.slash")
                    }
                }
            }

            Button(action: onTrack) {
                Image(systemName: "clock.arrow.2.circlepath")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: actionSize, height: actionSize)
                    .foregroundStyle(Color.accentColor)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Track Series")
            .help("Track Series")

            if refreshing {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: actionSize, height: actionSize)
                    .accessibilityLabel("Refreshing series")
            }
        }
    }

    /// What sits under the cover row on both themes: the read button and its
    /// squares, the reading line, the description and the tags. Kept in one
    /// place so the two themes cannot disagree about their order.
    @ViewBuilder
    private var summaryTail: some View {
        summaryActions
        readProgressLine
        if let description = shown.description, !description.isEmpty {
            about(description)
        }
        tags
    }

    /// One quiet line of facts under the title: a tinted dot for the release
    /// status, then the year, the demographic and the source. The byline sits
    /// under it in a smaller size, so the two themes stay level.
    private func summaryMeta(centered: Bool) -> some View {
        VStack(alignment: centered ? .center : .leading, spacing: 4) {
            if let metaText {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if showsStatus {
                        // A symbol, not a fixed circle, so the dot follows the
                        // text size and its baseline.
                        Image(systemName: "circle.fill")
                            .font(.caption2)
                            .foregroundStyle(statusTint)
                    }
                    Text(metaText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(centered ? .center : .leading)
                        .lineLimit(3)
                }
            }

            if let byline {
                Text(byline)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(centered ? .center : .leading)
                    .lineLimit(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
    }

    private var showsStatus: Bool {
        !shown.status.isEmpty && shown.status != "Unknown"
    }

    private var metaText: String? {
        var parts: [String] = []
        if showsStatus { parts.append(shown.status) }
        if let years { parts.append(years) }
        if let demographic = shown.demographic, !demographic.isEmpty { parts.append(demographic) }
        if let sourceName, !sourceName.isEmpty { parts.append(sourceName) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var summaryCover: some View {
        #if os(macOS)
        if let hero {
            coverArt
                .matchedGeometryEffect(id: manga.id, in: hero)
                .zIndex(1)
        } else {
            coverArt
        }
        #else
        coverArt
        #endif
    }

    private var coverArt: some View {
        CachedCover(url: shown.thumbnailURL.flatMap { URL(string: $0) })
            .frame(width: coverWidth, height: coverHeight)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.white.opacity(0.12))
            }
            .shadow(color: .black.opacity(coverArtTheme ? 0.35 : 0), radius: 18, y: 8)
    }

    private var coverWidth: CGFloat {
        #if os(macOS)
        114
        #else
        coverArtTheme ? 200 : 114
        #endif
    }

    private var coverHeight: CGFloat { coverWidth * 1.45 }

    private var altTitlesLine: String? {
        let titles = shown.altTitles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != shown.title }
        guard !titles.isEmpty else { return nil }
        return titles.prefix(3).joined(separator: " · ")
    }

    /// Only the dot carries the status colour, so the label reads as a fact
    /// instead of a tag competing with the tags below it.
    private var statusTint: Color {
        switch shown.status.lowercased() {
        case "ongoing", "releasing":
            return .green
        case "completed":
            return .blue
        case "hiatus", "on hold":
            return .orange
        case "cancelled", "canceled", "dropped":
            return .red
        default:
            return .secondary
        }
    }

    private var byline: String? {
        var parts: [String] = []
        if let author = shown.author, !author.isEmpty {
            parts.append("Written by \(author)")
        }
        if let artist = shown.artist, !artist.isEmpty, artist != shown.author {
            parts.append("Art by \(artist)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var years: String? {
        guard let start = shown.year else { return nil }
        if let end = shown.endYear, end > start { return "\(start)–\(end)" }
        return "\(start)"
    }

    /// The wide read button, level with the bookmark and track squares.
    @ViewBuilder
    private var readingAction: some View {
        let reading = readingChapters
        Button {
            if let progress {
                continueReading(progress)
            } else if let next = reading.last(where: { !hasRead($0) }) {
                onOpen(next, reading)
            } else if let chapter = reading.first {
                onOpen(chapter, reading)
            }
        } label: {
            Text(readButtonTitle)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: actionSize)
                .padding(.horizontal, 8)
        }
        .buttonStyle(.glassProminent)
        .disabled(reading.isEmpty)
        .accessibilityLabel(readButtonTitle)
    }

    private var readButtonTitle: String {
        if chapters.isEmpty { return loading ? "Loading…" : "No Chapters Available" }
        if readingChapters.allSatisfy({ hasRead($0) }) { return "All Chapters Read" }
        return progress == nil ? "Start Reading" : "Continue Reading"
    }

    @ViewBuilder
    private var tags: some View {
        let names = shown.genreTags.isEmpty ? manga.genreTags : shown.genreTags
        if !names.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(names, id: \.self) { name in
                        Text(name)
                            .font(.caption)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }
            .scrollIndicators(.hidden)
            .accessibilityLabel("Tags")
        }
    }

    /// The description, four lines at rest with a "More" under it, the way
    /// Aidoku shows it: plain text, no box around it.
    private func about(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("About")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(descriptionExpanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button(descriptionExpanded ? "Less" : "More") {
                withAnimation(.easeInOut(duration: 0.18)) { descriptionExpanded.toggle() }
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var chapterList: some View {
        let visible = visibleChapters
        let lastReadID = progress?.chapter(in: visible)?.id
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    summary
                    chapterSection(visible, lastReadID: lastReadID) {
                        if let lastReadID { proxy.scrollTo(lastReadID, anchor: .center) }
                    }
                }
                .padding(.bottom, 32)
            }
            .scrollIndicators(.never)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { selectionBar }
            }
            #if os(iOS)
            .refreshable { await reload() }
            #endif
        }
    }

    private func chapterSection(_ visible: [Chapter], lastReadID: String?, jumpToLastRead: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(chapterCount(visible))
                    .font(.headline)

                Spacer(minLength: 8)

                if !chapters.isEmpty {
                    chapterMenu(jumpToLastRead: lastReadID == nil ? nil : jumpToLastRead)
                }
            }
            .padding(.horizontal, Layout.edge)
            .padding(.bottom, 6)

            if loading && chapters.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(40)
            } else if let message, chapters.isEmpty {
                VStack(spacing: 12) {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if message.contains("browser check") {
                        Button("Open site check") { onSiteCheck() }
                            .buttonStyle(.glassProminent)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(40)
            } else if visible.isEmpty {
                Text(chapters.isEmpty ? "No chapters yet." : "No chapters match these filters.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(40)
            } else {
                chapterRows(visible, lastReadID: lastReadID)
            }
        }
        .padding(.top, 4)
    }

    private func chapterCount(_ visible: [Chapter]) -> String {
        if loading && chapters.isEmpty { return "Loading chapters…" }
        return visible.count == 1 ? "1 chapter" : "\(visible.count) chapters"
    }

    /// Build the visible list once per render instead of sorting it again
    /// inside every row's tap action.
    private func chapterRows(_ visible: [Chapter], lastReadID: String?) -> some View {
        // Unread is a list filter, not a change to the chapter sequence.
        let candidates = chapterListCandidates
        let reading = Self.newestFirst(hideDuplicates
            ? Self.preferredReleases(candidates, preferring: effectivePreference)
            : candidates)
        let extras = alternates
        let newKeys = newChapterKeys
        return LazyVStack(spacing: 0) {
            ForEach(visible) { chapter in
                row(chapter, reading: reading,
                    alternates: chapter.number.flatMap { extras[$0] } ?? [],
                    isLastRead: chapter.id == lastReadID,
                    isRead: hasRead(chapter),
                    newKeys: newKeys)
                    .id(chapter.id)
                Divider()
                    .padding(.leading, 20)
            }
        }
    }

    private func chapterMenu(jumpToLastRead: (() -> Void)?) -> some View {
        Menu {
            Section("Chapter Actions") {
                let running = readingChapters
                if !visibleChapters.isEmpty {
                    Button { mark(visibleChapters, read: true) } label: {
                        Label("Mark All Read", systemImage: "checkmark.circle")
                    }
                    Button { mark(visibleChapters, read: false) } label: {
                        Label("Mark All Unread", systemImage: "circle")
                    }
                    Button { selecting = true } label: {
                        Label("Select Chapters", systemImage: "checklist")
                    }
                }
                if let latest = running.first, running.count > 1, latest.id != progress?.chapter.id {
                    Button {
                        onOpen(latest, running)
                    } label: {
                        Label("Read Latest Chapter", systemImage: "book")
                    }
                }
                if let chapter = nextUnreadDownload {
                    Button {
                        startDownload(chapter)
                    } label: {
                        Label("Download Next Unread", systemImage: "arrow.down.circle")
                    }
                    .disabled(isQueued(chapter))
                }
                if !visibleChapters.isEmpty {
                    Button { downloadAll() } label: {
                        Label("Download All", systemImage: "arrow.down.circle.fill")
                    }
                }
                if let jumpToLastRead { Button("Jump to Last Read", action: jumpToLastRead) }
            }
            if scanlators.count > 1 {
                Section("Preferred Scanlator") {
                    Toggle("Automatic", isOn: Binding(
                        get: { effectivePreference == nil },
                        set: { if $0 { setPreferred(nil) } }
                    ))
                    ForEach(scanlators, id: \.self) { name in
                        Toggle(name, isOn: Binding(
                            get: { effectivePreference == name },
                            set: { if $0 { setPreferred(name) } }
                        ))
                    }
                }
            }

            Section("Sort") {
                Toggle("Newest first", isOn: Binding(
                    get: { !sortAscending },
                    set: { selected in
                        if selected { sortAscending = false }
                    }
                ))

                Toggle("Oldest first", isOn: Binding(
                    get: { sortAscending },
                    set: { selected in
                        if selected { sortAscending = true }
                    }
                ))
            }

            Section("Filter") {
                Toggle("One release per chapter", isOn: $hideDuplicates)
                Toggle("Hide multi-chapter releases", isOn: $hideCombinedChapters)
                Toggle("Unread only", isOn: $unreadOnly)
                Toggle("Downloaded only", isOn: $downloadedOnly)

                if !scanlators.isEmpty {
                    Menu("Scanlator") {
                        ForEach(scanlators, id: \.self) { name in
                            Toggle(name, isOn: Binding(
                                get: { scanlatorFilter.contains(name) },
                                set: { setScanlator(name, selected: $0) }
                            ))
                        }
                    }
                }

                if !scanlatorFilter.isEmpty {
                    Divider()
                    Button("Clear scanlator filter") {
                        scanlatorFilter.removeAll()
                    }
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 18))
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.glass)
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .foregroundStyle(.tint)
        .help("Chapter actions, releases, sorting, and filters")
        .accessibilityLabel("Chapter options")
    }

    private func setScanlator(_ name: String, selected: Bool) {
        if selected {
            scanlatorFilter.insert(name)
        } else {
            scanlatorFilter.remove(name)
        }
    }

    private func setPreferred(_ name: String?) {
        preferredScanlator = name
        SeriesReleasePreference.set(name, for: bookmark.id)
    }

    // MARK: - Reading state

    /// Marks a run of chapters in one change, which is what the menus and the
    /// selection mode use.
    private func mark(_ chapters: [Chapter], read: Bool) {
        guard !chapters.isEmpty else { return }
        onReadStateMany(chapters, read)
    }

    /// Every chapter older than this one: "mark previous" means the ones below
    /// it in reading order, whatever the list is sorted by.
    private func olderChapters(than chapter: Chapter) -> [Chapter] {
        guard let number = chapter.number else { return [] }
        return chapters.filter {
            guard let other = $0.number else { return false }
            return other < number
        }
    }

    private func toggleSelection(_ chapter: Chapter) {
        if selected.contains(chapter.id) {
            selected.remove(chapter.id)
        } else {
            selected.insert(chapter.id)
        }
    }

    /// The chapters picked out in selection mode, read or unread in one go.
    private func markSelected(read: Bool) {
        let picked = visibleChapters.filter { selected.contains($0.id) }
        mark(picked, read: read)
        selected.removeAll()
    }

    private func downloadSelected() {
        for chapter in visibleChapters where selected.contains(chapter.id) {
            startDownload(chapter)
        }
        selected.removeAll()
    }

    /// "Download all" follows the list on screen, and its duplicate-release
    /// setting, as the README promises.
    private func downloadAll() {
        for chapter in visibleChapters {
            startDownload(chapter)
        }
    }

    /// The bottom bar of selection mode: the two read states and download.
    private var selectionBar: some View {
        HStack(spacing: 16) {
            Text(selected.count == 1 ? "1 chapter" : "\(selected.count) chapters")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button { markSelected(read: true) } label: {
                Label("Read", systemImage: "checkmark.circle")
            }
            .disabled(selected.isEmpty)
            Button { markSelected(read: false) } label: {
                Label("Unread", systemImage: "circle")
            }
            .disabled(selected.isEmpty)
            Button { downloadSelected() } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .disabled(selected.isEmpty)
        }
        .font(.callout)
        .padding(.horizontal, Layout.edge)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider().opacity(0.4) }
    }

    /// Rows open with the stored group's releases, even while every release is
    /// shown, so the choice keeps steering the reader. The tapped chapter is
    /// kept in the list either way.
    private func open(_ chapter: Chapter, fallback: [Chapter]) {
        guard let preference = effectivePreference else {
            onOpen(chapter, fallback)
            return
        }
        onOpen(chapter, Self.readingList(chapterListCandidates, preferring: preference, keeping: chapter))
    }

    /// Opens a release picked from a chapter's other versions. The group is
    /// kept for the series and the chapter list is rebuilt around it, so the
    /// next chapter follows that group in this session too. Picking an
    /// unlabeled release clears the preference, so the automatic order (an
    /// official upload first) applies again.
    private func choose(_ chapter: Chapter) {
        let name = scanlatorName(chapter)
        if name != effectivePreference {
            setPreferred(name)
        }
        onOpen(chapter, Self.readingList(chapterListCandidates, preferring: name, keeping: chapter))
    }

    /// The chapter list a reader gets after a group is chosen: one release per
    /// number from that group, with the picked chapter kept in its slot even
    /// when it is not that group's release.
    static func readingList(_ chapters: [Chapter], preferring scanlator: String?, keeping chapter: Chapter) -> [Chapter] {
        var list = preferredReleases(chapters, preferring: scanlator)
        if let number = chapter.number, let index = list.firstIndex(where: { $0.number == number }) {
            if list[index].id != chapter.id { list[index] = chapter }
        } else if !list.contains(where: { $0.id == chapter.id }) {
            list.append(chapter)
        }
        return newestFirst(list)
    }

    private var pageBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }

    /// One chapter. A chapter is read by reading it: the row has no checkbox,
    /// and a read chapter simply greys out. Marking by hand lives in the long
    /// press and in the selection mode, the way Aidoku does it.
    private func row(_ chapter: Chapter, reading: [Chapter], alternates: [Chapter], isLastRead: Bool,
                     isRead: Bool, newKeys: Set<String>) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: selected.contains(chapter.id) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected.contains(chapter.id) ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)
            }

            Button {
                if selecting {
                    toggleSelection(chapter)
                } else {
                    open(chapter, fallback: reading)
                }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(chapterTitle(chapter))
                            .font(.system(size: 16))
                            .lineLimit(1)
                            // A read chapter greys out so the list shows
                            // where reading got to at a glance.
                            .foregroundStyle(isRead ? Color.secondary : Color.primary)
                        if isLastRead {
                            Text("Last read").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                        }
                        if newKeys.contains(chapter.readingKey) {
                            Text("New")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tint)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(.tint.opacity(0.15), in: Capsule())
                        }
                    }

                    if let subtitle = chapterSubtitle(chapter) {
                        Text(subtitle)
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .opacity(isRead ? 0.65 : 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(selecting ? "Selects this chapter" : "Opens this chapter")

            if !alternates.isEmpty && !selecting {
                Menu {
                    ForEach(alternates) { other in
                        Button(alternateLabel(other)) {
                            choose(other)
                        }
                    }
                } label: {
                    Text("\(alternates.count) more")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.glass)
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .tint(.secondary)
                .fixedSize()
                .help("Other releases of this chapter")
                .accessibilityLabel("\(alternates.count) other releases")
            }

            if !selecting {
                downloadControl(chapter)
            }
        }
        .padding(.horizontal, Layout.edge)
        .padding(.vertical, 8)
        .background(isLastRead ? Color.accentColor.opacity(0.10) : .clear)
        // Marking and downloading without opening the chapter, for a long press
        // or a right click.
        .contextMenu {
            Button(isRead ? "Mark as Unread" : "Mark as Read") {
                onReadState(chapter, !isRead)
            }
            if chapter.number != nil {
                Menu("Mark Previous") {
                    Button("Read") { mark(olderChapters(than: chapter), read: true) }
                    Button("Unread") { mark(olderChapters(than: chapter), read: false) }
                }
            }
            Button {
                startDownload(chapter)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .disabled(savedChapters.contains(chapter.url) || isQueued(chapter))
        }
    }

    /// Reading time for this series and how much of it has been read, shown
    /// under the reading button.
    @ViewBuilder
    private var readProgressLine: some View {
        let list = hideDuplicates ? Self.preferredReleases(releases, preferring: effectivePreference) : releases
        let read = list.filter { hasRead($0) }.count
        let seconds = stats.lifetime(of: bookmark.id)
        let line = Self.readProgressLine(seconds: seconds, read: read, total: list.count)
        if let line {
            Label(line, systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
        }
    }

    private static func readProgressLine(seconds: Double, read: Int, total: Int) -> String? {
        var parts: [String] = []
        if seconds > 0 { parts.append("\(ReadingStats.duration(seconds)) read") }
        if total > 0, read > 0 {
            parts.append(read == total ? "All \(total) chapters read" : "\(read) of \(total) chapters read")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func alternateLabel(_ chapter: Chapter) -> String {
        scanlatorName(chapter) ?? chapterTitle(chapter)
    }

    private func chapterTitle(_ chapter: Chapter) -> String {
        let name = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            if let number = chapter.number {
                return "Chapter \(formatNumber(number))"
            }
            return "Chapter"
        }
        if name.hasSuffix(".0") {
            return String(name.dropLast(2))
        }
        return name
    }

    private func chapterSubtitle(_ chapter: Chapter) -> String? {
        var parts: [String] = []
        let name = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let titleHasNumber = name.hasPrefix("chapter")
            || name.hasPrefix("ch.")
            || (chapter.number.map { name.contains(formatNumber($0)) } ?? false)
        if let number = chapter.number, !titleHasNumber {
            parts.append("Chapter \(formatNumber(number))")
        }
        if let scanlator = scanlatorName(chapter) {
            parts.append(scanlator)
        }
        if chapter.uploadedAt > 0 {
            parts.append(uploadAge(chapter.uploadedAt))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "3d ago" from the source's upload timestamp, which travels with the
    /// cached chapter list.
    private func uploadAge(_ timestamp: Int) -> String {
        Self.uploadFormatter.localizedString(
            for: Date(timeIntervalSince1970: TimeInterval(timestamp)),
            relativeTo: Date()
        )
    }

    private static let uploadFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private func formatNumber(_ number: Float) -> String {
        number == number.rounded() ? String(format: "%.0f", number) : String(format: "%.1f", number)
    }

    @ViewBuilder
    private func downloadControl(_ chapter: Chapter) -> some View {
        if savedChapters.contains(chapter.url) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.tertiary)
                .imageScale(.small)
                .frame(width: 24)
                .help("Saved for offline reading")
                .accessibilityLabel("Ready offline")
        } else if run?.chapterURL == chapter.url, let job = run?.job {
            // The ring fills with the pages saved, and the centre cancels, so
            // the row says how far a chapter is without a second message.
            Button {
                stopDownload(job)
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: run?.progress ?? 0)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .frame(width: 20, height: 20)
                .animation(.easeOut(duration: 0.2), value: run?.progress)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .frame(width: 24, height: 24)
            .help("Stop downloading this chapter")
            .accessibilityLabel("Downloading, stop")
            .accessibilityValue(Text((run?.progress ?? 0).formatted(.percent.precision(.fractionLength(0)))))
        } else if isQueued(chapter) {
            Image(systemName: "clock")
                .frame(width: 24)
                .foregroundStyle(.secondary)
                .help("Queued for download")
                .accessibilityLabel("Queued for download")
        } else {
            let failed = failedDownloads.contains { $0.id == chapter.id }
            Button {
                startDownload(chapter)
            } label: {
                Image(systemName: failed ? "exclamationmark.circle" : "arrow.down.circle")
                    .foregroundStyle(failed ? Color.orange : Color.secondary)
                    .imageScale(.small)
                    .contentShape(Circle())
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(failed ? "Retry failed download" : "Download this chapter")
            .accessibilityLabel(failed ? "Retry failed download" : "Download this chapter")
        }
    }

    private var cacheKey: String { "\(sourceID):\(manga.url)" }
    /// What this page keeps on disk: its chapter list and its details.
    private var chaptersKey: String { "chapters:\(cacheKey)" }
    private var detailsKey: String { "details:\(cacheKey)" }

    private func load() async {
        // The page opens on the last answers this series gave — the description
        // as well as the chapters — while the fresh copies are fetched.
        async let storedChapters = SourceCache.shared.value([Chapter].self, for: chaptersKey)
        async let storedDetails = SourceCache.shared.value(Manga.self, for: detailsKey)
        if let stored = await storedChapters {
            chapters = stored
            loading = false
        }
        if let stored = await storedDetails, detail == nil {
            detail = stored
        }
        await reload()
    }

    private func refresh() {
        guard !reloading, !refreshing else { return }
        refreshing = true
        Task {
            await reload()
            refreshing = false
        }
    }

    /// Chapters, details and the saved-chapter list do not depend on each
    /// other, so load them together. The chapter list stops showing its
    /// spinner as soon as that request returns.
    private func reload() async {
        guard !reloading else { return }
        reloading = true
        defer { reloading = false }

        if chapters.isEmpty {
            loading = true
        }
        message = nil
        downloadFailure = nil

        async let chaptersLoaded: Void = loadChapters()
        async let detailsLoaded: Void = loadDetails()
        async let savedLoaded: Void = loadSaved()
        _ = await (chaptersLoaded, detailsLoaded, savedLoaded)
    }

    private func loadChapters() async {
        let key = cacheKey
        let sourceID = self.sourceID
        let manga = self.manga
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try Core.chapters(sourceID: sourceID, manga: manga)
            }.value
            chapters = loaded
            scanlatorFilter.formIntersection(Set(loaded.compactMap { scanlatorName($0) }))
            loading = false
            message = nil
            await SourceCache.shared.store(loaded, for: "chapters:\(key)")
        } catch {
            loading = false
            if chapters.isEmpty {
                message = error.localizedDescription
                if let message, message.contains("browser check") {
                    onCheckNeeded(message)
                }
            } else {
                downloadFailure = "Refresh failed: \(error.localizedDescription)"
            }
        }
    }

    private func loadDetails() async {
        let sourceID = self.sourceID
        let manga = self.manga
        let loaded = try? await Task.detached(priority: .utility) {
            try Core.details(sourceID: sourceID, manga: manga)
        }.value
        if let loaded {
            detail = loaded
            await SourceCache.shared.store(loaded, for: detailsKey)
            // A series saved from its listing gets the author and description
            // its details just brought.
            if isSaved { library.refreshSaved(sourceID: sourceID, manga: loaded) }
        }
    }

    private func loadSaved() async {
        let sourceID = self.sourceID
        let library = try? await Task.detached(priority: .utility) {
            try Core.downloads(sourceID: sourceID)
        }.value
        if let library {
            savedChapters = savedURLs(library)
            loadedSavedChapters = true
        }
    }

    private func savedURLs(_ library: [DownloadedManga]) -> Set<String> {
        Set(library.flatMap { $0.chapters.map(\.url) })
    }

    private func startDownload(_ chapter: Chapter) {
        guard run?.chapterURL != chapter.url, !isQueued(chapter), !savedChapters.contains(chapter.url) else { return }
        failedDownloads.removeAll { $0.id == chapter.id }
        queuedDownloads.append(chapter)
        startNextDownload()
    }

    private func isQueued(_ chapter: Chapter) -> Bool {
        queuedDownloads.contains { $0.id == chapter.id }
    }

    private func retryDownloads() {
        for chapter in failedDownloads { startDownload(chapter) }
    }

    private func startNextDownload() {
        guard run == nil, !queuedDownloads.isEmpty else { return }
        let chapter = queuedDownloads.removeFirst()
        downloadFailure = nil
        downloadNote = "Starting download…"
        run = DownloadRun(chapterURL: chapter.url)
        let manga = shown
        let sourceID = self.sourceID
        Task {
            do {
                let started = try await Task.detached(priority: .utility) {
                    try Core.startDownload(sourceID: sourceID, manga: manga, chapters: [chapter])
                }.value
                // The run is updated whole, not through an optional chain: a
                // late write could otherwise land on a different download.
                if var current = run, current.chapterURL == chapter.url {
                    current.job = started
                    run = current
                } else {
                    Core.cancelDownload(job: started)
                    Core.releaseDownload(job: started)
                }
                await watch(started, chapter: chapter)
            } catch {
                failedDownloads.append(chapter)
                downloadFailure = error.localizedDescription
                downloadNote = nil
                run = nil
            }
            startNextDownload()
        }
    }

    private func watch(_ handle: UInt64, chapter: Chapter) async {
        while run?.job == handle {
            try? await Task.sleep(for: .milliseconds(400))
            let polled = try? await Task.detached(priority: .utility) {
                try Core.downloadStatus(job: handle)
            }.value
            // Read the run once per poll and write it whole, so a poll that
            // lands after this download ended cannot change a newer one.
            guard var current = run, current.job == handle else {
                Core.cancelDownload(job: handle)
                Core.releaseDownload(job: handle)
                break
            }
            guard let status = polled else {
                Core.cancelDownload(job: handle)
                Core.releaseDownload(job: handle)
                failedDownloads.append(chapter)
                downloadFailure = "Couldn’t check the download."
                run = nil
                break
            }
            downloadNote = status.error ?? status.message
            current.progress = status.progress
            guard !status.running else {
                // A cancel can land while the status is being fetched, so it is
                // kept when the run is written back.
                if run?.cancelled == true { current.cancelled = true }
                run = current
                continue
            }
            if current.cancelled {
                downloadNote = "Download cancelled"
            } else if let failure = status.error {
                failedDownloads.append(chapter)
                downloadFailure = failure
                downloadNote = nil
            }
            Core.releaseDownload(job: handle)
            await loadSaved()
            run = nil
            break
        }
    }

    private func stopDownload(_ job: UInt64) {
        run?.cancelled = true
        downloadNote = "Stopping download…"
        Core.cancelDownload(job: job)
    }

}
