import CGtk
import Foundation
import StemForgeKit

// Stem Forge on Linux, Phase 1: GTK4 + libadwaita over StemForgeKit, the same
// shape as Voice Forge's Linux build (C API imported directly, GLib's main
// loop, work handed back with g_idle_add).
//
//   StemForgeGTK                                   the window
//   StemForgeGTK --project <folder>                open a project
//   StemForgeGTK --build <song.wav | stems> [--original mix.wav] [--projects DIR]
//                                                  build a project in the window, print, quit (CI / xvfb)
//   StemForgeGTK --spike <stems> <out>             the Phase 0 spike, print, quit

typealias Widget = UnsafeMutablePointer<GtkWidget>
func op(_ w: Widget) -> OpaquePointer { OpaquePointer(w) }
func typed<T>(_ w: Widget) -> UnsafeMutablePointer<T> { UnsafeMutablePointer<T>(OpaquePointer(w)) }
/// GTK's final classes (GtkLabel, GtkStack, GtkListBox…) come into Swift as
/// opaque pointers; this overload covers them.
func typed(_ w: Widget) -> OpaquePointer { OpaquePointer(w) }
func gwidget<T>(_ p: UnsafeMutablePointer<T>) -> Widget { Widget(OpaquePointer(p)) }

// MARK: Closures for C callbacks

nonisolated(unsafe) private var closures: [Int: Any] = [:]
nonisolated(unsafe) private var nextClosure = 0
func keep(_ c: Any) -> UnsafeMutableRawPointer {
    nextClosure += 1
    closures[nextClosure] = c
    return UnsafeMutableRawPointer(bitPattern: nextClosure)!
}
func closure<T>(_ data: UnsafeMutableRawPointer?) -> T? { closures[Int(bitPattern: data)] as? T }

typealias Handler2 = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
typealias Handler3 = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void

/// Signals of the shape (instance, user_data): clicked, toggled, destroy.
func on(_ w: Widget, _ signal: String, _ body: @escaping () -> Void) {
    let h: Handler2 = { _, data in (closure(data) as (() -> Void)?)?() }
    g_signal_connect_data(UnsafeMutableRawPointer(w), signal, unsafeBitCast(h, to: GCallback.self), keep(body), nil,
                          GConnectFlags(rawValue: 0))
}

private let pendingLock = NSLock()
nonisolated(unsafe) private var pending: [() -> Void] = []
func onMain(_ work: @escaping () -> Void) {
    pendingLock.lock(); pending.append(work); pendingLock.unlock()
    g_idle_add({ _ in
        pendingLock.lock(); let due = pending; pending = []; pendingLock.unlock()
        due.forEach { $0() }
        return 0
    }, nil)
}

// MARK: Small widget helpers

func label(_ text: String, _ classes: [String] = [], wrap: Bool = false) -> Widget {
    let l = gtk_label_new(text)!
    gtk_label_set_xalign(typed(l), 0)
    if wrap { gtk_label_set_wrap(typed(l), 1) }
    classes.forEach { gtk_widget_add_css_class(l, $0) }
    return l
}

func button(_ text: String, _ classes: [String] = [], _ body: @escaping () -> Void) -> Widget {
    let b = gtk_button_new_with_label(text)!
    classes.forEach { gtk_widget_add_css_class(b, $0) }
    on(b, "clicked", body)
    return b
}

func vbox(_ spacing: Int32, _ children: [Widget]) -> Widget {
    let b = gtk_box_new(GTK_ORIENTATION_VERTICAL, spacing)!
    children.forEach { gtk_box_append(typed(b), $0) }
    return b
}

func hbox(_ spacing: Int32, _ children: [Widget]) -> Widget {
    let b = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, spacing)!
    children.forEach { gtk_box_append(typed(b), $0) }
    return b
}

func margins(_ w: Widget, _ m: Int32) -> Widget {
    gtk_widget_set_margin_start(w, m); gtk_widget_set_margin_end(w, m)
    gtk_widget_set_margin_top(w, m); gtk_widget_set_margin_bottom(w, m)
    return w
}

func row(_ title: String, _ subtitle: String?) -> Widget {
    let r = adw_action_row_new()!
    adw_preferences_row_set_use_markup(typed(r), 0)   // titles hold user text such as "Snow & Cake"
    adw_preferences_row_set_title(typed(r), title)
    if let s = subtitle { adw_action_row_set_subtitle(typed(r), s) }
    return r
}

func boxedList() -> Widget {
    let l = gtk_list_box_new()!
    gtk_list_box_set_selection_mode(typed(l), GTK_SELECTION_NONE)
    gtk_widget_add_css_class(l, "boxed-list")
    return l
}

/// A message dialog with responses; `body` gets the chosen response id.
func ask(_ heading: String, _ text: String, _ responses: [(String, String, Bool)], _ body: @escaping (String) -> Void) {
    let d = adw_message_dialog_new(typed(ui.window), heading, text)!
    for (id, title, suggested) in responses {
        adw_message_dialog_add_response(typed(d), id, title)
        if suggested { adw_message_dialog_set_response_appearance(typed(d), id, ADW_RESPONSE_SUGGESTED) }
    }
    adw_message_dialog_set_close_response(typed(d), responses.first?.0 ?? "close")
    let h: Handler3 = { _, response, data in
        let id = response.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
        (closure(data) as ((String) -> Void)?)?(id)
    }
    g_signal_connect_data(UnsafeMutableRawPointer(d), "response", unsafeBitCast(h, to: GCallback.self), keep(body), nil,
                          GConnectFlags(rawValue: 0))
    gtk_window_present(typed(d))
}

func tell(_ heading: String, _ text: String) { ask(heading, text, [("close", "Close", false)]) { _ in } }

/// GtkFileDialog: a WAV file or a folder.
func pick(folder: Bool, title: String, _ body: @escaping (URL) -> Void) {
    let d = gtk_file_dialog_new()!
    gtk_file_dialog_set_title(d, title)
    if !folder {
        let f = gtk_file_filter_new()!
        gtk_file_filter_set_name(f, "WAV audio")
        gtk_file_filter_add_suffix(f, "wav")
        gtk_file_filter_add_suffix(f, "WAV")
        gtk_file_dialog_set_default_filter(d, f)
    }
    let cb: GAsyncReadyCallback = { source, result, data in
        let dialog = OpaquePointer(source)
        var file: OpaquePointer?
        let isFolder = (closure(data) as (Bool, (URL) -> Void)?)?.0 ?? false
        if isFolder {
            file = gtk_file_dialog_select_folder_finish(dialog, result, nil)
        } else {
            file = gtk_file_dialog_open_finish(dialog, result, nil)
        }
        guard let file, let path = g_file_get_path(file) else { return }
        let url = URL(fileURLWithPath: String(cString: path))
        g_free(path)
        g_object_unref(UnsafeMutableRawPointer(file))
        (closure(data) as (Bool, (URL) -> Void)?)?.1(url)
    }
    if folder {
        gtk_file_dialog_select_folder(d, typed(ui.window), nil, cb, keep((true, body)))
    } else {
        gtk_file_dialog_open(d, typed(ui.window), nil, cb, keep((false, body)))
    }
}

// MARK: State

final class UI {
    var app: UnsafeMutablePointer<AdwApplication>!
    var window: Widget!
    var stack: Widget!
    var progress: Widget!
    var progressLabel: Widget!
    var stemList: Widget!
    var nullLabel: Widget!
    var timeLabel: Widget!
    var playButton: Widget!
    var logBuffer: UnsafeMutablePointer<GtkTextBuffer>!
    var subtitle: Widget!
    var busy: [Widget] = []

    var worker: WorkerClient?
    var project: Project?
    var live: LiveOutput?
    var muted: Set<Int> = []
    var timer: guint = 0
    var models: [[String: Any]] = []

    var autoBuild: Pipeline.Input?
    var autoProject: URL?
    var autoSpike: (URL, URL)?
    var exitCode: Int32 = 0

    let defaults = UserDefaults.standard
    var vocalsModel: String {
        get { defaults.string(forKey: "vocalsModel") ?? SeparationSettings().vocalsModel }
        set { defaults.set(newValue, forKey: "vocalsModel") }
    }
    var instrumentsModel: String {
        get { defaults.string(forKey: "instrumentsModel") ?? SeparationSettings().instrumentsModel }
        set { defaults.set(newValue, forKey: "instrumentsModel") }
    }
}
nonisolated(unsafe) let ui = UI()

func say(_ line: String) {
    print(line)
    var end = GtkTextIter()
    gtk_text_buffer_get_end_iter(ui.logBuffer, &end)
    gtk_text_buffer_insert(ui.logBuffer, &end, line + "\n", -1)
}

func clearLog() { gtk_text_buffer_set_text(ui.logBuffer, "", 0) }

func setBusy(_ b: Bool) { ui.busy.forEach { gtk_widget_set_sensitive($0, b ? 0 : 1) } }

func show(_ page: String) { gtk_stack_set_visible_child_name(typed(ui.stack), page) }

func worker() throws -> WorkerClient {
    if let w = ui.worker { return w }
    let (py, script) = try WorkerClient.locate()
    let w = try WorkerClient(python: py, script: script)
    ui.worker = w
    return w
}

func quitIfAuto() {
    if ui.autoBuild != nil || ui.autoSpike != nil {
        g_application_quit(UnsafeMutablePointer<GApplication>(OpaquePointer(ui.app)))
    }
}

// MARK: Building a project

func start(_ base: Pipeline.Input) {
    var input = base
    var s = SeparationSettings()
    s.vocalsModel = ui.vocalsModel
    s.instrumentsModel = ui.instrumentsModel
    input.settings = s
    stop()
    ui.project = nil
    clearLog()
    show("running")
    setBusy(true)
    gtk_progress_bar_set_fraction(typed(ui.progress), 0)
    let job = input
    DispatchQueue.global(qos: .userInitiated).async {
        let result = Result { try Pipeline.run(job, worker: try worker(), progress: { f, stage in
            onMain {
                gtk_progress_bar_set_fraction(typed(ui.progress), f)
                gtk_label_set_text(typed(ui.progressLabel), "\(stage)… \(Int(f * 100)) %")
            }
        }, log: { line in onMain { say(line) } }) }
        onMain {
            setBusy(false)
            switch result {
            case .success(let p):
                showProject(p)
                ui.exitCode = p.file.nullTest?.passed == true ? 0 : 1
                print("NULL \(p.file.nullTest.map { "\($0)" } ?? "missing")")
            case .failure(let e):
                show("empty")
                tell("Something went wrong", "\(e)")
                print("FAILED \(e)")
                ui.exitCode = 1
            }
            quitIfAuto()
        }
    }
}

func openStems(_ folder: URL) {
    ask("Use Suno Stems",
        "Without an original, the stems together are the song and the residual is silent. Suno renders its stems apart from its master, so with the master as original the residual holds the difference between the two, often a large part of the sound.",
        [("cancel", "Cancel", false), ("original", "Add Original Mix…", false), ("stems", "Stems Only", true)]) { r in
        switch r {
        case "stems": start(.init(source: folder))
        case "original": pick(folder: false, title: "Original Mix") { mix in start(.init(source: folder, original: mix)) }
        default: break
        }
    }
}

func openProject(_ folder: URL) {
    do {
        let p = try Project(folder: folder)
        stop()
        clearLog()
        p.file.log.forEach(say)
        showProject(p)
    } catch {
        tell("Not a Stem Forge project", "\(error)")
    }
}

func showProject(_ p: Project) {
    ui.project = p
    ui.muted = []
    gtk_list_box_remove_all(typed(ui.stemList))
    for (i, s) in p.file.stems.enumerated() {
        let members = s.members.isEmpty ? (s.group == "residual" ? "What no stem holds" : "") : s.members.joined(separator: ", ")
        let level = s.energyDBFS.map { String(format: "%.1f dBFS", $0) } ?? "—"
        let r = row(s.label, members.isEmpty ? level : "\(level) · \(members)")
        let check = gtk_check_button_new()!
        gtk_check_button_set_active(typed(check), 1)
        gtk_widget_set_tooltip_text(check, "Play this stem")
        on(check, "toggled") {
            if gtk_check_button_get_active(typed(check)) != 0 { ui.muted.remove(i) } else { ui.muted.insert(i) }
            ui.project?.mixer.setBypassed(muted: ui.muted)
        }
        adw_action_row_add_prefix(typed(r), check)
        adw_action_row_set_activatable_widget(typed(r), check)
        gtk_list_box_append(typed(ui.stemList), r)
    }
    if let n = p.file.nullTest {
        gtk_label_set_text(typed(ui.nullLabel), n.passed
            ? "✓ Bypassed mix nulls against the original (\(n.identicalBits ? "bit-identical" : String(format: "%.1f dBFS", n.residualPeakDBFS)))."
            : String(format: "✗ Bypassed mix does not null: residual peak %.1f dBFS.", n.residualPeakDBFS))
    }
    gtk_label_set_text(typed(ui.subtitle), p.folder.lastPathComponent)
    gtk_widget_set_sensitive(ui.playButton, 1)
    show("project")
}

// MARK: Listening

func play() {
    guard let p = ui.project else { return }
    p.mixer.setBypassed(muted: ui.muted)
    if p.mixer.playhead >= p.mixer.length { p.mixer.reset() } else { p.mixer.reset(playhead: p.mixer.playhead) }
    let out = LiveOutput(mixer: p.mixer, bufferFrames: 256, muted: false)
    do {
        try out.start()
        ui.live = out
        gtk_button_set_label(typed(ui.playButton), "Stop")
        ui.timer = g_timeout_add(200, { _ in
            guard let p = ui.project, ui.live != nil else { return 0 }
            let s = Double(p.mixer.playhead) / p.file.sampleRate
            gtk_label_set_text(typed(ui.timeLabel), String(format: "%d:%02d", Int(s) / 60, Int(s) % 60))
            if p.mixer.playhead >= p.mixer.length { stop(); return 0 }
            return 1
        }, nil)
    } catch {
        tell("Could not play", "\(error)")
    }
}

func stop() {
    ui.live?.stop()
    ui.live = nil
    if ui.timer != 0 { g_source_remove(ui.timer); ui.timer = 0 }
    if ui.playButton != nil { gtk_button_set_label(typed(ui.playButton), "Play") }
}

// MARK: Models

func modelsWindow() {
    let win = adw_window_new()!
    gtk_window_set_title(typed(win), "Separation Models")
    gtk_window_set_modal(typed(win), 1)
    gtk_window_set_transient_for(typed(win), typed(ui.window))
    gtk_window_set_default_size(typed(win), 620, 560)

    let content = vbox(12, [])
    let status = label("", ["dim-label"])
    func refresh() {
        var child = gtk_widget_get_first_child(content)
        while let c = child { child = gtk_widget_get_next_sibling(c); gtk_box_remove(typed(content), c) }
        let dir = AppPaths.models.path
        do {
            let r = try worker().call("list_models", ["models_dir": dir])
            ui.models = r["models"] as? [[String: Any]] ?? []
        } catch {
            gtk_box_append(typed(content), label("The worker did not start: \(error)", [], wrap: true))
            return
        }
        for (pass, title) in [("vocals", "Pass 1: vocals and instrumental"), ("instruments", "Pass 2: instruments")] {
            gtk_box_append(typed(content), label(title, ["heading"]))
            let list = boxedList()
            var group: Widget?
            for m in ui.models where m["pass"] as? String == pass {
                let id = m["id"] as? String ?? ""
                let installed = m["installed"] as? Bool ?? false
                let lic = m["license"] as? String ?? "unknown"
                let flagged = (m["license_class"] as? String ?? "") != "permissive"
                let r = row((m["name"] as? String ?? id) + ((m["default"] as? Bool ?? false) ? "  (default)" : ""),
                            (flagged ? "⚠ " : "") + "Licence: \(lic)")
                gtk_widget_set_tooltip_text(r, m["license_note"] as? String ?? "")
                let radio = gtk_check_button_new()!
                if let g = group { gtk_check_button_set_group(typed(radio), typed(g)) } else { group = radio }
                gtk_check_button_set_active(typed(radio), (pass == "vocals" ? ui.vocalsModel : ui.instrumentsModel) == id ? 1 : 0)
                gtk_widget_set_sensitive(radio, installed ? 1 : 0)
                on(radio, "toggled") {
                    guard gtk_check_button_get_active(typed(radio)) != 0 else { return }
                    if pass == "vocals" { ui.vocalsModel = id } else { ui.instrumentsModel = id }
                }
                adw_action_row_add_prefix(typed(r), radio)
                if installed {
                    adw_action_row_add_suffix(typed(r), label("Installed", ["dim-label"]))
                } else {
                    let bytes = m["download_bytes"] as? Double ?? 0
                    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                    let b = button("Download \(size)…") { confirmDownload(m, status, refresh) }
                    gtk_widget_set_valign(b, GTK_ALIGN_CENTER)
                    adw_action_row_add_suffix(typed(r), b)
                }
                gtk_list_box_append(typed(list), r)
            }
            gtk_box_append(typed(content), list)
        }
    }

    let importUVR = button("Import from UVR5") { importModels([], status, refresh) }
    let importFolder = button("Import from Folder…") { pick(folder: true, title: "Folder with Model Files") { importModels([$0], status, refresh) } }
    let scroller = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_child(op(scroller), margins(content, 18))
    gtk_widget_set_vexpand(scroller, 1)
    let bottom = margins(hbox(8, [importUVR, importFolder, status]), 12)
    let header = adw_header_bar_new()!
    let tv = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(op(tv), header)
    adw_toolbar_view_set_content(op(tv), scroller)
    adw_toolbar_view_add_bottom_bar(op(tv), bottom)
    adw_window_set_content(typed(win), tv)
    refresh()
    gtk_window_present(typed(win))
}

func importModels(_ roots: [URL], _ status: Widget, _ refresh: @escaping () -> Void) {
    gtk_label_set_text(typed(status), "Looking for model files…")
    let dir = AppPaths.models.path
    DispatchQueue.global().async {
        let r = Result { try worker().call("import_models", ["models_dir": dir, "extra_roots": roots.map(\.path)]) }
        onMain {
            gtk_label_set_text(typed(status), "")
            switch r {
            case .success(let d):
                let lines = (d["files"] as? [[String: Any]] ?? []).map { "\($0["file"] ?? ""): \($0["result"] ?? "")" }
                tell(lines.isEmpty ? "No model files found" : "Import finished",
                     lines.isEmpty ? "Neither the UVR5 folders nor the chosen folder hold any of the pinned model files." : lines.joined(separator: "\n"))
                refresh()
            case .failure(let e): tell("Import failed", "\(e)")
            }
        }
    }
}

/// The app's only network action, always confirmed first.
func confirmDownload(_ m: [String: Any], _ status: Widget, _ refresh: @escaping () -> Void) {
    let name = m["name"] as? String ?? ""
    let hosts = Set((m["urls"] as? [String] ?? []).compactMap { URL(string: $0)?.host }).sorted().joined(separator: ", ")
    let size = ByteCountFormatter.string(fromByteCount: Int64(m["download_bytes"] as? Double ?? 0), countStyle: .file)
    ask("Download \(name)?",
        "This is Stem Forge's only network action. It fetches \(size) from \(hosts) and checks every file against a pinned SHA-256 checksum.\n\nLicence: \(m["license"] ?? ""). \(m["license_note"] ?? "")",
        [("cancel", "Cancel", false), ("download", "Download", true)]) { r in
        guard r == "download", let id = m["id"] as? String else { return }
        let dir = AppPaths.models.path
        DispatchQueue.global().async {
            let res = Result { try worker().call("download_model", ["models_dir": dir, "model": id], progress: { f, _ in
                onMain { gtk_label_set_text(typed(status), "Downloading \(name)… \(Int(f * 100)) %") }
            }) }
            onMain {
                gtk_label_set_text(typed(status), "")
                if case .failure(let e) = res { tell("Download failed", "\(e)") }
                refresh()
            }
        }
    }
}

// MARK: The window

func build(_ app: UnsafeMutablePointer<AdwApplication>) {
    let window = adw_application_window_new(UnsafeMutablePointer<GtkApplication>(OpaquePointer(app)))!
    ui.window = window
    gtk_window_set_title(typed(window), "Stem Forge")
    gtk_window_set_default_size(typed(window), 820, 620)

    let header = adw_header_bar_new()!
    let song = button("Separate a Song…") { pick(folder: false, title: "Song to Separate") { start(.init(source: $0)) } }
    let stems = button("Use Suno Stems…") { pick(folder: true, title: "Suno Stems Folder") { openStems($0) } }
    let open = button("Open Project…") { pick(folder: true, title: "Stem Forge Project") { openProject($0) } }
    ui.playButton = button("Play") { ui.live == nil ? play() : stop() }
    gtk_widget_set_sensitive(ui.playButton, 0)
    let models = button("Models") { modelsWindow() }
    ui.busy = [song, stems, open, models]
    [song, stems, open].forEach { adw_header_bar_pack_start(op(header), $0) }
    adw_header_bar_pack_end(op(header), models)
    adw_header_bar_pack_end(op(header), ui.playButton)
    ui.subtitle = label("", ["dim-label"])

    // Pages: empty, running, project.
    let stack = gtk_stack_new()!
    ui.stack = stack
    let status = adw_status_page_new()!
    adw_status_page_set_icon_name(op(status), "audio-x-generic-symbolic")
    adw_status_page_set_title(op(status), "Bring In a Song")
    adw_status_page_set_description(op(status), "Separate a stereo WAV, or use a folder of Suno stems. Your files are only read; everything Stem Forge makes goes into a project folder beside them.")
    gtk_stack_add_named(typed(stack), status, "empty")

    ui.progress = gtk_progress_bar_new()!
    ui.progressLabel = label("Starting…", ["dim-label"])
    gtk_stack_add_named(typed(stack), margins(vbox(8, [ui.progress, ui.progressLabel]), 18), "running")

    ui.stemList = boxedList()
    ui.nullLabel = label("", [], wrap: true)
    ui.timeLabel = label("0:00", ["dim-label", "numeric"])
    gtk_stack_add_named(typed(stack), margins(vbox(10, [ui.stemList, hbox(12, [ui.nullLabel, ui.timeLabel])]), 18), "project")
    gtk_widget_set_hexpand(ui.nullLabel, 1)

    let view = gtk_text_view_new()!
    gtk_text_view_set_editable(typed(view), 0)
    gtk_text_view_set_wrap_mode(typed(view), GTK_WRAP_WORD)
    for side in [gtk_text_view_set_left_margin, gtk_text_view_set_right_margin, gtk_text_view_set_top_margin] {
        side(typed(view), 12)
    }
    ui.logBuffer = gtk_text_view_get_buffer(typed(view))
    let scroller = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_child(op(scroller), view)
    gtk_widget_set_vexpand(scroller, 1)
    let logFrame = margins(vbox(6, [label("Decisions", ["heading"]), scroller]), 18)
    gtk_widget_set_margin_top(logFrame, 0)

    let paned = vbox(0, [stack, logFrame])
    let tv = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(op(tv), header)
    adw_toolbar_view_set_content(op(tv), paned)
    adw_application_window_set_content(typed(window), tv)
    show("empty")
    gtk_window_present(typed(window))

    if let input = ui.autoBuild { start(input) }
    else if let p = ui.autoProject { openProject(p) }
    else if let (s, o) = ui.autoSpike { runSpike(s, o) }
}

func runSpike(_ stems: URL, _ out: URL) {
    show("running")
    let nullDevice = ProcessInfo.processInfo.environment["STEMFORGE_NULL_DEVICE"] == "1"
    DispatchQueue.global(qos: .userInitiated).async {
        let r = Result { try Spike.run(stems: stems, output: out, muted: true, backend: nullDevice ? .null : .system) { line in onMain { say(line) } } }
        onMain {
            switch r {
            case .success(let rep):
                say("live: \(rep.live.backend), \(rep.liveTiming.calls) callbacks, \(rep.liveTiming.callsOverBudget) over budget")
                say(rep.passed ? "PASS" : "FAIL")
                ui.exitCode = rep.passed ? 0 : 1
            case .failure(let e): say("Spike failed: \(e)"); ui.exitCode = 1
            }
            quitIfAuto()
        }
    }
}

let args = CommandLine.arguments
func value(_ flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}
if let i = args.firstIndex(of: "--spike"), i + 2 < args.count {
    ui.autoSpike = (URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2]))
}
if let b = value("--build") {
    ui.autoBuild = .init(source: URL(fileURLWithPath: b),
                         original: value("--original").map { URL(fileURLWithPath: $0) },
                         projectsFolder: value("--projects").map { URL(fileURLWithPath: $0) })
}
if let p = value("--project") { ui.autoProject = URL(fileURLWithPath: p) }

let app = adw_application_new("net.snepssen.StemForge", G_APPLICATION_NON_UNIQUE)!
ui.app = app
let activate: Handler2 = { a, _ in build(UnsafeMutablePointer<AdwApplication>(OpaquePointer(a!))) }
g_signal_connect_data(UnsafeMutableRawPointer(app), "activate", unsafeBitCast(activate, to: GCallback.self), nil, nil,
                      GConnectFlags(rawValue: 0))
// GTK must not see our own flags.
var gtkArgv: [UnsafeMutablePointer<CChar>?] = [strdup(args[0]), nil]
let status = gtkArgv.withUnsafeMutableBufferPointer {
    g_application_run(UnsafeMutablePointer<GApplication>(OpaquePointer(app)), 1, $0.baseAddress)
}
stop()
exit(ui.exitCode != 0 ? ui.exitCode : status)
