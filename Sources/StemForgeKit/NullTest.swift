import Foundation

/// The comparison every "must null" requirement in the brief reduces to.
public struct NullResult: Codable, Sendable, CustomStringConvertible {
    public var frames: Int
    public var identicalBits: Bool
    public var differingSamples: Int
    /// Peak of (a − b), in dBFS. −infinity when the two are identical.
    public var residualPeakDBFS: Double
    public var thresholdDBFS: Double
    public var passed: Bool { residualPeakDBFS <= thresholdDBFS }

    public var description: String {
        let peak = residualPeakDBFS.isInfinite ? "−∞" : String(format: "%.1f", residualPeakDBFS)
        return "\(frames) frames, residual peak \(peak) dBFS (limit \(Int(thresholdDBFS))), "
            + (identicalBits ? "bit-identical" : "\(differingSamples) samples differ")
            + (passed ? " — PASS" : " — FAIL")
    }

    enum CodingKeys: String, CodingKey { case frames, identicalBits, differingSamples, residualPeakDBFS, thresholdDBFS }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(frames, forKey: .frames)
        try c.encode(identicalBits, forKey: .identicalBits)
        try c.encode(differingSamples, forKey: .differingSamples)
        // JSON has no infinity; −999 stands for "no residual at all".
        try c.encode(residualPeakDBFS.isInfinite ? -999 : residualPeakDBFS, forKey: .residualPeakDBFS)
        try c.encode(thresholdDBFS, forKey: .thresholdDBFS)
    }
}

public enum NullTest {
    public static func compare(_ a: StereoBuffer, _ b: StereoBuffer, thresholdDBFS: Double = -90) -> NullResult {
        let n = min(a.frames, b.frames)
        var peak: Double = 0
        var differing = 0
        for (x, y) in [(a.left, b.left), (a.right, b.right)] {
            for i in 0..<n where x[i].bitPattern != y[i].bitPattern {
                differing += 1
                peak = max(peak, abs(Double(x[i]) - Double(y[i])))
            }
        }
        let lengthsMatch = a.frames == b.frames
        return NullResult(frames: n,
                          identicalBits: differing == 0 && lengthsMatch,
                          differingSamples: differing,
                          residualPeakDBFS: peak == 0 ? -.infinity : 20 * log10(peak),
                          thresholdDBFS: thresholdDBFS)
    }
}
