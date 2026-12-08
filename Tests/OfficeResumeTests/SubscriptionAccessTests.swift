import Foundation
import Sparkle
import XCTest
@testable import OfficeResume

final class SubscriptionAccessTests: XCTestCase {
    func testTrialAccessStopsPreciselyAtItsEndEvenWhileOffline() {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let expiry = checked.addingTimeInterval(3600)
        let trial = SubscriptionAccess(isActive: true, plan: "trial", validUntil: expiry,
                                       trialEndsAt: expiry, lastValidatedAt: checked, freePass: nil)
        XCTAssertEqual(trial.unrestrictedExpiry, expiry)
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
        XCTAssertEqual(paid.unrestrictedExpiry, checked.addingTimeInterval(86_400))
        XCTAssertFalse(paid.endsAtPaidBillingBoundary)
        XCTAssertEqual(paid.status(at: checked), .active)
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(86_400)))
        XCTAssertFalse(paid.permitsUse(at: checked.addingTimeInterval(-3600)))
    }

    func testOnlyActualPaidPeriodEndUsesTheBillingBoundaryRefresh() {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let periodEnd = checked.addingTimeInterval(600)
        func access(_ plan: String, complimentary: Bool = false) -> SubscriptionAccess {
            SubscriptionAccess(isActive: true, plan: plan, validUntil: periodEnd,
                               trialEndsAt: nil, lastValidatedAt: checked, freePass: complimentary)
        }
        XCTAssertTrue(access("monthly").endsAtPaidBillingBoundary)
        XCTAssertTrue(access("yearly").endsAtPaidBillingBoundary)
        XCTAssertFalse(access("trial").endsAtPaidBillingBoundary)
        XCTAssertFalse(access("yearly", complimentary: true).endsAtPaidBillingBoundary)
    }

    func testComplimentaryAccessHasItsOwnStatus() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let access = SubscriptionAccess(isActive: true, plan: "yearly", validUntil: now.addingTimeInterval(3600),
                                        trialEndsAt: nil, lastValidatedAt: now, freePass: true)
        XCTAssertEqual(access.status(at: now), .complimentary)
        XCTAssertNil(access.earnedLicense)
        XCTAssertFalse(access.permitsUse(at: now.addingTimeInterval(3600), releasedAt: now))
    }

    func testLifetimeIncludesPublicationAtCutoffAndSurvivesOfflineAfterCoverageEnds() throws {
        let checked = Date(timeIntervalSince1970: 1_000_000)
        let end = checked.addingTimeInterval(365 * 86_400)
        let yearsLater = end.addingTimeInterval(3 * 365 * 86_400)
        let license = SubscriptionAccess(isActive: true, plan: "lifetime", validUntil: nil, trialEndsAt: nil,
                                         lastValidatedAt: checked, freePass: nil, updatesUntil: end)
        let restored = try JSONDecoder().decode(SubscriptionAccess.self, from: JSONEncoder().encode(license))
        XCTAssertTrue(restored.permitsUse(at: yearsLater, releasedAt: checked))
        XCTAssertTrue(restored.permitsUse(at: yearsLater, releasedAt: end))
        XCTAssertFalse(restored.permitsUse(at: checked, releasedAt: end.addingTimeInterval(1)))
        XCTAssertFalse(restored.permitsUse(at: checked, releasedAt: nil))
        XCTAssertEqual(restored.status(at: yearsLater, releasedAt: end), .lifetime(updatesUntil: end, includesBuild: true))
        XCTAssertEqual(restored.status(at: checked, releasedAt: nil), .lifetime(updatesUntil: end, includesBuild: false))
    }

    func testTemporaryAccessCanSupplementLifetimeWithoutExtendingEarnedCoverage() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let cutoff = now.addingTimeInterval(-86_400)
        for pass in [false, true] {
            let access = SubscriptionAccess(isActive: true, plan: "yearly", validUntil: now.addingTimeInterval(3600),
                                            trialEndsAt: nil, lastValidatedAt: now, freePass: pass, updatesUntil: cutoff)
            XCTAssertEqual(access.status(at: now, releasedAt: now), pass ? .complimentary : .active)
            XCTAssertEqual(access.updateCoverage(at: now.addingTimeInterval(3600)), .through(cutoff))
            let retained = try XCTUnwrap(access.earnedLicense)
            XCTAssertTrue(retained.permitsUse(at: now, releasedAt: cutoff))
            XCTAssertFalse(retained.permitsUse(at: now, releasedAt: now))
        }
    }

    func testMissingCoverageAndInactiveLicenseDenyLifetimeAccess() {
        let now = Date()
        let missing = SubscriptionAccess(isActive: true, plan: "lifetime", validUntil: nil,
                                         trialEndsAt: nil, lastValidatedAt: now, freePass: nil)
        XCTAssertFalse(missing.permitsUse(at: now, releasedAt: now))
        let inactive = SubscriptionAccess(isActive: false, plan: "lifetime", validUntil: nil,
                                          trialEndsAt: nil, lastValidatedAt: now, freePass: nil, updatesUntil: now)
        XCTAssertNil(inactive.earnedLicense)
        XCTAssertFalse(inactive.permitsUse(at: now, releasedAt: now))
    }

    @MainActor
    func testSparkleSelectsHighestCoveredBuildAndDeniesUncoveredOrUndatedItems() throws {
        func item(_ build: String, _ date: String?) throws -> SUAppcastItem {
            var fields: [String: Any] = ["sparkle:version": build, "enclosure": ["url": "https://example.com/app.zip", "length": "100"]]
            fields["pubDate"] = date
            return try XCTUnwrap(SUAppcastItem(dictionary: fields))
        }
        let earlier = try item("9", "Mon, 07 Dec 2026 10:00:00 +0000")
        let boundary = try item("10", "Mon, 07 Dec 2026 11:00:00 +0000")
        let newer = try item("11", "Mon, 07 Dec 2026 11:00:01 +0000")
        let undated = try item("12", nil)
        let coverage = UpdateCoverage.through(try XCTUnwrap(boundary.date))
        let items = [newer, boundary, undated, earlier]
        XCTAssertTrue(OfficeUpdates().responds(to: NSSelectorFromString("bestValidUpdateInAppcast:forUpdater:")))
        XCTAssertTrue(OfficeUpdates.bestUpdate(in: items, coverage: coverage) === boundary)
        XCTAssertTrue(OfficeUpdates.bestUpdate(in: [newer, undated], coverage: coverage) === SUAppcastItem.empty())
        XCTAssertTrue(OfficeUpdates.bestUpdate(in: items, coverage: .unavailable) === SUAppcastItem.empty())
        XCTAssertNil(OfficeUpdates.bestUpdate(in: items, coverage: .unrestricted))
    }
}
