import MalibuEHBP
import XCTest
@testable import MalibuEnclave

/// The vectors every Malibu verifier runs.
final class SharedVectorTests: XCTestCase {
    func testReferenceValuesMatchThePublishedFile() throws {
        let published = try Vectors.malibuReference(), pinned = EnclaveReference.malibuProduction
        XCTAssertEqual(pinned.images.map(\.mrtd), published.images.map(\.mrtd))
        XCTAssertEqual(pinned.images.map(\.rtmr), published.images.map(\.rtmr))
        XCTAssertEqual(pinned.appID, published.appID)
        XCTAssertEqual(pinned.keyProviderID, published.keyProviderID)
    }

    func testAppIdentityCorpus() throws {
        let corpus = try Vectors.json("tee-app-identity-corpus.json")
        let keys = Data(try XCTUnwrap(hexBytes(corpus["ohttp_keys_hex"] as! String)))
        let now = Date(timeIntervalSince1970: (corpus["now_ms"] as! Double) / 1000)
        let cases = try XCTUnwrap(corpus["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 17)
        for testCase in cases {
            let name = testCase["name"] as! String
            let policy = testCase["policy"] as! [String: Any], expect = testCase["expect"] as! [String: Bool]
            let bundle = try mutate(corpus["bundle"] as! [String: Any], testCase["mutations"] as! [[String: Any]])
            let attestation = try JSONSerialization.data(withJSONObject: bundle)

            // The hardware half must hold in every case: the corpus only damages
            // the event log or changes the expected identity.
            let (quote, parsed) = try EnclaveVerifier.verifyQuote(
                keyConfig: keys, attestation: attestation, now: now, root: .intelRoot
            )
            if policy.isEmpty {
                XCTAssertEqual(expect["valid"], true, name)
                XCTAssertEqual(expect["app_identity_pinned"], false, name)
                continue
            }
            var reference = EnclaveReference.malibuProduction
            if policy["preset"] == nil { reference.images = [] }
            if let id = policy["expected_app_id"] as? String, id != "@ref" { reference.appID = id }
            if let id = policy["expected_key_provider_id"] as? String, id != "@ref" { reference.keyProviderID = id }
            if let mrtd = policy["expected_mrtd"] as? String {
                reference.images = reference.images.map { .init(mrtd: mrtd, rtmr: $0.rtmr) }
            }
            let accepted = (try? EnclaveVerifier.verifyIdentity(of: quote, eventLog: parsed.event_log, reference: reference)) != nil
            XCTAssertEqual(accepted, expect["valid"], name)
            XCTAssertEqual(accepted, expect["app_identity_pinned"], name)
            if name == "baseline" {
                let enclave = try EnclaveVerifier.verify(keyConfig: keys, attestation: attestation, now: now)
                XCTAssertEqual(enclave.appID, EnclaveReference.malibuProduction.appID)
                XCTAssertEqual(enclave.keyConfigSHA256, bundle["ohttp_keys_sha256"] as? String)
                XCTAssertEqual(enclave.confinementHash, bundle["confinement_hash"] as? String)
            }
        }
    }

    private func mutate(_ bundle: [String: Any], _ mutations: [[String: Any]]) throws -> [String: Any] {
        var out = bundle
        for mutation in mutations {
            let op = mutation["op"] as! String
            if op == "drop_event_log" {
                out["event_log"] = nil
                continue
            }
            var log = try JSONSerialization.jsonObject(with: Data((out["event_log"] as! String).utf8)) as! [[String: Any]]
            func index(_ name: Any?) throws -> Int {
                try XCTUnwrap(log.firstIndex { $0["imr"] as? Int == 3 && $0["event"] as? String == name as? String })
            }
            switch op {
            case "set_digest":
                let hits = log.indices.filter { log[$0]["imr"] as? Int == mutation["imr"] as? Int }
                log[hits[mutation["index"] as! Int]]["digest"] = mutation["value"]
            case "set_payload": log[try index(mutation["event"])]["event_payload"] = mutation["value"]
            case "rename": log[try index(mutation["event"])]["event"] = mutation["to"]
            case "set_event_type": log[try index(mutation["event"])]["event_type"] = mutation["value"]
            case "remove": log.remove(at: try index(mutation["event"]))
            case "swap": log.swapAt(try index(mutation["event"]), try index(mutation["with"]))
            default: XCTFail("unknown corpus op \(op)")
            }
            out["event_log"] = String(decoding: try JSONSerialization.data(withJSONObject: log), as: UTF8.self)
        }
        return out
    }

    func testEncryptionVectors() throws {
        let vectors = try Vectors.json("ehbp-vectors.json")
        func bytes(_ section: String, _ field: String) throws -> Data {
            Data(try XCTUnwrap(hexBytes((vectors[section] as! [String: Any])[field] as! String)))
        }
        let config = try bytes("key_config", "ohttp_keys_hex")
        let identity = try EHBPIdentity(config: config)
        XCTAssertEqual(identity.marshalConfig(), config)
        XCTAssertEqual(identity.publicKeyBytes, try bytes("key_config", "public_key_hex"))
        XCTAssertEqual(hexString(sha256(config)), hexString(try bytes("key_config", "ohttp_keys_sha256")))

        let roundtrip = vectors["roundtrip"] as! [String: Any]
        let server = try EHBPServerIdentity(privateKeyBytes: try bytes("key_config", "private_key_hex"), keyID: identity.keyID)
        let opened = try server.decryptFullRequest(
            encapsulatedKeyHeaderValues: [roundtrip["encap_key_hex"] as! String],
            encryptedBody: try bytes("roundtrip", "request_ciphertext_hex")
        )
        XCTAssertEqual(String(decoding: opened.plaintext, as: UTF8.self), roundtrip["request_plaintext"] as? String)
        let token = EHBPSessionRecoveryToken(
            exportedSecret: try bytes("roundtrip", "exported_secret_hex"),
            requestEnc: try bytes("roundtrip", "encap_key_hex")
        )
        let reply = try ehbpDecryptResponseBody(
            token: token, responseNonce: try bytes("roundtrip", "response_nonce_hex"),
            encryptedData: try bytes("roundtrip", "response_ciphertext_hex")
        )
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), roundtrip["response_plaintext"] as? String)
    }

    func testForgedQuoteInTheEncryptionVectorsIsRefused() throws {
        let vectors = try Vectors.json("ehbp-vectors.json")
        let keys = Data(hexBytes((vectors["key_config"] as! [String: Any])["ohttp_keys_hex"] as! String)!)
        let bundle = (vectors["tdx_attestation"] as! [String: Any])["bundle"]!
        let attestation = try JSONSerialization.data(withJSONObject: bundle)
        XCTAssertThrowsError(try EnclaveVerifier.verifyQuote(keyConfig: keys, attestation: attestation, now: Date(), root: .intelRoot))
    }

    func testCapturedProductionBundle() throws {
        let live = try Vectors.json("ehbp-vectors.json")["live_gateway_attestation"] as! [String: Any]
        let keys = Data(hexBytes(live["ohttp_keys_hex"] as! String)!)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: live["captured_at"] as! String))
        let attestation = try JSONSerialization.data(withJSONObject: live["bundle"]!)
        let (quote, _) = try EnclaveVerifier.verifyQuote(keyConfig: keys, attestation: attestation, now: now, root: .intelRoot)
        XCTAssertEqual(quote.version, 4)
        // The bytes kept for `VerifiedEnclave.tdxQuote` are the bundle's quote
        // without padding.
        let served = try XCTUnwrap(hexBytes((live["bundle"] as! [String: Any])["quote"] as! String))
        XCTAssertTrue(served.starts(with: quote.signedQuote))
        XCTAssertTrue(served.dropFirst(quote.signedQuote.count).allSatisfy { $0 == 0 })
        XCTAssertEqual(quote.signedQuote.count, 636 + Int(served.uint32LE(at: 632)))
        XCTAssertEqual(try PCKCertificate.pemChain(quote.pckChainPEM).count, 3)
        XCTAssertNotNil(served.firstRange(of: quote.pckChainPEM))
        XCTAssertEqual(hexString(quote.mrtd), EnclaveReference.malibuProduction.images[0].mrtd)
        // The capture has no event log, so it cannot prove app identity.
        assertFails(.eventLog) { try EnclaveVerifier.verify(keyConfig: keys, attestation: attestation, now: now) }
    }

    func testRealIntelQuotes() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T00:00:00Z"))
        let v5 = try Vectors.hexFile(Vectors.data("tdx_v5_quote.dat.hex"))
        XCTAssertEqual(try VerifiedTDXQuote.verify(v5, now: now, root: .intelRoot).version, 5)

        let v4 = try Vectors.hexFile(Vectors.data("tdx_v4_quote.dat.hex"))
        XCTAssertThrowsError(try VerifiedTDXQuote.verify(v4, now: now, root: .intelRoot)) {
            XCTAssertEqual(($0 as? QuoteError)?.code, .parse)
        }
        let trimmed = Bytes(v4.prefix(636 + Int(v4.uint32LE(at: 632))))
        XCTAssertEqual(try VerifiedTDXQuote.verify(trimmed, now: now, root: .intelRoot).version, 4)
        XCTAssertThrowsError(try VerifiedTDXQuote.verify(trimmed, now: now, root: FakeEnclave.root)) {
            XCTAssertEqual(($0 as? QuoteError)?.code, .chain)
        }
    }

    /// Every byte of a real quote is covered by a signature or a strict rule.
    func testChangingAnyByteOfARealQuoteIsRefused() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-10T00:00:00Z"))
        let quote = try Vectors.hexFile(Vectors.data("tdx_v5_quote.dat.hex"))
        DispatchQueue.concurrentPerform(iterations: quote.count) { index in
            var damaged = quote
            damaged[index] ^= 1
            XCTAssertNil(try? VerifiedTDXQuote.verify(damaged, now: now, root: .intelRoot), "byte \(index)")
        }
    }
}

/// Runs the freshly signed and damaged quotes malibu-core generates (see
/// Vectors/README.md). Skipped unless MALIBU_DCAP_CORPUS names their folder.
final class GeneratedCorpusTests: XCTestCase {
    private func folder() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["MALIBU_DCAP_CORPUS"] else {
            throw XCTSkip("MALIBU_DCAP_CORPUS is not set")
        }
        return URL(fileURLWithPath: path)
    }

    private func outcome(_ quote: Bytes, _ root: PCKCertificate, _ now: Date) -> String {
        do {
            _ = try VerifiedTDXQuote.verify(quote, now: now, root: root)
            return "VALID"
        } catch {
            return (error as? QuoteError)?.code.rawValue ?? "\(error)"
        }
    }

    private func root(_ name: String, _ fixtures: URL) throws -> PCKCertificate {
        switch name {
        case "intel": return .intelRoot
        case "synthetic": return try PCKCertificate(der: Vectors.hexFile(Data(contentsOf: fixtures.appendingPathComponent("synthetic/test_root.der.hex"))))
        default: return try PCKCertificate(der: Vectors.hexFile(Data(contentsOf: fixtures.appendingPathComponent("adversarial/root.der.hex"))))
        }
    }

    func testSharedManifest() throws {
        let fixtures = try folder().appendingPathComponent("fixtures")
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtures.appendingPathComponent("vectors.json"))) as! [String: Any]
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: manifest["now"] as! String))
        let vectors = manifest["vectors"] as! [[String: Any]]
        for vector in vectors {
            let file = vector["file"] as! String
            var quote = try Vectors.hexFile(Data(contentsOf: fixtures.appendingPathComponent(file)))
            if vector["trim_to_signed"] as? Bool == true { quote = Bytes(quote.prefix(636 + Int(quote.uint32LE(at: 632)))) }
            if let flip = vector["flip"] as? Int { quote[flip] ^= 1 }
            let expected = vector["valid"] as! Bool ? "VALID" : vector["error"] as! String
            XCTAssertEqual(outcome(quote, try root(vector["root"] as! String, fixtures), now), expected, "\(vector)")
        }
        print("shared manifest: \(vectors.count) vectors")
    }

    func testDifferentialCorpus() throws {
        let folder = try folder(), fixtures = folder.appendingPathComponent("fixtures")
        let stamp = try String(contentsOf: folder.appendingPathComponent("now.txt"), encoding: .utf8)
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: stamp.trimmingCharacters(in: .whitespacesAndNewlines)))
        let lines = try String(contentsOf: folder.appendingPathComponent("expected.txt"), encoding: .utf8).split(separator: "\n")
        for line in lines {
            let fields = line.split(separator: " ").map(String.init)
            let quote = Bytes(try Data(contentsOf: folder.appendingPathComponent(fields[1] + ".bin")))
            XCTAssertEqual(outcome(quote, try root(fields[0], fixtures), now), fields[2], fields[1])
        }
        print("differential corpus: \(lines.count) quotes")
    }
}
