"""Lead-sheet transcription via SheetSage2 (m-a-p/SheetSage2).

SheetSage2 turns a full song into melody, chords, key and an ABC lead sheet,
and also writes ``transcription.mid``. It runs in a separate Python 3.11 venv
(``sheetsage_worker/setup_sheetsage.sh``) because its ``transformers`` pin
conflicts with mt3-infer.

Weights are CC BY-NC 4.0. The model is not gated, but the first run downloads
the adapter and its MERT-v2 parent from Hugging Face.
"""
from __future__ import annotations

import os
import subprocess
from pathlib import Path

from ..config import (
    HF_TOKEN,
    SHEETSAGE_DEVICE,
    SHEETSAGE_MODEL,
    SHEETSAGE_PYTHON,
    SHEETSAGE_TIMEOUT,
)
from ..logging_zh import get_logger

log = get_logger("piano.sheetsage")

_BACKEND_ROOT = Path(__file__).resolve().parents[2]
WORKER_SCRIPT = _BACKEND_ROOT / "sheetsage_worker" / "run_transcribe.py"


class SheetSageNotProvisioned(RuntimeError):
    pass


def sheetsage_python() -> Path:
    return Path(SHEETSAGE_PYTHON).expanduser()


def sheetsage_available() -> bool:
    py = sheetsage_python()
    return py.is_file() and os.access(py, os.X_OK) and WORKER_SCRIPT.is_file()


def run_sheetsage(audio_path: Path, out_midi: Path) -> Path:
    """Transcribe ``audio_path`` with SheetSage2 and write ``out_midi``."""
    audio_path = Path(audio_path)
    out_midi = Path(out_midi)
    out_midi.parent.mkdir(parents=True, exist_ok=True)
    if not audio_path.is_file():
        raise SheetSageNotProvisioned(f"audio not found: {audio_path}")
    if not sheetsage_available():
        raise SheetSageNotProvisioned(
            "SheetSage2 未安装。运行 backend/sheetsage_worker/setup_sheetsage.sh，"
            "或设置 SHEETSAGE_PYTHON 指向该 venv 的 python。"
        )

    work = out_midi.parent / "sheetsage"
    work.mkdir(parents=True, exist_ok=True)
    cmd = [
        str(sheetsage_python()),
        str(WORKER_SCRIPT),
        str(audio_path),
        str(out_midi),
        "--work-dir",
        str(work),
        "--model",
        SHEETSAGE_MODEL or "m-a-p/SheetSage2",
        "--device",
        SHEETSAGE_DEVICE or "auto",
    ]
    env = dict(os.environ)
    if HF_TOKEN:
        env.setdefault("HF_TOKEN", HF_TOKEN)
        env.setdefault("HUGGING_FACE_HUB_TOKEN", HF_TOKEN)

    log.info(
        "SheetSage2 推理：%s → %s（device=%s）…",
        audio_path.name,
        out_midi.name,
        SHEETSAGE_DEVICE or "auto",
    )
    try:
        proc = subprocess.run(
            cmd,
            check=False,
            capture_output=True,
            text=True,
            timeout=SHEETSAGE_TIMEOUT,
            env=env,
        )
    except subprocess.TimeoutExpired as exc:
        raise SheetSageNotProvisioned(
            f"SheetSage2 超时（{SHEETSAGE_TIMEOUT:.0f}s）"
        ) from exc
    except OSError as exc:
        raise SheetSageNotProvisioned(f"SheetSage2 无法启动：{exc}") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
        tail = detail[-1] if detail else f"exit {proc.returncode}"
        raise SheetSageNotProvisioned(f"SheetSage2 失败：{tail}")

    if not out_midi.is_file() or out_midi.stat().st_size == 0:
        raise SheetSageNotProvisioned("SheetSage2 没有写出 MIDI")

    log.info(
        "SheetSage2 完成：%s（%.1f KB）",
        out_midi.name,
        out_midi.stat().st_size / 1024,
    )
    return out_midi
