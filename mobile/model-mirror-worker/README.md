# Buddies Voice Model Mirror (Cloudflare R2 + Global CDN)

Cloudflare Worker + R2 bucket (`buddies-voice-models`) serving allowlisted CoreML voice models at full Cloudflare edge speed with **$0 egress fees**:

- **STT:** `FluidVoice-Labs/fluid-speech-pro-coreml` (default), `FluidInference/parakeet-ultra-coreml`, `FluidInference/parakeet-redux-coreml`, `FluidInference/parakeet-tdt-0.6b-v3-coreml`, `FluidInference/parakeet-tdt-0.6b-v2-coreml`
- **TTS:** `FluidInference/kokoro-82m-coreml` (ANE-v3 + OS 27+ `fold/` + pinned base packages + pinned English voices + fp32 `KokoroVocoder_v2` + legacy ANE + G2P/lexicon), `FluidInference/pocket-tts-coreml` (allowlisted pull-through)

## Architecture

1. **R2 Custom Domain (`r2-models.nicholasbardy.com`)**: direct CDN-cached access to `buddies-voice-models` (Cloudflare Global CDN + Tiered Cache, unlike `*.workers.dev` which has zero edge caching).
2. **Worker Custom Domain (`models.nicholasbardy.com`)**: HuggingFace-compatible `/api/models/:org/:repo/tree/:rev` and `/:org/:repo/resolve/:rev/:filepath` endpoints with allowlist enforcement, `Range`/`If-Range`/`416`, `ETag`/`Last-Modified`, and `Retry-After` handling. `*.workers.dev` remains live for Builds 1–4 backwards compatibility.
3. **64 MiB Chunking for >512 MiB Encoders**: Cloudflare Free/Pro/Business CDN refuses to edge-cache single objects larger than 512 MiB. `mirror_to_r2.py` pre-splits `fluid-speech-pro-coreml` (`613 MB`) and `parakeet-ultra-coreml` (`594 MB`) `Encoder.mlmodelc/weights/weight.bin` into `hf-chunks/<repo>/<rev>/<path>/manifest.json` + `part-00`..`part-09` (each 64 MiB — 8× below the limit).

## Commands

```bash
# Sync all mirrored models (incl. Kokoro v3 base/fold/voices, Parakeet v2, and 64 MiB chunks)
./scripts/mirror_to_r2.py

# Refresh only 64 MiB chunks for >450 MiB encoders
./scripts/mirror_to_r2.py --chunks-only

# Deploy Worker (uses installed wrangler; never run interactive npx)
/Users/nicholasbardy/git/cf-remote-browser/node_modules/.bin/wrangler deploy
```
