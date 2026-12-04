#!/usr/bin/env python3
"""Reference numbers for the Swift beat tracker (Mixr/Models/BeatTracker*.swift): the beat_this pipeline with
the same Core ML model file the app ships, then the engine's own bar-grid fit (analyze.regrid).

  beat_tracker_reference.py fixtures MODEL.mlpackage CLIPS_DIR OUT_DIR
      CLIPS_DIR holds clip-22050.wav, clip-44100.wav, clip-48000.wav written by the Swift harness (emit-clip).
      Writes OUT_DIR/reference.json and OUT_DIR/mel22050.f32 (the log-mel of the 22050 Hz clip, frames x 128).
  beat_tracker_reference.py songs MODEL.mlpackage OUT.json
      The same numbers for the real songs the engine's Python scripts use. Local use only.

Needs the Mixr venv with PYTHONPATH=.../portfolio-engine/work/coreml-lib (coremltools).
"""
import contextlib, hashlib, io, json, re, sys
from pathlib import Path

import numpy as np
import soundfile as sf
import torch

BEAT = Path("/Users/pranavi/Documents/Mixr/portfolio-engine/work/beat-coreml")
sys.path.insert(0, str(BEAT))
sys.path.insert(0, "/Users/pranavi/Documents/Mixr/portfolio-engine/work/free-stack")
import verify_beat_coreml as V
import analyze as A
import coremltools as ct
from beat_this.inference import Audio2Frames
from beat_this.model.postprocessor import Postprocessor
from beat_this.preprocessing import load_audio


def grid_of(downbeats, name):
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        g = A.regrid(np.array([round(float(d), 4) for d in downbeats]), name)
    m = re.search(r"cover ([\d.]+) rms (\d+)ms (REGRID|kept)", buf.getvalue())
    cover, rms_ms, kind = float(m.group(1)), float(m.group(2)), m.group(3)
    d = np.diff(g)
    return {"bars": [float(x) for x in g], "barLength": float(np.median(d)) if len(d) else 0.0,
            "cover": cover, "rms": rms_ms / 1000, "accepted": kind == "REGRID"}


def run(a2f, post, ml, signal, sr, name):
    spect = a2f.signal2spect(signal, sr)
    b, d = V.coreml_frames(ml, spect)
    beats, downs = post(b.float(), d.float())
    return spect, {"beats": [float(x) for x in beats], "downbeats": [float(x) for x in downs], "grid": grid_of(downs, name)}


def main():
    mode, model = sys.argv[1], sys.argv[2]
    ml = ct.models.MLModel(model, compute_units=ct.ComputeUnit.ALL)
    a2f = Audio2Frames("final0", "cpu")
    post = Postprocessor("minimal")
    if mode == "fixtures":
        clips, out = Path(sys.argv[3]), Path(sys.argv[4])
        out.mkdir(parents=True, exist_ok=True)
        ref = {"model": Path(model).name, "clips": {}}
        for rate in (22050, 44100, 48000):
            path = clips / f"clip-{rate}.wav"
            sig, sr = sf.read(str(path), dtype="float64")
            assert sr == rate
            spect, entry = run(a2f, post, ml, sig, sr, f"clip-{rate}")
            entry["sha256"] = hashlib.sha256(sf.read(str(path), dtype="int16")[0].astype("<i2").tobytes()).hexdigest()
            ref["clips"][str(rate)] = entry
            if rate != 22050:   # soxr's output for the resampler test: the first 12 s at 22050 Hz
                import soxr
                soxr.resample(sig.mean(1), in_rate=rate, out_rate=22050)[: 12 * 22050].astype("<f4").tofile(out / f"resample{rate}.f32")
            if rate == 22050:
                spect.numpy().astype("<f4").tofile(out / "mel22050.f32")
                ref["melFrames"] = int(spect.shape[0])
            print(rate, len(entry["beats"]), "beats", len(entry["downbeats"]), "downbeats", "grid bars", len(entry["grid"]["bars"]),
                  "cover", entry["grid"]["cover"], "rms", entry["grid"]["rms"], entry["grid"]["accepted"])
        (out / "reference.json").write_text(json.dumps(ref, indent=1))
    elif mode == "songs":
        rows = []
        for song in V.SONGS:
            sig, sr = load_audio(str(song))
            _, entry = run(a2f, post, ml, sig, sr, song.stem)
            entry.update(name=song.stem, path=str(song))
            rows.append(entry)
            print(song.stem, len(entry["beats"]), len(entry["grid"]["bars"]), flush=True)
        Path(sys.argv[3]).write_text(json.dumps(rows))


if __name__ == "__main__":
    main()
