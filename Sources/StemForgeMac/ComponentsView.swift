import SwiftUI
import StemForgeKit

// The component manager. Stem Forge's own code is MIT and ships no models
// and no ffmpeg: each of those has its own licence, so every one is listed
// with that licence, how open it is, and how it compares with the
// alternatives, and the user picks knowingly.

struct ComponentsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.componentsSelection) {
                Section("Step 1: Vocals") { modelRows("vocals") }
                Section("Step 2: Instruments") { modelRows("instruments") }
                Section("Tools") {
                    ComponentRow(title: "ffmpeg", badge: ffmpegBadge,
                                 status: model.ffmpeg == nil ? (model.ffmpegChecked ? "Not found" : "Looking…") : "Found",
                                 tags: ["Optional"])
                        .tag(ComponentID.ffmpeg)
                }
                Section("Included") {
                    ComponentRow(title: "Separation runtime",
                                 badge: .init(text: "Permissive", licenseClass: "permissive"),
                                 status: model.runtime.map { "Python \($0.python)" } ?? "", tags: [])
                        .tag(ComponentID.runtime)
                }
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 300)
            .safeAreaInset(edge: .bottom) {
                if let busy = model.modelsBusy {
                    HStack { ProgressView().controlSize(.small); Text(busy).font(.callout).foregroundStyle(.secondary) }
                        .padding(8)
                }
            }
        } detail: {
            switch model.componentsSelection {
            case .model(let id):
                if let m = model.models.first(where: { $0.id == id }) { ModelDetail(m: m) } else { placeholder }
            case .ffmpeg: FFmpegDetail()
            case .runtime: RuntimeDetail()
            case nil: placeholder
            }
        }
        .toolbar {
            ToolbarItemGroup {
                Menu("Import Models") {
                    Button("From UVR5") { model.importModels(from: []) }
                    Button("From Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.prompt = "Import"
                        if panel.runModal() == .OK, let url = panel.url { model.importModels(from: [url]) }
                    }
                }
                .help("Copy model files you already have, from an Ultimate Vocal Remover 5 install or a folder")
                .disabled(model.modelsBusy != nil)
            }
        }
        .navigationTitle("Components")
        .frame(minWidth: 760, minHeight: 480)
        .onAppear {
            model.componentsSeen = true
            if model.models.isEmpty { model.refreshModels() }
            if model.runtime == nil { model.refreshRuntime() }
            if !model.ffmpegChecked { model.refreshFFmpeg() }
            if model.componentsSelection == nil { model.componentsSelection = .model(model.vocalsModel) }
        }
        .alert(item: $model.componentsAlert) { a in AlertItemView.make(a) }
    }

    @ViewBuilder func modelRows(_ pass: String) -> some View {
        ForEach(model.models.filter { $0.pass == pass }) { m in
            ComponentRow(title: m.shortName, badge: .init(model: m),
                         status: model.inUse(m) ? "In use" : m.installed ? "Installed" : "Not installed",
                         tags: model.tags(m), emphasized: model.inUse(m))
                .tag(ComponentID.model(m.id))
        }
    }

    var ffmpegBadge: LicenseBadge {
        guard let f = model.ffmpeg else { return .init(text: "LGPL or GPL", licenseClass: "copyleft") }
        return .init(text: f.license.replacingOccurrences(of: "-or-later", with: "+"),
                     licenseClass: f.nonfree ? "non-commercial" : "copyleft")
    }

    var placeholder: some View {
        ContentUnavailableView("Choose a Component", systemImage: "shippingbox",
                               description: Text("Stem Forge's own code is MIT. It ships no models and no ffmpeg: each has its own licence, shown here, and nothing is downloaded unless you choose to."))
    }
}

/// A coloured licence capsule. Colour follows how restrictive the terms are;
/// the text always says what they are, so colour is never the only cue.
struct LicenseBadge: View {
    var text: String
    var licenseClass: String

    init(text: String, licenseClass: String) { self.text = text; self.licenseClass = licenseClass }

    init(model m: ModelInfo) {
        licenseClass = m.licenseClass
        switch m.licenseClass {
        case "no-licence": text = "No licence"
        case "copyleft": text = "GPL-3.0"
        case "permissive-caveat": text = "MIT, data caveat"
        case "non-commercial": text = "Non-commercial"
        default: text = m.license
        }
    }

    var color: Color {
        switch licenseClass {
        case "permissive": .green
        case "permissive-caveat": .teal
        case "no-licence": .orange
        case "copyleft": .purple
        default: .red
        }
    }

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }
}

struct ComponentRow: View {
    var title: String
    var badge: LicenseBadge
    var status: String
    var tags: [String]
    var emphasized = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title).fontWeight(emphasized ? .semibold : .regular)
                Spacer()
                Text(status).font(.caption).foregroundStyle(emphasized ? Color.accentColor : .secondary)
            }
            HStack(spacing: 6) {
                badge
                ForEach(tags, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 2)
    }
}

struct ModelDetail: View {
    @EnvironmentObject var model: AppModel
    let m: ModelInfo

    var step: String { m.pass == "vocals" ? "Step 1: Vocals" : "Step 2: Instruments" }
    var peers: [ModelInfo] { model.models.filter { $0.pass == m.pass && $0.id != m.id } }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(m.name).font(.title2.weight(.semibold))
                    Text(m.summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        LicenseBadge(model: m)
                        Text(m.openness == "open-source" ? "Open source" : "Open weights")
                            .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                        ForEach(model.tags(m), id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
                .padding(.vertical, 4)
                LabeledContent(step) {
                    if model.inUse(m) {
                        Label("In use", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                    } else if m.installed {
                        Button("Use This Model") { model.use(m) }
                    } else {
                        Button("Download \(m.sizeText)…") { model.confirmDownload(m) }
                            .disabled(model.modelsBusy != nil)
                    }
                }
                if !m.installed {
                    Text("Or use Import Models if you already have it from Ultimate Vocal Remover 5\(m.uvrNames.isEmpty ? "" : " (as “\(m.uvrNames.joined(separator: "”, “"))”)").")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            Section {
                if let speed = m.speed {
                    LabeledContent("Speed") {
                        Text(String(format: "%.2g× real time: a 4-minute song in about %@", speed, minutes(240 / speed)))
                    }
                    ForEach(m.scoredStems, id: \.self) { stem in
                        if let v = m.sdr[stem] {
                            LabeledContent(stem.capitalized) { ScoreBar(db: v) }
                        }
                    }
                    ForEach(peers) { o in
                        if let c = model.compare(m, with: o) { LabeledContent("Against \(o.shortName)", value: c) }
                    }
                } else {
                    Text(m.installed
                         ? "Not measured yet. Run scripts/bench-models.py to measure it on the same songs as the others."
                         : "Not measured: it is not installed. It is the same family as BS-RoFormer and larger, so expect it to be at least as slow.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("How It Compares")
            } footer: {
                if m.speed != nil {
                    Text("Measured on \(model.benchmarkMachine) with its GPU: \(model.benchmarkMaterial). Separation is SDR in dB against Suno's own stems; higher is better, and 0.3 dB or less is not a difference you will hear. Speed excludes loading the model.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Licence") {
                LabeledContent("Licence", value: m.license)
                if let meaning = model.licenseClasses[m.licenseClass] {
                    Text(meaning).fixedSize(horizontal: false, vertical: true)
                }
                Text(m.licenseNote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Section("Source") {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Made by")
                    Text(m.maker).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                LabeledContent("Openness") {
                    Text(m.openness == "open-source" ? "Open source" : "Open weights")
                }
                Text(m.opennessNote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                LabeledContent("Download", value: "\(m.sizeText) from \(m.hosts)")
                Text("Every file is checked against a pinned SHA-256 checksum, whether downloaded or imported.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Components")
        .navigationSubtitle(m.shortName)
    }

    func minutes(_ s: Double) -> String {
        s < 90 ? "\(Int(s.rounded())) s" : "\(Int((s / 60).rounded())) min"
    }
}

/// SDR as a number with a bar, 0–20 dB.
struct ScoreBar: View {
    let db: Double
    var body: some View {
        HStack {
            ProgressView(value: min(max(db, 0), 20), total: 20)
                .frame(width: 120)
                .accessibilityHidden(true)
            Text(String(format: "%.1f dB", db)).monospacedDigit().frame(width: 60, alignment: .trailing)
        }
    }
}

struct FFmpegDetail: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("ffmpeg").font(.title2.weight(.semibold))
                    Text("Reads and writes compressed audio. Optional, and never shipped with Stem Forge.")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Text("Not used yet. From the export phase on, Stem Forge will use it to write MP3 and AAC and to let you hear how a streaming encode changes the master. Separating and mixing WAVs never needs it.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("This Mac") {
                if let f = model.ffmpeg {
                    LabeledContent("Program") { Text(f.path).textSelection(.enabled) }
                    LabeledContent("Version", value: f.version)
                    LabeledContent("Licence of this copy") { LicenseBadge(text: f.license, licenseClass: f.nonfree ? "non-commercial" : "copyleft") }
                    Text(f.licenseNote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(model.ffmpegChecked ? "No ffmpeg found. Install it yourself if you want it later, for example with Homebrew (brew install ffmpeg). Stem Forge never downloads it." : "Looking…")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Choose…") { model.chooseFFmpeg() }
                    if !model.ffmpegPath.isEmpty { Button("Use the One Found Automatically") { model.resetFFmpeg() } }
                }
            }
            Section("Licence") {
                Text("ffmpeg's licence depends on how it was built: LGPL by default, GPL when built with GPL parts, and not redistributable when built with non-free parts. Stem Forge reads the build of your copy and shows it above. Because it only runs your copy as a separate program, Stem Forge itself stays MIT either way.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Components")
        .navigationSubtitle("ffmpeg")
    }
}

struct RuntimeDetail: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Separation Runtime").font(.title2.weight(.semibold))
                    Text("Python and PyTorch, which run the models in a separate worker process. Included with Stem Forge, so there is nothing to choose.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
                if let r = model.runtime {
                    Label(r.allPermissive
                          ? "Every package has a permissive licence, so including them keeps Stem Forge MIT."
                          : "Some packages do not declare a permissive licence; see below.",
                          systemImage: r.allPermissive ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(r.allPermissive ? .green : .orange)
                    LabeledContent("Python", value: "\(r.python) (PSF-2.0)")
                    LabeledContent("Interpreter") { Text(r.interpreter).textSelection(.enabled).lineLimit(2).truncationMode(.middle) }
                } else {
                    Text("Asking the worker…").foregroundStyle(.secondary)
                }
            }
            if let r = model.runtime {
                Section("Packages, with the licence each declares") {
                    ForEach(r.packages) { p in
                        LabeledContent {
                            Text(p.license).foregroundStyle(p.permissive ? Color.secondary : Color.orange)
                                .multilineTextAlignment(.trailing).font(.callout)
                        } label: {
                            Text("\(p.name) \(p.version)")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Components")
        .navigationSubtitle("Separation Runtime")
    }
}
