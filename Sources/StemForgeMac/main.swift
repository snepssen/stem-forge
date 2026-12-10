import SwiftUI
import StemForgeKit

// Stem Forge: bring a song in (a mix to separate, or Suno's stems), get
// cleaned-up stems plus a residual (Phase 1), see everything the analysis
// measured (Phase 2), auto-mix it for bad playback with every decision
// explained (Phase 3), and tune it by ear on the desk with a matched A/B,
// playback simulations and a codec preview (Phase 4).

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            switch model.phase {
            case .empty:
                EmptyStateView()
            case .running(let stage, let fraction):
                RunningView(stage: stage, fraction: fraction)
            case .ready:
                switch model.projectTab {
                case .stems: ProjectView()
                case .analysis: AnalysisView()
                case .mix: MixView()
                }
            case .failed(let message):
                ContentUnavailableView {
                    Label("Something went wrong", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message).textSelection(.enabled)
                } actions: {
                    Button("Start Over") { model.phase = .empty }
                }
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .dropDestination(for: URL.self) { urls, _ in model.handleDrop(urls) }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Menu {
                    Button("Song to Separate…") { model.openSong() }
                    Button("Suno Stems Folder…") { model.openStems() }
                    Divider()
                    Button("Existing Project…") { model.openProject() }
                } label: {
                    Label("Open", systemImage: "plus")
                }
                .disabled(isRunning)
            }
            if model.phase == .ready {
                ToolbarItem(placement: .principal) {
                    Picker("View", selection: $model.projectTab) {
                        Text("Stems").tag(ProjectTab.stems)
                        Text("Analysis").tag(ProjectTab.analysis)
                        Text("Mix").tag(ProjectTab.mix)
                    }
                    .pickerStyle(.segmented)
                    .help("The stems, everything the analysis measured, or the auto-mix and why")
                }
                ToolbarItemGroup {
                    Menu {
                        Picker("Target", selection: $model.profileID) {
                            ForEach(model.profiles) { p in Text(p.name).tag(p.id) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label("Auto-Mix", systemImage: "wand.and.stars")
                    } primaryAction: {
                        model.confirmAutoMix()
                    }
                    .disabled(!model.canAutoMix)
                    .help("Mix and master this song for \(model.profile.name), every decision explained (the menu picks the target)")
                    Button(model.playing ? "Stop" : "Play", systemImage: model.playing ? "stop.fill" : "play.fill") {
                        model.togglePlay()
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    Button("Export", systemImage: "square.and.arrow.up") { model.beginExport() }
                        .disabled(!model.canExport)
                        .help("Export the master (24-bit WAV), stems, a YouTube-ready file and the project file")
                    Button("Show in Finder", systemImage: "folder") { model.revealProject() }
                }
            }
            ToolbarItem {
                Button {
                    if model.updatesForSelected { model.componentsSelection = model.models.first { model.inUse($0) && $0.updateAvailable }.map(ComponentCategory.of) }
                    openWindow(id: "components")
                } label: {
                    Label("Components", systemImage: "shippingbox")
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(model.updatesForSelected ? updateGold : .clear, lineWidth: 2))
                }
                .help(model.updatesForSelected
                      ? "An update is available for a model you use"
                      : "Separation models and other components, with their licences")
                .accessibilityValue(model.updatesForSelected ? "Update available" : "")
            }
        }
        .navigationTitle(model.project?.folder.deletingPathExtension().lastPathComponent ?? "Stem Forge")
        .navigationSubtitle(subtitle)
        .sheet(item: Binding(get: { model.pendingStems.map(PendingStems.init) }, set: { model.pendingStems = $0?.url })) { p in
            StemsSheet(folder: p.url)
        }
        .sheet(isPresented: $model.showExport) { ExportSheet().environmentObject(model) }
        .alert(item: $model.alert) { a in AlertItemView.make(a) }
        .onAppear { model.refreshModels(atLaunch: true); model.openFromArguments(); model.buildFromArguments() }
        .onChange(of: model.wantComponents) { _, want in
            if want { openWindow(id: "components"); model.wantComponents = false }
        }
    }

    var isRunning: Bool { if case .running = model.phase { return true }; return false }

    var subtitle: String {
        guard let f = model.project?.file else { return "" }
        return f.mode == "separate" ? "Separated from the mix" : "From Suno stems"
    }
}

enum AlertItemView {
    static func make(_ a: AppModel.AlertItem) -> Alert {
        if let confirm = a.confirm, let action = a.action {
            return Alert(title: Text(a.title), message: Text(a.message),
                         primaryButton: a.destructive ? .destructive(Text(confirm), action: action) : .default(Text(confirm), action: action),
                         secondaryButton: .cancel())
        }
        return Alert(title: Text(a.title), message: Text(a.message))
    }
}

struct PendingStems: Identifiable { let url: URL; var id: String { url.path } }

struct EmptyStateView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ContentUnavailableView {
            Label("Bring In a Song", systemImage: "waveform")
        } description: {
            Text("Drop a stereo WAV to separate it, or a folder of Suno stems. Your files are only read; everything Stem Forge makes goes into a project folder beside them.")
        } actions: {
            HStack {
                Button("Separate a Song…") { model.openSong() }
                    .buttonStyle(.borderedProminent)
                Button("Use Suno Stems…") { model.openStems() }
            }
            Button("Open Project…") { model.openProject() }
                .buttonStyle(.link)
        }
    }
}

struct RunningView: View {
    @EnvironmentObject var model: AppModel
    let stage: String
    let fraction: Double
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: fraction)
                HStack {
                    Text("\(stage)… \(Int(fraction * 100)) %").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancel() }
                }
            }
            DecisionLog(lines: model.log)
        }
        .padding()
    }
}

struct DecisionLog: View {
    let lines: [String]
    var body: some View {
        GroupBox("Decisions") {
            ScrollViewReader { proxy in
                List(Array(lines.enumerated()), id: \.offset) { i, line in
                    Text(line).font(.callout).textSelection(.enabled).id(i)
                }
                .listStyle(.plain)
                .onChange(of: lines.count) { _, n in if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) } }
            }
        }
    }
}

struct ProjectView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let project = model.project {
            VStack(alignment: .leading, spacing: 12) {
                Table(project.file.stems) {
                    TableColumn("") { s in
                        Toggle("", isOn: Binding(get: { !model.muted.contains(s.group) }, set: { _ in model.toggleMute(s) }))
                            .labelsHidden()
                            .help(model.muted.contains(s.group) ? "Unmute \(s.label)" : "Mute \(s.label)")
                    }
                    .width(24)
                    TableColumn("Stem", value: \.label)
                    TableColumn("Level") { s in
                        Text(s.energyDBFS.map { String(format: "%.1f dBFS", $0) } ?? "—").monospacedDigit()
                    }
                    .width(90)
                    TableColumn("Made from") { s in
                        Text(s.members.isEmpty ? (s.group == "residual" ? "What no stem holds" : "—") : s.members.joined(separator: ", "))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 200)

                HStack {
                    Slider(value: Binding(get: { model.playhead }, set: { model.seek(to: $0) }))
                        .controlSize(.small)
                    Text(time(model.playhead * Double(project.file.frames) / project.file.sampleRate))
                        .monospacedDigit().foregroundStyle(.secondary)
                }

                if let n = project.file.nullTest {
                    Label {
                        Text(n.passed
                             ? "Bypassed mix nulls against the original (\(n.identicalBits ? "bit-identical" : String(format: "%.1f dBFS", n.residualPeakDBFS)))."
                             : String(format: "Bypassed mix does not null: residual peak %.1f dBFS.", n.residualPeakDBFS))
                    } icon: {
                        Image(systemName: n.passed ? "checkmark.seal.fill" : "xmark.octagon.fill")
                            .foregroundStyle(n.passed ? .green : .red)
                    }
                    .font(.callout)
                }

                DecisionLog(lines: model.log)
            }
            .padding()
        }
    }

    func time(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
}

/// Mode B: Suno's stems, with the full mix as an optional extra.
struct StemsSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    let folder: URL
    @State private var original: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Use Suno Stems").font(.headline)
            Form {
                LabeledContent("Stems", value: folder.lastPathComponent)
                LabeledContent("Original mix") {
                    HStack {
                        Text(original?.lastPathComponent ?? "None").foregroundStyle(.secondary)
                        Button(original == nil ? "Choose…" : "Change…") { original = model.chooseOriginal() ?? original }
                        if original != nil { Button("Remove") { original = nil } }
                    }
                }
            }
            .formStyle(.grouped)
            Text("Without an original, the stems together are the song and the residual is silent. Suno renders its stems apart from its master, so with the master as original the residual holds the difference between the two, often a large part of the sound.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Build Project") {
                    let input = Pipeline.Input(source: folder, original: original)
                    dismiss()
                    model.start(input)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Picker("Process on", selection: $model.device) {
                Text("Automatic").tag("auto")
                Text("GPU (Metal)").tag("mps")
                Text("CPU").tag("cpu")
            }
            LabeledContent("Projects") {
                HStack {
                    Text(model.projectsFolder.isEmpty ? "Next to the source" : model.projectsFolder)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.prompt = "Use Folder"
                        if panel.runModal() == .OK, let url = panel.url { model.projectsFolder = url.path }
                    }
                    if !model.projectsFolder.isEmpty { Button("Reset") { model.projectsFolder = "" } }
                }
            }
            LabeledContent("Models", value: AppPaths.models.path)
            Section {
                Toggle("Check for model updates at start", isOn: $model.checkUpdatesAtStart)
                TextField("Model list address", text: $model.updateURL, prompt: Text("https://…"))
                    .disabled(!model.checkUpdatesAtStart)
            } footer: {
                Text("At each start, Stem Forge fetches the published model list from this address: one request, nothing sent but the request itself. Models are only downloaded when you choose Download or Update.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }
}

@main
struct StemForgeApp: App {
    @StateObject private var model = AppModel()
    init() { NSApplication.shared.setActivationPolicy(.regular) }
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(model)
        }
        .defaultSize(width: 1320, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Separate a Song…") { model.openSong() }.keyboardShortcut("o")
                Button("Use Suno Stems…") { model.openStems() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Project…") { model.openProject() }
                Divider()
                Button("Export…") { model.beginExport() }.keyboardShortcut("e")
                    .disabled(!model.canExport)
                Divider()
                Button("Analyse Again") { model.analyze(force: true) }
                    .disabled(model.project == nil || { if case .running = model.analysisState { return true }; return false }())
                Divider()
                Button("Auto-Mix") { model.confirmAutoMix() }.keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(!model.canAutoMix)
                Button("Auto-Mix Album…") { model.autoMixAlbum() }
                    .disabled({ if case .running = model.mixState { return true }; return false }())
            }
            CommandGroup(before: .toolbar) {
                Button("Stems") { model.projectTab = .stems }.keyboardShortcut("1")
                Button("Analysis") { model.projectTab = .analysis }.keyboardShortcut("2")
                Button("Mix") { model.projectTab = .mix }.keyboardShortcut("3")
                Divider()
                Button("Listen to Processed") { model.setListen(.processed) }.keyboardShortcut("1", modifiers: [.command, .option])
                    .disabled(model.mix == nil)
                Button("Listen to Original") { model.setListen(.original) }.keyboardShortcut("2", modifiers: [.command, .option])
                    .disabled(model.mix == nil)
                Button("Listen Through the Codec") { model.setListen(.codec) }.keyboardShortcut("3", modifiers: [.command, .option])
                    .disabled(model.mix == nil)
                Button("Switch A/B") { model.toggleAB() }.keyboardShortcut("b", modifiers: [.command, .option])
                    .disabled(model.mix == nil)
                Menu("Playback Simulation") {
                    ForEach(MonitorSim.all) { s in
                        Button(s.name) { model.setSim(s.id) }
                    }
                }
                Divider()
            }
        }
        Window("Components", id: "components") {
            ComponentsView().environmentObject(model)
        }
        .defaultSize(width: 860, height: 600)
        Settings {
            SettingsView().environmentObject(model)
        }
    }
}
