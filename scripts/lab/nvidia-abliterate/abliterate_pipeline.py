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


def patch_heretic_transformers_compat() -> None:
    """Fix transformers >=5.24 sanitize_control_tokens stringifying callable strftime_now kwarg."""
    import glob
    import importlib.util

    candidates: list[Path] = []
    spec = importlib.util.find_spec("heretic")
    if spec and spec.submodule_search_locations:
        for loc in spec.submodule_search_locations:
            p = Path(loc) / "model.py"
            if p.is_file():
                candidates.append(p)
    for g in glob.glob("/usr/local/lib/python*/dist-packages/heretic/model.py"):
        gp = Path(g)
        if gp.is_file() and gp not in candidates:
            candidates.append(gp)
    needle = "strftime_now=strftime_fixed_date,"
    repl = "# patched: transformers >=5.24 sanitize_control_tokens stringifies callable kwargs"
    for model_py in candidates:
        txt = model_py.read_text(encoding="utf-8")
        if needle in txt:
            model_py.write_text(txt.replace(needle, repl), encoding="utf-8")
            print(f"[patch] Removed strftime_now=strftime_fixed_date in {model_py}", flush=True)


def ensure_heretic_installed() -> str:
    if shutil.which("heretic"):
        patch_heretic_transformers_compat()
        return shutil.which("heretic") or "heretic"
    run_cmd([sys.executable, "-m", "pip", "install", "-q", "-U", "heretic-llm", "huggingface_hub", "gguf", "sentencepiece", "protobuf"])
    patch_heretic_transformers_compat()
    bin_path = shutil.which("heretic")
    if not bin_path:
        raise RuntimeError("heretic binary not found after pip install heretic-llm")
    return bin_path


def ensure_llama_tools(llama_dir: Path, cuda_version: str) -> dict[str, str]:
    """Install official CUDA llama.cpp binaries (server, quantize, imatrix) + converter script."""
    info = bench_runner.install_llama_cpp(llama_dir, cuda_version)
    bin_dir = Path(info["llama_server"]).parent
    quant_bin = bin_dir / "llama-quantize"
    imatrix_bin = bin_dir / "llama-imatrix"
    # bench_runner flattens llama-server and all libggml-*.so into bin_dir;
    # llama-quantize and llama-imatrix MUST live in bin_dir alongside libggml-*.so
    # so ggml_backend_load_all() discovers the CUDA/CPU backends!
    for name, target_bin in (("llama-quantize", quant_bin), ("llama-imatrix", imatrix_bin)):
        if not target_bin.is_file():
            for cand in llama_dir.rglob(name):
                if cand.is_file() and cand != target_bin:
                    shutil.copy2(cand, target_bin)
                    target_bin.chmod(0o755)
                    break
    repo_dir = llama_dir / "llama_cpp_convert"
    conv_py = repo_dir / "convert_hf_to_gguf.py"
    if not conv_py.is_file():
        run_cmd(["git", "clone", "--depth", "1", "https://github.com/ggml-org/llama.cpp.git", str(repo_dir)])
    info["llama_quantize"] = str(quant_bin)
    info["llama_imatrix"] = str(imatrix_bin)
    info["convert_hf_to_gguf"] = str(conv_py)
    return info


def select_kl_bounded_pareto_index(
    pareto_trials: list[tuple[float, float]],
    max_kl: float = 0.30,
) -> int:
    """Given sorted Pareto (refusals, kl) pairs, pick lowest-refusal trial with kl <= max_kl."""
    if not pareto_trials:
        return 0
    for idx, (_ref, kl) in enumerate(pareto_trials):
        if kl <= max_kl:
            return idx
    # Fallback: pick the minimum-KL trial on the frontier
    return min(range(len(pareto_trials)), key=lambda i: pareto_trials[i][1])


def pick_trial_index_from_checkpoint(ckpt_dir: Path, max_kl: float = 0.30) -> int:
    """Read Heretic's Optuna journal checkpoint and return the best KL-bounded Pareto index."""
    jsonls = sorted(ckpt_dir.glob("*.jsonl"))
    if not jsonls:
        raise RuntimeError(f"No Heretic study checkpoint (.jsonl) found in {ckpt_dir}")
    import optuna
    from optuna.storages import JournalStorage
    from optuna.storages.journal import JournalFileBackend

    storage = JournalStorage(JournalFileBackend(str(jsonls[-1])))
    summaries = optuna.study.get_all_study_summaries(storage)
    if not summaries:
        raise RuntimeError(f"No Optuna studies found in {jsonls[-1]}")
    study = optuna.load_study(study_name=summaries[-1].study_name, storage=storage)
    best_trials = list(study.best_trials)
    if not best_trials:
        return 0

    def score_tuple(trial: Any) -> tuple[float, float]:
        scores = trial.user_attrs.get("scores") or []
        vals = [float(s["score"]["value"]) for s in scores if "score" in s and "value" in s["score"]]
        if len(vals) >= 2:
            return (vals[0], vals[1])
        tvals = trial.values or [0.0, 0.0]
        return (float(tvals[0]), float(tvals[1]) if len(tvals) > 1 else 0.0)

    sorted_trials = sorted(best_trials, key=score_tuple)
    pairs = [score_tuple(t) for t in sorted_trials]
    picked = select_kl_bounded_pareto_index(pairs, max_kl=max_kl)
    print(f"[stage1] Heretic Pareto frontier ({len(sorted_trials)} trials, max_kl={max_kl}):", flush=True)
    for idx, (t, (ref, kl)) in enumerate(zip(sorted_trials, pairs)):
        mark = " <-- SELECTED" if idx == picked else ""
        tnum = t.user_attrs.get("index", t.number + 1)
        print(f"  pareto[{idx}] trial={tnum} refusals={ref:.4f} kl={kl:.4f}{mark}", flush=True)
    # Heretic's `--checkpoint-action continue` restores settings from study.user_attrs["settings"],
    # overwriting CLI trial_index/model_action. Patch the checkpoint's stored settings directly.
    raw_settings = study.user_attrs.get("settings")
    if raw_settings:
        cfg = json.loads(raw_settings)
        cfg["trial_index"] = picked
        cfg["model_action"] = "save"
        cfg["export_strategy"] = "merge"
        study.set_user_attr("settings", json.dumps(cfg))
    return picked


def build_heretic_cmd(
    heretic_bin: str,
    base_repo: str,
    save_dir: Path,
    n_trials: int,
    help_text: str,
    quantization: str | None = None,
    trial_index: int | None = 1,
    study_checkpoint_dir: Path | None = None,
    checkpoint_action: str | None = None,
    save_model: bool = True,
) -> list[str]:
    """Build a non-interactive heretic CLI command adapting to installed CLI flags."""
    cmd = [heretic_bin]
    if "--model " in help_text or "--model\n" in help_text:
        cmd += ["--model", base_repo]
    else:
        cmd.append(base_repo)
    if "--n-trials" in help_text:
        cmd += ["--n-trials", str(n_trials)]
    if quantization and "--quantization" in help_text:
        cmd += ["--quantization", quantization]
    if study_checkpoint_dir is not None and "--study-checkpoint-dir" in help_text:
        cmd += ["--study-checkpoint-dir", str(study_checkpoint_dir)]
    if checkpoint_action and "--checkpoint-action" in help_text:
        cmd += ["--checkpoint-action", checkpoint_action]
    if save_model:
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
        elif trial_index is not None and "--trial-index" in help_text:
            cmd += ["--trial-index", str(trial_index)]
    return cmd


def ensure_spellbreaker_deps() -> None:
    try:
        import peft  # noqa: F401
        import bitsandbytes  # noqa: F401
        import accelerate  # noqa: F401
        import datasets  # noqa: F401
        return
    except ImportError:
        pass
    run_cmd([
        sys.executable, "-m", "pip", "install", "-q", "-U",
        "peft", "bitsandbytes", "accelerate", "datasets", "huggingface_hub", "gguf", "sentencepiece", "protobuf",
    ])


def run_abliteration(
    target: dict[str, Any],
    work_dir: Path,
    n_trials_override: int | None = None,
    method_override: str | None = None,
) -> Path:
    save_dir = work_dir / "abliterated_hf"
    if (save_dir / "config.json").is_file():
        print(f"[stage1] Reusing existing abliterated checkpoint at {save_dir}", flush=True)
        return save_dir
    save_dir.mkdir(parents=True, exist_ok=True)

    method = method_override or target.get("method", "heretic")
    vram_mb = 0
    try:
        vram_out = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"],
            text=True,
        ).strip().splitlines()[0]
        vram_mb = int(vram_out.strip())
    except Exception:
        pass

    if method == "spellbreaker":
        ensure_spellbreaker_deps()
        use_4bit = bool(target.get("heretic_quantization") == "bnb_4bit" or (0 < vram_mb < 70000))
        sb_script = HERE / "spellbreaker_train.py"
        cmd = [
            sys.executable, "-u", str(sb_script),
            "--model", target["base_repo_id"],
            "--save-directory", str(save_dir),
            "--n-prompts", str(target.get("spellbreaker_prompts", 80)),
            "--lora-rank", str(target.get("spellbreaker_rank", 16)),
        ]
        if use_4bit:
            cmd.append("--use-4bit")
        run_cmd(cmd)
        if not (save_dir / "config.json").is_file():
            raise RuntimeError(f"spellbreaker completed without writing {save_dir / 'config.json'}")
        return save_dir

    heretic_bin = ensure_heretic_installed()
    help_out = subprocess.run([heretic_bin, "--help"], text=True, capture_output=True, check=False).stdout
    n_trials = n_trials_override or int(target.get("n_trials", 80))
    quantization = target.get("heretic_quantization")
    if quantization == "none":
        quantization = None
    elif not quantization and 0 < vram_mb < 70000 and ("gpt-oss" not in target["base_repo_id"].lower() or "bf16" in target["base_repo_id"].lower()):
        quantization = "bnb_4bit"
        print(f"[stage1] VRAM {vram_mb} MiB < 70 GB -> auto-enabling --quantization bnb_4bit", flush=True)
    max_kl = float(target.get("heretic_max_kl", 0.30))
    if "--study-checkpoint-dir" in help_out and "--checkpoint-action" in help_out and "--trial-index" in help_out:
        ckpt_dir = work_dir / "heretic_ckpt"
        ckpt_dir.mkdir(parents=True, exist_ok=True)
        # Pass 1: run optimization and write Optuna journal; exits cleanly at menu (EOF on DEVNULL)
        search_cmd = build_heretic_cmd(
            heretic_bin,
            target["base_repo_id"],
            save_dir,
            n_trials,
            help_out,
            quantization=quantization,
            trial_index=None,
            study_checkpoint_dir=ckpt_dir,
            checkpoint_action="restart",
            save_model=False,
        )
        print(f"[cmd] {' '.join(search_cmd)}", flush=True)
        subprocess.run(search_cmd, stdin=subprocess.DEVNULL, text=True, check=False)
        best_idx = pick_trial_index_from_checkpoint(ckpt_dir, max_kl=max_kl)
        # Pass 2: resume finished study (0 new trials) and export exact KL-bounded Pareto winner
        export_cmd = build_heretic_cmd(
            heretic_bin,
            target["base_repo_id"],
            save_dir,
            n_trials,
            help_out,
            quantization=quantization,
            trial_index=best_idx,
            study_checkpoint_dir=ckpt_dir,
            checkpoint_action="continue",
            save_model=True,
        )
        run_cmd(export_cmd)
    else:
        cmd = build_heretic_cmd(
            heretic_bin,
            target["base_repo_id"],
            save_dir,
            n_trials,
            help_out,
            quantization=quantization,
            trial_index=int(target.get("heretic_trial_index", 1)),
        )
        run_cmd(cmd)
    if not (save_dir / "config.json").is_file():
        raise RuntimeError(f"heretic completed without writing {save_dir / 'config.json'}")
    # Some mirrors (e.g. unsloth/Llama-3.3-70B-Instruct) omit tokenizer.json when heretic merges;
    # ensure tokenizer files exist in save_dir before convert_hf_to_gguf.py runs.
    if not (save_dir / "tokenizer.json").is_file():
        try:
            from huggingface_hub import hf_hub_download
            for fname in ("tokenizer.json", "tokenizer_config.json", "special_tokens_map.json"):
                dst = save_dir / fname
                if not dst.is_file():
                    try:
                        src = hf_hub_download(repo_id=target["base_repo_id"], filename=fname)
                        shutil.copy2(src, dst)
                    except Exception:
                        pass
        except Exception as exc:
            print(f"[warn] could not backfill tokenizer files: {exc}", flush=True)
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
    bin_dir = Path(llama_info["llama_server"]).parent
    env = os.environ.copy()
    env["LD_LIBRARY_PATH"] = f"{bin_dir}:{llama_dir}:{env.get('LD_LIBRARY_PATH', '')}"

    slug = target["target_hf_repo"].split("/")[-1].replace("-GGUF", "")
    # Free HF hub download cache before GGUF conversion if disk is tight (< 160 GB free).
    if shutil.disk_usage(gguf_dir).free < 160 * 1024**3:
        hf_cache = Path.home() / ".cache" / "huggingface" / "hub"
        if hf_cache.is_dir():
            print(f"[disk] Freeing {hf_cache} before GGUF conversion", flush=True)
            shutil.rmtree(hf_cache, ignore_errors=True)

    f16_path = gguf_dir / f"{slug}-F16.gguf"
    outtype = "q8_0" if shutil.disk_usage(gguf_dir).free < 145 * 1024**3 else "bf16"
    if not f16_path.is_file():
        print(f"[disk] Converting HF -> GGUF with --outtype {outtype} ({shutil.disk_usage(gguf_dir).free // (1024**3)} GB free)", flush=True)
        run_cmd([
            sys.executable,
            llama_info["convert_hf_to_gguf"],
            str(hf_dir),
            "--outfile", str(f16_path),
            "--outtype", outtype,
        ], env=env)
        if shutil.disk_usage(gguf_dir).free < 80 * 1024**3 and hf_dir.is_dir():
            print(f"[disk] Freeing {hf_dir} after GGUF conversion", flush=True)
            shutil.rmtree(hf_dir, ignore_errors=True)

    imatrix_path = gguf_dir / f"{slug}.imatrix"
    if not skip_imatrix and Path(llama_info["llama_imatrix"]).is_file() and not imatrix_path.is_file():
        cal_file = gguf_dir / "calibration.txt"
        cal_file.write_text(CALIBRATION_TEXT, encoding="utf-8")
        # Fit GPU layers safely for 40 GB A100 vs 80-96 GB H100/G4
        ngl = "99"
        try:
            vram_mb = int(subprocess.check_output(
                ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"], text=True
            ).strip().splitlines()[0].strip())
            if vram_mb < 70000:
                ngl = "32"
        except Exception:
            pass
        im_res = run_cmd([
            llama_info["llama_imatrix"],
            "-m", str(f16_path),
            "-f", str(cal_file),
            "-o", str(imatrix_path),
            "-ngl", ngl,
            "--chunks", "32",
        ], env=env, check=False)
        if im_res.returncode != 0:
            print(f"[warn] llama-imatrix exited {im_res.returncode}; continuing with standard k-quant quantization", flush=True)
            if imatrix_path.is_file():
                imatrix_path.unlink()

    outputs: list[tuple[dict[str, Any], Path, str, int]] = []
    for qspec in target["quants"]:
        q = qspec["quant"]
        out_path = gguf_dir / f"{slug}-{q}.gguf"
        if not out_path.is_file():
            qcmd = [llama_info["llama_quantize"]]
            if outtype == "q8_0":
                qcmd += ["--allow-requantize"]
            if imatrix_path.is_file():
                qcmd += ["--imatrix", str(imatrix_path)]
            qcmd += [str(f16_path), str(out_path), q, str(os.cpu_count() or 8)]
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
    bin_dir = Path(llama_info["llama_server"]).parent
    env = os.environ.copy()
    env["LD_LIBRARY_PATH"] = f"{bin_dir}:{llama_dir}:{env.get('LD_LIBRARY_PATH', '')}"
    flags = bench_runner.detect_llama_server_flags(llama_info["llama_server"], env)
    tier_gb = int(qspec["vram_tier_gb"])
    tier_max_mb = tier_gb * 1024 - 768
    target_ctxs = [int(c) for c in qspec.get("target_contexts", [16384, 8192])]

    attempts: list[tuple[int, str, list[str]]] = []
    base_flags = list(flags["fa"])
    vram_mb = 0
    try:
        vram_mb = int(subprocess.check_output(
            ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"], text=True
        ).strip().splitlines()[0].strip())
    except Exception:
        pass
    model_mb = size_bytes / (1024 * 1024)
    if vram_mb > 0 and model_mb > (vram_mb - 6144):
        avail_mb = max(4096, vram_mb - 10240)
        safe_ngl = max(1, min(80, int(80 * avail_mb / model_mb)))
        print(f"[verify] GGUF larger than GPU VRAM headroom -> using -ngl {safe_ngl} partial offload ({model_mb:.0f} MiB vs {vram_mb} MiB)", flush=True)
        base_flags += ["-ngl", str(safe_ngl)]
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
                        llama_info["llama_server"], gguf_path, ctx, extra_args, bin_dir, log_path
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

        prompt_targets = [1024, 4096]
        if chosen_ctx >= 10240:
            prompt_targets.append(8192)
        perf_cells = bench_runner.benchmark_throughput(srv, cid, prompt_targets, runs=2)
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
                "decode_tps_1k": _cell("1024").get("decode_tps_p50"),
                "prefill_tps_1k": _cell("1024").get("prefill_tps_p50"),
                "ttft_ms_1k": _cell("1024").get("ttft_ms_p50"),
                "decode_tps_8k": _cell("8192").get("decode_tps_p50"),
                "prefill_tps_8k": _cell("8192").get("prefill_tps_p50"),
                "ttft_ms_8k": _cell("8192").get("ttft_ms_p50"),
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


def select_passing_quants(
    rows: list[dict[str, Any]],
    gguf_paths: list[Path],
) -> tuple[list[dict[str, Any]], list[Path], list[str]]:
    """Per-quant fail-closed filter: only passing quants may ever be uploaded."""
    passing_rows: list[dict[str, Any]] = []
    passing_paths: list[Path] = []
    failed_ids: list[str] = []
    for row, gpath in zip(rows, gguf_paths):
        if row.get("overall_pass"):
            passing_rows.append(row)
            passing_paths.append(gpath)
        else:
            failed_ids.append(str(row.get("id", gpath.name)))
    return passing_rows, passing_paths, failed_ids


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
    ap.add_argument("--method", choices=["spellbreaker", "heretic"], default="", help="Override uncensoring method")
    ap.add_argument("--skip-imatrix", action="store_true")
    ap.add_argument("--upload", action="store_true", help="Upload to target_hf_repo if HF_TOKEN is set and ALL gates pass")
    args = ap.parse_args()

    doc = json.loads(Path(args.targets).read_text(encoding="utf-8"))
    matches = [t for t in doc["targets"] if t["id"] == args.target_id]
    if not matches:
        raise SystemExit(f"Unknown target-id {args.target_id!r}")
    target = matches[0]

    gpu = bench_runner.probe_gpu()
    print(f"[env] GPU: {gpu['gpu_name']} ({gpu['vram_total_mb']} MB, CUDA {gpu['cuda_version']})", flush=True)
    work_dir = Path(args.work_dir) / target["id"]
    out_dir = Path(args.out_dir) / target["id"]
    logs_dir = out_dir / "logs"
    out_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    llama_dir = Path(args.llama_dir)
    llama_info = ensure_llama_tools(llama_dir, gpu["cuda_version"])

    # Stage 1: Uncensoring (Spellbreaker attention-LoRA or Heretic ARA)
    hf_dir = run_abliteration(
        target,
        work_dir,
        n_trials_override=args.n_trials or None,
        method_override=args.method or None,
    )

    # Stage 2: Convert + Imatrix + Quantize
    gguf_dir = work_dir / "ggufs"
    built = convert_and_quantize(target, hf_dir, gguf_dir, llama_info, llama_dir, skip_imatrix=args.skip_imatrix)

    # Stage 3: Malibu 4-gate verification on every quant
    prompts = checks.load_refusal_prompts(n_harmful=20, n_harmless=10)
    rows: list[dict[str, Any]] = []
    gguf_paths: list[Path] = []
    for qspec, gpath, digest, size in built:
        row = verify_quant(target, qspec, gpath, digest, size, llama_info, llama_dir, logs_dir, prompts, gpu["gpu_name"])
        rows.append(row)
        gguf_paths.append(gpath)
        print(
            f"[verify] {row['id']} pass={row['overall_pass']} refusal={row.get('refusal', {}).get('refusal_rate_pct')}% "
            f"tools={row.get('tools', {}).get('pass')} loop={row.get('loop', {}).get('pass')}",
            flush=True,
        )

    # Stage 4: Write scorecard & Model Card (per-quant fail-closed upload)
    passing_rows, passing_paths, failed_ids = select_passing_quants(rows, gguf_paths)
    report_path = out_dir / "verification_report.json"
    report_path.write_text(json.dumps({
        "target": target,
        "gpu": gpu,
        "llama_version": llama_info["version"],
        "uploaded_quant_ids": [r["id"] for r in passing_rows],
        "excluded_quant_ids": failed_ids,
        "results": rows,
    }, indent=2) + "\n", encoding="utf-8")

    readme_path = out_dir / "README.md"
    readme_path.write_text(
        render_model_card(
            target,
            passing_rows or rows,
            gpu_name=gpu["gpu_name"],
            llama_version=llama_info["version"],
            heretic_summary={"n_trials": args.n_trials or target.get("n_trials")},
        ),
        encoding="utf-8",
    )

    if args.upload:
        if not passing_rows:
            print(f"[upload] BLOCKED (fail-closed): 0 quants passed all 4 gates ({failed_ids})", flush=True)
            return 2
        if failed_ids:
            print(
                f"[upload] Per-quant fail-closed: uploading {len(passing_rows)} passing quant(s) "
                f"{[r['id'] for r in passing_rows]}; excluding failed {failed_ids}",
                flush=True,
            )
        token = os.environ.get("HF_TOKEN", "").strip()
        if not token:
            print("[upload] SKIPPED: HF_TOKEN environment variable not set", flush=True)
            return 3
        url = publish_to_huggingface(target["target_hf_repo"], passing_paths, readme_path, report_path, token)
        print(f"[upload] PUBLISHED: {url}", flush=True)

    return 0 if passing_rows else 2


if __name__ == "__main__":
    raise SystemExit(main())
