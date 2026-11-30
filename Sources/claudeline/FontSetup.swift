import Foundation

// Makes sure the MesloLGS Nerd Font is installed and used by Terminal.app, so the prompt icons
// and the intro render without any manual setup — also for people who installed claudeline
// before the installer did this. Runs at most once per claudeline version (marker file).

enum FontSetup {
    static let version = "meslo-3.5.1"
    static let styles = ["Regular", "Bold", "Italic", "BoldItalic"]
    static let base = "https://raw.githubusercontent.com/ryanoasis/nerd-fonts/v3.5.1/patched-fonts/Meslo/S"
    static let userFonts = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Fonts")
    static let marker = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claudeline/font-setup")
    /// Touched when the download fails, so an offline machine retries once a day instead of on every start.
    static let failedMarker = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/claudeline/font-setup-failed")

    static var recentlyFailed: Bool {
        guard let modified = (try? FileManager.default.attributesOfItem(atPath: failedMarker.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(modified) < 86_400
    }
    static var installed: Bool {
        ["Library/Fonts", "/Library/Fonts"].contains { dir in
            let root = dir.hasPrefix("/") ? URL(fileURLWithPath: dir) : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(dir)
            return FileManager.default.fileExists(atPath: root.appendingPathComponent("MesloLGSNerdFont-Regular.ttf").path)
        }
    }

    /// Installs the font if missing and switches Terminal.app to it. Silent unless it changes something.
    static func ensure() {
        if (try? String(contentsOf: marker, encoding: .utf8)) == version, installed { return }
        if !installed, recentlyFailed { return }
        var changed: [String] = []
        if !installed {
            print(c("  setting up the icon font (one time)…", "90"))
            try? FileManager.default.createDirectory(at: userFonts, withIntermediateDirectories: true)
            for style in styles {
                let file = "MesloLGSNerdFont-\(style).ttf"
                if runQuiet("/usr/bin/curl", ["-fsSL", "--connect-timeout", "5", "--max-time", "60", "\(base)/\(file)", "-o", userFonts.appendingPathComponent(file).path]) != 0 {
                    try? FileManager.default.removeItem(at: userFonts.appendingPathComponent(file))
                    break   // no network (or blocked): don't wait through the remaining styles
                }
            }
            if installed {
                changed.append("installed MesloLGS Nerd Font")
                try? FileManager.default.removeItem(at: failedMarker)
            } else {
                try? FileManager.default.createDirectory(at: failedMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data().write(to: failedMarker)
            }
        }
        if installed, ProcessInfo.processInfo.environment["TERM_PROGRAM"] == "Apple_Terminal" {
            let script = ["tell application \"Terminal\"", "repeat with s in settings sets",
                          "set font name of s to \"MesloLGSNF-Regular\"", "end repeat", "end tell"]
            if runQuiet("/usr/bin/osascript", script.flatMap { ["-e", $0] }) == 0 {
                changed.append("set it as the Terminal.app font")
            }
        }
        if installed {
            try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? version.write(to: marker, atomically: true, encoding: .utf8)
        }
        if !changed.isEmpty {
            print(c("  ✓ \(changed.joined(separator: " and ")) — open a new window if icons still show as boxes", "90"))
        }
    }
}
