import CGtk
import Foundation
import StemForgeKit

// The component manager (D14), as on the Mac: four coloured cards in the
// sidebar (Vocals, Instrumentals, Tools, Runtime); each opens a page that
// compares what is available, with its licence and openness, and the actions:
// Activate, Download, Update, Delete.

extension ComponentCategory {
    var title: String {
        switch self {
        case .vocals: "Vocals"
        case .instrumentals: "Instrumentals"
        case .tools: "Tools"
        case .runtime: "Runtime"
        }
    }
    var icon: String {
        switch self {
        case .vocals: "audio-input-microphone-symbolic"
        case .instrumentals: "multimedia-player-symbolic"
        case .tools: "applications-utilities-symbolic"
        case .runtime: "system-run-symbolic"
        }
    }
    var color: RGB {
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

nonisolated(unsafe) private var componentsSelection: ComponentCategory = .vocals
nonisolated(unsafe) private var showCategory: ((ComponentCategory) -> Void)?

/// Opens (or raises) the Components window, at `category` if given.
func showComponents(_ category: ComponentCategory?) {
    let pick = category ?? (model.updatesForSelected
        ? model.models.first { model.inUse($0) && $0.updateAvailable }.map(ComponentCategory.of) : nil)
    if let w = componentsWindow {
        if let pick { showCategory?(pick) }
        gtk_window_present(typed(w))
        return
    }
    if let pick { componentsSelection = pick }
    buildComponents()
}

private func buildComponents() {
    let win = adw_window_new()!
    componentsWindow = win
    gtk_window_set_title(typed(win), "Components")
    gtk_window_set_transient_for(typed(win), typed(ui.window))
    gtk_window_set_default_size(typed(win), 900, 640)
    on(win, "destroy") { componentsWindow = nil; showCategory = nil }
    model.prefs.componentsSeen = true

    // Sidebar
    let cards = vbox(8, [])
    var buttons: [ComponentCategory: (Widget, Widget, Widget)] = [:]   // button, subtitle, "Update"
    var first: Widget?
    var showPageLater: () -> Void = {}
    for c in ComponentCategory.allCases {
        let icon = gtk_image_new_from_icon_name(c.icon)!
        gtk_image_set_pixel_size(typed(icon), 22)
        gtk_widget_set_valign(icon, GTK_ALIGN_START)
        let sub = label("", ["caption", "dim-label"])
        gtk_label_set_lines(typed(sub), 2)
        let upd = label("Update", ["caption", "sf-gold"])
        let text = vbox(2, [hbox(6, [expand(label(c.title, ["heading"]), h: true), upd]), sub])
        gtk_widget_set_hexpand(text, 1)
        let b = gtk_toggle_button_new()!
        gtk_button_set_child(typed(b), hbox(10, [icon, text]))
        css(b, "flat", "sf-card", c.rawValue)
        if let f = first { gtk_toggle_button_set_group(typed(b), typed(f)) } else { first = b }
        on(b, "toggled") {
            guard gtk_toggle_button_get_active(typed(b)) != 0 else { return }
            componentsSelection = c
            showPageLater()
        }
        buttons[c] = (b, sub, upd)
        append(cards, b)
    }
    let status = label("", ["caption", "dim-label"], wrap: true)
    let checkNow = button("Check Now") { model.checkUpdates(manual: true) }
    css(checkNow, "small")
    gtk_widget_set_halign(checkNow, GTK_ALIGN_START)
    let sidebarBox = margins(vbox(8, [cards, expand(spacer(), v: true), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL), status, checkNow]), 10)
    let sideTV = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(typed(sideTV), adw_header_bar_new())
    adw_toolbar_view_set_content(typed(sideTV), sidebarBox)
    let sidebar = adw_navigation_page_new(gwidget(sideTV), "Components")!

    // Content
    let busySpinner = gtk_spinner_new()!
    let busyLabel = label("", ["dim-label"])
    let importMenu = menuButton("Import Models", [
        ("From UVR5", { model.importModels(from: []) }),
        ("From Folder…", { pick(.folder, title: "Folder with Model Files", accept: "Import", parent: win) { model.importModels(from: $0) } }),
    ])
    tooltip(importMenu, "Copy model files you already have, from an Ultimate Vocal Remover 5 install or a folder")
    let contentHeader = adw_header_bar_new()!
    adw_header_bar_pack_end(typed(contentHeader), importMenu)
    adw_header_bar_pack_end(typed(contentHeader), hbox(6, [busySpinner, busyLabel]))
    let pageBox = vbox(0, [])
    let contentTV = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(typed(contentTV), contentHeader)
    adw_toolbar_view_set_content(typed(contentTV), pageBox)
    let content = adw_navigation_page_new(gwidget(contentTV), "Vocals")!

    let split = adw_navigation_split_view_new()!
    adw_navigation_split_view_set_sidebar(typed(split), sidebar)
    adw_navigation_split_view_set_content(typed(split), content)
    adw_navigation_split_view_set_min_sidebar_width(typed(split), 230)
    adw_window_set_content(typed(win), split)

    func showPage() {
        clear(pageBox)
        adw_navigation_page_set_title(content, componentsSelection.title)
        let page: Widget
        switch componentsSelection {
        case .vocals, .instrumentals: page = modelsPage(componentsSelection)
        case .tools: page = ffmpegPage()
        case .runtime: page = runtimePage()
        }
        append(pageBox, expand(page, v: true))
    }
    showPageLater = showPage
    showCategory = { c in
        componentsSelection = c
        if let b = buttons[c]?.0 { gtk_toggle_button_set_active(typed(b), 1) }
        showPage()
    }

    func refreshSidebar() {
        for c in ComponentCategory.allCases {
            guard let (b, sub, upd) = buttons[c] else { continue }
            setText(sub, subtitle(c))
            visible(upd, model.hasUpdates(c))
            if model.hasUpdates(c) { css(b, "update") } else { gtk_widget_remove_css_class(b, "update") }
        }
        setText(status, updateStatus())
        visible(checkNow, model.updateState != .checking && !model.prefs.updateURL.isEmpty)
    }
    func refreshBusy() {
        setText(busyLabel, model.modelsBusy ?? "")
        visible(busySpinner, model.modelsBusy != nil)
        gtk_spinner_set_spinning(typed(busySpinner), model.modelsBusy != nil ? 1 : 0)
        sensitive(importMenu, model.modelsBusy == nil)
    }
    model.watch(.models, .runtime, .ffmpeg, .update, owner: split) { refreshSidebar(); showPage() }
    model.watch(.busy, owner: split) { refreshBusy(); refreshSidebar() }

    if let b = buttons[componentsSelection]?.0 { gtk_toggle_button_set_active(typed(b), 1) }
    refreshSidebar(); refreshBusy(); showPage()
    if model.models.isEmpty { model.refreshModels() }
    if model.runtime == nil { model.refreshRuntime() }
    if !model.ffmpegChecked { model.refreshFFmpeg() }
    gtk_window_present(typed(win))
}

private func subtitle(_ c: ComponentCategory) -> String {
    switch c {
    case .vocals, .instrumentals:
        let list = model.models.filter { ComponentCategory.of($0) == c }
        let active = list.first { model.inUse($0) }
        return "\(active?.shortName ?? "None chosen")\n\(list.filter(\.installed).count) of \(list.count) installed"
    case .tools:
        guard let f = model.ffmpeg else { return model.ffmpegChecked ? "ffmpeg not found" : "Looking…" }
        return "ffmpeg \(f.version)\n\(f.license.replacingOccurrences(of: "-or-later", with: "+")), optional"
    case .runtime:
        guard let r = model.runtime else { return "Asking the worker…" }
        return "Python \(r.python)\n\(r.allPermissive ? "All permissive" : "Check licences")"
    }
}

private func updateStatus() -> String {
    let short = DateFormatter(); short.timeStyle = .short; short.dateStyle = .none
    let waiting = model.models.filter(\.updateAvailable).count
    let pending = waiting == 0 ? "" : " \(waiting) update\(waiting == 1 ? "" : "s") waiting."
    let s: String
    switch model.updateState {
    case .idle: s = "Model updates not checked yet."
    case .off: s = "Checking for model updates at start is off (Settings)."
    case .noAddress: s = "No address for model updates is set yet (Settings)."
    case .checking: s = "Checking for model updates…"
    case .upToDate(let d): s = "Model list up to date (checked \(short.string(from: d)))."
    case .found(let d, let new, let updated):
        var parts: [String] = []
        if !updated.isEmpty { parts.append("\(updated.count) update\(updated.count == 1 ? "" : "s")") }
        if !new.isEmpty { parts.append("\(new.count) new model\(new.count == 1 ? "" : "s")") }
        s = "\(parts.joined(separator: " and ")) found at \(short.string(from: d))."
    case .failed(let e): s = "Update check failed: \(e)"
    }
    return s + pending
}

/// A coloured licence capsule; the text always says what the terms are.
func licenseBadge(_ text: String, _ licenseClass: String) -> Widget {
    css(label(text, ["sf-badge"]), licenseClass)
}

func licenseBadge(_ m: ModelInfo) -> Widget {
    let text: String
    switch m.licenseClass {
    case "no-licence": text = "No licence"
    case "copyleft": text = "GPL-3.0"
    case "permissive-caveat": text = "MIT, data caveat"
    case "non-commercial": text = "Non-commercial"
    default: text = m.license
    }
    return licenseBadge(text, m.licenseClass)
}

private func heading(_ c: ComponentCategory) -> Widget {
    let icon = gtk_image_new_from_icon_name(c.icon)!
    gtk_image_set_pixel_size(typed(icon), 32)
    return hbox(12, [icon, vbox(2, [label(c.title, ["title-2"]), label(c.blurb, ["dim-label"], wrap: true)])])
}

// MARK: Vocals and Instrumentals

private func modelsPage(_ c: ComponentCategory) -> Widget {
    let list = model.models.filter { ComponentCategory.of($0) == c }
    let box = vbox(16, [heading(c), comparison(list, c)])
    for m in list { append(box, modelCard(m)) }
    if !model.benchmarkMachine.isEmpty {
        append(box, label("Measured on \(model.benchmarkMachine) with its GPU: \(model.benchmarkMaterial). Quality is the signal-to-distortion ratio (SDR) against Suno's own stems: higher is better, and 0.3 dB or less is not a difference you will hear. Speed is seconds of audio per second of work, without loading the model: higher is faster.", ["caption", "dim-label"], wrap: true))
    }
    return scrolled(clamp(margins(box, 20), 780))
}

/// Two bar charts: quality and speed of every model of the step.
private func comparison(_ list: [ModelInfo], _ c: ComponentCategory) -> Widget {
    func chart(_ title: String, _ caption: String, _ bars: [(String, Double, String, Bool)]) -> Widget {
        let height = Int32(bars.count * 34 + 4)
        let canvas = Canvas(height: height) { cr, w, _ in
            let maxV = max(bars.map(\.1).max() ?? 1, 0.0001) * 1.35
            for (i, b) in bars.enumerated() {
                let y = Double(i) * 34
                text(cr, b.0, 0, y, RGB.fg.alpha(0.85), size: 8.5)
                let bw = (w - 4) * b.1 / maxV
                roundRect(cr, 0, y + 15, max(bw, 2), 12, 2, b.3 ? c.color : RGB.gray.alpha(0.45))
                text(cr, b.2, bw + 6, y + 13, RGB.fg.alpha(0.6), size: 8)
            }
        }
        return vbox(4, [label(title, ["heading"]), label(caption, ["caption", "dim-label"]), canvas.widget])
    }
    let quality = list.map { m in (m.shortName, m.mainScore ?? 0, m.mainScore.map { String(format: "%.1f dB", $0) } ?? "not measured", model.inUse(m)) }
    let speed = list.map { m in (m.shortName, m.speed ?? 0, m.speed.map { String(format: "%.2g×", $0) } ?? "not measured", model.inUse(m)) }
    let row = hbox(24, [expand(chart(c == .vocals ? "Vocal quality" : "Quality (drums, bass, other)", "dB, higher is better", quality), h: true),
                        expand(chart("Speed", "× real time, higher is faster", speed), h: true)])
    gtk_box_set_homogeneous(typed(row), 1)
    return group(nil, row)
}

private func modelCard(_ m: ModelInfo) -> Widget {
    let active = model.inUse(m)
    let status = label(active ? "✓ Active" : m.installed ? "Installed" : "Not installed", active ? ["accent"] : ["dim-label"])
    let top = hbox(8, [expand(label(m.name, ["heading"], wrap: true), h: true), status])
    let badges = hbox(6, [licenseBadge(m), label(m.openness == "open-source" ? "Open source" : "Open weights", ["caption", "dim-label"])])
    for t in model.tags(m) { append(badges, label(t, ["caption", "dim-label"])) }
    let box = vbox(8, [top, badges, label(m.summary, [], wrap: true)])
    if let speed = m.speed {
        let scores = m.scoredStems.compactMap { s in m.sdr[s].map { String(format: "%@ %.1f dB", s.capitalized, $0) } }.joined(separator: " · ")
        let mins = 240 / speed < 90 ? "\(Int((240 / speed).rounded())) s" : "\(Int((240 / speed / 60).rounded())) min"
        append(box, vbox(2, [label(scores, ["numeric"]), label("Quality in dB: higher is better.", ["caption", "dim-label"]),
                             label(String(format: "Speed %.2g× real time: a 4-minute song in about %@.", speed, mins))]))
    } else {
        append(box, label(m.installed ? "Not measured yet." : "Not measured: it is not installed.", ["dim-label"]))
    }
    // Details
    let details = vbox(6, [])
    for o in model.models where o.pass == m.pass && o.id != m.id {
        if let c = model.compare(m, with: o) { append(details, label("Against \(o.shortName): \(c).", [], wrap: true)) }
    }
    append(details, gtk_separator_new(GTK_ORIENTATION_HORIZONTAL), label("Licence: \(m.license)", ["heading"]))
    if let meaning = model.licenseClasses[m.licenseClass] { append(details, label(meaning, [], wrap: true)) }
    append(details, label(m.licenseNote, ["dim-label"], wrap: true), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL),
           label("\(m.openness == "open-source" ? "Open source" : "Open weights"). \(m.opennessNote)", [], wrap: true),
           label("Made by: \(m.maker)", ["dim-label"], wrap: true),
           label("Download: \(m.sizeText) from \(m.hosts), every file checked against a pinned SHA-256 checksum.\(m.uvrNames.isEmpty ? "" : " In Ultimate Vocal Remover 5 as “\(m.uvrNames.joined(separator: "”, “"))”.")", ["dim-label"], wrap: true))
    let expander = gtk_expander_new("Details")!
    gtk_expander_set_child(typed(expander), margins(details, 6))
    append(box, expander)
    // Actions
    let actions = hbox(8, [spacer()])
    if m.installed {
        let del = button("Delete…", ["destructive-action"]) { model.confirmDelete(m) }
        sensitive(del, !active)
        tooltip(del, active ? "Activate another model first" : "Move its files to the Trash")
        append(actions, del)
    }
    if m.updateAvailable {
        let u = button("Update \(m.updateSizeText)…", ["sf-gold-button"]) { model.confirmDownload(m) }
        sensitive(u, model.modelsBusy == nil)
        append(actions, u)
    }
    if !m.installed {
        let d = button("Download \(m.sizeText)…") { model.confirmDownload(m) }
        sensitive(d, model.modelsBusy == nil)
        append(actions, d)
    }
    let use = button(active ? "Active" : "Activate", ["suggested-action"]) { model.use(m) }
    sensitive(use, !active && m.installed)
    tooltip(use, m.installed ? "Use this model for \(m.pass == "vocals" ? "step 1" : "step 2")" : "Download or import it first")
    append(actions, use)
    append(box, actions)
    let card = group(nil, box)
    if m.updateAvailable { css(card, "sf-model", "update") }
    return card
}

// MARK: Tools and Runtime

private func prefGroup(_ title: String?, _ description: String? = nil) -> Widget {
    let g = adw_preferences_group_new()!
    if let title { adw_preferences_group_set_title(typed(g), title) }
    if let description { adw_preferences_group_set_description(typed(g), description) }
    return g
}

private func add(_ g: Widget, _ w: Widget) { adw_preferences_group_add(typed(g), w) }

private func ffmpegPage() -> Widget {
    let page = adw_preferences_page_new()!
    let intro = prefGroup(nil)
    add(intro, vbox(8, [heading(.tools), label("ffmpeg reads and writes compressed audio. Stem Forge uses your copy to let you hear how a streaming encode changes the master (the codec preview), and to predict YouTube's encodes in the export report. Separating, mixing and exporting WAVs never need it.", [], wrap: true)]))
    adw_preferences_page_add(typed(page), typed(intro))

    let here = prefGroup("This Computer")
    if let f = model.ffmpeg {
        let prog = row("Program", f.path); adw_action_row_set_subtitle_selectable(typed(prog), 1); add(here, prog)
        add(here, row("Version", f.version))
        let lic = row("Licence of this copy", nil)
        let badge = licenseBadge(f.license, f.nonfree ? "non-commercial" : "copyleft")
        gtk_widget_set_valign(badge, GTK_ALIGN_CENTER)
        adw_action_row_add_suffix(typed(lic), badge)
        add(here, lic)
        adw_preferences_group_set_description(typed(here), f.licenseNote)
    } else {
        adw_preferences_group_set_description(typed(here), model.ffmpegChecked
            ? "No ffmpeg found. Install it yourself if you want it, from your distribution (for example: sudo apt install ffmpeg). Stem Forge never downloads it."
            : "Looking…")
    }
    let choose = button("Choose…") { pick(.any, title: "Your ffmpeg Program", accept: "Use ffmpeg", parent: componentsWindow) { model.setFFmpeg($0[0].path) } }
    let buttons = hbox(8, [choose])
    if !model.prefs.ffmpegPath.isEmpty { append(buttons, button("Use the One Found Automatically") { model.setFFmpeg("") }) }
    gtk_widget_set_margin_top(buttons, 8)
    add(here, buttons)
    adw_preferences_page_add(typed(page), typed(here))

    let lic = prefGroup("Licence", "ffmpeg's licence depends on how it was built: LGPL by default, GPL when built with GPL parts, and not redistributable when built with non-free parts. Stem Forge reads the build of your copy and shows it above. Because it only runs your copy as a separate program, Stem Forge itself stays MIT either way.")
    adw_preferences_page_add(typed(page), typed(lic))
    return page
}

private func runtimePage() -> Widget {
    let page = adw_preferences_page_new()!
    let intro = prefGroup(nil)
    add(intro, vbox(8, [heading(.runtime), label("Python and PyTorch, which run the models in a separate worker process. Included with Stem Forge, so there is nothing to choose. On Linux, PyTorch is the CPU-only build: the default one brings NVIDIA's CUDA runtime, whose licence is not permissive.", [], wrap: true)]))
    adw_preferences_page_add(typed(page), typed(intro))
    let g = prefGroup(nil)
    if let r = model.runtime {
        let ok = label(r.allPermissive ? "✓ Every package has a permissive licence, so including them keeps Stem Forge MIT."
                                      : "⚠ Some packages do not declare a permissive licence; see below.",
                       [r.allPermissive ? "success" : "warning"], wrap: true)
        add(g, ok)
        add(g, row("Python", "\(r.python) (PSF-2.0)"))
        let interp = row("Interpreter", r.interpreter); adw_action_row_set_subtitle_selectable(typed(interp), 1); add(g, interp)
        adw_preferences_page_add(typed(page), typed(g))
        let pk = prefGroup("Packages, with the licence each declares")
        for p in r.packages {
            let rr = row("\(p.name) \(p.version)", nil)
            let l = label(p.license, p.permissive ? ["dim-label"] : ["warning"], wrap: true)
            gtk_label_set_xalign(typed(l), 1)
            gtk_label_set_max_width_chars(typed(l), 40)
            adw_action_row_add_suffix(typed(rr), l)
            add(pk, rr)
        }
        adw_preferences_page_add(typed(page), typed(pk))
    } else {
        adw_preferences_group_set_description(typed(g), "Asking the worker…")
        adw_preferences_page_add(typed(page), typed(g))
    }
    return page
}
