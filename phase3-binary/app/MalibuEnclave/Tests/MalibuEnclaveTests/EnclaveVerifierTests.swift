import XCTest
@testable import MalibuEnclave

/// Each field of a correctly signed attestation changed in turn, then signed
/// again where the signature would otherwise hide the check under test.
final class EnclaveVerifierTests: XCTestCase {
    private let enclave = FakeEnclave(keyConfig: Data("key".utf8))

    private func refused(_ check: EnclaveCheck, _ label: String, line: UInt = #line, _ change: (inout FakeEnclave) -> Void) {
        var changed = enclave
        change(&changed)
        assertFails(check, label, line: line) { try changed.verify(reference: enclave.reference) }
    }

    func testAcceptsAWellFormedEnclave() throws {
        let verified = try enclave.verify()
        XCTAssertEqual(verified.keyConfigSHA256, hexString(sha256(Bytes("key".utf8))))
        XCTAssertEqual(verified.appID, FakeEnclave.appID)
        XCTAssertEqual(verified.keyProviderID, FakeEnclave.keyProviderID)
        XCTAssertEqual(verified.composeHash, String(repeating: "11", count: 32))
        XCTAssertEqual(verified.rtmr, enclave.registers.map { hexString($0) })
    }

    /// `tdxQuote` is the bundle's quote byte for byte, and `isSameEnclave`
    /// tells two quotes for the same key and identity apart.
    func testExposesTheVerifiedQuote() throws {
        let bundle = enclave.bundle
        let quote = try XCTUnwrap(hexBytes(bundle["quote"] as! String))
        let verified = try enclave.verify(bundle)
        XCTAssertEqual(verified.tdxQuote, Data(quote))
        let pem = String(decoding: verified.pckCertificateChainPEM, as: UTF8.self)
        XCTAssertTrue(pem.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        XCTAssertEqual(try PCKCertificate.pemChain(Bytes(verified.pckCertificateChainPEM)).count, 3)
        XCTAssertNotNil(quote.firstRange(of: Bytes(verified.pckCertificateChainPEM)))

        // Zero padding after the signed quote is accepted and kept as served.
        var padded = bundle
        padded["quote"] = hexString(quote + Bytes(repeating: 0, count: 16))
        XCTAssertEqual(try enclave.verify(padded).tdxQuote, Data(quote + Bytes(repeating: 0, count: 16)))

        XCTAssertTrue(try enclave.verify(bundle).isSameEnclave(as: verified))
        let requoted = try enclave.verify()
        XCTAssertEqual(requoted.keyConfigSHA256, verified.keyConfigSHA256)
        XCTAssertNotEqual(requoted.tdxQuote, verified.tdxQuote)
        XCTAssertFalse(requoted.isSameEnclave(as: verified))
    }

    func testProductionTrustsOnlyIntelAndMalibu() throws {
        let attestation = try JSONSerialization.data(withJSONObject: enclave.bundle)
        assertFails(.certificateChain) {
            try EnclaveVerifier.verify(keyConfig: enclave.keyConfig, attestation: attestation, now: Date())
        }
        assertFails(.imageMeasurements) { try enclave.verify(reference: .malibuProduction) }
    }

    func testRefusesEnclavePolicyViolations() {
        refused(.enclavePolicy, "debug") { $0.tdAttributes[0] = 1 }
        refused(.enclavePolicy, "migratable") { $0.tdAttributes[3] = 0x20 }
        for bit in [1, 7, 8, 16, 24, 27, 32, 62] {
            refused(.enclavePolicy, "attribute bit \(bit)") { $0.tdAttributes[bit / 8] |= 1 << (bit % 8) }
        }
        refused(.enclavePolicy, "module signer") { $0.seamSigner[47] = 1 }
        refused(.enclavePolicy, "module attributes") { $0.seamAttributes[0] = 1 }
    }

    func testRefusesAQuotingEnclaveThatIsNotIntels() {
        refused(.quotingEnclave, "vendor") { $0.qeVendor[0] ^= 1 }
        refused(.quotingEnclave, "signer") { $0.qeSigner[0] ^= 1 }
        refused(.quotingEnclave, "product") { $0.qeProductID = 1 }
        refused(.quotingEnclave, "version") { $0.qeSVN = 3 }
        refused(.quotingEnclave, "debug") { $0.qeAttributes = 0x13 }
        refused(.quotingEnclave, "miscselect") { $0.qeMiscSelect = 1 }
        refused(.quotingEnclave, "binding") { $0.vouchesForAttestationKey = false }
        refused(.quotingEnclave, "signature") { $0.forgedSigner.qe = true }
    }

    func testRefusesABadCertificateChain() {
        refused(.certificateChain, "leaf signer") { $0.forgedSigner.leaf = true }
        refused(.certificateChain, "leaf name") { $0.leafName = "Intel SGX PCK Certificate2" }
        refused(.certificateChain, "leaf extension") { $0.leafHasSGXExtension = false }
        refused(.certificateChain, "CA name") { $0.caName = "Intel SGX TCB Signing" }
        refused(.certificateChain, "CA flag") { $0.caIsCA = false }
        refused(.certificateChain, "CA key usage") { $0.caCanSign = false }
        refused(.certificateChain, "expired") { $0.notAfter = "20210101000000Z" }
        refused(.certificateChain, "other root") { $0.embeddedRoot = PCKCertificate.intelRoot.der }
        assertFails(.certificateChain, "clock before issue") { try enclave.verify(now: Date(timeIntervalSince1970: 0)) }
    }

    func testRefusesAForgedQuoteSignature() {
        refused(.quoteSignature, "signature") { $0.forgedSigner.quote = true }
    }

    func testRefusesAQuoteForAnotherKey() throws {
        // A genuine quote for one key, served with another.
        let attestation = try JSONSerialization.data(withJSONObject: enclave.bundle)
        assertFails(.keyBinding) {
            try EnclaveVerifier.verify(
                keyConfig: Data("attacker".utf8), attestation: attestation, now: Date(),
                root: FakeEnclave.root, reference: enclave.reference
            )
        }
        // The same, with one or both unsigned hashes rewritten to match the new key.
        let attacker = sha256(Bytes("attacker".utf8))
        for reportData in [nil, hexString(attacker + Bytes(repeating: 0, count: 32))] {
            var bundle = enclave.bundle
            bundle["ohttp_keys_sha256"] = hexString(attacker)
            if let reportData { bundle["report_data_hex"] = reportData }
            let rewritten = try JSONSerialization.data(withJSONObject: bundle)
            assertFails(.reportData) {
                try EnclaveVerifier.verify(
                    keyConfig: Data("attacker".utf8), attestation: rewritten, now: Date(),
                    root: FakeEnclave.root, reference: enclave.reference
                )
            }
        }
        refused(.reportData, "unexplained tail") {
            $0.signedReportData = sha256($0.keyConfig) + Bytes(repeating: 7, count: 32)
        }
    }

    func testRefusesAMalformedBundle() throws {
        for (field, value, check) in [
            ("ohttp_keys_sha256", nil, .keyBinding), ("ohttp_keys_sha256", "zz", .keyBinding), ("ohttp_keys_sha256", 1, .attestationFormat),
            ("report_data_hex", nil, .attestationFormat), ("report_data_hex", "00", .attestationFormat),
            ("report_data_hex", String(repeating: "0", count: 128), .reportData),
            ("confinement_hash", "00", .attestationFormat), ("confinement_hash", String(repeating: "7", count: 64), .reportData),
            ("attested", nil, .attestationFormat), ("attested", false, .attestationFormat), ("attested", "true", .attestationFormat),
            ("quote", nil, .attestationFormat), ("quote", "+1", .attestationFormat), ("quote", "00", .quoteFormat),
            ("event_log", nil, .eventLog), ("event_log", "[]", .eventLog), ("event_log", "{", .eventLog),
        ] as [(String, Any?, EnclaveCheck)] {
            var bundle = enclave.bundle
            bundle[field] = value
            assertFails(check, "\(field)=\(String(describing: value))") { try enclave.verify(bundle) }
        }
        assertFails(.attestationFormat) {
            try EnclaveVerifier.verify(keyConfig: enclave.keyConfig, attestation: Data("nope".utf8), now: Date())
        }
    }

    func testRefusesTheWrongImageOrApp() {
        refused(.imageMeasurements, "firmware") { $0.mrtd[0] ^= 1 }
        for register in 0..<3 {
            refused(.imageMeasurements, "register \(register)") { $0.events[register].payload = [9] }
        }
        refused(.appIdentity, "app id") { $0.events[3].payload[0] ^= 1 }
        refused(.appIdentity, "key provider") { $0.events[5].payload = Bytes(#"{"name":"kms","id":"abce"}"#.utf8) }
        refused(.appIdentity, "local key provider") { $0.events[5].payload = Bytes(#"{"name":"local","id":"abcd"}"#.utf8) }
        var uppercase = enclave
        uppercase.events[5].payload = Bytes(#"{"name":"kms","id":"ABCD"}"#.utf8)
        var reference = enclave.reference
        reference.keyProviderID = "ABCD"
        assertFails(.appIdentity, "uppercase key provider") { try uppercase.verify(reference: reference) }
        refused(.appIdentity, "no app id") { $0.events.remove(at: 3) }
        refused(.appIdentity, "two app ids") { $0.events.append($0.events[3]) }
        refused(.appIdentity, "two key providers") { $0.events.append($0.events[5]) }
        refused(.eventLog, "no compose hash") { $0.events.remove(at: 4) }
        refused(.eventLog, "two compose hashes") { $0.events.append($0.events[4]) }
        refused(.eventLog, "event type") { $0.events[6].type = 1 }
    }

    func testAcceptsEitherPublishedImage() throws {
        var reference = enclave.reference
        reference.images.insert(EnclaveReference.malibuProduction.images[0], at: 0)
        XCTAssertNoThrow(try enclave.verify(reference: reference))
        reference.images = []
        assertFails(.imageMeasurements) { try enclave.verify(reference: reference) }
    }

    /// The registers bind only digests, so a relabelled event must not pass.
    func testRefusesARewrittenEventLog() throws {
        let bundle = enclave.bundle
        let log = try JSONSerialization.jsonObject(with: Data((bundle["event_log"] as! String).utf8)) as! [[String: Any]]
        for (index, field, value) in [
            (3, "event_payload", String(repeating: "33", count: 20)), (3, "event", "app-idx"), (6, "event", "app-id"),
            (3, "digest", String(repeating: "0", count: 96)), (0, "digest", String(repeating: "0", count: 96)),
            (0, "digest", "00"), (3, "imr", 2), (3, "imr", 4), (3, "imr", -1), (3, "event_type", 1),
            (3, "event_payload", "zz"), (3, "event_type", -1),
        ] as [(Int, String, Any)] {
            var changed = log
            changed[index][field] = value
            var forged = bundle
            forged["event_log"] = String(decoding: try JSONSerialization.data(withJSONObject: changed), as: UTF8.self)
            assertFails(.eventLog, "\(index).\(field)=\(value)") { try enclave.verify(forged) }
        }
        var long = bundle
        long["event_log"] = String(decoding: try JSONSerialization.data(
            withJSONObject: Array(repeating: log[0], count: EventLog.maxEntries + 1)), as: UTF8.self)
        XCTAssertThrowsError(try enclave.verify(long)) {
            XCTAssertEqual(($0 as? EnclaveCheckFailure)?.detail, "event log has too many entries")
        }
    }

    func testStrictHex() {
        XCTAssertEqual(hexBytes(" 0aFf\n"), [0x0a, 0xff])
        for bad in ["", "0", "0x00", "+f", "zz", "00 00", "٠٠"] { XCTAssertNil(hexBytes(bad), bad) }
    }
}
