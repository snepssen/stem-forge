import Foundation
import StemForgeKit

// sf-spike — Phase 0's measurements without a window, the same on macOS and Linux.
//
//   sf-spike gen <folder>                       write the six synthetic test stems
//   sf-spike run <stems> <out> [options]        live + offline + null test + worker
//       --buffer N        live buffer in frames (default 256)
//       --audible         let it play through the speakers (muted by default)
//       --null-device     Linux: miniaudio's real-time-paced null device (no sound card)

let args = Array(CommandLine.arguments.dropFirst())
func usage() -> Never {
    FileHandle.standardError.write(Data("usage: sf-spike gen <folder> | sf-spike run <stems> <out> [--buffer N] [--audible] [--null-device]\n".utf8))
    exit(2)
}
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

guard let command = args.first else { usage() }
do {
    switch command {
    case "gen":
        guard args.count >= 2 else { usage() }
        let folder = URL(fileURLWithPath: args[1])
        try TestStems.write(to: folder)
        print("wrote \(TestStems.names.count) stems to \(folder.path)")
    case "run":
        guard args.count >= 3 else { usage() }
        let buffer = UInt32(value("--buffer") ?? "256") ?? 256
        #if os(Linux)
        let backend: Spike.Backend = args.contains("--null-device") ? .null : .system
        #else
        let backend: Spike.Backend = .system
        #endif
        let report = try Spike.run(stems: URL(fileURLWithPath: args[1]), output: URL(fileURLWithPath: args[2]),
                                   bufferFrames: buffer, muted: !args.contains("--audible"), backend: backend) { print($0) }
        let t = report.liveTiming
        print("""

        platform        \(report.platform)
        core            \(report.core)
        live output     \(report.live.backend) — \(report.live.device)
                        device \(Int(report.live.deviceSampleRate)) Hz, buffer \(report.live.deviceBufferFrames) frames (asked \(report.live.requestedBufferFrames))
        live callbacks  \(t.calls), \(t.minFramesPerCall)–\(t.maxFramesPerCall) frames each
        render time     mean \(String(format: "%.3f", t.meanCallMs)) ms, max \(String(format: "%.3f", t.maxCallMs)) ms, budget \(String(format: "%.2f", t.budgetMsAtMaxFrames)) ms; DSP load \(String(format: "%.1f", t.dspLoadPercent))%
        over budget     \(t.callsOverBudget) calls; device overloads: \(report.live.deviceOverloads.map(String.init) ?? "n/a on this backend")
        offline render  \(String(format: "%.0f", 100 / max(report.offlineTiming.dspLoadPercent, 0.0001)))× real time
        offline SHA-256 \(report.offlineSHA256)
        capture SHA-256 \(report.liveCaptureSHA256)
        result          \(report.passed ? "PASS" : "FAIL")
        """)
        exit(report.passed ? 0 : 1)
    default:
        usage()
    }
} catch {
    FileHandle.standardError.write(Data("sf-spike: \(error)\n".utf8))
    exit(1)
}
