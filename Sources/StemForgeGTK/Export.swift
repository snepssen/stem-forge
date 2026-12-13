import CGtk
import Foundation
import StemForgeKit

// Export (Phase 5), as on the Mac: the master (24-bit WAV at the song's
// rate), the stems if you want them, a YouTube-ready file with its report,
// and the project file that reopens the mix and renders it again to the same
// bytes. Opening a .stemforge.json brings the exported mix back.

var canExport: Bool { model.project != nil && model.mix != nil && !model.exportState.isRunning }

func beginExport() {
    guard canExport else { return }
    model.exportState = .idle
    if !model.ffmpegChecked { model.refreshFFmpeg() }
    exportDialog()
}

extension Model {
    func export(to folder: URL) {
        guard let p = project, let plan = mix else { return }
        let options = ExportOptions(stems: prefs.exportStems, stemFormat: prefs.exportStemFormat, youtube: prefs.exportYouTube,
                                    wholeMixTone: applyToneToMaster ? tone : nil)
        let ff = ffmpegPath
        let flag = CancelFlag()
        exportCancel = flag
        exportState = .running("Starting", 0)
        let progress: Exporter.Progress = { f, stage in
            onMain { if self.exportCancel === flag, !flag.isCancelled { self.exportState = .running(stage, f) } }
        }
        background({ () -> (URL, ExportManifest) in
            if options.youtube, let ff {
                return try Exporter.export(project: p, plan: plan, to: folder, options: options, worker: try self.withWorker(), ffmpeg: ff,
                                           progress: progress, cancelled: { flag.isCancelled })
            }
            return try Exporter.export(project: p, plan: plan, to: folder, options: options, progress: progress, cancelled: { flag.isCancelled })
        }) { [self] r in
            guard exportCancel === flag else { return }
            switch r {
            case .success(let (_, man)):
                exportState = .done(folder, man)
                log.append("Exported to \(folder.path)")
            case .failure(ExportError.cancelled): exportState = .idle
            case .failure(let e): exportState = .failed("\(e)")
            }
        }
    }

    func cancelExport() {
        exportCancel?.cancel()
        exportState = .idle
    }

    /// Opens the project an export file belongs to, and offers to bring back
    /// the exported mix when the project's mix has changed since.
    func openExport(_ url: URL) {
        let man: ExportManifest
        do { man = try Exporter.readManifest(url) } catch { tell("Can’t open this export", "\(error)"); return }
        func proceed(_ folder: URL) {
            openProject(at: folder)
            guard let p = project, p.folder.standardizedFileURL == folder.standardizedFileURL else { return }
            let changed = man.project.stems.filter { s in p.file.stems.first { $0.group == s.group }?.sha256 != s.sha256 }
            if !changed.isEmpty {
                tell("The stems have changed",
                     "\(changed.map(\.label).joined(separator: ", ")) \(changed.count == 1 ? "is" : "are") not the file\(changed.count == 1 ? "" : "s") that \(changed.count == 1 ? "was" : "were") exported, so this mix won’t render the same.")
                return
            }
            if mix?.settings != man.mix.settings || mix?.profile != man.mix.profile {
                let core = man.coreVersion == AppPaths.coreVersion ? "" : " It was exported by \(man.coreVersion); this is \(AppPaths.coreVersion), so the render may differ."
                confirm("Use the exported mix?",
                        "The project’s mix has changed since “\(url.lastPathComponent)” was exported. Use the mix as it was exported? You can undo it.\(core)",
                        "Use Exported Mix") { [self] in
                            restoreMix(man.mix)
                            restoreExportTone(man.options.wholeMixTone)
                        }
            } else {
                restoreExportTone(man.options.wholeMixTone)
            }
        }
        if let folder = try? Exporter.locateProject(man, manifestURL: url) {
            proceed(folder)
        } else {
            tell("Where is the project?", "Choose the “(Stem Forge)” folder of “\(man.title)”.")
            pick(.folder, title: "Where is “\(man.title)” now?", accept: "Open") { urls in
                do { proceed(try Exporter.locateProject(man, manifestURL: url, override: urls[0])) }
                catch { tell("Can’t open this export", "\(error)") }
            }
        }
    }

    private func restoreExportTone(_ exported: WholeMixTone?) {
        applyToneToMaster = exported != nil
        if let exported {
            toneDesk.useCustom(label: "Exported Tone")
            tone = exported.forMaster
            emit(.tone)
        }
    }

    func restoreMix(_ plan: MixPlan) {
        if let old = mix { undoStackPush(old) }
        mix = plan
        try? project?.save(mix: plan)
        applyListening()            // no re-measure: the exported mix is kept exactly
        tab = .mix
        emit(.mix, .phase)
    }
}

private func youtubeNote() -> String {
    let plan = model.mix
    let same = plan.map { abs($0.profile.integratedLUFS + 14) < 0.01 && abs(($0.settings.master.limiter?.ceilingDBTP ?? 0) + 1) < 0.01 } ?? false
    let what = model.applyToneToMaster ? "Includes Tone and targets −14 LUFS with a −1 dBTP ceiling."
        : same ? "The master is already set for YouTube (−14 LUFS, −1 dBTP)." : "The same mix, with the master set for YouTube (−14 LUFS, −1 dBTP)."
    let ff = !model.ffmpegChecked ? "" : model.ffmpeg == nil
        ? " ffmpeg wasn’t found, so the report can’t predict the encodes (choose it in Components)."
        : " The report predicts loudness and peaks after AAC and Opus, through your ffmpeg."
    return what + ff
}

private func exportDialog() {
    guard let p = model.project else { return }
    let d = gwidget(adw_dialog_new()!)
    adw_dialog_set_title(typed(d), "Export “\(Exporter.title(of: p))”")
    adw_dialog_set_content_width(typed(d), 560)
    let body = vbox(16, [])
    let tv = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(typed(tv), adw_header_bar_new())
    adw_toolbar_view_set_content(typed(tv), margins(body, 20))
    adw_dialog_set_child(typed(d), tv)

    func close() { adw_dialog_close(typed(d)) }

    func options() -> Widget {
        let rate = Int(p.file.sampleRate)
        let list = boxedList()
        func masterNote() -> String {
            let format = "24-bit WAV, \(rate) Hz"
            if model.applyToneToMaster { return format + "\nOriginal loudness, subject to true-peak headroom" }
            guard let mix = model.mix else { return format }
            return format + "\n\(mix.profile.name): \(dB(mix.after.integratedLUFS, unit: "LUFS")), \(dB(mix.after.truePeakDBTP, unit: "dBTP"))"
        }
        let master = row("Master", masterNote())
        gtk_list_box_append(typed(list), master)
        let stems = adw_switch_row_new()!
        adw_preferences_row_set_title(typed(stems), "Stems")
        adw_action_row_set_subtitle(typed(stems), "Each stem after its own processing, fader and pan, before the master: together they are the master’s input.")
        adw_switch_row_set_active(typed(stems), model.prefs.exportStems ? 1 : 0)
        let format = adw_combo_row_new()!
        adw_preferences_row_set_title(typed(format), "Stem format")
        let formats = [("float32", "32-bit float (never clips)"), ("pcm24", "24-bit")]
        var names = formats.map { strdup($0.1) } + [nil]
        let sl = names.withUnsafeMutableBufferPointer { b in
            b.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: b.count) { gtk_string_list_new($0)! }
        }
        names.forEach { free($0) }
        adw_combo_row_set_model(typed(format), sl)
        adw_combo_row_set_selected(typed(format), model.prefs.exportStemFormat == "pcm24" ? 1 : 0)
        onNotify(format, "selected") { model.prefs.exportStemFormat = formats[Int(adw_combo_row_get_selected(typed(format)))].0 }
        visible(format, model.prefs.exportStems)
        onNotify(stems, "active") {
            model.prefs.exportStems = adw_switch_row_get_active(typed(stems)) != 0
            visible(format, model.prefs.exportStems)
        }
        let yt = adw_switch_row_new()!
        adw_preferences_row_set_title(typed(yt), "YouTube-ready file and report")
        adw_action_row_set_subtitle(typed(yt), youtubeNote())
        adw_switch_row_set_active(typed(yt), model.prefs.exportYouTube ? 1 : 0)
        onNotify(yt, "active") { model.prefs.exportYouTube = adw_switch_row_get_active(typed(yt)) != 0 }
        model.watch(.ffmpeg, owner: yt) { adw_action_row_set_subtitle(typed(yt), youtubeNote()) }
        if WholeMixTone.available {
            let tone = adw_switch_row_new()!
            adw_preferences_row_set_title(typed(tone), "Apply to Master")
            adw_action_row_set_subtitle(typed(tone), "Export the Whole-Mix Tone settings. Listening bypass can stay on.")
            adw_switch_row_set_active(typed(tone), model.applyToneToMaster ? 1 : 0)
            onNotify(tone, "active") {
                model.applyToneToMaster = adw_switch_row_get_active(typed(tone)) != 0
                adw_action_row_set_subtitle(typed(master), masterNote())
                adw_action_row_set_subtitle(typed(yt), youtubeNote())
            }
            gtk_list_box_append(typed(list), tone)
        }
        for w in [stems, format, yt] { gtk_list_box_append(typed(list), w) }
        let note = label("A project file (.stemforge.json) is always written. Open it to bring this mix back; it renders again to the same bytes.", ["dim-label"], wrap: true)
        let go = button("Export…", ["suggested-action"]) {
            let parent = model.prefs.exportParent.isEmpty ? p.folder.deletingLastPathComponent() : URL(fileURLWithPath: model.prefs.exportParent)
            pick(.save(Exporter.defaultFolder(for: p, in: p.folder).lastPathComponent), title: "Export to a New Folder", accept: "Export",
                 initial: parent, parent: ui.window) { urls in
                model.prefs.exportParent = urls[0].deletingLastPathComponent().path
                model.export(to: urls[0])
            }
        }
        return vbox(14, [list, note, hbox(8, [spacer(), button("Cancel") { close() }, go])])
    }

    func running(_ stage: String, _ f: Double) -> Widget {
        let bar = progressBar(); setFraction(bar, f)
        return vbox(10, [label(stage), hbox(8, [expand(bar, h: true), label("\(Int(f * 100)) %", ["numeric", "dim-label"])]),
                         hbox(8, [spacer(), button("Stop") { model.cancelExport() }])])
    }

    func done(_ folder: URL, _ man: ExportManifest) -> Widget {
        let box = vbox(10, [label("✓ Exported to “\(folder.lastPathComponent)”", ["heading", "success"])])
        let files = boxedList()
        for o in man.outputs {
            let r = row(o.file, o.loudness.map { "\(dB($0.integratedLUFS, unit: "LUFS")), \(dB($0.truePeakDBTP, unit: "dBTP"))" })
            let icon = gtk_image_new_from_icon_name(o.kind == "master" ? "audio-x-generic-symbolic" : o.kind == "stem" ? "view-list-symbolic" : o.kind == "youtube" ? "video-x-generic-symbolic" : "text-x-generic-symbolic")!
            adw_action_row_add_prefix(typed(r), icon)
            gtk_list_box_append(typed(files), r)
        }
        let pf = row("\(man.title).\(ExportManifest.fileExtension)", nil)
        adw_action_row_add_prefix(typed(pf), gtk_image_new_from_icon_name("text-x-generic-symbolic"))
        gtk_list_box_append(typed(files), pf)
        append(box, files)
        if let tone = man.masterTone { append(box, label(tone.summary, ["dim-label"], wrap: true)) }
        if let y = man.youtube, !y.encodes.isEmpty {
            let lines = y.encodes.map { "After \($0.name.components(separatedBy: " (").first ?? $0.codec): \(dB($0.integratedLUFS, unit: "LUFS")), peaks \(dB($0.truePeakDBTP, signed: true, unit: "dBTP"))" }
            let gain = YouTubeReport.playbackGainDB(y.file.integratedLUFS) < -0.05 ? "YouTube will turn it down." : "YouTube plays it at full level."
            append(box, group("On YouTube", vbox(4, lines.map { label($0, ["numeric"]) } + [label(gain, ["dim-label"])])))
        }
        if let n = man.youtube?.note { append(box, label("⚠ \(n)", ["warning"], wrap: true)) }
        for f in man.clippedStems {
            append(box, label("⚠ \(f) goes over 0 dBFS and is clipped in 24-bit. Export stems as 32-bit float to keep it whole.", ["warning"], wrap: true))
        }
        append(box, hbox(8, [spacer(), button("Show in Files") { reveal(folder) },
                             button("Done", ["suggested-action"]) { model.exportState = .idle; close() }]))
        return box
    }

    func failed(_ m: String) -> Widget {
        vbox(10, [label("The export failed", ["heading", "error"]), label(m, [], wrap: true, select: true),
                  hbox(8, [spacer(), button("Close") { model.exportState = .idle; close() },
                           button("Try Again", ["suggested-action"]) { model.exportState = .idle }])])
    }

    var shown = ""
    func refresh() {
        let key: String
        switch model.exportState {
        case .idle: key = "idle"
        case .running: key = "running"
        case .done: key = "done"
        case .failed: key = "failed"
        }
        if key == "running", shown == "running", case .running(let s, let f) = model.exportState {
            clear(body); append(body, running(s, f)); return
        }
        guard key != shown else { return }
        shown = key
        clear(body)
        switch model.exportState {
        case .idle: append(body, options())
        case .running(let s, let f): append(body, running(s, f))
        case .done(let folder, let man): append(body, done(folder, man))
        case .failed(let m): append(body, failed(m))
        }
    }
    model.watch(.export, owner: body) { refresh() }
    refresh()
    adw_dialog_present(typed(d), ui.window)
}
