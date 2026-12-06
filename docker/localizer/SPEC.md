# docker/localizer/

## What this is

A Litestar ASGI service that answers `POST /localization`: given a query image plus one or more target reconstruction IDs, it returns each camera's 6-DOF pose in that reconstruction's coordinate frame, with a calibrated confidence pair and a 6x6 measurement covariance for the downstream Bayesian filter. Also exposes `GET /version` returning the build-time git SHA as the pipeline version. The phone client never reaches this service directly — it's behind `docker/api/`, which proxies via the generated `placeframe_localizer_client`. Stack-level context (where the localizer sits in the capture -> reconstruct -> localize flow, log query patterns, MinIO bucket layout) lives in `docker/SPEC.md`; this file covers the subsystem.

## Shape

### Module map

```
docker/localizer/
  Dockerfile               FROM neural-networks-base; bakes LOCALIZER_SHA (build-context hash) late
  entrypoint.sh            uvicorn src.main:app --host 0.0.0.0 --port 8000
  pyproject.toml           pycolmap, faiss-cpu, scipy, litestar; torch undeclared
                           (DEP003 ignore — pulled in via neural-networks extras)
  src/
    main.py                Litestar app + the /localization handler + S3 client
                           + calibration load + the per-process Map cache
    warmup.py              warm start (#378): dummy model inference + reload of the
                           warm list (warm_maps.json) in a background thread
    localize.py            load_models() (DIR/ALIKED/LightGlue) + the pipeline
    map.py                 Map dataclass + load_map (MinIO download + hydrate)
    build_metrics.py       PnP + features + calibration -> LocalizationMetrics
    schemas.py             Pydantic response models
    settings.py            MinIO + RECONSTRUCTIONS_BUCKET env config
    torch_ops.py           per-rank @overload typed torch primitives
    dump_openapi.py        CODEGEN=1 + print app.openapi_schema.to_schema()
  tests/                    pytest suite (build metrics, tracker, map download/cache/bundle,
                           rectify, tiles, pose gate, landmarks)
  openapi.json             committed; consumed by generate-clients
```

External support modules under `packages/python/core/src/core/`: `calibration` (Features / CalibrationArtifact / apply_global_calibration), `h5` (read_features / read_global_descriptors), `opq` (read_opq_matrix / read_pq_quantizer / decode_descriptors), `image_preprocess` (canonicalize_image / canonicalize_intrinsics / tile_image with shorter-side 1024px + 0.5 overlap), `model_wrappers` (factories around neural_networks.models.load_DIR / load_aliked / load_lightglue), `localization_metrics` (`RETRIEVAL_TOP_K_DEFAULT=12`, `RANSAC_THRESHOLD_DEFAULT=8.0`).

### Boot lifecycle

All heavy state loads at module import. `uvicorn src.main:app` imports `src.main`, which:

1. Reads settings, creates a long-lived boto3 S3 client (`src/main.py:80`).
2. Guards on `CODEGEN`. When unset (the production path):
   - `load_models()` (`src/localize.py:58`) imports `neural_networks.models` and materializes `global_descriptor_extractor` (DIR), `local_feature_extractor` (ALIKED), `local_feature_matcher` (LightGlue) on `DEVICE = "cuda" if cuda.is_available() else "cpu"`. Models stay GPU-resident for the container's lifetime.
   - `pipeline_version = environ["LOCALIZER_SHA"]` is captured for the cache-key contract. `LOCALIZER_SHA` is the content-addressed hash of the localizer image's build context (computed by `build_scripts.placeframe.context_sha.compute_service_shas`); it changes whenever the inference pipeline changes and nothing else, so unrelated repo commits do not invalidate calibration.
   - `load_global_calibration("/etc/placeframe/calibration/global.json", pipeline_version)` reads the artifact and hard-fails if missing, if `schema_version != 2`, or if its pinned `pipeline_version` doesn't match the image's `LOCALIZER_SHA`. The literal sentinel `"placeholder"` (from `core.calibration.PLACEHOLDER_PIPELINE_VERSION`) bypasses the version check with a stderr warning — intended only for placeholder calibrations whose values don't depend on the pipeline (zeroed weights, fixed sigmas).
3. Defines the `LocalizationRequest` model and the `localize_image` + `get_localizer_version` handlers, then constructs the Litestar app.
4. `warmup.start(RECONSTRUCTIONS_DIR, warm_map)` (`src/main.py:393`, task #378) spawns a daemon thread that warms the models with one dummy inference (ALIKED, DIR over the tiles, one LightGlue self-match — the first real frame then pays no CUDA module-load or autotune cost) and then loads the maps of the warm list (`<reconstructions dir>/warm_maps.json`: the id and request metrics of the maps this deployment loaded, most recent first, written on every fresh load). The thread loads through the `MapCache`, so a request that arrives mid-warm gets 503 map_loading and never starts a second load and the LOCALIZER_MAP_CACHE_GB limit applies to warmed maps as to any other. `/tmp/reconstructions` is a bind mount (`compose.local.yml`), so the downloaded map files and the warm list survive a container restart and warming pays only the reads, not the download. `LOCALIZER_WARM=0` turns warming off.

There is no shutdown hook — model memory, S3 client, downloaded artifacts on disk, and the in-memory `Map` cache all live until the container is killed.

The `CODEGEN` branch is the only opt-out: `src/dump_openapi.py` sets `os.environ["CODEGEN"] = "1"` before importing `src.main`, so codegen can produce the OpenAPI spec without torch / pycolmap / a calibration file present. `settings.get_settings()` is also CODEGEN-aware (`Settings.model_construct()` skips env-var validation).

### Request flow

`POST /localization` (`src/main.py:177`):

```
multipart body
  - reconstruction_ids: list[UUID]
  - metrics: dict[UUID, ReconstructionMetrics]   (per-recon map metrics)
  - camera_config: PinholeCameraConfig
  - axis_convention: AxisConvention              (OPENCV | UNITY)
  - retrieval_top_k: int | None                  (default 12)
  - ransac_threshold: float | None               (default 8.0)
  - image: UploadFile

maps = require_maps(reconstruction_ids, metrics)   # 503 map_loading when one is not loaded (task #445)
for id in reconstruction_ids:
    try:
        result = localize_image_against_reconstruction(maps[id], ...)
        results.append(Localization(id, transform, metrics))
    except LocalizationError as e:
        errors.append(f"Reconstruction {id}: {e}")

if not results:
    raise HTTPException(422, "; ".join(errors))
return results
```

Per-reconstruction errors are tolerated; only an empty result set produces a 422. The success response omits failed entries silently — a caller seeing `len(result) < len(reconstruction_ids)` cannot recover the per-id reason.

`GET /version` (`src/main.py:381`) returns the module-level `pipeline_version` as `text/plain`.

### Camera models

`camera_config` is a `core.camera_config.CameraConfig`: the pinhole fields (`width`, `height`, `orientation`, `fx`, `fy`, `cx`, `cy`) and three optional lens model fields, `model` (`PINHOLE` default, `OPENCV`, `OPENCV_FISHEYE`, `DOUBLE_SPHERE`, `UNIFIED`), `distortion` (`[]`; `[k1, k2, p1, p2]` or with `k3`; `[k1, k2, k3, k4]`; `[xi, alpha]`; `[xi, k1, k2, p1, p2]`) and `rectified_hfov_deg` (60 to 130, default 100). A request without the lens model fields is a pinhole request, as before.

`src/rectify.py` runs once per request, after `check_query_image` and before the pipeline:

- `PINHOLE`: the image stays the encoded bytes. If the image has a different size with the same aspect ratio, the intrinsics are scaled to the image. With a different aspect ratio the camera is used as sent.
- The other models: the decoded image (raw sensor pixels, before the orientation turn) is remapped to a pinhole image of the same size. Its horizontal field of view is `rectified_hfov_deg`, its principal point is the image centre and its axes are the axes of the real camera (no rectification rotation). One generic remap serves all models: for each pinhole pixel, the ray is projected with the model's function (`rectify.project`; pixel centres at integer coordinates, as OpenCV). The OPENCV and OPENCV_FISHEYE functions agree with `cv2.projectPoints` and `cv2.fisheye.projectPoints` (a test). `cv2.omnidir` (the unified model) is only in opencv-contrib, so it is not used. They are kept for the 16 most recent `(params_hash, width, height)` pairs. An image of a different size with the same aspect ratio (within 1 %) scales the calibration; a different aspect ratio gives `400`.

The pipeline then uses the pinhole image and its pinhole camera (`canonicalize_image` takes a decoded image too). Because the rectified camera has the same centre and axes, the pose found is the pose of the real camera. Pixels outside the field of view of the lens are black and give no features.

Query image refusals: `413` for more than 20 MB or more than 8192 px a side or 40 MP, `415` for a file that is not JPEG or PNG or that cannot be decoded.

### Map loading

A request never waits for a map load (task #445). `require_maps` (`src/main.py`) asks the `MapCache` for each map with `ready()`: a loaded map is returned; a map that is not loaded starts to load in a background thread (one load at a time per process), and the request gets `503` at once, body `{"status_code": 503, "detail": "Map loading: <ids>; retry in 5 s", "extra": {"code": "map_loading", "maps": [<ids>]}}` and the header `Retry-After: 5` (`LOCALIZER_RETRY_AFTER_S`). All the cold maps of one request start to load at once. Before the 503, the request waits up to `LOCALIZER_LOAD_WAIT_S` (8 s; async, the process serves other requests) for its maps, so a short load answers 201 at once. A request whose maps do not fit in the map cache together is answered from the loaded ones. A process warms at most `LOCALIZER_WARM_MAPS` (2) maps of the warm list at start, and a warm load takes the load slot only while no request load waits for it. The requests for the loaded maps of the same process go on during the load. A tracked frame needs all its single maps, and of each tiled place at least one of its tiles to try (the frame uses the loaded tiles); the check is before any tracker update, so a frame that gets 503 changes no tracker. When a background load fails, the next request for the map gets its error (`409` for a map that differs from its manifest, else `500`), and the request after that loads it again. A map whose files are missing in MinIO (no object under `<id>/`, or, without a listed bundle, no `sfm_model/` object or one of the four localizer files) is not a load error (task #532; before, pycolmap's `sfm_model files do not exist` answered `500` on every request): the request gets `404`, body `{"status_code": 404, "detail": "The map's files are missing on the server", "extra": {"code": "map_files_missing", "maps": [<ids>]}}`. The `MapCache` keeps this answer for `LOCALIZER_MISSING_S` (60 s) without listing MinIO again, then lists it on the next request; the files appearing meanwhile load the map then. The log says it once per map and process (`map <id>: its files are missing ...`), not once per request or per check. A request with several maps goes on with the others when only some are missing (a tracked frame skips a missing tile); `404` when all of them are missing. Any other read error (a damaged model) stays `500`. The API gives the 503, its code and its Retry-After to the client (`docker/api/src/routers/localization.py` `_map_loading`), not a 502, and the 404 map_files_missing with its code (`_map_files_missing`).

A removed download directory does not stop the loads (task #418). `/tmp/reconstructions` is a bind mount, and a bind mount keeps the directory it found when the container started. When that directory is removed or moved to another disk on the host (12-01: `pf_data/reconstructions_cache` was moved to `/mnt/hdd12t` and replaced by a symlink), the container still sees a directory, but its link count is 0 and every file or folder created in it fails with `ENOENT`: each cold map load raised `FileNotFoundError` for 23 h, until a container restart. `load_map` first checks the link count (`download_dir`). In a removed directory it prints an error that says to restart the container, and downloads into `/tmp/reconstructions.private`, a folder on the container's own disk (lost at a restart, not shared through the host). The ops watchdog reports the stale mount (placeframe-insta360 `ops/watchdog.py`, check `mounts`).

`src/map.py` `load_map` runs in that background thread (or in the warm-start thread):

0. A map whose derived manifest lists the bundle (`download/map.tar.zst`, task #297) loads from the shared bundle folder `/tmp/reconstructions/bundles/<id>.<sha256[:16]>/` (`shared_bundle`, task #445). The first process takes a file lock (`bundles/<id>.lock`, `fcntl.flock`), downloads the bundle, checks its sha256, extracts it to a new temporary folder of its own (`bundles/<id>.<random>.tmp/map`, `tempfile.mkdtemp`) and renames that folder into place; the other processes wait for the lock and use the folder. The rename is atomic, so a folder is complete or absent. The folder stays (one download and one extract per map, also across a restart); under the lock, an older bundle folder of the same map and unfinished work of a stopped process are removed. A folder that does not read is extracted again, once. Its removal also takes the lock, and removes the folder only when it is still the copy that did not read: each extract writes a random id (file `.copy`) into the folder before the rename, and the removal compares that id, not the inode number, because a filesystem reuses a freed inode number at once (overlay and ext4 do), so a new copy can have the inode of the one just removed. A process whose read of an old copy failed late thus never removes the new copy that another process has just made and is reading. A folder without an id (damaged, or made before the id existed) matches only a folder without an id. Else the text model:
1. `_manifest_objects` reads the map's manifest (if it has one). Paginate `s3.list_objects_v2(Bucket=bucket, Prefix=f"{id}/")` and, for every key matching `{id}/sfm_model/...` or one of `global_descriptors.h5`, `features.h5`, `opq_matrix.tf`, `pq_quantizer.pq`: keep the local copy under `/tmp/reconstructions/{id}/` when its sha256 is the manifest's, else download the key to a per-process temporary name and rename it atomically onto the shared path. The three localizer processes share the download directory, so a map one process downloaded is not downloaded again by the others.
2. `pycolmap.Reconstruction(.../sfm_model)` reads the COLMAP binaries (`points3D.bin`, `images.bin`, `cameras.bin`).
3. For each sorted image_id, hydrate `image_sizes[(h, w)]`, `keypoints[float32]` from `features.h5`, `pq_codes[uint8]` from the same file, and append the variable-tile-count `[tiles, RetrievalDim]` global descriptors from `global_descriptors.h5` into a list.
4. Zero-pad the per-image tile descriptor list into one rank-3 ndarray of shape `[NumImages, MaxTiles, RetrievalDim]` (the unused slots are zero so the later `amax` over query-tile x db-tile pairs naturally drops them).
5. Load the faiss `OPQMatrix` and `ProductQuantizer` from `opq_matrix.tf` / `pq_quantizer.pq`.
6. Re-validate the API-forwarded `ReconstructionMetrics` as `RawMapMetrics` — drops every field except the five the calibration features consume (`map_image_count`, `map_point_count`, `map_avg_track_length`, `map_bounding_volume_m3`, `map_viewpoint_diversity`).

Memory (task #445, after OOM kills on 12-03 20:56-21:20: after a restart the 3 processes warmed the same 8 maps at once and each reached 5.1-5.2 GB, over the 14g limit of the container; the map cache counted only ~1.5 GiB of it): one map load at a time in the container (`_load_slot`: `LOCALIZER_LOAD_SLOTS` file locks `load.slot.<k>` in the reconstructions dir, default 1); before a load the cache makes room for the map's expected size (its size at an earlier load, else 1.5 x its `features.h5` + `global_descriptors.h5`) instead of after the load; inside the slot it drops its own maps until the container's free memory (cgroup `memory.max` minus anon + shmem) is 2 x the expected size + `LOCALIZER_HEADROOM_GB` (1); the maps that a request asked for in the last 60 s are dropped last. The headroom is the smaller of the container's and the host's (`/proc/meminfo` MemAvailable minus `LOCALIZER_HOST_FLOOR_GB`, 1.5), so the memory guard also keeps the host's MemAvailable above about 3 GiB (the reconstructor's and the localizer's caps are more than the machine's RAM). While a big build holds bin/heavy's hold slot (an flock on `hold.<n>.lock` in the heavy dir, mounted read-only at `/run/heavy`), no warm load starts. A warm load is optional: it is skipped when the map does not fit in the cache without dropping one, or the container has not the memory.

Returns a frozen `Map` dataclass. Cached in `_maps` (`src/main.py`), a `MapCache` that evicts the least recently used maps above LOCALIZER_MAP_CACHE_GB and maps unused for LOCALIZER_MAP_IDLE_H (task #295); the idle drop keeps the maps of the warm list (task #445). A fresh load is recorded in the warm list (`warmup.record_map`, task #378) so a restart loads the map again in the background, and a map in use is recorded again at most every 10 min per process, so it stays in the list. A map whose approved landmark removals changed (task #330) loads again in the background; the requests use the old copy until then.

### Pipeline

```
canonicalize_image            EXIF rotate -> lanczos resize so short side = 1024 -> RGB
        |
        +--> ALIKED              local keypoints + descriptors
        |
        +--> tile_image          square 1024-tiles, 0.5 overlap
                |
                +--> DIR         global descriptor per tile -> stack
                       |
                       +--> sim  query_tiles x db_tile_descriptors (matmul + permute)
                              |
                              +--> amax over (query_tile, db_tile) per image
                                     |
                                     +--> topk -> matched_image_ids
                                            |
                                            +--> decode_descriptors (OPQ.reverse_transform
                                                  o PQ.decode o L2-normalize)
                                                    |
                                                    +--> LightGlue match
                                                           query x each db image
                                                           |
                                                           +--> 2D-3D correspondences
                                                                  via images[id].points2D
                                                                  (drop pts without point3D_id)
                                                                  |
                                                                  +--> RANSAC + PnP
                                                                        return_covariance=True
                                                                          |
                                                                          +--> change_basis
                                                                                if axis=UNITY
                                                                                |
                                                                                +--> Features
                                                                                +--> apply_calibration
                                                                                +--> sigma_meas =
                                                                                       a*PnP_cov + b*I_6
                                                                                +--> gate on
                                                                                       calibration.{loose,tight}_min
                                                                                +--> return Transform +
                                                                                       LocalizationMetrics
```

Each GPU-bound stage ends with `cuda.synchronize()` so the per-stage timings logged at completion (`localize timings(ms): canonicalize=... aliked=... dir_tiles=... retrieval=... matching=... pnp=... total=...`) reflect wall time rather than just kernel-launch. Median per-request total is ~700ms on the bring-up test map.

Database descriptors round-trip through OPQ + PQ (lossy uint8 codes -> decoded float32 -> reverse-transformed -> L2-normalized). Query descriptors are fresh-and-full-precision. LightGlue matches across the asymmetric pair.

Determinism: `set_random_seed(0)` and `manual_seed(0)` are called per request. `cudnn.deterministic` and `CUBLAS_WORKSPACE_CONFIG` are intentionally left off — their 10-30% latency cost outweighs the residual non-determinism, which sits below the discrete inlier-set threshold any cache-key consumer cares about. The seed contract exists so `localization_evaluations` cache rows keyed on `(reconstruction_id, frame_timestamp, retrieval_top_k, ransac_threshold, pipeline_version)` are reproducible against a given image.

### Calibration

A single global calibration JSON is bind-mounted via compose `configs:`:

- Source of truth: `config/calibration/global.json` (git).
- Container path: `/etc/placeframe/calibration/global.json` (mode 0444; mounted in `compose.cuda.yml` and `compose.rocm.yml`).
- Validator: `core.calibration.load_global_calibration` enforces `schema_version == 2` and `pipeline_version == localizer's LOCALIZER_SHA`. Either mismatch hard-fails the container. The literal sentinel `"placeholder"` (`core.calibration.PLACEHOLDER_PIPELINE_VERSION`) bypasses the version check with a loud stderr warning — for placeholder calibrations whose values are pipeline-independent.

The artifact carries: per-tolerance (`tight` / `loose`) `logistic_weights: Features`, `logistic_intercept`, plus optional isotonic remapping `(x_breakpoints, y_breakpoints)`. Confidence per query is `sigmoid(intercept + weights @ features.values())`, then optionally `numpy.interp(raw, x_breakpoints, y_breakpoints)`. `Features.compute` packs ten scalars (`log1p(num_inliers)`, `inlier_ratio`, `reproj_error_median / query_image_diagonal_px`, `inlier_coverage`, `log1p(num_matches)`, four log/passthrough map features, `map_viewpoint_diversity`).

The artifact also carries `sigma_meas_alpha`, `sigma_meas_beta`, `loose_min`, `tight_min`. `measurement_covariance = alpha * pnp_covariance + beta * I_6`. The server-side gate at `src/localize.py:232` raises `LocalizationError` if `confidence_loose < loose_min or confidence_tight < tight_min`. With the current placeholder artifact (`loose_min = tight_min = 0.0`) this gate is a no-op.

The current `global.json` is a placeholder: zeroed weights/intercepts, `alpha = 1.0`, `beta = 1e-4`, both mins 0.0, sample_count 0, `pipeline_version = "placeholder"`. Confidences resolve to 0.5 for every query and the gate never fires. The `"placeholder"` sentinel disarms the pipeline-version check so the placeholder file survives pipeline changes without a refit. Replace via `uv run fit-calibration` against a real capture corpus.

### Deployment

`compose.cuda.yml` (mirrored by `compose.rocm.yml`):

```
localizer-cuda:
  image: ghcr.io/.../localizer-cuda:${LOCALIZER_SHA:?err}
  expose: ["8000"]
  networks: { default: { aliases: ["localizer"] } }   # api hits http://localizer:8000
  gpus: all
  configs:
    - source: localizer-calibration-global
      target: /etc/placeframe/calibration/global.json
      mode: 0444
  environment:
    MINIO_ENDPOINT_URL, MINIO_ACCESS_KEY, MINIO_SECRET_KEY, RECONSTRUCTIONS_BUCKET
```

No healthcheck. No `restart` policy. No `depends_on`. The API service treats the localizer as a best-effort backend and returns 502 if the `localize_image` round-trip raises a non-422 `ApiException`.

The Dockerfile bakes `LOCALIZER_SHA` in the *last* `ENV` layer, so only that layer invalidates when the build-context hash changes. `PYTORCH_ALLOC_CONF=expandable_segments:True` is set in the image — PyTorch's default caching allocator fragments under varying per-request peaks (query images of different sizes, varying top-K, varying keypoint counts) and eventually OOMs despite ample free memory. Expandable segments use CUDA virtual memory to grow segments on demand.

## Rationale

**Models, calibration, and S3 client load at module import — no async startup hook.** Litestar's lifespan hooks would let the loader run async, but the loads are CPU/GPU-blocking and run exactly once, so async buys nothing. Module import is the simplest correct shape.

**Per-map artifacts are downloaded on first request, in a background thread (the request gets 503 map_loading, task #445), then re-warmed from a warm list after a restart.** A startup pre-warm that asks "which reconstruction IDs exist" would need a Postgres dependency and a startup ordering constraint with the API; that coupling was rejected. Instead (task #378) the map load remembers every freshly loaded map — id plus the request's metrics, which `load_map` needs — in `warm_maps.json` in the shared reconstructions dir, and a daemon thread at startup loads those maps again through the `MapCache`. The list answers "which maps were in use", which is the useful subset, and needs no database. A map never asked for again costs one background load; a map asked for while warming gets 503 map_loading, never loaded twice. A bundle map (task #297) is downloaded and extracted once for all processes into `bundles/` (task #445). The three localizer processes share `/tmp/reconstructions/`: a file whose sha256 is the manifest's is kept, not downloaded again, so only the first process to load a map pays the download (task #376 — before this, a session pinned to a cold process could spend ~52 s downloading and trip the API's 60 s timeout). The dir is a bind mount (`compose.local.yml`), so a container restart keeps the files and the warm list and warming pays only the ~8 s of reads per map, not the ~11 s download (15-28 s first requests observed on 11-30 became ~1 s). The cost: `/tmp/reconstructions/` accumulates indefinitely, now across restarts. Acceptable on the current scale (small number of maps per deployment); prune by hand, and it becomes a real leak in production.

**Database descriptors are OPQ + PQ compressed, query descriptors are not.** OPQ + PQ shrinks per-image descriptor storage by ~30x with a precision floor that LightGlue tolerates well in the asymmetric q->db direction. Compressing the query side too would save no storage (it's transient) and pay the encode + decode cost on the hot path.

**Padded `[NumImages, MaxTiles, RetrievalDim]` tile-descriptor tensor with `amax` retrieval.** Two design pressures: (a) database images have variable tile counts (a 4:3 image yields one tile, a panoramic capture might yield seven); (b) the retrieval similarity needs to be a single GPU op, not a per-image loop. Zero-padding plus `amax` over the query-tile and db-tile axes naturally drops the padded zeros (||q||*||0|| = 0 < any real cosine) and lets the similarity matrix be a single batched matmul. The max over both tile axes is the right reduction because retrieval cares about "any tile of the query looks like any tile of the database image."

**Custom `core.tensor_types.TT[*Shape]` plus `torch_ops.py` per-rank @overload wrappers.** Static typing the rank and dim brands (`NumImages`, `RetrievalDim`, `MaxTiles`, `NumQueryTiles`, `NumKeypoints`) catches "wrong axis to reduce" bugs at type-check time. Per-rank @overload sets are required because PEP 646's `TypeVarTuple` doesn't admit per-element bounds. The wrapper module grows opportunistically — a wrapper exists for an operation when erasing dim names at that boundary loses type information worth preserving.

**`sigma_meas = alpha * pnp_covariance + beta * I_6` rather than confidence-scaled covariance.** PnP's analytic inverse-Hessian covariance reports ~1e-6 variance (sub-mm) — wildly tighter than the actual SE(3) error spread, because it doesn't model mis-registered map points or wrong-but-confident inliers. An earlier `sigma_meas = pnp_cov / tight^2` formula was rejected by the Bayesian filter's innovation gate on nearly every measurement. The `alpha`, `beta` fit absorbs the empirical spread; confidence becomes a separate binary gate, not a covariance scaler.

**Pipeline version is the localizer image's `LOCALIZER_SHA` (build-context hash), baked at build time.** This is the cache-key contract for `localization_evaluations` rows produced by `scripts/fit_calibration.py`. Pipeline-tuning constants (`RANSAC_THRESHOLD_DEFAULT`, `RETRIEVAL_TOP_K_DEFAULT`, the seed value, the OPQ/PQ subvector counts) live as module-level Python constants — baked into the image — so changing them forces a code change inside the localizer's build context, a new `LOCALIZER_SHA`, and automatic invalidation of any calibration that was fit against the previous pipeline. Env-var tunables would silently bypass this. The hash is intentionally scoped to the localizer's build context rather than the repo's git HEAD: unrelated commits (Unity apps, prose, other services) do not invalidate calibration. The cost is that *every* localizer-affecting change requires a paired calibration refit + `global.json` commit before the container boots cleanly — except when the calibration uses the `"placeholder"` sentinel, which disarms the check explicitly for pipeline-independent values (zeroed weights, fixed sigmas).

**The localizer talks reconstructions; the API talks maps.** The `map_id -> reconstruction_id` indirection lives in the API, which also composes the final world-space pose by combining the localizer's `cam_from_reconstruction` transform with the map row's anchor `Transform`. The localizer never sees the world-space anchor; it operates purely in reconstruction-local coordinates. Decoupling means a reconstruction can back multiple maps (different anchors of the same scan) without re-uploading artifacts.

**Distorted cameras are made into pinhole images, not given to PnP as distorted cameras.** The features (ALIKED), the retrieval tiles (DIR) and LightGlue are trained on perspective images, and the map's images are pinhole views. A rectified pinhole image keeps the rest of the pipeline and its calibration unchanged. A field of view of 100 deg keeps most of a fisheye image's useful centre at a resolution near the lens centre; the image corners outside it are not used. Remap tables are cached because a device sends many frames with one camera.

**`async def localize_image` with synchronous body.** The async signature is required by Litestar's route handler protocol; the body is synchronous because every heavy step is. With one uvicorn worker, requests serialize on the event loop. Concurrent throughput would require either offloading to `_executor` (declared but unused) or running multiple workers — but the GPU is the bottleneck either way and they'd serialize on it. The current shape acknowledges this.

## Known gaps

- `src/main.py:186` — `if environ.get("CODEGEN"): raise` is a bare `raise` with no active exception. Reaches `RuntimeError: No active exception to re-raise` if CODEGEN=1 leaks into a running container. Should be `raise NotImplementedError(...)` or removed in favor of the existing `assert calibration is not None`.
- `src/schemas.py` — `LoadState` enum and `LoadStateResponse` are not used (vestigial from an earlier async-load design; the background load of task #445 answers 503 map_loading instead).
- `pyproject.toml` — `[tool.hatch.build.targets.wheel] packages = ["src/localize"]` and `[project.scripts] localize = "localize.main:main"` reference a non-existent `localize/` subdirectory. The wheel installs no Python modules; the runtime works only because `entrypoint.sh` cd's into `/app/docker/localizer` and uvicorn resolves `src.main:app` from the working directory.
- `/tmp/reconstructions/` grows unboundedly on disk. Every artifact downloaded from MinIO stays there; since task #378 the dir is a bind mount, so it survives container restarts and is pruned only by hand.
- `build_metrics._compute_inlier_coverage` (`src/build_metrics.py:26`) catches bare `Exception` from `ConvexHull`. Tighter `except QhullError` would avoid masking unrelated numerical bugs.
- The success response (`list[Localization]`) silently omits failed reconstruction IDs. A caller can detect that fewer entries came back than were requested but cannot recover the per-id error reason; that information is only surfaced in the 422 detail when *every* id fails.
- No healthcheck in `compose.cuda.yml` / `compose.rocm.yml`. A startup wedge (calibration mismatch, GPU OOM at model load, missing `LOCALIZER_SHA`) is observed only by the API getting connection refused, which it returns as a 502.
- `Dockerfile` ENV `LOCALIZER_SHA=${LOCALIZER_SHA}` writes the empty string when the build arg is unset. The resulting empty `pipeline_version` mismatches any real calibration's `pipeline_version` and the container fails startup with `CalibrationLoadError` — loud, but the underlying "build forgot to pass --build-arg" is the original mistake. Worth a Dockerfile-time `RUN test -n "$LOCALIZER_SHA"` guard.
- `Features` has no `is_indoor` field. The prior SPEC mentioned one; it never landed and no calibration row ever consumed it.
- Per-map calibrations have no loader. The prior SPEC sketched a lazy MinIO-fetch + in-memory cache keyed by map ID; no code path implements it. Only the global calibration is loaded.

## See also

- `docker/SPEC.md` — stack-level data flow, log query patterns, MinIO bucket layout, reconstructor lease lifecycle. The localizer is one consumer of `dev-reconstructions/`; this file does not restate the bucket schema.
- `packages/python/core/` — `calibration.py` (Features / CalibrationArtifact / apply_global_calibration), `h5.py`, `opq.py`, `image_preprocess.py`, `model_wrappers.py`, `localization_metrics.py` carry the shared domain types and the canonical hyperparameter defaults the localizer reads.
- `scripts/src/scripts/fit_calibration.py` — produces `config/calibration/global.json` from a labeled corpus. The localizer is strictly a consumer; refits land as commits to that file plus a paired image rebuild at the same `LOCALIZER_SHA`.
- `build/src/build_scripts/placeframe/context_sha.py` — defines `compute_service_shas`, which derives `LOCALIZER_SHA` (and one such SHA per service) from the localizer image's build context per the `.dockerignore` allowlist convention described in the repo `CLAUDE.md`.
- `docker/api/src/routers/localization.py` — the only caller. Performs the `map_id -> reconstruction_id` indirection and composes the world-space pose from the map row's anchor `Transform`.
