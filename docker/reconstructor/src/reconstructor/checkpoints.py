from __future__ import annotations

import os
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

from numpy import asarray, float16, load, ndarray, savez

# Stage checkpoints for workers that can be preempted (rented interruptible GPUs): extracted features and
# feature matches are written to object storage as they complete, so a re-leased job resumes after the last
# finished stage instead of starting over. Off unless RECONSTRUCTOR_CHECKPOINTS=1, because on a single local
# worker the upload costs more than it saves.
ENABLED = os.environ.get("RECONSTRUCTOR_CHECKPOINTS") == "1"
# Keep the features and matches of every build (written once, after each stage) so a later merge into this map can
# reuse them instead of extracting and matching the map's images again (see run_reconstruction: reuse.json).
KEEP = os.environ.get("RECONSTRUCTOR_KEEP_FEATURES") == "1"
PREFIX = "checkpoints"
# Checkpoints go through files on disk (task #291): savez writes one array at a time and the upload reads the file
# in parts. Before, savez into a BytesIO and getvalue() made two more copies of all features in memory (a 6-8 GiB
# spike at 16,000-20,000 images), and the single PUT failed above 5 GB on R2 (#263).
LOCAL_DIR = Path(os.environ.get("RECONSTRUCTOR_CHECKPOINT_DIR", "/tmp/reconstruction_checkpoints"))


def load_features(
    s3_client: Any, bucket: str, reconstruction_id: object, reuse: bool = False
) -> tuple[dict[str, ndarray], dict[str, ndarray], dict[str, ndarray], dict[str, tuple[int, int]]] | None:
    with _get(s3_client, bucket, reconstruction_id, "features", reuse) as arrays:
        if arrays is None:
            return None
        names = [str(n) for n in arrays["names"]]
        stored_sizes = arrays["sizes"]
        keypoints = {n: arrays[f"k{i}"] for i, n in enumerate(names)}
        descriptors = {n: arrays[f"d{i}"] for i, n in enumerate(names)}  # half precision, as stored
        global_descriptors = {n: arrays[f"g{i}"] for i, n in enumerate(names)}
        sizes = {n: (int(stored_sizes[i][0]), int(stored_sizes[i][1])) for i, n in enumerate(names)}
        return keypoints, descriptors, global_descriptors, sizes


def save_features(
    s3_client: Any,
    bucket: str,
    reconstruction_id: object,
    keypoints: dict[str, ndarray],
    descriptors: dict[str, ndarray],
    global_descriptors: dict[str, ndarray],
    sizes: dict[str, tuple[int, int]],
) -> None:
    names = list(keypoints)
    arrays: dict[str, ndarray] = {"names": asarray(names), "sizes": asarray([sizes[n] for n in names])}
    for i, n in enumerate(names):
        arrays[f"k{i}"] = keypoints[n]
        arrays[f"d{i}"] = descriptors[n].astype(float16, copy=False)  # matching is insensitive to half precision; halves size
        arrays[f"g{i}"] = global_descriptors[n]
    _put(s3_client, bucket, reconstruction_id, "features", arrays)


def load_matches(
    s3_client: Any, bucket: str, reconstruction_id: object, reuse: bool = False
) -> dict[tuple[str, str], tuple[ndarray, ndarray]] | None:
    with _get(s3_client, bucket, reconstruction_id, "matches", reuse) as arrays:
        if arrays is None:
            return None
        pairs = arrays["pairs"]
        return {(str(a), str(b)): (arrays[f"a{i}"], arrays[f"b{i}"]) for i, (a, b) in enumerate(pairs)}


def save_matches(
    s3_client: Any, bucket: str, reconstruction_id: object, matches: dict[tuple[str, str], tuple[ndarray, ndarray]]
) -> None:
    pairs = list(matches)
    arrays: dict[str, ndarray] = {"pairs": asarray(pairs)}
    for i, pair in enumerate(pairs):
        arrays[f"a{i}"], arrays[f"b{i}"] = matches[pair]
    _put(s3_client, bucket, reconstruction_id, "matches", arrays)


# reuse: read another (earlier) build's stage outputs regardless of the resume setting. Gives the open npz file (None:
# no checkpoint); the downloaded file is deleted when the block ends.
@contextmanager
def _get(s3_client: Any, bucket: str, reconstruction_id: object, name: str, reuse: bool = False) -> Iterator[Any]:
    if not (ENABLED or reuse):
        yield None
        return
    LOCAL_DIR.mkdir(parents=True, exist_ok=True)
    path = LOCAL_DIR / f"{reconstruction_id}_{name}.get.npz"
    key = f"{reconstruction_id}/{PREFIX}/{name}.npz"
    try:
        if hasattr(s3_client, "download_file"):
            s3_client.download_file(bucket, key, str(path))
        else:
            path.write_bytes(s3_client.get_object(Bucket=bucket, Key=key)["Body"].read())
    except Exception:
        path.unlink(missing_ok=True)
        yield None
        return
    try:
        print(
            f"[checkpoint] {'reusing' if reuse else 'resuming from'} {name} of {reconstruction_id} "
            f"({path.stat().st_size / 1e6:.1f} MB)"
        )
        with load(path, allow_pickle=False) as arrays:
            yield arrays
    finally:
        path.unlink(missing_ok=True)


def _put(s3_client: Any, bucket: str, reconstruction_id: object, name: str, arrays: dict[str, ndarray]) -> None:
    if not (ENABLED or KEEP):
        return
    LOCAL_DIR.mkdir(parents=True, exist_ok=True)
    path = LOCAL_DIR / f"{reconstruction_id}_{name}.npz"
    try:
        savez(path, **arrays)
        size = path.stat().st_size
        upload_file(s3_client, path, bucket, f"{reconstruction_id}/{PREFIX}/{name}.npz")
        print(f"[checkpoint] saved {name} checkpoint ({size / 1e6:.1f} MB)")
    finally:
        path.unlink(missing_ok=True)


# A file to object storage without reading it into memory: boto3's upload_file sends it in parts (multipart above
# 8 MB), so no single PUT is over R2's 5 GB limit; the fleet worker's storage (fleet/remote_worker.py) has its own
# upload_file (pre-signed part URLs, #274). A client with put_object only gets the file's bytes.
def upload_file(s3_client: Any, path: Path, bucket: str, key: str) -> None:
    if hasattr(s3_client, "upload_file"):
        s3_client.upload_file(str(path), bucket, key)
    else:
        s3_client.put_object(Bucket=bucket, Key=key, Body=path.read_bytes())
