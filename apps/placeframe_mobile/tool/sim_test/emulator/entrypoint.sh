#!/bin/bash
# Inside the pf-sim-emulator container (started by start.sh): PulseAudio with two virtual devices, then the emulator.
#   speaker      null sink, the emulator's audio output; record it with: parec -d speaker.monitor
#   micfeed      null sink the tests play the synthetic voice into (paplay -d micfeed x.wav)
#   mic          its monitor as a source: the emulator's microphone (with -allow-host-audio)
set -eu
export HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/xdg PULSE_RUNTIME_PATH=/tmp/pulse
mkdir -p $HOME/.android $XDG_RUNTIME_DIR $PULSE_RUNTIME_PATH
cp /adbkey.pub $HOME/.android/adbkey.pub  # the host's adb key: the emulator authorizes it
rm -f /avd/*.avd/*.lock  # left by a container that was killed
pulseaudio --daemonize=yes --exit-idle-time=-1 --disallow-exit -n \
  -L "module-native-protocol-unix socket=/tmp/pulse/native auth-anonymous=1" \
  -L "module-null-sink sink_name=speaker rate=48000 sink_properties=device.description=speaker" \
  -L "module-null-sink sink_name=micfeed rate=48000 sink_properties=device.description=micfeed" \
  -L "module-remap-source source_name=mic master=micfeed.monitor source_properties=device.description=mic" \
  --log-target=file:/tmp/pulse/pulse.log
export PULSE_SERVER=unix:/tmp/pulse/native
for i in $(seq 50); do pactl info >/dev/null 2>&1 && break; sleep 0.1; done
pactl set-default-sink speaker
pactl set-default-source mic
export ANDROID_SDK_ROOT=/sdk ANDROID_HOME=/sdk ANDROID_AVD_HOME=/avd QEMU_AUDIO_DRV=pa
exec /sdk/emulator/emulator -avd "${AVD:-pfsim}" -port "${PORT:-5580}" -no-window -no-boot-anim -no-snapshot \
  -gpu swiftshader_indirect -memory "${MEMORY:-3072}" -cores "${CORES:-4}" -allow-host-audio -audio pa \
  -no-metrics ${EMU_ARGS:-}
