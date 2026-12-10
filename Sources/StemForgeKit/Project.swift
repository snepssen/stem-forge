import Foundation
import SFCore

/// Where Stem Forge keeps things that are not part of a project.
public enum AppPaths {
    /// Model store: ~/Library/Application Support/Stem Forge/models on macOS,
    /// $XDG_DATA_HOME/stem-forge/models on Linux. STEMFORGE_MODELS overrides.
    public static var models: URL {
        if let o = ProcessInfo.processInfo.environment["STEMFORGE_MODELS"] { return URL(fileURLWithPath: o) }
        return support.appendingPathComponent("models", isDirectory: true)
    }

    /// The newer model list fetched by the update check, if any (D15). It
    /// sits beside the model store and goes with it.
    public static var modelListCache: URL {
        models.deletingLastPathComponent().appendingPathComponent("model-list.json")
    }

    /// Where the published model list lives (the project's GitHub Pages
    /// site publishes the worker's models.json there); the user can change
    /// it in Settings or turn the check off.
    public static let defaultUpdateURL = "https://snepssen.github.io/stem-forge/model-list.json"

    /// The worker's Python environment for an installed copy, built by the
    /// installer from the hashed lockfile (scripts/setup-worker.sh --into).
    /// It sits beside the models rather than inside the app, so updating
    /// the app keeps it, and the app bundle stays as it was signed.
    public static var workerEnv: URL { support.appendingPathComponent("worker-env", isDirectory: true) }

    static var support: URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stem Forge", isDirectory: true)
        #else
        let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share")
        let base = xdg.appendingPathComponent("stem-forge", isDirectory: true)
        #endif
        return base
    }

    public static var appVersion: String { "0.1.0" }
    public static var coreVersion: String { String(cString: sf_version()) }
}

/// How a project is separated. Everything here goes into the project file, so
/// a project can be re-rendered with the same settings.
public struct SeparationSettings: Codable, Sendable, Equatable {
    // Defaults chosen from scripts/bench-models.py on Suno material: MDX23C
    // separates vocals as well as BS-RoFormer at ~5× the speed, and the
    // 6-stem HT-Demucs beats the 4-stem one on every stem.
    public var vocalsModel: String = "mdx23c-instvoc-hq"
    public var instrumentsModel: String = "htdemucs-6s"
    public var device: String = "auto"          // auto | cpu | mps
    public var vocalsOverlap: Int = 2           // chunks overlap 1/2: half the work of the configs' 4
    public init() {}

    /// The fast preset: the 4-stem HT-Demucs for the instrument pass
    /// (≈1.3× faster than the 6-stem one, slightly worse separation).
    public static var fast: SeparationSettings {
        var s = SeparationSettings()
        s.instrumentsModel = "htdemucs"
        return s
    }
}

/// One stem of a project, as cleanup wrote it.
public struct ProjectStem: Codable, Sendable, Identifiable {
    public var group: String       // vocals | backing_vocals | drums | bass | melodic | residual
    public var label: String
    public var file: String        // relative to the project folder
    public var members: [String]
    public var sha256: String
    public var energyDBFS: Double?
    public var id: String { group }

    enum CodingKeys: String, CodingKey {
        case group, label, file, members, sha256
        case energyDBFS = "energy_dbfs"
    }
}

/// project.json: everything needed to reopen and re-render a session.
public struct ProjectFile: Codable, Sendable {
    public var format = "stem-forge-project"
    public var formatVersion = 1
    public var appVersion = AppPaths.appVersion
    public var created: String
    public var mode: String                // "separate" (A) | "stems" (B)
    public var input: String
    public var inputSHA256: String
    public var original: String?           // mode B only, when given
    public var reference: String           // what the null test compares against (path)
    public var settings: SeparationSettings
    public var sampleRate: Double
    public var frames: Int
    public var stems: [ProjectStem]
    public var log: [String]
    public var nullTest: NullResult?
    /// Phase 2: the analysis file and the key it was computed for.
    public var analysis: AnalysisRef?
    /// The worker's full answer (models, cache key, per-stem measurements,
    /// thresholds), kept verbatim so nothing it decided is lost.
    public var worker: JSONValue

    public static let fileName = "project.json"
}

/// A loaded project: its file, its folder, and a mixer holding its stems.
public final class Project: @unchecked Sendable {
    public let folder: URL
    public private(set) var file: ProjectFile
    public let mixer: Mixer

    public init(folder: URL) throws {
        self.folder = folder
        file = try JSONDecoder().decode(ProjectFile.self, from: Data(contentsOf: folder.appendingPathComponent(ProjectFile.fileName)))
        mixer = Mixer(sampleRate: file.sampleRate)
        for stem in file.stems {
            mixer.addStem(stem.label, try WAV.read(folder.appendingPathComponent(stem.file)))
        }
        mixer.reset()
    }

    /// Phase 1's acceptance test: every processor bypassed, every fader at
    /// 0 dB, the mix rendered through the DSP core must null against the
    /// original to within −90 dBFS.
    public func nullTest(threshold: Double = -90) throws -> NullResult {
        for i in 0..<mixer.stemCount { mixer.setParams(i, .defaults) }
        mixer.reset()
        let mix = mixer.renderOffline(frames: file.frames)
        let reference = try WAV.read(referenceURL)
        return NullTest.compare(mix, reference, thresholdDBFS: threshold)
    }

    public var referenceURL: URL {
        let r = file.reference
        return r.hasPrefix("/") ? URL(fileURLWithPath: r) : folder.appendingPathComponent(r)
    }

    func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(file).write(to: folder.appendingPathComponent(ProjectFile.fileName), options: .atomic)
    }

    func record(nullTest: NullResult) throws {
        file.nullTest = nullTest
        try save()
    }

    func record(analysis: AnalysisRef) throws {
        file.analysis = analysis
        try save()
    }
}

/// A JSON value that survives a Codable round trip unchanged.
public enum JSONValue: Codable, Sendable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(_ any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            // JSONSerialization hands booleans back as NSNumber on Darwin; their
            // Objective-C type is "c" there and on Linux alike.
            if String(cString: n.objCType) == "c" { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let b as Bool: self = .bool(b)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue($0) })
        case let d as [String: Any]: self = .object(d.mapValues { JSONValue($0) })
        default: self = .string(String(describing: any!))
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }
    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var number: Double? { if case .number(let n) = self { return n }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
}
