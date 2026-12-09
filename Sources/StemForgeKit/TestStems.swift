import Foundation
import SFCore

/// Six synthetic stems for the Phase 0 spike, so it runs before any real Suno
/// material is involved. Generated once and written as 32-bit float WAVs; the
/// Linux run reads the same files, so both platforms process identical input
/// (sin() itself differs by an ulp between Apple's libm and glibc).
public enum TestStems {
    public static let names = ["kick", "bass", "hats", "snare", "pad", "lead"]

    public static func generate(seconds: Double = 20, sampleRate: Double = 48000) -> [(String, StereoBuffer)] {
        let n = Int(seconds * sampleRate)
        let fs = sampleRate
        let beat = 0.5  // 120 bpm
        var rng: UInt64 = 0x9E37_79B9_7F4A_7C15
        func noise() -> Double {  // xorshift64*, deterministic
            rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27
            return Double((rng &* 2_685_821_657_736_338_717) >> 11) / Double(1 << 53) * 2 - 1
        }
        func make(_ f: (Int, Double) -> (Double, Double)) -> StereoBuffer {
            var l = [Float](repeating: 0, count: n), r = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let (a, b) = f(i, Double(i) / fs)
                l[i] = Float(a); r[i] = Float(b)
            }
            return StereoBuffer(left: l, right: r, sampleRate: fs)
        }
        let bassNotes = [55.0, 55.0, 73.42, 65.41]  // A1 A1 D2 C2, one per bar
        let chords: [[Double]] = [[220, 261.63, 329.63], [220, 261.63, 329.63], [293.66, 349.23, 440], [261.63, 329.63, 392]]
        let leadNotes = [440.0, 493.88, 523.25, 587.33, 523.25, 493.88, 440, 392]

        let kick = make { _, t in
            let ph = t.truncatingRemainder(dividingBy: beat)
            let f = 45 + 110 * exp(-ph * 30)
            let v = 0.9 * sin(2 * .pi * f * ph) * exp(-ph * 9)
            return (v, v)
        }
        var bassPhase = 0.0
        let bass = make { _, t in
            let bar = Int(t / (beat * 4)) % 4
            bassPhase += bassNotes[bar] / fs
            let p = bassPhase.truncatingRemainder(dividingBy: 1)
            var v = 0.0
            for h in 1...6 { v += sin(2 * .pi * Double(h) * p) / Double(h) }
            let gate = (t / (beat / 2)).truncatingRemainder(dividingBy: 1) < 0.8 ? 1.0 : 0.3
            return (0.35 * v * gate, 0.35 * v * gate)
        }
        var hpL = 0.0, hpR = 0.0, lastL = 0.0, lastR = 0.0
        let hats = make { _, t in
            let ph = t.truncatingRemainder(dividingBy: beat / 2)
            let env = exp(-ph * 60)
            let a = noise(), b = noise()
            hpL = 0.6 * (hpL + a - lastL); lastL = a
            hpR = 0.6 * (hpR + b - lastR); lastR = b
            return (0.25 * hpL * env, 0.25 * hpR * env)
        }
        let snare = make { _, t in
            let ph = (t + beat).truncatingRemainder(dividingBy: beat * 2)
            let env = exp(-ph * 18)
            let v = (0.5 * noise() + 0.4 * sin(2 * .pi * 185 * ph)) * env
            return (0.6 * v, 0.6 * v)
        }
        let pad = make { _, t in
            let bar = Int(t / (beat * 4)) % 4
            var l = 0.0, r = 0.0
            for f in chords[bar] {
                l += sin(2 * .pi * f * 0.997 * t)
                r += sin(2 * .pi * f * 1.003 * t)
            }
            return (0.12 * l, 0.12 * r)
        }
        var leadPhase = 0.0
        let lead = make { _, t in
            let step = Int(t / beat) % leadNotes.count
            let vib = 1 + 0.006 * sin(2 * .pi * 5.5 * t)
            leadPhase += leadNotes[step] * vib / fs
            let p = leadPhase.truncatingRemainder(dividingBy: 1)
            let saw = 2 * p - 1
            let env = min(1, t.truncatingRemainder(dividingBy: beat) * 40)
            return (0.22 * saw * env, 0.22 * saw * env)
        }
        return zip(names, [kick, bass, hats, snare, pad, lead]).map { ($0, $1) }
    }

    /// A plausible chain on every stem: EQ (high-pass plus a few bands) and a
    /// compressor, so the spike exercises both processors on all six.
    public static func spikeParams(for name: String) -> sf_stem_params {
        var p = sf_stem_params.defaults
        p.comp.enabled = 1
        switch name {
        case "kick":
            p.setBand(0, SF_EQ_HIGH_PASS, 30)
            p.setBand(1, SF_EQ_PEAK, 60, 3, q: 1.2)
            p.setBand(2, SF_EQ_PEAK, 350, -4, q: 1.5)
            p.setBand(3, SF_EQ_HIGH_SHELF, 4000, 2)
            p.comp = sf_compressor(enabled: 1, threshold_db: -14, ratio: 4, knee_db: 6, attack_ms: 8, release_ms: 90, makeup_db: 2)
        case "bass":
            p.setBand(0, SF_EQ_HIGH_PASS, 28)
            p.setBand(1, SF_EQ_PEAK, 110, 2, q: 0.9)
            p.setBand(2, SF_EQ_PEAK, 250, -3, q: 1.2)
            p.comp = sf_compressor(enabled: 1, threshold_db: -18, ratio: 3, knee_db: 6, attack_ms: 15, release_ms: 120, makeup_db: 3)
            p.gain_db = -1
        case "hats":
            p.setBand(0, SF_EQ_HIGH_PASS, 400)
            p.setBand(1, SF_EQ_HIGH_SHELF, 9000, -2)
            p.comp = sf_compressor(enabled: 1, threshold_db: -24, ratio: 2, knee_db: 6, attack_ms: 2, release_ms: 60, makeup_db: 0)
            p.pan = 0.3
        case "snare":
            p.setBand(0, SF_EQ_HIGH_PASS, 90)
            p.setBand(1, SF_EQ_PEAK, 200, 2, q: 1)
            p.setBand(2, SF_EQ_PEAK, 3500, 3, q: 1.4)
            p.comp = sf_compressor(enabled: 1, threshold_db: -16, ratio: 4, knee_db: 4, attack_ms: 4, release_ms: 100, makeup_db: 2)
        case "pad":
            p.setBand(0, SF_EQ_HIGH_PASS, 150)
            p.setBand(1, SF_EQ_PEAK, 300, -3, q: 1)
            p.setBand(2, SF_EQ_PEAK, 2500, -2, q: 1.2)
            p.comp = sf_compressor(enabled: 1, threshold_db: -22, ratio: 2, knee_db: 8, attack_ms: 30, release_ms: 250, makeup_db: 1)
            p.gain_db = -3
        default:  // lead
            p.setBand(0, SF_EQ_HIGH_PASS, 180)
            p.setBand(1, SF_EQ_PEAK, 400, -2, q: 1.2)
            p.setBand(2, SF_EQ_PEAK, 3000, 2.5, q: 1)
            p.setBand(3, SF_EQ_LOW_PASS, 12000, 0, q: 0.707)
            p.comp = sf_compressor(enabled: 1, threshold_db: -20, ratio: 3, knee_db: 6, attack_ms: 5, release_ms: 150, makeup_db: 2)
            p.pan = -0.2
        }
        return p
    }

    public static func write(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, buf) in generate() {
            try WAV.writeFloat(buf, to: folder.appendingPathComponent("\(name).wav"))
        }
    }

    /// Loads a stem folder into a mixer with the spike chain on every stem.
    public static func loadMixer(from folder: URL) throws -> Mixer {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard let first = files.first else { throw WAVError.unsupported("no WAV files in \(folder.path)") }
        let rate = try WAV.read(first).sampleRate
        let mixer = Mixer(sampleRate: rate)
        for f in files {
            let name = f.deletingPathExtension().lastPathComponent
            let idx = mixer.addStem(name, try WAV.read(f))
            mixer.setParams(idx, spikeParams(for: name))
        }
        mixer.reset()
        return mixer
    }
}
