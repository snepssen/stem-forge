import Charts
import SwiftUI
import StemForgeKit

// Phase 2: everything the analysis engine measured, readable. Each figure
// says which way is better, so nothing needs a manual.

let stemColor: [String: Color] = [
    "mix": .primary, "vocals": .pink, "backing_vocals": .purple, "drums": .orange, "bass": .blue,
    "melodic": .green, "residual": .gray,
]

func timeText(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s.rounded(.down)) % 60) }
func dB(_ v: Double?, _ digits: Int = 1, unit: String = "dB") -> String {
    guard let v else { return "—" }
    return String(format: "%.\(digits)f \(unit)", v).replacingOccurrences(of: "-", with: "−")
}
func pct(_ v: Double?) -> String { v.map { String(format: "%.0f %%", $0) } ?? "—" }

struct AnalysisView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch model.analysisState {
        case .running(let stage, let fraction):
            VStack(spacing: 12) {
                ProgressView(value: fraction) { Text(stage) }
                    .frame(maxWidth: 360)
                Text("Measuring every stem: bands, loudness, hits, pitch, stereo, masking, sections, and what lossy encoding does to the mix.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("Analysis failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message).textSelection(.enabled)
            } actions: {
                Button("Try Again") { model.analyze(force: true) }
            }
        case .none, .ready:
            if let a = model.analysis {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        SongOverview(a: a)
                        TranslationPanel(a: a)
                        StemPanel(a: a)
                        MaskingPanel(a: a)
                    }
                    .padding()
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - Song overview

struct SongOverview: View {
    @EnvironmentObject var model: AppModel
    let a: Analysis

    struct Point: Identifiable { let t: Double; let v: Double; var id: Double { t } }

    var loudness: [Point] {
        guard let mix = a.tracks["mix"] else { return [] }
        return mix.frames.lufsShort.enumerated().compactMap { i, v in v.map { Point(t: (Double(i) + 0.5) * a.frameS, v: $0) } }
    }

    var keyEvents: [Analysis.Event] {
        a.events.filter { ["drums", "bass"].contains($0.stem) || $0.stem == "mix" }
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                Chart {
                    ForEach(a.sections) { s in
                        RectangleMark(xStart: .value("Start", s.start), xEnd: .value("End", s.end),
                                      yStart: .value("", 0), yEnd: .value("", 1))
                            .foregroundStyle(by: .value("Section", sectionName(s.kind)))
                            .annotation(position: .overlay, alignment: .leading) {
                                Text(s.title).font(.caption2.weight(.medium)).foregroundStyle(.white)
                                    .padding(.leading, 4).lineLimit(1)
                            }
                    }
                }
                .chartForegroundStyleScale(["Intro": Color.gray, "Full": Color.indigo, "Breakdown": Color.teal,
                                            "Outro": Color.gray.opacity(0.7), "Part": Color.indigo])
                .chartXScale(domain: 0...a.durationS)
                .chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden)
                .frame(height: 22)
                .accessibilityLabel("Sections: " + a.sections.map { "\($0.title) from \(timeText($0.start)) to \(timeText($0.end))" }.joined(separator: ", "))

                Chart {
                    ForEach(loudness) { p in
                        LineMark(x: .value("Time", p.t), y: .value("Loudness", p.v))
                            .foregroundStyle(.secondary)
                            .interpolationMethod(.monotone)
                    }
                    ForEach(Array(keyEvents.enumerated()), id: \.offset) { _, e in
                        RuleMark(x: .value("Event", e.t))
                            .foregroundStyle((e.stem == "mix" ? Color.secondary : stemColor[e.stem] ?? .secondary).opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: e.kind == "out" || e.kind == "drop" ? [3, 3] : []))
                            .annotation(position: .top, spacing: 0) {
                                Image(systemName: e.kind == "in" || e.kind == "rise" ? "arrowtriangle.down.fill" : "arrowtriangle.up")
                                    .font(.system(size: 6))
                                    .foregroundStyle(e.stem == "mix" ? Color.secondary : stemColor[e.stem] ?? .secondary)
                            }
                    }
                    RuleMark(x: .value("Playhead", model.playhead * a.durationS))
                        .foregroundStyle(Color.accentColor)
                }
                .chartXScale(domain: 0...a.durationS)
                .chartYScale(domain: .automatic(includesZero: false))
                .chartXAxis { AxisMarks(values: .stride(by: a.durationS > 240 ? 60 : 30)) { v in
                    AxisGridLine(); AxisValueLabel { if let t = v.as(Double.self) { Text(timeText(t)) } }
                } }
                .chartYAxisLabel("LUFS")
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        Rectangle().fill(.clear).contentShape(Rectangle())
                            .onTapGesture { p in
                                if let frame = proxy.plotFrame, let t: Double = proxy.value(atX: p.x - geo[frame].origin.x) {
                                    model.seek(to: min(max(t / a.durationS, 0), 1))
                                }
                            }
                    }
                }
                .frame(height: 140)

                HStack(spacing: 14) {
                    ForEach(["drums", "bass"], id: \.self) { g in
                        if a.tracks[g] != nil {
                            Label(Analysis.groupLabel[g] ?? g, systemImage: "arrowtriangle.down.fill")
                                .foregroundStyle(stemColor[g] ?? .secondary)
                        }
                    }
                    Text("▼ comes in, △ drops out; grey: the whole mix rises or drops by 6 dB or more. Click to move the playhead.")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
        } label: {
            HStack {
                Text("Song")
                Spacer()
                if let m = a.tracks["mix"]?.summary {
                    Text("\(dB(m.lufsIntegrated, unit: "LUFS")) integrated · range \(dB(m.lraLU, unit: "LU")) · true peak \(dB(m.truePeakDBTP, 2, unit: "dBTP"))")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
        }
    }

    func sectionName(_ kind: String) -> String {
        ["intro": "Intro", "full": "Full", "breakdown": "Breakdown", "outro": "Outro"][kind] ?? "Part"
    }
}

// MARK: - Translation

struct BandValue: Identifiable { let band: String; let value: Double; var id: String { band } }

struct TranslationPanel: View {
    let a: Analysis

    var body: some View {
        GroupBox("How it survives bad playback") {
            VStack(alignment: .leading, spacing: 14) {
                Grid(alignment: .topLeading, horizontalSpacing: 24, verticalSpacing: 14) {
                    GridRow {
                        Metric(title: "Sub-only bass", value: pct(a.translation.subShareOfBass),
                               note: "of the mix's bass energy (20–120 Hz) sits below 60 Hz, where phones, laptops and small Bluetooth speakers play nothing. Lower is better for small speakers.",
                               detail: subByStem)
                        Metric(title: "Mono fold", value: dB(a.translation.monoFold.overallDB),
                               note: "lost when the stereo mix plays on one speaker, as on a phone. 0 dB loses nothing; −3 dB means the channels are unrelated. Closer to 0 is better.",
                               detail: nil)
                    }
                }
                BandBars(title: "Mono fold per band (dB lost, closer to 0 is better)",
                         values: bandValues(a.translation.monoFold.bandsDB), domain: -6...0, color: .blue)
                Divider()
                if let codecs = a.translation.codec {
                    ForEach(codecs) { c in CodecRow(a: a, c: c) }
                } else {
                    Label("Codec damage was not measured: no ffmpeg found. Stem Forge runs your own copy (Components → Tools).",
                          systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
    }

    var subByStem: String {
        let parts = a.order.filter { $0 != "mix" && $0 != "residual" }.compactMap { g -> String? in
            guard let v = a.translation.stems[g]?.subShareOfBass, (a.tracks[g]?.summary.bandShare["sub"] ?? 0) ?? 0 > 0.5
                    || (a.tracks[g]?.summary.bandShare["bass"] ?? 0) ?? 0 > 5 else { return nil }
            return "\(Analysis.groupLabel[g] ?? g) \(pct(v))"
        }
        return parts.isEmpty ? "" : "By stem: " + parts.joined(separator: ", ")
    }

    func bandValues(_ d: [String: Double?]) -> [BandValue] {
        a.bands.compactMap { b in (d[b.id] ?? nil).map { BandValue(band: b.label, value: $0) } }
    }
}

struct Metric: View {
    let title: String
    let value: String
    let note: String
    let detail: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(value).font(.title2.monospacedDigit())
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let detail, !detail.isEmpty { Text(detail).font(.caption) }
        }
        .frame(maxWidth: 360, alignment: .leading)
    }
}

struct BandBars: View {
    let title: String
    let values: [BandValue]
    let domain: ClosedRange<Double>
    let color: Color
    var fromFloor = false      // bars rise from the bottom of the scale: taller is more
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Chart(values) { v in
                BarMark(x: .value("Band", v.band),
                        yStart: .value("dB", fromFloor ? domain.lowerBound : 0),
                        yEnd: .value("dB", min(max(v.value, domain.lowerBound), domain.upperBound)))
                    .foregroundStyle(color.gradient)
                    .annotation(position: fromFloor ? .top : .bottom, spacing: 2) {
                        Text(dB(v.value)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
            }
            .chartYScale(domain: domain)
            .chartXScale(domain: values.map(\.band))
            .frame(height: 90)
        }
    }
}

struct CodecRow: View {
    let a: Analysis
    let c: Analysis.Codec
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(c.label).font(.subheadline.weight(.semibold))
                if c.available {
                    Text("codec noise \(dB(c.damageDB)) below the music in 400 Hz–12 kHz (lower is better)")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("not measured: \(c.reason ?? "")").font(.callout).foregroundStyle(.secondary)
                }
            }
            if c.available {
                HStack(alignment: .top, spacing: 24) {
                    BandBars(title: "Noise the codec adds, per band (dB below the music; shorter bars are better)",
                             values: a.bands.compactMap { b in ((c.bandNoiseDB ?? [:])[b.id] ?? nil).map { BandValue(band: b.label, value: $0) } },
                             domain: -45...0, color: .orange, fromFloor: true)
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                        GridRow { Text("Top end kept up to").foregroundStyle(.secondary); Text(c.cutoffHz.map { String(format: "%.1f kHz", $0 / 1000) } ?? "—") }
                        GridRow { Text("Air (12 kHz+) change").foregroundStyle(.secondary); Text(dB(((c.bandChangeDB ?? [:])["air"] ?? nil))) }
                        GridRow { Text("Hits smeared (pre-echo)").foregroundStyle(.secondary); Text(c.preEchoShare.map { pct($0 * 100) } ?? "—") }
                        GridRow { Text("Hit peaks change").foregroundStyle(.secondary); Text(dB(c.transientLossDBMedian)) }
                        GridRow { Text("True peak after encoding").foregroundStyle(.secondary); Text(dB(c.truePeakDBTP, 2, unit: "dBTP")) }
                        GridRow { Text("Overshoot").foregroundStyle(.secondary); Text(dB(c.truePeakOvershootDB, 2)) }
                    }
                    .font(.caption.monospacedDigit())
                    .frame(width: 250, alignment: .leading)
                }
            }
        }
    }
}

// MARK: - One stem at a time

struct StemPanel: View {
    @EnvironmentObject var model: AppModel
    let a: Analysis
    @State private var selection = "mix"

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Picker("Stem", selection: $selection) {
                    ForEach(a.order, id: \.self) { g in Text(Analysis.groupLabel[g] ?? g).tag(g) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if let t = a.tracks[selection] {
                    StemSummary(t: t)
                    BandHeatmap(a: a, t: t)
                    HStack(alignment: .top, spacing: 24) {
                        SpectrumChart(t: t).frame(maxWidth: .infinity)
                        StereoChart(a: a, t: t).frame(maxWidth: .infinity)
                    }
                    if let p = a.pitch[selection] { PitchChart(a: a, p: p, label: t.label) }
                }
            }
            .padding(4)
        } label: {
            Text("Stems")
        }
    }
}

struct StemSummary: View {
    let t: Analysis.Track
    var body: some View {
        let s = t.summary
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 2) {
            GridRow {
                Text("Loudness"); Text("Range"); Text("Crest factor"); Text("Plays"); Text(s.kicks != nil ? "Kicks" : "Onsets")
                if s.kickPunchDBMedian != nil { Text("Kick punch") }
            }
            .font(.caption).foregroundStyle(.secondary)
            GridRow {
                Text(dB(s.lufsIntegrated, unit: "LUFS")); Text(dB(s.lraLU, unit: "LU")); Text(dB(s.crestMedianDB))
                Text(s.activeShare.map { pct($0 * 100) } ?? "—"); Text("\(s.kicks ?? s.onsets)")
                if s.kickPunchDBMedian != nil { Text(dB(s.kickPunchDBMedian)) }
            }
            .font(.body.monospacedDigit())
        }
        Text("Crest factor: peak over average in each 100 ms while the stem plays; higher means punchier hits, low means flattened by limiting. Kick punch: each kick's first 30 ms over its tail; higher is punchier.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct BandHeatmap: View {
    @EnvironmentObject var model: AppModel
    let a: Analysis
    let t: Analysis.Track

    struct Cell: Identifiable { let x0, x1: Double; let row: Int; let db: Double; var id: String { "\(row)-\(x0)" } }

    /// Columns of at most ~0.5 s, averaged in power.
    var cells: [Cell] {
        let n = a.frameCount
        let per = max(1, Int((Double(n) / 320).rounded(.up)))
        var out: [Cell] = []
        for (r, b) in a.bands.enumerated() {
            guard let row = t.frames.bandsDB[b.id] else { continue }
            var i = 0
            while i < n {
                let j = min(n, i + per)
                var p = 0.0
                for k in i..<j { p += pow(10, (row[k] ?? -120) / 10) }
                out.append(Cell(x0: Double(i) * a.frameS, x1: Double(j) * a.frameS, row: r,
                                db: max(-90, 10 * log10(p / Double(j - i) + 1e-30))))
                i = j
            }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Energy per band over time (dB; brighter is louder)").font(.caption).foregroundStyle(.secondary)
            Chart {
                ForEach(cells) { c in
                    RectangleMark(xStart: .value("Start", c.x0), xEnd: .value("End", c.x1),
                                  yStart: .value("Band", Double(c.row)), yEnd: .value("Band", Double(c.row) + 0.94))
                        .foregroundStyle(by: .value("dB", c.db))
                }
                if let kicks = t.kicks {
                    ForEach(Array(kicks.enumerated()), id: \.offset) { _, k in
                        if let s = k.first ?? nil {
                            RectangleMark(xStart: .value("Kick", s), xEnd: .value("Kick", s + a.durationS / 900),
                                          yStart: .value("Band", Double(a.bands.count) + 0.15), yEnd: .value("Band", Double(a.bands.count) + 0.85))
                                .foregroundStyle(Color.orange)
                        }
                    }
                }
                RuleMark(x: .value("Playhead", model.playhead * a.durationS)).foregroundStyle(Color.accentColor)
            }
            .chartForegroundStyleScale(range: Gradient(colors: [.black, .indigo, .purple, .orange, .yellow]))
            .chartYScale(domain: 0...Double(a.bands.count + (t.kicks != nil ? 1 : 0)))
            .chartYAxis {
                AxisMarks(position: .leading, values: (0..<(a.bands.count + (t.kicks != nil ? 1 : 0))).map { Double($0) + 0.47 }) { v in
                    AxisValueLabel {
                        if let y = v.as(Double.self) { let i = Int(y); Text(i < a.bands.count ? a.bands[i].label : "Kicks") }
                    }
                }
            }
            .chartXScale(domain: 0...a.durationS)
            .chartXAxis { AxisMarks(values: .stride(by: a.durationS > 240 ? 60 : 30)) { v in
                AxisGridLine(); AxisValueLabel { if let x = v.as(Double.self) { Text(timeText(x)) } }
            } }
            .chartLegend(position: .trailing)
            .frame(height: t.kicks != nil ? 190 : 170)
        }
    }
}

struct SpectrumChart: View {
    let t: Analysis.Track
    struct P: Identifiable { let hz: Double; let db: Double; var id: Double { hz } }
    var points: [P] { zip(t.spectrum.hz, t.spectrum.db).compactMap { h, d in d.map { P(hz: h, db: $0) } } }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Long-term spectrum (dB per Hz)").font(.caption).foregroundStyle(.secondary)
            Chart(points) { p in
                LineMark(x: .value("Hz", p.hz), y: .value("dB", p.db)).interpolationMethod(.monotone)
                AreaMark(x: .value("Hz", p.hz), yStart: .value("dB", -120), yEnd: .value("dB", p.db))
                    .foregroundStyle(.blue.opacity(0.12))
            }
            .chartXScale(domain: 20...20000, type: .log)
            .chartYScale(domain: .automatic(includesZero: false))
            .chartXAxis { AxisMarks(values: [20, 60, 120, 400, 1000, 2000, 6000, 12000, 20000]) { v in
                AxisGridLine(); AxisValueLabel { if let x = v.as(Double.self) { Text(x >= 1000 ? "\(Int(x / 1000))k" : "\(Int(x))") } }
            } }
            .frame(height: 150)
        }
    }
}

struct StereoChart: View {
    let a: Analysis
    let t: Analysis.Track
    struct P: Identifiable { let band: String; let kind: String; let v: Double; var id: String { band + kind } }
    var points: [P] {
        a.bands.flatMap { b -> [P] in
            var out: [P] = []
            if let w = t.summary.width[b.id] ?? nil { out.append(P(band: b.label, kind: "Width", v: w)) }
            if let c = t.summary.correlation[b.id] ?? nil { out.append(P(band: b.label, kind: "Correlation", v: c)) }
            return out
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Stereo per band. Correlation: +1 mono-safe, 0 unrelated, below 0 cancels in mono. Width: 0 mono, 0.5 as wide as unrelated channels.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Chart(points) { p in
                BarMark(x: .value("Band", p.band), y: .value("Value", p.v))
                    .foregroundStyle(by: .value("Measure", p.kind))
                    .position(by: .value("Measure", p.kind))
            }
            .chartYScale(domain: -1...1)
            .chartForegroundStyleScale(["Correlation": Color.teal, "Width": Color.purple])
            .chartXScale(domain: a.bands.map(\.label))
            .frame(height: 150)
        }
    }
}

struct PitchChart: View {
    let a: Analysis
    let p: Analysis.Pitch
    let label: String
    struct P: Identifiable { let t: Double; let hz: Double; var id: Double { t } }
    var points: [P] { p.trackHz.enumerated().compactMap { i, v in v.map { P(t: (Double(i) + 0.5) * a.frameS, hz: $0) } } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let lo = p.lowestSustainedHz, let hi = p.highestSustainedHz, p.reliable != false {
                Text("\(label): lowest sustained note **\(p.lowestNote ?? "")** (\(Int(lo)) Hz), highest **\(p.highestNote ?? "")** (\(Int(hi)) Hz). The vocal high-pass can sit just below the lowest note without touching the voice.")
                    .font(.callout)
            } else {
                Text("\(label): the pitch range isn't reliable (the part is voiced only \(pct((p.voicedShare ?? 0) * 100)) of the time, or sings chords), so nothing is decided from it.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Chart {
                ForEach(points) { q in
                    PointMark(x: .value("Time", q.t), y: .value("Hz", q.hz)).symbolSize(4)
                        .foregroundStyle(stemColor[label == "Vocals" ? "vocals" : "backing_vocals"] ?? .pink)
                }
                if let lo = p.lowestSustainedHz, p.reliable != false {
                    RuleMark(y: .value("Lowest", lo)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .bottom, alignment: .leading) { Text("lowest \(p.lowestNote ?? "")").font(.caption2) }
                }
                if let hi = p.highestSustainedHz, p.reliable != false {
                    RuleMark(y: .value("Highest", hi)).lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .leading) { Text("highest \(p.highestNote ?? "")").font(.caption2) }
                }
            }
            .chartXScale(domain: 0...a.durationS)
            .chartYScale(domain: 50...1200, type: .log)
            .chartYAxis { AxisMarks(values: [55, 110, 220, 440, 880]) { v in
                AxisGridLine(); AxisValueLabel { if let x = v.as(Double.self) { Text("\(Int(x)) Hz") } }
            } }
            .chartXAxis { AxisMarks(values: .stride(by: a.durationS > 240 ? 60 : 30)) { v in
                AxisGridLine(); AxisValueLabel { if let x = v.as(Double.self) { Text(timeText(x)) } }
            } }
            .frame(height: 150)
        }
    }
}

// MARK: - Masking

struct MaskingPanel: View {
    @EnvironmentObject var model: AppModel
    let a: Analysis
    @State private var selected: Cell?

    struct Cell: Identifiable, Equatable {
        let pair: String; let a: String; let b: String; let band: String; let bandID: String; let share: Double
        let col: Int; let row: Int
        var id: String { pair + band }
    }

    var columns: [(id: String, label: String)] { a.bands.map { ($0.id, $0.label) } + [(a.focusBand.id, a.focusBand.label)] }

    var pairs: [Analysis.MaskPair] { a.masking.pairs }
    func pairLabel(_ p: Analysis.MaskPair) -> String { "\(Analysis.groupLabel[p.a] ?? p.a) × \(Analysis.groupLabel[p.b] ?? p.b)" }

    /// Row 0 at the top: the chart's y runs upwards, so rows count down from the top.
    var cells: [Cell] {
        pairs.enumerated().flatMap { r, p in
            p.bands.compactMap { id, v -> Cell? in
                guard let col = columns.firstIndex(where: { $0.id == id }) else { return nil }
                return Cell(pair: pairLabel(p), a: p.a, b: p.b, band: a.bandLabel(id), bandID: id, share: v.share * 100,
                            col: col, row: pairs.count - 1 - r)
            }
        }
    }

    var body: some View {
        GroupBox("Masking: where stems fight for the same space") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Per band, the share of the time it is audible in which both stems carry at least 10 % of its energy. Lower is better. Click a cell to see when.")
                    .font(.caption).foregroundStyle(.secondary)
                if cells.isEmpty {
                    Text("No two stems collide.").foregroundStyle(.secondary)
                } else {
                    Chart(cells) { c in
                        RectangleMark(xStart: .value("Band", Double(c.col) + 0.03), xEnd: .value("Band", Double(c.col) + 0.97),
                                      yStart: .value("Pair", Double(c.row) + 0.06), yEnd: .value("Pair", Double(c.row) + 0.94))
                            .foregroundStyle(by: .value("Share", c.share))
                            .opacity(selected == nil || selected == c ? 1 : 0.5)
                            .annotation(position: .overlay) {
                                Text(String(format: "%.0f", c.share)).font(.caption2.monospacedDigit()).foregroundStyle(.white)
                            }
                    }
                    .chartForegroundStyleScale(range: Gradient(colors: [.teal.opacity(0.5), .orange, .red]))
                    .chartXScale(domain: 0...Double(columns.count))
                    .chartYScale(domain: 0...Double(pairs.count))
                    .chartXAxis {
                        AxisMarks(position: .top, values: columns.indices.map { Double($0) + 0.5 }) { v in
                            AxisValueLabel { if let x = v.as(Double.self) { Text(columns[Int(x)].label) } }
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: pairs.indices.map { Double($0) + 0.5 }) { v in
                            AxisValueLabel { if let y = v.as(Double.self) { Text(pairLabel(pairs[pairs.count - 1 - Int(y)])) } }
                        }
                    }
                    .chartLegend(.hidden)
                    .chartOverlay { proxy in
                        GeometryReader { geo in
                            Rectangle().fill(.clear).contentShape(Rectangle())
                                .onTapGesture { p in
                                    guard let frame = proxy.plotFrame else { return }
                                    let o = geo[frame].origin
                                    if let x: Double = proxy.value(atX: p.x - o.x), let y: Double = proxy.value(atY: p.y - o.y) {
                                        selected = cells.first { $0.col == Int(x.rounded(.down)) && $0.row == Int(y.rounded(.down)) }
                                    }
                                }
                        }
                    }
                    .frame(height: CGFloat(pairs.count) * 24 + 26)
                }
                if let c = selected, let band = a.masking.pairs.first(where: { $0.a == c.a && $0.b == c.b })?.bands[c.bandID] {
                    Text("\(c.pair) in \(c.band): \(band.spans.count) stretches, strength \(String(format: "%.2f", band.strength)) (1 = equally loud)")
                        .font(.callout)
                    Chart {
                        ForEach(Array(band.spans.enumerated()), id: \.offset) { _, s in
                            RectangleMark(xStart: .value("Start", s[0]), xEnd: .value("End", max(s[1], s[0] + a.frameS)),
                                          yStart: .value("", 0), yEnd: .value("", 1))
                                .foregroundStyle(Color.red.opacity(0.3 + 0.7 * s[2]))
                        }
                        RuleMark(x: .value("Playhead", model.playhead * a.durationS)).foregroundStyle(Color.accentColor)
                    }
                    .chartXScale(domain: 0...a.durationS)
                    .chartYAxis(.hidden)
                    .chartXAxis { AxisMarks(values: .stride(by: a.durationS > 240 ? 60 : 30)) { v in
                        AxisGridLine(); AxisValueLabel { if let x = v.as(Double.self) { Text(timeText(x)) } }
                    } }
                    .frame(height: 44)
                }
                if let kb = a.masking.kickBass {
                    Text("Kick and bass: on \(pct((kb.collidingShare ?? 0) * 100)) of \(kb.kicks) kicks the bass is within 6 dB of the kick in its band (median \(dB(kb.bassToKickDBMedian))). Lower is better: the kick needs room to punch.")
                        .font(.callout)
                }
            }
            .padding(4)
        }
    }
}
/// "+1.5 dB", "−3.0 dB", "0.0 dB".
func dB(_ v: Double?, signed: Bool, _ digits: Int = 1, unit: String = "dB") -> String {
    guard let v else { return "—" }
    let s = dB(v, digits, unit: unit)
    return signed && v > 0.5 * pow(10, -Double(digits)) ? "+" + s : s
}
