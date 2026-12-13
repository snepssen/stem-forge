// swift-tools-version: 6.0
import PackageDescription

// Stem Forge. One package for both platforms, as in Voice Forge's Linux build:
// the DSP core is C++ behind a C ABI (SFCore), the shared Swift layer is
// StemForgeKit, and each platform adds only its window and its audio output.
//
//   macOS: StemForgeMac (SwiftUI) + AVAudioEngine
//   Linux: StemForgeGTK (GTK4 + libadwaita) + miniaudio (CMiniaudio)
//
// See docs/DECISIONS.md for why.

// Determinism: no FMA contraction and no fast-math in the core, on either
// platform. unsafeFlags are fine here because this is a root package.
let coreFlags: [CXXSetting] = [
    .unsafeFlags(["-ffp-contract=off", "-fno-fast-math", "-fno-finite-math-only"]),
]

// Linux plays through miniaudio; macOS through AVAudioEngine, so the Mac
// build never compiles miniaudio at all.
#if os(Linux)
let kitDependencies: [Target.Dependency] = ["SFCore", "CMiniaudio"]
#else
let kitDependencies: [Target.Dependency] = ["SFCore"]
#endif

var targets: [Target] = [
    .target(
        name: "SFCore",
        path: "Sources/SFCore",
        cxxSettings: coreFlags),
    .target(
        name: "StemForgeKit",
        dependencies: kitDependencies,
        path: "Sources/StemForgeKit",
        resources: [.copy("Profiles"), .copy("Presets"), .copy("Audition"), .copy("Tone")]),
    .executableTarget(
        name: "stemforge",
        dependencies: ["StemForgeKit"],
        path: "Sources/stemforge"),
    .executableTarget(
        name: "sf-spike",
        dependencies: ["StemForgeKit"],
        path: "Sources/sf-spike"),
    .testTarget(
        name: "StemForgeKitTests",
        dependencies: ["StemForgeKit", "SFCore"],
        path: "Tests/StemForgeKitTests"),
]

var products: [Product] = [
    .executable(name: "stemforge", targets: ["stemforge"]),
    .executable(name: "sf-spike", targets: ["sf-spike"]),
]

#if os(macOS)
targets.append(.executableTarget(
    name: "StemForgeMac",
    dependencies: ["StemForgeKit"],
    path: "Sources/StemForgeMac"))
products.append(.executable(name: "StemForgeMac", targets: ["StemForgeMac"]))
#endif

#if os(Linux)
targets.append(
    .target(
        name: "CMiniaudio",
        dependencies: ["SFCore"],
        path: "Sources/CMiniaudio",
        cSettings: [.define("MA_NO_ENCODING"), .define("MA_NO_DECODING"), .define("MA_NO_GENERATION"),
                    .define("MA_NO_RESOURCE_MANAGER"), .define("MA_NO_NODE_GRAPH"), .define("MA_NO_ENGINE")],
        linkerSettings: [.linkedLibrary("dl"), .linkedLibrary("pthread"), .linkedLibrary("m")]))
targets.append(.systemLibrary(
    name: "CGtk",
    path: "Sources/CGtk",
    pkgConfig: "gtk4 libadwaita-1",
    providers: [.apt(["libgtk-4-dev", "libadwaita-1-dev"])]))
targets.append(.executableTarget(
    name: "StemForgeGTK",
    dependencies: ["CGtk", "StemForgeKit"],
    path: "Sources/StemForgeGTK"))
products.append(.executable(name: "StemForgeGTK", targets: ["StemForgeGTK"]))
#endif

let package = Package(
    name: "StemForge",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets,
    // GTK's callbacks and Core Audio's render block run on threads Swift 6's
    // actor checking cannot see; v5 mode, as in Voice Forge's Linux build.
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx17
)
