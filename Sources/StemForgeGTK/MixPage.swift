import CGtk
import Foundation
import StemForgeKit

// Phase 4: the tuning desk, as on the Mac (MixView, Desk and Inspector).
// Transport and a loudness-matched A/B on top, the song's waveform with its
// sections, the mixer, the decision log (a click shows the control a line
// changed) and the inspector for the selected stem or the master.

extension Model {
    func reveal(_ d: MixDecision) {
        guard d.control != "none", d.target == "master" || groups.contains(d.target) else { return }
        pendingReveal = RevealRequest(target: d.target, section: Self.section(of: d.control))
        select(d.target)
    }
}

nonisolated(unsafe) var pendingRevealStore: RevealRequest?
extension Model {
    var pendingReveal: RevealRequest? {
        get { pendingRevealStore }
        set { pendingRevealStore = newValue }
    }
}

func panText(_ p: Double) -> String {
    abs(p) < 0.005 ? "centre" : "\(Int((abs(p) * 100).rounded())) % \(p < 0 ? "left" : "right")"
}

private var duration: Double { Double(model.project?.file.frames ?? 0) / (model.project?.file.sampleRate ?? 48000) }

/// A toggle button showing `active`; `body` gets the new state.
func toggle(_ text: String, _ active: Bool, _ body: @escaping (Bool) -> Void) -> Widget {
    let b = gtk_toggle_button_new_with_label(text)!
    gtk_toggle_button_set_active(typed(b), active ? 1 : 0)
    on(b, "toggled") { body(gtk_toggle_button_get_active(typed(b)) != 0) }
    return b
}

/// Copies `text` on a right click.
func copyOnRightClick(_ w: Widget, _ text: String) {
    let g = gtk_gesture_click_new()!
    gtk_gesture_single_set_button(g, 3)
    typealias Pressed = @convention(c) (UnsafeMutableRawPointer?, Int32, Double, Double, UnsafeMutableRawPointer?) -> Void
    let h: Pressed = { _, _, _, _, data in (closure(data) as (() -> Void)?)?() }
    connect(UnsafeMutableRawPointer(g), "pressed", unsafeBitCast(h, to: GCallback.self), {
        gdk_clipboard_set_text(gtk_widget_get_clipboard(w), text)
        toast("Copied")
    })
    gtk_widget_add_controller(w, g)
}

/// One parameter: a label, a slider (logarithmic for frequencies and
/// times) and a field to type the value.
final class ParamRow {
    let widget: Widget
    private let scale: Widget
    private let spin: Widget
    private var quiet = false
    private let get: () -> Double
    private let log: Bool

    init(_ title: String, range: ClosedRange<Double>, unit: String = "", log: Bool = false, digits: Int = 1, help: String? = nil,
         get: @escaping () -> Double, set: @escaping (Double) -> Void) {
        self.get = get
        self.log = log
        let lo = log ? Foundation.log(range.lowerBound) : range.lowerBound, hi = log ? Foundation.log(range.upperBound) : range.upperBound
        scale = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, lo, hi, (hi - lo) / 1000)!
        gtk_scale_set_draw_value(typed(scale), 0)
        gtk_widget_set_hexpand(scale, 1)
        let step = pow(10, -Double(digits))
        spin = gtk_spin_button_new_with_range(range.lowerBound, range.upperBound, step)!
        gtk_spin_button_set_digits(typed(spin), guint(digits))
        gtk_widget_set_size_request(spin, 92, -1)
        let name = label(title)
        gtk_label_set_xalign(typed(name), 0)
        gtk_widget_set_size_request(name, 96, -1)
        let u = label(unit, ["caption", "dim-label"])
        gtk_label_set_xalign(typed(u), 0)
        gtk_widget_set_size_request(u, 32, -1)
        widget = hbox(8, [name, scale, spin, u])
        tooltip(widget, help ?? title)
        sync()
        on(scale, "value-changed") {
            guard !self.quiet else { return }
            var v = gtk_range_get_value(typed(self.scale))
            if log {
                let x = exp(v)
                v = x >= 1000 ? (x / 10).rounded() * 10 : x >= 100 ? x.rounded() : (x * 10).rounded() / 10
            }
            set(min(range.upperBound, max(range.lowerBound, v)))
            self.sync(skipScale: true)
        }
        on(spin, "value-changed") {
            guard !self.quiet else { return }
            set(gtk_spin_button_get_value(typed(self.spin)))
            self.sync(skipSpin: true)
        }
    }

    /// Shows the model's value without calling back.
    func sync(skipScale: Bool = false, skipSpin: Bool = false) {
        quiet = true
        let v = get()
        if !skipScale { gtk_range_set_value(typed(scale), log ? Foundation.log(max(v, 1e-9)) : v) }
        if !skipSpin, abs(gtk_spin_button_get_value(typed(spin)) - v) > 1e-9 { gtk_spin_button_set_value(typed(spin), v) }
        quiet = false
    }
}

final class MixPage {
    let widget: Widget
    private let stack = gtk_stack_new()!
    private let noMix = adw_status_page_new()!
    private let noMixBody = vbox(10, [])
    private let runningBar = progressBar()
    private let runningLabel = label("", ["dim-label"])
    private let desk: Desk

    init() {
        adw_status_page_set_icon_name(typed(noMix), "audio-speakers-symbolic")
        adw_status_page_set_title(typed(noMix), "No Mix Yet")
        adw_status_page_set_child(typed(noMix), noMixBody)
        gtk_stack_add_named(typed(stack), noMix, "none")
        let running = vbox(6, [runningBar, runningLabel])
        gtk_widget_set_size_request(running, 480, -1)
        gtk_widget_set_halign(running, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(running, GTK_ALIGN_CENTER)
        gtk_stack_add_named(typed(stack), running, "running")
        desk = Desk()
        gtk_stack_add_named(typed(stack), desk.widget, "desk")
        widget = stack
        model.watch(.mix, .analysis, .project) { self.refresh() }
        refresh()
    }

    private func refresh() {
        if model.mix != nil {
            gtk_stack_set_visible_child_name(typed(stack), "desk")
        } else if case .running(let stage, let f) = model.mixState {
            setFraction(runningBar, f)
            setText(runningLabel, stage)
            gtk_stack_set_visible_child_name(typed(stack), "running")
        } else {
            fillNoMix()
            gtk_stack_set_visible_child_name(typed(stack), "none")
        }
    }

    private func fillNoMix() {
        clear(noMixBody)
        let about = label("Auto-Mix reads this song's analysis and decides, stem by stem, what helps it on phones, laptops, car speakers and YouTube, and explains every decision. Then tune anything here. Or start from the stems as they are and mix by hand.", [], wrap: true)
        gtk_label_set_justify(typed(about), GTK_JUSTIFY_CENTER)
        gtk_widget_set_size_request(about, 520, -1)
        let profiles = model.profiles
        let target = dropDown(profiles.map { "\($0.name)  (\(dB($0.integratedLUFS, unit: "LUFS")), \(dB($0.truePeakDBTP, unit: "dBTP")))" },
                              selected: profiles.firstIndex { $0.id == model.prefs.profileID } ?? 0) { i in model.setTarget(profiles[i].id) }
        gtk_widget_set_halign(target, GTK_ALIGN_CENTER)
        append(noMixBody, about, target)
        if case .failed(let m) = model.mixState { append(noMixBody, css(label(m, [], wrap: true, select: true), "error")) }
        if model.analysisState != .ready { append(noMixBody, label("The analysis is still running; both need it.", ["dim-label"])) }
        let auto = button("Auto-Mix", ["pill", "suggested-action"]) { model.autoMix() }
        let hand = button("Mix by Hand", ["pill"]) { model.startByHand() }
        sensitive(auto, model.canAutoMix)
        sensitive(hand, model.canAutoMix)
        let buttons = hbox(12, [auto, hand])
        gtk_widget_set_halign(buttons, GTK_ALIGN_CENTER)
        gtk_widget_set_margin_top(buttons, 8)
        append(noMixBody, buttons)
    }
}

// MARK: - The desk

final class Desk {
    private(set) var widget: Widget!
    private let progressRow: Widget
    private let progress = progressBar()
    private let progressLabel = label("", ["caption", "dim-label"])

    init() {
        let transport = TransportBar()
        let wave = Waveform()
        let mixer = Mixer()
        let why = DecisionPanel()
        let inspector = Inspector()
        gtk_widget_set_size_request(progress, 240, -1)
        gtk_widget_set_valign(progress, GTK_ALIGN_CENTER)
        progressRow = margins(hbox(8, [progress, progressLabel]), 0)
        gtk_widget_set_margin_start(progressRow, 12)
        gtk_widget_set_margin_top(progressRow, 6)

        let left = gtk_paned_new(GTK_ORIENTATION_VERTICAL)!
        gtk_paned_set_start_child(typed(left), mixer.widget)
        gtk_paned_set_end_child(typed(left), why.widget)
        gtk_paned_set_position(typed(left), 345)
        gtk_paned_set_shrink_start_child(typed(left), 0)
        gtk_paned_set_shrink_end_child(typed(left), 0)
        gtk_widget_set_size_request(left, 470, -1)
        let split = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        gtk_paned_set_start_child(typed(split), left)
        gtk_paned_set_end_child(typed(split), inspector.widget)
        gtk_paned_set_resize_end_child(typed(split), 0)
        gtk_paned_set_shrink_start_child(typed(split), 0)
        gtk_paned_set_shrink_end_child(typed(split), 0)
        gtk_widget_set_vexpand(split, 1)
        onNotify(split, "max-position") {
            // The inspector starts at ~480 px wide.
            let w = gtk_widget_get_width(split)
            if w > 0, gtk_paned_get_position(typed(split)) == 0 || !self.placed { gtk_paned_set_position(typed(split), max(470, w - 500)); self.placed = true }
        }
        let waveBox: Widget = wave.widget
        gtk_widget_set_margin_start(waveBox, 12)
        gtk_widget_set_margin_end(waveBox, 12)
        gtk_widget_set_margin_bottom(waveBox, 8)
        widget = vbox(0, [progressRow, transport.widget, waveBox, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!, split])
        snapshotTargets["mix"] = widget
        model.watch(.mix) { self.refresh() }
        refresh()
    }

    private var placed = false

    private func refresh() {
        if case .running(let stage, let f) = model.mixState {
            visible(progressRow, true)
            setFraction(progress, f)
            setText(progressLabel, stage)
        } else {
            visible(progressRow, false)
        }
    }
}

// MARK: Transport and A/B

final class TransportBar {
    let widget: Widget
    private let play = gtk_button_new_from_icon_name("media-playback-start-symbolic")!
    private let time = label("", ["numeric", "dim-label"])
    private let listen = Segmented(["Processed", "Original", "Codec"], selected: 0) { i in
        model.setListen([ListenSource.processed, .original, .codec][i])
    }
    private let codecStatus = hbox(4, [])
    private let caption = label("", ["caption", "dim-label"], wrap: true)
    private let measuring = hbox(4, [])

    init() {
        css(play, "flat", "circular")
        on(play, "clicked") { model.togglePlay() }
        gtk_widget_set_size_request(time, 92, -1)
        gtk_label_set_xalign(typed(time), 0)
        tooltip(listen.widget, "A/B at matched loudness: the mix, the stems as they came, or the mix after a lossy encode (Ctrl+Alt+1, 2, 3; Ctrl+Alt+B switches)")
        let codecs = CodecPreview.codecs
        let codec = dropDown(codecs.map(\.name), selected: codecs.firstIndex { $0.id == model.prefs.codecID } ?? 0) { i in model.setCodec(codecs[i].id) }
        tooltip(codec, "The codec the Codec side plays: the processed master encoded and decoded with your ffmpeg")
        let sims = MonitorSim.all
        let sim = dropDown(sims.map(\.name), selected: sims.firstIndex { $0.id == model.prefs.simID } ?? 0) { i in
            model.setSim(sims[i].id)
        }
        tooltip(sim, "Playback simulation, for listening only (never exported)")
        onNotify(sim, "selected") {
            let s = sims[Int(gtk_drop_down_get_selected(typed(sim)))]
            tooltip(sim, "Playback simulation, for listening only (never exported): \(s.about)")
        }
        let spinner = gtk_spinner_new()!
        gtk_spinner_start(typed(spinner))
        append(measuring, spinner, label("Measuring…", ["caption", "dim-label"]))
        let top = hbox(12, [play, time, listen.widget, codec, codecStatus, spacer(), label("Playback", ["dim-label"]), sim])
        let bottom = hbox(6, [caption, measuring, spacer()])
        gtk_label_set_xalign(typed(caption), 0)
        widget = vbox(4, [top, bottom])
        gtk_widget_set_margin_start(widget, 12)
        gtk_widget_set_margin_end(widget, 12)
        gtk_widget_set_margin_top(widget, 8)
        gtk_widget_set_margin_bottom(widget, 8)
        model.watch(.transport, .listen, .codec, .mix, .mixEdited) { self.refresh() }
        refresh()
    }

    private func refresh() {
        gtk_button_set_icon_name(typed(play), model.playing ? "media-playback-stop-symbolic" : "media-playback-start-symbolic")
        tooltip(play, model.playing ? "Stop (Space)" : "Play (Space)")
        setText(time, "\(timeText(model.playhead * duration)) / \(timeText(duration))")
        listen.select([ListenSource.processed, .original, .codec].firstIndex(of: model.listen) ?? 0)
        visible(measuring, model.measuring)
        setText(caption, captionText)
        clear(codecStatus)
        switch model.codec {
        case .preparing(let name):
            let s = gtk_spinner_new()!
            gtk_spinner_start(typed(s))
            append(codecStatus, s, label("Encoding \(name)…", ["caption", "dim-label"]))
        case .failed(let m):
            let w = gtk_image_new_from_icon_name("dialog-warning-symbolic")!
            css(w, "warning")
            tooltip(w, m)
            append(codecStatus, w)
        case .ready(_, _, _, let tp, let kbps):
            if model.codecStale {
                let b = button("Encode Again", ["flat"]) { model.prepareCodec() }
                tooltip(b, "The codec version is from before your last change")
                append(codecStatus, b)
            } else {
                append(codecStatus, label([kbps.map { "\(Int($0.rounded())) kbit/s" }, tp.map { "peaks \(dB($0, unit: "dBTP"))" }]
                    .compactMap { $0 }.joined(separator: ", "), ["caption", "dim-label"]))
            }
        case .none:
            break
        }
    }

    private var captionText: String {
        let g = model.matchGainDB
        let target = model.mix.map { dB($0.after.integratedLUFS, unit: "LUFS") } ?? ""
        switch model.listen {
        case .original:
            return g.original < 0 ? "Original: the stems summed as they came, \(dB(-g.original)) quieter here to match the mix." : "Original: the stems summed as they came, at their own level."
        case .codec where model.codecReady:
            return "Codec: the processed master after \(CodecPreview.codecs.first { $0.id == model.prefs.codecID }?.name ?? "the codec") and back, matched like Processed."
        default:
            return g.processed < 0
                ? "Matched loudness: the mix plays \(dB(-g.processed)) quieter here, so it can't win by being louder. The file is at the full \(target)."
                : "Processed: the mix as it will be exported\(target.isEmpty ? "" : ", \(target)")."
        }
    }
}

// MARK: Waveform

final class Waveform {
    private(set) var widget: Widget!
    private var dragAt: Double?

    init() {
        var width = 1.0
        let canvas = Canvas(height: 72) { cr, w, h in
            width = w
            roundRect(cr, 0, 0, w, h, 6, RGB.fg.alpha(0.05))
            let dur = duration
            if let a = model.analysis, dur > 0 {
                for (i, s) in a.sections.enumerated() {
                    let x0 = s.start / dur * w, x1 = s.end / dur * w
                    fillRect(cr, x0, 0, max(1, x1 - x0), h, (s.kind == "full" ? RGB.blue : RGB.gray).alpha(i % 2 == 0 ? 0.12 : 0.06))
                    line(cr, x0, 0, x0, h, RGB.gray.alpha(0.35), width: 0.5)
                    if x1 - x0 > 40 { text(cr, s.title, x0 + 3, 2, RGB.fg.alpha(0.55), size: 7.5, bold: true) }
                }
            }
            let o = model.overview
            if !o.isEmpty {
                set(cr, RGB.fg.alpha(0.45))
                cairo_set_line_width(cr, 1)
                let mid = h / 2 + 5
                var x = 0.0
                while x < w {
                    let i = min(o.count - 1, Int(x / w * Double(o.count)))
                    let v = Double(min(1, o[i])).squareRoot() * (h / 2 - 7)
                    cairo_move_to(cr, x + 0.5, mid - v); cairo_line_to(cr, x + 0.5, mid + v)
                    x += 1
                }
                cairo_stroke(cr)
            }
            let ph = (self.dragAt ?? model.playhead) * w
            fillRect(cr, ph - 0.75, 0, 1.5, h, .blue)
        }
        canvas.onDrag(begin: { x, _ in self.dragAt = min(1, max(0, x / width)); canvas.redraw() },
                      update: { x, _ in self.dragAt = min(1, max(0, x / width)); canvas.redraw() },
                      end: { if let f = self.dragAt { model.seek(to: f) }; self.dragAt = nil })
        tooltip(canvas.widget, "Click or drag to move the playhead. The shaded parts are the sections the analysis found.")
        widget = canvas.widget
        model.watch(.transport, .project, .analysis) { canvas.redraw() }
    }
}

// MARK: Mixer

/// A peak meter: −48 to 0 dBFS, green, then yellow above −12, red above −3.
func drawLevel(_ cr: Cairo, _ w: Double, _ h: Double, _ db: Double, floor: Double = -48) {
    roundRect(cr, 0, 0, w, h, h / 2, RGB.fg.alpha(0.1))
    let f = max(0, min(1, (db - floor) / -floor))
    if f > 0 { roundRect(cr, 0, 0, w * f, h, h / 2, db > -3 ? .red : db > -12 ? .yellow : .green) }
}

final class Mixer {
    private(set) var widget: Widget!
    private let list = gtk_list_box_new()!
    private var groups: [String] = []
    private var quiet = false
    private var strips: [String: (fader: Slider, faderLabel: Widget, pan: Slider, m: Widget, s: Widget, level: Canvas)] = [:]
    private var masterLabels: (drive: Widget, short: Widget, limiter: Widget)?

    init() {
        gtk_list_box_set_selection_mode(typed(list), GTK_SELECTION_SINGLE)
        css(list, "navigation-sidebar")
        let h: Handler3 = { _, row, data in (closure(data) as ((UnsafeMutableRawPointer?) -> Void)?)?(row) }
        connect(UnsafeMutableRawPointer(list), "row-selected", unsafeBitCast(h, to: GCallback.self), { (row: UnsafeMutableRawPointer?) in
            guard !self.quiet, let row else { return }
            let i = Int(gtk_list_box_row_get_index(row.assumingMemoryBound(to: GtkListBoxRow.self)))
            model.select(i < self.groups.count ? self.groups[i] : "master")
        })
        let title = label("Mixer", ["heading"])
        gtk_label_set_xalign(typed(title), 0)
        gtk_widget_set_margin_start(title, 14)
        gtk_widget_set_margin_top(title, 10)
        widget = vbox(4, [title, expand(scrolled(list), v: true)])
        model.watch(.project, .mix) { self.build() }
        model.watch(.mixEdited, .mix) { self.sync() }
        model.watch(.listen) { self.syncListen() }
        model.watch(.meters) { self.syncMeters() }
        model.watch(.selection) { self.syncSelection() }
        build()
    }

    private func build() {
        let gs = model.project?.file.stems ?? []
        guard gs.map(\.group) != groups || strips.isEmpty else { return }
        groups = gs.map(\.group)
        while let child = gtk_widget_get_first_child(list) { gtk_list_box_remove(typed(list), child) }
        strips = [:]
        for s in gs {
            let g = s.group
            let dot = label("●")
            tint(dot, stemRGB[g] ?? .gray)
            let name = label(s.label)
            gtk_label_set_xalign(typed(name), 0)
            gtk_label_set_ellipsize(typed(name), PANGO_ELLIPSIZE_END)
            gtk_widget_set_size_request(name, 104, -1)
            let m = toggle("M", model.muted.contains(g)) { on in if on != model.muted.contains(g) { model.toggleMute(g) } }
            let so = toggle("S", model.soloed.contains(g)) { on in if on != model.soloed.contains(g) { model.toggleSolo(g) } }
            css(m, "flat", "sf-ms"); css(so, "flat", "sf-ms")
            tooltip(m, "Mute \(s.label) (for listening; not saved)")
            tooltip(so, "Solo \(s.label) (for listening; not saved)")
            let faderLabel = label("", ["caption", "numeric"])
            gtk_widget_set_size_request(faderLabel, 52, -1)
            gtk_label_set_xalign(typed(faderLabel), 1)
            let fader = Slider(min: -24, max: 12, step: 0.1, value: model.stem(g).gainDB, width: 90) { v in
                model.editStem(g, "fader") { $0.gainDB = (v * 10).rounded() / 10 }
            }
            gtk_widget_set_hexpand(fader.widget, 1)
            tooltip(fader.widget, "Fader (double-click the value for 0 dB)")
            let pan = Slider(min: -1, max: 1, step: 0.01, value: model.stem(g).pan, width: 60) { v in
                model.editStem(g, "fader") { $0.pan = (v * 100).rounded() / 100 }
            }
            let level = Canvas(height: 6, width: 70) { cr, w, h in drawLevel(cr, w, h, model.meters.stemPeaks[g] ?? -96) }
            gtk_widget_set_valign(level.widget, GTK_ALIGN_CENTER)
            tooltip(level.widget, "Peak after the fader")
            // A double click on the dB value resets the fader.
            let reset = gtk_gesture_click_new()!
            typealias Pressed = @convention(c) (UnsafeMutableRawPointer?, Int32, Double, Double, UnsafeMutableRawPointer?) -> Void
            let ph: Pressed = { _, n, _, _, data in if n == 2 { (closure(data) as (() -> Void)?)?() } }
            connect(UnsafeMutableRawPointer(reset), "pressed", unsafeBitCast(ph, to: GCallback.self), { model.editStem(g, "fader") { $0.gainDB = 0 } })
            gtk_widget_add_controller(faderLabel, reset)
            let row = hbox(8, [dot, name, m, so, fader.widget, faderLabel, pan.widget, level.widget])
            gtk_widget_set_margin_top(row, 2); gtk_widget_set_margin_bottom(row, 2)
            gtk_list_box_append(typed(list), row)
            strips[g] = (fader, faderLabel, pan, m, so, level)
        }
        let icon = gtk_image_new_from_icon_name("preferences-system-symbolic")!
        let name = label("Master", ["heading"])
        gtk_label_set_xalign(typed(name), 0)
        gtk_widget_set_size_request(name, 104, -1)
        let drive = label("", ["caption", "dim-label"]), short = label("", ["caption", "numeric"]), limiter = label("", ["caption", "numeric", "dim-label"])
        let row = hbox(8, [icon, name, drive, spacer(), short, limiter])
        gtk_widget_set_margin_top(row, 6); gtk_widget_set_margin_bottom(row, 6)
        tooltip(row, "The master: loudness target, meters, EQ, glue and limiter")
        gtk_list_box_append(typed(list), row)
        masterLabels = (drive, short, limiter)
        sync(); syncMeters(); syncSelection()
    }

    private func sync() {
        for (g, s) in strips {
            let st = model.stem(g)
            if abs(s.fader.value - st.gainDB) > 0.05 { s.fader.value = st.gainDB }
            if abs(s.pan.value - st.pan) > 0.005 { s.pan.value = st.pan }
            setText(s.faderLabel, dB(st.gainDB, signed: true))
            tooltip(s.pan.widget, "Pan: \(panText(st.pan))")
        }
        if let m = masterLabels { setText(m.drive, "Drive \(dB(model.mix?.settings.master.driveDB, signed: true))") }
    }

    private func syncListen() {
        for (g, s) in strips {
            gtk_toggle_button_set_active(typed(s.m), model.muted.contains(g) ? 1 : 0)
            gtk_toggle_button_set_active(typed(s.s), model.soloed.contains(g) ? 1 : 0)
        }
    }

    private func syncMeters() {
        strips.values.forEach { $0.level.redraw() }
        if let m = masterLabels {
            setText(m.short, "\(dB(model.meters.shortTerm, unit: "LUFS")) short-term")
            setText(m.limiter, "limiter −\(String(format: "%.1f", model.meters.limiterGR)) dB")
        }
    }

    private func syncSelection() {
        let i = groups.firstIndex(of: model.deskSelection) ?? groups.count
        quiet = true
        gtk_list_box_select_row(typed(list), gtk_list_box_get_row_at_index(typed(list), Int32(i)))
        quiet = false
    }
}

// MARK: The decision log

final class DecisionPanel {
    let widget: Widget
    private let body = vbox(12, [])
    private var shown: (decisions: [String], edited: [String], stale: Bool)?
    static let order = ["bass", "drums", "vocals", "backing_vocals", "melodic", "residual", "master"]

    init() {
        widget = scrolled(margins(body, 14))
        model.watch(.mix, .mixEdited, .analysis) { self.refresh() }
        refresh()
    }

    private func refresh() {
        guard let plan = model.mix else { clear(body); shown = nil; return }
        let key = (plan.decisions.map(\.id) + plan.decisions.map(\.text), plan.editedControls ?? [], model.mixIsStale)
        if let s = shown, s.decisions == key.0, s.edited == key.1, s.stale == key.2 { return }
        shown = key
        clear(body)
        let title = label("Why", ["heading"])
        gtk_label_set_xalign(typed(title), 0)
        append(body, hbox(8, [expand(title, h: true),
                              label(plan.decisions.isEmpty ? "Mixed by hand" : "Click a line to see its control", ["caption", "dim-label"])]))
        if model.mixIsStale {
            let l = label("The analysis has changed since this mix was made. Auto-Mix again to bring it up to date.", [], wrap: true)
            gtk_label_set_xalign(typed(l), 0)
            let icon = gtk_image_new_from_icon_name("dialog-information-symbolic")!
            gtk_widget_set_valign(icon, GTK_ALIGN_START)
            append(body, css(hbox(6, [icon, expand(l, h: true)]), "warning"))
        }
        for target in Self.order where plan.decisions.contains(where: { $0.target == target }) {
            let head = label(target == "master" ? "Master" : Analysis.groupLabel[target] ?? target, ["heading"])
            gtk_label_set_xalign(typed(head), 0)
            if target != "master" { tint(head, stemRGB[target] ?? .gray) }
            let lines = vbox(2, [head])
            for d in plan.decisions where d.target == target {
                let edited = model.isEdited(d)
                let dot = label("●", ["caption"])
                tint(dot, target == "master" ? .gray : stemRGB[target] ?? .gray)
                gtk_widget_set_valign(dot, GTK_ALIGN_START)
                let text = label(d.text, edited ? ["dim-label"] : [], wrap: true)
                gtk_label_set_xalign(typed(text), 0)
                gtk_widget_set_hexpand(text, 1)
                let row = hbox(8, [dot, text])
                if edited {
                    let pencil = gtk_image_new_from_icon_name("document-edit-symbolic")!
                    css(pencil, "dim-label")
                    tooltip(pencil, "You have changed this control since")
                    append(row, pencil)
                }
                let b = gtk_button_new()!
                gtk_button_set_child(typed(b), row)
                css(b, "flat", "sf-why-line")
                sensitive(b, d.control != "none")
                on(b, "clicked") { model.reveal(d) }
                copyOnRightClick(b, d.text)
                append(lines, b)
            }
            append(body, lines)
        }
    }
}

// MARK: - The inspector

final class Inspector {
    let widget: Widget
    private let body = vbox(14, [])
    private var params: [ParamRow] = []
    private var sections: [String: Widget] = [:]
    private var graphs: [EQGraph] = []
    private var live: [() -> Void] = []          // labels that follow the mix or the meters
    private var meters: [() -> Void] = []
    private var shownFor: String?
    private var openDynamics: Set<String> = []
    private var toneExpanded = false

    init() {
        widget = scrolled(margins(body, 14))
        gtk_widget_set_size_request(widget, 420, -1)
        model.watch(.mix, .selection, .project) { self.rebuild() }
        model.watch(.mixEdited) {
            self.params.forEach { $0.sync() }
            self.graphs.forEach { $0.canvas.redraw() }
            self.live.forEach { $0() }
        }
        model.watch(.meters, .transport) {
            self.meters.forEach { $0() }
            self.graphs.forEach { $0.update() }
        }
        rebuild()
    }

    private var vadj: UnsafeMutablePointer<GtkAdjustment>? { gtk_scrolled_window_get_vadjustment(typed(widget)) }

    /// Builds the inspector again, keeping the scroll position for the same
    /// target, and shows a section the decision log asked for.
    func rebuild() {
        guard model.mix != nil else { clear(body); return }
        let target = model.deskSelection != "master" && model.groups.contains(model.deskSelection) ? model.deskSelection : "master"
        let keep = target == shownFor ? gtk_adjustment_get_value(vadj) : 0
        shownFor = target
        clear(body)
        params = []; sections = [:]; graphs = []; live = []; meters = []
        if WholeMixTone.available { append(body, tonePanel()) }
        if target == "master" { buildMaster() } else { buildStem(target) }
        _ = after(0) { gtk_adjustment_set_value(self.vadj, keep) }
        if let r = model.pendingReveal, r.target == target {
            model.pendingReveal = nil
            _ = after(150) { self.show(r) }
        }
    }

    private func tonePanel() -> Widget {
        let panel = gtk_expander_new("Whole-Mix Tone")!
        var items: [(String, () -> Void)?] = model.toneDesk.presets.map { preset in
            (preset.name, { model.selectTone(preset) })
        }
        items.append(nil)
        items.append(("Save Tone Preset…", { [weak self] in
            self?.namePreset("Save Tone Preset", "Name this tone to use it on other songs.") { name in
                model.saveTonePreset(name)
                self?.rebuild()
            }
        }))
        let picker = menuButton(model.toneDesk.selection, items)
        let wand = button("Compare Tone", ["flat"]) { model.suggestTone(another: model.toneComparison != nil) }
        tooltip(wand, "Compare a creative suggestion at the same loudness before keeping it.")
        let explanation = note("")
        let current = button("Play Current") { model.listenToTone(.current) }
        let suggestion = button("Play Suggestion") { model.listenToTone(.suggestion) }
        let cancel = button("Cancel") { model.closeToneComparison() }
        let keep = button("Keep Current") { model.keepTone(.current) }
        let adopt = button("Keep Suggestion") { model.keepTone(.suggestion) }
        tooltip(adopt, "Listen to both versions before keeping the suggestion.")
        let compare = vbox(5, [hbox(5, [current, suggestion, cancel]), hbox(5, [keep, adopt])])
        let axes = WholeMixTone.Axis.allCases.map { axis in
            ParamRow(axis.label, range: -100...100, unit: "%", digits: 0,
                     get: { (model.toneComparison?.option.tone ?? model.tone)[axis] * 100 }, set: { value in model.editTone { $0[axis] = value / 100 } })
        }
        let strength = ParamRow("Strength", range: 0...200, unit: "%", digits: 0,
                                get: { (model.toneComparison?.option.tone ?? model.tone).strength * 100 }, set: { value in model.editTone { $0.strength = value / 100 } })
        let bypass = check("Loudness-matched bypass", model.tone.bypass) { model.tone.bypass = $0 }
        tooltip(bypass, "Level matching settles during playback.")
        let apply = check("Apply to Master", model.applyToneToMaster) { model.applyToneToMaster = $0 }
        tooltip(apply, "Includes Tone in the WAV and matches the original’s loudness as headroom allows.")
        let reset = button("Reset Tone", ["flat"]) { model.resetTone() }
        gtk_widget_set_halign(reset, GTK_ALIGN_START)
        let content = vbox(8, [hbox(8, [picker, spacer(), wand]), explanation, compare] + axes.map(\.widget) + [strength.widget, bypass, apply, reset])
        gtk_widget_set_margin_top(content, 8)
        gtk_expander_set_child(typed(panel), content)
        gtk_expander_set_expanded(typed(panel), toneExpanded ? 1 : 0)
        onNotify(panel, "expanded") {
            self.toneExpanded = gtk_expander_get_expanded(typed(panel)) != 0
            if !self.toneExpanded { model.closeToneComparison() }
        }
        func sync() {
            let comparison = model.toneComparison
            gtk_menu_button_set_label(typed(picker), model.toneDesk.selection)
            gtk_widget_set_sensitive(picker, comparison == nil ? 1 : 0)
            gtk_button_set_label(typed(wand), comparison == nil ? "Compare Tone" : "Try Another")
            gtk_widget_set_sensitive(wand, comparison?.remaining.isEmpty == true ? 0 : 1)
            let message = comparison.map { "\($0.option.name) · Loudness matched · Processed mix · \(MonitorSim.named(model.prefs.simID).name)\nSliders show the suggestion while you compare." }
                ?? model.toneComparisonStatus
            setText(explanation, message ?? "")
            visible(explanation, message != nil)
            visible(compare, comparison != nil)
            gtk_widget_set_sensitive(current, comparison?.side == .current ? 0 : 1)
            gtk_widget_set_sensitive(suggestion, comparison?.side == .suggestion ? 0 : 1)
            gtk_widget_set_sensitive(adopt, comparison?.canKeep == true ? 1 : 0)
            for row in axes {
                gtk_widget_set_sensitive(row.widget, comparison == nil ? 1 : 0)
                row.sync()
            }
            gtk_widget_set_sensitive(strength.widget, comparison == nil ? 1 : 0)
            gtk_widget_set_sensitive(apply, comparison == nil ? 1 : 0)
            strength.sync()
            gtk_check_button_set_active(typed(bypass), model.tone.bypass ? 1 : 0)
            gtk_check_button_set_active(typed(apply), model.applyToneToMaster ? 1 : 0)
        }
        sync()
        model.watch(.tone, owner: panel, body: sync)
        return css(margins(panel, 12), "card")
    }

    /// Scrolls a section to the top and flashes it, once the new inspector
    /// is laid out (the scroll range is known only then).
    private func show(_ r: RevealRequest, tries: Int = 0) {
        guard let w = sections["\(r.target).\(r.section)"], gtk_widget_get_root(w) != nil else { return }
        var p = graphene_point_t(x: 0, y: 0), out = graphene_point_t()
        let placed = gtk_widget_compute_point(w, body, &p, &out) != 0
        let y = Double(out.y) - 40          // the section's title sits above its card
        let room = gtk_adjustment_get_upper(vadj) - gtk_adjustment_get_page_size(vadj)
        if (!placed || room < min(y, 1) || gtk_widget_get_height(w) == 0) && tries < 10 {
            _ = after(100) { self.show(r, tries: tries + 1) }
            return
        }
        gtk_adjustment_set_value(vadj, max(0, min(y, room)))
        gtk_widget_add_css_class(w, "sf-flash")
        _ = after(1400) { gtk_widget_remove_css_class(w, "sf-flash") }
    }

    private func section(_ target: String, _ id: String, _ title: String, accessory: Widget? = nil, _ content: [Widget]) -> Widget {
        let head = hbox(8, [expand(label(title, ["heading"]), h: true)])
        gtk_label_set_xalign(typed(gtk_widget_get_first_child(head)!), 0)
        if let accessory { append(head, accessory) }
        let card = css(margins(vbox(8, content), 12), "card")
        let box = vbox(6, [head, card])
        sections["\(target).\(id)"] = card
        return box
    }

    private func param(_ title: String, range: ClosedRange<Double>, unit: String = "", log: Bool = false, digits: Int = 1, help: String? = nil,
                       get: @escaping () -> Double, set: @escaping (Double) -> Void) -> Widget {
        let p = ParamRow(title, range: range, unit: unit, log: log, digits: digits, help: help, get: get, set: set)
        params.append(p)
        return p.widget
    }

    private func note(_ text: String) -> Widget {
        let l = label(text, ["caption", "dim-label"], wrap: true)
        gtk_label_set_xalign(typed(l), 0)
        return l
    }

    private func header(_ title: String, dot: RGB?, target: String) -> Widget {
        let t = label(title, ["title-3"])
        let row = hbox(8, [])
        if let dot { let d = label("●"); tint(d, dot); append(row, d) } else { append(row, gtk_image_new_from_icon_name("preferences-system-symbolic")!) }
        append(row, expand(t, h: true), presetMenu(target))
        gtk_label_set_xalign(typed(t), 0)
        return row
    }

    // MARK: Presets

    private func presetMenu(_ target: String) -> Widget {
        let scope = target == "master" ? "master" : "stem"
        let presets = MixPreset.all(scope)
        var items: [(String, () -> Void)?] = presets.filter(\.isBuiltIn).map { p in (p.name, { model.applyPreset(p, to: target) }) }
        let mine = presets.filter { !$0.isBuiltIn }
        if !mine.isEmpty { items.append(nil); items += mine.map { p in (p.name, { model.applyPreset(p, to: target) }) } }
        items.append(nil)
        items.append(("Save as Preset…", { self.savePreset(target) }))
        if model.canRevert(target) { items.append(("Back to the Auto-Mix", { model.revertToAuto(target) })) }
        items.append(("Show Presets Folder", {
            let f = MixPreset.userFolder(scope)
            try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            reveal(f)
        }))
        let b = menuButton("Presets", items)
        tooltip(b, target == "master"
                ? "Master presets: Car, Small Speaker, YouTube, Hi-Fi, Club, or your own (JSON). The glue's threshold stays fitted to this song."
                : "Stem presets: each built-in one has a variant for bass, drums, vocals and the rest. The fader and pan stay as they are.")
        return b
    }

    private func savePreset(_ target: String) {
        namePreset("Save as Preset", target == "master"
            ? "The master's chain and loudness target, as JSON in your presets folder."
            : "This stem's processing, usable on any stem, as JSON in your presets folder.") { name in
                model.savePreset(named: name, from: target)
            }
    }

    private func namePreset(_ title: String, _ detail: String, save: @escaping (String) -> Void) {
        let d = gwidget(adw_alert_dialog_new(title, detail)!)
        let entry = gtk_entry_new()!
        gtk_entry_set_placeholder_text(typed(entry), "Name")
        gtk_entry_set_activates_default(typed(entry), 1)
        adw_alert_dialog_set_extra_child(typed(d), entry)
        adw_alert_dialog_add_response(typed(d), "cancel", "Cancel")
        adw_alert_dialog_add_response(typed(d), "save", "Save")
        adw_alert_dialog_set_response_appearance(typed(d), "save", ADW_RESPONSE_SUGGESTED)
        adw_alert_dialog_set_default_response(typed(d), "save")
        adw_alert_dialog_set_close_response(typed(d), "cancel")
        let h: Handler3 = { _, response, data in
            let id = response.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
            (closure(data) as ((String) -> Void)?)?(id)
        }
        connect(UnsafeMutableRawPointer(d), "response", unsafeBitCast(h, to: GCallback.self), { (id: String) in
            if id == "save" { save(String(cString: gtk_editable_get_text(typed(entry)))) }
        })
        adw_dialog_present(typed(d), ui.window)
    }

    // MARK: Stem

    private func buildStem(_ g: String) {
        let name = model.project?.file.stems.first { $0.group == g }?.label ?? g
        let st = model.stem(g)
        append(body, header(name, dot: stemRGB[g] ?? .gray, target: g))

        var level = [param("Fader", range: -24...12, unit: "dB", get: { model.stem(g).gainDB }, set: { v in model.editStem(g, "fader") { $0.gainDB = v } }),
                     param("Pan", range: -100...100, unit: "%", digits: 0, help: "−100 is left, 100 right",
                           get: { model.stem(g).pan * 100 }, set: { v in model.editStem(g, "fader") { $0.pan = v / 100 } })]
        let mono = check("Mono below", st.monoBelowHz != nil) { on in
            model.editStem(g, "level") { $0.monoBelowHz = on ? 120 : nil }
            self.rebuild()
        }
        tooltip(mono, "Everything below this frequency in the middle, so the low end is the same on one speaker as on two")
        level.append(mono)
        if st.monoBelowHz != nil {
            level.append(param("Frequency", range: 40...400, unit: "Hz", log: true, digits: 0,
                               get: { model.stem(g).monoBelowHz ?? 120 }, set: { v in model.editStem(g, "level") { $0.monoBelowHz = v } }))
        }
        append(body, section(g, "level", "Level", level))

        // EQ
        let add = iconButton("list-add-symbolic", "Add an EQ band (up to six)") {
            model.editStem(g, "eq") { $0.eq.append(.init("peak", 1000, gainDB: 0, q: 1)) }
            self.rebuild()
        }
        css(add, "flat")
        sensitive(add, st.eq.count < 6)
        let graph = EQGraph(bands: { model.stem(g).eq }, ghost: "\(name) as it came", liveLabel: "after the processing") { i, band in
            model.editStem(g, "eq") { if i < $0.eq.count { $0.eq[i] = band } }
        }
        graphs.append(graph)
        var eq: [Widget] = [graph.canvas.widget]
        for i in st.eq.indices {
            eq.append(eqBand(i, get: { model.stem(g).eq[safe: i] ?? .init("peak", 1000) },
                             set: { b in model.editStem(g, "eq") { if i < $0.eq.count { $0.eq[i] = b } } },
                             remove: { model.editStem(g, "eq") { if i < $0.eq.count { $0.eq.remove(at: i) } }; self.rebuild() }))
        }
        append(body, section(g, "eq", "EQ", accessory: add, eq))

        // Sidechain and dynamic EQ
        let addDyn = iconButton("list-add-symbolic", "Add a dip or a duck that follows this stem or another one (up to three)") {
            model.editStem(g, "dyn") {
                $0.dynamics.append(.init(shape: "band", hz: 1000, q: 1, key: nil, keyHz: 1000, keyQ: 1,
                                         thresholdDB: -30, ratio: 3, maxCutDB: 3, attackMS: 5, releaseMS: 100))
            }
            self.openDynamics.insert("\(g).\(model.stem(g).dynamics.count - 1)")
            self.rebuild()
        }
        css(addDyn, "flat")
        sensitive(addDyn, st.dynamics.count < 3)
        var dyn: [Widget] = []
        if st.dynamics.isEmpty {
            dyn.append(note("None. A dip turns a band of this stem down while a key (this stem or another) is loud there; a duck turns the whole stem down, as the bass does on each kick."))
        }
        for i in st.dynamics.indices { dyn.append(dynamicRow(g, i)) }
        append(body, section(g, "dyn", "Sidechain and Dynamic EQ", accessory: addDyn, dyn))

        // Saturation
        var harm: [Widget] = [check("Add harmonics", st.harmonics != nil) { on in
            model.editStem(g, "harmonics") { $0.harmonics = on ? .init(cutoffHz: 120, amount: 0.2) : nil }
            self.rebuild()
        }]
        tooltip(harm[0], "2nd and 3rd harmonics of everything below the cutoff, so notes small speakers can't play are heard from their overtones")
        if st.harmonics != nil {
            harm += [
                param("Below", range: 40...2000, unit: "Hz", log: true, digits: 0,
                      get: { model.stem(g).harmonics?.cutoffHz ?? 120 }, set: { v in model.editStem(g, "harmonics") { $0.harmonics?.cutoffHz = v } }),
                param("Amount", range: 0...1, digits: 2,
                      get: { model.stem(g).harmonics?.amount ?? 0 }, set: { v in model.editStem(g, "harmonics") { $0.harmonics?.amount = v } }),
                param("2nd vs 3rd", range: 0...1, digits: 2, help: "1: only the 2nd harmonic (warmer); 0: only the 3rd (harder)",
                      get: { model.stem(g).harmonics?.second ?? 0.6 }, set: { v in model.editStem(g, "harmonics") { $0.harmonics?.second = v } }),
            ]
        }
        append(body, section(g, "harmonics", "Saturation", harm))

        // Transients
        var trans: [Widget] = [check("Shape transients", st.transient != nil) { on in
            model.editStem(g, "transient") { $0.transient = on ? .init(attack: 0.3, maxDB: 4) : nil }
            self.rebuild()
        }]
        if st.transient != nil {
            trans += [
                param("Attack", range: 0...1, digits: 2, help: "How much each hit's start is lifted",
                      get: { model.stem(g).transient?.attack ?? 0 }, set: { v in model.editStem(g, "transient") { $0.transient?.attack = v } }),
                param("Sustain", range: -1...1, digits: 2, help: "Negative shortens the tails, positive lengthens them",
                      get: { model.stem(g).transient?.sustain ?? 0 }, set: { v in model.editStem(g, "transient") { $0.transient?.sustain = v } }),
                param("At most", range: 0...12, unit: "dB",
                      get: { model.stem(g).transient?.maxDB ?? 4 }, set: { v in model.editStem(g, "transient") { $0.transient?.maxDB = v } }),
            ]
        }
        append(body, section(g, "transient", "Transients", trans))

        append(body, section(g, "compressor", "Compressor", compressor(
            get: { model.stem(g).compressor }, set: { c in model.editStem(g, "compressor") { $0.compressor = c } },
            default: .init(thresholdDB: -20, ratio: 3, attackMS: 10, releaseMS: 120))))
    }

    static let eqTypes: [(String, String)] = [("peak", "Bell"), ("low_shelf", "Low Shelf"), ("high_shelf", "High Shelf"),
                                              ("high_pass", "High-Pass"), ("low_pass", "Low-Pass")]

    private func eqBand(_ i: Int, get: @escaping () -> MixSettings.EQ, set: @escaping (MixSettings.EQ) -> Void, remove: @escaping () -> Void) -> Widget {
        let b = get()
        let type = dropDown(Self.eqTypes.map(\.1), selected: Self.eqTypes.firstIndex { $0.0 == b.type } ?? 0) { t in
            var n = get(); n.type = Self.eqTypes[t].0; set(n)
            _ = after(0) { self.rebuild() }
        }
        let head = hbox(8, [label("\(i + 1)", ["caption", "heading", "dim-label"]), type])
        if let n = b.note { let l = label(n, ["caption", "dim-label"]); gtk_label_set_ellipsize(typed(l), PANGO_ELLIPSIZE_END); append(head, expand(l, h: true)) }
        else { append(head, spacer()) }
        let del = iconButton("list-remove-symbolic", "Remove this band", remove)
        css(del, "flat")
        append(head, del)
        var rows: [Widget] = [head, param("Frequency", range: 20...20000, unit: "Hz", log: true, digits: 0, get: { get().hz }, set: { v in var n = get(); n.hz = v; set(n) })]
        if !["high_pass", "low_pass"].contains(b.type) {
            rows.append(param("Gain", range: -18...18, unit: "dB", get: { get().gainDB }, set: { v in var n = get(); n.gainDB = v; set(n) }))
        }
        rows.append(param(b.type.hasSuffix("pass") ? "Resonance" : "Q", range: 0.1...10, log: true, digits: 2,
                          get: { get().q }, set: { v in var n = get(); n.q = v; set(n) }))
        let box = vbox(4, rows)
        gtk_widget_set_margin_top(box, 4)
        return box
    }

    private func dynamicRow(_ g: String, _ i: Int) -> Widget {
        func get() -> MixSettings.Dynamic? { model.stem(g).dynamics[safe: i] }
        func edit(_ change: @escaping (inout MixSettings.Dynamic) -> Void) {
            model.editStem(g, "dyn") { if i < $0.dynamics.count { change(&$0.dynamics[i]) } }
        }
        func p(_ t: String, _ r: ClosedRange<Double>, unit: String = "", log: Bool = false, digits: Int = 1, help: String? = nil,
               _ kp: WritableKeyPath<MixSettings.Dynamic, Double>) -> Widget {
            param(t, range: r, unit: unit, log: log, digits: digits, help: help, get: { get()?[keyPath: kp] ?? 0 }, set: { v in edit { $0[keyPath: kp] = v } })
        }
        guard let d = get() else { return spacer() }
        let keys: [(String?, String)] = [(nil, "Itself")] + model.groups.filter { $0 != g }.map { (Optional($0), Analysis.groupLabel[$0] ?? $0) }
        let shape = dropDown(["A band (dynamic EQ)", "The whole stem (duck)"], selected: d.shape == "wide" ? 1 : 0) { s in
            edit { $0.shape = s == 1 ? "wide" : "band" }
            _ = after(0) { self.rebuild() }
        }
        let key = dropDown(keys.map(\.1), selected: keys.firstIndex { $0.0 == d.key } ?? 0) { k in edit { $0.key = keys[k].0 } }
        tooltip(key, "Whose level drives the cut: this stem, or another stem as it came (a sidechain)")
        var rows: [Widget] = [hbox(8, [label("Acts on"), shape]), hbox(8, [label("Keyed by"), key])]
        if d.shape != "wide" {
            rows += [p("Band at", 30...16000, unit: "Hz", log: true, digits: 0, \.hz), p("Width (Q)", 0.2...8, log: true, digits: 2, \.q)]
        }
        rows += [p("Key filter", 0...16000, unit: "Hz", digits: 0, help: "The key is listened to around this frequency (0: the whole key)", \.keyHz),
                 p("Threshold", -70...0, unit: "dB", \.thresholdDB), p("Ratio", 1...20, log: true, digits: 1, \.ratio),
                 p("At most", 0...12, unit: "dB", \.maxCutDB), p("Attack", 0.1...200, unit: "ms", log: true, \.attackMS),
                 p("Release", 5...2000, unit: "ms", log: true, digits: 0, \.releaseMS)]
        if let n = d.note { rows.append(note(n)) }
        let remove = button("Remove", ["destructive-action"]) {
            model.editStem(g, "dyn") { if i < $0.dynamics.count { $0.dynamics.remove(at: i) } }
            self.openDynamics.remove("\(g).\(i)")
            self.rebuild()
        }
        gtk_widget_set_halign(remove, GTK_ALIGN_START)
        rows.append(remove)
        func summary() -> String {
            guard let d = get() else { return "" }
            let k = d.key.map { "keyed by \(Analysis.groupLabel[$0] ?? $0)" } ?? "keyed by itself"
            return "\(d.shape == "wide" ? "Duck the stem" : "Dip \(Int(d.hz.rounded())) Hz"), \(k), up to \(dB(d.maxCutDB))"
        }
        let exp = gtk_expander_new(summary())!
        let inner = vbox(4, rows)
        gtk_widget_set_margin_top(inner, 4)
        gtk_expander_set_child(typed(exp), inner)
        gtk_expander_set_expanded(typed(exp), openDynamics.contains("\(g).\(i)") ? 1 : 0)
        onNotify(exp, "expanded") {
            if gtk_expander_get_expanded(typed(exp)) != 0 { self.openDynamics.insert("\(g).\(i)") } else { self.openDynamics.remove("\(g).\(i)") }
        }
        live.append { gtk_expander_set_label(typed(exp), summary()) }
        return exp
    }

    private func compressor(get: @escaping () -> MixSettings.Compressor?, set: @escaping (MixSettings.Compressor?) -> Void,
                            default def: MixSettings.Compressor) -> [Widget] {
        var rows: [Widget] = [check("Compress", get() != nil) { on in set(on ? def : nil); self.rebuild() }]
        guard get() != nil else { return rows }
        func p(_ t: String, _ r: ClosedRange<Double>, unit: String = "", log: Bool = false, digits: Int = 1,
               _ kp: WritableKeyPath<MixSettings.Compressor, Double>) -> Widget {
            param(t, range: r, unit: unit, log: log, digits: digits, get: { (get() ?? def)[keyPath: kp] },
                  set: { v in var c = get() ?? def; c[keyPath: kp] = v; set(c) })
        }
        rows += [p("Threshold", -60...0, unit: "dB", \.thresholdDB), p("Ratio", 1...20, log: true, digits: 1, \.ratio),
                 p("Knee", 0...24, unit: "dB", \.kneeDB), p("Attack", 0.1...200, unit: "ms", log: true, \.attackMS),
                 p("Release", 10...2000, unit: "ms", log: true, digits: 0, \.releaseMS), p("Make-up", 0...24, unit: "dB", \.makeupDB)]
        return rows
    }

    // MARK: Master

    private func buildMaster() {
        guard let plan = model.mix else { return }
        let m = plan.settings.master
        append(body, header("Master", dot: nil, target: "master"))

        let profiles = model.profiles
        let target = dropDown(profiles.map { "\($0.name)  (\(dB($0.integratedLUFS, unit: "LUFS")), \(dB($0.truePeakDBTP, unit: "dBTP")))" },
                              selected: profiles.firstIndex { $0.id == plan.profile.id } ?? 0) { i in model.setTarget(profiles[i].id) }
        let hold = check("Hold the loudness at the target", model.prefs.holdTarget) { on in model.setHoldTarget(on); self.rebuild() }
        tooltip(hold, "After each change, the drive into the limiter is set again so the master stays at the target")
        let grid = gtk_grid_new()!
        gtk_grid_set_column_spacing(typed(grid), 20)
        gtk_grid_set_row_spacing(typed(grid), 4)
        let spinner = gtk_spinner_new()!
        gtk_spinner_start(typed(spinner))
        gtk_grid_attach(typed(grid), label("Original", ["dim-label"]), 1, 0, 1, 1)
        gtk_grid_attach(typed(grid), hbox(4, [label("Mix", ["dim-label"]), spinner]), 2, 0, 1, 1)
        let rows: [(String, (Loudness) -> String)] = [("Loudness", { dB($0.integratedLUFS, unit: "LUFS") }),
                                                      ("True peak", { dB($0.truePeakDBTP, unit: "dBTP") }),
                                                      ("Range", { dB($0.lraLU, unit: "LU") })]
        for (r, row) in rows.enumerated() {
            let name = label(row.0); gtk_label_set_xalign(typed(name), 0)
            let before = label(row.1(plan.before), ["numeric"]); gtk_label_set_xalign(typed(before), 0)
            let after = label("", ["numeric", "heading"]); gtk_label_set_xalign(typed(after), 0)
            gtk_grid_attach(typed(grid), name, 0, Int32(r + 1), 1, 1)
            gtk_grid_attach(typed(grid), before, 1, Int32(r + 1), 1, 1)
            gtk_grid_attach(typed(grid), after, 2, Int32(r + 1), 1, 1)
            live.append { if let p = model.mix { setText(after, row.1(p.after)) } }
        }
        live.append { visible(spinner, model.measuring) }
        let again = button(plan.decisions.isEmpty ? "Auto-Mix" : "Auto-Mix Again") { model.confirmAutoMix() }
        sensitive(again, model.canAutoMix)
        let buttons = hbox(8, [again])
        if plan.autoSettings != nil {
            let back = button("Back to the Auto-Mix") { model.revertToAuto(nil) }
            append(buttons, back)
            live.append { sensitive(back, model.mix.map { $0.autoSettings != $0.settings } ?? false) }
        }
        append(body, section("master", "target", "Loudness Target", [target, note(plan.profile.about), hold, grid, buttons]))

        append(body, section("master", "meters", "Meters", meterPanel()))

        let add = iconButton("list-add-symbolic", "Add an EQ band (up to six)") {
            model.editMaster("eq") { $0.eq.append(.init("peak", 1000, gainDB: 0, q: 1)) }
            self.rebuild()
        }
        css(add, "flat")
        sensitive(add, m.eq.count < 6)
        let graph = EQGraph(bands: { model.mix?.settings.master.eq ?? [] }, ghost: "the original", liveLabel: "the master") { i, band in
            model.editMaster("eq") { if i < $0.eq.count { $0.eq[i] = band } }
        }
        graphs.append(graph)
        var eq: [Widget] = [graph.canvas.widget]
        for i in m.eq.indices {
            eq.append(eqBand(i, get: { model.mix?.settings.master.eq[safe: i] ?? .init("peak", 1000) },
                             set: { b in model.editMaster("eq") { if i < $0.eq.count { $0.eq[i] = b } } },
                             remove: { model.editMaster("eq") { if i < $0.eq.count { $0.eq.remove(at: i) } }; self.rebuild() }))
        }
        append(body, section("master", "eq", "EQ", accessory: add, eq))

        var glue = compressor(get: { model.mix?.settings.master.compressor }, set: { c in model.editMaster("compressor") { $0.compressor = c } },
                              default: .init(thresholdDB: -18, ratio: 1.5, attackMS: 30, releaseMS: 200))
        let glueNow = note("")
        meters.append { setText(glueNow, "Reduction now: \(dB(model.meters.glueGR))") }
        glue.append(glueNow)
        append(body, section("master", "compressor", "Glue Compressor", glue))

        let drive = param("Drive", range: -12...24, unit: "dB", get: { model.mix?.settings.master.driveDB ?? 0 },
                          set: { v in model.editMaster("drive") { $0.driveDB = v } })
        sensitive(drive, !model.prefs.holdTarget)
        var lim: [Widget] = [drive]
        if model.prefs.holdTarget { lim.append(note("Set by the loudness target. Turn off “Hold the loudness at the target” to set it yourself.")) }
        lim.append(param("Ceiling", range: -6...0, unit: "dBTP", help: "True-peak ceiling (4× oversampled detection, 2 ms lookahead)",
                         get: { model.mix?.settings.master.limiter?.ceilingDBTP ?? -1 },
                         set: { v in model.editMaster("limiter") { $0.limiter = .init(ceilingDBTP: v, releaseMS: $0.limiter?.releaseMS ?? 120) } }))
        lim.append(param("Release", range: 10...1000, unit: "ms", log: true, digits: 0,
                         get: { model.mix?.settings.master.limiter?.releaseMS ?? 120 },
                         set: { v in model.editMaster("limiter") { $0.limiter = .init(ceilingDBTP: $0.limiter?.ceilingDBTP ?? -1, releaseMS: v) } }))
        let limNow = note("")
        meters.append { setText(limNow, "Reduction now: \(dB(model.meters.limiterGR))") }
        lim.append(limNow)
        append(body, section("master", "limiter", "Drive and Limiter", lim))
        live.forEach { $0() }
        meters.forEach { $0() }
    }

    private func meterPanel() -> [Widget] {
        let grid = gtk_grid_new()!
        gtk_grid_set_column_spacing(typed(grid), 12)
        gtk_grid_set_row_spacing(typed(grid), 6)
        var r: Int32 = 0
        func row(_ title: String, bar: (() -> Double?)?, mark: (() -> Double?)? = nil, reduction: Bool = false, correlation: Bool = false,
                 value: @escaping () -> String) {
            let name = label(title); gtk_label_set_xalign(typed(name), 0)
            gtk_grid_attach(typed(grid), name, 0, r, 1, 1)
            if bar != nil || correlation {
                let c = Canvas(height: 8) { cr, w, h in
                    roundRect(cr, 0, 0, w, h, h / 2, RGB.fg.alpha(0.1))
                    if correlation {
                        line(cr, w / 2, 0, w / 2, h, RGB.fg.alpha(0.4))
                        if let v = model.meters.correlation {
                            set(cr, v < 0 ? .red : v < 0.3 ? .yellow : .green)
                            cairo_arc(cr, w * (v + 1) / 2, h / 2, 4.5, 0, 2 * .pi); cairo_fill(cr)
                        }
                        return
                    }
                    let f = max(0, min(1, bar?() ?? 0))
                    if f > 0 { roundRect(cr, 0, 0, w * f, h, h / 2, reduction ? .orange : .blue) }
                    if let m = mark?() { fillRect(cr, w * max(0, min(1, m)) - 0.75, 0, 1.5, h, .fg) }
                }
                gtk_widget_set_valign(c.widget, GTK_ALIGN_CENTER)
                gtk_widget_set_size_request(c.widget, 160, 8)
                if correlation { tooltip(c.widget, "+1: the same in both speakers (mono); 0: unrelated; below 0: parts cancel when summed to mono") }
                gtk_grid_attach(typed(grid), c.widget, 1, r, 1, 1)
                meters.append { c.redraw() }
            }
            let v = label("", ["numeric"]); gtk_label_set_xalign(typed(v), 0)
            gtk_grid_attach(typed(grid), v, bar != nil || correlation ? 2 : 1, r, bar != nil || correlation ? 1 : 2, 1)
            meters.append { setText(v, value()) }
            r += 1
        }
        let target = { model.mix?.profile.integratedLUFS }
        let ceiling = { model.mix?.settings.master.limiter?.ceilingDBTP }
        let m = { model.meters }
        func red(_ v: Double) -> String { (v > 0.05 ? "−" + String(format: "%.1f", v) : "0.0") + " dB" }
        row("Momentary", bar: { m().momentary.map { ($0 + 40) / 40 } }, mark: { target().map { ($0 + 40) / 40 } }) { dB(m().momentary, unit: "LUFS") }
        row("Short-term", bar: { m().shortTerm.map { ($0 + 40) / 40 } }, mark: { target().map { ($0 + 40) / 40 } }) { dB(m().shortTerm, unit: "LUFS") }
        row("Integrated", bar: nil) { dB(m().integrated, unit: "LUFS") }
        row("True peak", bar: { m().truePeak.map { ($0 + 24) / 24 } }, mark: { ceiling().map { ($0 + 24) / 24 } }) {
            "\(dB(m().truePeak, unit: "dBTP"))  max \(dB(m().maxTruePeak, unit: "dBTP"))"
        }
        row("Correlation", bar: nil, correlation: true) { m().correlation.map { String(format: "%+.2f", $0) } ?? "—" }
        row("Glue", bar: { m().glueGR / 12 }, reduction: true) { red(m().glueGR) }
        row("Limiter", bar: { m().limiterGR / 12 }, reduction: true) { red(m().limiterGR) }
        let status = note("")
        meters.append { setText(status, model.playing ? "Integrated since playback started" : "The meters run while the song plays.") }
        let reset = button("Reset", ["flat"]) { model.resetMeters() }
        return [grid, hbox(8, [expand(status, h: true), reset])]
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: The EQ graph

/// The EQ's curve over the live spectrum after the processing (filled) and
/// the original's (a ghost line); drag a band's dot to move it.
final class EQGraph {
    private(set) var canvas: Canvas!
    private let bands: () -> [MixSettings.EQ]
    private var smoothPre: [Double] = []
    private var smoothPost: [Double] = []
    private var dragging: Int?
    private var lastPost: [Float] = []

    static let points = 240
    static let freqs = EQCurve.frequencies(points)
    static let dbRange = 18.0

    init(bands: @escaping () -> [MixSettings.EQ], ghost: String, liveLabel: String, change: @escaping (Int, MixSettings.EQ) -> Void) {
        self.bands = bands
        var size = (w: 1.0, h: 1.0)
        let fs = model.project?.file.sampleRate ?? 48000
        func x(_ f: Double, _ w: Double) -> Double { log(f / 20) / log(1000) * w }
        func f(_ x: Double, _ w: Double) -> Double { 20 * pow(1000, x / w) }
        func y(_ db: Double, _ h: Double) -> Double { h / 2 - db / Self.dbRange * (h / 2 - 6) }
        func gain(_ y: Double, _ h: Double) -> Double { (h / 2 - y) / (h / 2 - 6) * Self.dbRange }
        func ySpec(_ db: Double, _ h: Double) -> Double { h - (db + 96) / 90 * h }
        var me: EQGraph!
        canvas = Canvas(height: 170) { cr, w, h in
            size = (w, h)
            let bs = bands()
            roundRect(cr, 0, 0, w, h, 6, RGB.fg.alpha(0.05))
            for g in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
                line(cr, x(g, w), 0, x(g, w), h, RGB.fg.alpha(0.1), width: 0.5)
                text(cr, g >= 1000 ? "\(Int(g / 1000))k" : "\(Int(g))", x(g, w) + 2, h - 12, RGB.fg.alpha(0.5), size: 7)
            }
            for d in [-12.0, -6, 0, 6, 12] { line(cr, 0, y(d, h), w, y(d, h), RGB.fg.alpha(d == 0 ? 0.3 : 0.1), width: 0.5) }
            let live = model.playing
            if live, me.smoothPost.count == Self.points {
                path(cr, me.smoothPost.enumerated().map { (Double($0) / Double(Self.points - 1) * w, ySpec($1, h)) }, RGB.blue.alpha(0),
                     width: 0, fillTo: h, fill: RGB.blue.alpha(0.22))
            }
            if live, me.smoothPre.count == Self.points {
                cairo_set_dash(cr, [3, 2], 2, 0)
                path(cr, me.smoothPre.enumerated().map { (Double($0) / Double(Self.points - 1) * w, ySpec($1, h)) }, RGB.fg.alpha(0.5), width: 1)
                cairo_set_dash(cr, nil, 0, 0)
            }
            let resp = EQCurve.response(bs, fs: fs, at: Self.freqs)
            path(cr, resp.enumerated().map { (Double($0) / Double(Self.points - 1) * w, y(max(-Self.dbRange * 1.5, min(Self.dbRange * 1.5, $1)), h)) },
                 .blue, width: 2)
            for (i, b) in bs.enumerated() {
                let r = EQCurve.response([b], fs: fs, at: [b.hz])[0]
                let cx = x(b.hz, w), cy = y(b.type.hasSuffix("pass") ? 0 : max(-Self.dbRange, min(Self.dbRange, r)), h)
                set(cr, me.dragging == i ? .blue : RGB(r: 1, g: 1, b: 1))
                cairo_arc(cr, cx, cy, 6, 0, 2 * .pi); cairo_fill_preserve(cr)
                set(cr, .blue); cairo_set_line_width(cr, 1.5); cairo_stroke(cr)
                text(cr, "\(i + 1)", cx, cy, RGB(r: 0, g: 0, b: 0), size: 6.5, bold: true, align: .center, middle: true)
            }
            if live {
                fillRect(cr, 6, 7, 7, 7, RGB.blue.alpha(0.5))
                text(cr, liveLabel, 16, 5, RGB.fg.alpha(0.6), size: 7)
                line(cr, 120, 10.5, 130, 10.5, RGB.fg.alpha(0.5), dash: 2)
                text(cr, ghost, 134, 5, RGB.fg.alpha(0.6), size: 7)
            } else {
                text(cr, "Play to see the spectrum", 6, 5, RGB.fg.alpha(0.5), size: 7)
            }
        }
        me = self
        tooltip(canvas.widget, "Drag a numbered dot to move its band")
        canvas.onDrag(begin: { px, py in
            let bs = bands()
            let (w, h) = size
            func dist(_ i: Int) -> Double { hypot(x(bs[i].hz, w) - px, y(bs[i].type.hasSuffix("pass") ? 0 : bs[i].gainDB, h) - py) }
            self.dragging = bs.indices.min { dist($0) < dist($1) }.flatMap { dist($0) < 24 ? $0 : nil }
        }, update: { px, py in
            guard let i = self.dragging else { return }
            let bs = bands()
            guard i < bs.count else { return }
            let (w, h) = size
            var b = bs[i]
            b.hz = min(20000, max(20, f(px, w))).rounded()
            if !b.type.hasSuffix("pass") { b.gainDB = (max(-Self.dbRange, min(Self.dbRange, gain(py, h))) * 10).rounded() / 10 }
            change(i, b)
        }, end: { self.dragging = nil; self.canvas.redraw() })
    }

    /// The FFT's bins reduced to the drawing's points (the loudest bin in
    /// each), held as they fall, so the picture is steady.
    func update() {
        let pre = model.spectrumPre, post = model.spectrumPost
        guard model.playing, pre.count > 2, post.count == pre.count, post != lastPost else { if !model.playing { canvas.redraw() }; return }
        lastPost = post
        let binHz = (model.project?.file.sampleRate ?? 48000) / Double(pre.count * 2)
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
        canvas.redraw()
    }
}
