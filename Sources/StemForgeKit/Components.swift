import Foundation

/// ffmpeg is never shipped or linked. Stem Forge only runs a copy the user
/// already has, as a separate program, and reports how that copy was built,
/// because its licence depends on the build: LGPL by default, GPL with
/// `--enable-gpl`, and not redistributable at all with `--enable-nonfree`.
public struct FFmpegInfo: Equatable, Sendable {
    public var path: String
    public var version: String
    public var gpl: Bool
    public var version3: Bool
    public var nonfree: Bool

    public var license: String {
        if nonfree { return "Non-free build" }
        switch (gpl, version3) {
        case (true, true): return "GPL-3.0-or-later"
        case (true, false): return "GPL-2.0-or-later"
        case (false, true): return "LGPL-3.0-or-later"
        case (false, false): return "LGPL-2.1-or-later"
        }
    }

    /// Plain-language explanation of what this build's licence means here.
    public var licenseNote: String {
        if nonfree {
            return "This copy was built with --enable-nonfree: it includes parts that may not be redistributed. Running it on your own machine is your call; Stem Forge never ships it."
        }
        let kind = gpl ? "GPL" : "LGPL"
        let why = gpl ? "built with --enable-gpl, so it includes GPL parts such as x264" : "built without GPL parts"
        return "This copy is \(kind) (\(why)). Stem Forge runs it as a separate program and never ships or links it, so Stem Forge itself stays MIT."
    }

    /// Where a user's ffmpeg usually lives, then $PATH. Inside GNOME's
    /// Flatpak runtime (the Linux launcher's fallback) /usr and /app are the
    /// runtime's, not the user's, so only $PATH counts there: the launcher
    /// puts a shim first that runs the host's ffmpeg.
    public static func candidates() -> [String] {
        let flatpak = FileManager.default.fileExists(atPath: "/.flatpak-info")
        var dirs = flatpak ? [] : ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin", "/snap/bin"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
                .filter { !flatpak || !($0.hasPrefix("/usr/") || $0.hasPrefix("/app/") || $0 == "/bin" || $0 == "/sbin") }
        }
        var seen = Set<String>()
        return dirs.map { ($0 as NSString).appendingPathComponent("ffmpeg") }
            .filter { seen.insert($0).inserted && FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs `ffmpeg -version` (no network, nothing written) and parses it.
    public static func probe(_ path: String) -> FFmpegInfo? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["-hide_banner", "-version"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return parse(text, path: path)
    }

    public static func parse(_ text: String, path: String) -> FFmpegInfo? {
        let lines = text.split(separator: "\n").map(String.init)
        guard let first = lines.first, first.hasPrefix("ffmpeg version ") else { return nil }
        let version = first.dropFirst("ffmpeg version ".count).split(separator: " ").first.map(String.init) ?? "?"
        let config = lines.first { $0.hasPrefix("configuration:") } ?? ""
        let flags = Set(config.split(separator: " ").map(String.init))
        return FFmpegInfo(path: path, version: version, gpl: flags.contains("--enable-gpl"),
                          version3: flags.contains("--enable-version3"), nonfree: flags.contains("--enable-nonfree"))
    }

    /// The chosen path if it works, else the first copy found.
    public static func find(preferred: String? = nil) -> FFmpegInfo? {
        if let p = preferred, !p.isEmpty, let info = probe(p) { return info }
        for c in candidates() { if let info = probe(c) { return info } }
        return nil
    }
}
