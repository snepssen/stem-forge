import Foundation

/// A preset (Phase 4) as JSON: for a stem (its processing, one variant per
/// kind of stem) or for the master (its chain plus a loudness profile). The
/// built-in ones ship with Stem Forge; saved ones go to the user's folder,
/// and a file there with a built-in id replaces it.
public struct MixPreset: Codable, Sendable, Identifiable, Equatable {
    public var format = "stem-forge-preset"
    public var scope: String                 // stem | master | tone
    public var id: String
    public var name: String
    public var about: String?
    /// stem: settings by kind (bass, drums, vocals, other), or "any".
    public var kinds: [String: MixSettings.StemSettings]?
    /// master: the chain; the glue's threshold is kept from the song (it
    /// depends on how loud the song is), the drive is set by the target.
    public var master: MixSettings.MasterSettings?
    /// master: a loudness profile id.
    public var profile: String?
    public var tone: WholeMixTone?

    public var isBuiltIn: Bool { Self.builtInIDs(scope).contains(id) && !FileManager.default.fileExists(atPath: Self.userFile(scope, id).path) }

    enum CodingKeys: String, CodingKey { case format, scope, id, name, about, kinds, master, profile, tone }

    public init(scope: String, id: String, name: String, about: String? = nil, kinds: [String: MixSettings.StemSettings]? = nil,
                master: MixSettings.MasterSettings? = nil, profile: String? = nil, tone: WholeMixTone? = nil) {
        self.scope = scope; self.id = id; self.name = name; self.about = about
        self.kinds = kinds; self.master = master; self.profile = profile; self.tone = tone
    }

    /// Which variant of a stem preset a stem group takes.
    public static func kind(of group: String) -> String {
        switch group {
        case "bass": return "bass"
        case "drums": return "drums"
        case "vocals", "backing_vocals": return "vocals"
        default: return "other"
        }
    }

    public func stemSettings(for group: String) -> MixSettings.StemSettings? {
        kinds?[Self.kind(of: group)] ?? kinds?["any"]
    }

    public static let order = ["car", "small_speaker", "youtube", "hifi", "club"]
    static let toneOrder = ["flat", "warm-smooth", "clarity", "live", "vocal", "bass-boosted", "cinematic"]

    public static func userFolder(_ scope: String) -> URL {
        AppPaths.support.appendingPathComponent("presets", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
    }

    static func userFile(_ scope: String, _ id: String) -> URL { userFolder(scope).appendingPathComponent("\(id).json") }

    static func builtInIDs(_ scope: String) -> Set<String> {
        guard let f = BuiltIn.folder("Presets")?.appendingPathComponent(scope) else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: f, includingPropertiesForKeys: nil)) ?? []
        return Set(files.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
    }

    /// Built-in first in their order, then the user's by name.
    public static func all(_ scope: String) -> [MixPreset] {
        var byID: [String: MixPreset] = [:]
        for folder in [BuiltIn.folder("Presets")?.appendingPathComponent(scope), userFolder(scope)].compactMap({ $0 }) {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for f in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if let p = try? JSONDecoder().decode(MixPreset.self, from: Data(contentsOf: f)),
                   p.format == "stem-forge-preset", p.scope == scope {
                    byID[p.id] = p
                }
            }
        }
        let order = scope == "tone" ? toneOrder : Self.order
        return byID.values.sorted {
            (order.firstIndex(of: $0.id) ?? 99, $0.name) < (order.firstIndex(of: $1.id) ?? 99, $1.name)
        }
    }

    /// A new user preset's id from its name ("My Vocal" → "my-vocal").
    public static func makeID(_ name: String) -> String {
        let s = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let id = s.split(separator: "-").joined(separator: "-")
        return id.isEmpty ? "preset" : id
    }

    public func save() throws {
        let folder = Self.userFolder(scope)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Self.userFile(scope, id), options: .atomic)
    }

    /// Removes the user's file (a built-in one comes back, if it was replaced).
    public func deleteUserFile() throws {
        let u = Self.userFile(scope, id)
        if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
    }

    /// The stem's processing replaced by this preset's; the fader, pan and
    /// mute stay, since they belong to the balance, not the sound.
    public func applied(to s: MixSettings.StemSettings, group: String) -> MixSettings.StemSettings? {
        guard var n = stemSettings(for: group) else { return nil }
        n.gainDB = s.gainDB; n.pan = s.pan; n.mute = s.mute
        return n
    }

    /// The master's chain replaced, keeping the song's glue threshold and drive.
    public func applied(to m: MixSettings.MasterSettings) -> MixSettings.MasterSettings? {
        guard var n = master else { return nil }
        if let t = m.compressor?.thresholdDB { n.compressor?.thresholdDB = t }
        n.driveDB = m.driveDB
        return n
    }

    /// A user preset from a stem's current settings, for any stem.
    public static func fromStem(_ s: MixSettings.StemSettings, name: String) -> MixPreset {
        var t = s
        t.gainDB = 0; t.pan = 0; t.mute = false
        return MixPreset(scope: "stem", id: makeID(name), name: name, kinds: ["any": t])
    }

    public static func fromMaster(_ m: MixSettings.MasterSettings, profile: String, name: String) -> MixPreset {
        MixPreset(scope: "master", id: makeID(name), name: name, master: m, profile: profile)
    }
}
