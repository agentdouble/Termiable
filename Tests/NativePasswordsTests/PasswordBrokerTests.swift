import XCTest
@testable import NativePasswords

final class PasswordBrokerTests: XCTestCase {
    func testVersionedAdmissionAndErrors() async throws {
        let broker = PasswordBroker { request in
            XCTAssertEqual(request["channel"] as? String, "mimpli-v1")
            XCTAssertEqual(Set(request.keys), Set(["channel", "operation", "arguments"]))
            return ["ok": true, "protocol": 1, "locked": true, "accounts": []]
        }
        let state = try await broker.call("state")
        XCTAssertEqual(state["locked"] as? Bool, true)
        let old = PasswordBroker { _ in ["ok": true, "protocol": 2] }
        do { _ = try await old.call("connect"); XCTFail("Unknown protocol admitted") }
        catch { XCTAssertTrue(error.localizedDescription.contains("incompatible")) }
        let rejected = PasswordBroker { _ in ["ok": false, "error": "Pairing required"] }
        do { _ = try await rejected.call("accounts", ["owner": UUID().uuidString]); XCTFail("Rejected request admitted") }
        catch { XCTAssertEqual(error.localizedDescription, "Pairing required") }
    }
    func testPendingApprovalDoesNotBlockNativeUIPolling() async throws {
        let pending = DispatchSemaphore(value: 0), started = expectation(description: "Approval pending")
        let broker = PasswordBroker { request in
            if request["operation"] as? String == "authorize" {
                started.fulfill()
                guard pending.wait(timeout: .now() + 3) == .success else { throw PasswordBrokerError("UI polling deadlocked") }
                return ["ok": true, "revision": "fixture"]
            }
            pending.signal()
            return ["ok": true, "protocol": 1]
        }
        let action = Task { try await broker.call("authorize") }
        await fulfillment(of: [started], timeout: 2)
        _ = try await broker.call("state")
        let response = try await action.value
        XCTAssertEqual(response["revision"] as? String, "fixture")
    }

    @MainActor
    func testStaleRefreshCannotOverwriteDisconnectState() async throws {
        let key = "pfa.native.enabled.v1"
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        let stateEntered = expectation(description: "state call entered")
        let allowStateReturn = DispatchSemaphore(value: 0)
        let broker = PasswordBroker { request in
            if request["operation"] as? String == "state" {
                stateEntered.fulfill()
                _ = allowStateReturn.wait(timeout: .now() + 3)
                return ["ok": true, "protocol": 1, "revision": "stale-rev", "accounts": [["id": "old"]]]
            }
            return ["ok": true, "protocol": 1, "disconnected": true]
        }

        let model = PasswordPanelModel(broker: broker)
        let refreshTask = Task { await model.refresh() }
        await fulfillment(of: [stateEntered], timeout: 2)

        // User disconnects while stale refresh is in flight.
        await model.action("disconnect", revision: false)
        XCTAssertFalse(model.enabled)
        XCTAssertTrue(model.state.isEmpty)

        // Releasing the stale refresh must NOT resurrect the disconnected state.
        allowStateReturn.signal()
        await refreshTask.value
        XCTAssertTrue(model.state.isEmpty)
        XCTAssertNil(model.state["revision"])
    }
}
