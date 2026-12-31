# Changelog

All notable user-facing changes. Versions follow [Semantic Versioning](https://semver.org).
New entries go under **Unreleased**; a release renames that section to the version and date.

## [Unreleased]

## [1.22.0] - 2026-12-31

### Added
- vLLM: Muse Glimmer 1.5 30B Derisked (Blackfrost's derisked NVFP4 + FP8 build with BF16 vision, DFlash-2 drafts, 1M-token window, and Yap/OG modes).
- Hugging Face: GGUF models can run on vLLM as well as llama.cpp, through Ora Computing's ora-vllm plugin, which shares vLLM's image. Install it under Tools, and a downloaded quant's Set Up menu offers both engines. Only quants the plugin supports get the choice: Muse Glimmer, Qwen3, Qwen2 and Llama architectures, text only. Muse Glimmer can also use its drafter for faster replies; if that isn't on the Spark yet, the menu offers its 1.9 GB download separately.

### Changed
- vLLM is now the 30 December nightly (0.36.0rc1.dev1139): press Update on the vLLM page to get it. Muse Glimmer 1.5 runs on it as it is, without the patched model file. Saved models switch over on their own.

### Fixed
- Hugging Face: a GGUF whose quant is given in bits per weight (`3.1bpw`) is named after it, not its whole file name, so the model's name and API ID no longer repeat the repo's name. Other unusual file names don't repeat it either. Models already set up keep their API ID; remove and set them up again for the short one.
- Benchmark: GGUF models show the repo and quant they were measured with, not the API ID.
- Models: the Context column shows custom models' context window (from `--max-model-len` in the start command, or the Context Window set on the model's page) instead of a dash.
- API: requests sent just as the engine closes an idle connection (about 5 seconds after the last one on vLLM) no longer fail with a 502; the gateway sends them again on a new connection.
- Mistral 5 Nano (NemoChonk) models are recognised as thinking models, with their own levels (Low, High and Max) in Chat, Kilo, Pi and the API. They can't turn thinking off, so Off isn't offered.

## [1.21.2] - 2026-12-21

### Added
- Benchmark: the result now shows the weights it was measured with (the checkpoint, naming its quantization), and an Export PNG button saves the result — headline numbers, charts and tables — as an image to share.

### Removed
- DGPP. Models added from its catalog stay in the Models list but no longer start: delete them there. Downloaded weights stay on the Spark.

## [1.21.1] - 2026-12-20

### Fixed
- DGPP's Install no longer fails on "missing libraries": it first installs the FFmpeg 6 libraries DGPP needs from Ubuntu's packages, asking once for the Spark password.
- A DGPP model's memory comes from DGPP's own memory plan when it's added, not from its download size: Qwen3.8 Flash-Next needs about 101 GB, not 173 GB, because its 54 GB n-gram table is read from disk. Its context window is filled in from the same check.

## [1.21.0] - 2026-12-20

### Added
- DGPP, a C++ and CUDA engine written for the GB10, on a page of its own. Install puts a pinned, checksummed release on the Spark (590 MB, no sudo). Its catalog lists every model DGPP officially supports on one Spark (Qwen4 35B-A3B, Qwen3.8 27B, Qwen3.8 Flash-Next, Muse Glimmer 1.5, Inkling 2 Mini, Qwen3.5 122B-A10B and more), each started with DGPP's own tuned settings. Downloads go to the shared Hugging Face cache, so a model vLLM already downloaded isn't fetched again. DGPP has no API key, so a running model answers anyone on your network who can reach its port.

### Removed
- Ollama, now that llama.cpp runs GGUF models straight from the Hugging Face page: pick a repo's quant, download only that, and set it up as a llama.cpp model. The Ollama page, installer, search and pulls are gone. Models you set up with Ollama stay in the list as Custom models, and nothing on the Spark is touched.

### Changed
- The Models list filters by DGPP and llama.cpp, and both get their own badge colour.

### Fixed
- Mistral 5 Nano (NemoChonk) models take images in Chat without turning on Image input by hand.
- The "doesn't take images" alert asks for a restart only when one is needed.

## [1.20.0] - 2026-12-19

### Added
- llama.cpp for GGUF models, installed from the Hugging Face page's Tools. It runs a GGUF with the chat template inside the file and its vision projector, so models Ollama can't load yet (Muse Glimmer 1.5's GGUFs, for one) run. Each model gets its own port, so several can run side by side.

### Changed
- Hugging Face Discover: a GGUF repo's Download… lists its quants and downloads only the one you pick, with its vision projector, into the Hugging Face cache. Quants split into parts work too. Set Up… then adds it as a llama.cpp model with a memory estimate, which its first start replaces with a measurement. Downloaded GGUF repos offer Set Up… under On the Spark as well. The Hugging Face page no longer pulls into Ollama.

### Fixed
- Two models could end up with the same API name, for example after renaming one before its first start, and chats and requests then went to the other one. API names now never repeat; a model that already shares one gets -2 added when the app starts.
- A model Ollama fails to load now shows Ollama's reason in Logs, not just "error: 500". Applies to Ollama models set up from now on.

## [1.19.0] - 2026-12-19

### Added
- Ollama page: Delete… removes a pulled model from the Spark. It's off while a model using it is loaded.
- Unsloth page for fine-tuning: installs Unsloth Studio on the Spark (no sudo), starts it, and opens it in this Mac's browser through an SSH tunnel, so it isn't reachable from the network. Starting a model never stops Studio, so a training run isn't cut short.
- Downloading a TensorFold or vLLM model copies it from a backup drive plugged into the Spark when the backup has it, which is much faster than downloading it again. Anything the backup lacks still downloads from Hugging Face.

### Changed
- Hugging Face page: models you have and models to find are now two tabs, On the Spark and Discover. Typing in the search box jumps to Discover and shows results as you type, at the top of the page. Discover opens on trending models and sorts by trending, downloads, likes or last update. Each result shows its task, library and last update. Downloading shows progress and Cancel in the result itself, and a model you already have shows as On the Spark.
- Hugging Face Discover: Download… opens a list of a GGUF repo's quants with their sizes, and pulls the one you pick straight into Ollama, vision projector included, then opens the Ollama page to show its progress. Quants too big for the Spark's memory, or split into parts (Ollama can't pull those from Hugging Face), are marked. Once a quant is pulled, Set Up adds it as a model, named after the repo and quant. Other repos still download whole, with their size shown before you start.
- Hugging Face Discover reads a repo's files only when you open its Download…, so searching no longer runs into Hugging Face's rate limit.
- Search boxes: Esc clears the search and ⌘F jumps to it.
- TensorFold: Spark Control needs TensorFold 1.3.10 or newer again, since no model in its list needs 1.4.2 any more.

### Fixed
- Logs: you can select and copy across many lines, or all of it with ⌘A, and search it with ⌘F. Before, a selection stopped at the end of one line. Logs no longer jump to the bottom while you're scrolled up reading.

### Removed
- Qwen4 35B-A3B FP8 and Qwen4 35B-A3B NVFP4 from the TensorFold list: TensorFold can't read their tokenizer. Both are still available under vLLM.

## [1.18.4] - 2026-12-19

### Added
- TensorFold: Qwen4 35B-A3B FP8 and Qwen4 35B-A3B NVFP4, with images and MTP drafts. They use the same files as vLLM's Qwen4 35B-A3B and its NVFP4 version, so if you already have those, Download only checks the files and Delete leaves them in place.

### Changed
- TensorFold: Spark Control now needs TensorFold 1.4.2 or newer, the first release that serves Qwen4's FP8 and NVFP4 checkpoints on the Spark. An older engine on the Spark is flagged.

### Removed
- TensorFold: the "Not tested on one GB10" list. Every TensorFold model now shows under Models for TensorFold.

## [1.18.3] - 2026-12-19

### Added
- vLLM: Muse Glimmer 1.5 30B gets Yap and OG modes. Yap (the new default) reads prompts 28–50% faster (a 200k-token prompt starts replying in 115 s instead of 147 s) and decodes as fast as before, at about 7 GB more memory. It takes images but not video. OG is the published recipe. Models you've already saved stay on OG.

### Changed
- A vLLM model's mode, context and drafts now sit at the top of its Configuration tab.

## [1.18.2] - 2026-12-19

### Added
- vLLM: Muse Glimmer 1.5 30B (NVFP4, images, DFlash-2 drafts, 1M-token window), with the model file from a draft vLLM PR, which Download fetches.

### Changed
- vLLM moves to 0.36.0rc1 (a nightly), one image for every model: Qwen4 and Inkling 2 Mini no longer download their own. On a Spark with an older image, the vLLM page shows Update, which pulls the new one, stops running vLLM models and removes the older images Spark Control pulled, keeping any a saved model still uses. Qwen4 35B-A3B measured faster on it (Yap: decode 83 → 87 tok/s, 4 requests 210 → 233).

### Fixed
- A model whose only files on the Spark are a drafter it shares with another model (Arete 27B, Qwen3.8 27B) shows Download, not Failed or a partial download.

## [1.18.1] - 2026-12-18

### Added
- Backup: when a backup stops on files a container left owned by root, Fix Owner hands them back to you (asks for your Spark password if sudo needs it). Then back up again.

### Changed
- The download is signed with Developer ID and notarized by Apple, so macOS opens it without the unidentified-developer warning.
- vLLM: Qwen4 35B-A3B uses Qwen's updated MTP drafter (1207) and replies 15–20% faster, at every context length and with up to 4 requests at once (Yap: 83–86 vs 72–74 tok/s after 32k–200k prompts, 204 vs 168 with 4 requests). The model shows as not downloaded until you download it again; only the changed 8 GB is fetched, and the old copy is removed.
- vLLM: Qwen4 35B-A3B NVFP4 gets the same MTP update from RadixArk, plus Qwen's current chat template and tokenizer files, and replies 13–27% faster, most with long prompts (Yap: 91–93 vs 73–82 tok/s after 32k–200k prompts, 248 vs 203 with 4 requests). Download it again; only the changed 6.4 GB is fetched.

### Fixed
- Models: a model that failed or stopped responding stayed red under Running, and the menu bar kept its warning, with no way to clear it. Failed models now have Stop, which ends whatever is left of them on the Spark and clears the warning.
- Models: Load model did nothing for a model that needs nearly all of the Spark's memory (such as a custom model measured at 121 GB). It now starts once nothing else is running, and when a model can't start, the reason shows instead of nothing happening.

## [1.18.0] - 2026-12-05

### Added
- Models: mark favourites with the star next to a model's name, or from its right-click menu. Favourites list first, the latest first, on the Models page, in the API's model list and in the Hermes and Pi configs (Hermes also defaults to the latest favourite).
- Files: a new page to move files between your Mac and the Spark. Browse the Spark's folders, drop files or folders onto the page to upload, and download anything to your Downloads folder, with progress. A copy that stopped partway resumes where it left off.
- vLLM: Modes for Qwen4 35B-A3B and its NVFP4 version, picked on the model's page. Yap, the new default, replies faster (FP8: 56 vs 44 tok/s on prose, 78 vs 61 on code; NVFP4: 61 vs 51 and 79 vs 69, and faster with 4 requests at once) and fits the full 1M-token window in 70 GB (FP8) or 54 GB (NVFP4). Lore reads long prompts 10–15% faster. OG runs the published recipe. Benchmark runs show the mode they ran in.
- TensorFold: Qwen4 35B-A3B TFQ Ultra, TensorFold's near-lossless Qwen4 pack (4.5-bit experts, everything else BF16, about 63 GiB). Listed as untested until it has run on a Spark.

### Changed
- vLLM: Qwen4 35B-A3B and Qwen4 35B-A3B NVFP4 are now one entry each, with the Fast versions folded in as a mode. Models you've added keep their exact start command: a Fast one becomes Lore, a plain one OG.
- Benchmark: a fresh look, with the selected run's headline numbers, charts of prefill and decode by prompt size and by concurrent requests, and a run list you can sort from a menu. The full tables are under Details. The output log shows while a run is going, and stays only when a run fails.
- TensorFold: Install and Update now get TensorFold's newest release, and Spark Control needs TensorFold 1.3.10 or newer. An older engine on the Spark is flagged.

### Fixed
- Benchmark: the first prompt (32k) no longer measures low prefill and a slow time to first token on models with large prefill chunks, such as the Qwen4 recipes, so runs of the same setup agree.
- A model's settings changed while its start waited behind another one were overwritten by the old settings when it started.

## [1.17.2] - 2026-12-05

### Added
- Backup: each saved backup now shows its path inside `SparkBackups` on the drive, and you can browse the drive's `SparkBackups` folder to inspect backed-up files, symlinks, and Hugging Face repos.
- vLLM: Qwen4 35B-A3B NVFP4 Fast, the NVFP4 model tuned for the Spark: about a third faster replies (52 vs 39 tok/s on a GB10) and long prompts start a fifth sooner, with the same output. It uses the same weights as Qwen4 35B-A3B NVFP4, so there's nothing new to download if you have that one.

## [1.17.1] - 2026-12-04

### Added
- vLLM: Qwen4 35B-A3B Fast, the official FP8 model tuned for the Spark: about 25% faster replies (45 vs 36 tok/s on a GB10) and long prompts read a third faster, with the same output. It uses the same weights as Qwen4 35B-A3B, so there's nothing new to download if you have that one.

## [1.17.0] - 2026-12-04

### Added
- Backup: a new page for backing up the Spark's Hugging Face cache and folders you choose to an SSD plugged into the Spark's USB-C port (ext4, btrfs, xfs or f2fs). Backups go to `SparkBackups/<hostname>` on the drive, copy only what changed and never delete anything there. Mount and eject the drive from the page, format a drive as ext4 (after confirming the erase), and restore any backup with a choice of keeping newer files, adding missing files only, or replacing with the backup.

### Fixed
- vLLM: Qwen4 35B-A3B and Qwen4 35B-A3B NVFP4 failed to start on the Spark ("QSA NVFP4 on SM12x requires cake_qsa_nvfp4 kernel sources", then too little memory for the KV cache). They now use an FP8 KV cache and memory measured on a GB10 (98 GB and 81 GB at 262k), raised automatically for longer contexts; already-added models are updated.

## [1.16.4] - 2026-12-04

### Changed
- vLLM: model downloads now use the Spark's local `hf` CLI when installed (using the host's network, DNS and xet cache directly) and fall back to `hf` inside the vLLM container otherwise.

## [1.16.3] - 2026-12-04

### Added
- TensorFold: parses TensorFold's native `tensorfold` response block (`time_to_first_token`, `prefill_seconds`, `seconds`, `tokens_per_second`) whenever returned, using engine-reported prefill and decode speeds directly.

### Fixed
- Models: models that haven't served a request yet now show **Metrics pending** / **On first request** instead of guessing **App-measured** or **Engine metrics** before observing a response.

## [1.16.2] - 2026-12-04

### Added
- vLLM: managed models now start with `--enable-per-request-metrics` (existing saved vLLM recipes pick it up automatically on launch) so vLLM returns server-side TTFT, decode time, and scheduler queue wait directly in each response.
- Requests & Usage: when an inference engine reports native timings (vLLM `metrics`, Ollama/llama.cpp `timings`, or SGLang `meta_info`), Spark Control saves and displays those engine speeds directly — including for non-streaming requests — with an **Engine** / **Gateway** badge and queue time in the request detail pane.
- Models: each model's page (and the Models inspector) now always shows whether speed metrics come from the **Inference engine** or **Spark Control** (confirmed automatically on live requests).

### Changed
- Gateway: streaming now reads chunked network buffers with monotonic (`ContinuousClock`) arrival timestamps decoupled from client write backpressure, cutting per-chunk CPU overhead on high-throughput streams.
- Gateway & Chat: fallback decode speed now stops at the final generated token or finish chunk (excluding `[DONE]`, trailing usage chunks, and TCP close), ignores sub-20 ms TCP-coalesced bursts, and recognizes `/v1/responses` and `/v1/messages` streams.

### Fixed
- Usage: fully cached requests (0 uncached prompt tokens) no longer add their TTFT into the aggregate prefill speed denominator.

## [1.16.1] - 2026-12-04

### Added
- vLLM: added **Qwen4 35B-A3B** (`Qwen/Qwen4-35B-A3B-FP8`) and **Qwen4 35B-A3B NVFP4** (`RadixArk/Qwen4-35B-A3B-NVFP4`) on vLLM's Qwen4 preview image with images, native NVFP4 KV cache, `qwen4` reasoning and tool-call parsers, MTP ×3 drafts, and a 1M-token context window (starting at 262k).
- Thinking effort support for Qwen4 models (Off, Low, High and X-High), with automatic reasoning and vision detection.

### Changed
- Chat: the Thinking Effort menu now lists each model's own thinking levels (plus Model Default) and sends `reasoning_effort` through the gateway's translation, matching Pi, Kilo Code and Hermes.

## [1.16.0] - 2026-11-29

### Added
- Requests survive app restarts. The Requests page keeps your recent gateway history, and a request's body loads from disk only when you open it.

### Changed
- Local data (the config, chats with their attachments, benchmarks, and request history) now lives in one small SQLite database in the app's folder instead of separate JSON files. Existing files are imported automatically on first launch; the originals stay beside the database as `.migrated` backups.
- Chats load when you open them, so launching with a long history (and big attachments) is faster, and saving writes only what changed.
- Usage reads from the same stored request history, so no usage file is kept, and every request's stats are kept with no cap; "Reset usage" now clears the stored history, which also empties the Requests page.

## [1.15.3] - 2026-11-29

### Changed
- TensorFold, vLLM and ComfyUI: installing, updating or removing an engine shows a progress bar and the current step instead of a raw log. It disappears when the job is done. If the job fails, the reason shows, and Show Log opens the full output.
- TensorFold: the version line no longer shows which version the model list was tested with.

### Fixed
- Chat: a message sent in one chat while another chat was still being processed was silently dropped until that chat finished. Chats now stream at the same time, so a new chat answers immediately.
- Engines: one engine's install output no longer shows up on another engine's page or in the Hugging Face and Ollama sections.

## [1.15.2] - 2026-11-28

### Changed
- Gateway: with no API key set, requests from web pages in your browser are refused, so a website can't run models on your Spark through it. Set an API key to use the gateway from a browser app.
- Gateway: the gateway's own API key is no longer passed on to the model server on the Spark.
- Settings: with "Allow other devices to connect" on and no API key, the gateway section now warns plainly that anyone on your network can use the Spark. With LAN access off, it says local requests need no key.
- Connect: "Allow" for other devices now asks first and says what it opens up.
- Activity: the usage history keeps the newest 50,000 requests, so the app no longer reads an ever-growing file at launch.
- While the Spark is offline, the app checks for it less often (up to once a minute); a network change on your Mac still checks right away.

### Fixed
- Security: names read from the Spark (Hugging Face cache folders, Ollama model names) can no longer run commands when a download is started, cancelled or deleted.
- Security: `config.json` and the shared model list on the Spark, which hold API keys, are now readable only by you. vLLM's API key and the Wi-Fi password no longer show on the Spark's process list (`nmcli` still shows the Wi-Fi password briefly while it joins).
- Gateway: requests whose path tries to leave `/v1/` with `..` are refused, idle connections are closed after 2 minutes, and an out-of-range port shows an error instead of quietly using another port.
- Chat: typing in a chat's instructions or any settings field no longer rewrites the whole chats or config file on every keystroke, and long streamed replies stay smooth. Scrolling up while a reply streams no longer snaps you back to the bottom.
- Smart plug: Power On now shows, and Shut Down is disabled, when the Spark is offline on a fixed Local or Tailscale connection. Changing the plug's email keeps its saved password, and waiting for the Spark to power down no longer re-authenticates with the plug every 5 seconds.
- Wi-Fi: a failed scan after entering your password now says the Spark couldn't be reached instead of claiming the password was wrong.
- Overview: the four charts and the four tiles at the top now keep their rows full as you resize the window: all four side by side when there's room, two per row when there isn't, one per row only when the window is very narrow. Previously the GPU temperature chart could be left sitting alone on a fourth row, and at the default window size the charts showed one per row.
- Gateway: `bearer` (any capitalisation) in the Authorization header is accepted. A client that stops reading a response is cut off after 2 hours instead of holding its connection forever.
- Security: tool configs written by the Connect page, and their `.spark-control.bak` copies, hold the API key and are now readable only by you.
- Connect and model pages: code snippets stay valid when the API key contains quotes or backslashes.
- Ollama: models whose names contain quotes or backslashes now start and stop.
- Fixed crashes when a Hugging Face or Ollama model name isn't a valid URL.
- Set Up Key Login reports an error instead of hanging when `ssh-keygen` can't run, and stuck SSH commands are force-stopped after their timeout.

## [1.15.1] - 2026-11-27

### Added
- Overview: a Shutdowns card lists recent shutdowns and flags forced ones (power cut or crash, no clean shutdown), with an All / Forced filter. It reads the Spark's own boot records, going back as far as Ubuntu keeps them.

### Changed
- Smart plug: after a shutdown, the plug now turns off only once its power meter shows the Spark drawing about 1 W, rechecking every 5 seconds, so power is no longer cut while the Spark is still shutting down. If it still draws more after 5 minutes, the plug stays on.

### Fixed
- Requests: the close button and the Request/JSON/Response/Headers tabs stay pinned while you scroll a request's detail, so a long conversation no longer hides them.
- Requests: on narrow windows the table scrolls sideways instead of clipping columns, so every column stays reachable. The detail panel keeps its 400 pt width while the table has room to shrink, and narrows to 320 pt only once the window runs out of space.

## [1.15.0] - 2026-11-26

### Added
- Qwen3.8 27B on vLLM: a Coding agent adapter switch on its page serves Harness Hub's super-adapter, a LoRA trained for coding agents such as pi, Hermes Agent and OpenCode. It's off by default, takes 4 GB more memory and decodes about half as fast. Already downloaded the model? Press Download once more to fetch the adapter (about 2 GB).
- Settings → Smart Plug (Optional): remote power-on for your DGX Spark using a local Wi-Fi smart plug (currently supports TP-Link Tapo/Kasa plugs on TPAP firmware with automatic LAN discovery, MAC-based DHCP recovery, macOS Keychain password storage, live reachability gating so Power On Spark is hidden when away without local access, running-Spark safety guard on manual Turn Off, automatic plug power-off 10 seconds after Spark disconnects on shutdown, and one-click Power On Spark from the sidebar and menu bar).

### Changed
- Models: each row shows the model's Model ID (the name clients use) instead of its backend model ID, and the side panel calls it Model ID. The panel no longer shows the backend's port and direct endpoint, which skipped the gateway; clients connect through API Access.
- The request detail on the Requests page now shows the conversation as readable messages (with the parameters and tool names above them); long messages collapse with Show All, and the raw body moved to a JSON tab that wraps instead of scrolling sideways.
- Request bodies up to 1 MB are kept instead of 64 KB, so long agent requests no longer show up as one unformatted line. Older requests keep their stats but drop their body once ~4 MB is in use.
- Spark Control is now open source under the BSD 3-Clause License. The name and logo stay trademarks (see TRADEMARKS.md).

### Fixed
- The API now answers only to a model's model ID (the one listed by /v1/models and shown on its page). It used to also accept a model's backend ID, so a request could go to a different model that shared it (for example a custom Qwen3.8 27B serving as `qwen3.8-27b`) and fail with "isn't running". Clients set to a backend ID or a model's display name should switch to its model ID.
- Open at Login stays on after an update. Each new version used to show it as off and drop the app from Login Items.
- Requests: a request body over 1 MB no longer shows as an empty box that scrolls forever. It shows the first 1 MB as text and says the rest wasn't kept.

## [1.14.0] - 2026-11-25

### Fixed
- Thinking level in Pi, Kilo Code and Hermes now reaches the model. Qwen3.8 models (and Arete) get their own low, medium or xhigh effort instead of always thinking at xhigh, Inkling gets every level, gpt-oss gets low, medium or high, and other models switch thinking on or off. Pi's config is updated on launch.
- Kilo Code, Pi and Hermes now know each model's context window, read from its context setting. Custom models whose window can't be read get 250K, or the Context Window set on their page.
- Arete 27B is recognised as a reasoning model, so Pi and Kilo Code offer its thinking levels and its page shows Thinking Effort.

### Added
- Thinking Effort on a reasoning model's page: the effort used when a request doesn't set one, such as Medium or Low for Qwen3.8 models that think too long, or Off.
- Pi and Kilo Code list each model's own thinking levels once each: Off, Low, Medium and X-High for Qwen3.8 models, Off through X-High for Inkling, Low to High for gpt-oss, and Off and On for the rest. Kilo gets these as its reasoning variants.
- Requests shows a thinking badge next to the model (Off, On, or the effort level) as the gateway sent it. It turns amber when thinking was off but the model reasoned anyway.

### Changed
- Shorter copy across the app: fewer captions and explanations, terser tooltips and buttons (Send Test, Open Config, Restore). API Access drops its intro, section notes and the Use in Snippet action.
- API Access is redesigned: pick This Mac or Another computer and a model, and the base URL and a curl, Python, JavaScript or .env snippet update to match. Send Test Request runs it and shows the reply. Kilo Code, Pi and Hermes each get a card with their sync status, Open Config and Restore Previous (puts back the file from before Spark Control changed it). The model list is a table with each model's ID, memory, type and status, plus Copy ID and Use in Snippet.
- The Ember theme is now Nebula, with a cool violet in place of orange, in both Appearance and the Terminal. If you chose Ember, you get Nebula automatically.

## [1.13.0] - 2026-11-24

### Changed
- New look: a darker graphite theme with light primary buttons. The sidebar shows the Spark as a card, lists running models with their memory, and keeps a memory meter, Settings and power at the foot. Models is now a table with Engine, Context, Speculative, Memory and Fit columns, a Start or Chat button on each row, and a memory bar split by model and system reserve. A model's page has stat cards (memory, 24h requests and tokens, benchmark) and tabs; Requests has filters, a latency bar per request and a detail panel with prefill and decode speed and Copy as cURL; Usage, Overview, Chat and the TensorFold, vLLM and ComfyUI catalogs follow the same look. API Access, Hugging Face, Ollama, SSH Keys, Wi-Fi and Settings use the same cards in place of the system's grouped forms. ⌘K jumps to any page or model.

### Added
- Settings → General → Appearance: Soft Light (light with the whites toned down) and Soft Dark (dark lifted to charcoal), between Light and Dark.
- Settings → General → Appearance: NVIDIA, a black theme with NVIDIA green buttons and highlights, square corners and uppercase titles.
- Terminal: an NVIDIA colour theme (black with an NVIDIA green cursor).
- Settings → General → Appearance: Ember, the NVIDIA theme's black, square look with orange in place of green. The Terminal has a matching Ember colour theme.
- Settings: Cap GPU Clock and Switch Models Automatically are the same on every Mac connected to the Spark. The GPU cap shows what's set on the Spark, and Switch Models Automatically is shared with the model list.
- Models: a Model's Own Sampling switch on each model's page (off by default). When on, the temperature, top_p, top_k, min_p and penalty values coding tools send are dropped, so the model runs with its maker's recommended defaults. Parameter Rules still apply on top.

### Changed
- TensorFold models with images accept up to 64 images in a conversation instead of 4, with a 65,536-token image budget so each image keeps about the same detail. Models already set up get the new limits too; a limit you set by hand is kept.

### Fixed
- Terminal: ⌘K clears the terminal again instead of opening Search or jump to.
- Settings: pop-up menus no longer show in light colours while a dark theme is chosen.
- Overview: the stat cards and the CPU cores and Temperatures cards fill the page width instead of leaving empty space on the right, the last time on each chart is no longer cut off, legends wrap evenly, and Docker image sizes read "102 GB" like the rest.
- Requests: Copy as cURL asks for the model by its API name, so the copied command works against Spark Control's API.
- TensorFold's Check for Updates says Up to Date (or Couldn't Check) instead of doing nothing visible.
- Set Up Spark (in Settings) can be cancelled and opens with your current Spark filled in.
- Starting a model, and everything else the app runs on the Spark, works when the Spark's login shell is zsh. It failed with "no matches found: /tmp/spark-control/start-…-*.log" even though the model had started.
- Activity: a streamed reply whose output arrived all at once (vLLM sends tool calls that way) shows "—" for TTFT and Decode instead of an impossible speed like 11,000 tok/s, and no longer skews the Decode and Prefill averages.
- vLLM models now report cached prompt tokens, so Cached and Prefill on the Activity page are real instead of always 0. Takes effect the next time each model starts.

## [1.12.1] - 2026-11-24

### Added
- vLLM: Inkling 2 Mini (Thinking Machines' 26B-A3B with images and a 1M-token window). No vLLM release serves it yet, so it runs on vLLM's own preview image: Download pulls that image (11 GB) along with the model, and Delete removes both. It doesn't need the vLLM install at the top of the page. Settings come from vLLM's DGX Spark recipe and haven't been measured here yet.

### Changed
- vLLM models started with a reasoning parser now count as reasoning models in Chat and the coding tools without flipping the toggle, and Inkling models count as taking images.
- vLLM models with a 1M-token window (Inkling 2 Mini, Nemotron 3.5 Lightning) offer a 524,288-token context too.
- Inkling 2 Mini: its MTP drafts setting offers only Off or 7 tokens, the one count its drafter accepts; other counts made it fail to start.
- Inkling 2 Mini: choosing a larger context raises its Memory to what that context needs (about 53 GB for 512k, 77 GB for 1M), so it no longer fails to start with "KV cache is needed, which is larger than the available KV cache memory". A model already set to a context that doesn't fit gets the extra memory the next time the app opens.

### Fixed
- TensorFold install and update no longer fail partway through the download with no reason. A failed request through the gateway, or a change in the Mac's network, closed the app's SSH connection to the Spark and killed the install with it; the connection is now kept while it still answers, and the Logs page says when it has to reconnect. Downloads also retry, and a failed install names the step that failed.
- Benchmark: the warm-up now covers the prompt sizes it measures, so a server compiling kernels on first use no longer shows up as a slow first prompt or a slow 1× concurrent row (one Inkling run read 422 t/s prefill there instead of about 2,400).

## [1.12.0] - 2026-11-18

The redesign is out of beta. This release includes everything in 1.12.0-beta.1, plus:

### Added
- Codebase indexing on the Spark: pull a small embedding model with Ollama (say `qwen3-embedding:0.6b`), then click Set Up next to Kilo Code indexing on the Connect page. Any model with "embed" in its name is offered, from a menu when there are several; it's added and turned on if needed. It replaces Kilo Code's indexing provider (after a warning if one is set) and turns indexing on for every workspace. Embedding models stay out of Chat and the coding tools' model lists.
- TensorFold: Arete 27B (Nous Research's fine-tune of Qwen3.8 27B), MLX 4-bit with images and the DFlash2 drafter.
- Settings → Spark: optionally cap the Spark's GPU clock at 2200 MHz (stock 3003) so it runs cooler and quieter. Off by default. Once on, it's checked every time the app connects and kept across reboots; turning it off removes the cap. Asks for your Spark password only if sudo needs one.

### Fixed
- The sidebar lists running models under Models again, as before the redesign; click one to open it.
- The sidebar can be resized again: drag its edge. The width is remembered.
- Chat: the model name no longer runs into the profile and effort buttons in a narrow window, and says "Spark unreachable" instead of promising to load the model while the Spark is offline.
- Chat list: a chat from six days ago shows its weekday like the rest of that day's chats, not its date.
- Ollama pulls and Hugging Face downloads now show their progress. A pull that was still running or had failed stopped the page from updating, so it looked like nothing was happening.
- Wi-Fi and SSH Keys show "Spark unreachable" centred on the page, like Terminal, instead of in a card.

### Changed
- Models added from Ollama work with a stock Ollama install: they use port 11434, Ollama's default, so they can run beside models on the Spark's model port, and start and stop through Ollama's API instead of `ollama-start` / `ollama-stop` shell commands. Installing Ollama from the app now opens it to your Mac on that port; an existing install needs `OLLAMA_HOST=0.0.0.0:11434` set for its service.
- Uses less memory: image thumbnails in Chat are kept small, and the Requests page keeps at most about 4 MB of request bodies (older requests drop off sooner when prompts are long).
- Less text on every page: explanations that repeated what the controls already show are gone, and the rest are shorter. Warnings that prevent surprises (gated models, slow first starts, what a delete removes) stay.

## [1.12.0-beta.1] - 2026-11-17

### Added
- Notifications when a model is running, stops, stops responding or fails to start; when a download (Hugging Face, Ollama or a catalog model) finishes or fails, even with its page closed; when an install or removal finishes; and when a benchmark finishes. They show while Spark Control isn't the app in front, and can be turned off in System Settings.
- Settings → General → Appearance: System (follows macOS's light or dark mode), Light or Dark.
- Chat: thinking effort per chat for reasoning models: Off (no thinking, fastest), Low, Medium or High (the model thinks as long as it needs, as before). Low and Medium cap how long it thinks, which is faster but can make hard answers less careful.
- Chat: Retry under a reply generates it again from the same question (handy after an error or a weak answer). Messages after it are replaced.

### Changed
- New look: a flat, light window with a sidebar showing the Spark and whether it's online, pages grouped under Engines, Monitor and Device, and API Access at the foot. Every page has a simple title bar with its controls; Settings is in the menu under the Spark's name. "Spark" is now called Overview and "Connect" is API Access.
- Models is now a list of what's loaded and the rest of your library, with a memory bar and a details panel. The panel loads, stops or opens the model in Chat, and before loading shows how much memory it needs and which models it would unload. Settings and benchmarks open from the panel's Settings link or by double-clicking a model.
- Chat: search your chats; the model and whether it's loaded sit at the top of the conversation, and the message box says what sending will load and unload. Chat statistics, Show Chat Files and deleting chats are in the conversation's More (…) menu.
- TensorFold, vLLM and ComfyUI pages: each engine leads with its install button, and its models are listed with their size, a Download button, and Add to Models once downloaded.
- The app now notices when the Spark goes away (shut down or off the network) and shows it as unreachable, instead of showing "No model running".
- Menu bar: when the Spark is offline or a model fails, the icon stays the Spark Control bolt with a small warning badge instead of switching to a generic warning triangle.

## [1.11.0] - 2026-11-16

### Added
- Chat page: ⌘- or ⇧-click several chats and delete them together (right-click or the Delete key), delete all chats from the toolbar's More menu, and open the folder holding your chats and their attachments in Finder.
- Wi-Fi page: see the networks the Spark's Wi-Fi can reach, with signal, security and which ones it has saved, and switch it to another. When you reach the Spark over its Wi-Fi (directly or over Tailscale), you're told first how you could lose access: the new network has to be one this Mac joins too, or have internet access for Tailscale. If the Spark can't join the new network, it goes back to the one it was on. The Spark only lets you scan for networks over SSH with your password, so without it the list is from the Spark's last scan, and Scan with Password… gets a fresh one.

### Changed
- A model's API model name is fixed once it's added or first started, so renaming the model no longer changes the name your clients and chats use. Models you already have keep their current API name. To get a different one, add the model again.
- TensorFold and vLLM models show their backend model ID read-only: it's the name their start command serves.

### Fixed
- A TensorFold or vLLM model whose backend model ID didn't match the name its start command serves (for example after switching a model from vLLM to TensorFold) no longer sits at "Starting" until it times out. The ID now follows the start command, so the model is ready as soon as it loads.

## [1.10.0] - 2026-11-15

### Added
- Hugging Face page: everything in the Spark's Hugging Face cache with its size, whoever downloaded it, plus what's downloading now and what a running model is using. Delete a model you no longer need: one that's serving or downloading can't be deleted, and models in Spark Control that use it are named first.
- Hugging Face page: search Hugging Face's models from the toolbar, with each repo's download size, popularity and whether it's gated, and download one onto the Spark with progress. Downloads keep going if the Mac sleeps, can be cancelled, and are refused when the repo is bigger than the Spark's free disk.
- Hugging Face page: Clean Up removes the partial files that interrupted downloads leave behind, even after a later download finished, without touching the model itself.
- Hugging Face page: install the `hf` tool on the Spark with one click (no sudo), and sign the Spark in to Hugging Face with an access token, or sign it out, so gated models download. The token is checked with Hugging Face first and isn't kept on your Mac.
- Ollama: search ollama.com from the Ollama page and pull models onto the Spark, with progress. Each model lists every size it comes in, and Fits in Memory (on by default) shows only the sizes that fit in the Spark's memory. Turn it off to see them all.
- Ollama: install Ollama on the Spark from the Ollama page. It asks for your Spark password for sudo if needed and doesn't keep it.

### Fixed
- TensorFold: Qwen3.8 27B finds weights you downloaded under the repo's old name, Vontra/Qwen3.8-27B-MLX-4bit, instead of downloading 16 GB again. Download (or Resume) links the new name to that folder and leaves the folder as it is, so scripts that use the old name keep working. Deleting the model from TensorFold never deletes those files.
- Deleting a model downloaded with a recent `hf` (2.x) now frees its disk space. These keep their files in a store shared between models, which deleting the model's folder left behind.
- TensorFold: models downloaded with `hf` (Qwen3.8 27B Uncensored) no longer go missing from `hf cache ls` and `hf cache rm`.
- Chat: the chat list can be resized again by dragging its edge (lost in 1.9.3), remembers its width, and narrows with the window instead of holding the window wide.

## [1.9.3] - 2026-11-15

### Added
- TensorFold: Update now shows the release notes of every version between the installed one and the update before you confirm, so you can decide whether to update.
- vLLM: Qwen3.8 27B Uncensored (orcarouter's abliterated NVFP4 + FP8 build, with images and MTP). It's gated on Hugging Face: accept its terms and run `hf auth login` on the Spark before downloading.
- TensorFold: Qwen3.8 27B Uncensored (orcarouter's abliterated MLX 4-bit) with images and the DFlash2 drafter, the fastest way to run it on a Spark: about 70 tok/s on code and 29 on prose measured with its NVFP4 sibling, against 21 and 16 under vLLM, and more expected from the 4-bit weights. It downloads only the 4-bit weights (16 GB of the repo's 94 GB) and needs the Spark's `hf` tool.
- vLLM: Qwen3.8 27B Uncensored serves 8 requests at once instead of 4: about 150 tok/s in all on code and 111 on prose with 8 clients on a Spark, against a cap at 4 before. A single request runs as before. Already-added copies pick this up at their next start.

### Fixed
- Chat: the chat list keeps its width when you switch chats instead of jumping between wide and narrow.
- vLLM: Qwen3.8 27B Uncensored no longer fails to start with "Error in memory profiling" when the Spark's free memory changes during start-up (another model stopping, the page cache shrinking). Its context memory now has a fixed size, sized from the Memory setting, so vLLM skips that check.
- Starting a model again while an earlier start was still running no longer shows the new start as failed ("exited with code 137"): each start now has its own log.
- Engines: a model counts as downloaded only while every repo it needs is on the Spark, so a drafter added to a model later shows as still to download instead of failing at start.
- vLLM: downloads now use the Spark's Hugging Face login (`hf auth login`), so gated models download instead of failing with "Access denied … requires approval".
- vLLM: a model that fails to start now shows as failed within seconds; before, it stayed on "Starting…" until the startup timeout (40 minutes by default).
- Engines: a failed download now shows the actual error instead of a Hugging Face hint line, and a gated model explains how to get access, with a link to its page.

## [1.9.2] - 2026-11-14

### Fixed
- TensorFold: Qwen3.8 27B now starts with image input. It ships a vision encoder but was started text-only, so images sent to it were refused. Models already added pick it up at their next start.
- TensorFold: the Image input toggle now adds or removes --vision in the start command, so the model actually serves images; before, it only changed what coding tools were told.
- Chat: sending images to a model that doesn't take them now explains how to turn Image input on, instead of failing with the server's error.
- TensorFold: image models no longer refuse JPEG images with "libturbojpeg.so.0 is required". Installing or updating TensorFold now adds the libjpeg-turbo 3.1.4.1 library it needs, checked against its published SHA-256 and kept inside the engine's folder, with no sudo needed. If TensorFold is already installed, use Add JPEG Support on the TensorFold page.

## [1.9.1] - 2026-11-14

### Added
- TensorFold: when a newer stable TensorFold release is out, the engine row offers to update to it. The update is checked against TensorFold's signing key and test-run on the Spark before it replaces the installed version; if anything fails, the installed version stays as it was. Running models keep their version until restarted.
- TensorFold: after an update, Switch Back returns to the version you had before.

### Fixed
- Terminal: opening the page while the app was still connecting to the Spark no longer leaves it empty; the first shell opens as soon as the Spark is reachable.

### Changed
- First-run setup no longer comes filled in with an example hostname and user; enter your own Spark's.

## [1.9.0] - 2026-11-13

### Added
- Terminal: the usual Terminal.app shortcuts while a shell has the keyboard: ⌘T new tab, ⌘W close tab, ⌘1–9, ⌘⇧[ ⌘⇧] and ⌃Tab to switch tabs, ⌘K to clear, and ⌘+ ⌘− ⌘0 for text size (remembered). Copy, paste and Select All work as before.

### Fixed
- Terminal: a colour theme no longer tints the sidebar and the rest of the window.

## [1.8.0] - 2026-11-13

### Added
- Spark: a DGX Dashboard button opens NVIDIA's DGX Dashboard in your browser through an SSH tunnel, so you don't have to set one up yourself.
- SSH Keys page: lists every key that can log in to the Spark as you, with when and from where each last logged in, so you can remove any you don't recognise. This Mac's own key is marked and can't be removed, and a backup of the keys file is kept on the Spark.
- Terminal page: shells on the Spark in tabs (⌘T for a new one), with full colour, mouse and resizing so tools like vim, htop and tmux work. Tabs stay open while you use other pages. Pick a colour theme from the toolbar: System (follows light and dark mode), Solarized Dark, Solarized Light, Dracula or Nord.

## [1.7.0] - 2026-11-13

### Added
- Chat: paste images (⌘V), such as screenshots copied to the clipboard, or files copied in Finder, to attach them.

### Fixed
- Ollama: a running Ollama with no model loaded (for example while downloading one) no longer shows an Ollama model as running, so stopping or switching models can no longer stop Ollama mid-download.
- Models: the window no longer breaks (blank model list, sidebar pushed under the toolbar) when starting a model stops another one.
- Spark charts: time labels no longer pile on top of each other and the charts always show the last five minutes instead of rescaling as readings arrive. The CPU Cores and Temperatures cards are now the same height.

## [1.6.0] - 2026-11-12

### Added
- Chat: a new chat is titled by its model from your first message. Your question is shown as the title until then.
- Requests: search by model, client, endpoint, status or error.

### Changed
- The menu bar icon is the new bolt in black and white, filled while a model runs.
- A fresh look matching the iPhone app: rounded cards on a soft background, colourful model avatars with live status, coloured engine badges and sidebar icons, a redesigned Spark dashboard, and chat with avatars, gradient bubbles and a floating composer.

## [1.5.0] - 2026-11-12

### Changed
- Chat: scanned PDFs (no selectable text) are attached as one image per page, up to 20 pages, instead of failing. The model needs image input to read them.
- New app icon: a glowing green bolt on dark glass.

## [1.4.0] - 2026-11-12

### Added
- The app's version is shown in Settings → General and next to Quit in the menu bar.

### Changed
- Commands to the Spark share one SSH connection instead of logging in each time: about 0.2 s per command instead of 0.6 s, and the Spark no longer records a new login every few seconds. It's reopened after a network change.

## [1.3.0] - 2026-11-12

### Added
- Connect → Coding Tools adds Spark Control as a provider to Kilo Code, Pi and Hermes with one click, listing your enabled models with their prices and whether each reasons and takes images. Kilo Code is set up to show each request's cost. Tools you've added are kept up to date as models change (can be turned off); the previous config is kept as a `.spark-control.bak` file.
- Requests and Usage show which app sent each request: Kilo Code, Pi, Hermes (set up from Coding Tools) and Chat by name, any other app by the name it sends (X-Title or its User-Agent). Usage has a By Client breakdown.
- Chat: edit a message you sent (hover it and click the pencil, or right-click → Edit). Save & Resend replaces the replies after it.
- Chat: hover the gauge at the top for the chat's stats: context used (of the model's window when known), decode and prefill speed, time to first token, tokens, cache hit rate and cost.
- Chat profiles: each chat uses a profile with its own system prompt, picked from the menu at the top of the chat. Comes with Casual, Abliterated, Mathematics, Coding and Legal; add, edit, reorder, delete or restore them under Edit Profiles…. A chat's own instructions are sent after its profile's prompt. Profiles are kept on the Spark with the model list, so every Mac using it shares them.
- Each model's page has Reasoning and Image input switches, guessed from the model until you set them.

### Fixed
- Chat: Shift-Return (or Option-Return) adds a new line; Return sends.

### Changed
- `/v1/models` lists prices in OpenRouter's format (USD per token) plus each model's input types and reasoning support, so clients like Hermes can price requests.

## [1.2.1] - 2026-11-12

### Changed
- Models page lists only the models you've added to Spark Control. Downloaded but not-added models and image models stay on their engine's page, so the Text/Image filter is gone.

### Removed
- Qwen3.6 35B-A3B NVFP4 from the TensorFold list: TensorFold can't run it. It's still available under vLLM.

## [1.2.0] - 2026-11-12

### Added
- Models table sorts by any column (click its header), and remembers the choice.

### Fixed
- Models page: on a large or full-screen window the sidebar and page no longer get cut off at the top and bottom.

### Changed
- Models table: Start and Stop are round green and red buttons, so they read as buttons.
- The menu bar icon is the new app icon's dial and spark in black and white, following the menu bar's colour. The spark is filled while a model runs.

## [1.1.0] - 2026-11-12

### Added
- New app icon: an amber spark in a dial on midnight indigo.
- Several models can run at once. A model starts beside the running ones when its port is free and its memory
  need fits in the Spark's free memory (keeping 12 GB for the system); otherwise the least recently used model,
  ComfyUI included, stops first and a warning says what was stopped. Each model's page has a Memory needed field;
  it's measured on first start when not set, and for vLLM it sets the container's memory share (now about 50 GB
  per model instead of 85% of the Spark). New catalog models get their own port, vLLM models their own container,
  and TensorFold's stop command stops only its own server.
- Your models and each one's settings (context, MTP drafts, memory, prices, parameter rules…) are kept on the
  Spark in `~/.config/spark-control/models.json`, so every Mac running Spark Control sees the same list.
  A Mac connecting for the first time takes the Spark's list and adds any models of its own; after that the
  most recent change wins.
- Models page: a table of every model on the Spark, showing engine, status, context, drafts, memory, size on
  disk and port, with Text/Image filters and search. Start and stop from the table, double-click for a model's
  settings (or click the ⓘ next to its name), and a downloaded catalog model starts in one click. New models are downloaded from each engine's
  page, linked below the table with a short guide to picking one and to adding your own custom models. The sidebar lists only running models under it.
- Spark page (sidebar → Activity): live memory, CPU, GPU, power and temperatures with five-minute history
  charts, memory per process (ComfyUI, vLLM, TensorFold…), per-core load, and storage with what the model
  caches and Docker images take. The menu bar shows memory, GPU load and temperature.
- vLLM engine, next to TensorFold and Ollama under Engines in the sidebar: installs the official vLLM image (pinned by digest) with Docker and serves NVFP4
  models whose MTP head drafts tokens: Qwen3.6 35B-A3B, Qwen3.8 27B, Nemotron 3.5 Lightning,
  Nemotron 3 Super and Gemma 4 26B-A4B. Each model's page picks the context and MTP drafts (Off, 1, 2, 3),
  starting from the value that measured fastest on a Spark.
- ComfyUI engine for image generation: installs ComfyUI with PyTorch for CUDA 13.0 on the Spark (no sudo),
  downloads Z-Image-Turbo onto the Spark, and opens ComfyUI in this Mac's browser through an SSH tunnel; it
  listens only on the Spark, so it isn't reachable from the network. Starting it stops the running model,
  and starting a model stops it.
- ComfyUI starter models open straight to their workflow. Added Qwen-Image-Edit-2511 (about 31 GB) for editing
  an image from an instruction.

### Changed
- Shut Down Spark… moved from Settings to the foot of the sidebar, apart from everything else, still with a confirmation.
- Connect is now the last item in the sidebar.

### Fixed
- A model added with + and left without a start command is no longer saved; it's dropped when you leave its page.


## [1.0.0] - 2026-11-12

### Added
- Native macOS app that starts and stops models on a DGX Spark over SSH and serves them through one
  OpenAI-compatible API at `http://localhost:18080/v1`.
- Built-in chat with image, PDF and text attachments.
- Usage and speed statistics (tokens, cache hit rate, time to first token, prefill/decode speed) over
  4h / 24h / week / month / year / all.
- Per-model Spark ports.
- TensorFold catalog: install TensorFold, download tested models with their drafters, pick context length.
- Catalog shows models already on the Spark and partial downloads.
- Benchmarks.
- Release DMGs built by GitHub Actions when a version tag is pushed.
