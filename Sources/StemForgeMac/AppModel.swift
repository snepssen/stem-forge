import AppKit
import SwiftUI
import StemForgeKit

/// One separation model as the worker reports it.
struct ModelInfo: Identifiable, Hashable {
    var id: String
    var name: String
    var pass: String           // vocals | instruments
    var isDefault: Bool
    var installed: Bool
    var license: String
    var licenseNote: String
    var downloadBytes: Double
    var urls: [String]

    init(_ d: [String: Any]) {
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        pass = d["pass"] as? String ?? ""
        isDefault = d["default"] as? Bool ?? false
        installed = d["installed"] as? Bool ?? false
        license = d["license"] as? String ?? "unknown"
        licenseNote = d["license_note"] as? String ?? ""
        downloadBytes = d["download_bytes"] as? Double ?? 0
        urls = d["urls"] as? [String] ?? []
    }

    /// Anything but a plain permissive licence gets a warning badge.
    var licenseFlagged: Bool { !["MIT", "Apache-2.0", "BSD-3-Clause"].contains(license) }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: Int64(downloadBytes), countStyle: .file) }
}

enum Phase: Equatable {
    case empty
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var phase: Phase = .empty
    @Published var log: [String] = []
    @Published var project: Project?
    @Published var models: [ModelInfo] = []
    @Published var modelsBusy: String?
    @Published var playing = false
    @Published var muted: Set<String> = []
    @Published var playhead: Double = 0
    @Published var pendingStems: URL?            // mode B: waiting for the optional original
    @Published var showModels = false
    @Published var alert: AlertItem?
    @Published var modelsAlert: AlertItem?      // alerts while the Models sheet is up

    /// SwiftUI cannot present an alert from the window while a sheet covers it.
    private func show(_ a: AlertItem) { if showModels { modelsAlert = a } else { alert = a } }

    @AppStorage("vocalsModel") var vocalsModel = "bs-roformer-viperx-1297"
    @AppStorage("instrumentsModel") var instrumentsModel = "htdemucs"
    @AppStorage("device") var device = "auto"
    @AppStorage("projectsFolder") var projectsFolder = ""   // empty: next to the source

    private var worker: WorkerClient?
    private var live: LiveOutput?
    private var timer: Timer?

    struct AlertItem: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var confirm: String?
        var action: (() -> Void)?
    }

    // MARK: Worker

    nonisolated private func withWorker<T: Sendable>(_ body: @escaping @Sendable (WorkerClient) throws -> T) async throws -> T {
        let w: WorkerClient = try await MainActor.run {
            if let w = self.worker, w.isAlive { return w }
            let (py, script) = try WorkerClient.locate()
            let w = try WorkerClient(python: py, script: script)
            self.worker = w
            return w
        }
        return try await Task.detached { try body(w) }.value
    }

    func refreshModels() {
        Task {
            do {
                let dir = AppPaths.models.path
                let list = try await withWorker { w in
                    let r = try w.call("list_models", ["models_dir": dir])
                    return (r["models"] as? [[String: Any]] ?? []).map(ModelInfo.init)
                }
                models = list
            } catch {
                show(.init(title: "The worker did not start", message: "\(error)"))
            }
        }
    }

    func importModels(from extra: [URL]) {
        modelsBusy = "Looking for model files…"
        let dir = AppPaths.models.path
        let roots = extra.map(\.path)
        Task {
            do {
                let lines = try await withWorker { w in
                    let r = try w.call("import_models", ["models_dir": dir, "extra_roots": roots])
                    return (r["files"] as? [[String: Any]] ?? []).map { "\($0["file"] ?? ""): \($0["result"] ?? "")" }
                }
                modelsBusy = nil
                show(.init(title: lines.isEmpty ? "No model files found" : "Import finished",
                              message: lines.isEmpty ? "Neither the UVR5 folders nor the chosen folder hold any of the pinned model files." : lines.joined(separator: "\n")))
                refreshModels()
            } catch {
                modelsBusy = nil
                show(.init(title: "Import failed", message: "\(error)"))
            }
        }
    }

    /// The app's only network action. Always confirmed first, with what will
    /// be fetched from where, its size and its licence.
    func confirmDownload(_ m: ModelInfo) {
        let hosts = Set(m.urls.compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ")
        show(.init(
            title: "Download \(m.name)?",
            message: """
            This is Stem Forge's only network action. It fetches \(m.sizeText) from \(hosts) and checks every file against a pinned SHA-256 checksum.

            Licence: \(m.license). \(m.licenseNote)
            """,
            confirm: "Download",
            action: { [weak self] in self?.download(m) }))
    }

    private func download(_ m: ModelInfo) {
        modelsBusy = "Downloading \(m.name)… 0 %"
        let dir = AppPaths.models.path
        let id = m.id
        Task {
            do {
                _ = try await withWorker { w in
                    try w.call("download_model", ["models_dir": dir, "model": id], progress: { f, _ in
                        Task { @MainActor in self.modelsBusy = "Downloading \(m.name)… \(Int(f * 100)) %" }
                    })
                }
                modelsBusy = nil
                refreshModels()
            } catch {
                modelsBusy = nil
                show(.init(title: "Download failed", message: "\(error)"))
            }
        }
    }

    // MARK: Opening things

    func openSong() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.message = "Choose a stereo WAV. Stem Forge separates it; the file itself is never changed."
        panel.prompt = "Separate"
        if panel.runModal() == .OK, let url = panel.url { start(.init(source: url)) }
    }

    func openStems() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the folder of stems Suno exported."
        panel.prompt = "Use Stems"
        if panel.runModal() == .OK, let url = panel.url { pendingStems = url }
    }

    func openProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a “(Stem Forge)” project folder."
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProject(at: url)
    }

    /// `Stem Forge --project <folder>` opens a project at launch.
    func openFromArguments() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--project"), i + 1 < args.count {
            openProject(at: URL(fileURLWithPath: args[i + 1]))
        }
    }

    func openProject(at url: URL) {
        do {
            let p = try Project(folder: url)
            stop()
            project = p
            log = p.file.log
            if let n = p.file.nullTest { log.append("Null test: \(n)") }
            muted = []
            phase = .ready
        } catch {
            show(.init(title: "Not a Stem Forge project", message: "\(error)"))
        }
    }

    func chooseOriginal() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.wav]
        panel.message = "Choose the full mix these stems came from."
        panel.prompt = "Use as Original"
        return panel.runModal() == .OK ? panel.url : nil
    }

    func handleDrop(_ urls: [URL]) -> Bool {
        guard let url = urls.first else { return false }
        var dir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &dir)
        if dir.boolValue {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(ProjectFile.fileName).path) {
                return false
            }
            pendingStems = url
        } else if url.pathExtension.lowercased() == "wav" {
            start(.init(source: url))
        } else {
            return false
        }
        return true
    }

    // MARK: Building

    func start(_ base: Pipeline.Input) {
        var input = base
        var s = SeparationSettings()
        s.vocalsModel = vocalsModel
        s.instrumentsModel = instrumentsModel
        s.device = device
        input.settings = s
        if !projectsFolder.isEmpty { input.projectsFolder = URL(fileURLWithPath: projectsFolder) }

        if !input.isStemFolder {
            let needed = [vocalsModel, instrumentsModel]
            let missing = models.filter { needed.contains($0.id) && !$0.installed }
            if !models.isEmpty, !missing.isEmpty {
                show(.init(title: "Models missing",
                              message: "Separating needs \(missing.map(\.name).joined(separator: " and ")). Import them from UVR5 or download them in the Models window.",
                              confirm: "Show Models", action: { [weak self] in self?.showModels = true }))
                return
            }
        }
        stop()
        project = nil
        log = []
        muted = []
        phase = .running(stage: "Starting", fraction: 0)
        cancelled = false
        let inputCopy = input
        Task {
            do {
                let p = try await withWorker { w in
                    try Pipeline.run(inputCopy, worker: w, progress: { f, stage in
                        Task { @MainActor in self.phase = .running(stage: stage, fraction: f) }
                    }, log: { line in
                        Task { @MainActor in self.log.append(line) }
                    })
                }
                project = p
                phase = .ready
            } catch {
                phase = cancelled ? .empty : .failed("\(error)")
            }
        }
    }

    private var cancelled = false

    func cancel() {
        cancelled = true
        worker?.terminate()
        worker = nil
    }

    /// `Stem Forge --build <song.wav | stems folder> [--original mix.wav]`
    /// starts a build at launch, as if chosen in the window.
    func buildFromArguments() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--build"), i + 1 < args.count else { return }
        let original = args.firstIndex(of: "--original").flatMap { $0 + 1 < args.count ? URL(fileURLWithPath: args[$0 + 1]) : nil }
        start(.init(source: URL(fileURLWithPath: args[i + 1]), original: original))
    }

    // MARK: Listening

    func togglePlay() { playing ? stop() : play() }

    func play() {
        guard let p = project else { return }
        applyMutes()
        let out = LiveOutput(mixer: p.mixer, bufferFrames: 256, muted: false)
        do {
            p.mixer.reset(playhead: Int(playhead * Double(p.mixer.length)))
            try out.start()
            live = out
            playing = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            show(.init(title: "Could not play", message: "\(error)"))
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        live?.stop()
        live = nil
        playing = false
    }

    private func tick() {
        guard let p = project, p.mixer.length > 0 else { return }
        playhead = Double(p.mixer.playhead) / Double(p.mixer.length)
        if p.mixer.playhead >= p.mixer.length { stop(); playhead = 0 }
    }

    func seek(to f: Double) {
        let wasPlaying = playing
        stop()
        playhead = f
        if wasPlaying { play() }
    }

    func toggleMute(_ stem: ProjectStem) {
        if muted.contains(stem.group) { muted.remove(stem.group) } else { muted.insert(stem.group) }
        applyMutes()
    }

    private func applyMutes() {
        guard let p = project else { return }
        p.mixer.setBypassed(muted: Set(p.file.stems.enumerated().filter { muted.contains($0.element.group) }.map(\.offset)))
    }

    func revealProject() {
        if let p = project { NSWorkspace.shared.activateFileViewerSelecting([p.folder]) }
    }
}
