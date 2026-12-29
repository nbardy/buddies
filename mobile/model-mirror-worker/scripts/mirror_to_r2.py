#!/usr/bin/env -S uv run --with boto3 --script
"""Pre-populate Cloudflare R2 bucket `buddies-voice-models` from HuggingFace.

Uploads:
- Exact HuggingFace tree JSON responses (`hf-tree/...`)
- Resolved binary/LFS objects (`hf-files/...`)
- Deterministic 64 MiB chunk slices (`hf-chunks/.../manifest.json` + `part-XX`)
  for any object exceeding 450 MiB so Cloudflare's 512 MiB Free-plan edge-cache
  limit never blocks CDN caching on large encoders (Fluid Speech Pro 613 MB,
  Parakeet Ultra 594 MB).
"""
from __future__ import annotations

import concurrent.futures
import configparser
import hashlib
import json
import math
from pathlib import Path
import re
import sys
import tempfile
import time
import urllib.parse
import urllib.request

import boto3
from boto3.s3.transfer import TransferConfig
from botocore.exceptions import ClientError

BUCKET = "buddies-voice-models"
HF_ORIGIN = "https://huggingface.co"
USER_AGENT = "Buddies-ModelMirrorSync/1.1"

# Kokoro ANE-v3 pinned revisions from FluidAudio 0.18.8 KokoroAneV3Assets.swift
KOKORO_V3_REV = "8707eee7982d47e7d8010b20af482dff78ef3ca4"
KOKORO_BASE_REV = "006395f65025af251858b1ab0a7178a6a1e73f9f"
KOKORO_FP32_VOCODER_REV = "89102029b6d998c48a76a613805905a9704f1055"

COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$", re.IGNORECASE)
NEXT_LINK_RE = re.compile(r'<([^>]+)>;\s*rel="next"')

# Cloudflare Free/Pro/Business CDN caps edge caching at 512 MiB per object.
# Split objects above 450 MiB into 64 MiB parts (8x below the ceiling).
CHUNK_THRESHOLD_BYTES = 450 * 1024 * 1024
CHUNK_SIZE_BYTES = 64 * 1024 * 1024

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


def cache_control_for(rev: str, is_tree: bool = False) -> str:
    if COMMIT_SHA_RE.match(rev):
        return "public, max-age=31536000, immutable"
    return "public, max-age=3600" if is_tree else "public, max-age=86400"


def is_not_found(exc: ClientError) -> bool:
    code = str(exc.response.get("Error", {}).get("Code", ""))
    status = exc.response.get("ResponseMetadata", {}).get("HTTPStatusCode")
    return status == 404 or code in ("404", "NoSuchKey", "NotFound")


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
    """Fetch and cache a HuggingFace tree listing, following Link rel=next pagination."""
    path_part = f"tree/{rev}/{subpath}" if subpath else f"tree/{rev}"
    initial_url = f"{HF_ORIGIN}/api/models/{repo}/{path_part}"
    if query:
        initial_url += f"?{query}"

    all_items: list[dict] = []
    next_url: str | None = initial_url
    seen_urls: set[str] = set()
    cache_ctrl = cache_control_for(rev, is_tree=True)

    while next_url and next_url not in seen_urls:
        seen_urls.add(next_url)
        data, headers = hf_get_bytes(next_url)
        items = json.loads(data)
        if not isinstance(items, list):
            raise RuntimeError(f"Expected JSON list for {next_url}")
        all_items.extend(items)

        parsed = urllib.parse.urlparse(next_url)
        q_suffix = normalized_query_suffix(parsed.query)
        key = f"hf-tree/{repo}/{rev}/{subpath or '__root__'}{q_suffix}.json"
        extra: dict = {
            "ContentType": "application/json; charset=utf-8",
            "CacheControl": cache_ctrl,
        }
        link_header = headers.get("link")
        if link_header:
            extra["Metadata"] = {"link": link_header}
        s3.put_object(Bucket=BUCKET, Key=key, Body=data, **extra)

        match = NEXT_LINK_RE.search(link_header or "")
        next_url = match.group(1) if match else None

    return all_items


def mirror_file(s3, repo: str, rev: str, file_path: str, expected_size: int | None = None) -> tuple[str, int, str]:
    key = f"hf-files/{repo}/{rev}/{file_path}"
    cache_ctrl = cache_control_for(rev, is_tree=False)
    try:
        head = s3.head_object(Bucket=BUCKET, Key=key)
        existing_size = head["ContentLength"]
        if expected_size is None or expected_size < 0 or existing_size == expected_size:
            return (key, existing_size, "SKIP")
        if file_path.endswith(("/NOTICE", "/README.md")) and existing_size > 0:
            return (key, existing_size, "SKIP")
    except ClientError as exc:
        if not is_not_found(exc):
            raise

    encoded_path = urllib.parse.quote(file_path, safe="/")
    url = f"{HF_ORIGIN}/{repo}/resolve/{rev}/{encoded_path}"
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})

    with urllib.request.urlopen(req, timeout=300) as resp:
        content_type = resp.headers.get("Content-Type", "application/octet-stream")
        if "text/html" in content_type.lower():
            raise RuntimeError(f"HTML response for {url}")
        cl = resp.headers.get("Content-Length")
        header_size = int(cl) if cl and cl.isdigit() else -1
        target_size = expected_size if (expected_size is not None and expected_size >= 0) else header_size

        if 0 <= target_size <= 16 * 1024 * 1024:
            body = resp.read()
            if target_size >= 0 and len(body) != target_size:
                raise RuntimeError(f"Size mismatch for {url}: expected {target_size}, got {len(body)}")
            s3.put_object(
                Bucket=BUCKET,
                Key=key,
                Body=body,
                ContentType=content_type,
                CacheControl=cache_ctrl,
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
            if target_size >= 0 and written != target_size:
                raise RuntimeError(f"Truncated stream for {url}: expected {target_size}, got {written}")
            tmp.flush()
            s3.upload_file(
                tmp.name,
                BUCKET,
                key,
                ExtraArgs={"ContentType": content_type, "CacheControl": cache_ctrl},
                Config=TRANSFER_CONFIG,
            )
            return (key, written, "UPLOAD")


def ensure_chunks_for_object(s3, repo: str, rev: str, file_path: str) -> tuple[str, int, str]:
    """Ensure deterministic 64 MiB edge-cacheable slices exist for >450 MiB R2 objects."""
    src_key = f"hf-files/{repo}/{rev}/{file_path}"
    manifest_key = f"hf-chunks/{repo}/{rev}/{file_path}/manifest.json"
    head = s3.head_object(Bucket=BUCKET, Key=src_key)
    total_size = int(head["ContentLength"])
    src_etag = head["ETag"]
    content_type = head.get("ContentType", "application/octet-stream")
    if total_size <= CHUNK_THRESHOLD_BYTES:
        return (src_key, total_size, "NO-CHUNK-NEEDED")

    part_count = math.ceil(total_size / CHUNK_SIZE_BYTES)
    try:
        existing_obj = s3.get_object(Bucket=BUCKET, Key=manifest_key)
        existing_manifest = json.loads(existing_obj["Body"].read())
        if (
            existing_manifest.get("totalSize") == total_size
            and existing_manifest.get("sourceEtag") == src_etag
            and existing_manifest.get("chunkSize") == CHUNK_SIZE_BYTES
            and len(existing_manifest.get("parts", [])) == part_count
        ):
            return (manifest_key, total_size, "CHUNK-SKIP")
    except ClientError as exc:
        if not is_not_found(exc):
            raise

    parts: list[dict] = []
    cache_ctrl = "public, max-age=31536000, immutable"

    def upload_part(idx: int) -> dict:
        start = idx * CHUNK_SIZE_BYTES
        end = min(total_size - 1, start + CHUNK_SIZE_BYTES - 1)
        expected_len = end - start + 1
        part_name = f"part-{idx:02d}"
        part_key = f"hf-chunks/{repo}/{rev}/{file_path}/{part_name}"
        try:
            ph = s3.head_object(Bucket=BUCKET, Key=part_key)
            if (
                ph["ContentLength"] == expected_len
                and ph.get("Metadata", {}).get("source-etag") == src_etag
            ):
                return {"name": part_name, "start": start, "end": end, "size": expected_len, "etag": ph["ETag"]}
        except ClientError as exc:
            if not is_not_found(exc):
                raise

        resp = s3.get_object(Bucket=BUCKET, Key=src_key, Range=f"bytes={start}-{end}")
        data = resp["Body"].read()
        if len(data) != expected_len:
            raise RuntimeError(f"Short range read on {src_key} bytes={start}-{end}: got {len(data)}")
        sha256_hex = hashlib.sha256(data).hexdigest()
        put_resp = s3.put_object(
            Bucket=BUCKET,
            Key=part_key,
            Body=data,
            ContentType="application/octet-stream",
            CacheControl=cache_ctrl,
            Metadata={"source-etag": src_etag, "sha256": sha256_hex},
        )
        return {
            "name": part_name,
            "start": start,
            "end": end,
            "size": expected_len,
            "etag": put_resp["ETag"],
            "sha256": sha256_hex,
        }

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(upload_part, range(part_count)))
    parts.extend(sorted(results, key=lambda p: p["start"]))

    manifest = {
        "version": 1,
        "repo": repo,
        "rev": rev,
        "path": file_path,
        "sourceKey": src_key,
        "sourceEtag": src_etag,
        "contentType": content_type,
        "totalSize": total_size,
        "chunkSize": CHUNK_SIZE_BYTES,
        "parts": parts,
    }
    s3.put_object(
        Bucket=BUCKET,
        Key=manifest_key,
        Body=json.dumps(manifest, indent=2).encode("utf-8"),
        ContentType="application/json; charset=utf-8",
        CacheControl=cache_control_for(rev, is_tree=False),
    )
    return (manifest_key, total_size, f"CHUNKED({part_count})")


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

    # 1. Pinned ANE-v3 English manifest (including fold/ required on iOS/macOS 27+ Metal-free route).
    manifest_path = "ANE-v3/manifest.json"
    tasks.append((repo, KOKORO_V3_REV, manifest_path, -1))
    manifest_bytes, _ = hf_get_bytes(f"{HF_ORIGIN}/{repo}/resolve/{KOKORO_V3_REV}/{manifest_path}")
    manifest = json.loads(manifest_bytes)
    for f in manifest["files"]:
        rel = f["path"]
        # Skip non-runtime docs/conversion/validation directories; keep fast/, decoder/, fold/, runtime/ etc.
        if rel.startswith(("conversion/", "validation/", "samples/")):
            continue
        tasks.append((repo, KOKORO_V3_REV, f"ANE-v3/{rel}", f.get("bytes", -1)))

    # 2. Pinned base revision: EXACT bundles fetched by KokoroAneV3Assets.basePackagePrefixes.
    base_items = cache_tree_json(s3, repo, KOKORO_BASE_REV, "ANE", "recursive=true&limit=1000")
    base_models = {
        "KokoroAlbert.mlpackage",
        "KokoroPostAlbert.mlpackage",
        "KokoroProsody_v2.mlmodelc",
        "KokoroNoise_v2.mlpackage",
        "KokoroVocoder.mlpackage",
        "KokoroTail_v2.mlmodelc",
    }
    for item in base_items:
        if item["type"] != "file":
            continue
        p = item["path"]
        if any(p.startswith(f"ANE/{m}/") for m in base_models) or p in ("ANE/vocab.json", "ANE/af_heart.bin"):
            tasks.append((repo, KOKORO_BASE_REV, p, item.get("size", -1)))

    # Non-default English voices requested at KOKORO_BASE_REV by KokoroAneV3Assets.
    base_voices_items = cache_tree_json(s3, repo, KOKORO_BASE_REV, "voices")
    for item in base_voices_items:
        if item["type"] == "file":
            tasks.append((repo, KOKORO_BASE_REV, item["path"], item.get("size", -1)))

    # 3. Pinned fp32 Vocoder_v2 revision
    fp32_items = cache_tree_json(s3, repo, KOKORO_FP32_VOCODER_REV, "ANE", "recursive=true&limit=1000")
    for item in fp32_items:
        if item["type"] == "file" and item["path"].startswith("ANE/KokoroVocoder_v2.mlmodelc/"):
            tasks.append((repo, KOKORO_FP32_VOCODER_REV, item["path"], item.get("size", -1)))

    # 4. Main branch: legacy ANE chain (incl. KokoroVocoder_v2.mlmodelc) + G2P + English lexicon + voices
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
        "ANE/KokoroVocoder_v2.mlmodelc",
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

    voices_items = cache_tree_json(s3, repo, "main", "voices")
    for item in voices_items:
        if item["type"] == "file":
            tasks.append((repo, "main", item["path"], item.get("size", -1)))

    return tasks


def main() -> None:
    chunks_only = "--chunks-only" in sys.argv[1:]
    t0 = time.monotonic()
    s3 = make_s3_client()

    chunk_targets = [
        ("FluidVoice-Labs/fluid-speech-pro-coreml", "main", "Encoder.mlmodelc/weights/weight.bin"),
        ("FluidInference/parakeet-ultra-coreml", "main", "Encoder.mlmodelc/weights/weight.bin"),
    ]

    if not chunks_only:
        parakeet_v3_required = {
            "Preprocessor.mlmodelc",
            "Encoder.mlmodelc",
            "Decoder.mlmodelc",
            "JointDecisionv3.mlmodelc",
            "parakeet_vocab.json",
        }
        # Parakeet v2 uses JointDecision.mlmodelc (not JointDecisionv3.mlmodelc).
        parakeet_v2_required = {
            "Preprocessor.mlmodelc",
            "Encoder.mlmodelc",
            "Decoder.mlmodelc",
            "JointDecision.mlmodelc",
            "parakeet_vocab.json",
            "config.json",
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
        all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-ultra-coreml", parakeet_v3_required))
        all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-redux-coreml", parakeet_v3_required))
        all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-tdt-0.6b-v3-coreml", parakeet_v3_required))
        all_tasks.extend(collect_parakeet_files(s3, "FluidInference/parakeet-tdt-0.6b-v2-coreml", parakeet_v2_required))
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
                    if status != "SKIP" or done % 50 == 0 or done == len(items):
                        if sz >= 5 * 1024 * 1024 or status != "SKIP" or done == len(items):
                            print(
                                f"[{done}/{len(items)}] {status} {key} ({sz/1e6:.1f} MB)",
                                flush=True,
                            )
                except Exception as exc:
                    msg = f"ERROR {repo}@{rev[:8]}/{path}: {exc}"
                    print(msg, file=sys.stderr, flush=True)
                    errors.append(msg)

        if errors:
            print(f"Mirror completed with {len(errors)} error(s).", file=sys.stderr, flush=True)
            sys.exit(1)

    print("Generating 64 MiB CDN-cacheable chunks for >450 MiB encoders...", flush=True)
    for repo, rev, path in chunk_targets:
        key, sz, status = ensure_chunks_for_object(s3, repo, rev, path)
        print(f"  {status} {key} ({sz/1e6:.1f} MB)", flush=True)

    elapsed = time.monotonic() - t0
    print(f"Finished in {elapsed:.1f}s.", flush=True)


if __name__ == "__main__":
    main()
