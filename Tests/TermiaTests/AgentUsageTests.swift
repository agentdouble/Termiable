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

    func testFooterFitsTheMinimumSidebarAndExposesBothProviderValues() throws {
        _ = NSApplication.shared
        let sidebar = ProjectSidebar()
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 220, height: 640)
        sidebar.view.layoutSubtreeIfNeeded()
        let buttons = sidebar.view.subviews.compactMap { $0 as? AgentUsageButton }
        XCTAssertEqual(buttons.map(\.agent), [.codex, .claude])
        for button in buttons {
            button.update(AgentUsageState(snapshot: AgentUsageSnapshot(windows: [
                AgentUsageWindow(title: "7 days", usedPercent: 38, resetsAt: nil),
            ], capturedAt: Date())))
            XCTAssertEqual(button.accessibilityValue() as? String, "62% remaining")
            XCTAssertTrue(sidebar.view.bounds.contains(button.frame))
        }
        XCTAssertLessThanOrEqual(try XCTUnwrap(buttons.first).frame.maxX, try XCTUnwrap(buttons.last).frame.minX)
    }
}
