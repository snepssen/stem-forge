import Foundation
import SFCore

// Phase 5: export. The master as 24-bit WAV at the song's own rate, the
// processed stems if asked, a YouTube-ready file with a report of what the
// encoders and YouTube's loudness normalisation will do to it, and a
// project file that holds everything needed to reopen the session and
// render it again to the same bytes. Audio comes from the core's export path.
// The optional whole-mix EQ and delivery gain are applied to that render.

public struct ExportOptions: Codable, Sendable, Equatable {
    /// Each stem as it enters the master bus: after its own chain, fader
    /// and pan, before the master. Summed, they are the master's input.
    public var stems = false
    /// "float32" (never clips; the stems sum exactly) or "pcm24".
    public var stemFormat = "float32"
    /// The same mix with its master set for YouTube (−14 LUFS, −1 dBTP), and
    /// a report of the predicted post-encode loudness and peaks.
    public var youtube = false
    /// Tone controls to print on the master, independent of the listening bypass.
    public var wholeMixTone: WholeMixTone?
    public init(stems: Bool = false, stemFormat: String = "float32", youtube: Bool = false, wholeMixTone: WholeMixTone? = nil) {
        self.stems = stems; self.stemFormat = stemFormat; self.youtube = youtube
        self.wholeMixTone = wholeMixTone?.forMaster
    }
}

/// The export's project file (`<title>.stemforge.json`).
public struct ExportManifest: Codable, Sendable {
    public var format = "stem-forge-export"
    public var formatVersion = 1
    public var appVersion: String
    public var coreVersion: String
    public var title: String
    public var project: ProjectRef
    public var separation: Separation
    public var mix: MixPlan
    public var analysis: JSONValue?
    public var options: ExportOptions
    public var render: RenderSpec
    public var outputs: [Output]
    public var master: Loudness
    public var youtube: YouTubeReport?
    public var masterTone: MasterToneReport?

    /// 24-bit stems that peak above full scale (clipped in the file).
    public var clippedStems: [String] {
        options.stemFormat == "pcm24" ? outputs.filter { $0.kind == "stem" && ($0.peakDBFS ?? -1) > 0 }.map(\.file) : []
    }

    public static let fileExtension = "stemforge.json"

    public struct ProjectRef: Codable, Sendable {
        /// The project folder: absolute, and relative to the export folder
        /// (tried first, so a moved pair of folders still finds it).
        public var folder: String
        public var relativeFolder: String?
        public var sampleRate: Double
        public var frames: Int
        public var stems: [ProjectStem]
    }

    public struct Separation: Codable, Sendable {
        public var mode: String                  // "separate" (models below) | "stems" (Suno's own)
        public var input: String
        public var inputSHA256: String
        public var settings: SeparationSettings?
        public var worker: JSONValue             // what the worker recorded (models, cleanup)
    }

    public struct RenderSpec: Codable, Sendable {
        public var path = "sf_engine_render_export, one pass from frame 0"
        public var master = "24-bit PCM, TPDF dither (xorshift64*, seed 0x5354454D464F5247)"
        public var stems: String?
    }

    public struct Output: Codable, Sendable {
        public var kind: String                  // master | stem | youtube | report
        public var file: String                  // relative to the export folder
        public var sha256: String
        public var group: String?
        public var loudness: Loudness?
        /// Stems: the sample peak. Above 0 dBFS, a 24-bit stem is clipped there.
        public var peakDBFS: Double?
        /// false for the report: its codec figures come from your ffmpeg.
        public var reproducible: Bool
    }
}

public struct MasterToneReport: Codable, Sendable {
    public var originalLUFS: Double?
    public var gainDB: Double
    public var ceilingDBTP: Double
    public var loudnessShortfallLU: Double?
    public var peakReductionDB: Double?

    public var summary: String {
        guard let originalLUFS else {
            return String(format: "Tone applied with a %.1f dBTP ceiling. The original has no measurable integrated loudness.", ceilingDBTP)
        }
        guard let loudnessShortfallLU else {
            return "Tone applied. The rendered mix has no measurable integrated loudness."
        }
        if loudnessShortfallLU >= 0.1 {
            return String(format: "Tone applied. %.1f LU below the original (%.1f LUFS) to keep peaks below %.1f dBTP.",
                          loudnessShortfallLU, originalLUFS, ceilingDBTP)
        }
        return String(format: "Tone applied and matched to the original (%.1f LUFS), with a %.1f dBTP ceiling.", originalLUFS, ceilingDBTP)
    }
}

public struct YouTubeReport: Codable, Sendable {
    public var sameAsMaster: Bool
    public var driveDB: Double
    public var ceilingDBTP: Double
    public var file: Loudness
    public var encodes: [Encode]
    public var ffmpeg: String?
    public var note: String?

    public struct Encode: Codable, Sendable {
        public var codec: String
        public var name: String
        public var kbps: Double?
        public var integratedLUFS: Double?
        public var truePeakDBTP: Double?
    }

    /// YouTube turns uploads louder than about −14 LUFS down to it and never
    /// turns quieter ones up.
    public static func playbackGainDB(_ lufs: Double?) -> Double {
        guard let l = lufs else { return 0 }
        return min(0, -14 - l)
    }
}

public enum ExportError: Error, CustomStringConvertible {
    case noMix, cancelled, toneUnavailable, projectNotFound(String), stemChanged(String), writeFailed(String)
    public var description: String {
        switch self {
        case .noMix: return "this project has no mix yet; run Auto-Mix or Mix by Hand first"
        case .cancelled: return "export cancelled"
        case .toneUnavailable: return "the Whole-Mix Tone curves are missing"
        case .projectNotFound(let p): return "the project folder isn't where the export file says (\(p))"
        case .stemChanged(let s): return "the stem \(s) is not the file that was exported (its SHA-256 differs)"
        case .writeFailed(let s): return "couldn't write \(s)"
        }
    }
}

/// A WAV written in pieces: the length is known, so the header goes first.
/// The SHA-256 of the bytes is computed as they are written.
final class WAVStreamWriter {
    enum Format { case pcm24(seed: UInt64), float32 }
    let url: URL
    let format: Format
    private let handle: FileHandle
    private var hasher = SHA256.Hasher()
    private var dither: UInt64 = 0
    private var bytes = [UInt8]()
    private(set) var peak: Float = 0

    init(url: URL, frames: Int, sampleRate: Double, format: Format) throws {
        self.url = url
        self.format = format
        let bits: UInt16, tag: UInt16
        switch format {
        case .pcm24(let seed): bits = 24; tag = 1; dither = seed
        case .float32: bits = 32; tag = 3
        }
        let payload = frames * 2 * Int(bits / 8)
        var h = [UInt8]()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        func text(_ s: String) { h.append(contentsOf: Array(s.utf8)) }
        let align: UInt16 = 2 * bits / 8
        text("RIFF"); put32(UInt32(36 + payload + (payload & 1))); text("WAVE")
        text("fmt "); put32(16); put16(tag); put16(2); put32(UInt32(sampleRate))
        put32(UInt32(sampleRate) * UInt32(align)); put16(align); put16(bits)
        text("data"); put32(UInt32(payload))
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let fh = try? FileHandle(forWritingTo: url) else { throw ExportError.writeFailed(url.lastPathComponent) }
        handle = fh
        try write(h)
    }

    private func write(_ b: [UInt8]) throws {
        b.withUnsafeBytes { hasher.update($0) }
        try handle.write(contentsOf: b)
    }

    func append(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) throws {
        guard n > 0 else { return }
        for i in 0..<n { peak = max(peak, abs(l[i]), abs(r[i])) }
        switch format {
        case .pcm24:
            if bytes.count != n * 6 { bytes = [UInt8](repeating: 0, count: n * 6) }
            bytes.withUnsafeMutableBufferPointer { sf_quantize_s24le_tpdf(l, r, UInt64(n), $0.baseAddress, &dither) }
        case .float32:
            if bytes.count != n * 8 { bytes = [UInt8](repeating: 0, count: n * 8) }
            bytes.withUnsafeMutableBytes { raw in
                let f = raw.bindMemory(to: UInt32.self)
                for i in 0..<n {
                    f[2 * i] = l[i].bitPattern.littleEndian
                    f[2 * i + 1] = r[i].bitPattern.littleEndian
                }
            }
        }
        try write(bytes)
    }

    /// Pads to an even length, closes, and returns the file's SHA-256.
    func finish() throws -> String {
        let size = try handle.offset()
        if size & 1 == 1 { try write([0]) }
        try handle.close()
        return hasher.hex()
    }
}

public enum Exporter {
    public typealias Progress = @Sendable (Double, String) -> Void

    /// The song's name for file names: the project folder without
    /// " (Stem Forge)", or else the input without its extension or " Stems".
    public static func title(of project: Project) -> String {
        let folder = project.folder.lastPathComponent
        if folder.hasSuffix(" (Stem Forge)") { return clean(String(folder.dropLast(" (Stem Forge)".count))) }
        var t = URL(fileURLWithPath: project.file.input).deletingPathExtension().lastPathComponent
        for suffix in [" Stems", " stems", " STEMS"] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return clean(t.isEmpty ? folder : t)
    }

    static func clean(_ s: String) -> String {
        String(s.map { "/:\\".contains($0) ? "-" : $0 }).trimmingCharacters(in: .whitespaces)
    }

    /// Where an export goes by default: "<title> (Stem Forge export)" inside `parent`.
    public static func defaultFolder(for project: Project, in parent: URL) -> URL {
        parent.appendingPathComponent("\(title(of: project)) (Stem Forge export)", isDirectory: true)
    }

    static let block = 65536
    static let ring = 1 << 17

    /// Renders the export into `destination` (created if needed; files an earlier
    /// export there listed are replaced). `worker` and `ffmpeg` are needed
    /// only for the YouTube report's encode predictions.
    @discardableResult
    public static func export(project: Project, plan: MixPlan, to destination: URL, options requestedOptions: ExportOptions,
                              worker: WorkerClient? = nil, ffmpeg: String? = nil,
                              progress: Progress = { _, _ in }, cancelled: @Sendable () -> Bool = { false }) throws -> (url: URL, manifest: ExportManifest) {
        var options = requestedOptions
        let tone = options.wholeMixTone?.forMaster
        options.wholeMixTone = tone
        if tone != nil && !WholeMixTone.available { throw ExportError.toneUnavailable }
        if cancelled() { throw ExportError.cancelled }
        let fm = FileManager.default
        let folder = destination.appendingPathComponent(".stemforge-export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let title = title(of: project)
        let groups = project.file.stems.map(\.group)
        let rate = project.file.sampleRate
        var outputs: [ExportManifest.Output] = []

        // 1. Master and stems, one pass.
        progress(0, "Rendering the master")
        let masterName = "\(title) - Master.wav"
        let stemFolder = "Stems"
        let stemIndices = options.stems ? groups.indices.filter { !(plan.settings.stems[groups[$0]]?.mute ?? false) } : []
        if !stemIndices.isEmpty { try fm.createDirectory(at: folder.appendingPathComponent(stemFolder), withIntermediateDirectories: true) }
        let masterEnd = options.youtube ? 0.55 : 0.94
        var (master, stemFiles) = try renderPass(project: project, settings: plan.settings, folder: folder,
                                                stems: stemIndices, stemFolder: stemFolder, stemFormat: options.stemFormat,
                                                progressRange: (0, tone == nil ? masterEnd : masterEnd * 0.45),
                                                progress: progress, cancelled: cancelled)
        let masterLoudness: Loudness
        var masterTone: MasterToneReport?
        if let tone {
            progress(masterEnd * 0.45, "Measuring the original")
            // The unprocessed sum includes the residual and is the project's Original source.
            let originalLUFS = Loudness.measure(render(project, MixSettings())).integratedLUFS
            if cancelled() { throw ExportError.cancelled }
            progress(masterEnd * 0.7, "Applying Tone and matching loudness")
            tone.apply(to: &master)
            let ceiling = min(-1, plan.settings.master.limiter?.ceilingDBTP ?? -1, plan.profile.truePeakDBTP)
            let fit = try matchLoudness(&master, target: originalLUFS, ceiling: ceiling, peakReductionBudgetDB: 1, cancelled: cancelled)
            masterLoudness = fit.loudness
            let shortfall = originalLUFS.flatMap { target in masterLoudness.integratedLUFS.map { max(0, target - $0) } }
            masterTone = .init(originalLUFS: originalLUFS, gainDB: fit.gainDB, ceilingDBTP: ceiling,
                               loudnessShortfallLU: shortfall, peakReductionDB: fit.peakReductionDB)
        } else {
            progress(masterEnd, "Measuring")
            masterLoudness = Loudness.measure(master)
        }
        progress(masterEnd, "Writing the master")
        let masterHash = try writeMaster(master, to: folder.appendingPathComponent(masterName), cancelled: cancelled)
        outputs.append(.init(kind: "master", file: masterName, sha256: masterHash, loudness: masterLoudness, reproducible: true))
        for s in stemFiles {
            outputs.append(.init(kind: "stem", file: s.file, sha256: s.sha, group: s.group,
                                 peakDBFS: s.peak > 0 ? (20 * log10(Double(s.peak)) * 100).rounded() / 100 : nil, reproducible: true))
        }

        // 2. YouTube.
        var yt: YouTubeReport?
        if options.youtube {
            if cancelled() { throw ExportError.cancelled }
            let r = try youtube(project: project, plan: plan, master: master, masterLoudness: masterLoudness, masterName: masterName, hasTone: tone != nil,
                                title: title, folder: folder, worker: worker, ffmpeg: ffmpeg, progress: progress, cancelled: cancelled)
            yt = r.report
            outputs.append(contentsOf: r.outputs)
        }

        // 3. The project file.
        progress(0.97, "Writing the project file")
        let manifest = ExportManifest(
            appVersion: AppPaths.appVersion, coreVersion: String(cString: sf_version()), title: title,
            project: .init(folder: project.folder.path, relativeFolder: relativePath(from: destination, to: project.folder),
                           sampleRate: rate, frames: project.file.frames, stems: project.file.stems),
            separation: .init(mode: project.file.mode, input: project.file.input, inputSHA256: project.file.inputSHA256,
                              settings: project.file.mode == "separate" ? project.file.settings : nil, worker: project.file.worker),
            mix: plan, analysis: analysisJSON(project),
            options: options,
            render: .init(stems: stemIndices.isEmpty ? nil : options.stemFormat == "pcm24"
                          ? "24-bit PCM, TPDF dither, a seed per stem" : "32-bit float, after the stem's fader and pan, before the master"),
            outputs: outputs, master: masterLoudness, youtube: yt, masterTone: masterTone)
        let name = "\(title).\(ExportManifest.fileExtension)"
        let url = folder.appendingPathComponent(name)
        try encode(manifest).write(to: url, options: .atomic)
        if cancelled() { throw ExportError.cancelled }
        removePrevious(in: destination)
        // Publish the manifest last. Cancellation during render leaves the previous export intact.
        for file in outputs.map(\.file) + [name] {
            let target = destination.appendingPathComponent(file)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: folder.appendingPathComponent(file))
            } else {
                try fm.moveItem(at: folder.appendingPathComponent(file), to: target)
            }
        }
        progress(1, "Done")
        return (destination.appendingPathComponent(name), manifest)
    }

    /// One pass of the export path: keep the master in memory and stream
    /// each chosen stem out of the core's ring.
    static func renderPass(project: Project, settings: MixSettings, folder: URL,
                           stems: [Int], stemFolder: String, stemFormat: String,
                           progressRange: (Double, Double), progress: Progress, cancelled: () -> Bool)
        throws -> (StereoBuffer, [(file: String, group: String, sha: String, peak: Float)]) {
        let groups = project.file.stems.map(\.group)
        let m = Mixer(sharing: project.mixer)
        settings.apply(to: m, groups: groups)
        precondition(m.latency + block <= ring)
        let length = m.length, rate = m.sampleRate
        var rings: [(l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>)] = []
        defer { for x in rings { x.l.deallocate(); x.r.deallocate() } }
        var writers: [WAVStreamWriter] = []
        var names: [(String, String)] = []
        for (k, i) in stems.enumerated() {
            let l = UnsafeMutablePointer<Float>.allocate(capacity: ring), r = UnsafeMutablePointer<Float>.allocate(capacity: ring)
            l.initialize(repeating: 0, count: ring); r.initialize(repeating: 0, count: ring)
            rings.append((l, r))
            sf_engine_set_stem_ring(m.engine, Int32(i), l, r, UInt32(ring))
            let st = project.file.stems[i]
            let name = "\(stemFolder)/\(String(format: "%02d", k + 1)) \(clean(st.label)).wav"
            let seed = SF_DITHER_SEED &+ UInt64(i + 1) &* 0x9E37_79B9_7F4A_7C15
            writers.append(try WAVStreamWriter(url: folder.appendingPathComponent(name), frames: length, sampleRate: rate,
                                               format: stemFormat == "pcm24" ? .pcm24(seed: seed) : .float32))
            names.append((name, st.group))
        }
        m.reset()
        var ml = [Float](repeating: 0, count: length), mr = [Float](repeating: 0, count: length)
        var sl = [Float](repeating: 0, count: block), sr = [Float](repeating: 0, count: block)
        var done = 0
        try ml.withUnsafeMutableBufferPointer { lp in
            try mr.withUnsafeMutableBufferPointer { rp in
                while done < length {
                    if cancelled() { throw ExportError.cancelled }
                    let n = min(block, length - done)
                    sf_engine_render_export(m.engine, lp.baseAddress! + done, rp.baseAddress! + done, UInt32(n))
                    for (k, w) in writers.enumerated() {
                        let (rl, rr) = rings[k]
                        for j in 0..<n { let p = (done + j) & (ring - 1); sl[j] = rl[p]; sr[j] = rr[p] }
                        try sl.withUnsafeBufferPointer { a in try sr.withUnsafeBufferPointer { b in try w.append(a.baseAddress!, b.baseAddress!, n) } }
                    }
                    done += n
                    let f = Double(done) / Double(max(1, length))
                    progress(progressRange.0 + (progressRange.1 - progressRange.0) * f,
                             writers.isEmpty ? "Rendering the master" : "Rendering the master and \(writers.count) stems")
                }
            }
        }
        for i in stems { sf_engine_set_stem_ring(m.engine, Int32(i), nil, nil, 0) }
        var files: [(String, String, String, Float)] = []
        for (k, w) in writers.enumerated() { files.append((names[k].0, names[k].1, try w.finish(), w.peak)) }
        return (StereoBuffer(left: ml, right: mr, sampleRate: rate), files)
    }

    static func writeMaster(_ audio: StereoBuffer, to url: URL, cancelled: () -> Bool) throws -> String {
        if cancelled() { throw ExportError.cancelled }
        let writer = try WAVStreamWriter(url: url, frames: audio.frames, sampleRate: audio.sampleRate, format: .pcm24(seed: SF_DITHER_SEED))
        try audio.left.withUnsafeBufferPointer { left in
            try audio.right.withUnsafeBufferPointer { right in
                for start in stride(from: 0, to: audio.frames, by: block) {
                    if cancelled() { throw ExportError.cancelled }
                    try writer.append(left.baseAddress! + start, right.baseAddress! + start, min(block, audio.frames - start))
                }
            }
        }
        return try writer.finish()
    }

    /// Match with fixed gain and optionally shave a small amount off the
    /// highest peaks. Leave a margin for float rounding and 24-bit dither.
    static func matchLoudness(_ audio: inout StereoBuffer, target: Double?, ceiling: Double, measured: Loudness? = nil,
                              peakReductionBudgetDB: Double = 0, cancelled: () -> Bool)
        throws -> (loudness: Loudness, gainDB: Double, peakReductionDB: Double) {
        var loudness = measured ?? Loudness.measure(audio)
        var totalGain = 0.0
        var peakReduction = 0.0
        let safeCeiling = ceiling - 0.02
        // The absolute loudness gate can change which blocks are counted.
        // Recheck the rendered signal and allow a correction.
        for pass in 0..<2 {
            if cancelled() { throw ExportError.cancelled }
            let peak = max(loudness.truePeakDBTP ?? -.infinity, loudness.samplePeakDBFS ?? -.infinity)
            let desired = target.flatMap { t in loudness.integratedLUFS.map { t - $0 } } ?? 0
            let gainOnlyMax = safeCeiling - peak
            let useLimiter = pass == 0 && peakReductionBudgetDB > 0 && desired - gainOnlyMax >= 0.05 && target != nil
                && loudness.integratedLUFS != nil
            let gain = min(desired, gainOnlyMax + (useLimiter ? peakReductionBudgetDB : 0))
            guard useLimiter || abs(gain) >= 0.001 else { break }
            let linear = Float(pow(10, gain / 20))
            for i in audio.left.indices {
                audio.left[i] *= linear
                audio.right[i] *= linear
            }
            totalGain += gain
            if useLimiter {
                let frames = UInt64(audio.frames), rate = audio.sampleRate
                peakReduction = audio.left.withUnsafeMutableBufferPointer { left in
                    audio.right.withUnsafeMutableBufferPointer { right in
                        sf_limit_master_peaks(left.baseAddress, right.baseAddress, frames, rate, safeCeiling)
                    }
                }
            }
            loudness = Loudness.measure(audio)
        }
        return (loudness, totalGain, peakReduction)
    }

    /// The YouTube file: the master itself when the mix already targets
    /// −14 LUFS / −1 dBTP; otherwise the same mix with its drive and ceiling
    /// set for YouTube. Then each of YouTube's codecs round-trips it.
    static func youtube(project: Project, plan: MixPlan, master: StereoBuffer, masterLoudness: Loudness, masterName: String, hasTone: Bool,
                        title: String, folder: URL, worker: WorkerClient?, ffmpeg: String?,
                        progress: Progress, cancelled: () -> Bool) throws -> (report: YouTubeReport, outputs: [ExportManifest.Output]) {
        let yt = LoudnessProfile.named("youtube") ?? LoudnessProfile(id: "youtube", name: "YouTube", integratedLUFS: -14, truePeakDBTP: -1, codecs: ["aac_128", "opus_160"], about: "")
        let name = "\(title) - YouTube.wav"
        let url = folder.appendingPathComponent(name)
        let ceiling = plan.settings.master.limiter?.ceilingDBTP
        var same = !hasTone && abs(plan.profile.integratedLUFS - yt.integratedLUFS) < 0.01 && ceiling.map { abs($0 - yt.truePeakDBTP) < 0.01 } == true
        var settings = plan.settings
        let file: Loudness, hash: String
        var toneGainDB: Double?
        if hasTone {
            progress(0.6, "Matching the toned master for YouTube (−14 LUFS)")
            var one = master
            let fit = try matchLoudness(&one, target: yt.integratedLUFS, ceiling: yt.truePeakDBTP, measured: masterLoudness, cancelled: cancelled)
            toneGainDB = fit.gainDB
            same = fit.gainDB == 0
            file = fit.loudness
            hash = try writeMaster(one, to: url, cancelled: cancelled)
        } else if same {
            progress(0.6, "The master is already set for YouTube")
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.copyItem(at: folder.appendingPathComponent(masterName), to: url)
            file = masterLoudness
            hash = try SHA256.hex(contentsOf: url)
        } else {
            progress(0.6, "Setting the master for YouTube (−14 LUFS)")
            settings.master.limiter = .init(ceilingDBTP: yt.truePeakDBTP, releaseMS: settings.master.limiter?.releaseMS ?? 120)
            let fit = LoudnessFit.fit(settings, target: yt.integratedLUFS, renderer: FastRender(mixer: project.mixer, groups: project.file.stems.map(\.group)))
            settings.master.driveDB = fit.driveDB
            if cancelled() { throw ExportError.cancelled }
            // The fit used chunked renders; check it on the one-pass render and correct once.
            var one = render(project, settings)
            var l = Loudness.measure(one)
            if fit.plateauLUFS == nil, let i = l.integratedLUFS, abs(yt.integratedLUFS - i) > 0.05 {
                settings.master.driveDB = ((settings.master.driveDB + yt.integratedLUFS - i) * 100).rounded() / 100
                one = render(project, settings)
                l = Loudness.measure(one)
            }
            progress(0.75, "Writing the YouTube file")
            hash = try writeMaster(one, to: url, cancelled: cancelled)
            file = l
        }

        var encodes: [YouTubeReport.Encode] = []
        var note: String?
        let codecs = [("aac_128", "AAC 128k (YouTube's usual AAC stream)"), ("opus_160", "Opus 160k (YouTube's best Opus stream)")]
        if let worker, let ffmpeg {
            for (k, (id, cname)) in codecs.enumerated() {
                if cancelled() { throw ExportError.cancelled }
                progress(0.8 + 0.07 * Double(k), "Encoding to \(cname.components(separatedBy: " (").first ?? id) with your ffmpeg")
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stemforge-yt-\(id)-\(ProcessInfo.processInfo.processIdentifier).wav")
                defer { try? FileManager.default.removeItem(at: tmp) }
                do {
                    let r = try worker.call("codec_roundtrip", ["path": url.path, "out": tmp.path, "codec": id, "ffmpeg": ffmpeg])
                    encodes.append(.init(codec: id, name: cname, kbps: r["kbps"] as? Double,
                                         integratedLUFS: r["lufs_integrated"] as? Double, truePeakDBTP: r["true_peak_dbtp"] as? Double))
                } catch {
                    encodes.append(.init(codec: id, name: cname))
                    note = "An encode failed: \(error)"
                }
            }
        } else {
            note = "No ffmpeg was found, so the encodes could not be predicted. Install ffmpeg (or choose it in Settings) and export again."
        }
        let report = YouTubeReport(sameAsMaster: same, driveDB: settings.master.driveDB, ceilingDBTP: hasTone ? yt.truePeakDBTP : settings.master.limiter?.ceilingDBTP ?? yt.truePeakDBTP,
                                   file: file, encodes: encodes, ffmpeg: ffmpeg.flatMap { FFmpegInfo.find(preferred: $0)?.version }, note: note)
        let reportName = "\(title) - YouTube report.md"
        let text = reportText(title: title, fileName: name, sha: hash, frames: master.frames, rate: master.sampleRate,
                              report: report, plan: plan, masterLoudness: masterLoudness, toneGainDB: toneGainDB)
        let reportURL = folder.appendingPathComponent(reportName)
        try Data(text.utf8).write(to: reportURL, options: .atomic)
        return (report, [.init(kind: "youtube", file: name, sha256: hash, loudness: file, reproducible: true),
                         .init(kind: "report", file: reportName, sha256: SHA256.hex(Data(text.utf8)), reproducible: false)])
    }

    static func render(_ project: Project, _ settings: MixSettings) -> StereoBuffer {
        let m = Mixer(sharing: project.mixer)
        settings.apply(to: m, groups: project.file.stems.map(\.group))
        m.reset()
        return m.renderOffline(frames: m.length, blockSize: block)
    }

    static func reportText(title: String, fileName: String, sha: String, frames: Int, rate: Double,
                           report r: YouTubeReport, plan: MixPlan, masterLoudness: Loudness, toneGainDB: Double? = nil) -> String {
        func lufs(_ v: Double?) -> String { v.map { String(format: "%.1f LUFS", $0).replacingOccurrences(of: "-", with: "−") } ?? "—" }
        func dbtp(_ v: Double?) -> String { v.map { String(format: "%+.1f dBTP", $0).replacingOccurrences(of: "-", with: "−") } ?? "—" }
        func plays(_ v: Double?) -> String {
            let g = YouTubeReport.playbackGainDB(v)
            return g < -0.05 ? String(format: "turned down %.1f dB", -g) : "at full level"
        }
        let secs = Int(Double(frames) / rate)
        var t = "# \(title): YouTube upload report\n\n"
        t += "**File:** `\(fileName)`: 24-bit WAV, \(Int(rate)) Hz, \(secs / 60):\(String(format: "%02d", secs % 60)).  \n"
        t += "**SHA-256:** `\(sha)`\n\n"
        if let toneGainDB {
            t += "The tonal shape and dynamics of the master are kept. "
            t += String(format: "A fixed gain of %+.2f dB targets −14 LUFS subject to a −1 dBTP ceiling.\n\n", toneGainDB)
        } else if r.sameAsMaster {
            t += "This is the master itself: the mix already targets YouTube (−14 LUFS, −1 dBTP).\n\n"
        } else {
            t += "The same mix as the master (\(plan.profile.name), \(lufs(masterLoudness.integratedLUFS))), with only the master's drive "
            t += String(format: "(%+.2f dB)", r.driveDB).replacingOccurrences(of: "-", with: "−")
            t += " and limiter ceiling (\(dbtp(r.ceilingDBTP))) set for YouTube, so YouTube's loudness normalisation has nothing to take away.\n\n"
            let g = YouTubeReport.playbackGainDB(masterLoudness.integratedLUFS)
            if g < -0.05 {
                t += String(format: "Uploaded as it is, the master would be turned down %.1f dB by YouTube, keeping all of its limiting.\n\n", -g)
            }
        }
        t += "## Predicted\n\n| | Loudness | True peak | YouTube plays it |\n|---|---|---|---|\n"
        t += "| The file you upload | \(lufs(r.file.integratedLUFS)) | \(dbtp(r.file.truePeakDBTP)) | \(plays(r.file.integratedLUFS)) |\n"
        for e in r.encodes {
            let rate = e.kbps.map { String(format: ", %.0f kbit/s", $0) } ?? ""
            t += "| After \(e.name)\(rate) | \(lufs(e.integratedLUFS)) | \(dbtp(e.truePeakDBTP)) | \(plays(e.integratedLUFS)) |\n"
        }
        t += "\n"
        if let n = r.note { t += "> \(n)\n\n" }
        let over = r.encodes.compactMap(\.truePeakDBTP).filter { $0 > 0 }
        t += "## What this means\n\n"
        t += "- **Loudness:** YouTube turns uploads louder than about −14 LUFS down to it and never turns quieter ones up. "
        t += "Its own measurement is not published; it follows BS.1770 closely, so expect these figures within a few tenths.\n"
        if over.isEmpty {
            t += "- **Peaks:** after encoding, no peak goes over 0 dBTP, so the encodes shouldn't clip on playback.\n"
        } else {
            t += String(format: "- **Peaks:** an encode peaks at %+.1f dBTP. Encoders add overshoot; if that matters to you, ", over.max()!).replacingOccurrences(of: "-", with: "−")
            t += "a lower ceiling (a Custom profile at −2 dBTP) leaves more room.\n"
        }
        t += "- **The encodes:** made with your ffmpeg"
        t += r.ffmpeg.map { " (\($0))" } ?? ""
        t += ", at the bitrates YouTube uses for music. YouTube's own encoders differ in detail, so treat these as a close prediction.\n"
        t += "\nMade by Stem Forge \(AppPaths.appVersion) (\(String(cString: sf_version()))).\n"
        return t
    }

    /// Pretty-printed with sorted keys, except the analysis (thousands of
    /// numbers), which goes on one line: 3 MB instead of 12.
    static func encode(_ manifest: ExportManifest) throws -> Data {
        var top = manifest
        top.analysis = nil
        let pretty = JSONEncoder()
        pretty.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var text = String(decoding: try pretty.encode(top), as: UTF8.self)
        if let a = manifest.analysis {
            let compact = JSONEncoder()
            compact.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let line = String(decoding: try compact.encode(a), as: UTF8.self)
            // "analysis" sorts first of the keys.
            guard text.hasPrefix("{\n") else { throw ExportError.writeFailed("the project file") }
            text = "{\n  \"analysis\" : " + line + ",\n" + text.dropFirst(2)
        }
        return Data((text + "\n").utf8)
    }

    static func analysisJSON(_ project: Project) -> JSONValue? {
        let url = project.folder.appendingPathComponent(project.file.analysis?.file ?? Analysis.fileName)
        guard let d = try? Data(contentsOf: url), let any = try? JSONSerialization.jsonObject(with: d) else { return nil }
        return JSONValue(any)
    }

    static func relativePath(from base: URL, to target: URL) -> String? {
        let a = base.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let b = target.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var i = 0
        while i < min(a.count, b.count), a[i] == b[i] { i += 1 }
        guard i > 1 else { return nil }
        return (Array(repeating: "..", count: a.count - i) + b[i...]).joined(separator: "/")
    }

    /// Removes the files an earlier export in this folder listed.
    static func removePrevious(in folder: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for m in items where m.lastPathComponent.hasSuffix(".\(ExportManifest.fileExtension)") {
            if let d = try? Data(contentsOf: m), let man = try? JSONDecoder().decode(ExportManifest.self, from: d) {
                for o in man.outputs { try? fm.removeItem(at: folder.appendingPathComponent(o.file)) }
            }
            try? fm.removeItem(at: m)
        }
        let stems = folder.appendingPathComponent("Stems")
        if (try? fm.contentsOfDirectory(atPath: stems.path))?.isEmpty == true { try? fm.removeItem(at: stems) }
    }

    // MARK: Reopening

    public static func readManifest(_ url: URL) throws -> ExportManifest {
        try JSONDecoder().decode(ExportManifest.self, from: Data(contentsOf: url))
    }

    /// The project an export file belongs to: next to it as recorded, else
    /// where it was, else `override`; its stems must be the exported ones.
    public static func locateProject(_ manifest: ExportManifest, manifestURL: URL, override: URL? = nil) throws -> URL {
        var candidates: [URL] = []
        if let o = override { candidates.append(o) }
        if let rel = manifest.project.relativeFolder {
            candidates.append(manifestURL.deletingLastPathComponent().appendingPathComponent(rel).standardizedFileURL)
        }
        candidates.append(URL(fileURLWithPath: manifest.project.folder))
        guard let folder = candidates.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent(ProjectFile.fileName).path) }) else {
            throw ExportError.projectNotFound(manifest.project.folder)
        }
        return folder
    }

    public struct Check: Sendable {
        public var file: String
        public var expected: String
        public var actual: String
        public var matches: Bool { expected == actual }
    }

    /// Renders an export again from its project file, into `scratch`, and
    /// compares every reproducible file's SHA-256 with the recorded one.
    public static func rerender(_ manifestURL: URL, project override: URL? = nil, scratch: URL,
                                progress: Progress = { _, _ in }) throws -> [Check] {
        let man = try readManifest(manifestURL)
        let folder = try locateProject(man, manifestURL: manifestURL, override: override)
        let project = try Project(folder: folder)
        for s in man.project.stems {
            guard let now = project.file.stems.first(where: { $0.group == s.group }), now.sha256 == s.sha256 else {
                throw ExportError.stemChanged(s.label)
            }
            let actual = try SHA256.hex(contentsOf: folder.appendingPathComponent(now.file))
            if actual != s.sha256 { throw ExportError.stemChanged(s.label) }
        }
        let (_, again) = try export(project: project, plan: man.mix, to: scratch, options: man.options,
                                    worker: nil, ffmpeg: nil, progress: progress)
        return man.outputs.filter(\.reproducible).map { o in
            Check(file: o.file, expected: o.sha256, actual: again.outputs.first { $0.file == o.file }?.sha256 ?? "missing")
        }
    }
}
