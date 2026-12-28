import AppKit
import AppUI

/// How a machine looks wherever the interface names one: rail, header, CTO sections and folder lists.
/// Only remote machines are coloured, so this Mac never reads as one of them.
public struct MachinePresentation: Equatable {
    public static let localName = "Ce Mac"
    public static let localSymbol = "laptopcomputer"
    public static let remoteSymbol = "server.rack"

    public let name: String
    public let isRemote: Bool
    public let color: NSColor

    public var symbol: String { Self.symbol(isRemote: isRemote) }
    public var accessibilityLabel: String { isRemote ? "\(name), machine distante" : name }

    /// `nil` stands for this Mac.
    public init(_ connection: SSHConnection?, in connections: [SSHConnection]) {
        name = connection?.name ?? Self.localName
        isRemote = connection != nil
        color = connection.map { WorkspaceMachineAccent.color(for: $0.id, in: connections) } ?? WorkspaceTheme.muted
    }

    /// A machine known by its name only, such as one removed from the settings.
    public init(name: String, isRemote: Bool, color: NSColor) {
        self.name = name
        self.isRemote = isRemote
        self.color = color
    }

    public static func symbol(isRemote: Bool) -> String { isRemote ? remoteSymbol : localSymbol }
}
