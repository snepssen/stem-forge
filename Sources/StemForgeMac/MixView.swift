import SwiftUI
import StemForgeKit

// Phase 4: the tuning desk. Transport and a loudness-matched A/B on top,
// the song's waveform with its sections, the mixer (fader, mute, solo, a
// meter per stem), the decision log (a click shows the control a line
// changed), and the inspector for the selected stem or the master.

struct MixView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Group {
            if model.mix != nil {
                DeskView()
            } else if case .running(let stage, let fraction) = model.mixState {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: fraction)
                    Text(stage).font(.callout).foregroundStyle(.secondary)
                }
                .padding(40)
                .frame(maxWidth: 600)
            } else {
                NoMixView()
            }
        }
        .onAppear { model.undoManager = undoManager }
        .onChange(of: undoManager) { _, u in model.undoManager = u }
    }
}

struct NoMixView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ContentUnavailableView {
            Label("No Mix Yet", systemImage: "wand.and.stars")
        } description: {
            VStack(spacing: 10) {
                Text("Auto-Mix reads this song's analysis and decides, stem by stem, what helps it on phones, laptops, car speakers and YouTube, and explains every decision. Then tune anything here. Or start from the stems as they are and mix by hand.")
                Picker("Target", selection: $model.profileID) {
                    ForEach(model.profiles) { p in
                        Text("\(p.name)  (\(dB(p.integratedLUFS, unit: "LUFS")), \(dB(p.truePeakDBTP, unit: "dBTP")))").tag(p.id)
                    }
                }
                .frame(maxWidth: 340)
                if case .failed(let message) = model.mixState {
                    Text(message).foregroundStyle(.red).textSelection(.enabled)
                }
                if model.analysisState != .ready {
                    Text("The analysis is still running; both need it.").font(.callout).foregroundStyle(.secondary)
                }
            }
        } actions: {
            HStack {
                Button("Auto-Mix") { model.autoMix() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canAutoMix)
                Button("Mix by Hand") { model.startByHand() }
                    .disabled(!model.canAutoMix)
            }
        }
    }
}

struct DeskView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            if case .running(let stage, let fraction) = model.mixState {
                HStack {
                    ProgressView(value: fraction).frame(maxWidth: 240)
                    Text(stage).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal).padding(.top, 6)
            }
            TransportBar()
            WaveformView()
                .frame(height: 72)
                .padding(.horizontal)
                .padding(.bottom, 8)
            Divider()
            HSplitView {
                VSplitView {
                    MixerList()
                        .frame(minHeight: 200, idealHeight: 290)
                    DecisionPanel()
                        .frame(minHeight: 120)
                }
                .frame(minWidth: 430)
                InspectorView()
                    .frame(minWidth: 400, idealWidth: 470, maxWidth: 640)
            }
        }
    }
}

// MARK: Transport and A/B

struct TransportBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Button {
                    model.togglePlay()
                } label: {
                    Image(systemName: model.playing ? "stop.fill" : "play.fill").font(.title2).frame(width: 26)
                }
                .buttonStyle(.borderless)
                .help(model.playing ? "Stop (Space)" : "Play (Space)")
                Text("\(timeText(model.playhead * duration)) / \(timeText(duration))")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 92, alignment: .leading)

                Picker("Listen to", selection: Binding(get: { model.listen }, set: { model.setListen($0) })) {
                    Text("Processed").tag(ListenSource.processed)
                    Text("Original").tag(ListenSource.original)
                    Text("Codec").tag(ListenSource.codec)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 270)
                .help("A/B at matched loudness: the mix, the stems as they came, or the mix after a lossy encode (⌥⌘1, ⌥⌘2, ⌥⌘3; ⌥⌘B switches)")

                Menu {
                    Picker("Codec", selection: Binding(get: { model.codecID }, set: { model.setCodec($0) })) {
                        ForEach(CodecPreview.codecs, id: \.id) { c in Text(c.name).tag(c.id) }
                    }
                    .pickerStyle(.inline)
                    if model.codecReady {
                        Divider()
                        Button("Encode Again") { model.prepareCodec() }
                    }
                } label: {
                    Text(CodecPreview.codecs.first { $0.id == model.codecID }?.name ?? model.codecID)
                }
                .fixedSize()
                .help("The codec the Codec side plays: the processed master encoded and decoded with your ffmpeg")
                codecStatus

                Spacer()

                Menu {
                    Picker("Playback", selection: Binding(get: { model.simID }, set: { model.setSim($0) })) {
                        ForEach(MonitorSim.all) { s in Label(s.name, systemImage: s.symbol).tag(s.id) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(MonitorSim.named(model.simID).name, systemImage: MonitorSim.named(model.simID).symbol)
                }
                .fixedSize()
                .help("Playback simulation, for listening only (never exported): \(MonitorSim.named(model.simID).about)")
            }
            HStack(spacing: 6) {
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if model.measuring {
                    ProgressView().controlSize(.mini)
                    Text("Measuring…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    @ViewBuilder var codecStatus: some View {
        switch model.codec {
        case .preparing(let name):
            HStack(spacing: 4) { ProgressView().controlSize(.small); Text("Encoding \(name)…").font(.caption).foregroundStyle(.secondary) }
        case .failed(let m):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).help(m)
        case .ready(_, _, _, let tp, let kbps):
            if model.codecStale {
                Button("Encode Again") { model.prepareCodec() }
                    .controlSize(.small)
                    .help("The codec version is from before your last change")
            } else {
                Text([kbps.map { "\(Int($0.rounded())) kbit/s" }, tp.map { "peaks \(dB($0, unit: "dBTP"))" }].compactMap { $0 }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .none:
            EmptyView()
        }
    }

    var duration: Double { Double(model.project?.file.frames ?? 0) / (model.project?.file.sampleRate ?? 48000) }

    var caption: String {
        let g = model.matchGainDB
        let target = model.mix.map { dB($0.after.integratedLUFS, unit: "LUFS") } ?? ""
        switch model.listen {
        case .original:
            return g.original < 0 ? "Original: the stems summed as they came, \(dB(-g.original)) quieter here to match the mix." : "Original: the stems summed as they came, at their own level."
        case .codec where model.codecReady:
            return "Codec: the processed master after \(CodecPreview.codecs.first { $0.id == model.codecID }?.name ?? "the codec") and back, matched like Processed."
        default:
            return g.processed < 0
                ? "Matched loudness: the mix plays \(dB(-g.processed)) quieter here, so it can't win by being louder. The file is at the full \(target)."
                : "Processed: the mix as it will be exported\(target.isEmpty ? "" : ", \(target)")."
        }
    }
}

// MARK: Waveform

struct WaveformView: View {
    @EnvironmentObject var model: AppModel
    @State private var dragAt: Double?

    var body: some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let w = size.width, h = size.height
                let dur = duration
                if let a = model.analysis, dur > 0 {
                    for (i, s) in a.sections.enumerated() {
                        let x0 = s.start / dur * w, x1 = s.end / dur * w
                        let rect = CGRect(x: x0, y: 0, width: max(1, x1 - x0), height: h)
                        let tint: Color = s.kind == "full" ? .accentColor : .secondary
                        ctx.fill(Path(rect), with: .color(tint.opacity(i % 2 == 0 ? 0.12 : 0.06)))
                        ctx.stroke(Path { p in p.move(to: .init(x: x0, y: 0)); p.addLine(to: .init(x: x0, y: h)) },
                                   with: .color(.secondary.opacity(0.35)), lineWidth: 0.5)
                        if x1 - x0 > 40 {
                            ctx.draw(Text(s.title).font(.system(size: 9, weight: .medium)).foregroundColor(.secondary),
                                     at: .init(x: x0 + 3, y: 2), anchor: .topLeading)
                        }
                    }
                }
                let o = model.overview
                if !o.isEmpty {
                    var path = Path()
                    let mid = h / 2 + 5
                    for x in stride(from: 0.0, to: w, by: 1) {
                        let i = min(o.count - 1, Int(x / w * Double(o.count)))
                        let v = Double(min(1, o[i])).squareRoot() * (h / 2 - 7)
                        path.move(to: .init(x: x, y: mid - v))
                        path.addLine(to: .init(x: x, y: mid + v))
                    }
                    ctx.stroke(path, with: .color(.primary.opacity(0.45)), lineWidth: 1)
                }
                let ph = (dragAt ?? model.playhead) * w
                ctx.fill(Path(CGRect(x: ph - 0.75, y: 0, width: 1.5, height: h)), with: .color(.accentColor))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in dragAt = min(1, max(0, v.location.x / geo.size.width)) }
                .onEnded { v in
                    model.seek(to: min(1, max(0, v.location.x / geo.size.width)))
                    dragAt = nil
                })
            .help("Click or drag to move the playhead. The shaded parts are the sections the analysis found.")
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.4)))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    var duration: Double { Double(model.project?.file.frames ?? 0) / (model.project?.file.sampleRate ?? 48000) }
}

// MARK: Mixer

struct MixerList: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        List(selection: $model.deskSelection) {
            Section("Mixer") {
                ForEach(model.project?.file.stems ?? [], id: \.group) { s in
                    StripRow(group: s.group, label: s.label).tag(Optional(s.group))
                }
                MasterRow().tag(Optional("master"))
            }
        }
        .listStyle(.inset)
    }
}

struct StripRow: View {
    @EnvironmentObject var model: AppModel
    let group: String
    let label: String

    var body: some View {
        let st = model.stem(group)
        HStack(spacing: 8) {
            Circle().fill(stemColor[group] ?? .secondary).frame(width: 8, height: 8)
            Text(label).lineLimit(1).frame(width: 104, alignment: .leading)
            Toggle("M", isOn: Binding(get: { model.muted.contains(group) }, set: { _ in model.toggleMute(group: group) }))
                .toggleStyle(.button).controlSize(.small)
                .help("Mute \(label) (for listening; not saved)")
            Toggle("S", isOn: Binding(get: { model.soloed.contains(group) }, set: { _ in model.toggleSolo(group) }))
                .toggleStyle(.button).controlSize(.small)
                .help("Solo \(label) (for listening; not saved)")
            Slider(value: model.bindStem(group, "fader", get: { $0.gainDB }, set: { $0.gainDB = $1 }), in: -24...12)
                .controlSize(.small)
                .frame(minWidth: 90)
                .help("Fader")
                .contextMenu { Button("Reset to 0 dB") { model.editStem(group, "fader") { $0.gainDB = 0 } } }
            Text(dB(st.gainDB, signed: true)).monospacedDigit().font(.caption).frame(width: 52, alignment: .trailing)
            Slider(value: model.bindStem(group, "fader", get: { $0.pan }, set: { $0.pan = $1 }), in: -1...1)
                .controlSize(.mini)
                .frame(width: 56)
                .help("Pan: \(panText(st.pan))")
                .contextMenu { Button("Centre") { model.editStem(group, "fader") { $0.pan = 0 } } }
            LevelBar(db: model.meterReading.stemPeaks[group] ?? -96)
                .frame(width: 70, height: 6)
                .help("Peak after the fader")
        }
        .padding(.vertical, 2)
    }
}

func panText(_ p: Double) -> String {
    abs(p) < 0.005 ? "centre" : "\(Int((abs(p) * 100).rounded())) % \(p < 0 ? "left" : "right")"
}

struct MasterRow: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let r = model.meterReading
        HStack(spacing: 8) {
            Image(systemName: "slider.vertical.3").frame(width: 8)
                .accessibilityHidden(true)
            Text("Master").bold().frame(width: 104, alignment: .leading)
            Text("Drive \(dB(model.mix?.settings.master.driveDB, signed: true))").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text("\(dB(r.shortTerm, unit: "LUFS")) short-term").font(.caption).monospacedDigit()
            Text("limiter −\(String(format: "%.1f", r.limiterGR)) dB").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .overlay(alignment: .top) { Divider().offset(y: -3) }
        .contentShape(Rectangle())
        .onTapGesture { model.deskSelection = "master" }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.deskSelection = "master" }
        .help("The master: loudness target, meters, EQ, glue and limiter")
    }
}

/// A peak meter: −48 to 0 dBFS, green, then yellow above −12, red above −3.
struct LevelBar: View {
    var db: Double
    var floor = -48.0
    var body: some View {
        GeometryReader { g in
            let f = max(0, min(1, (db - floor) / -floor))
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(db > -3 ? Color.red : db > -12 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * f)
            }
        }
    }
}

// MARK: The decision log

struct DecisionPanel: View {
    @EnvironmentObject var model: AppModel
    static let order = ["bass", "drums", "vocals", "backing_vocals", "melodic", "residual", "master"]

    var body: some View {
        if let plan = model.mix {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Why").font(.headline)
                        Spacer()
                        Text(plan.decisions.isEmpty ? "Mixed by hand" : "Click a line to see its control")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.mixIsStale {
                        Label("The analysis has changed since this mix was made. Auto-Mix again to bring it up to date.",
                              systemImage: "exclamationmark.circle")
                            .font(.callout).foregroundStyle(.orange)
                    }
                    ForEach(Self.order.filter { t in plan.decisions.contains { $0.target == t } }, id: \.self) { target in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(target == "master" ? "Master" : Analysis.groupLabel[target] ?? target)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(target == "master" ? Color.primary : stemColor[target] ?? .primary)
                            ForEach(plan.decisions.filter { $0.target == target }) { d in
                                DecisionLine(decision: d)
                            }
                        }
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct DecisionLine: View {
    @EnvironmentObject var model: AppModel
    let decision: MixDecision
    @State private var hover = false

    var body: some View {
        let edited = model.isEdited(decision)
        let linked = decision.control != "none"
        Button {
            model.reveal(decision)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(decision.target == "master" ? Color.secondary : stemColor[decision.target] ?? .secondary)
                    .frame(width: 6, height: 6)
                Text(decision.text)
                    .foregroundStyle(edited ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                if edited {
                    Image(systemName: "pencil").foregroundStyle(.secondary)
                        .help("You have changed this control since")
                }
            }
            .padding(.vertical, 2).padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill(hover && linked ? Color.accentColor.opacity(0.12) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!linked)
        .onHover { hover = $0 }
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(decision.text, forType: .string)
            }
        }
    }
}
