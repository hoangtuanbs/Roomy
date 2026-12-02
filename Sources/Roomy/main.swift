import AppKit

// The background check runs before any SwiftUI scene is created, so it never flashes a window or builds the app's
// models. Every other launch starts the app as usual.
if AppEnvironment.isBackgroundCheck {
    MainActor.assumeIsolated { BackgroundCheckMode.runAndExit() }
}
RoomyApp.main()
