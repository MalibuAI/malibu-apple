# Shared verification vectors

Unmodified copies from [MalibuAI/malibu-core](https://github.com/MalibuAI/malibu-core).
Change them there first, then copy them here.

| File | Source |
|---|---|
| `tee-app-identity-corpus.json`, `ehbp-vectors.json` | `sdk/test-vectors/` |
| `malibu-tee-reference.json` | `sdk/reference/` |
| `tdx_v4_quote.dat.hex`, `tdx_v5_quote.dat.hex` | `verify/internal/tee/testdata/dcap/` |

The two `tdx_*` files are Intel quotes from
[google/go-tdx-guest](https://github.com/google/go-tdx-guest) (commit
`e38a164ba10ea0d4f8ec5411e121fca73c8c47e7`), hex-encoded, under the Apache
License 2.0 in `LICENSE-APACHE-2.0`. The v4 file ends with a 39-byte marker
after the signed data; the tests check that it is refused as shipped and
accepted once trimmed.

malibu-core also generates freshly signed quotes and damaged variants on demand.
To check them against this package:

```bash
(cd ../malibu-core/verify && DCAP_DIFF_OUT=/tmp/dcap go test -run TestDCAPDifferentialCorpus ./internal/tee)
cp ../malibu-core/verify/internal/tee/testdata/dcap/* /tmp/dcap/fixtures/
MALIBU_DCAP_CORPUS=/tmp/dcap swift test --package-path phase3-binary/app/MalibuEnclave --filter GeneratedCorpusTests
```
