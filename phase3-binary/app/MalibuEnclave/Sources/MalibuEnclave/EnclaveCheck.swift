import Foundation

/// The checks an enclave must pass before anything is encrypted to it, in the
/// order they run.
public enum EnclaveCheck: String, Sendable, CaseIterable {
    /// Malibu served exactly one usable encryption key.
    case keyDiscovery
    /// Malibu served a hardware attestation for that key.
    case attestationFetch
    /// The attestation bundle is well formed and carries a hardware quote.
    case attestationFormat
    /// The bundle names the key that was served.
    case keyBinding
    /// The hardware quote is a complete Intel TDX v4/v5 quote.
    case quoteFormat
    /// The quote's certificates lead to the pinned Intel SGX Root CA.
    case certificateChain
    /// The quote comes from Intel's own TD Quoting Enclave.
    case quotingEnclave
    /// The quote's signature verifies.
    case quoteSignature
    /// The enclave cannot be debugged or migrated and runs on Intel's TDX module.
    case enclavePolicy
    /// The hardware-signed report data contains the hash of the served key.
    case reportData
    /// Firmware and operating system match Malibu's published measurements.
    case imageMeasurements
    /// The boot event log reproduces the hardware-signed registers.
    case eventLog
    /// The enclave runs Malibu's app under Malibu's key provider.
    case appIdentity
    /// The running release is not on the revocation list.
    case revokedRelease
    /// The running release is on the app's list of allowed releases. Failing
    /// only this check means the app needs an update, not that the enclave is
    /// wrong.
    case notOnList
}

/// Which check failed. Nothing was encrypted or sent to the key that failed it.
public struct EnclaveCheckFailure: Error, Sendable, Equatable {
    public let check: EnclaveCheck
    /// Diagnostic text in English, not meant as interface copy.
    public let detail: String

    /// True when the evidence could not be fetched, so nothing was disproved:
    /// the device may be offline or Malibu may be unavailable.
    public let isUnreachable: Bool

    /// The running release, set when `check` is `revokedRelease` or
    /// `notOnList`: every other check passed, so the hash is verified.
    public let composeHash: String?

    init(_ check: EnclaveCheck, _ detail: String, isUnreachable: Bool = false, composeHash: String? = nil) {
        self.check = check
        self.detail = detail
        self.isUnreachable = isUnreachable
        self.composeHash = composeHash
    }
}

public enum EnclaveVerification: Sendable, Equatable {
    case verified(VerifiedEnclave)
    case failed(EnclaveCheckFailure)
}

/// An enclave that passed every `EnclaveCheck` on this device.
///
/// Not covered: Intel's TCB level and certificate revocation for the host
/// platform, which need live Intel collateral. A caller-side policy can
/// appraise them from `tdxQuote` and `pckCertificateChainPEM`, the evidence
/// these checks passed on. `composeHash` names the release
/// that is running; it is on the app's allowed list and not revoked. The attestation carries no timestamp, so a recorded
/// one of an enclave that has since stopped still verifies; only that enclave
/// ever held the matching private key.
public struct VerifiedEnclave: Sendable, Equatable {
    /// SHA-256 of the key configuration the hardware vouches for, lowercase hex.
    public let keyConfigSHA256: String
    /// The last 32 bytes of the report data the hardware signed, lowercase hex:
    /// the enclave's confinement hash, or 64 zeros when it declares none. The
    /// first 32 bytes are the key hash above. A caller-side policy can check it
    /// and then pass this enclave to `send(_:to:)`.
    public let confinementHash: String
    public let appID: String
    public let keyProviderID: String
    /// SHA-256 of the deployed app definition, from the replayed event log.
    public let composeHash: String
    public let mrtd: String
    /// RTMR0 to RTMR3.
    public let rtmr: [String]
    /// The Intel TDX quote these checks verified: header, TD report and
    /// signature data exactly as signed. Zero padding Malibu may append after
    /// the signature data is dropped, so this is the quote a strict appraiser
    /// expects. Every field above comes from it. Give it to a caller-side
    /// appraisal that needs the quote itself, for example Intel TCB and
    /// collateral checks, instead of fetching the attestation again: a second
    /// fetch may answer with another quote.
    ///
    /// `send(_:to:)` requires the enclave it verifies at send time to carry
    /// this exact quote. Malibu normally serves one quote per key, but that is
    /// not guaranteed: the same enclave can be quoted again. See
    /// `differsOnlyByQuote(from:)` for the recovery.
    public let tdxQuote: Data
    /// The PCK certificate chain embedded in `tdxQuote`, as PEM, leaf first,
    /// without trailing NUL bytes. It verified to the pinned Intel root; the
    /// leaf names the platform (its Intel SGX extension carries the FMSPC).
    /// Revocation is not checked.
    public let pckCertificateChainPEM: Data
    /// When this device ran the checks.
    public let verifiedAt: Date

    /// True when `other` is the same enclave under the same key, but carries
    /// another quote: every field but `tdxQuote`, `pckCertificateChainPEM` and
    /// `verifiedAt` matches. This is how `PrivateChatError.requiredKeyNotCurrent`
    /// looks when the enclave was only quoted again. To recover, run the
    /// caller-side policy that needs the quote (for example the TCB appraisal)
    /// on `other`, then call `send(_:to: other)`. False when the quotes are
    /// equal, and when any other field differs.
    public func differsOnlyByQuote(from other: VerifiedEnclave) -> Bool {
        tdxQuote != other.tdxQuote && hasSameIdentity(as: other)
    }

    /// Whether `other` is the same enclave: every field but `verifiedAt`,
    /// including the exact quote bytes.
    func isSameEnclave(as other: VerifiedEnclave) -> Bool {
        tdxQuote == other.tdxQuote && hasSameIdentity(as: other)
    }

    /// Every field but `tdxQuote`, `pckCertificateChainPEM` (part of the
    /// quote) and `verifiedAt`.
    private func hasSameIdentity(as other: VerifiedEnclave) -> Bool {
        sameBytes(keyConfigSHA256, other.keyConfigSHA256) && sameBytes(confinementHash, other.confinementHash)
            && sameBytes(appID, other.appID) && sameBytes(keyProviderID, other.keyProviderID)
            && sameBytes(composeHash, other.composeHash) && sameBytes(mrtd, other.mrtd)
            && rtmr.count == other.rtmr.count && zip(rtmr, other.rtmr).allSatisfy { sameBytes($0, $1) }
    }
}
