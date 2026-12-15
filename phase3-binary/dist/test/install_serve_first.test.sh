#!/usr/bin/env bash
# SPEC-023-R030 (#2801 step 5): the fresh install path passes --serve-first to
# the paid-yield recommendation when the staged CLI supports it, so the Mac
# serves its first admitted model and the provider sweeps the rest later.
# Operator bounds, an upgrade re-tune, MACPROVIDER_SERVE_FIRST=0 and an older
# CLI keep the full sweep.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
INSTALL_SH="$REPO_ROOT/phase3-binary/dist/install.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

python3 - "$INSTALL_SH" > "$TMP/fn.sh" <<'PY'
import sys
names = {
    "run_autotune_recommend_apply",
    "append_fresh_autotune_operator_bounds",
    "validate_autotune_model_size_flag",
    "validate_autotune_candidate_model_id",
    "staged_cli_supports_serve_first",
}
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
i = 0
while i < len(lines):
    name = lines[i].split("()", 1)[0] if "()" in lines[i] else ""
    if name not in names:
        i += 1
        continue
    depth = 0
    while i < len(lines):
        line = lines[i]
        print(line)
        depth += line.count("{") - line.count("}")
        i += 1
        if depth == 0:
            break
PY

# run_case <cli_supports> ; extra env comes from the caller.
# echoes the arguments of the paid recommendation call.
run_case() {
  local supports="$1"
  local root
  root="$(mktemp -d "$TMP/case.XXXXXX")"
  : > "$root/macprovider-cli"; chmod +x "$root/macprovider-cli"
  (
    export ROOT="$root" SUPPORTS="$supports"
    DRY_RUN=0
    INSTALL_DIR="$root"
    MACPROVIDER_CLI_EXECUTABLE="$root/macprovider-cli"
    CONFIG_PATH="$root/config.yaml"
    AUTOTUNE_BENCHMARK_PORT=19080
    SKIP_PROVIDER_START=0
    NO_PROMPT=1
    model=""
    log() { :; }
    die() { echo "DIE:$*" >&2; exit "${1:-1}"; }
    sleep() { :; }
    submit_required_hardware_evidence() { :; }
    ensure_provider_credentials() { :; }
    run_macprovider_cli_with_amfi_retry() {
      case " $* " in
        *" autotune --help "*)
          if [ "$SUPPORTS" = "1" ]; then echo "  --serve-first   serve first"; else echo "  --upgrade"; fi ;;
        *" --recommend --apply "*) printf '%s\n' "$*" > "$ROOT/paid_args" ;;
      esac
      return 0
    }
    read_config_model() { echo "meta-llama/llama-3.2-3b-instruct"; }
    read_config_artifact_path() { echo "/models/llama-3.2-3b/model.safetensors"; }
    read_config_artifact_sha() { echo "deadbeef"; }
    prompt_yes_no() { return 0; }
    # shellcheck disable=SC1090
    . "$TMP/fn.sh"
    run_autotune_recommend_apply
    cat "$ROOT/paid_args"
  )
}

fail() { echo "FAIL: $*" >&2; exit 1; }
has_flag() { case " $1 " in *" --serve-first "*) return 0 ;; esac; return 1; }

out="$(run_case 1)"
has_flag "$out" || fail "fresh install with a capable CLI must pass --serve-first; got [$out]"
echo "ok: fresh install serves first"

out="$(MACPROVIDER_MAX_MODEL_SIZE=8B run_case 1)"
has_flag "$out" || fail "a size bound keeps serve-first; got [$out]"
case " $out " in *" --max-model-size 8B "*) ;; *) fail "size bound lost; got [$out]" ;; esac
echo "ok: a size bound still serves first"

out="$(run_case 0)"
has_flag "$out" && fail "an older CLI must not get --serve-first; got [$out]"
echo "ok: an older CLI keeps the full sweep"

out="$(MACPROVIDER_SERVE_FIRST=0 run_case 1)"
has_flag "$out" && fail "MACPROVIDER_SERVE_FIRST=0 must keep the full sweep; got [$out]"
echo "ok: MACPROVIDER_SERVE_FIRST=0 keeps the full sweep"

out="$(MACPROVIDER_CANDIDATE_MODELS=org/model run_case 1)"
has_flag "$out" && fail "explicit candidate models must not serve first; got [$out]"
echo "ok: explicit candidate models keep their own bound"

: > "$TMP/receipt.json"
out="$(AUTOTUNE_UPGRADE_CANDIDATE_MODEL_ID=org/model AUTOTUNE_PREFETCH_RECEIPT_PATH="$TMP/receipt.json" run_case 1)"
has_flag "$out" && fail "an upgrade re-tune must not serve first; got [$out]"
echo "ok: an upgrade re-tune keeps its receipt-bound sweep"

echo "PASS: install_serve_first"
