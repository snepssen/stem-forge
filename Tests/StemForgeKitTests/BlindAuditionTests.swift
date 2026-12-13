import Foundation
import Testing
@testable import StemForgeKit

@Suite struct BlindAuditionTests {
    @Test func orderingIsRepeatableAndCounterbalanced() {
        var a = BlindAudition.Ordering(state: 32)
        var b = BlindAudition.Ordering(state: 32)
        let first = (0..<12).map { _ in a.next() }
        #expect(first == (0..<12).map { _ in b.next() })
        #expect(Set(first.prefix(6)).count == 6)
        #expect(Set(first.suffix(6)).count == 6)
    }

    @Test func matchingUsesWhatTheListenerHearsAndDoesNotBoost() throws {
        let rate = 48_000.0
        let x = (0..<Int(4 * rate)).map { i in
            let t = Double(i) / rate
            return Float(0.35 * sin(2 * .pi * 100 * t) + 0.06 * sin(2 * .pi * 1_000 * t))
        }
        let y = x.map { $0 * 0.5 }
        let z = x.map { $0 * 0.8 }
        let passage = BlindAudition.Passage(name: "Trial", start: 1, seconds: 3)
        let monitors = ["flat", "phone", "car"]
        for id in monitors {
            let sim = MonitorSim.named(id)
            let clips = [x, y, z].map {
                BlindAudition.excerpt(StereoBuffer(left: $0, right: $0, sampleRate: rate), passage: passage, monitor: sim)
            }
            let matched = try BlindAudition.match(clips)
            let levels = matched.buffers.map(Loudness.measure)
            #expect(BlindAudition.spread(levels.compactMap(\.integratedLUFS)) <= 0.01)
            #expect(levels.allSatisfy { ($0.truePeakDBTP ?? 0) <= -1 })
            #expect(matched.gains.max() ?? 1 <= 0)
            #expect(try #require(matched.input[0].integratedLUFS) > (matched.input[1].integratedLUFS ?? 0))
        }
    }

    @Test func substantialCancellingResidualReducesStemProcessing() {
        let wet = BlindAudition.stemConfidence(residualDB: -40, correlation: 0)
        let large = BlindAudition.stemConfidence(residualDB: -8, correlation: 0)
        let cancels = BlindAudition.stemConfidence(residualDB: -8, correlation: -0.7)
        #expect(wet == 0.45)
        #expect(cancels < large)
        #expect(large < wet)
        #expect(BlindAudition.stemConfidence(residualDB: -2, correlation: -1) == 0)
    }

    @Test func retestCopiesOnlyAutoMixMasterEQ() {
        var auto = MixSettings()
        var vocal = MixSettings.StemSettings()
        vocal.eq = [.init("high_pass", 100)]
        auto.stems["vocals"] = vocal
        auto.master.eq = [.init("low_shelf", 200, gainDB: 0.8), .init("peak", 3500, gainDB: -1.6)]
        auto.master.compressor = .init(thresholdDB: -20, ratio: 1.5, attackMS: 30, releaseMS: 200)
        auto.master.driveDB = 3
        auto.master.limiter = .init(ceilingDBTP: -1)
        var expected = MixSettings()
        expected.master.eq = auto.master.eq
        #expect(BlindAudition.masterEQOnly(auto) == expected)
    }

    @Test func originalAnchoredAuditionKeepsOriginalSamples() throws {
        let rate = 48_000.0
        let samples = (0..<Int(rate)).map { Float(0.2 * sin(2 * .pi * 1000 * Double($0) / rate)) }
        let original = StereoBuffer(left: samples, right: samples, sampleRate: rate)
        let other = BlindAudition.gain(original, -6)
        let matched = try BlindAudition.match([other, original], reference: 1)
        #expect(matched.gains[0] > 5.99)
        #expect(matched.gains[1] == 0)
        #expect(matched.buffers[1].left == samples)
        #expect(BlindAudition.spread(matched.buffers.map(Loudness.measure).compactMap(\.integratedLUFS)) < 0.001)
        #expect(throws: BlindAudition.Failure.self) {
            try BlindAudition.match([other, BlindAudition.gain(original, 13.9)], reference: 1)
        }
    }

    @Test func sectionMovesFadeAndLeaveAudioOutsideTheirWindowAlone() {
        let input = StereoBuffer(left: [Float](repeating: 0.25, count: 48_000),
                                 right: [Float](repeating: 0.25, count: 48_000), sampleRate: 48_000)
        var result = input
        let move = SectionAwarePrototype.Move(stem: "Keyboard", start: 0.1, end: 0.9, gainDB: 2, eq: nil)
        SectionAwarePrototype.apply(.init(move: move, input: input), to: &result, regionStart: 0)
        #expect(result.left[2_400] == input.left[2_400])
        #expect(result.left[45_600] == input.left[45_600])
        #expect(result.left[7_200] > input.left[7_200])
        #expect(result.left[7_200] < result.left[24_000])
        #expect(result.left[24_000] > input.left[24_000])
        #expect(result.left == result.right)
    }
}
