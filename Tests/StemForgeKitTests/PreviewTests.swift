import Foundation
import Testing
@testable import StemForgeKit
import SFCore

/// Phase 4's helpers: the fast render, holding the target, presets, the spectrum.
@Suite struct PreviewTests {
    @Test func onlyTheLatestDeskRequestRunsAndPublishes() {
        let queue = LatestPreviewWork(label: "stemforge.tests.preview-work")
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        queue.submit { request -> Int in
            started.signal()
            _ = release.wait(timeout: .now() + 5)
            #expect(request.isCancelled)
            return 1
        } completion: { _, _ in
            Issue.record("A superseded running request published a result")
        }
        #expect(started.wait(timeout: .now() + 5) == .success)
        queue.submit { _ in
            Issue.record("A superseded queued request ran")
            return 2
        } completion: { _, _ in
            Issue.record("A superseded queued request published a result")
        }
        queue.submit { _ in 3 } completion: { request, result in
            #expect(!request.isCancelled)
            #expect((try? result.get()) == 3)
            finished.signal()
        }
        release.signal()
        #expect(finished.wait(timeout: .now() + 5) == .success)
    }

    static func project() -> (mixer: Mixer, groups: [String]) {
        let mixer = Mixer(sampleRate: 48000)
        var names: [String] = []
        for (n, b) in TestStems.generate(seconds: 20) { mixer.addStem(n, b); names.append(n) }
        return (mixer, names)
    }

    static func tuned(_ p: (mixer: Mixer, groups: [String])) -> MixSettings {
        var s = MixSettings()
        for g in p.groups {
            var st = MixSettings.StemSettings()
            st.eq = [.init("high_pass", 30), .init("peak", 3000, gainDB: 2, q: 1)]
            st.compressor = .init(thresholdDB: -24, ratio: 3, attackMS: 5, releaseMS: 120)
            st.transient = .init(attack: 0.4, maxDB: 4)
            s.stems[g] = st
        }
        s.master.compressor = .init(thresholdDB: -20, ratio: 1.5, attackMS: 30, releaseMS: 200)
        s.master.driveDB = 6
        s.master.limiter = .init(ceilingDBTP: -1)
        return s
    }

    /// Chunked rendering measures the same loudness as one pass.
    @Test func fastRenderMeasuresLikeOnePass() {
        let p = Self.project()
        let s = Self.tuned(p)
        s.apply(to: p.mixer, groups: p.groups)
        p.mixer.reset()
        let full = Loudness.measure(p.mixer.renderOffline(frames: p.mixer.length))
        let fast = FastRender(mixer: p.mixer, groups: p.groups, chunks: 6).render(s)
        #expect(fast.buffer.frames == p.mixer.length)
        #expect(abs((fast.loudness.integratedLUFS ?? 0) - (full.integratedLUFS ?? 99)) < 0.02)
        #expect(abs((fast.loudness.truePeakDBTP ?? 0) - (full.truePeakDBTP ?? 99)) < 0.05)
        // and it is deterministic
        let again = FastRender(mixer: p.mixer, groups: p.groups, chunks: 6).render(s)
        #expect(NullTest.compare(fast.buffer, again.buffer).identicalBits)
    }

    @Test func holdingTheTargetReachesIt() {
        let p = Self.project()
        let r = FastRender(mixer: p.mixer, groups: p.groups, chunks: 6)
        let fit = LoudnessFit.fit(Self.tuned(p), target: -14, renderer: r)
        if fit.plateauLUFS == nil {
            #expect(abs((fit.render.loudness.integratedLUFS ?? 0) + 14) <= 0.05)
        }
        #expect((fit.render.loudness.truePeakDBTP ?? 0) <= -0.95)
    }

    @Test func builtInPresetsLoad() {
        let stems = MixPreset.all("stem"), masters = MixPreset.all("master")
        #expect(stems.map(\.id) == MixPreset.order)
        #expect(masters.map(\.id) == MixPreset.order)
        for p in stems { for k in ["bass", "drums", "vocals", "other"] { #expect(p.kinds?[k] != nil) } }
        let profiles = Set(LoudnessProfile.all().map(\.id))
        for m in masters { #expect(m.master != nil && profiles.contains(m.profile ?? "")) }
        // applying keeps the balance
        var s = MixSettings.StemSettings(); s.gainDB = -3; s.pan = 0.2
        let applied = stems[0].applied(to: s, group: "backing_vocals")!
        #expect(applied.gainDB == -3 && applied.pan == 0.2 && applied.eq == stems[0].kinds!["vocals"]!.eq)
    }

    @Test func spectrumReadsASine() {
        let a = SpectrumAnalyzer(size: 4096)
        let fs = 48000.0, f = 48000.0 / 4096 * 100          // exactly on bin 100
        let x = (0..<4096).map { Float(0.5 * sin(2 * Double.pi * f * Double($0) / fs)) }
        let db = a.db(x)
        #expect(db.firstIndex(of: db.max()!) == 100)
        #expect(abs(db[100] + 6.02) < 0.1)
    }

    @Test func simulationsAreMonitoringOnly() {
        #expect(MonitorSim.all.count == 6)
        for sim in MonitorSim.all { #expect(sim.bands.count <= Int(SF_MAX_MONITOR_BANDS)) }
        #expect(MonitorSim.named("phone").mono)
    }
}
