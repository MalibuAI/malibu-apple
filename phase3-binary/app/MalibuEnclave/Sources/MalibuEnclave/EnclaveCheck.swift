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
}

/// Which check failed. Nothing was encrypted or sent to the key that failed it.
public struct EnclaveCheckFailure: Error, Sendable, Equatable {
    public let check: EnclaveCheck
    /// Diagnostic text in English, not meant as interface copy.
    public let detail: String

    /// True when the evidence could not be fetched, so nothing was disproved:
    /// the device may be offline or Malibu may be unavailable.
    public let isUnreachable: Bool

    init(_ check: EnclaveCheck, _ detail: String, isUnreachable: Bool = false) {
        self.check = check
        self.detail = detail
        self.isUnreachable = isUnreachable
    }
}

public enum EnclaveVerification: Sendable, Equatable {
    case verified(VerifiedEnclave)
    case failed(EnclaveCheckFailure)
}

/// An enclave that passed every `EnclaveCheck` on this device.
///
/// Not covered: Intel's TCB level and certificate revocation for the host
/// platform, which need live Intel collateral. The check proves Malibu's app
/// under Malibu's key provider, not one exact release; `composeHash` names the
/// release that is running. The attestation carries no timestamp, so a recorded
/// one of an enclave that has since stopped still verifies; only that enclave
/// ever held the matching private key.
public struct VerifiedEnclave: Sendable, Equatable {
    /// SHA-256 of the key configuration the hardware vouches for, lowercase hex.
    public let keyConfigSHA256: String
    public let appID: String
    public let keyProviderID: String
    /// SHA-256 of the deployed app definition, from the replayed event log.
    public let composeHash: String
    public let mrtd: String
    /// RTMR0 to RTMR3.
    public let rtmr: [String]
    /// When this device ran the checks.
    public let verifiedAt: Date
}
