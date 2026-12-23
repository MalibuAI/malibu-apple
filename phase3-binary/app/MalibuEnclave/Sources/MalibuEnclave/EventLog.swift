import Foundation

/// The app identity recorded in a dstack boot event log, after the log was
/// replayed against the registers of a verified quote (malibu-core
/// `sdk/reference/APP-IDENTITY.md`).
struct EventLog {
    let appID: String
    let keyProviderID: String
    let composeHash: String

    static let maxEntries = 2048
    /// dstack's runtime event type, which every RTMR3 entry must carry.
    static let runtimeEventType: UInt32 = 0x0800_0001

    private struct Entry: Decodable {
        let imr: Int
        let event_type: UInt32
        let digest: String
        let event: String?
        let event_payload: String?
    }

    private struct KeyProvider: Decodable {
        let name: String
        let id: String
    }

    /// The replay binds only digests, so each RTMR3 entry's name and payload
    /// must also reproduce its digest; otherwise a served log could relabel
    /// genuine events.
    init(json: String, replaying rtmr: [Bytes]) throws {
        guard let entries = try? JSONDecoder().decode([Entry].self, from: Data(json.utf8)), !entries.isEmpty else {
            throw EnclaveCheckFailure(.eventLog, "event log is not a non-empty list of events")
        }
        guard entries.count <= Self.maxEntries else {
            throw EnclaveCheckFailure(.eventLog, "event log has too many entries")
        }
        var registers = [Bytes](repeating: Bytes(repeating: 0, count: 48), count: 4)
        var composeHashes = [String](), appIDs = [String](), keyProviders = [String]()
        for (index, entry) in entries.enumerated() {
            guard registers.indices.contains(entry.imr), let digest = hexBytes(entry.digest), digest.count == 48 else {
                throw EnclaveCheckFailure(.eventLog, "event \(index) has an invalid register or digest")
            }
            registers[entry.imr] = sha384(registers[entry.imr] + digest)
            guard entry.imr == 3 else { continue }

            let name = entry.event ?? ""
            let trimmed = trimmedASCII(entry.event_payload ?? "")
            let payload = trimmed.isEmpty ? [] : hexBytes(String(decoding: trimmed, as: UTF8.self))
            guard entry.event_type == Self.runtimeEventType, let payload,
                  sha384(Self.digestInput(type: entry.event_type, name: name, payload: payload)) == digest else {
                throw EnclaveCheckFailure(.eventLog, "event \(index) does not reproduce its digest")
            }
            if sameBytes(name, "compose-hash") {
                composeHashes.append(hexString(payload))
            } else if sameBytes(name, "app-id") {
                appIDs.append(hexString(payload))
            } else if sameBytes(name, "key-provider") {
                keyProviders.append(Self.keyProviderID(payload) ?? "")
            }
        }
        guard registers == rtmr else {
            throw EnclaveCheckFailure(.eventLog, "event log does not reproduce the signed registers")
        }
        guard composeHashes.count == 1, composeHashes[0].utf8.count == 64 else {
            throw EnclaveCheckFailure(.eventLog, "event log must contain exactly one valid compose-hash event")
        }
        guard appIDs.count == 1, appIDs[0].utf8.count == 40 else {
            throw EnclaveCheckFailure(.appIdentity, "event log must contain exactly one valid app-id event")
        }
        guard keyProviders.count == 1, !keyProviders[0].isEmpty else {
            throw EnclaveCheckFailure(.appIdentity, "event log must contain exactly one valid key-provider event")
        }
        appID = appIDs[0]
        keyProviderID = keyProviders[0]
        composeHash = composeHashes[0]
    }

    static func digestInput(type: UInt32, name: String, payload: Bytes) -> Bytes {
        (0..<4).map { UInt8(truncatingIfNeeded: type >> (8 * $0)) } + [0x3a] + Bytes(name.utf8) + [0x3a] + payload
    }

    /// The id in a `{"name":"kms","id":"<lowercase hex>"}` payload.
    private static func keyProviderID(_ payload: Bytes) -> String? {
        guard payload.count <= 4096,
              let provider = try? JSONDecoder().decode(KeyProvider.self, from: Data(payload)),
              sameBytes(provider.name, "kms"), isLowerHex(Bytes(provider.id.utf8)) else { return nil }
        return provider.id
    }
}
