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
    case downloads = "Downloads"
    case discover = "Discover"
    case stats = "Stats"
    #if os(iOS)
    case settings = "Settings"
    #endif

    var id: Self { self }

    var icon: String {
        switch self {
        case .browse: return "square.grid.2x2"
        case .library: return "books.vertical"
        case .downloads: return "arrow.down.circle"
        case .discover: return "binoculars"
        case .stats: return "chart.bar.xaxis"
        #if os(iOS)
        case .settings: return "gearshape"
        #endif
        }
    }
}

/// The tab switch with a Liquid Glass selection pill: it slides between tabs,
/// follows a press-drag, and lifts the tab under the pointer.
private struct TabBar: View {
    @Binding var selection: HomeTab
    let discoverIcon: String

    @Namespace private var pill
    @State private var hovered: HomeTab?
    @State private var frames: [HomeTab: CGRect] = [:]
    @GestureState private var dragging = false

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(HomeTab.allCases) { item in
                    button(item)
                }
            }
            .padding(4)
            .glassEffect(.regular.interactive(), in: Capsule())
            .simultaneousGesture(drag)
            .animation(.smooth(duration: 0.24), value: selection)
            .animation(.easeOut(duration: 0.12), value: hovered)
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
                // The search bar beside the switch can ask for room, and a
                // label that gives it up breaks mid-word; the switch keeps its
                // own size instead.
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

struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sources: [SourceRow] = []
    @State private var selection: UInt64 = 0
    @State private var tab: HomeTab = .browse
    @State private var query = ""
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
    @State private var browserLink: BrowserLink?
    @Namespace private var seriesZoom
    #if os(iOS)
    @State private var searchVisible = true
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
    @AppStorage("showDownloadsTab") private var showDownloadsTab = true
    @AppStorage("showDiscoverTab") private var showDiscoverTab = true
    @AppStorage("hideDuplicateReleases") private var hideDuplicates = true
    @AppStorage("readingHistory") private var readingHistory = Data()
    @AppStorage("savedManga") private var savedManga = Data()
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
    @AppStorage("solverKey") private var solverKey = ""
    /// A site check running in a WebView the user does not see.
    @State private var siteCheck: SiteCheckProbe?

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

    private var visibleTabs: [HomeTab] {
        var tabs: [HomeTab] = []
        if showBrowseTab { tabs.append(.browse) }
        if showLibraryTab { tabs.append(.library) }
        if showDownloadsTab { tabs.append(.downloads) }
        if showDiscoverTab { tabs.append(.discover) }
        tabs.append(.stats)
        tabs.append(.settings)
        return tabs
    }
    #endif
    private var history: [ReadingProgress] {
        (try? JSONDecoder().decode([ReadingProgress].self, from: readingHistory)) ?? []
    }

    /// Bumped on every load so a slow reply for an old source or query is
    /// dropped instead of overwriting the current results.
    @State private var request = 0

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: 6)]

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
                    Button("Done") { showSettings = false }
                        .padding()
                }
                #if os(macOS)
                .frame(width: 420, height: 460)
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
        .task {
            loadSources()
            restoreSitePass()
            applySolver()
        }
        .onChange(of: selection) { _, _ in load() }
        // The window is shared with the Discover tab's Comick shelves, so a
        // change there re-ranks this one too instead of leaving it stale.
        .onChange(of: windowIndex) { _, _ in
            guard activeQuery == nil else { return }
            load()
        }
        .onChange(of: solverEndpoint) { _, _ in applySolver() }
        .onChange(of: solverKey) { _, _ in applySolver() }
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
                .padding(24)
        }
        .sheet(isPresented: $showTrackingAccounts) { TrackingAccountsView(tracking: tracking) }
        .confirmationDialog("Clear reading history?", isPresented: $showClearHistory, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { readingHistory = Data() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Continue Reading and last-read markers will be removed.")
        }
    }

    private var settingsContent: some View {
        VStack(spacing: 20) {
            Text("Settings").font(.title2.bold())
            Button("Tracking Accounts") { showTrackingAccounts = true }
            Toggle("Use the internet globe for Discover", isOn: $discoverGlobeIcon)
            VStack(alignment: .leading, spacing: 8) {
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
                Text("Automatic uses the first reading source. Turbo skips the match list only when that source or your chosen source has one exact title match.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            #if os(iOS)
            VStack(alignment: .leading, spacing: 8) {
                Text("Tab bar")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Toggle("Browse", isOn: $showBrowseTab)
                Toggle("Library", isOn: $showLibraryTab)
                Toggle("Downloads", isOn: $showDownloadsTab)
                Toggle("Discover", isOn: $showDiscoverTab)
                Text("Settings always stays in the tab bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
            #if os(iOS)
            VStack(alignment: .leading, spacing: 8) {
                Text("Status bar")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Toggle("Hide while reading", isOn: $hideStatusBarInReader)
                Toggle("Hide everywhere in the app", isOn: $hideStatusBarInApp)
                Text("The clock, battery and signal row at the top of the screen. Reading still counts either way.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            #endif
            Picker("Series appearance", selection: $seriesCoverArtTheme) {
                Text("Plain").tag(false)
                Text("Cover Art").tag(true)
            }
            .pickerStyle(.menu)
            VStack(alignment: .leading, spacing: 8) {
                Text("Challenge solver")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                TextField("http://host:8191", text: $solverEndpoint)
                TextField("API key, if it needs one", text: $solverKey)
                Text(solverValid
                     ? "A FlareSolverr-compatible service the core asks for a site check. Empty leaves every check to this app's own browser."
                     : "Enter the service's address, http://host:8191, or clear the field.")
                    .font(.caption)
                    .foregroundStyle(solverValid ? Color.secondary : Color.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Clear reading history", role: .destructive) { showClearHistory = true }
            Button("Clear reading stats", role: .destructive) { ReadingStats.shared.clear() }
            Text("Reading time starts again from zero; downloaded chapters stay.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Clear cover and page cache") {
                CoverCache.shared.clear()
                PageImages.shared.clear()
                Task { await PageCache.shared.clear() }
            }
            Text("Downloaded chapters are not affected.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var home: some View {
        #if os(iOS)
        TabView(selection: $tab) {
            if showBrowseTab {
                Tab(value: .browse) {
                    browse
                } label: {
                    tabLabel("Browse", icon: HomeTab.browse.icon, item: .browse)
                }
            }
            if showLibraryTab {
                Tab(value: .library) {
                    library
                } label: {
                    tabLabel("Library", icon: HomeTab.library.icon, item: .library)
                }
            }
            if showDownloadsTab {
                Tab(value: .downloads) {
                    downloads
                } label: {
                    tabLabel("Downloads", icon: HomeTab.downloads.icon, item: .downloads)
                }
            }
            if showDiscoverTab {
                Tab(value: .discover) {
                    discoverView
                } label: {
                    tabLabel("Discover", icon: discoverIcon, item: .discover)
                }
            }
            Tab(value: .stats) {
                StatsView(onOpen: openFromStats)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } label: {
                tabLabel("Stats", icon: HomeTab.stats.icon, item: .stats)
            }
            Tab(value: .settings) {
                settings
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } label: {
                tabLabel("Settings", icon: HomeTab.settings.icon, item: .settings)
            }
        }
        .onChange(of: visibleTabs, initial: true) { _, tabs in
            if !tabs.contains(tab) { tab = tabs.first ?? .browse }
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
                        .padding(.top, 70)
                } else {
                    downloads
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // Top alignment keeps the tab switch at a fixed height while the
            // search bar comes and goes.
            HStack(alignment: .top, spacing: 12) {
                TabBar(selection: $tab, discoverIcon: discoverIcon)
                Spacer(minLength: 12)
                if tab == .browse {
                    searchBar
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
        }
        #endif
    }

    private var discoverView: some View {
        DiscoverView(sources: sources, turboMode: discoverTurboMode, preferredSource: discoverPreferredSource) { source, manga in
            seriesSourceID = source
            series = manga
        }
        #if os(macOS)
        .padding(.top, 70)
        #endif
    }

    private var browse: some View {
        ScrollView {
            VStack(spacing: 16) {
                if browseOnly {
                    Label("Web only · Titles open in the in-app browser", systemImage: "globe")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                }
                if activeQuery == nil, let recent = history.first,
                   sources.contains(where: { $0.id == recent.sourceID }) {
                    continueReading(recent)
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
        .contentMargins(.top, 60, for: .scrollContent)
        .contentMargins(.bottom, 24, for: .scrollContent)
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
        .overlay(alignment: .top) {
            searchBar
                .padding(.horizontal, 12)
                .offset(y: searchVisible ? 0 : -80)
                .opacity(searchVisible ? 1 : 0)
                .allowsHitTesting(searchVisible)
                .accessibilityHidden(!searchVisible)
        }
        #else
        .contentMargins(.top, 80, for: .scrollContent)
        #endif
    }

    private var grid: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(results) { manga in
                Button {
                    open(manga)
                } label: {
                    #if os(macOS)
                    CoverCard(manga: manga, hero: seriesZoom)
                        .equatable()
                    #else
                    CoverCard(manga: manga)
                        .equatable()
                        .matchedTransitionSource(id: manga.id, in: seriesZoom)
                    #endif
                }
                .buttonStyle(CardButtonStyle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 22)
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
                .padding(.horizontal, 14)
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.title)
                        .font(.title3.bold())
                        .padding(.horizontal, 14)

                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 2) {
                            ForEach(Array(section.mangas.enumerated()), id: \.element.id) { index, manga in
                                Button {
                                    open(manga)
                                } label: {
                                    CoverCard(manga: manga, rank: shelfRank(section, at: index))
                                        .equatable()
                                        .frame(width: 148)
                                }
                                .buttonStyle(CardButtonStyle())
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                    .scrollIndicators(.never)
                }
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 22)
    }

    /// A source whose site wants a browser check before it serves pages. Comix
    /// has a page of its own for it; everywhere else the check lives on the
    /// site's root. The cookie is captured when that sheet closes.
    private func openSiteCheck(sourceID: UInt64) {
        siteCheck?.stop()
        siteCheck = nil
        guard let source = sources.first(where: { $0.id == sourceID }) else { return }
        let path = source.name == "Comix" ? "/@waf/challenge?return=/" : "/"
        guard let url = URL(string: source.baseUrl + path) else { return }
        browserLink = BrowserLink(url: url, sourceID: sourceID)
    }

    /// Tries the check off screen before bothering the user with a sheet: many
    /// challenges resolve on their own in a real WebView, and only the ones
    /// that wait for a person need the buttons.
    private func probeSiteCheck(sourceID: UInt64) {
        guard siteCheck == nil, browserLink == nil else { return }
        guard let source = sources.first(where: { $0.id == sourceID }),
              let url = URL(string: source.baseUrl) else { return }
        siteCheck = SiteCheckProbe(url: url) { pass, userAgent in
            rememberSitePass(sourceID: sourceID, cookie: pass, userAgent: userAgent)
            siteCheck = nil
            siteCheckVersion += 1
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
        }
        .fixedSize()
        .help("Unread only and sort order")
        .accessibilityLabel("Library filters")
    }

    /// Opens a series the stats screen names, by its `SavedManga` id. A title
    /// read without being saved has no series page to open.
    private func openFromStats(_ key: String) {
        guard let entry = SavedManga.list(in: savedManga).first(where: { $0.id == key }) else {
            return
        }
        seriesSourceID = entry.sourceID
        series = entry.manga
    }

    private func seriesPage(_ manga: Manga) -> some View {
        let sourceID = seriesSourceID
        #if os(macOS)
        let hero: Namespace.ID? = results.contains(where: { $0.id == manga.id }) && tab == .browse ? seriesZoom : nil
        #else
        let hero: Namespace.ID? = nil
        #endif
        let progress = history.first { $0.matches(sourceID: sourceID, manga: manga) }
        let key = SavedManga(sourceID: sourceID, manga: manga).id
        return SeriesView(
            manga: manga,
            sourceID: sourceID,
            sourceName: sources.first { $0.id == sourceID }?.name,
            hero: hero,
            progress: progress,
            onReadState: { chapter, read in
                setRead(chapter, read: read, sourceID: sourceID, manga: manga)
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
            let completed = progress?.completedChapters?.compactMap { key -> Double? in
                guard key.hasPrefix("number:") else { return nil }
                return Double(key.dropFirst("number:".count))
            }.filter { $0.isFinite && $0 > 0 && $0 <= 10_000 }.max()
            SeriesTrackingView(tracking: tracking, series: key, title: manga.title, completed: completed)
        }
    }

    private var library: some View {
        let entries = SavedManga.list(in: savedManga)
        let historyByID = Dictionary(history.map { ("\($0.sourceID):\($0.manga.id)", $0) }, uniquingKeysWith: { first, _ in first })
        let visible = entries.filter { entry in
            guard libraryUnread, let chapters = libraryChapters[entry.id], !chapters.isEmpty else { return true }
            let completed = historyByID[entry.id]?.completedChapters ?? []
            return chapters.contains { !completed.contains($0.readingKey) }
        }
        let dates = libraryChapters.mapValues { $0.map(\.uploadedAt).max() ?? 0 }
        let ordered = libraryRecentlyUpdated ? visible.sorted { dates[$0.id, default: 0] > dates[$1.id, default: 0] } : visible
        return Group {
            if entries.isEmpty {
                ContentUnavailableView("No Saved Manga", systemImage: HomeTab.library.icon,
                                       description: Text("Use the bookmark on a series page to save it here."))
            } else {
                ScrollView {
                    HStack {
                        Spacer()
                        libraryFilter
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    if libraryUnread || libraryRecentlyUpdated {
                        Text("Based on the last loaded chapter lists. Titles without chapter data stay visible.")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 20)
                    }
                    if ordered.isEmpty {
                        ContentUnavailableView("No Unread Manga", systemImage: "checkmark.circle")
                    }
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(ordered) { entry in
                            Button {
                                seriesSourceID = entry.sourceID
                                series = entry.manga
                            } label: {
                                CoverCard(manga: entry.manga)
                                    .equatable()
                                    #if os(iOS)
                                    .matchedTransitionSource(id: entry.id, in: seriesZoom)
                                    #endif
                            }
                            .buttonStyle(CardButtonStyle())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .scrollIndicators(.never)
            }
        }
        .task(id: entries.map(\.id) + [series?.id ?? ""]) {
            var lists: [String: [Chapter]] = [:]
            for entry in entries {
                lists[entry.id] = await ChapterListCache.shared.chapters(for: entry.id)
            }
            if !Task.isCancelled { libraryChapters = lists }
        }
        #if os(macOS)
        .padding(.top, 70)
        #endif
    }

    private var downloads: some View {
        let sourceID = selection
        return DownloadsView(sourceID: sourceID, sourceName: sourceName) { manga, chapter, chapters in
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
                          resume: session.resume) { chapter, pageIndex, finished in
            var updated = history
            let previous = updated.first { $0.matches(sourceID: session.sourceID, manga: session.manga) }
            var completed = previous?.completedChapters
            if finished {
                var keys = completed ?? []
                keys.insert(chapter.readingKey)
                completed = keys
            }
            let progress = ReadingProgress(sourceID: session.sourceID, manga: session.manga,
                                           chapter: chapter, pageIndex: pageIndex, downloaded: session.downloaded,
                                           completedChapters: completed)
            guard updated.first != progress else { return }
            updated.removeAll { $0.matches(sourceID: session.sourceID, manga: session.manga) }
            updated.insert(progress, at: 0)
            if let encoded = try? JSONEncoder().encode(updated) { readingHistory = encoded }
            if finished, let number = chapter.number {
                tracking.sync(series: SavedManga(sourceID: session.sourceID, manga: session.manga).id,
                              chapter: Double(String(number)) ?? 0)
            }
        } onBack: { onBack() }
    }

    /// Marks one chapter read or unread by hand from the series page. A series
    /// with no history yet gets an entry at the end of the list, so marking an
    /// old chapter does not push it into Continue Reading.
    private func setRead(_ chapter: Chapter, read: Bool, sourceID: UInt64, manga: Manga) {
        var updated = history
        let previous = updated.first { $0.matches(sourceID: sourceID, manga: manga) }
        var keys = previous?.completedChapters ?? []
        if read {
            keys.insert(chapter.readingKey)
        } else {
            keys.remove(chapter.readingKey)
        }
        let progress = ReadingProgress(
            sourceID: sourceID,
            manga: manga,
            chapter: previous?.chapter ?? chapter,
            pageIndex: previous?.pageIndex ?? 0,
            downloaded: previous?.downloaded ?? false,
            completedChapters: keys
        )
        if let index = updated.firstIndex(where: { $0.matches(sourceID: sourceID, manga: manga) }) {
            updated[index] = progress
        } else {
            updated.append(progress)
        }
        if let encoded = try? JSONEncoder().encode(updated) { readingHistory = encoded }
    }

    private func continueReading(_ recent: ReadingProgress) -> some View {
        Button {
            resuming = true
            Task {
                let chapters = await resumeChapters(for: recent)
                defer { resuming = false }
                guard tab == .browse, series == nil, homeReader == nil else { return }
                homeReader = ReadSession(sourceID: recent.sourceID, manga: recent.manga, chapter: recent.chapter,
                                         chapters: chapters, resume: recent, downloaded: recent.downloaded)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "book")
                VStack(alignment: .leading, spacing: 4) {
                    Text("Continue Reading").font(.headline)
                    Text(recent.manga.title).lineLimit(1)
                    Text("\(recent.chapter.name.isEmpty ? "Chapter" : recent.chapter.name) · Page \(recent.pageIndex + 1)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if resuming { ProgressView().controlSize(.small) }
                else { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
            }
            .padding(14)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(resuming)
        .padding(.horizontal, 14)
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
            if let cached = await ChapterListCache.shared.chapters(for: key), !cached.isEmpty {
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
                chapters = SeriesView.preferredReleases(others)
            } else {
                chapters = loaded
            }
        }
        return SeriesView.newestFirst(chapters.filter { $0.id != recent.chapter.id } + [recent.chapter])
    }

    private var skeleton: some View {
        LazyVGrid(columns: columns, spacing: 10) {
            ForEach(0..<8, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 8) {
                    Color.clear
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.quaternary)
                        .frame(height: 11)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.quaternary)
                        .frame(height: 11)
                        .padding(.trailing, 36)
                }
                .padding(8)
                .opacity(0.6)
            }
        }
        .padding(.horizontal, 14)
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
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 6)
                }
                Button("Try Again", action: retry)
                    .buttonStyle(.glass)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, minHeight: 420)
        .padding(.horizontal, 24)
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

    private var barContent: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            #endif

            Picker("Source", selection: $selection) {
                ForEach(sources) { source in
                    Text(source.browseOnly ? "\(source.name) · Web" : source.name).tag(source.id)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(minWidth: 118, maxWidth: 178)
            .help(sourceName)
            .disabled(sources.isEmpty)

            #if os(macOS)
            Divider().frame(height: 18)
            #endif

            Image(systemName: "magnifyingglass")
                .font(.callout)
                .foregroundStyle(.secondary)

            TextField("Search titles", text: $query)
                .textFieldStyle(.plain)
                #if os(iOS)
                .submitLabel(.search)
                #endif
                .onSubmit { load(query: query) }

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

            #if os(iOS)
            Button { load(query: query) } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
            .disabled(busy || selection == 0 || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #else
            Button("Search") { load(query: query) }
                .buttonStyle(.glass)
                .disabled(busy || selection == 0)
            #endif
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var searchBar: some View {
        GlassEffectContainer(spacing: 16) {
            barContent
                .frame(maxWidth: 470)
                .glassEffect(.regular.interactive(), in: Capsule())
        }
        .shadow(color: .black.opacity(0.38), radius: 18, y: 10)
    }

    /// A passed check lives in WebKit's cookie store, so a launch can reuse it
    /// with the user agent that earned it instead of asking for another. A check
    /// passed before this was remembered under one key, keep it for Comix.
    private func restoreSitePass() {
        if let legacy = UserDefaults.standard.string(forKey: "comixWebViewUA"),
           let comix = sources.first(where: { $0.name == "Comix" }) {
            UserDefaults.standard.set(legacy, forKey: agentKey(comix.id))
            UserDefaults.standard.removeObject(forKey: "comixWebViewUA")
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for source in sources {
            guard let agent = UserDefaults.standard.string(forKey: agentKey(source.id)),
                  let host = URL(string: source.baseUrl)?.host else { continue }
            let sourceID = source.id
            store.getAllCookies { cookies in
                let pass = cookies
                    .filter { $0.domain.hasSuffix(host) }
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                guard !pass.isEmpty else { return }
                Task { @MainActor in
                    Core.setSitePass(sourceID: sourceID, cookie: pass, userAgent: agent)
                }
            }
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

    /// The solver is a host setting, so the core keeps it for every source.
    private func applySolver() {
        guard solverValid else { return }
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
        if term == nil {
            results = []
            sections = []
        }

        Task {
            do {
                if showingSections {
                    let labels = try await Task.detached(priority: .userInitiated) {
                        try Core.windows(sourceID: sourceID)
                    }.value
                    guard token == request else { return }
                    windows = labels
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
                } else {
                    let found = try await Task.detached(priority: .userInitiated) {
                        if let term {
                            return try Core.search(sourceID: sourceID, query: term)
                        }
                        return try Core.popular(sourceID: sourceID)
                    }.value
                    guard token == request else { return }
                    results = found
                }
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

    private func retry() {
        if sources.isEmpty {
            loadSources()
        } else {
            load(query: activeQuery)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            cover
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.08))
                }

            Text(manga.title)
                .font(.callout.weight(.medium))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)

            Text(manga.author ?? " ")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var cover: some View {
        Color.clear
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                CachedCover(url: manga.thumbnailURL.flatMap { URL(string: $0) })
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

    private func placeholder(icon: String) -> some View {
        ZStack {
            Rectangle().fill(.quaternary)
            Image(systemName: icon)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.tertiary)
        }
    }
}

/// The site's ranked-window chips (`7d` / `1m` / `3m`), which re-rank every
/// shelf for the window chosen.
private struct WindowChips: View {
    let windows: [String]
    let selection: Int
    let choose: (Int) -> Void

    var body: some View {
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
                        .background(
                            active ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear),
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

private struct DiscoverView: View {
    let sources: [SourceRow]
    let turboMode: Bool
    let preferredSource: String
    let onOpen: (UInt64, Manga) -> Void
    @State private var text = ""
    @State private var useAI = false
    @State private var endpoint = "https://api.z.ai/api/paas/v4"
    @State private var model = "glm-4-flash"
    @State private var key = ""
    @State private var recommendations: [Recommendation] = []
    @State private var busy = false
    @State private var error: String?
    @State private var searched = false
    @State private var comickSections: [MangaSection] = []
    @State private var comickWindows: [String] = []
    @AppStorage("comickWindow") private var windowIndex = 0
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
                Text("Discover").font(.title.bold())
                if comick != nil {
                    comickShelves
                    Divider().padding(.vertical, 2)
                }
                Text("From a thread").font(.title3.bold())
                Text("Paste a Reddit post and its comments. A link alone cannot be read.")
                    .foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .frame(minHeight: 150)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                Toggle("Use AI", isOn: $useAI)
                if useAI {
                    Text("Requires an API key for an OpenAI-compatible provider. The pasted text is sent to that provider and charges may apply. The key is kept only for this session.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("HTTPS endpoint", text: $endpoint)
                    TextField("Model", text: $model)
                    SecureField("API key", text: $key)
                } else {
                    Text("Local pattern matching; no API key required.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Find recommendations") { scan() }
                    .disabled(busy || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (useAI && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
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
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                }
            }.padding()
        }
        .task(id: comick?.id) { await loadComick() }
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
    }

    /// The catalog-only source whose feeds fill the Discover shelves.
    private var comick: SourceRow? { sources.first { $0.name == "Comick" } }

    /// Every source that can serve chapters, with the preferred source first
    /// so its closest match still wins a tie.
    private var readableSources: [SourceRow] {
        let readable = sources.filter { !$0.browseOnly }
        guard let preferred = readable.first(where: { String($0.id) == preferredSource }) else { return readable }
        return [preferred] + readable.filter { $0.id != preferred.id }
    }

    @ViewBuilder
    private var comickShelves: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Comick").font(.title3.bold())
                Spacer(minLength: 12)
                Text(turboMode ? "Turbo on" : "Tap a title to find reading sources")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if comickWindows.count > 1 {
                WindowChips(windows: comickWindows, selection: windowIndex) { index in
                    guard index != windowIndex else { return }
                    windowIndex = index
                    Task { await loadComick(refresh: true) }
                }
            }
            if let comickError {
                HStack(spacing: 10) {
                    Text(comickError).font(.callout).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadComick() } }
                        .buttonStyle(.glass)
                }
            } else if !comickLoaded {
                ProgressView().controlSize(.small).frame(height: 90)
            } else if comickSections.isEmpty {
                Text("Comick returned no titles.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(comickSections) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(section.title).font(.headline)
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 2) {
                                ForEach(Array(section.mangas.enumerated()), id: \.element.id) { index, manga in
                                    Button {
                                        lookUp(Lookup(title: manga.title, altTitles: manga.altTitles, comickURL: URL(string: manga.url)))
                                    } label: {
                                        CoverCard(manga: manga, rank: shelfRank(section, at: index))
                                            .equatable()
                                            .frame(width: 148)
                                    }
                                    .buttonStyle(CardButtonStyle())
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
        do {
            comickWindows = try await Task.detached(priority: .userInitiated) {
                try Core.windows(sourceID: id)
            }.value
            let index = comickWindows.isEmpty ? 0 : min(windowIndex, comickWindows.count - 1)
            if !comickWindows.isEmpty {
                windowIndex = index
            }
            comickSections = try await Task.detached(priority: .userInitiated) {
                try Core.sections(sourceID: id, window: index)
            }.value
            comickLoaded = true
        } catch {
            comickError = error.localizedDescription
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
            .padding(.horizontal, 16)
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
            .padding(.horizontal, 16)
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
                .padding(14)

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
                    .padding(.horizontal, 14)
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
        let ai = useAI ? DiscoverAI(base_url: endpoint, model: model, key: key) : nil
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
    let webView: WKWebView
    private let host: String
    private let onPass: (String, String) -> Void
    private var finished = false

    /// Long enough for a page and its check to run, short enough that the user
    /// is not left wondering whether anything happened.
    private static let budget = 20

    init(url: URL, onPass: @escaping (String, String) -> Void) {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        self.webView = webView
        self.host = url.host ?? ""
        self.onPass = onPass
        webView.load(URLRequest(url: url))

        Task { @MainActor [weak self] in
            for _ in 0..<Self.budget {
                try? await Task.sleep(for: .seconds(1))
                // A pass ends the attempt, so the loop only keeps the budget.
                guard let probe = self, !probe.finished else { return }
                probe.check()
            }
            self?.stop()
        }
    }

    /// Ends the attempt: the sheet is about to take over, or the budget ran out.
    func stop() {
        guard !finished else { return }
        finished = true
        webView.stopLoading()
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

private struct InAppBrowser: View {
    let url: URL
    /// Cookies for the site plus the WebView's own user agent, which a site's
    /// challenge pass is bound to.
    var onCapture: ((String, String) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var webView = WKWebView()
    @State private var canGoBack = false
    @State private var canGoForward = false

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
            }
            .padding(.horizontal, 16)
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
