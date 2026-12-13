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
//   stemforge profiles                       the loudness profiles (built in, and yours)
//   stemforge mix <project-folder> [--profile youtube|streaming|car|custom|ID] [--render out.wav]
//                                            the one-button auto-mix: writes mix.json, prints the log
//   stemforge album <project-folder>… [--profile ID]
//                                            auto-mix every track against one shared target
//   stemforge preview-null <project-folder>  the mix as the live preview makes it (device-sized
//                                            blocks, a playback simulation, matched gain) against
//                                            the export render: must null within −90 dBFS
//   stemforge export <project-folder> [--out DIR] [--stems] [--stem-format float32|pcm24]
//                    [--youtube] [--ffmpeg PATH | --no-ffmpeg]
//                                            master (24-bit), stems, YouTube file + report,
//                                            and the project file <title>.stemforge.json
//   stemforge rerender <file.stemforge.json> [--project DIR] [--out DIR]
//                                            render an export again; every file's SHA-256 must match
//   stemforge audition <project-folder>… --out DIR [--seed N] [--profile ID | --master-eq-retest PACK | --section-aware PACK | --section-aware-stronger PACK]
//                                            offline blind A/B/C listening pack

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

guard let command = args.first else { fail("usage: stemforge models | import-models | download <id> | build <input> | null <project> | analyze <project> | audition <project>… --out DIR") }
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
    case "preview-null":
        guard args.count >= 2 else { fail("usage: stemforge preview-null <project-folder>") }
        let project = try Project(folder: URL(fileURLWithPath: args[1]))
        guard let plan = try project.loadMix() else { fail("no mix.json; run stemforge mix first") }
        let groups = project.file.stems.map(\.group)
        let m = project.mixer
        plan.settings.apply(to: m, groups: groups)
        m.reset()
        let export = m.renderOffline(frames: m.length)
        m.setMonitor(MonitorSim.named("phone").core)
        m.setListen(.processed, gainDB: -2)
        m.setTap(0)
        m.reset()
        let live = m.renderLive(frames: m.length, blocks: [256, 512, 441, 1024, 13])
        let r = NullTest.compare(export, live.exported)
        print("  Preview against export (\(plan.profile.name) mix, Phone Speaker simulation, −2 dB matched gain, device-sized blocks): \(r)")
        exit(r.passed ? 0 : 1)
    case "export":
        guard args.count >= 2, !args[1].hasPrefix("--") else { fail("usage: stemforge export <project-folder> [--out DIR] [--stems] [--youtube]") }
        let project = try Project(folder: URL(fileURLWithPath: args[1]))
        guard let plan = try project.loadMix() else { fail("no mix.json; run stemforge mix first") }
        var options = ExportOptions(stems: args.contains("--stems"), youtube: args.contains("--youtube"))
        if let f = value("--stem-format") {
            guard ["float32", "pcm24"].contains(f) else { fail("--stem-format is float32 or pcm24") }
            options.stemFormat = f
        }
        let out = value("--out").map { URL(fileURLWithPath: $0) } ?? Exporter.defaultFolder(for: project, in: project.folder.appendingPathComponent("Exports"))
        let ff = options.youtube ? ffmpegPath() : nil
        let w = ff != nil ? try worker() : nil
        let t0 = Date()
        let (url, man) = try Exporter.export(project: project, plan: plan, to: out, options: options, worker: w, ffmpeg: ff,
                                             progress: { f, s in bar(f, s) })
        FileHandle.standardError.write(Data("\n".utf8))
        print("  Exported to \(out.path) in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        for o in man.outputs {
            let l = o.loudness.map { "  \(String(format: "%.1f", $0.integratedLUFS ?? .nan)) LUFS, \(String(format: "%+.1f", $0.truePeakDBTP ?? .nan)) dBTP" } ?? ""
            print("  • \(o.file)\(l)\n      sha256 \(o.sha256)")
        }
        if let y = man.youtube {
            for e in y.encodes {
                print("  • YouTube after \(e.name): \(e.integratedLUFS.map { String(format: "%.1f LUFS", $0) } ?? "—"), \(e.truePeakDBTP.map { String(format: "%+.1f dBTP", $0) } ?? "—")")
            }
            if let n = y.note { print("  ! \(n)") }
        }
        for f in man.clippedStems { print("  ! \(f) peaks above 0 dBFS and is clipped in 24-bit; export stems as float32 to keep it") }
        print("  Project file: \(url.lastPathComponent)")
    case "rerender":
        guard args.count >= 2 else { fail("usage: stemforge rerender <file.stemforge.json> [--project DIR] [--out DIR]") }
        let scratch = value("--out").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("stemforge-rerender-\(ProcessInfo.processInfo.processIdentifier)")
        let checks = try Exporter.rerender(URL(fileURLWithPath: args[1]), project: value("--project").map { URL(fileURLWithPath: $0) },
                                           scratch: scratch, progress: { f, s in bar(f, s) })
        FileHandle.standardError.write(Data("\n".utf8))
        for c in checks { print("  \(c.matches ? "same" : "DIFFERENT")  \(c.file)") }
        if value("--out") == nil { try? FileManager.default.removeItem(at: scratch) }
        let ok = checks.allSatisfy(\.matches)
        print(ok ? "  Re-render: every file bit-identical — PASS" : "  Re-render: files differ — FAIL")
        exit(ok ? 0 : 1)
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
    case "profiles":
        for p in LoudnessProfile.all() {
            print(String(format: "%-10@ %-12@ %6.1f LUFS  %5.1f dBTP", p.id as NSString, p.name as NSString, p.integratedLUFS, p.truePeakDBTP))
        }
        print("\nyours: \(LoudnessProfile.userFolder.path)")
    case "audition":
        let usage = "usage: stemforge audition <project-folder>… --out DIR [--seed N] [--tone-preset NAME_OR_JSON | --tone-weaker-retest PACK | --master-eq-retest PACK | --section-aware PACK | --section-aware-stronger PACK | --stem-eq-only PACK | --profile ID [--ffmpeg PATH | --no-ffmpeg]]"
        let retests: [String: BlindAudition.RetestMode] = [
            "--master-eq-retest": .masterEQ, "--section-aware": .sectionAware,
            "--section-aware-stronger": .sectionAwareStronger, "--stem-eq-only": .stemEQOnly,
            "--tone-weaker-retest": .toneWeaker,
        ]
        let options = Set(["--out", "--seed", "--profile", "--ffmpeg", "--tone-preset"]).union(retests.keys)
        var parsed: [String: String] = [:]
        var folders: [URL] = []
        var i = 1
        while i < args.count {
            let arg = args[i]
            if options.contains(arg) {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("--"), parsed[arg] == nil else { fail(usage) }
                parsed[arg] = args[i + 1]
                i += 2
            } else {
                if arg != "--no-ffmpeg" {
                    guard !arg.hasPrefix("--") else { fail(usage) }
                    folders.append(URL(fileURLWithPath: arg))
                }
                i += 1
            }
        }
        guard let output = parsed["--out"], !folders.isEmpty else { fail(usage) }
        let profileID = parsed["--profile"] ?? "youtube"
        guard let profile = LoudnessProfile.named(profileID) else { fail("no profile \(profileID); see stemforge profiles") }
        let seedText = parsed["--seed"] ?? String(BlindAudition.defaultSeed)
        guard let seed = UInt64(seedText) else { fail("--seed must be an unsigned integer") }
        let sources = retests.compactMap { flag, mode -> (folder: URL, mode: BlindAudition.RetestMode)? in
            parsed[flag].map { (URL(fileURLWithPath: $0), mode) }
        }
        guard sources.count <= 1 else { fail(usage) }
        let source = sources.first
        let tone = try parsed["--tone-preset"].map { try BlindAudition.ToneComparison(selection: $0) }
        guard source == nil || tone == nil else { fail(usage) }
        let ffmpeg: String?
        if source != nil || tone != nil {
            guard parsed["--profile"] == nil, parsed["--ffmpeg"] == nil, !args.contains("--no-ffmpeg") else { fail(usage) }
            ffmpeg = nil
        } else if args.contains("--no-ffmpeg") {
            guard parsed["--ffmpeg"] == nil else { fail(usage) }
            ffmpeg = nil
        } else if let path = parsed["--ffmpeg"] {
            guard let found = FFmpegInfo.probe(path) else { fail("the requested ffmpeg could not be found") }
            ffmpeg = found.path
        } else {
            ffmpeg = ffmpegPath()
        }
        let player = try BlindAudition.build(projectFolders: folders, to: URL(fileURLWithPath: output),
                                             profile: profile, seed: seed, worker: source == nil && tone == nil ? try worker() : nil,
                                             ffmpeg: ffmpeg, retestSource: source, toneComparison: tone) {
            print($0)
        }
        print("Open the blind player at \(player.path)")
    case "mix", "album":
        let flagsWithValue: Set = ["--profile", "--render", "--ffmpeg"]
        var folders: [String] = []
        var i = 1
        while i < args.count {
            if flagsWithValue.contains(args[i]) { i += 2; continue }
            if !args[i].hasPrefix("--") { folders.append(args[i]) }
            i += 1
        }
        guard !folders.isEmpty, command == "album" || folders.count == 1 else { fail("usage: stemforge \(command) <project-folder>\(command == "album" ? "…" : "") [--profile ID]") }
        let pid = value("--profile") ?? "youtube"
        guard let profile = LoudnessProfile.named(pid) else { fail("no profile \(pid); see stemforge profiles") }
        let w = try worker()
        let ff = ffmpegPath()
        var projects: [Project] = []
        for f in folders {
            let project = try Project(folder: URL(fileURLWithPath: f))
            try project.analyze(worker: w, ffmpeg: ff, progress: { f, s in bar(f, "analysis: \(s)") }, log: { _ in })
            projects.append(project)
        }
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        let t0 = Date()
        let plans: [MixPlan]
        if command == "album" {
            plans = try AutoMix.album(projects, worker: w, ffmpeg: ff, profile: profile, progress: bar) { line in
                // each track's own lines follow below; here only the album's
                if line.hasPrefix("Album:") { FileHandle.standardError.write(Data("\r\u{1B}[K".utf8)); print(line) }
            }
        } else {
            plans = [try AutoMix.run(projects[0], worker: w, ffmpeg: ff, profile: profile, progress: bar)]
        }
        FileHandle.standardError.write(Data("\r\u{1B}[K".utf8))
        for (project, plan) in zip(projects, plans) {
            print("\n\(project.folder.lastPathComponent) — \(plan.profile.name)")
            for d in plan.decisions { print("  • \(d.text)") }
            print("  \(project.mixURL.path)")
            if let out = value("--render"), command == "mix" {
                // A listening copy; the real export (with its report) is Phase 5.
                plan.settings.apply(to: project.mixer, groups: project.file.stems.map(\.group))
                project.mixer.reset()
                let r0 = Date()
                let buf = project.mixer.renderOffline(frames: project.mixer.length)
                let took = Date().timeIntervalSince(r0)
                try WAV.write24(buf, to: URL(fileURLWithPath: out))
                print(String(format: "  rendered %@ in %.1f s (%.0f× real time)", out, took, Double(buf.frames) / buf.sampleRate / took))
            }
        }
        print(String(format: "took %.0f s", Date().timeIntervalSince(t0)))
    default:
        fail("unknown command \(command)")
    }
} catch {
    fail("\(error)")
}
