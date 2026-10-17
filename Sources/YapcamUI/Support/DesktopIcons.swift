import AppKit

/// One-time recovery for Yapcam versions that changed Finder's `CreateDesktop`
/// preference. Current recordings hide icons only in their ScreenCaptureKit
/// content filter and never write Finder preferences or restart Finder.
@MainActor enum DesktopIcons {
    private static var marker: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Yapcam/desktop-icons-hidden")
    }

    static func restoreLegacyStateIfNeeded() {
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        run("/usr/bin/defaults", ["write", "com.apple.finder", "CreateDesktop", "-bool", "true"])
        run("/usr/bin/killall", ["Finder"])
        try? FileManager.default.removeItem(at: marker)
    }

    private static func run(_ path: String, _ args: [String]) {
        let p = Process(); p.executableURL = URL(filePath: path); p.arguments = args
        try? p.run(); p.waitUntilExit()
    }
}
