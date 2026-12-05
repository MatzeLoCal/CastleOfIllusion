import Foundation

/// `--boot`: starts the original game headlessly — static initializers, then WinMain on a guest
/// thread — and reports how far it got. `--boot-seconds N` sets how long to wait (default 30).
///
///     CastleOfIllusion --boot -GameAppPath "<root>/OriginalAssets/Castle of Illusion.app"
enum HeadlessBoot {
    static func run() -> Int32 {
        let arguments = CommandLine.arguments
        let seconds = arguments.firstIndex(of: "--boot-seconds").flatMap { $0 + 1 < arguments.count ? Double(arguments[$0 + 1]) : nil } ?? 30
        do {
            guard let install = try GameLocator.configured() else {
                print("boot: no game configured: pass -\(GameLocator.defaultsKey) <path to Castle of Illusion.app>")
                return 1
            }
            let started = Date()
            let runtime = try GuestRuntime(install: install)
            print(String(format: "boot: runtime ready in %.0f ms (%d data imports)", Date().timeIntervalSince(started) * 1000, runtime.dataImports.count))
            let done = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var result: UInt32 = 0
            _ = GuestRuntime.runOnGuestThread(name: "WinMain") { cpu in
                _ = coi_register_current_thread(cpu, "WinMain")
                runtime.runStaticInitializers(cpu)
                result = runtime.runWinMain(cpu)
                done.signal()
            }
            if done.wait(timeout: .now() + seconds) == .timedOut {
                print(String(format: "boot: still running after %.0f s (no crash)", seconds))
                return 2
            }
            print("boot: WinMain returned \(result)")
            return 0
        } catch {
            print("boot: \(error)")
            return 1
        }
    }
}
