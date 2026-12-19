import Foundation
import GWMCore
import XCTest

final class BeaconBoundaryTests: XCTestCase {
    private let base: Int64 = 1_760_000_000_000

    func testFirstInsideObservationIsAdoptedWithoutAction() {
        var state = BeaconBoundaryState()
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base, receivedAtMs: base
        )
        XCTAssertEqual(outcome, .adopted(.inside))
        XCTAssertEqual(state.adopted, .inside)
        XCTAssertEqual(state.lastEventDateMs, base)
        XCTAssertEqual(state.lastEventPresence, .inside)
    }

    func testFirstOutsideObservationIsAdoptedWithoutAction() {
        var state = BeaconBoundaryState()
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .outside, eventDateMs: base, receivedAtMs: base
        )
        XCTAssertEqual(outcome, .adopted(.outside))
        XCTAssertEqual(state.adopted, .outside)
        XCTAssertNil(state.lastBoundaryEventDateMs)
        XCTAssertNil(state.lastBoundaryPresence)
    }

    func testRepeatedSameStateIsDuplicate() {
        var state = BeaconBoundaryState()
        _ = BeaconBoundaryPolicy.observe(&state, presence: .inside, eventDateMs: base, receivedAtMs: base)
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 5_000, receivedAtMs: base + 5_000
        )
        XCTAssertEqual(outcome, .ignored(.duplicate))
    }

    func testAlternatingPresenceProducesEnterAndExit() {
        var state = BeaconBoundaryState(adopted: .outside, lastEventDateMs: base, lastEventPresence: .outside)
        let enter = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 1_000, receivedAtMs: base + 1_000
        )
        XCTAssertEqual(enter, .boundary(.enter))
        let exit = BeaconBoundaryPolicy.observe(
            &state, presence: .outside, eventDateMs: base + 2_000, receivedAtMs: base + 2_000
        )
        XCTAssertEqual(exit, .boundary(.exit))
        XCTAssertEqual(state.adopted, .outside)
    }

    func testOlderEventIsStale() {
        var state = BeaconBoundaryState(
            adopted: .outside, lastEventDateMs: base + 10_000, lastEventPresence: .outside
        )
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 9_000, receivedAtMs: base + 10_000
        )
        XCTAssertEqual(outcome, .ignored(.stale))
        XCTAssertEqual(state.adopted, .outside)
    }

    func testEqualDateDifferentStateIsConflictAndNewerEventClears() {
        var state = BeaconBoundaryState(adopted: .outside, lastEventDateMs: base, lastEventPresence: .outside)
        let conflict = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base, receivedAtMs: base
        )
        XCTAssertEqual(conflict, .ignored(.conflict))
        XCTAssertTrue(state.conflict)
        XCTAssertEqual(state.adopted, .outside)
        let next = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 1_000, receivedAtMs: base + 1_000
        )
        XCTAssertEqual(next, .boundary(.enter))
        XCTAssertFalse(state.conflict)
    }

    func testInvalidDatesAndUnknownStateAreIgnored() {
        var state = BeaconBoundaryState()
        XCTAssertEqual(
            BeaconBoundaryPolicy.observe(&state, presence: .inside, eventDateMs: -1, receivedAtMs: base),
            .ignored(.invalidDate)
        )
        XCTAssertEqual(
            BeaconBoundaryPolicy.observe(&state, presence: .inside, eventDateMs: base + 5_000, receivedAtMs: base),
            .ignored(.invalidDate)
        )
        XCTAssertEqual(
            BeaconBoundaryPolicy.observe(&state, presence: .unknown, eventDateMs: base, receivedAtMs: base),
            .ignored(.unknownState)
        )
        XCTAssertNil(state.adopted)
        XCTAssertNil(state.lastEventDateMs)
    }

    func testClockRollbackResetsBaselineWithoutAction() {
        var state = BeaconBoundaryState(
            adopted: .outside, lastEventDateMs: base + 100_000, lastEventPresence: .outside
        )
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base, receivedAtMs: base
        )
        XCTAssertEqual(outcome, .ignored(.clockRollback))
        XCTAssertEqual(state.adopted, .outside)
        XCTAssertEqual(state.lastEventDateMs, base)
        XCTAssertEqual(state.lastEventPresence, .inside)
        let next = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 1_000, receivedAtMs: base + 1_000
        )
        XCTAssertEqual(next, .boundary(.enter))
    }

    func testUUIDNormalizationAndValidation() {
        XCTAssertEqual(
            BeaconIdentity.normalize(uuid: "D6F988946EFB48268E17F7DD7152327A"),
            "d6f98894-6efb-4826-8e17-f7dd7152327a"
        )
        XCTAssertEqual(
            BeaconIdentity.normalize(uuid: "  D6F98894-6EFB-4826-8E17-F7DD7152327A "),
            "d6f98894-6efb-4826-8e17-f7dd7152327a"
        )
        XCTAssertNil(BeaconIdentity.normalize(uuid: "d6f98894-6efb-4826-8e17-f7dd7152327"))
        XCTAssertNil(BeaconIdentity.normalize(uuid: "g6f988946efb48268e17f7dd7152327a"))
        XCTAssertNil(BeaconIdentity.normalize(uuid: "d6f98894-6efb-4826-8e17-f7dd7152327a-extra"))
        XCTAssertEqual(BeaconIdentity.validate(uuid: "", major: "1", minor: "2"), "请输入 UUID")
        XCTAssertEqual(
            BeaconIdentity.validate(uuid: "bad", major: "1", minor: "2"),
            "UUID 须为 32 位十六进制字符，或 8-4-4-4-12 格式（连字符位置固定），可含大小写"
        )
        let uuid = "d6f988946efb48268e17f7dd7152327a"
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "", minor: "2"), "请输入 Major")
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "65536", minor: "2"), "Major 须为 0–65535 的整数")
        XCTAssertEqual(BeaconIdentity.validate(uuid: uuid, major: "1", minor: "-1"), "Minor 须为 0–65535 的整数")
        XCTAssertNil(BeaconIdentity.validate(uuid: uuid, major: "1", minor: "65535"))
        let identity = BeaconIdentity(uuid: "D6F98894-6EFB-4826-8E17-F7DD7152327A", major: 7, minor: 9)
        XCTAssertEqual(identity?.identifier, "gwm.beacon.v1.d6f98894-6efb-4826-8e17-f7dd7152327a.7.9")
        XCTAssertNil(BeaconIdentity(uuid: uuid, major: 65536, minor: 0))
    }

    func testBindingMatchesOnlyExactIdentity() {
        let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "first")
        let beacon = BeaconIdentity(uuid: "d6f988946efb48268e17f7dd7152327a", major: 1, minor: 2)!
        let binding = BeaconBinding(beacon: beacon, owner: owner, generation: "gen", enabledAtMs: 1)
        XCTAssertTrue(binding.matches(owner))
        XCTAssertFalse(binding.matches(ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "second")))
        XCTAssertFalse(binding.matches(ProjectionIdentity(vin: "XYZ12345678901234", ssoId: "user", identityEpoch: "first")))
        XCTAssertFalse(binding.matches(ProjectionIdentity(vin: "ABC12345678901234", ssoId: "other", identityEpoch: "first")))
        XCTAssertFalse(binding.matches(nil))
    }

    func testEnableEligibilityRequiresControlIdentityAndBinding() {
        let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "first")
        let beacon = BeaconIdentity(uuid: "d6f988946efb48268e17f7dd7152327a", major: 1, minor: 2)!
        let binding = BeaconBinding(beacon: beacon, owner: owner, generation: "gen", enabledAtMs: 1)
        XCTAssertTrue(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: owner, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: false, identity: owner, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: nil, binding: binding))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(canControl: true, identity: owner, binding: nil))
        XCTAssertFalse(BeaconEnableEligibility.allowsToggleOn(
            canControl: true,
            identity: ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "second"),
            binding: binding
        ))
    }

    func testMonitorPlanRequiresEnabledBindingAndAlways() {
        let start = BeaconMonitorPlan(
            createSession: true, invalidateSession: false, addCondition: true,
            removeCondition: false, startEvents: true, stopEvents: false
        )
        XCTAssertEqual(
            BeaconMonitorPlan.resolve(
                enabled: true, bindingMatches: true, authorization: .always,
                conditionPresent: false, eventsRunning: false
            ),
            start
        )
        XCTAssertEqual(
            BeaconMonitorPlan.resolve(
                enabled: true, bindingMatches: true, authorization: .whenInUse,
                conditionPresent: true, eventsRunning: true
            ),
            BeaconMonitorPlan(
                createSession: true, invalidateSession: false, addCondition: false,
                removeCondition: true, startEvents: false, stopEvents: true
            )
        )
        let stop = BeaconMonitorPlan(
            createSession: false, invalidateSession: true, addCondition: false,
            removeCondition: true, startEvents: false, stopEvents: true
        )
        XCTAssertEqual(
            BeaconMonitorPlan.resolve(
                enabled: false, bindingMatches: true, authorization: .always,
                conditionPresent: true, eventsRunning: true
            ),
            stop
        )
        XCTAssertEqual(
            BeaconMonitorPlan.resolve(
                enabled: true, bindingMatches: false, authorization: .always,
                conditionPresent: true, eventsRunning: true
            ),
            stop
        )
        XCTAssertEqual(
            BeaconMonitorPlan.resolve(
                enabled: true, bindingMatches: true, authorization: .always,
                conditionPresent: true, eventsRunning: true
            ),
            BeaconMonitorPlan(
                createSession: true, invalidateSession: false, addCondition: false,
                removeCondition: false, startEvents: false, stopEvents: false
            )
        )
    }

    func testAuthorizationStatusMapping() {
        XCTAssertEqual(BeaconAuthorizationSignals().status, .always)
        XCTAssertEqual(BeaconAuthorizationSignals(alwaysAuthorizationDenied: true).status, .whenInUse)
        XCTAssertEqual(
            BeaconAuthorizationSignals(alwaysAuthorizationDenied: true, authorizationDenied: true).status,
            .denied
        )
        XCTAssertEqual(BeaconAuthorizationSignals(authorizationDeniedGlobally: true).status, .globallyDenied)
        XCTAssertEqual(BeaconAuthorizationSignals(authorizationRestricted: true).status, .restricted)
        XCTAssertEqual(BeaconAuthorizationSignals(authorizationRequestInProgress: true).status, .requesting)
        XCTAssertEqual(
            BeaconAuthorizationSignals(authorizationRestricted: true, authorizationRequestInProgress: true).status,
            .restricted
        )
        XCTAssertEqual(
            BeaconAuthorizationSignals(insufficientlyInUse: true, servicesSessionRequired: true).status,
            .always
        )
    }

    func testTaskBudgetWindowMapping() {
        XCTAssertNil(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 0))
        XCTAssertNil(BeaconTaskBudget.windowMs(backgroundTimeRemaining: -1))
        XCTAssertNil(BeaconTaskBudget.windowMs(backgroundTimeRemaining: .nan))
        XCTAssertNil(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 0.5))
        XCTAssertEqual(BeaconTaskBudget.windowMs(backgroundTimeRemaining: .infinity), BeaconTaskBudget.maximumMs)
        XCTAssertEqual(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 60), BeaconTaskBudget.maximumMs)
        XCTAssertEqual(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 26), BeaconTaskBudget.maximumMs)
        XCTAssertEqual(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 10), 9_000)
        XCTAssertEqual(BeaconTaskBudget.windowMs(backgroundTimeRemaining: 2), 1_000)
    }

    func testAdoptOnlyCalibratesBaselineWithoutBoundary() {
        var state = BeaconBoundaryState(adopted: .inside, lastEventDateMs: base, lastEventPresence: .inside)
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .outside, eventDateMs: base + 3_600_000, receivedAtMs: base + 3_600_000,
            adoptOnly: true
        )
        XCTAssertEqual(outcome, .adopted(.outside))
        XCTAssertEqual(state.adopted, .outside)
        XCTAssertNil(state.lastBoundaryEventDateMs)
        XCTAssertNil(state.lastBoundaryPresence)
    }

    func testEnterWithinOutsideDwellGateIsFlapSuppressed() {
        var state = BeaconBoundaryState(
            adopted: .outside, lastEventDateMs: base, lastEventPresence: .outside,
            lastBoundaryEventDateMs: base, lastBoundaryPresence: .outside
        )
        let flap = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 9_000, receivedAtMs: base + 9_000
        )
        XCTAssertEqual(flap, .ignored(.flap))
        XCTAssertEqual(state.adopted, .inside)
        XCTAssertEqual(state.lastBoundaryEventDateMs, base)
        XCTAssertEqual(state.lastBoundaryPresence, .outside)
        let exit = BeaconBoundaryPolicy.observe(
            &state, presence: .outside, eventDateMs: base + 68_000, receivedAtMs: base + 68_000
        )
        XCTAssertEqual(exit, .boundary(.exit))
        XCTAssertEqual(state.lastBoundaryEventDateMs, base + 68_000)
        XCTAssertEqual(state.lastBoundaryPresence, .outside)
        let enter = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 150_000, receivedAtMs: base + 150_000
        )
        XCTAssertEqual(enter, .boundary(.enter))
    }

    func testEnterAtExactOutsideDwellThresholdIsBoundary() {
        var state = BeaconBoundaryState(
            adopted: .outside, lastEventDateMs: base, lastEventPresence: .outside,
            lastBoundaryEventDateMs: base, lastBoundaryPresence: .outside
        )
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 15_000, receivedAtMs: base + 15_000
        )
        XCTAssertEqual(outcome, .boundary(.enter))
    }

    func testZeroDwellGateAllowsImmediateEnter() {
        var state = BeaconBoundaryState(
            adopted: .outside, lastEventDateMs: base, lastEventPresence: .outside,
            lastBoundaryEventDateMs: base, lastBoundaryPresence: .outside
        )
        let outcome = BeaconBoundaryPolicy.observe(
            &state, presence: .inside, eventDateMs: base + 1_000, receivedAtMs: base + 1_000,
            minOutsideDwellMs: 0
        )
        XCTAssertEqual(outcome, .boundary(.enter))
    }

    func testPendingPolicyDecisionTable() {
        let owner = ProjectionIdentity(vin: "ABC12345678901234", ssoId: "user", identityEpoch: "first")
        let unlock = BeaconPendingAction(
            eventID: UUID(), direction: .enter, owner: owner,
            eventDateMs: 0, createdAtMs: 0, phase: .pending
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(unlock, nowMs: 1_000, ownerMatches: true, expectedPresence: .inside),
            .replay
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(unlock, nowMs: 1_000, ownerMatches: true, expectedPresence: nil),
            .wait
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(unlock, nowMs: 1_000, ownerMatches: true, expectedPresence: .outside),
            .drop(.presenceMismatch)
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(unlock, nowMs: 1_000, ownerMatches: false, expectedPresence: .inside),
            .drop(.ownerMismatch)
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(
                unlock, nowMs: BeaconPendingPolicy.unlockLifetimeMs + 1, ownerMatches: true, expectedPresence: .inside
            ),
            .drop(.expired)
        )
        let lock = BeaconPendingAction(
            eventID: UUID(), direction: .exit, owner: owner,
            eventDateMs: 0, createdAtMs: 0, phase: .sending
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(lock, nowMs: 5_000, ownerMatches: true, expectedPresence: .outside),
            .wait
        )
        XCTAssertEqual(
            BeaconPendingPolicy.decide(
                lock, nowMs: BeaconPendingPolicy.ambiguousMarginMs + 1, ownerMatches: true, expectedPresence: .outside
            ),
            .drop(.ambiguous)
        )
        XCTAssertEqual(BeaconPendingPolicy.lifetimeMs(for: .exit), BeaconPendingPolicy.lockLifetimeMs)
        XCTAssertEqual(BeaconPendingPolicy.lifetimeMs(for: .enter), BeaconPendingPolicy.unlockLifetimeMs)
    }
}
