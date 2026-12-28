import AppUI
import AppKit

/// Keeps validation, connection tests, and persistence errors in the form before ending its sheet.
public final class SSHConnectionEditor: NSObject {
    public typealias ProbeHandler = (SSHConnection, SubprocessCancellation) throws -> String

    private let alert = NSAlert()
    private let connection: SSHConnection
    private let fields: [NSTextField]
    private let testButton = WorkspaceButton("Tester")
    private let testStatus = WorkspaceTheme.label("", size: 12, color: WorkspaceTheme.muted)
    private let error = NSTextField(wrappingLabelWithString: "")
    private let onSave: (SSHConnection) throws -> Void
    private let probe: ProbeHandler
    private let testQueue = DispatchQueue(label: "Mimpli.SSH.EditorTest", qos: .userInitiated)
    private var testCancellation: SubprocessCancellation?
    private var testToken: UUID?
    private var detectedPlatformByEndpoint: (endpoint: String, platform: RemotePlatform)?

    public init(
        connection: SSHConnection,
        editing: Bool,
        probe: @escaping ProbeHandler = { try RemoteExecution.probe($0, cancellation: $1) },
        onSave: @escaping (SSHConnection) throws -> Void
    ) {
        self.connection = connection
        self.probe = probe
        self.onSave = onSave
        fields = [connection.name, connection.host, connection.user, String(connection.port),
                  connection.identityFile, connection.projectsRoot].map { NSTextField(string: $0) }
        super.init()

        alert.messageText = editing ? "Modifier la connexion" : "Ajouter une connexion"
        let save = alert.addButton(withTitle: "Enregistrer")
        save.target = self
        save.action = #selector(saveConnection)
        alert.addCancelButton()
        if editing {
            let remove = alert.addButton(withTitle: "Supprimer…")
            remove.hasDestructiveAction = true
            remove.keyEquivalent = ""
        }

        let labels = ["Nom", "Hôte ou alias SSH", "Utilisateur", "Port", "Clé SSH (facultative)", "Dossier des projets"]
        let grid = NSGridView(views: zip(labels, fields).map { label, field in
            field.font = WorkspaceTheme.mono(12)
            field.setAccessibilityLabel(label)
            field.widthAnchor.constraint(equalToConstant: 300).isActive = true
            return [NSTextField(labelWithString: label), field]
        })
        grid.rowSpacing = 10
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing

        testButton.target = self
        testButton.action = #selector(toggleTestConnection)
        testButton.setAccessibilityLabel("Tester la connexion")
        testStatus.lineBreakMode = .byTruncatingTail
        testStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // NSAlert sizes its accessory from its frame, before laying out the grid.
        // Give it a concrete size and reserve room for the inline test row and multi-line errors.
        let size = grid.fittingSize
        let errorHeight: CGFloat = 54
        let testRowHeight: CGFloat = 28
        let testRowY = errorHeight + 8
        let gridY = testRowY + testRowHeight + 12
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height + gridY))
        grid.frame = NSRect(origin: NSPoint(x: 0, y: gridY), size: size)

        let testRow = NSStackView(views: [testButton, testStatus])
        testRow.orientation = .horizontal
        testRow.alignment = .centerY
        testRow.spacing = 10
        testRow.frame = NSRect(x: 0, y: testRowY, width: size.width, height: testRowHeight)

        error.frame = NSRect(x: 0, y: 0, width: size.width, height: errorHeight)
        error.font = .systemFont(ofSize: 12)
        error.textColor = .systemRed
        error.maximumNumberOfLines = 3
        error.lineBreakMode = .byWordWrapping

        accessory.addSubview(grid)
        accessory.addSubview(testRow)
        accessory.addSubview(error)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = fields[0]
    }

    deinit {
        cancelActiveTest()
    }

    /// `onClose` tells whether the user asked to remove the connection.
    public func begin(for window: NSWindow, onClose: @escaping (Bool) -> Void) {
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.cancelActiveTest()
            onClose(response == .alertThirdButtonReturn)
        }
    }

    private func draftConnection() -> SSHConnection {
        var updated = connection
        updated.name = fields[0].stringValue
        updated.host = fields[1].stringValue
        updated.user = fields[2].stringValue
        updated.port = Int(fields[3].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        updated.identityFile = fields[4].stringValue
        updated.projectsRoot = fields[5].stringValue
        let endpointChanged = updated.host != connection.host
            || updated.user != connection.user
            || updated.port != connection.port
            || updated.identityFile != connection.identityFile
        if endpointChanged {
            updated.platform = .auto
        }
        if let detected = detectedPlatformByEndpoint,
           let validated = try? updated.validated(),
           validated.endpointCacheKey == detected.endpoint {
            updated.platform = detected.platform
        }
        return updated
    }

    private func cancelActiveTest(markCancelled: Bool = false) {
        testToken = nil
        if let active = testCancellation {
            testCancellation = nil
            active.cancel()
        }
        testButton.title = "Tester"
        testButton.setAccessibilityLabel("Tester la connexion")
        if markCancelled {
            testStatus.stringValue = "Test annulé."
            testStatus.textColor = WorkspaceTheme.muted
            error.stringValue = ""
        }
    }

    @objc private func toggleTestConnection() {
        if testCancellation != nil {
            cancelActiveTest(markCancelled: true)
            return
        }
        let candidate: SSHConnection
        do {
            candidate = try draftConnection().validated()
        } catch {
            self.testStatus.stringValue = ""
            self.error.stringValue = error.localizedDescription
            return
        }

        let token = UUID()
        let cancellation = SubprocessCancellation()
        testToken = token
        testCancellation = cancellation
        testButton.title = "Annuler le test"
        testButton.setAccessibilityLabel("Annuler le test")
        testStatus.stringValue = "Connexion…"
        testStatus.textColor = WorkspaceTheme.muted
        error.stringValue = ""

        let probeHandler = probe
        testQueue.async { [weak self] in
            let result = Result { try probeHandler(candidate, cancellation) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.testToken == token else { return }
                self.testToken = nil
                self.testCancellation = nil
                self.testButton.title = "Tester"
                self.testButton.setAccessibilityLabel("Tester la connexion")
                switch result {
                case .success(let host):
                    if let cached = RemoteExecution.cachedPlatform(for: candidate) {
                        self.detectedPlatformByEndpoint = (candidate.endpointCacheKey, cached.remotePlatform)
                    }
                    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    self.testStatus.stringValue = trimmed.isEmpty ? "Connecté." : "Connecté (\(trimmed))."
                    self.testStatus.textColor = WorkspaceTheme.muted
                    self.error.stringValue = ""
                case .failure(let failure):
                    if let remote = failure as? RemoteFailure, remote.isCancelled {
                        self.testStatus.stringValue = "Test annulé."
                        self.testStatus.textColor = WorkspaceTheme.muted
                        self.error.stringValue = ""
                    } else {
                        self.testStatus.stringValue = "Échec"
                        self.testStatus.textColor = WorkspaceTheme.attention
                        self.error.stringValue = failure.localizedDescription
                    }
                }
            }
        }
    }

    @objc private func saveConnection() {
        cancelActiveTest()
        do {
            try onSave(draftConnection().validated())
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
        } catch {
            self.error.stringValue = error.localizedDescription
        }
    }
}
