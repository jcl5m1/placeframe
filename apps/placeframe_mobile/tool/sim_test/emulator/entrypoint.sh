#!/bin/bash
# Inside the pf-sim-emulator container (started by start.sh): the emulator, headless, with the "wav" audio driver:
#   /audio/out.wav   everything the phone plays (44.1 kHz, 16 bit, stereo; the header is finished only at exit,
#                    so readers take the samples after the 44-byte header)
#   /audio/in.wav    the phone's microphone (with -allow-host-audio): kept open from the first recording on and read
#                    on from where the last recording stopped, from the start again only at the file's end; the
#                    tests empty it and write the phrase once the phone has opened the microphone (run_all.py
#                    mic_empty)
set -eu
export HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/xdg
mkdir -p $HOME/.android $XDG_RUNTIME_DIR
cp /adbkey.pub $HOME/.android/adbkey.pub  # the host's adb key: the emulator authorizes it
rm -f /avd/*.avd/*.lock  # left by a container that was killed
[ -f /audio/in.wav ] || cp /silence.wav /audio/in.wav
export ANDROID_SDK_ROOT=/sdk ANDROID_HOME=/sdk ANDROID_AVD_HOME=/avd
export QEMU_AUDIO_DRV=wav QEMU_WAV_PATH=/audio/out.wav QEMU_WAV_IN_PATH=/audio/in.wav
exec /sdk/emulator/emulator -avd "${AVD:-pfsim}" -port "${PORT:-5580}" -no-window -no-boot-anim -no-snapshot \
  -gpu swiftshader_indirect -memory "${MEMORY:-1536}" -cores "${CORES:-4}" -allow-host-audio \
  -no-metrics ${EMU_ARGS:-}
