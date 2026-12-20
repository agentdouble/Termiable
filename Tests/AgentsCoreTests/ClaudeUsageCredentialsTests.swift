import Foundation
import XCTest
@testable import AgentsCore
import AppUI

final class ClaudeUsageCredentialsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func credential(_ token: String, expiry: TimeInterval) -> Data {
        Data("{\"claudeAiOauth\":{\"accessToken\":\"\(token)\",\"expiresAt\":\(expiry * 1000)}}".utf8)
    }
    func testCurrentKeychainWinsAndExpiredSourcesCanUseAValidFallback() throws {
        let current = credential("fixture-current", expiry: now.timeIntervalSince1970 + 60)
        let fallback = credential("fixture-fallback", expiry: now.timeIntervalSince1970 + 60)
        let old = credential("fixture-old", expiry: now.timeIntervalSince1970 - 1)
        XCTAssertEqual(try ClaudeUsageCredentials.accessToken(from: [current, fallback], now: now), "fixture-current")
        XCTAssertEqual(try ClaudeUsageCredentials.accessToken(from: [old, fallback], now: now), "fixture-fallback")
    }
    func testOnlyAnExpiredExistingLoginInvokesTheOfficialCliRenewal() throws {
        let old = credential("fixture-old", expiry: now.timeIntervalSince1970 - 1)
        let current = credential("fixture-current", expiry: now.timeIntervalSince1970 + 60)
        var renewed = false, reads = 0
        let token = try ClaudeUsageCredentials.load(readSources: {
            reads += 1
            return renewed ? [current] : [old]
        }, renew: { renewed = true }, now: now)
        XCTAssertEqual(token, "fixture-current"); XCTAssertTrue(renewed); XCTAssertEqual(reads, 2)
        renewed = false
        XCTAssertEqual(try ClaudeUsageCredentials.load(readSources: { [current] }, renew: { renewed = true }, now: now), "fixture-current")
        XCTAssertFalse(renewed)
        XCTAssertThrowsError(try ClaudeUsageCredentials.load(readSources: { [] }, renew: { renewed = true }, now: now)) {
            guard case AgentUsageError.signIn(.claude) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertFalse(renewed)
    }
    func testRejectedOrIneffectiveRenewalDoesNotExposeCredentialsOrClaimALogout() {
        let old = credential("fixture-old", expiry: now.timeIntervalSince1970 - 1)
        for fails in [false, true] {
            XCTAssertThrowsError(try ClaudeUsageCredentials.load(readSources: { [old] }, renew: {
                if fails { throw AgentUsageError.commandFailed(1) }
            }, now: now)) {
                guard case AgentUsageError.expiredSession(.claude) = $0 else { return XCTFail("Unexpected error: \($0)") }
                XCTAssertFalse($0.localizedDescription.contains("fixture-old"))
            }
        }
    }
}
