#!/usr/bin/env python3
"""Parity of the Swift mashup renderer against the Python prototype, pair by pair.

usage: mashup_render_parity.py REF_DIR NEW_DIR

REF_DIR holds the prototype's renders (mashup.py: NAME.wav, NAME.json, NAME.taps.npz); NEW_DIR holds the same
names rendered by Scripts/mashup_render.swift (NAME.wav, NAME.json, NAME.lead.wav, NAME.guest.wav).
Both are local, made from copyrighted stems: nothing this prints or writes belongs in the repository.

For every name in both folders it prints:
  duration        seconds, reference and new
  handoffs        the largest difference of a front-voice handoff time (report.turns t_in / t_out), and of a voice gain
  loudness        per-second BS.1770 loudness, new minus reference: median and 95th percentile of |difference|
  envelope        Pearson correlation of the two one-second level envelopes (dB RMS)
  true peak       4x oversampled, reference and new
  drums, peak     the decisions measured on rendered audio: the grid zero, the lead's drum phase and its confidence,
                  and the peak moment (drop start, bars, final downbeat, the call's source span)
  residual        the sample-by-sample difference against the reference, dB relative to the reference (the two
                  renders share the stretcher, so this is small wherever the Swift port matches the Python code),
                  then the same outside the two places the port differs on purpose: the 5 ms ramp where the
                  prototype's guest-voice gain steps (0.2 s after a later turn's handoff) and the 5 ms return after
                  the peak's beat drop (the prototype returns between two samples)
It also writes NEW_DIR/NAME.taps.npz (voice_a, voice_b) from the Swift voice taps, the file
portfolio-engine/work/verify_glitches.py needs for its voice-cut check.

Needs numpy, scipy, soundfile and pyloudnorm (the prototype's virtualenv has them).
"""
import glob
import json
import os
import sys

import numpy as np
import pyloudnorm as pyln
import soundfile as sf
from scipy.signal import resample_poly

SR = 44100


def k_weighted(x):
    """Both channels through pyloudnorm's own K-weighting stages."""
    meter = pyln.Meter(SR)
    y = x.astype(np.float64).copy()
    for stage in meter._filters.values():
        y = stage.apply_filter(y)
    return y


def per_second_lufs(x):
    y = k_weighted(x)
    n = len(y) // SR
    z = (y[: n * SR].reshape(n, SR, -1) ** 2).mean(1).sum(1)
    return -0.691 + 10 * np.log10(z + 1e-12)


def per_second_db(x):
    m = x.mean(1)
    n = len(m) // SR
    return 20 * np.log10(np.sqrt((m[: n * SR].reshape(n, SR) ** 2).mean(1)) + 1e-9)


def true_peak(x):
    return 20 * np.log10(np.max(np.abs(resample_poly(x, 4, 1, axis=0))) + 1e-9)


def differing_spans(ref, new, floor_db=-60.0, limit=14):
    """Where the two renders differ: runs of 0.1 s windows whose difference is above floor_db relative to the
    reference's overall level. Returns [(start s, end s, worst dB)]."""
    h = SR // 10
    k = len(ref) // h
    d = ((new[: k * h] - ref[: k * h]) ** 2).reshape(k, h, -1).mean((1, 2))
    level = 10 * np.log10(d / (np.mean(ref ** 2) + 1e-20) + 1e-20)
    out, i = [], 0
    while i < k:
        if level[i] > floor_db:
            j = i
            while j + 1 < k and level[j + 1] > floor_db:
                j += 1
            out.append((i * 0.1, (j + 1) * 0.1, float(level[i: j + 1].max())))
            i = j + 1
        else:
            i += 1
    if len(out) > limit:
        out = out[:limit] + [(out[limit][0], out[-1][1], max(o[2] for o in out[limit:]))]
    return out


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    ref_dir, new_dir = sys.argv[1:3]
    rows = []
    for f in sorted(glob.glob(os.path.join(new_dir, "*.wav"))):
        if f.endswith(".lead.wav") or f.endswith(".guest.wav"):
            continue
        name = os.path.basename(f)[:-4]
        r = os.path.join(ref_dir, name + ".wav")
        if not os.path.exists(r):
            continue
        new, _ = sf.read(f, always_2d=True, dtype="float64")
        ref, _ = sf.read(r, always_2d=True, dtype="float64")
        jn, jr = json.load(open(f[:-4] + ".json")), json.load(open(r[:-4] + ".json"))
        tn, tr = jn["report"]["turns"], jr["report"]["turns"]
        same_turns = len(tn) == len(tr) and all(a["block"] == b["block"] and a["blocks"] == b["blocks"] for a, b in zip(tn, tr))
        d_hand = max([abs(a[k] - b[k]) for a, b in zip(tn, tr) for k in ("t_in", "t_out")] or [0.0]) if same_turns else float("nan")
        d_gain = max([abs(a["gain_db"] - b["gain_db"]) for a, b in zip(tn, tr)] or [0.0]) if same_turns else float("nan")
        d_lag = max([abs(a["lag_ms"] - b["lag_ms"]) for a, b in zip(tn, tr)] or [0]) if same_turns else float("nan")
        ln, lr = per_second_lufs(new), per_second_lufs(ref)
        k = min(len(ln), len(lr))
        keep = lr[:k] > -50
        dl = np.abs(ln[:k] - lr[:k])[keep]
        en, er = per_second_db(new), per_second_db(ref)
        both = (en[:k] > -60) & (er[:k] > -60)
        corr = float(np.corrcoef(en[:k][both], er[:k][both])[0, 1]) if both.sum() > 2 else float("nan")
        n = min(len(new), len(ref))
        resid = 10 * np.log10(np.mean((new[:n] - ref[:n]) ** 2) / np.mean(ref[:n] ** 2) + 1e-20)
        print(name)
        print(f"   duration   {len(ref) / SR:8.2f} s -> {len(new) / SR:8.2f} s   (difference {abs(len(new) - len(ref)) / SR * 1000:.1f} ms)")
        print(f"   ending     {jr['report']['ending']} -> {jn['report']['ending']};  last word {jr['report']['last_word']:.2f} -> {jn['report']['last_word']:.2f} s;"
              f"  lufs {jr['lufs']:.2f} -> {jn['lufs']:.2f}")
        if same_turns:
            print(f"   handoffs   {len(tn)} turns: largest time difference {d_hand * 1000:.0f} ms, largest gain difference {d_gain:.2f} dB, largest lag difference {d_lag} ms")
        else:
            print(f"   handoffs   TURNS DIFFER: reference {[(t['block'], t['blocks']) for t in tr]} / new {[(t['block'], t['blocks']) for t in tn]}")
        print(f"   loudness   per-second |difference|: median {np.median(dl):.3f} LU, 95th percentile {np.percentile(dl, 95):.3f} LU, largest {dl.max():.3f} LU"
              f" at {int(np.argmax(np.where(keep, np.abs(ln[:k] - lr[:k]), 0)))} s")
        print(f"   envelope   correlation of the one-second level envelopes {corr:.5f}")
        print(f"   true peak  {true_peak(ref):.2f} dBTP -> {true_peak(new):.2f} dBTP")
        rn, rr = jn["report"], jr["report"]
        if "zero_ms" in rr and "zero_ms" in rn:
            print(f"   drums      grid zero {rr['zero_ms']} -> {rn['zero_ms']} ms;  lead phase {rr.get('lead_rel_ms')} -> {rn.get('lead_rel_ms')} ms"
                  f" (confidence {rr.get('lead_phase_conf', float('nan')):.2f} -> {rn.get('lead_phase_conf', float('nan')):.2f})")
        pr, pn = rr.get("peak"), rn.get("peak")
        if pr or pn:
            def peak_text(p):
                return "none" if not p else f"drop {p['t']:.2f} s, {p['bars']} bars, final {p['final']:.2f} s, call {p['call_src'][0]:.2f}-{p['call_src'][1]:.2f} s"
            print(f"   peak       {peak_text(pr)}  ->  {peak_text(pn)}")
        print(f"   residual   {resid:.1f} dB relative to the reference")
        # The two deliberate differences, placed from the Swift report.
        deliberate = [(t["t_in"] + 0.2, f"the 5 ms ramp at turn {i + 1}'s entrance") for i, t in enumerate(tn) if i > 0]
        if pn:
            deliberate.append((pn["final"], "the return after the beat drop"))
        for a, b, worst in differing_spans(ref[:n], new[:n]):
            why = [text for (t, text) in deliberate if a - 0.1 <= t <= b + 0.1]
            print(f"              differs {a:7.1f} - {b:7.1f} s (up to {worst:.0f} dB)" + (f"  <- {why[0]}" if why else "  <- NOT EXPLAINED"))
        keep_samples = np.ones(n, dtype=bool)
        for t, _ in deliberate:
            keep_samples[max(0, int((t - 0.1) * SR)): min(n, int((t + 0.1) * SR))] = False
        resid_out = 10 * np.log10(np.mean((new[:n] - ref[:n])[keep_samples] ** 2) / np.mean(ref[:n][keep_samples] ** 2) + 1e-20)
        print(f"   residual   {resid_out:.1f} dB outside {len(deliberate)} window(s) of 0.2 s around the deliberate differences")
        rows.append((name, len(ref) / SR, len(new) / SR, d_hand, d_gain, float(np.median(dl)), float(np.percentile(dl, 95)), corr, true_peak(ref), true_peak(new), resid, resid_out))
        lead, guest = f[:-4] + ".lead.wav", f[:-4] + ".guest.wav"
        if os.path.exists(lead):
            taps = {"voice_a": sf.read(lead, dtype="float32")[0]}
            if os.path.exists(guest):
                taps["voice_b"] = sf.read(guest, dtype="float32")[0]
            np.savez_compressed(f[:-4] + ".taps.npz", **taps)
    if rows:
        print("\nname | duration ref/new (s) | handoff Δ (ms) | gain Δ (dB) | loudness Δ median / p95 (LU) | envelope r | true peak ref/new (dBTP)"
              " | residual (dB) | residual outside the deliberate differences (dB)")
        for (name, a, b, dh, dg, med, p95, corr, tr_, tn_, resid, resid_out) in rows:
            print(f"{name} | {a:.2f} / {b:.2f} | {dh * 1000:.0f} | {dg:.2f} | {med:.3f} / {p95:.3f} | {corr:.5f} | {tr_:.2f} / {tn_:.2f} | {resid:.1f} | {resid_out:.1f}")


if __name__ == "__main__":
    main()
