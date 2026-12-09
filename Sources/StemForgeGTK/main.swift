import CGtk
import Foundation
import StemForgeKit

// Stem Forge on Linux, Phase 0: a GTK4 + libadwaita window over StemForgeKit,
// the same shape as Voice Forge's Linux build (C API imported directly, GLib's
// main loop, work handed back with g_idle_add).
//
//   StemForgeGTK                          the window
//   StemForgeGTK --spike <stems> <out>    open, run the spike, print, quit (CI / xvfb)

typealias Widget = UnsafeMutablePointer<GtkWidget>
func op(_ w: Widget) -> OpaquePointer { OpaquePointer(w) }
func typed<T>(_ w: Widget) -> UnsafeMutablePointer<T> { UnsafeMutablePointer<T>(OpaquePointer(w)) }
typealias Handler = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void

func connect(_ w: Widget, _ signal: String, _ handler: Handler) {
    g_signal_connect_data(UnsafeMutableRawPointer(w), signal, unsafeBitCast(handler, to: GCallback.self), nil, nil,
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

final class Bench {
    var app: UnsafeMutablePointer<AdwApplication>!
    var logBuffer: UnsafeMutablePointer<GtkTextBuffer>!
    var buttons: [Widget] = []
    var stems: URL?
    var mixer: Mixer?
    var live: LiveOutput?
    var autoSpike: (URL, URL)?
    var exitCode: Int32 = 0

    func say(_ line: String) {
        print(line)
        var end = GtkTextIter()
        gtk_text_buffer_get_end_iter(logBuffer, &end)
        gtk_text_buffer_insert(logBuffer, &end, line + "\n", -1)
    }
    func setBusy(_ busy: Bool) { buttons.forEach { gtk_widget_set_sensitive($0, busy ? 0 : 1) } }
}
nonisolated(unsafe) let bench = Bench()

func work() -> URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("StemForgeSpike") }

func makeStems() {
    let folder = work().appendingPathComponent("stems")
    do { try TestStems.write(to: folder); bench.stems = folder; bench.say("Six test stems written to \(folder.path)") }
    catch { bench.say("Could not write test stems: \(error)") }
}

func play() {
    if bench.stems == nil { makeStems() }
    guard let folder = bench.stems else { return }
    do {
        let m = try TestStems.loadMixer(from: folder)
        let out = LiveOutput(mixer: m, bufferFrames: 256, muted: false)
        try out.start()
        bench.mixer = m; bench.live = out
        bench.say("Playing on \(out.info.backend), period \(out.info.deviceBufferFrames) frames")
    } catch { bench.say("Could not play: \(error)") }
}

func stop() {
    bench.live?.stop(); bench.live = nil
    if let m = bench.mixer {
        let s = m.stats
        bench.say(String(format: "Stopped. %llu callbacks, max render %.3f ms, %llu over budget", s.calls, Double(s.max_call_ns) / 1e6, s.over_budget))
    }
    bench.mixer = nil
}

func runSpike(_ stems: URL?, _ out: URL?, quitAfter: Bool) {
    stop()
    if stems == nil && bench.stems == nil { makeStems() }
    guard let folder = stems ?? bench.stems else { return }
    let output = out ?? work().appendingPathComponent("out")
    bench.setBusy(true)
    bench.say("Running the Phase 0 spike (live at 256 frames, speakers muted)…")
    let nullDevice = ProcessInfo.processInfo.environment["STEMFORGE_NULL_DEVICE"] == "1"
    DispatchQueue.global(qos: .userInitiated).async {
        let result: Result<SpikeReport, Error> = Result {
            try Spike.run(stems: folder, output: output, muted: true, backend: nullDevice ? .null : .system) { line in
                onMain { bench.say(line) }
            }
        }
        onMain {
            bench.setBusy(false)
            switch result {
            case .success(let r):
                bench.say("live: \(r.live.backend), \(r.liveTiming.calls) callbacks, \(r.liveTiming.callsOverBudget) over budget")
                bench.say("offline SHA-256 \(r.offlineSHA256)")
                bench.say(r.passed ? "PASS" : "FAIL")
                bench.exitCode = r.passed ? 0 : 1
            case .failure(let e):
                bench.say("Spike failed: \(e)")
                bench.exitCode = 1
            }
            if quitAfter { g_application_quit(UnsafeMutablePointer<GApplication>(OpaquePointer(bench.app))) }
        }
    }
}

func button(_ label: String, _ handler: Handler) -> Widget {
    let b = gtk_button_new_with_label(label)!
    connect(b, "clicked", handler)
    bench.buttons.append(b)
    return b
}

func build(_ app: UnsafeMutablePointer<AdwApplication>) {
    let window = adw_application_window_new(UnsafeMutablePointer<GtkApplication>(OpaquePointer(app)))!
    gtk_window_set_title(typed(window), "Stem Forge")
    gtk_window_set_default_size(typed(window), 760, 480)

    let header = adw_header_bar_new()!
    adw_header_bar_pack_start(op(header), button("Test Stems") { _, _ in makeStems() })
    adw_header_bar_pack_start(op(header), button("Play") { _, _ in play() })
    adw_header_bar_pack_start(op(header), button("Stop") { _, _ in stop() })
    let spike = button("Run Spike") { _, _ in runSpike(nil, nil, quitAfter: false) }
    gtk_widget_add_css_class(spike, "suggested-action")
    adw_header_bar_pack_end(op(header), spike)

    let view = gtk_text_view_new()!
    gtk_text_view_set_editable(typed(view), 0)
    gtk_text_view_set_monospace(typed(view), 1)
    for side in [gtk_text_view_set_left_margin, gtk_text_view_set_right_margin, gtk_text_view_set_top_margin] {
        side(typed(view), 14)
    }
    bench.logBuffer = gtk_text_view_get_buffer(typed(view))
    let scroller = gtk_scrolled_window_new()!
    gtk_scrolled_window_set_child(op(scroller), view)

    let toolbar = adw_toolbar_view_new()!
    adw_toolbar_view_add_top_bar(op(toolbar), header)
    adw_toolbar_view_set_content(op(toolbar), scroller)
    adw_application_window_set_content(typed(window), toolbar)
    gtk_window_present(typed(window))

    if let (stems, out) = bench.autoSpike { runSpike(stems, out, quitAfter: true) }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--spike"), i + 2 < args.count {
    bench.autoSpike = (URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2]))
}
let app = adw_application_new("net.snepssen.StemForge", GApplicationFlags(rawValue: 0))!
bench.app = app
g_signal_connect_data(UnsafeMutableRawPointer(app), "activate",
                      unsafeBitCast({ (a: UnsafeMutableRawPointer?, _: UnsafeMutableRawPointer?) in
                          build(UnsafeMutablePointer<AdwApplication>(OpaquePointer(a!)))
                      } as Handler, to: GCallback.self), nil, nil, GConnectFlags(rawValue: 0))
// GTK must not see our own flags.
var gtkArgv: [UnsafeMutablePointer<CChar>?] = [strdup(args[0]), nil]
let status = gtkArgv.withUnsafeMutableBufferPointer {
    g_application_run(UnsafeMutablePointer<GApplication>(OpaquePointer(app)), 1, $0.baseAddress)
}
exit(bench.exitCode != 0 ? bench.exitCode : status)
