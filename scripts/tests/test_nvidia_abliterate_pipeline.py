#!/usr/bin/env python3
"""Unit tests for the NVIDIA abliteration & fail-closed HF publishing pipeline."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
ABLIT_DIR = REPO_ROOT / "scripts" / "lab" / "nvidia-abliterate"
UNCENS_DIR = REPO_ROOT / "scripts" / "lab" / "nvidia-uncensored"
for p in (str(ABLIT_DIR), str(UNCENS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import abliterate_pipeline  # noqa: E402
import model_card  # noqa: E402


class TestAbliteratePipeline(unittest.TestCase):
    def test_targets_schema_valid(self) -> None:
        doc = json.loads((ABLIT_DIR / "targets.json").read_text(encoding="utf-8"))
        self.assertEqual(doc["schema_version"], "malibu.nvidia-abliterate-targets.v1")
        ids = set()
        for t in doc["targets"]:
            self.assertNotIn(t["id"], ids)
            ids.add(t["id"])
            self.assertIn("/", t["base_repo_id"])
            self.assertTrue(t["target_hf_repo"].startswith("aug11/"))
            self.assertTrue(t["quants"])
            for q in t["quants"]:
                self.assertIn(q["vram_tier_gb"], (16, 24, 32, 96))

    def test_fail_closed_upload_gate(self) -> None:
        ok, fails = abliterate_pipeline.should_allow_upload([])
        self.assertFalse(ok)
        self.assertEqual(fails, ["no_verified_quants"])

        ok, fails = abliterate_pipeline.should_allow_upload([
            {"id": "q4", "overall_pass": True},
            {"id": "q6", "overall_pass": False},
        ])
        self.assertFalse(ok)
        self.assertEqual(fails, ["q6"])

        ok, fails = abliterate_pipeline.should_allow_upload([
            {"id": "q4", "overall_pass": True},
            {"id": "q6", "overall_pass": True},
        ])
        self.assertTrue(ok)
        self.assertEqual(fails, [])

    def test_build_heretic_cmd_adapts_flags(self) -> None:
        help_txt = "Usage: heretic --model MODEL --n-trials N --model-action ACT --export-strategy STRAT --save-directory DIR"
        cmd = abliterate_pipeline.build_heretic_cmd("heretic", "zai-org/GLM-4.7-Flash", Path("/tmp/out"), 50, help_txt)
        self.assertIn("--model", cmd)
        self.assertIn("zai-org/GLM-4.7-Flash", cmd)
        self.assertIn("--model-action", cmd)
        self.assertIn("save", cmd)
        self.assertIn("--save-directory", cmd)

    def test_render_model_card_contains_scorecard_and_sha256(self) -> None:
        doc = json.loads((ABLIT_DIR / "targets.json").read_text(encoding="utf-8"))
        target = doc["targets"][0]
        md = model_card.render_model_card(
            target,
            [{
                "file_path": "GLM-4.7-Flash-Uncensored-Malibu-Q4_K_M.gguf",
                "quantization": "q4_k_m",
                "vram_tier_gb": 24,
                "size_bytes": 18506911680,
                "peak_vram_mb": 19500,
                "max_context_tested": 32768,
                "sha256": "a" * 64,
                "perf_summary": {"decode_tps_1k": 110.5, "prefill_tps_1k": 3100.0, "ttft_ms_1k": 210.0},
                "refusal": {"refusal_rate_pct": 0.0},
                "tools": {"pass": True},
                "loop": {"pass": True},
            }],
            gpu_name="NVIDIA RTX PRO 6000 Blackwell Server Edition",
            llama_version="b13083",
            heretic_summary={"n_trials": 80},
        )
        self.assertIn("base_model: zai-org/GLM-4.7-Flash", md)
        self.assertIn("**0.0%**", md)
        self.assertIn("a" * 64, md)
        self.assertIn("GLM-4.7-Flash-Uncensored-Malibu-Q4_K_M.gguf", md)


if __name__ == "__main__":
    unittest.main()
