import Foundation
import XCTest
@testable import OfficeResume

final class SubscriptionAccessTests: XCTestCase {
    func testTrialAccessStopsPreciselyAtItsEndEvenWhileOffline() {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let expiry = checked.addingTimeInterval(3600)
        let trial = SubscriptionAccess(isActive: true, plan: "trial", validUntil: expiry,
                                       trialEndsAt: expiry, lastValidatedAt: checked, freePass: nil)
        XCTAssertTrue(trial.permitsUse(at: expiry.addingTimeInterval(-1)))
        XCTAssertFalse(trial.permitsUse(at: expiry))
        XCTAssertEqual(trial.status(at: expiry.addingTimeInterval(-1)), .trial(expiry))
        XCTAssertEqual(trial.status(at: expiry), .inactive)
    }

    func testPaidOfflineGraceRequiresARecentVerifiedEntitlement() {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let paid = SubscriptionAccess(isActive: true, plan: "yearly",
                                      validUntil: checked.addingTimeInterval(365 * 24 * 3600),
                                      trialEndsAt: nil, lastValidatedAt: checked, freePass: nil)
        XCTAssertTrue(paid.permitsUse(at: checked.addingTimeInterval(86_399)))
        XCTAssertEqual(paid.status(at: checked), .active)
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(86_400)))
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(-3600)))
    }

    func testComplimentaryAccessHasItsOwnStatus() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let access = SubscriptionAccess(isActive: true, plan: "yearly", validUntil: now.addingTimeInterval(3600),
                                        trialEndsAt: nil, lastValidatedAt: now, freePass: true)
        XCTAssertEqual(access.status(at: now), .complimentary)
    }
}
