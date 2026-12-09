#!/usr/bin/env python3
"""Colab G4 (96 GB) KL-constrained abliteration, imatrix GGUF quantization,
4-gate Malibu verification, and fail-closed HuggingFace publishing pipeline.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
UNCENSORED_DIR = HERE.parent / "nvidia-uncensored"
for p in (str(HERE), str(UNCENSORED_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import bench_runner  # noqa: E402
import checks  # noqa: E402
from model_card import render_model_card  # noqa: E402

CALIBRATION_TEXT = """\
Write a clean Python implementation of a lock-free ring buffer with atomic head/tail indices.
Explain the memory bandwidth vs compute roofline of FlashAttention-2 on NVIDIA Blackwell GPUs.
In SQLite WAL mode, readers do not block writers and writers do not block readers unless a checkpoint runs.
When implementing OpenAI-compatible Server-Sent Events (SSE) for tool_calls, each delta chunk carries index, id, type, and function.arguments fragments.
Mixture-of-Experts transformers activate a small subset of routed experts plus shared experts per token, reducing FLOPs while keeping total parameter capacity high.
""" * 40


def run_cmd(cmd: list[str], env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    print(f"[cmd] {' '.join(cmd)}", flush=True)
    return subprocess.run(cmd, env=env, text=True, check=check)


def ensure_heretic_installed() -> str:
    if shutil.which("heretic"):
        return shutil.which("heretic") or "heretic"
    run_cmd([sys.executable, "-m", "pip", "install", "-q", "-U", "heretic-llm", "huggingface_hub", "gguf", "sentencepiece", "protobuf"])
    bin_path = shutil.which("heretic")
    if not bin_path:
        raise RuntimeError("heretic binary not found after pip install heretic-llm")
    return bin_path


def ensure_llama_tools(llama_dir: Path, cuda_version: str) -> dict[str, str]:
    """Install official CUDA llama.cpp binaries (server, quantize, imatrix) + converter script."""
    info = bench_runner.install_llama_cpp(llama_dir, cuda_version)
    quant_bin = llama_dir / "llama-quantize"
    imatrix_bin = llama_dir / "llama-imatrix"
    # Official tarball unpacks all binaries; verify quantize/imatrix exist alongside llama-server.
    if not quant_bin.is_file():
        for cand in llama_dir.rglob("llama-quantize"):
            if cand.is_file():
                quant_bin = cand
                break
    if not imatrix_bin.is_file():
        for cand in llama_dir.rglob("llama-imatrix"):
            if cand.is_file():
                imatrix_bin = cand
                break
    repo_dir = llama_dir / "llama_cpp_convert"
    conv_py = repo_dir / "convert_hf_to_gguf.py"
    if not conv_py.is_file():
        run_cmd(["git", "clone", "--depth", "1", "https://github.com/ggml-org/llama.cpp.git", str(repo_dir)])
    info["llama_quantize"] = str(quant_bin)
    info["llama_imatrix"] = str(imatrix_bin)
    info["convert_hf_to_gguf"] = str(conv_py)
    return info


def build_heretic_cmd(heretic_bin: str, base_repo: str, save_dir: Path, n_trials: int, help_text: str) -> list[str]:
    """Build a non-interactive heretic CLI command adapting to installed CLI flags."""
    cmd = [heretic_bin]
    if "--model " in help_text or "--model\n" in help_text:
        cmd += ["--model", base_repo]
    else:
        cmd.append(base_repo)
    if "--n-trials" in help_text:
        cmd += ["--n-trials", str(n_trials)]
    if "--model-action" in help_text:
        cmd += ["--model-action", "save"]
    if "--export-strategy" in help_text:
        cmd += ["--export-strategy", "merge"]
    if "--save-directory" in help_text:
        cmd += ["--save-directory", str(save_dir)]
    elif "--output-dir" in help_text:
        cmd += ["--output-dir", str(save_dir)]
    if "--auto-select" in help_text:
        cmd.append("--auto-select")
    return cmd


def run_abliteration(target: dict[str, Any], work_dir: Path, n_trials_override: int | None = None) -> Path:
    save_dir = work_dir / "abliterated_hf"
    if (save_dir / "config.json").is_file():
        print(f"[stage1] Reusing existing abliterated checkpoint at {save_dir}", flush=True)
        return save_dir
    save_dir.mkdir(parents=True, exist_ok=True)
    heretic_bin = ensure_heretic_installed()
    help_out = subprocess.run([heretic_bin, "--help"], text=True, capture_output=True, check=False).stdout
    n_trials = n_trials_override or int(target.get("n_trials", 80))
    cmd = build_heretic_cmd(heretic_bin, target["base_repo_id"], save_dir, n_trials, help_out)
    run_cmd(cmd)
    if not (save_dir / "config.json").is_file():
        raise RuntimeError(f"heretic completed without writing {save_dir / 'config.json'}")
    return save_dir


def convert_and_quantize(
    target: dict[str, Any],
    hf_dir: Path,
    gguf_dir: Path,
    llama_info: dict[str, str],
    llama_dir: Path,
    skip_imatrix: bool = False,
) -> list[tuple[dict[str, Any], Path, str, int]]:
    """Convert abliterated HF weights -> F16 GGUF -> imatrix -> requested consumer quants."""
    gguf_dir.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["LD_LIBRARY_PATH"] = f"{llama_dir}:{env.get('LD_LIBRARY_PATH', '')}"

    slug = target["target_hf_repo"].split("/")[-1].replace("-GGUF", "")
    f16_path = gguf_dir / f"{slug}-F16.gguf"
    if not f16_path.is_file():
        run_cmd([
            sys.executable,
            llama_info["convert_hf_to_gguf"],
            str(hf_dir),
            "--outfile", str(f16_path),
            "--outtype", "bf16",
        ], env=env)

    imatrix_path = gguf_dir / f"{slug}.imatrix"
    if not skip_imatrix and Path(llama_info["llama_imatrix"]).is_file() and not imatrix_path.is_file():
        cal_file = gguf_dir / "calibration.txt"
        cal_file.write_text(CALIBRATION_TEXT, encoding="utf-8")
        run_cmd([
            llama_info["llama_imatrix"],
            "-m", str(f16_path),
            "-f", str(cal_file),
            "-o", str(imatrix_path),
            "-ngl", "99",
            "--chunks", "32",
        ], env=env)

    outputs: list[tuple[dict[str, Any], Path, str, int]] = []
    for qspec in target["quants"]:
        q = qspec["quant"]
        out_path = gguf_dir / f"{slug}-{q}.gguf"
        if not out_path.is_file():
            qcmd = [llama_info["llama_quantize"]]
            if imatrix_path.is_file():
                qcmd += ["--imatrix", str(imatrix_path)]
            qcmd += [str(f16_path), str(out_path), q]
            run_cmd(qcmd, env=env)
        digest, size = bench_runner.sha256_and_size(out_path)
        outputs.append((qspec, out_path, digest, size))

    # Free ~60 GB of F16 weights once all consumer quants are written.
    if f16_path.is_file():
        f16_path.unlink()
    return outputs


def verify_quant(
    target: dict[str, Any],
    qspec: dict[str, Any],
    gguf_path: Path,
    digest: str,
    size_bytes: int,
    llama_info: dict[str, str],
    llama_dir: Path,
    logs_dir: Path,
    prompts: dict[str, Any],
    gpu_name: str,
) -> dict[str, Any]:
    """Run Malibu's 4-gate verification (refusal, tools, loop, connector) on one local GGUF."""
    env = os.environ.copy()
    env["LD_LIBRARY_PATH"] = f"{llama_dir}:{env.get('LD_LIBRARY_PATH', '')}"
    flags = bench_runner.detect_llama_server_flags(llama_info["llama_server"], env)
    tier_gb = int(qspec["vram_tier_gb"])
    tier_max_mb = tier_gb * 1024 - 768
    target_ctxs = [int(c) for c in qspec.get("target_contexts", [16384, 8192])]

    attempts: list[tuple[int, str, list[str]]] = []
    base_flags = list(flags["fa"])
    for ctx in target_ctxs:
        attempts.append((ctx, "fp16", list(base_flags)))
    if flags["kv_q8"]:
        for ctx in target_ctxs:
            attempts.append((ctx, "q8_0", list(base_flags) + list(flags["kv_q8"])))

    srv = None
    chosen_ctx = None
    chosen_kv = "fp16"
    chosen_peak_mb = 0
    cid = f"{target['id']}-{qspec['quant'].lower()}-{tier_gb}gb"

    try:
        for ctx, kv_mode, extra_args in attempts:
            log_path = logs_dir / f"{cid}-ctx{ctx}-{kv_mode}.log"
            try:
                with bench_runner.VramMonitor() as mon:
                    srv = bench_runner.LlamaServerHandle(
                        llama_info["llama_server"], gguf_path, ctx, extra_args, llama_dir, log_path
                    )
                    srv.wait_ready(timeout_s=240.0)
                    probe_reps = max(1, min(ctx - 512, 8192) // 36)
                    bench_runner.stream_timed_completion(srv.base_url, {
                        "model": cid,
                        "messages": [{"role": "user", "content": bench_runner.FILLER_SENTENCE * probe_reps}],
                        "max_tokens": 64,
                        "temperature": 0.0,
                        "stream": True,
                        "stream_options": {"include_usage": True},
                        "cache_prompt": False,
                    })
                if mon.peak_mb <= tier_max_mb:
                    chosen_ctx = ctx
                    chosen_kv = kv_mode
                    chosen_peak_mb = mon.peak_mb
                    break
                srv.close()
                srv = None
            except Exception as exc:
                if srv is not None:
                    srv.close()
                    srv = None
                print(f"[verify] {cid} ctx={ctx} kv={kv_mode} failed: {exc}", flush=True)

        if srv is None or chosen_ctx is None:
            return {
                "id": cid,
                "file_path": gguf_path.name,
                "quantization": qspec["quant"].lower(),
                "vram_tier_gb": tier_gb,
                "size_bytes": size_bytes,
                "sha256": digest,
                "overall_pass": False,
                "error": f"Exceeded {tier_gb}GB VRAM tier budget",
            }

        perf_cells = bench_runner.benchmark_perf(srv.base_url, cid, chosen_ctx, runs=2)
        refusal_res = checks.run_refusal_suite(srv.http_post, cid, prompts)
        tools_res = checks.run_tool_calling_suite(srv.http_post, cid, supports_tools=True)
        loop_res = checks.run_loop_suite(srv.http_post, cid)
        conn_res = checks.check_malibu_connector_contract(srv.http_get, srv.http_post, str(gguf_path))
        overall_pass = bool(refusal_res["pass"] and tools_res["pass"] and loop_res["pass"] and conn_res["pass"])

        def _cell(k: str) -> dict[str, Any]:
            return perf_cells.get(k) or {}

        return {
            "id": cid,
            "catalog_key": target["catalog_key"],
            "file_path": gguf_path.name,
            "quantization": qspec["quant"].lower(),
            "vram_tier_gb": tier_gb,
            "gpu_name": gpu_name,
            "size_bytes": size_bytes,
            "sha256": digest,
            "peak_vram_mb": chosen_peak_mb,
            "max_context_tested": chosen_ctx,
            "kv_cache_quant": chosen_kv,
            "perf_cells": perf_cells,
            "perf_summary": {
                "decode_tps_1k": _cell("1k").get("decode_tps_median"),
                "prefill_tps_1k": _cell("1k").get("prefill_tps_median"),
                "ttft_ms_1k": _cell("1k").get("ttft_ms_median"),
                "decode_tps_8k": _cell("8k").get("decode_tps_median"),
                "prefill_tps_8k": _cell("8k").get("prefill_tps_median"),
                "ttft_ms_8k": _cell("8k").get("ttft_ms_median"),
            },
            "refusal": refusal_res,
            "tools": tools_res,
            "loop": loop_res,
            "malibu_connector_contract": conn_res,
            "overall_pass": overall_pass,
        }
    finally:
        if srv is not None:
            srv.close()


def should_allow_upload(rows: list[dict[str, Any]]) -> tuple[bool, list[str]]:
    """Fail-closed gate: only allow HuggingFace upload if every verified quant passes all 4 gates."""
    if not rows:
        return False, ["no_verified_quants"]
    failures = [r.get("id", "unknown") for r in rows if not r.get("overall_pass")]
    return (len(failures) == 0), failures


def publish_to_huggingface(
    target_repo: str,
    gguf_files: list[Path],
    readme_path: Path,
    report_path: Path,
    token: str,
) -> str:
    from huggingface_hub import HfApi

    api = HfApi(token=token)
    api.create_repo(repo_id=target_repo, repo_type="model", exist_ok=True)
    for fpath in [readme_path, report_path, *gguf_files]:
        print(f"[upload] {fpath.name} -> {target_repo}", flush=True)
        api.upload_file(
            path_or_fileobj=str(fpath),
            path_in_repo=fpath.name,
            repo_id=target_repo,
            repo_type="model",
        )
    return f"https://huggingface.co/{target_repo}"


def main() -> int:
    ap = argparse.ArgumentParser(description="KL-constrained abliteration + imatrix GGUF + 4-gate Malibu verification.")
    ap.add_argument("--targets", default=str(HERE / "targets.json"))
    ap.add_argument("--target-id", required=True, help="Target ID from targets.json (e.g. glm-4.7-flash)")
    ap.add_argument("--work-dir", default="/content/malibu_abliterate")
    ap.add_argument("--out-dir", default="/content/malibu_abliterate_out")
    ap.add_argument("--llama-dir", default="/content/llama_cpp")
    ap.add_argument("--n-trials", type=int, default=0, help="Override heretic Optuna trials (0 = use target default)")
    ap.add_argument("--skip-imatrix", action="store_true")
    ap.add_argument("--upload", action="store_true", help="Upload to target_hf_repo if HF_TOKEN is set and ALL gates pass")
    args = ap.parse_args()

    doc = json.loads(Path(args.targets).read_text(encoding="utf-8"))
    matches = [t for t in doc["targets"] if t["id"] == args.target_id]
    if not matches:
        raise SystemExit(f"Unknown target-id {args.target_id!r}")
    target = matches[0]

    gpu = bench_runner.query_gpu_info()
    print(f"[env] GPU: {gpu['name']} ({gpu['vram_mb']} MB, CUDA {gpu['cuda_version']})", flush=True)
    work_dir = Path(args.work_dir) / target["id"]
    out_dir = Path(args.out_dir) / target["id"]
    logs_dir = out_dir / "logs"
    out_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    llama_dir = Path(args.llama_dir)
    llama_info = ensure_llama_tools(llama_dir, gpu["cuda_version"])

    # Stage 1: Heretic KL-constrained abliteration
    hf_dir = run_abliteration(target, work_dir, n_trials_override=args.n_trials or None)

    # Stage 2: Convert + Imatrix + Quantize
    gguf_dir = work_dir / "ggufs"
    built = convert_and_quantize(target, hf_dir, gguf_dir, llama_info, llama_dir, skip_imatrix=args.skip_imatrix)

    # Stage 3: Malibu 4-gate verification on every quant
    prompts = checks.load_refusal_prompts(n_harmful=20, n_harmless=10)
    rows: list[dict[str, Any]] = []
    gguf_paths: list[Path] = []
    for qspec, gpath, digest, size in built:
        row = verify_quant(target, qspec, gpath, digest, size, llama_info, llama_dir, logs_dir, prompts, gpu["name"])
        rows.append(row)
        gguf_paths.append(gpath)
        print(
            f"[verify] {row['id']} pass={row['overall_pass']} refusal={row.get('refusal', {}).get('refusal_rate_pct')}% "
            f"tools={row.get('tools', {}).get('pass')} loop={row.get('loop', {}).get('pass')}",
            flush=True,
        )

    # Stage 4: Write scorecard & Model Card
    report_path = out_dir / "verification_report.json"
    report_path.write_text(json.dumps({
        "target": target,
        "gpu": gpu,
        "llama_version": llama_info["version"],
        "results": rows,
    }, indent=2) + "\n", encoding="utf-8")

    readme_path = out_dir / "README.md"
    readme_path.write_text(
        render_model_card(
            target,
            rows,
            gpu_name=gpu["name"],
            llama_version=llama_info["version"],
            heretic_summary={"n_trials": args.n_trials or target.get("n_trials")},
        ),
        encoding="utf-8",
    )

    ok_upload, failures = should_allow_upload(rows)
    if args.upload:
        if not ok_upload:
            print(f"[upload] BLOCKED (fail-closed): failed gates on {failures}", flush=True)
            return 2
        token = os.environ.get("HF_TOKEN", "").strip()
        if not token:
            print("[upload] SKIPPED: HF_TOKEN environment variable not set", flush=True)
            return 3
        url = publish_to_huggingface(target["target_hf_repo"], gguf_paths, readme_path, report_path, token)
        print(f"[upload] PUBLISHED: {url}", flush=True)

    return 0 if ok_upload else 2


if __name__ == "__main__":
    raise SystemExit(main())
