# Sealed OpenSSL bottle and release runners

The protected release jobs verify our own release signatures and checksums,
and sign, with a root-owned copy of OpenSSL that
`scripts/install-sealed-release-openssl.sh` pours from one reviewed Homebrew
bottle pinned by content digest. These jobs run on GitHub's Apple Silicon
images:

| Workflow | Job | Runner |
| --- | --- | --- |
| `release.yml` | `openssl_preflight`, `sign_publish` | `macos-15` |
| `release.yml` | `build` (Swift 6.3, Xcode 26.6) | `macos-26` |
| `promote-acceptance-candidate.yml` | `promote` | `macos-15` |
| `renew-release-discovery-head.yml` | `renew` | `macos-15` |
| `verify-live-coordinator-release-rollout.yml` | `verify` | `macos-15` |

The other jobs in these workflows (`verify_provider_runtime`, `verify_public`,
`anonymous-smoke`) also run on `macos-15`.
`scripts/test-release-security-posture.sh` fails if any job in these workflows
names a runner other than `macos-15` or `macos-26`.

## Pinned bottle

- openssl@3 3.6.3, bottle tag `arm64_sequoia`, rebuild 1
- bottle sha256 `f8b0b5b2eda9321265b7483ce7ea167012c32afed73a127e8e18ebe9f1d9dffe`
- embedded formula (`.brew/openssl@3.rb`) sha256
  `204067e3af016bba4246c64454f8a1a8d56916dd2f6d021b7bf5dcd13166374b`
- source: Homebrew's GHCR index `ghcr.io/homebrew/core/openssl/3:3.6.3-1`,
  the same index as the 3.6.3 `sequoia` (Intel) bottle used before
- mirror: prerelease `sealed-openssl-mirror-3.6.3-1` of this repository, asset
  `openssl3-bottle-<bottle sha256>.tar.gz`

The installer downloads from GHCR first. Only if that download fails does it
download the mirror asset. Both paths go through the same bottle and
embedded-formula digest checks; a digest mismatch exits and never falls back.

The mirror release is a prerelease that is never marked latest, and its tag
matches neither `v*` nor `release-discovery-v1-*`, so the CLI self-updater,
`install.sh`, Malibu.app and release discovery never select it. Immutable
releases are on, so its assets cannot be replaced. Never delete a mirror tag
that a merged installer still names.

## Re-pin procedure

Do this in one reviewed PR whenever the pinned bottle has to change.

1. List the bottles in the new GHCR index and pick the `arm64_sequoia` one:

   ```bash
   curl -s -H 'Authorization: Bearer QQ==' \
     -H 'Accept: application/vnd.oci.image.index.v1+json' \
     https://ghcr.io/v2/homebrew/core/openssl/3/manifests/<version>[-<rebuild>] |
     python3 -c 'import json,sys; [print(m["annotations"]["org.opencontainers.image.ref.name"], m["annotations"]["sh.brew.bottle.digest"]) for m in json.load(sys.stdin)["manifests"]]'
   ```

2. Download the blob by digest, check its sha256, list its five sealed files
   and take the sha256 of `openssl@3/<version>/.brew/openssl@3.rb`.
3. Create a new mirror prerelease `sealed-openssl-mirror-<version>-<rebuild>`
   with `--prerelease --latest=false`, upload the bottle as
   `openssl3-bottle-<sha256>.tar.gz`, then download it anonymously and check
   its sha256.
4. Update the constants in `scripts/install-sealed-release-openssl.sh` and the
   matching literals in `scripts/test-release-security-posture.sh`.
5. Prove the installer on an arm64 `macos-15` runner with a throwaway
   push-only workflow (no secrets, no environment) before merging, including
   the mirror path.

## Pending rollout checks

- [x] Mirror prerelease `sealed-openssl-mirror-3.6.3-1` exists (immutable,
      not latest), and an anonymous download of its asset matches the pinned
      sha256. The installer's fallback to it was proven on an arm64 `macos-15`
      runner with the GHCR blob made unreachable.
- [ ] The first CLI release after this change passes `openssl_preflight`,
      `build`, `sign_publish`, promotion, renewal and rollout verification on
      the Apple Silicon runners.
