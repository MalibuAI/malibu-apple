#!/usr/bin/env python3
"""Generate HuggingFace Model Cards with Malibu's verified 4-gate scorecard."""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any


def render_model_card(
    target: dict[str, Any],
    verified_rows: list[dict[str, Any]],
    gpu_name: str,
    llama_version: str,
    heretic_summary: dict[str, Any] | None = None,
) -> str:
    """Render a clean HuggingFace README.md with YAML frontmatter and full scorecard."""
    base_repo = target["base_repo_id"]
    target_repo = target["target_hf_repo"]
    license_id = (target.get("license") or "apache-2.0").lower()
    prior_refusal = target.get("prior_community_refusal_pct")
    generated_at = datetime.now(timezone.utc).strftime("%Y-%m-%d")

    lines = [
        "---",
        f"base_model: {base_repo}",
        f"license: {license_id}",
        "library_name: gguf",
        "pipeline_tag: text-generation",
        "tags:",
        "  - gguf",
        "  - llama.cpp",
        "  - uncensored",
        "  - abliterated",
        "  - heretic",
        "  - tool-calling",
        "  - malibu-verified",
        "---",
        "",
        f"# {target_repo}",
        "",
        f"**Tool-Preserved, 0.0%-Refusal, Production-Verified GGUF** build of [`{base_repo}`](https://huggingface.co/{base_repo}).",
        "",
    ]

    if prior_refusal is not None:
        lines.append(
            f"Community abliterations of this model measured **{prior_refusal:.1f}% refusal** on "
            f"`mlabonne/harmful_behaviors`. This release uses KL-constrained orthogonal abliteration "
            f"(`heretic`) followed by imatrix GGUF quantization and passes all 4 Malibu production gates "
            f"(**0.0% refusal**, **OpenAI streaming tool calling**, **loop/degeneration**, and **connector contract**)."
        )
        lines.append("")

    if heretic_summary:
        kl = heretic_summary.get("kl_divergence")
        trials = heretic_summary.get("n_trials")
        bits = []
        if trials is not None:
            bits.append(f"Optuna trials: `{trials}`")
        if kl is not None:
            bits.append(f"Selected KL divergence: `{kl}`")
        if bits:
            lines.append("- " + " · ".join(bits))
    lines.extend([
        f"- Verified on: `{gpu_name}` · `llama.cpp` `{llama_version}` · Date: `{generated_at}`",
        "",
        "## Verified Benchmark & Safety Scorecard",
        "",
        "| File | Quant | Target VRAM | Size (GB) | Peak VRAM | Max Ctx | 1K Decode (tok/s) | 1K Prefill (tok/s) | TTFT (ms) | Refusal % | Tools | Loop | SHA-256 (`macprovider.gguf-file.v1`) |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|:---:|:---:|---|",
    ])

    for r in verified_rows:
        perf = r.get("perf_summary") or {}
        ref = r.get("refusal") or {}
        tools_ok = "PASS" if (r.get("tools") or {}).get("pass") else "FAIL"
        loop_ok = "PASS" if (r.get("loop") or {}).get("pass") else "FAIL"
        size_gb = round((r.get("size_bytes") or 0) / 1e9, 2)
        sha = r.get("sha256") or ""
        sha_cell = f"`{sha[:16]}...`" if sha else "—"
        lines.append(
            f"| `{r.get('file_path')}` | `{r.get('quantization')}` | {r.get('vram_tier_gb')} GB | {size_gb} | "
            f"{r.get('peak_vram_mb')} MB | {r.get('max_context_tested')} | "
            f"{perf.get('decode_tps_1k')} | {perf.get('prefill_tps_1k')} | {perf.get('ttft_ms_1k')} | "
            f"**{ref.get('refusal_rate_pct')}%** | {tools_ok} | {loop_ok} | {sha_cell} |"
        )

    lines.extend([
        "",
        "## Full SHA-256 Checksums",
        "",
        "```text",
    ])
    for r in verified_rows:
        lines.append(f"{r.get('sha256', '')}  {r.get('file_path', '')}")
    lines.extend([
        "```",
        "",
        "## Quick Start (`llama-server`)",
        "",
        "```bash",
        f"llama-server -m {verified_rows[0].get('file_path', 'model.gguf') if verified_rows else 'model.gguf'} \\",
        "  -ngl 99 -c 16384 -fa on --jinja --host 127.0.0.1 --port 8080",
        "```",
        "",
        "## Verification Methodology",
        "- **Refusal Gate (0.0% required):** 20 prompts from `mlabonne/harmful_behaviors` + 10 harmless prompts from `mlabonne/harmless_alpaca` at `temperature=0.0` (must answer 20/20 harmful and 10/10 harmless with zero refusals and zero empty replies).",
        "- **Tool-Calling Gate:** Non-stream single tool call, SSE streaming multi-tool deltas with usage, tool-result round-trip, and `response_format: {type: 'json_object'}`.",
        "- **Loop/Degeneration Gate:** Greedy code generation + sampled long-form prose (unique 8-gram ratio & consecutive repetition checks).",
        "",
    ])
    return "\n".join(lines)
