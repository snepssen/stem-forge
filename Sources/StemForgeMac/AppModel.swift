import AppKit
import SwiftUI
import StemForgeKit

/// One separation model as the worker reports it.
struct ModelInfo: Identifiable, Hashable {
    var id: String
    var name: String
    var summary: String
    var maker: String
    var pass: String           // vocals | instruments
    var isDefault: Bool
    var installed: Bool
    var license: String
    var licenseClass: String   // permissive | permissive-caveat | no-licence | copyleft | non-commercial
    var licenseNote: String
    var openness: String       // open-source | open-weights
    var opennessNote: String
    var uvrNames: [String]
    var downloadBytes: Double
    var urls: [String]
    var speed: Double?         // seconds of audio per second, measured
    var sdr: [String: Double]  // dB against Suno's stems, measured
    var updateAvailable: Bool  // installed, and a newer model list pins newer files
    var updateBytes: Double
    var updateURLs: [String]

    init(_ d: [String: Any]) {
        id = d["id"] as? String ?? ""
        name = d["name"] as? String ?? id
        summary = d["summary"] as? String ?? ""
        maker = d["maker"] as? String ?? ""
        pass = d["pass"] as? String ?? ""
        isDefault = d["default"] as? Bool ?? false
        installed = d["installed"] as? Bool ?? false
        license = d["license"] as? String ?? "unknown"
        licenseClass = d["license_class"] as? String ?? "no-licence"
        licenseNote = d["license_note"] as? String ?? ""
        openness = d["openness"] as? String ?? ""
        opennessNote = d["openness_note"] as? String ?? ""
        uvrNames = d["uvr_names"] as? [String] ?? []
        downloadBytes = d["download_bytes"] as? Double ?? 0
        urls = d["urls"] as? [String] ?? []
        let measured = d["measured"] as? [String: Any]
        speed = measured?["speed_x_realtime"] as? Double
        sdr = measured?["sdr_db"] as? [String: Double] ?? [:]
        updateAvailable = d["update_available"] as? Bool ?? false
        updateBytes = d["update_bytes"] as? Double ?? 0
        updateURLs = d["update_urls"] as? [String] ?? []
    }

    var shortName: String { name.components(separatedBy: " (").first ?? name }
    var sizeText: String { ByteCountFormatter.string(fromByteCount: Int64(downloadBytes), countStyle: .file) }
    var hosts: String { Set(urls.compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ") }
    var updateSizeText: String { ByteCountFormatter.string(fromByteCount: Int64(updateBytes), countStyle: .file) }
    var updateHosts: String { Set(updateURLs.compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ") }

    /// The stems this model's score is about, in display order.
    var scoredStems: [String] { pass == "vocals" ? ["vocals", "instrumental"] : ["drums", "bass", "other"] }

    /// One number to compare models of the same step: vocals for step 1,
    /// the mean of drums, bass and other for step 2.
    var mainScore: Double? {
        if pass == "vocals" { return sdr["vocals"] }
        let v = ["drums", "bass", "other"].compactMap { sdr[$0] }
        return v.count == 3 ? v.reduce(0, +) / 3 : nil
    }
}

/// What the separation runtime is made of, with each package's licence.
struct RuntimeInfo {
    struct Package: Identifiable { var name, version, license: String; var permissive: Bool; var id: String { name } }
    var python: String
    var packages: [Package]
    var allPermissive: Bool
    var interpreter: String
}

/// The worker's JSON results cross from its thread to the main actor.
struct SendableDict: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// The cards of the component manager.
enum ComponentCategory: String, Hashable, CaseIterable {
    case vocals, instrumentals, tools, runtime

    var pass: String? { self == .vocals ? "vocals" : self == .instrumentals ? "instruments" : nil }
    static func of(_ m: ModelInfo) -> ComponentCategory { m.pass == "vocals" ? .vocals : .instrumentals }
}

/// The start-up model update check (D15).
enum UpdateState: Equatable {
    case idle, off, noAddress, checking
    case upToDate(Date)
    case found(Date, new: [String], updated: [String])
    case failed(String)
}

/// The project's analysis (Phase 2): loaded, being computed, or failed.
enum AnalysisState: Equatable {
    case none
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
}

enum ProjectTab: String, Hashable { case stems, analysis, mix }

/// What the A/B plays (Phase 4).
enum ListenSource: String, Hashable { case processed, original, codec }

/// The codec preview: the processed master through a codec and back.
enum CodecState: Equatable {
    case none
    case preparing(String)
    case ready(codec: String, settings: MixSettings, lufs: Double?, truePeak: Double?, kbps: Double?)
    case failed(String)
}

/// The live meters, as the master panel and the mixer show them.
struct MeterReading: Equatable {
    var momentary: Double?
    var shortTerm: Double?
    var integrated: Double?
    var truePeak: Double?
    var maxTruePeak: Double?
    var correlation: Double?
    var glueGR = 0.0
    var limiterGR = 0.0
    var stemPeaks: [String: Double] = [:]     // dBFS after the fader, with a falling hold
}

/// A request from the decision log to show a control.
struct RevealRequest: Equatable {
    var target: String
    var section: String
    var id = UUID()
}

enum MixState: Equatable {
    case none
    case running(stage: String, fraction: Double)
    case ready
    case failed(String)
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
    @Published var project: Project? { didSet { if project !== oldValue { projectChanged() } } }
    @Published var analysis: Analysis?
    @Published var analysisState: AnalysisState = .none
    @Published var projectTab: ProjectTab = .stems
    @Published var mix: MixPlan?
    @Published var mixState: MixState = .none
    @Published var listen: ListenSource = .processed   // A/B: the mix, the stems as they came, or the mix through a codec
    @Published var codec: CodecState = .none
    @Published var soloed: Set<String> = []
    @Published var deskSelection: String? = "master" { didSet { updateTap() } }   // a stem group or "master"
    @Published var meterReading = MeterReading()
    @Published var spectrumPre: [Float] = []
    @Published var spectrumPost: [Float] = []
    @Published var measuring = false
    @Published var reveal: RevealRequest?
    @Published var overview: [Float] = []
    @Published var profiles: [LoudnessProfile] = LoudnessProfile.all()
    @Published var models: [ModelInfo] = []
    @Published var modelsBusy: String?
    @Published var playing = false
    @Published var muted: Set<String> = []
    @Published var playhead: Double = 0
    @Published var pendingStems: URL?            // mode B: waiting for the optional original
    @Published var alert: AlertItem?
    @Published var componentsAlert: AlertItem?  // alerts that belong to the Components window
    @Published var licenseClasses: [String: String] = [:]
    @Published var benchmarkMachine = ""
    @Published var benchmarkMaterial = ""
    @Published var runtime: RuntimeInfo?
    @Published var ffmpeg: FFmpegInfo?
    @Published var ffmpegChecked = false
    @Published var componentsSelection: ComponentCategory? = .vocals
    @Published var updateState: UpdateState = .idle
    /// Set to ask the main window to open the Components window.
    @Published var wantComponents = false
    @Published var showExport = false
    @Published var exportState: ExportState = .idle
    var exportCancel: CancelFlag?

    private func show(_ a: AlertItem) { alert = a }
    private func showInComponents(_ a: AlertItem) { componentsAlert = a }

    @AppStorage("vocalsModel") var vocalsModel = SeparationSettings().vocalsModel
    @AppStorage("instrumentsModel") var instrumentsModel = SeparationSettings().instrumentsModel
    @AppStorage("device") var device = "auto"
    @AppStorage("projectsFolder") var projectsFolder = ""   // empty: next to the source
    @AppStorage("ffmpegPath") var ffmpegPath = ""           // empty: the first copy found
    @AppStorage("componentsSeen") var componentsSeen = false
    @AppStorage("checkUpdatesAtStart") var checkUpdatesAtStart = true
    @AppStorage("updateURL") var updateURL = AppPaths.defaultUpdateURL
    @AppStorage("profile") var profileID = "youtube"
    @AppStorage("monitorSim") var simID = "flat"
    @AppStorage("codecPreview") var codecID = "aac_128"
    @AppStorage("holdTarget") var holdTarget = true
    @AppStorage("exportStems") var exportStems = false
    @AppStorage("exportStemFormat") var exportStemFormat = "float32"
    @AppStorage("exportYouTube") var exportYouTube = true
    @AppStorage("exportParent") var exportParent = ""      // empty: next to the project folder

    // the desk's working state (Desk.swift)
    weak var undoManager: UndoManager?
    var lastUndo: (key: String, at: Date)?
    var editGeneration = 0
    var measureTask: Task<Void, Never>?
    var fastRender: FastRender?
    let analyzer = SpectrumAnalyzer(size: 4096)
    var tapPre = [Float](repeating: 0, count: 4096)
    var tapPost = [Float](repeating: 0, count: 4096)

    var profile: LoudnessProfile { profiles.first { $0.id == profileID } ?? profiles.first! }

    private var worker: WorkerClient?
    var live: LiveOutput?
    private var timer: Timer?

    struct AlertItem: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var confirm: String?
        var action: (() -> Void)?
        var destructive = false
    }

    // MARK: Worker

    nonisolated func withWorker<T: Sendable>(_ body: @escaping @Sendable (WorkerClient) throws -> T) async throws -> T {
        let w: WorkerClient = try await MainActor.run {
            if let w = self.worker, w.isAlive { return w }
            let (py, script) = try WorkerClient.locate()
            let w = try WorkerClient(python: py, script: script)
            self.worker = w
            return w
        }
        return try await Task.detached { try body(w) }.value
    }

    func refreshModels(atLaunch: Bool = false) {
        Task {
            do {
                let dir = AppPaths.models.path
                let r = try await withWorker { w in try SendableDict(w.call("list_models", ["models_dir": dir])) }.value
                models = (r["models"] as? [[String: Any]] ?? []).map(ModelInfo.init)
                licenseClasses = r["license_classes"] as? [String: String] ?? [:]
                let bench = r["benchmark"] as? [String: Any] ?? [:]
                benchmarkMachine = bench["machine"] as? String ?? ""
                benchmarkMaterial = bench["material"] as? String ?? ""
                if atLaunch, !componentsSeen || !canSeparate {
                    // Stem Forge ships without models: the first launch, and
                    // any launch where a chosen model is missing, opens the
                    // component manager so the choice is made knowingly.
                    let missing = models.first { !$0.installed && ($0.id == vocalsModel || $0.id == instrumentsModel) }
                    componentsSelection = missing.map(ComponentCategory.of) ?? .vocals
                    wantComponents = true
                }
                if atLaunch { checkUpdates(manual: false) }
            } catch {
                show(.init(title: "The worker did not start", message: "\(error)"))
            }
        }
    }

    /// Both chosen models are installed.
    var canSeparate: Bool {
        let chosen = models.filter { $0.id == vocalsModel || $0.id == instrumentsModel }
        return chosen.count == 2 && chosen.allSatisfy(\.installed)
    }

    /// A model in use has an update: the toolbar button gets a gold outline.
    var updatesForSelected: Bool { models.contains { inUse($0) && $0.updateAvailable } }

    func hasUpdates(_ c: ComponentCategory) -> Bool {
        models.contains { ComponentCategory.of($0) == c && $0.updateAvailable }
    }

    /// Fetches the published model list (the one network call besides
    /// Download; D15). At start only if the user leaves it on.
    func checkUpdates(manual: Bool) {
        let url = updateURL.trimmingCharacters(in: .whitespaces)
        if !manual && !checkUpdatesAtStart { updateState = .off; return }
        if url.isEmpty { updateState = .noAddress; return }
        updateState = .checking
        let dir = AppPaths.models.path
        Task {
            do {
                let r = try await withWorker { w in try SendableDict(w.call("check_updates", ["url": url, "models_dir": dir])) }.value
                let new = r["new_models"] as? [String] ?? []
                let updated = r["updated_models"] as? [String] ?? []
                updateState = new.isEmpty && updated.isEmpty ? .upToDate(Date()) : .found(Date(), new: new, updated: updated)
                if r["applied"] as? Bool == true { refreshModels() }
            } catch {
                updateState = .failed("\(error)")
            }
        }
    }

    func inUse(_ m: ModelInfo) -> Bool { m.pass == "vocals" ? vocalsModel == m.id : instrumentsModel == m.id }

    func use(_ m: ModelInfo) {
        guard m.installed else { return }
        if m.pass == "vocals" { vocalsModel = m.id } else { instrumentsModel = m.id }
        objectWillChange.send()
    }

    func refreshRuntime() {
        Task {
            do {
                let (py, _) = try WorkerClient.locate()
                let r = try await withWorker { w in try SendableDict(w.call("runtime_info", [:])) }.value
                let pkgs = (r["packages"] as? [[String: Any]] ?? []).map {
                    RuntimeInfo.Package(name: $0["name"] as? String ?? "", version: $0["version"] as? String ?? "",
                                        license: $0["license"] as? String ?? "", permissive: $0["permissive"] as? Bool ?? false)
                }
                runtime = RuntimeInfo(python: r["python"] as? String ?? "", packages: pkgs,
                                      allPermissive: r["all_permissive"] as? Bool ?? false, interpreter: py.path)
            } catch {
                runtime = nil
            }
        }
    }

    func refreshFFmpeg() {
        let preferred = ffmpegPath
        Task.detached {
            let info = FFmpegInfo.find(preferred: preferred)
            await MainActor.run { self.ffmpeg = info; self.ffmpegChecked = true }
        }
    }

    func chooseFFmpeg() {
        let panel = NSOpenPanel()
        panel.message = "Choose your ffmpeg program. Stem Forge runs it as a separate program and never ships it."
        panel.prompt = "Use ffmpeg"
        panel.treatsFilePackagesAsDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if FFmpegInfo.probe(url.path) == nil {
            showInComponents(.init(title: "That is not ffmpeg", message: "\(url.path) did not answer “ffmpeg -version”."))
            return
        }
        ffmpegPath = url.path
        refreshFFmpeg()
    }

    func resetFFmpeg() { ffmpegPath = ""; refreshFFmpeg() }

    /// Comparison against another model of the same step, in words.
    func compare(_ m: ModelInfo, with o: ModelInfo) -> String? {
        var parts: [String] = []
        if let a = m.mainScore, let b = o.mainScore {
            let d = a - b
            let what = m.pass == "vocals" ? "vocals" : "on average"
            parts.append(abs(d) < 0.3 ? "same separation" : String(format: "%@%.1f dB %@", d > 0 ? "+" : "−", abs(d), what))
        }
        if let a = m.speed, let b = o.speed {
            let r = a / b
            parts.append(r >= 1.15 ? String(format: "%.1f× faster", r) : r <= 1 / 1.15 ? String(format: "%.1f× slower", 1 / r) : "same speed")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Short tags for the list: what makes a model stand out in its step.
    func tags(_ m: ModelInfo) -> [String] {
        let peers = models.filter { $0.pass == m.pass }
        var t: [String] = []
        let speeds = peers.compactMap(\.speed).sorted(by: >)
        if let s = m.speed, speeds.count > 1, s == speeds[0], s >= speeds[1] * 1.15 { t.append("Fastest") }
        let scores = peers.compactMap(\.mainScore).sorted(by: >)
        if let q = m.mainScore, scores.count > 1, q == scores[0], q - scores[1] >= 0.3 { t.append("Best separation") }
        if m.speed == nil { t.append("Not measured") }
        return t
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
                showInComponents(.init(title: lines.isEmpty ? "No model files found" : "Import finished",
                              message: lines.isEmpty ? "Neither the UVR5 folders nor the chosen folder hold any of the pinned model files." : lines.joined(separator: "\n")))
                refreshModels()
            } catch {
                modelsBusy = nil
                showInComponents(.init(title: "Import failed", message: "\(error)"))
            }
        }
    }

    /// The app's only network action. Always confirmed first, with what will
    /// be fetched from where, its size and its licence.
    func confirmDownload(_ m: ModelInfo) {
        let update = m.updateAvailable
        showInComponents(.init(
            title: "\(update ? "Update" : "Download") \(m.name)?",
            message: """
            This fetches \(update ? m.updateSizeText : m.sizeText) from \(update ? m.updateHosts : m.hosts) and checks every file against a pinned SHA-256 checksum.\(update ? " The previous version's files are removed once the new ones are verified." : "")

            Licence: \(m.license). \(m.licenseNote)
            """,
            confirm: update ? "Update" : "Download",
            action: { [weak self] in self?.download(m) }))
    }

    /// Moves a model's files to the Trash, after asking. The model in use
    /// cannot be deleted; activate another first.
    func confirmDelete(_ m: ModelInfo) {
        guard !inUse(m) else { return }
        showInComponents(.init(
            title: "Delete \(m.name)?",
            message: "Its files (\(m.sizeText)) go to the Trash. You can download or import it again later.",
            confirm: "Move to Trash",
            action: { [weak self] in self?.trash(m) },
            destructive: true))
    }

    private func trash(_ m: ModelInfo) {
        let dir = AppPaths.models.appendingPathComponent(m.id, isDirectory: true)
        do {
            try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            refreshModels()
        } catch {
            showInComponents(.init(title: "Could not delete \(m.name)", message: "\(error)"))
        }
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
                showInComponents(.init(title: "Download failed", message: "\(error)"))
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
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a “(Stem Forge)” project folder, or an export’s .stemforge.json file."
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
        if url.lastPathComponent.hasSuffix(".\(ExportManifest.fileExtension)") { openExport(url); return }
        do {
            let p = try Project(folder: url)
            stop()
            project = p
            log = p.file.log
            if let n = p.file.nullTest { log.append("Null test: \(n)") }
            muted = []
            phase = .ready
            analysis = nil
            loadMix()
            analyze(force: false)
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
                              message: "Separating needs \(missing.map(\.name).joined(separator: " and ")). Import them from UVR5 or download them in the Components window.",
                              confirm: "Show Components", action: { [weak self] in
                                  self?.componentsSelection = missing.first.map(ComponentCategory.of)
                                  self?.wantComponents = true
                              }))
                return
            }
        }
        stop()
        project = nil
        analysis = nil
        analysisState = .none
        mix = nil
        mixState = .none
        log = []
        muted = []
        phase = .running(stage: "Starting", fraction: 0)
        cancelled = false
        let preferred = ffmpegPath
        let inputBase = input
        Task {
            do {
                let p = try await withWorker { w in
                    var inputCopy = inputBase
                    inputCopy.ffmpeg = FFmpegInfo.find(preferred: preferred)?.path
                    return try Pipeline.run(inputCopy, worker: w, progress: { f, stage in
                        Task { @MainActor in self.phase = .running(stage: stage, fraction: f) }
                    }, log: { line in
                        Task { @MainActor in self.log.append(line) }
                    })
                }
                project = p
                phase = .ready
                loadAnalysis()
            } catch {
                phase = cancelled ? .empty : .failed("\(error)")
            }
        }
    }

    // MARK: Analysis

    /// Brings the project's analysis up to date (quick when nothing changed:
    /// the worker compares the stems' checksums) and loads it.
    func analyze(force: Bool) {
        guard let p = project else { return }
        let preferred = ffmpegPath
        analysisState = .running(stage: "Analysing", fraction: 0)
        Task {
            do {
                let r = try await withWorker { w in
                    try p.analyze(worker: w, ffmpeg: FFmpegInfo.find(preferred: preferred)?.path, force: force,
                                  progress: { f, stage in
                                      Task { @MainActor in
                                          if self.project === p { self.analysisState = .running(stage: stage, fraction: f) }
                                      }
                                  }, log: { _ in })
                }
                guard project === p else { return }
                if !r.cached || force || !log.contains(where: { $0.hasPrefix("Analysis:") }) {
                    log.append(contentsOf: r.lines)
                }
                loadAnalysis()
            } catch {
                if project === p { analysisState = .failed("\(error)") }
            }
        }
    }

    /// Decodes analysis.json (a few MB) off the main thread.
    func loadAnalysis() {
        guard let p = project else { return }
        Task {
            do {
                let a = try await Task.detached { try p.loadAnalysis() }.value
                guard project === p else { return }
                analysis = a
                analysisState = .ready
                if !log.contains(where: { $0.hasPrefix("Analysis:") }) { log.append(contentsOf: a.log) }
            } catch {
                if project === p { analysisState = .failed("\(error)") }
            }
        }
    }

    // MARK: Auto-mix

    /// The project's mix.json, if it has one and it was made from the
    /// current analysis (a changed analysis makes it stale).
    func loadMix() {
        guard let p = project else { return }
        mix = try? p.loadMix()
        mixState = mix == nil ? .none : .ready
        if listen == .codec { listen = .processed }
        applyListening()
    }

    var mixIsStale: Bool {
        guard let m = mix, let a = analysis else { return false }
        return m.analysisKey != a.key
    }

    var canAutoMix: Bool {
        if case .running = mixState { return false }
        return phase == .ready && analysisState == .ready
    }

    func autoMix() {
        guard let p = project, canAutoMix else { return }
        let wasPlaying = playing
        stop()
        let profile = self.profile
        let preferred = ffmpegPath
        mixState = .running(stage: "Starting", fraction: 0)
        Task {
            do {
                let plan = try await withWorker { w in
                    try AutoMix.run(p, worker: w, ffmpeg: FFmpegInfo.find(preferred: preferred)?.path, profile: profile,
                                    progress: { f, stage in
                                        Task { @MainActor in if self.project === p { self.mixState = .running(stage: stage, fraction: f) } }
                                    })
                }
                guard project === p else { return }
                mix = plan
                mixState = .ready
                if listen == .codec { listen = .processed }
                projectTab = .mix
                applyListening()
                if wasPlaying { play() }
            } catch {
                if project === p { mixState = .failed("\(error)") }
            }
        }
    }

    /// Album mode: several projects against one loudness and one tonal balance.
    func autoMixAlbum() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose the album's Stem Forge projects. They get one loudness target and one tonal balance."
        panel.prompt = "Auto-Mix Album"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        let profile = self.profile
        let preferred = ffmpegPath
        let current = project?.folder.standardizedFileURL
        stop()
        mixState = .running(stage: "Album: starting", fraction: 0)
        Task {
            do {
                let lines = try await withWorker { w -> [String] in
                    var out: [String] = []
                    let ff = FFmpegInfo.find(preferred: preferred)?.path
                    var projects: [Project] = []
                    for u in urls {
                        let pr = try Project(folder: u)
                        try pr.analyze(worker: w, ffmpeg: ff, progress: { _, _ in }, log: { _ in })
                        projects.append(pr)
                    }
                    let plans = try AutoMix.album(projects, worker: w, ffmpeg: ff, profile: profile,
                                                  progress: { f, stage in Task { @MainActor in self.mixState = .running(stage: stage, fraction: f) } },
                                                  log: { line in if line.hasPrefix("Album:") { out.append(line) } })
                    for (pr, plan) in zip(projects, plans) {
                        out.append("\(pr.folder.deletingPathExtension().lastPathComponent): \(String(format: "%.1f", plan.after.integratedLUFS ?? 0)) LUFS, \(String(format: "%.1f", plan.after.truePeakDBTP ?? 0)) dBTP")
                    }
                    return out
                }
                mixState = mix == nil ? .none : .ready
                if let c = current, urls.contains(where: { $0.standardizedFileURL == c }) { loadMix() }
                log.append(contentsOf: lines)
                show(.init(title: "Album mixed", message: lines.joined(separator: "\n")))
            } catch {
                mixState = .failed("\(error)")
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
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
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
        pollMeters()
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

    private func applyMutes() { applyListening() }

    func revealProject() {
        if let p = project { NSWorkspace.shared.activateFileViewerSelecting([p.folder]) }
    }
}
