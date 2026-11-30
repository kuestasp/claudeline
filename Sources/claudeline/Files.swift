import Foundation

// Opening files for editing and showing them in Finder: /agents, /claude, /memory, /reveal.

/// $VISUAL, then $EDITOR (attached to the terminal, waited for), then TextEdit. When none works the path is printed.
@discardableResult
func openInEditor(_ path: String) -> Bool {
    let env = ProcessInfo.processInfo.environment
    for name in ["VISUAL", "EDITOR"] {
        guard let editor = env[name], !editor.isEmpty else { continue }
        // Through the shell so an editor setting with arguments ("code -w") works; the path stays one argument.
        if runInteractive("/bin/sh", ["-c", "\(editor) \"$1\"", "sh", path]) == 0 { return true }
    }
    if runInteractive("/usr/bin/open", ["-e", "-W", path]) == 0 { return true }
    print(c("  edit: \(path)", "90"))
    return false
}

/// Shows a file or folder in Finder and returns at once; Finder is not waited for.
func revealInFinder(_ raw: String) {
    let expanded = (raw as NSString).expandingTildeInPath
    let path = expanded.hasPrefix("/") ? expanded
        : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
    guard FileManager.default.fileExists(atPath: path) else { print(c("  ✗ no such file: \(raw)", "31")); return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-R", path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    if (try? p.run()) == nil { print(c("  ✗ can't open Finder", "31")) }
}
