#!/usr/bin/env -S uv run --with boto3 --script
"""Pre-populate Cloudflare R2 bucket `buddies-voice-models` from HuggingFace.

Uploads the exact HuggingFace tree JSON responses (`hf-tree/...`) and resolved
binary/LFS objects (`hf-files/...`) expected by the `buddies-voice-models`
Cloudflare Worker so FluidAudio clients hit 100% R2 edge cache on first launch.
"""
from __future__ import annotations

import concurrent.futures
import configparser
import json
import os
from pathlib import Path
import sys
import tempfile
import time
import urllib.parse
import urllib.request

import boto3
from boto3.s3.transfer import TransferConfig

BUCKET = "buddies-voice-models"
HF_ORIGIN = "https://huggingface.co"
USER_AGENT = "Buddies-ModelMirrorSync/1.0"

# Kokoro ANE-v3 pinned revisions from FluidAudio 0.18.8 KokoroAneV3Assets.swift
KOKORO_V3_REV = "8707eee7982d47e7d8010b20af482dff78ef3ca4"
KOKORO_BASE_REV = "006395f65025af251858b1ab0a7178a6a1e73f9f"
KOKORO_FP32_VOCODER_REV = "89102029b6d998c48a76a613805905a9704f1055"

TRANSFER_CONFIG = TransferConfig(
    multipart_threshold=32 * 1024 * 1024,
    multipart_chunksize=32 * 1024 * 1024,
    max_concurrency=6,
    use_threads=True,
)


def make_s3_client():
    account_id = (Path.home() / ".cloudflare/accountid").read_text().strip()
    cp = configparser.ConfigParser()
    cp.read(Path.home() / ".cloudflare/r2.credentials")
    sec = cp["r2"]
    return boto3.client(
        "s3",
        endpoint_url=f"https://{account_id}.r2.cloudflarestorage.com",
        aws_access_key_id=sec["aws_access_key_id"].strip(),
        aws_secret_access_key=sec["aws_secret_access_key"].strip(),
        region_name="auto",
    )


def hf_get_bytes(url: str) -> tuple[bytes, dict[str, str]]:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=60) as resp:
        return resp.read(), {k.lower(): v for k, v in resp.headers.items()}


def normalized_query_suffix(query: str) -> str:
    if not query:
        return ""
    pairs = sorted(urllib.parse.parse_qsl(query, keep_blank_values=True))
    encoded = "&".join(
        f"{urllib.parse.quote(k, safe='')}={urllib.parse.quote(v, safe='')}"
        for k, v in pairs
    )
    return f"__q__{encoded}"


def cache_tree_json(s3, repo: str, rev: str, subpath: str = "", query: str = "") -> list[dict]:
    path_part = f"tree/{rev}/{subpath}" if subpath else f"tree/{rev}"
    url = f"{HF_ORIGIN}/api/models/{repo}/{path_part}"
    if query:
        url += f"?{query}"
    data, headers = hf_get_bytes(url)
    items = json.loads(data)
    q_suffix = normalized_query_suffix(query)
    key = f"hf-tree/{repo}/{rev}/{subpath or '__root__'}{q_suffix}.json"
    extra = {"ContentType": "application/json; charset=utf-8"}
    if "link" in headers:
        extra["Metadata"] = {"link": headers["link"]}
    s3.put_object(Bucket=BUCKET, Key=key, Body=data, **extra)
    return items


def mirror_file(s3, repo: str, rev: str, file_path: str, expected_size: int | None = None) -> tuple[str, int, str]:
    key = f"hf-files/{repo}/{rev}/{file_path}"
    try:
        head = s3.head_object(Bucket=BUCKET, Key=key)
        existing_size = head["ContentLength"]
        if expected_size is None or expected_size < 0 or existing_size == expected_size:
            return (key, existing_size, "SKIP")
    except Exception:
        pass

    encoded_path = urllib.parse.quote(file_path, safe="/")
    url = f"{HF_ORIGIN}/{repo}/resolve/{rev}/{encoded_path}"
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})

    with urllib.request.urlopen(req, timeout=300) as resp:
        content_type = resp.headers.get("Content-Type", "application/octet-stream")
        if "text/html" in content_type.lower():
            raise RuntimeError(f"HTML response for {url}")
        cl = resp.headers.get("Content-Length")
        size = int(cl) if cl and cl.isdigit() else -1

        if size >= 0 and size <= 16 * 1024 * 1024:
            body = resp.read()
            s3.put_object(
                Bucket=BUCKET,
                Key=key,
                Body=body,
                ContentType=content_type,
            )
            return (key, len(body), "PUT")

        with tempfile.NamedTemporaryFile(prefix="r2sync-", delete=True) as tmp:
            written = 0
            while True:
                chunk = resp.read(4 * 1024 * 1024)
                if not chunk:
                    break
                tmp.write(chunk)
                written += len(chunk)
            tmp.flush()
            s3.upload_file(
                tmp.name,
                BUCKET,
                key,
                ExtraArgs={"ContentType": content_type},
                Config=TRANSFER_CONFIG,
            )
            return (key, written, "UPLOAD")


def collect_parakeet_files(s3, repo: str, required_prefixes: set[str], rev: str = "main") -> list[tuple[str, str, str, int]]:
    tasks: list[tuple[str, str, str, int]] = []
    root_items = cache_tree_json(s3, repo, rev, "")
    dirs_to_walk: list[str] = []
    for item in root_items:
        p = item["path"]
        t = item["type"]
        if t == "file":
            if p in required_prefixes or p.endswith(".json"):
                tasks.append((repo, rev, p, item.get("size", -1)))
        elif t == "directory" and p in required_prefixes:
            dirs_to_walk.append(p)

    # Walk each required bundle directory recursively, caching each level's tree JSON
    # (exactly how HFTreeLister walks directories).
    while dirs_to_walk:
        d = dirs_to_walk.pop(0)
        items = cache_tree_json(s3, repo, rev, d)
        for item in items:
            if item["type"] == "directory":
                dirs_to_walk.append(item["path"])
            elif item["type"] == "file":
                tasks.append((repo, rev, item["path"], item.get("size", -1)))
    return tasks


def collect_kokoro_files(s3) -> list[tuple[str, str, str, int]]:
    repo = "FluidInference/kokoro-82m-coreml"
    tasks: list[tuple[str, str, str, int]] = []

    # 1. Pinned ANE-v3 English manifest + fast/decoder/vocab/voices files (excluding fold/ which is beta M5/macOS 27 only)
    manifest_path = "ANE-v3/manifest.json"
    tasks.append((repo, KOKORO_V3_REV, manifest_path, -1))
    manifest_bytes, _ = hf_get_bytes(f"{HF_ORIGIN}/{repo}/resolve/{KOKORO_V3_REV}/{manifest_path}")
    manifest = json.loads(manifest_bytes)
    for f in manifest["files"]:
        rel = f["path"]
        if rel.startswith("fold/"):
            continue
        tasks.append((repo, KOKORO_V3_REV, f"ANE-v3/{rel}", f.get("bytes", -1)))

    # 2. Pinned base revision (ANE compiled models for v3 base chain) + recursive tree listing
    base_items = cache_tree_json(s3, repo, KOKORO_BASE_REV, "ANE", "recursive=true&limit=1000")
    base_models = {
        "KokoroAlbert.mlmodelc",
        "KokoroPostAlbert.mlmodelc",
        "KokoroAlignment.mlmodelc",
        "KokoroProsody.mlmodelc",
        "KokoroNoise_v2.mlmodelc",
        "KokoroVocoder.mlmodelc",
        "KokoroTail.mlmodelc",
    }
    for item in base_items:
        if item["type"] != "file":
            continue
        p = item["path"]
        if any(p.startswith(f"ANE/{m}/") for m in base_models) or p in ("ANE/vocab.json", "ANE/af_heart.bin"):
            tasks.append((repo, KOKORO_BASE_REV, p, item.get("size", -1)))

    # 3. Pinned fp32 Vocoder_v2 revision
    fp32_items = cache_tree_json(s3, repo, KOKORO_FP32_VOCODER_REV, "ANE", "recursive=true&limit=1000")
    for item in fp32_items:
        if item["type"] == "file" and item["path"].startswith("ANE/KokoroVocoder_v2.mlmodelc/"):
            tasks.append((repo, KOKORO_FP32_VOCODER_REV, item["path"], item.get("size", -1)))

    # 4. Main branch: legacy ANE chain + G2P + English lexicon + English voices
    tasks.extend(
        collect_parakeet_files(
            s3,
            repo,
            {"G2PEncoder.mlmodelc", "G2PDecoder.mlmodelc", "us_lexicon_cache.json", "g2p_vocab.json"},
            rev="main",
        )
    )

    ane_items = cache_tree_json(s3, repo, "main", "ANE")
    legacy_dirs = {
        "ANE/KokoroAlbert.mlmodelc",
        "ANE/KokoroPostAlbert.mlmodelc",
        "ANE/KokoroAlignment.mlmodelc",
        "ANE/KokoroProsody_v2.mlmodelc",
        "ANE/KokoroNoise_v2.mlmodelc",
        "ANE/KokoroVocoder.mlmodelc",
        "ANE/KokoroTail_v2.mlmodelc",
        "ANE/voices",
    }
    walk_dirs = []
    for item in ane_items:
        p = item["path"]
        if item["type"] == "file" and p in ("ANE/vocab.json", "ANE/af_heart.bin"):
            tasks.append((repo, "main", p, item.get("size", -1)))
        elif item["type"] == "directory" and p in legacy_dirs:
            walk_dirs.append(p)
    while walk_dirs:
        d = walk_dirs.pop(0)
        items = cache_tree_json(s3, repo, "main", d)
        for item in items:
            if item["type"] == "directory":
                walk_dirs.append(item["path"])
            elif item["type"] == "file":
                tasks.append((repo, "main", item["path"], item.get("size", -1)))

    # Also check root voices/ directory if present
    try:
        voices_items = cache_tree_json(s3, repo, "main", "voices")
        for item in voices_items:
            if item["type"] == "file":
                tasks.append((repo, "main", item["path"], item.get("size", -1)))
    except Exception:
        pass

    return tasks


def main() -> None:
    t0 = time.monotonic()
    s3 = make_s3_client()

    parakeet_required = {
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecisionv3.mlmodelc",
        "parakeet_vocab.json",
    }

    fluid_speech_pro_required = {
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
        "parakeet_vocab.json",
        "config.json",
    }

    all_tasks: list[tuple[str, str, str, int]] = []
    print("Collecting file manifests & caching tree listings...", flush=True)
    cache_tree_json(s3, "FluidVoice-Labs/fluid-speech-pro-coreml", "main", "", "recursive=true")
    all_tasks.extend(
        collect_parakeet_files(
            s3, "FluidVoice-Labs/fluid-speech-pro-coreml", fluid_speech_pro_required
        )
    )
    all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-ultra-coreml", parakeet_required))
    all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-redux-coreml", parakeet_required))
    all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-tdt-0.6b-v3-coreml", parakeet_required))
    all_tasks.extend(collect_kokoro_files(s3))

    # Deduplicate by (repo, rev, path)
    dedup: dict[tuple[str, str, str], int] = {}
    for repo, rev, path, size in all_tasks:
        dedup[(repo, rev, path)] = size

    items = [(repo, rev, path, size) for (repo, rev, path), size in dedup.items()]
    total_mb = sum(max(0, s) for _, _, _, s in items) / 1e6
    print(f"Mirroring {len(items)} files (~{total_mb:.1f} MB) to R2 bucket {BUCKET}...", flush=True)

    done = 0
    uploaded_bytes = 0
    skipped = 0
    errors: list[str] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        futs = {
            pool.submit(mirror_file, s3, repo, rev, path, size): (repo, rev, path)
            for repo, rev, path, size in items
        }
        for fut in concurrent.futures.as_completed(futs):
            repo, rev, path = futs[fut]
            done += 1
            try:
                key, sz, status = fut.result()
                if status == "SKIP":
                    skipped += 1
                else:
                    uploaded_bytes += sz
                if status != "SKIP" or done % 40 == 0 or done == len(items):
                    if sz >= 5 * 1024 * 1024 or done % 40 == 0 or done == len(items):
                        print(
                            f"[{done}/{len(items)}] {status} {key} ({sz/1e6:.1f} MB)",
                            flush=True,
                        )
            except Exception as exc:
                msg = f"ERROR {repo}@{rev[:8]}/{path}: {exc}"
                print(msg, file=sys.stderr, flush=True)
                errors.append(msg)

    elapsed = time.monotonic() - t0
    print(
        f"Finished in {elapsed:.1f}s: {len(items) - skipped - len(errors)} uploaded ({uploaded_bytes/1e6:.1f} MB), {skipped} skipped, {len(errors)} errors.",
        flush=True,
    )
    if errors:
        sys.exit(1)


if __name__ == "__main__":
    main()
