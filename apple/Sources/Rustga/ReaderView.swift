import ImageIO
import SwiftUI
import CryptoKit

actor PageCache {
    static let shared = PageCache()
    private let cache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 256 * 1024 * 1024, diskPath: "rustga-reader-pages")
    private var generation = 0
    /// A page can be requested by its visible card and by the prefetcher at
    /// the same time. Both wait on the same core request instead of downloading
    /// the bytes twice.
    private var inFlight: [String: Task<Data, Error>] = [:]

    func data(sourceID: UInt64, page: Page) async throws -> Data {
        let key = "\(sourceID):\(page.imageURL ?? page.url)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = URL(string: "https://cache.invalid/\(digest)")!
        let request = URLRequest(url: url)
        if let cached = cache.cachedResponse(for: request) { return cached.data }
        if let pending = inFlight[key] { return try await pending.value }

        let currentGeneration = generation
        let load = Task.detached(priority: .userInitiated) {
            try Core.image(sourceID: sourceID, page: page)
        }
        inFlight[key] = load
        do {
            let data = try await load.value
            inFlight[key] = nil
            if generation == currentGeneration {
                let response = URLResponse(url: url, mimeType: "application/octet-stream", expectedContentLength: data.count, textEncodingName: nil)
                cache.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            }
            return data
        } catch {
            inFlight[key] = nil
            throw error
        }
    }

    func clear() {
        generation += 1
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        cache.removeAllCachedResponses()
    }
}

/// A page decoded at its own height is tens of megabytes rather than a
/// thumbnail, so only a few are decoded at once and the rest wait their turn.
/// Without that, the look-ahead alone would hold a chapter's worth of full-size
/// webtoon strips in memory together.
private actor DecodeSlots {
    static let shared = DecodeSlots()

    private static let limit = 4
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if active < Self.limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the slot to the next waiter, or gives it back when none waits.
    func release() {
        if waiting.isEmpty {
            active = max(active - 1, 0)
        } else {
            waiting.removeFirst().resume()
        }
    }
}

private enum PageImageError: LocalizedError {
    case notAnImage

    var errorDescription: String? { "not an image" }
}

private enum PageDecoder {
    /// The width a page is fitted at, in pixels. A zoomed reader decodes its
    /// pages wider than this, so a page shown at 2× is drawn from the file's
    /// own pixels rather than from its fitted decode blown up.
    static let fittedWidth = 1600

    /// One page decoded at the width asked for, with the width it is fitted
    /// at, which the reader lays the page out at times its zoom.
    struct Decoded {
        let image: CGImage
        let fittedWidth: CGFloat
    }

    /// A page is scaled down by its width, never by its long edge. A webtoon
    /// page is one tall strip (800 × 13 000 in this reader's page cache), so a
    /// cap on the long edge left a 98-pixel-wide picture that the reader then
    /// stretched across the window. `maxPixels` bounds one page's memory
    /// instead of its height, and nothing is scaled up past the file's size.
    ///
    /// A zoomed page is decoded wider here rather than drawn from its fitted
    /// decode, which the zoom had blown up until the artwork went soft. The
    /// fitted width is measured beside it, because a zoomed page is laid out
    /// at that width times the zoom, and a wider decode must not resize the
    /// chapter around it.
    nonisolated static func downsample(
        _ data: Data,
        maxWidth: Int = fittedWidth,
        maxPixels: Int = 12_000_000
    ) -> Decoded? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let page = pixels(source)
        let fitted = page.map {
            CGFloat($0.width * scale(for: $0, maxWidth: Self.fittedWidth, maxPixels: maxPixels))
        } ?? CGFloat(Self.fittedWidth)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: page.map {
                thumbnailLimit(for: $0, maxWidth: maxWidth, maxPixels: maxPixels)
            } ?? maxWidth,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return Decoded(image: normalized(image), fittedWidth: fitted)
    }

    /// The page's own pixel size, which the file's headers give.
    nonisolated private static func pixels(_ source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The scale a page is reduced by to be `maxWidth` pixels wide, which also
    /// keeps it inside one page's pixel budget and never scales it up.
    nonisolated private static func scale(
        for page: CGSize,
        maxWidth: Int,
        maxPixels: Int
    ) -> Double {
        var scale = min(1, Double(maxWidth) / Double(page.width))
        let budget = Double(maxPixels) / (page.width * page.height)
        if scale * scale > budget {
            scale = budget.squareRoot()
        }
        return scale
    }

    /// The box to fit a page into. ImageIO caps the thumbnail's *long* edge, so
    /// the longer of the two sides the page should end up with is what has to
    /// be handed over for the width to be the side that limits it.
    nonisolated private static func thumbnailLimit(
        for page: CGSize,
        maxWidth: Int,
        maxPixels: Int
    ) -> Int {
        let scale = scale(for: page, maxWidth: maxWidth, maxPixels: maxPixels)
        return max(1, Int((max(page.width, page.height) * scale).rounded()))
    }

    /// Page files come from many different scanlation tools. Drawing each one
    /// into sRGB gives every page the same color handling on its first frame,
    /// including CMYK and untagged JPEGs.
    nonisolated private static func normalized(_ image: CGImage) -> CGImage {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return image }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}

/// Decoded pages shared by the visible reader and its look-ahead prefetcher.
/// The byte cache alone still made every new card decode on the main thread's
/// critical path; this keeps the next few pages ready as images.
@MainActor
final class PageImages {
    static let shared = PageImages()

    private let images = NSCache<NSString, CGImage>()
    private var tasks: [String: Entry] = [:]
    /// The size each page is fitted at, so a page that is still loading can
    /// hold the height its image will have and a zoomed page is still laid out
    /// at the width the zoom multiplies.
    private var sizes: [String: CGSize] = [:]

    private struct Entry {
        let id: UUID
        let task: Task<CGImage, Error>
    }

    private init() {
        images.totalCostLimit = 128 * 1024 * 1024
        images.countLimit = 16
    }

    /// The page decoded at `width`, or nil until it has been decoded. The
    /// fitted decode is what a page is read at; a zoomed page is decoded again
    /// wider and both are kept, so fitting it back to the window is instant.
    func cachedImage(sourceID: UInt64, page: Page, width: Int = PageDecoder.fittedWidth) -> CGImage? {
        images.object(forKey: Self.key(sourceID: sourceID, page: page, width: width) as NSString)
    }

    /// The size a page is fitted at, or nil until it has been decoded.
    func size(sourceID: UInt64, page: Page) -> CGSize? {
        sizes[Self.pageKey(sourceID: sourceID, page: page)]
    }

    func image(
        sourceID: UInt64,
        page: Page,
        width: Int = PageDecoder.fittedWidth
    ) async throws -> CGImage {
        let key = Self.key(sourceID: sourceID, page: page, width: width)
        if let cached = images.object(forKey: key as NSString) { return cached }
        if let pending = tasks[key] { return try await pending.task.value }
        return try await makeTask(sourceID: sourceID, page: page, key: key,
                                  width: width, priority: .userInitiated).value
    }

    /// Starts the next pages ahead of the reader, at the width they are fitted
    /// to. Tasks coalesce with the visible card, and the cap keeps fast
    /// scrolling from queuing an entire chapter of decodes while still leaving
    /// room for the next chapter's first pages.
    func prefetch(sourceID: UInt64, pages: [Page]) {
        for page in pages {
            guard tasks.count < 12 else { break }
            let key = Self.key(sourceID: sourceID, page: page, width: PageDecoder.fittedWidth)
            if images.object(forKey: key as NSString) != nil || tasks[key] != nil { continue }
            _ = makeTask(sourceID: sourceID, page: page, key: key,
                         width: PageDecoder.fittedWidth, priority: .utility)
        }
    }

    func clear() {
        for entry in tasks.values { entry.task.cancel() }
        tasks.removeAll()
        sizes.removeAll()
        images.removeAllObjects()
    }

    private func makeTask(
        sourceID: UInt64,
        page: Page,
        key: String,
        width: Int,
        priority: TaskPriority
    ) -> Task<CGImage, Error> {
        let id = UUID()
        let task = Task(priority: priority) { [weak self] in
            defer {
                if let self, self.tasks[key]?.id == id {
                    self.tasks[key] = nil
                }
            }

            await DecodeSlots.shared.acquire()
            let decoded: PageDecoder.Decoded
            do {
                try Task.checkCancellation()
                let data = try await PageCache.shared.data(sourceID: sourceID, page: page)
                try Task.checkCancellation()
                let image = await Task.detached(priority: .userInitiated) {
                    PageDecoder.downsample(data, maxWidth: width)
                }.value
                try Task.checkCancellation()
                guard let image else { throw PageImageError.notAnImage }
                decoded = image
            } catch {
                await DecodeSlots.shared.release()
                throw error
            }
            await DecodeSlots.shared.release()
            if let self {
                let image = decoded.image
                self.images.setObject(image, forKey: key as NSString,
                                      cost: image.bytesPerRow * image.height)
                // The page is fitted at the same width however wide it was
                // decoded, so a zoom keeps the chapter's layout as it was.
                if image.width > 0 {
                    let aspect = CGFloat(image.height) / CGFloat(image.width)
                    self.sizes[Self.pageKey(sourceID: sourceID, page: page)] = CGSize(
                        width: decoded.fittedWidth,
                        height: (decoded.fittedWidth * aspect).rounded()
                    )
                }
            }
            return decoded.image
        }
        tasks[key] = Entry(id: id, task: task)
        return task
    }

    private static func pageKey(sourceID: UInt64, page: Page) -> String {
        "\(sourceID):\(page.id)"
    }

    private static func key(sourceID: UInt64, page: Page, width: Int) -> String {
        "\(pageKey(sourceID: sourceID, page: page)):\(width)"
    }
}

/// Vertical reader: page images fetched one at a time through the byte buffer.
struct ReaderView: View {
    let sourceID: UInt64
    /// The series this chapter belongs to, by its `SavedManga` id, so the time
    /// that is read here is credited to that series.
    let mangaKey: String
    let mangaTitle: String
    /// The series' cover, which the stats graph colours its bars with.
    let mangaCover: String?
    /// The series' chapters in reading order, newest first.
    let chapters: [Chapter]
    /// The page a site check is passed on, when the source has one. A load the
    /// site refuses opens it here, over the pages, instead of leaving the
    /// reader to back out to the grid just to get it working again.
    let siteCheckURL: URL?
    /// Changes when a check passed in the browser, so the pages it refused ask
    /// again by themselves.
    let siteCheckVersion: Int
    /// Hands the cookies and the user agent a passed check earned to the source.
    let onSitePass: (String, String) -> Void
    let onBack: () -> Void
    let onProgress: (Chapter, Int, Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// The clock and battery row, hidden here when the user asks for it in the
    /// reader or across the app.
    @AppStorage("hideStatusBarInReader") private var hideStatusBarInReader = false
    @AppStorage("hideStatusBarInApp") private var hideStatusBarInApp = false
    /// The chapter a load was asked for. Opening a chapter sets it and asks
    /// for a load; a chapter added below the reader does neither.
    @State private var requestedChapter: Chapter
    /// Changes with every load, so a chapter can be opened again after the
    /// reader has scrolled past it.
    @State private var loadID = UUID()
    /// The chapters the scroll view holds: the one being read and the one
    /// below it. The chapter passed is dropped as soon as it is entirely
    /// above the window, so the scroll view never grows with the reading and
    /// the pages left behind are released.
    @State private var segments: [Segment] = []
    /// The chapter the bar names: the one at the top of the scroll view.
    @State private var showing: Chapter
    /// Page lists fetched ahead of time for the chapter that follows this one.
    @State private var preparedPages: [String: [Page]] = [:]
    /// Chapters whose page list is being fetched, so a seam that is waiting
    /// does not ask the source twice.
    @State private var preparing: Set<String> = []
    /// Chapters whose page list could not be fetched, so passing a seam does
    /// not keep asking the source.
    @State private var prepareFailed: Set<String> = []
    /// The scroll move that keeps the reader's place when the chapter above
    /// is dropped.
    @State private var trim: ChapterTrim?
    /// Changes when a chapter is loaded, so its scroll view is a new one and
    /// starts where the reader left off instead of where the old one was.
    @State private var viewID = UUID()
    @State private var message: String?
    @State private var loading = true
    /// A next chapter is loading while the current pages stay readable.
    @State private var switching = false
    /// The chapter bar floats over the pages and follows the scroll direction.
    @State private var showHeader = true
    /// Scroll distance since the bar last moved, so slow trackpad scrolling
    /// still counts and jitter cannot flip the bar back and forth.
    @State private var scrollTravel: CGFloat = 0
    /// Where the chapter added below this one begins in the scroll view's own
    /// coordinates, measured while the pages above it still lay it out.
    @State private var seam: (chapter: String, y: CGFloat)?
    @State private var advancing = false
    @State private var resume: ReadingProgress?
    @State private var visiblePage: String?
    @State private var userScrolling = false
    @State private var pendingPage: String?
    /// Chapters already marked read, so reaching a last page records it once.
    @State private var finished: Set<String> = []
    /// Position inside the page slider while its thumb is held.
    @State private var scrub = 0.0
    @State private var scrubbing = false
    /// The next chapter failed to open; the current pages stay readable.
    @State private var nextFailure: String?
    /// 1 fits the pages to the window; a double click zooms the whole chapter
    /// and a second one fits it again.
    @State private var zoom: CGFloat = 1
    /// The window's own size, whose width zoom multiplies.
    @State private var viewport: CGSize = .zero
    /// Every page's frame in the chapter, which tells the reader the page at
    /// its top and where a spot clicked during a zoom is drawn.
    @State private var pageFrames = ChapterPageFrames()
    /// The page a jump must show at the top, and nil while none waits.
    @State private var scrollTarget: ChapterScrollTarget?
    /// Where the pages are scrolled to, which a zoom measures the spot
    /// clicked against.
    @State private var scrolled: CGPoint = .zero
    /// Where the chapter must be scrolled to keep a zoom's spot in place,
    /// and nil while no move waits for the zoomed pages to be laid out.
    @State private var zoomOffset: CGPoint?
    /// The move a zoom made, dropped once the zoomed pages have settled.
    @State private var zoomTask: Task<Void, Never>?
    #if os(macOS)
    /// The magnification the reader asked the chapter's own scroll view for,
    /// which scales the pages that are already laid out.
    @State private var magnify: ChapterMagnify?
    #endif
    /// A single tap waits for a possible double tap before it opens the bar.
    @State private var tapTask: Task<Void, Never>?
    /// When the pages last moved, so a tap that stops a scroll is not a tap on
    /// the page.
    @State private var lastScroll = Date.distantPast
    /// When the last double tap zoomed, so the single tap it began cannot open
    /// the bar as well.
    @State private var lastDoubleTap = Date.distantPast
    /// The site check shown over the pages, opened when the site refuses them.
    @State private var showSiteCheck = false
    /// Set once the pages opened a check by themselves. A chapter of refused
    /// pages then waits for its own button instead of reopening the browser
    /// for every page that fails.
    @State private var offeredSiteCheck = false

    init(chapter: Chapter, sourceID: UInt64, mangaKey: String, mangaTitle: String,
         mangaCover: String? = nil, chapters: [Chapter], resume: ReadingProgress?,
         siteCheckURL: URL? = nil, siteCheckVersion: Int = 0,
         onSitePass: @escaping (String, String) -> Void = { _, _ in },
         onProgress: @escaping (Chapter, Int, Bool) -> Void, onBack: @escaping () -> Void) {
        self.sourceID = sourceID
        self.mangaKey = mangaKey
        self.mangaTitle = mangaTitle
        self.mangaCover = mangaCover
        self.chapters = chapters
        self.siteCheckURL = siteCheckURL
        self.siteCheckVersion = siteCheckVersion
        self.onSitePass = onSitePass
        self.onBack = onBack
        self.onProgress = onProgress
        _resume = State(initialValue: resume)
        _requestedChapter = State(initialValue: chapter)
        _showing = State(initialValue: chapter)
    }

    /// One chapter in the scroll view, so the next one can be added under it.
    private struct Segment: Identifiable {
        let chapter: Chapter
        let pages: [Page]

        var id: String { chapter.id }
    }

    /// Every page the scroll view holds, in reading order.
    private var pages: [Page] {
        segments.flatMap(\.pages)
    }

    /// The pages of the chapter at the top of the window. The chapter below
    /// is there for the scroll; this chapter is what the slider counts.
    private var showingPages: [Page] {
        segment(of: showing)?.pages ?? []
    }

    /// The next chapter is one row earlier because the list runs newest first.
    private var nextChapter: Chapter? { chapter(after: showing) }

    private var previousChapter: Chapter? { chapter(before: showing) }

    private func chapter(after chapter: Chapter) -> Chapter? {
        neighbouring(chapter, offset: -1)
    }

    private func chapter(before chapter: Chapter) -> Chapter? {
        neighbouring(chapter, offset: 1)
    }

    private func neighbouring(_ chapter: Chapter, offset: Int) -> Chapter? {
        guard let index = chapters.firstIndex(where: { $0.id == chapter.id }),
              chapters.indices.contains(index + offset) else { return nil }
        return chapters[index + offset]
    }

    /// The chapter a page belongs to, which is the one the bar names.
    private func segment(of pageID: String?) -> Segment? {
        guard let pageID else { return segments.first }
        return segments.first { $0.pages.contains { $0.id == pageID } } ?? segments.first
    }

    private func segment(of chapter: Chapter) -> Segment? {
        segments.first { $0.chapter.id == chapter.id }
    }

    @State private var showChapters = false

    var body: some View {
        ZStack(alignment: .top) {
            content
                .contentShape(Rectangle())
                .simultaneousGesture(
                    SpatialTapGesture(count: 2).onEnded { value in
                        doubleTap(at: value.location)
                    }
                )
                .simultaneousGesture(TapGesture().onEnded { singleTap() })
                .sheet(isPresented: $showSiteCheck) {
                    if let siteCheckURL {
                        InAppBrowser(url: siteCheckURL) { pass, userAgent in
                            onSitePass(pass, userAgent)
                        }
                    }
                }

            if showHeader {
                header
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(1)
            }

            VStack(spacing: 10) {
                Spacer()
                if let nextFailure {
                    failureBar(nextFailure)
                }
                if showHeader && showingPages.count > 1 {
                    scrubber
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showHeader)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: nextFailure)
            .zIndex(2)
        }
        .task(id: loadID) { await load() }
        // A check passed in the browser changes the answer the site gives, so
        // the refused pages ask again rather than waiting for a tap. Their own
        // task ids carry the version; a chapter with no pages reloads here.
        .onChange(of: siteCheckVersion) { _, _ in
            guard message != nil, !loading else { return }
            Task { await load() }
        }
        .sheet(isPresented: $showChapters) {
            NavigationStack {
                List(chapters) { item in
                    Button {
                        showChapters = false
                        open(item)
                    } label: {
                        HStack {
                            Text(item.name.isEmpty ? "Chapter" : item.name)
                            Spacer()
                            if item.id == showing.id { Text("Current").foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(item.id == showing.id)
                }
                .navigationTitle("Chapters")
                .toolbar { Button("Done") { showChapters = false } }
            }
            #if os(macOS)
            .frame(minWidth: 360, minHeight: 420)
            #endif
        }
        .onAppear {
            ReadingStats.shared.start(manga: mangaKey, title: mangaTitle, cover: mangaCover)
        }
        .onDisappear {
            saveScrollProgress()
            ReadingStats.shared.stop()
        }
        // The reader covers the screen, so it hides the status bar row itself
        // instead of relying on the app behind it.
        .hidesStatusBar(hideStatusBarInReader || hideStatusBarInApp)
        // Leaving the app stops the clock; coming back starts it again.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                ReadingStats.shared.start(manga: mangaKey, title: mangaTitle, cover: mangaCover)
            } else {
                ReadingStats.shared.stop()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if loading && pages.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message, pages.isEmpty {
            VStack(spacing: 12) {
                Text(message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    if message.contains("browser check") {
                        Button("Site check") { openSiteCheck() }
                            .buttonStyle(.glassProminent)
                    }
                    Button("Try Again") { Task { await load() } }
                        .buttonStyle(.glass)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack(alignment: .bottom) {
                ScrollViewReader { proxy in
                    // A zoomed chapter is wider than the window, so the reader
                    // scrolls both ways to reach the artwork that leaves it.
                    ScrollView([.vertical, .horizontal]) {
                        chapterStack
                        .coordinateSpace(name: ChapterSpace.name)
                        .onPreferenceChange(ChapterPageFramesKey.self) { frames in
                            pageFrames = frames
                            // The seam is measured while the chapter below is
                            // still near the window. Once the reader has
                            // scrolled past it, its first page can be too far
                            // above to be laid out again.
                            if let second = segments.dropFirst().first,
                               seam?.chapter != second.chapter.id,
                               let first = second.pages.first,
                               let frame = frames.frames[first.id] {
                                seam = (second.chapter.id, frame.minY)
                            }
                        }
                        .scrollTargetLayout()
                        // The zoom is anchored from inside the content, where
                        // the offset can be written after the pages are laid
                        // out.
                        .background { ChapterOffset(offset: zoomOffset) }
                        // A dropped chapter above the window is corrected the
                        // same way, once.
                        .background { ChapterTrimmer(request: trim) }
                        #if os(macOS)
                        // A desktop chapter is magnified by this hidden view
                        // through the scroll view that holds it.
                        .background { ChapterMagnifier(request: magnify) { level in
                            // A pinch or a double click both end here, so the
                            // badge and the scroll bars follow the real scale.
                            if zoom != level { zoom = level }
                        } }
                        #endif
                    }
                    // The window's own size, whose width zoom multiplies, so a
                    // page is laid out exactly as wide as the reader shows it.
                    .onGeometryChange(for: CGSize.self) { proxy in
                        proxy.size
                    } action: { _, size in
                        viewport = size
                    }
                    .onChange(of: scrollTarget, initial: true) { _, target in
                        guard let target else { return }
                        // The page a jump names has to be laid out before the
                        // scroll view can move to it.
                        DispatchQueue.main.async {
                            proxy.scrollTo(target.page, anchor: .top)
                        }
                    }
                    // A zoomed chapter reaches past the window's sides, so its
                    // scroll bar says there is artwork out there to reach.
                    .scrollIndicators(zoom > 1 ? .visible : .never)
                    // A fitted chapter exactly fills the window, so a drag must
                    // not push it sideways; a zoomed one still pans.
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onScrollPhaseChange { _, phase in
                        let scrolling = phase == .interacting || phase == .decelerating
                        if userScrolling && !scrolling {
                            if let visiblePage { pendingPage = visiblePage }
                            saveScrollProgress()
                            // Dropping a chapter is a still moment's work: it
                            // moves the offset, which a moving scroll view
                            // would fight.
                            trimIfNeeded()
                            appendIfNeeded()
                        }
                        userScrolling = scrolling
                    }
                    .onChange(of: visiblePage) { _, id in
                        if userScrolling, let id { pendingPage = id }
                        guard let id, let reached = segment(of: id) else { return }
                        if reached.chapter.id != showing.id {
                            showing = reached.chapter
                        }
                    }
                    .id(viewID)
                    .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                        ScrollMetrics(
                            x: geometry.contentOffset.x,
                            y: geometry.contentOffset.y
                        )
                    } action: { old, new in
                        scrolled = CGPoint(x: new.x, y: new.y)
                        // The page at the reader's top is the one its progress
                        // and its bar follow.
                        if let top = pageFrames.page(at: new.y), visiblePage != top {
                            visiblePage = top
                        }
                        // A chapter is finished when the far edge of its last
                        // page is seen, not when that page's top appears. A
                        // chapter that fits on the screen has no end to scroll
                        // to, so it is finished as soon as it is shown; a long
                        // one only after its end is read.
                        let bottom = new.y + viewport.height / max(zoom, 1)
                        for segment in segments {
                            guard let last = segment.pages.last,
                                  let frame = pageFrames.frames[last.id],
                                  frame.maxY <= bottom + 1 else { continue }
                            finishReading(segment.chapter)
                        }
                        // The next chapter is put below this one before the
                        // reader can reach the seam, so the scroll continues
                        // into it without a stop.
                        if segments.count == 1 { appendIfNeeded() }
                        if userScrolling { scanScroll(new.y - old.y) }
                        if new.y != old.y { lastScroll = Date() }
                    }
                }

                if switching {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading next chapter…")
                            .font(.callout)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(.white.opacity(0.08))
                    }
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
                    .padding(.bottom, 24)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: switching)
        }
    }

    /// The chapter's pages in one stack.
    ///
    /// A desktop chapter is magnified by its scroll view, so the lazy stack
    /// stays and only the pages near the reader are built. On iPhone the zoom
    /// still lays the pages out again; they stay lazy here so a zoomed chapter
    /// never decodes every page of its length at once.
    private var chapterStack: some View {
        LazyVStack(spacing: 0) {
            ForEach(segments) { segment in
                // Keyed by the page, which is what the reader's progress is kept by.
                ForEach(Array(segment.pages.enumerated()), id: \.element.id) { row in
                    PageImage(sourceID: sourceID, page: row.element,
                              zoom: layoutZoom, decodeZoom: zoom,
                              viewport: viewport, siteCheckVersion: siteCheckVersion,
                              onCheckNeeded: { offerSiteCheck() },
                              onSiteCheck: { openSiteCheck() }) { visible in
                        prefetch(after: visible)
                    }
                    // Where the page sits in the chapter, so the reader knows
                    // its top page and can put a zoomed spot back under the
                    // pointer.
                    .background { ChapterPageGeometry(page: row.element.id) }
                }
            }
        }
    }

    private func saveScrollProgress() {
        // A page turn is what meters the session: the time every page is read
        // is credited here, without a timer running in between.
        ReadingStats.shared.checkpoint()
        guard let id = pendingPage else { return }
        guard let segment = segment(of: id),
              let page = segment.pages.first(where: { $0.id == id }) else { return }
        pendingPage = nil
        onProgress(segment.chapter, page.index, false)
    }

    private var currentPage: Int {
        showingPages.firstIndex { $0.id == visiblePage } ?? 0
    }

    /// Page slider shown with the chapter bar. The jump happens when the thumb
    /// is released, so dragging through a long chapter does not queue a scroll
    /// for every intermediate page.
    private var scrubber: some View {
        HStack(spacing: 12) {
            Text("\(displayedPageNumber) / \(showingPages.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 54, alignment: .leading)

            Slider(
                value: Binding(
                    get: { scrubbing ? scrub : Double(currentPage) },
                    set: { scrub = $0 }
                ),
                in: 0...Double(max(showingPages.count - 1, 0)),
                step: 1,
                onEditingChanged: { editing in
                    if editing {
                        scrub = Double(currentPage)
                        scrubbing = true
                    } else {
                        scrubbing = false
                        jump(to: Int(scrub))
                    }
                }
            )
            .frame(maxWidth: 420)
            .accessibilityLabel("Page")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
        .padding(.horizontal, Layout.edge)
        // A magnified chapter has a scroll bar at the bottom of the window, so
        // the slider sits above it instead of on top of it.
        .padding(.bottom, zoom > 1 ? 34 : 22)
        .transition(.opacity)
    }

    private var displayedPageNumber: Int {
        let index = scrubbing ? Int(scrub) : currentPage
        return min(max(index + 1, 1), max(showingPages.count, 1))
    }

    private func jump(to index: Int) {
        guard showingPages.indices.contains(index) else { return }
        userScrolling = false
        pendingPage = nil
        let page = showingPages[index]
        visiblePage = page.id
        scrollTarget = ChapterScrollTarget(page: page.id)
        if let segment = segment(of: page.id) {
            showing = segment.chapter
            onProgress(segment.chapter, page.index, false)
        }
        PageImages.shared.prefetch(sourceID: sourceID, pages: Array(showingPages[index...].prefix(3)))
    }

    private func failureBar(_ message: String) -> some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.callout)
                .lineLimit(2)

            if message.contains("browser check") {
                Button("Site check") { openSiteCheck() }
                    .buttonStyle(.glass)
            }

            Button("Retry") {
                nextFailure = nil
                guard let next = nextChapter else { return }
                if segment(of: next) != nil {
                    scroll(to: next)
                } else {
                    open(next)
                }
            }
            .buttonStyle(.glass)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
        .padding(.horizontal, Layout.edge)
    }

    private func toggleHeader() {
        scrollTravel = 0
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            showHeader.toggle()
        }
    }

    /// Scrolling only hides the bar. It never brings it back; a tap is the
    /// only way to reveal it.
    private func scanScroll(_ delta: CGFloat) {
        guard delta != 0 else { return }
        guard showHeader else { return }
        if delta > 0 {
            scrollTravel += delta
            if scrollTravel >= 8 {
                scrollTravel = 0
                setHeader(shown: false)
            }
        } else {
            scrollTravel = 0
        }
    }

    private func setHeader(shown: Bool) {
        guard showHeader != shown else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            showHeader = shown
        }
    }

    /// The bar opens on a tap that means it: nothing scrolled for a moment
    /// before the tap, and no second tap turns the gesture into a zoom.
    private func singleTap() {
        guard Date().timeIntervalSince(lastScroll) >= 0.4 else { return }
        tapTask?.cancel()
        tapTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            guard Date().timeIntervalSince(lastDoubleTap) >= 0.3 else { return }
            toggleHeader()
        }
    }

    /// A double click zooms the whole chapter, so the pages above and below the
    /// one clicked grow with it rather than staying fitted beside it. A second
    /// one fits them again. The click it began must not open the bar as well.
    ///
    /// The spot clicked stays where it is: the chapter is scrolled to where that
    /// spot is drawn at the new zoom, so the artwork grows away from the pointer
    /// instead of the reader jumping to another part of the chapter.
    /// The zoom the pages are laid out at. A desktop chapter is magnified by
    /// its scroll view instead, so its pages keep their fitted size.
    private var layoutZoom: CGFloat {
        #if os(macOS)
        1
        #else
        zoom
        #endif
    }

    private func doubleTap(at point: CGPoint) {
        lastDoubleTap = Date()
        tapTask?.cancel()
        let next: CGFloat = zoom > 1 ? 1 : 2
        #if os(macOS)
        zoom = next
        // The scroll view magnifies the chapter it already holds, so the pages
        // above and below grow with the one clicked and nowhere has to be laid
        // out again to keep the spot under the pointer. It works the spot out
        // from its own live position, so a pan it has not reported back yet
        // cannot move it.
        magnify = ChapterMagnify(scale: next, point: point)
        #else
        let current = max(zoom, 1)
        zoom = next
        // A phone chapter is laid out at the zoom itself, so the point under
        // the pointer is already in the zoomed layout and is divided back to
        // the fitted spot the zoom multiplies. Without that, zooming out
        // scrolled past the spot by half of where the reader had reached,
        // which lost their place completely.
        let spot = CGPoint(x: (scrolled.x + point.x) / current,
                           y: (scrolled.y + point.y) / current)
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
            zoom = next
        }
        // The pages are laid out again by the zoom, so the chapter is moved
        // once they exist, and again while the zoom's animation settles.
        zoomOffset = CGPoint(x: spot.x * next - point.x,
                             y: spot.y * next - point.y)
        zoomTask?.cancel()
        zoomTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            zoomOffset = nil
        }
        #endif
    }

    /// Puts the next chapter below this one, so scrolling past the end of a
    /// chapter reaches the next without a stop.
    ///
    /// Only two chapters are held: the one being read and the one after it.
    /// No chapter is added below until the chapter above has been dropped, so
    /// a long read cannot grow the scroll view, and the pages left behind are
    /// released instead of piling up.
    private func appendIfNeeded() {
        guard segments.count == 1, !advancing, !loading, nextFailure == nil,
              let next = nextChapter, segment(of: next) == nil,
              !prepareFailed.contains(next.id) else { return }
        if let ready = preparedPages[next.id] {
            add(next, pages: ready)
        } else {
            prepare(next)
        }
    }

    private func add(_ next: Chapter, pages: [Page]) {
        guard segments.count == 1, segment(of: next) == nil,
              nextChapter?.id == next.id else { return }
        segments.append(Segment(chapter: next, pages: pages))
        PageImages.shared.prefetch(sourceID: sourceID, pages: Array(pages.prefix(4)))
        if let following = chapter(after: next) {
            prepare(following)
        }
    }

    /// Drops the chapter above the window once it has scrolled out of sight.
    ///
    /// The scroll view keeps its own offset when content above it is removed,
    /// so the spot read into the chapter below is written back after the drop.
    /// Without that the reader jumped down by the height of the dropped
    /// chapter.
    private func trimIfNeeded() {
        guard segments.count > 1, let seam, let second = segments.last,
              second.chapter.id == seam.chapter,
              scrolled.y >= seam.y + 1 else { return }
        let offset = CGPoint(x: scrolled.x, y: scrolled.y - seam.y)
        segments.removeFirst()
        self.seam = nil
        trim = ChapterTrim(offset: offset)
        appendIfNeeded()
    }

    /// Marks the chapter being left as read, including a last page too short to
    /// ever reach the top of the window.
    private func finishReading(_ chapter: Chapter) {
        guard let last = segment(of: chapter)?.pages.last,
              finished.insert(chapter.id).inserted else { return }
        onProgress(chapter, last.index, true)
    }

    private func open(_ next: Chapter) {
        guard !advancing, next.id != showing.id else { return }
        // A chapter already below this one is scrolled to rather than fetched
        // again, which keeps a next chapter that is ready a smooth move.
        if segment(of: next) != nil {
            scroll(to: next)
            return
        }
        advancing = true
        scrollTravel = 0
        if preparedPages[next.id] == nil && !pages.isEmpty {
            switching = true
        }
        requestedChapter = next
        loadID = UUID()
    }

    /// Moves to a chapter that is already in the scroll view.
    private func scroll(to next: Chapter) {
        guard let segment = segment(of: next), let first = segment.pages.first else { return }
        scrollTravel = 0
        userScrolling = false
        pendingPage = nil
        showing = next
        visiblePage = first.id
        scrollTarget = ChapterScrollTarget(page: first.id)
        onProgress(next, first.index, false)
        PageImages.shared.prefetch(sourceID: sourceID, pages: Array(segment.pages.prefix(3)))
    }

    private func prefetch(after page: Page) {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return }
        let start = index + 1
        let end = min(start + 3, pages.count)
        if start < end {
            PageImages.shared.prefetch(sourceID: sourceID, pages: Array(pages[start..<end]))
        }
    }


    private var header: some View {
        HStack(spacing: 12) {
            Button(action: onBack) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
            }
            .buttonStyle(.glass)
            .help("Back to chapters")
            .accessibilityLabel("Back to chapters")

            Button { showChapters = true } label: {
                HStack(spacing: 4) {
                    Text(showing.name.isEmpty ? "Chapter" : showing.name).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption)
                }
                .font(.headline)
            }
            .buttonStyle(.plain)
            .disabled(advancing || chapters.isEmpty)
            .accessibilityHint("Opens the chapter picker")

            Spacer()

            if let previous = previousChapter {
                Button { open(previous) } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.glass)
                    .disabled(advancing)
                    .accessibilityLabel("Previous chapter")
                    .help("Previous chapter")
            }

            if let next = nextChapter {
                Button { open(next) } label: {
                    Image(systemName: "chevron.right")
                        .font(.body.weight(.semibold))
                }
                .buttonStyle(.glass)
                .disabled(advancing)
                .help("Next chapter")
                .accessibilityLabel("Next chapter")
            }

            if zoom > 1 {
                Button {
                    // Fitting the pages about the middle of the window keeps
                    // the artwork that was being read where it is.
                    doubleTap(at: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
                } label: {
                    Text("\(Int(zoom.rounded()))×")
                        .font(.caption.monospacedDigit())
                }
                .buttonStyle(.glass)
                .help("Fit the pages to the window")
                .accessibilityLabel("Zoom out")
            }

            if let shown = segment(of: showing), !shown.pages.isEmpty, !switching {
                Text(shown.pages.count == 1 ? "1 page" : "\(shown.pages.count) pages")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Layout.edge)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func load() async {
        let requested = requestedChapter
        let sourceID = self.sourceID
        let hasPages = !pages.isEmpty
        guard !hasPages || segments.first?.chapter.id != requested.id else { return }
        if !hasPages {
            loading = true
        }
        message = nil
        if hasPages && preparedPages[requested.id] == nil {
            switching = true
        }

        do {
            let loaded: [Page]
            if let ready = preparedPages[requested.id] {
                loaded = ready
            } else {
                loaded = try await Task.detached(priority: .userInitiated) {
                    try Core.pages(sourceID: sourceID, chapter: requested)
                }.value
            }
            guard !Task.isCancelled, requestedChapter.id == requested.id else { return }
            saveScrollProgress()
            finished = []
            segments = [Segment(chapter: requested, pages: loaded)]
            preparedPages[requested.id] = loaded
            prepareFailed.remove(requested.id)
            showing = requested
            seam = nil
            trim = nil
            viewID = UUID()
            userScrolling = false
            zoom = 1
            #if os(macOS)
            // The chapter's scroll view is new, so it starts fitted.
            magnify = nil
            #endif
            let startingPage = resume?.chapter.id == requested.id ? resume?.page(in: loaded) : loaded.first
            resume = nil
            // The scroll view is a new one for the chapter, so its position is
            // set to the page the reader left off on.
            pageFrames = ChapterPageFrames()
            scrollTarget = startingPage.map { ChapterScrollTarget(page: $0.id) }
            visiblePage = startingPage?.id
            message = loaded.isEmpty ? "This chapter has no pages." : nil
            nextFailure = nil
            offeredSiteCheck = false
            if let startingPage {
                onProgress(requested, startingPage.index, false)
                if let start = loaded.firstIndex(of: startingPage) {
                    PageImages.shared.prefetch(sourceID: sourceID, pages: Array(loaded[start...].prefix(4)))
                }
            }
        } catch {
            guard !Task.isCancelled, requestedChapter.id == requested.id else { return }
            if pages.isEmpty {
                message = error.localizedDescription
                if message?.contains("browser check") == true {
                    offerSiteCheck()
                }
            } else {
                // The next chapter failed to open; keep reading the one that is
                // already on screen instead of turning the reader blank.
                nextFailure = "Couldn’t open the next chapter."
            }
        }
        advancing = false
        loading = false
        switching = false
        // A chapter that just opened gets the chapter after it below, so the
        // scroll never stops at a seam.
        appendIfNeeded()
    }

    /// Fetches the next chapter's page list and first images while the reader
    /// is still on the current chapter. The page list is small; the expensive
    /// part is the first page images, so those are decoded ahead too.
    private func prepare(_ next: Chapter) {
        guard preparedPages[next.id] == nil, !preparing.contains(next.id) else { return }
        preparing.insert(next.id)
        let sourceID = self.sourceID
        Task {
            defer { preparing.remove(next.id) }
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    try Core.pages(sourceID: sourceID, chapter: next)
                }.value
                guard !Task.isCancelled else { return }
                preparedPages[next.id] = prepared
                prepareFailed.remove(next.id)
                PageImages.shared.prefetch(sourceID: sourceID, pages: Array(prepared.prefix(4)))
                // The seam is added as soon as the pages are known, so a
                // reader scrolling toward it never waits.
                if segments.count == 1, nextChapter?.id == next.id {
                    add(next, pages: prepared)
                }
            } catch {
                // A chapter the reader asks for reports the failure itself.
                prepareFailed.insert(next.id)
            }
        }
    }

    /// Opens the source's check over the pages. A source whose page is not
    /// known has nothing to open, which is the only case this refuses.
    private func openSiteCheck() {
        guard siteCheckURL != nil else { return }
        showSiteCheck = true
    }

    /// Opens it by itself, once. The pages call this when the site refuses
    /// them; a second refused page waits for its own button instead, so a pass
    /// the site still refuses cannot reopen the browser on a loop.
    private func offerSiteCheck() {
        guard !offeredSiteCheck else { return }
        offeredSiteCheck = true
        openSiteCheck()
    }

    private struct ScrollMetrics: Equatable {
        let x: CGFloat
        let y: CGFloat
    }
}

/// One page: bytes from the core, decoded at the width the reader shows it at
/// (and never past a page's pixel budget), so a long chapter stays in memory.
private struct PageImage: View {
    let sourceID: UInt64
    let page: Page
    /// 1 fits the pages to the window; the reader's double click zooms every
    /// page of the chapter by this much, not only the one clicked.
    let zoom: CGFloat
    /// The zoom the page is shown at, which is the reader's own on a phone and
    /// the chapter scroll view's magnification on a desktop. A page decoded
    /// only as wide as it is fitted is blown up by a zoom until its line work
    /// goes soft, so a zoomed page is decoded again, this much wider.
    let decodeZoom: CGFloat
    /// The window's own size, which zoom multiplies.
    let viewport: CGSize
    /// Changes when a site check was passed, so a page that was refused asks
    /// for its image again instead of holding the error.
    let siteCheckVersion: Int
    /// Called when the page's own bytes were refused for a check the reader
    /// can pass in the browser, so the first such page opens it.
    let onCheckNeeded: () -> Void
    /// Opens the check from the page's own button, after the reader's first
    /// attempt was dismissed.
    let onSiteCheck: () -> Void
    let onVisible: (Page) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var failed: String?
    @State private var attempt = 0
    /// The size the page is fitted at while its image is still loading, so the
    /// row keeps its height and a page that arrives never moves the reader. A
    /// sharper decode leaves it unchanged.
    @State private var expected: CGSize?

    /// The zoom counted in whole steps, so a pinch that settles between two of
    /// them does not decode every page of the chapter again for each step.
    private var step: Int {
        max(1, min(Int(decodeZoom.rounded()), 4))
    }

    /// The width to decode the page at for the zoom it is shown at.
    private var decodeWidth: Int {
        PageDecoder.fittedWidth * step
    }

    /// The width the page is drawn at: the width it is fitted at, times the
    /// zoom. A sharper decode is drawn into that same width, so the chapter is
    /// laid out exactly as it was and only its pixels get finer. A page is also
    /// drawn no wider than this in points, the size a browser gives the same
    /// file: the window is wider than the artwork on a desktop, and filling it
    /// blew a webtoon strip up until its line work went soft.
    private var drawnWidth: CGFloat? {
        expected.map { $0.width * zoom }
    }

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    // A page is drawn from the pixels it was decoded at, so
                    // smoothing them at this size reads better than hard edges.
                    .interpolation(.high)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: drawnWidth)
                    .transition(.opacity)
            } else if let failed {
                VStack(spacing: 8) {
                    Text("Page \(page.index + 1): \(failed)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        if failed.contains("browser check") {
                            Button("Site check") { onSiteCheck() }
                                .buttonStyle(.glassProminent)
                        }
                        Button("Retry") { attempt += 1 }
                            .buttonStyle(.glass)
                    }
                }
                // The chapter bar floats over the top of the page, so keep the
                // message and its button in the lower half of the gap.
                .frame(maxWidth: .infinity, minHeight: 130, alignment: .bottom)
                .padding(.bottom, 10)
            } else if let expected {
                // The page's height is known from its decode, so the row is
                // already the right size and the image appears in place.
                Color.clear
                    .aspectRatio(expected.width / max(expected.height, 1), contentMode: .fit)
                    .frame(maxWidth: drawnWidth)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        // A row is as wide as the window, and a zoomed chapter is as many
        // windows wide, so the pages above and below the one clicked grow by
        // the same amount and nothing is left fitted beside a zoomed page.
        .frame(width: viewport.width > 0 ? viewport.width * zoom : nil)
        .onAppear {
            expected = PageImages.shared.size(sourceID: sourceID, page: page)
            if let cached = PageImages.shared.cachedImage(sourceID: sourceID, page: page) {
                image = cached
            }
            onVisible(page)
        }
        // The zoom is part of the task's id, so a page shown at 2× is decoded
        // again, wider: the fitted page on screen stays until it is here. A
        // passed check is too, so a refused page asks again with new cookies.
        .task(id: "\(page.id)#\(attempt)#\(step)#\(siteCheckVersion)") { await load() }
    }

    private func load() async {
        failed = nil
        let width = decodeWidth
        if let cached = PageImages.shared.cachedImage(sourceID: sourceID, page: page, width: width) {
            expected = PageImages.shared.size(sourceID: sourceID, page: page) ?? expected
            image = cached
            return
        }
        do {
            let decoded = try await PageImages.shared.image(sourceID: sourceID, page: page, width: width)
            guard !Task.isCancelled else { return }
            expected = PageImages.shared.size(sourceID: sourceID, page: page) ?? expected
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) {
                image = decoded
            }
        } catch {
            guard !Task.isCancelled else { return }
            // A fitted page that is already on screen stays when a wider decode
            // for a zoom fails.
            if image == nil {
                failed = error.localizedDescription
                if failed?.contains("browser check") == true { onCheckNeeded() }
            }
        }
    }
}