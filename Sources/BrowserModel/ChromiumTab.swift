import Foundation

/// A page belongs to one workspace session and one stable agent pane, never a visible number.
public struct ChromiumTab: Codable, Equatable, Identifiable {
    public let id: UUID
    public let sessionID: UUID
    public let ownerID: UUID
    public var url: String
    public var title: String

    public init(id: UUID = UUID(), sessionID: UUID, ownerID: UUID, url: String = "about:blank", title: String = "Chrome") {
        self.id = id; self.sessionID = sessionID; self.ownerID = ownerID; self.url = url; self.title = title
    }
}
