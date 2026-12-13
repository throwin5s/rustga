import SwiftUI
import ImageIO
import WebKit

@MainActor
final class CoverCache {
    static let shared = CoverCache()

    /// Decoded pixels, so a card scrolling back into view does not decode its
    /// JPEG again. `NSCache` evicts by the total pixel cost on its own.
    private let decoded = NSCache<NSURL, CGImage>()
    private let cache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 100 * 1024 * 1024, diskPath: "rustga-covers")
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = cache
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    init() {
        decoded.totalCostLimit = 128 * 1024 * 1024
    }

    func cachedImage(for url: URL) -> CGImage? {
        decoded.object(forKey: url as NSURL)
    }

    func image(for url: URL) async throws -> CGImage? {
        if let cached = cachedImage(for: url) { return cached }

        // The card's `.task` cancels when it leaves the screen, which cancels
        // the request. Check again before decoding so bytes that arrived for a
        // card that has already gone do not start a decode.
        try Task.checkCancellation()
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()

        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 600,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        }.value
        guard let image else { return nil }
        decoded.setObject(image, forKey: url as NSURL, cost: image.width * image.height * 4)
        return image
    }

    func clear() {
        cache.removeAllCachedResponses()
        decoded.removeAllObjects()
    }
}

struct CachedCover: View {
    let url: URL?
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            if let cached = CoverCache.shared.cachedImage(for: url) {
                image = cached
                return
            }
            image = nil
            do {
                let loaded = try await CoverCache.shared.image(for: url)
                if !Task.isCancelled { image = loaded }
            } catch {
                image = nil
            }
        }
    }
}

private enum HomeTab: String, CaseIterable, Identifiable {
    case browse = "Browse"
    case library = "Library"
    case history = "History"
    case downloads = "Downloads"
    case discover = "Discover"
    case stats = "Stats"
    #if os(iOS)
    case settings = "Settings"
    case more = "More"
    #endif

    var id: Self { self }

    var icon: String {
        switch self {
        case .browse: return "square.grid.2x2"
        case .library: return "books.vertical"
        case .history: return "clock.arrow.circlepath"
        case .downloads: return "arrow.down.circle"
        case .discover: return "binoculars"
        case .stats: return "chart.bar.xaxis"
        #if os(iOS)
        case .settings: return "gearshape"
        case .more: return "ellipsis"
        #endif
        }
    }
}

#if !os(iOS)
/// The tab switch with a Liquid Glass selection pill: it slides between tabs,
/// follows a press-drag, and lifts the tab under the pointer. A search button
/// sits at its end, after the last tab. The iPhone uses the native tab bar
/// instead, so this is not compiled there.
private struct TabBar: View {
    @Binding var selection: HomeTab
    let discoverIcon: String
    /// Opens the search, wherever the switch currently points.
    let onSearch: () -> Void

    @Namespace private var pill
    @State private var hovered: HomeTab?
    @State private var searchHovered = false
    @State private var frames: [HomeTab: CGRect] = [:]
    @GestureState private var dragging = false

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(HomeTab.allCases) { item in
                    button(item)
                }
                searchButton
            }
            .padding(4)
            .glassEffect(.regular.interactive(), in: Capsule())
            .simultaneousGesture(drag)
            .animation(.smooth(duration: 0.24), value: selection)
            .animation(.easeOut(duration: 0.12), value: hovered)
            .animation(.easeOut(duration: 0.12), value: searchHovered)
            .animation(.easeOut(duration: 0.12), value: dragging)
        }
        .shadow(color: .black.opacity(0.3), radius: 14, y: 8)
    }

    private func button(_ item: HomeTab) -> some View {
        Button {
            selection = item
        } label: {
            Label(item.rawValue, systemImage: item == .discover ? discoverIcon : item.icon)
                .font(.callout)
                // The switch keeps its own size; a label that gave up room
                // would break mid-word.
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(selection == item ? Color.primary : Color.secondary)
                .scaleEffect(hovered == item ? 1.06 : 1)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background {
                    if selection == item {
                        Capsule()
                            .fill(Color.primary.opacity(dragging ? 0.16 : 0.11))
                            .matchedGeometryEffect(id: "selection", in: pill)
                    } else if hovered == item {
                        Capsule().fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[item] = $0 }
                .accessibilityAddTraits(selection == item ? .isSelected : [])
        .onContinuousHover { phase in
            switch phase {
            case .active:
                hovered = item
            case .ended:
                if hovered == item {
                    hovered = nil
                }
            }
        }
    }

    /// The switch's search button: not a tab, so it never takes the selection
    /// pill; it asks the owner to open the search instead.
    private var searchButton: some View {
        Button(action: onSearch) {
            Image(systemName: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(Color.secondary)
                .scaleEffect(searchHovered ? 1.06 : 1)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background {
                    if searchHovered {
                        Capsule().fill(Color.primary.opacity(0.06))
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("f", modifiers: .command)
        .help("Search titles")
        .accessibilityLabel("Search titles")
        .onContinuousHover { phase in
            switch phase {
            case .active:
                searchHovered = true
            case .ended:
                searchHovered = false
            }
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                let item = tab(at: value.location)
                hovered = item
                if let item { selection = item }
            }
    }

    private func tab(at point: CGPoint) -> HomeTab? {
        frames.first { $0.value.contains(point) }?.key
    }
}
#endif

struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var sources: [SourceRow] = []
    @State private var selection: UInt64 = 0
    @State private var tab: HomeTab = .library
    @State private var libraryQuery = ""
    @State private var query = ""
    /// Whether the Browse tab's search is showing its field or only its magnifier.
    @State private var searchExpanded = false
    /// The field is focused while the bar is open, so a tap on the pill's
    /// magnifier drops the keyboard with the bar.
    @FocusState private var searchFocused: Bool
    @State private var results: [Manga] = []
    @State private var sections: [MangaSection] = []
    /// The ranked windows the selected source reads its shelves over, as its
    /// site labels them (`7d`), and the one showing.
    @State private var windows: [String] = []
    @AppStorage("comickWindow") private var windowIndex = 0
    @State private var activeQuery: String?
    @State private var failure: String?
    @State private var busy = false
    @State private var showSettings = false
    @State private var showClearHistory = false
    @State private var showTrackingAccounts = false
    @State private var showSeriesTracking = false
    @StateObject private var tracking = TrackingStore()
    /// The MangaBaka library import, owned here so it can run without the
    /// settings sheet being open.
    @ObservedObject private var bakaImport = MangaBakaImporter.shared
    /// Reading positions and saved series, held decoded so a page turn does
    /// not decode them again for every view that shows them.
    @ObservedObject private var libraryStore = LibraryStore.shared
    /// Remembers which series were last read to the end, so a longer chapter
    /// list can put one on the Behind shelf.
    @ObservedObject private var catchUp = CatchUpStore.shared
    /// The one-at-a-time refresh of every saved series' chapter list.
    @ObservedObject private var updater = LibraryUpdater.shared
    @State private var browserLink: BrowserLink?
    @Namespace private var seriesZoom
    #if os(iOS)
    @State private var searchVisible = true
    /// A tab open inside the app's own More tab, if any.
    @State private var moreSelection: HomeTab?
    @Namespace private var readerZoom
    #endif

    @State private var series: Manga?
    @State private var seriesSourceID: UInt64 = 0
    @State private var siteCheckVersion = 0
    @State private var seriesReader: ReadSession?
    @State private var homeReader: ReadSession?
    @State private var resuming = false
    @AppStorage("discoverGlobeIcon") private var discoverGlobeIcon = false
    @AppStorage("discoverTurboMode") private var discoverTurboMode = false
    @AppStorage("discoverPreferredSource") private var discoverPreferredSource = ""
    @AppStorage("showBrowseTab") private var showBrowseTab = true
    @AppStorage("showLibraryTab") private var showLibraryTab = true
    @AppStorage("showHistoryTab") private var showHistoryTab = true
    @AppStorage("showDownloadsTab") private var showDownloadsTab = true
    @AppStorage("showDiscoverTab") private var showDiscoverTab = true
    @AppStorage("showStatsTab") private var showStatsTab = true
    @AppStorage("hideDuplicateReleases") private var hideDuplicates = true
    @AppStorage("libraryUnreadOnly") private var libraryUnread = false
    @AppStorage("libraryRecentlyUpdated") private var libraryRecentlyUpdated = false
    @State private var libraryChapters: [String: [Chapter]] = [:]
    @AppStorage("seriesCoverArtTheme") private var seriesCoverArtTheme = false
    /// The clock, battery and signal row at the top of an iPhone screen.
    @AppStorage("hideStatusBarInReader") private var hideStatusBarInReader = false
    @AppStorage("hideStatusBarInApp") private var hideStatusBarInApp = false
    /// A FlareSolverr-compatible service the core reaches for a site check,
    /// when the user runs one; empty means the app's own WebView passes it.
    @AppStorage("solverEndpoint") private var solverEndpoint = ""
    /// The solver's token lives in the Keychain, not in the defaults.
    @State private var solverKey = ""
    /// The Library's shelf, or nil for everything it holds.
    @State private var shelf: String?
    @State private var showCategories = false
    /// A site check running in a WebView the user does not see.
    @State private var siteCheck: SiteCheckProbe?
    /// Sources whose check was already tried off screen and still left the
    /// source refusing the app, so a failing retry cannot start it again.
    @State private var probedSiteChecks: Set<UInt64> = []

    private struct ReadSession: Identifiable {
        let sourceID: UInt64
        let manga: Manga
        let chapter: Chapter
        let chapters: [Chapter]
        var resume: ReadingProgress? = nil
        var downloaded = false

        var id: String { chapter.id }
    }

    // `globe` is the wireframe circle with meridians, not an earth map.
    private var discoverIcon: String { discoverGlobeIcon ? "globe" : HomeTab.discover.icon }

    #if os(iOS)
    /// Outline at rest; the filled variant only while that tab is active.
    private func tabLabel(_ title: String, icon: String, item: HomeTab) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: icon)
                .environment(\.symbolVariants, tab == item ? .fill : .none)
        }
    }

    /// The tabs a reader can hide, in the order they sit in the bar, each with
    /// its switch. The bar and the settings section are both built from this
    /// list, so a tab cannot appear in one without the other.
    private var tabSettings: [(tab: HomeTab, isOn: Binding<Bool>)] {
        [
            (.library, $showLibraryTab),
            (.browse, $showBrowseTab),
            (.history, $showHistoryTab),
            (.downloads, $showDownloadsTab),
            (.discover, $showDiscoverTab),
            (.stats, $showStatsTab),
        ]
    }

    /// The content tabs the reader has enabled, in bar order.
    private var contentTabs: [HomeTab] {
        tabSettings.filter { $0.isOn.wrappedValue }.map(\.tab)
    }

    /// The tabs the native bar shows. More than four content tabs plus
    /// Settings would make iOS add its own More tab, whose selection the app
    /// cannot see; a More of our own keeps every icon's selected state true.
    private var shownTabs: [HomeTab] {
        contentTabs.count > 4
            ? Array(contentTabs.prefix(4)) + [.more]
            : contentTabs + [.settings]
    }

    /// The tabs living behind More: the rest of the content tabs, and Settings
    /// once the bar is full.
    private var moreTabs: [HomeTab] {
        shownTabs.contains(.more) ? Array(contentTabs.dropFirst(4)) + [.settings] : []
    }

    /// The screen for a tab, whether it sits in the bar or behind More.
    @ViewBuilder
    private func tabContent(_ item: HomeTab) -> some View {
        switch item {
        case .browse:
            browse
        case .library:
            library
        case .history:
            historyView
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .downloads:
            downloads
        case .discover:
            discoverView
        case .stats:
            StatsView(onOpen: openFromStats)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .settings:
            settings
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .more:
            // More only ever pushes real tabs; the list itself is the tab's
            // own content, kept out of this switch to avoid a recursive view.
            EmptyView()
        }
    }

    /// The list behind More, with the chosen tab pushed inside this tab so the
    /// bar keeps More selected while a hidden tab is open.
    @ViewBuilder
    private var moreContent: some View {
        NavigationStack {
            Group {
                if let moreSelection {
                    tabContent(moreSelection)
                        // These two draw their own heading, so the bar title
                        // would print the same word twice.
                        .navigationTitle(moreSelection == .discover || moreSelection == .settings
                                         ? "" : moreSelection.rawValue)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button {
                                    self.moreSelection = nil
                                } label: {
                                    Label("More", systemImage: "chevron.left")
                                }
                            }
                        }
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(moreTabs) { item in
                                Button {
                                    moreSelection = item
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: item == .discover ? discoverIcon : item.icon)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 24)
                                        Text(item.rawValue)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: 8)
                                        Image(systemName: "chevron.right")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if item != moreTabs.last {
                                    Divider().padding(.leading, 36)
                                }
                            }
                        }
                        .padding(.horizontal, Layout.cardPadding)
                        .padding(.vertical, 2)
                        .cardSurface()
                        .padding(.horizontal, Layout.edge)
                    }
                    .tabContentInsets()
                    .navigationTitle("More")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
    #endif
    private var history: [ReadingProgress] { libraryStore.history }

    /// Bumped on every load so a slow reply for an old source or query is
    /// dropped instead of overwriting the current results.
    @State private var request = 0
    /// The last listing page in the grid, and whether the source has another.
    @State private var loadedPage: Int64 = 1
    @State private var canLoadMore = false
    @State private var loadingMore = false
    @State private var moreFailure: String?
    /// Consecutive pages that only repeated titles already shown, so a listing
    /// that shifts while it is read does not end the feed on one overlap.
    @State private var duplicatePages = 0

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 12)]

    var body: some View {
        Group {
            #if os(iOS)
            home
                .fullScreenCover(item: $series) { selected in
                    seriesPage(selected)
                        .navigationTransition(.zoom(sourceID: tab == .library
                            ? SavedManga(sourceID: seriesSourceID, manga: selected).id : selected.id, in: seriesZoom))
                        // A cover is its own window as far as the status bar
                        // is concerned, so the app-wide switch is repeated here.
                        .hidesStatusBar(hideStatusBarInApp)
                        .fullScreenCover(item: $seriesReader) { session in
                            reader(session) { seriesReader = nil }
                                .navigationTransition(.zoom(sourceID: session.chapter.id, in: readerZoom))
                        }
                }
                // The reader cover hides the row itself, from its own switches.
                .fullScreenCover(item: $homeReader) { session in
                    reader(session) { homeReader = nil }
                }
            #else
            // Keep the grid mounted underneath the series page. That preserves
            // its scroll position and gives the cover a live source view for the
            // matched-geometry transition in both directions.
            ZStack {
                home

                if let series {
                    seriesPage(series)
                    .transition(.opacity)
                    .zIndex(1)
                }

                if let session = seriesReader ?? homeReader {
                    reader(session) {
                        seriesReader = nil
                        homeReader = nil
                    }
                    .transition(.opacity)
                    .zIndex(2)
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 560)
        #endif
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86), value: series?.id)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: (seriesReader ?? homeReader)?.id)
        // The whole app hides the status bar row when asked to; the reader has
        // its own switch, since it covers the screen.
        .hidesStatusBar(hideStatusBarInApp)
        .sheet(isPresented: $showSettings) {
            settings
                .safeAreaInset(edge: .bottom) {
                    HStack {
                        Spacer()
                        Button("Done") { showSettings = false }
                            .buttonStyle(.glass)
                    }
                    .padding(.horizontal, Layout.edge)
                    .padding(.vertical, 10)
                    .background(.bar)
                }
                #if os(macOS)
                .frame(width: 460, height: 560)
                #endif
        }
        .sheet(item: $browserLink) { link in
            InAppBrowser(url: link.url) { pass, userAgent in
                rememberSitePass(
                    sourceID: link.sourceID ?? seriesSourceID,
                    cookie: pass,
                    userAgent: userAgent
                )
                siteCheckVersion += 1
            }
        }
        // A source's remembered site pass has to be in place before its first
        // request: asking first is what made every launch open on MangaDot's
        // browser-check failure until a retry went through.
        .task {
            loadSources()
            bakaImport.configure(tracking: tracking, libraryStore: libraryStore, sources: sources)
            solverKey = Secrets.value(for: "solverKey")
            await restoreSitePass()
            applySolver()
            load()
            // An update that is due runs on its own, so a launch keeps the
            // library's chapter lists fresh without a tap.
            updater.autoUpdate(entries: libraryStore.saved)
            // Sources are known now, so a launch can check MangaBaka without
            // waiting for the library to change.
            bakaImport.autoImportIfDue(preferredSource: UInt64(discoverPreferredSource) ?? 0)
        }
        #if DEBUG
        // Temporary review hook, to remove when the page is signed off: a
        // launch argument opens a series with no tap, so the layout can be
        // checked with `simctl launch … -openSeries 1`. A theme can be varied
        // the same way with `-seriesCoverArtTheme YES`, which the argument
        // domain reads without changing the saved setting.
        .task {
            guard ProcessInfo.processInfo.arguments.contains("-openSeries") else { return }
            try? await Task.sleep(for: .milliseconds(400))
            for _ in 0..<50 where libraryStore.history.isEmpty && libraryStore.saved.isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if let entry = libraryStore.saved.first {
                seriesSourceID = entry.sourceID
                series = entry.manga
            } else if let read = libraryStore.history.first {
                seriesSourceID = read.sourceID
                series = read.manga
            }
        }
        #endif
        // Signing in to a tracker is all tracking should need: the library is
        // linked in the background, and again as it grows.
        .task(id: trackingKey) {
            tracking.autoLink(entries: trackingEntries)
            bakaImport.autoImportIfDue(preferredSource: UInt64(discoverPreferredSource) ?? 0)
        }
        // Finishing a chapter can make a series caught up. Only that series'
        // cached list is read again for it, whichever tab the reading was on.
        .onChange(of: libraryStore.readChange) { _, change in
            guard let change else { return }
            Task { await noteCatchUp(for: change.series) }
        }
        // A closed series page may have cached a refreshed chapter list; only
        // that series' entry is read again, not every list in the library.
        .onChange(of: series?.id) { previous, _ in
            guard let previous, let entry = libraryStore.saved.first(where: { $0.id == previous }) else { return }
            Task { await reloadLibraryList(for: entry) }
        }
        // A page turn is written a moment later; leaving the app writes now.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                libraryStore.flush()
            } else if phase == .active {
                bakaImport.autoImportIfDue(preferredSource: UInt64(discoverPreferredSource) ?? 0)
                updater.autoUpdate(entries: libraryStore.saved)
            }
            if phase == .active, failure != nil, !busy, results.isEmpty, sections.isEmpty {
                // Coming back to the app asks the source again, so a check
                // passed in the browser meanwhile is picked up without a tap.
                retry()
            }
        }
        // The first source is loaded above, once the saved passes are in place;
        // every later switch loads on its own.
        .onChange(of: selection) { previous, _ in
            guard previous != 0 else { return }
            load()
        }
        // The window is shared with the Discover tab's Comick shelves, so a
        // change there re-ranks this one too instead of leaving it stale.
        .onChange(of: windowIndex) { _, _ in
            guard activeQuery == nil else { return }
            load()
        }
        .onChange(of: solverEndpoint) { _, _ in applySolver() }
        .onChange(of: solverKey) { _, key in
            Secrets.set(key, for: "solverKey")
            applySolver()
        }
        // A check just passed unlocks the grid that was refused for it.
        .onChange(of: siteCheckVersion) { _, _ in
            guard failure != nil else { return }
            retry()
        }
        // A pixel of WebView, so the check's page runs while the grid stays.
        .background {
            if let siteCheck {
                InAppWebView(webView: siteCheck.webView)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    private var settings: some View {
        ScrollView {
            settingsContent
                .padding([.horizontal, .bottom], Layout.edge)
                #if os(macOS)
                .padding(.top, Layout.edge)
                #endif
        }
        #if os(iOS)
        .tabContentInsets()
        #endif
        .sheet(isPresented: $showTrackingAccounts) {
            TrackingAccountsView(tracking: tracking, libraryStore: libraryStore,
                                 importer: bakaImport, sources: sources)
        }
        .sheet(isPresented: $showCategories) {
            CategoriesSettingsView()
        }
        .confirmationDialog("Clear reading history?", isPresented: $showClearHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { libraryStore.clearHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Continue Reading and last-read markers will be removed.")
        }
    }

    /// Every preference in one place, grouped into the same card rhythm the
    /// rest of the app uses instead of loose switches above bare captions.
    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Settings").font(.title2.bold())

            SettingsGroup("Discover") {
                Toggle("Use the internet globe for Discover", isOn: $discoverGlobeIcon)
                Toggle("Turbo mode", isOn: $discoverTurboMode)
                let readable = sources.filter { !$0.browseOnly }
                Picker("Preferred reading source", selection: Binding(
                    get: { readable.contains { String($0.id) == discoverPreferredSource } ? discoverPreferredSource : "" },
                    set: { discoverPreferredSource = $0 }
                )) {
                    Text("Automatic").tag("")
                    ForEach(readable) { source in
                        Text(source.name).tag(String(source.id))
                    }
                }
                .pickerStyle(.menu)
                .disabled(readable.isEmpty)
                settingsNote("Automatic uses the first reading source. Turbo skips the match list only when that source or your chosen source has one exact title match.")
            }

            #if os(iOS)
            SettingsGroup("Tab bar") {
                ForEach(tabSettings, id: \.tab) { item in
                    Toggle(item.tab.rawValue, isOn: item.isOn)
                }
                settingsNote("Settings stays in the tab bar when four or fewer content tabs are shown, and under More when the bar is full.")
            }

            SettingsGroup("Status bar") {
                Toggle("Hide while reading", isOn: $hideStatusBarInReader)
                Toggle("Hide everywhere in the app", isOn: $hideStatusBarInApp)
                settingsNote("The clock, battery and signal row at the top of the screen. Reading still counts either way.")
            }
            #endif

            SettingsGroup("Reading") {
                Picker("Series appearance", selection: $seriesCoverArtTheme) {
                    Text("Plain").tag(false)
                    Text("Cover Art").tag(true)
                }
                .pickerStyle(.menu)
            }

            SettingsGroup("Library") {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Tracking Accounts") { showTrackingAccounts = true }
                    Button("Categories…") { showCategories = true }
                }
                .buttonStyle(.glass)
                settingsNote("Shelves for the Library. Reading, Caught Up, Behind, Completed and Not Started fill themselves from your progress.")
            }

            SettingsGroup("AI recommendations") {
                AISettingsSection()
            }

            SettingsGroup("Challenge solver") {
                TextField("http://host:8191", text: $solverEndpoint)
                SecureField("API key, if it needs one", text: $solverKey)
                Text(solverValid
                     ? "A FlareSolverr-compatible service the core asks for a site check. Empty leaves every check to this app's own browser. The key is kept in the Keychain."
                     : "Enter the service's address, http://host:8191, or clear the field.")
                    .font(.caption)
                    .foregroundStyle(solverValid ? Color.secondary : Color.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            SettingsGroup("Data") {
                VStack(alignment: .leading, spacing: 8) {
                    Button("Clear reading history", role: .destructive) { showClearHistory = true }
                    Button("Clear reading stats", role: .destructive) { ReadingStats.shared.clear() }
                }
                .buttonStyle(.glass)
                settingsNote("Reading time starts again from zero; downloaded chapters stay.")
                Button("Clear cover and page cache") {
                    CoverCache.shared.clear()
                    PageImages.shared.clear()
                    CoverPalette.shared.clear()
                    Task {
                        await PageCache.shared.clear()
                        await SourceCache.shared.clear()
                    }
                }
                .buttonStyle(.glass)
                settingsNote("Series details, chapter lists and listings are cleared too. Downloaded chapters are not affected.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The caption under a settings control.
    private func settingsNote(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var home: some View {
        #if os(iOS)
        TabView(selection: $tab) {
            ForEach(shownTabs) { item in
                Tab(value: item) {
                    if item == .more {
                        moreContent
                    } else {
                        tabContent(item)
                    }
                } label: {
                    tabLabel(item.rawValue, icon: item == .discover ? discoverIcon : item.icon, item: item)
                }
            }
        }
        .onChange(of: shownTabs, initial: true) { _, tabs in
            if !tabs.contains(tab) {
                // Settings moving into More stays open there, and a hidden tab
                // becoming visible moves out of More with it.
                if let moreSelection, tabs.contains(moreSelection) {
                    tab = moreSelection
                    self.moreSelection = nil
                } else if tab == .settings, tabs.contains(.more) {
                    self.moreSelection = .settings
                    tab = .more
                } else if tabs.contains(.more), moreTabs.contains(tab) {
                    // Another tab was turned back on, which moved this one
                    // behind More. Stay on it instead of jumping away.
                    self.moreSelection = tab
                    tab = .more
                } else {
                    tab = tabs.first ?? .browse
                    moreSelection = nil
                }
            }
            if let moreSelection, !moreTabs.contains(moreSelection) {
                self.moreSelection = nil
            }
        }
        #else
        ZStack(alignment: .top) {
            // The tab switch sits at the top of the window, so the screen
            // under it has to fill that height even when it holds only an
            // empty state; otherwise the switch floats to the middle.
            Group {
                if tab == .browse {
                    browse
                } else if tab == .discover {
                    discoverView
                } else if tab == .library {
                    library
                } else if tab == .stats {
                    StatsView(onOpen: openFromStats)
                } else if tab == .history {
                    historyView
                } else {
                    downloads
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // One header for every tab: the switch, which ends in its own
            // search button, and Settings. Search itself only floats under
            // this header while it is open, so no tab carries it at rest.
            HStack(alignment: .top, spacing: 12) {
                TabBar(selection: $tab, discoverIcon: discoverIcon, onSearch: activateSearch)
                Spacer(minLength: 12)
                Button { showSettings = true } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.glass)
                .help("Settings")
                .accessibilityLabel("Settings")
            }
            .padding(.horizontal, Layout.edge)
            .padding(.top, 14)
        }
        #endif
    }

    private var discoverView: some View {
        DiscoverView(sources: sources, turboMode: discoverTurboMode, preferredSource: discoverPreferredSource) { source, manga in
            seriesSourceID = source
            series = manga
        }
    }

    private var browse: some View {
        ScrollView {
            VStack(spacing: 16) {
                if browseOnly {
                    Label("Web only · Titles open in the in-app browser", systemImage: "globe")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Layout.edge)
                }
                // A search replaces the feed; this is the way back to it.
                if let activeQuery {
                    HStack(spacing: 10) {
                        Text("Results for “\(activeQuery)”")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Browse") {
                            query = ""
                            load()
                        }
                        .buttonStyle(.glass)
                        .help("Back to the popular titles")
                    }
                    .padding(.horizontal, Layout.edge)
                }
                if activeQuery == nil {
                    let recent = recentReads
                    if !recent.isEmpty { recentlyRead(recent) }
                }
                // Cached rows stay on screen when a refresh fails, so the
                // failure has to be said out loud rather than swallowed.
                if let failure, !results.isEmpty || !sections.isEmpty {
                    HStack(spacing: 10) {
                        Text(failure)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 8)
                        Button("Try Again", action: retry)
                            .font(.caption)
                    }
                    .padding(.horizontal, Layout.edge)
                }
                if busy && results.isEmpty && sections.isEmpty {
                    skeleton
                } else if activeQuery == nil && browseOnly {
                    if sections.isEmpty {
                        emptyState
                    } else {
                        shelves
                    }
                } else if results.isEmpty {
                    emptyState
                } else {
                    grid
                }
            }
        }
        .scrollIndicators(.never)
        #if os(iOS)
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear
                .frame(height: 1)
                .background(Color(uiColor: .systemBackground), ignoresSafeAreaEdges: .top)
                .accessibilityHidden(true)
        }
        .contentMargins(.top, Layout.searchTop, for: .scrollContent)
        .contentMargins(.bottom, Layout.tabBottom, for: .scrollContent)
        .onScrollGeometryChange(for: Int.self) { geometry in
            let offset = geometry.contentOffset.y + geometry.contentInsets.top
            let maximum = max(0, geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom - geometry.containerSize.height)
            return Int((min(max(offset, 0), maximum) / 4).rounded())
        } action: { oldOffset, newOffset in
            guard oldOffset != newOffset else { return }
            let visible = newOffset == 0 || newOffset < oldOffset
            if visible != searchVisible {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    searchVisible = visible
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            searchBar
                .padding(.trailing, Layout.edge)
                .offset(y: searchVisible ? 0 : -80)
                .opacity(searchVisible ? 1 : 0)
                .allowsHitTesting(searchVisible)
                .accessibilityHidden(!searchVisible)
        }
        #else
        .contentMargins(.top, Layout.chrome, for: .scrollContent)
        // The Mac summons its search instead of keeping it on the page: the
        // field floats under the header only while it is open, so Browse's
        // first row stays free at rest.
        .overlay(alignment: .topTrailing) {
            if searchExpanded {
                searchBar
                    .padding(.top, Layout.header + 4)
                    .padding(.trailing, Layout.edge)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .onExitCommand { foldSearch() }
            }
        }
        #endif
        // Reaching the last rows is the primary trigger, but a near-bottom
        // check also covers a grid whose last card has already appeared.
        .onScrollGeometryChange(for: Bool.self) { geometry in
            let offset = geometry.contentOffset.y + geometry.contentInsets.top
            let bottom = geometry.contentSize.height + geometry.contentInsets.bottom
            return bottom - geometry.containerSize.height - offset < 700
        } action: { _, nearBottom in
            if nearBottom { loadMore() }
        }
    }

    private var grid: some View {
        VStack(spacing: 12) {
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(results) { manga in
                    Button {
                        open(manga)
                    } label: {
                        #if os(macOS)
                        CoverCard(manga: manga, hero: seriesZoom, titleOnCover: true)
                            .equatable()
                        #else
                        CoverCard(manga: manga, titleOnCover: true)
                            .equatable()
                            .matchedTransitionSource(id: manga.id, in: seriesZoom)
                        #endif
                    }
                    .buttonStyle(CardButtonStyle())
                    // Reaching the end of the grid fetches the next page, so
                    // the feed keeps going while the reader scrolls.
                    .onAppear {
                        if manga.id == results.last?.id { loadMore() }
                    }
                }
            }
            if canLoadMore {
                moreFooter
            }
        }
        .padding(.horizontal, Layout.cards)
        .padding(.bottom, Layout.edge)
    }

    /// The end of the grid: the next page loading, its failure, or a manual
    /// fallback when the automatic trigger could not run.
    @ViewBuilder
    private var moreFooter: some View {
        if let moreFailure {
            VStack(spacing: 8) {
                Text(moreFailure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") { loadMore() }
                    .buttonStyle(.glass)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else if loadingMore {
            ProgressView()
                .padding(.vertical, 10)
                .accessibilityLabel("Loading more series")
        } else if canLoadMore {
            Button("Load more") { loadMore() }
                .buttonStyle(.glass)
                .padding(.vertical, 8)
        }
    }

    /// Homepage shelves for a browse-only source such as Comick, whose feeds
    /// carry more than one ranking.
    private var shelves: some View {
        LazyVStack(alignment: .leading, spacing: 24) {
            if windows.count > 1 {
                WindowChips(windows: windows, selection: windowIndex) { index in
                    // `.onChange(of: windowIndex)` reloads the shelves.
                    windowIndex = index
                }
                .padding(.horizontal, Layout.edge)
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title)
                        .font(.title3.bold())
                        .padding(.horizontal, Layout.edge)

                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 2) {
                            ForEach(Array(section.mangas.enumerated()), id: \.element.id) { index, manga in
                                Button {
                                    open(manga)
                                } label: {
                                    CoverCard(manga: manga, rank: shelfRank(section, at: index), titleOnCover: true)
                                        .equatable()
                                        .frame(width: 148)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                        .padding(.horizontal, Layout.cards)
                    }
                    .scrollIndicators(.never)
                }
            }
        }
        .padding(.top, 4)
        .padding(.bottom, Layout.edge)
    }

    /// The page a source's check is passed on. Comix has a page of its own for
    /// it; everywhere else the check lives on the site's root.
    private func siteCheckURL(for sourceID: UInt64) -> URL? {
        guard let source = sources.first(where: { $0.id == sourceID }) else { return nil }
        let path = source.name == "Comix" ? "/@waf/challenge?return=/" : "/"
        return URL(string: source.baseUrl + path)
    }

    /// Opens a source's check in the sheet the user solves. The cookie is
    /// captured when that sheet closes.
    private func openSiteCheck(sourceID: UInt64) {
        siteCheck?.stop()
        siteCheck = nil
        guard let url = siteCheckURL(for: sourceID) else { return }
        browserLink = BrowserLink(url: url, sourceID: sourceID)
    }

    /// Tries the check off screen before bothering the user with a sheet: many
    /// challenges resolve on their own in a real WebView, and only the ones
    /// that wait for a person need the buttons.
    private func probeSiteCheck(sourceID: UInt64) {
        guard siteCheck == nil, browserLink == nil else { return }
        guard let source = sources.first(where: { $0.id == sourceID }),
              let url = URL(string: source.baseUrl) else { return }
        // One silent attempt per source. A check that passed and left the site
        // still refusing is found again by the next probe the moment it asks
        // for cookies, so retrying it here loaded a hidden page on a loop and
        // never settled. A source that answers again clears the mark.
        guard probedSiteChecks.insert(sourceID).inserted else { return }
        siteCheck = SiteCheckProbe(url: url) { pass, userAgent in
            rememberSitePass(sourceID: sourceID, cookie: pass, userAgent: userAgent)
            siteCheck = nil
            siteCheckVersion += 1
        } onExpire: { id in
            // The probe gave up, so drop it and its hidden WebView; otherwise
            // no later check in this session could start.
            if siteCheck?.id == id { siteCheck = nil }
        }
    }


    private func open(_ manga: Manga) {
        if browseOnly {
            if let url = URL(string: manga.url) {
                browserLink = BrowserLink(url: url)
            }
            return
        }
        seriesSourceID = selection
        series = manga
    }

    /// Refreshes every saved series' chapter list with one request at a time,
    /// so the sources see a trickle rather than a burst. Tapping it again stops
    /// the run after the request already in flight.
    private var libraryUpdate: some View {
        Button {
            if updater.running {
                updater.stop()
            } else {
                updater.start(entries: libraryStore.saved)
            }
        } label: {
            Label(updater.running ? "Stop" : "Update",
                  systemImage: updater.running ? "stop.circle" : "arrow.triangle.2.circlepath")
                .font(.callout)
                .iconOnlyOnPhone()
        }
        .fixedSize()
        .buttonStyle(.glass)
        .help("Fetch the chapter list of every saved series; it also runs on its own when due")
        .accessibilityLabel(updater.running ? "Stop updating the library" : "Update every saved series")
    }

    /// The library's filters, behind one button: a switch and a sort menu above
    /// the grid read as a settings bar for the whole screen.
    private var libraryFilter: some View {
        let filtering = libraryUnread || libraryRecentlyUpdated
        return Menu {
            Toggle("Unread only", isOn: $libraryUnread)
            Picker("Sort", selection: $libraryRecentlyUpdated) {
                Text("Recently saved").tag(false)
                Text("Recently updated").tag(true)
            }
        } label: {
            Label("Filter", systemImage: filtering
                  ? "line.3.horizontal.decrease.circle.fill"
                  : "line.3.horizontal.decrease.circle")
                .font(.callout)
                .iconOnlyOnPhone()
        }
        .fixedSize()
        .buttonStyle(.glass)
        .menuStyle(.button)
        .help("Unread only and sort order")
        .accessibilityLabel("Library filters")
    }

    /// Opens a series the stats screen names, by its `SavedManga` id. A title
    /// read without being saved is not in the library, but its history entry
    /// holds the whole series, and its key alone is enough to open the page.
    private func openFromStats(_ key: String) {
        if let entry = libraryStore.saved.first(where: { $0.id == key }) {
            seriesSourceID = entry.sourceID
            series = entry.manga
            return
        }
        if let read = libraryStore.history.first(where: { "\($0.sourceID):\($0.manga.id)" == key }) {
            seriesSourceID = read.sourceID
            series = read.manga
            return
        }
        // Nothing local left: the key is "sourceID:url", and the stats store
        // still knows the name and cover to open the page with.
        guard let split = key.firstIndex(of: ":"),
              let sourceID = UInt64(key[key.startIndex..<split]) else { return }
        let url = String(key[key.index(after: split)...])
        guard !url.isEmpty else { return }
        seriesSourceID = sourceID
        series = Manga.stub(
            url: url,
            title: ReadingStats.shared.titles[key] ?? "Series",
            cover: ReadingStats.shared.cover(of: key)
        )
    }

    private func seriesPage(_ manga: Manga) -> some View {
        let sourceID = seriesSourceID
        #if os(macOS)
        let hero: Namespace.ID? = results.contains(where: { $0.id == manga.id }) && tab == .browse ? seriesZoom : nil
        #else
        let hero: Namespace.ID? = nil
        #endif
        let progress = libraryStore.entry(sourceID: sourceID, manga: manga)
        let key = SavedManga(sourceID: sourceID, manga: manga).id
        return SeriesView(
            manga: manga,
            sourceID: sourceID,
            library: libraryStore,
            sourceName: sources.first { $0.id == sourceID }?.name,
            hero: hero,
            progress: progress,
            onReadState: { chapter, read in
                libraryStore.setRead(chapter, read: read, sourceID: sourceID, manga: manga)
            },
            onReadStateMany: { chapters, read in
                libraryStore.setRead(chapters, read: read, sourceID: sourceID, manga: manga)
            },
            siteCheckVersion: siteCheckVersion,
            onSiteCheck: { openSiteCheck(sourceID: sourceID) },
            onCheckNeeded: { _ in probeSiteCheck(sourceID: sourceID) },
            onTrack: { showSeriesTracking = true }
        ) { chapter, chapters in
            seriesReader = ReadSession(sourceID: sourceID, manga: manga, chapter: chapter, chapters: chapters,
                                       resume: progress?.chapter.id == chapter.id ? progress : nil)
        } onBack: {
            seriesReader = nil
            series = nil
        }
        .sheet(isPresented: $showSeriesTracking) {
            SeriesTrackingView(tracking: tracking, series: key, title: manga.title,
                               completed: LibraryStore.lastCompleted(progress?.completedChapters))
        }
    }

    private var library: some View {
        let entries = libraryStore.saved
        let byID = historyByID()
        let categories = CategoryStore.shared
        let shelves = smartShelves(entries: entries, historyByID: byID)
        let onShelf = entries.filter { entry in
            guard let shelf else { return true }
            if shelf.isUncategorizedShelf {
                return categories.categories(of: entry.id).isEmpty
            }
            if let smart = SmartShelf(rawValue: shelf) {
                return shelves[entry.id] == smart
            }
            return categories.categories(of: entry.id).contains(shelf)
        }
        let visible = onShelf.filter { entry in
            guard libraryQuery.isEmpty || entry.manga.title.localizedCaseInsensitiveContains(libraryQuery) else { return false }
            guard libraryUnread, let chapters = libraryChapters[entry.id], !chapters.isEmpty else { return true }
            let completed = byID[entry.id]?.completedChapters ?? []
            return chapters.contains { !completed.contains($0.readingKey) }
        }
        let dates = libraryChapters.mapValues { $0.map(\.uploadedAt).max() ?? 0 }
        let ordered = libraryRecentlyUpdated ? visible.sorted { dates[$0.id, default: 0] > dates[$1.id, default: 0] } : visible
        return Group {
            if entries.isEmpty {
                ContentUnavailableView("No Saved Manga", systemImage: HomeTab.library.icon,
                                       description: Text("Use the bookmark on a series page to save it here."))
                    .padding(.top, Layout.contentTop)
            } else {
                ScrollView {
                    HStack(alignment: .center, spacing: 10) {
                        Text("Library")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        libraryUpdate
                        libraryFilter
                    }
                    .padding(.horizontal, Layout.edge)
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Find in Library", text: $libraryQuery)
                            .textFieldStyle(.plain)
                        if !libraryQuery.isEmpty {
                            Button { libraryQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear library search")
                        }
                    }
                    .padding(10)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, Layout.edge)
                    HStack(spacing: 10) {
                        ShelfMenu(selection: $shelf) { showCategories = true }
                        Spacer(minLength: 8)
                    }
                    .padding(.horizontal, Layout.edge)
                    if let note = updater.running ? "Updating \(updater.done) of \(updater.total)…" : updater.report {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, Layout.edge)
                    }
                    if libraryUnread || libraryRecentlyUpdated {
                        Text("Based on the last loaded chapter lists. Titles without chapter data stay visible.")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, Layout.edge)
                    }
                    if ordered.isEmpty {
                        ContentUnavailableView(emptyShelfTitle, systemImage: emptyShelfIcon)
                    }
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(ordered) { entry in
                            Button {
                                seriesSourceID = entry.sourceID
                                series = entry.manga
                            } label: {
                                CoverCard(manga: entry.manga, titleOnCover: true)
                                    .equatable()
                                    #if os(iOS)
                                    .matchedTransitionSource(id: entry.id, in: seriesZoom)
                                    #endif
                            }
                            .buttonStyle(CardButtonStyle())
                        }
                    }
                    .padding(.horizontal, Layout.cards)
                    .padding(.vertical, 12)
                }
                .scrollIndicators(.never)
                .tabContentInsets()
            }
        }
        .task(id: shelfListsKey) {
            await loadShelves()
        }
    }

    /// The smart shelf each saved series falls on. A series whose chapter list
    /// has not been loaded is on none of them, rather than on the wrong one.
    private func smartShelves(entries: [SavedManga], historyByID: [String: ReadingProgress]) -> [String: SmartShelf] {
        var result: [String: SmartShelf] = [:]
        for entry in entries {
            guard let parts = shelfParts(entry: entry, historyByID: historyByID, lists: libraryChapters) else { continue }
            if let smart = SmartShelf.shelf(status: entry.manga.status, read: parts.read,
                                            total: parts.releases.count,
                                            caughtUpThrough: catchUp.caughtUpThrough(entry.id)) {
                result[entry.id] = smart
            }
        }
        return result
    }

    /// The releases a series is counted over, and how many of them are read.
    /// The shelves, the sweep and the one-series catch-up all use this, so
    /// they cannot disagree about whether a series has been read to the end.
    private func catchUpParts(chapters: [Chapter], completed: Set<String>) -> (releases: [Chapter], read: Int)? {
        let list = hideDuplicates ? SeriesView.preferredReleases(chapters) : chapters
        guard !list.isEmpty else { return nil }
        return (list, list.filter { completed.contains($0.readingKey) }.count)
    }

    private func shelfParts(entry: SavedManga, historyByID: [String: ReadingProgress],
                            lists: [String: [Chapter]]) -> (releases: [Chapter], read: Int)? {
        guard let chapters = lists[entry.id], !chapters.isEmpty else { return nil }
        let completed = historyByID[entry.id]?.completedChapters ?? []
        return catchUpParts(chapters: chapters, completed: completed)
    }

    /// The saved series and finished library updates are what change cached
    /// chapter lists for the library as a whole. A chapter being read changes
    /// none of them, and a series page's own list is reloaded on its own.
    private var shelfListsKey: [String] {
        libraryStore.saved.map(\.id) + ["update-\(updater.generation)"]
    }

    /// The history keyed the way a saved entry is.
    private func historyByID() -> [String: ReadingProgress] {
        Dictionary(history.map { ("\($0.sourceID):\($0.manga.id)", $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Loads every saved series' whole chapter list, as the series page cached
    /// it, and records their catch-up points in the same pass. This is the
    /// library-wide sweep: it runs when the saved series or a finished update
    /// change the lists as a group, not when a chapter is read, which re-reads
    /// only the one series it touched.
    private func loadShelves() async {
        let entries = libraryStore.saved
        var lists: [String: [Chapter]] = [:]
        for entry in entries {
            lists[entry.id] = await SourceCache.shared.value([Chapter].self, for: "chapters:\(entry.id)")
        }
        guard !Task.isCancelled else { return }
        libraryChapters = lists
        recordCatchUps(entries: entries, historyByID: historyByID(), lists: lists)
    }

    /// Records the catch-up point for one series from its own cached chapter
    /// list — the whole list its page stored, never a filtered view. One list is
    /// decoded, so finishing a chapter leaves the rest of the library alone.
    private func noteCatchUp(for series: String) async {
        guard let entry = libraryStore.saved.first(where: { $0.id == series }),
              let chapters = await SourceCache.shared.value([Chapter].self, for: "chapters:\(entry.id)")
        else { return }
        let completed = libraryStore.entry(sourceID: entry.sourceID, manga: entry.manga)?.completedChapters ?? []
        guard !Task.isCancelled,
              let parts = catchUpParts(chapters: chapters, completed: completed) else { return }
        catchUp.note(entry.id, read: parts.read, total: parts.releases.count)
    }

    /// Re-reads one saved series' cached chapter list after its page may have
    /// refreshed it, instead of reading every list in the library.
    private func reloadLibraryList(for entry: SavedManga) async {
        guard let chapters = await SourceCache.shared.value([Chapter].self, for: "chapters:\(entry.id)"),
              !Task.isCancelled else { return }
        libraryChapters[entry.id] = chapters
    }

    /// Notes every series that is read to the end, which is what lets a later,
    /// longer chapter list put it on Behind instead of Reading.
    private func recordCatchUps(entries: [SavedManga], historyByID: [String: ReadingProgress],
                                lists: [String: [Chapter]]) {
        for entry in entries {
            guard let parts = shelfParts(entry: entry, historyByID: historyByID, lists: lists) else { continue }
            catchUp.note(entry.id, read: parts.read, total: parts.releases.count)
        }
        catchUp.prune(keeping: Set(entries.map(\.id)))
    }

    private var emptyShelfTitle: String {
        if !libraryQuery.isEmpty { return "No Matching Manga" }
        guard let shelf else { return libraryUnread ? "No Unread Manga" : "Nothing Here" }
        if shelf.isUncategorizedShelf { return "Every series is in a category" }
        return "Nothing on \(shelf)"
    }

    private var emptyShelfIcon: String {
        if let shelf, let smart = SmartShelf(rawValue: shelf) { return smart.icon }
        return libraryUnread ? "checkmark.circle" : "books.vertical"
    }

    private var downloads: some View {
        DownloadsView(sources: sources, initialSource: selection) { sourceID, manga, chapter, chapters in
            let progress = history.first { $0.matches(sourceID: sourceID, manga: manga) && $0.chapter.id == chapter.id }
            homeReader = ReadSession(sourceID: sourceID, manga: manga, chapter: chapter, chapters: chapters,
                                     resume: progress, downloaded: true)
        }
    }

    private func reader(_ session: ReadSession, onBack: @escaping () -> Void) -> some View {
        let key = SavedManga(sourceID: session.sourceID, manga: session.manga).id
        return ReaderView(chapter: session.chapter, sourceID: session.sourceID,
                          mangaKey: key, mangaTitle: session.manga.title,
                          mangaCover: session.manga.thumbnailURL,
                          chapters: session.chapters,
                          resume: session.resume,
                          siteCheckURL: siteCheckURL(for: session.sourceID),
                          siteCheckVersion: siteCheckVersion,
                          onSitePass: { pass, userAgent in
                              rememberSitePass(sourceID: session.sourceID, cookie: pass, userAgent: userAgent)
                              siteCheckVersion += 1
                          }) { chapter, pageIndex, finished in
            libraryStore.record(sourceID: session.sourceID, manga: session.manga, chapter: chapter,
                                pageIndex: pageIndex, downloaded: session.downloaded, finished: finished)
            if finished, let number = chapter.number {
                tracking.sync(series: SavedManga(sourceID: session.sourceID, manga: session.manga).id,
                              chapter: Double(String(number)) ?? 0)
            }
        } onBack: { onBack() }
    }

    private var recentReads: [ReadingProgress] {
        // History keeps one position per source and series, newest first.
        let availableSources = Set(sources.map(\.id))
        return Array(history.lazy.filter { availableSources.contains($0.sourceID) }.prefix(2))
    }

    private func recentlyRead(_ entries: [ReadingProgress]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Recently Read")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if resuming {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 8)

            HStack(spacing: 0) {
                ForEach(entries) { recent in
                    Button {
                        resume(recent)
                    } label: {
                        CoverCard(manga: recent.manga, titleOnCover: true, aspectRatio: 1.5)
                            .equatable()
                            .frame(maxWidth: 176)
                    }
                    .buttonStyle(CardButtonStyle())
                    .disabled(resuming)
                    .accessibilityLabel(recent.manga.title)
                    .accessibilityHint("Continues reading on page \(recent.pageIndex + 1)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Layout.cards)
    }

    /// Reopens a series where it was left, from Browse or History.
    private func resume(_ recent: ReadingProgress) {
        guard !resuming else { return }
        resuming = true
        Task {
            let chapters = await resumeChapters(for: recent)
            defer { resuming = false }
            guard series == nil, homeReader == nil else { return }
            homeReader = ReadSession(sourceID: recent.sourceID, manga: recent.manga, chapter: recent.chapter,
                                     chapters: chapters, resume: recent, downloaded: recent.downloaded)
        }
    }

    /// Every series with a reading position, most recent first, so the last
    /// thing read is one tap away without going through the library.
    ///
    /// The chapters the last library update found sit above that history, so the
    /// count an update reports can be looked at rather than only seen.
    private var historyView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !updater.newChapters.isEmpty {
                    updatedChapters
                }
                if history.isEmpty {
                    ContentUnavailableView("No Reading History", systemImage: HomeTab.history.icon,
                                           description: Text("Series you read appear here, most recent first."))
                        .frame(maxWidth: .infinity)
                } else {
                    if !updater.newChapters.isEmpty {
                        Text("Reading history")
                            .font(.headline)
                            .padding(.horizontal, Layout.edge)
                            .padding(.top, 18)
                            .padding(.bottom, 2)
                    }
                    ForEach(history) { entry in
                        Button { resume(entry) } label: {
                            historyRow(entry)
                        }
                        .buttonStyle(.plain)
                        .disabled(resuming)
                        Divider().padding(.leading, 80)
                    }
                }
            }
            .padding(.bottom, 4)
        }
        .scrollIndicators(.never)
        .tabContentInsets()
    }

    /// The chapters an update found, newest first, each opening its series.
    private var updatedChapters: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("New chapters").font(.headline)
                Text("\(updater.newChapters.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Layout.edge)
            .padding(.bottom, 2)

            ForEach(updater.newChapters) { item in
                Button {
                    openFoundChapter(item)
                } label: {
                    foundChapterRow(item)
                }
                .buttonStyle(.plain)
                Divider().padding(.leading, 80)
            }
        }
    }

    private func foundChapterRow(_ item: NewChapter) -> some View {
        HStack(spacing: 12) {
            CachedCover(url: item.manga.thumbnailURL.flatMap { URL(string: $0) })
                .frame(width: 48, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.manga.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text(item.chapter.name.isEmpty ? "New chapter" : item.chapter.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(name(of: item.sourceID))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text("New")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.tint.opacity(0.15), in: Capsule())
        }
        .padding(.horizontal, Layout.edge)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the series")
    }

    /// Opens the series a found chapter belongs to; its chapter list is where
    /// the new release can be started.
    private func openFoundChapter(_ item: NewChapter) {
        seriesSourceID = item.sourceID
        series = item.manga
    }

    private func historyRow(_ entry: ReadingProgress) -> some View {
        HStack(spacing: 12) {
            CachedCover(url: entry.manga.thumbnailURL.flatMap { URL(string: $0) })
                .frame(width: 48, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.manga.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Text("\(entry.chapter.name.isEmpty ? "Chapter" : entry.chapter.name) · Page \(entry.pageIndex + 1)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(entry.downloaded ? "Downloaded" : name(of: entry.sourceID))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, Layout.edge)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Continues reading")
    }

    private func name(of sourceID: UInt64) -> String {
        sources.first { $0.id == sourceID }?.name ?? "Unknown source"
    }

    /// The reader's series as a tracker needs them, in the one form the library
    /// knows them: history and saved series merged, most recently read first.
    private var trackingEntries: [TrackedSeries] {
        libraryStore.rows().map {
            TrackedSeries(series: $0.series, title: $0.manga.title,
                          altTitles: $0.manga.altTitles, completed: $0.completed)
        }
    }

    /// Relinks when a service is signed in, or when the library grows. Sorted
    /// so reading an existing series again does not start a linking pass.
    private var trackingKey: String {
        (tracking.connectedNames + trackingEntries.map(\.series)).sorted().joined(separator: "|")
    }

    private func resumeChapters(for recent: ReadingProgress) async -> [Chapter] {
        let chapters: [Chapter]
        if recent.downloaded {
            chapters = await Task.detached(priority: .userInitiated) {
                let library = try? Core.downloads(sourceID: recent.sourceID)
                return library?.first { $0.id == recent.manga.id }?.chapters ?? []
            }.value
        } else {
            let key = "\(recent.sourceID):\(recent.manga.id)"
            let loaded: [Chapter]
            if let cached = await SourceCache.shared.value([Chapter].self, for: "chapters:\(key)"), !cached.isEmpty {
                loaded = cached
            } else {
                loaded = await Task.detached(priority: .userInitiated) {
                    (try? Core.chapters(sourceID: recent.sourceID, manga: recent.manga)) ?? []
                }.value
            }
            if hideDuplicates {
                let others = loaded.filter { chapter in
                    chapter.id != recent.chapter.id && (recent.chapter.number == nil || chapter.number != recent.chapter.number)
                }
                chapters = SeriesView.preferredReleases(others, preferring: SeriesReleasePreference.scanlator(for: key))
            } else {
                chapters = loaded
            }
        }
        return SeriesView.newestFirst(chapters.filter { $0.id != recent.chapter.id } + [recent.chapter])
    }

    private var skeleton: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(0..<8, id: \.self) { _ in
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: Layout.radius, style: .continuous))
                    .padding(8)
                    .opacity(0.6)
            }
        }
        .padding(.horizontal, Layout.cards)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: failure == nil ? "books.vertical" : "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
                .padding(.bottom, 2)

            Text(emptyTitle)
                .font(.headline)

            Text(failure ?? "Search \(sourceName) by title.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)

            if failure != nil {
                if failure?.contains("browser check") == true {
                    Button("Open site check") { openSiteCheck(sourceID: selection) }
                        .buttonStyle(.glassProminent)
                        .padding(.top, 6)
                }
                Button("Try Again", action: retry)
                    .buttonStyle(.glass)
                    .padding(.top, 6)
            } else if let moreFailure {
                Text(moreFailure)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") { loadMore() }
                    .buttonStyle(.glass)
                    .padding(.top, 6)
            } else if canLoadMore {
                Button("Load more") { loadMore() }
                    .buttonStyle(.glass)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, minHeight: 420)
        .padding(.horizontal, Layout.edge)
    }

    private var emptyTitle: String {
        if failure != nil {
            return sources.isEmpty ? "No sources loaded" : "Couldn’t load \(sourceName)"
        }
        if let activeQuery {
            return "No results for “\(activeQuery)”."
        }
        return sources.isEmpty ? "Find something to read" : "Nothing popular on \(sourceName)."
    }

    private var sourceName: String {
        sources.first { $0.id == selection }?.name ?? "this source"
    }

    /// Comick and any other source that only serves catalogue feeds.
    private var browseOnly: Bool {
        sources.first { $0.id == selection }?.browseOnly ?? false
    }

    /// The Browse tab's search, one control drawn the same way on both
    /// platforms: a glass circle with a magnifier at rest, and the field
    /// itself once opened. The Mac summons it from the tab switch, so the
    /// circle only shows on the phone; the field floats at the top-trailing
    /// corner on both, and folding it away leaves the page as it was.
    private var searchBar: some View {
        GlassEffectContainer(spacing: 16) {
            if searchExpanded {
                searchField
                    .frame(maxWidth: 440)
                    .glassEffect(.regular.interactive(), in: Capsule())
            } else {
                searchButton
                    .glassEffect(.regular.interactive(), in: Circle())
            }
        }
        .shadow(color: .black.opacity(0.38), radius: 18, y: 10)
    }

    /// The search at rest: a glass circle holding only the magnifier. When a
    /// query is filtering the grid, the results row on the page says so, so
    /// the circle carries no words of its own.
    private var searchButton: some View {
        Button(action: openSearch) {
            Image(systemName: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Search titles")
        .accessibilityLabel(activeQuery.map { "Search, showing results for \($0)" } ?? "Search titles")
    }

    /// The source a search reads, as a flat menu in the field: the name and
    /// a chevron, nothing boxed inside the capsule around it.
    private var sourceMenu: some View {
        Menu {
            ForEach(sources) { source in
                Button {
                    selection = source.id
                } label: {
                    HStack {
                        Text(source.browseOnly ? "\(source.name) · Web" : source.name)
                        if source.id == selection {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(sourceName).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 140, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .flatMenu()
        .disabled(sources.isEmpty)
        .help(sourceName)
        .accessibilityLabel("Source: \(sourceName)")
    }

    /// The open bar: a close button folds it back, then the source menu, the
    /// field and its buttons. One drawing for both platforms.
    private var searchField: some View {
        HStack(spacing: 8) {
            Button(action: foldSearch) {
                Image(systemName: "xmark")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close the search")
            .accessibilityLabel("Close the search")

            sourceMenu

            TextField("Search titles", text: $query)
                .textFieldStyle(.plain)
                #if os(iOS)
                .submitLabel(.search)
                #endif
                .focused($searchFocused)
                .onSubmit(submitSearch)

            if !query.isEmpty && !busy {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear the search")
            }

            if busy {
                ProgressView()
                    .controlSize(.small)
            }

            Button(action: submitSearch) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
            .disabled(!canSearch)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    private var canSearch: Bool {
        !busy && selection != 0 && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The tab switch's search button: Browse is where searches run, so it
    /// goes there first, then opens the field, from whichever tab is showing.
    private func activateSearch() {
        if tab != .browse { tab = .browse }
        openSearch()
    }

    private func openSearch() {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            searchExpanded = true
        }
        // The field only exists once the bar has grown into it.
        Task { @MainActor in searchFocused = true }
    }

    private func foldSearch() {
        searchFocused = false
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
            searchExpanded = false
        }
    }

    /// Submitting folds the bar: the grid below is the answer, and the
    /// filter stays visible in the results row (in the pill, on the phone).
    private func submitSearch() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        foldSearch()
        guard !term.isEmpty else { return }
        load(query: term)
    }

    /// A passed check lives in WebKit's cookie store, so a launch can reuse it
    /// with the user agent that earned it instead of asking for another. A check
    /// passed before this was remembered under one key, keep it for Comix.
    ///
    /// The first load waits for this: a source asked while its pass is still
    /// being read refuses the request, and the failure the reader then has to
    /// dismiss is the one that showed on every launch.
    private func restoreSitePass() async {
        if let legacy = UserDefaults.standard.string(forKey: "comixWebViewUA"),
           let comix = sources.first(where: { $0.name == "Comix" }) {
            UserDefaults.standard.set(legacy, forKey: agentKey(comix.id))
            UserDefaults.standard.removeObject(forKey: "comixWebViewUA")
        }
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard !cookies.isEmpty else { return }
        for source in sources {
            guard let agent = UserDefaults.standard.string(forKey: agentKey(source.id)),
                  let host = URL(string: source.baseUrl)?.host else { continue }
            let pass = cookies
                .filter { $0.domain.hasSuffix(host) }
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
            guard !pass.isEmpty else { continue }
            Core.setSitePass(sourceID: source.id, cookie: pass, userAgent: agent)
        }
    }

    /// Where the user agent that earned a source's check is remembered.
    private func agentKey(_ sourceID: UInt64) -> String {
        "siteCheckAgent.\(sourceID)"
    }

    /// Hands a check just passed in the WebView to its source, and remembers
    /// the agent it is bound to for the next launch.
    private func rememberSitePass(sourceID: UInt64, cookie: String, userAgent: String) {
        UserDefaults.standard.set(userAgent, forKey: agentKey(sourceID))
        Core.setSitePass(sourceID: sourceID, cookie: cookie, userAgent: userAgent)
    }

    /// The solver is a host setting, so the core keeps it for every source. An
    /// address that is not http(s) clears it, so the field can never say one
    /// thing while the core keeps solving with another.
    private func applySolver() {
        guard solverValid else {
            Core.setSolver(endpoint: "", key: "")
            return
        }
        let endpoint = solverEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = solverKey.trimmingCharacters(in: .whitespacesAndNewlines)
        Core.setSolver(endpoint: endpoint, key: key)
    }

    /// An empty field means no service; anything else has to be an http(s) URL,
    /// because the core refuses to point a source anywhere else.
    private var solverValid: Bool {
        let endpoint = solverEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty else { return true }
        guard let url = URL(string: endpoint), let scheme = url.scheme?.lowercased() else {
            return false
        }
        return (scheme == "http" || scheme == "https") && url.host != nil
    }

    private func loadSources() {
        guard sources.isEmpty else { return }
        do {
            sources = try Core.sources()
            selection = sources.first?.id ?? 0
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Loads popular titles, or the query when one is given. Any reply that is
    /// no longer the newest request is dropped, so a slow source cannot
    /// overwrite a result the user has already moved on from.
    private func load(query text: String? = nil) {
        guard selection != 0 else { return }
        let term = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty field is not a search; keep the current grid.
        if let term, term.isEmpty { return }

        let sourceID = selection
        let showingSections = term == nil && browseOnly
        request += 1
        let token = request
        activeQuery = term
        busy = true
        failure = nil
        moreFailure = nil
        loadingMore = false
        canLoadMore = false
        loadedPage = 1
        duplicatePages = 0
        // A request replaces what the grid holds: a failed search then reads as
        // a failure instead of showing the feed's rows under its own heading.
        results = []
        sections = []

        Task {
            // The last answer this source gave draws at once, so a launch opens
            // on the grid while the same request is made again behind it.
            if term == nil {
                await showCachedListing(sourceID: sourceID, shelves: showingSections, token: token)
            }
            guard token == request else { return }

            do {
                if showingSections {
                    let labels = try await Task.detached(priority: .userInitiated) {
                        try Core.windows(sourceID: sourceID)
                    }.value
                    guard token == request else { return }
                    windows = labels
                    await SourceCache.shared.store(labels, for: "windows:\(sourceID)")
                    // A shorter list than the last source's falls back to the
                    // first window rather than asking for one that is not there.
                    // A source without windows leaves the choice alone.
                    let index = labels.isEmpty ? 0 : min(windowIndex, labels.count - 1)
                    if !labels.isEmpty {
                        windowIndex = index
                    }
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        try Core.sections(sourceID: sourceID, window: index)
                    }.value
                    guard token == request else { return }
                    sections = loaded
                    await SourceCache.shared.store(loaded, for: "sections:\(sourceID):\(index)")
                } else {
                    let listing = try await listingPage(sourceID: sourceID, term: term, page: 1)
                    guard token == request else { return }
                    results = listing.mangas
                    canLoadMore = listing.hasNextPage
                    if term == nil {
                        await SourceCache.shared.store(listing, for: "popular:\(sourceID)")
                    }
                }
                // The source answered, so a later refusal may be a fresh
                // challenge rather than the one already tried.
                probedSiteChecks.remove(sourceID)
            } catch {
                guard token == request else { return }
                failure = error.localizedDescription
                if failure?.contains("browser check") == true {
                    probeSiteCheck(sourceID: sourceID)
                }
            }
            busy = false
        }
    }

    /// The grid or the shelves this source answered with last time. It is only
    /// a placeholder: the request above still runs and replaces it.
    private func showCachedListing(sourceID: UInt64, shelves: Bool, token: Int) async {
        guard token == request else { return }
        if shelves {
            if windows.isEmpty,
               let stored = await SourceCache.shared.value([String].self, for: "windows:\(sourceID)") {
                guard token == request else { return }
                windows = stored
            }
            let index = windows.isEmpty ? 0 : max(0, min(windowIndex, windows.count - 1))
            guard let stored = await SourceCache.shared.value([MangaSection].self, for: "sections:\(sourceID):\(index)"),
                  token == request, sections.isEmpty else { return }
            sections = stored
        } else {
            guard let stored = await SourceCache.shared.value(MangaPage.self, for: "popular:\(sourceID)"),
                  token == request, results.isEmpty else { return }
            results = stored.mangas
            canLoadMore = stored.hasNextPage
        }
    }

    /// One listing page, from the source's search when there is a query and
    /// its popular feed otherwise.
    private func listingPage(sourceID: UInt64, term: String?, page: Int64) async throws -> MangaPage {
        try await Task.detached(priority: .userInitiated) {
            if let term {
                return try Core.searchPage(sourceID: sourceID, query: term, page: page)
            }
            return try Core.popularPage(sourceID: sourceID, page: page)
        }.value
    }

    /// Fetches the next listing page and appends it, keeping the grid's scroll
    /// position. Pages are deduplicated, so a source that repeats a title
    /// across pages cannot show it twice.
    private func loadMore() {
        guard canLoadMore, !loadingMore, !busy, selection != 0 else { return }
        let sourceID = selection
        let term = activeQuery
        let token = request
        let page = loadedPage + 1
        loadingMore = true
        moreFailure = nil

        Task {
            do {
                let listing = try await listingPage(sourceID: sourceID, term: term, page: page)
                guard token == request else { return }
                let known = Set(results.map(\.id))
                let fresh = listing.mangas.filter { !known.contains($0.id) }
                results += fresh
                loadedPage = page
                loadingMore = false

                guard listing.hasNextPage else {
                    canLoadMore = false
                    duplicatePages = 0
                    return
                }
                if fresh.isEmpty {
                    // A listing can shift between requests, so one page that
                    // only repeats what is shown is not the end. Ask for the
                    // next page automatically a few times, then keep the
                    // manual button so the feed never dead-ends.
                    duplicatePages += 1
                    canLoadMore = true
                    if duplicatePages < 3 { loadMore() }
                    return
                }
                duplicatePages = 0
                canLoadMore = true
            } catch {
                guard token == request else { return }
                loadingMore = false
                moreFailure = "Couldn’t load more. \(error.localizedDescription)"
            }
        }
    }

    private func retry() {
        if sources.isEmpty {
            loadSources()
        } else {
            load(query: activeQuery)
        }
    }
}

/// The "For you" row: MangaBaka's picks from the reader's own series, drawn
/// like any other shelf. Shown on the home screen and in the Library.
private struct ForYouShelf: View {
    let suggestions: [BakaSuggestion]
    let loading: Bool
    /// Retries a shelf that came back empty, so a network hiccup does not look
    /// like there is nothing to recommend.
    let retry: () -> Void
    let onOpen: (BakaSuggestion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("For you").font(.title3.bold())
                Spacer(minLength: 12)
                Link("From MangaBaka", destination: MangaBaka.site)
                    .font(.caption)
            }
            .padding(.horizontal, Layout.edge)

            if suggestions.isEmpty && loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Finding titles like the ones you read…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, Layout.edge)
            } else if suggestions.isEmpty {
                HStack(spacing: 10) {
                    Text("No recommendations yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Try Again", action: retry).font(.caption)
                }
                .padding(.horizontal, Layout.edge)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 2) {
                        ForEach(suggestions) { suggestion in
                            Button {
                                onOpen(suggestion)
                            } label: {
                                VStack(alignment: .leading, spacing: 0) {
                                    CoverCard(manga: suggestion.card).equatable()
                                    Text("Because you read \(suggestion.because)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .padding(.horizontal, 8)
                                }
                                .frame(width: 148)
                                .accessibilityElement(children: .combine)
                            }
                            .buttonStyle(CardButtonStyle())
                        }
                    }
                    .padding(.horizontal, Layout.cards)
                }
                .scrollIndicators(.never)
            }
        }
    }
}

private struct HeroSource: ViewModifier {
    let id: String
    let namespace: Namespace.ID?

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedGeometryEffect(id: id, in: namespace, isSource: true)
        } else {
            content
        }
    }
}

private extension View {
    func heroSource(id: String, namespace: Namespace.ID?) -> some View {
        modifier(HeroSource(id: id, namespace: namespace))
    }
}

/// The number the site marks a title with in a shelf: its three ranked shelves
/// are numbered, the newest and the completed rows are not.
private func shelfRank(_ section: MangaSection, at index: Int) -> Int? {
    let ranked = section.title.contains("Popular") || section.title.contains("Followed")
    return ranked ? index + 1 : nil
}

/// The site's rank chip shape: a square against the cover's top-left corner,
/// with the bottom-right corner rounded.
struct RankTag: Shape {
    var radius: CGFloat = 7

    func path(in rect: CGRect) -> Path {
        let radius = min(radius, min(rect.width, rect.height) / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Presses the whole card slightly, so choosing a title feels like touching it
/// rather than flipping a page.
private struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct CoverCard: View, Equatable {
    let manga: Manga
    /// The cover participates in the series-page hero transition on macOS.
    var hero: Namespace.ID? = nil
    /// The title's place in a ranked shelf, marked the way the site marks it.
    var rank: Int? = nil
    /// The name to show instead of `manga.title`, for a shelf that can show
    /// another language.
    var title: String? = nil
    var titleOnCover = false
    var aspectRatio: CGFloat = 2.0 / 3.0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            cover
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08))
                }

            if !titleOnCover {
                Text(title ?? manga.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)

                Text(manga.author ?? " ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    private var cover: some View {
        Color.clear
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                CachedCover(url: manga.thumbnailURL.flatMap { URL(string: $0) })
            }
            .overlay(alignment: .bottomLeading) {
                if titleOnCover {
                    Text(title ?? manga.title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.horizontal, .bottom], 8)
                        .padding(.top, 18)
                        .background {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.8), location: 0.3),
                                .init(color: .black.opacity(0.92), location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                }
            }
            .overlay(alignment: .topLeading) {
                if let rank {
                    rankTag(rank)
                }
            }
            .clipped()
            .heroSource(id: manga.id, namespace: hero)
    }

    /// The site's rank chip: flush with the cover's top-left corner, with the
    /// bottom-right corner rounded.
    private func rankTag(_ rank: Int) -> some View {
        Text("\(rank)")
            .font(.caption.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.black.opacity(0.7), in: RankTag())
    }

}

/// The site's ranked-window chips (`7d` / `1m` / `3m`), which re-rank every
/// shelf for the window chosen.
private struct WindowChips: View {
    let windows: [String]
    let selection: Int
    let choose: (Int) -> Void

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                ForEach(windows.indices, id: \.self) { index in
                    let active = index == selection
                    Button {
                        guard !active else { return }
                        choose(index)
                    } label: {
                        Text(windows[index])
                            .font(.caption.weight(.medium))
                            .foregroundStyle(active ? Color.primary : Color.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .glassEffect(
                                active ? .regular.tint(.accentColor.opacity(0.22)).interactive() : .regular.interactive(),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? [.isSelected] : [])
                }
            }
        }
    }
}

private struct DiscoverView: View {
    let sources: [SourceRow]
    let turboMode: Bool
    let preferredSource: String
    let onOpen: (UInt64, Manga) -> Void
    @State private var text = ""
    @State private var useAI = false
    /// The endpoint, model and key are the ones in Settings: one store, so the
    /// two screens cannot disagree.
    @ObservedObject private var ai = AISettings.shared
    @State private var aiKey = ""
    @State private var recommendations: [Recommendation] = []
    @State private var busy = false
    @State private var error: String?
    @State private var searched = false
    @State private var comickSections: [MangaSection] = []
    @State private var comickWindows: [String] = []
    @AppStorage("comickWindow") private var windowIndex = 0
    /// Show Comick's English name where it lists one, instead of the name the
    /// site shows.
    @AppStorage("comickEnglishTitles") private var englishTitles = false
    /// Comick's feeds carry one title and no alternate names, so a card's
    /// English name and alternates are asked for only when they are wanted,
    /// one request at a time, and kept for later visits.
    @State private var comickExtras: [String: Manga] = [:]
    @State private var enrichQueue: [Manga] = []
    @State private var enrichRequested: Set<String> = []
    @State private var enriching = false
    @State private var comickError: String?
    @State private var comickLoading = false
    @State private var comickLoaded = false
    @State private var picked: Lookup?
    @State private var turboStatus: String?
    /// A result waiting for the sheet to finish dismissing before it opens.
    @State private var pendingOpen: SearchMatch?
    @State private var pendingBrowser: BrowserLink?
    @State private var found: [SearchMatch] = []
    @State private var finding = false
    @State private var unavailableSources: [String] = []
    @State private var submittedTitle = ""
    @State private var lookupID = UUID()
    /// The title in the lookup sheet's field. Comick titles often differ from
    /// the source's, so the query is editable before it is searched again.
    @State private var searchText = ""
    /// Site page opened in the in-app browser sheet.
    @State private var browserLink: BrowserLink?
    /// Reading positions and saved series, which the For You shelf is built
    /// from: the reader's own taste is what it recommends away from.
    @ObservedObject private var library = LibraryStore.shared
    @State private var suggestions: [BakaSuggestion] = []
    @State private var suggestionsLoading = true
    /// The recommendation whose lookup sheet is open, and a source match chosen
    /// from it that waits for that sheet to dismiss.
    @State private var suggestionLookup: BakaSuggestion?
    @State private var pendingSuggestion: (sourceID: UInt64, manga: Manga)?

    private struct Lookup: Identifiable {
        let id = UUID()
        let title: String
        var altTitles: [String] = []
        var comickURL: URL?
    }

    private struct SearchMatch: Identifiable {
        let source: SourceRow
        let manga: Manga
        var id: String { "\(source.id):\(manga.id)" }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Discover")
                    .font(.title.bold())
                    .padding(.horizontal, Layout.edge)
                if suggestionsLoading || !suggestions.isEmpty {
                    forYou
                }
                if comick != nil {
                    comickShelves
                    Divider()
                        .padding(.horizontal, Layout.edge)
                        .padding(.vertical, 2)
                }
                VStack(alignment: .leading, spacing: 14) {
                    Text("From a thread").font(.title3.bold())
                    Text("Paste a Reddit post and its comments. A link alone cannot be read.")
                        .foregroundStyle(.secondary)
                    TextEditor(text: $text)
                        .frame(minHeight: 150)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                    Toggle("Use AI", isOn: $useAI)
                    if useAI {
                        Text(ai.configured
                             ? "The pasted text is sent to \(ai.model) at this endpoint and charges may apply."
                             : "No AI key yet. Add one in Settings → AI recommendations, or leave this off.")
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("HTTPS endpoint", text: $ai.endpoint)
                        TextField("Model", text: $ai.model)
                        SecureField(ai.configured ? "Key saved in the Keychain" : "API key", text: $aiKey)
                        if !aiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button("Save Key") {
                                ai.setKey(aiKey)
                                aiKey = ""
                            }
                        }
                    } else {
                        Text("Local pattern matching; no API key required.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Find recommendations") { scan() }
                        .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (useAI && !ai.configured))
                    if busy { ProgressView("Reading thread…") }
                    if let error { Text(error).foregroundStyle(.red) }
                    if searched && recommendations.isEmpty && !busy && error == nil {
                        Text("No recommendations found.").foregroundStyle(.secondary)
                    }
                    ForEach(recommendations) { recommendation in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(recommendation.title).font(.headline)
                            if let quote = recommendation.quote { Text("“\(quote)”").font(.callout) }
                            if let why = recommendation.why { Text(why).font(.caption).foregroundStyle(.secondary) }
                            Button("Find reading sources") {
                                lookUp(Lookup(title: recommendation.title))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Layout.cardPadding)
                        .cardSurface()
                    }
                }
                .padding(.horizontal, Layout.edge)
            }
            .padding(.bottom, 16)
        }
        #if os(macOS)
        .contentMargins(.top, turboStatus == nil ? Layout.chrome : 0, for: .scrollContent)
        #else
        .tabContentInsets()
        #endif
        .task(id: comick?.id) { await loadComick() }
        .task(id: recommendationKey) { await loadSuggestions() }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let turboStatus {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(turboStatus).font(.callout)
                    Spacer()
                    Button("Cancel", action: cancelTurbo)
                }
                .padding(12)
                .background(.bar)
                #if os(macOS)
                .padding(.top, Layout.header)
                #endif
            }
        }
        .onDisappear(perform: cancelTurbo)
        .sheet(item: $picked, onDismiss: openPending) { lookup in
            #if os(macOS)
            matchResults(for: lookup).frame(minWidth: 480, minHeight: 460)
            #else
            matchResults(for: lookup)
            #endif
        }
        .sheet(item: $browserLink) { link in
            InAppBrowser(url: link.url)
        }
        .sheet(item: $suggestionLookup, onDismiss: openPendingSuggestion) { suggestion in
            SourceLookupSheet(
                title: suggestion.series.name,
                note: "Because you read \(suggestion.because)",
                site: suggestion.series.site,
                sources: sources,
                preferring: UInt64(preferredSource) ?? 0
            ) { sourceID, manga in
                pendingSuggestion = (sourceID, manga)
            }
        }
    }

    /// The catalog-only source whose feeds fill the Discover shelves.
    private var comick: SourceRow? { sources.first { $0.name == "Comick" } }

    /// The name a Comick card shows: its English one when the reader asked for
    /// English and the source listed a different one.
    private func title(of manga: Manga) -> String {
        guard englishTitles, let english = comickExtras[manga.url]?.englishTitle, !english.isEmpty else {
            return manga.title
        }
        return english
    }

    /// Every name the tapped series is known by, so the lookup and turbo mode
    /// can match a source that files it under a different one.
    private func names(for manga: Manga, shown: String) -> [String] {
        let extra = comickExtras[manga.url]?.altTitles ?? []
        var names: [String] = []
        var seen: Set<String> = []
        for name in [shown, manga.title] + extra + manga.altTitles
        where !name.isEmpty && seen.insert(name.lowercased()).inserted {
            names.append(name)
        }
        return names
    }

    /// Looks the card up in Comick's own search, the one reply that carries a
    /// series' alternate titles and English name, and keeps the answer.
    private func loadEnglishTitle(for manga: Manga) async {
        guard englishTitles, comick != nil else { return }
        let url = manga.url
        if comickExtras[url] != nil { return }
        if let stored = await SourceCache.shared.value(Manga.self, for: "comick:manga:\(url)") {
            comickExtras[url] = stored
            return
        }
        guard enrichRequested.insert(url).inserted else { return }
        enrichQueue.append(manga)
        await drainEnrichQueue()
    }

    /// One Comick request at a time, so a shelf of cards stays polite.
    private func drainEnrichQueue() async {
        guard !enriching else { return }
        enriching = true
        defer { enriching = false }
        while !enrichQueue.isEmpty {
            let manga = enrichQueue.removeFirst()
            let url = manga.url
            guard englishTitles, comickExtras[url] == nil, let id = comick?.id else {
                // Left for the next time the option is turned on.
                if !englishTitles { enrichRequested.remove(url) }
                continue
            }
            let results = (try? await Task.detached(priority: .utility) {
                try Core.search(sourceID: id, query: manga.title)
            }.value) ?? []
            let match = results.first { $0.url == url }
                ?? results.first { normalizedTitle($0.title) == normalizedTitle(manga.title) }
            guard let match else {
                // A failed reply can be tried again the next time the card shows.
                enrichRequested.remove(url)
                continue
            }
            await SourceCache.shared.store(match, for: "comick:manga:\(url)")
            comickExtras[url] = match
        }
    }

    /// Every source that can serve chapters, with the preferred source first
    /// so its closest match still wins a tie.
    private var readableSources: [SourceRow] {
        let readable = sources.filter { !$0.browseOnly }
        guard let preferred = readable.first(where: { String($0.id) == preferredSource }) else { return readable }
        return [preferred] + readable.filter { $0.id != preferred.id }
    }

    /// The reader's own series as MangaBaka seeds: what was read most recently
    /// first, then the saved list, one row per title.
    private var bakaSeeds: [BakaSeed] {
        var seen: Set<String> = []
        var seeds: [BakaSeed] = []
        for manga in library.history.map(\.manga) + library.saved.map(\.manga) {
            let key = MangaBaka.normalized(manga.title)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            seeds.append(BakaSeed(title: manga.title, altTitles: manga.altTitles))
            if seeds.count == 8 { break }
        }
        return seeds
    }

    /// Reloads the shelf when the reader's own series change.
    private var recommendationKey: String {
        (library.saved.map(\.id) + library.history.map(\.id)).sorted().joined(separator: "|")
    }

    /// Asks MangaBaka what readers of the library's series also read.
    private func loadSuggestions() async {
        let seeds = bakaSeeds
        guard !seeds.isEmpty else {
            suggestions = []
            suggestionsLoading = false
            return
        }
        suggestionsLoading = true
        let owned = library.saved.map(\.manga) + library.history.map(\.manga)
        let excluding = Set(owned.flatMap { [$0.title] + $0.altTitles }.map(MangaBaka.normalized))
        let found = await MangaBaka.recommendations(seeds: seeds, excluding: excluding)
        guard !Task.isCancelled else { return }
        suggestions = found
        suggestionsLoading = false
    }

    /// MangaBaka's picks from the reader's own series. A pick opens by finding
    /// it on a reading source, because MangaBaka only lists it.
    private var forYou: some View {
        ForYouShelf(
            suggestions: suggestions,
            loading: suggestionsLoading,
            retry: { Task { await loadSuggestions() } }
        ) { suggestion in
            suggestionLookup = suggestion
        }
    }

    /// Opens the source match picked in a recommendation's sheet once that
    /// sheet has finished dismissing.
    private func openPendingSuggestion() {
        guard let pending = pendingSuggestion else { return }
        pendingSuggestion = nil
        onOpen(pending.sourceID, pending.manga)
    }

    @ViewBuilder
    private var comickShelves: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Comick").font(.title3.bold())
                Spacer(minLength: 12)
                Toggle("English titles", isOn: $englishTitles)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
                    .help("Show Comick's English name where it lists one")
                    .accessibilityLabel("Show English titles on Comick")
            }
            .padding(.horizontal, Layout.edge)
            Text(turboMode ? "Turbo on" : "Tap a title to find reading sources")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, Layout.edge)
            if comickWindows.count > 1 {
                WindowChips(windows: comickWindows, selection: windowIndex) { index in
                    guard index != windowIndex else { return }
                    windowIndex = index
                    Task { await loadComick(refresh: true) }
                }
                .padding(.horizontal, Layout.edge)
            }
            if let comickError {
                HStack(spacing: 10) {
                    Text(comickError).font(.callout).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadComick() } }
                        .buttonStyle(.glass)
                }
                .padding(.horizontal, Layout.edge)
            } else if !comickLoaded {
                ProgressView().controlSize(.small).frame(height: 90)
            } else if comickSections.isEmpty {
                Text("Comick returned no titles.").font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, Layout.edge)
            } else {
                ForEach(comickSections) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(section.title).font(.headline)
                            .padding(.horizontal, Layout.edge)
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 2) {
                                ForEach(Array(section.mangas.enumerated()), id: \.element.id) { index, manga in
                                    let shown = title(of: manga)
                                    Button {
                                        lookUp(Lookup(title: shown, altTitles: names(for: manga, shown: shown), comickURL: URL(string: manga.url)))
                                    } label: {
                                        CoverCard(manga: manga, rank: shelfRank(section, at: index), title: shown)
                                            .equatable()
                                            .frame(width: 148)
                                    }
                                    .buttonStyle(CardButtonStyle())
                                    .task(id: "\(manga.url)|\(englishTitles)") { await loadEnglishTitle(for: manga) }
                                    .contextMenu {
                                        if let url = URL(string: manga.url) {
                                            Button {
                                                browserLink = BrowserLink(url: url)
                                            } label: {
                                                Label("Open on Comick", systemImage: "safari")
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, Layout.cards)
                        .scrollIndicators(.never)
                    }
                }
            }
        }
    }

    private func loadComick(refresh: Bool = false) async {
        guard let comick, !comickLoading, refresh || !comickLoaded else { return }
        let id = comick.id
        comickLoading = true
        comickError = nil
        // The shelves this source gave last time draw at once; the fresh copy
        // lands behind them.
        if comickSections.isEmpty {
            if let stored = await SourceCache.shared.value([String].self, for: "windows:\(id)") {
                comickWindows = stored
            }
            let index = comickWindows.isEmpty ? 0 : max(0, min(windowIndex, comickWindows.count - 1))
            if let stored = await SourceCache.shared.value([MangaSection].self, for: "sections:\(id):\(index)") {
                comickSections = stored
                comickLoaded = true
            }
        }
        do {
            comickWindows = try await Task.detached(priority: .userInitiated) {
                try Core.windows(sourceID: id)
            }.value
            await SourceCache.shared.store(comickWindows, for: "windows:\(id)")
            let index = comickWindows.isEmpty ? 0 : min(windowIndex, comickWindows.count - 1)
            if !comickWindows.isEmpty {
                windowIndex = index
            }
            comickSections = try await Task.detached(priority: .userInitiated) {
                try Core.sections(sourceID: id, window: index)
            }.value
            await SourceCache.shared.store(comickSections, for: "sections:\(id):\(index)")
            comickLoaded = true
        } catch {
            // Shelves already on screen stay there: only a first load with
            // nothing to show reports the failure.
            if comickSections.isEmpty {
                comickError = error.localizedDescription
            }
        }
        comickLoading = false
    }

    /// Comick cannot open a series, so a tapped trend is searched for in every
    /// source that can serve chapters, preferred source first. Turbo mode opens
    /// the preferred source's best match instead of asking, falling back to the
    /// sheet when nothing is close.
    private func lookUp(_ lookup: Lookup) {
        guard turboMode, let source = readableSources.first else {
            showLookup(lookup)
            return
        }
        turboLookUp(lookup, in: source)
    }

    private func turboLookUp(_ lookup: Lookup, in source: SourceRow) {
        let token = UUID()
        lookupID = token
        turboStatus = "Looking for “\(lookup.title)” on \(source.name)…"
        Task {
            let results = try? await Task.detached(priority: .userInitiated) {
                try Core.search(sourceID: source.id, query: lookup.title)
            }.value
            guard lookupID == token else { return }
            turboStatus = nil
            let titles = Set(([lookup.title] + lookup.altTitles).map(normalizedTitle).filter { !$0.isEmpty })
            var seen: Set<String> = []
            let exact = (results ?? []).filter { manga in
                ([manga.title] + manga.altTitles).contains { titles.contains(normalizedTitle($0)) }
                    && seen.insert(manga.id).inserted
            }
            if exact.count == 1, let match = exact.first {
                onOpen(source.id, match)
            } else {
                showLookup(lookup)
            }
        }
    }

    private func normalizedTitle(_ title: String) -> String {
        title.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func cancelTurbo() {
        guard turboStatus != nil else { return }
        turboStatus = nil
        lookupID = UUID()
    }

    private func showLookup(_ lookup: Lookup) {
        turboStatus = nil
        pendingOpen = nil
        pendingBrowser = nil
        searchText = lookup.title
        picked = lookup
        search(lookup.title, in: readableSources)
    }

    private func search(_ title: String, in sources: [SourceRow]) {
        let token = UUID()
        lookupID = token
        submittedTitle = title
        found = []
        unavailableSources = []
        finding = !sources.isEmpty
        guard finding else { return }
        Task {
            var errors: [String] = []
            for source in sources {
                do {
                    let results = try await Task.detached(priority: .userInitiated) {
                        try Core.search(sourceID: source.id, query: title)
                    }.value
                    guard lookupID == token, picked != nil else { return }
                    var seen: Set<String> = []
                    found.append(contentsOf: results.filter { seen.insert($0.id).inserted }
                        .map { SearchMatch(source: source, manga: $0) })
                    found = ranked(found, for: title)
                } catch {
                    guard lookupID == token, picked != nil else { return }
                    errors.append(source.name)
                }
            }
            unavailableSources = errors
            finding = false
        }
    }

    /// Exact title matches first, so a loose match cannot push the right series
    /// below the fold in a small sheet.
    private func ranked(_ matches: [SearchMatch], for title: String) -> [SearchMatch] {
        let target = normalizedTitle(title)
        func score(_ manga: Manga) -> Int {
            let name = normalizedTitle(manga.title)
            if name == target || manga.altTitles.contains(where: { normalizedTitle($0) == target }) { return 0 }
            if name.hasPrefix(target) || target.hasPrefix(name) { return 1 }
            if name.contains(target) { return 2 }
            return 3
        }
        return matches.enumerated()
            .sorted { (score($0.element.manga), $0.offset) < (score($1.element.manga), $1.offset) }
            .map(\.element)
    }

    private func runSearch() {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        search(term, in: readableSources)
    }

    /// Opening waits for the sheet to finish dismissing; presenting a series
    /// from under a closing sheet drops the zoom transition on iOS.
    private func openPending() {
        // A dismissal can land after the next card was already tapped. Bumping
        // the lookup token then discards that search, leaving its sheet stuck
        // on "Searching…", so only a chosen match ends a lookup here.
        guard picked == nil else { return }
        if let match = pendingOpen {
            pendingOpen = nil
            onOpen(match.source.id, match.manga)
        } else if let link = pendingBrowser {
            pendingBrowser = nil
            browserLink = link
        }
    }

    private func matchResults(for lookup: Lookup) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lookup.title).font(.headline).lineLimit(1)
                    Text(finding ? "Searching reading sources…" : "Reading sources")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                // The sheet can hand this row less height than it asks for,
                // which clipped the second line.
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                Button("Done") { picked = nil }
            }
            .padding(.horizontal, Layout.edge)
            .padding(.top, 16)
            .padding(.bottom, 10)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                TextField("Search a different title", text: $searchText)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .submitLabel(.search)
                    #endif
                    .onSubmit(runSearch)

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear the title")
                }

                Button("Search", action: runSearch)
                    .buttonStyle(.glass)
                    .disabled(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, Layout.edge)
            .padding(.bottom, 14)

            Divider()
            ScrollView {
                VStack(spacing: 12) {
                    if let url = lookup.comickURL {
                        Button {
                            pendingBrowser = BrowserLink(url: url)
                            picked = nil
                        } label: {
                            Label("Open on Comick", systemImage: "globe")
                        }
                        .buttonStyle(.glass)
                    }
                    if found.isEmpty && !finding {
                        if readableSources.isEmpty {
                            Text("No reading sources are available.")
                        } else if unavailableSources.count == readableSources.count {
                            Text("Reading sources couldn’t be reached for “\(submittedTitle)”.")
                        } else {
                            Text("No results for “\(submittedTitle)” in the sources that responded.")
                        }
                    }
                    if !unavailableSources.isEmpty {
                        Text("Couldn’t search: \(unavailableSources.joined(separator: ", "))")
                        Button("Retry") { search(submittedTitle, in: readableSources) }
                            .buttonStyle(.glass)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(Layout.edge)

                if !found.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 6)], spacing: 6) {
                        ForEach(found) { match in
                            Button {
                                pendingOpen = match
                                picked = nil
                            } label: {
                                VStack(alignment: .leading, spacing: 0) {
                                    CoverCard(manga: match.manga).equatable()
                                    Text(match.source.name)
                                        .font(.caption).foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                }
                            }
                            .buttonStyle(CardButtonStyle())
                        }
                    }
                    .padding(.horizontal, Layout.cards)
                }
                if finding {
                    ProgressView()
                        .accessibilityLabel("Searching reading sources")
                        .padding(14)
                }
            }
        }
    }

    private func scan() {
        let thread = text
        let ai = useAI && self.ai.configured
            ? DiscoverAI(base_url: self.ai.endpoint, model: self.ai.model, key: self.ai.key)
            : nil
        busy = true
        error = nil
        recommendations = []
        searched = true
        Task {
            do {
                recommendations = try await Task.detached(priority: .userInitiated) {
                    try Core.discover(text: thread, ai: ai)
                }.value
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

}

/// A site check run off screen, for the challenges that resolve themselves: the
/// site loads in a WebView the user never sees, and the moment that page holds a
/// clearance cookie the source is given the cookies and the agent they belong to.
///
/// A challenge that waits for a person to tick a box cannot pass here. This
/// gives up after a few seconds and leaves the visible sheet, which the buttons
/// on the grid and the series screen open, to the user.
@MainActor
private final class SiteCheckProbe {
    /// Names this attempt, so a late expiry cannot clear a newer probe.
    let id = UUID()
    let webView: WKWebView
    private let host: String
    private let onPass: (String, String) -> Void
    /// Called when the budget runs out, so the host can drop this probe and
    /// its hidden WebView and a later check can start.
    private let onExpire: (UUID) -> Void
    private var finished = false

    /// Long enough for a page and its check to run, short enough that the user
    /// is not left wondering whether anything happened.
    private static let budget = 20

    init(
        url: URL,
        onPass: @escaping (String, String) -> Void,
        onExpire: @escaping (UUID) -> Void
    ) {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        self.webView = webView
        self.host = url.host ?? ""
        self.onPass = onPass
        self.onExpire = onExpire
        webView.load(URLRequest(url: url))

        Task { @MainActor [weak self] in
            for _ in 0..<Self.budget {
                try? await Task.sleep(for: .seconds(1))
                // A pass ends the attempt, so the loop only keeps the budget.
                guard let probe = self, !probe.finished else { return }
                probe.check()
            }
            self?.expire()
        }
    }

    /// Ends the attempt: the sheet is about to take over, or the budget ran out.
    func stop() {
        guard !finished else { return }
        finished = true
        webView.stopLoading()
        // A stopped page can still hold its content process; an empty document
        // and dropping the view lets WebKit release both.
        webView.loadHTMLString("", baseURL: nil)
        webView.removeFromSuperview()
    }

    /// The budget ran out with no pass. The host drops this probe, which is
    /// what lets a later attempt start at all.
    private func expire() {
        guard !finished else { return }
        stop()
        onExpire(id)
    }

    /// A clearance cookie is what a site hands a browser that passed, so it is
    /// also what the source has to send with its own requests.
    private func check() {
        guard !host.isEmpty else { return }
        let host = self.host
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            let passed = cookies.contains {
                $0.name == "cf_clearance" && $0.domain.hasSuffix(host)
            }
            guard passed else { return }
            Task { @MainActor in self?.hand() }
        }
    }

    private func hand() {
        guard !finished else { return }
        let host = self.host
        webView.evaluateJavaScript("navigator.userAgent") { [weak self] userAgent, _ in
            guard let agent = userAgent as? String else { return }
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                let pass = cookies
                    .filter { $0.domain.hasSuffix(host) }
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                Task { @MainActor in
                    guard let self, !self.finished, !pass.isEmpty else { return }
                    self.stop()
                    self.onPass(pass, agent)
                }
            }
        }
    }
}

/// A site page opened inside the app instead of handing off to Safari.
private struct BrowserLink: Identifiable {
    let url: URL
    /// The source whose check this page solves, when it is opened for one.
    var sourceID: UInt64? = nil
    var id: String { url.absoluteString }
}

struct InAppBrowser: View {
    let url: URL
    /// Cookies for the site plus the WebView's own user agent, which a site's
    /// challenge pass is bound to.
    var onCapture: ((String, String) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var webView = WKWebView()
    @State private var canGoBack = false
    @State private var canGoForward = false

    /// The private state above makes the memberwise initializer private, and
    /// the reader opens this sheet from its own file.
    init(url: URL, onCapture: ((String, String) -> Void)? = nil) {
        self.url = url
        self.onCapture = onCapture
    }

    /// Hands the page's cookies and user agent to the host before closing, so a
    /// site check solved here can be reused by the source.
    private func capture() {
        guard let onCapture, let host = url.host else { return }
        webView.evaluateJavaScript("navigator.userAgent") { userAgent, _ in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                let pass = cookies
                    .filter { $0.domain.hasSuffix(host) }
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                guard !pass.isEmpty, let agent = userAgent as? String else { return }
                Task { @MainActor in onCapture(pass, agent) }
            }
        }
    }

    /// The site name for the sheet header, not the page's slug.
    private var site: String {
        switch url.host ?? "" {
        case "comick.dev": return "Comick"
        case "comix.to": return "Comix"
        case "mangadot.net": return "MangaDot"
        default: return url.host ?? "Browser"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(site).font(.headline)
                Text(url.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Done") {
                    capture()
                    dismiss()
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, Layout.edge)
            .padding(.vertical, 12)

            Divider()
            InAppWebView(webView: webView)
            Divider()
            HStack(spacing: 24) {
                Button { webView.goBack() } label: { Label("Back", systemImage: "chevron.left") }
                    .disabled(!canGoBack)
                Button { webView.goForward() } label: { Label("Forward", systemImage: "chevron.right") }
                    .disabled(!canGoForward)
                Spacer()
                Button { webView.reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
            }
            .labelStyle(.iconOnly)
            .padding(14)
        }
        .onReceive(webView.publisher(for: \.canGoBack)) { canGoBack = $0 }
        .onReceive(webView.publisher(for: \.canGoForward)) { canGoForward = $0 }
        .task(id: url) { webView.load(URLRequest(url: url)) }
        #if os(iOS)
        .presentationDetents([.large])
        #else
        .frame(minWidth: 720, minHeight: 520)
        #endif
    }
}

#if os(iOS)
private struct InAppWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
#else
private struct InAppWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}
#endif
