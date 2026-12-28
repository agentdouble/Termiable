import AppKit
import XCTest
@testable import ChatableModule

final class CTOPeekabooBridgeTests: XCTestCase {

    // MARK: - Access mode validation

    func testOffModeRejectsAllCommands() {
        for args in [
            ["permissions", "--json"],
            ["screen", "--json"],
            ["see", "--mode", "screen", "--json"],
            ["app", "list", "--json"],
            ["click", "--on", "B1"],
        ] {
            XCTAssertThrowsError(try CTOPeekabooBridge.validate(args: args, mode: .off)) { error in
                XCTAssertEqual(error as? CTOPeekabooError, .accessDisabled)
            }
        }
    }

    func testViewOnlyAllowsReadOnlyObservationCommands() throws {
        let allowed: [[String]] = [
            ["permissions"],
            ["permissions", "--json"],
            ["permissions", "status", "--json"],
            ["permissions", "grant"],
            ["screen"],
            ["screen", "--json"],
            ["screen", "list", "--json"],
            ["see", "--mode", "screen", "--json"],
            ["see", "--app", "Safari", "--no-remote", "--json"],
            ["verify", "--app", "Safari", "--window-exists", "--json"],
            ["list", "--json"],
            ["app", "list", "--json"],
            ["window", "list", "--app", "Safari", "--json"],
            ["space", "list", "--json"],
            ["dock", "list", "--json"],
            ["menubar", "list", "--json"],
            ["menu", "list", "--app", "Safari", "--json"],
            ["dialog", "list", "--json"],
            ["capture", "live", "--json"],
            ["bridge", "status", "--json"],
            ["clipboard", "status", "--json"],
            ["tools"],
            ["learn"],
            ["--version"],
            ["--help"],
        ]
        for args in allowed {
            XCTAssertNoThrow(
                try CTOPeekabooBridge.validate(args: args, mode: .viewOnly),
                "Expected viewOnly to allow \(args)"
            )
        }
    }

    func testViewOnlyRejectsMutatingAndActionCommands() {
        let rejected: [[String]] = [
            [],
            [""],
            ["   "],
            ["click", "--on", "B1"],
            ["type", "hello"],
            ["press", "return"],
            ["drag", "--from", "0,0", "--to", "10,10"],
            ["scroll", "--direction", "down"],
            ["move", "--x", "10", "--y", "10"],
            ["action", "--on", "B1"],
            ["hotkey", "cmd+q"],
            ["paste", "secret"],
            ["select-text", "abc"],
            ["set-value", "abc"],
            ["menu"],
            ["menu", "click", "--app", "Safari", "--item", "Quit"],
            ["dialog"],
            ["dialog", "click", "--button", "OK"],
            ["dialog", "dismiss"],
            ["dialog", "input", "hello"],
            ["dialog", "file", "--path", "/tmp/a"],
            ["app"],
            ["app", "launch", "Safari"],
            ["app", "quit", "--app", "Safari"],
            ["app", "hide", "--app", "Safari"],
            ["app", "focus", "--app", "Safari"],
            ["app", "switch", "--to", "Safari"],
            ["app", "--json", "quit"],
            ["window"],
            ["window", "move", "--app", "Safari", "--x", "0", "--y", "0"],
            ["window", "close", "--app", "Safari"],
            ["window", "resize", "--app", "Safari", "--width", "800", "--height", "600"],
            ["window", "minimize", "--app", "Safari"],
            ["window", "focus", "--app", "Safari"],
            ["window", "set-bounds", "--app", "Safari", "--x", "0", "--y", "0", "--width", "500", "--height", "500"],
            ["space", "switch", "--index", "2"],
            ["dock", "launch", "Safari"],
            ["menubar", "click", "--item", "Wi-Fi"],
            ["permissions", "request", "screen-recording"],
            ["permissions", "--json", "request"],
            ["screen", "unknown"],
            ["see", "--mode", "screen", "--web-focus"],
            ["capture", "action", "--", "click"],
            ["clipboard", "set", "abc"],
            ["clipboard", "get"],
            ["daemon", "start"],
            ["clean"],
            ["config", "set"],
            ["--no-remote", "click", "--on", "B1"],
        ]
        for args in rejected {
            XCTAssertThrowsError(
                try CTOPeekabooBridge.validate(args: args, mode: .viewOnly),
                "Expected viewOnly to reject \(args)"
            ) { error in
                guard let peekabooError = error as? CTOPeekabooError else {
                    XCTFail("Unexpected error type for \(args): \(error)")
                    return
                }
                if args.isEmpty || args.first?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                    XCTAssertEqual(peekabooError, .missingArguments)
                } else {
                    if case .actionNotAllowedInViewOnly = peekabooError {
                        // expected
                    } else {
                        XCTFail("Expected actionNotAllowedInViewOnly for \(args), got \(peekabooError)")
                    }
                }
            }
        }
    }

    func testControlModeAllowsObservationAndActions() throws {
        let allowed: [[String]] = [
            ["permissions", "--json"],
            ["see", "--mode", "screen", "--json"],
            ["app", "list", "--json"],
            ["click", "--on", "B1", "--json"],
            ["type", "hello", "--app", "TextEdit"],
            ["press", "return"],
            ["drag", "--from", "10,10", "--to", "50,50"],
            ["scroll", "--direction", "down"],
            ["menu", "click", "--app", "Safari", "--item", "New Window"],
            ["dialog", "click", "--button", "OK"],
            ["app", "launch", "Safari"],
            ["window", "move", "--app", "Safari", "--x", "100", "--y", "100"],
        ]
        for args in allowed {
            XCTAssertNoThrow(
                try CTOPeekabooBridge.validate(args: args, mode: .control),
                "Expected control mode to allow \(args)"
            )
        }
        XCTAssertThrowsError(try CTOPeekabooBridge.validate(args: [], mode: .control)) { error in
            XCTAssertEqual(error as? CTOPeekabooError, .missingArguments)
        }
    }

    // MARK: - --no-remote normalization

    func testNormalizedArgumentsAppendsNoRemoteWithoutDuplication() {
        XCTAssertEqual(
            CTOPeekabooBridge.normalizedArguments(["see", "--mode", "screen", "--json"]),
            ["see", "--mode", "screen", "--json", "--no-remote"]
        )
        XCTAssertEqual(
            CTOPeekabooBridge.normalizedArguments(["see", "--mode", "screen", "--no-remote", "--json"]),
            ["see", "--mode", "screen", "--no-remote", "--json"]
        )
        XCTAssertEqual(
            CTOPeekabooBridge.normalizedArguments(["see", "--no-remote", "--json", "--no-remote"]),
            ["see", "--no-remote", "--json"]
        )
        XCTAssertEqual(
            CTOPeekabooBridge.normalizedArguments(["see", "--json", "--", "literal"]),
            ["see", "--json", "--no-remote", "--", "literal"]
        )
    }

    // MARK: - Execution & binary/timeout errors

    func testRunThrowsBinaryNotFoundWhenPeekabooIsMissing() {
        let missing = CTOPeekabooStatus(
            executablePath: nil,
            screenRecordingGranted: true,
            accessibilityGranted: true
        )
        XCTAssertThrowsError(
            try CTOPeekabooBridge.run(
                args: ["permissions", "--json"],
                mode: .viewOnly,
                statusProvider: { missing }
            )
        ) { error in
            XCTAssertEqual(error as? CTOPeekabooError, .binaryNotFound)
        }
    }

    func testRunExecutesBinaryWithNormalizedArgsAndReturnsStructuredOutput() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termia-peekaboo-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("fake-peekaboo")
        let body = """
        #!/bin/sh
        printf 'args:%s\\n' "$*"
        printf 'warn-line\\n' >&2
        exit 0
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let status = CTOPeekabooStatus(
            executablePath: script.path,
            screenRecordingGranted: true,
            accessibilityGranted: false
        )
        let execution = try CTOPeekabooBridge.run(
            args: ["see", "--mode", "screen", "--json"],
            mode: .viewOnly,
            workingDirectory: dir.path,
            statusProvider: { status }
        )
        XCTAssertEqual(execution.exitCode, 0)
        XCTAssertEqual(execution.arguments, ["see", "--mode", "screen", "--json", "--no-remote"])
        XCTAssertEqual(execution.stdout, "args:see --mode screen --json --no-remote\n")
        XCTAssertEqual(execution.stderr, "warn-line\n")

        let tabID = UUID()
        let dict = execution.toControlDictionary(tabID: tabID)
        XCTAssertEqual(dict["tab_id"] as? String, tabID.uuidString)
        XCTAssertEqual(dict["mode"] as? String, "viewOnly")
        XCTAssertEqual(dict["exit_code"] as? Int, 0)
        XCTAssertEqual(dict["stdout"] as? String, "args:see --mode screen --json --no-remote\n")
        XCTAssertEqual(dict["stderr"] as? String, "warn-line\n")
        let permissions = try XCTUnwrap(dict["permissions"] as? [String: Any])
        XCTAssertEqual(permissions["screen_recording"] as? Bool, true)
        XCTAssertEqual(permissions["accessibility"] as? Bool, false)
        XCTAssertEqual(permissions["missing"] as? [String], ["accessibility"])
        XCTAssertTrue((permissions["diagnostic"] as? String)?.contains("Accessibilité") == true)
    }

    func testRunEnforcesTimeout() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termia-peekaboo-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let script = dir.appendingPathComponent("slow-peekaboo")
        try "#!/bin/sh\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let status = CTOPeekabooStatus(
            executablePath: script.path,
            screenRecordingGranted: true,
            accessibilityGranted: true
        )
        XCTAssertThrowsError(
            try CTOPeekabooBridge.run(
                args: ["see", "--json"],
                mode: .viewOnly,
                timeout: 0.2,
                statusProvider: { status }
            )
        ) { error in
            if case .timedOut = error as? CTOPeekabooError {
                // expected
            } else {
                XCTFail("Expected timedOut error, got \(error)")
            }
        }
    }

    // MARK: - Screen access directive & diagnostics

    func testScreenAccessDirectiveUsesMimpliCTOPeekabooRPCWithTabID() throws {
        let tabID = UUID()
        let readyStatus = CTOPeekabooStatus(
            executablePath: "/opt/homebrew/bin/peekaboo",
            screenRecordingGranted: true,
            accessibilityGranted: true
        )

        XCTAssertNil(CTOPromptBuilder.screenAccessDirective(mode: .off, tabID: tabID, peekabooStatus: readyStatus))

        let viewOnly = try XCTUnwrap(
            CTOPromptBuilder.screenAccessDirective(mode: .viewOnly, tabID: tabID, peekabooStatus: readyStatus)
        )
        XCTAssertTrue(viewOnly.contains("LECTURE SEULE"))
        XCTAssertTrue(viewOnly.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(viewOnly.contains(tabID.uuidString))
        XCTAssertTrue(viewOnly.contains(#""args":["see","--mode","screen","--json"]"#))
        XCTAssertTrue(viewOnly.contains("n’invoque pas `peekaboo` directement"))
        XCTAssertFalse(viewOnly.contains("diagnostic Termiable"))

        let control = try XCTUnwrap(
            CTOPromptBuilder.screenAccessDirective(mode: .control, tabID: tabID, peekabooStatus: readyStatus)
        )
        XCTAssertTrue(control.contains("VOIR + CONTRÔLER"))
        XCTAssertTrue(control.contains("mimpli call cto_peekaboo"))
        XCTAssertTrue(control.contains(tabID.uuidString))
        XCTAssertTrue(control.contains(#""args":["click","--on","<element_id>","--json"]"#))
        XCTAssertTrue(control.contains("déplace automatiquement le curseur"))
        XCTAssertFalse(control.contains("diagnostic Termiable"))

        let missingPerms = CTOPeekabooStatus(
            executablePath: "/opt/homebrew/bin/peekaboo",
            screenRecordingGranted: false,
            accessibilityGranted: false
        )
        let withDiag = try XCTUnwrap(
            CTOPromptBuilder.screenAccessDirective(mode: .viewOnly, tabID: tabID, peekabooStatus: missingPerms)
        )
        XCTAssertTrue(withDiag.contains("diagnostic Termiable"))
        XCTAssertTrue(withDiag.contains("Enregistrement de l’écran"))
        XCTAssertTrue(withDiag.contains("Accessibilité"))
    }

    @MainActor func testScreenAccessSectionShowsMissingPermissionsInViewOnlyAndControl() {
        _ = NSApplication.shared
        let missingBoth = CTOPeekabooStatus(
            executablePath: "/opt/homebrew/bin/peekaboo",
            screenRecordingGranted: false,
            accessibilityGranted: false
        )
        let offController = CTOScreenAccessController(mode: .off, status: missingBoth)
        _ = offController.view
        XCTAssertTrue(offController.installRow.isHidden)
        XCTAssertTrue(offController.screenRow.isHidden)
        XCTAssertTrue(offController.accessibilityRow.isHidden)

        let viewOnlyController = CTOScreenAccessController(mode: .viewOnly, status: missingBoth)
        _ = viewOnlyController.view
        XCTAssertTrue(viewOnlyController.installRow.isHidden)
        XCTAssertFalse(viewOnlyController.screenRow.isHidden)
        XCTAssertFalse(viewOnlyController.accessibilityRow.isHidden)

        let allReady = CTOPeekabooStatus(
            executablePath: "/opt/homebrew/bin/peekaboo",
            screenRecordingGranted: true,
            accessibilityGranted: true
        )
        let readyController = CTOScreenAccessController(mode: .control, status: allReady)
        _ = readyController.view
        XCTAssertTrue(readyController.installRow.isHidden)
        XCTAssertTrue(readyController.screenRow.isHidden)
        XCTAssertTrue(readyController.accessibilityRow.isHidden)
    }

    // MARK: - Visible foreground cursor movement

    func testExecutionPlanAnimatesMoveVisiblyInForeground() {
        let basic = CTOPeekabooBridge.executionPlan(for: ["move", "--at", "400,300"], mode: .control)
        XCTAssertNil(basic.preMoveArguments)
        XCTAssertEqual(
            basic.primaryArguments,
            ["move", "--at", "400,300", "--foreground", "--smooth", "--duration", "280ms", "--no-remote"]
        )

        let customDuration = CTOPeekabooBridge.executionPlan(
            for: ["move", "--on", "B1", "--duration=600ms", "--foreground"],
            mode: .control
        )
        XCTAssertEqual(
            customDuration.primaryArguments,
            ["move", "--on", "B1", "--duration=600ms", "--foreground", "--smooth", "--no-remote"]
        )

        let linear = CTOPeekabooBridge.executionPlan(
            for: ["move", "--at", "100,200", "--profile", "linear"],
            mode: .control
        )
        XCTAssertFalse(linear.primaryArguments.contains("--smooth"))
        XCTAssertEqual(
            linear.primaryArguments,
            ["move", "--at", "100,200", "--profile", "linear", "--foreground", "--duration", "280ms", "--no-remote"]
        )
    }

    func testExecutionPlanPreMovesSmoothlyBeforeClickAndPreservesTargeting() {
        let byElement = CTOPeekabooBridge.executionPlan(
            for: ["click", "--on", "B1", "--app", "Safari", "--json"],
            mode: .control
        )
        XCTAssertEqual(
            byElement.preMoveArguments,
            ["move", "--on", "B1", "--app", "Safari", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        XCTAssertEqual(
            byElement.primaryArguments,
            ["click", "--on", "B1", "--app", "Safari", "--json", "--foreground", "--no-remote"]
        )

        let byWindowAt = CTOPeekabooBridge.executionPlan(
            for: ["click", "--window-id", "42", "--at", "120,240", "--double"],
            mode: .control
        )
        XCTAssertEqual(
            byWindowAt.preMoveArguments,
            ["move", "--at", "120,240", "--window-id", "42", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        XCTAssertEqual(
            byWindowAt.primaryArguments,
            ["click", "--window-id", "42", "--at", "120,240", "--double", "--foreground", "--no-remote"]
        )

        let byQuery = CTOPeekabooBridge.executionPlan(
            for: ["click", "Valider", "--app", "Safari"],
            mode: .control
        )
        XCTAssertNil(byQuery.preMoveArguments)
        XCTAssertEqual(
            byQuery.primaryArguments,
            ["click", "Valider", "--app", "Safari", "--foreground", "--no-remote"]
        )

        // Background snapshot-window coordinates without target selector or --global are kept untouched.
        let snapshotRelative = CTOPeekabooBridge.executionPlan(
            for: ["click", "--at", "20,40", "--snapshot", "SNAP1"],
            mode: .control
        )
        XCTAssertNil(snapshotRelative.preMoveArguments)
        XCTAssertEqual(
            snapshotRelative.primaryArguments,
            ["click", "--at", "20,40", "--snapshot", "SNAP1", "--no-remote"]
        )

        let help = CTOPeekabooBridge.executionPlan(for: ["click", "--help"], mode: .control)
        XCTAssertNil(help.preMoveArguments)
        XCTAssertEqual(help.primaryArguments, ["click", "--help", "--no-remote"])
    }

    func testExecutionPlanPreMovesAndSmoothesDragAndScroll() {
        let dragByID = CTOPeekabooBridge.executionPlan(
            for: ["drag", "--from", "B1", "--to", "B2", "--snapshot", "SNAP1", "--json"],
            mode: .control
        )
        XCTAssertEqual(
            dragByID.preMoveArguments,
            ["move", "--on", "B1", "--snapshot", "SNAP1", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        XCTAssertEqual(
            dragByID.primaryArguments,
            ["drag", "--from", "B1", "--to", "B2", "--snapshot", "SNAP1", "--json", "--foreground", "--profile", "human", "--duration", "450ms", "--no-remote"]
        )

        let dragByCoords = CTOPeekabooBridge.executionPlan(
            for: ["drag", "--from=100,200", "--to=400,300", "--profile", "linear", "--duration", "1s"],
            mode: .control
        )
        XCTAssertEqual(
            dragByCoords.preMoveArguments,
            ["move", "--at", "100,200", "--global", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        XCTAssertEqual(
            dragByCoords.primaryArguments,
            ["drag", "--from=100,200", "--to=400,300", "--profile", "linear", "--duration", "1s", "--foreground", "--no-remote"]
        )

        let scrollTargeted = CTOPeekabooBridge.executionPlan(
            for: ["scroll", "--direction", "down", "--amount", "5", "--on", "B9", "--json"],
            mode: .control
        )
        XCTAssertEqual(
            scrollTargeted.preMoveArguments,
            ["move", "--on", "B9", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        XCTAssertEqual(
            scrollTargeted.primaryArguments,
            ["scroll", "--direction", "down", "--amount", "5", "--on", "B9", "--json", "--foreground", "--smooth", "--no-remote"]
        )

        let scrollUntargeted = CTOPeekabooBridge.executionPlan(
            for: ["scroll", "--direction", "up", "--amount", "3"],
            mode: .control
        )
        XCTAssertNil(scrollUntargeted.preMoveArguments)
        XCTAssertEqual(
            scrollUntargeted.primaryArguments,
            ["scroll", "--direction", "up", "--amount", "3", "--foreground", "--smooth", "--no-remote"]
        )

        // Read-only commands and viewOnly mode are never altered with foreground cursor flags.
        let viewOnlySee = CTOPeekabooBridge.executionPlan(
            for: ["see", "--mode", "screen", "--json"],
            mode: .viewOnly
        )
        XCTAssertNil(viewOnlySee.preMoveArguments)
        XCTAssertEqual(viewOnlySee.primaryArguments, ["see", "--mode", "screen", "--json", "--no-remote"])
    }

    func testRunExecutesPreMoveBeforeClickAndSurvivesPreMoveFailure() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termia-peekaboo-premove-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logFile = dir.appendingPathComponent("invocations.log")
        let script = dir.appendingPathComponent("fake-peekaboo")
        let body = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(logFile.path)"
        if [ "$1" = "move" ] && [ "$FAIL_PREMOVE" = "1" ]; then
            echo "move failed" >&2
            exit 1
        fi
        printf '{"ok":true,"cmd":"%s"}\\n' "$1"
        exit 0
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let status = CTOPeekabooStatus(
            executablePath: script.path,
            screenRecordingGranted: true,
            accessibilityGranted: true
        )

        let execution = try CTOPeekabooBridge.run(
            args: ["click", "--on", "B1", "--json"],
            mode: .control,
            workingDirectory: dir.path,
            statusProvider: { status }
        )
        XCTAssertEqual(execution.exitCode, 0)
        XCTAssertEqual(execution.stdout, "{\"ok\":true,\"cmd\":\"click\"}\n")
        XCTAssertEqual(
            execution.preMoveArguments,
            ["move", "--on", "B1", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )
        let lines = try String(contentsOf: logFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines, [
            "move --on B1 --smooth --duration 280ms --foreground --no-remote",
            "click --on B1 --json --foreground --no-remote",
        ])

        let dict = execution.toControlDictionary(tabID: UUID())
        XCTAssertEqual(
            dict["pre_move_args"] as? [String],
            ["move", "--on", "B1", "--smooth", "--duration", "280ms", "--foreground", "--no-remote"]
        )

        // Even if the best-effort pre-move fails, the primary click still executes and succeeds.
        try "".write(to: logFile, atomically: true, encoding: .utf8)
        setenv("FAIL_PREMOVE", "1", 1)
        defer { unsetenv("FAIL_PREMOVE") }

        let resilient = try CTOPeekabooBridge.run(
            args: ["click", "--on", "B2", "--json"],
            mode: .control,
            workingDirectory: dir.path,
            statusProvider: { status }
        )
        XCTAssertEqual(resilient.exitCode, 0)
        XCTAssertEqual(resilient.stdout, "{\"ok\":true,\"cmd\":\"click\"}\n")
        let resilientLines = try String(contentsOf: logFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(resilientLines.count, 2)
        XCTAssertTrue(resilientLines[0].hasPrefix("move --on B2"))
        XCTAssertTrue(resilientLines[1].hasPrefix("click --on B2"))
    }
}
