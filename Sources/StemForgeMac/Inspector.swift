import SwiftUI
import StemForgeKit

// Phase 4: the inspector. One stem's chain (level, EQ with its live spectrum
// over the original's, sidechain and dynamic EQ, saturation, transients,
// compressor) or the master's (target, meters, EQ, glue, drive and limiter).
// Each section can be shown from the decision log; it flashes when it is.

extension AppModel {
    func bindStem(_ g: String, _ section: String, get: @escaping (MixSettings.StemSettings) -> Double,
                  set: @escaping (inout MixSettings.StemSettings, Double) -> Void) -> Binding<Double> {
        Binding(get: { get(self.stem(g)) }, set: { v in self.editStem(g, section) { set(&$0, v) } })
    }

    func bindMaster(_ section: String, get: @escaping (MixSettings.MasterSettings) -> Double,
                    set: @escaping (inout MixSettings.MasterSettings, Double) -> Void) -> Binding<Double> {
        Binding(get: { get(self.mix?.settings.master ?? .init()) }, set: { v in self.editMaster(section) { set(&$0, v) } })
    }
}

struct InspectorView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if WholeMixTone.available { WholeMixToneView() }
                    if let s = model.deskSelection, s != "master", model.groups.contains(s) {
                        StemInspector(group: s)
                    } else {
                        MasterInspector()
                    }
                }
                .padding()
            }
            .onChange(of: model.reveal) { _, r in
                guard let r else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    withAnimation { proxy.scrollTo("\(r.target).\(r.section)", anchor: .top) }
                }
            }
        }
    }
}

private struct WholeMixToneView: View {
    @EnvironmentObject var model: AppModel
    @State private var expanded = false
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Menu {
                            ForEach(model.toneDesk.presets) { preset in
                                Button(preset.name) { model.selectTone(preset) }
                            }
                            Divider()
                            Button("Save Tone Preset…") { name = ""; naming = true }
                        } label: {
                            Text(model.toneDesk.selection)
                        }
                        .accessibilityLabel("Tone Preset")
                        .disabled(model.toneComparison != nil)
                        Spacer()
                        Button { model.suggestTone(another: model.toneComparison != nil) } label: {
                            Label(model.toneComparison == nil ? "Compare Tone" : "Try Another", systemImage: "wand.and.stars")
                        }
                        .disabled(model.toneComparison?.remaining.isEmpty == true)
                        .help("Compare a creative suggestion at the same loudness before keeping it.")
                    }
                    if let comparison = model.toneComparison {
                        comparisonControls(comparison)
                    } else if let status = model.toneComparisonStatus {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(WholeMixTone.Axis.allCases) { axis in
                        control(axis.label, value: Binding(
                            get: { (model.toneComparison?.option.tone ?? model.tone)[axis] },
                            set: { value in model.editTone { $0[axis] = value } }
                        ), range: -1...1).disabled(model.toneComparison != nil)
                    }
                    control("Strength", value: Binding(get: { (model.toneComparison?.option.tone ?? model.tone).strength },
                                                       set: { value in model.editTone { $0.strength = value } }), range: 0...2)
                        .disabled(model.toneComparison != nil)
                    Divider()
                    Toggle("Loudness-matched bypass", isOn: $model.tone.bypass)
                        .help("Level matching settles during playback.")
                    Toggle("Apply to Master", isOn: $model.applyToneToMaster)
                        .help("Includes Tone in the WAV and matches the original’s loudness as headroom allows.")
                        .disabled(model.toneComparison != nil)
                    Button("Reset Tone") { model.resetTone() }
                        .controlSize(.small)
                }
                .padding(.top, 8)
            } label: {
                Label("Whole-Mix Tone", systemImage: "slider.horizontal.3")
                    .font(.headline)
            }
        }
        .onChange(of: expanded) { _, open in if !open { model.closeToneComparison() } }
        .onDisappear { model.closeToneComparison() }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("Save Tone Preset", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Save") { model.saveTonePreset(name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func comparisonControls(_ comparison: ToneAudition) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(comparison.option.name) · Loudness matched · Processed mix · \(MonitorSim.named(model.simID).name)")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Sliders show the suggestion while you compare.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Play Current") { model.listenToTone(.current) }
                    .disabled(model.toneComparisonSide == .current)
                Button("Play Suggestion") { model.listenToTone(.suggestion) }
                    .disabled(model.toneComparisonSide == .suggestion)
                Button("Cancel") { model.closeToneComparison() }
            }
            HStack {
                Button("Keep Current") { model.keepTone(.current) }
                Button("Keep Suggestion") { model.keepTone(.suggestion) }
                    .disabled(!model.toneCanKeep)
                    .help("Listen to both versions before keeping the suggestion.")
            }
        }
        .controlSize(.small)
    }

    private func control(_ label: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 65, alignment: .leading)
            Slider(value: value, in: range, step: 0.01).accessibilityLabel(label)
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 47, alignment: .trailing)
        }
    }
}

/// A titled group that flashes when the decision log points at it.
struct InspectorSection<Content: View, Accessory: View>: View {
    @EnvironmentObject var model: AppModel
    let target: String
    let section: String
    let title: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @State private var flash = false

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) { content }
                .padding(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            HStack {
                Text(title).font(.headline)
                Spacer()
                accessory
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: flash ? 2.5 : 0).padding(-3))
        .id("\(target).\(section)")
        .onChange(of: model.reveal) { _, r in pulse(r) }
        .onAppear { pulse(model.reveal) }
    }

    func pulse(_ r: RevealRequest?) {
        guard let r, r.target == target, r.section == section else { return }
        withAnimation(.easeIn(duration: 0.15)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeOut(duration: 0.6)) { flash = false }
            if model.reveal == r { model.reveal = nil }
        }
    }
}

extension InspectorSection where Accessory == EmptyView {
    init(target: String, section: String, title: String, @ViewBuilder content: () -> Content) {
        self.init(target: target, section: section, title: title, accessory: { EmptyView() }, content: content)
    }
}

/// One parameter: a label, a slider (logarithmic for frequencies and
/// times), and a field to type the value.
struct ParamRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var unit = ""
    var log = false
    var digits = 1
    var help: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(label).frame(width: 96, alignment: .leading).lineLimit(1)
            Slider(value: sliderBinding, in: log ? Foundation.log(range.lowerBound)...Foundation.log(range.upperBound) : range)
                .controlSize(.small)
            TextField("", value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, $0)) }),
                      format: .number.precision(.fractionLength(digits)))
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 58)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
            Text(unit).font(.caption).foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
        }
        .help(help ?? label)
    }

    var sliderBinding: Binding<Double> {
        guard log else { return $value }
        return Binding(get: { Foundation.log(max(value, range.lowerBound)) },
                       set: { v in
                           let x = exp(v)
                           value = x >= 1000 ? (x / 10).rounded() * 10 : x >= 100 ? x.rounded() : (x * 10).rounded() / 10
                       })
    }
}

// MARK: Presets

struct PresetMenu: View {
    @EnvironmentObject var model: AppModel
    let target: String
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        let scope = target == "master" ? "master" : "stem"
        let presets = MixPreset.all(scope)
        Menu {
            Section("Built In") {
                ForEach(presets.filter(\.isBuiltIn)) { p in
                    Button(p.name) { model.applyPreset(p, to: target) }.help(p.about ?? "")
                }
            }
            let mine = presets.filter { !$0.isBuiltIn }
            if !mine.isEmpty {
                Section("Yours") {
                    ForEach(mine) { p in Button(p.name) { model.applyPreset(p, to: target) } }
                }
            }
            Divider()
            Button("Save as Preset…") { name = ""; naming = true }
            if model.canRevert(target) {
                Button("Back to the Auto-Mix") { model.revertToAuto(target) }
            }
            Button("Show Presets Folder") {
                let f = MixPreset.userFolder(scope)
                try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
                NSWorkspace.shared.open(f)
            }
        } label: {
            Label("Presets", systemImage: "slider.horizontal.below.square.filled.and.square")
        }
        .fixedSize()
        .help(target == "master"
              ? "Master presets: Car, Small Speaker, YouTube, Hi-Fi, Club, or your own (JSON). The glue's threshold stays fitted to this song."
              : "Stem presets: each built-in one has a variant for bass, drums, vocals and the rest. The fader and pan stay as they are.")
        .alert("Save as Preset", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Save") { model.savePreset(named: name, from: target) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(target == "master" ? "The master's chain and loudness target, as JSON in your presets folder." : "This stem's processing, usable on any stem, as JSON in your presets folder.")
        }
    }
}

// MARK: Stem

struct StemInspector: View {
    @EnvironmentObject var model: AppModel
    let group: String

    var label: String { model.project?.file.stems.first { $0.group == group }?.label ?? group }

    var body: some View {
        let st = model.stem(group)
        HStack {
            Circle().fill(stemColor[group] ?? .secondary).frame(width: 10, height: 10)
            Text(label).font(.title3.bold())
            Spacer()
            PresetMenu(target: group)
        }

        InspectorSection(target: group, section: "level", title: "Level") {
            ParamRow(label: "Fader", value: model.bindStem(group, "fader", get: { $0.gainDB }, set: { $0.gainDB = $1 }), range: -24...12, unit: "dB")
            ParamRow(label: "Pan", value: model.bindStem(group, "fader", get: { $0.pan * 100 }, set: { $0.pan = $1 / 100 }), range: -100...100, unit: "%", digits: 0,
                     help: "−100 is left, 100 right")
            Toggle("Mono below", isOn: Binding(get: { st.monoBelowHz != nil },
                                               set: { on in model.editStem(group, "level") { $0.monoBelowHz = on ? 120 : nil } }))
                .help("Everything below this frequency in the middle, so the low end is the same on one speaker as on two")
            if st.monoBelowHz != nil {
                ParamRow(label: "Frequency", value: model.bindStem(group, "level", get: { $0.monoBelowHz ?? 120 }, set: { $0.monoBelowHz = $1 }),
                         range: 40...400, unit: "Hz", log: true, digits: 0)
            }
        }

        InspectorSection(target: group, section: "eq", title: "EQ", accessory: {
            Button("Add Band", systemImage: "plus") {
                model.editStem(group, "eq") { $0.eq.append(.init("peak", 1000, gainDB: 0, q: 1)) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(st.eq.count >= 6)
            .help("Add an EQ band (up to six)")
        }) {
            EQGraph(bands: st.eq, sampleRate: model.project?.file.sampleRate ?? 48000,
                    pre: model.spectrumPre, post: model.spectrumPost, live: model.playing,
                    ghostLabel: "\(label) as it came", liveLabel: "after the processing") { i, band in
                model.editStem(group, "eq") { if i < $0.eq.count { $0.eq[i] = band } }
            }
            .frame(height: 170)
            ForEach(Array(st.eq.enumerated()), id: \.offset) { i, _ in
                EQBandRow(band: Binding(get: { model.stem(group).eq[safe: i] ?? .init("peak", 1000) },
                                        set: { b in model.editStem(group, "eq") { if i < $0.eq.count { $0.eq[i] = b } } }),
                          index: i) {
                    model.editStem(group, "eq") { if i < $0.eq.count { $0.eq.remove(at: i) } }
                }
            }
        }

        InspectorSection(target: group, section: "dyn", title: "Sidechain and Dynamic EQ", accessory: {
            Button("Add", systemImage: "plus") {
                model.editStem(group, "dyn") {
                    $0.dynamics.append(.init(shape: "band", hz: 1000, q: 1, key: nil, keyHz: 1000, keyQ: 1,
                                             thresholdDB: -30, ratio: 3, maxCutDB: 3, attackMS: 5, releaseMS: 100))
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(st.dynamics.count >= 3)
            .help("Add a dip or a duck that follows this stem or another one (up to three)")
        }) {
            if st.dynamics.isEmpty {
                Text("None. A dip turns a band of this stem down while a key (this stem or another) is loud there; a duck turns the whole stem down, as the bass does on each kick.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(st.dynamics.enumerated()), id: \.offset) { i, _ in
                DynamicRow(group: group, index: i)
            }
        }

        InspectorSection(target: group, section: "harmonics", title: "Saturation") {
            Toggle("Add harmonics", isOn: Binding(get: { st.harmonics != nil },
                                                  set: { on in model.editStem(group, "harmonics") { $0.harmonics = on ? .init(cutoffHz: 120, amount: 0.2) : nil } }))
                .help("2nd and 3rd harmonics of everything below the cutoff, so notes small speakers can't play are heard from their overtones")
            if st.harmonics != nil {
                ParamRow(label: "Below", value: model.bindStem(group, "harmonics", get: { $0.harmonics?.cutoffHz ?? 120 }, set: { $0.harmonics?.cutoffHz = $1 }),
                         range: 40...2000, unit: "Hz", log: true, digits: 0)
                ParamRow(label: "Amount", value: model.bindStem(group, "harmonics", get: { $0.harmonics?.amount ?? 0 }, set: { $0.harmonics?.amount = $1 }),
                         range: 0...1, digits: 2)
                ParamRow(label: "2nd vs 3rd", value: model.bindStem(group, "harmonics", get: { $0.harmonics?.second ?? 0.6 }, set: { $0.harmonics?.second = $1 }),
                         range: 0...1, digits: 2, help: "1: only the 2nd harmonic (warmer); 0: only the 3rd (harder)")
            }
        }

        InspectorSection(target: group, section: "transient", title: "Transients") {
            Toggle("Shape transients", isOn: Binding(get: { st.transient != nil },
                                                     set: { on in model.editStem(group, "transient") { $0.transient = on ? .init(attack: 0.3, maxDB: 4) : nil } }))
            if st.transient != nil {
                ParamRow(label: "Attack", value: model.bindStem(group, "transient", get: { $0.transient?.attack ?? 0 }, set: { $0.transient?.attack = $1 }),
                         range: 0...1, digits: 2, help: "How much each hit's start is lifted")
                ParamRow(label: "Sustain", value: model.bindStem(group, "transient", get: { $0.transient?.sustain ?? 0 }, set: { $0.transient?.sustain = $1 }),
                         range: -1...1, digits: 2, help: "Negative shortens the tails, positive lengthens them")
                ParamRow(label: "At most", value: model.bindStem(group, "transient", get: { $0.transient?.maxDB ?? 4 }, set: { $0.transient?.maxDB = $1 }),
                         range: 0...12, unit: "dB")
            }
        }

        InspectorSection(target: group, section: "compressor", title: "Compressor") {
            CompressorControls(compressor: Binding(get: { model.stem(group).compressor },
                                                   set: { c in model.editStem(group, "compressor") { $0.compressor = c } }),
                               defaultValue: .init(thresholdDB: -20, ratio: 3, attackMS: 10, releaseMS: 120))
        }
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

struct EQBandRow: View {
    @Binding var band: MixSettings.EQ
    let index: Int
    let remove: () -> Void

    static let types: [(String, String)] = [("peak", "Bell"), ("low_shelf", "Low Shelf"), ("high_shelf", "High Shelf"),
                                            ("high_pass", "High-Pass"), ("low_pass", "Low-Pass")]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(index + 1)").font(.caption.bold()).foregroundStyle(.secondary).frame(width: 14)
                Picker("Type", selection: $band.type) {
                    ForEach(Self.types, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden()
                .frame(width: 120)
                if let note = band.note {
                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("Remove", systemImage: "minus.circle", action: remove)
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("Remove this band")
            }
            ParamRow(label: "Frequency", value: $band.hz, range: 20...20000, unit: "Hz", log: true, digits: 0)
            if !["high_pass", "low_pass"].contains(band.type) {
                ParamRow(label: "Gain", value: $band.gainDB, range: -18...18, unit: "dB")
            }
            ParamRow(label: band.type.hasSuffix("pass") ? "Resonance" : "Q", value: $band.q, range: 0.1...10, log: true, digits: 2)
        }
        .padding(.top, 4)
    }
}

struct DynamicRow: View {
    @EnvironmentObject var model: AppModel
    let group: String
    let index: Int

    func bind(_ get: @escaping (MixSettings.Dynamic) -> Double, _ set: @escaping (inout MixSettings.Dynamic, Double) -> Void) -> Binding<Double> {
        Binding(get: { model.stem(group).dynamics[safe: index].map(get) ?? 0 },
                set: { v in model.editStem(group, "dyn") { if index < $0.dynamics.count { set(&$0.dynamics[index], v) } } })
    }

    var body: some View {
        let d = model.stem(group).dynamics[safe: index]
        let others: [(String?, String)] = model.groups.filter { $0 != group }.map { (Optional($0), Analysis.groupLabel[$0] ?? $0) }
        let keys: [(String?, String)] = [(nil, "Itself")] + others
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Acts on", selection: Binding(get: { d?.shape ?? "band" },
                                                     set: { v in model.editStem(group, "dyn") { if index < $0.dynamics.count { $0.dynamics[index].shape = v } } })) {
                    Text("A band (dynamic EQ)").tag("band")
                    Text("The whole stem (duck)").tag("wide")
                }
                Picker("Keyed by", selection: Binding(get: { d?.key }, set: { v in model.editStem(group, "dyn") { if index < $0.dynamics.count { $0.dynamics[index].key = v } } })) {
                    ForEach(keys, id: \.1) { Text($0.1).tag($0.0) }
                }
                .help("Whose level drives the cut: this stem, or another stem as it came (a sidechain)")
                if d?.shape != "wide" {
                    ParamRow(label: "Band at", value: bind({ $0.hz }, { $0.hz = $1 }), range: 30...16000, unit: "Hz", log: true, digits: 0)
                    ParamRow(label: "Width (Q)", value: bind({ $0.q }, { $0.q = $1 }), range: 0.2...8, log: true, digits: 2)
                }
                ParamRow(label: "Key filter", value: bind({ $0.keyHz }, { $0.keyHz = $1 }), range: 0...16000, unit: "Hz", digits: 0,
                         help: "The key is listened to around this frequency (0: the whole key)")
                ParamRow(label: "Threshold", value: bind({ $0.thresholdDB }, { $0.thresholdDB = $1 }), range: -70...0, unit: "dB")
                ParamRow(label: "Ratio", value: bind({ $0.ratio }, { $0.ratio = $1 }), range: 1...20, log: true, digits: 1)
                ParamRow(label: "At most", value: bind({ $0.maxCutDB }, { $0.maxCutDB = $1 }), range: 0...12, unit: "dB")
                ParamRow(label: "Attack", value: bind({ $0.attackMS }, { $0.attackMS = $1 }), range: 0.1...200, unit: "ms", log: true)
                ParamRow(label: "Release", value: bind({ $0.releaseMS }, { $0.releaseMS = $1 }), range: 5...2000, unit: "ms", log: true, digits: 0)
                if let note = d?.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                Button("Remove", role: .destructive) {
                    model.editStem(group, "dyn") { if index < $0.dynamics.count { $0.dynamics.remove(at: index) } }
                }
                .controlSize(.small)
            }
            .padding(.top, 4)
        } label: {
            Text(summary(d)).lineLimit(1)
        }
    }

    func summary(_ d: MixSettings.Dynamic?) -> String {
        guard let d else { return "" }
        let key = d.key.map { "keyed by \(Analysis.groupLabel[$0] ?? $0)" } ?? "keyed by itself"
        let what = d.shape == "wide" ? "Duck the stem" : "Dip \(Int(d.hz.rounded())) Hz"
        return "\(what), \(key), up to \(dB(d.maxCutDB))"
    }
}

struct CompressorControls: View {
    @Binding var compressor: MixSettings.Compressor?
    let defaultValue: MixSettings.Compressor

    func bind(_ kp: WritableKeyPath<MixSettings.Compressor, Double>) -> Binding<Double> {
        Binding(get: { compressor?[keyPath: kp] ?? defaultValue[keyPath: kp] },
                set: { v in var c = compressor ?? defaultValue; c[keyPath: kp] = v; compressor = c })
    }

    var body: some View {
        Toggle("Compress", isOn: Binding(get: { compressor != nil }, set: { compressor = $0 ? defaultValue : nil }))
        if compressor != nil {
            ParamRow(label: "Threshold", value: bind(\.thresholdDB), range: -60...0, unit: "dB")
            ParamRow(label: "Ratio", value: bind(\.ratio), range: 1...20, log: true, digits: 1)
            ParamRow(label: "Knee", value: bind(\.kneeDB), range: 0...24, unit: "dB")
            ParamRow(label: "Attack", value: bind(\.attackMS), range: 0.1...200, unit: "ms", log: true)
            ParamRow(label: "Release", value: bind(\.releaseMS), range: 10...2000, unit: "ms", log: true, digits: 0)
            ParamRow(label: "Make-up", value: bind(\.makeupDB), range: 0...24, unit: "dB")
        }
    }
}

// MARK: Master

struct MasterInspector: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let m = model.mix?.settings.master ?? .init()
        HStack {
            Image(systemName: "slider.vertical.3")
            Text("Master").font(.title3.bold())
            Spacer()
            PresetMenu(target: "master")
        }

        InspectorSection(target: "master", section: "target", title: "Loudness Target") {
            Picker("Target", selection: Binding(get: { model.mix?.profile.id ?? model.profileID }, set: { model.setTarget($0) })) {
                ForEach(model.profiles) { p in
                    Text("\(p.name)  (\(dB(p.integratedLUFS, unit: "LUFS")), \(dB(p.truePeakDBTP, unit: "dBTP")))").tag(p.id)
                }
            }
            Text(model.mix?.profile.about ?? "").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Hold the loudness at the target", isOn: Binding(get: { model.holdTarget }, set: { model.setHoldTarget($0) }))
                .help("After each change, the drive into the limiter is set again so the master stays at the target")
            if let plan = model.mix {
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 4) {
                    GridRow {
                        Text("")
                        Text("Original").foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            Text("Mix").foregroundStyle(.secondary)
                            if model.measuring { ProgressView().controlSize(.mini) }
                        }
                    }
                    GridRow { Text("Loudness"); Text(dB(plan.before.integratedLUFS, unit: "LUFS")); Text(dB(plan.after.integratedLUFS, unit: "LUFS")).bold() }
                    GridRow { Text("True peak"); Text(dB(plan.before.truePeakDBTP, unit: "dBTP")); Text(dB(plan.after.truePeakDBTP, unit: "dBTP")).bold() }
                    GridRow { Text("Range"); Text(dB(plan.before.lraLU, unit: "LU")); Text(dB(plan.after.lraLU, unit: "LU")).bold() }
                }
                .monospacedDigit()
                .font(.callout)
            }
            HStack {
                Button(model.mix?.decisions.isEmpty == false ? "Auto-Mix Again" : "Auto-Mix") { model.confirmAutoMix() }
                    .disabled(!model.canAutoMix)
                if model.mix?.autoSettings != nil {
                    Button("Back to the Auto-Mix") { model.revertToAuto(nil) }
                        .disabled(!(model.mix.map { $0.autoSettings != $0.settings } ?? false))
                }
            }
        }

        InspectorSection(target: "master", section: "meters", title: "Meters") {
            MeterPanel()
        }

        InspectorSection(target: "master", section: "eq", title: "EQ", accessory: {
            Button("Add Band", systemImage: "plus") {
                model.editMaster("eq") { $0.eq.append(.init("peak", 1000, gainDB: 0, q: 1)) }
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(m.eq.count >= 6)
        }) {
            EQGraph(bands: m.eq, sampleRate: model.project?.file.sampleRate ?? 48000,
                    pre: model.spectrumPre, post: model.spectrumPost, live: model.playing,
                    ghostLabel: "the original", liveLabel: "the master") { i, band in
                model.editMaster("eq") { if i < $0.eq.count { $0.eq[i] = band } }
            }
            .frame(height: 170)
            ForEach(Array(m.eq.enumerated()), id: \.offset) { i, _ in
                EQBandRow(band: Binding(get: { model.mix?.settings.master.eq[safe: i] ?? .init("peak", 1000) },
                                        set: { b in model.editMaster("eq") { if i < $0.eq.count { $0.eq[i] = b } } }),
                          index: i) {
                    model.editMaster("eq") { if i < $0.eq.count { $0.eq.remove(at: i) } }
                }
            }
        }

        InspectorSection(target: "master", section: "compressor", title: "Glue Compressor") {
            CompressorControls(compressor: Binding(get: { model.mix?.settings.master.compressor },
                                                   set: { c in model.editMaster("compressor") { $0.compressor = c } }),
                               defaultValue: .init(thresholdDB: -18, ratio: 1.5, attackMS: 30, releaseMS: 200))
            Text("Reduction now: \(dB(model.meterReading.glueGR))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }

        InspectorSection(target: "master", section: "limiter", title: "Drive and Limiter") {
            ParamRow(label: "Drive", value: model.bindMaster("drive", get: { $0.driveDB }, set: { $0.driveDB = $1 }), range: -12...24, unit: "dB")
                .disabled(model.holdTarget)
            if model.holdTarget {
                Text("Set by the loudness target. Turn off “Hold the loudness at the target” to set it yourself.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ParamRow(label: "Ceiling", value: model.bindMaster("limiter", get: { $0.limiter?.ceilingDBTP ?? -1 },
                                                               set: { $0.limiter = .init(ceilingDBTP: $1, releaseMS: $0.limiter?.releaseMS ?? 120) }),
                     range: -6...0, unit: "dBTP", help: "True-peak ceiling (4× oversampled detection, 2 ms lookahead)")
            ParamRow(label: "Release", value: model.bindMaster("limiter", get: { $0.limiter?.releaseMS ?? 120 },
                                                               set: { $0.limiter = .init(ceilingDBTP: $0.limiter?.ceilingDBTP ?? -1, releaseMS: $1) }),
                     range: 10...1000, unit: "ms", log: true, digits: 0)
            Text("Reduction now: \(dB(model.meterReading.limiterGR))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct MeterPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let r = model.meterReading
        let target = model.mix?.profile.integratedLUFS
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            row("Momentary", r.momentary, "LUFS", bar: r.momentary.map { ($0 + 40) / 40 }, mark: target.map { ($0 + 40) / 40 })
            row("Short-term", r.shortTerm, "LUFS", bar: r.shortTerm.map { ($0 + 40) / 40 }, mark: target.map { ($0 + 40) / 40 })
            row("Integrated", r.integrated, "LUFS", bar: nil, mark: nil)
            row("True peak", r.truePeak, "dBTP", bar: r.truePeak.map { ($0 + 24) / 24 }, mark: model.mix?.settings.master.limiter.map { ($0.ceilingDBTP + 24) / 24 },
                extra: "max \(dB(r.maxTruePeak, unit: "dBTP"))")
            GridRow {
                Text("Correlation")
                CorrelationBar(value: r.correlation).frame(height: 8)
                Text(r.correlation.map { String(format: "%+.2f", $0) } ?? "—").monospacedDigit()
            }
            row("Glue", r.glueGR, "dB", bar: r.glueGR / 12, mark: nil, reduction: true)
            row("Limiter", r.limiterGR, "dB", bar: r.limiterGR / 12, mark: nil, reduction: true)
        }
        .font(.callout)
        HStack {
            Text(model.playing ? "Integrated since playback started" : "The meters run while the song plays.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Reset") { model.project?.mixer.resetMeters() }.controlSize(.small)
        }
    }

    @ViewBuilder
    func row(_ label: String, _ v: Double?, _ unit: String, bar: Double?, mark: Double?, extra: String? = nil, reduction: Bool = false) -> some View {
        GridRow {
            Text(label)
            if let bar {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary)
                        Capsule().fill(reduction ? Color.orange : Color.accentColor).frame(width: g.size.width * max(0, min(1, bar)))
                        if let mark {
                            Rectangle().fill(.primary).frame(width: 1.5).offset(x: g.size.width * max(0, min(1, mark)))
                        }
                    }
                }
                .frame(height: 8)
            } else {
                Text(extra ?? "").foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Text(reduction ? (v.map { $0 > 0.05 ? "−" + String(format: "%.1f", $0) : "0.0" } ?? "—") + " dB" : dB(v, unit: unit)).monospacedDigit()
                if let extra, bar != nil { Text(extra).font(.caption).foregroundStyle(.secondary) }
            }
            .gridColumnAlignment(.leading)
        }
    }
}

struct CorrelationBar: View {
    var value: Double?
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Rectangle().fill(.secondary).frame(width: 1).offset(x: g.size.width / 2)
                if let v = value {
                    Circle().fill(v < 0 ? Color.red : v < 0.3 ? Color.yellow : Color.green)
                        .frame(width: 9, height: 9)
                        .offset(x: g.size.width * (v + 1) / 2 - 4.5)
                }
            }
        }
        .help("+1: the same in both speakers (mono); 0: unrelated; below 0: parts cancel when summed to mono")
    }
}

// MARK: The EQ graph

/// The EQ's curve over the live spectrum after the processing (filled) and
/// the original's (a ghost line); drag a band's dot to move it.
struct EQGraph: View {
    let bands: [MixSettings.EQ]
    let sampleRate: Double
    let pre: [Float]
    let post: [Float]
    let live: Bool
    let ghostLabel: String
    let liveLabel: String
    let change: (Int, MixSettings.EQ) -> Void

    @State private var smoothPre: [Double] = []
    @State private var smoothPost: [Double] = []
    @State private var dragging: Int?

    static let points = 240
    static let freqs = EQCurve.frequencies(points)
    static let dbRange = 18.0
    private static let grid: [(frequency: Double, label: String)] = [
        (50, "50"), (100, "100"), (200, "200"), (500, "500"),
        (1000, "1k"), (2000, "2k"), (5000, "5k"), (10000, "10k"),
    ]

    func x(_ f: Double, _ w: Double) -> Double { log(f / 20) / log(1000) * w }
    func f(_ x: Double, _ w: Double) -> Double { 20 * pow(1000, x / w) }
    func y(_ db: Double, _ h: Double) -> Double { h / 2 - db / Self.dbRange * (h / 2 - 6) }
    func gain(_ y: Double, _ h: Double) -> Double { (h / 2 - y) / (h / 2 - 6) * Self.dbRange }
    func ySpec(_ db: Double, _ h: Double) -> Double { h - (db + 96) / 90 * h }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let handles = bands.map { band in
                let response = EQCurve.response([band], fs: sampleRate, at: [band.hz])[0]
                return CGPoint(x: x(band.hz, w), y: y(band.type.hasSuffix("pass") ? 0 : max(-Self.dbRange, min(Self.dbRange, response)), h))
            }
            Canvas { ctx, _ in
                // grid
                for tick in Self.grid {
                    let gx = x(tick.frequency, w)
                    ctx.stroke(Path { p in p.move(to: .init(x: gx, y: 0)); p.addLine(to: .init(x: gx, y: h)) }, with: .color(.secondary.opacity(0.18)), lineWidth: 0.5)
                }
                for d in [-12.0, -6, 0, 6, 12] {
                    let gy = y(d, h)
                    ctx.stroke(Path { p in p.move(to: .init(x: 0, y: gy)); p.addLine(to: .init(x: w, y: gy)) },
                               with: .color(.secondary.opacity(d == 0 ? 0.35 : 0.15)), lineWidth: 0.5)
                }
                // spectra
                if live, smoothPost.count == Self.points {
                    var fill = Path()
                    fill.move(to: .init(x: 0, y: h))
                    for (i, v) in smoothPost.enumerated() { fill.addLine(to: .init(x: Double(i) / Double(Self.points - 1) * w, y: ySpec(v, h))) }
                    fill.addLine(to: .init(x: w, y: h))
                    ctx.fill(fill, with: .color(.accentColor.opacity(0.22)))
                }
                if live, smoothPre.count == Self.points {
                    var line = Path()
                    for (i, v) in smoothPre.enumerated() {
                        let p = CGPoint(x: Double(i) / Double(Self.points - 1) * w, y: ySpec(v, h))
                        i == 0 ? line.move(to: p) : line.addLine(to: p)
                    }
                    ctx.stroke(line, with: .color(.secondary.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
                // the curve
                let resp = EQCurve.response(bands, fs: sampleRate, at: Self.freqs)
                var curve = Path()
                for (i, v) in resp.enumerated() {
                    let p = CGPoint(x: Double(i) / Double(Self.points - 1) * w, y: y(max(-Self.dbRange * 1.5, min(Self.dbRange * 1.5, v)), h))
                    i == 0 ? curve.move(to: p) : curve.addLine(to: p)
                }
                ctx.stroke(curve, with: .color(.accentColor), lineWidth: 2)
                // handles
                for (i, c) in handles.enumerated() {
                    let rect = CGRect(x: c.x - 6, y: c.y - 6, width: 12, height: 12)
                    ctx.fill(Path(ellipseIn: rect), with: .color(dragging == i ? .accentColor : .white))
                    ctx.stroke(Path(ellipseIn: rect), with: .color(.accentColor), lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { v in
                    if dragging == nil {
                        dragging = bands.indices.min(by: { a, b in
                            hypot(x(bands[a].hz, w) - v.startLocation.x, y(bands[a].gainDB, h) - v.startLocation.y)
                                < hypot(x(bands[b].hz, w) - v.startLocation.x, y(bands[b].gainDB, h) - v.startLocation.y)
                        }).flatMap { i in hypot(x(bands[i].hz, w) - v.startLocation.x, y(bands[i].type.hasSuffix("pass") ? 0 : bands[i].gainDB, h) - v.startLocation.y) < 24 ? i : nil }
                    }
                    guard let i = dragging, i < bands.count else { return }
                    var b = bands[i]
                    b.hz = (min(20000, max(20, f(v.location.x, w))) ).rounded()
                    if !b.type.hasSuffix("pass") { b.gainDB = (max(-Self.dbRange, min(Self.dbRange, gain(v.location.y, h))) * 10).rounded() / 10 }
                    change(i, b)
                }
                .onEnded { _ in dragging = nil })
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    ForEach(Self.grid.indices, id: \.self) { i in
                        let tick = Self.grid[i]
                        Text(verbatim: tick.label).font(.system(size: 8)).foregroundStyle(.secondary)
                            .offset(x: x(tick.frequency, w) + 2, y: h - 12)
                    }
                    ForEach(handles.indices, id: \.self) { i in
                        Text(verbatim: String(i + 1)).font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                            .position(handles[i])
                    }
                }
                .frame(width: w, height: h, alignment: .topLeading)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .overlay(alignment: .topLeading) {
                if live {
                    HStack(spacing: 10) {
                        Label(liveLabel, systemImage: "square.fill").foregroundStyle(Color.accentColor.opacity(0.7))
                        Label(ghostLabel, systemImage: "line.diagonal").foregroundStyle(.secondary)
                    }
                    .font(.system(size: 9))
                    .padding(4)
                } else {
                    Text("Play to see the spectrum").font(.system(size: 9)).foregroundStyle(.secondary).padding(4)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onChange(of: post) { _, _ in smooth() }
        .help("Drag a numbered dot to move its band")
    }

    /// The FFT's bins reduced to the drawing's points (the loudest bin in
    /// each), held as they fall, so the picture is steady.
    func smooth() {
        guard pre.count > 2, post.count == pre.count else { return }
        let binHz = sampleRate / Double(pre.count * 2)
        func reduce(_ s: [Float]) -> [Double] {
            (0..<Self.points).map { i in
                let lo = Self.freqs[i] / pow(1000, 0.5 / Double(Self.points - 1)), hi = Self.freqs[i] * pow(1000, 0.5 / Double(Self.points - 1))
                let a = max(1, Int(lo / binHz))
                guard a < s.count else { return -120 }
                let b = min(s.count - 1, max(a, Int(hi / binHz)))
                var m: Float = -120
                for k in a...b { m = max(m, s[k]) }
                return Double(m)
            }
        }
        let p = reduce(pre), q = reduce(post)
        smoothPre = smoothPre.count == p.count ? zip(p, smoothPre).map { max($0, $1 - 1.5) } : p
        smoothPost = smoothPost.count == q.count ? zip(q, smoothPost).map { max($0, $1 - 1.5) } : q
    }
}
