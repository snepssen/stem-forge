import Foundation
import SFCore

/// Phase 0's three claims, measured in one run:
///   1. six stems through EQ + compressor play live at a 256-frame buffer, glitch-free;
///   2. the offline render nulls against a capture of that live output (≤ −90 dBFS);
///   3. the app talks to the worker process and gets JSON back.
public struct SpikeReport: Codable, Sendable {
    public struct Timing: Codable, Sendable {
        public var calls: UInt64
        public var minFramesPerCall: UInt32
        public var maxFramesPerCall: UInt32
        public var budgetMsAtMaxFrames: Double
        public var maxCallMs: Double
        public var meanCallMs: Double
        public var callsOverBudget: UInt64
        public var dspLoadPercent: Double   // mean render time / real time

        init(_ s: sf_render_stats, sampleRate: Double) {
            calls = s.calls
            minFramesPerCall = s.calls == 0 ? 0 : s.min_frames_per_call
            maxFramesPerCall = s.max_frames_per_call
            budgetMsAtMaxFrames = Double(s.max_frames_per_call) / sampleRate * 1000
            maxCallMs = Double(s.max_call_ns) / 1e6
            meanCallMs = s.calls == 0 ? 0 : Double(s.total_ns) / Double(s.calls) / 1e6
            callsOverBudget = s.over_budget
            dspLoadPercent = s.frames == 0 ? 0 : Double(s.total_ns) / 1e9 / (Double(s.frames) / sampleRate) * 100
        }
    }

    public struct WorkerCheck: Codable, Sendable {
        public var hello: String
        public var roundTripMs: Double
        public var workerPeakDBFS: [Double]
        public var appPeakDBFS: [Double]
        public var agrees: Bool
    }

    public var platform: String
    public var core: String
    public var stems: [String]
    public var sampleRate: Double
    public var frames: Int
    public var live: LiveInfo
    public var liveTiming: Timing
    public var offlineTiming: Timing
    public var liveVsOffline: NullResult
    public var liveVsOffline24bit: NullResult
    public var blockSizeIndependence: NullResult
    public var offlineWAV: String
    public var offlineSHA256: String
    public var liveCaptureSHA256: String
    public var worker: WorkerCheck?
    public var workerError: String?

    public var glitchFree: Bool {
        liveTiming.callsOverBudget == 0 && (live.deviceOverloads ?? 0) == 0
    }
    public var passed: Bool {
        glitchFree && liveVsOffline.passed && liveVsOffline24bit.passed && blockSizeIndependence.identicalBits
            && (worker?.agrees ?? false)
    }
}

public enum Spike {
    public static var platformName: String {
        #if os(macOS)
        let os = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #else
        let os = (try? String(contentsOfFile: "/etc/os-release", encoding: .utf8))?
            .split(separator: "\n").first { $0.hasPrefix("PRETTY_NAME=") }
            .map { $0.dropFirst(12).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) } ?? "Linux"
        #endif
        #if arch(arm64)
        return "\(os), arm64"
        #else
        return "\(os), x86_64"
        #endif
    }

    #if os(Linux)
    public typealias Backend = LiveOutput.Backend
    #else
    public enum Backend { case system }
    #endif

    /// Runs the whole spike. `log` receives human-readable progress lines.
    public static func run(stems folder: URL, output: URL, bufferFrames: UInt32 = 256, muted: Bool = true,
                           backend: Backend = .system, log: @escaping (String) -> Void) throws -> SpikeReport {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let mixer = try TestStems.loadMixer(from: folder)
        let fs = mixer.sampleRate
        let frames = mixer.length
        log("\(mixer.stemCount) stems, \(frames) frames at \(Int(fs)) Hz (\(String(format: "%.1f", Double(frames) / fs)) s)")

        // 1. Live, in real time, captured as it is rendered.
        mixer.reset()
        mixer.resetStats()
        let capture = mixer.beginCapture(frames: frames)
        #if os(Linux)
        let live = LiveOutput(mixer: mixer, bufferFrames: bufferFrames, muted: muted, backend: backend)
        #else
        let live = LiveOutput(mixer: mixer, bufferFrames: bufferFrames, muted: muted)
        #endif
        try live.start()
        log("live: playing at a \(bufferFrames)-frame buffer\(muted ? " (speakers muted; the render is not)" : "")…")
        let deadline = Date().addingTimeInterval(Double(frames) / fs + 10)
        while mixer.captured < frames && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        let liveInfo = live.info
        live.stop()
        let capturedFrames = mixer.captured
        mixer.endCapture()
        let liveStats = mixer.stats
        guard capturedFrames >= frames else {
            throw WorkerClient.Failure(message: "live output stalled: \(capturedFrames) of \(frames) frames captured, "
                                       + "\(liveStats.calls) render calls, \(liveStats.frames) frames rendered")
        }
        let captured = capture.buffer(sampleRate: fs)
        log("live: done on \(liveInfo.backend), device buffer \(liveInfo.deviceBufferFrames)")

        // 2. Offline, same engine, same call, 8192-frame blocks.
        mixer.reset()
        mixer.resetStats()
        let offline = mixer.renderOffline(frames: frames, blockSize: 8192)
        let offlineStats = mixer.stats
        mixer.reset()
        let odd = mixer.renderOffline(frames: frames, blockSize: 37)

        let floatNull = NullTest.compare(captured, offline)
        let blockNull = NullTest.compare(offline, odd)
        let offlineURL = output.appendingPathComponent("offline.wav")
        let captureURL = output.appendingPathComponent("live-capture.wav")
        try WAV.write24(offline, to: offlineURL)
        try WAV.write24(captured, to: captureURL)
        let null24 = NullTest.compare(try WAV.read(captureURL), try WAV.read(offlineURL))
        log("null, live vs offline (float): \(floatNull)")
        log("null, live vs offline (24-bit files): \(null24)")
        log("block-size independence (8192 vs 37): \(blockNull)")

        // 3. The worker.
        var workerCheck: SpikeReport.WorkerCheck?
        var workerError: String?
        do {
            let (py, script) = try WorkerClient.locate()
            let t0 = Date()
            let worker = try WorkerClient(python: py, script: script)
            let hello = try worker.call("hello")
            let rtt = Date().timeIntervalSince(t0) * 1000
            let analysis = try worker.call("analyze_wav", ["path": offlineURL.path])
            let workerPeaks = (analysis["channels"] as? [[String: Any]] ?? []).map { $0["peak_dbfs"] as? Double ?? -.infinity }
            let read = try WAV.read(offlineURL)
            let appPeaks = [read.left, read.right].map { ch in 20 * log10(Double(ch.map { abs($0) }.max() ?? 0)) }
            let agrees = workerPeaks.count == 2 && zip(workerPeaks, appPeaks).allSatisfy { abs($0 - $1) < 0.001 }
            let helloLine = "\(hello["worker"] ?? "?") \(hello["version"] ?? "?"), Python \(hello["python"] ?? "?") on \(hello["platform"] ?? "?")"
            workerCheck = .init(hello: helloLine, roundTripMs: rtt, workerPeakDBFS: workerPeaks, appPeakDBFS: appPeaks, agrees: agrees)
            log("worker: \(helloLine); start + hello \(String(format: "%.0f", rtt)) ms; peaks agree: \(agrees)")
        } catch {
            workerError = "\(error)"
            log("worker: FAILED — \(error)")
        }

        let report = SpikeReport(
            platform: platformName,
            core: String(cString: sf_version()),
            stems: mixer.names,
            sampleRate: fs,
            frames: frames,
            live: liveInfo,
            liveTiming: .init(liveStats, sampleRate: fs),
            offlineTiming: .init(offlineStats, sampleRate: fs),
            liveVsOffline: floatNull,
            liveVsOffline24bit: null24,
            blockSizeIndependence: blockNull,
            offlineWAV: offlineURL.path,
            offlineSHA256: try SHA256.hex(contentsOf: offlineURL),
            liveCaptureSHA256: try SHA256.hex(contentsOf: captureURL),
            worker: workerCheck,
            workerError: workerError)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(report).write(to: output.appendingPathComponent("report.json"))
        return report
    }
}
