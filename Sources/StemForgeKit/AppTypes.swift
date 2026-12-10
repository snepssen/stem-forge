import Foundation

// The app's state types, shared by the Mac and GTK windows: what the worker
// reports about models and the runtime, and the states the window shows.
// Nothing here knows about a toolkit.

/// One separation model as the worker reports it.
public struct ModelInfo: Identifiable, Hashable {
    public var id: String
    public var name: String
    public var summary: String
    public var maker: String
    public var pass: String           // vocals | instruments
    public var isDefault: Bool
    public var installed: Bool
    public var license: String
    public var licenseClass: String   // permissive | permissive-caveat | no-licence | copyleft | non-commercial
    public var licenseNote: String
    public var openness: String       // open-source | open-weights
    public var opennessNote: String
    public var uvrNames: [String]
    public var downloadBytes: Double
    public var urls: [String]
    public var speed: Double?         // seconds of audio per second, measured
    public var sdr: [String: Double]  // dB against Suno's stems, measured
    public var updateAvailable: Bool  // installed, and a newer model list pins newer files
    public var updateBytes: Double
    public var updateURLs: [String]

    public init(_ d: [String: Any]) {
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        summary = d["summary"] as? String ?? ""
        maker = d["maker"] as? String ?? ""
        pass = d["pass"] as? String ?? ""
        isDefault = d["default"] as? Bool ?? false
        installed = d["installed"] as? Bool ?? false
        license = d["license"] as? String ?? "unknown"
        licenseClass = d["license_class"] as? String ?? "no-licence"
        licenseNote = d["license_note"] as? String ?? ""
        openness = d["openness"] as? String ?? ""
        opennessNote = d["openness_note"] as? String ?? ""
        uvrNames = d["uvr_names"] as? [String] ?? []
        downloadBytes = d["download_bytes"] as? Double ?? 0
        urls = d["urls"] as? [String] ?? []
        let measured = d["measured"] as? [String: Any]
        speed = measured?["speed_x_realtime"] as? Double
        sdr = measured?["sdr_db"] as? [String: Double] ?? [:]
        updateAvailable = d["update_available"] as? Bool ?? false
        updateBytes = d["update_bytes"] as? Double ?? 0
        updateURLs = d["update_urls"] as? [String] ?? []
    }

    public var shortName: String { name.components(separatedBy: " (").first ?? name }
    public var sizeText: String { ByteCountFormatter.string(fromByteCount: Int64(downloadBytes), countStyle: .file) }
    public var hosts: String { Set(urls.compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ") }
    public var updateSizeText: String { ByteCountFormatter.string(fromByteCount: Int64(updateBytes), countStyle: .file) }
    public var updateHosts: String { Set(updateURLs.compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ") }

    /// The stems this model's score is about, in display order.
    public var scoredStems: [String] { pass == "vocals" ? ["vocals", "instrumental"] : ["drums", "bass", "other"] }

    /// One number to compare models of the same step: vocals for step 1,
    /// the mean of drums, bass and other for step 2.
    public var mainScore: Double? {
        if pass == "vocals" { return sdr["vocals"] }
        let v = ["drums", "bass", "other"].compactMap { sdr[$0] }
        return v.count == 3 ? v.reduce(0, +) / 3 : nil
    }
}

/// What the separation runtime is made of, with each package's licence.
public struct RuntimeInfo {
    public struct Package: Identifiable, Sendable {
        public var name, version, license: String; public var permissive: Bool; public var id: String { name }
        public init(name: String, version: String, license: String, permissive: Bool) { self.name = name; self.version = version; self.license = license; self.permissive = permissive }
    }
    public var python: String
    public var packages: [Package]
    public var allPermissive: Bool
    public var interpreter: String
    public init(python: String, packages: [Package], allPermissive: Bool, interpreter: String) {
        self.python = python; self.packages = packages; self.allPermissive = allPermissive; self.interpreter = interpreter
    }
}

/// The worker's JSON results cross from its thread to the main actor.
public struct SendableDict: @unchecked Sendable {
    public let value: [String: Any]
    public init(_ value: [String: Any]) { self.value = value }
}

/// The cards of the component manager.
public enum ComponentCategory: String, Hashable, CaseIterable {
    case vocals, instrumentals, tools, runtime

    public var pass: String? { self == .vocals ? "vocals" : self == .instrumentals ? "instruments" : nil }
    public static func of(_ m: ModelInfo) -> ComponentCategory { m.pass == "vocals" ? .vocals : .instrumentals }
}

/// The start-up model update check (D15).
public enum UpdateState: Equatable {
    case idle, off, noAddress, checking
    case upToDate(Date)
    case found(Date, new: [String], updated: [String])
    case failed(String)
}

/// The project's analysis (Phase 2): loaded, being computed, or failed.
public enum AnalysisState: Equatable {
    case none
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
}

public enum ProjectTab: String, Hashable { case stems, analysis, mix }

/// What the A/B plays (Phase 4).
public enum ListenSource: String, Hashable { case processed, original, codec }

/// The codec preview: the processed master through a codec and back.
public enum CodecState: Equatable {
    case none
    case preparing(String)
    case ready(codec: String, settings: MixSettings, lufs: Double?, truePeak: Double?, kbps: Double?)
    case failed(String)
}

/// The live meters, as the master panel and the mixer show them.
public struct MeterReading: Equatable {
    public var momentary: Double?
    public var shortTerm: Double?
    public var integrated: Double?
    public var truePeak: Double?
    public var maxTruePeak: Double?
    public var correlation: Double?
    public var glueGR = 0.0
    public var limiterGR = 0.0
    public var stemPeaks: [String: Double] = [:]     // dBFS after the fader, with a falling hold
    public init() {}
}

/// A request from the decision log to show a control.
public struct RevealRequest: Equatable {
    public var target: String
    public var section: String
    public var id = UUID()
    public init(target: String, section: String) { self.target = target; self.section = section }
}

public enum MixState: Equatable {
    case none
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
}

public enum Phase: Equatable {
    case empty
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
}

