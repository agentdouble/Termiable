import AppKit
import XCTest
@testable import RemoteSSH
import AppUI

final class ConnectionsSettingsTests: XCTestCase {
    func testConnectionFormHasVisibleFieldsAndKeepsInvalidInputUntilCorrected() throws {
        _ = NSApplication.shared
        let view = ConnectionsSettingsView()
        var saved: [SSHConnection] = []
        view.onSave = { saved.append($0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            window.close()
        }
        view.reload()
        try button("Ajouter une connexion…", in: view).performClick(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        let name = try field("Nom", in: content)
        let host = try field("Hôte ou alias SSH", in: content)
        for label in ["Nom", "Hôte ou alias SSH", "Utilisateur", "Port", "Clé SSH (facultative)", "Dossier des projets"] {
            let field = try field(label, in: content)
            XCTAssertGreaterThan(field.visibleRect.width, 100, label)
            XCTAssertGreaterThan(field.visibleRect.height, 10, label)
            XCTAssertTrue(content.bounds.contains(field.convert(field.bounds, to: content)), label)
        }
        name.stringValue = "Test machine"
        host.stringValue = "user@host"
        try button("Enregistrer", in: content).performClick(nil)
        XCTAssertTrue(saved.isEmpty)
        XCTAssertTrue(window.attachedSheet === sheet, "validation must leave the same form open")
        XCTAssertEqual(name.stringValue, "Test machine")
        XCTAssertEqual(host.stringValue, "user@host")
        XCTAssertTrue(descendants(content).compactMap { ($0 as? NSTextField)?.stringValue }
            .contains { $0.contains("Indiquez un nom d’hôte") })

        host.stringValue = "ssh-settings-test.invalid"
        try button("Enregistrer", in: content).performClick(nil)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.host, "ssh-settings-test.invalid")
        XCTAssertEqual(saved.first?.name, "Test machine")
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func button(_ title: String, in view: NSView) throws -> NSButton {
        try XCTUnwrap(descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title })
    }

    private func field(_ label: String, in view: NSView) throws -> NSTextField {
        try XCTUnwrap(descendants(view).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.accessibilityLabel() == label })
    }
}
