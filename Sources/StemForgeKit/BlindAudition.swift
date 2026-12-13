import Foundation
import SFCore

/// Offline mastering experiment. Each trial compares the same passage and playback simulation.
public enum BlindAudition {
    public static let defaultSeed: UInt64 = 20261211
    static let toleranceLU = 0.1
    static let methods = ["Current Auto-Mix", "Residual-aware candidate", "Delivery-safe original"]
    static let monitors = ["flat", "phone", "laptop", "car"]
    static let eqRetestMethods = ["Full Auto-Mix", "Auto-Mix master EQ only", "Gain-only original"]
    static let eqRetestMonitors = ["flat", "phone"]
    static let sectionMethods = ["Current Auto-Mix", "Section-aware prototype", "Original Suno master"]

    public enum RetestMode {
        case masterEQ, sectionAware, sectionAwareStronger, stemEQOnly, toneWeaker

        var ratingMode: String {
            switch self {
            case .masterEQ: return "clarity-character"
            case .sectionAware: return "section-handoff"
            case .sectionAwareStronger: return "section-handoff-followup"
            case .stemEQOnly: return "section-handoff-stem-eq"
            case .toneWeaker: return "tone-weaker-retest"
            }
        }
    }

    struct Passage: Equatable {
        var name: String
        var start: Double
        var seconds: Double
    }

    struct Trial: Codable {
        var id: String
        var song: String
        var passage: String
        var start: Double
        var seconds: Double
        var playback: String
    }

    struct BlindIndex: Codable {
        var id: String
        var trials: [Trial]
        var ratingMode: String? = nil
    }

    struct Answer: Codable {
        var method: String
        var matchGainDB: Double
        var beforeMatch: Loudness
        var heard: Loudness
        var wavSHA256: String
    }

    struct SongAudit: Codable {
        var title: String
        var originalSHA256: String
        var analysisKey: String
        var stems: [ProjectStem]
        var autoMix: MixPlan?
        var residualDB: Double?
        var residualCorrelation: Double?
        var candidateStemBlend: Double?
        var candidateToneScale: Double?
        var candidatePreDelivery: Loudness
        var originalBeforeDelivery: Loudness
        var delivered: [Loudness]
        var sectionAware: SectionAwarePrototype.Decisions? = nil
        var toneComparison: ToneAudit? = nil
    }

    struct ToneAudit: Codable {
        var wand: WholeMixTone
        var explanation: String?
        var presetName: String
        var preset: WholeMixTone
    }

    public struct ToneComparison {
        let name: String
        let preset: WholeMixTone
        let wand: ToneDesk

        /// A local Tone preset name or the path to a preset/export JSON file.
        public init(selection: String) throws {
            #if os(macOS)
            let defaults = UserDefaults(suiteName: "net.snepssen.StemForge") ?? .standard
            #else
            let defaults = UserDefaults.standard
            #endif
            wand = ToneDesk(defaults: defaults)
            let url = URL(fileURLWithPath: selection)
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                if let p = try? decoder.decode(MixPreset.self, from: data), p.scope == "tone", let tone = p.tone {
                    name = p.name
                    preset = tone.forMaster
                } else if let exported = try? decoder.decode(ExportManifest.self, from: data), let tone = exported.options.wholeMixTone {
                    name = "Tone from \(exported.title)"
                    preset = tone.forMaster
                } else {
                    throw Failure(message: "This JSON file must be a Tone preset or an export with Apply to Master enabled.")
                }
            } else {
                let choices = wand.presets.filter { $0.id == selection || $0.name.caseInsensitiveCompare(selection) == .orderedSame }
                guard choices.count == 1, let p = choices.first, let tone = p.tone else {
                    throw Failure(message: "No unique Tone preset named “\(selection)”. Supply its JSON path or an export with Tone.")
                }
                name = p.name
                preset = tone.forMaster
            }
        }
    }

    struct Key: Codable {
        var schema = 1
        var seed: String
        var core: String
        var ffmpeg: String?
        var loudnessProfile: LoudnessProfile
        var songs: [SongAudit]
        var answers: [String: [Answer]]
        var sourcePackID: String? = nil
    }

    struct Candidate {
        var buffer: StereoBuffer
        var residualDB: Double?
        var residualCorrelation: Double?
        var stemBlend: Double?
        var toneScale: Double?
        var loudness: Loudness
    }

    struct Retest {
        var index: BlindIndex
        var key: Key
        let mode: RetestMode

        init(folder: URL, mode: RetestMode) throws {
            self.mode = mode
            let audit = try Data(contentsOf: folder.appendingPathComponent("audit.json"))
            let script = try String(contentsOf: folder.appendingPathComponent("trials.js"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = "window.auditionIndex = "
            guard script.hasPrefix(prefix), script.hasSuffix(";") else {
                throw Failure(message: "Invalid trial index in the source audition.")
            }
            index = try JSONDecoder().decode(BlindIndex.self, from: Data(script.dropFirst(prefix.count).dropLast().utf8))
            key = try JSONDecoder().decode(Key.self, from: audit)
            guard index.id == SHA256.hex(audit), Set(index.trials.map(\.id)) == Set(key.answers.keys) else {
                throw Failure(message: "The source audition's trial index and audit do not match.")
            }
        }

        func passages(for title: String, duration: Double) throws -> [Passage] {
            let song = index.trials.filter { $0.song == title }
            func passages(for monitorID: String) -> [Passage] {
                song.filter { $0.playback == MonitorSim.named(monitorID).name }
                    .map { Passage(name: $0.passage, start: $0.start, seconds: $0.seconds) }
            }
            let flat = passages(for: "flat")
            guard flat.count == 3, flat == passages(for: "phone"),
                  Set(flat.map(\.name)).count == flat.count,
                  flat.allSatisfy({ $0.start >= 0 && $0.seconds > 0 && $0.start + $0.seconds <= duration + 0.00001 }) else {
                throw Failure(message: "\(title) needs three matching Flat and Phone passages in the source audition.")
            }
            return flat
        }

        func tonePassage(for title: String, duration: Double) throws -> Passage {
            let song = index.trials.filter { $0.song == title }
            guard index.ratingMode == "tone-comparison", song.count == 2,
                  let flat = song.first(where: { $0.playback == MonitorSim.named("flat").name }),
                  let phone = song.first(where: { $0.playback == MonitorSim.named("phone").name }),
                  flat.passage == phone.passage, flat.start == phone.start, flat.seconds == phone.seconds,
                  flat.start >= 0, flat.seconds > 0, flat.start + flat.seconds <= duration + 0.00001 else {
                throw Failure(message: "\(title) needs one matching Flat and Phone passage in the source Tone audition.")
            }
            return Passage(name: flat.passage, start: flat.start, seconds: flat.seconds)
        }
    }

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    struct Ordering {
        var state: UInt64
        var remaining: [[Int]] = []

        mutating func next() -> [Int] {
            if remaining.isEmpty {
                remaining = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
                for i in stride(from: remaining.count - 1, through: 1, by: -1) {
                    // SplitMix64 keeps the letter assignments repeatable across launches.
                    state &+= 0x9E3779B97F4A7C15
                    var z = state
                    z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                    z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                    remaining.swapAt(i, Int((z ^ (z >> 31)) % UInt64(i + 1)))
                }
            }
            return remaining.removeLast()
        }
    }

    static func json<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func script<T: Encodable>(_ value: T, variable: String, to url: URL) throws {
        let encoded = try json(value)
        var data = Data("window.\(variable) = ".utf8)
        data.append(encoded)
        data.append(Data(";\n".utf8))
        try data.write(to: url, options: .atomic)
    }

    /// Build in a sibling temporary folder so an interrupted run cannot leave a partial pack.
    @discardableResult
    public static func build(projectFolders: [URL], to destination: URL, profile: LoudnessProfile,
                             seed: UInt64, worker: WorkerClient?, ffmpeg: String?,
                             retestSource: (folder: URL, mode: RetestMode)? = nil,
                             toneComparison: ToneComparison? = nil,
                             progress: (String) -> Void = { _ in }) throws -> URL {
        let fm = FileManager.default
        if retestSource != nil && toneComparison != nil { throw Failure(message: "Choose a Tone comparison or a retest.") }
        let retest = try retestSource.map { try Retest(folder: $0.folder, mode: $0.mode) }
        let profile = retest?.key.loudnessProfile ?? profile
        guard !projectFolders.isEmpty else { throw Failure(message: "Supply at least one Stem Forge project.") }
        guard profile.integratedLUFS.isFinite, profile.truePeakDBTP.isFinite, profile.truePeakDBTP <= 0 else {
            throw Failure(message: "The audition needs a finite loudness target and a true-peak ceiling at or below 0 dBTP.")
        }
        guard !fm.fileExists(atPath: destination.path) else {
            throw Failure(message: "Output already exists. Choose a new folder for this audition.")
        }
        guard let template = BuiltIn.folder("Audition")?.appendingPathComponent("index.html") else {
            throw Failure(message: "The local audition player resource is missing.")
        }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".audition-\(UUID().uuidString)")
        let audio = staging.appendingPathComponent("audio")
        try fm.createDirectory(at: audio, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: template, to: staging.appendingPathComponent("index.html"))
        var key = Key(seed: String(seed), core: String(cString: sf_version()),
                      ffmpeg: retest?.key.ffmpeg ?? ffmpeg.flatMap { FFmpegInfo.probe($0)?.version },
                      loudnessProfile: profile, songs: [], answers: [:], sourcePackID: retest?.index.id)
        var ordering = Ordering(state: seed)
        var trials: [Trial] = []

        for folder in projectFolders {
            try addSong(folder: folder, profile: profile, worker: worker, ffmpeg: ffmpeg, audio: audio,
                        retest: retest, toneComparison: toneComparison, key: &key, ordering: &ordering, trials: &trials, progress: progress)
        }
        // Include the audio hashes in the session ID so different renders never reuse old votes.
        let keyData = try json(key)
        let packID = SHA256.hex(keyData)
        let ratingMode = toneComparison == nil ? retest?.mode.ratingMode : "tone-comparison"
        try script(BlindIndex(id: packID, trials: trials, ratingMode: ratingMode), variable: "auditionIndex",
                   to: staging.appendingPathComponent("trials.js"))
        try script(key.answers.mapValues { $0.map(\.method) }, variable: "auditionKey",
                   to: staging.appendingPathComponent("reveal.js"))
        try keyData.write(to: staging.appendingPathComponent("audit.json"), options: .atomic)
        try fm.moveItem(at: staging, to: destination)
        return destination.appendingPathComponent("index.html")
    }

    static func addSong(folder: URL, profile: LoudnessProfile, worker: WorkerClient?, ffmpeg: String?,
                        audio: URL, retest: Retest?, toneComparison: ToneComparison?, key: inout Key, ordering: inout Ordering, trials: inout [Trial],
                        progress: (String) -> Void) throws {
        let project = try Project(folder: folder)
        let title = Exporter.title(of: project)
        guard !key.songs.contains(where: { $0.title == title }) else {
            throw Failure(message: "Use one project per song title (duplicate: \(title)).")
        }
        guard project.file.mode != "stems" || project.file.original != nil else {
            throw Failure(message: "\(title) has an implied stem sum. Build a project with the actual Suno master as --original.")
        }
        let original = try WAV.read(project.referenceURL)
        let analysis = try project.loadAnalysis()
        let groups = project.file.stems.map(\.group)
        let duration = Double(original.frames) / original.sampleRate
        guard original.frames == project.mixer.length, original.frames == project.file.frames,
              original.sampleRate == project.mixer.sampleRate, original.sampleRate == analysis.rate,
              abs(duration - analysis.durationS) <= 0.00051,
              analysis.key == project.file.analysis?.key else {
            throw Failure(message: "\(title) has mismatched source, stems or analysis. Rebuild the comparison project.")
        }
        for stem in project.file.stems {
            let file = project.folder.appendingPathComponent(stem.file)
            guard try SHA256.hex(contentsOf: file) == stem.sha256 else {
                throw Failure(message: "\(title): \(stem.label) changed after the project was built.")
            }
        }
        let reconstruction = try project.nullTest()
        guard reconstruction.passed else {
            throw Failure(message: "\(title) does not reconstruct the supplied master (\(reconstruction)).")
        }
        let originalSHA = try SHA256.hex(contentsOf: project.referenceURL)
        let originalLevel = Loudness.measure(original)
        let saved = retest?.key.songs.first { $0.title == title }
        if retest != nil {
            guard let saved, saved.originalSHA256 == originalSHA, saved.analysisKey == analysis.key,
                  saved.stems.map(\.group) == groups, saved.stems.map(\.sha256) == project.file.stems.map(\.sha256) else {
                throw Failure(message: "\(title) does not match the master and stems in the source audition.")
            }
        }
        var tone: ToneAudit?
        var tonePassage: Passage?
        if let comparison = toneComparison {
            guard let wand = comparison.wand.creativeOptions(project: project, analysis: analysis).first else {
                throw Failure(message: "The factory Tone curves are unavailable.")
            }
            tone = ToneAudit(wand: wand.tone, explanation: wand.name,
                             presetName: comparison.name, preset: comparison.preset)
            let passages = try Self.passages(analysis, duration: duration)
            tonePassage = passages[key.songs.count % passages.count]
        } else if let retest, retest.mode == .toneWeaker {
            let priorPassage = try retest.tonePassage(for: title, duration: duration)
            if let anchor = key.songs.first?.toneComparison {
                // Keep both filters fixed on the check songs and reuse their prior passages.
                tone = anchor
                tonePassage = priorPassage
            } else {
                guard var anchor = saved?.toneComparison else {
                    throw Failure(message: "\(title) has no recorded Tone settings in the source audition.")
                }
                let passages = try Self.passages(analysis, duration: duration)
                guard let next = passages.first(where: {
                    $0.start + $0.seconds <= priorPassage.start || $0.start >= priorPassage.start + priorPassage.seconds
                }) else {
                    throw Failure(message: "\(title) has no distinct passage for the Tone follow-up.")
                }
                anchor.wand.strength *= 0.5
                anchor.preset.strength *= 0.5
                tone = anchor
                tonePassage = next
            }
        }
        if let tone, let passage = tonePassage {
            var suggested = original, preset = original
            tone.wand.apply(to: &suggested)
            tone.preset.apply(to: &preset)
            let versions = [suggested, preset, original]
            let levels = [Loudness.measure(suggested), Loudness.measure(preset), originalLevel]
            key.songs.append(SongAudit(title: title, originalSHA256: originalSHA, analysisKey: analysis.key,
                                       stems: project.file.stems, autoMix: nil,
                                       candidatePreDelivery: levels[0], originalBeforeDelivery: originalLevel, delivered: levels,
                                       toneComparison: tone))
            let methods = retest?.mode == .toneWeaker
                ? ["Weaker Tone wand", "Weaker Tone preset", "Original Suno master"]
                : ["Tone wand", "Saved Tone preset", "Original Suno master"]
            try writeTrials(title: title, versions: versions, methods: methods,
                            ranges: [passage], monitors: eqRetestMonitors, reference: nil, audio: audio,
                            key: &key, ordering: &ordering, trials: &trials, progress: progress)
            return
        }
        let plan: MixPlan
        if retest != nil {
            guard let savedPlan = saved?.autoMix, savedPlan.profile == profile else {
                throw Failure(message: "\(title) needs a saved Auto-Mix at the source audition's delivery profile.")
            }
            plan = savedPlan
            progress("\(title) · rendering the original audition's Auto-Mix")
        } else {
            guard let worker else { throw Failure(message: "A new Auto-Mix requires the worker.") }
            progress("\(title) · current Auto-Mix")
            plan = try AutoMix.run(project, worker: worker, ffmpeg: ffmpeg, profile: profile, savePlan: false)
        }
        let current = Exporter.render(project, plan.settings)
        let candidate: Candidate
        let methods: [String], monitors: [String]
        let ranges: [Passage]
        let stronger = retest?.mode == .sectionAwareStronger
        let eqOnly = retest?.mode == .stemEQOnly
        let sectionAware = retest?.mode == .sectionAware || stronger || eqOnly
        var handoff: SectionAwarePrototype.Decisions?
        if sectionAware {
            let result = try SectionAwarePrototype.build(project: project, analysis: analysis, original: original,
                                                         treatment: eqOnly ? .eqOnly : (stronger ? .stronger : nil))
            handoff = result.decisions
            progress("\(title) · vocal gives way to \(result.decisions.foregroundAfter) at \(String(format: "%.2f", result.decisions.handoffSeconds)) s")
            candidate = Candidate(buffer: result.buffer, loudness: Loudness.measure(result.buffer))
            let label = eqOnly ? "Per-stem EQ only" : (stronger ? "Stronger section-aware prototype" : sectionMethods[1])
            methods = [sectionMethods[0], label, sectionMethods[2]]
            monitors = eqRetestMonitors
            ranges = [result.passage]
            if eqOnly, let retest {
                let samePassage = monitors.allSatisfy { monitor in
                    retest.index.trials.contains {
                        $0.song == title && $0.playback == MonitorSim.named(monitor).name &&
                            $0.passage == result.passage.name && $0.start == result.passage.start &&
                            $0.seconds == result.passage.seconds
                    }
                }
                guard samePassage else {
                    throw Failure(message: "The stem EQ retest requires the same passage in the source handoff audition.")
                }
            }
        } else if let retest {
            progress("\(title) · master EQ only")
            let eqOnly = master(original, settings: masterEQOnly(plan.settings))
            candidate = Candidate(buffer: eqOnly, loudness: Loudness.measure(eqOnly))
            methods = eqRetestMethods
            monitors = eqRetestMonitors
            ranges = try retest.passages(for: title, duration: duration)
        } else {
            progress("\(title) · residual-aware candidate")
            candidate = try conservative(project, groups: groups, auto: plan.settings, original: original, level: originalLevel)
            methods = Self.methods
            monitors = Self.monitors
            ranges = try passages(analysis, duration: duration)
        }
        let safeOriginal = try sectionAware ? original : delivery(original, measured: originalLevel, profile: profile)
        let safeCandidate = try sectionAware ? candidate.buffer : delivery(candidate.buffer, measured: candidate.loudness, profile: profile)
        let versions = [current, safeCandidate, safeOriginal]
        let levels = versions.map(Loudness.measure)
        guard sectionAware || levels.dropFirst().allSatisfy({ ($0.truePeakDBTP ?? .infinity) <= profile.truePeakDBTP }) else {
            throw Failure(message: "\(title) exceeded the PCM delivery ceiling after gain fitting.")
        }
        key.songs.append(SongAudit(title: title, originalSHA256: originalSHA,
                                   analysisKey: analysis.key, stems: project.file.stems, autoMix: plan,
                                   residualDB: candidate.residualDB, residualCorrelation: candidate.residualCorrelation,
                                   candidateStemBlend: candidate.stemBlend, candidateToneScale: candidate.toneScale,
                                   candidatePreDelivery: candidate.loudness, originalBeforeDelivery: originalLevel,
                                   delivered: levels, sectionAware: handoff))
        try writeTrials(title: title, versions: versions, methods: methods, ranges: ranges, monitors: monitors,
                        reference: sectionAware ? versions.count - 1 : nil, audio: audio,
                        key: &key, ordering: &ordering, trials: &trials, progress: progress)
    }

    private static func writeTrials(title: String, versions: [StereoBuffer], methods: [String], ranges: [Passage],
                                    monitors: [String], reference: Int?, audio: URL, key: inout Key,
                                    ordering: inout Ordering, trials: inout [Trial], progress: (String) -> Void) throws {
        for passage in ranges {
            progress("\(title) · \(passage.name)")
            for monitorID in monitors {
                let sim = MonitorSim.named(monitorID)
                let heard = versions.map { excerpt($0, passage: passage, monitor: sim) }
                let match = try match(heard, reference: reference)
                let order = ordering.next()
                let id = String(format: "%03d", trials.count + 1)
                let names = ["a", "b", "c"]
                var encoded: [String] = []
                var answer: [Answer] = []
                for (i, pick) in order.enumerated() {
                    let file = audio.appendingPathComponent("\(id)-\(names[i]).wav")
                    try WAV.write24(match.buffers[pick], to: file)
                    let data = try Data(contentsOf: file)
                    let measured = Loudness.measure(try WAV.read(file))
                    answer.append(Answer(method: methods[pick], matchGainDB: match.gains[pick],
                                         beforeMatch: match.input[pick], heard: measured, wavSHA256: SHA256.hex(data)))
                    encoded.append(data.base64EncodedString())
                    try FileManager.default.removeItem(at: file)
                }
                let matched = answer.compactMap { $0.heard.integratedLUFS }
                guard matched.count == 3, spread(matched) <= toleranceLU,
                      answer.allSatisfy({ ($0.heard.truePeakDBTP ?? .infinity) <= -0.99 }) else {
                    throw Failure(message: "Trial \(id) failed matching or headroom after PCM quantization.")
                }
                try script(encoded, variable: "auditionAudio", to: audio.appendingPathComponent("\(id).js"))
                key.answers[id] = answer
                trials.append(Trial(id: id, song: title, passage: passage.name, start: passage.start,
                                    seconds: Double(heard[0].frames) / heard[0].sampleRate, playback: sim.name))
            }
        }
        progress("\(title) · verified \(ranges.count * monitors.count) trials")
    }

    static func passages(_ analysis: Analysis, duration: Double) throws -> [Passage] {
        let seconds = 10.0
        guard duration >= 3, let mix = analysis.tracks["mix"] else {
            throw Failure(message: "A comparison needs at least three seconds of analysed music.")
        }
        if duration < 3 * seconds {
            return [Passage(name: "Main passage", start: max(0, (duration - seconds) / 2), seconds: min(duration, seconds))]
        }
        let full = analysis.sections.filter { $0.kind == "full" && $0.end - $0.start >= seconds }
        let voices = analysis.tracks["vocals"]?.frames.levelDB
        let hatsAndHits = analysis.tracks["drums"]?.onsets ?? mix.onsets
        let candidates = stride(from: 0.0, through: duration - seconds, by: 1.0).compactMap { start -> (Double, Double, Double, Double)? in
            let a = Int((start / analysis.frameS).rounded()), b = Int(((start + seconds) / analysis.frameS).rounded())
            guard b <= analysis.frameCount, a < b else { return nil }
            let frames = a..<b
            let loud = average(mix.frames.levelDB, frames)
            guard loud > -55 else { return nil }
            let inside = full.contains { start >= $0.start && start + seconds <= $0.end }
            let vocal = voices.map { average($0, frames) } ?? -100
            let hitPower = hatsAndHits.reduce(0.0) { partial, hit in
                guard hit.count >= 2, hit[0] >= start, hit[0] < start + seconds else { return partial }
                return partial + hit[1]
            }
            return (start, loud + (inside ? 20 : 0), vocal > -45 ? vocal - loud : -loud - 70, hitPower)
        }
        guard let dense = candidates.max(by: { $0.1 < $1.1 }) else {
            throw Failure(message: "No audible passage found in the analysis.")
        }
        let outsideDense = candidates.filter { abs($0.0 - dense.0) >= seconds }
        let vocal = outsideDense.max { $0.2 < $1.2 }
        let outsideVocal = outsideDense.filter { trial in vocal.map { abs(trial.0 - $0.0) >= seconds } ?? true }
        let attacks = outsideVocal.max { $0.3 < $1.3 }
        var result = [Passage(name: "Dense passage", start: dense.0, seconds: seconds)]
        if let vocal { result.append(Passage(name: voices == nil ? "Sparse passage" : "Vocal passage", start: vocal.0, seconds: seconds)) }
        if let attacks { result.append(Passage(name: "Rhythmic passage", start: attacks.0, seconds: seconds)) }
        return result
    }

    static func average(_ input: [Double?], _ frames: Range<Int>) -> Double {
        let values = input[frames.clamped(to: input.indices)].compactMap { $0 }
        let energy = values.reduce(0.0) { $0 + pow(10, $1 / 10) }
        return energy > 0 ? 10 * log10(energy / Double(values.count)) : -100
    }

    static func conservative(_ project: Project, groups: [String], auto: MixSettings,
                             original: StereoBuffer, level: Loudness) throws -> Candidate {
        var stems = auto
        stems.master = .init()
        stems.stems["residual"] = nil
        for group in groups where group != "residual" {
            stems.stems[group]?.transient = nil
            stems.stems[group]?.compressor = nil
            if var current = stems.stems[group] {
                for i in current.dynamics.indices { current.dynamics[i].maxCutDB = min(1, current.dynamics[i].maxCutDB) }
                stems.stems[group] = current
            }
        }
        let processed = Exporter.render(project, stems)
        let residual = try project.file.stems.first(where: { $0.group == "residual" }).map {
            try WAV.read(project.folder.appendingPathComponent($0.file))
        }
        if let residual, residual.frames != original.frames || residual.sampleRate != original.sampleRate {
            throw Failure(message: "The residual does not align with the original master.")
        }
        let relationship = residual.map { residualRelationship($0, original: original) }
        let confidence = stemConfidence(residualDB: relationship?.db, correlation: relationship?.correlation)
        var scale = 1.0
        // Preserve the original section-level range and peak-to-loudness ratio within 0.5 LU/dB.
        // Fall back to the original if neither bounded move meets both guards.
        for _ in 0..<4 {
            var shaped = MixSettings()
            shaped.master.eq = auto.master.eq.map {
                .init($0.type, $0.hz, gainDB: min(0.75, max(-0.75, $0.gainDB * 0.35)) * scale, q: $0.q, note: $0.note)
            }
            let blended = blend(original, with: processed, amount: confidence * scale)
            let buffer = master(blended, settings: shaped)
            let measured = Loudness.measure(buffer)
            if preservesDynamics(measured, relativeTo: level) {
                return Candidate(buffer: buffer, residualDB: relationship?.db, residualCorrelation: relationship?.correlation,
                                 stemBlend: confidence * scale, toneScale: scale, loudness: measured)
            }
            scale *= 0.5
        }
        return Candidate(buffer: original, residualDB: relationship?.db, residualCorrelation: relationship?.correlation,
                         stemBlend: 0, toneScale: 0, loudness: level)
    }

    static func residualRelationship(_ residual: StereoBuffer, original: StereoBuffer) -> (db: Double?, correlation: Double?) {
        var eR = 0.0, eO = 0.0, eKept = 0.0, cross = 0.0
        for (res, dry) in [(residual.left, original.left), (residual.right, original.right)] {
            for i in dry.indices {
                let r = Double(res[i]), o = Double(dry[i]), kept = o - r
                eR += r * r
                eO += o * o
                eKept += kept * kept
                cross += r * kept
            }
        }
        let db = eR > 0 && eO > 0 ? 10 * log10(eR / eO) : nil
        let corr = eR > 0 && eKept > 0 ? cross / sqrt(eR * eKept) : nil
        return (db, corr)
    }

    static func stemConfidence(residualDB: Double?, correlation: Double?) -> Double {
        guard let residualDB else { return 0.45 }
        let blend = 0.45 * min(1, max(0, (-residualDB - 3) / 21))
        let cancellation = min(1, max(0, -(correlation ?? 0)))
        return blend * (1 - 0.65 * cancellation)
    }

    static func preservesDynamics(_ candidate: Loudness, relativeTo original: Loudness) -> Bool {
        guard let a = candidate.integratedLUFS, let aPeak = candidate.truePeakDBTP,
              let b = original.integratedLUFS, let bPeak = original.truePeakDBTP else { return false }
        let rangeOK = (original.lraLU ?? 0) - (candidate.lraLU ?? 0) <= 0.5
        return rangeOK && (bPeak - b) - (aPeak - a) <= 0.5
    }

    static func blend(_ a: StereoBuffer, with b: StereoBuffer, amount: Double) -> StereoBuffer {
        let wet = Float(amount)
        func channel(_ dry: [Float], _ other: [Float]) -> [Float] {
            zip(dry, other).map { $0 + wet * ($1 - $0) }
        }
        return StereoBuffer(left: channel(a.left, b.left), right: channel(a.right, b.right), sampleRate: a.sampleRate)
    }

    static func master(_ input: StereoBuffer, settings: MixSettings) -> StereoBuffer {
        let mixer = Mixer(sampleRate: input.sampleRate)
        mixer.addStem("Mix", input)
        settings.apply(to: mixer, groups: ["mix"])
        mixer.reset()
        return mixer.renderOffline(frames: input.frames)
    }

    static func masterEQOnly(_ auto: MixSettings) -> MixSettings {
        var result = MixSettings()
        result.master.eq = auto.master.eq
        return result
    }

    static func gain(_ input: StereoBuffer, _ dB: Double) -> StereoBuffer {
        let multiplier = Float(pow(10, dB / 20))
        return StereoBuffer(left: input.left.map { $0 * multiplier }, right: input.right.map { $0 * multiplier },
                            sampleRate: input.sampleRate)
    }

    static func delivery(_ input: StereoBuffer, measured: Loudness, profile: LoudnessProfile) throws -> StereoBuffer {
        guard let level = measured.integratedLUFS, let peak = measured.truePeakDBTP else {
            throw Failure(message: "The source has no measurable loudness or true peak.")
        }
        return gain(input, min(profile.integratedLUFS - level, profile.truePeakDBTP - peak - 0.02))
    }

    /// Simulate using the live core, with one second of monitor filter history before the excerpt.
    /// The mastering candidates themselves are rendered continuously from the start of the song.
    static func excerpt(_ input: StereoBuffer, passage: Passage, monitor: MonitorSim) -> StereoBuffer {
        let start = Int((passage.start * input.sampleRate).rounded())
        let end = min(input.frames, start + Int((passage.seconds * input.sampleRate).rounded()))
        let preroll = monitor.id == "flat" ? 0 : min(start, Int(input.sampleRate))
        let range = (start - preroll)..<end
        var clip = StereoBuffer(left: Array(input.left[range]), right: Array(input.right[range]), sampleRate: input.sampleRate)
        if monitor.id != "flat" {
            let mixer = Mixer(sampleRate: clip.sampleRate)
            mixer.addStem("Mix", clip)
            mixer.setMonitor(monitor.core)
            mixer.reset()
            clip = mixer.renderLive(frames: clip.frames).heard
            clip.left.removeFirst(preroll)
            clip.right.removeFirst(preroll)
        }
        // Identical short fades give the loop clean boundaries.
        let fade = min(clip.frames / 2, Int(0.012 * clip.sampleRate))
        for i in 0..<fade {
            let envelope = Float(i) / Float(fade)
            let tail = clip.frames - 1 - i
            clip.left[i] *= envelope
            clip.right[i] *= envelope
            clip.left[tail] *= envelope
            clip.right[tail] *= envelope
        }
        return clip
    }

    static func match(_ inputs: [StereoBuffer], reference: Int? = nil) throws
        -> (buffers: [StereoBuffer], input: [Loudness], gains: [Double]) {
        let measured = inputs.map(Loudness.measure)
        if let reference {
            guard measured.indices.contains(reference), let target = measured[reference].integratedLUFS,
                  let gains = referenceGains(measured, target: target) else {
                throw Failure(message: "Cannot keep this passage at the original's loudness within the audition true-peak ceiling.")
            }
            return (zip(inputs, gains).map { gain($0, $1) }, measured, gains)
        }
        let usable = measured.compactMap { m -> Double? in
            guard let lufs = m.integratedLUFS, let peak = m.truePeakDBTP else { return nil }
            return lufs + min(0, -1.02 - peak)
        }
        guard usable.count == inputs.count, let target = usable.min() else {
            throw Failure(message: "Cannot match an inaudible version in this passage and playback simulation.")
        }
        let gains = measured.compactMap { $0.integratedLUFS.map { target - $0 } }
        return (zip(inputs, gains).map { gain($0, $1) }, measured, gains)
    }

    private static func referenceGains(_ measured: [Loudness], target: Double) -> [Double]? {
        let gains = measured.compactMap { level -> Double? in
            guard let lufs = level.integratedLUFS, let peak = level.truePeakDBTP,
                  peak + target - lufs <= -1.02 else { return nil }
            return target - lufs
        }
        return gains.count == measured.count ? gains : nil
    }

    static func spread(_ values: [Double]) -> Double { (values.max() ?? 0) - (values.min() ?? 0) }
}
