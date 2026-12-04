# Agent notes

Spark Control is a native macOS SwiftUI app (Swift Package, no Xcode project). See README.md for build and tests.

- Build: `./build-app.sh` · Self-check: `./Tests/run.sh` (run it after touching Transform, Models, Remote,
  TensorFold or Benchmark).

## Sizing a vLLM model's memory (`memoryGB`)

A catalog entry's `memoryGB` becomes `--gpu-memory-utilization` as a fraction of `gb10Memory` (~130.6 GB).
The GB10's memory is unified, so everything the container takes comes out of that one pool. Be lenient:
a few spare GB cost nothing, and a tight budget fails at start.

- Add up: GPU weights + anything offloaded or pinned to "host RAM" (it's the same pool, e.g. Qwen4's 20.5 GB
  N-gram table) + MTP/drafter weights + ~5 GB for activations and CUDA graphs + the KV cache for one
  request at `startWindow`. Then add 15–20% on top.
- Don't size from weights alone. Qwen4 NVFP4's "~26 GB" weights plus its 20.5 GB table already use ~47 of
  its 50 GB, which leaves almost nothing for the KV cache at 262k.
- Leave ~15 GB for the OS, Docker and the app. Above ~110 GB, start at a smaller `startWindow` instead.
- Once the model has run on a Spark, replace estimates with measurements: `footprintGB`, or `baseGB` +
  `kvGBPerMillion`. Note in a comment what was measured.

## Changelog

Every user-facing change (feature, fix, behaviour change) gets a line in `CHANGELOG.md` under
`## [Unreleased]`, in the same commit, under `### Added`, `### Changed`, `### Fixed` or `### Removed`.
Write it for users, not as a commit log. Internal refactors and CI tweaks don't need an entry.

## Releases

Releases are cut from `main` by pushing a tag `vX.Y.Z`. `.github/workflows/release.yml` then runs the
self-check, builds the app, packs `SparkControl-vX.Y.Z.dmg` and publishes a GitHub release whose notes are
that version's CHANGELOG section. The workflow fails if that section is missing.

**Don't release on your own. Ask the user** when a release realistically matters, for example:
- a fix for a bug users hit (crash, broken model start, wrong API behaviour) has landed;
- a meaningful feature, or a few smaller ones, has accumulated under Unreleased;
- the user says they want to install, share or hand the app to someone.

Don't ask after every commit, for docs/CI/refactor-only changes, or while work is half done.

When the user agrees:
1. Pick the version (SemVer, but the user prefers small steps; most releases are patches):
   - **Patch** `X.Y.Z+1` (the default): fixes, polish, and small additions to an existing page or feature
     (a shortcut, a theme, a button, a setting). E.g. Terminal shortcuts + a theme fix → 1.8.1, not 1.9.0.
   - **Minor** `X.Y+1.0`: a new page, engine or major capability (e.g. adding the Terminal page itself),
     or several features at once.
   - **Major** `X+1.0.0`: breaking changes to config.json, the API or the gateway port; ask the user first.
   If the user names a version or a level, use theirs.
2. In `CHANGELOG.md`, rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` and add a fresh empty
   `## [Unreleased]` above it.
3. Set `CFBundleShortVersionString` in `Resources/Info.plist` to `X.Y.Z` (CI stamps it from the tag
   anyway; this keeps local builds honest).
4. Commit `Release vX.Y.Z`, then `git tag vX.Y.Z && git push origin main vX.Y.Z`.
5. Tell the user the release will appear at https://github.com/abhilashiig/spark-control/releases once
   the workflow finishes.
