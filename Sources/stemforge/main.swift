import Foundation
import StemForgeKit

// stemforge — the app's pipeline without a window, for testing and batch work.
//
//   stemforge models                         what is installed, with licences
//   stemforge import-models [folder…]        copy pinned models from UVR5 (and folders)
//   stemforge download <model-id>            the one network action; asks first
//   stemforge build <song.wav | stems-folder> [--original mix.wav] [--projects DIR]
//                   [--fast] [--device auto|cpu|mps] [--vocals-model ID] [--instruments-model ID]
//   stemforge null <project-folder>          re-run the bypass null test
//   stemforge analyze <project-folder> [--force] [--ffmpeg PATH] [--no-ffmpeg]
//                                            (re)write analysis.json and print its summary

let args = Array(CommandLine.arguments.dropFirst())
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func fail(_ s: String) -> Never { FileHandle.standardError.write(Data("stemforge: \(s)\n".utf8)); exit(1) }
func worker() throws -> WorkerClient {
    let (py, script) = try WorkerClient.locate()
    return try WorkerClient(python: py, script: script)
}
func bar(_ f: Double, _ stage: String) {
    let n = Int(f * 30)
    FileHandle.standardError.write(Data("\r\(String(repeating: "█", count: n))\(String(repeating: "·", count: 30 - n)) \(Int(f * 100))% \(stage)      ".utf8))
}

guard let command = args.first else { fail("usage: stemforge models | import-models | download <id> | build <input> | null <project> | analyze <project>") }
/// The user's own ffmpeg, for codec damage: --ffmpeg PATH, or the first copy found; --no-ffmpeg skips it.
func ffmpegPath() -> String? {
    if args.contains("--no-ffmpeg") { return nil }
    return FFmpegInfo.find(preferred: value("--ffmpeg"))?.path
}
do {
    switch command {
    case "models":
        let r = try worker().call("list_models", ["models_dir": AppPaths.models.path])
        print("model store: \(AppPaths.models.path)\n")
        for m in (r["models"] as? [[String: Any]] ?? []) {
            let installed = m["installed"] as? Bool ?? false
            let mb = (m["download_bytes"] as? Double ?? 0) / 1_000_000
            print("\(installed ? "✓" : "·") \(m["id"]!)\(m["default"] as? Bool == true ? "  (default)" : "")")
            print("    \(m["name"]!) — \(String(format: "%.0f", mb)) MB — licence: \(m["license"]!)\(m["license_class"] as? String == "permissive" ? "" : " ⚠")")
        }
    case "import-models":
        let r = try worker().call("import_models", ["models_dir": AppPaths.models.path, "extra_roots": Array(args.dropFirst())])
        print("searched: \((r["searched"] as? [String] ?? []).joined(separator: ", "))")
        for f in (r["files"] as? [[String: Any]] ?? []) { print("  \(f["file"]!): \(f["result"]!)") }
    case "download":
        guard args.count >= 2 else { fail("usage: stemforge download <model-id>") }
        let w = try worker()
        let list = try w.call("list_models", ["models_dir": AppPaths.models.path])
        guard let m = (list["models"] as? [[String: Any]])?.first(where: { $0["id"] as? String == args[1] }) else { fail("no model \(args[1])") }
        print("This is Stem Forge's only network action. It will fetch:")
        for u in m["urls"] as? [String] ?? [] { print("  \(u)") }
        print(String(format: "%.0f MB, checked against pinned SHA-256 checksums.", (m["download_bytes"] as? Double ?? 0) / 1e6))
        print("Licence: \(m["license"]!). \(m["license_note"]!)")
        print("Download? [y/N] ", terminator: "")
        guard readLine()?.lowercased().hasPrefix("y") == true else { print("Nothing downloaded."); exit(0) }
        let r = try w.call("download_model", ["models_dir": AppPaths.models.path, "model": args[1]], progress: { f, _ in bar(f, "downloading") })
        print("")
        for f in (r["files"] as? [[String: Any]] ?? []) { print("  \(f["file"]!): \(f["result"]!)") }
    case "build":
        guard args.count >= 2 else { fail("usage: stemforge build <song.wav | stems-folder> [options]") }
        var settings = args.contains("--fast") ? SeparationSettings.fast : SeparationSettings()
        if let d = value("--device") { settings.device = d }
        if let v = value("--vocals-model") { settings.vocalsModel = v }
        if let v = value("--instruments-model") { settings.instrumentsModel = v }
        let input = Pipeline.Input(source: URL(fileURLWithPath: args[1]),
                                   original: value("--original").map { URL(fileURLWithPath: $0) },
                                   projectsFolder: value("--projects").map { URL(fileURLWithPath: $0) },
                                   settings: settings, ffmpeg: ffmpegPath())
        let t0 = Date()
        let project = try Pipeline.run(input, worker: try worker(), progress: bar) { line in
            FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
            print("  \(line)")
        }
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        print("\nproject  \(project.folder.path)")
        for s in project.file.stems {
            print(String(format: "  %-15@ %7.1f dBFS  %@", s.label as NSString, s.energyDBFS ?? -200, s.members.joined(separator: ", ") as NSString))
        }
        print(String(format: "took %.0f s", Date().timeIntervalSince(t0)))
        exit(project.file.nullTest?.passed == true ? 0 : 1)
    case "null":
        guard args.count >= 2 else { fail("usage: stemforge null <project-folder>") }
        let project = try Project(folder: URL(fileURLWithPath: args[1]))
        let r = try project.nullTest()
        print(r)
        exit(r.passed ? 0 : 1)
    case "analyze":
        guard args.count >= 2 else { fail("usage: stemforge analyze <project-folder> [--force]") }
        let project = try Project(folder: URL(fileURLWithPath: args[1]))
        let t0 = Date()
        let r = try project.analyze(worker: try worker(), ffmpeg: ffmpegPath(), force: args.contains("--force"),
                                    progress: bar, log: { _ in })
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        for line in r.lines { print("  \(line)") }
        let a = try project.loadAnalysis()
        print("\n\(project.analysisURL.path)\(r.cached ? " (up to date)" : String(format: ", took %.0f s", Date().timeIntervalSince(t0)))")
        print(String(format: "%d frames of %.0f ms, %d tracks, %d sections, %d masking pairs",
                     a.frameCount, a.frameS * 1000, a.tracks.count, a.sections.count, a.masking.pairs.count))
    default:
        fail("unknown command \(command)")
    }
} catch {
    fail("\(error)")
}
