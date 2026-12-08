import asyncio
import os
import sys
from asyncio import CancelledError, run, sleep
from pathlib import Path
from signal import SIGTERM, signal
from traceback import print_exc
from typing import Any, NoReturn, cast

from common.token_manager import TokenManager
from core.reconstruction_options import ReconstructionOptions as CoreReconstructionOptions
from placeframe_api_client import (
    ApiClient,
    ApiException,
    Configuration,
    DefaultApi,
)
from placeframe_api_client import ReconstructionMetrics as ClientReconstructionMetrics

from .progress_publisher import ReconstructionPublisher
from .run_reconstruction import load_models, run_reconstruction
from .settings import get_settings

POLL_INTERVAL_SECONDS = 5.0
HEARTBEAT_CHECK_SECONDS = 30.0
TOKEN_REFRESH_INTERVAL_SECONDS = 30.0
# After each job the worker replaces itself with a fresh process (models reload in seconds). A long-lived worker kept
# several GB from every reconstruction (8 GB after a 7,242-image build), so a later large build started short of
# memory, swapped for an hour and was killed. Set RECONSTRUCTOR_RECYCLE_AFTER_JOB=0 to keep one process.
RECYCLE_AFTER_JOB = os.environ.get("RECONSTRUCTOR_RECYCLE_AFTER_JOB", "1") == "1"
# RECONSTRUCTOR_LANE=small: a small-job worker; the API leases it only small captures, and the other workers leave
# small captures to it while it polls.
LANE_HEADERS = {"X-Placeframe-Lane": lane} if (lane := os.environ.get("RECONSTRUCTOR_LANE", "")) else None

settings = get_settings()


async def worker_loop() -> bool:
    print("Reconstructor Worker Started")

    auth = TokenManager(str(settings.auth_token_url), settings.auth_client_id, Path(settings.private_key_path))
    configuration = Configuration(host=str(settings.api_internal_url))

    async with ApiClient(configuration) as api_client:
        api = DefaultApi(api_client)
        loop = asyncio.get_running_loop()
        # Reconstructions can outlive an access token (multi-hour maps); keep the shared Authorization header
        # fresh in the background so progress, succeed and fail calls made mid-job are not rejected as expired.
        token_refresher = asyncio.create_task(_keep_token_fresh(auth, configuration, api_client))

        while True:
            try:
                token = await auth.get_token()
                configuration.access_token = token
                cast(dict[Any, Any], api_client.default_headers)["Authorization"] = f"Bearer {token}"

                try:
                    lease = await api.request_lease(_headers=LANE_HEADERS)
                except ApiException as e:
                    status = cast(int | None, e.status)
                    if status == 404:
                        await sleep(POLL_INTERVAL_SECONDS)
                        continue
                    else:
                        print(f"[Critical Worker Error] Could not reach API: {e}")
                        await sleep(POLL_INTERVAL_SECONDS)
                        continue

                reconstruction_id = lease.reconstruction_id
                capture_id = lease.capture_session_id
                options = CoreReconstructionOptions.model_validate(lease.options.model_dump())
                print(f"[{reconstruction_id}] Acquired lease")

                publisher = ReconstructionPublisher(api, loop, reconstruction_id)
                heartbeat = asyncio.create_task(_heartbeat(publisher))

                try:
                    # run_reconstruction is sync and CPU/GPU-bound; push it to a thread so the
                    # event loop stays live for progress writes the publisher dispatches back.
                    metrics = await loop.run_in_executor(
                        None,
                        run_reconstruction,
                        reconstruction_id,
                        capture_id,
                        options,
                        publisher,
                    )
                    print(f"[{reconstruction_id}] Reconstruction succeeded")

                    await api.succeed_lease(
                        reconstruction_id,
                        ClientReconstructionMetrics.model_validate(metrics.model_dump()),
                    )

                except Exception as e:
                    print(f"[{reconstruction_id}] Reconstruction failed: {e}")
                    print_exc()

                    await api.fail_lease(reconstruction_id, str(e))
                finally:
                    heartbeat.cancel()

                if RECYCLE_AFTER_JOB:
                    token_refresher.cancel()
                    return True

            except CancelledError:
                print("Worker loop cancelled. Shutting down...")
                token_refresher.cancel()
                break
            except Exception as e:
                print(f"[Critical Worker Error] {e}")
                await sleep(POLL_INTERVAL_SECONDS)
    return False


async def _keep_token_fresh(auth: TokenManager, configuration: Configuration, api_client: ApiClient) -> None:
    while True:
        try:
            token = await auth.get_token()
            configuration.access_token = token
            cast(dict[Any, Any], api_client.default_headers)["Authorization"] = f"Bearer {token}"
        except Exception as e:
            print(f"[Auth] Background token refresh failed: {e}")
        await sleep(TOKEN_REFRESH_INTERVAL_SECONDS)


async def _heartbeat(publisher: ReconstructionPublisher) -> None:
    while True:
        await sleep(HEARTBEAT_CHECK_SECONDS)
        publisher.heartbeat()


def handle_sigterm(signum: int, frame: Any) -> NoReturn:
    raise CancelledError()


def main() -> None:
    load_models()

    # Register the signal handler for graceful Docker shutdowns
    signal(SIGTERM, handle_sigterm)

    try:
        # This is the single place where the event loop is started
        recycle = run(worker_loop())
    except (KeyboardInterrupt, CancelledError):
        # Silence the stack trace on exit
        recycle = False

    if recycle:
        print("Job finished; restarting the worker process to release its memory.", flush=True)
        os.execv(sys.executable, [sys.executable, *sys.argv])

    print("Worker stopped.")
