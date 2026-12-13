import SwiftUI

/// One spacing and surface vocabulary for every screen, so the Mac and the
/// phone read as the same app rather than two builds of one.
enum Layout {
    /// The edge text, rows and controls sit on.
    static let edge: CGFloat = 20
    /// The horizontal inset for cover grids and shelves.
    static let cards: CGFloat = 16
    /// The radius shared by cards, rows and sheets.
    static let radius: CGFloat = 14
    /// The padding inside a card, one step in from its edge.
    static let cardPadding: CGFloat = 14
    /// The height of the floating switch row at the top of the Mac window:
    /// the clear space above it plus the switch itself.
    static let header: CGFloat = 54
    /// How far a phone tab's content starts below the safe area, so switching
    /// tabs does not move the first row up or down.
    static let tabTop: CGFloat = 16
    /// How far the phone's Browse tab starts below the safe area. Its search
    /// bar floats over the grid, so the grid clears the bar's 44 points before
    /// the step every other tab takes.
    static var searchTop: CGFloat { tabTop + 44 }
    /// How much room the floating phone tab bar needs at the end of a scroll,
    /// so the last row can be read instead of sitting behind it.
    static let tabBottom: CGFloat = 72
    /// How far the Mac's scrolling content starts below the floating header:
    /// the header, then the same step of clearance the phone uses.
    static let chrome: CGFloat = header + tabTop
    /// The gap between a group's title and the controls it holds.
    static let group: CGFloat = 10
    /// The clearance above content that does not scroll, so its first line
    /// sits where a scrolling tab's does.
    static var contentTop: CGFloat {
        #if os(macOS)
        chrome
        #else
        tabTop
        #endif
    }
}

extension View {
    /// A menu with no chrome of its own, so a label of text and a chevron
    /// sits flat inside whatever contains it. The Mac's default menu style
    /// draws a button bezel that the phone's does not, so only the Mac
    /// needs the borderless style to look the same on both.
    @ViewBuilder
    func flatMenu() -> some View {
        #if os(macOS)
        self.menuStyle(.borderlessButton)
        #else
        self
        #endif
    }

    /// The icon and the words on the Mac; only the icon on the phone, where
    /// the library's header row shares its width with two other controls.
    @ViewBuilder
    func iconOnlyOnPhone() -> some View {
        #if os(iOS)
        labelStyle(.iconOnly)
        #else
        self
        #endif
    }

    /// The filled card surface used by rows, shelves and settings groups.
    func cardSurface() -> some View {
        background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: Layout.radius, style: .continuous))
    }

    /// The insets every tab's scrolling content sits in: below the Mac's
    /// floating switch, and one shared step below the safe area with room for
    /// the floating bar at the end on the phone.
    @ViewBuilder
    func tabContentInsets() -> some View {
        #if os(macOS)
        contentMargins(.top, Layout.chrome, for: .scrollContent)
        #else
        contentMargins(.top, Layout.tabTop, for: .scrollContent)
            .contentMargins(.bottom, Layout.tabBottom, for: .scrollContent)
        #endif
    }
}

/// A titled group of controls, so Settings has the same card rhythm on both
/// platforms instead of loose switches above bare captions.
struct SettingsGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Layout.group) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: Layout.group) {
                content
            }
            .padding(Layout.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        }
    }
}
