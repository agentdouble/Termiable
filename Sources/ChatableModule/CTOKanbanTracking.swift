import Foundation

/// Kanban mode of a CTO tab, with the tickets whose progress it follows.
public struct CTOKanbanSettings: Codable, Equatable, Sendable {
    /// Development tasks become Factory Studio tickets instead of Termiable workers.
    public var isEnabled: Bool
    public internal(set) var tracked: [CTOKanbanTrackedTicket]

    static let maxTracked = 50

    public init(isEnabled: Bool = false, tracked: [CTOKanbanTrackedTicket] = []) {
        self.isEnabled = isEnabled
        self.tracked = tracked
    }

    private enum CodingKeys: String, CodingKey { case isEnabled, tracked }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        // An unknown column, from a newer version, must not cost the whole CTO state.
        tracked = (try? container.decodeIfPresent([CTOKanbanTrackedTicket].self, forKey: .tracked)) ?? []
    }

    /// Follows a ticket CTO created or changed. What it did itself is not news to it.
    mutating func track(_ ticket: CTOKanbanTicket) {
        tracked.removeAll { $0.id == ticket.id }
        guard !ticket.column.isClosed else { return }
        tracked.append(CTOKanbanTrackedTicket(ticket))
        tracked.removeFirst(max(0, tracked.count - Self.maxTracked))
    }

    /// Takes in what calls for no announcement, and returns the rest. An event stays pending, and can still vanish,
    /// until `acknowledge`: a ticket unblocked while CTO was busy is not worth a word.
    mutating func observe(_ tickets: [CTOKanbanTicket], isReviewAutomatic: Bool) -> [CTOKanbanEvent] {
        let current = Dictionary(tickets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var events: [CTOKanbanEvent] = []
        tracked = tracked.compactMap { known in
            // Deleted in Factory Studio: nothing left to follow.
            guard let ticket = current[known.id] else { return nil }
            if let event = CTOKanbanEvent(from: known, to: ticket, isReviewAutomatic: isReviewAutomatic) {
                events.append(event)
                return known
            }
            return CTOKanbanTrackedTicket(ticket)
        }
        return events
    }

    mutating func acknowledge(_ events: [CTOKanbanEvent]) {
        for event in events {
            guard let index = tracked.firstIndex(where: { $0.id == event.ticket.id }) else { continue }
            if event.ticket.column.isClosed { tracked.remove(at: index) } else { tracked[index] = CTOKanbanTrackedTicket(event.ticket) }
        }
    }
}

/// State of a ticket the last time CTO heard of it.
public struct CTOKanbanTrackedTicket: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    public let project: String?
    public let column: CTOKanbanColumn
    public let level: String?
    /// See `CTOKanbanTicket.attention`.
    public let attention: String?

    init(_ ticket: CTOKanbanTicket) {
        id = ticket.id
        title = ticket.title
        project = ticket.projectName
        column = ticket.column
        level = ticket.level?.kanbanName
        attention = ticket.attention
    }
}

/// A change worth waking CTO up.
struct CTOKanbanEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case blocked, moved }

    let ticket: CTOKanbanTicket
    let kind: Kind

    init?(from known: CTOKanbanTrackedTicket, to ticket: CTOKanbanTicket, isReviewAutomatic: Bool) {
        if let attention = ticket.attention, attention != known.attention {
            kind = .blocked
        } else if ticket.column != known.column,
                  [.merge, .done, .rejected].contains(ticket.column) || (ticket.column == .review && !isReviewAutomatic) {
            kind = .moved
        } else {
            return nil
        }
        self.ticket = ticket
    }

    var summary: String {
        switch kind {
        case .blocked: return "\(ticket.title) : bloqué"
        case .moved: return "\(ticket.title) : \(ticket.column.title)"
        }
    }
}
