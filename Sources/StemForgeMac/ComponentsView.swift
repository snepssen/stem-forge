import SwiftUI
import StemForgeKit

// The component manager. Stem Forge's own code is MIT and ships no models
// and no ffmpeg: each of those has its own licence. The sidebar holds four
// coloured cards (Vocals, Instrumentals, Tools, Runtime); each opens a page
// that compares what is available, with its licence and openness, and the
// actions: Activate, Download, Update, Delete.

extension ComponentCategory {
    var title: String {
        switch self {
        case .vocals: "Vocals"
        case .instrumentals: "Instrumentals"
        case .tools: "Tools"
        case .runtime: "Runtime"
        }
    }
    var symbol: String {
        switch self {
        case .vocals: "music.mic"
        case .instrumentals: "guitars"
        case .tools: "wrench.and.screwdriver"
        case .runtime: "cpu"
        }
    }
    var color: Color {
        switch self {
        case .vocals: .blue
        case .instrumentals: .orange
        case .tools: .purple
        case .runtime: .green
        }
    }
    var blurb: String {
        switch self {
        case .vocals: "Step 1 of separation: takes the vocals out of the mix. The rest becomes the instrumental."
        case .instrumentals: "Step 2 of separation: splits the instrumental into drums, bass and the other instruments."
        case .tools: "Programs you may already have that Stem Forge can use. Never shipped with it."
        case .runtime: "What runs the models. Included with Stem Forge."
        }
    }
}

/// The colour used for "an update is waiting".
let updateGold = Color(red: 0.86, green: 0.65, blue: 0.13)

struct ComponentsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            // A plain stack, not a ScrollView: four cards always fit, and a
            // ScrollView in the sidebar drew its content a toolbar-height
            // lower than where clicks landed (macOS 26).
            VStack(spacing: 8) {
                ForEach(ComponentCategory.allCases, id: \.self) { c in
                    CategoryCard(category: c, subtitle: subtitle(c), updates: model.hasUpdates(c),
                                 selected: model.componentsSelection == c) {
                        model.componentsSelection = c
                    }
                }
                Spacer(minLength: 8)
                Divider()
                UpdateStatusView()
            }
            .padding(10)
            .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            switch model.componentsSelection ?? .vocals {
            case .vocals: ModelsPage(category: .vocals)
            case .instrumentals: ModelsPage(category: .instrumentals)
            case .tools: FFmpegDetail()
            case .runtime: RuntimeDetail()
            }
        }
        .toolbar {
            ToolbarItemGroup {
                if let busy = model.modelsBusy {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text(busy).font(.callout).foregroundStyle(.secondary) }
                }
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
        .frame(minWidth: 820, minHeight: 540)
        .onAppear {
            model.componentsSeen = true
            if model.models.isEmpty { model.refreshModels() }
            if model.runtime == nil { model.refreshRuntime() }
            if !model.ffmpegChecked { model.refreshFFmpeg() }
            if model.componentsSelection == nil { model.componentsSelection = .vocals }
        }
        .alert(item: $model.componentsAlert) { a in AlertItemView.make(a) }
    }

    func subtitle(_ c: ComponentCategory) -> String {
        switch c {
        case .vocals, .instrumentals:
            let list = model.models.filter { ComponentCategory.of($0) == c }
            let active = list.first { model.inUse($0) }
            let installed = list.filter(\.installed).count
            return "\(active?.shortName ?? "None chosen")\n\(installed) of \(list.count) installed"
        case .tools:
            guard let f = model.ffmpeg else { return model.ffmpegChecked ? "ffmpeg not found" : "Looking…" }
            return "ffmpeg \(f.version)\n\(f.license.replacingOccurrences(of: "-or-later", with: "+")), optional"
        case .runtime:
            guard let r = model.runtime else { return "Asking the worker…" }
            return "Python \(r.python)\n\(r.allPermissive ? "All permissive" : "Check licences")"
        }
    }
}

/// One coloured card in the sidebar.
struct CategoryCard: View {
    let category: ComponentCategory
    let subtitle: String
    let updates: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: category.symbol)
                    .font(.title3)
                    .foregroundStyle(category.color)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(category.title).font(.headline)
                        Spacer()
                        if updates {
                            Text("Update").font(.caption2.weight(.semibold)).foregroundStyle(updateGold)
                        }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(category.color.opacity(selected ? 0.22 : 0.10), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(selected ? category.color : (updates ? updateGold : .clear), lineWidth: selected ? 2 : 1.5))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(category.title): \(subtitle.replacingOccurrences(of: "\n", with: ", "))\(updates ? ", update available" : "")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The last update check, at the foot of the sidebar.
struct UpdateStatusView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(4)
            if model.updateState != .checking && !model.updateURL.isEmpty {
                Button("Check Now") { model.checkUpdates(manual: true) }.controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var text: String {
        let waiting = model.models.filter(\.updateAvailable).count
        let pending = waiting == 0 ? "" : " \(waiting) update\(waiting == 1 ? "" : "s") waiting."
        return status + pending
    }

    var status: String {
        switch model.updateState {
        case .idle: return "Model updates not checked yet."
        case .off: return "Checking for model updates at start is off (Settings)."
        case .noAddress: return "No address for model updates is set yet (Settings)."
        case .checking: return "Checking for model updates…"
        case .upToDate(let d): return "Model list up to date (checked \(d.formatted(date: .omitted, time: .shortened)))."
        case .found(let d, let new, let updated):
            var parts: [String] = []
            if !updated.isEmpty { parts.append("\(updated.count) update\(updated.count == 1 ? "" : "s")") }
            if !new.isEmpty { parts.append("\(new.count) new model\(new.count == 1 ? "" : "s")") }
            return "\(parts.joined(separator: " and ")) found at \(d.formatted(date: .omitted, time: .shortened))."
        case .failed(let e): return "Update check failed: \(e)"
        }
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

/// Vocals or Instrumentals: a chart comparing every model of the step, then
/// one card per model with its details and actions.
struct ModelsPage: View {
    @EnvironmentObject var model: AppModel
    let category: ComponentCategory

    var list: [ModelInfo] { model.models.filter { ComponentCategory.of($0) == category } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: category.symbol).font(.title).foregroundStyle(category.color)
                    VStack(alignment: .leading) {
                        Text(category.title).font(.title2.weight(.semibold))
                        Text(category.blurb).foregroundStyle(.secondary)
                    }
                }
                ComparisonChart(models: list, category: category)
                ForEach(list) { m in ModelCard(m: m) }
                if !model.benchmarkMachine.isEmpty {
                    Text("Measured on \(model.benchmarkMachine) with its GPU: \(model.benchmarkMaterial). Quality is the signal-to-distortion ratio (SDR) against Suno's own stems: higher is better, and 0.3 dB or less is not a difference you will hear. Speed is seconds of audio per second of work, without loading the model: higher is faster.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)
            .frame(maxWidth: 760, alignment: .leading)
        }
        .navigationSubtitle(category.title)
    }
}

struct ComparisonChart: View {
    @EnvironmentObject var model: AppModel
    let models: [ModelInfo]
    let category: ComponentCategory

    var body: some View {
        if !models.isEmpty {
            let quality = category == .vocals ? "Vocal quality" : "Instrumental quality"
            let maxQuality = max(1, models.compactMap(\.mainScore).max() ?? 1)
            let maxSpeed = max(0.01, models.compactMap(\.speed).max() ?? 1)
            GroupBox {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow(alignment: .top) {
                        Text("Model").font(.headline)
                        heading(quality, unit: "dB, higher is better")
                        heading("Speed", unit: "× real time")
                    }
                    ForEach(models) { item in
                        let active = model.inUse(item)
                        GridRow(alignment: .top) {
                            Text(item.shortName)
                                .font(.callout.weight(active ? .semibold : .regular))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
                            metric(item.mainScore, maximum: maxQuality, format: "%.1f dB",
                                   label: quality, active: active)
                            metric(item.speed, maximum: maxSpeed, format: "%.2g×",
                                   label: "Speed", active: active)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(6)
            }
        }
    }

    private func heading(_ title: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metric(_ value: Double?, maximum: Double, format: String, label: String, active: Bool) -> some View {
        let text = value.map { String(format: format, $0) } ?? "Not measured"
        return VStack(alignment: .leading, spacing: 5) {
            Text(text)
                .font(.callout.monospacedDigit())
                .foregroundStyle(value == nil ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
            if let value {
                GeometryReader { geometry in
                    Capsule()
                        .fill(active ? category.color : Color.secondary.opacity(0.45))
                        .frame(width: geometry.size.width * min(1, max(0, value / maximum)), height: 7)
                }
                .frame(height: 7)
                .accessibilityHidden(true)
            }
        }
        .frame(minWidth: 80, maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("\(label), \(text)")
    }
}

/// One model: what it is, how it scores, its terms, and what you can do.
struct ModelCard: View {
    @EnvironmentObject var model: AppModel
    let m: ModelInfo
    @State private var expanded = false

    var peers: [ModelInfo] { model.models.filter { $0.pass == m.pass && $0.id != m.id } }
    var active: Bool { model.inUse(m) }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(m.name).font(.headline)
                    Spacer()
                    status
                }
                HStack(spacing: 6) {
                    LicenseBadge(model: m)
                    Text(m.openness == "open-source" ? "Open source" : "Open weights")
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(model.tags(m).filter { $0 != "Not measured" }, id: \.self) {
                        Text($0).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Text(m.summary).fixedSize(horizontal: false, vertical: true)
                scores
                DisclosureGroup("Details", isExpanded: $expanded) { details.padding(.top, 4) }
                actions
            }
            .padding(6)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(m.updateAvailable ? updateGold : .clear, lineWidth: 1.5))
    }

    @ViewBuilder var status: some View {
        if active {
            Label("Active", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accentColor).font(.callout)
        } else if m.installed {
            Text("Installed").foregroundStyle(.secondary).font(.callout)
        } else {
            Text("Not installed").foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder var scores: some View {
        if let speed = m.speed {
            VStack(alignment: .leading, spacing: 2) {
                Text(m.scoredStems.compactMap { s in m.sdr[s].map { String(format: "%@ %.1f dB", s.capitalized, $0) } }
                    .joined(separator: " · "))
                    .monospacedDigit()
                Text("Quality in dB: higher is better.").font(.caption).foregroundStyle(.secondary)
                Text(String(format: "Speed %.2g× real time: a 4-minute song in about %@.", speed, minutes(240 / speed)))
            }
            .font(.callout)
        } else {
            Text(m.installed ? "Not measured yet." : "Not measured: it is not installed.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(peers) { o in
                if let c = model.compare(m, with: o) {
                    Text("Against \(o.shortName): \(c).").font(.callout)
                }
            }
            Divider()
            Text("Licence: \(m.license)").font(.callout.weight(.medium))
            if let meaning = model.licenseClasses[m.licenseClass] { Text(meaning).font(.callout) }
            Text(m.licenseNote).font(.callout).foregroundStyle(.secondary)
            Divider()
            Text("\(m.openness == "open-source" ? "Open source" : "Open weights"). \(m.opennessNote)").font(.callout)
            Text("Made by: \(m.maker)").font(.callout).foregroundStyle(.secondary)
            Text("Download: \(m.sizeText) from \(m.hosts), every file checked against a pinned SHA-256 checksum.\(m.uvrNames.isEmpty ? "" : " In Ultimate Vocal Remover 5 as “\(m.uvrNames.joined(separator: "”, “"))”.")")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var actions: some View {
        HStack {
            Spacer()
            if m.installed {
                Button("Delete…", role: .destructive) { model.confirmDelete(m) }
                    .disabled(active)
                    .help(active ? "Activate another model first" : "Move its files to the Trash")
            }
            if m.updateAvailable {
                Button("Update \(m.updateSizeText)…") { model.confirmDownload(m) }
                    .buttonStyle(.borderedProminent)
                    .tint(updateGold)
                    .disabled(model.modelsBusy != nil)
            }
            if !m.installed {
                Button("Download \(m.sizeText)…") { model.confirmDownload(m) }
                    .disabled(model.modelsBusy != nil)
            }
            Button(active ? "Active" : "Activate") { model.use(m) }
                .buttonStyle(.borderedProminent)
                .disabled(active || !m.installed)
                .help(m.installed ? "Use this model for \(m.pass == "vocals" ? "step 1" : "step 2")" : "Download or import it first")
        }
    }

    func minutes(_ s: Double) -> String {
        s < 90 ? "\(Int(s.rounded())) s" : "\(Int((s / 60).rounded())) min"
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
        .navigationSubtitle("Tools")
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
        .navigationSubtitle("Runtime")
    }
}
