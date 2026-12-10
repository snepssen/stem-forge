import CGtk
import Foundation
import StemForgeKit

// Phase 2: everything the analysis engine measured, readable, as on the Mac
// (Sources/StemForgeMac/AnalysisView.swift). Swift Charts is Apple-only, so
// the charts are drawn with cairo; each figure says which way is better.

let stemRGB: [String: RGB] = [
    "vocals": .pink, "backing_vocals": .purple, "drums": .orange, "bass": .blue, "melodic": .green, "residual": .gray,
]

func timeText(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s.rounded(.down)) % 60) }

/// Maps data to a plot area inside a canvas, with room for axis labels.
struct Plot {
    var x0, x1, y0, y1: Double              // pixel box
    var xMin, xMax, yMin, yMax: Double
    var logX = false, logY = false

    func x(_ v: Double) -> Double {
        let (a, b, t) = logX ? (log10(xMin), log10(xMax), log10(max(v, 1e-9))) : (xMin, xMax, v)
        return x0 + (x1 - x0) * (t - a) / (b - a)
    }
    func y(_ v: Double) -> Double {
        let (a, b, t) = logY ? (log10(yMin), log10(yMax), log10(max(v, 1e-9))) : (yMin, yMax, v)
        return y1 - (y1 - y0) * (min(max(t, a), b) - a) / (b - a)
    }
    func value(atX px: Double) -> Double { xMin + (xMax - xMin) * (px - x0) / (x1 - x0) }

    /// Vertical grid lines with time labels under the plot.
    func timeAxis(_ cr: Cairo, duration: Double) {
        let step = duration > 240 ? 60.0 : 30.0
        var t = 0.0
        while t <= duration + 0.01 {
            line(cr, x(t), y0, x(t), y1, RGB.fg.alpha(0.1))
            text(cr, timeText(t), x(t), y1 + 3, RGB.fg.alpha(0.55), size: 8, align: t == 0 && x0 < 16 ? .left : .center)
            t += step
        }
    }

    func yGrid(_ cr: Cairo, _ values: [Double], label: (Double) -> String, right: Bool = false) {
        for v in values {
            line(cr, x0, y(v), x1, y(v), RGB.fg.alpha(0.1))
            text(cr, label(v), right ? x1 + 4 : x0 - 4, y(v), RGB.fg.alpha(0.55), size: 8, align: right ? .left : .right, middle: true)
        }
    }

    func playhead(_ cr: Cairo, _ t: Double) { line(cr, x(t), y0, x(t), y1, RGB.blue, width: 1.5) }
}

/// Interpolates through colour stops (0…1).
func gradient(_ stops: [RGB], _ f: Double) -> RGB {
    let f = min(max(f, 0), 1) * Double(stops.count - 1)
    let i = min(Int(f), stops.count - 2), t = f - Double(i)
    let a = stops[i], b = stops[i + 1]
    return RGB(r: a.r + (b.r - a.r) * t, g: a.g + (b.g - a.g) * t, b: a.b + (b.b - a.b) * t, a: a.a + (b.a - a.a) * t)
}

let heatStops = [RGB(r: 0, g: 0, b: 0), RGB(r: 0.29, g: 0.0, b: 0.51), RGB(r: 0.6, g: 0.2, b: 0.7), .orange, .yellow]

final class AnalysisPage {
    let widget: Widget
    private let stack = gtk_stack_new()!
    private let progress = progressBar()
    private let progressLabel = label("", ["dim-label"])
    private let failedPage = adw_status_page_new()!
    private let content = vbox(16, [])
    private var playheadCanvases: [Canvas] = []
    private var stemSelection = "mix"
    private var stemBox = vbox(14, [])
    private var maskSelected: (pair: Int, col: Int)?

    init() {
        let running = vbox(12, [progress, progressLabel,
                                label("Measuring every stem: bands, loudness, hits, pitch, stereo, masking, sections, and what lossy encoding does to the mix.", ["dim-label"], wrap: true)])
        gtk_widget_set_size_request(running, 380, -1)
        gtk_widget_set_halign(running, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(running, GTK_ALIGN_CENTER)
        gtk_stack_add_named(typed(stack), running, "running")
        adw_status_page_set_icon_name(typed(failedPage), "dialog-warning-symbolic")
        adw_status_page_set_title(typed(failedPage), "Analysis failed")
        adw_status_page_set_child(typed(failedPage), button("Try Again", ["pill"]) { model.analyze(force: true) })
        gtk_stack_add_named(typed(stack), failedPage, "failed")
        gtk_stack_add_named(typed(stack), scrolled(clamp(margins(content, 18), 1100)), "ready")
        snapshotTargets["analysis"] = content
        let spinner = gtk_spinner_new()!
        gtk_spinner_start(typed(spinner))
        gtk_stack_add_named(typed(stack), spinner, "loading")
        widget = stack
        model.watch(.analysis, .project) { self.refresh() }
        model.watch(.transport) { self.playheadCanvases.forEach { $0.redraw() } }
        refresh()
    }

    private var shownKey: String?

    private func refresh() {
        switch model.analysisState {
        case .running(let stage, let f):
            gtk_stack_set_visible_child_name(typed(stack), "running")
            setFraction(progress, f)
            setText(progressLabel, "\(stage)… \(Int(f * 100)) %")
        case .failed(let m):
            adw_status_page_set_description(typed(failedPage), m)
            gtk_stack_set_visible_child_name(typed(stack), "failed")
        case .none, .ready:
            guard let a = model.analysis else { gtk_stack_set_visible_child_name(typed(stack), "loading"); return }
            gtk_stack_set_visible_child_name(typed(stack), "ready")
            guard shownKey != a.key || gtk_widget_get_first_child(content) == nil else { return }
            shownKey = a.key
            build(a)
        }
    }

    private func build(_ a: Analysis) {
        clear(content)
        playheadCanvases = []
        stemSelection = a.order.first ?? "mix"
        maskSelected = nil
        append(content, songOverview(a), translation(a), stems(a), masking(a))
    }

    private func panel(_ title: String, trailing: String? = nil, _ body: Widget) -> Widget {
        let head = hbox(8, [expand(label(title, ["heading"]), h: true)])
        if let trailing { append(head, label(trailing, ["dim-label", "numeric"])) }
        return vbox(6, [head, css(margins(body, 12), "card")])
    }

    // MARK: Song overview

    private func songOverview(_ a: Analysis) -> Widget {
        let loud: [(Double, Double)] = (a.tracks["mix"]?.frames.lufsShort ?? []).enumerated().compactMap { i, v in v.map { ((Double(i) + 0.5) * a.frameS, $0) } }
        let events = a.events.filter { ["drums", "bass", "mix"].contains($0.stem) }
        let lo = (loud.map(\.1).min() ?? -40).rounded(.down), hi = (loud.map(\.1).max() ?? 0).rounded(.up)
        let yMin = (lo / 10).rounded(.down) * 10, yMax = max((hi / 10).rounded(.up) * 10, yMin + 10)
        let sectionColor: [String: RGB] = ["intro": .gray, "full": RGB(r: 0.36, g: 0.36, b: 0.85), "breakdown": .teal, "outro": RGB.gray.alpha(0.7)]
        var plot = Plot(x0: 14, x1: 0, y0: 38, y1: 0, xMin: 0, xMax: a.durationS, yMin: yMin, yMax: yMax)
        let canvas = Canvas(height: 190) { cr, w, h in
            plot.x1 = w - 40; plot.y1 = h - 16
            // Sections strip
            for s in a.sections {
                let x0 = plot.x(s.start), x1 = plot.x(s.end)
                fillRect(cr, x0, 0, max(1, x1 - x0 - 1), 20, sectionColor[s.kind] ?? RGB(r: 0.36, g: 0.36, b: 0.85))
                cairo_save(cr); cairo_rectangle(cr, x0, 0, max(1, x1 - x0 - 1), 20); cairo_clip(cr)
                text(cr, s.title, x0 + 4, 10, RGB(r: 1, g: 1, b: 1), size: 8, bold: true, middle: true)
                cairo_restore(cr)
            }
            plot.timeAxis(cr, duration: a.durationS)
            plot.yGrid(cr, stride(from: yMin, through: yMax, by: 10).map { $0 }, label: { "\(Int($0))" }, right: true)
            text(cr, "LUFS", w - 2, 22, RGB.fg.alpha(0.55), size: 8, align: .right)
            for e in events {
                let c = e.stem == "mix" ? RGB.gray : stemRGB[e.stem] ?? .gray
                let x = plot.x(e.t)
                line(cr, x, plot.y0, x, plot.y1, c.alpha(0.6), dash: e.kind == "out" || e.kind == "drop" ? 3 : 0)
                set(cr, c)
                let down = e.kind == "in" || e.kind == "rise"
                cairo_move_to(cr, x - 3, plot.y0 - 6); cairo_line_to(cr, x + 3, plot.y0 - 6); cairo_line_to(cr, x, plot.y0)
                cairo_close_path(cr)
                if down { cairo_fill(cr) } else { cairo_set_line_width(cr, 1); cairo_stroke(cr) }
            }
            path(cr, loud.map { (plot.x($0.0), plot.y($0.1)) }, RGB.blue.alpha(0.9), width: 1.5)
            plot.playhead(cr, model.playhead * a.durationS)
        }
        canvas.onPress { x, _ in model.seek(to: min(max(plot.value(atX: x) / a.durationS, 0), 1)) }
        playheadCanvases.append(canvas)
        let legend = hbox(14, [])
        for g in ["drums", "bass"] where a.tracks[g] != nil {
            let l = label("▼ \(Analysis.groupLabel[g] ?? g)", ["caption"])
            append(legend, l)
            tint(l, stemRGB[g]!)
        }
        append(legend, label("▼ comes in, △ drops out; grey: the whole mix rises or drops by 6 dB or more. Click to move the playhead.", ["caption", "dim-label"], wrap: true))
        let m = a.tracks["mix"]?.summary
        let trailing = m.map { "\(dB($0.lufsIntegrated, unit: "LUFS")) integrated · range \(dB($0.lraLU, unit: "LU")) · true peak \(dB($0.truePeakDBTP, 2, unit: "dBTP"))" }
        return panel("Song", trailing: trailing, vbox(6, [canvas.widget, legend]))
    }

    // MARK: Translation

    private func metric(_ title: String, _ value: String, _ note: String, _ detail: String?) -> Widget {
        let b = vbox(3, [label(title, ["heading"]), label(value, ["sf-big", "numeric"]), label(note, ["caption", "dim-label"], wrap: true)])
        if let detail, !detail.isEmpty { append(b, label(detail, ["caption"], wrap: true)) }
        gtk_widget_set_hexpand(b, 1)
        return b
    }

    /// Bars per band. From zero downwards, or (fromFloor) up from the floor.
    private func bandBars(_ title: String, _ values: [(String, Double)], domain: (Double, Double), color: RGB, fromFloor: Bool = false) -> Widget {
        let canvas = Canvas(height: 110) { cr, w, h in
            let plot = Plot(x0: 4, x1: w - 30, y0: 14, y1: h - 18, xMin: 0, xMax: Double(max(values.count, 1)), yMin: domain.0, yMax: domain.1)
            let ticks = stride(from: domain.1, through: domain.0, by: (domain.0 - domain.1) / 3).map { $0 }
            plot.yGrid(cr, ticks, label: { "\(Int($0))" }, right: true)
            for (i, v) in values.enumerated() {
                let xa = plot.x(Double(i) + 0.12), xb = plot.x(Double(i) + 0.88)
                let base = fromFloor ? domain.0 : 0
                let clamped = min(max(v.1, domain.0), domain.1)
                let ya = plot.y(base), yb = plot.y(clamped)
                fillRect(cr, xa, min(ya, yb), xb - xa, max(2, abs(yb - ya)), color.alpha(0.85))
                text(cr, dB(v.1), (xa + xb) / 2, fromFloor ? min(ya, yb) - 12 : max(ya, yb) + 1, RGB.fg.alpha(0.6), size: 7.5, align: .center)
                text(cr, v.0, (xa + xb) / 2, h - 14, RGB.fg.alpha(0.6), size: 8, align: .center)
            }
        }
        return vbox(4, [label(title, ["caption", "dim-label"]), canvas.widget])
    }

    private func bandValues(_ a: Analysis, _ d: [String: Double?]) -> [(String, Double)] {
        a.bands.compactMap { b in (d[b.id] ?? nil).map { (b.label, $0) } }
    }

    private func translation(_ a: Analysis) -> Widget {
        let parts = a.order.filter { $0 != "mix" && $0 != "residual" }.compactMap { g -> String? in
            guard let v = a.translation.stems[g]?.subShareOfBass, (a.tracks[g]?.summary.bandShare["sub"] ?? 0) ?? 0 > 0.5
                    || (a.tracks[g]?.summary.bandShare["bass"] ?? 0) ?? 0 > 5 else { return nil }
            return "\(Analysis.groupLabel[g] ?? g) \(pct(v))"
        }
        let metrics = hbox(24, [
            metric("Sub-only bass", pct(a.translation.subShareOfBass),
                   "of the mix's bass energy (20–120 Hz) sits below 60 Hz, where phones, laptops and small Bluetooth speakers play nothing. Lower is better for small speakers.",
                   parts.isEmpty ? nil : "By stem: " + parts.joined(separator: ", ")),
            metric("Mono fold", dB(a.translation.monoFold.overallDB),
                   "lost when the stereo mix plays on one speaker, as on a phone. 0 dB loses nothing; −3 dB means the channels are unrelated. Closer to 0 is better.", nil),
        ])
        gtk_box_set_homogeneous(typed(metrics), 1)
        let box = vbox(14, [metrics, bandBars("Mono fold per band (dB lost, closer to 0 is better)", bandValues(a, a.translation.monoFold.bandsDB),
                                              domain: (-6, 0), color: .blue),
                            gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)])
        if let codecs = a.translation.codec {
            for c in codecs { append(box, codecRow(a, c)) }
        } else {
            append(box, label("ⓘ Codec damage was not measured: no ffmpeg found. Stem Forge runs your own copy (Components → Tools).", ["dim-label"], wrap: true))
        }
        return panel("How it survives bad playback", box)
    }

    private func codecRow(_ a: Analysis, _ c: Analysis.Codec) -> Widget {
        let head = hbox(10, [label(c.label, ["heading"]),
                             label(c.available ? "codec noise \(dB(c.damageDB)) below the music in 400 Hz–12 kHz (lower is better)" : "not measured: \(c.reason ?? "")", ["dim-label"], wrap: true)])
        guard c.available else { return head }
        let bars = bandBars("Noise the codec adds, per band (dB below the music; shorter bars are better)",
                            a.bands.compactMap { b in ((c.bandNoiseDB ?? [:])[b.id] ?? nil).map { (b.label, $0) } },
                            domain: (-45, 0), color: .orange, fromFloor: true)
        gtk_widget_set_hexpand(bars, 1)
        let grid = gtk_grid_new()!
        gtk_grid_set_column_spacing(typed(grid), 10)
        gtk_grid_set_row_spacing(typed(grid), 4)
        let rows: [(String, String)] = [
            ("Top end kept up to", c.cutoffHz.map { String(format: "%.1f kHz", $0 / 1000) } ?? "—"),
            ("Air (12 kHz+) change", dB(((c.bandChangeDB ?? [:])["air"] ?? nil))),
            ("Hits smeared (pre-echo)", c.preEchoShare.map { pct($0 * 100) } ?? "—"),
            ("Hit peaks change", dB(c.transientLossDBMedian)),
            ("True peak after encoding", dB(c.truePeakDBTP, 2, unit: "dBTP")),
            ("Overshoot", dB(c.truePeakOvershootDB, 2)),
        ]
        for (i, r) in rows.enumerated() {
            gtk_grid_attach(typed(grid), label(r.0, ["caption", "dim-label"]), 0, Int32(i), 1, 1)
            gtk_grid_attach(typed(grid), label(r.1, ["caption", "numeric"]), 1, Int32(i), 1, 1)
        }
        gtk_widget_set_size_request(grid, 250, -1)
        return vbox(6, [head, hbox(24, [bars, grid])])
    }

    // MARK: One stem at a time

    private func stems(_ a: Analysis) -> Widget {
        let names = a.order.map { Analysis.groupLabel[$0] ?? $0 }
        let picker = Segmented(names, selected: a.order.firstIndex(of: stemSelection) ?? 0) { i in
            self.stemSelection = a.order[i]
            self.fillStem(a)
        }
        stemBox = vbox(14, [])
        fillStem(a)
        return panel("Stems", vbox(14, [picker.widget, stemBox]))
    }

    private func fillStem(_ a: Analysis) {
        clear(stemBox)
        playheadCanvases = playheadCanvases.filter { gtk_widget_get_parent($0.widget) != nil && gtk_widget_get_root($0.widget) != nil }
        guard let t = a.tracks[stemSelection] else { return }
        let s = t.summary
        let grid = gtk_grid_new()!
        gtk_grid_set_column_spacing(typed(grid), 18)
        var cols: [(String, String)] = [("Loudness", dB(s.lufsIntegrated, unit: "LUFS")), ("Range", dB(s.lraLU, unit: "LU")),
                                        ("Crest factor", dB(s.crestMedianDB)), ("Plays", s.activeShare.map { pct($0 * 100) } ?? "—"),
                                        (s.kicks != nil ? "Kicks" : "Onsets", "\(s.kicks ?? s.onsets)")]
        if s.kickPunchDBMedian != nil { cols.append(("Kick punch", dB(s.kickPunchDBMedian))) }
        for (i, c) in cols.enumerated() {
            gtk_grid_attach(typed(grid), label(c.0, ["caption", "dim-label"]), Int32(i), 0, 1, 1)
            gtk_grid_attach(typed(grid), label(c.1, ["numeric"]), Int32(i), 1, 1, 1)
        }
        append(stemBox, grid, label("Crest factor: peak over average in each 100 ms while the stem plays; higher means punchier hits, low means flattened by limiting. Kick punch: each kick's first 30 ms over its tail; higher is punchier.", ["caption", "dim-label"], wrap: true))
        append(stemBox, heatmap(a, t))
        let pair = hbox(24, [expand(spectrum(t), h: true), expand(stereo(a, t), h: true)])
        gtk_box_set_homogeneous(typed(pair), 1)
        append(stemBox, pair)
        if let p = a.pitch[stemSelection] { append(stemBox, pitch(a, p, t.label)) }
    }

    private func heatmap(_ a: Analysis, _ t: Analysis.Track) -> Widget {
        let n = a.frameCount
        let per = max(1, Int((Double(n) / 320).rounded(.up)))
        var cells: [(x0: Double, x1: Double, row: Int, db: Double)] = []
        for (r, b) in a.bands.enumerated() {
            guard let row = t.frames.bandsDB[b.id] else { continue }
            var i = 0
            while i < n {
                let j = min(n, i + per)
                var p = 0.0
                for k in i..<j where k < row.count { p += pow(10, (row[k] ?? -120) / 10) }
                cells.append((Double(i) * a.frameS, Double(j) * a.frameS, r, max(-90, 10 * log10(p / Double(j - i) + 1e-30))))
                i = j
            }
        }
        // 60 dB of range under the loudest cell, as a meter would show it.
        let hi = cells.map(\.db).max() ?? 0, lo = hi - 60
        let rows = a.bands.count + (t.kicks != nil ? 1 : 0)
        let kicks = (t.kicks ?? []).compactMap { $0.first ?? nil }
        var plot = Plot(x0: 62, x1: 0, y0: 0, y1: 0, xMin: 0, xMax: a.durationS, yMin: 0, yMax: Double(rows))
        let canvas = Canvas(height: Int32(rows * 22 + 22)) { cr, w, h in
            plot.x1 = w - 6; plot.y1 = h - 16
            let rh = (plot.y1 - plot.y0) / Double(rows)
            for c in cells {
                let yy = plot.y1 - Double(c.row + 1) * rh
                fillRect(cr, plot.x(c.x0), yy + 1, plot.x(c.x1) - plot.x(c.x0) + 0.5, rh - 2, gradient(heatStops, (c.db - lo) / max(hi - lo, 1)))
            }
            for (r, b) in a.bands.enumerated() {
                text(cr, b.label, plot.x0 - 6, plot.y1 - (Double(r) + 0.5) * rh, RGB.fg.alpha(0.6), size: 8, align: .right, middle: true)
            }
            if t.kicks != nil {
                let y = plot.y0
                text(cr, "Kicks", plot.x0 - 6, y + rh / 2, RGB.fg.alpha(0.6), size: 8, align: .right, middle: true)
                for k in kicks { fillRect(cr, plot.x(k), y + rh * 0.15, max(1, plot.x(k + a.durationS / 900) - plot.x(k)), rh * 0.7, .orange) }
            }
            plot.timeAxis(cr, duration: a.durationS)
            plot.playhead(cr, model.playhead * a.durationS)
        }
        canvas.onPress { x, _ in model.seek(to: min(max(plot.value(atX: x) / a.durationS, 0), 1)) }
        playheadCanvases.append(canvas)
        return vbox(4, [label("Energy per band over time (dB; brighter is louder)", ["caption", "dim-label"]), canvas.widget])
    }

    private func spectrum(_ t: Analysis.Track) -> Widget {
        let pts = zip(t.spectrum.hz, t.spectrum.db).compactMap { h, d in d.map { (h, $0) } }.filter { $0.0 >= 20 && $0.0 <= 20000 }
        let lo = ((pts.map(\.1).min() ?? -100) / 10).rounded(.down) * 10, hi = ((pts.map(\.1).max() ?? 0) / 10).rounded(.up) * 10
        let canvas = Canvas(height: 160) { cr, w, h in
            let plot = Plot(x0: 10, x1: w - 30, y0: 4, y1: h - 16, xMin: 20, xMax: 20000, yMin: lo, yMax: max(hi, lo + 10), logX: true)
            for f in [20.0, 60, 120, 400, 1000, 2000, 6000, 12000, 20000] {
                line(cr, plot.x(f), plot.y0, plot.x(f), plot.y1, RGB.fg.alpha(0.1))
                text(cr, f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))", plot.x(f), plot.y1 + 3, RGB.fg.alpha(0.55), size: 8, align: .center)
            }
            plot.yGrid(cr, stride(from: lo, through: hi, by: max(10, ((hi - lo) / 40).rounded(.up) * 10)).map { $0 }, label: { "\(Int($0))" }, right: true)
            path(cr, pts.map { (plot.x($0.0), plot.y($0.1)) }, RGB.blue, width: 1.5, fillTo: plot.y1, fill: RGB.blue.alpha(0.12))
        }
        return vbox(4, [label("Long-term spectrum (dB per Hz)", ["caption", "dim-label"]), canvas.widget])
    }

    private func stereo(_ a: Analysis, _ t: Analysis.Track) -> Widget {
        let bands = a.bands.map { b in (b.label, (t.summary.width[b.id] ?? nil), (t.summary.correlation[b.id] ?? nil)) }
        let canvas = Canvas(height: 160) { cr, w, h in
            let plot = Plot(x0: 4, x1: w - 26, y0: 6, y1: h - 16, xMin: 0, xMax: Double(bands.count), yMin: -1, yMax: 1)
            plot.yGrid(cr, [-1, -0.5, 0, 0.5, 1], label: { String(format: "%g", $0) }, right: true)
            for (i, b) in bands.enumerated() {
                let xa = plot.x(Double(i) + 0.15), xm = plot.x(Double(i) + 0.5), xb = plot.x(Double(i) + 0.85)
                if let c = b.2 { let y = plot.y(c); fillRect(cr, xa, min(y, plot.y(0)), xm - xa - 1, max(1, abs(y - plot.y(0))), .teal) }
                if let wv = b.1 { let y = plot.y(wv); fillRect(cr, xm, min(y, plot.y(0)), xb - xm - 1, max(1, abs(y - plot.y(0))), .purple) }
                text(cr, b.0, xm, h - 14, RGB.fg.alpha(0.6), size: 7.5, align: .center)
            }
        }
        let legend = hbox(10, [tinted(label("■ Correlation", ["caption"]), .teal), tinted(label("■ Width", ["caption"]), .purple)])
        return vbox(4, [label("Stereo per band. Correlation: +1 mono-safe, 0 unrelated, below 0 cancels in mono. Width: 0 mono, 0.5 as wide as unrelated channels.", ["caption", "dim-label"], wrap: true),
                        canvas.widget, legend])
    }

    private func pitch(_ a: Analysis, _ p: Analysis.Pitch, _ name: String) -> Widget {
        let pts: [(Double, Double)] = p.trackHz.enumerated().compactMap { i, v in v.map { ((Double(i) + 0.5) * a.frameS, $0) } }
        let reliable = p.reliable != false
        let color = stemRGB[name == "Vocals" ? "vocals" : "backing_vocals"] ?? .pink
        let canvas = Canvas(height: 160) { cr, w, h in
            let plot = Plot(x0: 46, x1: w - 6, y0: 4, y1: h - 16, xMin: 0, xMax: a.durationS, yMin: 50, yMax: 1200, logY: true)
            plot.timeAxis(cr, duration: a.durationS)
            plot.yGrid(cr, [55, 110, 220, 440, 880], label: { "\(Int($0)) Hz" })
            set(cr, color)
            for q in pts { cairo_rectangle(cr, plot.x(q.0) - 0.8, plot.y(q.1) - 0.8, 1.6, 1.6) }
            cairo_fill(cr)
            if reliable, let lo = p.lowestSustainedHz {
                line(cr, plot.x0, plot.y(lo), plot.x1, plot.y(lo), RGB.fg.alpha(0.7), dash: 4)
                text(cr, "lowest \(p.lowestNote ?? "")", plot.x0 + 4, plot.y(lo) + 2, RGB.fg.alpha(0.7), size: 7.5)
            }
            if reliable, let hi = p.highestSustainedHz {
                line(cr, plot.x0, plot.y(hi), plot.x1, plot.y(hi), RGB.fg.alpha(0.7), dash: 4)
                text(cr, "highest \(p.highestNote ?? "")", plot.x0 + 4, plot.y(hi) - 12, RGB.fg.alpha(0.7), size: 7.5)
            }
        }
        let note: Widget
        if let lo = p.lowestSustainedHz, let hi = p.highestSustainedHz, reliable {
            note = label("", [], wrap: true)
            gtk_label_set_markup(typed(note), "\(esc(name)): lowest sustained note <b>\(esc(p.lowestNote ?? ""))</b> (\(Int(lo)) Hz), highest <b>\(esc(p.highestNote ?? ""))</b> (\(Int(hi)) Hz). The vocal high-pass can sit just below the lowest note without touching the voice.")
        } else {
            note = label("\(name): the pitch range isn't reliable (the part is voiced only \(pct((p.voicedShare ?? 0) * 100)) of the time, or sings chords), so nothing is decided from it.", ["dim-label"], wrap: true)
        }
        return vbox(4, [note, canvas.widget])
    }

    // MARK: Masking

    private func masking(_ a: Analysis) -> Widget {
        let columns: [(id: String, label: String)] = a.bands.map { ($0.id, $0.label) } + [(a.focusBand.id, a.focusBand.label)]
        let pairs = a.masking.pairs
        func pairLabel(_ p: Analysis.MaskPair) -> String { "\(Analysis.groupLabel[p.a] ?? p.a) × \(Analysis.groupLabel[p.b] ?? p.b)" }
        let shares = pairs.flatMap { $0.bands.values.map { $0.share * 100 } }
        let lo = shares.min() ?? 0, hi = shares.max() ?? 1
        let stops = [RGB.teal.alpha(0.5), .orange, .red]
        let box = vbox(8, [label("Per band, the share of the time it is audible in which both stems carry at least 10 % of its energy. Lower is better. Click a cell to see when.", ["caption", "dim-label"], wrap: true)])
        guard !shares.isEmpty else {
            append(box, label("No two stems collide.", ["dim-label"]))
            return panel("Masking: where stems fight for the same space", box)
        }
        let detail = vbox(6, [])
        let leftW = 190.0
        var geom = (x0: leftW, cw: 1.0, rh: 24.0, top: 18.0)
        let grid = Canvas(height: Int32(pairs.count * 24 + 22)) { cr, w, _ in
            geom.cw = (w - geom.x0) / Double(columns.count)
            for (ci, c) in columns.enumerated() {
                text(cr, c.label, geom.x0 + (Double(ci) + 0.5) * geom.cw, 2, RGB.fg.alpha(0.6), size: 8, align: .center)
            }
            for (r, p) in pairs.enumerated() {
                let y = geom.top + Double(r) * geom.rh
                text(cr, pairLabel(p), geom.x0 - 8, y + geom.rh / 2, RGB.fg.alpha(0.75), size: 8.5, align: .right, middle: true)
                for (id, v) in p.bands {
                    guard let ci = columns.firstIndex(where: { $0.id == id }) else { continue }
                    let s = v.share * 100
                    let selected = self.maskSelected.map { $0.pair == r && $0.col == ci } ?? true
                    var c = gradient(stops, (s - lo) / max(hi - lo, 1))
                    if !selected { c = c.alpha(c.a * 0.5) }
                    roundRect(cr, geom.x0 + Double(ci) * geom.cw + 1.5, y + 1.5, geom.cw - 3, geom.rh - 3, 3, c)
                    text(cr, String(format: "%.0f", s), geom.x0 + (Double(ci) + 0.5) * geom.cw, y + geom.rh / 2, RGB(r: 1, g: 1, b: 1), size: 8, align: .center, middle: true)
                }
            }
        }
        func showDetail() {
            clear(detail)
            guard let sel = maskSelected, sel.pair < pairs.count, sel.col < columns.count,
                  let band = pairs[sel.pair].bands[columns[sel.col].id] else { return }
            append(detail, label("\(pairLabel(pairs[sel.pair])) in \(a.bandLabel(columns[sel.col].id)): \(band.spans.count) stretches, strength \(String(format: "%.2f", band.strength)) (1 = equally loud)", [], wrap: true))
            var plot = Plot(x0: 8, x1: 0, y0: 0, y1: 0, xMin: 0, xMax: a.durationS, yMin: 0, yMax: 1)
            let spans = Canvas(height: 46) { cr, w, h in
                plot.x1 = w - 8; plot.y1 = h - 16
                for s in band.spans where s.count >= 3 {
                    fillRect(cr, plot.x(s[0]), plot.y0, max(1, plot.x(max(s[1], s[0] + a.frameS)) - plot.x(s[0])), plot.y1 - plot.y0, RGB.red.alpha(0.3 + 0.7 * s[2]))
                }
                plot.timeAxis(cr, duration: a.durationS)
                plot.playhead(cr, model.playhead * a.durationS)
            }
            spans.onPress { x, _ in model.seek(to: min(max(plot.value(atX: x) / a.durationS, 0), 1)) }
            self.playheadCanvases.append(spans)
            append(detail, spans.widget)
        }
        grid.onPress { x, y in
            let ci = Int((x - geom.x0) / geom.cw), r = Int((y - geom.top) / geom.rh)
            guard x >= geom.x0, y >= geom.top, r < pairs.count, ci < columns.count, pairs[r].bands[columns[ci].id] != nil else { return }
            self.maskSelected = (r, ci)
            grid.redraw()
            showDetail()
        }
        append(box, grid.widget, detail)
        if let kb = a.masking.kickBass {
            append(box, label("Kick and bass: on \(pct((kb.collidingShare ?? 0) * 100)) of \(kb.kicks) kicks the bass is within 6 dB of the kick in its band (median \(dB(kb.bassToKickDBMedian))). Lower is better: the kick needs room to punch.", [], wrap: true))
        }
        return panel("Masking: where stems fight for the same space", box)
    }
}

/// Text for Pango markup.
func esc(_ s: String) -> String {
    let p = g_markup_escape_text(s, -1)!
    defer { g_free(p) }
    return String(cString: p)
}

/// Colours a label's text.
func tint(_ l: Widget, _ c: RGB) {
    let text = String(cString: gtk_label_get_text(typed(l)))
    gtk_label_set_markup(typed(l), String(format: "<span foreground=\"#%02x%02x%02x\">%@</span>", Int(c.r * 255), Int(c.g * 255), Int(c.b * 255), esc(text)))
}

func tinted(_ l: Widget, _ c: RGB) -> Widget { tint(l, c); return l }
