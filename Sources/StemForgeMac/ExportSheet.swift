import SwiftUI
import StemForgeKit
import UniformTypeIdentifiers

// Phase 5: File > Export. The master (24-bit WAV at the song's rate), the
// stems if you want them, a YouTube-ready file with its report, and the
// project file that reopens the mix and renders it again to the same bytes.

enum ExportState {
    case idle
    case running(stage: String, fraction: Double)
    case done(folder: URL, manifest: ExportManifest)
    case failed(String)

    var isRunning: Bool { if case .running = self { return true }; return false }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func cancel() { lock.lock(); value = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

extension AppModel {
    var canExport: Bool { project != nil && mix != nil && !exportState.isRunning }

    func beginExport() {
        guard canExport else { return }
        if case .running = exportState { return }
        exportState = .idle
        showExport = true
    }

    var exportOptions: ExportOptions {
        ExportOptions(stems: exportStems, stemFormat: exportStemFormat, youtube: exportYouTube,
                      wholeMixTone: applyToneToMaster ? tone : nil)
    }

    /// Asks where (a save panel named "<title> (Stem Forge export)"), then exports.
    func chooseExportFolder() {
        guard let p = project else { return }
        let panel = NSSavePanel()
        panel.title = "Export"
        panel.prompt = "Export"
        panel.message = "The master, the files you chose and the project file go into this folder."
        panel.nameFieldStringValue = Exporter.defaultFolder(for: p, in: p.folder).lastPathComponent
        panel.directoryURL = exportParent.isEmpty ? p.folder.deletingLastPathComponent() : URL(fileURLWithPath: exportParent)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportParent = url.deletingLastPathComponent().path
        export(to: url)
    }

    func export(to folder: URL) {
        guard let p = project, let plan = mix else { return }
        let options = exportOptions
        let preferred = ffmpegPath
        let flag = CancelFlag()
        exportCancel = flag
        exportState = .running(stage: "Starting", fraction: 0)
        let progress: Exporter.Progress = { f, stage in
            Task { @MainActor in
                if self.exportCancel === flag, !flag.isCancelled { self.exportState = .running(stage: stage, fraction: f) }
            }
        }
        Task {
            do {
                let result: (URL, ExportManifest)
                if options.youtube, let ff = FFmpegInfo.find(preferred: preferred)?.path {
                    result = try await withWorker { w in
                        try Exporter.export(project: p, plan: plan, to: folder, options: options, worker: w, ffmpeg: ff,
                                            progress: progress, cancelled: { flag.isCancelled })
                    }
                } else {
                    result = try await Task.detached {
                        try Exporter.export(project: p, plan: plan, to: folder, options: options,
                                            progress: progress, cancelled: { flag.isCancelled })
                    }.value
                }
                guard exportCancel === flag else { return }
                exportState = .done(folder: folder, manifest: result.1)
                log.append("Exported to \(folder.path)")
            } catch ExportError.cancelled {
                if exportCancel === flag { exportState = .idle }
            } catch {
                if exportCancel === flag { exportState = .failed("\(error)") }
            }
        }
    }

    func cancelExport() {
        exportCancel?.cancel()
        exportState = .idle
    }

    // MARK: Reopening an export

    /// Opens the project an export file belongs to, and offers to bring
    /// back the exported mix when the project's mix has changed since.
    func openExport(_ url: URL) {
        do {
            let man = try Exporter.readManifest(url)
            let folder: URL
            do {
                folder = try Exporter.locateProject(man, manifestURL: url)
            } catch {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.message = "Where is the project “\(man.title)” now? Choose its “(Stem Forge)” folder."
                panel.prompt = "Open"
                guard panel.runModal() == .OK, let chosen = panel.url else { return }
                folder = try Exporter.locateProject(man, manifestURL: url, override: chosen)
            }
            openProject(at: folder)
            guard let p = project, p.folder.standardizedFileURL == folder.standardizedFileURL else { return }
            let changed = man.project.stems.filter { s in p.file.stems.first { $0.group == s.group }?.sha256 != s.sha256 }
            if !changed.isEmpty {
                alert = .init(title: "The stems have changed",
                              message: "\(changed.map(\.label).joined(separator: ", ")) \(changed.count == 1 ? "is" : "are") not the file\(changed.count == 1 ? "" : "s") that \(changed.count == 1 ? "was" : "were") exported, so this mix won’t render the same.")
                return
            }
            if mix?.settings != man.mix.settings || mix?.profile != man.mix.profile {
                let core = man.coreVersion == AppPaths.coreVersion ? "" : " It was exported by \(man.coreVersion); this is \(AppPaths.coreVersion), so the render may differ."
                alert = .init(title: "Use the exported mix?",
                              message: "The project’s mix has changed since “\(url.lastPathComponent)” was exported. Use the mix as it was exported? You can undo it.\(core)",
                              confirm: "Use Exported Mix", action: { [weak self] in
                                  self?.restoreMix(man.mix)
                                  self?.restoreExportTone(man.options.wholeMixTone)
                              })
            } else {
                restoreExportTone(man.options.wholeMixTone)
            }
        } catch {
            alert = .init(title: "Can’t open this export", message: "\(error)")
        }
    }

    private func restoreExportTone(_ exported: WholeMixTone?) {
        applyToneToMaster = exported != nil
        if let exported {
            toneDesk.useCustom(label: "Exported Tone")
            tone = exported.forMaster
        }
    }

    func restoreMix(_ plan: MixPlan) {
        if let old = mix, let um = undoManager {
            um.registerUndo(withTarget: self) { m in m.restore(old, key: "all.preset") }
            um.setActionName("Use Exported Mix")
        }
        mix = plan
        try? project?.save(mix: plan)
        applyListening()            // no re-measure: the exported mix is kept exactly
        projectTab = .mix
    }
}

struct ExportSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export “\(model.project.map(Exporter.title(of:)) ?? "")”").font(.title2.bold())
            switch model.exportState {
            case .idle: options
            case .running(let stage, let f): running(stage, f)
            case .done(let folder, let man): done(folder, man)
            case .failed(let m): failed(m)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { if !model.ffmpegChecked { model.refreshFFmpeg() } }
    }

    var plan: MixPlan? { model.mix }

    @ViewBuilder var options: some View {
        let rate = Int(model.project?.file.sampleRate ?? 48000)
        Form {
            Section {
                LabeledContent("Master") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("24-bit WAV, \(rate) Hz")
                        if model.applyToneToMaster {
                            Text("Original loudness, subject to true-peak headroom")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if let p = plan {
                            Text("\(p.profile.name): \(dB(p.after.integratedLUFS, unit: "LUFS")), \(dB(p.after.truePeakDBTP, unit: "dBTP"))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if WholeMixTone.available {
                    Toggle(isOn: $model.applyToneToMaster) {
                        Text("Apply to Master")
                        Text("Export the Whole-Mix Tone settings. Listening bypass can stay on.")
                    }
                }
                Toggle(isOn: $model.exportStems) {
                    Text("Stems")
                    Text("Each stem after its own processing, fader and pan, before the master: together they are the master’s input.")
                }
                if model.exportStems {
                    Picker("Stem format", selection: $model.exportStemFormat) {
                        Text("32-bit float (never clips)").tag("float32")
                        Text("24-bit").tag("pcm24")
                    }
                }
                Toggle(isOn: $model.exportYouTube) {
                    Text("YouTube-ready file and report")
                    Text(youtubeNote)
                }
            }
            Section {
                Label("A project file (.stemforge.json) is always written. Open it to bring this mix back; it renders again to the same bytes.",
                      systemImage: "doc.text")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Export…") { model.chooseExportFolder() }.keyboardShortcut(.defaultAction)
        }
    }

    var youtubeNote: String {
        let same = plan.map { abs($0.profile.integratedLUFS + 14) < 0.01 && abs(($0.settings.master.limiter?.ceilingDBTP ?? 0) + 1) < 0.01 } ?? false
        let what = model.applyToneToMaster ? "Includes Tone and targets −14 LUFS with a −1 dBTP ceiling."
            : same ? "The master is already set for YouTube (−14 LUFS, −1 dBTP)." : "The same mix, with the master set for YouTube (−14 LUFS, −1 dBTP)."
        let ff = !model.ffmpegChecked ? "" : model.ffmpeg == nil
            ? " ffmpeg wasn’t found, so the report can’t predict the encodes (choose it in Components)."
            : " The report predicts loudness and peaks after AAC and Opus, through your ffmpeg."
        return what + ff
    }

    @ViewBuilder func running(_ stage: String, _ f: Double) -> some View {
        ProgressView(value: f) { Text(stage) } currentValueLabel: { Text("\(Int(f * 100)) %").monospacedDigit() }
        HStack {
            Spacer()
            Button("Stop", role: .cancel) { model.cancelExport() }.keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder func done(_ folder: URL, _ man: ExportManifest) -> some View {
        Label("Exported to “\(folder.lastPathComponent)”", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green).font(.headline)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(man.outputs, id: \.file) { o in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: icon(o.kind)).frame(width: 18).foregroundStyle(.secondary)
                    Text(o.file).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let l = o.loudness {
                        Text("\(dB(l.integratedLUFS, unit: "LUFS")), \(dB(l.truePeakDBTP, unit: "dBTP"))")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: "doc.text").frame(width: 18).foregroundStyle(.secondary)
                Text("\(man.title).\(ExportManifest.fileExtension)")
            }
        }
        .font(.callout)
        if let tone = man.masterTone {
            Text(tone.summary).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if let y = man.youtube, !y.encodes.isEmpty {
            GroupBox("On YouTube") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(y.encodes, id: \.codec) { e in
                        Text("After \(e.name.components(separatedBy: " (").first ?? e.codec): \(dB(e.integratedLUFS, unit: "LUFS")), peaks \(dB(e.truePeakDBTP, signed: true, unit: "dBTP"))")
                    }
                    Text(YouTubeReport.playbackGainDB(y.file.integratedLUFS) < -0.05 ? "YouTube will turn it down." : "YouTube plays it at full level.")
                        .foregroundStyle(.secondary)
                }
                .font(.callout).monospacedDigit()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if let n = man.youtube?.note { Label(n, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange) }
        ForEach(man.clippedStems, id: \.self) { f in
            Label("\(f) goes over 0 dBFS and is clipped in 24-bit. Export stems as 32-bit float to keep it whole.", systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange)
        }
        HStack {
            Spacer()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            Button("Done") { model.exportState = .idle; dismiss() }.keyboardShortcut(.defaultAction)
        }
    }

    func icon(_ kind: String) -> String {
        switch kind {
        case "master": return "waveform"
        case "stem": return "square.stack.3d.up"
        case "youtube": return "play.rectangle"
        default: return "doc.richtext"
        }
    }

    @ViewBuilder func failed(_ m: String) -> some View {
        Label("The export failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.headline)
        Text(m).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        HStack {
            Spacer()
            Button("Close") { model.exportState = .idle; dismiss() }
            Button("Try Again") { model.exportState = .idle }.keyboardShortcut(.defaultAction)
        }
    }
}
