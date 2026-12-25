# MalibuEnclave

A Swift library for iOS 17 and macOS 14 that sends chat completions only
Malibu's enclave can decrypt. The device verifies the enclave itself and encrypts
to exactly the key the hardware vouches for. It has no third-party
dependencies and does not use the Mac inference stack.

```swift
// Both lists are required and throw on an entry that is not a compose hash.
let allowed = try AllowedReleases(appReleaseList)    // empty refuses every release
let revoked = try RevocationList(version: listVersion, revoked: revokedReleases)
let client = try PrivateChatClient(model: model, apiKey: apiKey, allowedReleases: allowed, revocations: revoked)

switch await client.verify() {            // sends no prompt and no API key
case .verified(let enclave): show(enclave)
case .failed(let failure): show(failure.check)
}

let reply = try await client.send(requestJSON)
if case .attested = reply.modelHost { showPrivateLabel() }
for try await chunk in reply.body { append(chunk) }
```

`send` runs the same checks before the first request, every five minutes, and
whenever the enclave's key changes, including both release lists. If one fails it throws
`PrivateChatError.enclaveNotVerified` and encrypts and sends nothing to that key.
No option skips a check or falls back to plaintext.

## What is checked

`EnclaveCheck` lists every check in order: the served key, the Intel TDX quote
and its certificates up to the pinned Intel root, Intel's Quoting Enclave, the
debug and migration policy, the binding of the key to the hardware report, and
the firmware, operating system and app identity from the replayed boot log.
The rules are those of the other Malibu verifiers (malibu-core `sdk/js` and
`verify/`), except that app identity is always required here.

Then the running release, named by its compose hash, must not be on the
`RevocationList` (`revokedRelease`) and must be on the app's `AllowedReleases`
(`notOnList`). A revoked release fails as revoked even if the allowed list
names it. Failing only `notOnList` means the app needs an update listing the
release; `EnclaveCheckFailure.composeHash` names it. The library has no
default list. The app fetches, verifies and stores its revocation list; to
apply a newer one, make a new client, which keeps no verified key, and call
`invalidate()` on the old one.

If the enclave's key changes during `send` and the new key fails a check,
`send` throws `enclaveChangedAfterSend`: one copy had already left, encrypted
to the key verified before. `enclaveNotVerified` means nothing left.

An app that runs its own policy on the enclave before sending uses
`send(_:to:)` with the `VerifiedEnclave` it checked. The pin binds that
enclave's identity: key, `confinementHash` (the signed second half of the
report data), app, key provider, release, measurements and the exact quote
bytes (`tdxQuote`), but not `verifiedAt`. It encrypts only to that enclave and
never encrypts again to another one. If the enclave verified now differs in any
of those fields, it throws `requiredKeyNotCurrent` and sends nothing; if Malibu
answers that the enclave no longer holds the key, it throws
`requiredKeyRefused` after the one copy sealed to the approved key. Attestation
freshness is not checked: a re-check may accept an older attestation, but only
one that names the same enclave identity.

`VerifiedEnclave.tdxQuote` is the Intel TDX quote the checks ran on, exactly
as signed (zero padding after the signature data is dropped), and
`pckCertificateChainPEM` is the PEM certificate chain inside it (leaf first,
trailing NUL bytes dropped; the leaf's Intel SGX extension names the platform,
including its FMSPC). A policy that needs the hardware evidence itself, such as
an Intel TCB and collateral appraisal, reads it there instead of fetching the
attestation again, which may answer with another quote. Appraise the same
`VerifiedEnclave` you pass to `send(_:to:)`.

Malibu normally serves one quote per key, but does not guarantee it: the same
enclave can be quoted again, and `send(_:to:)` then throws
`requiredKeyNotCurrent` with the enclave verified now. When
`current.differsOnlyByQuote(from: approved)` is true, the key, release and
measurements are unchanged: re-run the policy that needs the quote on
`current`, then call `send(_:to: current)`. Otherwise treat `current` as a new
enclave and run the whole policy.

`reply.modelHost` is `.attested` only when the `X-Malibu-TEE` header says so
*and* the enclave names its evidence in the first event of the encrypted stream.
The header alone proves nothing, because anyone on the way could write it. A
reply that does not stream is never `.attested`, so an app that shows the label
must stream.

## What is not checked

- The platform's Intel TCB level and certificate revocation, which need live
  Intel collateral. `tdxQuote` carries what such a check needs.
- Freshness. A recorded attestation of an enclave that has since stopped still
  verifies. Prompts stay private because only that enclave held the private key.
- The evidence behind `.attested`. The device relies on the verified enclave for
  it, and so on every running release that Malibu's key provider authorized. It
  learns the answer with the reply, after the prompt was sent.

Malibu's gateway sees the account, model, whether the reply streams, the token
limit, message sizes and timing. HTTP status codes are not authenticated.
Requests send `User-Agent: Malibu` and an empty `Accept-Language`, so they
name neither the app version, the device, the OS nor the user's languages.

## Changing it

`Sources/MalibuEHBP` holds symlinks to `phase3-binary/Sources/MacProviderCore/EHBP`,
so the Mac apps and this library share one encryption implementation. It does
not verify anything and is therefore not a product of this package.

`EnclaveReference.malibuProduction` pins the published operating system images.
Before the service moves to a new image, ship an update that lists both.

```bash
swift test --package-path phase3-binary/app/MalibuEnclave
cd phase3-binary/app/MalibuEnclave && xcodebuild test -scheme MalibuEnclave \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

Set `MALIBU_LIVE_MODEL=<model>` to also check the enclave that is live now,
without sending a prompt. Without `MALIBU_LIVE_RELEASE=<compose hash>` it
passes when every check but the allowed list passes, and prints the release. `Tests/MalibuEnclaveTests/Vectors/README.md` describes
the shared vectors.
