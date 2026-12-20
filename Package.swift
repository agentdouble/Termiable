// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Prefer smaller code for UI, installation and IPC. Keep the VT engine and PTY
// on SwiftPM's throughput-oriented Release optimization.
let compactRelease: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]

var products: [Product] = [
    .library(name: "TerminalCore", targets: ["TerminalCore"]),
    .library(name: "MimpliTerminalNative", type: .dynamic, targets: ["MimpliTerminalNative"]),
]

var targets: [Target] = [
    .target(name: "TerminalCore"),
    .target(name: "MimpliTerminalNative", dependencies: ["TerminalCore"]),
    .target(name: "BrowserModel"),
    .testTarget(name: "TerminalCoreTests", dependencies: ["TerminalCore"]),
]

#if os(macOS)
let chromiumSDK = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".build/chromium")
let chromiumReady = FileManager.default.fileExists(atPath: chromiumSDK.appendingPathComponent("libcef_dll_wrapper.a").path)
let chromiumFlags = chromiumReady ? ["-DMIMPLI_CHROMIUM=1", "-I" + chromiumSDK.appendingPathComponent("sdk").path] : []
products += [
    .library(name: "TerminalSession", targets: ["TerminalSession"]),
    .executable(name: "Mimpli", targets: ["Termia"]),
    .executable(name: "MimpliPasswordsFixture", targets: ["MimpliPasswordsFixture"]),
    .executable(name: "MimpliBrowser", targets: ["MimpliBrowser"]),
    .executable(name: "MimpliControl", targets: ["MimpliControl"]),
    .executable(name: "MimpliChromiumHelper", targets: ["MimpliChromiumHelper"]),
]
targets += [
    .target(name: "TerminalPTY"),
    .target(name: "TerminalSession", dependencies: ["TerminalPTY"]),
    .target(name: "AppUI", swiftSettings: compactRelease),
    .target(
        name: "RemoteSSH",
        dependencies: ["AppUI", "TerminalSession"],
        swiftSettings: compactRelease
    ),
    .target(
        name: "AgentsCore",
        dependencies: ["AppUI", "AgentSkills", "TerminalPTY", "TerminalSession"],
        swiftSettings: compactRelease,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
        name: "TerminalModule",
        dependencies: ["AppUI", "AgentsCore", "TerminalCore", "TerminalPTY", "TerminalSession"],
        swiftSettings: compactRelease
    ),
    .target(name: "AgentBrowserCore", resources: [.copy("Resources")], swiftSettings: compactRelease),
    .target(name: "MimpliControlCore", swiftSettings: compactRelease),
    .target(name: "AgentSkills", swiftSettings: compactRelease),
    .target(name: "NativePasswords", swiftSettings: compactRelease),
    .testTarget(name: "NativePasswordsTests", dependencies: ["NativePasswords"]),
    .target(name: "NativeChromium", cxxSettings: [.unsafeFlags(chromiumFlags + ["-fobjc-arc", "-DNDEBUG", "-DUSING_CEF_SHARED", "-fno-rtti"])],
            linkerSettings: [.linkedFramework("AppKit"), .unsafeFlags(chromiumReady ? [chromiumSDK.appendingPathComponent("libcef_dll_wrapper.a").path] : [])]),
    .target(name: "ChromiumBrowser", dependencies: ["NativeChromium", "AgentBrowserCore", "BrowserModel", "NativePasswords"], resources: [.copy("Resources")], swiftSettings: compactRelease),
    .target(
        name: "BrowserModule",
        dependencies: ["AppUI", "AgentBrowserCore", "ChromiumBrowser", "BrowserModel", "NativePasswords"],
        swiftSettings: compactRelease
    ),
    .target(
        name: "CodeToolsModule",
        dependencies: ["AppUI", "RemoteSSH"],
        swiftSettings: compactRelease
    ),
    .target(
        name: "ChatableModule",
        dependencies: ["AppUI", "RemoteSSH", "AgentsCore", "TerminalCore", "TerminalSession"],
        swiftSettings: compactRelease
    ),
    .target(
        name: "SpacesModule",
        dependencies: ["AppUI", "RemoteSSH", "AgentsCore", "TerminalModule", "CodeToolsModule", "ChatableModule", "BrowserModel", "TerminalCore"],
        swiftSettings: compactRelease
    ),
    .target(
        name: "KanbanModule",
        dependencies: ["AppUI", "RemoteSSH"],
        swiftSettings: compactRelease,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .target(
        name: "SoftwareFactoryModule",
        dependencies: ["AppUI", "RemoteSSH", "KanbanModule"],
        swiftSettings: compactRelease,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .executableTarget(name: "MimpliPasswordsFixture", dependencies: ["ChromiumBrowser", "NativePasswords", "AgentBrowserCore"], path: "Tests/PasswordsFixture"),
    .executableTarget(name: "MimpliChromiumHelper", dependencies: ["NativeChromium"]),
    .executableTarget(name: "MimpliControl", dependencies: ["MimpliControlCore", "AgentSkills"], swiftSettings: compactRelease),
    .executableTarget(name: "MimpliBrowser", dependencies: ["AgentBrowserCore"], swiftSettings: compactRelease),
    .executableTarget(
        name: "Termia",
        dependencies: ["AppUI", "RemoteSSH", "AgentsCore", "TerminalModule", "BrowserModule", "CodeToolsModule", "ChatableModule", "SpacesModule", "KanbanModule", "SoftwareFactoryModule", "TerminalCore", "TerminalSession", "AgentBrowserCore", "MimpliControlCore", "AgentSkills", "ChromiumBrowser", "BrowserModel"],
        swiftSettings: compactRelease,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .testTarget(name: "AppUITests", dependencies: ["AppUI"]),
    .testTarget(name: "RemoteSSHTests", dependencies: ["RemoteSSH", "AppUI"]),
    .testTarget(name: "AgentsCoreTests", dependencies: ["AgentsCore", "AppUI"]),
    .testTarget(name: "TerminalModuleTests", dependencies: ["TerminalModule", "AppUI", "AgentsCore", "TerminalCore", "TerminalSession"]),
    .testTarget(name: "BrowserModuleTests", dependencies: ["BrowserModule", "AppUI", "AgentBrowserCore", "ChromiumBrowser"]),
    .testTarget(name: "CodeToolsModuleTests", dependencies: ["CodeToolsModule", "AppUI", "RemoteSSH"]),
    .testTarget(name: "ChatableModuleTests", dependencies: ["ChatableModule", "AppUI", "RemoteSSH", "AgentsCore", "TerminalCore"]),
    .testTarget(name: "SpacesModuleTests", dependencies: ["SpacesModule", "AppUI", "RemoteSSH", "AgentsCore", "TerminalModule", "CodeToolsModule", "ChatableModule", "BrowserModel", "TerminalCore"]),
    .testTarget(name: "KanbanModuleTests", dependencies: ["KanbanModule", "AppUI", "RemoteSSH"]),
    .testTarget(name: "SoftwareFactoryModuleTests", dependencies: ["SoftwareFactoryModule", "KanbanModule", "AppUI", "RemoteSSH"]),
    .testTarget(name: "TerminalSessionTests", dependencies: ["TerminalCore", "TerminalSession"]),
    .testTarget(name: "TermiaTests", dependencies: ["Termia", "AppUI", "RemoteSSH", "AgentsCore", "TerminalModule", "BrowserModule", "CodeToolsModule", "ChatableModule", "SpacesModule", "KanbanModule", "SoftwareFactoryModule"]),
    .testTarget(name: "AgentBrowserCoreTests", dependencies: ["AgentBrowserCore"]),
    .testTarget(name: "MimpliControlCoreTests", dependencies: ["MimpliControlCore"]),
    .testTarget(name: "AgentSkillsTests", dependencies: ["AgentSkills"]),
    .testTarget(name: "ChromiumBrowserTests", dependencies: ["ChromiumBrowser"]),
]
#endif

let package = Package(
    name: "Mimpli",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5],
    cxxLanguageStandard: .cxx20
)
