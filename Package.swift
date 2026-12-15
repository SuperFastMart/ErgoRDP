// swift-tools-version: 5.9
import Foundation
import PackageDescription

// FreeRDP comes from one of two places:
//  - ./vendor/prefix, static libraries made by scripts/build-deps.sh. The app then carries its own
//    engine and runs on a Mac with nothing else installed. Releases are built this way.
//  - Homebrew (`brew install freerdp`), when vendor/prefix is absent. Quicker to set up for
//    development, but the app then only runs where Homebrew's FreeRDP is installed.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendored = root + "/vendor/prefix"
let homebrew = "/opt/homebrew/opt/freerdp"
let bundled = FileManager.default.fileExists(atPath: vendored + "/lib/libfreerdp3.a")
let freerdp = bundled ? vendored : homebrew

var engine: [LinkerSetting] = [
    .unsafeFlags(["-L\(freerdp)/lib"]),
    .linkedLibrary("freerdp-client3"), .linkedLibrary("freerdp3"), .linkedLibrary("winpr3"),
    .linkedFramework("IOSurface"), .linkedFramework("CoreFoundation"),
]
if bundled {
    // Static libraries do not record what they need in turn, so it is listed here.
    engine += [
        .unsafeFlags(["-L\(freerdp)/lib/freerdp3"]),
        .linkedLibrary("rdpsnd-common"), .linkedLibrary("remdesk-common"),
        .linkedLibrary("ssl"), .linkedLibrary("crypto"), .linkedLibrary("z"),
    ]
    engine += ["VideoToolbox", "CoreMedia", "CoreVideo", "UniformTypeIdentifiers", "AVFoundation", "AVFAudio", "AudioToolbox", "CoreAudio", "AppKit", "Security", "SystemConfiguration", "IOKit", "Carbon", "PCSC"].map { .linkedFramework($0) }
}

// The Mac App Store build (scripts/build-app.sh --app-store sets ERGORDP_APP_STORE) leaves the
// updater out: the store delivers updates itself and allows no other way. The source sees it as
// the APP_STORE compilation condition. Sparkle stays in the package's dependencies either way,
// so Package.resolved reads the same for both builds; only the app target stops using it.
let appStore = !(ProcessInfo.processInfo.environment["ERGORDP_APP_STORE"] ?? "").isEmpty
let updater: [Target.Dependency] = appStore ? [] : [.product(name: "Sparkle", package: "Sparkle")]

let package = Package(
    name: "ErgoRDP",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Checks for, downloads and installs new versions of the app.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        // Model, .rdg parsing, credential resolution and FreeRDP argument building. No UI.
        .target(name: "ErgoRDPCore"),
        // C layer over FreeRDP's client library.
        .target(
            name: "FreeRDPBridge",
            cSettings: [.unsafeFlags([
                "-I\(freerdp)/include/freerdp3", "-I\(freerdp)/include/winpr3", "-Wno-deprecated-declarations",
            ])],
            linkerSettings: engine
        ),
        // A remote desktop session running inside this process. No UI.
        .target(name: "ErgoRDPSession", dependencies: ["FreeRDPBridge"]),
        // The macOS app.
        .executableTarget(
            name: "ErgoRDP",
            dependencies: ["ErgoRDPCore", "ErgoRDPSession"] + updater,
            swiftSettings: appStore ? [.define("APP_STORE")] : [],
            // Inside the app bundle, Sparkle sits in Contents/Frameworks.
            linkerSettings: appStore ? [] : [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // Developer tool: prints how a .rdg file is interpreted (never prints passwords).
        .executableTarget(name: "ergordp-inspect", dependencies: ["ErgoRDPCore", "ErgoRDPSession"]),
        .testTarget(name: "ErgoRDPCoreTests", dependencies: ["ErgoRDPCore"]),
    ]
)
