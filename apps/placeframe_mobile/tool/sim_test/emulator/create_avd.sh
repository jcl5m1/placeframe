#!/bin/bash
# Creates the AVD "pfsim" (phone of 720x1600 px, Android 14 with Google Play services: Google text to speech and the
# Google speech recognizer) in $PF_SIM_AVD_HOME (default ~/pf_data/sim_test/avd, on the SSD; the system image stays
# in the SDK). Paths inside are those the container sees (/sdk, /avd).
set -eu
AVD_HOME=${PF_SIM_AVD_HOME:-$HOME/pf_data/sim_test/avd}
IMAGE=${PF_SIM_IMAGE:-system-images/android-34/google_apis_playstore/x86_64}
SDK=$(readlink -f "${ANDROID_SDK_ROOT:-$HOME/sdk/android}")
[ -d "$SDK/$IMAGE" ] || { echo "missing $SDK/$IMAGE: sdkmanager '${IMAGE//\//;}'"; exit 1; }
mkdir -p "$AVD_HOME/pfsim.avd"
cat > "$AVD_HOME/pfsim.ini" <<INI
avd.ini.encoding=UTF-8
path=/avd/pfsim.avd
path.rel=avd/pfsim.avd
target=android-34
INI
TAG=$(basename "$(dirname "$IMAGE")")
cat > "$AVD_HOME/pfsim.avd/config.ini" <<INI
AvdId=pfsim
avd.ini.displayname=pfsim
abi.type=x86_64
hw.cpu.arch=x86_64
image.sysdir.1=$IMAGE/
tag.id=$TAG
PlayStore.enabled=$([ "$TAG" = google_apis_playstore ] && echo true || echo false)
hw.lcd.width=720
hw.lcd.height=1600
hw.lcd.density=320
hw.ramSize=1536
hw.audioInput=yes
hw.audioOutput=yes
hw.keyboard=yes
hw.camera.back=none
hw.camera.front=none
hw.gps=yes
hw.sensors.orientation=yes
disk.dataPartition.size=6G
fastboot.forceColdBoot=yes
INI
echo "AVD pfsim ($IMAGE) in $AVD_HOME"
