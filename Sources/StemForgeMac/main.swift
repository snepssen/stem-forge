import SwiftUI
import StemForgeKit

// Stem Forge, Phase 1: bring a song in (a mix to separate, or Suno's stems),
// get cleaned-up stems plus a residual, see every decision, and listen to the
// bypassed mix, which nulls against the original. Mixing arrives in Phase 3.

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .empty:
                EmptyStateView()
            case .running(let stage, let fraction):
                RunningView(stage: stage, fraction: fraction)
            case .ready:
                ProjectView()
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
                ToolbarItemGroup {
                    Button(model.playing ? "Stop" : "Play", systemImage: model.playing ? "stop.fill" : "play.fill") {
                        model.togglePlay()
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    Button("Show in Finder", systemImage: "folder") { model.revealProject() }
                }
            }
            ToolbarItem {
                Button("Models", systemImage: "cpu") { model.showModels = true }
            }
        }
        .navigationTitle(model.project?.folder.deletingPathExtension().lastPathComponent ?? "Stem Forge")
        .navigationSubtitle(subtitle)
        .sheet(isPresented: $model.showModels) { ModelsView() }
        .sheet(item: Binding(get: { model.pendingStems.map(PendingStems.init) }, set: { model.pendingStems = $0?.url })) { p in
            StemsSheet(folder: p.url)
        }
        .alert(item: $model.alert) { a in AlertItemView.make(a) }
        .onAppear { model.refreshModels(); model.openFromArguments(); model.buildFromArguments() }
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
                         primaryButton: .default(Text(confirm), action: action), secondaryButton: .cancel())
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

struct ModelsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Separation Models").font(.headline)
            List {
                ForEach(["vocals", "instruments"], id: \.self) { pass in
                    Section(pass == "vocals" ? "Pass 1: vocals and instrumental" : "Pass 2: instruments") {
                        ForEach(model.models.filter { $0.pass == pass }) { m in
                            ModelRow(m: m)
                        }
                    }
                }
            }
            .frame(minHeight: 340)
            if let busy = model.modelsBusy {
                HStack { ProgressView().controlSize(.small); Text(busy).foregroundStyle(.secondary) }
            }
            HStack {
                Button("Import from UVR5") { model.importModels(from: []) }
                Button("Import from Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.prompt = "Import"
                    if panel.runModal() == .OK, let url = panel.url { model.importModels(from: [url]) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .disabled(model.modelsBusy != nil)
        }
        .padding(20)
        .frame(width: 640)
        .onAppear { model.refreshModels() }
        .alert(item: $model.modelsAlert) { a in AlertItemView.make(a) }
    }
}

struct ModelRow: View {
    @EnvironmentObject var model: AppModel
    let m: ModelInfo

    var selected: Bool { m.pass == "vocals" ? model.vocalsModel == m.id : model.instrumentsModel == m.id }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(m.installed ? Color.accentColor : .secondary)
                .onTapGesture { select() }
                .help(m.installed ? "Use this model" : "Install it first")
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(m.name)
                    if m.isDefault { Text("Default").font(.caption).foregroundStyle(.secondary) }
                }
                HStack(spacing: 4) {
                    if m.licenseFlagged { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow) }
                    Text("Licence: \(m.license)").font(.caption).foregroundStyle(.secondary)
                }
                .help(m.licenseNote)
            }
            Spacer()
            if m.installed {
                Label("Installed", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                Button("Download \(m.sizeText)…") { model.confirmDownload(m) }
                    .disabled(model.modelsBusy != nil)
            }
        }
        .padding(.vertical, 2)
    }

    func select() {
        guard m.installed else { return }
        if m.pass == "vocals" { model.vocalsModel = m.id } else { model.instrumentsModel = m.id }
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
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Separate a Song…") { model.openSong() }.keyboardShortcut("o")
                Button("Use Suno Stems…") { model.openStems() }.keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Open Project…") { model.openProject() }
            }
        }
        Settings {
            SettingsView().environmentObject(model)
        }
    }
}
