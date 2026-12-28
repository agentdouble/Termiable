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
        XCTAssertTrue(control.contains("curseur virtuel"))
        XCTAssertTrue(control.contains("sans déplacer la souris physique"))
        XCTAssertTrue(control.contains("n’ajoute pas `--foreground`"))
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

    // MARK: - Virtual cursor coordinate conversion & resolution

    func testCocoaCoordinateConversionHandlesPrimaryAndMultiMonitorTopLeft() {
        // Primary display 1512x982: top-left (0, 0) -> Cocoa (0, 982)
        XCTAssertEqual(
            CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: CGPoint(x: 0, y: 0), primaryScreenHeight: 982),
            NSPoint(x: 0, y: 982)
        )
        XCTAssertEqual(
            CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: CGPoint(x: 250, y: 300), primaryScreenHeight: 982),
            NSPoint(x: 250, y: 682)
        )
        XCTAssertEqual(
            CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: CGPoint(x: 0, y: 982), primaryScreenHeight: 982),
            NSPoint(x: 0, y: 0)
        )
        // Secondary display positioned above primary (negative CG Y) -> Cocoa Y > primaryScreenHeight
        XCTAssertEqual(
            CTOVirtualCursorOverlay.cocoaPoint(fromTopLeft: CGPoint(x: 640, y: -400), primaryScreenHeight: 982),
            NSPoint(x: 640, y: 1382)
        )
    }

    func testResolveTargetFromArgsAndSnapshotSupportsElementIDsAndRelativeBounds() throws {
        let snapshotsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("termia-peekaboo-snaps-\(UUID().uuidString)", isDirectory: true)
        let snapDir = snapshotsRoot.appendingPathComponent("ps1_test123", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: snapshotsRoot) }

        let snapshotJSON = """
        {
          "captureCoordinateContext": {
            "logical_bounds": [[200, 300], [800, 500]],
            "origin": "top_left"
          },
          "uiMap": {
            "elem_10": {
              "id": "elem_10",
              "elementId": "element_4",
              "frame": [[290, 330], [40, 20]]
            },
            "elem_20": {
              "id": "elem_20",
              "frame": [[500, 420], [100, 30]]
            }
          }
        }
        """
        try snapshotJSON.write(
            to: snapDir.appendingPathComponent("snapshot.json"),
            atomically: true,
            encoding: .utf8
        )

        // Resolve by uiMap key (`elem_10`) using implicit latest snapshot
        let byKey = CTOPeekabooBridge.resolveTarget(
            from: ["click", "--on", "elem_10", "--json"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(byKey, CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 310, y: 340)))

        // Resolve by alternate `elementId` (`element_4`) with explicit snapshot ID
        let byAltID = CTOPeekabooBridge.resolveTarget(
            from: ["click", "--on", "element_4", "--snapshot", "ps1_test123"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(byAltID, CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 310, y: 340)))

        // Background window-relative `--at` + `--snapshot` offsets by `logical_bounds.origin`
        let relativeAt = CTOPeekabooBridge.resolveTarget(
            from: ["click", "--at", "25,45", "--snapshot", "ps1_test123"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(relativeAt, CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 225, y: 345)))

        // Explicit `--global` keeps raw global coordinates
        let globalAt = CTOPeekabooBridge.resolveTarget(
            from: ["click", "--at", "25,45", "--snapshot", "ps1_test123", "--global"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(globalAt, CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 25, y: 45)))

        // Drag resolves start element + end coordinates
        let dragTarget = CTOPeekabooBridge.resolveTarget(
            from: ["drag", "--from", "elem_10", "--to", "620,480"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(
            dragTarget,
            CTOPeekabooPointerTarget(action: .drag, point: CGPoint(x: 310, y: 340), endPoint: CGPoint(x: 620, y: 480))
        )

        // Scroll resolves target + direction
        let scrollTarget = CTOPeekabooBridge.resolveTarget(
            from: ["scroll", "--direction", "down", "--amount", "5", "--on", "elem_20"],
            snapshotsDirectory: snapshotsRoot
        )
        XCTAssertEqual(
            scrollTarget,
            CTOPeekabooPointerTarget(action: .scroll, point: CGPoint(x: 550, y: 435), scrollDirection: "down")
        )
    }

    func testResolveTargetFromPeekabooJSONOutputExtractsLocationsAndBounds() {
        let clickOut = #"{"success":true,"data":{"clickLocation":{"x":412.5,"y":238}}}"#
        XCTAssertEqual(
            CTOPeekabooBridge.resolveTarget(fromJSONOutput: clickOut, action: .click),
            CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 412.5, y: 238))
        )

        let targetPointOut = #"{"success":true,"data":{"targetPoint":{"resolved":{"x":300,"y":400}}}}"#
        XCTAssertEqual(
            CTOPeekabooBridge.resolveTarget(fromJSONOutput: targetPointOut, action: .click),
            CTOPeekabooPointerTarget(action: .click, point: CGPoint(x: 300, y: 400))
        )

        let boundsOut = #"{"success":true,"data":{"bounds":[[100,200],[80,40]]}}"#
        XCTAssertEqual(
            CTOPeekabooBridge.resolveTarget(fromJSONOutput: boundsOut, action: .scroll, scrollDirection: "up"),
            CTOPeekabooPointerTarget(action: .scroll, point: CGPoint(x: 140, y: 220), scrollDirection: "up")
        )

        let dragOut = #"{"success":true,"data":{"fromLocation":{"x":120,"y":180},"endLocation":{"x":520,"y":360}}}"#
        XCTAssertEqual(
            CTOPeekabooBridge.resolveTarget(fromJSONOutput: dragOut, action: .drag),
            CTOPeekabooPointerTarget(action: .drag, point: CGPoint(x: 120, y: 180), endPoint: CGPoint(x: 520, y: 360))
        )
    }

    func testRunDoesNotForceForegroundOrPhysicalPreMoveAndDrivesVirtualCursor() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termia-peekaboo-vcursor-\(UUID().uuidString)", isDirectory: true)
        let snapDir = dir.appendingPathComponent("snaps/ps1_latest", isDirectory: true)
        try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try """
        {
          "uiMap": {
            "elem_7": { "id": "elem_7", "frame": [[100, 200], [60, 24]] }
          }
        }
        """.write(to: snapDir.appendingPathComponent("snapshot.json"), atomically: true, encoding: .utf8)

        let logFile = dir.appendingPathComponent("invocations.log")
        let script = dir.appendingPathComponent("fake-peekaboo")
        let body = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(logFile.path)"
        printf '{"success":true,"data":{"clickLocation":{"x":132,"y":214}}}\\n'
        exit 0
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let status = CTOPeekabooStatus(
            executablePath: script.path,
            screenRecordingGranted: true,
            accessibilityGranted: true
        )
        let presenter = RecordingVirtualCursorPresenter()

        // 1. Background `click --on elem_7 --json`: single Peekaboo call (no `--foreground`, no physical `move`),
        //    virtual cursor glides pre-action to snapshot center (130, 212) then ripples at confirmed (132, 214).
        let clickExec = try CTOPeekabooBridge.run(
            args: ["click", "--on", "elem_7", "--json"],
            mode: .control,
            workingDirectory: dir.path,
            statusProvider: { status },
            snapshotsDirectory: dir.appendingPathComponent("snaps"),
            virtualCursor: presenter
        )
        XCTAssertEqual(clickExec.exitCode, 0)
        XCTAssertEqual(clickExec.arguments, ["click", "--on", "elem_7", "--json", "--no-remote"])
        XCTAssertFalse(clickExec.arguments.contains("--foreground"))
        XCTAssertEqual(clickExec.virtualCursorPoint, CGPoint(x: 132, y: 214))

        let clickCalls = try String(contentsOf: logFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(clickCalls, ["click --on elem_7 --json --no-remote"])
        XCTAssertEqual(presenter.events, [
            CTOVirtualCursorEvent(action: .click, point: CGPoint(x: 130, y: 212), triggerEffect: false),
            CTOVirtualCursorEvent(action: .click, point: CGPoint(x: 132, y: 214), triggerEffect: true),
        ])

        // 2. `move --at 420,310` WITHOUT `--foreground`: purely virtual (0 Peekaboo invocations!), never moves real mouse.
        try "".write(to: logFile, atomically: true, encoding: .utf8)
        presenter.reset()

        let moveExec = try CTOPeekabooBridge.run(
            args: ["move", "--at", "420,310"],
            mode: .control,
            workingDirectory: dir.path,
            statusProvider: { status },
            snapshotsDirectory: dir.appendingPathComponent("snaps"),
            virtualCursor: presenter
        )
        XCTAssertEqual(moveExec.exitCode, 0)
        XCTAssertEqual(moveExec.virtualCursorPoint, CGPoint(x: 420, y: 310))
        XCTAssertTrue(moveExec.stdout.contains("\"virtual_cursor\":true"))
        let moveCalls = try String(contentsOf: logFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(moveCalls.isEmpty, "Virtual move without --foreground must not invoke physical Peekaboo move")
        XCTAssertEqual(presenter.events, [
            CTOVirtualCursorEvent(action: .move, point: CGPoint(x: 420, y: 310), triggerEffect: false),
        ])

        // 3. Explicit `move --at 420,310 --foreground` passes through to Peekaboo once when explicitly requested.
        presenter.reset()
        let fgMove = try CTOPeekabooBridge.run(
            args: ["move", "--at", "420,310", "--foreground"],
            mode: .control,
            workingDirectory: dir.path,
            statusProvider: { status },
            snapshotsDirectory: dir.appendingPathComponent("snaps"),
            virtualCursor: presenter
        )
        XCTAssertEqual(fgMove.exitCode, 0)
        XCTAssertEqual(fgMove.arguments, ["move", "--at", "420,310", "--foreground", "--no-remote"])
        let fgCalls = try String(contentsOf: logFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(fgCalls, ["move --at 420,310 --foreground --no-remote"])
    }

    @MainActor func testRenderVirtualCursorPreview() throws {
        guard let outputPath = ProcessInfo.processInfo.environment["CTO_VIRTUAL_CURSOR_PREVIEW_PATH"],
              !outputPath.isEmpty else {
            throw XCTSkip("CTO_VIRTUAL_CURSOR_PREVIEW_PATH absent.")
        }
        _ = NSApplication.shared
        let width: CGFloat = 560
        let height: CGFloat = 290
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        container.wantsLayer = true

        // Top half: light surface, bottom half: dark surface
        let lightBg = NSView(frame: NSRect(x: 0, y: height / 2, width: width, height: height / 2))
        lightBg.wantsLayer = true
        lightBg.layer?.backgroundColor = NSColor(calibratedWhite: 0.96, alpha: 1).cgColor
        container.addSubview(lightBg)

        let darkBg = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height / 2))
        darkBg.wantsLayer = true
        darkBg.layer?.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.12, blue: 0.15, alpha: 1).cgColor
        container.addSubview(darkBg)

        let cases: [(String, CTOVirtualCursorAction, CGFloat, String?)] = [
            ("Curseur CTO", .move, 0, nil),
            ("Clic (onde)", .click, 0.42, nil),
            ("Scroll (bas)", .scroll, 0.45, "down"),
            ("Drag (tracé)", .drag, 0.35, nil),
        ]
        let cellW = width / CGFloat(cases.count)
        for (rowIdx, isDark) in [(0, true), (1, false)] {
            let yBase = CGFloat(rowIdx) * (height / 2)
            for (colIdx, spec) in cases.enumerated() {
                let xBase = CGFloat(colIdx) * cellW
                if spec.1 == .drag {
                    let trail = CTOVirtualCursorDragTrailView(frame: NSRect(x: xBase, y: yBase + 22, width: cellW, height: CTOVirtualCursorView.canvasSize.height))
                    trail.startPoint = NSPoint(x: 24, y: 24)
                    trail.endPoint = NSPoint(x: cellW / 2, y: CTOVirtualCursorView.hotspotPoint.y)
                    container.addSubview(trail)
                }
                let cursor = CTOVirtualCursorView(frame: NSRect(
                    x: xBase + (cellW - CTOVirtualCursorView.canvasSize.width) / 2,
                    y: yBase + 22,
                    width: CTOVirtualCursorView.canvasSize.width,
                    height: CTOVirtualCursorView.canvasSize.height
                ))
                cursor.configurePreview(action: spec.1, effectProgress: spec.2, scrollDirection: spec.3)
                container.addSubview(cursor)

                let caption = NSTextField(labelWithString: "\(spec.0) · \(isDark ? "sombre" : "clair")")
                caption.font = .systemFont(ofSize: 10, weight: .medium)
                caption.textColor = isDark ? NSColor(calibratedWhite: 0.78, alpha: 1) : NSColor(calibratedWhite: 0.32, alpha: 1)
                caption.alignment = .center
                caption.frame = NSRect(x: xBase, y: yBase + 6, width: cellW, height: 16)
                container.addSubview(caption)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
        container.cacheDisplay(in: container.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let dest = URL(fileURLWithPath: outputPath)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: dest)
        window.contentView = nil
    }
}

private final class RecordingVirtualCursorPresenter: CTOVirtualCursorPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CTOVirtualCursorEvent] = []

    var events: [CTOVirtualCursorEvent] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func reset() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
    }

    func present(_ event: CTOVirtualCursorEvent) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }
}
