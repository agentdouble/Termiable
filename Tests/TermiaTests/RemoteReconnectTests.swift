import AppKit
import XCTest
@testable import Termia

final class RemoteReconnectTests: XCTestCase {
    func testPolicyBackoffAndErrorClassification() {
        let policy = RemoteReconnectPolicy()
        XCTAssertEqual(policy.delay(forAttempt: 0), 1)
        XCTAssertEqual(policy.delay(forAttempt: 1), 2)
        XCTAssertEqual(policy.delay(forAttempt: 2), 4)
        XCTAssertEqual(policy.delay(forAttempt: 3), 8)
        XCTAssertEqual(policy.delay(forAttempt: 4), 15)
        XCTAssertEqual(policy.delay(forAttempt: 5), 30)
        XCTAssertNil(policy.delay(forAttempt: 6))

        XCTAssertFalse(RemoteReconnectPolicy.shouldAutoReconnect(exitStatus: 0))
        XCTAssertTrue(RemoteReconnectPolicy.shouldAutoReconnect(exitStatus: 255 << 8))
        XCTAssertTrue(RemoteReconnectPolicy.shouldAutoReconnect(exitStatus: 15))

        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("Permission denied (publickey).")))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("Host key verification failed.")))
        XCTAssertTrue(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("Install tmux on this machine to use persistent sessions.")))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("The SSH request timed out. Check that the machine is online.")))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("ssh: connect to host 100.76.241.16 port 22: Operation timed out")))
        XCTAssertFalse(RemoteReconnectPolicy.isPermanentFailure(RemoteFailure("client_loop: send disconnect: Broken pipe")))
    }

    func testPrepareCoalescerDeduplicatesConcurrentProbesPerConnection() {
        let connection = SSHConnection(name: "ovh3", host: "100.76.241.16")
        let lock = NSLock()
        var prepareCalls = 0
        let coalescer = RemotePrepareCoalescer { _ in
            lock.lock()
            prepareCalls += 1
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
        }

        let first = expectation(description: "first waiter")
        let second = expectation(description: "second waiter")
        let third = expectation(description: "third waiter")

        coalescer.prepare(connection) { result in
            if case .success = result { first.fulfill() }
        }
        coalescer.prepare(connection) { result in
            if case .success = result { second.fulfill() }
        }
        coalescer.prepare(connection) { result in
            if case .success = result { third.fulfill() }
        }

        wait(for: [first, second, third], timeout: 5)
        XCTAssertEqual(prepareCalls, 1)
    }

    func testUnexpectedDisconnectAutoReconnectsPreservingPaneIdentity() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [0.05, 0.1], connectedResetThreshold: 5)
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in }

        var launches: [UUID] = []
        let reconnectedReady = expectation(description: "remote pane reconnected and ready")
        controller.launchRemoteTerminal = { pane, _, _ in
            launches.append(pane.id)
            if launches.count == 1 {
                try pane.terminal.launch(shell: "/bin/sh", directory: NSTemporaryDirectory(), arguments: ["-c", "exit 255"])
            } else {
                let previousOnTitle = pane.terminal.onTitle
                pane.terminal.onTitle = { title in
                    previousOnTitle?(title)
                    if title == "Mimpli remote ready" { reconnectedReady.fulfill() }
                }
                try pane.terminal.launch(
                    shell: "/bin/sh",
                    directory: NSTemporaryDirectory(),
                    arguments: ["-c", "printf '\\033]0;Mimpli remote ready\\007'; sleep 30"]
                )
            }
        }

        controller.loadProjects()
        wait(for: [reconnectedReady], timeout: 5)

        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(launches.count, 2)
        XCTAssertEqual(launches[0], launches[1])
        XCTAssertEqual(pane.id, record.id)
        XCTAssertEqual(pane.state, .running)
        XCTAssertTrue(pane.remoteConnected)
        XCTAssertEqual(pane.remoteReconnectAttempt, 0)
    }

    func testCleanExitDoesNotAutoReconnect() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [0.05, 0.05])
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in }

        var launches = 0
        controller.launchRemoteTerminal = { pane, _, _ in
            launches += 1
            try pane.terminal.launch(shell: "/bin/sh", directory: NSTemporaryDirectory(), arguments: ["-c", "exit 0"])
        }

        controller.loadProjects()
        pumpMainRunLoop(for: 0.35)

        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertTrue(pane.remoteReconnectSuppressed)
        XCTAssertNil(pane.remoteReconnectWork)
    }

    func testManualDisconnectCancelsPendingReconnectAndSuppressesAutoRetry() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [0.15, 0.15])

        let lock = NSLock()
        var prepareCalls = 0
        let firstFailed = expectation(description: "initial transient failure scheduled retry")
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in
            lock.lock()
            prepareCalls += 1
            let call = prepareCalls
            lock.unlock()
            if call == 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { firstFailed.fulfill() }
            }
            throw RemoteFailure("The SSH request timed out. Check that the machine is online.")
        }

        controller.loadProjects()
        wait(for: [firstFailed], timeout: 5)

        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertNotNil(pane.remoteReconnectWork)

        controller.stopPanes(Array(run.panes.values), in: run)
        XCTAssertTrue(pane.remoteReconnectSuppressed)
        XCTAssertNil(pane.remoteReconnectWork)
        XCTAssertEqual(controller.sessionActionLabel(record), "Reconnect")

        pumpMainRunLoop(for: 0.35)
        XCTAssertEqual(prepareCalls, 1)
    }

    func testTransientFailureExhaustsBackoffThenRecoversOnWakeOrNetworkEvent() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [0.03, 0.03])

        let lock = NSLock()
        var online = false
        var prepareCalls = 0
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in
            lock.lock()
            prepareCalls += 1
            let isOnline = online
            lock.unlock()
            if !isOnline {
                throw RemoteFailure("ssh: connect to host 100.76.241.16 port 22: Operation timed out")
            }
        }

        let reconnected = expectation(description: "pane recovered after network event")
        controller.launchRemoteTerminal = { pane, _, _ in
            try pane.terminal.launch(
                shell: "/bin/sh",
                directory: NSTemporaryDirectory(),
                arguments: ["-c", "printf '\\033]0;Mimpli remote ready\\007'; sleep 30"]
            )
            reconnected.fulfill()
        }

        controller.loadProjects()
        pumpMainRunLoop(for: 0.3)

        let run = try XCTUnwrap(controller.runs[record.id])
        let failedPane = try XCTUnwrap(run.focusedPane)
        // Initial launch (1) + 2 backoff retries (2) = 3 attempts, then paused.
        XCTAssertEqual(prepareCalls, 3)
        XCTAssertEqual(failedPane.state, .failed)
        XCTAssertFalse(failedPane.remoteReconnectSuppressed)
        XCTAssertNil(failedPane.remoteReconnectWork)

        lock.lock()
        online = true
        lock.unlock()

        controller.reconnectEligibleRemotePanes()
        wait(for: [reconnected], timeout: 5)

        let recoveredPane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(recoveredPane.id, record.id)
        XCTAssertEqual(recoveredPane.state, .running)
    }

    func testPermanentFailureDoesNotRetryAutomatically() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [0.03, 0.03])

        let lock = NSLock()
        var prepareCalls = 0
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in
            lock.lock()
            prepareCalls += 1
            lock.unlock()
            throw RemoteFailure("Permission denied (publickey).")
        }

        controller.loadProjects()
        pumpMainRunLoop(for: 0.25)

        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(pane.state, .failed)
        XCTAssertTrue(pane.remoteReconnectSuppressed)
        XCTAssertNil(pane.remoteReconnectWork)

        controller.reconnectEligibleRemotePanes()
        pumpMainRunLoop(for: 0.15)
        XCTAssertEqual(prepareCalls, 1)
    }

    func testMultiPaneSessionReconnectsOnlyDisconnectedPaneAndPreservesHealthySibling() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [])
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in }

        var launchesByPane: [UUID: Int] = [:]
        let firstReady = expectation(description: "first pane running")
        controller.launchRemoteTerminal = { pane, _, _ in
            launchesByPane[pane.id, default: 0] += 1
            try pane.terminal.launch(
                shell: "/bin/sh",
                directory: NSTemporaryDirectory(),
                arguments: ["-c", "sleep 30"]
            )
            if launchesByPane[pane.id] == 1 && launchesByPane.count == 1 {
                firstReady.fulfill()
            }
        }

        controller.loadProjects()
        wait(for: [firstReady], timeout: 5)

        let run = try XCTUnwrap(controller.runs[record.id])
        let firstPane = try XCTUnwrap(run.focusedPane)
        let secondPane = try XCTUnwrap(run.addPane(beside: firstPane.id, direction: .right))
        secondPane.remoteSplitSourceID = nil
        secondPane.state = .failed
        secondPane.remoteReconnectSuppressed = true
        run.layout.focus(secondPane.id)

        XCTAssertEqual(controller.sessionActionLabel(record), "Reconnect")

        let secondReconnected = expectation(description: "second pane reconnected")
        controller.launchRemoteTerminal = { pane, _, _ in
            launchesByPane[pane.id, default: 0] += 1
            try pane.terminal.launch(
                shell: "/bin/sh",
                directory: NSTemporaryDirectory(),
                arguments: ["-c", "sleep 30"]
            )
            if pane.id == secondPane.id { secondReconnected.fulfill() }
        }

        controller.performSessionAction(record)
        wait(for: [secondReconnected], timeout: 5)

        XCTAssertEqual(launchesByPane[firstPane.id], 1, "Healthy sibling pane must not be restarted")
        XCTAssertEqual(launchesByPane[secondPane.id], 1)
        XCTAssertEqual(run.panes[firstPane.id]?.state, .running)
        XCTAssertEqual(run.panes[secondPane.id]?.state, .running)
    }

    func testPressingReturnInDisconnectedRemotePaneTriggersImmediateReconnect() throws {
        let (controller, record, _) = try makeRemoteController()
        defer { controller.stopAll() }
        controller.remoteReconnectPolicy = RemoteReconnectPolicy(delays: [60])
        controller.remotePrepareCoalescer = RemotePrepareCoalescer { _ in }

        var launches = 0
        let firstExited = expectation(description: "first shell exited cleanly")
        let reconnected = expectation(description: "reconnected after pressing Return")
        controller.launchRemoteTerminal = { pane, _, _ in
            launches += 1
            if launches == 1 {
                try pane.terminal.launch(shell: "/bin/sh", directory: NSTemporaryDirectory(), arguments: ["-c", "exit 0"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { firstExited.fulfill() }
            } else {
                try pane.terminal.launch(shell: "/bin/sh", directory: NSTemporaryDirectory(), arguments: ["-c", "sleep 30"])
                reconnected.fulfill()
            }
        }

        controller.loadProjects()
        wait(for: [firstExited], timeout: 5)

        let run = try XCTUnwrap(controller.runs[record.id])
        let pane = try XCTUnwrap(run.focusedPane)
        XCTAssertEqual(pane.state, .failed)

        pane.terminal.view.onInput?(Data("\r".utf8))
        wait(for: [reconnected], timeout: 5)

        XCTAssertEqual(launches, 2)
        XCTAssertEqual(run.focusedPane?.state, .running)
    }

    // MARK: - Helpers

    private func makeRemoteController() throws -> (WorkspaceController, SessionRecord, SSHConnection) {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let connection = SSHConnection(name: "Remote Test", host: "remote.invalid", user: "tester")
        let project = WorkspaceProject(path: "/home/tester/projects/demo", connectionID: connection.id)
        let record = SessionRecord(title: "AI Session")
        record.connectionID = connection.id
        record.directory = project.path
        record.remoteProjectPath = project.path
        project.sessions = [record]

        var document = WorkspaceDocument()
        document.connections = [connection]
        document.projects = [project]
        document.selectedSessionID = record.id

        let store = WorkspaceStore(url: root.appendingPathComponent("workspace.json"))
        try store.save(document)
        let controller = WorkspaceController(settings: TermiaSettings(), store: store)
        _ = controller.view
        return (controller, record, connection)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mimpli-reconnect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func pumpMainRunLoop(for duration: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }
}
