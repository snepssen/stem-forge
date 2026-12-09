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
    public var about: String

    enum CodingKeys: String, CodingKey {
        case format, id, name, integratedLUFS = "integrated_lufs", truePeakDBTP = "true_peak_dbtp", about
    }

    public init(id: String, name: String, integratedLUFS: Double, truePeakDBTP: Double, about: String) {
        self.id = id; self.name = name; self.integratedLUFS = integratedLUFS; self.truePeakDBTP = truePeakDBTP; self.about = about
    }

    public static let order = ["youtube", "streaming", "car", "custom"]

    /// ~/Library/Application Support/Stem Forge/profiles (macOS),
    /// $XDG_DATA_HOME/stem-forge/profiles (Linux).
    public static var userFolder: URL { AppPaths.support.appendingPathComponent("profiles", isDirectory: true) }

    public static func all() -> [LoudnessProfile] {
        var byID: [String: LoudnessProfile] = [:]
        for folder in [Bundle.module.url(forResource: "Profiles", withExtension: nil), userFolder].compactMap({ $0 }) {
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

    public static func named(_ id: String) -> LoudnessProfile? { all().first { $0.id == id } }

    /// Saves a profile to the user's folder (for Custom).
    public func save() throws {
        try FileManager.default.createDirectory(at: Self.userFolder, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Self.userFolder.appendingPathComponent("\(id).json"), options: .atomic)
    }
}
