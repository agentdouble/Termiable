import AppKit
import XCTest
@testable import Termia

final class AgentUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testCodexSelectsItsOwnBucketAndUsesTheReturnedWindowDuration() throws {
        let snapshot = try AgentUsageSnapshot.codex(Data("""
        {"result": {
          "rateLimits": {"primary":{"usedPercent":99}},
          "rateLimitsByLimitId": {"codex": {
            "primary":{"usedPercent":11,"windowDurationMins":10080,"resetsAt":1800003600},
            "secondary":null
          }}
        }}
        """.utf8), now: now)
        XCTAssertEqual(snapshot.windows.map(\.title), ["7 days"])
        XCTAssertEqual(snapshot.remainingPercent(at: now), 89)
    }

    func testClaudeKeepsBothLimitsAndTheCircleReflectsTheMostRestrictiveOne() throws {
        let snapshot = try AgentUsageSnapshot.claude(Data("""
        {
          "five_hour":{"utilization":9.0,"resets_at":"2027-01-15T09:00:00.574474+00:00"},
          "seven_day":{"utilization":38.0,"resets_at":"2027-01-17T09:00:00Z"},
          "seven_day_sonnet":null
        }
        """.utf8), now: now)
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [91, 62])
        XCTAssertTrue(snapshot.windows.allSatisfy { $0.resetsAt != nil })
        XCTAssertEqual(snapshot.remainingPercent(at: now), 62)
    }

    func testAgyParsesGroupsBucketsAndTreatsUnixEpochResetAsUnset() throws {
        let snapshot = try AgentUsageSnapshot.agy(Data("""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
                    {"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
                  ]
                },
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":0.5627238750457764,"reset_time":"2027-01-20T21:19:39Z"},
                    {"id":"gemini-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":0.6539813876152039,"reset_time":"2027-01-15T12:01:19Z"}
                  ]
                }
              ]
            }
          }
        }
        """.utf8), now: now)
        XCTAssertEqual(snapshot.windows.map(\.title), [
            "Gemini · 5 hours",
            "Gemini · 7 days",
            "Claude/GPT · 5 hours",
            "Claude/GPT · 7 days",
        ])
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [65, 56, 100, 100])
        XCTAssertNotNil(snapshot.windows[0].resetsAt)
        XCTAssertNotNil(snapshot.windows[1].resetsAt)
        XCTAssertNil(snapshot.windows[2].resetsAt)
        XCTAssertNil(snapshot.windows[3].resetsAt)
        XCTAssertEqual(snapshot.currentWindows(at: now).count, 4)
        XCTAssertEqual(snapshot.remainingPercent(at: now), 56)
    }

    func testAgySkipsDisabledOrMissingBucketsHandlesPrecisionAndClassifiesErrors() throws {
        let snapshot = try AgentUsageSnapshot.agy(Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini 4 Argon",
                  "buckets": [
                    {"id":"disabled","window":"5h","remaining_fraction":0.1,"disabled":true},
                    {"id":"missing","window":"weekly"},
                    {"id":"exact","window":"5h","remaining_fraction":0.58},
                    {"id":"almost","window":"weekly","remaining_fraction":0.9999}
                  ]
                }
              ]
            }
          }
        }
        """.utf8), now: now)
        XCTAssertEqual(snapshot.windows.map(\.title), ["Gemini 4 Argon · 5 hours", "Gemini 4 Argon · 7 days"])
        XCTAssertEqual(snapshot.windows.map(\.remainingPercent), [58, 99])
        XCTAssertEqual(snapshot.remainingPercent(at: now), 58)

        XCTAssertThrowsError(try AgentUsageSnapshot.agy(Data("""
        {"status":"ERROR","error":"authentication failed or timed out"}
        """.utf8), now: now)) {
            guard case AgentUsageError.signIn(.agy) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try AgentUsageSnapshot.agy(Data("""
        {"status":"ERROR","error":"RESOURCE_EXHAUSTED: rate limit exceeded"}
        """.utf8), now: now)) {
            guard case AgentUsageError.rateLimited = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try AgentUsageSnapshot.agy(Data("""
        {"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":0}}}
        """.utf8), now: now)) {
            guard case AgentUsageError.unavailable = $0 else { return XCTFail("Unexpected error: \($0)") }
        }

        let v1 = try XCTUnwrap(AgentUsageSnapshot.parseVersion("1.5.18\n"))
        XCTAssertTrue(v1 == (1, 5, 18))
        let v2 = try XCTUnwrap(AgentUsageSnapshot.parseVersion("v1.1.11-rc1"))
        XCTAssertTrue(v2 == (1, 1, 11))
        XCTAssertNil(AgentUsageSnapshot.parseVersion("unknown"))
    }

    func testAnAbsentSessionLimitDoesNotInventOneAtOneHundredPercent() throws {
        let snapshot = try AgentUsageSnapshot.claude(Data("""
        {"five_hour":null,"seven_day":{"utilization":40,"resets_at":null}}
        """.utf8), now: now)
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.remainingPercent(at: now), 60)
        XCTAssertThrowsError(try AgentUsageSnapshot.claude(Data("{\"five_hour\":null,\"seven_day\":null}".utf8)))
        XCTAssertThrowsError(try AgentUsageSnapshot.codex(Data("{\"result\":{\"rateLimits\":{}}}".utf8)))
    }

    func testExpiredOrStaleMeasurementsAreUnavailableRatherThanAssumedReset() {
        let snapshot = AgentUsageSnapshot(windows: [
            AgentUsageWindow(title: "5 hours", usedPercent: 100, resetsAt: now.addingTimeInterval(10)),
            AgentUsageWindow(title: "7 days", usedPercent: 38, resetsAt: now.addingTimeInterval(7200)),
        ], capturedAt: now)
        XCTAssertEqual(snapshot.remainingPercent(at: now), 0)
        XCTAssertEqual(snapshot.remainingPercent(at: now.addingTimeInterval(11)), 62)
        XCTAssertNil(snapshot.remainingPercent(at: now.addingTimeInterval(901)))
    }

    func testRemainingPercentageIsClampedAndNeverRoundedUp() {
        XCTAssertEqual(AgentUsageWindow(title: "", usedPercent: -2, resetsAt: nil).remainingPercent, 100)
        XCTAssertEqual(AgentUsageWindow(title: "", usedPercent: 105, resetsAt: nil).remainingPercent, 0)
        XCTAssertEqual(AgentUsageWindow(title: "", usedPercent: 23.6, resetsAt: nil).remainingPercent, 76)
    }

    func testFooterFitsTheMinimumSidebarAndExposesAllProviderValues() throws {
        _ = NSApplication.shared
        let rail = WorkspaceRail()
        rail.view.frame = NSRect(x: 0, y: 0, width: WorkspaceRail.width, height: 640)
        rail.view.layoutSubtreeIfNeeded()
        let buttons = rail.usageButtons
        XCTAssertEqual(buttons.map(\.agent), [.codex, .claude, .agy])
        for button in buttons {
            button.update(AgentUsageState(snapshot: AgentUsageSnapshot(windows: [
                AgentUsageWindow(title: "7 days", usedPercent: 38, resetsAt: nil),
            ], capturedAt: Date())))
            XCTAssertEqual(button.accessibilityValue() as? String, "62% remaining")
            let rectInRail = button.convert(button.bounds, to: rail.view)
            XCTAssertTrue(rail.view.bounds.contains(rectInRail))
        }
        for pair in zip(buttons, buttons.dropFirst()) {
            let first = pair.0.convert(pair.0.bounds, to: rail.view)
            let second = pair.1.convert(pair.1.bounds, to: rail.view)
            XCTAssertLessThanOrEqual(second.maxY, first.minY)
        }

        // Rail must also lay out cleanly at minimum window height (340pt) with many SSH machines.
        let connections = (1...6).map { SSHConnection(name: "host-\($0)", host: "host-\($0).local") }
        rail.updateMachines(connections, activeConnectionID: connections.first?.id)
        rail.view.frame = NSRect(x: 0, y: 0, width: WorkspaceRail.width, height: 340)
        rail.view.layoutSubtreeIfNeeded()
        XCTAssertFalse(rail.view.hasAmbiguousLayout)
    }
}
