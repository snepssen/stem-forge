import CGtk
import Foundation

// Thin helpers over GTK4 + libadwaita's C API (GTK 4.14 / libadwaita 1.5,
// Ubuntu 24.04 and newer). No binding layer: these are the few shapes the
// window needs, written once.

typealias Widget = UnsafeMutablePointer<GtkWidget>
typealias Cairo = OpaquePointer
func op(_ w: Widget) -> OpaquePointer { OpaquePointer(w) }
func typed<T>(_ w: Widget) -> UnsafeMutablePointer<T> { UnsafeMutablePointer<T>(OpaquePointer(w)) }
/// GTK's final classes (GtkLabel, GtkStack, GtkListBox…) come into Swift as
/// opaque pointers; this overload covers them.
func typed(_ w: Widget) -> OpaquePointer { OpaquePointer(w) }
func gwidget<T>(_ p: UnsafeMutablePointer<T>) -> Widget { Widget(OpaquePointer(p)) }
func gwidget(_ p: OpaquePointer) -> Widget { Widget(p) }

// MARK: Closures for C callbacks

// A closure lives as long as the signal connection that uses it: GLib calls
// `release` when the widget (or the connection) goes away.
nonisolated(unsafe) private var closures: [Int: Any] = [:]
nonisolated(unsafe) private var nextClosure = 0
func keep(_ c: Any) -> UnsafeMutableRawPointer {
    nextClosure += 1
    closures[nextClosure] = c
    return UnsafeMutableRawPointer(bitPattern: nextClosure)!
}
func closure<T>(_ data: UnsafeMutableRawPointer?) -> T? { closures[Int(bitPattern: data)] as? T }
let release: GClosureNotify = { data, _ in closures.removeValue(forKey: Int(bitPattern: data)) }

typealias Handler2 = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
typealias Handler3 = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void

func connect(_ instance: UnsafeMutableRawPointer, _ signal: String, _ handler: GCallback, _ body: Any) {
    g_signal_connect_data(instance, signal, handler, keep(body), release, GConnectFlags(rawValue: 0))
}

/// Signals of the shape (instance, user_data): clicked, toggled, value-changed.
func on(_ w: UnsafeMutableRawPointer, _ signal: String, _ body: @escaping () -> Void) {
    let h: Handler2 = { _, data in (closure(data) as (() -> Void)?)?() }
    connect(w, signal, unsafeBitCast(h, to: GCallback.self), body)
}
func on(_ w: Widget, _ signal: String, _ body: @escaping () -> Void) { on(UnsafeMutableRawPointer(w), signal, body) }

/// notify::<property>
func onNotify(_ w: Widget, _ property: String, _ body: @escaping () -> Void) {
    let h: Handler3 = { _, _, data in (closure(data) as (() -> Void)?)?() }
    connect(UnsafeMutableRawPointer(w), "notify::\(property)", unsafeBitCast(h, to: GCallback.self), body)
}

private let pendingLock = NSLock()
nonisolated(unsafe) private var pending: [() -> Void] = []
/// Runs `work` on GTK's main loop (from any thread).
func onMain(_ work: @escaping () -> Void) {
    pendingLock.lock(); pending.append(work); pendingLock.unlock()
    g_idle_add({ _ in
        pendingLock.lock(); let due = pending; pending = []; pendingLock.unlock()
        due.forEach { $0() }
        return 0
    }, nil)
}

/// Work off the main loop, then its result back on it.
func background<T>(_ work: @escaping () throws -> T, then done: @escaping (Result<T, Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let r = Result { try work() }
        onMain { done(r) }
    }
}

/// A repeating timer on the main loop; return false to stop it.
@discardableResult
func every(_ ms: UInt32, _ body: @escaping () -> Bool) -> guint {
    g_timeout_add_full(G_PRIORITY_DEFAULT, ms, { data in
        (closure(data) as (() -> Bool)?)?() == true ? 1 : 0
    }, keep(body), { data in closures.removeValue(forKey: Int(bitPattern: data)) })
}

/// Once, after `ms` milliseconds.
@discardableResult
func after(_ ms: UInt32, _ body: @escaping () -> Void) -> guint { every(ms) { body(); return false } }

// MARK: Widgets

func label(_ text: String, _ classes: [String] = [], wrap: Bool = false, select: Bool = false) -> Widget {
    let l = gtk_label_new(text)!
    gtk_label_set_xalign(typed(l), 0)
    if wrap { gtk_label_set_wrap(typed(l), 1); gtk_label_set_wrap_mode(typed(l), PANGO_WRAP_WORD_CHAR) }
    if select { gtk_label_set_selectable(typed(l), 1) }
    classes.forEach { gtk_widget_add_css_class(l, $0) }
    return l
}

func setText(_ l: Widget, _ text: String) { gtk_label_set_text(typed(l), text) }

func button(_ text: String, _ classes: [String] = [], _ body: @escaping () -> Void) -> Widget {
    let b = gtk_button_new_with_label(text)!
    classes.forEach { gtk_widget_add_css_class(b, $0) }
    on(b, "clicked", body)
    return b
}

func iconButton(_ icon: String, _ tooltip: String, _ body: @escaping () -> Void) -> Widget {
    let b = gtk_button_new_from_icon_name(icon)!
    gtk_widget_set_tooltip_text(b, tooltip)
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

func append(_ box: Widget, _ children: Widget...) { children.forEach { gtk_box_append(typed(box), $0) } }

/// Removes every child of a box.
func clear(_ box: Widget) {
    while let c = gtk_widget_get_first_child(box) { gtk_box_remove(typed(box), c) }
}

func spacer() -> Widget {
    let s = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
    gtk_widget_set_hexpand(s, 1)
    return s
}

@discardableResult
func margins(_ w: Widget, _ m: Int32) -> Widget {
    gtk_widget_set_margin_start(w, m); gtk_widget_set_margin_end(w, m)
    gtk_widget_set_margin_top(w, m); gtk_widget_set_margin_bottom(w, m)
    return w
}

@discardableResult
func css(_ w: Widget, _ classes: String...) -> Widget {
    classes.forEach { gtk_widget_add_css_class(w, $0) }
    return w
}

func expand(_ w: Widget, h: Bool = false, v: Bool = false) -> Widget {
    if h { gtk_widget_set_hexpand(w, 1) }
    if v { gtk_widget_set_vexpand(w, 1) }
    return w
}

func sensitive(_ w: Widget, _ on: Bool) { gtk_widget_set_sensitive(w, on ? 1 : 0) }
func visible(_ w: Widget, _ on: Bool) { gtk_widget_set_visible(w, on ? 1 : 0) }
func tooltip(_ w: Widget, _ text: String) { gtk_widget_set_tooltip_text(w, text) }

func scrolled(_ child: Widget, horizontal: Bool = false) -> Widget {
    let s = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_policy(typed(s), horizontal ? GTK_POLICY_AUTOMATIC : GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC)
    gtk_scrolled_window_set_child(typed(s), child)
    gtk_widget_set_vexpand(s, 1)
    return s
}

/// Content of at most `width` pixels, centred (AdwClamp).
func clamp(_ child: Widget, _ width: Int32) -> Widget {
    let c = adw_clamp_new()!
    adw_clamp_set_maximum_size(typed(c), width)
    adw_clamp_set_tightening_threshold(typed(c), width)
    adw_clamp_set_child(typed(c), child)
    return c
}

/// A framed group with a heading, as the Mac's GroupBox.
func group(_ title: String?, _ content: Widget) -> Widget {
    let frame = css(vbox(8, [content]), "card")
    margins(content, 12)
    guard let title else { return frame }
    return vbox(6, [label(title, ["heading"]), frame])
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

func progressBar() -> Widget { gtk_progress_bar_new()! }
func setFraction(_ p: Widget, _ f: Double) { gtk_progress_bar_set_fraction(typed(p), f) }

/// A drop-down of strings; `body` gets the chosen index.
func dropDown(_ items: [String], selected: Int, _ body: @escaping (Int) -> Void) -> Widget {
    var cs = items.map { strdup($0) } + [nil]
    let d = cs.withUnsafeMutableBufferPointer { buf in
        buf.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buf.count) {
            gtk_drop_down_new_from_strings($0)!
        }
    }
    cs.forEach { free($0) }
    gtk_drop_down_set_selected(typed(d), guint(max(0, selected)))
    onNotify(d, "selected") { body(Int(gtk_drop_down_get_selected(typed(d)))) }
    return d
}

func check(_ text: String, _ active: Bool, _ body: @escaping (Bool) -> Void) -> Widget {
    let c = gtk_check_button_new_with_label(text)!
    gtk_check_button_set_active(typed(c), active ? 1 : 0)
    on(c, "toggled") { body(gtk_check_button_get_active(typed(c)) != 0) }
    return c
}

/// Linked toggle buttons, one active: the Mac's segmented control.
final class Segmented {
    let widget: Widget
    private(set) var buttons: [Widget] = []
    private var quiet = false

    init(_ titles: [String], selected: Int, _ body: @escaping (Int) -> Void) {
        widget = css(hbox(0, []), "linked")
        for (i, t) in titles.enumerated() {
            let b = gtk_toggle_button_new_with_label(t)!
            if let first = buttons.first { gtk_toggle_button_set_group(typed(b), typed(first)) }
            gtk_toggle_button_set_active(typed(b), i == selected ? 1 : 0)
            on(b, "toggled") {
                guard !self.quiet, gtk_toggle_button_get_active(typed(b)) != 0 else { return }
                body(i)
            }
            buttons.append(b)
            gtk_box_append(typed(widget), b)
        }
    }

    /// Shows `index` as chosen without calling back.
    func select(_ index: Int) {
        quiet = true
        if index < buttons.count { gtk_toggle_button_set_active(typed(buttons[index]), 1) }
        quiet = false
    }
}

/// A horizontal slider. `body` runs on every change made by the user.
final class Slider {
    let widget: Widget
    private var quiet = false

    init(min: Double, max: Double, step: Double, value: Double, width: Int32 = 160, _ body: @escaping (Double) -> Void) {
        widget = gtk_scale_new_with_range(GTK_ORIENTATION_HORIZONTAL, min, max, step)!
        gtk_scale_set_draw_value(typed(widget), 0)
        gtk_range_set_value(typed(widget), value)
        gtk_widget_set_size_request(widget, width, -1)
        on(widget, "value-changed") {
            if !self.quiet { body(gtk_range_get_value(typed(self.widget))) }
        }
    }

    var value: Double {
        get { gtk_range_get_value(typed(widget)) }
        set { quiet = true; gtk_range_set_value(typed(widget), newValue); quiet = false }
    }

    func mark(_ v: Double) { gtk_scale_add_mark(typed(widget), v, GTK_POS_BOTTOM, nil) }
}

/// A drawing area redrawn with `draw(cairo, width, height)`.
final class Canvas {
    let widget: Widget
    var draw: (Cairo, Double, Double) -> Void

    init(height: Int32, width: Int32 = -1, draw: @escaping (Cairo, Double, Double) -> Void) {
        self.draw = draw
        widget = gtk_drawing_area_new()!
        gtk_widget_set_size_request(widget, width, height)
        gtk_widget_set_hexpand(widget, width < 0 ? 1 : 0)
        let fn: GtkDrawingAreaDrawFunc = { _, cr, w, h, data in
            guard let cr, let me = closure(data) as Canvas? else { return }
            me.draw(cr, Double(w), Double(h))
        }
        // The canvas keeps itself alive as long as its widget.
        gtk_drawing_area_set_draw_func(typed(widget), fn, keep(self), { data in closures.removeValue(forKey: Int(bitPattern: data)) })
    }

    func redraw() { gtk_widget_queue_draw(widget) }

    /// A click (or the start of a drag) at x, y in the widget.
    func onPress(_ body: @escaping (Double, Double) -> Void) {
        let g = gtk_gesture_click_new()!
        typealias Pressed = @convention(c) (UnsafeMutableRawPointer?, Int32, Double, Double, UnsafeMutableRawPointer?) -> Void
        let h: Pressed = { _, _, x, y, data in (closure(data) as ((Double, Double) -> Void)?)?(x, y) }
        connect(UnsafeMutableRawPointer(g), "pressed", unsafeBitCast(h, to: GCallback.self), body)
        gtk_widget_add_controller(widget, g)
    }

    /// A drag: begin(x, y), then update(x, y) with absolute positions, then end.
    func onDrag(begin: @escaping (Double, Double) -> Void, update: @escaping (Double, Double) -> Void, end: @escaping () -> Void = {}) {
        let g = gtk_gesture_drag_new()!
        typealias Pos = @convention(c) (UnsafeMutableRawPointer?, Double, Double, UnsafeMutableRawPointer?) -> Void
        var start = (0.0, 0.0)
        let b: Pos = { _, x, y, data in (closure(data) as ((Double, Double) -> Void)?)?(x, y) }
        let u: Pos = { _, dx, dy, data in (closure(data) as ((Double, Double) -> Void)?)?(dx, dy) }
        connect(UnsafeMutableRawPointer(g), "drag-begin", unsafeBitCast(b, to: GCallback.self), { (x: Double, y: Double) in start = (x, y); begin(x, y) })
        connect(UnsafeMutableRawPointer(g), "drag-update", unsafeBitCast(u, to: GCallback.self), { (dx: Double, dy: Double) in update(start.0 + dx, start.1 + dy) })
        connect(UnsafeMutableRawPointer(g), "drag-end", unsafeBitCast(u, to: GCallback.self), { (_: Double, _: Double) in end() })
        gtk_widget_add_controller(widget, g)
    }
}

// MARK: Menus and popovers

/// A popover of plain buttons (and separators, as nil), opened by a button.
func menuButton(_ title: String?, icon: String? = nil, _ items: [(String, () -> Void)?]) -> Widget {
    let mb = gtk_menu_button_new()!
    if let title { gtk_menu_button_set_label(typed(mb), title) }
    if let icon { gtk_menu_button_set_icon_name(typed(mb), icon) }
    gtk_menu_button_set_popover(typed(mb), menuPopover(items) { gtk_menu_button_popdown(typed(mb)) })
    return mb
}

func menuPopover(_ items: [(String, () -> Void)?], close: @escaping () -> Void) -> Widget {
    let box = vbox(0, [])
    for item in items {
        guard let (title, action) = item else {
            gtk_box_append(typed(box), gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)); continue
        }
        let b = button(title, ["flat"]) { close(); action() }
        if let l = gtk_button_get_child(typed(b)) { gtk_label_set_xalign(typed(l), 0) }
        gtk_box_append(typed(box), b)
    }
    let p = gtk_popover_new()!
    gtk_popover_set_child(typed(p), box)
    return p
}

// MARK: Dialogs

/// An alert with responses; `body` gets the chosen response id. The first
/// response is the one Escape picks.
func ask(_ heading: String, _ text: String, _ responses: [(id: String, title: String, style: AdwResponseAppearance)],
         parent: Widget? = nil, _ body: @escaping (String) -> Void) {
    let d = gwidget(adw_alert_dialog_new(heading, text)!)
    for r in responses {
        adw_alert_dialog_add_response(typed(d), r.id, r.title)
        adw_alert_dialog_set_response_appearance(typed(d), r.id, r.style)
        if r.style == ADW_RESPONSE_SUGGESTED { adw_alert_dialog_set_default_response(typed(d), r.id) }
    }
    adw_alert_dialog_set_close_response(typed(d), responses.first?.id ?? "close")
    let h: Handler3 = { _, response, data in
        let id = response.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
        (closure(data) as ((String) -> Void)?)?(id)
    }
    connect(UnsafeMutableRawPointer(d), "response", unsafeBitCast(h, to: GCallback.self), body)
    adw_dialog_present(typed(d), parent ?? ui.window)
}

func tell(_ heading: String, _ text: String, parent: Widget? = nil) {
    ask(heading, text, [("close", "Close", ADW_RESPONSE_DEFAULT)], parent: parent) { _ in }
}

/// A question with Cancel and one action.
func confirm(_ heading: String, _ text: String, _ action: String, destructive: Bool = false, parent: Widget? = nil,
             _ body: @escaping () -> Void) {
    ask(heading, text, [("cancel", "Cancel", ADW_RESPONSE_DEFAULT),
                        ("ok", action, destructive ? ADW_RESPONSE_DESTRUCTIVE : ADW_RESPONSE_SUGGESTED)], parent: parent) {
        if $0 == "ok" { body() }
    }
}

enum PickKind { case wav, folder, folders, json, any, save(String) }

/// GtkFileDialog: open a WAV, a project or export file, one or more folders,
/// or a place to save.
func pick(_ kind: PickKind, title: String, accept: String? = nil, initial: URL? = nil, parent: Widget? = nil,
          _ body: @escaping ([URL]) -> Void) {
    let d = gtk_file_dialog_new()!
    gtk_file_dialog_set_title(d, title)
    if let accept { gtk_file_dialog_set_accept_label(d, accept) }
    if let initial {
        let f = g_file_new_for_path(initial.path)
        gtk_file_dialog_set_initial_folder(d, f)
        g_object_unref(UnsafeMutableRawPointer(f))
    }
    func filter(_ name: String, _ suffixes: [String]) {
        let f = gtk_file_filter_new()!
        gtk_file_filter_set_name(f, name)
        suffixes.forEach { gtk_file_filter_add_suffix(f, $0) }
        gtk_file_dialog_set_default_filter(d, f)
    }
    switch kind {
    case .wav: filter("WAV audio", ["wav", "WAV"])
    case .json: filter("Stem Forge projects and exports", ["json"])
    case .save(let name): gtk_file_dialog_set_initial_name(d, name)
    default: break
    }
    let window: OpaquePointer? = (parent ?? ui.window).map { OpaquePointer($0) }
    let w = UnsafeMutablePointer<GtkWindow>(window)

    func urls(_ file: OpaquePointer?) -> [URL] {
        guard let file, let path = g_file_get_path(file) else { return [] }
        defer { g_free(path); g_object_unref(UnsafeMutableRawPointer(file)) }
        return [URL(fileURLWithPath: String(cString: path))]
    }
    typealias Done = ([URL]) -> Void
    switch kind {
    case .folder:
        gtk_file_dialog_select_folder(d, w, nil, { src, res, data in
            let u = urls(gtk_file_dialog_select_folder_finish(OpaquePointer(src), res, nil))
            if !u.isEmpty { (closure(data) as Done?)?(u) }
        }, keep(body as Done))
    case .folders:
        gtk_file_dialog_select_multiple_folders(d, w, nil, { src, res, data in
            guard let list = gtk_file_dialog_select_multiple_folders_finish(OpaquePointer(src), res, nil) else { return }
            var u: [URL] = []
            for i in 0..<g_list_model_get_n_items(list) {
                u += urls(OpaquePointer(g_list_model_get_item(list, i)))
            }
            g_object_unref(UnsafeMutableRawPointer(list))
            if !u.isEmpty { (closure(data) as Done?)?(u) }
        }, keep(body as Done))
    case .save:
        gtk_file_dialog_save(d, w, nil, { src, res, data in
            let u = urls(gtk_file_dialog_save_finish(OpaquePointer(src), res, nil))
            if !u.isEmpty { (closure(data) as Done?)?(u) }
        }, keep(body as Done))
    default:
        gtk_file_dialog_open(d, w, nil, { src, res, data in
            let u = urls(gtk_file_dialog_open_finish(OpaquePointer(src), res, nil))
            if !u.isEmpty { (closure(data) as Done?)?(u) }
        }, keep(body as Done))
    }
}

/// Opens a folder in the desktop's file manager.
func reveal(_ url: URL) {
    let launcher = gtk_file_launcher_new(g_file_new_for_path(url.path))!
    gtk_file_launcher_launch(launcher, UnsafeMutablePointer<GtkWindow>(ui.window.map { OpaquePointer($0) }), nil, nil, nil)
}

// MARK: Keyboard shortcuts

/// A window-wide shortcut such as "<Control>e" or "space".
func shortcut(_ window: Widget, _ trigger: String, _ body: @escaping () -> Void) {
    let controller = gtk_shortcut_controller_new()!
    gtk_shortcut_controller_set_scope(controller, GTK_SHORTCUT_SCOPE_GLOBAL)
    let cb: GtkShortcutFunc = { _, _, data in
        (closure(data) as (() -> Void)?)?()
        return 1
    }
    let action = gtk_callback_action_new(cb, keep(body), { data in closures.removeValue(forKey: Int(bitPattern: data)) })
    let s = gtk_shortcut_new(gtk_shortcut_trigger_parse_string(trigger), action)
    gtk_shortcut_controller_add_shortcut(controller, s)
    gtk_widget_add_controller(window, controller)
}

// MARK: Style

/// The app's own CSS: the component cards' colours, the update gold, the
/// decision log's group colours.
func loadCSS() {
    let provider = gtk_css_provider_new()!
    gtk_css_provider_load_from_string(provider, """
    .sf-card { border-radius: 10px; padding: 10px; border: 1.5px solid transparent; }
    .sf-card.vocals { background: alpha(@blue_3, 0.12); } .sf-card.vocals:checked { background: alpha(@blue_3, 0.25); border-color: @blue_3; }
    .sf-card.instrumentals { background: alpha(@orange_3, 0.12); } .sf-card.instrumentals:checked { background: alpha(@orange_3, 0.25); border-color: @orange_3; }
    .sf-card.tools { background: alpha(@purple_3, 0.12); } .sf-card.tools:checked { background: alpha(@purple_3, 0.25); border-color: @purple_3; }
    .sf-card.runtime { background: alpha(@green_3, 0.12); } .sf-card.runtime:checked { background: alpha(@green_3, 0.25); border-color: @green_3; }
    .sf-card.update { border-color: #dba621; }
    .sf-gold { color: #dba621; }
    button.sf-gold-button { background: #dba621; color: black; }
    .sf-badge { border-radius: 99px; padding: 0 6px; font-size: smaller; font-weight: 600; }
    .sf-badge.permissive { color: @green_4; background: alpha(@green_3, 0.15); }
    .sf-badge.permissive-caveat { color: #1d9a9a; background: alpha(#1d9a9a, 0.15); }
    .sf-badge.no-licence { color: @orange_4; background: alpha(@orange_3, 0.15); }
    .sf-badge.copyleft { color: @purple_3; background: alpha(@purple_3, 0.15); }
    .sf-badge.non-commercial { color: @red_3; background: alpha(@red_3, 0.15); }
    .sf-model.update { border: 1.5px solid #dba621; }
    .sf-dot { border-radius: 99px; min-width: 8px; min-height: 8px; }
    .sf-big { font-size: 1.6em; font-weight: 600; }
    .sf-strip { padding: 2px 4px; border-radius: 6px; }
    .sf-strip.selected { background: alpha(@accent_bg_color, 0.18); }
    .sf-why-line { padding: 3px 6px; border-radius: 6px; }
    .sf-why-line:hover { background: alpha(currentColor, 0.06); }
    button.sf-why-line label { font-weight: normal; }
    .card.sf-flash { box-shadow: 0 0 0 3px @accent_bg_color; transition: box-shadow 150ms ease-in; }
    .card { transition: box-shadow 600ms ease-out; }
    button.sf-ms { min-width: 22px; min-height: 22px; padding: 0 4px; font-weight: 600; font-size: smaller; }
    button.sf-ms:checked { background: alpha(@accent_bg_color, 0.8); color: white; }
    """)
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), OpaquePointer(provider),
                                               guint(GTK_STYLE_PROVIDER_PRIORITY_APPLICATION))
}

/// Dark or light, as libadwaita draws the window now.
var isDark: Bool { adw_style_manager_get_dark(adw_style_manager_get_default()) != 0 }

// MARK: Cairo

struct RGB { var r, g, b: Double; var a = 1.0 }

extension RGB {
    static let blue = RGB(r: 0.21, g: 0.52, b: 0.89)
    static let orange = RGB(r: 0.96, g: 0.55, b: 0.18)
    static let green = RGB(r: 0.20, g: 0.73, b: 0.36)
    static let purple = RGB(r: 0.57, g: 0.34, b: 0.85)
    static let red = RGB(r: 0.88, g: 0.24, b: 0.32)
    static let yellow = RGB(r: 0.95, g: 0.80, b: 0.20)
    static let teal = RGB(r: 0.15, g: 0.68, b: 0.72)
    static let pink = RGB(r: 0.85, g: 0.33, b: 0.65)
    static let gray = RGB(r: 0.55, g: 0.55, b: 0.58)
    static var fg: RGB { isDark ? RGB(r: 1, g: 1, b: 1) : RGB(r: 0, g: 0, b: 0) }
    func alpha(_ a: Double) -> RGB { var c = self; c.a = a; return c }
}

func set(_ cr: Cairo, _ c: RGB) { cairo_set_source_rgba(cr, c.r, c.g, c.b, c.a) }

func fillRect(_ cr: Cairo, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: RGB) {
    set(cr, c); cairo_rectangle(cr, x, y, w, h); cairo_fill(cr)
}

func roundRect(_ cr: Cairo, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ c: RGB) {
    set(cr, c)
    let r = min(r, h / 2, w / 2)
    cairo_new_sub_path(cr)
    cairo_arc(cr, x + w - r, y + r, r, -.pi / 2, 0)
    cairo_arc(cr, x + w - r, y + h - r, r, 0, .pi / 2)
    cairo_arc(cr, x + r, y + h - r, r, .pi / 2, .pi)
    cairo_arc(cr, x + r, y + r, r, .pi, 3 * .pi / 2)
    cairo_close_path(cr)
    cairo_fill(cr)
}

func line(_ cr: Cairo, _ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double, _ c: RGB, width: Double = 1, dash: Double = 0) {
    set(cr, c)
    cairo_set_line_width(cr, width)
    if dash > 0 { var d = [dash, dash]; cairo_set_dash(cr, &d, 2, 0) } else { cairo_set_dash(cr, nil, 0, 0) }
    cairo_move_to(cr, x0, y0); cairo_line_to(cr, x1, y1); cairo_stroke(cr)
    cairo_set_dash(cr, nil, 0, 0)
}

/// A polyline through `points`.
func path(_ cr: Cairo, _ points: [(Double, Double)], _ c: RGB, width: Double = 1.5, fillTo: Double? = nil, fill: RGB? = nil) {
    guard let first = points.first else { return }
    if let base = fillTo, let fill {
        set(cr, fill)
        cairo_move_to(cr, first.0, base)
        points.forEach { cairo_line_to(cr, $0.0, $0.1) }
        cairo_line_to(cr, points.last!.0, base)
        cairo_close_path(cr)
        cairo_fill(cr)
    }
    set(cr, c)
    cairo_set_line_width(cr, width)
    cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND)
    cairo_move_to(cr, first.0, first.1)
    points.dropFirst().forEach { cairo_line_to(cr, $0.0, $0.1) }
    cairo_stroke(cr)
}

enum Align { case left, center, right }

/// Text with Pango, in the desktop's UI font. Returns the text's width.
@discardableResult
func text(_ cr: Cairo, _ s: String, _ x: Double, _ y: Double, _ c: RGB, size: Double = 9, bold: Bool = false,
          align: Align = .left, middle: Bool = false) -> Double {
    let layout = pango_cairo_create_layout(cr)!
    defer { g_object_unref(UnsafeMutableRawPointer(layout)) }
    let font = pango_font_description_from_string("Sans \(bold ? "Bold " : "")\(size)")
    pango_layout_set_font_description(layout, font)
    pango_font_description_free(font)
    pango_layout_set_text(layout, s, -1)
    var w: Int32 = 0, h: Int32 = 0
    pango_layout_get_pixel_size(layout, &w, &h)
    let dx = align == .left ? 0 : align == .center ? -Double(w) / 2 : -Double(w)
    set(cr, c)
    cairo_move_to(cr, x + dx, y - (middle ? Double(h) / 2 : 0))
    pango_cairo_show_layout(cr, layout)
    return Double(w)
}

// MARK: Development snapshots

/// The scrollable content of each page, for development snapshots.
nonisolated(unsafe) var snapshotTargets: [String: Widget] = [:]

/// With STEMFORGE_SNAPSHOT=<dir>, saves `widget` as <dir>/<name>.png at its
/// full allocated size (a scrolled page's whole content), on the window's
/// background. A development aid for checking the window without a display.
func saveSnapshot(_ widget: Widget, _ name: String) {
    guard let dir = ProcessInfo.processInfo.environment["STEMFORGE_SNAPSHOT"], let native = gtk_widget_get_native(widget) else { return }
    let w = Double(gtk_widget_get_width(widget)), h = Double(gtk_widget_get_height(widget))
    guard w > 0, h > 0 else { return }
    let snap = gtk_snapshot_new()!
    var bg = isDark ? GdkRGBA(red: 0.14, green: 0.14, blue: 0.14, alpha: 1) : GdkRGBA(red: 0.98, green: 0.98, blue: 0.98, alpha: 1)
    var rect = graphene_rect_t(origin: graphene_point_t(x: 0, y: 0), size: graphene_size_t(width: Float(w), height: Float(h)))
    gtk_snapshot_append_color(snap, &bg, &rect)
    let paintable = gtk_widget_paintable_new(widget)!
    gdk_paintable_snapshot(paintable, snap, w, h)
    guard let node = gtk_snapshot_free_to_node(snap) else { return }
    let texture = gsk_renderer_render_texture(gtk_native_get_renderer(native), node, nil)
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    gdk_texture_save_to_png(texture, "\(dir)/\(name).png")
    g_object_unref(UnsafeMutableRawPointer(texture))
    gsk_render_node_unref(node)
    g_object_unref(UnsafeMutableRawPointer(paintable))
}
