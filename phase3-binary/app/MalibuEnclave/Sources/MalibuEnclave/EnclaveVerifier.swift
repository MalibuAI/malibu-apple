import Foundation

/// Decides whether a served key belongs to Malibu's enclave. Pure: everything
/// it trusts is the pinned Intel root and the published reference values.
/// Port of malibu-core `sdk/js/src/attestation.ts` with app identity mandatory.
enum EnclaveVerifier {
    static let maxAttestationBytes = 512 * 1024

    struct Bundle: Decodable {
        let ohttp_keys_sha256: String?
        let report_data_hex: String?
        let confinement_hash: String?
        let attested: Bool?
        let quote: String?
        let event_log: String?
    }

    static func verify(
        keyConfig: Data,
        attestation: Data,
        now: Date,
        root: PCKCertificate = .intelRoot,
        reference: EnclaveReference = .malibuProduction
    ) throws -> VerifiedEnclave {
        let (quote, bundle) = try verifyQuote(keyConfig: keyConfig, attestation: attestation, now: now, root: root)
        let log = try verifyIdentity(of: quote, eventLog: bundle.event_log, reference: reference)
        return VerifiedEnclave(
            keyConfigSHA256: hexString(sha256(keyConfig)),
            confinementHash: hexString(quote.reportData.suffix(32)),
            appID: log.appID,
            keyProviderID: log.keyProviderID,
            composeHash: log.composeHash,
            mrtd: hexString(quote.mrtd),
            rtmr: quote.rtmr.map { hexString($0) },
            tdxQuote: Data(quote.signedQuote),
            // Intel's chain data often ends in a NUL terminator, which is not PEM.
            pckCertificateChainPEM: Data(quote.pckChainPEM.reversed().drop(while: { $0 == 0 }).reversed()),
            verifiedAt: now
        )
    }

    /// Proves that genuine Intel TDX hardware vouches for `keyConfig`. This
    /// alone does not say whose enclave it is: see `verifyIdentity`.
    static func verifyQuote(
        keyConfig: Data,
        attestation: Data,
        now: Date,
        root: PCKCertificate
    ) throws -> (VerifiedTDXQuote, Bundle) {
        guard attestation.count <= maxAttestationBytes,
              let bundle = try? JSONDecoder().decode(Bundle.self, from: attestation) else {
            throw EnclaveCheckFailure(.attestationFormat, "attestation is not a valid bundle")
        }
        let keyHash = sha256(keyConfig)
        guard !keyConfig.isEmpty, hexBytes(bundle.ohttp_keys_sha256 ?? "") == keyHash else {
            throw EnclaveCheckFailure(.keyBinding, "attestation names a different key than the one served")
        }
        guard let reportData = hexBytes(bundle.report_data_hex ?? ""), reportData.count == 64 else {
            throw EnclaveCheckFailure(.attestationFormat, "report data must be 64 bytes")
        }
        let confinement = trimmedASCII(bundle.confinement_hash ?? "")
        let expectedTail = confinement.isEmpty
            ? Bytes(repeating: 0, count: 32)
            : hexBytes(String(decoding: confinement, as: UTF8.self))
        guard let expectedTail, expectedTail.count == 32 else {
            throw EnclaveCheckFailure(.attestationFormat, "confinement hash must be 32 bytes")
        }
        guard bundle.attested == true, let rawQuote = hexBytes(bundle.quote ?? "") else {
            throw EnclaveCheckFailure(.attestationFormat, "attestation carries no hardware quote")
        }

        let quote: VerifiedTDXQuote
        do {
            quote = try VerifiedTDXQuote.verify(rawQuote, now: now, root: root)
        } catch let error as QuoteError {
            throw EnclaveCheckFailure(error.code.check, error.detail)
        }
        // The signed value decides; the copy in the bundle must agree with it.
        guard quote.reportData == keyHash + expectedTail else {
            throw EnclaveCheckFailure(.reportData, "the hardware does not vouch for the served key")
        }
        guard quote.reportData == reportData else {
            throw EnclaveCheckFailure(.reportData, "signed report data differs from the bundle")
        }
        return (quote, bundle)
    }

    static func verifyIdentity(
        of quote: VerifiedTDXQuote,
        eventLog: String?,
        reference: EnclaveReference
    ) throws -> EventLog {
        guard reference.images.contains(where: { image in
            image.rtmr.count == 3 && hexBytes(image.mrtd) == quote.mrtd
                && zip(image.rtmr, quote.rtmr).allSatisfy { hexBytes($0) == $1 }
        }) else {
            throw EnclaveCheckFailure(.imageMeasurements, "firmware or operating system is not a published Malibu image")
        }
        guard let eventLog else { throw EnclaveCheckFailure(.eventLog, "attestation has no event log") }
        let log = try EventLog(json: eventLog, replaying: quote.rtmr)
        guard sameBytes(log.appID, reference.appID) else {
            throw EnclaveCheckFailure(.appIdentity, "enclave runs a different app")
        }
        guard sameBytes(log.keyProviderID, reference.keyProviderID) else {
            throw EnclaveCheckFailure(.appIdentity, "enclave uses a different key provider")
        }
        return log
    }
}

extension QuoteError.Code {
    var check: EnclaveCheck {
        switch self {
        case .parse, .noPCKChain: return .quoteFormat
        case .chain: return .certificateChain
        case .qeSignature, .qeIdentity, .qeBinding: return .quotingEnclave
        case .attestationKey, .quoteSignature: return .quoteSignature
        case .tdPolicy: return .enclavePolicy
        }
    }
}
