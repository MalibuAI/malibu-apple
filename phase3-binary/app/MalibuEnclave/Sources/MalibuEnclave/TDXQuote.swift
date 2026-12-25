import CryptoKit
import Foundation

/// Why a quote was refused. The raw values are the stable codes shared with the
/// other Malibu verifiers (SPEC-054-R006).
struct QuoteError: Error {
    enum Code: String {
        case parse
        case noPCKChain = "no_pck_chain"
        case chain
        case qeSignature = "qe_signature"
        case qeIdentity = "qe_identity"
        case qeBinding = "qe_binding"
        case attestationKey = "attestation_key"
        case quoteSignature = "quote_signature"
        case tdPolicy = "td_policy"
    }

    let code: Code
    let detail: String

    init(_ code: Code, _ detail: String) {
        self.code = code
        self.detail = detail
    }
}

/// The signed contents of an Intel TDX quote. A value exists only after
/// `verify` accepted the quote.
struct VerifiedTDXQuote {
    /// The signed quote: header, TD report and signature data, without any
    /// zero padding that followed it.
    let signedQuote: Bytes
    let version: Int
    let reportData: Bytes
    let mrtd: Bytes
    /// RTMR0 to RTMR3.
    let rtmr: [Bytes]
    /// The PEM PCK certificate chain the quote embeds, leaf first, as it
    /// verified to the pinned root.
    let pckChainPEM: Bytes

    /// Verifies an Intel TDX v4/v5 quote offline: the PCK chain to `root`, the
    /// quoting enclave's signature and Intel identity, the attestation key it
    /// vouches for, the quote signature, and the TD policy (no debug, not
    /// migratable, Intel-signed TDX module).
    ///
    /// Not evaluated, because it needs live Intel collateral: the platform TCB
    /// level and certificate revocation.
    static func verify(_ raw: Bytes, now: Date, root: PCKCertificate) throws -> VerifiedTDXQuote {
        let quote = try ParsedQuote(raw)
        let leaf = try verifyChain(quote.pckChain, root: root, now: now)

        guard verifyP256(leaf.publicKey, signature: quote.qeReportSignature, over: quote.qeReport) else {
            throw QuoteError(.qeSignature, "quoting enclave report is not signed by the PCK key")
        }
        try checkQuotingEnclave(quote.qeReport)
        let qeReportData = quote.qeReport[320..<384]
        guard qeReportData.prefix(32).elementsEqual(sha256(quote.attestationKey + quote.qeAuthData)),
              qeReportData.suffix(32).allSatisfy({ $0 == 0 }) else {
            throw QuoteError(.qeBinding, "quoting enclave does not vouch for the attestation key")
        }
        guard let key = try? P256.Signing.PublicKey(x963Representation: [0x04] + quote.attestationKey) else {
            throw QuoteError(.attestationKey, "attestation key is not a valid P-256 point")
        }
        guard verifyP256(key, signature: quote.signature, over: quote.signedPart) else {
            throw QuoteError(.quoteSignature, "quote signature does not verify")
        }
        try checkPolicy(quote.body)
        return VerifiedTDXQuote(
            signedQuote: quote.signedQuote,
            version: quote.version,
            reportData: Bytes(quote.body[520..<584]),
            mrtd: Bytes(quote.body[136..<184]),
            rtmr: (0..<4).map { Bytes(quote.body[(328 + 48 * $0)..<(376 + 48 * $0)]) },
            pckChainPEM: quote.pckChain
        )
    }

    private static func verifyChain(_ pem: Bytes, root: PCKCertificate, now: Date) throws -> PCKCertificate {
        let chain = try PCKCertificate.pemChain(pem)
        guard chain.count == 2 || chain.count == 3 else {
            throw QuoteError(.chain, "PCK chain must have 2 or 3 certificates")
        }
        guard chain.count == 2 || chain[2] == root.der else {
            throw QuoteError(.chain, "embedded root is not the pinned Intel SGX Root CA")
        }
        let leaf = try PCKCertificate(der: chain[0])
        let ca = try PCKCertificate(der: chain[1])
        let caNames = ["Intel SGX PCK Platform CA", "Intel SGX PCK Processor CA"].map { Bytes($0.utf8) }
        guard ca.isCA, ca.hasKeyUsage, ca.canSignCertificates, caNames.contains(ca.commonName) else {
            throw QuoteError(.chain, "intermediate is not an Intel PCK Platform/Processor CA")
        }
        guard !leaf.isCA, leaf.commonName == Bytes("Intel SGX PCK Certificate".utf8), leaf.hasSGXExtension,
              !leaf.hasKeyUsage || leaf.canSignData else {
            throw QuoteError(.chain, "leaf is not an Intel SGX PCK certificate")
        }
        guard [leaf, ca, root].allSatisfy({ $0.isValid(at: now) }) else {
            throw QuoteError(.chain, "a certificate is outside its validity window (check the device clock)")
        }
        guard ca.isSigned(by: root), leaf.isSigned(by: ca) else {
            throw QuoteError(.chain, "PCK chain does not verify under the pinned Intel SGX Root CA")
        }
        return leaf
    }

    /// Intel's TD Quoting Enclave identity (Intel PCS, id TD_QE).
    private static func checkQuotingEnclave(_ report: Bytes) throws {
        let signer = hexBytes("dc9e2a7c6f948f17474e34a7fc43ed030f7c1563f1babddf6340c82e0e54a8c5")!
        let attributes = hexBytes("11000000000000000000000000000000")!
        let attributesMask = hexBytes("fbffffffffffffff0000000000000000")!
        guard report[128..<160].elementsEqual(signer),
              report.uint16LE(at: 256) == 2,
              zip(report[48..<64], attributesMask).map({ $0 & $1 }) == attributes,
              report.uint32LE(at: 16) == 0,
              report.uint16LE(at: 258) >= 4 else {
            throw QuoteError(.qeIdentity, "quote was not produced by Intel's TD Quoting Enclave")
        }
    }

    private static func checkPolicy(_ body: Bytes) throws {
        guard body[64..<112].allSatisfy({ $0 == 0 }) else {
            throw QuoteError(.tdPolicy, "TDX module is not signed by Intel")
        }
        let attributes = Bytes(body[120..<128])
        guard attributes[0] & 0x01 == 0 else { throw QuoteError(.tdPolicy, "enclave runs in debug mode") }
        guard attributes[3] & 0x20 == 0 else { throw QuoteError(.tdPolicy, "enclave can be migrated") }
        // Allowed: SEPT_VE_DISABLE, PKS, KL and PERFMON. Every other bit is refused.
        let allowed: Bytes = [0, 0, 0, 0xd0, 0, 0, 0, 0x80]
        guard zip(attributes, allowed).allSatisfy({ $0 & ~$1 == 0 }) else {
            throw QuoteError(.tdPolicy, "enclave has a disallowed TD attribute")
        }
        guard body[112..<120].allSatisfy({ $0 == 0 }) else {
            throw QuoteError(.tdPolicy, "TDX module attributes are not zero")
        }
    }
}

/// The unverified layout of a TDX v4/v5 quote with an embedded PCK chain.
private struct ParsedQuote {
    let version: Int
    let signedPart: Bytes
    let body: Bytes
    let signature: Bytes
    let attestationKey: Bytes
    let qeReport: Bytes
    let qeReportSignature: Bytes
    let qeAuthData: Bytes
    let pckChain: Bytes
    /// `raw` without the zero padding after the signature data.
    let signedQuote: Bytes

    static let maxQuoteBytes = 64 * 1024

    init(_ raw: Bytes) throws {
        guard (48...Self.maxQuoteBytes).contains(raw.count) else { throw QuoteError(.parse, "invalid quote length") }
        version = Int(raw.uint16LE(at: 0))
        guard version == 4 || version == 5 else { throw QuoteError(.parse, "unsupported quote version") }
        guard raw.uint32LE(at: 4) == 0x81 else { throw QuoteError(.parse, "quote is not for Intel TDX") }

        var quote = Reader(raw, offset: 48)
        if version == 4 {
            body = try quote.take(584)
        } else {
            let type = try quote.uint16()
            let size = try quote.length()
            guard (type == 2 && size == 584) || (type == 3 && size == 648) else {
                throw QuoteError(.parse, "unsupported TD report type")
            }
            body = try quote.take(size)
        }
        guard raw.uint16LE(at: 2) == 2 else { throw QuoteError(.parse, "unsupported attestation key type") }
        guard raw[12..<28].elementsEqual(hexBytes("939a7233f79c4ca9940a0db3957f0607")!) else {
            throw QuoteError(.qeIdentity, "quoting enclave vendor is not Intel")
        }
        signedPart = Bytes(raw[..<quote.offset])
        var signed = Reader(try quote.take(try quote.length()))
        guard raw[quote.offset...].allSatisfy({ $0 == 0 }) else {
            throw QuoteError(.parse, "quote has unsigned trailing data")
        }
        signedQuote = Bytes(raw[..<quote.offset])

        signature = try signed.take(64)
        attestationKey = try signed.take(64)
        guard try signed.uint16() == 6 else { throw QuoteError(.noPCKChain, "quote embeds no quoting enclave report") }
        var certification = Reader(try signed.take(try signed.length()))
        guard signed.isAtEnd else { throw QuoteError(.parse, "signature data has trailing bytes") }

        qeReport = try certification.take(384)
        qeReportSignature = try certification.take(64)
        qeAuthData = try certification.take(try certification.uint16())
        guard try certification.uint16() == 5 else { throw QuoteError(.noPCKChain, "quote embeds no PCK chain") }
        let chainLength = try certification.length()
        guard chainLength <= 32 * 1024 else { throw QuoteError(.parse, "PCK chain is too large") }
        pckChain = try certification.take(chainLength)
        guard certification.isAtEnd else { throw QuoteError(.parse, "certification data has trailing bytes") }
    }

    private struct Reader {
        let bytes: Bytes
        var offset: Int

        init(_ bytes: Bytes, offset: Int = 0) {
            self.bytes = bytes
            self.offset = offset
        }

        var isAtEnd: Bool { offset == bytes.count }

        mutating func take(_ count: Int) throws -> Bytes {
            guard count <= bytes.count - offset else { throw QuoteError(.parse, "quote is truncated") }
            defer { offset += count }
            return Bytes(bytes[offset..<(offset + count)])
        }

        mutating func uint16() throws -> Int { Int(try take(2).uint16LE(at: 0)) }

        mutating func length() throws -> Int {
            let value = try take(4).uint32LE(at: 0)
            guard value <= UInt32(ParsedQuote.maxQuoteBytes) else {
                throw QuoteError(.parse, "quote length field exceeds the limit")
            }
            return Int(value)
        }
    }
}

extension PCKCertificate {
    /// Intel SGX Root CA, as published at certificates.trustedservices.intel.com.
    static let intelRoot: PCKCertificate = {
        let der = Bytes(Data(base64Encoded: """
            MIICjzCCAjSgAwIBAgIUImUM1lqdNInzg7SVUr9QGzknBqwwCgYIKoZIzj0EAwIw\
            aDEaMBgGA1UEAwwRSW50ZWwgU0dYIFJvb3QgQ0ExGjAYBgNVBAoMEUludGVsIENv\
            cnBvcmF0aW9uMRQwEgYDVQQHDAtTYW50YSBDbGFyYTELMAkGA1UECAwCQ0ExCzAJ\
            BgNVBAYTAlVTMB4XDTE4MDUyMTEwNDUxMFoXDTQ5MTIzMTIzNTk1OVowaDEaMBgG\
            A1UEAwwRSW50ZWwgU0dYIFJvb3QgQ0ExGjAYBgNVBAoMEUludGVsIENvcnBvcmF0\
            aW9uMRQwEgYDVQQHDAtTYW50YSBDbGFyYTELMAkGA1UECAwCQ0ExCzAJBgNVBAYT\
            AlVTMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEC6nEwMDIYZOj/iPWsCzaEKi7\
            1OiOSLRFhWGjbnBVJfVnkY4u3IjkDYYL0MxO4mqsyYjlBalTVYxFP2sJBK5zlKOB\
            uzCBuDAfBgNVHSMEGDAWgBQiZQzWWp00ifODtJVSv1AbOScGrDBSBgNVHR8ESzBJ\
            MEegRaBDhkFodHRwczovL2NlcnRpZmljYXRlcy50cnVzdGVkc2VydmljZXMuaW50\
            ZWwuY29tL0ludGVsU0dYUm9vdENBLmRlcjAdBgNVHQ4EFgQUImUM1lqdNInzg7SV\
            Ur9QGzknBqwwDgYDVR0PAQH/BAQDAgEGMBIGA1UdEwEB/wQIMAYBAf8CAQEwCgYI\
            KoZIzj0EAwIDSQAwRgIhAOW/5QkR+S9CiSDcNoowLuPRLsWGf/Yi7GSX94BgwTwg\
            AiEA4J0lrHoMs+Xo5o/sX6O9QWxHRAvZUGOdRQ7cvqRXaqI=
            """)!)
        precondition(
            hexString(sha256(der)) == "44a0196b2b99f889b8e149e95b807a350e7424964399e885a7cbb8ccfab674d3",
            "pinned Intel SGX Root CA is damaged"
        )
        return try! PCKCertificate(der: der)
    }()
}
