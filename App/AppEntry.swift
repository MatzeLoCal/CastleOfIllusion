import AppKit

@main
enum AppEntry {
    nonisolated(unsafe) private static var gameActivity: NSObjectProtocol?

    static func main() {
        // Line-buffered even when redirected to a file, so a harness sees each line as it happens.
        setvbuf(stdout, nil, _IOLBF, 0)
        // A game: no App Nap (it would throttle a hidden or occluded window) and no display sleep.
        gameActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
                                                             reason: "Castle of Illusion is running")
        if CommandLine.arguments.contains("--boot") {
            exit(HeadlessBoot.run())
        }
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            withExtendedLifetime(delegate) { app.run() }
        }
    }
}
