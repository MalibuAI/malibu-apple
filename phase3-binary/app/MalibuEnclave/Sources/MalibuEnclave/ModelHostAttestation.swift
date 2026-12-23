import Foundation

/// The `X-Malibu-TEE` response header. It is not authenticated: anyone between
/// the enclave and the phone could write it, so it can only lower the answer
/// `ModelHostAttestation` gives, never raise it.
struct TEEHeader: Equatable {
    static let name = "X-Malibu-TEE"

    enum Upstream: Equatable {
        /// The model host was verified by the enclave (`gpu-tee-attested`).
        case gpuTEEAttested
        /// The enclave reached the model host over TLS without verifying it
        /// (`tls-unmeasured`).
        case tlsUnmeasured
        /// Missing or a value this version does not know.
        case unknown
    }

    /// All `key=value` pairs, for example `ehbp` and `attestation`.
    let fields: [String: String]
    let upstream: Upstream

    /// Nil when the header is not version 1 or is malformed.
    init?(_ value: String) {
        var fields = [String: String]()
        for part in value.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            guard pair.count == 2, fields.updateValue(String(pair[1]), forKey: String(pair[0])) == nil else { return nil }
        }
        guard fields["v"] == "1" else { return nil }
        self.fields = fields
        switch fields["upstream"] {
        case "gpu-tee-attested": upstream = .gpuTEEAttested
        case "tls-unmeasured": upstream = .tlsUnmeasured
        default: upstream = .unknown
        }
    }
}

/// Whether the verified enclave also verified the machine that runs the model.
public enum ModelHostAttestation: Sendable, Equatable {
    /// The enclave named its evidence inside the encrypted reply. The value is
    /// that evidence's SHA-256 in lowercase hex. The phone relies on the enclave,
    /// and so on the release it runs (`VerifiedEnclave.composeHash`), for this
    /// check; it does not verify the evidence itself.
    case attested(evidenceSHA256: String)
    case notAttested(Reason)

    public enum Reason: String, Sendable {
        /// Malibu says the model host was not verified.
        case upstreamUnmeasured
        /// The request did not stream. This library defines the answer for
        /// streaming replies only.
        case replyNotStreamed
        /// The `X-Malibu-TEE` header is missing or not understood.
        case headerMissingOrUnknown
        /// The header claims a verified host but the encrypted reply does not.
        case evidenceMissing
        /// The header and the encrypted reply name different evidence.
        case evidenceMismatch
    }

    static let evidenceHeader = "X-Malibu-Upstream-Evidence"

    init(teeHeader: String?, evidenceHeader: String?, sealedEvidence: String?) {
        switch teeHeader.flatMap(TEEHeader.init)?.upstream {
        case .tlsUnmeasured:
            self = .notAttested(.upstreamUnmeasured)
        case .unknown, nil:
            self = .notAttested(.headerMissingOrUnknown)
        case .gpuTEEAttested:
            guard let sealedEvidence else {
                self = .notAttested(.evidenceMissing)
                return
            }
            if let evidenceHeader, SealedEvidence.digest(evidenceHeader) != sealedEvidence {
                self = .notAttested(.evidenceMismatch)
            } else {
                self = .attested(evidenceSHA256: sealedEvidence)
            }
        }
    }
}

/// The evidence digest the enclave writes as the first event of an encrypted
/// stream.
enum SealedEvidence {
    static let streamPrefix = Bytes(": malibu-upstream-evidence sha256:".utf8)
    /// Prefix, 64 hex digits and the blank line that ends the event.
    static let streamEventLength = streamPrefix.count + 64 + 2

    /// True once `head` is enough to decide whether a stream has evidence.
    static func isDecidable(_ head: Bytes) -> Bool {
        head.count >= streamEventLength || !streamPrefix.starts(with: head.prefix(streamPrefix.count))
    }

    /// Only the very first event counts: later text can be model output.
    static func inStream(_ head: Bytes) -> String? {
        guard head.count >= streamEventLength, head.starts(with: streamPrefix) else { return nil }
        let event = head.prefix(streamEventLength)
        let digest = event.dropFirst(streamPrefix.count).dropLast(2)
        guard event.suffix(2).elementsEqual([0x0a, 0x0a]), isLowerHex(digest) else { return nil }
        return String(decoding: digest, as: UTF8.self)
    }

    /// The hex digits of `sha256:<64 lowercase hex>`.
    static func digest(_ value: String) -> String? {
        let bytes = Bytes(value.utf8), prefix = Bytes("sha256:".utf8)
        guard bytes.starts(with: prefix), isLowerHex(bytes.dropFirst(prefix.count), count: 64) else { return nil }
        return String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
    }
}
