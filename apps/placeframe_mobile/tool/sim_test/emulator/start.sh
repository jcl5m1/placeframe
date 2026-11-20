#!/bin/bash
# Starts the Android emulator for the simulation tests in a detached Docker container (it outlives the shell that
# started it), headless, with KVM, and waits until Android has booted. The host's adb sees it as emulator-$PORT.
#   tool/sim_test/emulator/start.sh            (stop: docker rm -f pf-sim-emulator)
# Needs: docker group, /dev/kvm (the container gets the kvm group), the Android SDK with "emulator" and the system
# image (create_avd.sh), the image pf-sim-emulator:local (built here from the Dockerfile when missing).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
SDK=$(readlink -f "${ANDROID_SDK_ROOT:-$HOME/sdk/android}")
AVD_HOME=${PF_SIM_AVD_HOME:-$HOME/pf_data/sim_test/avd}
AUDIO=${PF_SIM_AUDIO:-$HOME/pf_data/sim_test/audio}  # out.wav: what the phone plays; in.wav: its microphone
mkdir -p "$AUDIO"
PORT=${PF_SIM_PORT:-5580}
NAME=${PF_SIM_CONTAINER:-pf-sim-emulator}
ADB="$SDK/platform-tools/adb"
# The emulator authorizes the host adb key (Google Play images accept only authorized adb clients).
[ -f "$HOME/.android/adbkey.pub" ] || "$ADB" keygen "$HOME/.android/adbkey" >/dev/null
docker image inspect pf-sim-emulator:local >/dev/null 2>&1 || docker build -t pf-sim-emulator:local "$HERE"
[ -f "$AVD_HOME/pfsim.ini" ] || "$HERE/create_avd.sh"
if ! docker ps --format '{{.Names}}' | grep -qx "$NAME"; then
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # Memory: the guest has 2.5 GB (the emulator's minimum for this image) and qemu ~1.3 GB; 5g leaves ~1 GB of file
  # cache for system.img (with 4g it was re-read from the HDD several times per run). No swap for the container
  # (--memory-swap = --memory): its pages went to the host swap file on the SSD. /tmp (netsim, crash db) is a
  # small tmpfs instead of the container layer. Under bin/heavy (run_all.py starts itself there) the container
  # carries the job's label: heavy counts it and stops it with the job.
  MEM=${PF_SIM_DOCKER_MEMORY:-5g}
  docker run -d --name "$NAME" --memory "$MEM" --memory-swap "$MEM" ${HEAVY_UNIT:+--label heavy.unit=$HEAVY_UNIT} \
    --tmpfs /tmp:size=128m --network host --device /dev/kvm --group-add "$(getent group kvm | cut -d: -f3)" \
    --user "$(id -u):$(id -g)" -e PORT="$PORT" -e EMU_ARGS="${PF_SIM_EMU_ARGS:-}" \
    -v "$SDK:/sdk:ro" -v "$AVD_HOME:/avd" -v "$AUDIO:/audio" -v "$HERE/silence.wav:/silence.wav:ro" -v "$HERE/entrypoint.sh:/entrypoint.sh:ro" -v "$HOME/.android/adbkey.pub:/adbkey.pub:ro" \
    pf-sim-emulator:local /entrypoint.sh >/dev/null
fi
SERIAL=emulator-$PORT
"$ADB" start-server >/dev/null 2>&1 || true
for i in $(seq 240); do
  if [ "$("$ADB" -s "$SERIAL" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
    echo "$SERIAL booted"; exit 0
  fi
  docker ps --format '{{.Names}}' | grep -qx "$NAME" || { docker logs --tail 30 "$NAME"; echo "emulator container exited"; exit 1; }
  sleep 2
done
echo "emulator did not boot in 8 minutes"; docker logs --tail 30 "$NAME"; exit 1
