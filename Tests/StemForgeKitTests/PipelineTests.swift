import Foundation
import Testing
@testable import StemForgeKit

/// Phase 1's acceptance test, on synthetic material so it runs anywhere the
/// worker's environment exists: a folder of stems (mode B) with an empty stem
/// and a bleed copy goes through the worker's cleanup, and the bypassed mix
/// rendered by the DSP core must null against the original within −90 dBFS.
@Suite struct PipelineTests {
    static var workerAvailable: Bool {
        guard let (py, _) = try? WorkerClient.locate() else { return false }
        return py.path.contains(".venv")
    }

    @Test(.enabled(if: PipelineTests.workerAvailable))
    func stemFolderNullsAgainstOriginal() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sf-pipeline-\(UUID().uuidString)")
        let stems = tmp.appendingPathComponent("Song Stems")
        try FileManager.default.createDirectory(at: stems, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let gen = TestStems.generate(seconds: 6)
        let names = ["kick": "Drums", "bass": "Bass", "hats": "Percussion", "snare": "Snare",
                     "pad": "Synth", "lead": "Lead Vocals"]
        var original = StereoBuffer(left: .init(repeating: 0, count: gen[0].1.left.count),
                                    right: .init(repeating: 0, count: gen[0].1.left.count), sampleRate: 48000)
        for (i, (n, b)) in gen.enumerated() {
            try WAV.writeFloat(b, to: stems.appendingPathComponent("\(i) \(names[n]!).wav"))
            for k in 0..<b.left.count { original.left[k] += b.left[k]; original.right[k] += b.right[k] }
        }
        // An empty stem and a stem that is a quiet copy of the lead (bleed).
        let silent = StereoBuffer(left: .init(repeating: 0, count: original.left.count),
                                  right: .init(repeating: 0, count: original.left.count), sampleRate: 48000)
        try WAV.writeFloat(silent, to: stems.appendingPathComponent("6 Guitar.wav"))
        let lead = gen.first { $0.0 == "lead" }!.1
        let bleed = StereoBuffer(left: lead.left.map { $0 * 0.2 }, right: lead.right.map { $0 * 0.2 }, sampleRate: 48000)
        try WAV.writeFloat(bleed, to: stems.appendingPathComponent("7 Other.wav"))
        for k in 0..<original.left.count {
            // The master holds something no stem has: it must end up in Residual.
            let extra = Float(0.05 * sin(2 * Double.pi * 3000 * Double(k) / 48000))
            original.left[k] += bleed.left[k] + extra
            original.right[k] += bleed.right[k] + extra
        }
        let mix = tmp.appendingPathComponent("Song.wav")
        try WAV.writeFloat(original, to: mix)

        let (py, script) = try WorkerClient.locate()
        var log: [String] = []
        let project = try Pipeline.run(.init(source: stems, original: mix, projectsFolder: tmp),
                                       worker: try WorkerClient(python: py, script: script),
                                       progress: { _, _ in }, log: { log.append($0) })
        let groups = project.file.stems.map(\.group)
        #expect(groups == ["vocals", "drums", "bass", "melodic", "residual"])
        #expect(log.contains { $0.hasPrefix("Guitar:") && $0.contains("dropped") })
        #expect(log.contains { $0.hasPrefix("Other:") && $0.contains("merged into Vocals") })
        let null = try #require(project.file.nullTest)
        #expect(null.passed, "\(null)")
        // Reopening the project and running it again gives the same answer.
        #expect(try Project(folder: project.folder).nullTest().residualPeakDBFS == null.residualPeakDBFS)

        // Phase 3: the auto-mix on the same project, for two profiles, twice.
        let worker = try WorkerClient(python: py, script: script)
        for profile in [LoudnessProfile.named("youtube")!, LoudnessProfile.named("car")!] {
            let plan = try AutoMix.run(project, worker: worker, ffmpeg: nil, profile: profile)
            let lufs = try #require(plan.after.integratedLUFS)
            // Either on target, or below it with the log saying the song tops out there.
            let toppedOut = plan.decisions.contains { $0.text.contains("can't be reached") }
            #expect(abs(lufs - profile.integratedLUFS) <= 0.1 || (toppedOut && lufs < profile.integratedLUFS), "\(profile.id): \(lufs)")
            #expect((plan.after.truePeakDBTP ?? 0) <= profile.truePeakDBTP + 0.05)
            #expect(plan.decisions.contains { $0.target == "bass" && $0.control == "harmonics" })
            #expect(plan.decisions.contains { $0.target == "vocals" && $0.text.contains("high-pass") })
            #expect(plan.decisions.contains { $0.target == "master" && $0.control == "limiter" })
            #expect(plan.settings.stems["bass"]?.monoBelowHz == AutoMix.bassMonoHz)
            let again = try AutoMix.run(Project(folder: project.folder), worker: worker, ffmpeg: nil, profile: profile)
            #expect(again.settings == plan.settings)
            #expect(again.decisions == plan.decisions)
            #expect(try project.loadMix()?.settings == plan.settings)
        }
    }
}
