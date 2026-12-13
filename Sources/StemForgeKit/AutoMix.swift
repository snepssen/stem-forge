import Foundation
import SFCore

/// One rule's decision: what it changed and why, in words. `control` names
/// the setting it changed ("vocals.eq.0", "master.limiter"), so Phase 4's
/// log can jump to it.
public struct MixDecision: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var target: String          // a stem group, or "master"
    public var control: String
    public var text: String
}

/// mix.json: the auto-mix's result for one project.
public struct MixPlan: Codable, Sendable {
    public var format = "stem-forge-mix"
    public var version = 1
    public var appVersion = AppPaths.appVersion
    public var analysisKey: String
    public var profile: LoudnessProfile
    public var settings: MixSettings
    public var decisions: [MixDecision]
    public var before: Loudness
    public var after: Loudness
    public var codecCheck: CodecCheck?
    public var album: AlbumTone?
    /// Phase 4: the auto-mix's own settings, kept once you tune by hand, so
    /// you can go back to them. nil until the first change.
    public var autoSettings: MixSettings?
    /// Phase 4: the controls you changed by hand ("vocals.eq", "master.limiter").
    public var editedControls: [String]?

    public static let fileName = "mix.json"

    /// A mix started by hand: every processor off, faders at 0 dB.
    public static func byHand(analysisKey: String, profile: LoudnessProfile, before: Loudness) -> MixPlan {
        var s = MixSettings()
        s.master.limiter = .init(ceilingDBTP: profile.truePeakDBTP)
        return MixPlan(analysisKey: analysisKey, profile: profile, settings: s, decisions: [], before: before, after: before)
    }

    public struct CodecCheck: Codable, Sendable {
        public var excerptStartS: Double
        public var excerptS: Double
        public var trebleScale: Double
        public var rounds: [Round]
        public struct Round: Codable, Sendable {
            public var trebleScale: Double
            public var withMoves: [String: Double?]      // codec id → damage dB
            public var withoutMoves: [String: Double?]
            public var preEchoWith: [String: Double?]
            public var preEchoWithout: [String: Double?]
            public var truePeakWith: [String: Double?]?
        }
    }

    /// The tonal target shared by an album's tracks (album mode).
    public struct AlbumTone: Codable, Sendable {
        public var slopeDBPerOctave: Double
        public var tracks: Int
    }
}

/// Phase 3: the one-button mix. Every decision is a rule on the analysis
/// numbers, and each writes its line. `rules` is pure (analysis in,
/// settings and lines out); `run` adds what can only be measured: the
/// spectrum after the stem processing, codec damage, and the loudness the
/// master ends at.
public enum AutoMix {
    // ── the fixed numbers the rules use (see DECISIONS D17) ──
    public static let bassMonoHz = 120.0
    public static let bassHighPassHz = 28.0
    public static let targetSlope = -4.0           // dB/octave, LTAS per Hz, 150 Hz – 6 kHz
    public static let excerptS = 30.0

    struct Ctx {
        let a: Analysis
        let groups: [String]
        func has(_ g: String) -> Bool { groups.contains(g) && a.tracks[g] != nil }
        func label(_ g: String) -> String { a.tracks[g]?.label ?? Analysis.groupLabel[g] ?? g }

        /// Percentile of a stem's band level over the frames where it plays.
        func bandLevel(_ g: String, _ band: String, _ p: Double) -> Double? {
            guard let t = a.tracks[g] else { return nil }
            let series = band == "vocal_focus" ? t.frames.focusDB : (t.frames.bandsDB[band] ?? [])
            let active = t.frames.active
            var v: [Double] = []
            for (i, x) in series.enumerated() {
                guard let x else { continue }
                if let active, i < active.count, active[i] == 0 { continue }
                v.append(x)
            }
            return percentile(v, p)
        }

        func share(_ g: String, _ band: String) -> Double { (a.tracks[g]?.summary.bandShare[band] ?? nil) ?? 0 }
        func width(_ g: String, _ band: String) -> Double { (a.tracks[g]?.summary.width[band] ?? nil) ?? 0 }

        func mask(_ x: String, _ y: String, _ band: String) -> Analysis.MaskBand? {
            a.masking.pairs.first { ($0.a == x && $0.b == y) || ($0.a == y && $0.b == x) }?.bands[band]
        }
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let v = values.sorted()
        let idx = p / 100 * Double(v.count - 1)
        let lo = Int(idx.rounded(.down)), hi = min(lo + 1, v.count - 1)
        return v[lo] + (v[hi] - v[lo]) * (idx - Double(lo))
    }

    static func f(_ x: Double, _ d: Int = 1) -> String {
        let s = String(format: "%.\(d)f", x)
        return s.hasPrefix("-") ? "−" + s.dropFirst() : s
    }
    static func signed(_ x: Double, _ d: Int = 1) -> String { x > 0 ? "+" + f(x, d) : f(x, d) }
    static func pct(_ share: Double) -> String { "\(Int((share * 100).rounded())) %" }
    static func hz(_ x: Double) -> String { x >= 1000 ? f(x / 1000, x >= 10000 ? 0 : 1) + " kHz" : "\(Int(x.rounded())) Hz" }

    // MARK: - the rules

    /// Every stem rule. `trebleScale` scales the moves that put treble or
    /// attack into the mix (the codec check backs them off with it).
    public static func rules(analysis a: Analysis, groups: [String], trebleScale: Double = 1) -> (MixSettings, [MixDecision]) {
        let c = Ctx(a: a, groups: groups)
        var s = MixSettings()
        var log: [MixDecision] = []
        func say(_ target: String, _ control: String, _ text: String) {
            log.append(MixDecision(id: "\(target).\(control).\(log.count)", target: target, control: control, text: text))
        }
        for g in groups { s.stems[g] = MixSettings.StemSettings() }

        // ── Bass power and the kick ─────────────────────────────────────
        if c.has("bass") {
            let lab = c.label("bass")
            s.stems["bass"]!.eq.append(.init("high_pass", bassHighPassHz, q: 0.707, note: "bass-hpf"))
            let below = c.share("bass", "sub")
            say("bass", "eq.0", "\(lab): high-pass at \(Int(bassHighPassHz)) Hz. What lies below is felt on big systems only and eats headroom on everything else (sub band holds \(f(below)) % of the stem).")
            s.stems["bass"]!.monoBelowHz = bassMonoHz
            let w = max(c.width("bass", "sub"), c.width("bass", "bass"))
            say("bass", "mono", "\(lab): mono below \(Int(bassMonoHz)) Hz (stereo width there is \(f(w, 2)); 0 = mono), so the low end is the same in one speaker as in two.")
        }
        for g in ["bass", "drums"] where c.has(g) {
            let lab = c.label(g)
            let low = (c.share(g, "sub") + c.share(g, "bass")) / 100
            let subOnly = ((c.a.translation.stems[g]?.subShareOfBass) ?? 0) / 100
            guard low >= 0.3 else {
                say(g, "harmonics", "\(lab): only \(pct(low)) of its energy is below 120 Hz → no harmonics needed.")
                continue
            }
            let cap = g == "drums" ? 0.25 : 0.5
            let amount = min(cap, 0.5 * low * (0.5 + 0.5 * subOnly))
            let cutoff = g == "drums" ? 100.0 : 120.0
            s.stems[g]!.harmonics = .init(cutoffHz: cutoff, amount: (amount * 100).rounded() / 100, second: 0.6)
            let who = g == "drums" ? "the kick" : "the notes"
            say(g, "harmonics", "\(lab): \(pct(low)) of its energy is below 120 Hz and \(pct(subOnly)) of that below 60 Hz, which phones and laptops can't play → added 2nd/3rd harmonics of everything below \(Int(cutoff)) Hz (amount \(f(amount, 2))), so \(who) can be heard an octave or two up on small speakers.")
            if g == "drums" {
                s.stems[g]!.eq.append(.init("high_pass", bassHighPassHz, q: 0.707, note: "drums-hpf"))
                say(g, "eq.0", "\(lab): high-pass at \(Int(bassHighPassHz)) Hz, as on the bass: the kick's fundamental sits well above it.")
                let w = max(c.width(g, "sub"), c.width(g, "bass"))
                if w >= 0.05 {
                    s.stems[g]!.monoBelowHz = bassMonoHz
                    say(g, "mono", "\(lab): mono below \(Int(bassMonoHz)) Hz (width \(f(w, 2)) there).")
                }
            }
        }
        if c.has("bass"), c.has("drums"), let kb = c.a.masking.kickBass, kb.kicks > 0 {
            let lab = c.label("bass")
            let colliding = kb.collidingShare ?? 0
            if colliding >= 0.05 {
                let depth = min(5, 2 + 10 * colliding)
                let kicks = c.a.tracks["drums"]?.kicks ?? []
                let levels = kicks.compactMap { $0.count > 1 ? $0[1] : nil }
                let times = kicks.compactMap { $0.first ?? nil }
                let gaps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0.05 }
                let interval = percentile(gaps, 50) ?? 0.5
                let release = min(150, max(60, 0.35 * interval * 1000))
                let thr = (percentile(levels, 50) ?? -20) - 12
                s.stems["bass"]!.dynamics.append(.init(shape: "wide", hz: 0, q: 1, key: "drums", keyHz: 72, keyQ: 0.5,
                                                       thresholdDB: thr.rounded(), ratio: 20, maxCutDB: (depth * 10).rounded() / 10,
                                                       attackMS: 1, releaseMS: release.rounded(), note: "kick-duck"))
                say("bass", "dyn.\(s.stems["bass"]!.dynamics.count - 1)", "\(lab): on \(pct(colliding)) of the \(kb.kicks) kicks the bass is within 6 dB of the kick in 35–150 Hz → the bass ducks \(f(depth)) dB on each kick (sidechain from the drums, 1 ms in, \(Int(release.rounded())) ms back), so the kick punches through.")
            } else {
                say("bass", "dyn", "\(lab): the bass is within 6 dB of the kick on only \(pct(colliding)) of kicks → no sidechain ducking.")
            }
        }

        // ── Low end of the others, keyed by the bass ────────────────────
        if c.has("bass") {
            for g in ["melodic", "vocals", "backing_vocals"] where c.has(g) {
                let lab = c.label(g)
                guard let m = c.mask("bass", g, "low_mid"), m.share >= 0.1,
                      let thr = c.bandLevel("bass", "low_mid", 50) else { continue }
                let depth = min(4, 1.5 + 8 * m.share * m.strength)
                s.stems[g]!.dynamics.append(.init(shape: "band", hz: 180, q: 0.8, key: "bass", keyHz: 180, keyQ: 0.8,
                                                  thresholdDB: (thr + 3).rounded(), ratio: 2, maxCutDB: (depth * 10).rounded() / 10,
                                                  attackMS: 10, releaseMS: 150, note: "bass-room"))
                say(g, "dyn.\(s.stems[g]!.dynamics.count - 1)", "\(lab): collides with the bass in 120–400 Hz for \(pct(m.share)) of the time that band is audible → dips up to \(f(depth)) dB around 180 Hz while the bass plays there (keyed by the bass), instead of turning the whole stem down.")
            }
        }

        // ── Drums: transients ───────────────────────────────────────────
        if c.has("drums"), let crest = c.a.tracks["drums"]?.summary.crestMedianDB {
            let lab = c.label("drums")
            let amount = min(1, max(0, (15 - crest) / 8))
            if amount > 0.05 {
                let punch = c.a.tracks["drums"]?.summary.kickPunchDBMedian
                let attack = 0.6 * amount * trebleScale, maxDB = (2 + 4 * amount) * trebleScale
                s.stems["drums"]!.transient = .init(attack: (attack * 100).rounded() / 100, sustain: 0, maxDB: (maxDB * 10).rounded() / 10)
                say("drums", "transient", "\(lab): median crest factor \(f(crest)) dB (punchy drums are 15 or more)\(punch.map { ", kick punch \(f($0)) dB" } ?? "") → transient shaper lifts each attack by up to \(f(maxDB)) dB (amount \(f(attack, 2))), to undo the limiting the stems came with.")
            } else {
                say("drums", "transient", "\(lab): crest factor \(f(crest)) dB, the hits are still sharp → no transient shaping.")
            }
        }

        // ── Vocals ──────────────────────────────────────────────────────
        var leadHPF: Double?
        for g in ["vocals", "backing_vocals"] where c.has(g) {
            let lab = c.label(g)
            let p = c.a.pitch[g]
            var hpf: Double
            var why: String
            if let p, p.reliable == true, let low = p.lowestSustainedHz {
                hpf = (low * 0.7).rounded()
                let ratio = low / hpf, r2 = ratio * ratio
                let loss = -20 * log10(r2 / (1 + r2 * r2).squareRoot())
                why = "lowest sustained note \(p.lowestNote ?? "") (\(Int(low.rounded())) Hz) → high-pass at \(Int(hpf)) Hz, half an octave below it (−\(f(loss)) dB on that note, nothing above)"
                if g == "vocals" { leadHPF = hpf }
            } else if let lead = leadHPF {
                hpf = lead
                why = "its pitch can't be tracked reliably (voiced \(pct(p?.voicedShare ?? 0)) of the time: chords or sparse parts) → the lead's high-pass, \(Int(hpf)) Hz"
            } else {
                hpf = 80
                why = "no reliable pitch → a safe high-pass at 80 Hz"
            }
            s.stems[g]!.eq.append(.init("high_pass", hpf, q: 0.707, note: "vocal-hpf"))
            say(g, "eq.\(s.stems[g]!.eq.count - 1)", "\(lab): \(why).")
            if c.share(g, "sub") + c.share(g, "bass") >= 3, max(c.width(g, "sub"), c.width(g, "bass")) >= 0.05 {
                s.stems[g]!.monoBelowHz = bassMonoHz
                say(g, "mono", "\(lab): \(f(c.share(g, "sub") + c.share(g, "bass"))) % of its energy is below 120 Hz and it's wide there (width \(f(max(c.width(g, "sub"), c.width(g, "bass")), 2))) → mono below \(Int(bassMonoHz)) Hz.")
            }

            // de-ess first, then any presence lift
            if let p90 = c.bandLevel(g, "brilliance", 90) {
                let thr = (p90 + 6).rounded()
                s.stems[g]!.dynamics.append(.init(shape: "band", hz: 6500, q: 1.2, key: nil, keyHz: 6500, keyQ: 1.2,
                                                  thresholdDB: thr, ratio: 4, maxCutDB: 6, attackMS: 0.5, releaseMS: 60, note: "de-ess"))
                say(g, "dyn.\(s.stems[g]!.dynamics.count - 1)", "\(lab): de-esser at 6.5 kHz, acting only on the loudest sibilance (above \(f(thr, 0)) dB, the top 10 % of its 6–12 kHz level plus 6 dB), up to 6 dB, before any presence lift: lossy encoders turn sharp esses into hiss.")
            }
            if g == "vocals", let pres = c.bandLevel(g, "presence", 50), let mid = c.bandLevel(g, "mid", 50) {
                let gap = pres - mid
                let lift = min(3, max(0, (-10 - gap) / 3)) * trebleScale
                if lift >= 0.3 {
                    s.stems[g]!.eq.append(.init("peak", 3500, gainDB: (lift * 10).rounded() / 10, q: 0.9, note: "vocal-presence"))
                    say(g, "eq.\(s.stems[g]!.eq.count - 1)", "\(lab): presence (2–6 kHz) sits \(f(-gap)) dB below its mid band → \(signed(lift)) dB at 3.5 kHz, after the de-esser, so the words carry on small speakers without adding air.")
                } else {
                    say(g, "eq", "\(lab): presence sits \(f(-gap)) dB below the mid band, enough to carry → no presence lift.")
                }
            }
        }

        // ── Other, out of the vocal's way ───────────────────────────────
        if c.has("melodic"), c.has("vocals") {
            let lab = c.label("melodic")
            if let m = c.mask("vocals", "melodic", "vocal_focus"), m.share >= 0.1, let thr = c.bandLevel("vocals", "vocal_focus", 50) {
                let depth = min(4.5, 1.5 + 10 * m.share * m.strength)
                s.stems["melodic"]!.dynamics.append(.init(shape: "band", hz: 2236, q: 0.6, key: "vocals", keyHz: 2236, keyQ: 0.6,
                                                         thresholdDB: (thr + 3).rounded(), ratio: 2, maxCutDB: (depth * 10).rounded() / 10,
                                                         attackMS: 10, releaseMS: 200, note: "vocal-room"))
                say("melodic", "dyn.\(s.stems["melodic"]!.dynamics.count - 1)", "\(lab): collides with the vocal in 1–5 kHz for \(pct(m.share)) of the time (strength \(f(m.strength, 2))) → dips up to \(f(depth)) dB there only while the vocal sings (keyed by the vocal).")
            } else {
                say("melodic", "dyn", "\(lab): hardly collides with the vocal in 1–5 kHz → no dip.")
            }
            if c.share("melodic", "sub") + c.share("melodic", "bass") < 2 {
                s.stems["melodic"]!.eq.append(.init("high_pass", 40, q: 0.707, note: "rumble"))
                say("melodic", "eq.\(s.stems["melodic"]!.eq.count - 1)", "\(lab): \(f(c.share("melodic", "sub") + c.share("melodic", "bass"))) % of its energy is below 120 Hz → high-pass at 40 Hz, which only removes rumble.")
            }
        }
        if c.has("residual") {
            say("residual", "none", "\(c.label("residual")): left as it is. It holds what the stems don't, so the mix stays complete.")
        }
        return (s, log)
    }

    // MARK: - the master tone

    /// Least-squares slope of the long-term spectrum (dB per Hz against
    /// octaves) between 150 Hz and 6 kHz.
    public static func slope(hz: [Double], db: [Double?]) -> Double? {
        var xs: [Double] = [], ys: [Double] = []
        for (h, d) in zip(hz, db) where h >= 150 && h <= 6000 { if let d { xs.append(log2(h)); ys.append(d) } }
        guard xs.count >= 4 else { return nil }
        let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
        var num = 0.0, den = 0.0
        for (x, y) in zip(xs, ys) { num += (x - mx) * (y - my); den += (x - mx) * (x - mx) }
        return den > 0 ? num / den : nil
    }

    static func masterTone(slope measured: Double, target: Double, album: Bool, codec: [Analysis.Codec]?,
                           trebleScale: Double, into s: inout MixSettings, say: (String, String) -> Void) {
        let e = target - measured
        let presence = min(2.5, max(-2, 2 * e)) * (e > 0 ? trebleScale : 1)
        let low = min(1.5, max(-1.5, -e))
        let whose = album ? "the album's \(f(target)) dB/octave" : "a balanced \(f(target)) dB/octave"
        if abs(presence) >= 0.3 || abs(low) >= 0.3 {
            if abs(low) >= 0.3 { s.master.eq.append(.init("low_shelf", 200, gainDB: (low * 10).rounded() / 10, q: 0.5, note: "tilt-low")) }
            if abs(presence) >= 0.3 { s.master.eq.append(.init("peak", 3500, gainDB: (presence * 10).rounded() / 10, q: 0.7, note: "tilt-presence")) }
            let dir = e > 0 ? "darker" : "brighter"
            say("eq", "Master: the mix after the stem processing falls \(f(-measured)) dB per octave from 150 Hz to 6 kHz, \(dir) than \(whose) → tilt EQ: \(signed(low)) dB below 200 Hz, \(signed(presence)) dB around 3.5 kHz. The clarity goes in 2–8 kHz, not in the air above 12 kHz, which lossy encoders throw away or smear.")
        } else {
            say("eq", "Master: the spectrum falls \(f(-measured)) dB per octave, close to \(whose) → no tilt.")
        }
        if let aac = codec?.first(where: { $0.id == "aac_128" && $0.available }), let air = (aac.bandNoiseDB?["air"] ?? nil), air > -12 {
            s.master.eq.append(.init("high_shelf", 12000, gainDB: -1, q: 0.707, note: "air-cut"))
            say("eq", "Master: AAC 128k leaves its noise only \(f(-air)) dB below the music above 12 kHz → −1 dB shelf above 12 kHz, so there is less top octave for the encoder to turn into swirl. Air is never boosted.")
        }
    }

    // MARK: - running it

    public struct Progress { public var fraction: Double; public var stage: String }

    /// The excerpt the codec check and the tone measurement listen to: 30 s
    /// from the middle of the longest Full section (or of the song).
    static func excerpt(_ a: Analysis) -> (start: Double, length: Double) {
        let full = a.sections.filter { $0.kind == "full" }.max { ($0.end - $0.start) < ($1.end - $1.start) }
        let (s0, s1) = full.map { ($0.start, $0.end) } ?? (0, a.durationS)
        let len = min(excerptS, a.durationS)
        let mid = (s0 + s1) / 2
        let start = max(0, min(a.durationS - len, mid - len / 2))
        return ((start * 10).rounded() / 10, len)
    }

    /// Renders on Auto-Mix's private engine with `settings`.
    private static func render(_ m: Mixer, groups: [String], _ settings: MixSettings, from: Double = 0,
                               seconds: Double? = nil) -> StereoBuffer {
        settings.apply(to: m, groups: groups)
        let start = Int(from * m.sampleRate)
        let n = seconds.map { min(Int($0 * m.sampleRate), m.length - start) } ?? m.length
        m.reset(playhead: start)
        m.resetMasterStats()
        return m.renderOffline(frames: n)
    }

    static func measure(_ worker: WorkerClient, _ buffer: StereoBuffer, ffmpeg: String?, codec: Bool, codecs: [String]? = nil,
                        tmp: URL) throws -> [String: Any] {
        let url = tmp.appendingPathComponent("excerpt-\(UUID().uuidString).wav")
        try WAV.writeFloat(buffer, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var p: [String: Any] = ["path": url.path, "codec": codec]
        if let ffmpeg { p["ffmpeg"] = ffmpeg }
        if let codecs { p["codecs"] = codecs }
        return try worker.call("measure_audio", p, progress: { _, _ in }, log: { _ in })
    }

    /// Stage one for a track (shared with album mode): the stem rules, and
    /// the slope of the spectrum they leave.
    public struct Prepared {
        public var analysis: Analysis
        public var settings: MixSettings
        public var decisions: [MixDecision]
        public var slope: Double
    }

    public static func prepare(_ project: Project, worker: WorkerClient, tmp: URL) throws -> Prepared {
        let a = try project.loadAnalysis()
        let groups = project.file.stems.map(\.group)
        let (s, log) = rules(analysis: a, groups: groups)
        let ex = excerpt(a)
        let m = Mixer(sharing: project.mixer)
        let r = try measure(worker, render(m, groups: groups, s, from: ex.start, seconds: ex.length), ffmpeg: nil, codec: false, tmp: tmp)
        let spec = r["spectrum"] as? [String: Any]
        let hz = (spec?["hz"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
        let db = (spec?["db"] as? [Any])?.map { ($0 as? NSNumber)?.doubleValue } ?? []
        return Prepared(analysis: a, settings: s, decisions: log, slope: slope(hz: hz, db: db) ?? targetSlope)
    }

    /// The whole auto-mix for one project. Auditions can render the same plan without saving it.
    @discardableResult
    public static func run(_ project: Project, worker: WorkerClient, ffmpeg: String?, profile: LoudnessProfile,
                           album: MixPlan.AlbumTone? = nil, prepared: Prepared? = nil, savePlan: Bool = true,
                           progress: (Double, String) -> Void = { _, _ in }, log: (String) -> Void = { _ in }) throws -> MixPlan {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stemforge-mix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        progress(0.02, "Applying the rules")
        let prep = try prepared ?? prepare(project, worker: worker, tmp: tmp)
        let a = prep.analysis
        let groups = project.file.stems.map(\.group)
        // Auto-Mix and the audio callback can run concurrently over the same stems.
        // Their engines must have separate playheads, filter state and scratch buffers.
        let mixer = Mixer(sharing: project.mixer)
        let target = album?.slopeDBPerOctave ?? targetSlope
        let ex = excerpt(a)
        var codecCheck: MixPlan.CodecCheck?
        var trebleScale = 1.0
        var provisionalMaster: MixSettings.MasterSettings?

        func build(_ scale: Double) -> (MixSettings, [MixDecision]) {
            var (s, d) = rules(analysis: a, groups: groups, trebleScale: scale)
            let aac = profile.checkedCodecs.contains("aac_128") ? a.translation.codec : nil
            masterTone(slope: prep.slope, target: target, album: album != nil, codec: aac, trebleScale: scale, into: &s) { c, t in
                d.append(MixDecision(id: "master.\(c).\(d.count)", target: "master", control: c, text: t))
            }
            return (s, d)
        }

        /// Glue, drive and limiter for the profile, by measurement.
        func master(_ settings: inout MixSettings, _ decisions: inout [MixDecision], final: Bool,
                    from start: MixSettings.MasterSettings? = nil) -> Loudness {
            settings.master.compressor = start?.compressor ?? .init(thresholdDB: ((a.tracks["mix"]?.summary.lufsIntegrated ?? -16) + 6).rounded(),
                                                                    ratio: 1.5, kneeDB: 6, attackMS: 30, releaseMS: 200)
            settings.master.limiter = .init(ceilingDBTP: profile.truePeakDBTP, releaseMS: start?.limiter?.releaseMS ?? 120)
            settings.master.driveDB = start?.driveDB ?? (profile.integratedLUFS - (a.tracks["mix"]?.summary.lufsIntegrated ?? profile.integratedLUFS))
            var measured = Loudness()
            var stats = sf_master_stats()
            var tried: [(drive: Double, lufs: Double)] = []
            var plateau: Double?          // the most the limiter gives at this ceiling, when the target is beyond it
            var fastRelease = (settings.master.limiter?.releaseMS ?? 120) < 120
            func renderAndMeasure() -> Double? {
                let out = render(mixer, groups: groups, settings)
                stats = mixer.masterStats
                measured = Loudness.measure(out)
                return measured.integratedLUFS
            }
            for round in 0..<14 {
                guard let i = renderAndMeasure() else { break }
                if start == nil, round < 2, stats.frames > 0 {
                    // gentle glue: about 1 dB of reduction on average
                    let mean = stats.comp_gr_sum_db / Double(stats.frames)
                    if abs(mean - 1) > 0.25 {
                        settings.master.compressor!.thresholdDB = (settings.master.compressor!.thresholdDB + (mean - 1) * 3).rounded()
                        continue
                    }
                }
                let err = profile.integratedLUFS - i
                if abs(err) <= 0.05 { break }
                tried.append((settings.master.driveDB, i))
                var next = settings.master.driveDB + err
                if tried.count >= 2 {
                    // secant: under heavy limiting a dB of drive buys less than a dB of loudness
                    let (d0, l0) = tried[tried.count - 2], (d1, l1) = tried[tried.count - 1]
                    if abs(d1 - d0) > 1e-3 {
                        let slope = (l1 - l0) / (d1 - d0)
                        if err > 0, slope < 0.05 {
                            // saturated: the limiter follows the peaks, more drive only adds reduction
                            if !fastRelease {
                                fastRelease = true
                                settings.master.limiter!.releaseMS = 40
                                tried.removeAll()
                                continue
                            }
                            plateau = l1
                            break
                        }
                        next = d1 + min(12, err / max(slope, 0.05))
                    }
                }
                settings.master.driveDB = (next * 100).rounded() / 100
            }
            if let top = plateau {
                // the least drive that gets within 0.1 LU of what is possible
                let d = tried.filter { $0.lufs >= top - 0.1 }.map(\.drive).min() ?? settings.master.driveDB
                settings.master.driveDB = d
                _ = renderAndMeasure()
            }
            if final {
                let n = Double(max(stats.frames, 1))
                let comp = settings.master.compressor!
                decisions.append(MixDecision(id: "master.compressor.\(decisions.count)", target: "master", control: "compressor",
                    text: "Master: glue compressor, 1.5:1, 30 ms attack, 200 ms release, threshold \(f(comp.thresholdDB, 0)) dB → \(f(stats.comp_gr_sum_db / n)) dB of reduction on average (at most \(f(stats.comp_gr_max_db))), enough to bind the stems without squashing them."))
                let limShare = Double(stats.limiter_active_frames) / n
                var text = "Master: \(profile.name) target \(f(profile.integratedLUFS)) LUFS, ceiling \(f(profile.truePeakDBTP)) dBTP → drive \(signed(settings.master.driveDB)) dB into the true-peak limiter (2 ms lookahead, 4× oversampled detection). It reduces by \(f(stats.limiter_gr_sum_db / n, 2)) dB on average, at most \(f(stats.limiter_gr_max_db)) dB, and acts on \(pct(limShare)) of the song."
                if fastRelease { text += " The limiter's release was shortened to 40 ms to get this loud." }
                if let top = plateau {
                    text += " The target can't be reached: at a \(f(profile.truePeakDBTP)) dBTP ceiling this song tops out at \(f(top)) LUFS, where more drive only adds limiting. Stem Forge stops there rather than clip."
                }
                if stats.limiter_gr_max_db > 6 { text += " That is heavy limiting: the kick and the bass lose some punch at this loudness." }
                if profile.id == "youtube" { text += " YouTube turns louder uploads down to about −14 LUFS anyway, so the headroom stays in the music as punch." }
                decisions.append(MixDecision(id: "master.limiter.\(decisions.count)", target: "master", control: "limiter", text: text))
            }
            return measured
        }

        // Treble moves first, checked against the codecs on the excerpt.
        var (settings, decisions) = build(1)
        if ffmpeg != nil, !profile.checkedCodecs.isEmpty {
            var rounds: [MixPlan.CodecCheck.Round] = []
            var provisional = MixSettings.MasterSettings()
            for round in 0..<3 {
                progress(0.1 + 0.15 * Double(round), "Checking the treble against AAC and Opus")
                var with = settings, without = build(0).0
                if round == 0 {
                    var scratch: [MixDecision] = []
                    _ = master(&with, &scratch, final: false)
                    provisional = with.master
                    provisionalMaster = with.master
                } else {
                    // the same glue, drive and limiter as the first round: the check compares the moves, not the loudness
                    with.master.compressor = provisional.compressor
                    with.master.limiter = provisional.limiter
                    with.master.driveDB = provisional.driveDB
                }
                without.master.compressor = with.master.compressor
                without.master.limiter = with.master.limiter
                without.master.driveDB = with.master.driveDB
                let rw = try measure(worker, render(mixer, groups: groups, with, from: ex.start, seconds: ex.length), ffmpeg: ffmpeg, codec: true, codecs: profile.checkedCodecs, tmp: tmp)
                let ro = try measure(worker, render(mixer, groups: groups, without, from: ex.start, seconds: ex.length), ffmpeg: ffmpeg, codec: true,
                                     codecs: profile.checkedCodecs, tmp: tmp)
                func codecs(_ r: [String: Any], _ key: String) -> [String: Double?] {
                    var out: [String: Double?] = [:]
                    for c in (r["codec"] as? [[String: Any]]) ?? [] where (c["available"] as? Bool) == true {
                        out[c["id"] as? String ?? "?"] = (c[key] as? NSNumber)?.doubleValue
                    }
                    return out
                }
                let dw = codecs(rw, "damage_db"), dwo = codecs(ro, "damage_db")
                let pw = codecs(rw, "pre_echo_share"), pwo = codecs(ro, "pre_echo_share")
                rounds.append(.init(trebleScale: trebleScale, withMoves: dw, withoutMoves: dwo, preEchoWith: pw, preEchoWithout: pwo,
                                    truePeakWith: codecs(rw, "true_peak_dbtp")))
                var worse: [String] = []
                for id in dw.keys.sorted() {
                    guard let d = dw[id] ?? nil, let o = dwo[id] ?? nil else { continue }
                    if d > o + 0.5 { worse.append("\(codecName(id)) codec noise \(f(o)) → \(f(d)) dB") }
                    if let p = pw[id] ?? nil, let po = pwo[id] ?? nil, p > po + 0.05 {
                        worse.append("\(codecName(id)) pre-echo on \(pct(po)) → \(pct(p)) of hits")
                    }
                }
                if worse.isEmpty || round == 2 {
                    if worse.isEmpty {
                        let summary = dw.keys.sorted().compactMap { id -> String? in
                            guard let d = dw[id] ?? nil, let o = dwo[id] ?? nil else { return nil }
                            return "\(codecName(id)) noise \(f(d)) dB (\(f(o)) without them)"
                        }.joined(separator: ", ")
                        decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec",
                            text: "Codec check on \(Int(ex.length)) s from \(Self.time(ex.start)): with the treble and attack moves at \(pct(trebleScale)), the encoded mix is no worse (\(summary)) → kept."))
                    } else {
                        trebleScale = 0
                        (settings, decisions) = build(0)
                        decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec",
                            text: "Codec check: the treble and attack moves still made the encoded mix worse at half strength (\(worse.joined(separator: "; "))) → left out."))
                    }
                    break
                }
                trebleScale /= 2
                (settings, decisions) = build(trebleScale)
                decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec",
                    text: "Codec check: the treble and attack moves made the encoded mix worse (\(worse.joined(separator: "; "))) → backed off to \(pct(trebleScale))."))
            }
            codecCheck = .init(excerptStartS: ex.start, excerptS: ex.length, trebleScale: trebleScale, rounds: rounds)
        } else if profile.checkedCodecs.isEmpty {
            decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec",
                text: "Codec check: none, \(profile.name) is a lossless target. The treble and attack moves stay as the rules set them."))
        } else {
            decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec",
                text: "Codec check: skipped, no ffmpeg (Components → Tools). The treble moves are kept as the rules set them."))
        }

        progress(0.6, "Setting the loudness")
        // starts from where the codec check's search ended, so it settles in a render or two
        let after = master(&settings, &decisions, final: true, from: codecCheck == nil ? nil : provisionalMaster)
        var before = Loudness()
        if let m = a.tracks["mix"]?.summary {
            before = Loudness(integratedLUFS: m.lufsIntegrated, lraLU: m.lraLU, maxShortTermLUFS: nil,
                              truePeakDBTP: m.truePeakDBTP, samplePeakDBFS: m.peakDBFS)
        }
        if let tp = codecCheck?.rounds.last?.truePeakWith, !tp.isEmpty {
            let parts = tp.keys.sorted().compactMap { id -> String? in
                guard let v = tp[id] ?? nil else { return nil }
                return "\(codecName(id)) \(signed(v, 2)) dBTP"
            }
            let over = tp.values.compactMap { $0 }.max() ?? -99
            var text = "After encoding, the peaks of the \(Int(ex.length)) s excerpt land at \(parts.joined(separator: ", ")) (the encoder adds overshoot above the \(f(profile.truePeakDBTP)) dBTP ceiling)."
            if over > 0 { text += " A player that doesn't lower the level could clip slightly; a Custom profile with a −2 dBTP ceiling avoids it." }
            decisions.append(MixDecision(id: "master.codec.\(decisions.count)", target: "master", control: "codec", text: text))
        }
        decisions.append(MixDecision(id: "master.result.\(decisions.count)", target: "master", control: "result",
            text: "Result: \(f(after.integratedLUFS ?? 0)) LUFS (was \(f(before.integratedLUFS ?? 0))), true peak \(f(after.truePeakDBTP ?? 0)) dBTP (was \(f(before.truePeakDBTP ?? 0))), loudness range \(f(after.lraLU ?? 0)) LU (was \(f(before.lraLU ?? 0)))."))
        progress(0.98, savePlan ? "Saving" : "Finishing")
        let plan = MixPlan(analysisKey: a.key, profile: profile, settings: settings, decisions: decisions,
                           before: before, after: after, codecCheck: codecCheck, album: album)
        if savePlan { try project.save(mix: plan) }
        for d in decisions { log(d.text) }
        return plan
    }

    /// Album mode: one loudness target and one tonal balance for every
    /// track. Each track's own stem rules stay its own; the master tilt
    /// steers every track to the album's average spectral slope.
    public static func album(_ projects: [Project], worker: WorkerClient, ffmpeg: String?, profile: LoudnessProfile,
                             progress: (Double, String) -> Void = { _, _ in }, log: (String) -> Void = { _ in }) throws -> [MixPlan] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stemforge-album-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var prepared: [Prepared] = []
        for (i, p) in projects.enumerated() {
            progress(Double(i) / Double(projects.count) * 0.2, "Measuring \(p.folder.lastPathComponent)")
            prepared.append(try prepare(p, worker: worker, tmp: tmp))
        }
        let mean = prepared.map(\.slope).reduce(0, +) / Double(max(prepared.count, 1))
        let tone = MixPlan.AlbumTone(slopeDBPerOctave: (mean * 100).rounded() / 100, tracks: projects.count)
        log("Album: \(projects.count) tracks; spectral slopes " + prepared.map { f($0.slope, 2) }.joined(separator: ", ")
            + " dB/octave → shared target \(f(tone.slopeDBPerOctave, 2)); loudness \(f(profile.integratedLUFS)) LUFS for every track.")
        var plans: [MixPlan] = []
        for (i, p) in projects.enumerated() {
            let base = 0.2 + 0.8 * Double(i) / Double(projects.count)
            plans.append(try run(p, worker: worker, ffmpeg: ffmpeg, profile: profile, album: tone, prepared: prepared[i],
                                 progress: { fr, st in progress(base + fr * 0.8 / Double(projects.count), "\(p.folder.lastPathComponent): \(st)") },
                                 log: { log("\(p.folder.lastPathComponent): \($0)") }))
        }
        return plans
    }

    static func codecName(_ id: String) -> String {
        ["aac_128": "AAC 128k", "opus_160": "Opus 160k", "mp3_320": "MP3 320k"][id] ?? id
    }

    static func time(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

extension Project {
    public var mixURL: URL { folder.appendingPathComponent(MixPlan.fileName) }

    public func save(mix: MixPlan) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(mix).write(to: mixURL, options: .atomic)
    }

    public func loadMix() throws -> MixPlan? {
        guard FileManager.default.fileExists(atPath: mixURL.path) else { return nil }
        return try JSONDecoder().decode(MixPlan.self, from: Data(contentsOf: mixURL))
    }
}
