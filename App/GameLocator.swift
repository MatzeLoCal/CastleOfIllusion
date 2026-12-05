import AppKit

/// The user's original copy of the game: Feral's Mac App Store bundle. The port reads the original
/// binary and data from it in place; nothing of the original is copied into this project.
struct GameInstall {
    let appURL: URL
    let binaryURL: URL
    let dataPakURL: URL

}

enum GameLocator {
    /// UserDefaults key for the path of `Castle of Illusion.app`. A launch argument
    /// `-GameAppPath <path>` overrides it for one run (the Xcode scheme passes one).
    static let defaultsKey = "GameAppPath"

    struct LocateError: Error, CustomStringConvertible {
        let description: String
    }

    /// Checks that `appURL` is the original game bundle: its executable is a 32-bit Intel Mach-O
    /// and its data.pak is present.
    static func validate(appURL: URL) throws -> GameInstall {
        let contents = appURL.appending(path: "Contents")
        let infoURL = contents.appending(path: "Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL),
              let executable = info["CFBundleExecutable"] as? String else {
            throw LocateError(description: "\(appURL.path) is not an app bundle (no readable Contents/Info.plist)")
        }
        let identifier = info["CFBundleIdentifier"] as? String ?? "?"
        guard identifier == "com.feralinteractive.castleofillusion" else {
            throw LocateError(description: "\(appURL.lastPathComponent) is not Feral's Castle of Illusion (bundle id \(identifier))")
        }
        let binaryURL = contents.appending(path: "MacOS").appending(path: executable)
        guard let handle = try? FileHandle(forReadingFrom: binaryURL),
              let header = try? handle.read(upToCount: 8), header.count == 8 else {
            throw LocateError(description: "cannot read the game binary at \(binaryURL.path)")
        }
        try? handle.close()
        let bytes = [UInt8](header)
        guard bytes[0 ..< 4] == [0xCE, 0xFA, 0xED, 0xFE], bytes[4] == 7 else {
            throw LocateError(description: "the game binary is not the original 32-bit Intel build")
        }
        let pak = contents.appending(path: "Resources/Data/data.pak")
        guard FileManager.default.fileExists(atPath: pak.path) else {
            throw LocateError(description: "data.pak is missing at \(pak.path)")
        }
        return GameInstall(appURL: appURL, binaryURL: binaryURL, dataPakURL: pak)
    }

    /// The configured install, if a path is set (launch argument or saved default).
    static func configured() throws -> GameInstall? {
        guard let path = UserDefaults.standard.string(forKey: defaultsKey), !path.isEmpty else { return nil }
        return try validate(appURL: URL(filePath: (path as NSString).expandingTildeInPath))
    }

    static func remember(_ install: GameInstall) {
        UserDefaults.standard.set(install.appURL.path, forKey: defaultsKey)
    }

    /// Asks the user to pick the original app. Returns nil when they cancel.
    @MainActor
    static func chooseWithPanel() -> GameInstall? {
        while true {
            let panel = NSOpenPanel()
            panel.title = "Locate Castle of Illusion"
            panel.message = "Choose your original “Castle of Illusion.app” (Feral, Mac App Store). Its data is read in place."
            panel.prompt = "Choose"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.treatsFilePackagesAsDirectories = false
            panel.allowedContentTypes = [.application]
            guard panel.runModal() == .OK, let url = panel.url else { return nil }
            do {
                let install = try validate(appURL: url)
                remember(install)
                return install
            } catch {
                let alert = NSAlert()
                alert.messageText = "That is not the original game"
                alert.informativeText = "\(error)"
                alert.runModal()
            }
        }
    }
}
