import CGtk
import Foundation
import StemForgeKit

// Stem Forge on Linux: GTK4 + libadwaita over StemForgeKit, the same shape as
// Voice Forge's Linux build (C API imported directly, GLib's main loop, work
// handed back with g_idle_add). The window does what the Mac app does.
//
//   StemForgeGTK                                   the window
//   StemForgeGTK --project <folder | export.stemforge.json> [--tab stems|analysis|mix]
//   StemForgeGTK --build <song.wav | stems> [--original mix.wav] [--projects DIR]
//                                                  build a project in the window, print, quit (CI / xvfb)
//   StemForgeGTK --spike <stems> <out>             the Phase 0 spike, print, quit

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
ui.autoTab = value("--tab")

let app = adw_application_new("net.snepssen.StemForge", G_APPLICATION_NON_UNIQUE)!
ui.app = app
let activate: Handler2 = { a, _ in
    // The icon ships in the tarball (share/icons beside bin/), so the window
    // finds it wherever the folder is and whether or not the menu entry exists.
    if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath(), let display = gdk_display_get_default() {
        let icons = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("share/icons").path
        gtk_icon_theme_add_search_path(gtk_icon_theme_get_for_display(display), icons)
    }
    gtk_window_set_default_icon_name("net.snepssen.StemForge")
    buildWindow(UnsafeMutablePointer<AdwApplication>(OpaquePointer(a!)))
}
g_signal_connect_data(UnsafeMutableRawPointer(app), "activate", unsafeBitCast(activate, to: GCallback.self), nil, nil,
                      GConnectFlags(rawValue: 0))
// GTK must not see our own flags.
var gtkArgv: [UnsafeMutablePointer<CChar>?] = [strdup(args[0]), nil]
let status = gtkArgv.withUnsafeMutableBufferPointer {
    g_application_run(UnsafeMutablePointer<GApplication>(OpaquePointer(app)), 1, $0.baseAddress)
}
model.stop()
exit(ui.exitCode != 0 ? ui.exitCode : status)
