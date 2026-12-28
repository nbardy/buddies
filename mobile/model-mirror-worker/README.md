# Buddies Voice Models — Cloudflare R2 Mirror Worker

Cloudflare Worker + R2 bucket (`buddies-voice-models`) serving allowlisted `FluidInference/*` CoreML voice models (Kokoro-82M ANE + Parakeet Ultra / Redux / v3 / v2) at full Cloudflare edge speed with **$0 egress fees**.

FluidAudio's `ModelRegistry.baseURL` is pointed at:
```
https://buddies-voice-models.nicholasbardy.workers.dev
```
via `VoiceModelRegistry.configureDefaultMirrorIfNeeded()` (override anytime with `REGISTRY_URL` or `MODEL_REGISTRY_URL`).

## Deploy Worker
```bash
wrangler deploy --cwd mobile/model-mirror-worker
```

## Pre-populate / Refresh R2 Cache
```bash
mobile/model-mirror-worker/scripts/mirror_to_r2.py
```
Requires `~/.cloudflare/accountid` and `~/.cloudflare/r2.credentials` (`[r2]` with `aws_access_key_id` and `aws_secret_access_key`). Skips files whose size already matches R2.
