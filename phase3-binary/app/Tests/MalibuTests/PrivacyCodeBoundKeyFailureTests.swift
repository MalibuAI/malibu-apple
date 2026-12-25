import DeviceCheck
import XCTest
@testable import Malibu

/// SPEC-049-R035: an App Attest key that keeps failing to assert is treated
/// as unusable even when the error does not name the cause, so enrollment
/// rotates to a fresh key; transient causes and a recent rotation do not.
final class PrivacyCodeBoundKeyFailureTests: XCTestCase {
    private let team = "AB12CD34EF"
    private let providerID = "mp-0123456789abcdef0123456789abcdef"
    private let keyID = Data(repeating: 0xC4, count: 32).base64EncodedString()
    private let otherKeyID = Data(repeating: 0xD5, count: 32).base64EncodedString()
    private let opaque = NSError(domain: DCError.errorDomain, code: DCError.Code.unknownSystemFailure.rawValue)
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "PrivacyCodeBoundKeyFailureTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testRepeatedOpaqueFailuresMarkTheKeyInvalidOnce() async {
        store.setKeyID(keyID, for: providerID)
        let clock = TestClock()
        let keys = SwitchableKeyService(error: opaque)
        let notified = KeyFailureCapture()
        let core = makeCore(keys: keys, clock: clock, notified: notified)

        // One posture a minute: below the span, failures only withhold evidence.
        for minute in 0..<5 {
            clock.set(minutes: minute)
            let reply = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
            XCTAssertEqual(reply, .unavailable(reason: "assertion_failed"), "minute \(minute)")
        }
        XCTAssertFalse(store.isKeyInvalid(keyID, for: providerID))
        XCTAssertTrue(notified.providerIDs.isEmpty)

        clock.set(minutes: 5)
        let reply = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        XCTAssertEqual(reply, .unavailable(reason: "key_invalid"))
        XCTAssertTrue(store.isKeyInvalid(keyID, for: providerID))
        XCTAssertEqual(notified.providerIDs, [providerID])

        // The invalid key is not tried again.
        clock.set(minutes: 6)
        let again = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        XCTAssertEqual(again, .unavailable(reason: "key_invalid"))
        XCTAssertEqual(keys.callCount, 6)
    }

    func testRotationIsRateLimitedPerProvider() async {
        store.setKeyID(keyID, for: providerID)
        let clock = TestClock()
        let keys = SwitchableKeyService(error: opaque)
        let notified = KeyFailureCapture()
        let core = makeCore(keys: keys, clock: clock, notified: notified)
        for minute in 0...5 {
            clock.set(minutes: minute)
            _ = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        }
        XCTAssertEqual(notified.providerIDs.count, 1)

        // Enrollment rotated; the new key fails too, but within the interval
        // it is kept.
        store.setKeyID(otherKeyID, for: providerID)
        store.clearInvalidKey(for: providerID)
        for minute in 10...40 {
            clock.set(minutes: minute)
            let reply = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
            XCTAssertEqual(reply, .unavailable(reason: "assertion_failed"), "minute \(minute)")
        }
        XCTAssertFalse(store.isKeyInvalid(otherKeyID, for: providerID))
        XCTAssertEqual(notified.providerIDs.count, 1)

        // After the interval the same rule applies again.
        let later = Int(PrivacyCodeBoundAttestorCore.keyFailureRotationInterval / 60) + 5
        var last: PrivacyCodeBoundReply?
        for minute in later...(later + 5) {
            clock.set(minutes: minute)
            last = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        }
        XCTAssertEqual(last, .unavailable(reason: "key_invalid"))
        XCTAssertTrue(store.isKeyInvalid(otherKeyID, for: providerID))
        XCTAssertEqual(notified.providerIDs.count, 2)
    }

    func testTransientCausesNeverRotate() async {
        store.setKeyID(keyID, for: providerID)
        for error: Error in [
            NSError(domain: DCError.errorDomain, code: DCError.Code.serverUnavailable.rawValue),
            NSError(domain: DCError.errorDomain, code: DCError.Code.invalidInput.rawValue),
            NSError(domain: DCError.errorDomain, code: DCError.Code.featureUnsupported.rawValue),
            CancellationError(),
        ] {
            let clock = TestClock()
            let notified = KeyFailureCapture()
            let core = makeCore(keys: SwitchableKeyService(error: error), clock: clock, notified: notified)
            for minute in 0..<30 {
                clock.set(minutes: minute)
                let reply = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
                XCTAssertEqual(reply, .unavailable(reason: "assertion_failed"), "\(error) minute \(minute)")
            }
            XCTAssertFalse(store.isKeyInvalid(keyID, for: providerID), "\(error)")
            XCTAssertTrue(notified.providerIDs.isEmpty, "\(error)")
        }
    }

    func testASuccessfulAssertionResetsTheRun() async {
        store.setKeyID(keyID, for: providerID)
        let clock = TestClock()
        let keys = SwitchableKeyService(error: opaque)
        let notified = KeyFailureCapture()
        let core = makeCore(keys: keys, clock: clock, notified: notified)
        for minute in 0..<4 {
            clock.set(minutes: minute)
            _ = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        }
        keys.setError(nil)
        clock.set(minutes: 4)
        let ok = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
        guard case .asserted = ok else { return XCTFail("reply \(ok)") }
        keys.setError(opaque)
        for minute in 5..<9 {
            clock.set(minutes: minute)
            let reply = await core.handle(sampleRequest().wireObject, peer: genuinePeer())
            XCTAssertEqual(reply, .unavailable(reason: "assertion_failed"), "minute \(minute)")
        }
        XCTAssertFalse(store.isKeyInvalid(keyID, for: providerID))
        XCTAssertTrue(notified.providerIDs.isEmpty)
    }

    func testErrorSummaryNamesDomainsAndCodesButNoDescription() {
        let underlying = NSError(
            domain: "CryptoTokenKit",
            code: -3,
            userInfo: [NSLocalizedDescriptionKey: "<sepk:p256(s) kid=0011223344556677>: unable to sign digest"]
        )
        let error = NSError(
            domain: DCError.errorDomain,
            code: DCError.Code.unknownSystemFailure.rawValue,
            userInfo: [NSUnderlyingErrorKey: underlying, NSLocalizedDescriptionKey: "kid=0011223344556677"]
        )
        let summary = PrivacyCodeBoundAttestorCore.errorSummary(error)
        XCTAssertEqual(summary, "domain=\(DCError.errorDomain) code=0 underlying_domain=CryptoTokenKit underlying_code=-3")
        XCTAssertFalse(summary.contains("kid"))
        XCTAssertEqual(PrivacyCodeBoundAttestorCore.errorSummary(opaque), "domain=\(DCError.errorDomain) code=0")
    }

    func testFailureRotationTimeIsStoredPerProvider() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(store.failureRotationAt(providerID))
        store.setFailureRotationAt(date, for: providerID)
        XCTAssertEqual(store.failureRotationAt(providerID), date)
        XCTAssertNil(store.failureRotationAt("mp-ffffffffffffffffffffffffffffffff"))
    }

    // MARK: - Helpers

    private var store: AppAttestEnrollmentStore { AppAttestEnrollmentStore(defaults: defaults) }

    private func makeCore(keys: any AppAttestKeyService, clock: TestClock, notified: KeyFailureCapture) -> PrivacyCodeBoundAttestorCore {
        PrivacyCodeBoundAttestorCore(
            teamID: team,
            keyService: keys,
            store: store,
            now: { clock.now },
            onKeyInvalid: { notified.record($0) }
        )
    }

    private func genuinePeer() -> PrivacyCodeBoundPeer {
        PrivacyCodeBoundPeer(teamID: team, signingIdentifier: PrivacyCodeBoundConstants.runtimeSigningIdentifier, cdhash: String(repeating: "ab", count: 20), csFlags: 0x2621_0301)
    }

    private func sampleRequest() -> PrivacyCodeBoundRequest {
        var se = Data([0x6b, 0x17, 0xd1, 0xf2])
        se.append(Data(repeating: 0x11, count: 60))
        return PrivacyCodeBoundRequest(
            providerID: providerID,
            assignedSession: "session-1",
            nonce: PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x31, count: 32)),
            postureDigest: PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x42, count: 32)),
            sePublicKey: se.base64EncodedString(),
            identityPublicKey: PrivacyCodeBoundBase64URL.encode(Data(repeating: 0x53, count: 32))
        )
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_700_000_000)

    var now: Date { lock.withLock { current } }

    func set(minutes: Int) {
        lock.withLock { current = Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(minutes * 60)) }
    }
}

private final class SwitchableKeyService: AppAttestKeyService, @unchecked Sendable {
    let isSupported = true
    private let lock = NSLock()
    private var error: Error?
    private var calls = 0

    init(error: Error?) { self.error = error }

    var callCount: Int { lock.withLock { calls } }

    func setError(_ error: Error?) { lock.withLock { self.error = error } }

    func generateKey() async throws -> String { throw POSIXError(.ENOTSUP) }

    func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data { throw POSIXError(.ENOTSUP) }

    func generateAssertion(_ keyID: String, clientDataHash: Data) async throws -> Data {
        let failure: Error? = lock.withLock {
            calls += 1
            return error
        }
        if let failure { throw failure }
        return Data(repeating: 0xA7, count: 70)
    }
}

private final class KeyFailureCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    var providerIDs: [String] { lock.withLock { ids } }

    func record(_ providerID: String) {
        lock.withLock { ids.append(providerID) }
    }
}
