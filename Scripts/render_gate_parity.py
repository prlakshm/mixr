#!/usr/bin/env python3
"""Python oracle for the app's rendered-PCM quality gate (AutoRenderMeters.swift).

Computes the gate metrics exactly the way the prototype critics do
(portfolio-engine gate_metrics.py, work/gate_rounds.py, work/round9/mash_critic.py)
on every <name>.wav in DIR, and optionally writes the Swift reference table the
parity tests compare against.

  # 1. let the Swift harness write its deterministic synthetic fixtures
  MIXR_GATE_FIXTURE_DIR=/tmp/gate-fixtures Scripts/run_auto_remix_tests.sh gate
  # 2. measure them in Python and regenerate the Swift reference
  python3 Scripts/render_gate_parity.py /tmp/gate-fixtures \
      --swift-out DevTests/AutoRenderGateParityReference.swift

Per fixture it reads <name>.wav (the mix), optional voice taps <name>.lead.wav /
<name>.guest.wav (or a prototype <name>.taps.npz with voice_a / voice_b), and
optional <name>.json metadata: either the fixture keys
  intro_skip, outro_skip, edits, handoffs, bar, layers [[start, end, guest_front]],
  last_word, ending ("play_out" | "fade")
or a prototype render JSON (bar + report.turns / last_word / ending; skips 20/15).

Needs numpy, scipy, soundfile, pyloudnorm (the prototype venv has them). Never
feed it copyrighted audio you intend to commit: only the metrics leave this script.
"""
import argparse
import json
import math
import sys
from pathlib import Path

import numpy as np
import pyloudnorm as pyln
import soundfile as sf
from scipy.signal import butter, resample_poly, sosfilt

BLOCK_S = 0.05


def vdb(a, h):  # gate_metrics.py / mash_critic.py
    k = len(a) // h * h
    return 20 * np.log10(np.sqrt((a[:k].reshape(-1, h) ** 2).mean(1)) + 1e-9)


def load_meta(path):
    meta = dict(intro_skip=20, outro_skip=15, edits=[], handoffs=[], bar=None, layers=[],
                last_word=None, ending="play_out")
    if not path.exists():
        return meta
    d = json.loads(path.read_text())
    if "report" in d:  # a prototype render JSON
        r = d.get("report") or {}
        meta["bar"] = d.get("bar")
        meta["handoffs"] = [t for tr in r.get("turns") or [] for t in (tr["t_in"], tr["t_out"])]
        meta["edits"] = list(meta["handoffs"])
        meta["last_word"] = r.get("last_word")
        meta["ending"] = r.get("ending") or "play_out"
        bar = d.get("bar") or 0
        meta["layers"] = [[s["start"] * bar, (s["start"] + s["bars"]) * bar, False]
                          for s in d.get("sections", []) if s.get("layer")]
        return meta
    meta.update({k: v for k, v in d.items() if k in meta})
    return meta


def load_taps(wav):
    stem = wav.with_suffix("")
    lead, guest = Path(f"{stem}.lead.wav"), Path(f"{stem}.guest.wav")
    if lead.exists() or guest.exists():
        get = lambda p: sf.read(p, always_2d=False)[0] if p.exists() else None
        return get(lead), get(guest)
    npz = Path(f"{stem}.taps.npz")
    if npz.exists():
        T = np.load(npz)
        return T["voice_a"], T["voice_b"]
    return None, None


def metrics(wav):
    meta = load_meta(wav.with_suffix(".json"))
    x, SR = sf.read(wav, always_2d=True)
    m = x.mean(1)
    n = len(m)
    dur = n / SR
    out = {}
    meter = pyln.Meter(SR)
    # Peaks (mash_critic.py `peaks`, gate_rounds.py `tp`)
    out["sample_peak"] = float(np.max(np.abs(x)))
    out["tp"] = float(20 * np.log10(np.abs(resample_poly(x, 4, 1, axis=0)).max()))
    # Loudness (pyloudnorm BS.1770-4) and gate_rounds.py adjacent 3 s jump
    out["lufs"] = float(meter.integrated_loudness(x))
    a, o = int(meta["intro_skip"]), int(meta["outro_skip"])
    win = [meter.integrated_loudness(x[i:i + 3 * SR]) for i in range(a * SR, n - o * SR - 3 * SR, 3 * SR)]
    out["jump_windows"] = len(win)
    out["jump"] = float(max(abs(b - a_) for a_, b in zip(win, win[1:]))) if len(win) > 1 else 0.0
    # Clicks (gate_metrics.py)
    d = np.abs(np.diff(m))
    loc = np.convolve(d, np.ones(441) / 441, "same")
    hits = np.where((d > 0.25) & (d > 12 * loc + 1e-4))[0]
    out["clicks"] = int(len(hits))
    # Low-end holes (gate_rounds.py)
    H = int(.5 * SR)
    low = butter(4, 150, 'lp', fs=SR, output='sos')
    s, e = int(a / .5), int((dur - o) / .5)
    lo = vdb(sosfilt(low, m), H)[s:e]
    if len(lo):
        med = np.median(lo)
        out["holes"] = float(np.mean(lo < med - 10) * 100)
        out["low_p10"] = float(np.percentile(lo, 10) - med)
    else:
        out["holes"] = out["low_p10"] = 0.0
    # Silent gap (mash_critic.py `no_silent_gap`, 1.5 s → end − 2 s)
    b = int(0.05 * SR)
    blk = 20 * np.log10(np.sqrt(np.mean(x[: n // b * b].reshape(-1, b, x.shape[1]) ** 2, axis=(1, 2))) + 1e-9)
    gap = run = 0
    for v in blk[int(1.5 / 0.05): int((dur - 2.0) / 0.05)]:
        run = run + 1 if v < -50 else 0
        gap = max(gap, run)
    out["gap"] = gap * 0.05
    # Voices
    lead, guest = load_taps(wav)
    h = int(BLOCK_S * SR)
    if lead is not None and guest is not None:
        A, B = vdb(lead, h), vdb(guest, h)
        k = min(len(A), len(B)); A, B = A[:k], B[:k]
        def on(D):
            act = D[D > -60]
            return D > np.percentile(act, 90) - 15 if len(act) else np.zeros(len(D), bool)
        oa, ob = on(A), on(B)
        both = oa & ob
        c = both & (np.abs(A - B) < 4)
        out["compete"] = float(c.sum() * BLOCK_S)
        f = np.where(oa & ~(ob & (B > A)), 1, np.where(ob, 2, 0)); f = f[f > 0]
        out["fronts_per_min"] = float(np.sum(np.diff(f) != 0) / (dur / 60))
        bar = meta["bar"]
        if bar and meta["handoffs"]:
            per = [float(c[max(int((t - 2 * bar) / BLOCK_S), 0): int((t + 2 * bar) / BLOCK_S)].sum() * BLOCK_S)
                   for t in meta["handoffs"]]
            out["handoff_overlap_max"] = max(per)
        gaps = []
        for st, en, guest_front in meta["layers"]:
            i, j = int(st / BLOCK_S), int(en / BLOCK_S)
            if both[i:j].sum() > 5:
                diff = (B[i:j] - A[i:j]) if guest_front else (A[i:j] - B[i:j])
                gaps.append(float(np.median(diff[both[i:j]])))
        if gaps:
            out["layer_gap_min"] = min(gaps)
    voices = [t for t in (lead, guest) if t is not None]
    if voices or meta["last_word"] is not None:
        dbs = [vdb(t, h) for t in voices]
        last = meta["last_word"]
        if last is None and dbs:
            k = min(len(D) for D in dbs)
            v = np.max(np.stack([D[:k] for D in dbs]), axis=0)
            last = (np.where(v > np.percentile(v[v > -60], 90) - 18)[0][-1] + 1) * BLOCK_S
        last = last or 0.0
        out["last_voice"] = float(last)
        out["after_last"] = float(dur - last)
        if voices:
            above = -math.inf
            tail = int(0.1 * SR)
            for t, D in zip(voices, dbs):
                act = D[D > -60]
                if not len(act):
                    continue
                lvl = 20 * np.log10(np.sqrt(np.mean(np.asarray(t[-tail:], dtype=np.float64) ** 2)) + 1e-9)
                above = max(above, float(lvl - (np.percentile(act, 90) - 18)))
            out["final_voice_above"] = above
        M = vdb(m, h)
        i = int(last / BLOCK_S)
        out["reswell"] = float(np.max(M[i + 2:]) - np.max(M[max(i - 4, 0): i + 1])) if len(M) > i + 2 else -math.inf
    return out


def swift_number(v):
    if isinstance(v, (int, np.integer)):
        return f"{int(v)}"
    v = float(v)
    if math.isinf(v):
        return "Double.infinity" if v > 0 else "-Double.infinity"
    return repr(v)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("dir")
    ap.add_argument("--swift-out")
    args = ap.parse_args()
    wavs = sorted(p for p in Path(args.dir).glob("*.wav") if not p.name.endswith((".lead.wav", ".guest.wav")))
    table = {}
    for w in wavs:
        r = metrics(w)
        table[w.stem] = r
        print(f"{w.stem:28} " + "  ".join(f"{k} {round(v, 3) if isinstance(v, float) else v}" for k, v in r.items()), flush=True)
    if args.swift_out:
        lines = [
            "// GENERATED by Scripts/render_gate_parity.py from the synthetic fixtures in",
            "// DevTests/AutoRenderGateFixtures.swift. Do not edit by hand; regenerate with",
            "//   MIXR_GATE_FIXTURE_DIR=<dir> Scripts/run_auto_remix_tests.sh gate",
            "//   python3 Scripts/render_gate_parity.py <dir> --swift-out DevTests/AutoRenderGateParityReference.swift",
            f"// numpy {np.__version__}, pyloudnorm (BS.1770-4 default K-weighting), scipy resample_poly / butter.",
            "",
            "let pythonGateReference: [String: [String: Double]] = [",
        ]
        for name, r in table.items():
            body = ", ".join(f'"{k}": {swift_number(v)}' for k, v in r.items())
            lines.append(f'    "{name}": [{body}],')
        lines.append("]")
        Path(args.swift_out).write_text("\n".join(lines) + "\n")
        print(f"wrote {args.swift_out}", file=sys.stderr)


if __name__ == "__main__":
    main()
