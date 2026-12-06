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
    }

    func testPaidOfflineGraceRequiresARecentVerifiedEntitlement() {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let paid = SubscriptionAccess(isActive: true, plan: "yearly",
                                      validUntil: checked.addingTimeInterval(365 * 24 * 3600),
                                      trialEndsAt: nil, lastValidatedAt: checked, freePass: nil)
        XCTAssertTrue(paid.permitsUse(at: checked.addingTimeInterval(86_399)))
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(86_400)))
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(-3600)))
    }
}
