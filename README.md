# 🏋️ Weightroom

**Native macOS app for managing open-weight AI models on your Mac.**

See every model you have — Ollama, Hugging Face cache, and local folders — with accurate disk accounting, and download, organize, and clean them up from one place.

![macOS 15+](https://img.shields.io/badge/macOS-15%2B-blue) ![Swift 6](https://img.shields.io/badge/Swift-6-orange) ![Tests](https://img.shields.io/badge/tests-169%20passing-brightgreen) ![License](https://img.shields.io/badge/license-MIT-green)

## Install

Download the latest **Weightroom DMG** from [Releases](https://github.com/an0op/Weightroom/releases/latest), drag it to Applications, and launch. The app is notarized by Apple and updates itself (Sparkle, Ed25519-signed appcast).

## Features

### 📊 Overview Dashboard
- Animated storage donut by source (Ollama / Hugging Face / folders / free)
- Library health bar — complete, partial, broken, empty at a glance
- Reclaimable-space card with one-tap cleanup (problem models + orphaned Xet blobs)
- Storage timeline sparkline (one point per scan)
- Smart suggestions: same-family duplicate quants and models untouched for 90+ days
- Top-10 largest models with click-to-open

### 🗂 Library
- Table and card-gallery views, grouping by family or source
- Full-text search across names, publishers, formats, quants, and tags
- Multi-select (⌘-click, ⇧-click, **⌘A**) with bulk favorite / tag / remove
- Quick switcher (**⌘K**) — fuzzy-jump to any model
- Format/quant chips, proportional size bars, status pills, in-use pulse

### ⬇️ Downloads
- **Variant Explorer** — search the Hugging Face Hub, browse every variant of a model (each quantization with its exact size, split shards and per-quant directories grouped), and download just the ones you pick
- Gated models (Llama, Gemma…) supported: paste an HF token once — it is stored only in your macOS Keychain
- Pull from the Ollama registry (streaming progress) or Hugging Face (`hf` CLI)
- Bulk paste: queue a list of models at once
- Queue of 2 concurrent downloads, speed estimate, cancel, auto-rescan on completion

### 🧹 Cleanup, done safely
- Shared-blob awareness: sizes are inode-deduped, removals keep files other models still need
- In-use detection (Ollama `/api/ps` + `lsof`) warns before deleting loaded models
- Trash option; double-confirm for removals over 20 GB
- Xet CAS orphan cleaning for Hugging Face caches

### 🩺 Doctor
- System health checks: Ollama daemon, `hf` CLI, disk headroom vs quota, incomplete downloads, orphaned Xet blobs
- Per-model run parameters: memory verdict, KV-cache cost per token (hybrid-attention architectures flagged as upper bounds), largest context that fits, copyable runner snippet (`num_ctx` / `-c` / `--max-kv-size`)
- Duplicate finder: SHA-256 over same-size files finds byte-identical copies across sources (hard links and shared CAS blobs never flagged); removal reuses the safe flow

### 🏷 Organization
- Favorites, tags, sidebar smart filters (needs attention, stale 90+ days)
- Local folder sources: standalone GGUFs and safetensors/MLX directories, classic checkpoints (`.ckpt`/`.pth`/`.pt`/`.onnx`), Strata `.strata` containers, and interrupted downloads (`.part`/`.incomplete`) tracked as partial records
- FSEvents auto-rescan when model directories change
- Storage quota notifications, launch at login
- Export CSV / JSON, share a styled HTML report

### 🔄 Maintenance
- Automatic updates via Sparkle 2 — Ed25519-signed appcast on GitHub Releases
- Diagnostics: unified-log mirror plus a 500-event ring buffer; "Export diagnostics…" in the Doctor sheet
- About panel with version, repository links, and license

## Architecture

```
Sources/
  WeightroomCore/   Pure logic — scanners, parsers, removal engine,
                    downloads, duplicates, analytics. No SwiftUI. Swift 6 strict concurrency.
  WeightroomApp/    SwiftUI UI — dashboard, library, sheets, menu bar.
  wr/               CLI dev harness (scan/verify against du).
Tests/
  WeightroomCoreTests/  98 tests.
scripts/
  bundle.sh         Builds and assembles build/Weightroom.app.
  make-icon.swift   Generates the app icon programmatically.
```

- One dependency: Sparkle 2 (auto-updates), consumed as an SPM binary target. SwiftPM only — no Xcode project.
- Size accounting verified against `du` to within 0.001%.
- State lives in `~/Library/Application Support/Weightroom/`.

## Build & run

```sh
swift build                  # debug build
swift test                   # 98 tests
scripts/bundle.sh release    # → build/Weightroom.app (Developer ID + hardened runtime)
open build/Weightroom.app
```

Requirements: macOS 15+, Xcode 26+ toolchain. Hugging Face downloads use the
[`hf` CLI](https://huggingface.co/docs/huggingface_hub/guides/cli); Ollama pulls
require a running Ollama daemon.

## License

MIT — see [LICENSE](LICENSE).