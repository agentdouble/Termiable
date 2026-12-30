import AppKit
import XCTest
@testable import RemoteSSH

final class WindowsRemoteSSHTests: XCTestCase {
    override func tearDown() {
        RemoteExecution.clearCachedPlatform()
        super.tearDown()
    }

    // MARK: - Path validation & manipulation

    func testFolderPathAcceptsPOSIXAndWindowsPathsAndRejectsInvalidOnes() throws {
        let validPaths = [
            "/",
            "/home/user/projects",
            "~",
            "~/Projects",
            "~\\Projects",
            "C:\\",
            "C:/",
            "C:\\Users\\rekta",
            "C:\\Users\\rekta\\Projects",
            "C:/Users/rekta/Projects",
            "d:\\work\\app",
            "%USERPROFILE%",
            "%USERPROFILE%\\Projects",
            "%LOCALAPPDATA%/Termiable",
            "\\\\fileserver\\share",
            "\\\\fileserver\\share\\Projects",
        ]
        for path in validPaths {
            XCTAssertEqual(try SSHConnection.folderPath("  \(path)  "), path, "Expected valid path: \(path)")
        }

        let invalidPaths = [
            "",
            "   ",
            "relative/path",
            "Projects\\app",
            "C:",
            "C:relative",
            "1:\\bad-drive",
            "%1BAD%\\dir",
            "%BAD VAR%\\dir",
            "%%\\dir",
            "\\\\serveronly",
            "\\\\server\\",
            "C:\\Users\\bad\npath",
            "C:\\Users\\bad\0path",
        ]
        for path in invalidPaths {
            XCTAssertThrowsError(try SSHConnection.folderPath(path), "Expected invalid path to throw: \(path)") { error in
                XCTAssertTrue(error.localizedDescription.contains("Saisissez un chemin distant absolu"))
                XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailure(error))
            }
        }
    }

    func testWindowsPathDetectionParentAndLastComponent() {
        XCTAssertTrue(RemotePath.isWindowsPath("C:\\Users\\rekta"))
        XCTAssertTrue(RemotePath.isWindowsPath("C:/Users/rekta"))
        XCTAssertTrue(RemotePath.isWindowsPath("%USERPROFILE%"))
        XCTAssertTrue(RemotePath.isWindowsPath("%USERPROFILE%\\Projects"))
        XCTAssertTrue(RemotePath.isWindowsPath("~\\Projects"))
        XCTAssertTrue(RemotePath.isWindowsPath("\\\\server\\share\\dir"))

        XCTAssertFalse(RemotePath.isWindowsPath("/home/user/projects"))
        XCTAssertFalse(RemotePath.isWindowsPath("~"))
        XCTAssertFalse(RemotePath.isWindowsPath("~/Projects"))

        XCTAssertEqual(RemotePath.parent(of: "C:\\Users\\rekta\\Projects"), "C:\\Users\\rekta")
        XCTAssertEqual(RemotePath.parent(of: "C:\\Users\\rekta\\"), "C:\\Users")
        XCTAssertEqual(RemotePath.parent(of: "C:\\Users"), "C:\\")
        XCTAssertEqual(RemotePath.parent(of: "C:\\"), "C:\\")
        XCTAssertEqual(RemotePath.parent(of: "C:/Users/rekta"), "C:/Users")
        XCTAssertEqual(RemotePath.parent(of: "C:/Users"), "C:/")
        XCTAssertEqual(RemotePath.parent(of: "C:/"), "C:/")
        XCTAssertEqual(RemotePath.parent(of: "\\\\server\\share\\sub\\dir"), "\\\\server\\share\\sub")
        XCTAssertEqual(RemotePath.parent(of: "\\\\server\\share"), "\\\\server\\share")
        XCTAssertEqual(RemotePath.parent(of: "%USERPROFILE%\\Projects"), "%USERPROFILE%")
        XCTAssertEqual(RemotePath.parent(of: "~/Projects/app"), "~/Projects")
        XCTAssertEqual(RemotePath.parent(of: "~\\Projects\\app"), "~\\Projects")
        XCTAssertEqual(RemotePath.parent(of: "/home/user/app"), "/home/user")
        XCTAssertEqual(RemotePath.parent(of: "/"), "/")

        XCTAssertEqual(RemotePath.lastComponent(of: "C:\\Users\\rekta\\Projects\\MyApp"), "MyApp")
        XCTAssertEqual(RemotePath.lastComponent(of: "C:\\Users\\rekta\\Projects\\MyApp\\"), "MyApp")
        XCTAssertEqual(RemotePath.lastComponent(of: "C:\\"), "C:\\")
        XCTAssertEqual(RemotePath.lastComponent(of: "\\\\server\\share\\Repo"), "Repo")
        XCTAssertEqual(RemotePath.lastComponent(of: "/home/user/MyApp"), "MyApp")
        XCTAssertEqual(RemotePath.lastComponent(of: "/home/user/MyApp//"), "MyApp")
        XCTAssertEqual(RemotePath.lastComponent(of: "/"), "/")
        XCTAssertEqual(RemotePath.lastComponent(of: "MyApp"), "MyApp")

        // macOS takes milliseconds to look `/home/…` up: naming remote projects must not touch the disk.
        let start = ProcessInfo.processInfo.systemUptime
        for index in 0..<500 { _ = RemotePath.lastComponent(of: "/home/user/projet-\(index)") }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.5)

        XCTAssertTrue(RemotePath.contains(parent: "C:\\Users\\rekta\\Projects\\Jeu1", child: "C:\\Users\\rekta\\Projects\\Jeu1"))
        XCTAssertTrue(RemotePath.contains(parent: "C:\\Users\\rekta\\Projects\\Jeu1", child: "c:\\users\\rekta\\projects\\jeu1\\Assets"))
        XCTAssertTrue(RemotePath.contains(parent: "C:\\Users\\rekta\\Projects\\Jeu1\\", child: "C:/Users/rekta/Projects/Jeu1/GDD.md"))
        XCTAssertFalse(RemotePath.contains(parent: "C:\\Users\\rekta\\Projects\\Jeu1", child: "C:\\Users\\rekta\\Projects\\Jeu10"))
        XCTAssertFalse(RemotePath.contains(parent: "C:\\Users\\rekta\\Projects\\Jeu1", child: "C:\\Users\\rekta\\Projects\\Jeu1\\..\\Other"))
        XCTAssertTrue(RemotePath.contains(parent: "/home/agentia/Projects/formable", child: "/home/agentia/Projects/formable/frontend"))
        XCTAssertFalse(RemotePath.contains(parent: "/home/agentia/Projects/formable", child: "/home/agentia/Projects/formable2"))
        XCTAssertFalse(RemotePath.contains(parent: "/home/agentia/Projects/formable", child: "/home/agentia/Projects/formable/../secret"))
    }

    func testFolderNameValidationForWindowsAndPOSIX() throws {
        XCTAssertNoThrow(try RemotePath.validateFolderName("Projet éàç", windows: true))
        XCTAssertNoThrow(try RemotePath.validateFolderName("my-app_2", windows: true))

        for bad in ["", ".", "..", "a/b", "a\\b", "bad\nname"] {
            XCTAssertThrowsError(try RemotePath.validateFolderName(bad, windows: false), bad)
            XCTAssertThrowsError(try RemotePath.validateFolderName(bad, windows: true), bad)
        }

        for windowsBad in ["a:b", "a*b", "a?b", "a\"b", "a<b", "a>b", "a|b", "trailing.", "trailing "] {
            XCTAssertThrowsError(try RemotePath.validateFolderName(windowsBad, windows: true), windowsBad)
        }
    }

    // MARK: - SSHConnection platform serialization & detection

    func testSSHConnectionPlatformDefaultsToAutoAndRoundTrips() throws {
        let legacyJSON = """
        {"id":"11111111-2222-3333-4444-555555555555","name":"Windows","host":"windows","user":"","port":22,"identityFile":"","projectsRoot":"C:\\\\Users\\\\rekta\\\\Projects"}
        """
        let decodedLegacy = try JSONDecoder().decode(SSHConnection.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.platform, .auto)
        XCTAssertEqual(decodedLegacy.projectsRoot, "C:\\Users\\rekta\\Projects")
        let validatedLegacy = try decodedLegacy.validated()
        XCTAssertEqual(validatedLegacy.projectsRoot, "C:\\Users\\rekta\\Projects")

        let encodedAuto = String(decoding: try JSONEncoder().encode(decodedLegacy), as: UTF8.self)
        XCTAssertFalse(encodedAuto.contains("\"platform\""))

        let windowsConn = try SSHConnection(
            name: "WinPC",
            host: "windows",
            projectsRoot: "%USERPROFILE%\\Projects",
            platform: .windows
        ).validated()
        let encodedWin = try JSONEncoder().encode(windowsConn)
        let decodedWin = try JSONDecoder().decode(SSHConnection.self, from: encodedWin)
        XCTAssertEqual(decodedWin.platform, .windows)
        XCTAssertEqual(decodedWin.projectsRoot, "%USERPROFILE%\\Projects")
    }

    func testPlatformDetectionParsingAndResolutionPrecedence() {
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: "%OS%\r\nWindows_NT\r\n"), .windows)
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: "Windows_NT $env:OS\r\n"), .windows)
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: "windows_nt\n"), .windows)
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: "%OS% :OS\n"), .posix)
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: "%OS% \n"), .posix)
        XCTAssertEqual(RemoteExecution.parseDetectedPlatform(from: ""), .posix)

        let autoDefault = SSHConnection(name: "Box", host: "box.invalid", projectsRoot: "~/Projects", platform: .auto)
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: autoDefault), .posix)
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: autoDefault, directory: "C:\\Users\\rekta"), .windows)

        RemoteExecution.cachePlatform(.windows, for: autoDefault)
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: autoDefault), .windows)

        var explicitPOSIX = autoDefault
        explicitPOSIX.platform = .posix
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: explicitPOSIX), .posix)

        RemoteExecution.clearCachedPlatform(for: autoDefault)
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: autoDefault), .posix)

        let autoWindowsRoot = SSHConnection(name: "Win", host: "win.invalid", projectsRoot: "C:\\Users\\rekta", platform: .auto)
        XCTAssertEqual(RemoteExecution.effectivePlatform(for: autoWindowsRoot), .windows)
    }

    // MARK: - PowerShell vs POSIX command generation

    func testPowerShellVsPOSIXCommandBuilders() throws {
        // Probe
        let winProbe = RemoteExecution.probeCommand(platform: .windows)
        XCTAssertTrue(winProbe.hasPrefix("powershell.exe -NoProfile -NonInteractive -EncodedCommand "))
        XCTAssertFalse(winProbe.contains("export PATH"))
        XCTAssertFalse(winProbe.contains("tmux"))
        XCTAssertFalse(winProbe.contains("python3"))
        let decodedProbe = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(winProbe))
        XCTAssertTrue(decodedProbe.contains("$ProgressPreference = 'SilentlyContinue'"))
        XCTAssertTrue(decodedProbe.contains("[System.Text.UTF8Encoding]::new($false)"))
        XCTAssertTrue(decodedProbe.contains("$env:COMPUTERNAME"))

        let posixProbe = RemoteExecution.probeCommand(platform: .posix)
        XCTAssertTrue(posixProbe.contains("hostname"))
        XCTAssertTrue(posixProbe.contains("tmux"))
        XCTAssertTrue(posixProbe.contains("python3"))

        // Folder listing with injection characters & Unicode
        let trickyPath = "C:\\Users\\rekta\\Projet ' $(whoami) `id` ; éàç"
        let winFolders = try RemoteExecution.foldersCommand(at: trickyPath, platform: .windows)
        XCTAssertTrue(winFolders.hasPrefix("powershell.exe -NoProfile -NonInteractive -EncodedCommand "))
        XCTAssertFalse(winFolders.contains("$(whoami)"))
        XCTAssertFalse(winFolders.contains("python3"))
        let decodedFolders = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(winFolders))
        XCTAssertTrue(decodedFolders.contains("Resolve-TermiaPath"))
        XCTAssertTrue(decodedFolders.contains("Get-ChildItem -LiteralPath $full -Directory"))
        XCTAssertTrue(decodedFolders.contains("ConvertTo-Json -Compress"))
        XCTAssertTrue(decodedFolders.contains(Data(trickyPath.utf8).base64EncodedString()))

        let posixFolders = try RemoteExecution.foldersCommand(at: "/srv/projects", platform: .posix)
        XCTAssertTrue(posixFolders.contains("python3"))

        // Folder creation
        let winCreate = try RemoteExecution.createFolderCommand(root: "%USERPROFILE%\\Projects", name: "App éàç", platform: .windows)
        let decodedCreate = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(winCreate))
        XCTAssertTrue(decodedCreate.contains("New-Item -ItemType Directory"))
        XCTAssertTrue(decodedCreate.contains(Data("App éàç".utf8).base64EncodedString()))
        XCTAssertThrowsError(try RemoteExecution.createFolderCommand(root: "C:\\Projects", name: "bad:name", platform: .windows))

        // Worktree creation on Windows uses native git without python3
        let projectID = UUID()
        let sessionID = UUID()
        let winWorktree = RemoteExecution.createWorktreeCommand(
            projectPath: "C:\\Users\\rekta\\Projects\\termia",
            projectID: projectID,
            sessionID: sessionID,
            platform: .windows
        )
        let decodedWorktree = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(winWorktree))
        XCTAssertTrue(decodedWorktree.contains("worktree"))
        XCTAssertTrue(decodedWorktree.contains(sessionID.uuidString.lowercased()))
        XCTAssertFalse(decodedWorktree.contains("python3"))

        // PowerShell 5.1 treats typographic curly single quotes (‘ ’ ‚ ‛) as string delimiters;
        // ensure no generated script contains raw curly quotes outside Base64 payloads.
        let curlyQuotes = CharacterSet(charactersIn: "\u{2018}\u{2019}\u{201A}\u{201B}")
        for script in [decodedProbe, decodedFolders, decodedCreate, decodedWorktree] {
            XCTAssertNil(script.rangeOfCharacter(from: curlyQuotes), "Curly quote found in PowerShell script: \(script)")
        }
    }

    func testCLIXMLStderrCleanupExtractsReadableError() {
        let clixml = """
        #< CLIXML
        <Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04"><S S="Error">Le dossier est introuvable._x000D__x000A_</S><S S="Error">Acc&egrave;s refus&eacute; &lt;C:\\secret&gt;</S></Objs>
        """
        let cleaned = WindowsRemoteShell.cleanStderr(clixml)
        XCTAssertTrue(cleaned.contains("Le dossier est introuvable."))
        XCTAssertTrue(cleaned.contains("<C:\\secret>"))
        XCTAssertFalse(cleaned.contains("#< CLIXML"))

        let progressOnly = """
        #< CLIXML
        <Objs Version="1.1.0.1"><Obj S="progress"><MS><AV>Préparation</AV></MS></Obj></Objs>
        """
        XCTAssertEqual(WindowsRemoteShell.cleanStderr(progressOnly), "")
        XCTAssertEqual(WindowsRemoteShell.cleanStderr("plain stderr\n"), "plain stderr")

        let mixed = "exec request failed on channel 0\n" + progressOnly
        XCTAssertEqual(WindowsRemoteShell.cleanStderr(mixed), "exec request failed on channel 0")
    }

    func testEncodedCommandCompressesLargeScriptsBelowWindowsLimitAndRoundTrips() throws {
        let small = WindowsRemoteShell.encodedCommand("[Console]::Out.WriteLine('ok')")
        let smallRawPayload = try XCTUnwrap(small.components(separatedBy: "-EncodedCommand ").last)
        let smallDecodedRaw = String(data: try XCTUnwrap(Data(base64Encoded: smallRawPayload)), encoding: .utf16LittleEndian)
        XCTAssertFalse(smallDecodedRaw?.contains("DeflateStream") == true)

        let body = (0..<120).map { "Write-Output 'ligne numéro \($0) avec accents éàç'" }.joined(separator: "\n")
        let large = WindowsRemoteShell.encodedCommand(body)
        XCTAssertLessThanOrEqual(
            large.count,
            WindowsRemoteShell.maxCommandLength,
            "Large PowerShell commands must compress below Windows cmd.exe/CreateProcess limits (got \(large.count))"
        )
        let rawPayload = try XCTUnwrap(large.components(separatedBy: "-EncodedCommand ").last)
        let rawBootstrap = try XCTUnwrap(String(data: try XCTUnwrap(Data(base64Encoded: rawPayload)), encoding: .utf16LittleEndian))
        XCTAssertTrue(rawBootstrap.contains("DeflateStream"))

        let roundTripped = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(large))
        XCTAssertTrue(roundTripped.contains(WindowsRemoteShell.utf8Header))
        XCTAssertTrue(roundTripped.contains("ligne numéro 0 avec accents éàç"))
        XCTAssertTrue(roundTripped.contains("ligne numéro 119 avec accents éàç"))
    }

    func testExecRequestFailedIsClassifiedAsPermanentFailure() {
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailureMessage("exec request failed on channel 0"))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("exec request failed on channel 0")))
    }

    // MARK: - Windows JSON folder parsing

    func testDecodeWindowsRemoteFolderJSONWithBOMCRLFAndUnicode() throws {
        let json = "\u{FEFF}{\"path\":\"C:\\\\Users\\\\rekta\\\\Projets\",\"directories\":[{\"name\":\"Développement\",\"path\":\"C:\\\\Users\\\\rekta\\\\Projets\\\\Développement\"},{\"name\":\"termia\",\"path\":\"C:\\\\Users\\\\rekta\\\\Projets\\\\termia\"}]}\r\n"
        let folder = try RemoteExecution.decodeRemoteFolder(from: Data(json.utf8))
        XCTAssertEqual(folder.path, "C:\\Users\\rekta\\Projets")
        XCTAssertEqual(folder.directories.count, 2)
        XCTAssertEqual(folder.directories[0].name, "Développement")
        XCTAssertEqual(folder.directories[0].path, "C:\\Users\\rekta\\Projets\\Développement")
        XCTAssertEqual(folder.directories[1].name, "termia")
        XCTAssertEqual(folder.directories[1].path, "C:\\Users\\rekta\\Projets\\termia")

        let emptyJSON = "{\"path\":\"C:\\\\Empty\",\"directories\":[]}\r\n"
        let emptyFolder = try RemoteExecution.decodeRemoteFolder(from: Data(emptyJSON.utf8))
        XCTAssertEqual(emptyFolder.path, "C:\\Empty")
        XCTAssertTrue(emptyFolder.directories.isEmpty)
    }

    // MARK: - Interactive Windows terminal & picker navigation

    func testInteractiveTerminalCommandUsesPowerShellOnWindowsAndTmuxOnPOSIX() throws {
        let paneID = UUID()
        let winConnection = SSHConnection(
            name: "Windows",
            host: "windows",
            projectsRoot: "C:\\Users\\rekta\\Projects",
            platform: .windows
        )
        let winCmd = RemoteExecution.terminalCommand(
            for: winConnection,
            directory: "C:\\Users\\rekta\\Projects\\My App",
            paneID: paneID
        )
        XCTAssertTrue(winCmd.hasPrefix("powershell.exe -NoLogo -NoExit -EncodedCommand "))
        XCTAssertFalse(winCmd.contains("tmux"))
        XCTAssertFalse(winCmd.contains("session.sh"))
        XCTAssertFalse(winCmd.contains("export PATH"))

        let decodedWin = try XCTUnwrap(WindowsRemoteShell.decodeEncodedCommand(winCmd))
        XCTAssertTrue(decodedWin.contains("Set-Location -LiteralPath $target"))
        XCTAssertTrue(decodedWin.contains("Mimpli remote ready"))
        XCTAssertTrue(decodedWin.contains("function global:claude"))
        XCTAssertTrue(decodedWin.contains("function global:codex"))
        XCTAssertTrue(decodedWin.contains("function global:agy"))
        XCTAssertTrue(decodedWin.contains("7501;app=$appId"))
        let curlyQuotes = CharacterSet(charactersIn: "\u{2018}\u{2019}\u{201A}\u{201B}")
        XCTAssertNil(decodedWin.rangeOfCharacter(from: curlyQuotes))
        XCTAssertTrue(decodedWin.contains(Data("C:\\Users\\rekta\\Projects\\My App".utf8).base64EncodedString()))

        let posixConnection = SSHConnection(name: "Linux", host: "ovh3", platform: .posix)
        let posixCmd = RemoteExecution.terminalCommand(
            for: posixConnection,
            directory: "/home/ubuntu/app",
            paneID: paneID
        )
        XCTAssertTrue(posixCmd.contains("export PATH="))
        XCTAssertTrue(posixCmd.contains("session.sh"))
        XCTAssertTrue(posixCmd.contains(paneID.uuidString.lowercased()))

        // Windows terminate is a clean no-op and terminalDirectory throws cleanly without invoking tmux/ssh.
        XCTAssertNoThrow(try RemoteExecution.terminate(winConnection, panes: [paneID]))
        XCTAssertThrowsError(try RemoteExecution.terminalDirectory(winConnection, paneID: paneID)) { error in
            XCTAssertEqual(error as? ProjectDirectories.Failure, .terminalDirectoryUnavailable)
        }
    }

    func testRemoteFolderPickerNavigatesWindowsParentDirectoriesCleanly() throws {
        _ = NSApplication.shared
        let winConnection = SSHConnection(
            name: "Windows",
            host: "windows.invalid",
            projectsRoot: "C:\\Users\\rekta\\Projects",
            platform: .windows
        )

        let lock = NSLock()
        var requestedPaths: [String] = []
        let picker = RemoteFolderPicker(connection: winConnection) { _, requested, _ in
            lock.lock()
            requestedPaths.append(requested)
            lock.unlock()
            return RemoteFolder(path: requested, directories: [
                RemoteFolder.Entry(name: "Sub", path: requested.hasSuffix("\\") ? "\(requested)Sub" : "\(requested)\\Sub"),
            ])
        }
        defer { picker.cancel() }

        let window = try XCTUnwrap(picker.window)
        let content = try XCTUnwrap(window.contentView)
        let upButton = try XCTUnwrap(
            descendants(content).compactMap { $0 as? NSButton }.first { $0.title == "↑" }
        )

        func waitForCount(_ expected: Int) {
            let deadline = Date().addingTimeInterval(2.0)
            while Date() < deadline {
                let count = lock.withLock { requestedPaths.count }
                if count >= expected { break }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        waitForCount(1)
        upButton.performClick(nil)
        waitForCount(2)
        upButton.performClick(nil)
        waitForCount(3)
        upButton.performClick(nil)
        waitForCount(4)
        upButton.performClick(nil)
        waitForCount(5)

        let recorded = lock.withLock { requestedPaths }
        XCTAssertEqual(recorded, [
            "C:\\Users\\rekta\\Projects",
            "C:\\Users\\rekta",
            "C:\\Users",
            "C:\\",
            "C:\\",
        ])
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }
}
