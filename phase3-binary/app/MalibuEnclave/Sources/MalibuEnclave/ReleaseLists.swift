import Foundation

/// The enclave releases an app accepts, named by compose hash: the SHA-256 of
/// the deployed app definition that the enclave's boot log records.
///
/// The hardware checks prove Malibu's app under Malibu's key provider, which
/// any release Malibu builds would pass. This list narrows that to the exact
/// releases the app was built to trust. An empty list accepts nothing.
public struct AllowedReleases: Sendable, Equatable {
    /// Lowercase hex, 64 characters each.
    public let composeHashes: Set<String>

    /// - Parameter composeHashes: Hex compose hashes, 64 characters each, in
    ///   either case.
    /// - Throws: `PrivateChatError.invalidRequest` if an entry is not a hash.
    public init(_ composeHashes: [String]) throws {
        self.composeHashes = try releaseHashes(composeHashes)
    }

    public func contains(_ composeHash: String) -> Bool { composeHashes.contains(composeHash.lowercased()) }
}

/// Releases that must never be used again, even if an allowed list names them.
///
/// The app fetches, verifies and stores the signed list; the client only
/// enforces it. To apply a newer list, make a new client with it: a client
/// keeps the list it was made with, and a new client keeps no verified key.
public struct RevocationList: Sendable, Equatable {
    /// Goes only up between lists. The client does not compare versions; the
    /// app refuses a list older than the one it has.
    public let version: Int
    /// Lowercase hex, 64 characters each.
    public let revokedReleases: Set<String>

    /// - Throws: `PrivateChatError.invalidRequest` if `version` is below 1 or
    ///   an entry is not a hash.
    public init(version: Int, revoked: [String]) throws {
        guard version >= 1 else { throw PrivateChatError.invalidRequest("revocation list version must be 1 or more") }
        self.version = version
        revokedReleases = try releaseHashes(revoked)
    }

    public func contains(_ composeHash: String) -> Bool { revokedReleases.contains(composeHash.lowercased()) }
}

private func releaseHashes(_ hashes: [String]) throws -> Set<String> {
    try Set(hashes.map { hash in
        let lower = hash.lowercased()
        guard lower.utf8.count == 64, lower.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            throw PrivateChatError.invalidRequest("a release must be a 64-character hex compose hash")
        }
        return lower
    })
}

extension EnclaveVerifier {
    /// The last two checks: a revoked release is refused even when the allowed
    /// list names it, so a retired release that comes back reads as revoked.
    static func checkRelease(_ composeHash: String, allowed: AllowedReleases, revoked: RevocationList) throws {
        guard !revoked.contains(composeHash) else {
            throw EnclaveCheckFailure(.revokedRelease, "release \(composeHash) is revoked", composeHash: composeHash)
        }
        guard allowed.contains(composeHash) else {
            throw EnclaveCheckFailure(.notOnList, "release \(composeHash) is not on this app's list", composeHash: composeHash)
        }
    }
}
