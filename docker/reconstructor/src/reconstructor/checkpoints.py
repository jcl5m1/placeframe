from __future__ import annotations

import os
import zipfile
from collections.abc import Collection
from contextlib import contextmanager
from pathlib import Path
from shutil import copyfileobj
from typing import Any, Iterator

from numpy import asarray, float16, load, ndarray, savez
from numpy.lib.format import write_array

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


# names: read only these images (task #269: a merge of only the new recording reads the map's ring images, not all
# of them; the npz members are read one at a time). None: all images.
def load_features(
    s3_client: Any, bucket: str, reconstruction_id: object, reuse: bool = False, names: Collection[str] | None = None
) -> tuple[dict[str, ndarray], dict[str, ndarray], dict[str, ndarray], dict[str, tuple[int, int]]] | None:
    with _get(s3_client, bucket, reconstruction_id, "features", reuse) as arrays:
        if arrays is None:
            return None
        stored = [(i, str(n)) for i, n in enumerate(arrays["names"])]
        if names is not None:
            stored = [(i, n) for i, n in stored if n in names]
        stored_sizes = arrays["sizes"]
        keypoints = {n: arrays[f"k{i}"] for i, n in stored}
        descriptors = {n: arrays[f"d{i}"] for i, n in stored}  # half precision, as stored
        global_descriptors = {n: arrays[f"g{i}"] for i, n in stored}
        sizes = {n: (int(stored_sizes[i][0]), int(stored_sizes[i][1])) for i, n in stored}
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


# pairs: read only these pairs (task #269). None: all pairs.
def load_matches(
    s3_client: Any,
    bucket: str,
    reconstruction_id: object,
    reuse: bool = False,
    pairs: Collection[tuple[str, str]] | None = None,
) -> dict[tuple[str, str], tuple[ndarray, ndarray]] | None:
    with _get(s3_client, bucket, reconstruction_id, "matches", reuse) as arrays:
        if arrays is None:
            return None
        stored = [(i, (str(a), str(b))) for i, (a, b) in enumerate(arrays["pairs"])]
        if pairs is not None:
            stored = [(i, pair) for i, pair in stored if pair in pairs]
        return {pair: (arrays[f"a{i}"], arrays[f"b{i}"]) for i, pair in stored}


def save_matches(
    s3_client: Any, bucket: str, reconstruction_id: object, matches: dict[tuple[str, str], tuple[ndarray, ndarray]]
) -> None:
    pairs = list(matches)
    arrays: dict[str, ndarray] = {"pairs": asarray(pairs)}
    for i, pair in enumerate(pairs):
        arrays[f"a{i}"], arrays[f"b{i}"] = matches[pair]
    _put(s3_client, bucket, reconstruction_id, "matches", arrays)


# A build whose features (or matches) all came unchanged from another build's checkpoint takes that checkpoint as its
# own by a copy inside the object store instead of writing and uploading the same arrays again (a 16,422-image build:
# 21 min for 5.2 GB of features, 7 min for 1.55 GB of matches). boto3's managed copy does it in parts, so no part is
# over R2's 5 GB limit. False: the client has no copy (the fleet worker's storage) or the copy failed; the caller then
# writes the checkpoint itself.
def copy_checkpoint(s3_client: Any, bucket: str, base_id: object, reconstruction_id: object, name: str) -> bool:
    if not (ENABLED or KEEP):
        return True
    if not hasattr(s3_client, "copy"):
        return False
    source = {"Bucket": bucket, "Key": f"{base_id}/{PREFIX}/{name}.npz"}
    try:
        s3_client.copy(source, bucket, f"{reconstruction_id}/{PREFIX}/{name}.npz")
    except Exception as error:
        print(f"[checkpoint] copy of the {name} checkpoint of {base_id} failed ({error!r:.200}); writing it")
        return False
    print(f"[checkpoint] {name} checkpoint copied from {base_id} (all {name} of this build are its own, unchanged)")
    return True


# Task #269 (merge only the new recording): this build's checkpoint is the base map's checkpoint with the new images
# (features) or the new pairs (matches) added, so that a later merge into the new map finds every image and pair. The
# base map's members are copied from file to file, one at a time; only the new arrays are in memory.
def extend_features(
    s3_client: Any,
    bucket: str,
    base_id: object,
    reconstruction_id: object,
    keypoints: dict[str, ndarray],
    descriptors: dict[str, ndarray],
    global_descriptors: dict[str, ndarray],
    sizes: dict[str, tuple[int, int]],
) -> None:
    names = list(keypoints)

    def added(offset: int) -> Iterator[tuple[str, ndarray]]:
        for j, n in enumerate(names):
            yield f"k{offset + j}", keypoints[n]
            yield f"d{offset + j}", descriptors[n].astype(float16, copy=False)
            yield f"g{offset + j}", global_descriptors[n]

    def index(base: Any) -> tuple[int, dict[str, ndarray]]:
        old_names = [str(n) for n in base["names"]]
        old_sizes = [tuple(int(v) for v in row) for row in base["sizes"]]
        return len(old_names), {"names": asarray(old_names + names),
                                "sizes": asarray(old_sizes + [sizes[n] for n in names])}

    _extend(s3_client, bucket, base_id, reconstruction_id, "features", index, added)


def extend_matches(
    s3_client: Any,
    bucket: str,
    base_id: object,
    reconstruction_id: object,
    matches: dict[tuple[str, str], tuple[ndarray, ndarray]],
) -> None:
    pairs = list(matches)

    def added(offset: int) -> Iterator[tuple[str, ndarray]]:
        for j, pair in enumerate(pairs):
            yield f"a{offset + j}", matches[pair][0]
            yield f"b{offset + j}", matches[pair][1]

    def index(base: Any) -> tuple[int, dict[str, ndarray]]:
        old = [(str(a), str(b)) for a, b in base["pairs"]]
        return len(old), {"pairs": asarray(old + pairs)}

    _extend(s3_client, bucket, base_id, reconstruction_id, "matches", index, added)


def _extend(s3_client: Any, bucket: str, base_id: object, reconstruction_id: object, name: str, index: Any,
            added: Any) -> None:
    if not (ENABLED or KEEP):
        return
    LOCAL_DIR.mkdir(parents=True, exist_ok=True)
    path = LOCAL_DIR / f"{reconstruction_id}_{name}.npz"
    try:
        with _get(s3_client, bucket, base_id, name, reuse=True) as base:
            if base is None:
                print(f"[checkpoint] no {name} checkpoint of {base_id} to extend; {name} checkpoint not saved")
                return
            offset, replaced = index(base)
            # NpzFile keeps the zip open: its members are copied as they are (savez stores them uncompressed).
            source = base.zip
            with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED, allowZip64=True) as out:
                for info in source.infolist():
                    if info.filename.removesuffix(".npy") in replaced:
                        continue
                    with source.open(info) as src, out.open(info.filename, "w", force_zip64=True) as dst:
                        copyfileobj(src, dst, 16 * 2**20)
                for key, array in [*replaced.items(), *added(offset)]:
                    with out.open(f"{key}.npy", "w", force_zip64=True) as dst:
                        write_array(dst, asarray(array), allow_pickle=False)
        size = path.stat().st_size
        upload_file(s3_client, path, bucket, f"{reconstruction_id}/{PREFIX}/{name}.npz")
        print(f"[checkpoint] saved {name} checkpoint ({size / 1e6:.1f} MB: {base_id} + {name} of this build)")
    finally:
        path.unlink(missing_ok=True)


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
