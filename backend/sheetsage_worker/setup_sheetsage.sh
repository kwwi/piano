#!/usr/bin/env bash
# Install SheetSage2 into backend/.sheetsage/venv (Python 3.10 or 3.11).
#
# The API keeps transformers<4.44 for mt3-infer. SheetSage2 needs 4.45.2
# (or a later transformers 5 build of the model card), so it cannot share
# the backend interpreter.
#
# Env overrides: SHEETSAGE_HOME, PYTHON311 (base interpreter).
# Weights download on first transcription (~230 MB adapter + MERT-v2 parent).
# License: CC BY-NC 4.0.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND="$(cd "$HERE/.." && pwd)"
SHEETSAGE_HOME="${SHEETSAGE_HOME:-$BACKEND/.sheetsage}"

pick_python() {
  if [[ -n "${PYTHON311:-}" ]]; then
    echo "$PYTHON311"
    return
  fi
  for cand in python3.11 python3.10 /opt/homebrew/bin/python3.11 /usr/local/bin/python3.11; do
    if command -v "$cand" >/dev/null 2>&1; then
      command -v "$cand"
      return
    fi
  done
  if command -v uv >/dev/null 2>&1; then
    local found
    found="$(uv python find 3.11 2>/dev/null || true)"
    if [[ -n "$found" && -x "$found" ]]; then
      echo "$found"
      return
    fi
  fi
  echo ""
}

PY="$(pick_python)"
if [[ -z "$PY" ]]; then
  echo "python3.11 or python3.10 not found. SheetSage2 does not support 3.12." >&2
  echo "Install Python 3.11, or set PYTHON311=/path/to/python3.11." >&2
  exit 1
fi
echo "[sheetsage] base interpreter: $PY ($("$PY" -V 2>&1))"

mkdir -p "$SHEETSAGE_HOME"
if [[ ! -x "$SHEETSAGE_HOME/venv/bin/python" ]]; then
  "$PY" -m venv "$SHEETSAGE_HOME/venv"
fi
# shellcheck disable=SC1091
source "$SHEETSAGE_HOME/venv/bin/activate"
python -m pip install --upgrade pip
# CPU wheels are enough for this VM; CUDA builds are selected by the local torch index
# only when the operator installs them separately.
python -m pip install torch==2.8.0 torchaudio==2.8.0 --index-url https://download.pytorch.org/whl/cpu
python -m pip install \
  transformers==4.45.2 \
  huggingface-hub==0.36.0 \
  safetensors==0.5.3 \
  numpy==1.24.3 \
  scipy==1.13.1 \
  mir_eval==0.8.2 \
  pretty_midi==0.2.10 \
  mido==1.3.3 \
  soundfile \
  librosa

echo "[sheetsage] ready: $SHEETSAGE_HOME/venv/bin/python"
echo "[sheetsage] first transcription downloads m-a-p/SheetSage2 (CC BY-NC 4.0)."
