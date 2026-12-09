import Foundation
import Testing
@testable import StemForgeKit
import SFCore

/// Phase 3's processors: determinism, the limiter's ceiling, the meter.
@Suite struct ProcessorTests {
    static let fs = 48000.0

    /// Every Phase 3 processor on, keyed across stems, plus the master bus.
    static func fullChain(_ mixer: Mixer, names: [String]) {
        let kick = names.firstIndex(of: "kick")!, bass = names.firstIndex(of: "bass")!, lead = names.firstIndex(of: "lead")!
        for (i, n) in names.enumerated() {
            var p = TestStems.spikeParams(for: n)
            switch n {
            case "bass":
                p.mono_below_hz = 120
                p.harmonics = sf_harmonics(enabled: 1, cutoff_hz: 120, amount: 0.4, second: 0.6)
                p.setDyn(0, sf_dyn_band(shape: Int32(SF_DYN_WIDE.rawValue), freq_hz: 0, q: 1, key_stem: Int32(kick), key_freq_hz: 80, key_q: 0.7,
                                        threshold_db: -30, ratio: 20, max_cut_db: 4, attack_ms: 2, release_ms: 90))
            case "kick":
                p.transient = sf_transient(enabled: 1, attack: 0.6, sustain: -0.2, max_db: 6)
            case "pad":
                p.setDyn(0, sf_dyn_band(shape: Int32(SF_DYN_BAND.rawValue), freq_hz: 2200, q: 0.6, key_stem: Int32(lead), key_freq_hz: 2200, key_q: 0.6,
                                        threshold_db: -40, ratio: 3, max_cut_db: 4, attack_ms: 10, release_ms: 150))
                p.setDyn(1, sf_dyn_band(shape: Int32(SF_DYN_BAND.rawValue), freq_hz: 180, q: 0.7, key_stem: Int32(bass), key_freq_hz: 180, key_q: 0.7,
                                        threshold_db: -40, ratio: 3, max_cut_db: 3, attack_ms: 10, release_ms: 150))
            case "lead":
                p.setDyn(0, sf_dyn_band(shape: Int32(SF_DYN_BAND.rawValue), freq_hz: 7000, q: 1, key_stem: -1, key_freq_hz: 7000, key_q: 1,
                                        threshold_db: -40, ratio: 4, max_cut_db: 6, attack_ms: 1, release_ms: 60))
            default: break
            }
            mixer.setParams(i, p)
        }
        var m = sf_master_params.defaults
        m.setBand(0, SF_EQ_LOW_SHELF, 150, -1, q: 0.5)
        m.setBand(1, SF_EQ_PEAK, 4000, 1, q: 0.7)
        m.comp = sf_compressor(enabled: 1, threshold_db: -16, ratio: 1.5, knee_db: 6, attack_ms: 30, release_ms: 200, makeup_db: 0)
        m.drive_db = 9
        m.limiter = sf_limiter(enabled: 1, ceiling_dbtp: -1, release_ms: 120)
        mixer.setMaster(m)
    }

    static func mixer(seconds: Double = 3) -> (Mixer, [String]) {
        let mixer = Mixer(sampleRate: fs)
        var names: [String] = []
        for (n, b) in TestStems.generate(seconds: seconds) { mixer.addStem(n, b); names.append(n) }
        return (mixer, names)
    }

    @Test func fullChainIsBlockSizeIndependent() {
        let (mixer, names) = Self.mixer()
        Self.fullChain(mixer, names: names)
        var renders: [StereoBuffer] = []
        for block in [1, 37, 256, 513, 8192] {
            mixer.reset()
            renders.append(mixer.renderOffline(frames: mixer.length, blockSize: block))
        }
        for r in renders.dropFirst() { #expect(NullTest.compare(renders[0], r).identicalBits) }
    }

    /// A limiter that never has to act passes the mix through exactly, at
    /// the same time position: the lookahead is invisible.
    @Test func idleLimiterIsTransparentAndAligned() {
        let (mixer, _) = Self.mixer(seconds: 1)
        mixer.reset()
        let plain = mixer.renderOffline(frames: mixer.length, blockSize: 256)
        var m = sf_master_params.defaults
        m.limiter = sf_limiter(enabled: 1, ceiling_dbtp: 12, release_ms: 100)
        mixer.setMaster(m)
        mixer.reset()
        let limited = mixer.renderOffline(frames: mixer.length, blockSize: 256)
        #expect(mixer.latency > 0)
        #expect(NullTest.compare(plain, limited).identicalBits)
    }

    @Test func limiterHoldsTheCeilingBetweenSamples() {
        let (mixer, names) = Self.mixer(seconds: 4)
        Self.fullChain(mixer, names: names)
        mixer.reset()
        mixer.resetMasterStats()
        let out = mixer.renderOffline(frames: mixer.length)
        let m = Loudness.measure(out)
        let st = mixer.masterStats
        #expect(st.limiter_gr_max_db > 3, "the test drives the limiter hard")
        #expect((m.truePeakDBTP ?? 0) <= -1 + 0.05, "true peak \(m.truePeakDBTP ?? 0), sample peak \(m.samplePeakDBFS ?? 0), GR max \(st.limiter_gr_max_db)")
    }

    /// EBU Tech 3341's first case: a 1 kHz sine at −23 dBFS in both channels
    /// reads −23 LUFS (−20 dBFS, −20 LUFS).
    @Test(arguments: [44100.0, 48000.0, 96000.0]) func meterReadsTheReferenceTone(rate: Double) {
        for level in [-23.0, -20.0] {
            let a = pow(10, level / 20)
            let n = Int(rate * 20)
            let x = (0..<n).map { Float(a * sin(2 * .pi * 1000 * Double($0) / rate)) }
            let m = Loudness.measure(StereoBuffer(left: x, right: x, sampleRate: rate))
            #expect(abs((m.integratedLUFS ?? 0) - level) < 0.05, "\(rate) Hz: \(m.integratedLUFS ?? 0)")
            #expect(abs((m.truePeakDBTP ?? 0) - level) < 0.05, "true peak \(m.truePeakDBTP ?? 0)")
        }
    }
}
