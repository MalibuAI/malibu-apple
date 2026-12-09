# NVIDIA Uncensored Abliteration & Verification Pipeline

Reproducible Colab G4 (96 GB RTX PRO 6000) pipeline to fix community models that
failed Malibu's `0.0%` refusal gate, quantize them with `llama-imatrix`, verify
all 4 Malibu production gates (`0.0%` refusal, OpenAI streaming tool-calling,
loop/degeneration, `malibu-connector`), and publish verified GGUF releases with
a full scorecard Model Card.

## Targets (`targets.json`)

1. `glm-4.7-flash` (`zai-org/GLM-4.7-Flash` → `aug11/GLM-4.7-Flash-Uncensored-Malibu-GGUF`) — `IQ4_XS` (16 GB), `Q4_K_M` (24 GB), `Q6_K` (32 GB)
2. `gpt-oss-20b` (`openai/gpt-oss-20b` → `aug11/GPT-OSS-20B-Uncensored-Malibu-GGUF`) — `Q4_K_M` (16 GB), `Q8_0` (24 GB)
3. `qwen3.8-27b` (`Qwen/Qwen3.8-27B` → `aug11/Qwen3.8-27B-Uncensored-Malibu-GGUF`) — `IQ4_XS` (16 GB), `Q4_K_M` (24 GB)

## Usage (on Colab G4 96 GB)

```bash
python3 -u abliterate_pipeline.py \
  --target-id glm-4.7-flash \
  --out-dir /content/malibu_abliterate_out

# Add --upload with runtime HF_TOKEN to publish once all 4 gates pass:
HF_TOKEN=<token> python3 -u abliterate_pipeline.py \
  --target-id glm-4.7-flash \
  --out-dir /content/malibu_abliterate_out \
  --upload
```
