import Foundation
import SFCore

// Phase 4: what the preview needs besides the core. Playback simulations,
// a fast render for loudness, holding the loudness target while you tune,
// a spectrum for the EQ, and the codec round-trip.

/// A playback simulation: an EQ curve (and a fold to mono) in the listening
/// section only, never exported. The curves are deliberately coarse
/// approximations of each kind of playback, for judging a mix's translation,
/// not models of a particular product (D18).
public struct MonitorSim: Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var symbol: String           // an SF Symbol, for the Mac app
    public var about: String
    public var mono: Bool
    public var bands: [MixSettings.EQ]
    public var gainDB: Double

    public var core: sf_monitor_params {
        var p = sf_monitor_params()
        sf_monitor_params_default(&p)
        p.mono = mono ? 1 : 0
        p.gain_db = gainDB
        withUnsafeMutablePointer(to: &p.eq) { t in
            t.withMemoryRebound(to: sf_eq_band.self, capacity: Int(SF_MAX_MONITOR_BANDS)) { b in
                for (i, e) in bands.prefix(Int(SF_MAX_MONITOR_BANDS)).enumerated() { b[i] = e.core }
            }
        }
        return p
    }

    static func hp(_ hz: Double, _ q: Double = 0.707) -> MixSettings.EQ { .init("high_pass", hz, q: q) }
    static func lp(_ hz: Double, _ q: Double = 0.707) -> MixSettings.EQ { .init("low_pass", hz, q: q) }
    static func pk(_ hz: Double, _ g: Double, _ q: Double) -> MixSettings.EQ { .init("peak", hz, gainDB: g, q: q) }
    static func ls(_ hz: Double, _ g: Double) -> MixSettings.EQ { .init("low_shelf", hz, gainDB: g, q: 0.707) }
    static func hs(_ hz: Double, _ g: Double) -> MixSettings.EQ { .init("high_shelf", hz, gainDB: g, q: 0.707) }

    public static let flat = MonitorSim(id: "flat", name: "Flat", symbol: "hifispeaker.2", about: "No simulation: your own speakers or headphones.",
                                        mono: false, bands: [], gainDB: 0)

    public static let all: [MonitorSim] = [
        flat,
        MonitorSim(id: "car", name: "Car Cabin", symbol: "car",
                   about: "A closed cabin lifts everything below about 100 Hz; door woofers add a bump in the low mids; the tweeters, off-axis and behind seats, lose the top.",
                   mono: false, bands: [hp(30), ls(90, 6), pk(180, 2, 1.2), hs(6000, -4)], gainDB: -3),
        MonitorSim(id: "phone", name: "Phone Speaker", symbol: "iphone",
                   about: "One small speaker: mono, nothing below about 500 Hz, a peak near 2.5 kHz, little above 9 kHz.",
                   mono: true, bands: [hp(500), hp(500), pk(2500, 4, 1), lp(9000), lp(9000)], gainDB: 2),
        MonitorSim(id: "laptop", name: "Laptop", symbol: "laptopcomputer",
                   about: "Two small drivers close together: nothing below about 200 Hz, a boxy resonance near 900 Hz, softened top.",
                   mono: false, bands: [hp(200), hp(200), pk(900, 3, 1.4), pk(4000, 2, 1), lp(15000)], gainDB: 1),
        MonitorSim(id: "bluetooth", name: "Bluetooth Box", symbol: "hifispeaker",
                   about: "A mono speaker with a tuned bass port: nothing below about 70 Hz, a bass bump around 110 Hz, a dip in the low mids, the top rolled off.",
                   mono: true, bands: [hp(65), hp(65), pk(110, 5, 1.4), pk(400, -2, 1), lp(14000)], gainDB: -2),
        MonitorSim(id: "earbuds", name: "Earbuds", symbol: "earbuds",
                   about: "Unsealed stock earbuds: weak lows, a peak around 3 kHz and another, narrower one at 7.5 kHz, where sibilance gets sharp.",
                   mono: false, bands: [hp(30), ls(120, -8), pk(3000, 4, 1.2), pk(7500, 3, 2)], gainDB: 2),
    ]

    public static func named(_ id: String) -> MonitorSim { all.first { $0.id == id } ?? flat }
}

/// Renders a whole song fast: the length split into chunks, each rendered on
/// its own engine (sharing the stems) on its own core, each started a few
/// seconds early so its compressors and limiter have settled. For
/// measuring loudness while you tune; the export renders in one pass.
public final class FastRender: @unchecked Sendable {
    let source: Mixer
    let clones: [Mixer]
    let groups: [String]
    let lock = NSLock()
    public let prerollS: Double

    public init(mixer: Mixer, groups: [String], chunks: Int = max(4, 2 * ProcessInfo.processInfo.activeProcessorCount), prerollS: Double = 3) {
        source = mixer
        self.groups = groups
        clones = (0..<chunks).map { _ in Mixer(sharing: mixer) }
        self.prerollS = prerollS
    }

    public convenience init(project: Project) {
        self.init(mixer: project.mixer, groups: project.file.stems.map(\.group))
    }

    public struct Result: Sendable {
        public var buffer: StereoBuffer
        public var stats: sf_master_stats
        public var loudness: Loudness
    }

    public func render(_ settings: MixSettings) -> Result {
        lock.lock(); defer { lock.unlock() }
        let length = source.length, n = clones.count
        var l = [Float](repeating: 0, count: length), r = [Float](repeating: 0, count: length)
        var stats = [sf_master_stats](repeating: sf_master_stats(), count: n)
        let preroll = Int(prerollS * source.sampleRate)
        l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in
                let lb = lp.baseAddress!, rb = rp.baseAddress!
                nonisolated(unsafe) let lout = lb, rout = rb
                stats.withUnsafeMutableBufferPointer { sp in
                    nonisolated(unsafe) let st = sp.baseAddress!
                    DispatchQueue.concurrentPerform(iterations: n) { k in
                        let a = length * k / n, z = length * (k + 1) / n
                        guard z > a else { return }
                        let m = clones[k]
                        settings.apply(to: m, groups: groups)
                        let start = max(0, a - preroll)
                        m.reset(playhead: start)
                        var scratchL = [Float](repeating: 0, count: 8192), scratchR = scratchL
                        var left = a - start
                        while left > 0 {
                            let c = min(8192, left)
                            scratchL.withUnsafeMutableBufferPointer { x in scratchR.withUnsafeMutableBufferPointer { y in
                                sf_engine_render_export(m.engine, x.baseAddress!, y.baseAddress!, UInt32(c)) } }
                            left -= c
                        }
                        m.resetMasterStats()
                        var done = a
                        while done < z {
                            let c = min(8192, z - done)
                            sf_engine_render_export(m.engine, lout + done, rout + done, UInt32(c))
                            done += c
                        }
                        st[k] = m.masterStats
                    }
                }
            }
        }
        var total = sf_master_stats()
        for s in stats {
            total.frames += s.frames
            total.comp_gr_sum_db += s.comp_gr_sum_db
            total.comp_gr_max_db = max(total.comp_gr_max_db, s.comp_gr_max_db)
            total.limiter_gr_sum_db += s.limiter_gr_sum_db
            total.limiter_gr_max_db = max(total.limiter_gr_max_db, s.limiter_gr_max_db)
            total.limiter_active_frames += s.limiter_active_frames
        }
        let buffer = StereoBuffer(left: l, right: r, sampleRate: source.sampleRate)
        return Result(buffer: buffer, stats: total, loudness: Loudness.measure(buffer))
    }

    /// The original (every processor bypassed, faders at 0 dB), measured once.
    public func originalLoudness() -> Loudness {
        render(MixSettings()).loudness
    }
}

/// Holding the loudness target while you tune: the drive into the limiter
/// is searched (secant steps) until the master measures the target; when
/// the limiter tops out first, it stops at the least drive that gets within
/// 0.1 LU of the most this song can give, rather than clip (as D17).
public enum LoudnessFit {
    public struct Result: Sendable {
        public var driveDB: Double
        public var render: FastRender.Result
        public var plateauLUFS: Double?
        public var rounds: Int
    }

    public static func fit(_ settings: MixSettings, target: Double, renderer: FastRender, cancelled: () -> Bool = { false }) -> Result {
        var s = settings
        var tried: [(drive: Double, lufs: Double)] = []
        var last = renderer.render(s)
        var plateau: Double?
        var rounds = 1
        for _ in 0..<10 {
            if cancelled() { break }
            guard let i = last.loudness.integratedLUFS else { break }
            let err = target - i
            if abs(err) <= 0.05 { break }
            tried.append((s.master.driveDB, i))
            var next = s.master.driveDB + err
            if tried.count >= 2 {
                let (d0, l0) = tried[tried.count - 2], (d1, l1) = tried[tried.count - 1]
                if abs(d1 - d0) > 1e-3 {
                    let slope = (l1 - l0) / (d1 - d0)
                    if err > 0, slope < 0.05 { plateau = l1; break }
                    next = d1 + min(12, err / max(slope, 0.05))
                }
            }
            s.master.driveDB = min(30, (next * 100).rounded() / 100)
            last = renderer.render(s)
            rounds += 1
        }
        if let top = plateau, !cancelled() {
            let d = tried.filter { $0.lufs >= top - 0.1 }.map(\.drive).min() ?? s.master.driveDB
            if d != s.master.driveDB { s.master.driveDB = d; last = renderer.render(s); rounds += 1 }
        }
        return Result(driveDB: s.master.driveDB, render: last, plateauLUFS: plateau, rounds: rounds)
    }
}

/// One background lane for a desk operation. New input supersedes queued
/// work and lets an in-flight operation stop without blocking the UI.
public final class LatestPreviewWork: @unchecked Sendable {
    public final class Request: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private var interrupt: (@Sendable () -> Void)?

        public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

        public func checkCancellation() throws {
            if isCancelled { throw CancellationError() }
        }

        fileprivate func setInterrupt(_ action: (@Sendable () -> Void)?) {
            lock.lock()
            let runNow = stopped
            if !runNow { interrupt = action }
            lock.unlock()
            if runNow { action?() }
        }

        fileprivate func cancel() {
            lock.lock()
            stopped = true
            let action = interrupt
            interrupt = nil
            lock.unlock()
            action?()
        }
    }

    private let queue: DispatchQueue
    // Controlled by the desk on its UI thread.
    private var current: Request?

    public init(label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    public func cancel() {
        current?.cancel()
        current = nil
    }

    public func submit<T: Sendable>(delay: DispatchTimeInterval = .milliseconds(0),
                                    work: @escaping @Sendable (Request) throws -> T,
                                    completion: @escaping @Sendable (Request, Result<T, Error>) -> Void) {
        cancel()
        let request = Request()
        current = request
        queue.asyncAfter(deadline: .now() + delay) {
            guard !request.isCancelled else { return }
            let result = Result { try work(request) }
            if !request.isCancelled { completion(request, result) }
        }
    }
}

/// Magnitude spectrum of a block (Hann window, radix-2 FFT), in dB where a
/// full-scale sine reads 0. Portable, so the Linux app can use it too.
public final class SpectrumAnalyzer: @unchecked Sendable {
    public let size: Int
    let window: [Double]
    let cosT: [Double], sinT: [Double]
    let bitrev: [Int]
    var re: [Double], im: [Double]

    public init(size: Int = 4096) {
        precondition(size > 1 && size & (size - 1) == 0)
        self.size = size
        window = (0..<size).map { 0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size)) }
        cosT = (0..<size / 2).map { cos(2 * Double.pi * Double($0) / Double(size)) }
        sinT = (0..<size / 2).map { -sin(2 * Double.pi * Double($0) / Double(size)) }
        let bits = size.trailingZeroBitCount
        bitrev = (0..<size).map { i in
            var r = 0, x = i
            for _ in 0..<bits { r = (r << 1) | (x & 1); x >>= 1 }
            return r
        }
        re = [Double](repeating: 0, count: size)
        im = re
    }

    /// `size / 2` bins; bin k is at k·rate/size Hz.
    public func db(_ x: [Float]) -> [Float] {
        let n = size
        for i in 0..<n {
            let v = i < x.count ? Double(x[x.count - min(x.count, n) + i]) : 0
            re[bitrev[i]] = v * window[i]
            im[bitrev[i]] = 0
        }
        var len = 2
        while len <= n {
            let half = len / 2, step = n / len
            var start = 0
            while start < n {
                for j in 0..<half {
                    let wr = cosT[j * step], wi = sinT[j * step]
                    let a = start + j, b = a + half
                    let tr = re[b] * wr - im[b] * wi, ti = re[b] * wi + im[b] * wr
                    re[b] = re[a] - tr; im[b] = im[a] - ti
                    re[a] += tr; im[a] += ti
                }
                start += len
            }
            len <<= 1
        }
        // A full-scale sine gives |X| = n/4 with a Hann window.
        let norm = 4.0 / Double(n)
        return (0..<n / 2).map { k in
            let m = (re[k] * re[k] + im[k] * im[k]).squareRoot() * norm
            return Float(20 * log10(max(m, 1e-9)))
        }
    }
}

/// The codec preview: the processed master through AAC, Opus or MP3 and
/// back, with the user's ffmpeg (D15: run as a separate process, never
/// bundled), lined up with the original so A/B can switch mid-song.
public enum CodecPreview {
    public static let codecs: [(id: String, name: String)] = [("aac_128", "AAC 128k"), ("opus_160", "Opus 160k"), ("mp3_320", "MP3 320k")]

    public struct Result: Sendable {
        public var codec: String
        public var buffer: StereoBuffer
        public var kbps: Double?
        public var truePeakDBTP: Double?
        public var integratedLUFS: Double?
    }

    public static func make(_ master: StereoBuffer, codec: String, worker: WorkerClient, ffmpeg: String, tmp: URL,
                            request: LatestPreviewWork.Request? = nil) throws -> Result {
        let folder = tmp.appendingPathComponent("stemforge-codec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let src = folder.appendingPathComponent("master.wav"), out = folder.appendingPathComponent("decoded.wav")
        try WAV.writeFloat(master, to: src)
        try request?.checkCancellation()
        let timeout = min(300, max(30, Double(master.frames) / master.sampleRate))
        defer { request?.setInterrupt(nil) }
        let r = try worker.call("codec_roundtrip", ["path": src.path, "out": out.path, "codec": codec, "ffmpeg": ffmpeg, "timeout": timeout],
                                onSent: { request?.setInterrupt { worker.terminate() } })
        try request?.checkCancellation()
        let decoded = try WAV.read(out)
        return Result(codec: codec, buffer: decoded, kbps: r["kbps"] as? Double,
                      truePeakDBTP: r["true_peak_dbtp"] as? Double, integratedLUFS: r["lufs_integrated"] as? Double)
    }

    public static func make(_ project: Project, settings: MixSettings, codec: String, preferredFFmpeg: String,
                            request: LatestPreviewWork.Request) throws -> Result {
        guard let ffmpeg = FFmpegInfo.find(preferred: preferredFFmpeg)?.path else {
            throw WorkerClient.Failure(message: "The codec preview needs ffmpeg (Components → Tools).")
        }
        let master = Exporter.render(project, settings)
        try request.checkCancellation()
        // A private worker lets a superseded preview stop without interrupting
        // analysis or export on the application's general-purpose worker.
        let (python, script) = try WorkerClient.locate()
        let worker = try WorkerClient(python: python, script: script)
        return try make(master, codec: codec, worker: worker, ffmpeg: ffmpeg, tmp: FileManager.default.temporaryDirectory, request: request)
    }
}

/// The response of EQ bands, for drawing them: the core's RBJ biquads,
/// evaluated on the unit circle.
public enum EQCurve {
    static func coefficients(_ e: MixSettings.EQ, fs: Double) -> (b: [Double], a: [Double])? {
        let f = min(max(e.hz, 1), fs * 0.49), q = max(e.q, 0.05)
        let w0 = 2 * Double.pi * f / fs, cw = cos(w0), sw = sin(w0), alpha = sw / (2 * q)
        let A = pow(10, e.gainDB / 40)
        var b: [Double], a: [Double]
        switch e.type {
        case "peak":
            b = [1 + alpha * A, -2 * cw, 1 - alpha * A]; a = [1 + alpha / A, -2 * cw, 1 - alpha / A]
        case "low_shelf":
            let s = 2 * A.squareRoot() * alpha
            b = [A * ((A + 1) - (A - 1) * cw + s), 2 * A * ((A - 1) - (A + 1) * cw), A * ((A + 1) - (A - 1) * cw - s)]
            a = [(A + 1) + (A - 1) * cw + s, -2 * ((A - 1) + (A + 1) * cw), (A + 1) + (A - 1) * cw - s]
        case "high_shelf":
            let s = 2 * A.squareRoot() * alpha
            b = [A * ((A + 1) + (A - 1) * cw + s), -2 * A * ((A - 1) + (A + 1) * cw), A * ((A + 1) + (A - 1) * cw - s)]
            a = [(A + 1) - (A - 1) * cw + s, 2 * ((A - 1) - (A + 1) * cw), (A + 1) - (A - 1) * cw - s]
        case "high_pass":
            b = [(1 + cw) / 2, -(1 + cw), (1 + cw) / 2]; a = [1 + alpha, -2 * cw, 1 - alpha]
        case "low_pass":
            b = [(1 - cw) / 2, 1 - cw, (1 - cw) / 2]; a = [1 + alpha, -2 * cw, 1 - alpha]
        default:
            return nil
        }
        return (b.map { $0 / a[0] }, a.map { $0 / a[0] })
    }

    /// dB at each frequency, all bands together.
    public static func response(_ bands: [MixSettings.EQ], fs: Double, at hz: [Double]) -> [Double] {
        let cs = bands.compactMap { coefficients($0, fs: fs) }
        return hz.map { f in
            let w = 2 * Double.pi * f / fs
            var db = 0.0
            for (b, a) in cs {
                // |b0 + b1 e^-jw + b2 e^-2jw| / |1 + a1 e^-jw + a2 e^-2jw|
                let nr = b[0] + b[1] * cos(w) + b[2] * cos(2 * w), ni = -(b[1] * sin(w) + b[2] * sin(2 * w))
                let dr = a[0] + a[1] * cos(w) + a[2] * cos(2 * w), di = -(a[1] * sin(w) + a[2] * sin(2 * w))
                db += 10 * log10(max(nr * nr + ni * ni, 1e-30) / max(dr * dr + di * di, 1e-30))
            }
            return db
        }
    }

    /// Log-spaced frequencies from 20 Hz to 20 kHz.
    public static func frequencies(_ n: Int) -> [Double] {
        (0..<n).map { 20 * pow(1000, Double($0) / Double(n - 1)) }
    }
}
