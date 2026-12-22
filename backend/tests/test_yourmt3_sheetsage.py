"""Routing tests for YourMT3 and SheetSage2 (no weight downloads)."""
from pathlib import Path

import pytest


def test_transcribe_routes_to_yourmt3(tmp_path, monkeypatch):
    from app.pipeline import transcribe

    wav = tmp_path / "a.wav"
    wav.write_bytes(b"x")
    out = tmp_path / "o.mid"
    seen = {}

    def _fake(audio, midi, variant=None):
        seen["variant"] = variant
        Path(midi).write_bytes(b"MThd")
        return Path(midi)

    monkeypatch.setattr("app.pipeline.mt3_runner.run_mt3", _fake)
    transcribe.transcribe_to_midi(wav, out, model="yourmt3")
    assert seen["variant"] == "yourmt3"
    assert out.is_file()


def test_yourmt3_failure_does_not_fallback(tmp_path, monkeypatch):
    from app.pipeline import transcribe

    wav = tmp_path / "a.wav"
    wav.write_bytes(b"x")
    out = tmp_path / "o.mid"
    bp_called = {"ok": False}

    def _boom(_audio, _midi):
        raise RuntimeError("checkpoint missing")

    def _bp(_audio, _midi):
        bp_called["ok"] = True
        Path(_midi).write_bytes(b"MThd")
        return Path(_midi)

    monkeypatch.setattr(transcribe, "_transcribe_yourmt3", _boom)
    monkeypatch.setattr(transcribe, "basic_pitch_available", lambda: True)
    monkeypatch.setattr(transcribe, "_transcribe_basic_pitch", _bp)

    with pytest.raises(transcribe.TranscriptionError, match="YourMT3 暂时不可用"):
        transcribe.transcribe_to_midi(wav, out, model="yourmt3")
    assert not bp_called["ok"]
    assert not out.is_file()


def test_sheetsage_failure_does_not_fallback(tmp_path, monkeypatch):
    from app.pipeline import transcribe

    wav = tmp_path / "a.wav"
    wav.write_bytes(b"x")
    out = tmp_path / "o.mid"

    def _boom(_audio, _midi):
        raise RuntimeError("venv missing")

    monkeypatch.setattr(transcribe, "_transcribe_sheetsage", _boom)
    monkeypatch.setattr(transcribe, "basic_pitch_available", lambda: True)

    with pytest.raises(transcribe.TranscriptionError, match="SheetSage2 暂时不可用"):
        transcribe.transcribe_to_midi(wav, out, model="sheetsage2", split_audio=True)
    assert not out.is_file()


def test_run_sheetsage_copies_worker_midi(tmp_path, monkeypatch):
    from app.pipeline import sheetsage_runner

    wav = tmp_path / "song.wav"
    wav.write_bytes(b"RIFF")
    out = tmp_path / "out.mid"
    fake_py = tmp_path / "python"
    fake_py.write_text("#!/bin/sh\n", encoding="utf-8")
    fake_py.chmod(0o755)

    def _run(cmd, **_kwargs):
        Path(cmd[3]).write_bytes(b"MThd" + b"\x00" * 8)

        class _Proc:
            returncode = 0
            stdout = "wrote midi"
            stderr = ""

        return _Proc()

    monkeypatch.setattr(sheetsage_runner, "SHEETSAGE_PYTHON", str(fake_py))
    monkeypatch.setattr(sheetsage_runner.subprocess, "run", _run)

    path = sheetsage_runner.run_sheetsage(wav, out)
    assert path == out
    assert out.read_bytes().startswith(b"MThd")


def test_run_sheetsage_missing_venv(tmp_path, monkeypatch):
    from app.pipeline import sheetsage_runner

    wav = tmp_path / "song.wav"
    wav.write_bytes(b"RIFF")
    monkeypatch.setattr(
        sheetsage_runner, "SHEETSAGE_PYTHON", str(tmp_path / "missing-python")
    )
    with pytest.raises(sheetsage_runner.SheetSageNotProvisioned, match="未安装"):
        sheetsage_runner.run_sheetsage(wav, tmp_path / "out.mid")


def test_yourmt3_checkpoint_not_shared_with_mt3(monkeypatch):
    from app.pipeline import mt3_runner

    monkeypatch.setattr(mt3_runner, "MT3_INFER_MODEL", "mt3_pytorch")
    monkeypatch.setattr(mt3_runner, "MT3_CHECKPOINT", "/tmp/mt3.ckpt")
    monkeypatch.setattr(mt3_runner, "YOURMT3_CHECKPOINT", "")
    assert mt3_runner._checkpoint_for("yourmt3") is None
    assert mt3_runner._checkpoint_for("mt3_pytorch") == "/tmp/mt3.ckpt"
