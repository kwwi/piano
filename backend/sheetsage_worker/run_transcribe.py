#!/usr/bin/env python3
"""Run SheetSage2 in its own interpreter and write transcription MIDI.

Invoked by ``app.pipeline.sheetsage_runner`` with ``SHEETSAGE_PYTHON``.
The parent backend must not import this module: SheetSage2 pins
``transformers==4.45.2``, while mt3-infer needs ``transformers<4.44``.
"""
from __future__ import annotations

import argparse
import shutil
import sys
from pathlib import Path


def _pick_device(requested: str) -> str:
    req = (requested or "auto").strip().lower()
    if req in {"cpu", "cuda", "mps"}:
        return req
    try:
        import torch

        if torch.cuda.is_available():
            return "cuda"
    except Exception:
        pass
    return "cpu"


def main() -> int:
    parser = argparse.ArgumentParser(description="SheetSage2 audio → MIDI")
    parser.add_argument("audio", type=Path)
    parser.add_argument("out_midi", type=Path)
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--model", default="m-a-p/SheetSage2")
    parser.add_argument("--device", default="auto")
    args = parser.parse_args()

    if not args.audio.is_file():
        print(f"audio not found: {args.audio}", file=sys.stderr)
        return 2

    import torch
    from transformers import AutoModel

    device = _pick_device(args.device)
    # bf16 is the published default on GPU; CPU inference uses fp32.
    dtype = "bf16" if device == "cuda" else "fp32"
    torch.set_num_threads(min(4, torch.get_num_threads()))

    work = args.work_dir
    work.mkdir(parents=True, exist_ok=True)

    model = AutoModel.from_pretrained(
        args.model,
        trust_remote_code=True,
    ).eval().to(device)
    result = model.transcribe(
        str(args.audio),
        output_dir=str(work),
        dtype=dtype,
    )

    midi_path = work / "transcription.mid"
    midi_bytes = None
    if isinstance(result, dict):
        midi_bytes = result.get("midi")
    if (not midi_path.is_file() or midi_path.stat().st_size == 0) and midi_bytes:
        midi_path.write_bytes(midi_bytes)
    if not midi_path.is_file() or midi_path.stat().st_size == 0:
        print("SheetSage2 produced no transcription.mid", file=sys.stderr)
        return 3

    args.out_midi.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(midi_path, args.out_midi)
    abc = work / "score.abc"
    if isinstance(result, dict) and result.get("abc") and not abc.is_file():
        abc.write_text(str(result["abc"]), encoding="utf-8")
    print(f"wrote {args.out_midi}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
