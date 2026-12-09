import Foundation
import SFCore

/// Stereo audio as two planar float channels.
public struct StereoBuffer: Sendable {
    public var left: [Float]
    public var right: [Float]
    public var sampleRate: Double
    public var frames: Int { left.count }

    public init(left: [Float], right: [Float], sampleRate: Double) {
        precondition(left.count == right.count)
        self.left = left
        self.right = right
        self.sampleRate = sampleRate
    }
}

public enum WAVError: Error, CustomStringConvertible {
    case notRIFF(URL), unsupported(String), truncated(URL)
    public var description: String {
        switch self {
        case .notRIFF(let u): return "\(u.lastPathComponent) is not a RIFF/WAVE file"
        case .unsupported(let s): return "unsupported WAV: \(s)"
        case .truncated(let u): return "\(u.lastPathComponent) ends early"
        }
    }
}

/// A WAV reader and writer with no platform audio framework underneath, so it
/// behaves the same on macOS and Linux. Reads 16/24/32-bit PCM and 32/64-bit
/// float, mono or stereo (mono is duplicated, more channels take the first two).
public enum WAV {
    public static func read(_ url: URL) throws -> StereoBuffer {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> StereoBuffer in
            func u32(_ o: Int) -> UInt32 { raw.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian }
            func u16(_ o: Int) -> UInt16 { raw.loadUnaligned(fromByteOffset: o, as: UInt16.self).littleEndian }
            guard raw.count >= 12, u32(0) == 0x4646_4952, u32(8) == 0x4556_4157 else { throw WAVError.notRIFF(url) }
            var offset = 12
            var format: UInt16 = 0, channels = 0, rate = 0.0, bits = 0
            var dataRange: Range<Int>?
            while offset + 8 <= raw.count {
                let id = u32(offset), size = Int(u32(offset + 4))
                let body = offset + 8
                if id == 0x2074_6d66 {  // "fmt "
                    format = u16(body)
                    channels = Int(u16(body + 2))
                    rate = Double(u32(body + 4))
                    bits = Int(u16(body + 14))
                    if format == 0xFFFE && size >= 40 { format = u16(body + 24) }  // WAVE_FORMAT_EXTENSIBLE
                } else if id == 0x6174_6164 {  // "data"
                    dataRange = body..<min(body + size, raw.count)
                    if body + size > raw.count { throw WAVError.truncated(url) }
                }
                offset = body + size + (size & 1)
            }
            guard let range = dataRange, channels > 0 else { throw WAVError.unsupported("no fmt or data chunk") }
            let bytesPer = bits / 8
            let frameBytes = bytesPer * channels
            let frames = range.count / frameBytes
            var l = [Float](repeating: 0, count: frames), r = [Float](repeating: 0, count: frames)
            func sample(_ frame: Int, _ ch: Int) -> Float {
                let o = range.lowerBound + frame * frameBytes + ch * bytesPer
                switch (format, bits) {
                case (1, 16): return Float(Int16(bitPattern: u16(o))) / 32768
                case (1, 24):
                    let v = Int32(raw[o]) | Int32(raw[o + 1]) << 8 | Int32(Int8(bitPattern: raw[o + 2])) << 16
                    return Float(Double(v) / 8_388_608)
                case (1, 32): return Float(Double(Int32(bitPattern: u32(o))) / 2_147_483_648)
                case (3, 32): return Float(bitPattern: u32(o))
                case (3, 64): return Float(Double(bitPattern: raw.loadUnaligned(fromByteOffset: o, as: UInt64.self).littleEndian))
                default: return .nan
                }
            }
            guard [(1, 16), (1, 24), (1, 32), (3, 32), (3, 64)].contains(where: { $0 == (Int(format), bits) }) else {
                throw WAVError.unsupported("format \(format), \(bits) bit")
            }
            for i in 0..<frames {
                l[i] = sample(i, 0)
                r[i] = channels > 1 ? sample(i, 1) : l[i]
            }
            return StereoBuffer(left: l, right: r, sampleRate: rate)
        }
    }

    /// 24-bit PCM, quantised by the core so both platforms write the same bytes.
    public static func write24(_ buffer: StereoBuffer, to url: URL) throws {
        var pcm = [UInt8](repeating: 0, count: buffer.frames * 6)
        buffer.left.withUnsafeBufferPointer { l in
            buffer.right.withUnsafeBufferPointer { r in
                sf_quantize_s24le_interleaved(l.baseAddress, r.baseAddress, UInt64(buffer.frames), &pcm)
            }
        }
        try writeChunks(format: 1, bits: 24, rate: buffer.sampleRate, payload: pcm, to: url)
    }

    /// 32-bit float, bit-exact, for intermediate files (stems, captures).
    public static func writeFloat(_ buffer: StereoBuffer, to url: URL) throws {
        var pcm = [UInt8]()
        pcm.reserveCapacity(buffer.frames * 8)
        for i in 0..<buffer.frames {
            for v in [buffer.left[i], buffer.right[i]] {
                withUnsafeBytes(of: v.bitPattern.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        try writeChunks(format: 3, bits: 32, rate: buffer.sampleRate, payload: pcm, to: url)
    }

    private static func writeChunks(format: UInt16, bits: UInt16, rate: Double, payload: [UInt8], to url: URL) throws {
        var out = [UInt8]()
        func put32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        func tag(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
        let channels: UInt16 = 2
        let blockAlign = channels * bits / 8
        tag("RIFF"); put32(UInt32(36 + payload.count + (payload.count & 1))); tag("WAVE")
        tag("fmt "); put32(16); put16(format); put16(channels); put32(UInt32(rate))
        put32(UInt32(rate) * UInt32(blockAlign)); put16(blockAlign); put16(bits)
        tag("data"); put32(UInt32(payload.count)); out.append(contentsOf: payload)
        if payload.count & 1 == 1 { out.append(0) }
        try Data(out).write(to: url, options: .atomic)
    }
}
