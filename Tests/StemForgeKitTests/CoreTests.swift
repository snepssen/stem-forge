import Foundation
import Testing
@testable import StemForgeKit
import SFCore

@Suite struct CoreTests {
    @Test func sha256KnownVector() {
        #expect(SHA256.hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SHA256.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    /// A flat chain (no EQ, no compressor, 0 dB, centre) must pass stems through
    /// as their exact sum — the basis of Phase 1's residual null test.
    @Test func bypassedChainIsTheExactSum() {
        let stems = TestStems.generate(seconds: 1)
        let mixer = Mixer(sampleRate: 48000)
        for (n, b) in stems { mixer.addStem(n, b) }
        mixer.reset()
        let out = mixer.renderOffline(frames: mixer.length, blockSize: 256)
        var maxErr: Double = 0
        for i in 0..<mixer.length {
            var l = 0.0, r = 0.0
            for (_, b) in stems { l += Double(b.left[i]); r += Double(b.right[i]) }
            maxErr = max(maxErr, abs(Double(out.left[i]) - Double(Float(l))), abs(Double(out.right[i]) - Double(Float(r))))
        }
        #expect(maxErr == 0)
    }

    /// The core's output must not depend on how the host slices time.
    @Test func blockSizeIndependence() {
        let mixer = Mixer(sampleRate: 48000)
        for (n, b) in TestStems.generate(seconds: 2) {
            let i = mixer.addStem(n, b)
            mixer.setParams(i, TestStems.spikeParams(for: n))
        }
        var renders: [StereoBuffer] = []
        for block in [1, 37, 256, 511, 512, 513, 8192] {
            mixer.reset()
            renders.append(mixer.renderOffline(frames: mixer.length, blockSize: block))
        }
        for r in renders.dropFirst() { #expect(NullTest.compare(renders[0], r).identicalBits) }
    }

    @Test func wav24RoundTripIsExact() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sf-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = StereoBuffer(left: [0, 0.5, -0.5, 1, -1, 1e-9, 0.999999], right: [0.25, -0.25, 0.1, -0.1, 0, 2, -2], sampleRate: 48000)
        let url = dir.appendingPathComponent("a.wav")
        try WAV.write24(src, to: url)
        let back = try WAV.read(url)
        try WAV.write24(back, to: dir.appendingPathComponent("b.wav"))
        #expect(try Data(contentsOf: url) == Data(contentsOf: dir.appendingPathComponent("b.wav")))
        #expect(back.left[1] == 0.5 && back.right[5] == Float(8388607.0 / 8388608.0) && back.right[6] == -1)
    }
}
