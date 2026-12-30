import Darwin
import XCTest
@testable import MimpliControlCore

final class ControlProtocolTests: XCTestCase {
    private static func connectRawSocket(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        ControlSocket.protect(fd)
        var address = try ControlSocket.address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            close(fd)
            throw ControlFailure("Mimpli control is unavailable. Open the selected Mimpli app first.")
        }
        return fd
    }

    func testSchemasRejectAmbiguousOrMistypedTargets() throws {
        let id = UUID().uuidString
        try ControlTools.validate("mimpli_terminal_send", arguments: ["pane_id": id, "text": "printf test", "submit": true])
        for arguments: [String: Any] in [
            ["pane_id": "Terminal", "text": "test"], ["pane_id": id, "text": "test", "submit": 1],
            ["pane_id": id, "text": "test", "other": true], ["text": "test"], ["pane_id": id, "text": NSNull()]
        ] { XCTAssertThrowsError(try ControlTools.validate("mimpli_terminal_send", arguments: arguments)) }
        for value: Any in [true, 0, 501, 1.5, "10"] {
            XCTAssertThrowsError(try ControlTools.validate("mimpli_terminal_read", arguments: ["pane_id": id, "lines": value]))
        }
        XCTAssertThrowsError(try ControlTools.validate("unknown", arguments: [:]))
        try ControlTools.validate("mimpli_view", arguments: ["view": "cto"])
        try ControlTools.validate("mimpli_view", arguments: ["view": "projects"])
        try ControlTools.validate("mimpli_view", arguments: ["view": "settings"])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_view", arguments: ["view": "kanban"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_view", arguments: ["view": "factory"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_kanban_create", arguments: ["title": "Removed"]))
        try ControlTools.validate("mimpli_cto_peekaboo", arguments: ["tab_id": id, "args": ["see", "--mode", "screen", "--json"]])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_peekaboo", arguments: ["tab_id": id]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_peekaboo", arguments: ["tab_id": "not-uuid", "args": ["see"]]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_peekaboo", arguments: ["tab_id": id, "args": [42]]))
        try ControlTools.validate("mimpli_cto_state", arguments: [:])
        try ControlTools.validate("mimpli_cto_state", arguments: ["tab_id": id, "limit": 50])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_state", arguments: ["limit": 0]))
        try ControlTools.validate("mimpli_cto_send", arguments: ["prompt": "Fais le point"])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_send", arguments: [:]))
        try ControlTools.validate("mimpli_cto_send", arguments: ["prompt": "", "image_paths": ["/tmp/a.jpg"]])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_send", arguments: ["prompt": "", "image_paths": "/tmp/a.jpg"]))
        try ControlTools.validate("mimpli_cto_stop", arguments: [:])
        try ControlTools.validate("mimpli_cto_tts", arguments: ["text": "Bonjour depuis CTO"])
        try ControlTools.validate("mimpli_cto_tts", arguments: ["tab_id": id, "text": "Synthèse vocale"])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_tts", arguments: [:]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_tts", arguments: ["tab_id": "bad", "text": "Bonjour"]))
        try ControlTools.validate("mimpli_cto_project_list", arguments: [:])
        try ControlTools.validate("mimpli_cto_project_list", arguments: ["tab_id": id])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_list", arguments: ["tab_id": "bad"]))
        try ControlTools.validate("mimpli_cto_project_search", arguments: ["tab_id": id, "query": "termia", "source": "all", "limit": 20])
        try ControlTools.validate("mimpli_cto_project_search", arguments: ["source": "local", "parent_path": "/tmp"])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_search", arguments: ["source": "bitbucket"]))
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_search", arguments: ["limit": 0]))
        try ControlTools.validate("mimpli_cto_project_create", arguments: ["tab_id": id, "name": "nouveau", "parent_path": "/tmp", "enabled": true])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_create", arguments: ["tab_id": id]))
        try ControlTools.validate("mimpli_cto_project_add", arguments: ["tab_id": id, "path": "/tmp/demo", "enabled": true])
        try ControlTools.validate("mimpli_cto_project_add", arguments: ["tab_id": id, "github": "owner/repo", "parent_path": "/tmp", "enabled": false])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_add", arguments: ["connection_id": "bad"]))
        try ControlTools.validate("mimpli_cto_project_toggle", arguments: ["tab_id": id, "target_id": id, "enabled": true])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_toggle", arguments: ["target_id": "bad"]))
        try ControlTools.validate("mimpli_cto_project_set_enabled", arguments: ["tab_id": id, "target_id": id, "enabled": false])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_set_enabled", arguments: ["target_id": id]))
        try ControlTools.validate("mimpli_cto_project_archive", arguments: ["tab_id": id, "target_id": id, "archived": true])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_archive", arguments: ["target_id": id]))
        try ControlTools.validate("mimpli_cto_project_remove", arguments: ["tab_id": id, "target_id": id])
        XCTAssertThrowsError(try ControlTools.validate("mimpli_cto_project_remove", arguments: ["tab_id": id]))
    }

    func testMCPDiscoveryAndFailuresWorkWithoutTheApp() throws {
        let handshake = ControlMCP.handle(["id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], configuration: "/missing")
        XCTAssertEqual((handshake?["result"] as? [String: Any])?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNil(ControlMCP.handle(["method": "notifications/initialized"], configuration: "/missing"))
        let list = ControlMCP.handle(["id": 2, "method": "tools/list"], configuration: "/missing")
        XCTAssertEqual(((list?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.count, 36)
        let failed = ControlMCP.handle(["id": 3, "method": "tools/call", "params": ["name": "mimpli_state"]], configuration: "/missing")
        XCTAssertEqual((failed?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertNil(failed?["error"], "Tool failures belong in the tool result")
    }

    @MainActor func testSocketAuthenticatesAndRunsOperationsOnMainActor() async throws {
        var calls = 0
        let service = try ControlService { tool, _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(tool, "mimpli_state")
            calls += 1
            return ["calls": calls]
        }
        defer { service.stop() }
        let access = service.access
        let result = try await Task.detached { try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]) }.value
        XCTAssertEqual(result["calls"] as? Int, 1)
        let forged = ControlAccess(socket: access.socket, token: "wrong")
        let denied = await Task.detached { Result { try ControlClient.call(access: forged, tool: "mimpli_state", arguments: [:]) } }.value
        XCTAssertThrowsError(try denied.get())
        XCTAssertEqual(calls, 1, "Unauthorized input never reaches the app")
        let attributes = try FileManager.default.attributesOfItem(atPath: access.socket)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        service.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.socket))
        XCTAssertThrowsError(try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]))
        XCTAssertNotEqual(ControlAccess.configuration(dev: true), ControlAccess.configuration(dev: false))
    }

    func testSlowNonReadingClientDoesNotBlockMainActor() async throws {
        @MainActor final class SlowState {
            var callCount = 0
            private var slowReturned = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func markSlowReturned() {
                slowReturned = true
                let pending = waiters
                waiters.removeAll()
                pending.forEach { $0.resume() }
            }

            func waitForSlowReturn() async {
                if slowReturned { return }
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }
        }

        let largePayload = String(repeating: "a", count: 768 * 1024)
        let state = await MainActor.run { SlowState() }
        let service = try ControlService { tool, _ in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(tool, "mimpli_state")
            state.callCount += 1
            if state.callCount == 1 {
                state.markSlowReturned()
                return ["payload": largePayload]
            }
            return ["ok": true, "call": state.callCount]
        }
        defer { service.stop() }

        let access = service.access
        let slowFD = try await Task.detached { () -> Int32 in
            let fd = try Self.connectRawSocket(to: access.socket)
            do {
                try ControlSocket.write(["token": access.token, "tool": "mimpli_state", "arguments": [:]], to: fd)
                return fd
            } catch {
                close(fd)
                throw error
            }
        }.value
        var slowClosed = false
        defer { if !slowClosed { close(slowFD) } }

        await state.waitForSlowReturn()
        // Allow the background I/O queue to begin writing and block on the full AF_UNIX buffer.
        try await Task.sleep(nanoseconds: 50_000_000)

        let mainStart = Date()
        let mainResponsive = await MainActor.run { state.callCount == 1 }
        XCTAssertTrue(mainResponsive)
        XCTAssertLessThan(Date().timeIntervalSince(mainStart), 1.0, "MainActor should remain responsive while slow client write is blocked")

        let secondStart = Date()
        let secondResult = try await Task.detached {
            try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:])
        }.value
        XCTAssertEqual(secondResult["ok"] as? Bool, true)
        XCTAssertEqual(secondResult["call"] as? Int, 2)
        XCTAssertLessThan(Date().timeIntervalSince(secondStart), 1.0, "Another client request should succeed promptly while slow write is blocked")

        close(slowFD)
        slowClosed = true
        service.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: access.socket))
    }

    func testMaxConcurrentConnectionsRejectsExcessAndRecoversSlots() async throws {
        @MainActor final class GateState {
            var totalCalls = 0
            private var heldContinuations: [CheckedContinuation<Void, Never>] = []
            private var reachedTwoWaiters: [CheckedContinuation<Void, Error>] = []
            private var holdRequests = true
            private var failure: Error?

            func handleCall() async -> Int {
                totalCalls += 1
                let callNumber = totalCalls
                if holdRequests && heldContinuations.count < 2 {
                    await withCheckedContinuation { continuation in
                        heldContinuations.append(continuation)
                        if heldContinuations.count == 2 {
                            let waiters = reachedTwoWaiters
                            reachedTwoWaiters.removeAll()
                            waiters.forEach { $0.resume() }
                        }
                    }
                }
                return callNumber
            }

            func waitForTwoInFlight() async throws {
                if let failure { throw failure }
                if heldContinuations.count >= 2 { return }
                try await withCheckedThrowingContinuation { continuation in
                    reachedTwoWaiters.append(continuation)
                }
            }

            func fail(_ error: Error) {
                if failure == nil { failure = error }
                let waiters = reachedTwoWaiters
                reachedTwoWaiters.removeAll()
                waiters.forEach { $0.resume(throwing: error) }
                releaseAll()
            }

            func releaseAll() {
                holdRequests = false
                let held = heldContinuations
                heldContinuations.removeAll()
                held.forEach { $0.resume() }
            }
        }

        let gate = await MainActor.run { GateState() }
        let service = try ControlService(maxConcurrentConnections: 2) { _, _ in
            ["call": await gate.handleCall()]
        }
        defer { service.stop() }

        let access = service.access
        let first = Task.detached { () throws -> [String: Any] in
            do {
                return try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:])
            } catch {
                await gate.fail(error)
                throw error
            }
        }
        let second = Task.detached { () throws -> [String: Any] in
            do {
                return try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:])
            } catch {
                await gate.fail(error)
                throw error
            }
        }

        do {
            try await gate.waitForTwoInFlight()

            let rejectStart = Date()
            let rejectedPayload = try await Task.detached { () -> [String: Any] in
                let fd = try Self.connectRawSocket(to: access.socket)
                defer { close(fd) }
                return try ControlSocket.read(fd)
            }.value
            XCTAssertEqual(rejectedPayload["error"] as? String, "Too many concurrent Mimpli control connections.")
            XCTAssertLessThan(Date().timeIntervalSince(rejectStart), 1.0)

            let clientRejectStart = Date()
            let clientRejected = await Task.detached {
                Result { try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]) }
            }.value
            XCTAssertThrowsError(try clientRejected.get())
            XCTAssertLessThan(Date().timeIntervalSince(clientRejectStart), 1.0)
        } catch {
            await gate.releaseAll()
            throw error
        }

        await gate.releaseAll()
        let firstResult = try await first.value
        let secondResult = try await second.value
        XCTAssertNotNil(firstResult["call"] as? Int)
        XCTAssertNotNil(secondResult["call"] as? Int)

        // Allow background writers to finish close(fd) and release connection slots.
        try await Task.sleep(nanoseconds: 50_000_000)

        // Verify error paths (such as unauthorized requests) also release slots.
        let forged = ControlAccess(socket: access.socket, token: "wrong")
        let denied = await Task.detached {
            Result { try ControlClient.call(access: forged, tool: "mimpli_state", arguments: [:]) }
        }.value
        XCTAssertThrowsError(try denied.get())
        try await Task.sleep(nanoseconds: 50_000_000)

        let third = Task.detached { try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]) }
        let fourth = Task.detached { try ControlClient.call(access: access, tool: "mimpli_state", arguments: [:]) }
        let thirdResult = try await third.value
        let fourthResult = try await fourth.value
        XCTAssertNotNil(thirdResult["call"] as? Int)
        XCTAssertNotNil(fourthResult["call"] as? Int)

        // Verify non-positive limits clamp to at least 1 concurrent connection.
        let clampedService = try ControlService(maxConcurrentConnections: 0) { _, _ in ["clamped": true] }
        defer { clampedService.stop() }
        let clampedAccess = clampedService.access
        let clampedResult = try await Task.detached {
            try ControlClient.call(access: clampedAccess, tool: "mimpli_state", arguments: [:])
        }.value
        XCTAssertEqual(clampedResult["clamped"] as? Bool, true)
    }

}
