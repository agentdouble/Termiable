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
]
targets += [
    .target(name: "TerminalPTY"),
    .target(name: "TerminalSession", dependencies: ["TerminalPTY"]),
    .target(name: "AgentBrowserCore", resources: [.copy("Resources")]),
    .executableTarget(name: "MimpliBrowser", dependencies: ["AgentBrowserCore"]),
    .executableTarget(
        name: "Termia",
        dependencies: ["TerminalCore", "TerminalSession", "AgentBrowserCore"],
        swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .testTarget(name: "TerminalSessionTests", dependencies: ["TerminalCore", "TerminalSession"]),
    .testTarget(name: "TermiaTests", dependencies: ["Termia"]),
    .testTarget(name: "AgentBrowserCoreTests", dependencies: ["AgentBrowserCore"]),
]
#endif

let package = Package(
    name: "Mimpli",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets,
    swiftLanguageModes: [.v5]
)
