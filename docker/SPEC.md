# docker/

## What this is

Placeframe's server-side stack: a set of cooperating microservices that ingest capture sessions from phone clients, reconstruct sparse 3D maps, and serve real-time 6-DOF localization queries. Everything in this directory builds into a container that runs under `compose.yml`. The Unity apps in `apps/` consume this stack; this directory is the stack itself.

## Shape

### Services

| Service | Path | Technology | Role |
|---|---|---|---|
| `api` | `api/` | Litestar (ASGI) | Main REST API: users, places, captures, maps. |
| `localizer` | `localizer/` | Litestar (ASGI) | Image-to-map localization (LightGlue feature matching + RANSAC). |
| `reconstructor` | `reconstructor/` | Python + pycolmap | Builds sparse 3D maps from capture sessions. GPU-resident. Pulls work from the API via the lease endpoints. |
| `database-manager` | `database-manager/` | Python | Runs SQL migrations at startup, then exits. |
| `auth-initializer` | `auth-initializer/` | Python | Configures the Keycloak realm at startup, then exits. |
| `gateway` | `gateway/` | ngrok | Public HTTPS tunnel for clients outside the host. |
| `keycloak` | `keycloak/` | Keycloak 26 | OIDC / OAuth2 identity provider. |

**Observability**: `loki/` (log storage, monolithic mode), `alloy/` (Docker-socket log collector — auto-discovers new containers), `grafana/` (query UI). Loki writes to a `loki` bucket in the shared MinIO. Alloy mounts `/var/run/docker.sock` to discover containers; new services are picked up automatically with no per-service config.

**Backing services**: PostgreSQL 16, MinIO (S3-compatible object storage), CloudBeaver (web DB UI).

**Co-located, not part of Placeframe**: `state-sync` is a legacy Outernet `.NET` service (`legacy/Outernet.Server/`) that runs in the same compose stack but is unrelated to Placeframe's reconstruction or localization flow. It is mentioned here only to disambiguate compose output; do not reach for it when reasoning about Placeframe behavior.

**GPU**: `compose.yml` defines the stack; `compose.cuda.yml` and `compose.rocm.yml` add GPU overrides for `reconstructor` and `localizer`. The `up` script auto-detects the accelerator.

### Data flow

```
phone --[tar]--> api --[row+blob]--> MinIO
                  ^                    ^
                  |                    |
                  |         reconstructor pulls --[lease]--> [pipeline] --[h5/pq/sfm]--> MinIO
                  |                                                                        ^
phone --[query img]--> localizer --[lookup]------------------------------------------------'
```

1. **Capture**: a Unity phone client (`apps/AndroidMobile/`) records images + sensor data and POSTs a `.tar` to the API. The API stores the tar in `dev-captures/<capture_session_id>.tar` and inserts a row at `queued`.
2. **Reconstruction**: the `reconstructor` worker polls `POST /internal/leases/request` to claim queued work (no separate orchestrator service — it's a worker-pull architecture). On a successful claim, it downloads the tar, runs feature extraction → matching → OPQ/PQ training → geometric verification → SfM, uploads outputs to `dev-reconstructions/<reconstruction_id>/`, then `PUT`s `/internal/leases/<id>/succeed` (or `/fail`). Progress updates between phases go through `/internal/leases/<id>/progress`.
3. **Localization**: a Unity client posts a query image to `localizer`, which matches it against the stored map and estimates a 6-DOF pose via RANSAC / PnP.
4. **Georeferencing**: the Map Registration Tool (Unity standalone) can visually align point clouds against Cesium tilesets (OSM / Google Photorealistic Tiles) to anchor a map in real-world coordinates.

### Authentication

Every API endpoint requires an OAuth2 Bearer token from Keycloak. Dev credentials are `user` / `password` (configured in `keycloak/realm-export/placeframe.json`). The `reconstructor` worker uses the OAuth2 client-credentials flow for service-to-service calls against the lease endpoints. A token may carry the claim `placeframe_tenant`: the API then acts in that tenant (sets `app.tenant_id`) if the token's user is a member of it in `auth.memberships`, and refuses the request (403) otherwise. A deployment uses this to let a service-account client (client-credentials flow) work in a person's tenant.

The `gateway` is the only public ingress. It also fronts `/loki/` for the Unity log relay (clients push directly to Loki via the gateway with their existing Keycloak token).

### Device pairing and device tokens

Embedded devices (for example an ESP32-P4 board) have no browser. They sign in through the user's phone app, with a QR code, and then use tokens that the API signs itself (`api/src/device_auth.py`, `api/src/routers/devices.py`, tables `devices` and `device_pairings` in `database/51_devices.sql`):

1. The app (a user token) calls `POST /devices/pairings` (optional `map_ids`, the device's default maps). The API makes an 8-character Crockford base-32 code (`secrets`), keeps the first 2 characters (`code_selector`, to find the pairing) and the SHA-384 of the code (#587; SHA-256 before), and answers the code and `qr_text` (`HTTPS://<PUBLIC HOST>/PAIR/<code>`, upper case for the QR alphanumeric mode). The code expires after 5 minutes. A new pairing cancels the user's older open one. At most 10 a user an hour. `GET /devices/pairings/{id}` gives `waiting`, `paired`, `expired` or `cancelled` and the device; `DELETE` cancels.
2. The device reads the QR code and calls `POST /devices/pair` (no token) with the code and its name, model, hardware id and firmware. The API finds the open pairing by the selector, compares the SHA-384 of the code (SHA-256 for a code stored before #587) with `hmac.compare_digest`, and makes the device row in one transaction (`auth.device_pairing_redeem`). A wrong, expired or used code gives `410` `pairing_code_invalid` (one answer for all). A wrong code for an open pairing counts as a failed try; 5 end the pairing. 10 tries a minute for each client address (`Cf-Connecting-IP`, else the first `X-Forwarded-For` address) and 120 a minute in total give `429` with `Retry-After`. At most 10 active devices for each user (`409` `device_limit`). The answer has the device id and the device secret (32 random bytes, base64url; only its SHA-384 is stored; rows from before #587 keep their SHA-256, still accepted) and a first access token. There is no approval step: the scan is the user's consent, and the app's Undo is `DELETE /devices/{id}`.
3. The device gets access tokens at `POST /devices/token` (no token; OAuth 2.0 client credentials form, `client_id` = device id, `client_secret` = device secret). A wrong secret, a removed device, a device unused for 180 days (it is then removed) or an owner that is disabled in Keycloak gives `401` `{"error": "invalid_client"}`. 10 a minute for each device.

A device token is a JWT, HS512 (#587, the CNSA 2.0 hashes; HS256 tokens from before are still accepted), 15 minutes: `iss` `<PUBLIC_URL>/devices`, `aud` `AUTH_AUDIENCE`, `sub` the owner's Keycloak id, `azp` `placeframe-device`, `device_id`, `scope` `localize`, `placeframe_tenant` the owner's tenant. So `get_session` and row-level security work as for the owner. The keys are `kid:secret` pairs in `DEVICE_TOKEN_SECRET` or in the file `DEVICE_TOKEN_SECRET_FILE`; the first key signs and all keys verify (key rotation: add the new key first, remove the old one 15 minutes later). Without a key, pairing answers `503` `devices_off`.

`AuthMiddleware` sends a token with the device issuer to `authenticate_device`. On every request it reads the device row (`auth.device_state`): a removed device gets `403` `device_revoked` at once. Then the route must be in `ALLOWED_ROUTES` (localization, maps, map groups, camera profiles, `/devices/self`), else `403` `device_scope`. Then the per-device limits: a token bucket of 2 a second with a burst of 4, one `/localize` or `/localize/track` request at a time (`429` `busy`; the middleware frees the slot when the answer is sent), and 50,000 requests a UTC day. `last_seen_at` and `last_ip` are written at most once a minute. A device token may omit `map_ids` in `/localize` and `/localize/track`: the device's maps are used. The query recorder writes `device_id`. A camera profile that a device posts becomes the device's `camera_profile_id`.

The rate limits and the busy slots are in the memory of the API process: the API runs as one process, and a restart clears them. The requests without a user (redeem, token, the device check) use the auth role and the `SECURITY DEFINER` functions `auth.device_*`, which read and change `devices` and `device_pairings` across tenants. They do nothing for another role (`auth.is_auth_role()`), because pg-schema-diff does not apply function privileges. The owner check in Keycloak uses the service account `placeframe-api-users` (realm-management `view-users`, set up by placeframe-insta360 `ops/keycloak_web_login.py`; its secret file is `KEYCLOAK_USERS_CLIENT_FILE`), with a cache of 10 minutes. Without that file the check is off. Secrets and codes are not written to the API log; a phone that opens the QR URL puts the code in the access log of the gateway, where it is good for at most 5 minutes.

### Account age category

The Terms of service allow only adults. Google and Apple sign-in give no age, but the phone platforms can: Google Play Age Signals (Android) and Apple Declared Age Range (iOS 26 and later). The app reads the platform signal after sign-in and reports one category to `PUT /account/age-signal` (`{"category": "adult" | "minor" | "unknown", "source": "google_play_age_signals" | "apple_declared_age_range"}`); `GET /account/age-signal` gives the stored row or `unknown`. Table `auth.user_age_signals` (`database/14_user_age_signals.sql`) keeps one row for each user: the category, the source and the time. It never keeps a birth date or an age band. A report of `unknown` does not change a stored `adult` or `minor` (the person did not share this time); a platform `adult` or `minor` replaces the stored value (a person who becomes 18 changes to `adult`). Source `admin` is set only in the database, by an operator; the API does not accept it from a client, and no platform report changes an `admin` row. The API writes the row with the auth role (the `auth` schema), for the token's `sub`. A device token gets `403` `device_scope` (the route is not in `ALLOWED_ROUTES`); the worker client gets `403` `user_only`.

A user with the category `minor` gets `403` with code `account_minor` from `POST /capture_sessions`, `POST /capture_sessions/bulk`, `POST /localize/` and `POST /localize/track` (a Litestar guard, `api/src/age_gate.py`). A device token acts as its owner, so a minor's devices are refused too. The guard keeps each user's category in memory for 60 seconds, so a new `minor` takes effect within a minute; the worker client (`azp` `placeframe-worker`) is not checked. Accounts with `unknown` are allowed (owner decision): most phones do not share an age.

### Camera profiles and error codes

A client can register its camera one time (`POST /camera-profiles`, table `camera_profiles` in `database/50_camera_profiles.sql`) and then send `camera_profile_id` in `/localize` and `/localize/track` in place of `camera_config`. A request must have one of the two, not both (else `400`). A profile has a lens model with its ordered `distortion` list (`PINHOLE` `[]`, `OPENCV` `[k1, k2, p1, p2]` or `[k1, k2, p1, p2, k3]`, `OPENCV_FISHEYE` `[k1, k2, k3, k4]`, `DOUBLE_SPHERE` `[xi, alpha]`, `UNIFIED` `[xi, k1, k2, p1, p2]`; the projection functions are in placeframe-insta360 `docs/client_api.md` 3.4 and `localizer/src/rectify.py`), the intrinsics for one image size, the orientation and `rectified_hfov_deg` (60 to 130, default 100; not used for `PINHOLE`). Only these upper-case names are accepted: another name gives `400` with code `camera_model`; a wrong count or a value out of range gives `400` with code `camera_params`. A profile does not change. The same values again from the same tenant give the existing profile (`200`): the row key is `(tenant_id, params_hash)`, and `params_hash` is the sha256 of the geometry (`core.camera_config.camera_params_hash`; the name is not part of it). A tenant has at most 50 profiles. Row-level security limits a profile to its tenant. The API sends the profile camera to the localizer as its `camera_config` with the lens model fields; the localizer makes the pinhole image (`localizer/SPEC.md`, "Camera models"). `camera_profile_id` and the optional `captured_at` (RFC 3339) go into the query recorder records (`LOCALIZATION_RECORD_DIR`).

Error answers have `detail` (text for a person) and `extra.code` (a stable code for programs; `common.litestar.log_http_exception`): `bad_request`, `token_invalid`, `map_not_found`, `camera_profile_not_found`, `camera_profile_limit`, `camera_model`, `camera_params`, `pairing_code_invalid`, `consent_age`, `device_limit`, `device_scope`, `device_revoked`, `rate_limited`, `busy`, `devices_off`, `auth_unavailable`, `image_too_large`, `image_format`, `not_localized`, `localizer_unavailable`, `map_loading`, `map_files_missing`, `account_minor`, `user_only`. A 5xx answer has only the code; its detail is in the log. The exception is `503` `map_loading` (the localizer loads the map in the background): its detail says when to try again (`The map is loading; try again in 5 s`), beside the code and the `Retry-After` header. The localize endpoints send the localizer's `400`, `413`, `415` and `422` to the client with the same status (the tracked path sent `502` before). The localizer's `404` `map_files_missing` (the map's files are missing in MinIO, task #532) reaches the client as `404` `map_files_missing` with the detail `The map's files are missing on the server`, not as `502`. An image from a device token (claim `azp` `placeframe-device`) above 512 KB gets `413`.

### Consent records

The phone app and the upload page record each consent confirmation of a user for the audit (`api/src/routers/consents.py`, table `consent_records` in `database/52_consent_records.sql`). `POST /consents` (a user token; a device token gets `403` `device_scope`) adds one record: `id` (a UUID that the client makes), `kind`, `terms_version`, `text_version`, `accepted_at` (the client's time, RFC 3339 with an offset), `local_day` (the client's calendar day), `app_version`, `source` (`app` or `web`), and for some kinds `age_confirmed`, `contribute` and `wifi_only`. The kinds are `terms` (Terms and Privacy accepted with age 18 or older; `age_confirmed` must be true, else `400` `consent_age`), `navigation_safety` and `upload` (the daily confirmations), `navigation_safety_always` and `upload_always` (the user chose Always accept), `navigation_safety_always_off` and `upload_always_off` (Always accept turned off in Settings), `cloud_voice_notice`, `insta360_sdk` (the agreement to the Insta360 camera SDK before the app starts it the first time) and `insta360_sdk_off` (that agreement withdrawn in Settings). The API keeps the user and the server time (`recorded_at`) with each record. A record with an `id` that the user sent before is not added again: the answer is `200` with the first copy (else `201`), so a client may send a record again after a lost answer. `GET /consents` (optional `kind`, `limit` up to 500, default 100) lists the user's own records, newest `accepted_at` first. There is no endpoint that changes or removes a record; a user's records go with the user (`ON DELETE CASCADE`). Row-level security limits the records to the tenant.

The client decides when to ask: the phone app keeps the state on the phone, so a day's confirmation is not asked two times, also offline, and sends the records that wait when it can (`apps/placeframe_mobile/lib/consent.dart`). The server does not refuse an upload or a localization without a record.

### Query recorder

With `LOCALIZATION_RECORD_DIR` set, the API writes each `/localize` and `/localize/track` request (not the ones with the `x-placeframe-replay` header) into a folder per UTC day, `<LOCALIZATION_RECORD_DIR>/<YYYY-MM-DD>/`: the image as `<HHMMSS_ffffff>.jpg` and one JSON line in `requests.jsonl` (parameters, answer, latency, device, landmarks). A failed write is logged and does not change the answer. The day folder and its files get the owner and group of the `LOCALIZATION_RECORD_DIR` folder (`chown` when they differ). The API container runs as root, and a host bind mount keeps root as the owner; with the owner of the mounted folder, a host program that runs as that user (the archive and retention step of placeframe-insta360 `ops/backup.py`) can move and remove old days. When the API process is not root and the owners differ, the `chown` fails and the record stays in place, owned by the API user.

## Rationale

- **Reconstructor and localizer split off the API rather than living inside it** because they hold GPU memory, run long jobs (reconstruction is minutes; the API request-loop is seconds), and ship with different dependency stacks (pycolmap, PyTorch with conditional `cpu` / `cuda` / `rocm` extras). Crashing them must not crash request handling.
- **Worker-pull (lease endpoints) instead of a push orchestrator**: reconstruction jobs are long, restart-survivable, and need at-most-once execution. The `reconstructor` claims work via `POST /internal/leases/request` and reports back via `/progress`/`/succeed`/`/fail`, with the API enforcing lease-state transitions and a 30-min reaper for dropped leases. This collapses what used to be a separate orchestrator service into a Postgres queue + worker poll, and gives crash recovery for free.
- **Keycloak instead of bespoke auth**: OIDC unlocks both human flows (browser login) and machine flows (client credentials for the reconstructor's lease calls) without writing token-issuance code. The cost is one extra container.
- **MinIO instead of a filesystem volume** for blobs: the same S3 API ports to a managed object store later, and Loki, captures, and reconstructions can all share one storage backend in dev without a migration when the stack moves out of compose.
- **Allowlist `.dockerignore`** (`*` then `!` entries) is the single source of truth for what affects image builds and the `CONTEXT_SHA` tag. BuildKit does not expose which context files a build actually used ([moby/buildkit#1181](https://github.com/moby/buildkit/issues/1181), open since 2019), so the allowlist is how we keep image identity deterministic. Adding a `COPY` for a path missing from the allowlist fails loudly; extra entries cause only spurious rebuilds.

## Operational debugging

Quick paths for investigating "what did the system actually do?" — log queries, blob inspection, DB inspection.

### Postgres

The application user is `placeframe_owner` (RLS policies are scoped to it). Not `postgres`:

```bash
docker exec placeframe-postgres-1 psql -U placeframe_owner -d placeframe -c "<query>"
```

A bare `psql -U postgres` lands in a default schema with no app tables visible.

### MinIO

Configure the `mc` alias inside the MinIO container using the credentials from `.env` (`MINIO_ACCESS_KEY` / `MINIO_SECRET_KEY` — `admin` / `password` in dev):

```bash
docker exec placeframe-minio-1 mc alias set local http://localhost:9000 admin password
docker exec placeframe-minio-1 mc ls --recursive local/dev-captures/
docker exec placeframe-minio-1 mc ls --recursive local/dev-reconstructions/
```

Bucket layout:

| Bucket | Key pattern | Notes |
|---|---|---|
| `dev-captures` | `<capture_session_id>.tar` | Single tarball per capture, not an unpacked tree. |
| `dev-reconstructions` | `<reconstruction_id>/{features.h5, global_descriptors.h5, opq_matrix.tf, pq_quantizer.pq, pairs.txt, sfm_model/*}` | One directory per reconstruction. `sfm_model/` is the final SfM output (frames.txt, points3D.npz, images.txt, etc.). **Presence of `sfm_model/` means SfM completed, regardless of what the DB says about status** — the final `/succeed` PUT can fail (see auth.py JWKS retry path) and orphan a reconstruction at `uploading`. |
| `loki` | (Loki internal) | Don't touch. |

### Loki

Loki holds logs from every service plus the phone-side capture-tool relay. Available `service_name` values:

```
alloy api capture-tool cloudbeaver gateway grafana keycloak loki
minio minio-logger ngrok postgres reconstructor-cuda zed-capture
```

(`state-sync` also appears in the label set — see the co-location note above; it's not part of Placeframe.)

Query template (LogQL via the HTTP API; run from the loki container so you don't have to plumb auth):

```bash
docker exec placeframe-loki-1 wget -qO- \
  'http://localhost:3100/loki/api/v1/query_range?query=%7Bservice_name%3D%22<svc>%22%7D&limit=200&direction=backward'
```

Useful filters appended to the query:

- `|= "<literal>"` — line filter, exact substring.
- `|~ "(?i)error|fail"` — regex filter, case-insensitive.

Scope to an incident with `&start=<unix-nanos>&end=<unix-nanos>`. Date-to-nanos: `date -d '13:11:00 UTC' +%s%N`.

List current label values: `wget -qO- 'http://localhost:3100/loki/api/v1/label/service_name/values'`.

### Where each service logs

- **api** → Loki `service_name="api"`. Every HTTP request, including `/internal/leases/<id>/{progress,succeed,fail}` from the reconstructor.
- **reconstructor-cuda** → Loki `service_name="reconstructor-cuda"` and `docker logs`. Per-image progress, MinIO put markers, lease lifecycle (`Acquired lease`, `Reconstruction succeeded`, `Reconstruction failed: …`). To observe end-to-end lease activity from the API side, query the **api** logs for `/internal/leases/` traffic — lease-request 404s mean "no work available", lease-progress 200s mean an active job is reporting in.
- **capture-tool** (phone) → Loki `service_name="capture-tool"`, pushed directly from the Unity app via the gateway. See `apps/AndroidMobile/CLAUDE.md` for relay details.

### Reconstructor lease lifecycle

The reconstructor is a worker that pulls work via the API:

1. `POST /internal/leases/request` — claim the next queued reconstruction (404 = no work).
2. Download `dev-captures/<capture_session_id>.tar` from MinIO.
3. Run pipeline (extract features → match → train OPQ/PQ → verify geometry → SfM).
4. Upload outputs to `dev-reconstructions/<reconstruction_id>/`.
5. `PUT /internal/leases/<reconstruction_id>/succeed` (or `/fail` on error).

Status updates between phases go through `PUT /internal/leases/<id>/progress`. If the final `/succeed` PUT fails, MinIO has the outputs but the DB still shows the in-progress status.
