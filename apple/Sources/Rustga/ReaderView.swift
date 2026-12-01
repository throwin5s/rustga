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
    /// A page is scaled down by its width, never by its long edge. A webtoon
    /// page is one tall strip (800 × 13 000 in this reader's page cache), so a
    /// cap on the long edge left a 98-pixel-wide picture that the reader then
    /// stretched across the window. `maxPixels` bounds one page's memory
    /// instead of its height, and nothing is scaled up past the file's size.
    nonisolated static func downsample(
        _ data: Data,
        maxWidth: Int = 1600,
        maxPixels: Int = 12_000_000
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailLimit(source, width: maxWidth, pixels: maxPixels),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return normalized(image)
    }

    /// The box to fit a page into. ImageIO caps the thumbnail's *long* edge, so
    /// the longer of the two sides the page should end up with is what has to
    /// be handed over for the width to be the side that limits it.
    nonisolated private static func thumbnailLimit(
        _ source: CGImageSource,
        width maxWidth: Int,
        pixels maxPixels: Int
    ) -> Int {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return maxWidth }
        var scale = min(1, Double(maxWidth) / width)
        let budget = Double(maxPixels) / (width * height)
        if scale * scale > budget {
            scale = budget.squareRoot()
        }
        return max(1, Int((max(width, height) * scale).rounded()))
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

    private struct Entry {
        let id: UUID
        let task: Task<CGImage, Error>
    }

    private init() {
        images.totalCostLimit = 128 * 1024 * 1024
        images.countLimit = 16
    }

    func cachedImage(sourceID: UInt64, page: Page) -> CGImage? {
        images.object(forKey: Self.key(sourceID: sourceID, page: page) as NSString)
    }

    func image(sourceID: UInt64, page: Page) async throws -> CGImage {
        let key = Self.key(sourceID: sourceID, page: page)
        if let cached = images.object(forKey: key as NSString) { return cached }
        if let pending = tasks[key] { return try await pending.task.value }
        return try await makeTask(sourceID: sourceID, page: page, key: key, priority: .userInitiated).value
    }

    /// Starts the next pages ahead of the reader. Tasks coalesce with the
    /// visible card, and the cap keeps fast scrolling from queuing an entire
    /// chapter of decodes while still leaving room for the next chapter's
    /// first pages.
    func prefetch(sourceID: UInt64, pages: [Page]) {
        for page in pages {
            guard tasks.count < 12 else { break }
            let key = Self.key(sourceID: sourceID, page: page)
            if images.object(forKey: key as NSString) != nil || tasks[key] != nil { continue }
            _ = makeTask(sourceID: sourceID, page: page, key: key, priority: .utility)
        }
    }

    func clear() {
        for entry in tasks.values { entry.task.cancel() }
        tasks.removeAll()
        images.removeAllObjects()
    }

    private func makeTask(
        sourceID: UInt64,
        page: Page,
        key: String,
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
            let decoded: CGImage
            do {
                try Task.checkCancellation()
                let data = try await PageCache.shared.data(sourceID: sourceID, page: page)
                try Task.checkCancellation()
                let image = await Task.detached(priority: .userInitiated) {
                    PageDecoder.downsample(data)
                }.value
                try Task.checkCancellation()
                guard let image else { throw PageImageError.notAnImage }
                decoded = image
            } catch {
                await DecodeSlots.shared.release()
                throw error
            }
            await DecodeSlots.shared.release()
            self?.images.setObject(decoded, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
            return decoded
        }
        tasks[key] = Entry(id: id, task: task)
        return task
    }

    private static func key(sourceID: UInt64, page: Page) -> String {
        "\(sourceID):\(page.id)"
    }
}

/// Vertical reader: page images fetched one at a time through the byte buffer.
struct ReaderView: View {
    let sourceID: UInt64
    /// The series this chapter belongs to, by its `SavedManga` id, so the time
    /// that is read here is credited to that series.
    let mangaKey: String
    let mangaTitle: String
    /// The series' chapters in reading order, newest first.
    let chapters: [Chapter]
    let onBack: () -> Void
    let onProgress: (Chapter, Int, Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// The clock and battery row, hidden here when the user asks for it in the
    /// reader or across the app.
    @AppStorage("hideStatusBarInReader") private var hideStatusBarInReader = false
    @AppStorage("hideStatusBarInApp") private var hideStatusBarInApp = false
    @State private var chapter: Chapter
    /// The chapter whose pages are actually in the scroll view. It trails
    /// `chapter` while the next chapter is being fetched.
    @State private var displayedChapter: Chapter
    @State private var pages: [Page] = []
    /// Page lists fetched ahead of time for the chapter that follows this one.
    @State private var preparedPages: [String: [Page]] = [:]
    @State private var message: String?
    @State private var loading = true
    /// A next chapter is loading while the current pages stay readable.
    @State private var switching = false
    /// The chapter bar floats over the pages and follows the scroll direction.
    @State private var showHeader = true
    /// Scroll distance since the bar last moved, so slow trackpad scrolling
    /// still counts and jitter cannot flip the bar back and forth.
    @State private var scrollTravel: CGFloat = 0
    /// A chapter that opens shorter than the screen has nowhere to scroll, so
    /// its end control stays a tap instead of firing automatically.
    @State private var didScroll = false
    @State private var advancing = false
    @State private var resume: ReadingProgress?
    @State private var visiblePage: String?
    @State private var userScrolling = false
    @State private var pendingPage: String?
    @State private var nearEnd = false
    @State private var lastPageReady = false
    @State private var finishedChapter = false
    /// Position inside the page slider while its thumb is held.
    @State private var scrub = 0.0
    @State private var scrubbing = false
    /// The next chapter failed to open; the current pages stay readable.
    @State private var nextFailure: String?

    init(chapter: Chapter, sourceID: UInt64, mangaKey: String, mangaTitle: String,
         chapters: [Chapter], resume: ReadingProgress?,
         onProgress: @escaping (Chapter, Int, Bool) -> Void, onBack: @escaping () -> Void) {
        self.sourceID = sourceID
        self.mangaKey = mangaKey
        self.mangaTitle = mangaTitle
        self.chapters = chapters
        self.onBack = onBack
        self.onProgress = onProgress
        _resume = State(initialValue: resume)
        _chapter = State(initialValue: chapter)
        _displayedChapter = State(initialValue: chapter)
    }

    /// The next chapter is one row earlier because the list runs newest first.
    private var nextChapter: Chapter? {
        guard let index = chapters.firstIndex(where: { $0.url == chapter.url }), index > 0 else {
            return nil
        }
        return chapters[index - 1]
    }

    private var previousChapter: Chapter? {
        guard let index = chapters.firstIndex(where: { $0.id == chapter.id }),
              index + 1 < chapters.count else { return nil }
        return chapters[index + 1]
    }

    @State private var showChapters = false

    var body: some View {
        ZStack(alignment: .top) {
            content
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { toggleHeader() })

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
                if showHeader && pages.count > 1 {
                    scrubber
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showHeader)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: nextFailure)
            .zIndex(2)
        }
        .task(id: chapter.id) { await load() }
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
                            if item.id == chapter.id { Text("Current").foregroundStyle(.secondary) }
                        }
                    }
                    .disabled(item.id == chapter.id)
                }
                .navigationTitle("Chapters")
                .toolbar { Button("Done") { showChapters = false } }
            }
            #if os(macOS)
            .frame(minWidth: 360, minHeight: 420)
            #endif
        }
        .onAppear { ReadingStats.shared.start(manga: mangaKey, title: mangaTitle) }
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
                ReadingStats.shared.start(manga: mangaKey, title: mangaTitle)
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
            Text(message)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(pages) { page in
                            PageImage(sourceID: sourceID, page: page, isLast: page == pages.last) { visible in
                                prefetch(after: visible)
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .onPreferenceChange(ReadyReaderPage.self) { ready in
                    lastPageReady = ready != nil && ready == pages.last?.id
                }
                .scrollPosition(id: $visiblePage, anchor: .top)
                .scrollIndicators(.never)
                .onScrollPhaseChange { _, phase in
                    let scrolling = phase == .interacting || phase == .decelerating
                    if userScrolling && !scrolling {
                        finishIfAtEnd()
                        if !finishedChapter || !nearEnd { pendingPage = visiblePage ?? pendingPage }
                        saveScrollProgress()
                    }
                    userScrolling = scrolling
                }
                .onChange(of: visiblePage) { _, id in
                    if userScrolling, !finishedChapter || !nearEnd, let id { pendingPage = id }
                }
                .id(displayedChapter.id)
                .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                    ScrollMetrics(
                        offset: geometry.contentOffset.y,
                        remaining: geometry.contentSize.height - geometry.containerSize.height - geometry.contentOffset.y
                    )
                } action: { old, new in
                    let atEnd = new.remaining <= 24
                    if nearEnd != atEnd { nearEnd = atEnd }
                    if userScrolling { scanScroll(new.offset - old.offset) }
                    if atEnd { finishIfAtEnd() }
                }

                if switching {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading next chapter…")
                            .font(.callout)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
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

    private func saveScrollProgress() {
        // A page turn is what meters the session: the time every page is read
        // is credited here, without a timer running in between.
        ReadingStats.shared.checkpoint()
        guard let id = pendingPage else { return }
        pendingPage = nil
        guard let page = pages.first(where: { $0.id == id }) else { return }
        onProgress(displayedChapter, page.index, false)
    }

    private var currentPage: Int {
        pages.first { $0.id == visiblePage }?.index ?? 0
    }

    /// Page slider shown with the chapter bar. The jump happens when the thumb
    /// is released, so dragging through a long chapter does not queue a scroll
    /// for every intermediate page.
    private var scrubber: some View {
        HStack(spacing: 12) {
            Text("\(displayedPageNumber) / \(pages.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 54, alignment: .leading)

            Slider(
                value: Binding(
                    get: { scrubbing ? scrub : Double(currentPage) },
                    set: { scrub = $0 }
                ),
                in: 0...Double(max(pages.count - 1, 0)),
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
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().strokeBorder(.white.opacity(0.08))
        }
        .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
        .padding(.horizontal, 22)
        .padding(.bottom, 22)
        .transition(.opacity)
    }

    private var displayedPageNumber: Int {
        let index = scrubbing ? Int(scrub) : currentPage
        return min(max(index + 1, 1), max(pages.count, 1))
    }

    private func jump(to index: Int) {
        guard pages.indices.contains(index) else { return }
        userScrolling = false
        pendingPage = nil
        visiblePage = pages[index].id
        onProgress(displayedChapter, pages[index].index, false)
        PageImages.shared.prefetch(sourceID: sourceID, pages: Array(pages[index...].prefix(3)))
    }

    private func failureBar(_ message: String) -> some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.callout)
                .lineLimit(2)

            Button("Retry") {
                nextFailure = nil
                if let next = nextChapter { open(next) }
            }
            .buttonStyle(.glass)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 12, y: 5)
        .padding(.horizontal, 22)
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
        if !didScroll, abs(delta) >= 1 {
            didScroll = true
        }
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

    private func finishIfAtEnd() {
        guard nearEnd, lastPageReady, let last = pages.last else { return }
        if !finishedChapter {
            finishedChapter = true
            pendingPage = nil
            onProgress(displayedChapter, last.index, true)
        }
        if userScrolling, didScroll, !advancing, !loading, nextFailure == nil, let next = nextChapter {
            open(next)
        }
    }

    private func open(_ next: Chapter) {
        guard !advancing, next.id != chapter.id else { return }
        advancing = true
        scrollTravel = 0
        if preparedPages[next.id] == nil && !pages.isEmpty {
            switching = true
        }
        chapter = next
    }

    private func prefetch(after page: Page) {
        guard let index = pages.firstIndex(where: { $0.id == page.id }) else { return }
        let start = index + 1
        let end = min(start + 3, pages.count)
        guard start < end else { return }
        PageImages.shared.prefetch(sourceID: sourceID, pages: Array(pages[start..<end]))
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
                    Text(chapter.name.isEmpty ? "Chapter" : chapter.name).lineLimit(1)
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

            if !pages.isEmpty && !switching {
                Text("\(pages.count) pages")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func load() async {
        let requested = chapter
        let sourceID = self.sourceID
        let hasPages = !pages.isEmpty
        guard !hasPages || requested.id != displayedChapter.id else { return }
        if !hasPages {
            loading = true
        }
        message = nil
        didScroll = false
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
            guard !Task.isCancelled, chapter.id == requested.id else { return }
            saveScrollProgress()
            nearEnd = false
            lastPageReady = false
            finishedChapter = false
            pages = loaded
            preparedPages[requested.id] = loaded
            displayedChapter = requested
            userScrolling = false
            let startingPage = resume?.chapter.id == requested.id ? resume?.page(in: loaded) : loaded.first
            resume = nil
            visiblePage = startingPage?.id
            message = loaded.isEmpty ? "This chapter has no pages." : nil
            nextFailure = nil
            if let startingPage {
                onProgress(requested, startingPage.index, false)
                if let start = loaded.firstIndex(of: startingPage) {
                    PageImages.shared.prefetch(sourceID: sourceID, pages: Array(loaded[start...].prefix(4)))
                }
            }
            if let next = nextChapter {
                prepare(next)
            }
        } catch {
            guard !Task.isCancelled, chapter.id == requested.id else { return }
            if pages.isEmpty {
                message = error.localizedDescription
            } else {
                // The next chapter failed to load; keep reading the one that is
                // already on screen instead of turning the reader blank.
                chapter = displayedChapter
                nextFailure = "Couldn’t open the next chapter."
            }
        }
        advancing = false
        loading = false
        switching = false
    }

    /// Fetches the next chapter's page list and first images while the reader
    /// is still on the current chapter. The page list is small; the expensive
    /// part is the first page images, so those are decoded ahead too.
    private func prepare(_ next: Chapter) {
        guard preparedPages[next.id] == nil else { return }
        let sourceID = self.sourceID
        Task {
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    try Core.pages(sourceID: sourceID, chapter: next)
                }.value
                guard !Task.isCancelled else { return }
                preparedPages[next.id] = prepared
                PageImages.shared.prefetch(sourceID: sourceID, pages: Array(prepared.prefix(4)))
            } catch {
                // The foreground load reports the failure if the reader reaches it.
            }
        }
    }

    private struct ScrollMetrics: Equatable {
        let offset: CGFloat
        let remaining: CGFloat
    }
}

private struct ReadyReaderPage: PreferenceKey {
    static let defaultValue: String? = nil

    static func reduce(value: inout String?, nextValue: () -> String?) {
        value = nextValue() ?? value
    }
}

/// One page: bytes from the core, decoded at the width the reader shows it at
/// (and never past a page's pixel budget), so a long chapter stays in memory.
private struct PageImage: View {
    let sourceID: UInt64
    let page: Page
    let isLast: Bool
    let onVisible: (Page) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var failed: String?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    // A page is drawn no wider than its own pixel width, in
                    // points: the size a browser gives the same file. The
                    // window is wider than the artwork on a desktop, and
                    // filling it blew a webtoon strip up until its line work
                    // went soft and the panel felt zoomed in.
                    .frame(maxWidth: CGFloat(image.width))
                    .transition(.opacity)
            } else if let failed {
                VStack(spacing: 8) {
                    Text("Page \(page.index + 1): \(failed)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Retry") { attempt += 1 }
                        .buttonStyle(.glass)
                }
                // The chapter bar floats over the top of the page, so keep the
                // message and its button in the lower half of the gap.
                .frame(maxWidth: .infinity, minHeight: 130, alignment: .bottom)
                .padding(.bottom, 10)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 180)
            }
        }
        .frame(maxWidth: .infinity)
        .preference(key: ReadyReaderPage.self, value: isLast && image != nil ? page.id : nil)
        .onAppear {
            if let cached = PageImages.shared.cachedImage(sourceID: sourceID, page: page) {
                image = cached
            }
            onVisible(page)
        }
        .task(id: "\(page.id)#\(attempt)") { await load() }
    }

    private func load() async {
        failed = nil
        if let cached = PageImages.shared.cachedImage(sourceID: sourceID, page: page) {
            image = cached
            return
        }
        do {
            let decoded = try await PageImages.shared.image(sourceID: sourceID, page: page)
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) {
                image = decoded
            }
        } catch {
            guard !Task.isCancelled else { return }
            failed = error.localizedDescription
        }
    }
}
