import Foundation
import Testing
@testable import StemForgeKit

@Suite struct WholeMixToneTests {
    @Test func factoryCurvesKeepAllBandsAndSliderEdits() throws {
        let presets = MixPreset.all("tone")
        let factory = MixPreset.toneOrder.compactMap { id in presets.first { $0.id == id } }
        #expect(factory.map(\.name) == ["Flat", "Warm & Smooth", "Clarity", "Live", "Vocal", "Bass Boosted", "Cinematic"])
        let curves = try factory.map { try #require($0.tone).bandGains }
        #expect(Set(curves).count == 7)
        #expect(curves.allSatisfy { $0.count == 50 })
        #expect(curves[0].allSatisfy { $0 == 0 })

        var warm = try #require(factory[1].tone)
        #expect(warm[.bass] == 0)
        warm[.presence] = 0.4
        let edited = warm.bandGains
        #expect(edited != curves[1])
        warm.strength = 0.5
        #expect(warm.bandGains == edited.map { $0 * 0.5 })
        let file = MixPreset(scope: "tone", id: "my-tone", name: "My Tone", tone: warm.forMaster)
        #expect(try JSONDecoder().decode(MixPreset.self, from: JSONEncoder().encode(file)).tone == warm)

        let legacy = Data(#"{"levels":{"bass":0.4},"strength":1,"bypass":false}"#.utf8)
        let opened = try JSONDecoder().decode(WholeMixTone.self, from: legacy)
        #expect(opened[.bass] == 0.4 && opened.baseCurve == nil)
    }

    @Test func wandShowsTheCurveAndOnlyRemembersAnExplicitKeep() throws {
        let suite = "stem-forge-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let factory = MixPreset.all("tone").filter { MixPreset.toneOrder.contains($0.id) }
        let desk = ToneDesk(defaults: defaults, presets: factory)
        let context = ToneContext(analysis: nil)
        let options = desk.creativeOptions(song: "song", context: context)
        #expect(Set(options.map { $0.tone.bandGains }).count == 6)
        let first = try #require(options.first)
        let factoryTone = try #require(factory.first { $0.name == first.name }?.tone)
        #expect(WholeMixTone.Axis.allCases.contains { first.tone[$0] != 0 })
        let expected = factoryTone.bandGains.map { $0 * first.tone.strength }
        #expect(zip(first.tone.bandGains, expected).allSatisfy { abs($0 - $1) < 1e-10 })

        var choice = try #require(factory.first { $0.id == "vocal" }?.tone)
        choice[.body] = 0.4
        choice.strength = 0.7
        _ = desk.select(try #require(factory.first { $0.id == "vocal" }), bypass: false)
        desk.noteEdit()
        let reopened = ToneDesk(defaults: defaults, presets: factory)
        #expect(reopened.creativeOptions(song: "song", context: context).map { $0.tone.bandGains }
                == options.map { $0.tone.bandGains })
        desk.recordKeep(choice, song: "song", context: context)
        let kept = ToneDesk(defaults: defaults, presets: factory)
        let adapted = try #require(kept.creativeOptions(song: "song", context: context).first { $0.name == first.name })
        #expect(adapted.tone.bandGains != first.tone.bandGains)
        choice.bypass = true
        desk.recordKeep(choice, song: "song", context: context)
        let bypassed = ToneDesk(defaults: defaults, presets: factory)
        let flatPreference = try #require(bypassed.creativeOptions(song: "song", context: context).first { $0.name == first.name })
        #expect(zip(flatPreference.tone.bandGains, first.tone.bandGains).allSatisfy { abs($0 - $1 * 0.7) < 1e-10 })
    }

    @Test func tempoRequiresRepeatedAttacks() {
        let onsets: [[Double]] = (0..<50).map { i in
            let beat = 0.02 + Double(i) * 0.6
            let jitter = Double(i % 5 - 2) * 0.003
            return [beat + jitter, 1.0]
        }
        let estimate = ToneContext.estimateTempo(onsets: onsets)
        #expect(abs((estimate ?? 0) - 100) <= 2)
        #expect(ToneContext.estimateTempo(onsets: [[1, 1], [3, 0.7], [5, 0.9]]) == nil)
    }

    @Test func controlsDriveAllFiftyBandsAndScaleWithStrength() {
        #expect(WholeMixTone.available)
        var tone = WholeMixTone()
        #expect(tone.bandGains.count == 50)
        #expect(tone.bandGains.allSatisfy { $0 == 0 })
        for axis in WholeMixTone.Axis.allCases {
            tone[axis] = 1
            let reference = tone.bandGains
            #expect(reference.contains { $0 > 0.1 })
            tone.strength = 2
            #expect(tone.bandGains == reference.map { $0 * 2 })
            tone.strength = 1
            tone[axis] = -1
            #expect(tone.bandGains == reference.map(-))
            tone[axis] = 0
        }
    }

    @Test func toneChangesPlaybackAndMatchesBypassWithoutChangingExport() throws {
        let rate = 48_000.0
        let samples = (0..<Int(5 * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.14 * sin(2 * .pi * 63 * t) + 0.1 * sin(2 * .pi * 2000 * t))
        }
        let source = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let mixer = Mixer(sampleRate: rate)
        mixer.addStem("Mix", source)
        var settings = WholeMixTone()
        settings[.bass] = 0.85
        settings[.presence] = 0.35
        settings.strength = 1.4
        mixer.setTone(settings)
        mixer.reset()
        let processed = mixer.renderLive(frames: source.frames, blocks: [255, 512, 159])
        #expect(NullTest.compare(processed.exported, source).identicalBits)

        settings.bypass = true
        mixer.setTone(settings)
        mixer.reset()
        let bypass = mixer.renderLive(frames: source.frames).heard

        func tail(_ buffer: StereoBuffer) -> StereoBuffer {
            StereoBuffer(left: Array(buffer.left.suffix(96_000)), right: Array(buffer.right.suffix(96_000)), sampleRate: rate)
        }
        let wetTail = tail(processed.heard), dryTail = tail(bypass)
        let a = try #require(Loudness.measure(wetTail).integratedLUFS)
        let b = try #require(Loudness.measure(dryTail).integratedLUFS)
        #expect(abs(a - b) < 0.15)
        #expect(NullTest.compare(wetTail, dryTail).residualPeakDBFS > -25)

        settings.strength = 0
        mixer.setTone(settings)
        mixer.reset()
        #expect(NullTest.compare(mixer.renderLive(frames: source.frames).heard, source).identicalBits)
    }

    @Test func liveBypassSwitchRemainsMatchedAndBelowFullScale() throws {
        let rate = 48_000.0
        let samples = (0..<Int(8 * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.5 * sin(2 * .pi * 63 * t) + 0.35 * sin(2 * .pi * 2100 * t))
        }
        let source = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let mixer = Mixer(sampleRate: rate)
        mixer.addStem("Mix", source)
        var tone = WholeMixTone()
        tone[.bass] = 1
        tone.strength = 2
        mixer.setTone(tone)
        mixer.reset()
        let wet = mixer.renderLive(frames: Int(4 * rate)).heard
        tone.bypass = true
        mixer.setTone(tone)
        let dry = mixer.renderLive(frames: Int(4 * rate)).heard
        for buffer in [wet, dry] {
            #expect(buffer.left.allSatisfy { abs($0) < 0.9 })
        }
        func endLevel(_ buffer: StereoBuffer) throws -> Double {
            let tail = StereoBuffer(left: Array(buffer.left.suffix(96_000)), right: Array(buffer.right.suffix(96_000)), sampleRate: rate)
            return try #require(Loudness.measure(tail).integratedLUFS)
        }
        #expect(abs(try endLevel(wet) - endLevel(dry)) < 0.15)
    }

    @Test func appliedToneExportsAtOriginalLoudnessAndRerendersExactly() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sf-master-tone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let rate = 48_000.0
        let samples = (0..<Int(2 * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.06 * sin(2 * .pi * 63 * t) + 0.11 * sin(2 * .pi * 2000 * t))
        }
        let source = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let sourceURL = tmp.appendingPathComponent("stem.wav")
        try WAV.writeFloat(source, to: sourceURL)
        let stem = ProjectStem(group: "residual", label: "Residual", file: "stem.wav", members: [],
                               sha256: try SHA256.hex(contentsOf: sourceURL))
        let file = ProjectFile(created: "", mode: "stems", input: "Song Stems", inputSHA256: "", reference: "stem.wav",
                               settings: .init(), sampleRate: rate, frames: source.frames, stems: [stem], log: [], worker: .null)
        try JSONEncoder().encode(file).write(to: tmp.appendingPathComponent(ProjectFile.fileName))
        let project = try Project(folder: tmp)
        let options = ToneDesk(presets: MixPreset.all("tone")).creativeOptions(song: "test", context: ToneContext(analysis: nil))
        let configuration = ToneAudition.Configuration(settings: .init(), monitor: .flat, current: WholeMixTone())
        let comparison = try #require(ToneAudition.prepare(project: project, configuration: configuration,
                                                          position: 0, options: options))
        let levels = [comparison.current, comparison.suggestion].map(Loudness.measure)
        #expect(BlindAudition.spread(levels.compactMap(\.integratedLUFS)) < 0.1)
        #expect(levels.allSatisfy { ($0.truePeakDBTP ?? .infinity) <= -0.99 })
        #expect(!ToneAudition.isDistinct(comparison.current, comparison.current))
        let same = ToneDesk.Suggestion(tone: configuration.current, name: "Same")
        #expect(ToneAudition.prepare(project: project, configuration: configuration, position: 0, options: [same]) == nil)
        var bypassedTone = comparison.option.tone
        bypassedTone.bypass = true
        let bypassedConfig = ToneAudition.Configuration(settings: .init(), monitor: .flat, current: bypassedTone)
        let bypassedComparison = try #require(ToneAudition.prepare(project: project, configuration: bypassedConfig,
                                                                  position: 0, options: options))
        #expect(bypassedComparison.current.left == comparison.current.left)
        let profile = try #require(LoudnessProfile.named("youtube"))
        var plan = MixPlan.byHand(analysisKey: "", profile: profile, before: Loudness.measure(source))
        plan.settings.master.driveDB = -8
        plan.settings.master.limiter = .init(ceilingDBTP: -2)
        let legacy = tmp.appendingPathComponent("legacy")
        let (_, dry) = try Exporter.export(project: project, plan: plan, to: legacy, options: .init(stems: true))

        var tone = WholeMixTone()
        tone[.bass] = 0.7
        tone[.presence] = 0.3
        tone.bypass = true
        let folder = tmp.appendingPathComponent("toned")
        let opts = ExportOptions(stems: true, youtube: true, wholeMixTone: tone)
        let (url, wet) = try Exporter.export(project: project, plan: plan, to: folder, options: opts)
        let master = try #require(wet.outputs.first { $0.kind == "master" })
        let toned = try WAV.read(folder.appendingPathComponent(master.file))
        let measured = Loudness.measure(toned)
        let report = try #require(wet.masterTone)
        let original = try #require(plan.before.integratedLUFS)
        #expect(abs(try #require(measured.integratedLUFS) - original) < 0.05)
        #expect(report.originalLUFS == original)
        #expect(report.ceilingDBTP == -2)
        #expect(try #require(measured.truePeakDBTP) <= -2)
        #expect(wet.outputs.first { $0.kind == "stem" }?.sha256 == dry.outputs.first { $0.kind == "stem" }?.sha256)
        #expect(wet.options.wholeMixTone == tone.forMaster)

        // The printed waveform uses the same fixed filter bank and one gain.
        var reference = Exporter.render(project, plan.settings)
        tone.apply(to: &reference)
        let gain = Float(pow(10, report.gainDB / 20))
        reference.left = reference.left.map { $0 * gain }
        reference.right = reference.right.map { $0 * gain }
        #expect(NullTest.compare(toned, reference, thresholdDBFS: -120).passed)

        let yt = try #require(wet.youtube)
        #expect(abs(try #require(yt.file.integratedLUFS) + 14) < 0.05)
        let checks = try Exporter.rerender(url, scratch: tmp.appendingPathComponent("rerender"))
        #expect(checks.count == 3 && checks.allSatisfy(\.matches))

        let signal = tmp.appendingPathComponent("cancel")
        #expect(throws: ExportError.self) {
            try Exporter.export(project: project, plan: plan, to: folder, options: opts, progress: { _, stage in
                if stage == "Writing the project file" { try? Data().write(to: signal) }
            }, cancelled: { FileManager.default.fileExists(atPath: signal.path) })
        }
        #expect(try Exporter.readManifest(url).outputs.map(\.sha256) == wet.outputs.map(\.sha256))
        #expect(try SHA256.hex(contentsOf: folder.appendingPathComponent(master.file)) == master.sha256)
    }

    @Test func headroomWinsWhenOriginalLoudnessWouldCauseOvers() throws {
        // A short, loud transient sits above the sustained level.
        let rate = 48_000.0
        var samples = (0..<Int(2 * rate)).map { Float(0.04 * sin(Double($0) * 0.11)) }
        samples[6000] = 1.4
        var audio = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let target = try #require(Loudness.measure(audio).integratedLUFS)
        let fit = try Exporter.matchLoudness(&audio, target: target, ceiling: -1, cancelled: { false })
        #expect(try #require(fit.loudness.truePeakDBTP) <= -1)
        #expect(try #require(fit.loudness.integratedLUFS) < target - 3)
        // The transient and the underlying audio receive the same gain.
        #expect(abs(audio.left[6000] / samples[6000] - audio.left[100] / samples[100]) < 0.000001)

        var limited = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let gentlerFit = try Exporter.matchLoudness(&limited, target: target, ceiling: -1, peakReductionBudgetDB: 1, cancelled: { false })
        #expect(try #require(gentlerFit.loudness.truePeakDBTP) <= -1)
        #expect(gentlerFit.peakReductionDB > 0 && gentlerFit.peakReductionDB <= 1.01)
        #expect(try #require(gentlerFit.loudness.integratedLUFS) > #require(fit.loudness.integratedLUFS) + 0.5)
        #expect(limited.left.indices.max { abs(limited.left[$0]) < abs(limited.left[$1]) } == 6000)
    }
}
