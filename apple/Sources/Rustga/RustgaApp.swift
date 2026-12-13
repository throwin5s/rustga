#if os(macOS)
import AppKit
#endif
import SwiftUI

@main
struct RustgaApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif

    var body: some Scene {
        WindowGroup("rustga") {
            ContentView()
                .tint(.pink)
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        #endif
    }
}

#if os(macOS)
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // A diagnostic launch runs one preview and writes its report, so an
        // import can be checked without the UI. A preview writes nothing.
        if let reportPath = ProcessInfo.processInfo.environment["RUSTGA_BAKA_PREVIEW_REPORT"] {
            MainActor.assumeIsolated { BakaDiagnostic.start(reportPath: reportPath) }
        }
        // A bare executable has no app bundle, so AppKit defaults it to
        // `.prohibited` and its windows cannot be focused or brought forward.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // AppKit restores the saved frame while the window is built, so the
        // check waits for the first pass of the run loop.
        DispatchQueue.main.async { WindowPlacement.revealWindows() }
        // Plugging a display back in can leave the window where the other one
        // was; re-check whenever the arrangement changes.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in WindowPlacement.revealWindows() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The store writes 600 ms after the last page turn; quitting sooner
        // would drop that page.
        LibraryStore.shared.flush()
    }
}

/// Keeps the window on a screen that is actually there. AppKit saves a window
/// frame together with the displays it was on: unplugging that display, or
/// turning it off, restores the window outside every visible desktop, so the app
/// runs with nothing on screen.
enum WindowPlacement {
    static func revealWindows() {
        let screens = NSScreen.screens
        guard let target = NSScreen.main ?? screens.first else { return }
        let visible = target.visibleFrame
        for window in NSApp.windows where window.canBecomeMain && !window.isSheet {
            let frame = window.frame
            // A sliver of title bar is worse than nothing: the traffic lights
            // have to be reachable.
            let onScreen = screens.contains { screen in
                let overlap = screen.visibleFrame.intersection(frame)
                return overlap.width >= 160 && overlap.height >= 120
            }
            guard !onScreen else { continue }
            let size = CGSize(
                width: min(frame.width, visible.width),
                height: min(frame.height, visible.height)
            )
            window.setFrame(
                NSRect(
                    x: visible.midX - size.width / 2,
                    y: visible.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                ),
                display: true
            )
        }
    }
}
#endif
