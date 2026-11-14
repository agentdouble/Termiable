// swift-tools-version: 6.0
import PackageDescription

// Prefer smaller code for UI, installation and IPC. Keep the VT engine and PTY
// on SwiftPM's throughput-oriented Release optimization.
let compactRelease: [SwiftSetting] = [.unsafeFlags(["-Osize"], .when(configuration: .release))]

var products: [Product] = [
    .library(name: "TerminalCore", targets: ["TerminalCore"]),
]

var targets: [Target] = [
    .target(name: "TerminalCore"),
    .testTarget(name: "TerminalCoreTests", dependencies: ["TerminalCore"]),
]

#if os(macOS)
products += [
    .library(name: "TerminalSession", targets: ["TerminalSession"]),
    .executable(name: "Mimpli", targets: ["Termia"]),
    .executable(name: "MimpliBrowser", targets: ["MimpliBrowser"]),
    .executable(name: "MimpliControl", targets: ["MimpliControl"]),
]
targets += [
    .target(name: "TerminalPTY"),
    .target(name: "TerminalSession", dependencies: ["TerminalPTY"]),
    .target(name: "AgentBrowserCore", resources: [.copy("Resources")], swiftSettings: compactRelease),
    .target(name: "MimpliControlCore", swiftSettings: compactRelease),
    .target(name: "AgentSkills", swiftSettings: compactRelease),
    .executableTarget(name: "MimpliControl", dependencies: ["MimpliControlCore", "AgentSkills"], swiftSettings: compactRelease),
    .executableTarget(name: "MimpliBrowser", dependencies: ["AgentBrowserCore"], swiftSettings: compactRelease),
    .executableTarget(
        name: "Termia",
        dependencies: ["TerminalCore", "TerminalSession", "AgentBrowserCore", "MimpliControlCore", "AgentSkills"],
        swiftSettings: compactRelease,
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .testTarget(name: "TerminalSessionTests", dependencies: ["TerminalCore", "TerminalSession"]),
    .testTarget(name: "TermiaTests", dependencies: ["Termia"]),
    .testTarget(name: "AgentBrowserCoreTests", dependencies: ["AgentBrowserCore"]),
    .testTarget(name: "MimpliControlCoreTests", dependencies: ["MimpliControlCore"]),
    .testTarget(name: "AgentSkillsTests", dependencies: ["AgentSkills"]),
]
#endif

let package = Package(
    name: "Mimpli",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
