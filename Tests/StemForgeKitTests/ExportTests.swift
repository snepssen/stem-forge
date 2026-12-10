import Foundation
import Testing
import SFCore
@testable import StemForgeKit

@Suite struct ExportTests {
    @Test func sha256InPiecesMatchesOneGo() {
        #expect(SHA256.hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SHA256.hex(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        let bytes = (0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let whole = SHA256.hex(Data(bytes))
        for piece in [1, 3, 63, 64, 65, 1000] {
            var h = SHA256.Hasher()
            var i = 0
            while i < bytes.count { h.update(Array(bytes[i..<min(bytes.count, i + piece)])); i += piece }
            #expect(h.hex() == whole, "pieces of \(piece)")
        }
    }

    @Test func ditherIsTheSameInPieces() {
        let n = 5000
        let l = (0..<n).map { Float(0.5 * sin(Double($0) * 0.01)) }, r = (0..<n).map { Float(0.3 * cos(Double($0) * 0.013)) }
        var whole = [UInt8](repeating: 0, count: n * 6), pieces = whole
        var s1 = SF_DITHER_SEED, s2 = SF_DITHER_SEED
        sf_quantize_s24le_tpdf(l, r, UInt64(n), &whole, &s1)
        var done = 0
        for k in [1, 17, 1000, 2500, 1482] {
            l.withUnsafeBufferPointer { a in r.withUnsafeBufferPointer { b in pieces.withUnsafeMutableBufferPointer { o in
                sf_quantize_s24le_tpdf(a.baseAddress! + done, b.baseAddress! + done, UInt64(k), o.baseAddress! + done * 6, &s2) } } }
            done += k
        }
        #expect(done == n)
        #expect(whole == pieces)
        // ±1 LSB of triangular noise: the error stays within 1.5 LSB and averages out.
        var plain = [UInt8](repeating: 0, count: n * 6)
        sf_quantize_s24le_interleaved(l, r, UInt64(n), &plain)
        var maxDiff = 0, sum = 0
        for i in 0..<(n * 2) {
            func v(_ b: [UInt8]) -> Int { Int(Int32(b[3 * i]) | Int32(b[3 * i + 1]) << 8 | Int32(Int8(bitPattern: b[3 * i + 2])) << 16) }
            let d = v(whole) - v(plain)
            maxDiff = max(maxDiff, abs(d)); sum += d
        }
        #expect(maxDiff <= 1)
        #expect(abs(Double(sum) / Double(n * 2)) < 0.05)
    }
}
