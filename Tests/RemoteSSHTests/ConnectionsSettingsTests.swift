import AppKit
import XCTest
@testable import RemoteSSH
import AppUI

final class ConnectionsSettingsTests: XCTestCase {
    private func makeOffscreenWindow(contentView: NSView? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        if let contentView { window.contentView = contentView }
        window.orderFront(nil)
        return window
    }

    private func pumpMainRunLoop(until predicate: () -> Bool, timeout: TimeInterval = 2.0) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testConnectionFormHasVisibleFieldsAndKeepsInvalidInputUntilCorrected() throws {
        _ = NSApplication.shared
        let view = ConnectionsSettingsView()
        var saved: [SSHConnection] = []
        view.onSave = { saved.append($0) }
        let window = makeOffscreenWindow(contentView: view)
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

        let port = try field("Port", in: content)
        port.stringValue = " 2222 "
        host.stringValue = "ssh-settings-test.invalid"
        try button("Enregistrer", in: content).performClick(nil)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.host, "ssh-settings-test.invalid")
        XCTAssertEqual(saved.first?.name, "Test machine")
        XCTAssertEqual(saved.first?.port, 2222)
    }

    func testSSHFailureClassificationCoversHostKeyChangedUnknownAuthRefusedAndUnreachable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-ssh-classify-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runFakeSSH(stderr: String, exitCode: Int32) -> String? {
            let script = dir.appendingPathComponent("fake-\(UUID()).sh")
            let body = "#!/bin/sh\ncat >&2 <<'EOF'\n\(stderr)\nEOF\nexit \(exitCode)\n"
            try? body.write(to: script, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            do {
                _ = try RemoteExecution.runProcess(
                    executableURL: script,
                    arguments: [],
                    timeout: 5,
                    classifySSHErrors: true
                )
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        // 1. Host key changed -> security refusal, permanent failure (never weakened).
        let changed = try XCTUnwrap(runFakeSSH(
            stderr: "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\nOffending ED25519 key in /Users/test/.ssh/known_hosts:12",
            exitCode: 255
        ))
        XCTAssertTrue(changed.contains("clé d’hôte"))
        XCTAssertTrue(changed.contains("changé"))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailureMessage(changed))

        // 2. Unknown host key -> known_hosts guidance, permanent failure.
        let unknown = try XCTUnwrap(runFakeSSH(
            stderr: "No ED25519 host key is known for example.invalid and you have requested strict checking.\nHost key verification failed.",
            exitCode: 255
        ))
        XCTAssertTrue(unknown.contains("Clé d’hôte inconnue"))
        XCTAssertTrue(unknown.contains("known_hosts"))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailureMessage(unknown))

        // 3. Authentication refused -> permanent failure.
        let auth = try XCTUnwrap(runFakeSSH(
            stderr: "ops@example.invalid: Permission denied (publickey,keyboard-interactive).",
            exitCode: 255
        ))
        XCTAssertTrue(auth.contains("Authentification SSH refusée"))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailureMessage(auth))

        // 4. Missing/bad identity file -> permanent failure.
        let missingKey = try XCTUnwrap(runFakeSSH(
            stderr: "no such identity: /tmp/missing_key: No such file or directory\nPermission denied (publickey).",
            exitCode: 255
        ))
        XCTAssertTrue(missingKey.contains("Clé SSH introuvable"))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailureMessage(missingKey))

        // 5. Unreachable / DNS / refused -> transient (not permanent, auto-reconnect preserved).
        let unresolved = try XCTUnwrap(runFakeSSH(
            stderr: "ssh: Could not resolve hostname offline.invalid: nodename nor servname provided, or not known",
            exitCode: 255
        ))
        XCTAssertTrue(unresolved.contains("Hôte SSH introuvable"))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailureMessage(unresolved))

        let refused = try XCTUnwrap(runFakeSSH(
            stderr: "ssh: connect to host 127.0.0.1 port 2222: Connection refused",
            exitCode: 255
        ))
        XCTAssertTrue(refused.contains("Connexion refusée"))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailureMessage(refused))

        let unreachable = try XCTUnwrap(runFakeSSH(
            stderr: "ssh: connect to host 192.0.2.1 port 22: Operation timed out",
            exitCode: 255
        ))
        XCTAssertTrue(unreachable.contains("injoignable"))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailureMessage(unreachable))

        // 6. Remote command exit 1 with "Permission denied" is NOT misclassified as SSH auth failure.
        let remoteMkdir = try XCTUnwrap(runFakeSSH(
            stderr: "mkdir: /root/locked: Permission denied",
            exitCode: 1
        ))
        XCTAssertEqual(remoteMkdir, "mkdir: /root/locked: Permission denied")

        // 7. Host key verification is never weakened in SSH arguments.
        let conn = try SSHConnection(name: "Strict", host: "host.invalid", user: "ops", port: 2222).validated()
        for interactive in [false, true] {
            let args = conn.arguments(interactive: interactive)
            XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
            XCTAssertTrue(args.contains("ForwardAgent=no"))
        }
    }

    func testConnectionRowDirectDeleteShowsImpactCancelsCleanlyAndSurfacesErrors() throws {
        _ = NSApplication.shared
        let machine = SSHConnection(name: "Build", host: "build.invalid")
        var stored = [machine]
        var shouldFailRemoval = false
        var removedIDs: [UUID] = []

        let view = ConnectionsSettingsView()
        view.read = { stored }
        view.describeRemoval = { _ in
            "Seront retirés de Termiable : 1 espace et 2 projets.\n\nAucun fichier ne sera supprimé sur la machine distante."
        }
        view.onRemove = { id in
            if shouldFailRemoval { throw RemoteFailure("Écriture impossible sur le disque.") }
            removedIDs.append(id)
            stored.removeAll { $0.id == id }
        }

        let window = makeOffscreenWindow(contentView: view)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            window.close()
        }
        view.reload()

        // Direct delete button exists on the row alongside Tester and Modifier…
        let deleteButton = try button("Supprimer…", in: view)
        XCTAssertEqual(deleteButton.accessibilityLabel(), "Supprimer Build")

        // 1. Open confirmation, verify informative text, cancel -> nothing deleted.
        deleteButton.performClick(nil)
        let firstSheet = try XCTUnwrap(window.attachedSheet)
        let firstCopy = descendants(try XCTUnwrap(firstSheet.contentView))
            .compactMap { ($0 as? NSTextField)?.stringValue }
            .joined(separator: "\n")
        XCTAssertTrue(firstCopy.contains("1 espace et 2 projets"))
        XCTAssertTrue(firstCopy.contains("Aucun fichier ne sera supprimé"))
        let confirmButton = try button("Supprimer la machine", in: try XCTUnwrap(firstSheet.contentView))
        XCTAssertEqual(confirmButton.keyEquivalent, "", "destructive action must not bind Return")
        window.endSheet(firstSheet, returnCode: .alertSecondButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertTrue(removedIDs.isEmpty)
        XCTAssertEqual(stored.count, 1)

        // 2. Confirm when onRemove throws -> error is visibly displayed and machine remains.
        shouldFailRemoval = true
        try button("Supprimer…", in: view).performClick(nil)
        let secondSheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(secondSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertTrue(descendants(view).compactMap { ($0 as? NSTextField)?.stringValue }
            .contains { $0.contains("Écriture impossible sur le disque.") })
        XCTAssertEqual(stored.count, 1)

        // 3. Confirm when onRemove succeeds -> machine is removed from list.
        shouldFailRemoval = false
        try button("Supprimer…", in: view).performClick(nil)
        let thirdSheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(thirdSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        XCTAssertEqual(removedIDs, [machine.id])
        XCTAssertTrue(stored.isEmpty)
    }

    func testConnectionEditorDeleteButtonChainsReliablyToConfirmationSheet() throws {
        _ = NSApplication.shared
        let machine = SSHConnection(name: "Radis", host: "radis.invalid")
        var stored = [machine]
        var removed: [UUID] = []

        let view = ConnectionsSettingsView()
        view.read = { stored }
        view.onSave = { _ in }
        view.onRemove = { id in
            removed.append(id)
            stored.removeAll { $0.id == id }
        }

        let window = makeOffscreenWindow(contentView: view)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            window.close()
        }
        view.reload()

        try button("Modifier…", in: view).performClick(nil)
        let editSheet = try XCTUnwrap(window.attachedSheet)
        window.endSheet(editSheet, returnCode: .alertThirdButtonReturn)

        pumpMainRunLoop(until: { window.attachedSheet != nil && window.attachedSheet !== editSheet })
        let confirmSheet = try XCTUnwrap(window.attachedSheet)
        XCTAssertFalse(confirmSheet === editSheet)
        window.endSheet(confirmSheet, returnCode: .alertFirstButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil && removed.count == 1 })
        XCTAssertEqual(removed, [machine.id])
        XCTAssertTrue(stored.isEmpty)
    }

    func testConnectionRowAndEditorTestsCanBeCancelledMidFlightWithoutBlockingOrPartialState() throws {
        _ = NSApplication.shared
        let machine = SSHConnection(name: "Lent", host: "slow.invalid")
        let stored = [machine]
        var saved: [SSHConnection] = []

        let probeStarted = DispatchSemaphore(value: 0)
        let releaseProbe = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var lastCancellation: SubprocessCancellation?

        let view = ConnectionsSettingsView()
        view.read = { stored }
        view.onSave = { saved.append($0) }
        view.probe = { _, cancellation in
            lock.lock()
            lastCancellation = cancellation
            lock.unlock()
            probeStarted.signal()
            _ = releaseProbe.wait(timeout: .now() + 2.0)
            if cancellation.isCancelled {
                throw RemoteFailure("Connexion annulée.", isCancelled: true)
            }
            throw RemoteFailure("Clé d’hôte inconnue.")
        }

        let window = makeOffscreenWindow(contentView: view)
        defer {
            releaseProbe.signal()
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
            window.close()
        }
        view.reload()

        // 1. Start row test -> button becomes active "Annuler" -> clicking cancels token immediately.
        try button("Tester", in: view).performClick(nil)
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2.0), .success)
        let cancelRowButton = try button("Annuler", in: view)
        XCTAssertTrue(cancelRowButton.isEnabled)
        cancelRowButton.performClick(nil)
        let rowCancellation = lock.withLock { lastCancellation }
        XCTAssertEqual(rowCancellation?.isCancelled, true)
        releaseProbe.signal()
        XCTAssertNotNil(try? button("Tester", in: view))

        // 2. Editor inline test: cancelling the form sheet mid-test cancels the token and saves nothing.
        try button("Ajouter une connexion…", in: view).performClick(nil)
        let sheet = try XCTUnwrap(window.attachedSheet)
        let content = try XCTUnwrap(sheet.contentView)
        try field("Nom", in: content).stringValue = "Nouveau"
        try field("Hôte ou alias SSH", in: content).stringValue = "new.invalid"

        try button("Tester", in: content).performClick(nil)
        XCTAssertEqual(probeStarted.wait(timeout: .now() + 2.0), .success)
        XCTAssertNotNil(try? button("Annuler le test", in: content))

        window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
        pumpMainRunLoop(until: { window.attachedSheet == nil })
        let editorCancellation = lock.withLock { lastCancellation }
        XCTAssertEqual(editorCancellation?.isCancelled, true)
        releaseProbe.signal()
        XCTAssertTrue(saved.isEmpty, "cancelling the form must never save partial state")
    }

    func testRemoteFolderPickerCancellationCancelsInFlightSSHRequest() throws {
        _ = NSApplication.shared
        let machine = SSHConnection(name: "Lent", host: "slow.invalid")
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var capturedCancellation: SubprocessCancellation?
        var closed = false

        let picker = RemoteFolderPicker(connection: machine) { _, _, cancellation in
            lock.lock()
            capturedCancellation = cancellation
            lock.unlock()
            started.signal()
            _ = release.wait(timeout: .now() + 2.0)
            throw RemoteFailure("Connexion annulée.", isCancelled: true)
        }
        picker.onClose = { closed = true }

        let window = makeOffscreenWindow()
        defer {
            release.signal()
            window.close()
        }
        picker.present(on: window)
        XCTAssertEqual(started.wait(timeout: .now() + 2.0), .success)
        picker.cancel()
        XCTAssertTrue(closed)
        XCTAssertEqual(lock.withLock { capturedCancellation?.isCancelled }, true)
        release.signal()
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
