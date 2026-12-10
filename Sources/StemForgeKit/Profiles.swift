import Foundation

/// A loudness target as data (Phase 3): the built-in ones ship as JSON in
/// the app, and any `*.json` in the user's profiles folder adds to or
/// replaces them by id.
public struct LoudnessProfile: Codable, Sendable, Equatable, Identifiable {
    public var format = "stem-forge-profile"
    public var id: String
    public var name: String
    public var integratedLUFS: Double
    public var truePeakDBTP: Double
    /// The encodes the mix is checked against (ids the worker knows:
    /// aac_128, opus_160, mp3_320). Empty: a lossless target, no check.
    /// Missing in a file: AAC 128 and Opus 160.
    public var codecs: [String]?
    public var about: String

    enum CodingKeys: String, CodingKey {
        case format, id, name, integratedLUFS = "integrated_lufs", truePeakDBTP = "true_peak_dbtp", codecs, about
    }

    public init(id: String, name: String, integratedLUFS: Double, truePeakDBTP: Double, codecs: [String]? = nil, about: String) {
        self.id = id; self.name = name; self.integratedLUFS = integratedLUFS; self.truePeakDBTP = truePeakDBTP
        self.codecs = codecs; self.about = about
    }

    public var checkedCodecs: [String] { codecs ?? ["aac_128", "opus_160"] }

    public static let order = ["youtube", "streaming", "car", "club", "mp3_320", "audiophile", "custom"]

    /// ~/Library/Application Support/Stem Forge/profiles (macOS),
    /// $XDG_DATA_HOME/stem-forge/profiles (Linux).
    public static var userFolder: URL { AppPaths.support.appendingPathComponent("profiles", isDirectory: true) }

    public static func all() -> [LoudnessProfile] {
        var byID: [String: LoudnessProfile] = [:]
        for folder in [builtInFolder, userFolder].compactMap({ $0 }) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for f in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if let p = try? JSONDecoder().decode(LoudnessProfile.self, from: Data(contentsOf: f)), p.format == "stem-forge-profile" {
                    byID[p.id] = p
                }
            }
        }
        return byID.values.sorted {
            (order.firstIndex(of: $0.id) ?? 99, $0.name) < (order.firstIndex(of: $1.id) ?? 99, $1.name)
        }
    }

    /// The profiles shipped with Stem Forge.
    static var builtInFolder: URL? { BuiltIn.folder("Profiles") }

    public static func named(_ id: String) -> LoudnessProfile? { all().first { $0.id == id } }

    /// Saves a profile to the user's folder (for Custom).
    public func save() throws {
        try FileManager.default.createDirectory(at: Self.userFolder, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Self.userFolder.appendingPathComponent("\(id).json"), options: .atomic)
    }
}

/// Data shipped with Stem Forge (profiles, presets). Looked up by hand rather
/// than through Bundle.module, which stops the program when its bundle isn't
/// where the toolchain expects (a hand-assembled .app, the CLI inside it).
enum BuiltIn {
    static func folder(_ name: String) -> URL? {
        let fm = FileManager.default
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        var bases: [URL] = [Bundle.main.resourceURL, Bundle.main.bundleURL, exe, exe.appendingPathComponent("../Resources")].compactMap { $0 }
        bases = bases.map { $0.standardizedFileURL }
        for base in bases {
            for bundle in ["StemForge_StemForgeKit.bundle", "StemForge_StemForgeKit.resources"] {
                for sub in [name, "Contents/Resources/" + name] {
                    let u = base.appendingPathComponent(bundle).appendingPathComponent(sub)
                    if fm.fileExists(atPath: u.path) { return u }
                }
            }
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(name)
        return fm.fileExists(atPath: source.path) ? source : nil
    }
}
