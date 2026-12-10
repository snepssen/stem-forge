import Foundation
import SFCore

/// The mix as data: every processor setting per stem group and on the
/// master, in JSON. The auto-mix writes it, Phase 4's panels will edit it,
/// and `apply(to:)` turns it into the core's parameters. Stems are keyed by
/// group, so a setting keeps meaning the same stem when the order changes.
public struct MixSettings: Codable, Sendable, Equatable {
    public var stems: [String: StemSettings] = [:]
    public var master = MasterSettings()
    public init() {}

    public struct EQ: Codable, Sendable, Equatable {
        public var type: String        // peak | low_shelf | high_shelf | high_pass | low_pass
        public var hz: Double
        public var gainDB: Double = 0
        public var q: Double = 0.707
        public var note: String?       // which rule put it there

        public init(_ type: String, _ hz: Double, gainDB: Double = 0, q: Double = 0.707, note: String? = nil) {
            self.type = type; self.hz = hz; self.gainDB = gainDB; self.q = q; self.note = note
        }

        var core: sf_eq_band {
            let t: sf_eq_type
            switch type {
            case "peak": t = SF_EQ_PEAK
            case "low_shelf": t = SF_EQ_LOW_SHELF
            case "high_shelf": t = SF_EQ_HIGH_SHELF
            case "high_pass": t = SF_EQ_HIGH_PASS
            case "low_pass": t = SF_EQ_LOW_PASS
            default: t = SF_EQ_OFF
            }
            return sf_eq_band(type: Int32(t.rawValue), freq_hz: hz, gain_db: gainDB, q: q)
        }
    }

    public struct Dynamic: Codable, Sendable, Equatable {
        public var shape: String       // band | wide
        public var hz: Double = 1000
        public var q: Double = 1
        public var key: String?        // a stem group; nil = the stem itself
        public var keyHz: Double = 0   // key band-pass centre; 0 = unfiltered
        public var keyQ: Double = 1
        public var thresholdDB: Double
        public var ratio: Double
        public var maxCutDB: Double
        public var attackMS: Double
        public var releaseMS: Double
        public var note: String?

        public init(shape: String, hz: Double = 1000, q: Double = 1, key: String? = nil, keyHz: Double = 0, keyQ: Double = 1,
                    thresholdDB: Double, ratio: Double, maxCutDB: Double, attackMS: Double, releaseMS: Double, note: String? = nil) {
            self.shape = shape; self.hz = hz; self.q = q; self.key = key; self.keyHz = keyHz; self.keyQ = keyQ
            self.thresholdDB = thresholdDB; self.ratio = ratio; self.maxCutDB = maxCutDB
            self.attackMS = attackMS; self.releaseMS = releaseMS; self.note = note
        }
    }

    public struct Compressor: Codable, Sendable, Equatable {
        public var thresholdDB: Double
        public var ratio: Double
        public var kneeDB: Double = 6
        public var attackMS: Double
        public var releaseMS: Double
        public var makeupDB: Double = 0

        public init(thresholdDB: Double, ratio: Double, kneeDB: Double = 6, attackMS: Double, releaseMS: Double, makeupDB: Double = 0) {
            self.thresholdDB = thresholdDB; self.ratio = ratio; self.kneeDB = kneeDB
            self.attackMS = attackMS; self.releaseMS = releaseMS; self.makeupDB = makeupDB
        }

        var core: sf_compressor {
            sf_compressor(enabled: 1, threshold_db: thresholdDB, ratio: ratio, knee_db: kneeDB,
                          attack_ms: attackMS, release_ms: releaseMS, makeup_db: makeupDB)
        }
    }

    public struct Harmonics: Codable, Sendable, Equatable {
        public var cutoffHz: Double
        public var amount: Double
        public var second: Double = 0.6
        public init(cutoffHz: Double, amount: Double, second: Double = 0.6) { self.cutoffHz = cutoffHz; self.amount = amount; self.second = second }
    }

    public struct Transient: Codable, Sendable, Equatable {
        public var attack: Double
        public var sustain: Double = 0
        public var maxDB: Double
        public init(attack: Double, sustain: Double = 0, maxDB: Double) { self.attack = attack; self.sustain = sustain; self.maxDB = maxDB }
    }

    public struct StemSettings: Codable, Sendable, Equatable {
        public var gainDB: Double = 0
        public var pan: Double = 0
        public var mute = false
        public var monoBelowHz: Double?
        public var dynamics: [Dynamic] = []    // at most SF_MAX_DYN_BANDS
        public var eq: [EQ] = []               // at most SF_MAX_EQ_BANDS
        public var harmonics: Harmonics?
        public var transient: Transient?
        public var compressor: Compressor?
        public init() {}
    }

    public struct Limiter: Codable, Sendable, Equatable {
        public var ceilingDBTP: Double
        public var releaseMS: Double = 120
        public init(ceilingDBTP: Double, releaseMS: Double = 120) { self.ceilingDBTP = ceilingDBTP; self.releaseMS = releaseMS }
    }

    public struct MasterSettings: Codable, Sendable, Equatable {
        public var eq: [EQ] = []
        public var compressor: Compressor?
        public var driveDB: Double = 0
        public var limiter: Limiter?
        public init() {}
    }

    /// Core parameters for one stem; `index` maps a group to its stem in
    /// the engine (for sidechain keys).
    public func coreParams(group: String, index: [String: Int]) -> sf_stem_params {
        var p = sf_stem_params.defaults
        guard let s = stems[group] else { return p }
        p.gain_db = s.gainDB
        p.pan = s.pan
        p.mute = s.mute ? 1 : 0
        p.mono_below_hz = s.monoBelowHz ?? 0
        for (i, e) in s.eq.prefix(Int(SF_MAX_EQ_BANDS)).enumerated() {
            let b = e.core
            p.setBand(i, sf_eq_type(UInt32(b.type)), b.freq_hz, b.gain_db, q: b.q)
        }
        for (i, d) in s.dynamics.prefix(Int(SF_MAX_DYN_BANDS)).enumerated() {
            let shape = d.shape == "wide" ? SF_DYN_WIDE : SF_DYN_BAND
            let key: Int32 = d.key.flatMap { index[$0] }.map(Int32.init) ?? -1
            if d.key != nil && key < 0 { continue }       // its key stem isn't in this project
            p.setDyn(i, sf_dyn_band(shape: Int32(shape.rawValue), freq_hz: d.hz, q: d.q, key_stem: key,
                                    key_freq_hz: d.keyHz, key_q: d.keyQ, threshold_db: d.thresholdDB, ratio: d.ratio,
                                    max_cut_db: d.maxCutDB, attack_ms: d.attackMS, release_ms: d.releaseMS))
        }
        if let h = s.harmonics {
            p.harmonics = sf_harmonics(enabled: 1, cutoff_hz: h.cutoffHz, amount: h.amount, second: h.second)
        }
        if let t = s.transient {
            p.transient = sf_transient(enabled: 1, attack: t.attack, sustain: t.sustain, max_db: t.maxDB)
        }
        if let c = s.compressor { p.comp = c.core }
        return p
    }

    public var coreMaster: sf_master_params {
        var p = sf_master_params.defaults
        for (i, e) in master.eq.prefix(Int(SF_MAX_EQ_BANDS)).enumerated() {
            let b = e.core
            p.setBand(i, sf_eq_type(UInt32(b.type)), b.freq_hz, b.gain_db, q: b.q)
        }
        if let c = master.compressor { p.comp = c.core }
        p.drive_db = master.driveDB
        if let l = master.limiter {
            p.limiter = sf_limiter(enabled: 1, ceiling_dbtp: l.ceilingDBTP, release_ms: l.releaseMS)
        }
        return p
    }

    /// Loads these settings into a mixer whose stems are `groups`, in order.
    public func apply(to mixer: Mixer, groups: [String]) {
        let index = Dictionary(groups.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        for (i, g) in groups.enumerated() { mixer.setParams(i, coreParams(group: g, index: index)) }
        mixer.setMaster(coreMaster)
    }
}
