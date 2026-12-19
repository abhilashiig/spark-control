# Ideas

## Unsloth for fine-tuning (parked 2026-12-19)

**Recommendation:** add Unsloth (github.com/unslothai/unsloth) for fine-tuning only, not as another inference engine.

- Its inference side (Studio chat, OpenAI API, `unsloth start` for coding tools, MoE offload) overlaps what Spark Control
  already does with vLLM/TensorFold/Ollama, chat, the gateway and Kilo Code/Pi/Hermes setup. A 5th engine adds little.
- The real gap is training: LoRA/QLoRA/full FT, GRPO/DPO, Data Recipes (datasets from PDF/CSV/DOCX), export to
  GGUF/NVFP4/FP8. 128 GB unified memory makes the Spark a good fine-tuning box; Unsloth has a DGX Spark guide.

**Step 1 (cheap):** copy the ComfyUI.swift pattern (~180 lines): one-click pinned install on the Spark (Docker
`unsloth/unsloth` or `install.sh`), bind 127.0.0.1, SSH tunnel to the Mac, a "Fine-tune" page that opens Studio.
Let Unsloth's UI do the work.

**Step 2 (if used):** when a run exports a merged/NVFP4 model, offer to add it to the Models table as a vLLM model,
so training → ▶︎ happens without leaving the app.

**Open questions:**
- Memory: training takes a large, varying share of the unified pool; the "stop only what's in the way" logic must
  count a running Studio session, or model starts or the training run will fail with OOM.
- Unverified: does the Docker image run on the Spark's aarch64 + GB10 (sm_121)? Docs mention a DGX Spark guide and
  an ARM64 .deb. Test before choosing the install method.
- Studio is AGPL-3.0 (Core is Apache-2.0). We only install it on the user's Spark, never bundle it, so that's fine.
- Unsloth's HF quants (hf.co/unsloth/...) likely already work through HF search, Ollama and vLLM; no integration needed.

**Gating question:** do we (or the people we hand the app to) actually fine-tune? If not, YAGNI.
