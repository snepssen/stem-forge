import Foundation

/// analysis.json, as the worker's analysis engine writes it (Phase 2). The
/// file is the source of truth; this is the part the app and the CLI read.
/// Every number is optional where the engine may have nothing to say
/// (a silent band, a stem with no pitch).
public struct Analysis: Decodable, Sendable {
    public struct Band: Decodable, Sendable, Identifiable {
        public var id: String
        public var label: String
        public var loHz: Double
        public var hiHz: Double
        enum CodingKeys: String, CodingKey { case id, label, loHz = "lo_hz", hiHz = "hi_hz" }
    }

    public struct Summary: Decodable, Sendable {
        public var lufsIntegrated: Double?
        public var lraLU: Double?
        public var peakDBFS: Double?
        public var truePeakDBTP: Double?
        public var crestDB: Double?
        public var crestMedianDB: Double?
        public var activeShare: Double?
        public var bandShare: [String: Double?]
        public var width: [String: Double?]
        public var correlation: [String: Double?]
        public var onsets: Int
        public var kicks: Int?
        public var kickPunchDBMedian: Double?
        enum CodingKeys: String, CodingKey {
            case lufsIntegrated = "lufs_integrated", lraLU = "lra_lu", peakDBFS = "peak_dbfs", truePeakDBTP = "true_peak_dbtp"
            case crestDB = "crest_db", crestMedianDB = "crest_median_db", activeShare = "active_share"
            case bandShare = "band_share", width, correlation, onsets, kicks
            case kickPunchDBMedian = "kick_punch_db_median"
        }
    }

    public struct Frames: Decodable, Sendable {
        public var levelDB: [Double?]
        public var lufsShort: [Double?]
        public var crestDB: [Double?]
        public var bandsDB: [String: [Double?]]
        public var focusDB: [Double?]
        public var width: [String: [Double?]]
        public var correlation: [String: [Double?]]
        public var active: [Int]?
        enum CodingKeys: String, CodingKey {
            case levelDB = "level_db", lufsShort = "lufs_short", crestDB = "crest_db", bandsDB = "bands_db"
            case focusDB = "focus_db", width, correlation, active
        }
    }

    public struct Spectrum: Decodable, Sendable {
        public var hz: [Double]
        public var db: [Double?]
    }

    public struct Track: Decodable, Sendable {
        public var label: String
        public var summary: Summary
        public var frames: Frames
        public var onsets: [[Double]]        // [seconds, strength]
        public var kicks: [[Double?]]?       // [seconds, level dB, punch dB]
        public var spectrum: Spectrum
    }

    public struct Pitch: Decodable, Sendable {
        public var voicedShare: Double?
        public var trackHz: [Double?]
        public var lowestSustainedHz: Double?
        public var lowestNote: String?
        public var highestSustainedHz: Double?
        public var highestNote: String?
        public var medianHz: Double?
        public var medianNote: String?
        public var rangeSemitones: Double?
        public var reliable: Bool?
        public var sustained: [[Double?]]?   // [hz, start s, duration s]
        enum CodingKeys: String, CodingKey {
            case voicedShare = "voiced_share", trackHz = "track_hz", lowestSustainedHz = "lowest_sustained_hz"
            case lowestNote = "lowest_note", highestSustainedHz = "highest_sustained_hz", highestNote = "highest_note"
            case medianHz = "median_hz", medianNote = "median_note", rangeSemitones = "range_semitones", reliable, sustained
        }
    }

    public struct MaskBand: Decodable, Sendable {
        public var share: Double
        public var strength: Double
        public var spans: [[Double]]         // [start s, end s, strength]
    }

    public struct MaskPair: Decodable, Sendable, Identifiable {
        public var a: String
        public var b: String
        public var bands: [String: MaskBand]
        public var id: String { "\(a)+\(b)" }
    }

    public struct KickBass: Decodable, Sendable {
        public var kicks: Int
        public var bassToKickDBMedian: Double?
        public var collidingShare: Double?
        enum CodingKeys: String, CodingKey {
            case kicks, bassToKickDBMedian = "bass_to_kick_db_median", collidingShare = "colliding_share"
        }
    }

    public struct Masking: Decodable, Sendable {
        public var pairs: [MaskPair]
        public var kickBass: KickBass?
        enum CodingKeys: String, CodingKey { case pairs, kickBass = "kick_bass" }
    }

    public struct Event: Decodable, Sendable {
        public var t: Double
        public var stem: String               // a stem group, or "mix"
        public var kind: String               // in | out | rise | drop
        public var db: Double?
    }

    public struct Section: Decodable, Sendable, Identifiable {
        public var kind: String               // intro | full | breakdown | outro | section
        public var title: String
        public var start: Double
        public var end: Double
        public var active: [String]
        public var partly: [String]
        public var levelDB: Double?
        public var id: Double { start }
        enum CodingKeys: String, CodingKey { case kind, title, start, end, active, partly, levelDB = "level_db" }
    }

    public struct MonoFold: Decodable, Sendable {
        public var overallDB: Double?
        public var bandsDB: [String: Double?]
        enum CodingKeys: String, CodingKey { case overallDB = "overall_db", bandsDB = "bands_db" }
    }

    public struct StemTranslation: Decodable, Sendable {
        public var subShareOfBass: Double?
        public var monoFoldDB: Double?
        enum CodingKeys: String, CodingKey { case subShareOfBass = "sub_share_of_bass", monoFoldDB = "mono_fold_db" }
    }

    public struct Codec: Decodable, Sendable, Identifiable {
        public var id: String
        public var label: String
        public var available: Bool
        public var reason: String?
        public var bandChangeDB: [String: Double?]?
        public var bandNoiseDB: [String: Double?]?
        public var damageDB: Double?
        public var cutoffHz: Double?
        public var preEchoDBMedian: Double?
        public var preEchoShare: Double?
        public var transientLossDBMedian: Double?
        public var truePeakDBTP: Double?
        public var truePeakOvershootDB: Double?
        public var lufsIntegrated: Double?
        enum CodingKeys: String, CodingKey {
            case id, label, available, reason, bandChangeDB = "band_change_db", bandNoiseDB = "band_noise_db"
            case damageDB = "damage_db", cutoffHz = "cutoff_hz", preEchoDBMedian = "pre_echo_db_median"
            case preEchoShare = "pre_echo_share", transientLossDBMedian = "transient_loss_db_median"
            case truePeakDBTP = "true_peak_dbtp", truePeakOvershootDB = "true_peak_overshoot_db"
            case lufsIntegrated = "lufs_integrated"
        }
    }

    public struct Translation: Decodable, Sendable {
        public var subShareOfBass: Double?
        public var lowEndShare: Double?
        public var monoFold: MonoFold
        public var stems: [String: StemTranslation]
        public var monoLossDB: [Double?]
        public var codec: [Codec]?
        enum CodingKeys: String, CodingKey {
            case subShareOfBass = "sub_share_of_bass", lowEndShare = "low_end_share", monoFold = "mono_fold"
            case stems, monoLossDB = "mono_loss_db", codec
        }
    }

    public struct FFmpeg: Decodable, Sendable { public var path: String?; public var version: String? }

    public var version: Int
    public var key: String
    public var rate: Double
    public var durationS: Double
    public var frameS: Double
    public var frameCount: Int
    public var bands: [Band]
    public var focusBand: Band
    public var order: [String]
    public var tracks: [String: Track]
    public var pitch: [String: Pitch]
    public var masking: Masking
    public var events: [Event]
    public var sections: [Section]
    public var translation: Translation
    public var ffmpeg: FFmpeg?
    public var log: [String]

    enum CodingKeys: String, CodingKey {
        case version, key, rate, durationS = "duration_s", frameS = "frame_s", frameCount = "frame_count"
        case bands, focusBand = "focus_band", order, tracks, pitch, masking, events, sections, translation, ffmpeg, log
    }

    public static let fileName = "analysis.json"

    public static func load(_ url: URL) throws -> Analysis {
        try JSONDecoder().decode(Analysis.self, from: Data(contentsOf: url))
    }

    /// Display names of the stem groups, as the worker uses them.
    public static let groupLabel: [String: String] = [
        "mix": "Mix", "vocals": "Vocals", "backing_vocals": "Backing Vocals", "drums": "Drums", "bass": "Bass",
        "melodic": "Melodic/Other", "residual": "Residual",
    ]

    /// The band's label, including the vocal focus band.
    public func bandLabel(_ id: String) -> String {
        id == focusBand.id ? focusBand.label : bands.first { $0.id == id }?.label ?? id
    }
}

/// Where a project's analysis is, recorded in project.json.
public struct AnalysisRef: Codable, Sendable {
    public var file: String
    public var key: String
}

extension Project {
    public var analysisURL: URL { folder.appendingPathComponent(Analysis.fileName) }

    /// Runs (or, when nothing changed, confirms) the analysis and records it
    /// in project.json. `ffmpeg` is the user's own copy; without it codec
    /// damage is not measured.
    @discardableResult
    public func analyze(worker: WorkerClient, ffmpeg: String?, force: Bool = false,
                        progress: @escaping (Double, String) -> Void,
                        log: @escaping (String) -> Void) throws -> (cached: Bool, lines: [String]) {
        var params: [String: Any] = ["project_dir": folder.path, "force": force]
        if let f = ffmpeg { params["ffmpeg"] = f }
        let r = try worker.call("analyze_project", params, progress: { f, s in progress(f, s ?? "Analysing") }, log: log)
        let cached = r["cached"] as? Bool ?? false
        let lines = r["log"] as? [String] ?? []
        if let key = r["key"] as? String, file.analysis?.key != key || file.analysis == nil {
            try record(analysis: AnalysisRef(file: r["file"] as? String ?? Analysis.fileName, key: key))
        }
        return (cached, lines)
    }

    public func loadAnalysis() throws -> Analysis { try Analysis.load(analysisURL) }
}
