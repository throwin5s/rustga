import SwiftUI

/// A page that zooms about the spot it is tapped on.
///
/// The page is scaled about that spot itself and moved by an offset that keeps
/// the spot under the finger, so the artwork grows where it was touched. A scale
/// and an offset are both animatable, which is what makes the zoom ease into
/// place rather than jump. A page that is not zoomed is drawn exactly as before.
struct ZoomingPage: View {
    let image: CGImage
    /// Whether the page is zoomed, so the reader can hold its scrolling still
    /// while a drag pans the page.
    let zoomed: (Bool) -> Void
    /// Called when the page's zoom begins, so the tap that began it does not
    /// open the chapter bar as well.
    let doubleTapped: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 1 fits the page to its row; a double tap zooms into the spot tapped.
    @State private var scale: CGFloat = 1
    /// The spot inside the page that the scale is anchored at.
    @State private var anchor = UnitPoint.center
    /// How far a zoomed page is moved to reach its edges.
    @State private var pan: CGSize = .zero
    /// The offset a drag started from.
    @State private var panStart: CGSize = .zero
    /// The size the page is drawn at, which limits how far it can be moved.
    @State private var drawn: CGSize = .zero

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            // A page is drawn no wider than its own pixel width, in points:
            // the size a browser gives the same file. The window is wider than
            // the artwork on a desktop, and filling it blew a webtoon strip up
            // until its line work went soft and the panel felt zoomed in.
            .frame(maxWidth: CGFloat(image.width))
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { _, size in
                drawn = size
            }
            .scaleEffect(scale, anchor: anchor)
            .offset(pan)
            // Only a zoomed page is wider or taller than its row, so only it
            // pays for an offscreen clip; a page that fits is drawn as always.
            .clipped(when: scale > 1)
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { value in
                    doubleTapped()
                    zoom(at: value.location)
                }
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        guard scale > 1 else { return }
                        pan = limited(CGSize(width: panStart.width + value.translation.width,
                                            height: panStart.height + value.translation.height))
                    }
                    .onEnded { _ in panStart = pan },
                // A page that is not zoomed has nothing to drag, so the
                // chapter keeps the gesture to itself.
                including: scale > 1 ? .all : .none
            )
    }

    /// A double tap zooms into the spot that was tapped and another one fits
    /// the page again.
    private func zoom(at point: CGPoint) {
        let next: CGFloat = scale > 1 ? 1 : 2
        let origin = drawn.width > 0 && drawn.height > 0
            ? UnitPoint(x: min(max(point.x / drawn.width, 0), 1),
                        y: min(max(point.y / drawn.height, 0), 1))
            : .center
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
            scale = next
            anchor = next == 1 ? .center : origin
            pan = .zero
        }
        panStart = .zero
        zoomed(next > 1)
    }

    /// A zoomed page moves only as far as its own edges, so it cannot be
    /// dragged off its row and leave an empty half behind. The page is scaled
    /// about the spot tapped, so its edges reach the row's on each side by the
    /// room that spot left them, not evenly by half.
    private func limited(_ offset: CGSize) -> CGSize {
        let grow = max(0, scale - 1)
        let right = anchor.x * grow * drawn.width
        let left = (1 - anchor.x) * grow * drawn.width
        let down = anchor.y * grow * drawn.height
        let up = (1 - anchor.y) * grow * drawn.height
        return CGSize(width: min(max(offset.width, -left), right),
                      height: min(max(offset.height, -up), down))
    }
}

private extension View {
    /// Clips a view only when it overflows its own frame, so the usual page
    /// never pays for an offscreen pass.
    @ViewBuilder
    func clipped(when clipping: Bool) -> some View {
        if clipping {
            clipped()
        } else {
            self
        }
    }
}
