import Foundation
import SFCore

/// Owns the stems' samples and one sfcore engine. The live output and the
/// offline export both drive this same engine through `sf_engine_render`.
public final class Mixer: @unchecked Sendable {
    public let sampleRate: Double
    public private(set) var names: [String] = []
    let engine: OpaquePointer

    // Stems are copied into stable, manually managed storage, because the
    // core keeps raw pointers to them for as long as the engine lives.
    private var storage: [(UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>, Int)] = []

    private let owner: Mixer?          // a clone renders from its owner's storage

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        engine = sf_engine_create(sampleRate)!
        owner = nil
    }

    /// A second engine over the same stems (no copy), for rendering on
    /// another thread while this one plays.
    public init(sharing other: Mixer) {
        sampleRate = other.sampleRate
        engine = sf_engine_create(sampleRate)!
        owner = other
        names = other.names
        for (l, r, n) in other.storage { sf_engine_add_stem(engine, l, r, UInt64(n)) }
    }

    deinit {
        sf_engine_destroy(engine)
        if let (l, r) = altStorage { l.deallocate(); r.deallocate() }
        if owner == nil { for (l, r, _) in storage { l.deallocate(); r.deallocate() } }
    }

    public var length: Int { Int(sf_engine_length(engine)) }
    public var stemCount: Int { names.count }

    @discardableResult
    public func addStem(_ name: String, _ buffer: StereoBuffer) -> Int {
        precondition(buffer.sampleRate == sampleRate, "stem \(name) is \(buffer.sampleRate) Hz, mixer is \(sampleRate) Hz")
        let n = buffer.frames
        let l = UnsafeMutablePointer<Float>.allocate(capacity: max(n, 1))
        let r = UnsafeMutablePointer<Float>.allocate(capacity: max(n, 1))
        buffer.left.withUnsafeBufferPointer { l.initialize(from: $0.baseAddress!, count: n) }
        buffer.right.withUnsafeBufferPointer { r.initialize(from: $0.baseAddress!, count: n) }
        storage.append((l, r, n))
        names.append(name)
        return Int(sf_engine_add_stem(engine, l, r, UInt64(n)))
    }

    public func setParams(_ stem: Int, _ params: sf_stem_params) {
        var p = params
        sf_engine_set_stem_params(engine, Int32(stem), &p)
    }

    public func setMaster(_ params: sf_master_params) {
        var p = params
        sf_engine_set_master_params(engine, &p)
    }

    public func reset(playhead: Int = 0) { sf_engine_reset(engine, UInt64(playhead)) }

    // MARK: Listening (monitoring only; never in renderOffline)

    public enum Source: Int32, Sendable { case processed = 0, original = 1, alt = 2 }

    /// What the live output plays, at what gain (crossfaded over 15 ms).
    public func setListen(_ source: Source, gainDB: Double) { sf_engine_set_listen(engine, source.rawValue, gainDB) }

    private var altStorage: (UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>)?

    /// The alternative source (a codec round-trip). Stop the live output first.
    public func setAlt(_ buffer: StereoBuffer?) {
        sf_engine_set_alt_source(engine, nil, nil, 0)
        if let (l, r) = altStorage { l.deallocate(); r.deallocate(); altStorage = nil }
        guard let b = buffer, b.frames > 0 else { return }
        let l = UnsafeMutablePointer<Float>.allocate(capacity: b.frames)
        let r = UnsafeMutablePointer<Float>.allocate(capacity: b.frames)
        b.left.withUnsafeBufferPointer { l.initialize(from: $0.baseAddress!, count: b.frames) }
        b.right.withUnsafeBufferPointer { r.initialize(from: $0.baseAddress!, count: b.frames) }
        altStorage = (l, r)
        sf_engine_set_alt_source(engine, l, r, UInt64(b.frames))
    }

    public var hasAlt: Bool { altStorage != nil }

    public func setMonitor(_ params: sf_monitor_params) {
        var p = params
        sf_engine_set_monitor(engine, &p)
    }

    public func setTone(_ tone: WholeMixTone) {
        var params = tone.core
        sf_engine_set_tone(engine, &params)
    }

    public var meters: sf_meters {
        var m = sf_meters()
        sf_engine_meters(engine, &m)
        return m
    }

    public var integratedLUFS: Double? {
        let v = sf_engine_integrated_lufs(engine)
        return v <= -998 ? nil : v
    }

    public func resetMeters() { sf_engine_reset_meters(engine) }

    /// -1: the master (pre: raw stem sum, post: processed master); -2: off.
    public func setTap(_ stem: Int) { sf_engine_set_tap(engine, Int32(stem)) }

    public func readTap(into pre: inout [Float], _ post: inout [Float]) -> Int {
        let n = min(pre.count, post.count)
        return pre.withUnsafeMutableBufferPointer { a in
            post.withUnsafeMutableBufferPointer { b in
                Int(sf_engine_read_tap(engine, a.baseAddress, b.baseAddress, UInt32(n)))
            }
        }
    }

    /// Peak of the raw stem sum in `buckets` equal slices, for a waveform.
    public func overview(buckets: Int) -> [Float] {
        guard length > 0, buckets > 0 else { return [] }
        var out = [Float](repeating: 0, count: buckets)
        let per = Double(length) / Double(buckets)
        for b in 0..<buckets {
            let a = Int(Double(b) * per), z = min(length, Int(Double(b + 1) * per))
            var peak: Float = 0
            var i = a
            while i < z {
                var l: Float = 0, r: Float = 0
                for (sl, sr, n) in (owner?.storage ?? storage) where i < n { l += sl[i]; r += sr[i] }
                peak = max(peak, abs(l), abs(r))
                i += max(1, (z - a) / 256)          // a sampled peak is plenty for a picture
            }
            out[b] = peak
        }
        return out
    }

    /// Frames the core's output lags its input internally (the limiter's
    /// lookahead); the core primes them on reset, so hosts never see it.
    public var latency: Int { Int(sf_engine_latency(engine)) }

    public var masterStats: sf_master_stats {
        var s = sf_master_stats()
        sf_engine_master_stats(engine, &s)
        return s
    }

    public func resetMasterStats() { sf_engine_reset_master_stats(engine) }

    public var playhead: Int { Int(sf_engine_playhead(engine)) }

    /// Every processor bypassed and every fader at 0 dB, with only the given
    /// stems muted: Phase 1's listening mode.
    public func setBypassed(muted: Set<Int> = []) {
        for i in 0..<stemCount {
            var p = sf_stem_params.defaults
            p.mute = muted.contains(i) ? 1 : 0
            setParams(i, p)
        }
        setMaster(.defaults)
    }

    public func resetStats() { sf_engine_reset_stats(engine) }

    public var stats: sf_render_stats {
        var s = sf_render_stats()
        sf_engine_stats(engine, &s)
        return s
    }

    /// Capture every rendered frame into preallocated storage (for the null test).
    public func beginCapture(frames: Int) -> Capture {
        let c = Capture(frames: frames)
        sf_engine_set_capture(engine, c.left, c.right, UInt64(frames))
        return c
    }

    public func endCapture() { sf_engine_set_capture(engine, nil, nil, 0) }

    public var captured: Int { Int(sf_engine_captured(engine)) }

    /// The offline export: the same mix the audio thread plays, without the
    /// listening section, in bigger blocks, as fast as the CPU allows.
    public func renderOffline(frames: Int, blockSize: Int = 8192) -> StereoBuffer {
        var l = [Float](repeating: 0, count: frames), r = [Float](repeating: 0, count: frames)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                var done = 0
                while done < frames {
                    let n = min(blockSize, frames - done)
                    sf_engine_render_export(engine, lp.baseAddress! + done, rp.baseAddress! + done, UInt32(n))
                    done += n
                }
            }
        }
        return StereoBuffer(left: l, right: r, sampleRate: sampleRate)
    }

    /// Drives the live entry point the way an audio device does, in the given
    /// block sizes (cycled): returns what is heard and what the export path
    /// would have written (the capture), for the preview-against-export test.
    public func renderLive(frames: Int, blocks: [Int] = [256]) -> (heard: StereoBuffer, exported: StereoBuffer) {
        let cap = beginCapture(frames: frames)
        var l = [Float](repeating: 0, count: frames), r = [Float](repeating: 0, count: frames)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                var done = 0, k = 0
                while done < frames {
                    let n = min(max(1, blocks[k % blocks.count]), frames - done)
                    sf_engine_render(engine, lp.baseAddress! + done, rp.baseAddress! + done, UInt32(n))
                    done += n; k += 1
                }
            }
        }
        endCapture()
        return (StereoBuffer(left: l, right: r, sampleRate: sampleRate), cap.buffer(sampleRate: sampleRate))
    }

    public final class Capture: @unchecked Sendable {
        public let frames: Int
        let left: UnsafeMutablePointer<Float>
        let right: UnsafeMutablePointer<Float>
        init(frames: Int) {
            self.frames = frames
            left = .allocate(capacity: frames)
            right = .allocate(capacity: frames)
            left.initialize(repeating: 0, count: frames)
            right.initialize(repeating: 0, count: frames)
        }
        deinit { left.deallocate(); right.deallocate() }
        public func buffer(sampleRate: Double, count: Int? = nil) -> StereoBuffer {
            let n = min(count ?? frames, frames)
            return StereoBuffer(left: Array(UnsafeBufferPointer(start: left, count: n)),
                                right: Array(UnsafeBufferPointer(start: right, count: n)),
                                sampleRate: sampleRate)
        }
    }
}

public extension sf_master_params {
    static var defaults: sf_master_params {
        var p = sf_master_params()
        sf_master_params_default(&p)
        return p
    }

    mutating func setBand(_ index: Int, _ type: sf_eq_type, _ freq: Double, _ gainDb: Double = 0, q: Double = 0.707) {
        let band = sf_eq_band(type: Int32(type.rawValue), freq_hz: freq, gain_db: gainDb, q: q)
        withUnsafeMutablePointer(to: &eq) { tuple in
            tuple.withMemoryRebound(to: sf_eq_band.self, capacity: Int(SF_MAX_EQ_BANDS)) { $0[index] = band }
        }
    }
}

public struct Loudness: Codable, Sendable, Equatable {
    public var integratedLUFS: Double?
    public var lraLU: Double?
    public var maxShortTermLUFS: Double?
    public var truePeakDBTP: Double?
    public var samplePeakDBFS: Double?

    /// BS.1770 / R 128 through the core (the same definitions as the worker's analysis).
    public static func measure(_ b: StereoBuffer) -> Loudness {
        var m = sf_loudness()
        b.left.withUnsafeBufferPointer { l in
            b.right.withUnsafeBufferPointer { r in
                sf_measure_loudness(l.baseAddress, r.baseAddress, UInt64(b.frames), b.sampleRate, &m)
            }
        }
        func v(_ x: Double) -> Double? { x <= -998 ? nil : x }
        return Loudness(integratedLUFS: v(m.integrated_lufs), lraLU: v(m.lra_lu), maxShortTermLUFS: v(m.max_short_term_lufs),
                        truePeakDBTP: v(m.true_peak_dbtp), samplePeakDBFS: v(m.sample_peak_dbfs))
    }
}

public extension sf_stem_params {
    mutating func setDyn(_ index: Int, _ band: sf_dyn_band) {
        withUnsafeMutablePointer(to: &dyn) { tuple in
            tuple.withMemoryRebound(to: sf_dyn_band.self, capacity: Int(SF_MAX_DYN_BANDS)) { $0[index] = band }
        }
    }

    func dynBand(_ index: Int) -> sf_dyn_band {
        var d = dyn
        return withUnsafePointer(to: &d) { $0.withMemoryRebound(to: sf_dyn_band.self, capacity: Int(SF_MAX_DYN_BANDS)) { $0[index] } }
    }

    func eqBand(_ index: Int) -> sf_eq_band {
        var e = eq
        return withUnsafePointer(to: &e) { $0.withMemoryRebound(to: sf_eq_band.self, capacity: Int(SF_MAX_EQ_BANDS)) { $0[index] } }
    }

    static var defaults: sf_stem_params {
        var p = sf_stem_params()
        sf_stem_params_default(&p)
        return p
    }

    mutating func setBand(_ index: Int, _ type: sf_eq_type, _ freq: Double, _ gainDb: Double = 0, q: Double = 0.707) {
        let band = sf_eq_band(type: Int32(type.rawValue), freq_hz: freq, gain_db: gainDb, q: q)
        withUnsafeMutablePointer(to: &eq) { tuple in
            tuple.withMemoryRebound(to: sf_eq_band.self, capacity: Int(SF_MAX_EQ_BANDS)) { $0[index] = band }
        }
    }
}
