import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A page drawn by the platform's own scroll view, which does the zooming.
///
/// A double tap zooms around the spot that was tapped, the system animates the
/// zoom at the display's refresh rate, and a drag pans the zoomed page. At fit
/// the page fills its row like any other and leaves the reader to scroll the
/// chapter, so nothing follows the finger sideways.
#if os(iOS)
struct ZoomingPage: UIViewRepresentable {
    let image: CGImage
    /// Whether the page is zoomed, so the reader can hold its scrolling still
    /// while a drag pans the page.
    let zoomed: (Bool) -> Void
    /// Called when the page's zoom begins, so the tap does not open the bar.
    let doubleTapped: () -> Void

    func makeUIView(context: Context) -> PageScrollView {
        let scroll = PageScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 3
        scroll.bouncesZoom = false
        scroll.bounces = false
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.isScrollEnabled = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .clear

        let page = UIImageView(image: UIImage(cgImage: image))
        page.contentMode = .scaleAspectFill
        page.clipsToBounds = true
        page.isUserInteractionEnabled = true
        scroll.addSubview(page)
        context.coordinator.page = page
        context.coordinator.scroll = scroll
        scroll.onLayout = { [weak coordinator = context.coordinator] width in
            coordinator?.fit(width: width)
        }

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.doubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delaysTouchesEnded = false
        page.addGestureRecognizer(doubleTap)
        context.coordinator.doubleTapped = doubleTapped
        return scroll
    }

    func updateUIView(_ scroll: PageScrollView, context: Context) {
        context.coordinator.image = image
        context.coordinator.fit(width: scroll.bounds.width)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomed: zoomed, doubleTapped: doubleTapped)
    }

    /// A scroll view that says how wide it is when it is laid out, so the page
    /// is fitted to the reader as soon as there is a width to fit it to.
    final class PageScrollView: UIScrollView {
        var onLayout: ((CGFloat) -> Void)?

        override func layoutSubviews() {
            super.layoutSubviews()
            onLayout?(bounds.width)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let zoomed: (Bool) -> Void
        var doubleTapped: () -> Void
        var image: CGImage?
        weak var page: UIImageView?
        weak var scroll: UIScrollView?

        init(zoomed: @escaping (Bool) -> Void, doubleTapped: @escaping () -> Void) {
            self.zoomed = zoomed
            self.doubleTapped = doubleTapped
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            page
        }

        /// The page is as wide as the reader and as tall as its artwork, so the
        /// chapter scrolls through it like any other page.
        func fit(width: CGFloat) {
            guard let image, width > 0, image.width > 0, let page, let scroll else { return }
            let height = width * CGFloat(image.height) / CGFloat(image.width)
            let size = CGSize(width: width, height: height)
            if page.frame.size != size {
                page.frame = CGRect(origin: .zero, size: size)
                scroll.contentSize = size
            }
            centre()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            let zooming = scrollView.zoomScale > 1.01
            scrollView.isScrollEnabled = zooming
            zoomed(zooming)
            centre()
        }

        /// A zoomed page is centred, so both of its edges can be reached by
        /// panning instead of one of them sitting out of reach.
        private func centre() {
            guard let scroll, let page else { return }
            let x = max(0, (scroll.bounds.width - page.frame.width) / 2)
            let y = max(0, (scroll.bounds.height - page.frame.height) / 2)
            let inset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
            if scroll.contentInset != inset { scroll.contentInset = inset }
        }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            doubleTapped()
            guard let scroll, let page else { return }
            guard scroll.zoomScale <= 1.01 else {
                scroll.setZoomScale(1, animated: true)
                return
            }
            let point = gesture.location(in: page)
            let size = CGSize(width: scroll.bounds.width / 2, height: scroll.bounds.height / 2)
            let rect = CGRect(
                x: point.x - size.width / 2,
                y: point.y - size.height / 2,
                width: size.width,
                height: size.height
            )
            scroll.zoom(to: rect, animated: true)
        }
    }
}
#else
struct ZoomingPage: NSViewRepresentable {
    let image: CGImage
    /// Whether the page is zoomed, so the reader can hold its scrolling still
    /// while a drag pans the page.
    let zoomed: (Bool) -> Void
    /// Called when the page's zoom begins, so the tap does not open the bar.
    let doubleTapped: () -> Void

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 3

        let page = NSImageView()
        page.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        page.imageScaling = .scaleProportionallyUpOrDown
        page.wantsLayer = true
        scroll.documentView = page
        context.coordinator.page = page
        context.coordinator.scroll = scroll

        let doubleClick = NSClickGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.doubleClick(_:))
        )
        doubleClick.numberOfClicksRequired = 2
        page.addGestureRecognizer(doubleClick)
        context.coordinator.doubleTapped = doubleTapped
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.image = image
        context.coordinator.fit()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(zoomed: zoomed, doubleTapped: doubleTapped)
    }

    final class Coordinator: NSObject {
        let zoomed: (Bool) -> Void
        var doubleTapped: () -> Void
        var image: CGImage?
        weak var page: NSImageView?
        weak var scroll: NSScrollView?

        init(zoomed: @escaping (Bool) -> Void, doubleTapped: @escaping () -> Void) {
            self.zoomed = zoomed
            self.doubleTapped = doubleTapped
        }

        /// The page is as wide as the reader and as tall as its artwork.
        func fit() {
            guard let image, let scroll, let page, image.width > 0 else { return }
            let width = scroll.contentSize.width
            guard width > 0 else { return }
            let height = width * CGFloat(image.height) / CGFloat(image.width)
            page.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }

        @objc func doubleClick(_ gesture: NSClickGestureRecognizer) {
            doubleTapped()
            guard let scroll, let page else { return }
            if scroll.magnification > 1.01 {
                scroll.animator().setMagnification(1, centeredAt: NSPoint(x: page.bounds.midX, y: page.bounds.midY))
                zoomed(false)
                return
            }
            let point = gesture.location(in: page)
            scroll.animator().setMagnification(2, centeredAt: point)
            zoomed(true)
        }
    }
}
#endif
