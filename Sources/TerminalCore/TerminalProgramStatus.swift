/// The activity a program reports to its terminal through OSC 7501.
public struct TerminalProgramStatus: Equatable {
    public enum State: String {
        case idle, working, blocked, done, error
    }

    public let application: String
    public let state: State

    public init(application: String, state: State) {
        self.application = application
        self.state = state
    }

    enum Update {
        case report(TerminalProgramStatus)
        case clear(String?)

        init?(_ payload: String) {
            var application: String?
            var state: String?
            for field in payload.split(separator: ":") {
                let pair = field.split(separator: "=", maxSplits: 1)
                guard pair.count == 2 else { continue }
                switch pair[0] {
                case "app":
                    guard application == nil else { return nil }
                    application = String(pair[1])
                case "state":
                    guard state == nil else { return nil }
                    state = String(pair[1])
                default: break
                }
            }
            if state == "clear" {
                self = .clear(application)
            } else if let application, let state, let value = State(rawValue: state) {
                guard application.utf8.count <= 64,
                      application.utf8.allSatisfy({
                          (65...90).contains($0) || (97...122).contains($0) ||
                              (48...57).contains($0) || $0 == 45 || $0 == 95
                      }) else { return nil }
                self = .report(.init(application: application, state: value))
            } else {
                return nil
            }
        }
    }
}
