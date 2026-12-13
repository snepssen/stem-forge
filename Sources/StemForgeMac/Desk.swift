import AppKit
import SwiftUI
import StemForgeKit

// Phase 4: the tuning desk's logic. Every change goes through `edit`, which
// applies it to the engine at once, makes it undoable, and (after a short
// pause) saves mix.json and measures the song again in the background, so
// the A/B stays loudness-matched and the master stays on its target.

extension AppModel {
    var groups: [String] { project?.file.stems.map(\.group) ?? [] }

    func projectChanged() {
        closeToneComparison()
        toneDesk.projectChanged()
        applyToneToMaster = false
        resetPreviewWork()
        fastRender = nil
        soloed = []
        overview = []
        meterReading = MeterReading()
        spectrumPre = []; spectrumPost = []
        deskSelection = "master"
        guard let p = project else { return }
        p.mixer.setTone(tone)
        Task {
            let o = await Task.detached { p.mixer.overview(buckets: 1600) }.value
            if project === p { overview = o }
        }
    }

    func selectTone(_ preset: MixPreset) {
        if let selected = toneDesk.select(preset, bypass: tone.bypass) { tone = selected }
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
            objectWillChange.send()
        } catch {
            alert = .init(title: "Couldn’t save Tone preset", message: error.localizedDescription)
        }
    }

    func resetPreviewWork() {
        measureTask?.cancel()
        measureWork.cancel()
        codecWork.cancel()
        measuring = false
        codec = .none
    }

    // MARK: Listening

    /// The A/B levels to the quieter side: the louder one is turned down to
    /// it, for monitoring only, so louder never wins by being louder.
    var matchGainDB: (processed: Double, original: Double, codec: Double) {
        guard let m = mix, let after = m.after.integratedLUFS, let before = m.before.integratedLUFS else { return (0, 0, 0) }
        var c = min(0, before - after)
        if case .ready(_, _, let lufs?, _, _) = codec { c = min(0, before - lufs) }
        return (min(0, before - after), min(0, after - before), c)
    }

    var codecReady: Bool { if case .ready = codec { return true }; return false }

    var codecStale: Bool {
        if case .ready(_, let s, _, _, _) = codec { return s != mix?.settings }
        return false
    }

    func setListen(_ source: ListenSource) {
        if listen != source { closeToneComparison() }
        listen = source
        if source == .codec, !codecReady, codecPreparing == nil { prepareCodec() }
        applyListening()
    }

    var codecPreparing: String? { if case .preparing(let s) = codec { return s }; return nil }

    func toggleAB() { setListen(listen == .original ? (codecReady && listen == .codec ? .codec : .processed) : .original) }

    /// Mutes and solos are for listening: they are applied to the engine,
    /// never saved in the mix.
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
        updateTap()
    }

    func setSim(_ id: String) {
        simID = id
        applyListening()
    }

    func toggleSolo(_ g: String) {
        if soloed.contains(g) { soloed.remove(g) } else { soloed.insert(g) }
        applyListening()
    }

    func toggleMute(group g: String) {
        if muted.contains(g) { muted.remove(g) } else { muted.insert(g) }
        applyListening()
    }

    func updateTap() {
        guard let p = project else { return }
        if let s = deskSelection, s != "master", let i = groups.firstIndex(of: s) { p.mixer.setTap(i) } else { p.mixer.setTap(-1) }
    }

    // MARK: Codec preview

    func prepareCodec() {
        guard let p = project, let plan = mix else { return }
        let id = codecID, settings = plan.settings, preferred = ffmpegPath
        let name = CodecPreview.codecs.first { $0.id == id }?.name ?? id
        codec = .preparing(name)
        applyListening()
        codecWork.submit(delay: .milliseconds(180)) { request in
            try CodecPreview.make(p, settings: settings, codec: id, preferredFFmpeg: preferred, request: request)
        } completion: { [weak self] request, result in
            Task { @MainActor in
                guard let self, !request.isCancelled, self.project === p, self.codecID == id else { return }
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
        guard id != codecID else { return }
        codecID = id
        if listen == .codec || codecReady || codecPreparing != nil { prepareCodec() }
    }

    // MARK: Editing

    func stem(_ g: String) -> MixSettings.StemSettings { mix?.settings.stems[g] ?? .init() }

    /// One change to the mix. `key` names the control ("vocals.eq"), for
    /// undo (a drag is one step) and for marking the log's lines.
    func edit(_ key: String, _ change: (inout MixSettings) -> Void) {
        guard var plan = mix else { return }
        let old = plan
        change(&plan.settings)
        guard plan.settings != old.settings else { return }
        if plan.autoSettings == nil && !plan.decisions.isEmpty { plan.autoSettings = old.settings }
        var edited = Set(plan.editedControls ?? [])
        edited.insert(key)
        plan.editedControls = edited.sorted()
        registerUndo(old, key: key)
        mix = plan
        applyListening()
        scheduleRemeasure()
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

    private func registerUndo(_ old: MixPlan, key: String) {
        guard let um = undoManager else { return }
        if let last = lastUndo, last.key == key, Date().timeIntervalSince(last.at) < 1.0 {
            lastUndo = (key, Date())          // the same drag: one step
            return
        }
        lastUndo = (key, Date())
        um.registerUndo(withTarget: self) { m in m.restore(old, key: key) }
        um.setActionName(Self.actionName(key))
    }

    func restore(_ plan: MixPlan, key: String) {
        guard let current = mix else { return }
        undoManager?.registerUndo(withTarget: self) { m in m.restore(current, key: key) }
        undoManager?.setActionName(Self.actionName(key))
        lastUndo = nil
        mix = plan
        applyListening()
        scheduleRemeasure()
    }

    static func actionName(_ key: String) -> String {
        let parts = key.split(separator: ".").map(String.init)
        let who = parts.first.map { $0 == "master" ? "Master" : Analysis.groupLabel[$0] ?? $0 } ?? ""
        let what = parts.count > 1 ? sectionName[parts[1]] ?? parts[1] : ""
        return "\(who) \(what)".trimmingCharacters(in: .whitespaces)
    }

    static let sectionName: [String: String] = [
        "level": "Mono", "fader": "Fader and Pan", "eq": "EQ", "dyn": "Sidechain", "harmonics": "Saturation", "transient": "Transients",
        "compressor": "Compressor", "limiter": "Limiter", "target": "Target", "preset": "Preset", "drive": "Drive",
    ]

    /// After a pause in the changes: save, then measure the song again (and,
    /// holding the target, set the drive), in the background.
    func scheduleRemeasure() {
        measureWork.cancel()
        measureTask?.cancel()
        measureTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, !Task.isCancelled, let p = self.project, let plan = self.mix else { return }
            try? p.save(mix: plan)
            self.measuring = true
            let r = self.renderer(for: p)
            let hold = self.holdTarget, target = plan.profile.integratedLUFS, settings = plan.settings
            self.measureWork.submit { request -> (Double, Loudness) in
                if hold {
                    let fit = LoudnessFit.fit(settings, target: target, renderer: r, cancelled: { request.isCancelled })
                    return (fit.driveDB, fit.render.loudness)
                }
                return (settings.master.driveDB, r.render(settings).loudness)
            } completion: { [weak self] request, result in
                Task { @MainActor in
                    guard let self, !request.isCancelled, self.project === p else { return }
                    self.measuring = false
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

    /// The loudness target of this mix (and of the next Auto-Mix).
    func setTarget(_ id: String) {
        guard let prof = profiles.first(where: { $0.id == id }) else { return }
        profileID = id
        guard mix != nil else { return }
        edit("master.target") { $0.master.limiter = .init(ceilingDBTP: prof.truePeakDBTP, releaseMS: $0.master.limiter?.releaseMS ?? 120) }
        mix?.profile = prof
        scheduleRemeasure()
    }

    func setHoldTarget(_ on: Bool) {
        holdTarget = on
        scheduleRemeasure()
    }

    /// A mix without the auto-mix: every processor off, then by hand.
    func startByHand() {
        guard let p = project, let a = analysis else { return }
        let prof = profile
        mixState = .running(stage: "Measuring the original", fraction: 0.5)
        let r = renderer(for: p)
        Task {
            let before = await Task.detached { r.originalLoudness() }.value
            guard project === p else { return }
            mix = MixPlan.byHand(analysisKey: a.key, profile: prof, before: before)
            mixState = .ready
            deskSelection = "master"
            applyListening()
            scheduleRemeasure()
        }
    }

    /// Auto-Mix replaces the whole mix: ask first when it was changed by hand.
    func confirmAutoMix() {
        if let m = mix, !(m.editedControls ?? []).isEmpty || m.decisions.isEmpty {
            alert = .init(title: "Auto-Mix again?", message: "Auto-Mix replaces every setting, including the changes you made by hand. You can undo it.",
                          confirm: "Auto-Mix", action: { [weak self] in self?.autoMixUndoable() })
        } else {
            autoMixUndoable()
        }
    }

    func autoMixUndoable() {
        if let old = mix, let um = undoManager {
            um.registerUndo(withTarget: self) { m in m.restore(old, key: "all.preset") }
            um.setActionName("Auto-Mix")
        }
        autoMix()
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
    }

    func canRevert(_ target: String) -> Bool {
        guard let a = mix?.autoSettings, let s = mix?.settings else { return false }
        return target == "master" ? a.master != s.master : a.stems[target] != s.stems[target]
    }

    // MARK: Presets

    func applyPreset(_ preset: MixPreset, to target: String) {
        if target == "master" {
            guard let m = mix, let n = preset.applied(to: m.settings.master) else { return }
            edit("master.preset") { $0.master = n }
            if let pid = preset.profile, let prof = profiles.first(where: { $0.id == pid }) {
                profileID = pid
                mix?.profile = prof
                mix?.settings.master.limiter?.ceilingDBTP = prof.truePeakDBTP
                applyListening()
                scheduleRemeasure()
            }
        } else if let n = preset.applied(to: stem(target), group: target) {
            edit("\(target).preset") { $0.stems[target] = n }
        }
    }

    func savePreset(named name: String, from target: String) {
        guard let m = mix, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let p = target == "master"
            ? MixPreset.fromMaster(m.settings.master, profile: m.profile.id, name: name)
            : MixPreset.fromStem(stem(target), name: name)
        do { try p.save() } catch { alert = .init(title: "Could not save the preset", message: "\(error)") }
        objectWillChange.send()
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

    func reveal(_ d: MixDecision) {
        guard d.control != "none", d.target == "master" || groups.contains(d.target) else { return }
        deskSelection = d.target
        reveal = RevealRequest(target: d.target, section: Self.section(of: d.control))
    }

    func isEdited(_ d: MixDecision) -> Bool {
        (mix?.editedControls ?? []).contains("\(d.target).\(Self.section(of: d.control))")
            || (mix?.editedControls ?? []).contains("\(d.target).preset")
    }

    // MARK: Meters

    func pollMeters() {
        guard let p = project else { return }
        let m = p.mixer.meters
        func v(_ x: Double) -> Double? { x <= -998 ? nil : x }
        var r = meterReading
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
            let held = (r.stemPeaks[g] ?? -96) - 1.5            // falls 1.5 dB per tick
            r.stemPeaks[g] = max(new, held)
        }
        meterReading = r
        if projectTab == .mix {
            if p.mixer.readTap(into: &tapPre, &tapPost) == tapPre.count {
                spectrumPre = analyzer.db(tapPre)
                spectrumPost = analyzer.db(tapPost)
            }
        }
    }
}
