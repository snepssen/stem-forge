import Foundation
import SFCore

/// Listening controls backed by frequency regions fitted from the 50-band reference curves.
public struct WholeMixTone: Codable, Sendable, Equatable {
    public enum Axis: String, CaseIterable, Codable, CodingKeyRepresentable, Identifiable, Sendable {
        case bass, body, presence, treble, air

        public var id: String { rawValue }
        public var label: String { rawValue.capitalized }
    }

    private var levels = [Axis: Double]()
    /// The selected or blended preset, in the engine's 50 filter gains.
    private(set) var baseCurve: [Double]?
    public var strength = 1.0
    public var bypass = false

    public init() {}

    init(baseCurve: [Double]) {
        self.baseCurve = baseCurve
    }

    /// Express a measured curve using the five controls plus the residual
    /// needed to retain its exact 50-band shape.
    init(displaying curve: [Double], strength: Double) {
        self.init(baseCurve: curve)
        self.strength = strength
        let axes = Axis.allCases.compactMap { axis in Self.curves?[axis.rawValue].map { (axis, $0) } }
        var residual = curve
        for _ in 0..<8 {
            for (axis, shape) in axes {
                let energy = shape.reduce(0.0) { $0 + $1 * $1 }
                guard energy > 0 else { continue }
                let projection = zip(residual, shape).reduce(0.0) { $0 + $1.0 * $1.1 } / energy
                let before = self[axis]
                self[axis] = ((before + projection) * 100).rounded() / 100
                let delta = self[axis] - before
                for i in residual.indices { residual[i] -= delta * shape[i] }
            }
        }
        baseCurve = residual
    }

    var baseGains: [Double] {
        guard let curve = baseCurve, curve.count == Int(SF_TONE_BANDS), curve.allSatisfy(\.isFinite) else {
            return [Double](repeating: 0, count: Int(SF_TONE_BANDS))
        }
        return curve
    }

    public subscript(_ axis: Axis) -> Double {
        get { min(1, max(-1, levels[axis] ?? 0)) }
        set {
            let value = newValue.isFinite ? min(1, max(-1, newValue)) : 0
            levels[axis] = value == 0 ? nil : value
        }
    }

    public static var available: Bool { curves != nil }

    /// The audition bypass is independent of the curve chosen for export.
    public var forMaster: WholeMixTone {
        var tone = self
        tone.bypass = false
        return tone
    }

    func apply(to audio: inout StereoBuffer) {
        var params = core
        let frames = UInt64(audio.frames), rate = audio.sampleRate
        audio.left.withUnsafeMutableBufferPointer { left in
            audio.right.withUnsafeMutableBufferPointer { right in
                sf_apply_tone(left.baseAddress, right.baseAddress, frames, rate, &params)
            }
        }
    }

    private static let curves: [String: [Double]]? = {
        guard let url = BuiltIn.folder("Tone")?.appendingPathComponent("listening-curves.json"),
              let data = try? Data(contentsOf: url),
              let curves = try? JSONDecoder().decode([String: [Double]].self, from: data),
              Axis.allCases.allSatisfy({ curves[$0.rawValue]?.count == Int(SF_TONE_BANDS) }) else { return nil }
        return curves
    }()

    var bandGains: [Double] {
        let amount = strength.isFinite ? min(2, max(0, strength)) : 0
        var gains = baseGains.map { $0 * amount }
        for axis in Axis.allCases {
            let scale = self[axis] * amount
            guard scale != 0, let curve = Self.curves?[axis.rawValue] else { continue }
            for i in gains.indices { gains[i] += scale * curve[i] }
        }
        return gains
    }

    var core: sf_tone_params {
        var params = sf_tone_params()
        params.bypass = bypass ? 1 : 0
        let gains = bandGains
        withUnsafeMutablePointer(to: &params.gain_db) { storage in
            storage.withMemoryRebound(to: Double.self, capacity: gains.count) { bands in
                for i in gains.indices { bands[i] = gains[i] }
            }
        }
        return params
    }
}
