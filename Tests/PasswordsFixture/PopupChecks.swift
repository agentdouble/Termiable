#if DEBUG
import Foundation
import AgentBrowserCore
import NativePasswords
@testable import ChromiumBrowser

/// Real CEF popup lifecycle with fake account data; no live profile or vault.
@MainActor
enum PopupChecks {
    static func run(engine: ChromiumEngine, backend: ChromiumAgentBackend, parent: ChromiumTab, origin: String) async throws -> [String] {
        var checks: [String] = []
        func require(_ valid: Bool, _ label: String) throws {
            guard valid else { throw PasswordBrokerError(label) }; checks.append(label)
        }
        func open(_ expression: String, from opener: ChromiumTab? = nil) async throws -> [ChromiumTab] {
            let previous = Set(engine.tabs.keys)
            _ = try await engine.command((opener ?? parent).id, "Runtime.evaluate", ["expression": expression, "userGesture": true])
            for _ in 0..<50 {
                if !Set(engine.tabs.keys).subtracting(previous).isEmpty { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try await Task.sleep(nanoseconds: 500_000_000)
            let children = engine.ownedTabs(parent.ownerID).filter { !previous.contains($0.id) }
            guard children.count == 1 else { throw PasswordBrokerError("Expected popup did not open: \(expression)") }
            return children
        }
        func close(_ children: [ChromiumTab]) { for child in children { engine.close(child.id) } }
        let redirected = try await open("window.open('/popup-redirect','_blank');true")
        try require(redirected.allSatisfy { $0.url == "about:blank" || ChromiumPasswords.origin($0.url) == origin }, "popup-redirect-blocked")
        close(redirected)
        let sameOrigin = try await open("window.open('/popup-ok','_blank');true")
        try require(sameOrigin[0].title == "Same-origin popup", "same-origin-popup-loaded")
        let nested = try await open("window.open('/popup-redirect','_blank');true", from: sameOrigin[0])
        try require(nested.allSatisfy { $0.url == "about:blank" || ChromiumPasswords.origin($0.url) == origin }, "nested-popup-redirect-blocked")
        close(nested)
        do {
            _ = try await backend.perform(owner: parent.ownerID.uuidString, tool: "browser_read", arguments: ["tab": sameOrigin[0].id.uuidString])
            throw PasswordBrokerError("Popup inherited its parent's account lease")
        } catch {
            try require(error.localizedDescription.contains("browser_login"), "popup-requires-own-lease")
        }
        close(sameOrigin)
        let blank = try await open("let popup=window.open('about:blank','_blank');popup.document.body.textContent='fake-native-password';true")
        for tool in ["browser_read", "browser_screenshot", "browser_key"] {
            var arguments = ["tab": blank[0].id.uuidString]
            if tool == "browser_key" { arguments["key"] = "Enter" }
            do {
                _ = try await backend.perform(owner: parent.ownerID.uuidString, tool: tool, arguments: arguments)
                throw PasswordBrokerError("Inherited blank popup admitted \(tool)")
            } catch {
                try require(error.localizedDescription.contains("fenêtre est protégée"), "blank-popup-denies-\(tool)")
            }
        }
        _ = try await backend.perform(owner: parent.ownerID.uuidString, tool: "browser_close", arguments: ["tab": blank[0].id.uuidString])
        checks.append("protected-popup-can-close")
        return checks
    }
}
#endif
