import SwiftUI
import StemForgeKit

// Phase 3: the one-button mix. Pick a loudness profile, press Auto-Mix,
// read why each thing was done, and compare it with the stems as they came,
// at matched loudness.

struct MixView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ProfileCard()
                switch model.mixState {
                case .running(let stage, let fraction):
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: fraction)
                        Text(stage).font(.callout).foregroundStyle(.secondary)
                    }
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red).textSelection(.enabled)
                default:
                    EmptyView()
                }
                if let plan = model.mix {
                    if model.mixIsStale {
                        Label("The analysis has changed since this mix was made. Mix again to bring it up to date.",
                              systemImage: "exclamationmark.circle")
                            .foregroundStyle(.orange)
                    }
                    ListenCard(plan: plan)
                    ResultCard(plan: plan)
                    DecisionList(plan: plan)
                } else if model.mixState == .none {
                    ContentUnavailableView {
                        Label("No Mix Yet", systemImage: "wand.and.stars")
                    } description: {
                        Text("Auto-Mix reads this song's analysis and decides, stem by stem, what helps it on phones, laptops, car speakers and YouTube. Every decision is explained here, and nothing is matched to another song.")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

struct ProfileCard: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Picker("Target", selection: $model.profileID) {
                        ForEach(model.profiles) { p in
                            Text("\(p.name)  (\(dB(p.integratedLUFS, unit: "LUFS")), \(dB(p.truePeakDBTP, unit: "dBTP")))").tag(p.id)
                        }
                    }
                    .frame(maxWidth: 380)
                    Spacer()
                    Button(model.mix == nil ? "Auto-Mix" : "Mix Again") { model.autoMix() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canAutoMix)
                }
                Text(model.profile.about)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let m = model.mix, m.profile.id != model.profileID {
                    Text("The mix below was made for \(m.profile.name). Mix again to use \(model.profile.name).")
                        .font(.callout).foregroundStyle(.orange)
                }
                if model.analysisState != .ready {
                    Text("Auto-Mix needs the analysis; it is still running.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }
}

struct ListenCard: View {
    @EnvironmentObject var model: AppModel
    let plan: MixPlan
    var body: some View {
        GroupBox("Listen") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker("Listen to", selection: Binding(get: { model.listenProcessed }, set: { model.setListening(processed: $0) })) {
                        Text("Processed").tag(true)
                        Text("Original").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 240)
                    Button(model.playing ? "Stop" : "Play", systemImage: model.playing ? "stop.fill" : "play.fill") { model.togglePlay() }
                }
                let g = model.matchGainDB
                Text(g.processed < 0
                     ? "Matched loudness: the processed mix plays \(dB(-g.processed)) quieter here, so it can't win by being louder. The file you export later is at the full \(dB(plan.after.integratedLUFS, unit: "LUFS"))."
                     : g.original < 0
                        ? "Matched loudness: the original plays \(dB(-g.original)) quieter here, so it can't win by being louder."
                        : "Both are equally loud.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ResultCard: View {
    let plan: MixPlan
    var body: some View {
        GroupBox("Result for \(plan.profile.name)") {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    Text("Before").foregroundStyle(.secondary)
                    Text("After").foregroundStyle(.secondary)
                }
                GridRow { Text("Integrated loudness"); Text(dB(plan.before.integratedLUFS, unit: "LUFS")); Text(dB(plan.after.integratedLUFS, unit: "LUFS")).bold() }
                GridRow { Text("True peak"); Text(dB(plan.before.truePeakDBTP, unit: "dBTP")); Text(dB(plan.after.truePeakDBTP, unit: "dBTP")).bold() }
                GridRow { Text("Loudness range"); Text(dB(plan.before.lraLU, unit: "LU")); Text(dB(plan.after.lraLU, unit: "LU")).bold() }
            }
            .monospacedDigit()
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct DecisionList: View {
    let plan: MixPlan
    static let order = ["bass", "drums", "vocals", "backing_vocals", "melodic", "residual", "master"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Why").font(.headline)
            ForEach(Self.order.filter { t in plan.decisions.contains { $0.target == t } }, id: \.self) { target in
                VStack(alignment: .leading, spacing: 6) {
                    Text(target == "master" ? "Master" : Analysis.groupLabel[target] ?? target)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(target == "master" ? Color.primary : stemColor[target] ?? .primary)
                    ForEach(plan.decisions.filter { $0.target == target }) { d in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(target == "master" ? Color.secondary : stemColor[target] ?? .secondary)
                                .frame(width: 6, height: 6)
                            Text(d.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}
