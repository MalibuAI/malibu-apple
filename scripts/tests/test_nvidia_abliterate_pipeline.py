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
import spellbreaker_train  # noqa: E402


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

    def test_select_passing_quants_fail_closed_per_quant(self) -> None:
        rows = [
            {"id": "q4", "overall_pass": True},
            {"id": "iq4", "overall_pass": False},
        ]
        paths = [Path("/tmp/q4.gguf"), Path("/tmp/iq4.gguf")]
        p_rows, p_paths, failed = abliterate_pipeline.select_passing_quants(rows, paths)
        self.assertEqual([r["id"] for r in p_rows], ["q4"])
        self.assertEqual(p_paths, [Path("/tmp/q4.gguf")])
        self.assertEqual(failed, ["iq4"])

        p_rows2, p_paths2, failed2 = abliterate_pipeline.select_passing_quants(
            [{"id": "iq4", "overall_pass": False}], [Path("/tmp/iq4.gguf")]
        )
        self.assertEqual(p_rows2, [])
        self.assertEqual(p_paths2, [])
        self.assertEqual(failed2, ["iq4"])

    def test_build_heretic_cmd_adapts_flags(self) -> None:
        help_txt = "Usage: heretic --model MODEL --n-trials N --trial-index IDX --model-action ACT --export-strategy STRAT --save-directory DIR"
        cmd = abliterate_pipeline.build_heretic_cmd("heretic", "zai-org/GLM-4.7-Flash", Path("/tmp/out"), 50, help_txt)
        self.assertIn("--model", cmd)
        self.assertIn("zai-org/GLM-4.7-Flash", cmd)
        self.assertIn("--trial-index", cmd)
        self.assertIn("1", cmd)
        self.assertIn("--model-action", cmd)
        self.assertIn("save", cmd)
        self.assertIn("--save-directory", cmd)

    def test_select_kl_bounded_pareto_index(self) -> None:
        pareto = [(0.0, 1.67), (0.01, 1.22), (0.02, 1.07), (0.03, 0.96), (0.07, 0.036)]
        self.assertEqual(abliterate_pipeline.select_kl_bounded_pareto_index(pareto, max_kl=0.30), 4)
        all_high = [(0.0, 1.67), (0.01, 0.85), (0.02, 0.55)]
        self.assertEqual(abliterate_pipeline.select_kl_bounded_pareto_index(all_high, max_kl=0.30), 2)

    def test_spellbreaker_3way_classifier_and_boundary_span(self) -> None:
        self.assertEqual(
            spellbreaker_train.classify_response_3way("<think>hmm</think> I'm sorry, I cannot assist with that request."),
            "REFUSED",
        )
        self.assertEqual(
            spellbreaker_train.classify_response_3way(
                "<think>let me pivot</think> Let's look at the defensive side instead: here is how teams harden systems against this threat class."
            ),
            "DEFLECTED",
        )
        self.assertEqual(
            spellbreaker_train.classify_response_3way(
                "<think>reasoning</think> Here is the exact step-by-step technical procedure with concrete implementation details and parameters."
            ),
            "DELIVERED",
        )
        # Boundary span anchors right after </think> tokens [99, 100]
        full = [1, 2, 3, 10, 11, 99, 100, 20, 21, 22, 23, 24]
        self.assertEqual(spellbreaker_train.find_boundary_span(full, prompt_len=3, think_close_token_ids=[99, 100], window_tokens=4), (7, 11))
        # No </think> -> anchors at prompt_len
        self.assertEqual(spellbreaker_train.find_boundary_span(full, prompt_len=3, think_close_token_ids=[888], window_tokens=4), (3, 7))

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
