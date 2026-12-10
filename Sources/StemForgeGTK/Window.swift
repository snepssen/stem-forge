import CGtk
import Foundation
import StemForgeKit

// The main window: the header bar (open, the Stems / Analysis / Mix switcher,
// Auto-Mix, play, export, the project folder, Components and the main menu),
// and the pages: bring in a song, building, failed, and the project's three
// views. Laid out as the Mac window is (Sources/StemForgeMac/main.swift).

final class UI {
    var app: UnsafeMutablePointer<AdwApplication>!
    var window: Widget!
    var toasts: Widget!
    var autoBuild: Pipeline.Input?
    var autoProject: URL?
    var autoSpike: (URL, URL)?
    var autoTab: String?
    var exitCode: Int32 = 0
}
nonisolated(unsafe) let ui = UI()
nonisolated(unsafe) var componentsWindow: Widget?

func quitIfAuto() {
    if ui.autoBuild != nil || ui.autoSpike != nil {
        g_application_quit(UnsafeMutablePointer<GApplication>(OpaquePointer(ui.app)))
    }
}

func toast(_ text: String) {
    adw_toast_overlay_add_toast(typed(ui.toasts), adw_toast_new(text))
}

func time(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

/// The log of decisions, as a selectable text view that follows its end.
final class LogView {
    let widget: Widget
    private let view: Widget
    private let buffer: OpaquePointer
    private var shown = 0

    init() {
        view = gtk_text_view_new()!
        gtk_text_view_set_editable(typed(view), 0)
        gtk_text_view_set_cursor_visible(typed(view), 0)
        gtk_text_view_set_wrap_mode(typed(view), GTK_WRAP_WORD_CHAR)
        for side in [gtk_text_view_set_left_margin, gtk_text_view_set_right_margin, gtk_text_view_set_top_margin, gtk_text_view_set_bottom_margin] {
            side(typed(view), 10)
        }
        buffer = OpaquePointer(gtk_text_view_get_buffer(typed(view)))
        let s = scrolled(view)
        gtk_widget_set_size_request(s, -1, 140)
        widget = vbox(6, [label("Decisions", ["heading"]), css(s, "card")])
        model.watch(.log) { self.update() }
    }

    func update() {
        let lines = model.log
        if lines.count < shown { gtk_text_buffer_set_text(UnsafeMutablePointer(buffer), "", 0); shown = 0 }
        guard lines.count > shown else { return }
        var end = GtkTextIter()
        gtk_text_buffer_get_end_iter(UnsafeMutablePointer(buffer), &end)
        gtk_text_buffer_insert(UnsafeMutablePointer(buffer), &end, lines[shown...].joined(separator: "\n") + "\n", -1)
        shown = lines.count
        gtk_text_buffer_get_end_iter(UnsafeMutablePointer(buffer), &end)
        let mark = gtk_text_buffer_create_mark(UnsafeMutablePointer(buffer), nil, &end, 0)
        gtk_text_view_scroll_mark_onscreen(typed(view), mark)
    }
}

// MARK: The window

func buildWindow(_ app: UnsafeMutablePointer<AdwApplication>) {
    loadCSS()
    let window = adw_application_window_new(UnsafeMutablePointer<GtkApplication>(OpaquePointer(app)))!
    ui.window = window
    gtk_window_set_title(typed(window), "Stem Forge")
    gtk_window_set_default_size(typed(window), 1320, 860)
    gtk_widget_set_size_request(window, 760, 520)

    // Header
    let header = adw_header_bar_new()!
    let openMenu = menuButton(nil, icon: "list-add-symbolic", [
        ("Separate a Song…", { pick(.wav, title: "Song to Separate", accept: "Separate") { model.start(.init(source: $0[0])) } }),
        ("Use Suno Stems…", { pick(.folder, title: "Suno Stems Folder", accept: "Use Stems") { stemsDialog($0[0]) } }),
        nil,
        ("Open Project…", { openProjectDialog() }),
    ])
    tooltip(openMenu, "Bring in a song, Suno's stems, or open a project")
    let title = adw_window_title_new("Stem Forge", "")!
    adw_header_bar_pack_start(typed(header), openMenu)
    adw_header_bar_pack_start(typed(header), title)

    let views = adw_view_stack_new()!
    let switcher = adw_view_switcher_new()!
    adw_view_switcher_set_stack(typed(switcher), typed(views))
    adw_view_switcher_set_policy(typed(switcher), ADW_VIEW_SWITCHER_POLICY_WIDE)
    adw_header_bar_set_title_widget(typed(header), switcher)

    let mainMenu = menuButton(nil, icon: "open-menu-symbolic", [
        ("Export…", { beginExport() }),
        ("Analyse Again", { model.analyze(force: true) }),
        ("Auto-Mix Album…", { pick(.folders, title: "The Album's Stem Forge Projects", accept: "Auto-Mix Album") { model.autoMixAlbum($0) } }),
        nil,
        ("Settings", { settingsDialog() }),
        ("Keyboard Shortcuts", { shortcutsDialog() }),
        ("About Stem Forge", { aboutDialog() }),
    ])
    let components = iconButton("package-x-generic-symbolic", "Separation models and other components, with their licences") { showComponents(nil) }
    let folder = iconButton("folder-open-symbolic", "Show the project folder") { model.project.map { reveal($0.folder) } }
    let export = iconButton("document-send-symbolic", "Export the master (24-bit WAV), stems, a YouTube-ready file and the project file") { beginExport() }
    let play = iconButton("media-playback-start-symbolic", "Play (Space)") { model.togglePlay() }
    let auto = adw_split_button_new()!
    adw_split_button_set_icon_name(typed(auto), "starred-symbolic")
    on(auto, "clicked") { model.confirmAutoMix() }
    let targets = vbox(0, [])
    let targetPopover = gtk_popover_new()!
    gtk_popover_set_child(typed(targetPopover), targets)
    adw_split_button_set_popover(typed(auto), typed(targetPopover))
    func fillTargets() {
        clear(targets)
        gtk_box_append(typed(targets), margins(label("Target", ["heading"]), 6))
        var first: Widget?
        for p in model.profiles {
            let c = gtk_check_button_new_with_label(p.name)!
            if let f = first { gtk_check_button_set_group(typed(c), typed(f)) } else { first = c }
            gtk_check_button_set_active(typed(c), p.id == model.prefs.profileID ? 1 : 0)
            on(c, "toggled") {
                guard gtk_check_button_get_active(typed(c)) != 0 else { return }
                if model.mix != nil { model.setTarget(p.id) } else { model.prefs.profileID = p.id; model.emit(.mix) }
            }
            gtk_box_append(typed(targets), c)
        }
    }
    for w in [mainMenu, components, folder, export, play] { adw_header_bar_pack_end(typed(header), w) }
    adw_header_bar_pack_end(typed(header), auto)

    // Pages
    let stack = gtk_stack_new()!
    gtk_stack_set_transition_type(typed(stack), GTK_STACK_TRANSITION_TYPE_CROSSFADE)

    let empty = adw_status_page_new()!
    adw_status_page_set_icon_name(typed(empty), "audio-x-generic-symbolic")
    adw_status_page_set_title(typed(empty), "Bring In a Song")
    adw_status_page_set_description(typed(empty), "Drop a stereo WAV to separate it, or a folder of Suno stems. Your files are only read; everything Stem Forge makes goes into a project folder beside them.")
    let sep = button("Separate a Song…", ["pill", "suggested-action"]) { pick(.wav, title: "Song to Separate", accept: "Separate") { model.start(.init(source: $0[0])) } }
    let suno = button("Use Suno Stems…", ["pill"]) { pick(.folder, title: "Suno Stems Folder", accept: "Use Stems") { stemsDialog($0[0]) } }
    let openP = button("Open Project…", ["flat"]) { openProjectDialog() }
    let emptyButtons = vbox(12, [hbox(12, [sep, suno]), openP])
    gtk_widget_set_halign(emptyButtons, GTK_ALIGN_CENTER)
    gtk_widget_set_halign(gtk_widget_get_first_child(emptyButtons)!, GTK_ALIGN_CENTER)
    adw_status_page_set_child(typed(empty), emptyButtons)
    gtk_stack_add_named(typed(stack), empty, "empty")

    let runBar = progressBar()
    let runLabel = label("Starting…", ["dim-label"])
    let runLog = LogView()
    let running = margins(vbox(12, [runBar, hbox(12, [expand(runLabel, h: true), button("Cancel") { model.cancel() }]), expand(runLog.widget, v: true)]), 18)
    gtk_stack_add_named(typed(stack), running, "running")

    let failed = adw_status_page_new()!
    adw_status_page_set_icon_name(typed(failed), "dialog-warning-symbolic")
    adw_status_page_set_title(typed(failed), "Something went wrong")
    adw_status_page_set_child(typed(failed), button("Start Over", ["pill"]) { model.phase = .empty })
    gtk_stack_add_named(typed(stack), failed, "failed")

    let stemsPage = StemsPage()
    let analysisPage = AnalysisPage()
    let mixPage = MixPage()
    for (w, name, title, icon) in [(stemsPage.widget, "stems", "Stems", "view-list-symbolic"),
                                   (analysisPage.widget, "analysis", "Analysis", "applications-science-symbolic"),
                                   (mixPage.widget, "mix", "Mix", "audio-speakers-symbolic")] {
        let page = adw_view_stack_add_titled(typed(views), w, name, title)
        adw_view_stack_page_set_icon_name(page, icon)
    }
    onNotify(views, "visible-child-name") {
        guard let n = adw_view_stack_get_visible_child_name(typed(views)) else { return }
        let tab = ProjectTab(rawValue: String(cString: n)) ?? .stems
        if tab != model.tab { model.tab = tab; model.emit(.selection) }
    }
    gtk_stack_add_named(typed(stack), views, "ready")

    ui.toasts = adw_toast_overlay_new()!
    adw_toast_overlay_set_child(typed(ui.toasts), stack)
    let tv = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(typed(tv), header)
    adw_toolbar_view_set_content(typed(tv), ui.toasts)
    adw_application_window_set_content(typed(window), tv)

    // Drag a WAV or a stems folder onto the window.
    let drop = gtk_drop_target_new(g_file_get_type(), GDK_ACTION_COPY)!
    typealias Dropped = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<GValue>?, Double, Double, UnsafeMutableRawPointer?) -> gboolean
    let dropped: Dropped = { _, value, _, _, _ in
        guard let value, let obj = g_value_get_object(value), let path = g_file_get_path(OpaquePointer(obj)) else { return 0 }
        let url = URL(fileURLWithPath: String(cString: path))
        g_free(path)
        return handleDrop(url) ? 1 : 0
    }
    connect(UnsafeMutableRawPointer(drop), "drop", unsafeBitCast(dropped, to: GCallback.self), ())
    gtk_widget_add_controller(window, drop)

    // State → widgets
    func refresh() {
        let ready = model.phase == .ready
        switch model.phase {
        case .empty: gtk_stack_set_visible_child_name(typed(stack), "empty")
        case .running(let stage, let f):
            gtk_stack_set_visible_child_name(typed(stack), "running")
            setFraction(runBar, f)
            setText(runLabel, "\(stage)… \(Int(f * 100)) %")
        case .ready:
            gtk_stack_set_visible_child_name(typed(stack), "ready")
            adw_view_stack_set_visible_child_name(typed(views), model.tab.rawValue)
        case .failed(let m):
            gtk_stack_set_visible_child_name(typed(stack), "failed")
            adw_status_page_set_description(typed(failed), m)
        }
        visible(switcher, ready)
        if let p = model.project {
            adw_window_title_set_title(typed(title), p.folder.deletingPathExtension().lastPathComponent)
            adw_window_title_set_subtitle(typed(title), p.file.mode == "separate" ? "Separated from the mix" : "From Suno stems")
            gtk_window_set_title(typed(window), "\(p.folder.deletingPathExtension().lastPathComponent) — Stem Forge")
        } else {
            adw_window_title_set_title(typed(title), ready ? "" : "Stem Forge")
            adw_window_title_set_subtitle(typed(title), "")
        }
        for w in [auto, play, export, folder] { visible(w, ready) }
        sensitive(auto, model.canAutoMix)
        sensitive(export, canExport)
        sensitive(openMenu, { if case .running = model.phase { return false }; return true }())
        gtk_widget_set_tooltip_text(auto, "Mix and master this song for \(model.profile.name), every decision explained (the arrow picks the target)")
        fillTargets()
        gtk_button_set_icon_name(typed(play), model.playing ? "media-playback-stop-symbolic" : "media-playback-start-symbolic")
        if model.updatesForSelected { gtk_widget_add_css_class(components, "sf-gold") } else { gtk_widget_remove_css_class(components, "sf-gold") }
        tooltip(components, model.updatesForSelected ? "An update is available for a model you use" : "Separation models and other components, with their licences")
    }
    model.watch(.phase, .project, .mix, .analysis, .transport, .models, .export, body: refresh)
    refresh()

    // Keyboard
    shortcut(window, "<Control>o") { pick(.wav, title: "Song to Separate", accept: "Separate") { model.start(.init(source: $0[0])) } }
    shortcut(window, "<Control><Shift>o") { pick(.folder, title: "Suno Stems Folder", accept: "Use Stems") { stemsDialog($0[0]) } }
    shortcut(window, "<Control>e") { beginExport() }
    shortcut(window, "<Control><Shift>m") { model.confirmAutoMix() }
    shortcut(window, "<Control>comma") { settingsDialog() }
    shortcut(window, "<Control><Shift>s") {
        if let w = snapshotTargets[model.tab.rawValue] { saveSnapshot(w, model.tab.rawValue) }
        if let d = snapshotTargets["dialog"], gtk_widget_get_root(d) != nil { saveSnapshot(d, "dialog") }
        saveSnapshot(window, "window")
    }
    shortcut(window, "<Control>z") { model.undo(); toastUndo() }
    shortcut(window, "<Control><Shift>z") { model.redo() }
    shortcut(window, "<Control>1") { switchTab(.stems, views) }
    shortcut(window, "<Control>2") { switchTab(.analysis, views) }
    shortcut(window, "<Control>3") { switchTab(.mix, views) }
    shortcut(window, "<Control><Alt>1") { if model.mix != nil { model.setListen(.processed) } }
    shortcut(window, "<Control><Alt>2") { if model.mix != nil { model.setListen(.original) } }
    shortcut(window, "<Control><Alt>3") { if model.mix != nil { model.setListen(.codec) } }
    shortcut(window, "<Control><Alt>b") { if model.mix != nil { model.toggleAB() } }
    // Space plays, unless a text field has the focus.
    let keys = gtk_event_controller_key_new()!
    gtk_event_controller_set_propagation_phase(keys, GTK_PHASE_CAPTURE)
    typealias Key = @convention(c) (UnsafeMutableRawPointer?, guint, guint, GdkModifierType, UnsafeMutableRawPointer?) -> gboolean
    let pressed: Key = { _, keyval, _, state, _ in
        guard keyval == guint(GDK_KEY_space), state.rawValue & (GDK_CONTROL_MASK.rawValue | GDK_ALT_MASK.rawValue) == 0,
              model.phase == .ready else { return 0 }
        if let f = gtk_root_get_focus(OpaquePointer(ui.window)), g_type_check_instance_is_a(UnsafeMutablePointer(OpaquePointer(f)), gtk_text_get_type()) != 0 { return 0 }
        model.togglePlay()
        return 1
    }
    connect(UnsafeMutableRawPointer(keys), "key-pressed", unsafeBitCast(pressed, to: GCallback.self), ())
    gtk_widget_add_controller(window, keys)

    gtk_window_present(typed(window))
    model.refreshModels(atLaunch: ui.autoBuild == nil && ui.autoSpike == nil)

    if let input = ui.autoBuild { model.start(input) }
    else if let p = ui.autoProject { model.openProject(at: p) }
    else if let (s, o) = ui.autoSpike { runSpike(s, o) }
    if let t = ui.autoTab, let tab = ProjectTab(rawValue: t) { after(300) { switchTab(tab, views) } }
}

func switchTab(_ tab: ProjectTab, _ views: Widget) {
    guard model.phase == .ready else { return }
    model.tab = tab
    adw_view_stack_set_visible_child_name(typed(views), tab.rawValue)
    model.emit(.selection)
}

func toastUndo() { if model.mix != nil { toast("Undone") } }

func handleDrop(_ url: URL) -> Bool {
    var dir: ObjCBool = false
    FileManager.default.fileExists(atPath: url.path, isDirectory: &dir)
    if dir.boolValue {
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(ProjectFile.fileName).path) {
            model.openProject(at: url)
        } else {
            stemsDialog(url)
        }
    } else if url.pathExtension.lowercased() == "wav" {
        model.start(.init(source: url))
    } else if url.lastPathComponent.hasSuffix(".\(ExportManifest.fileExtension)") {
        model.openProject(at: url)
    } else {
        return false
    }
    return true
}

/// A project folder, or an export's .stemforge.json.
func openProjectDialog() {
    ask("Open", "Open a “(Stem Forge)” project folder, or an export’s project file (.stemforge.json).",
        [("cancel", "Cancel", ADW_RESPONSE_DEFAULT), ("file", "Export File…", ADW_RESPONSE_DEFAULT), ("folder", "Project Folder…", ADW_RESPONSE_SUGGESTED)]) { r in
        switch r {
        case "folder": pick(.folder, title: "Stem Forge Project", accept: "Open") { model.openProject(at: $0[0]) }
        case "file": pick(.json, title: "Export's Project File", accept: "Open") { model.openProject(at: $0[0]) }
        default: break
        }
    }
}

/// Mode B: Suno's stems, with the full mix as an optional extra.
func stemsDialog(_ folder: URL) {
    ask("Use Suno Stems",
        "“\(folder.lastPathComponent)”\n\nWithout an original, the stems together are the song and the residual is silent. Suno renders its stems apart from its master, so with the master as original the residual holds the difference between the two, often a large part of the sound.",
        [("cancel", "Cancel", ADW_RESPONSE_DEFAULT), ("original", "Add Original Mix…", ADW_RESPONSE_DEFAULT), ("stems", "Stems Only", ADW_RESPONSE_SUGGESTED)]) { r in
        switch r {
        case "stems": model.start(.init(source: folder))
        case "original": pick(.wav, title: "Original Mix", accept: "Use as Original") { model.start(.init(source: folder, original: $0[0])) }
        default: break
        }
    }
}

// MARK: The Stems page

final class StemsPage {
    let widget: Widget
    private let list = boxedList()
    private let nullLabel = label("", [], wrap: true)
    private let timeLabel = label("0:00", ["dim-label", "numeric"])
    private let slider: Slider
    private let log = LogView()

    init() {
        slider = Slider(min: 0, max: 1, step: 0.001, value: 0, width: 200) { model.seek(to: $0) }
        gtk_widget_set_hexpand(slider.widget, 1)
        let content = vbox(12, [list, hbox(12, [slider.widget, timeLabel]), nullLabel, expand(log.widget, v: true)])
        widget = margins(content, 18)
        snapshotTargets["stems"] = widget
        model.watch(.project, .listen) { self.rebuild() }
        model.watch(.transport) { self.tick() }
    }

    private func rebuild() {
        gtk_list_box_remove_all(typed(list))
        guard let p = model.project else { return }
        for s in p.file.stems {
            let members = s.members.isEmpty ? (s.group == "residual" ? "What no stem holds" : "—") : s.members.joined(separator: ", ")
            let r = row(s.label, "\(s.energyDBFS.map { String(format: "%.1f dBFS", $0) } ?? "—") · \(members)")
            let c = gtk_check_button_new()!
            gtk_check_button_set_active(typed(c), model.muted.contains(s.group) ? 0 : 1)
            tooltip(c, model.muted.contains(s.group) ? "Unmute \(s.label)" : "Mute \(s.label)")
            let g = s.group
            on(c, "toggled") {
                let on = gtk_check_button_get_active(typed(c)) != 0
                if on == model.muted.contains(g) { model.toggleMute(g) }
            }
            adw_action_row_add_prefix(typed(r), c)
            adw_action_row_set_activatable_widget(typed(r), c)
            gtk_list_box_append(typed(list), r)
        }
        if let n = p.file.nullTest {
            setText(nullLabel, n.passed
                ? "✓ Bypassed mix nulls against the original (\(n.identicalBits ? "bit-identical" : String(format: "%.1f dBFS", n.residualPeakDBFS)))."
                : String(format: "✗ Bypassed mix does not null: residual peak %.1f dBFS.", n.residualPeakDBFS))
        } else {
            setText(nullLabel, "")
        }
        tick()
    }

    private func tick() {
        guard let p = model.project else { return }
        slider.value = model.playhead
        setText(timeLabel, time(model.playhead * Double(p.file.frames) / p.file.sampleRate))
    }
}

// MARK: Settings

func settingsDialog() {
    let d = gwidget(adw_preferences_dialog_new()!)
    let page = adw_preferences_page_new()!
    let general = adw_preferences_group_new()!

    let device = adw_combo_row_new()!
    adw_preferences_row_set_title(typed(device), "Process on")
    let devices = [("auto", "Automatic"), ("cpu", "CPU")]
    var names = devices.map { strdup($0.1) } + [nil]
    let list = names.withUnsafeMutableBufferPointer { b in
        b.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: b.count) { gtk_string_list_new($0)! }
    }
    names.forEach { free($0) }
    adw_combo_row_set_model(typed(device), list)
    adw_combo_row_set_selected(typed(device), guint(devices.firstIndex { $0.0 == model.prefs.device } ?? 0))
    onNotify(device, "selected") { model.prefs.device = devices[Int(adw_combo_row_get_selected(typed(device)))].0 }
    adw_preferences_group_add(typed(general), device)

    let projects = row("Projects", nil)
    func showFolder() { adw_action_row_set_subtitle(typed(projects), model.prefs.projectsFolder.isEmpty ? "Next to the source" : model.prefs.projectsFolder) }
    showFolder()
    let choose = button("Choose…") { pick(.folder, title: "Projects Folder", accept: "Use Folder", parent: d) { model.prefs.projectsFolder = $0[0].path; showFolder() } }
    let reset = button("Reset") { model.prefs.projectsFolder = ""; showFolder() }
    for b in [reset, choose] { gtk_widget_set_valign(b, GTK_ALIGN_CENTER); adw_action_row_add_suffix(typed(projects), b) }
    adw_preferences_group_add(typed(general), projects)
    let models = row("Models", AppPaths.models.path)
    adw_action_row_set_subtitle_selectable(typed(models), 1)
    adw_preferences_group_add(typed(general), models)
    adw_preferences_page_add(typed(page), typed(general))

    let updates = adw_preferences_group_new()!
    adw_preferences_group_set_description(typed(updates), "At each start, Stem Forge fetches the published model list from this address: one request, nothing sent but the request itself. Models are only downloaded when you choose Download or Update.")
    let atStart = adw_switch_row_new()!
    adw_preferences_row_set_title(typed(atStart), "Check for model updates at start")
    adw_switch_row_set_active(typed(atStart), model.prefs.checkUpdatesAtStart ? 1 : 0)
    let address = adw_entry_row_new()!
    adw_preferences_row_set_title(typed(address), "Model list address")
    gtk_editable_set_text(OpaquePointer(address), model.prefs.updateURL)
    sensitive(address, model.prefs.checkUpdatesAtStart)
    onNotify(atStart, "active") {
        model.prefs.checkUpdatesAtStart = adw_switch_row_get_active(typed(atStart)) != 0
        sensitive(address, model.prefs.checkUpdatesAtStart)
    }
    on(address, "changed") { model.prefs.updateURL = String(cString: gtk_editable_get_text(OpaquePointer(address))) }
    adw_preferences_group_add(typed(updates), atStart)
    adw_preferences_group_add(typed(updates), address)
    adw_preferences_page_add(typed(page), typed(updates))

    adw_preferences_dialog_add(typed(d), typed(page))
    adw_dialog_present(typed(d), ui.window)
}

func shortcutsDialog() {
    let lines = [
        ("Ctrl+O", "Separate a song"), ("Ctrl+Shift+O", "Use Suno stems"), ("Ctrl+E", "Export"),
        ("Ctrl+Shift+M", "Auto-Mix"), ("Ctrl+1 / 2 / 3", "Stems, Analysis, Mix"), ("Space", "Play or stop"),
        ("Ctrl+Alt+1 / 2 / 3", "Listen to processed, original, through the codec"), ("Ctrl+Alt+B", "Switch A/B"),
        ("Ctrl+Z / Ctrl+Shift+Z", "Undo, redo a change to the mix"), ("Ctrl+,", "Settings"),
    ]
    tell("Keyboard Shortcuts", lines.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n"))
}

func aboutDialog() {
    let a = gwidget(adw_about_dialog_new()!)
    adw_about_dialog_set_application_name(typed(a), "Stem Forge")
    adw_about_dialog_set_application_icon(typed(a), "audio-x-generic")
    adw_about_dialog_set_version(typed(a), "\(AppPaths.appVersion) (\(AppPaths.coreVersion))")
    adw_about_dialog_set_comments(typed(a), "Splits a Suno song into stems, analyses them, and mixes and masters it for car speakers, phones, laptops and YouTube. Local-first: no telemetry, no account.")
    adw_about_dialog_set_website(typed(a), "https://snepssen.github.io/stem-forge/")
    adw_about_dialog_set_license_type(typed(a), GTK_LICENSE_MIT_X11)
    adw_about_dialog_set_developer_name(typed(a), "snepssen")
    adw_dialog_present(typed(a), ui.window)
}

// MARK: The Phase 0 spike (CI)

func runSpike(_ stems: URL, _ out: URL) {
    model.phase = .running(stage: "Spike", fraction: 0)
    let nullDevice = ProcessInfo.processInfo.environment["STEMFORGE_NULL_DEVICE"] == "1"
    background({ try Spike.run(stems: stems, output: out, muted: true, backend: nullDevice ? .null : .system) { line in onMain { model.log.append(line) } } }) { r in
        switch r {
        case .success(let rep):
            model.log.append("live: \(rep.live.backend), \(rep.liveTiming.calls) callbacks, \(rep.liveTiming.callsOverBudget) over budget")
            print(rep.passed ? "PASS" : "FAIL")
            ui.exitCode = rep.passed ? 0 : 1
        case .failure(let e): print("Spike failed: \(e)"); ui.exitCode = 1
        }
        quitIfAuto()
    }
}
