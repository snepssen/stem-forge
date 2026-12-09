import Foundation

/// Phase 1 end to end: an input (a WAV for mode A, a folder of stems for
/// mode B) becomes a project folder with cleaned-up stems and a residual, and
/// the bypass null test is run through the DSP core.
public enum Pipeline {
    public struct Input: Sendable {
        public var source: URL            // a .wav (mode A) or a folder of stems (mode B)
        public var original: URL?         // mode B: the full mix, optional
        public var projectsFolder: URL?   // nil: next to the source
        public var settings: SeparationSettings
        public var ffmpeg: String?        // the user's own ffmpeg, for codec damage; nil: not measured
        public init(source: URL, original: URL? = nil, projectsFolder: URL? = nil, settings: SeparationSettings = .init(),
                    ffmpeg: String? = nil) {
            self.source = source
            self.original = original
            self.projectsFolder = projectsFolder
            self.settings = settings
            self.ffmpeg = ffmpeg
        }
        public var isStemFolder: Bool {
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: source.path, isDirectory: &dir) && dir.boolValue
        }
    }

    /// "<name> (Stem Forge)" next to the source, or inside the chosen folder.
    /// The source itself is only ever read.
    public static func projectFolder(for input: Input) -> URL {
        var name = input.source.deletingPathExtension().lastPathComponent
        if input.isStemFolder, name.hasSuffix(" Stems") { name = String(name.dropLast(6)) }
        let parent = input.projectsFolder ?? input.source.deletingLastPathComponent()
        return parent.appendingPathComponent("\(name) (Stem Forge)", isDirectory: true)
    }

    public static func run(_ input: Input, worker: WorkerClient,
                           progress: @escaping (Double, String) -> Void,
                           log: @escaping (String) -> Void) throws -> Project {
        let folder = projectFolder(for: input)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var lines: [String] = []
        let say: (String) -> Void = { lines.append($0); log($0) }

        var params: [String: Any] = [
            "input": input.source.path,
            "project_dir": folder.path,
            "models_dir": AppPaths.models.path,
            "vocals_model": input.settings.vocalsModel,
            "instruments_model": input.settings.instrumentsModel,
            "device": input.settings.device,
            "vocals_overlap": input.settings.vocalsOverlap,
        ]
        if let o = input.original { params["original"] = o.path }
        let result = try worker.call("build_project", params, progress: { f, stage in
            progress(f * 0.85, stage ?? "Working")
        }, log: say)

        let w = JSONValue(result)
        guard let cleanup = w["cleanup"], let source = w["source"],
              let rate = cleanup["rate"]?.number, let frames = cleanup["frames"]?.number else {
            throw WorkerClient.Failure(message: "the worker's answer has no cleanup result")
        }
        let stems = try JSONDecoder().decode([ProjectStem].self,
                                             from: JSONEncoder().encode(cleanup["stems"] ?? .array([])))
        let reference = cleanup["reference"]?.string ?? input.original?.path ?? input.source.path
        let file = ProjectFile(
            created: ISO8601DateFormatter().string(from: Date()),
            mode: input.isStemFolder ? "stems" : "separate",
            input: input.source.path,
            inputSHA256: source["input_audio_sha256"]?.string ?? "",
            original: input.original?.path,
            reference: reference,
            settings: input.settings,
            sampleRate: rate,
            frames: Int(frames),
            stems: stems,
            log: lines,
            nullTest: nil,
            analysis: nil,
            worker: w)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(file).write(to: folder.appendingPathComponent(ProjectFile.fileName), options: .atomic)

        progress(0.86, "Null test")
        let project = try Project(folder: folder)
        let null = try project.nullTest()
        try project.record(nullTest: null)
        log("Null test (all processors bypassed, faders at 0 dB, through the DSP core): \(null)")

        // Phase 2: analyse the stems and the mix they make.
        try project.analyze(worker: worker, ffmpeg: input.ffmpeg, progress: { f, stage in
            progress(0.87 + 0.13 * f, stage)
        }, log: log)
        progress(1, "Done")
        return project
    }
}
