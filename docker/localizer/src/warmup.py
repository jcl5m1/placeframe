"""Warm the model and map caches after a restart (task #378).

The first request after a container restart paid the whole map load inline: about 10 s of MinIO download plus
about 8 s of model and h5 reads for a 5,000-image map (15-28 s observed on 11-30), plus about 0.5 s of first-use
CUDA kernel and autotune cost in the feature models. The models warm themselves here with one dummy inference,
and the maps a process loaded before the restart are likely to be asked for again, so every load is remembered
in <reconstructions dir>/warm_maps.json (id + the request's metrics, most recent first) and a daemon thread
loads them again at startup. /tmp/reconstructions is a bind mount (compose.local.yml), so the map files and the
warm list survive a restart and warming pays only the reads, not the download.

A request that arrives while its map is still warming waits on the map cache's load lock and shares the load —
the map is never loaded twice. Warming never exceeds LOCALIZER_MAP_CACHE_GB: it loads through MapCache, which
evicts the least recently used maps as usual.

The warm list is a hint shared by the three localizer processes: writes are atomic (a temporary name, then
rename) but not serialized between processes, so an entry can occasionally be lost. That costs one unwarmed map,
nothing more. LOCALIZER_WARM=0 turns warming off.
"""

from __future__ import annotations

import json
import os
from collections.abc import Callable
from pathlib import Path
from threading import Lock, Thread
from time import monotonic
from typing import Any, cast
from uuid import UUID

from core.reconstruction_metrics import ReconstructionMetrics

WARM_FILE = "warm_maps.json"
MAX_MAPS = 8  # the most recent loads; older entries are forgotten
# The maps a process warms at start: the most recent ones of the list (task #445: warming all 8 in 3 processes at once
# filled the load slot for minutes and delayed the first requests' maps; the others load on first use).
WARM_MAPS = int(os.environ.get("LOCALIZER_WARM_MAPS", "2"))
ENABLED = os.environ.get("LOCALIZER_WARM", "1") != "0"

_lock = Lock()  # this process's read-modify-write of the warm file

_Entry = dict[str, Any]  # {"id": str, "metrics": ReconstructionMetrics dump}


def record_map(reconstructions_dir: Path, id: UUID, metrics: ReconstructionMetrics) -> None:
    """Remember a map a request loaded (most recent first), so the next restart warms it."""
    if not ENABLED:
        return
    with _lock:
        entries = [e for e in _read(reconstructions_dir) if e.get("id") != str(id)]
        entries.insert(0, {"id": str(id), "metrics": metrics.model_dump(mode="json")})
        _write(reconstructions_dir, entries[:MAX_MAPS])


def read_warm_maps(reconstructions_dir: Path) -> list[tuple[UUID, ReconstructionMetrics]]:
    """The warm list, most recent first; entries that do not parse are skipped."""
    maps: list[tuple[UUID, ReconstructionMetrics]] = []
    for entry in _read(reconstructions_dir):
        try:
            maps.append((UUID(str(entry["id"])), ReconstructionMetrics.model_validate(entry["metrics"])))
        except (KeyError, TypeError, ValueError) as e:
            print(f"warm maps: entry skipped ({e})")
    return maps


def warm_maps(reconstructions_dir: Path, load: Callable[[UUID, ReconstructionMetrics], None]) -> list[UUID]:
    """Load every map of the warm list through load (the map cache); a map that fails is skipped."""
    warmed: list[UUID] = []
    for id, metrics in read_warm_maps(reconstructions_dir)[: max(WARM_MAPS, 0)]:
        t = monotonic()
        try:
            load(id, metrics)
        except Exception as e:  # a map deleted or changed since the entry was written
            print(f"warm maps: {id} not warmed ({e})")
            continue
        warmed.append(id)
        print(f"warm maps: {id} warmed in {monotonic() - t:.1f} s")
    return warmed


def warm_models() -> None:
    """One dummy inference per model, so the first real frame pays no CUDA module-load or autotune cost."""
    import numpy as np
    from PIL import Image as PILImage

    from core.image_preprocess import tile_image
    from core.lightglue import Descriptors, Keypoints

    from .localize import (
        DEVICE,
        global_descriptor_extractor,
        local_feature_extractor,
        local_feature_matcher,
    )
    from .torch_ops import from_numpy

    t = monotonic()
    image = PILImage.fromarray(np.random.default_rng(0).integers(0, 255, (768, 1024, 3), dtype=np.uint8))
    rgb = from_numpy(np.asarray(image, dtype=np.float32)).permute(2, 0, 1).div(255.0)
    keypoints_tensor, descriptors_tensor = local_feature_extractor(rgb.unsqueeze(0).to(DEVICE))
    for tile in tile_image(image):
        tile_tensor = from_numpy(np.asarray(tile, dtype=np.float32)).permute(2, 0, 1).div(255.0)
        global_descriptor_extractor(tile_tensor.unsqueeze(0).to(DEVICE))
    size = (image.height, image.width)
    local_feature_matcher(
        [("a", "b")],
        Keypoints({"a": keypoints_tensor.to(DEVICE), "b": keypoints_tensor.to(DEVICE)}),
        Descriptors({"a": descriptors_tensor.to(DEVICE), "b": descriptors_tensor.to(DEVICE)}),
        {"a": size, "b": size},
        1,
    )
    print(f"warm models: dummy inference in {monotonic() - t:.1f} s")


def start(reconstructions_dir: Path, load: Callable[[UUID, ReconstructionMetrics], None]) -> Thread | None:
    """Warm the models, then the maps of the warm list, in a background thread. None when disabled."""
    if not ENABLED:
        return None

    def run() -> None:
        try:
            warm_models()
        except Exception as e:  # warming is best-effort; the maps are warmed anyway
            print(f"warm models: failed ({e}); warming the maps anyway")
        warm_maps(reconstructions_dir, load)

    thread = Thread(target=run, name="localizer-warm", daemon=True)
    thread.start()
    return thread


def _read(reconstructions_dir: Path) -> list[_Entry]:
    try:
        data: Any = json.loads((reconstructions_dir / WARM_FILE).read_text())
    except (OSError, ValueError):
        return []
    if not isinstance(data, list):
        return []
    return cast(list[_Entry], [e for e in cast(list[Any], data) if isinstance(e, dict)])


def _write(reconstructions_dir: Path, entries: list[_Entry]) -> None:
    try:
        reconstructions_dir.mkdir(parents=True, exist_ok=True)
        tmp = reconstructions_dir / f"{WARM_FILE}.{os.getpid()}.tmp"
        tmp.write_text(json.dumps(entries))
        tmp.replace(reconstructions_dir / WARM_FILE)
    except OSError as e:
        print(f"warm maps: {WARM_FILE} not written ({e})")
