// swift-tools-version: 6.0
import PackageDescription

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
    .target(name: "AgentBrowserCore", resources: [.copy("Resources")]),
    .target(name: "MimpliControlCore"),
    .target(name: "AgentSkills"),
    .executableTarget(name: "MimpliControl", dependencies: ["MimpliControlCore", "AgentSkills"]),
    .executableTarget(name: "MimpliBrowser", dependencies: ["AgentBrowserCore"]),
    .executableTarget(
        name: "Termia",
        dependencies: ["TerminalCore", "TerminalSession", "AgentBrowserCore", "MimpliControlCore", "AgentSkills"],
        swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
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
