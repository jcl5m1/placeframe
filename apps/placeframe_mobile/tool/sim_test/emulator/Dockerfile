# Runtime for the Android emulator of the simulation tests (tool/sim_test): the emulator itself and the system image
# come from the Android SDK on the host (mounted read-only at /sdk); this image adds the libraries the emulator needs
# headless and PulseAudio, whose virtual devices carry the synthetic voice into the emulator's microphone and the
# app's speech out to a recording.
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      pulseaudio pulseaudio-utils libpulse0 libnss3 libnspr4 libxcomposite1 libxcursor1 libxdamage1 libxi6 libxtst6 \
      libxrandr2 libgl1 libegl1 libdrm2 libgbm1 libasound2t64 libbsd0 libxkbfile1 libxkbcommon0 libx11-xcb1 \
      libdbus-1-3 libfontconfig1 libxss1 libc++1 ca-certificates procps \
    && rm -rf /var/lib/apt/lists/*
