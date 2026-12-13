import CGtk
import Foundation
import StemForgeKit

// The GTK window's state and logic: the same behaviour as the Mac app's
// AppModel and desk (Sources/StemForgeMac), on GLib's main loop. Work goes to
// a background queue and comes back with onMain; views subscribe to the
// areas they show and refresh when those change.

enum Area: Hashable {
    case phase, project, log, models, runtime, ffmpeg, update, analysis, mix, mixEdited, listen, codec,
         transport, meters, selection, export, busy, tone
}

final class Prefs {
    let d = UserDefaults.standard
    private func s(_ k: String, _ def: String) -> String { d.string(forKey: k) ?? def }
    private func b(_ k: String, _ def: Bool) -> Bool { d.object(forKey: k) as? Bool ?? def }

    var vocalsModel: String { get { s("vocalsModel", SeparationSettings().vocalsModel) } set { d.set(newValue, forKey: "vocalsModel") } }
    var instrumentsModel: String { get { s("instrumentsModel", SeparationSettings().instrumentsModel) } set { d.set(newValue, forKey: "instrumentsModel") } }
    var device: String { get { s("device", "auto") } set { d.set(newValue, forKey: "device") } }
    var projectsFolder: String { get { s("projectsFolder", "") } set { d.set(newValue, forKey: "projectsFolder") } }
    var ffmpegPath: String { get { s("ffmpegPath", "") } set { d.set(newValue, forKey: "ffmpegPath") } }
    var componentsSeen: Bool { get { b("componentsSeen", false) } set { d.set(newValue, forKey: "componentsSeen") } }
    var checkUpdatesAtStart: Bool { get { b("checkUpdatesAtStart", true) } set { d.set(newValue, forKey: "checkUpdatesAtStart") } }
    var updateURL: String { get { s("updateURL", AppPaths.defaultUpdateURL) } set { d.set(newValue, forKey: "updateURL") } }
    var profileID: String { get { s("profile", "youtube") } set { d.set(newValue, forKey: "profile") } }
    var simID: String { get { s("monitorSim", "flat") } set { d.set(newValue, forKey: "monitorSim") } }
    var codecID: String { get { s("codecPreview", "aac_128") } set { d.set(newValue, forKey: "codecPreview") } }
    var holdTarget: Bool { get { b("holdTarget", true) } set { d.set(newValue, forKey: "holdTarget") } }
    var exportStems: Bool { get { b("exportStems", false) } set { d.set(newValue, forKey: "exportStems") } }
    var exportStemFormat: String { get { s("exportStemFormat", "float32") } set { d.set(newValue, forKey: "exportStemFormat") } }
    var exportYouTube: Bool { get { b("exportYouTube", true) } set { d.set(newValue, forKey: "exportYouTube") } }
    var exportParent: String { get { s("exportParent", "") } set { d.set(newValue, forKey: "exportParent") } }
}

enum ExportState {
    case idle, running(String, Double), done(URL, ExportManifest), failed(String)
    var isRunning: Bool { if case .running = self { return true }; return false }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

final class Model {
    let prefs = Prefs()

    var phase: Phase = .empty { didSet { emit(.phase) } }
    var log: [String] = [] { didSet { emit(.log) } }
    var project: Project?
    var tab: ProjectTab = .stems {
        didSet { if oldValue == .mix, tab != .mix { closeToneComparison() } }
    }
    var analysis: Analysis?
    var analysisState: AnalysisState = .none { didSet { emit(.analysis) } }
    var mix: MixPlan?
    var mixState: MixState = .none { didSet { emit(.mix) } }
    var listen: ListenSource = .processed
    var tone = WholeMixTone() {
        didSet {
            guard tone != oldValue else { return }
            closeToneComparison()
            project?.mixer.setTone(tone)
            emit(.tone)
        }
    }
    var applyToneToMaster = false { didSet { if applyToneToMaster != oldValue { emit(.tone) } } }
    let toneDesk = ToneDesk()
    var toneComparison: ToneAudition?
    var toneComparisonStatus: String?
    let toneWork = LatestPreviewWork(label: "stemforge.tone-comparison")
    var toneConfiguration: ToneAudition.Configuration?
    var toneComparisonPosition = 0.0
    var toneComparisonTimer: guint = 0
    var codec: CodecState = .none { didSet { emit(.codec) } }
    var soloed: Set<String> = []
    var muted: Set<String> = []
    var deskSelection = "master"
    var meters = MeterReading()
    var spectrumPre: [Float] = []
    var spectrumPost: [Float] = []
    var measuring = false
    var overview: [Float] = []
    var profiles = LoudnessProfile.all()
    var models: [ModelInfo] = []
    var modelsBusy: String? { didSet { emit(.busy) } }
    var licenseClasses: [String: String] = [:]
    var benchmarkMachine = "", benchmarkMaterial = ""
    var runtime: RuntimeInfo?
    var ffmpeg: FFmpegInfo?
    var ffmpegChecked = false
    var updateState: UpdateState = .idle { didSet { emit(.update) } }
    var exportState: ExportState = .idle { didSet { emit(.export) } }
    var exportCancel: CancelFlag?
    var playing = false
    var playhead = 0.0            // 0…1

    private var worker: WorkerClient?
    private let workerLock = NSLock()
    private var live: LiveOutput?
    private var timer: guint = 0
    private var cancelled = false
    private var fastRender: FastRender?
    private var editGeneration = 0
    private let measureWork = LatestPreviewWork(label: "stemforge.measure-preview")
    private let codecWork = LatestPreviewWork(label: "stemforge.codec-preview")
    private var undoStack: [(plan: MixPlan, key: String)] = []
    private var redoStack: [(plan: MixPlan, key: String)] = []
    private var lastUndo: (key: String, at: Date)?
    let analyzer = SpectrumAnalyzer(size: 4096)
    private var tapPre = [Float](repeating: 0, count: 4096)
    private var tapPost = [Float](repeating: 0, count: 4096)

    var profile: LoudnessProfile { profiles.first { $0.id == prefs.profileID } ?? profiles.first! }
    var groups: [String] { project?.file.stems.map(\.group) ?? [] }

    // MARK: Observers

    private var watchers: [Int: (Set<Area>, () -> Void)] = [:]
    private var nextWatcher = 0
    private var queued: Set<Area> = []

    /// `body` runs when any of `areas` changes (batched to once per loop
    /// turn). With an `owner`, it stops when that widget is destroyed.
    @discardableResult
    func watch(_ areas: Area..., owner: Widget? = nil, body: @escaping () -> Void) -> Int {
        nextWatcher += 1
        let id = nextWatcher
        watchers[id] = (Set(areas), body)
        if let owner { on(owner, "destroy") { [weak self] in self?.watchers.removeValue(forKey: id) } }
        return id
    }

    func unwatch(_ id: Int) { watchers.removeValue(forKey: id) }

    func emit(_ areas: Area...) {
        let first = queued.isEmpty
        queued.formUnion(areas)
        guard first else { return }
        onMain { [self] in
            let due = queued
            queued = []
            for id in watchers.keys.sorted() {
                guard let (areas, body) = watchers[id], !areas.isDisjoint(with: due) else { continue }
                body()
            }
        }
    }

    // MARK: Worker

    /// The worker process, started on first use. Call from any thread.
    func withWorker() throws -> WorkerClient {
        workerLock.lock(); defer { workerLock.unlock() }
        if let w = worker, w.isAlive { return w }
        let (py, script) = try WorkerClient.locate()
        let w = try WorkerClient(python: py, script: script)
        worker = w
        return w
    }

    var ffmpegPath: String? { FFmpegInfo.find(preferred: prefs.ffmpegPath)?.path }

    // MARK: Components

    func refreshModels(atLaunch: Bool = false) {
        let dir = AppPaths.models.path
        background({ SendableDict(try self.withWorker().call("list_models", ["models_dir": dir])) }) { [self] r in
            switch r {
            case .success(let d):
                let r = d.value
                models = (r["models"] as? [[String: Any]] ?? []).map(ModelInfo.init)
                licenseClasses = r["license_classes"] as? [String: String] ?? [:]
                let bench = r["benchmark"] as? [String: Any] ?? [:]
                benchmarkMachine = bench["machine"] as? String ?? ""
                benchmarkMaterial = bench["material"] as? String ?? ""
                emit(.models)
                if atLaunch, !prefs.componentsSeen || !canSeparate {
                    // Stem Forge ships without models: the first launch, and
                    // any launch where a chosen model is missing, opens the
                    // component manager so the choice is made knowingly.
                    let missing = models.first { !$0.installed && ($0.id == prefs.vocalsModel || $0.id == prefs.instrumentsModel) }
                    showComponents(missing.map(ComponentCategory.of) ?? .vocals)
                }
                if atLaunch { checkUpdates(manual: false) }
            case .failure(let e):
                tell("The worker did not start", "\(e)")
            }
        }
    }

    var canSeparate: Bool {
        let chosen = models.filter { $0.id == prefs.vocalsModel || $0.id == prefs.instrumentsModel }
        return chosen.count == 2 && chosen.allSatisfy(\.installed)
    }

    var updatesForSelected: Bool { models.contains { inUse($0) && $0.updateAvailable } }
    func hasUpdates(_ c: ComponentCategory) -> Bool { models.contains { ComponentCategory.of($0) == c && $0.updateAvailable } }
    func inUse(_ m: ModelInfo) -> Bool { m.pass == "vocals" ? prefs.vocalsModel == m.id : prefs.instrumentsModel == m.id }

    func use(_ m: ModelInfo) {
        guard m.installed else { return }
        if m.pass == "vocals" { prefs.vocalsModel = m.id } else { prefs.instrumentsModel = m.id }
        emit(.models)
    }

    /// The published model list (D15): at start only if the user leaves it on.
    func checkUpdates(manual: Bool) {
        let url = prefs.updateURL.trimmingCharacters(in: .whitespaces)
        if !manual && !prefs.checkUpdatesAtStart { updateState = .off; return }
        if url.isEmpty { updateState = .noAddress; return }
        updateState = .checking
        let dir = AppPaths.models.path
        background({ SendableDict(try self.withWorker().call("check_updates", ["url": url, "models_dir": dir])) }) { [self] r in
            switch r {
            case .success(let d):
                let new = d.value["new_models"] as? [String] ?? []
                let updated = d.value["updated_models"] as? [String] ?? []
                updateState = new.isEmpty && updated.isEmpty ? .upToDate(Date()) : .found(Date(), new: new, updated: updated)
                if d.value["applied"] as? Bool == true { refreshModels() }
            case .failure(let e):
                updateState = .failed("\(e)")
            }
        }
    }

    func refreshRuntime() {
        background({ () -> (SendableDict, String) in
            let (py, _) = try WorkerClient.locate()
            return (SendableDict(try self.withWorker().call("runtime_info", [:])), py.path)
        }) { [self] r in
            guard case .success(let (d, path)) = r else { runtime = nil; emit(.runtime); return }
            let r = d.value
            let pkgs = (r["packages"] as? [[String: Any]] ?? []).map {
                RuntimeInfo.Package(name: $0["name"] as? String ?? "", version: $0["version"] as? String ?? "",
                                    license: $0["license"] as? String ?? "", permissive: $0["permissive"] as? Bool ?? false)
            }
            runtime = RuntimeInfo(python: r["python"] as? String ?? "", packages: pkgs,
                                  allPermissive: r["all_permissive"] as? Bool ?? false, interpreter: path)
            emit(.runtime)
        }
    }

    func refreshFFmpeg() {
        let preferred = prefs.ffmpegPath
        background({ FFmpegInfo.find(preferred: preferred) }) { [self] r in
            ffmpeg = try? r.get()
            ffmpegChecked = true
            emit(.ffmpeg)
        }
    }

    func setFFmpeg(_ path: String) {
        if !path.isEmpty, FFmpegInfo.probe(path) == nil {
            tell("That is not ffmpeg", "\(path) did not answer “ffmpeg -version”.", parent: componentsWindow)
            return
        }
        prefs.ffmpegPath = path
        refreshFFmpeg()
    }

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

    func tags(_ m: ModelInfo) -> [String] {
        let peers = models.filter { $0.pass == m.pass }
        var t: [String] = []
        let speeds = peers.compactMap(\.speed).sorted(by: >)
        if let s = m.speed, speeds.count > 1, s == speeds[0], s >= speeds[1] * 1.15 { t.append("Fastest") }
        let scores = peers.compactMap(\.mainScore).sorted(by: >)
        if let q = m.mainScore, scores.count > 1, q == scores[0], q - scores[1] >= 0.3 { t.append("Best separation") }
        return t
    }

    func importModels(from extra: [URL]) {
        modelsBusy = "Looking for model files…"
        let dir = AppPaths.models.path, roots = extra.map(\.path)
        background({ () -> [String] in
            let r = try self.withWorker().call("import_models", ["models_dir": dir, "extra_roots": roots])
            return (r["files"] as? [[String: Any]] ?? []).map { "\($0["file"] ?? ""): \($0["result"] ?? "")" }
        }) { [self] r in
            modelsBusy = nil
            switch r {
            case .success(let lines):
                tell(lines.isEmpty ? "No model files found" : "Import finished",
                     lines.isEmpty ? "Neither the UVR5 folders nor the chosen folder hold any of the pinned model files." : lines.joined(separator: "\n"),
                     parent: componentsWindow)
                refreshModels()
            case .failure(let e): tell("Import failed", "\(e)", parent: componentsWindow)
            }
        }
    }

    /// The app's only network action besides the update check: confirmed
    /// first, with what is fetched from where, its size and its licence.
    func confirmDownload(_ m: ModelInfo) {
        let update = m.updateAvailable
        confirm("\(update ? "Update" : "Download") \(m.name)?", """
            This fetches \(update ? m.updateSizeText : m.sizeText) from \(update ? m.updateHosts : m.hosts) and checks every file against a pinned SHA-256 checksum.\(update ? " The previous version's files are removed once the new ones are verified." : "")

            Licence: \(m.license). \(m.licenseNote)
            """, update ? "Update" : "Download", parent: componentsWindow) { [self] in download(m) }
    }

    func confirmDelete(_ m: ModelInfo) {
        guard !inUse(m) else { return }
        confirm("Delete \(m.name)?", "Its files (\(m.sizeText)) go to the Trash. You can download or import it again later.",
                "Move to Trash", destructive: true, parent: componentsWindow) { [self] in
            let dir = AppPaths.models.appendingPathComponent(m.id, isDirectory: true)
            let f = g_file_new_for_path(dir.path)
            var err: UnsafeMutablePointer<GError>?
            if g_file_trash(f, nil, &err) == 0 {
                tell("Could not delete \(m.name)", err.map { String(cString: $0.pointee.message) } ?? "", parent: componentsWindow)
                g_clear_error(&err)
            }
            g_object_unref(UnsafeMutableRawPointer(f))
            refreshModels()
        }
    }

    private func download(_ m: ModelInfo) {
        modelsBusy = "Downloading \(m.name)… 0 %"
        let dir = AppPaths.models.path, id = m.id
        background({
            _ = try self.withWorker().call("download_model", ["models_dir": dir, "model": id], progress: { f, _ in
                onMain { self.modelsBusy = "Downloading \(m.name)… \(Int(f * 100)) %" }
            })
        }) { [self] r in
            modelsBusy = nil
            if case .failure(let e) = r { tell("Download failed", "\(e)", parent: componentsWindow) }
            refreshModels()
        }
    }

    // MARK: Opening and building

    func openProject(at url: URL) {
        if url.lastPathComponent.hasSuffix(".\(ExportManifest.fileExtension)") { openExport(url); return }
        do {
            let p = try Project(folder: url)
            stop()
            setProject(p)
            log = p.file.log + (p.file.nullTest.map { ["Null test: \($0)"] } ?? [])
            muted = []
            phase = .ready
            analysis = nil
            loadMix()
            analyze(force: false)
        } catch {
            tell("Not a Stem Forge project", "\(error)")
        }
    }

    private func setProject(_ p: Project?) {
        closeToneComparison()
        toneDesk.projectChanged()
        applyToneToMaster = false
        resetPreviewWork()
        project = p
        fastRender = nil
        soloed = []
        overview = []
        meters = MeterReading()
        spectrumPre = []; spectrumPost = []
        deskSelection = "master"
        undoStack = []; redoStack = []
        playhead = 0
        emit(.project, .selection, .transport, .meters)
        guard let p else { return }
        background({ p.mixer.overview(buckets: 1600) }) { [self] r in
            if project === p, let o = try? r.get() { overview = o; emit(.project) }
        }
    }

    func selectTone(_ preset: MixPreset) {
        if let selected = toneDesk.select(preset, bypass: tone.bypass) { tone = selected }
        emit(.tone)
    }

    func editTone(_ edit: (inout WholeMixTone) -> Void) {
        var edited = tone
        edit(&edited)
        guard edited != tone else { return }
        toneDesk.noteEdit()
        tone = edited
    }

    func resetTone() {
        if let flat = toneDesk.presets.first(where: { $0.id == "flat" }) { selectTone(flat) }
    }

    func saveTonePreset(_ name: String) {
        do {
            try toneDesk.save(tone, named: name)
        } catch {
            tell("Couldn’t save Tone preset", error.localizedDescription)
        }
    }

    private func resetPreviewWork() {
        editGeneration += 1
        measureWork.cancel()
        codecWork.cancel()
        measuring = false
        codec = .none
    }

    func start(_ base: Pipeline.Input) {
        var input = base
        var s = SeparationSettings()
        s.vocalsModel = prefs.vocalsModel
        s.instrumentsModel = prefs.instrumentsModel
        s.device = prefs.device
        input.settings = s
        if !prefs.projectsFolder.isEmpty { input.projectsFolder = URL(fileURLWithPath: prefs.projectsFolder) }
        if !input.isStemFolder {
            let needed = [prefs.vocalsModel, prefs.instrumentsModel]
            let missing = models.filter { needed.contains($0.id) && !$0.installed }
            if !models.isEmpty, !missing.isEmpty {
                confirm("Models missing", "Separating needs \(missing.map(\.name).joined(separator: " and ")). Import them from UVR5 or download them in the Components window.",
                        "Show Components") { [self] in showComponents(missing.first.map(ComponentCategory.of) ?? .vocals) }
                return
            }
        }
        stop()
        setProject(nil)
        analysis = nil; analysisState = .none
        mix = nil; mixState = .none
        log = []
        muted = []
        phase = .running(stage: "Starting", fraction: 0)
        cancelled = false
        let preferred = prefs.ffmpegPath
        background({ () -> Project in
            var job = input
            job.ffmpeg = FFmpegInfo.find(preferred: preferred)?.path
            return try Pipeline.run(job, worker: try self.withWorker(), progress: { f, stage in
                onMain { if case .running = self.phase { self.phase = .running(stage: stage, fraction: f) } }
            }, log: { line in onMain { self.log.append(line) } })
        }) { [self] r in
            switch r {
            case .success(let p):
                setProject(p)
                phase = .ready
                loadAnalysis()
                ui.exitCode = p.file.nullTest?.passed == true ? 0 : 1
                print("NULL \(p.file.nullTest.map { "\($0)" } ?? "missing")")
            case .failure(let e):
                phase = cancelled ? .empty : .failed("\(e)")
                print("FAILED \(e)")
                ui.exitCode = 1
            }
            quitIfAuto()
        }
    }

    func cancel() {
        cancelled = true
        workerLock.lock(); worker?.terminate(); worker = nil; workerLock.unlock()
    }

    // MARK: Analysis

    func analyze(force: Bool) {
        guard let p = project else { return }
        let ff = ffmpegPath
        analysisState = .running(stage: "Analysing", fraction: 0)
        background({
            try p.analyze(worker: try self.withWorker(), ffmpeg: ff, force: force, progress: { f, stage in
                onMain { if self.project === p { self.analysisState = .running(stage: stage, fraction: f) } }
            }, log: { _ in })
        }) { [self] r in
            guard project === p else { return }
            switch r {
            case .success(let res):
                if !res.cached || force || !log.contains(where: { $0.hasPrefix("Analysis:") }) { log.append(contentsOf: res.lines) }
                loadAnalysis()
            case .failure(let e): analysisState = .failed("\(e)")
            }
        }
    }

    func loadAnalysis() {
        guard let p = project else { return }
        background({ try p.loadAnalysis() }) { [self] r in
            guard project === p else { return }
            switch r {
            case .success(let a):
                analysis = a
                analysisState = .ready
                if !log.contains(where: { $0.hasPrefix("Analysis:") }) { log.append(contentsOf: a.log) }
                emit(.mix)
            case .failure(let e): analysisState = .failed("\(e)")
            }
        }
    }

    // MARK: Auto-mix

    func loadMix() {
        guard let p = project else { return }
        resetPreviewWork()
        mix = try? p.loadMix()
        mixState = mix == nil ? .none : .ready
        if listen == .codec { listen = .processed }
        applyListening()
        emit(.mix)
    }

    var mixIsStale: Bool {
        guard let m = mix, let a = analysis else { return false }
        return m.analysisKey != a.key
    }

    var canAutoMix: Bool {
        if case .running = mixState { return false }
        return phase == .ready && analysisState == .ready
    }

    func confirmAutoMix() {
        guard canAutoMix else { return }
        if let m = mix, !(m.editedControls ?? []).isEmpty || m.decisions.isEmpty {
            confirm("Auto-Mix again?", "Auto-Mix replaces every setting, including the changes you made by hand. You can undo it.", "Auto-Mix") { [self] in
                autoMixUndoable()
            }
        } else {
            autoMixUndoable()
        }
    }

    private func autoMixUndoable() {
        if let old = mix { pushUndo(old, key: "all.preset") }
        autoMix()
    }

    func autoMix() {
        guard let p = project, canAutoMix else { return }
        let wasPlaying = playing
        stop()
        let profile = self.profile, ff = ffmpegPath
        mixState = .running(stage: "Starting", fraction: 0)
        background({
            try AutoMix.run(p, worker: try self.withWorker(), ffmpeg: ff, profile: profile, progress: { f, stage in
                onMain { if self.project === p { self.mixState = .running(stage: stage, fraction: f) } }
            })
        }) { [self] r in
            guard project === p else { return }
            switch r {
            case .success(let plan):
                mix = plan
                mixState = .ready
                if listen == .codec { listen = .processed }
                tab = .mix
                applyListening()
                emit(.mix, .phase)
                if wasPlaying { play() }
            case .failure(let e): mixState = .failed("\(e)")
            }
        }
    }

    func autoMixAlbum(_ urls: [URL]) {
        let profile = self.profile, ff = ffmpegPath
        let current = project?.folder.standardizedFileURL
        stop()
        mixState = .running(stage: "Album: starting", fraction: 0)
        background({ () -> [String] in
            let w = try self.withWorker()
            var out: [String] = []
            var projects: [Project] = []
            for u in urls {
                let pr = try Project(folder: u)
                try pr.analyze(worker: w, ffmpeg: ff, progress: { _, _ in }, log: { _ in })
                projects.append(pr)
            }
            let plans = try AutoMix.album(projects, worker: w, ffmpeg: ff, profile: profile,
                                          progress: { f, stage in onMain { self.mixState = .running(stage: stage, fraction: f) } },
                                          log: { line in if line.hasPrefix("Album:") { out.append(line) } })
            for (pr, plan) in zip(projects, plans) {
                out.append("\(pr.folder.deletingPathExtension().lastPathComponent): \(String(format: "%.1f", plan.after.integratedLUFS ?? 0)) LUFS, \(String(format: "%.1f", plan.after.truePeakDBTP ?? 0)) dBTP")
            }
            return out
        }) { [self] r in
            switch r {
            case .success(let lines):
                mixState = mix == nil ? .none : .ready
                if let c = current, urls.contains(where: { $0.standardizedFileURL == c }) { loadMix() }
                log.append(contentsOf: lines)
                tell("Album mixed", lines.joined(separator: "\n"))
            case .failure(let e): mixState = .failed("\(e)")
            }
        }
    }

    /// A mix without the auto-mix: every processor off, then by hand.
    func startByHand() {
        guard let p = project, let a = analysis else { return }
        let prof = profile, r = renderer(for: p)
        mixState = .running(stage: "Measuring the original", fraction: 0.5)
        background({ r.originalLoudness() }) { [self] res in
            guard project === p, let before = try? res.get() else { return }
            mix = MixPlan.byHand(analysisKey: a.key, profile: prof, before: before)
            mixState = .ready
            deskSelection = "master"
            applyListening()
            scheduleRemeasure()
            emit(.mix, .selection)
        }
    }

    // MARK: Listening

    var matchGainDB: (processed: Double, original: Double, codec: Double) {
        guard let m = mix, let after = m.after.integratedLUFS, let before = m.before.integratedLUFS else { return (0, 0, 0) }
        var c = min(0, before - after)
        if case .ready(_, _, let lufs?, _, _) = codec { c = min(0, before - lufs) }
        return (min(0, before - after), min(0, after - before), c)
    }

    var codecReady: Bool { if case .ready = codec { return true }; return false }
    var codecStale: Bool { if case .ready(_, let s, _, _, _) = codec { return s != mix?.settings }; return false }
    var codecPreparing: String? { if case .preparing(let s) = codec { return s }; return nil }

    func setListen(_ source: ListenSource) {
        if listen != source { closeToneComparison() }
        listen = source
        if source == .codec, !codecReady, codecPreparing == nil { prepareCodec() }
        applyListening()
        emit(.listen)
    }

    func toggleAB() { setListen(listen == .original ? .processed : .original) }

    var effectiveMutes: Set<String> {
        let all = Set(groups)
        return soloed.isEmpty ? muted : muted.union(all.subtracting(soloed))
    }

    func applyListening() {
        guard let p = project else { return }
        let configuration = toneComparisonConfiguration
        if let toneConfiguration, toneConfiguration != configuration { closeToneComparison() }
        configuration.settings.apply(to: p.mixer, groups: groups)
        let g = matchGainDB
        switch listen {
        case .processed: p.mixer.setListen(.processed, gainDB: g.processed)
        case .original: p.mixer.setListen(.original, gainDB: mix == nil ? 0 : g.original)
        case .codec:
            if codecReady && p.mixer.hasAlt { p.mixer.setListen(.alt, gainDB: g.codec) }
            else { p.mixer.setListen(.processed, gainDB: g.processed) }
        }
        p.mixer.setMonitor(configuration.monitor.core)
        p.mixer.setTone(tone)
        updateTap()
    }

    func setSim(_ id: String) { prefs.simID = id; applyListening(); emit(.listen) }

    func toggleSolo(_ g: String) {
        if soloed.contains(g) { soloed.remove(g) } else { soloed.insert(g) }
        applyListening(); emit(.listen)
    }

    func toggleMute(_ g: String) {
        if muted.contains(g) { muted.remove(g) } else { muted.insert(g) }
        applyListening(); emit(.listen)
    }

    func select(_ target: String) {
        deskSelection = target
        updateTap()
        emit(.selection)
    }

    func updateTap() {
        guard let p = project else { return }
        if deskSelection != "master", let i = groups.firstIndex(of: deskSelection) { p.mixer.setTap(i) } else { p.mixer.setTap(-1) }
    }

    func prepareCodec() {
        guard let p = project, let plan = mix else { return }
        let id = prefs.codecID, settings = plan.settings, preferred = prefs.ffmpegPath
        let name = CodecPreview.codecs.first { $0.id == id }?.name ?? id
        codec = .preparing(name)
        applyListening()
        codecWork.submit(delay: .milliseconds(180)) { request in
            try CodecPreview.make(p, settings: settings, codec: id, preferredFFmpeg: preferred, request: request)
        } completion: { [weak self] request, result in
            onMain {
                guard let self, !request.isCancelled, self.project === p, self.prefs.codecID == id else { return }
                switch result {
                case .success(let r):
                    let wasPlaying = self.playing
                    self.stop()
                    if wasPlaying { self.playhead = Double(p.mixer.playhead) / Double(max(1, p.mixer.length)) }
                    p.mixer.setAlt(r.buffer)
                    self.codec = .ready(codec: id, settings: settings, lufs: r.integratedLUFS, truePeak: r.truePeakDBTP, kbps: r.kbps)
                    self.applyListening()
                    if wasPlaying { self.play() }
                case .failure(let error):
                    self.codec = .failed("\(error)")
                }
            }
        }
    }

    func setCodec(_ id: String) {
        guard id != prefs.codecID else { return }
        prefs.codecID = id
        if listen == .codec || codecReady || codecPreparing != nil { prepareCodec() }
    }

    // MARK: Editing

    func stem(_ g: String) -> MixSettings.StemSettings { mix?.settings.stems[g] ?? .init() }

    /// One change to the mix; `key` names the control ("vocals.eq") for undo
    /// (a drag is one step) and for marking the log's lines.
    func edit(_ key: String, _ change: (inout MixSettings) -> Void) {
        guard var plan = mix else { return }
        let old = plan
        change(&plan.settings)
        guard plan.settings != old.settings else { return }
        if plan.autoSettings == nil && !plan.decisions.isEmpty { plan.autoSettings = old.settings }
        var edited = Set(plan.editedControls ?? [])
        edited.insert(key)
        plan.editedControls = edited.sorted()
        if let last = lastUndo, last.key == key, Date().timeIntervalSince(last.at) < 1.0 {
            lastUndo = (key, Date())
        } else {
            lastUndo = (key, Date())
            pushUndo(old, key: key)
        }
        mix = plan
        applyListening()
        scheduleRemeasure()
        emit(.mixEdited)
    }

    func editStem(_ g: String, _ section: String, _ change: (inout MixSettings.StemSettings) -> Void) {
        edit("\(g).\(section)") { s in
            var st = s.stems[g] ?? .init()
            change(&st)
            s.stems[g] = st
        }
    }

    func editMaster(_ section: String, _ change: (inout MixSettings.MasterSettings) -> Void) {
        edit("master.\(section)") { change(&$0.master) }
    }

    func undoStackPush(_ plan: MixPlan) { pushUndo(plan, key: "all.preset") }

    private func pushUndo(_ plan: MixPlan, key: String) {
        undoStack.append((plan, key))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack = []
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func undo() {
        guard let (plan, key) = undoStack.popLast(), let current = mix else { return }
        redoStack.append((current, key))
        restore(plan)
    }

    func redo() {
        guard let (plan, key) = redoStack.popLast(), let current = mix else { return }
        undoStack.append((current, key))
        restore(plan)
    }

    private func restore(_ plan: MixPlan) {
        lastUndo = nil
        mix = plan
        applyListening()
        scheduleRemeasure()
        emit(.mix)
    }

    /// After a pause in the changes: save, then measure the song again (and,
    /// holding the target, set the drive), in the background.
    func scheduleRemeasure() {
        editGeneration += 1
        let gen = editGeneration
        measureWork.cancel()
        after(600) { [self] in
            guard gen == editGeneration, let p = project, let plan = mix else { return }
            try? p.save(mix: plan)
            measuring = true
            emit(.mixEdited)
            let r = renderer(for: p)
            let hold = prefs.holdTarget, target = plan.profile.integratedLUFS, settings = plan.settings
            measureWork.submit { request -> (Double, Loudness) in
                if hold {
                    let fit = LoudnessFit.fit(settings, target: target, renderer: r, cancelled: { request.isCancelled })
                    return (fit.driveDB, fit.render.loudness)
                }
                return (settings.master.driveDB, r.render(settings).loudness)
            } completion: { [weak self] request, result in
                onMain {
                    guard let self, !request.isCancelled, self.project === p else { return }
                    self.measuring = false
                    defer { self.emit(.mixEdited) }
                    guard var now = self.mix, now.settings == settings, let (drive, loudness) = try? result.get() else { return }
                    now.settings.master.driveDB = drive
                    now.after = loudness
                    self.mix = now
                    self.applyListening()
                    try? p.save(mix: now)
                }
            }
        }
    }

    func renderer(for p: Project) -> FastRender {
        if let r = fastRender { return r }
        let r = FastRender(project: p)
        fastRender = r
        return r
    }

    func setTarget(_ id: String) {
        guard let prof = profiles.first(where: { $0.id == id }) else { return }
        prefs.profileID = id
        guard mix != nil else { emit(.mix); return }
        edit("master.target") { $0.master.limiter = .init(ceilingDBTP: prof.truePeakDBTP, releaseMS: $0.master.limiter?.releaseMS ?? 120) }
        mix?.profile = prof
        scheduleRemeasure()
        emit(.mix)
    }

    func setHoldTarget(_ on: Bool) {
        prefs.holdTarget = on
        scheduleRemeasure()
    }

    func revertToAuto(_ target: String?) {
        guard let auto = mix?.autoSettings else { return }
        if let t = target {
            if t == "master" { edit("master.preset") { $0.master = auto.master } }
            else { edit("\(t).preset") { $0.stems[t] = auto.stems[t] } }
        } else {
            edit("all.preset") { $0 = auto }
            mix?.editedControls = []
        }
        emit(.mix)
    }

    func canRevert(_ target: String) -> Bool {
        guard let a = mix?.autoSettings, let s = mix?.settings else { return false }
        return target == "master" ? a.master != s.master : a.stems[target] != s.stems[target]
    }

    func applyPreset(_ preset: MixPreset, to target: String) {
        if target == "master" {
            guard let m = mix, let n = preset.applied(to: m.settings.master) else { return }
            edit("master.preset") { $0.master = n }
            if let pid = preset.profile, let prof = profiles.first(where: { $0.id == pid }) {
                prefs.profileID = pid
                mix?.profile = prof
                mix?.settings.master.limiter?.ceilingDBTP = prof.truePeakDBTP
                applyListening()
                scheduleRemeasure()
            }
        } else if let n = preset.applied(to: stem(target), group: target) {
            edit("\(target).preset") { $0.stems[target] = n }
        }
        emit(.mix)
    }

    func savePreset(named name: String, from target: String) {
        guard let m = mix, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let p = target == "master"
            ? MixPreset.fromMaster(m.settings.master, profile: m.profile.id, name: name)
            : MixPreset.fromStem(stem(target), name: name)
        do { try p.save() } catch { tell("Could not save the preset", "\(error)") }
        emit(.mix)
    }

    // MARK: The decision log

    static func section(of control: String) -> String {
        let head = String(control.split(separator: ".").first ?? "")
        switch head {
        case "mono": return "level"
        case "codec", "result": return "target"
        default: return head
        }
    }

    func isEdited(_ d: MixDecision) -> Bool {
        (mix?.editedControls ?? []).contains("\(d.target).\(Self.section(of: d.control))")
            || (mix?.editedControls ?? []).contains("\(d.target).preset")
    }

    // MARK: Transport

    func togglePlay() { playing ? stop() : play() }

    func play() {
        guard live == nil, let p = project else { return }
        closeToneComparison()
        applyListening()
        let out = LiveOutput(mixer: p.mixer, bufferFrames: 256, muted: false)
        do {
            if playhead >= 1 { playhead = 0 }
            p.mixer.reset(playhead: Int(playhead * Double(p.mixer.length)))
            try out.start()
            live = out
            playing = true
            timer = every(66) { [weak self] in self?.tick() ?? false }
            emit(.transport)
        } catch {
            tell("Could not play", "\(error)")
        }
    }

    func stop() {
        if timer != 0 { g_source_remove(timer); timer = 0 }
        live?.stop()
        live = nil
        if playing { playing = false; emit(.transport) }
    }

    private func tick() -> Bool {
        guard let p = project, playing else { return false }
        playhead = Double(p.mixer.playhead) / Double(max(1, p.mixer.length))
        pollMeters()
        emit(.transport, .meters)
        if p.mixer.playhead >= p.mixer.length { stop(); playhead = 1; return false }
        return true
    }

    func seek(to f: Double) {
        guard let p = project else { return }
        closeToneComparison()
        playhead = min(max(f, 0), 1)
        if playing { p.mixer.reset(playhead: Int(playhead * Double(p.mixer.length))) }
        emit(.transport)
    }

    func resetMeters() {
        project?.mixer.resetMeters()
        meters = MeterReading()
        emit(.meters)
    }

    func pollMeters() {
        guard let p = project else { return }
        let m = p.mixer.meters
        func v(_ x: Double) -> Double? { x <= -998 ? nil : x }
        var r = meters
        r.momentary = v(m.momentary_lufs)
        r.shortTerm = v(m.short_term_lufs)
        r.integrated = p.mixer.integratedLUFS
        r.truePeak = v(m.true_peak_dbtp)
        r.maxTruePeak = v(m.max_true_peak_dbtp)
        r.correlation = v(m.correlation)
        r.glueGR = m.comp_gr_db
        r.limiterGR = m.limiter_gr_db
        let peaks = withUnsafeBytes(of: m.stem_peak_dbfs) { Array($0.bindMemory(to: Double.self)) }
        for (i, g) in groups.enumerated() where i < peaks.count {
            let new = peaks[i] <= -998 ? -96 : peaks[i]
            let held = (r.stemPeaks[g] ?? -96) - 1.5
            r.stemPeaks[g] = max(new, held)
        }
        meters = r
        if tab == .mix, p.mixer.readTap(into: &tapPre, &tapPost) == tapPre.count {
            spectrumPre = analyzer.db(tapPre)
            spectrumPost = analyzer.db(tapPost)
        }
    }
}

nonisolated(unsafe) let model = Model()
