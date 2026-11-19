#!/bin/bash
# Emulator tests of the spoken directions: see run_all.py. Creates the Python venv (faster-whisper, Piper, jiwer)
# and the Piper voice on first use, on the 12 TB drive.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
VENV=${PF_SIM_VENV:-/mnt/hdd12t/shared/venvs/pf_sim_test}
VOICES=$(dirname "${PF_SIM_PIPER_VOICE:-/mnt/hdd12t/shared/piper_voices/en_US-lessac-medium.onnx}")
if [ ! -x "$VENV/bin/python" ]; then
  uv venv -q -p 3.12 "$VENV"
  VIRTUAL_ENV="$VENV" uv pip install -q faster-whisper piper-tts jiwer
fi
# Kokoro-82M (realistic voices, PF_SIM_USER_VOICE=kokoro:am_michael) and Pillow (demo_video.py): also in older venvs.
"$VENV/bin/python" -c "import kokoro_onnx, soundfile, PIL" 2>/dev/null || VIRTUAL_ENV="$VENV" uv pip install -q kokoro-onnx soundfile pillow
KOKORO=${PF_SIM_KOKORO_DIR:-/mnt/hdd12t/shared/kokoro}
mkdir -p "$KOKORO"
for f in kokoro-v1.0.onnx voices-v1.0.bin; do
  [ -f "$KOKORO/$f" ] || curl -sSL -o "$KOKORO/$f" "https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/$f"
done
[ -f "$VOICES/en_US-lessac-medium.onnx" ] || "$VENV/bin/python" -m piper.download_voices --data-dir "$VOICES" en_US-lessac-medium
export HF_HUB_CACHE=${HF_HUB_CACHE:-/mnt/hdd12t/shared/huggingface/hub}
export PYTHONUNBUFFERED=1
exec "$VENV/bin/python" "$HERE/run_all.py" "$@"
