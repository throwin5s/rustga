import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Every page's frame in the chapter, measured as the pages lay out.
///
/// The reader needs these for two things the scroll view cannot tell it: which
/// page is at the top of the window (the bar, the progress and the next chapter
/// follow it), and where a spot clicked during a zoom is drawn afterwards.
struct ChapterPageFrames: Equatable {
    var frames: [String: CGRect] = [:]

    /// The height of the whole chapter, which is as far as the bottom page is
    /// drawn.
    var height: CGFloat {
        frames.values.map(\.maxY).max() ?? 0
    }

    /// The page at the top of a window scrolled to `y`.
    ///
    /// The pages are laid out lazily, so the ones below the window can be
    /// measured as well: the top page is the first one that is not entirely
    /// above the window, not the last one that is.
    func page(at y: CGFloat) -> String? {
        var topmost: (String, CGRect)?
        for (page, frame) in frames {
            guard frame.maxY > y + 1 else { continue }
            if let current = topmost {
                if frame.minY < current.1.minY { topmost = (page, frame) }
            } else {
                topmost = (page, frame)
            }
        }
        return topmost?.0
    }
}

struct ChapterPageFramesKey: PreferenceKey {
    static var defaultValue = ChapterPageFrames()

    static func reduce(value: inout ChapterPageFrames, nextValue: () -> ChapterPageFrames) {
        for (page, frame) in nextValue().frames {
            value.frames[page] = frame
        }
    }
}

/// Names the chapter's own coordinate space, which the page frames are read in.
enum ChapterSpace {
    static let name = "rustga.chapter"
}

/// Measures one page inside the chapter, so the reader knows where it is.
struct ChapterPageGeometry: View {
    let page: String

    var body: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: ChapterPageFramesKey.self,
                value: ChapterPageFrames(frames: [
                    page: proxy.frame(in: .named(ChapterSpace.name))
                ])
            )
        }
    }
}

/// A page the reader must show at the top of the window.
struct ChapterScrollTarget: Equatable {
    let page: String
    /// Makes two requests for the same page distinct, so a second jump to the
    /// page the reader is already on still happens.
    let token = UUID()
}

#if os(macOS)
/// A zoom asked of the chapter's scroll view.
///
/// The pages are magnified rather than laid out again: a lazy stack only
/// re-measures the rows it has drawn, so a second layout grew the visible page
/// and left the rest of the chapter at its old height, which is why the reader
/// jumped and why the pages above and below never grew with it. The scroll
/// view's own magnification scales everything it already holds, keeps the
/// scroll extent honest and takes the spot to grow around.
struct ChapterMagnify: Equatable {
    let scale: CGFloat
    /// The spot clicked, in the scroll view's own coordinates. The magnifier
    /// converts it against the scroll position the view really has, so a pan
    /// or a pinch the reader's own state has not caught up with cannot move
    /// the spot.
    let point: CGPoint
    let token = UUID()
}

struct ChapterMagnifier: NSViewRepresentable {
    let request: ChapterMagnify?
    /// The magnification the scroll view settled on, so the reader's own
    /// controls and indicators know about a pinch as well as a double click.
    let onMagnify: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MagnifyView {
        let view = MagnifyView()
        view.coordinator = context.coordinator
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: MagnifyView, context: Context) {
        view.coordinator = context.coordinator
        context.coordinator.request = request
        context.coordinator.onMagnify = onMagnify
        context.coordinator.configure(in: view.enclosingScrollView)
    }

    final class MagnifyView: NSView {
        weak var coordinator: Coordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.configure(in: enclosingScrollView)
        }
    }

    final class Coordinator {
        var request: ChapterMagnify?
        var onMagnify: (CGFloat) -> Void = { _ in }
        private var applied: UUID?
        private var observer: NSObjectProtocol?

        /// A pinch changes the magnification without the reader asking, so the
        /// end of one is reported back.
        func start() {
            guard observer == nil else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveMagnifyNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self, let scroll = note.object as? NSScrollView else { return }
                self.onMagnify(scroll.magnification)
            }
        }

        func configure(in scroll: NSScrollView?) {
            guard let scroll else { return }
            if !scroll.allowsMagnification {
                scroll.allowsMagnification = true
                scroll.minMagnification = 1
                scroll.maxMagnification = 3
            }
            guard let request, request.token != applied else { return }
            applied = request.token
            // A point on screen is this much closer together in the document
            // the scroll view magnifies, and the view's own position is what
            // says which part of it the pointer is over.
            let clip = scroll.contentView
            let spot = NSPoint(
                x: clip.bounds.origin.x + request.point.x / scroll.magnification,
                y: clip.bounds.origin.y + request.point.y / scroll.magnification
            )
            scroll.setMagnification(request.scale, centeredAt: spot)
            let scale = scroll.magnification
            // The scroll view is being updated here, so the reader's state is
            // told after the update.
            DispatchQueue.main.async { self.onMagnify(scale) }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}
#endif

#if os(macOS)
/// Scrolls the chapter to an offset from its own layout pass.
///
/// A zoom re-lays out every page, so the scroll view only knows the new, taller
/// content once that pass has run. Writing the offset from inside the content,
/// in the layout that follows, is what keeps the spot that was clicked under
/// the pointer instead of the reader jumping to another part of the chapter.
struct ChapterOffset: NSViewRepresentable {
    /// The content offset the reader must be scrolled to, or nil while no
    /// move waits for the zoomed pages to be laid out.
    let offset: CGPoint?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> OffsetView {
        let view = OffsetView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ view: OffsetView, context: Context) {
        context.coordinator.offset = offset
    }

    final class OffsetView: NSView {
        weak var coordinator: Coordinator?

        override func layout() {
            super.layout()
            // The zoom lays the pages out again over its animation, so the
            // move is repeated here until the reader drops it.
            coordinator?.apply(in: enclosingScrollView)
        }
    }

    final class Coordinator {
        var offset: CGPoint?

        func apply(in scroll: NSScrollView?) {
            guard let offset, let scroll, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            // A zoom can ask for more than the chapter holds while its pages
            // are still being laid out, so the move is kept inside them.
            let furthest = max(0, document.frame.height - clip.bounds.height)
            let point = NSPoint(
                x: min(max(offset.x, 0), max(0, document.frame.width - clip.bounds.width)),
                y: min(max(offset.y, 0), furthest)
            )
            guard abs(clip.bounds.origin.y - point.y) > 0.5
                    || abs(clip.bounds.origin.x - point.x) > 0.5 else { return }
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
        }
    }
}
#else
/// Scrolls the chapter to an offset from its own layout pass.
struct ChapterOffset: UIViewRepresentable {
    /// The content offset the reader must be scrolled to, or nil while no
    /// move waits for the zoomed pages to be laid out.
    let offset: CGPoint?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> OffsetView {
        let view = OffsetView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: OffsetView, context: Context) {
        context.coordinator.offset = offset
    }

    final class OffsetView: UIView {
        weak var coordinator: Coordinator?

        override func layoutSubviews() {
            super.layoutSubviews()
            coordinator?.apply(in: enclosingScrollView)
        }

        private var enclosingScrollView: UIScrollView? {
            var view: UIView? = superview
            while let candidate = view {
                if let scroll = candidate as? UIScrollView {
                    return scroll
                }
                view = candidate.superview
            }
            return nil
        }
    }

    final class Coordinator {
        var offset: CGPoint?

        func apply(in scroll: UIScrollView?) {
            guard let offset, let scroll else { return }
            let furthest = max(0, scroll.contentSize.height - scroll.bounds.height)
            let point = CGPoint(
                x: min(max(offset.x, 0), max(0, scroll.contentSize.width - scroll.bounds.width)),
                y: min(max(offset.y, 0), furthest)
            )
            guard abs(scroll.contentOffset.y - point.y) > 0.5
                    || abs(scroll.contentOffset.x - point.x) > 0.5 else { return }
            scroll.setContentOffset(point, animated: false)
        }
    }
}
#endif

/// A scroll move that keeps the reader's place when the chapter above the
/// window is dropped.
///
/// A scroll view keeps its offset when pages above it are removed, which would
/// show a spot as far past the seam as the dropped chapter was tall. The move
/// is written in the layout that follows the drop, before the window is drawn.
///
/// It happens once per request: the reader scrolls itself afterwards, and a
/// move repeated on every layout would fight that.
struct ChapterTrim: Equatable {
    let offset: CGPoint
    let token = UUID()
}

#if os(macOS)
struct ChapterTrimmer: NSViewRepresentable {
    let request: ChapterTrim?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> TrimView {
        let view = TrimView()
        view.coordinator = context.coordinator
        return view
    }

    func updateNSView(_ view: TrimView, context: Context) {
        context.coordinator.request = request
    }

    final class TrimView: NSView {
        weak var coordinator: Coordinator?

        override func layout() {
            super.layout()
            coordinator?.apply(in: enclosingScrollView)
        }
    }

    final class Coordinator {
        var request: ChapterTrim?
        private var applied: UUID?

        func apply(in scroll: NSScrollView?) {
            guard let request, request.token != applied,
                  let scroll, let document = scroll.documentView else { return }
            applied = request.token
            let clip = scroll.contentView
            let furthest = max(0, document.frame.height - clip.bounds.height)
            let point = NSPoint(
                x: min(max(request.offset.x, 0), max(0, document.frame.width - clip.bounds.width)),
                y: min(max(request.offset.y, 0), furthest)
            )
            clip.scroll(to: point)
            scroll.reflectScrolledClipView(clip)
        }
    }
}
#else
struct ChapterTrimmer: UIViewRepresentable {
    let request: ChapterTrim?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> TrimView {
        let view = TrimView()
        view.coordinator = context.coordinator
        return view
    }

    func updateUIView(_ view: TrimView, context: Context) {
        context.coordinator.request = request
    }

    final class TrimView: UIView {
        weak var coordinator: Coordinator?

        override func layoutSubviews() {
            super.layoutSubviews()
            coordinator?.apply(in: enclosingScrollView)
        }

        private var enclosingScrollView: UIScrollView? {
            var view: UIView? = superview
            while let candidate = view {
                if let scroll = candidate as? UIScrollView {
                    return scroll
                }
                view = candidate.superview
            }
            return nil
        }
    }

    final class Coordinator {
        var request: ChapterTrim?
        private var applied: UUID?

        func apply(in scroll: UIScrollView?) {
            guard let request, request.token != applied, let scroll else { return }
            applied = request.token
            let furthest = max(0, scroll.contentSize.height - scroll.bounds.height)
            let point = CGPoint(
                x: min(max(request.offset.x, 0), max(0, scroll.contentSize.width - scroll.bounds.width)),
                y: min(max(request.offset.y, 0), furthest)
            )
            scroll.setContentOffset(point, animated: false)
        }
    }
}
#endif
