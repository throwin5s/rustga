# rustga for Apple platforms

SwiftUI host for the shared Rust core. The core is built as a static library and
called through the small C ABI in [`../ffi`](../ffi).

The SwiftUI host supports macOS 26 and iOS 26. The development build has been
installed and launched on a physical iPhone; full device testing is still pending.

## Build and run

```sh
./apple/run-macos.sh
```

The script builds the Rust core and the SwiftUI app, wraps it in a signed
`apple/.build/Rustga.app`, registers it with LaunchServices, and runs it. Run the
app in its bundle rather than as a bare `.build/debug/Rustga`: the bundle is what
lets macOS deliver the `rustga-tracking:` callback used by MangaBaka sign-in, and
the same bundle identifier keeps the Keychain account stable. The package links
`../target/debug/librustga_core.a`, so the core builds first.

## iPhone and simulator

Install Xcode and the Rust targets once:

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
open apple/Rustga.xcodeproj
```

To build, install and launch on a paired iPhone over Wi-Fi in one step, run this
from the repository root:

```sh
./make-ios-device.sh
```

It picks the first paired phone on the local network, signs with the team of the
provisioning profile that already covers `com.example.rustga`, then installs and
launches the app. Pass a device UDID as an argument to choose the phone.

In Xcode, select the Rustga scheme and an iOS simulator or a connected iPhone. The Xcode
build phase builds the matching Rust static library automatically. For a phone,
select your own signing team and a unique bundle identifier in Signing &
Capabilities, then build and run. The included `com.example.rustga` identifier
is a placeholder. The simulator target currently requires an Apple silicon Mac.

The iOS host is experimental: test browsing, downloads, offline reading, and
battery use on the device before relying on it. Some source-specific challenge
handling is macOS-only and may not work on iOS.
