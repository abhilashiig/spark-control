# Ideas

## Unsloth for fine-tuning (step 1 built 2026-12-19, untested on a Spark)

**Recommendation:** add Unsloth (github.com/unslothai/unsloth) for fine-tuning only, not as another inference engine.

- Its inference side (Studio chat, OpenAI API, `unsloth start` for coding tools, MoE offload) overlaps what Spark Control
  already does with vLLM/TensorFold/llama.cpp, chat, the gateway and Kilo Code/Pi/Hermes setup. A 5th engine adds little.
- The real gap is training: LoRA/QLoRA/full FT, GRPO/DPO, Data Recipes (datasets from PDF/CSV/DOCX), export to
  GGUF/NVFP4/FP8. 128 GB unified memory makes the Spark a good fine-tuning box; Unsloth has a DGX Spark guide.

**Step 1 (built, Unsloth.swift):** the ComfyUI pattern with Unsloth's own `install.sh`, pinned by commit, with
`UNSLOTH_STUDIO_HOME` in Spark Control's folder; Studio on 127.0.0.1:8890, an SSH tunnel to the Mac, and the
Unsloth page that opens it. Studio fills in its first-login password for loopback clients, which a tunnel is.
Still to check on a Spark: the install on aarch64 + GB10 and that the browser lands logged in.

**Step 2 (if used):** when a run exports a merged/NVFP4 model, offer to add it to the Models table as a vLLM model,
so training → ▶︎ happens without leaving the app.

**Open questions:**
- Memory: model starts count Studio's memory (they read what's free) but never stop it, so a run isn't lost;
  starting Studio stops nothing either. A run can still OOM if a model starts mid-run.
- The installer takes the newest `unsloth` on PyPI (at least the pinned floor), so the version isn't exact.
- Studio is AGPL-3.0 (Core is Apache-2.0). We only install it on the user's Spark, never bundle it, so that's fine.
- Unsloth's HF quants (hf.co/unsloth/...) likely already work through HF search, llama.cpp and vLLM; no integration needed.

**Gating question:** do we (or the people we hand the app to) actually fine-tune? If not, YAGNI.

## Muse Glimmer Yap: ideas from tonyd2wild's tuned recipe (noted 2026-12-20, not measured)

Source: github.com/tonyd2wild/Muse-Glimmer-1.5-30B-NVFP4-DGX-Spark ("Opt5a", updated 2026-12-19). Same image,
weights and drafter as our Yap; their W4A4 layers run on Humming, ours on cuDNN (cuDNN prefills long prompts faster).

- **Compilation settings:** `fuse_norm_quant: true` and more CUDA graph capture sizes (up to 512). Cheap, and where
  most of their decode gain comes from (79.6 vs 82.6 ms/step). Keeps our cuDNN prefill.
- **`kv_cache_planning` overlay:** fixes hybrid KV block padding; a bigger KV pool for the same memory (+6% for them).
- **A needle test:** we've never measured long-context recall with our uncalibrated FP8 KV cache (theirs: 5/5 to 500k).

A/B each against current Yap on an idle Spark before shipping.
