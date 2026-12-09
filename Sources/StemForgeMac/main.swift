import SwiftUI
import StemForgeKit

// Stem Forge, Phase 0: the smallest native window that proves the stack —
// six stems live through the shared core, the null test, and the worker.
// The real interface arrives in Phase 4.

@MainActor
final class SpikeModel: ObservableObject {
    @Published var stemsFolder: URL?
    @Published var log: [String] = []
    @Published var busy = false
    @Published var playing = false
    @Published var report: SpikeReport?

    private var mixer: Mixer?
    private var live: LiveOutput?

    var workFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("StemForgeSpike", isDirectory: true)
    }

    func say(_ line: String) { log.append(line) }

    func makeTestStems() {
        let folder = workFolder.appendingPathComponent("stems")
        busy = true
        Task.detached {
            do {
                try TestStems.write(to: folder)
                await MainActor.run { self.stemsFolder = folder; self.say("Six test stems written to \(folder.path)"); self.busy = false }
            } catch {
                await MainActor.run { self.say("Could not write test stems: \(error)"); self.busy = false }
            }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use Stems"
        if panel.runModal() == .OK, let url = panel.url { stemsFolder = url; say("Stems: \(url.path)") }
    }

    func play() {
        guard let folder = stemsFolder else { return }
        do {
            let m = try TestStems.loadMixer(from: folder)
            let out = LiveOutput(mixer: m, bufferFrames: 256, muted: false)
            try out.start()
            mixer = m; live = out; playing = true
            say("Playing through \(out.info.device) at a \(out.info.deviceBufferFrames)-frame buffer")
        } catch {
            say("Could not play: \(error)")
        }
    }

    func stop() {
        live?.stop()
        if let m = mixer {
            let s = m.stats
            say(String(format: "Stopped. %llu callbacks, max render %.3f ms, %llu over budget", s.calls, Double(s.max_call_ns) / 1e6, s.over_budget))
        }
        live = nil; mixer = nil; playing = false
    }

    func runSpike() {
        guard let folder = stemsFolder else { return }
        stop()
        busy = true
        report = nil
        let out = workFolder.appendingPathComponent("out")
        say("Running the Phase 0 spike (20 s live, speakers muted)…")
        Task.detached {
            do {
                let r = try Spike.run(stems: folder, output: out, muted: true) { line in
                    Task { @MainActor in self.say(line) }
                }
                await MainActor.run { self.report = r; self.busy = false; self.say(r.passed ? "PASS" : "FAIL") }
            } catch {
                await MainActor.run { self.say("Spike failed: \(error)"); self.busy = false }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = SpikeModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                LabeledContent("Stems") {
                    Text(model.stemsFolder?.path ?? "None chosen").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if let r = model.report {
                    LabeledContent("Live vs offline", value: r.liveVsOffline.identicalBits ? "Bit-identical" : String(format: "%.1f dBFS", r.liveVsOffline.residualPeakDBFS))
                    LabeledContent("Live buffer", value: "\(r.live.deviceBufferFrames) frames, \(r.liveTiming.callsOverBudget) over budget, \(r.live.deviceOverloads ?? 0) overloads")
                    LabeledContent("Worker", value: r.worker?.hello ?? (r.workerError ?? "—"))
                    LabeledContent("Result", value: r.passed ? "Pass" : "Fail")
                }
            }
            .formStyle(.grouped)
            .frame(maxHeight: model.report == nil ? 90 : 230)

            ScrollViewReader { proxy in
                List(Array(model.log.enumerated()), id: \.offset) { i, line in
                    Text(line).font(.system(.callout, design: .monospaced)).textSelection(.enabled).id(i)
                }
                .onChange(of: model.log.count) { _, n in proxy.scrollTo(n - 1, anchor: .bottom) }
            }
        }
        .padding()
        .frame(minWidth: 640, minHeight: 460)
        .toolbar {
            ToolbarItemGroup {
                Button("Test Stems", systemImage: "waveform.badge.plus") { model.makeTestStems() }
                    .disabled(model.busy || model.playing)
                Button("Choose Folder…", systemImage: "folder") { model.chooseFolder() }
                    .disabled(model.busy || model.playing)
            }
            ToolbarItemGroup {
                if model.playing {
                    Button("Stop", systemImage: "stop.fill") { model.stop() }
                } else {
                    Button("Play", systemImage: "play.fill") { model.play() }
                        .disabled(model.stemsFolder == nil || model.busy)
                }
                Button("Run Spike", systemImage: "checkmark.seal") { model.runSpike() }
                    .disabled(model.stemsFolder == nil || model.busy)
            }
        }
        .navigationTitle("Stem Forge")
        .navigationSubtitle("Phase 0 spike")
    }
}

@main
struct StemForgeApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular) }
    var body: some Scene {
        WindowGroup { ContentView() }
            .windowToolbarStyle(.unified)
    }
}
