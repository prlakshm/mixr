#!/usr/bin/env python3
"""Export compact, lyric-free parity fixtures for the Swift mashup planner (MashupPlanner.swift).

The round-9 Python engine (portfolio-engine/work/round9) is the source of truth. This script turns its
analysis inputs (work/an/*.json, the fine-chroma caches, the word timestamps and the vocal stems) and its
rendered plans (work/round9/out/*.json) into Codable JSON the Swift tests read.

What the fixtures carry, and what they never carry:
  * Word TIMESTAMPS only, plus one boolean per word: "this word closes a line" (the engine's own test,
    `word.strip()[-1:] in ".,?!"`). No word text is written anywhere: lyrics are copyrighted.
  * Per-song features the planner needs (bars, sections inputs, fine chroma, a 10 ms vocal level
    envelope, a vocal timbre summary). These are measurements, not audio; no audio is written.
  * Plans with `turn_text` (lyrics) removed.

usage (from the repo root, with the portfolio-engine venv):
  PYTHONPATH=<engine>/work/pylib:<engine>/work/round9 \
    <venv>/bin/python3 Scripts/export_mashup_fixtures.py songs   [--engine DIR] [--out DIR]
  ...                Scripts/export_mashup_fixtures.py auto-ref [--engine DIR] [--scratch DIR]
  ...                Scripts/export_mashup_fixtures.py pairs    [--engine DIR] [--out DIR] [--scratch DIR]

`auto-ref` re-runs round 9's AUTOMATIC path (auto_job + build) for every pair, including the four that ship
hand-pinned, and writes the plans (no audio kept) to --scratch. `pairs` then writes one fixture per pair with
the shipped round-9 plan and, when present, the automatic Python plan.
"""
import argparse
import base64
import json
import sys
from pathlib import Path

import numpy as np

ENGINE = Path("/Users/pranavi/Documents/Mixr/portfolio-engine")
STEMS = Path("/Users/pranavi/Documents/Mixr/Stems/htdemucs_ft")
SR = 44100
HOP = 0.01
WATERMELON = "Watermelon Sugar - Harry Styles"

# (fixture name, round-9 output name, song A, song B, shipped with hand pins?)
PAIRS = [
    ("baby-x-oops", "baby-x-oops", "britney-baby-one-more-time", "britney-oops-i-did-it-again", True),
    ("cut-x-stupid", "cut-x-stupid", "Cut To The Feeling", "olivia-stupid-song", True),
    ("levitating-x-blinding-lights", "levitating-x-blinding-lights", "Levitating", "Blinding Lights", True),
    ("levitating-x-watermelon-sugar", "levitating-x-watermelon-sugar", "Levitating", WATERMELON, True),
    ("heat-waves-x-good-4-u", "heat-waves-x-good-4-u", "Heat Waves", "good 4 u", False),
    ("paramore-x-tatu", "paramore-all-i-wanted-x-tatu-all-the-things-she-said",
     "paramore-all-i-wanted", "tatu-all-the-things-she-said", False),
]


def slug(name):
    return name.lower().replace(" ", "-")


def an_dir_for(folder):
    # Watermelon renders from its approved round-7 analysis and base transcript (round 9 JOBS approved_analysis).
    return ENGINE / "work" / ("an-round7" if folder == WATERMELON else "an")


def lyrics_file(folder):
    return "lyrics.base.json" if folder == WATERMELON else "lyrics.json"


def b64_f32(a):
    return base64.b64encode(np.asarray(a, dtype="<f4").tobytes()).decode()


def b64_centi_db(a):
    q = np.clip(np.round(np.asarray(a, dtype=np.float64) * 100), -32768, 32767).astype("<i2")
    return base64.b64encode(q.tobytes()).decode()


def k_weight(x):
    """BS.1770 K-weighting with pyloudnorm's own filter stages (the test oracle the engine uses)."""
    import pyloudnorm as pyln
    m = pyln.Meter(SR)
    y = x.astype(np.float64).copy()
    for stage in m._filters.values():
        y = stage.apply_filter(y)
    return y


def frames(x, h):
    n = len(x) // h
    return x[: n * h].reshape(n, h)


def timbre(folder, labels, starts, per, bars):
    """mashup.voice_distance's timbre(): MFCC mean/std of the louder half of the first 24 chorus bars."""
    import librosa
    import soundfile as sf
    y, _ = sf.read(STEMS / folder / "vocals.wav", dtype="float32", always_2d=True)
    y = y.mean(1)
    body_bar = lambda k: starts[k]
    idx = [i for k, l in enumerate(labels) if l in ("chorus", "final") for i in range(body_bar(k), body_bar(k) + 4 * per)][:24]
    if not idx:
        return None
    seg = np.concatenate([y[int(bars[i]["t"] * SR): int((bars[i]["t"] + bars[i]["dur"]) * SR)] for i in idx])[::2]
    mf = librosa.feature.mfcc(y=seg, sr=SR // 2, n_mfcc=20)
    rms = librosa.feature.rms(y=seg)[0]
    mf = mf[:, (rms > np.percentile(rms, 50))[: mf.shape[1]]]
    return dict(mean=[float(v) for v in mf.mean(1)], std=[float(v) for v in mf.std(1)])


def export_song(folder, out):
    import soundfile as sf
    sys.path.insert(0, str(ENGINE / "work" / "round9"))
    import engine as E
    import mashup as M
    import shape as S
    E.STEMS = STEMS
    S.LYRICS[folder] = lyrics_file(folder)
    an = an_dir_for(folder)
    a = json.loads((an / f"{folder}.json").read_text())
    words = json.loads((STEMS / folder / lyrics_file(folder)).read_text())["words"]
    fine = np.load(an / f"{folder}.fine.npz")
    v, _ = sf.read(STEMS / folder / "vocals.wav", dtype="float32", always_2d=True)
    mono = v.mean(1)
    h = int(HOP * SR)
    mono_db = 20 * np.log10(np.sqrt((frames(mono, h).astype(np.float64) ** 2).mean(1)) + 1e-9)
    nf = len(v) // h
    stereo_pow = (v[: nf * h].reshape(nf, h * v.shape[1]).astype(np.float64) ** 2).mean(1)
    kw = frames(k_weight(mono), h)
    kw_pow = (kw ** 2).mean(1)
    peak_ref = float(np.percentile(20 * np.log10(np.abs(mono[::h]) + 1e-9), 95))
    # Sections (for the timbre's chorus bars) exactly as the engine derives them.
    M.AN_OVERRIDE[folder] = str(an)
    E.CACHE.clear()
    x = M.analysed(str(an), folder)
    starts_body = [x["starts"][k] for k in x["body"]]
    tim = timbre(folder, x["labels"], starts_body, x["per"], a["bars"])
    bars = [dict(t=b["t"], dur=b["dur"], rms=b["rms"], words=b["words"], vact=b.get("vact", 0.0), voc=b["voc"], harm=b["harm"])
            for b in a["bars"]]
    d = dict(
        schema=1,
        id=folder,
        provenance=dict(
            analysis=str(an.relative_to(ENGINE)) + f"/{folder}.json",
            transcript=lyrics_file(folder) + " (timestamps only; text stripped)",
            stems="htdemucs_ft vocals.wav (10 ms level envelope + timbre summary only; no audio)",
            exporter="Scripts/export_mashup_fixtures.py",
        ),
        duration=len(v) / SR,
        barSeconds=a["bar"],
        bpm=a["bpm"],
        gridConfidence=a["gridConfidence"],
        key=dict(pitchClass=a.get("keyPc"), mode=a.get("keyMode"), confidence=a.get("keyConf")),
        lyricCoverage=a.get("lyricCoverage"),
        hooks=list(a.get("hooks") or []),
        bars=bars,
        wordTimes=[w["t"] for w in words],
        wordEndsLine=[w["word"].strip()[-1:] in ".,?!" for w in words],
        fineChroma=dict(stepsPerBar=8, steps=int(fine["voc"].shape[0]),
                        vocals=b64_f32(fine["voc"]), harmony=b64_f32(fine["harm"]), weight=b64_f32(fine["vw"])),
        vocalEnvelope=dict(hop=HOP, frames=int(len(mono_db)),
                           monoDb=b64_centi_db(mono_db),
                           stereoPowerDb=b64_centi_db(10 * np.log10(stereo_pow + 1e-20)),
                           kWeightedPowerDb=b64_centi_db(10 * np.log10(kw_pow + 1e-20)),
                           samplePeakRefDb=peak_ref),
        vocalTimbre=tim,
    )
    (out / f"{slug(folder)}.song.json").write_text(json.dumps(d, separators=(",", ":")))
    print("song", folder, f"{(out / f'{slug(folder)}.song.json').stat().st_size / 1024:.0f} KB", flush=True)


def strip(meta):
    """A plan with no lyric text, and only the fields the parity tests read."""
    if meta is None:
        return None
    keep = ("style", "plan", "semis", "lead_semis", "lead", "guest", "bpm", "bar", "rates", "guest_share", "sections",
            "clashes", "conf", "grid", "guest_labels", "approved_layout", "report", "auto")
    d = {k: meta[k] for k in keep if k in meta}
    d.pop("turn_text", None)
    return json.loads(json.dumps(d, default=float))


def auto_ref(scratch):
    """Round 9's automatic path for every pair: auto_job + build. Plans only; the render is discarded."""
    sys.path.insert(0, str(ENGINE / "work" / "round9"))
    import engine as E
    import mashup as M
    import shape as S
    E.STEMS = STEMS
    merged = scratch / "an-merged"
    merged.mkdir(parents=True, exist_ok=True)
    for p in (ENGINE / "work" / "an").iterdir():
        src = an_dir_for(WATERMELON) / p.name if p.name.startswith(WATERMELON) else p
        dst = merged / p.name
        if not dst.exists():
            dst.symlink_to(src)
    S.LYRICS[WATERMELON] = lyrics_file(WATERMELON)
    for name, _, a, b, _ in PAIRS:
        E.CACHE.clear()
        job = M.auto_job(str(merged), a, b)
        _, meta = M.build(job, str(merged))
        meta["auto"] = json.loads(json.dumps(job["auto"], default=float))
        for k in ("a_turn", "chorus_only", "early_layer", "b_start"):
            meta["auto"][k] = job.get(k)
        (scratch / f"{name}.auto.json").write_text(json.dumps(strip(meta), indent=1, default=float))
        print("auto", name, meta["style"], meta["plan"], meta["report"]["ending"], flush=True)


def export_pairs(out, scratch):
    for name, r9, a, b, pinned in PAIRS:
        meta = json.loads((ENGINE / "work" / "round9" / "out" / f"{r9}.json").read_text())
        auto = scratch / f"{name}.auto.json" if scratch else None
        d = dict(schema=1, name=name, songs=[slug(a), slug(b)], pinnedInPython=pinned,
                 round9=strip(meta), pythonAuto=json.loads(auto.read_text()) if auto and auto.exists() else None)
        assert "turn_text" not in json.dumps(d)
        (out / f"{name}.pair.json").write_text(json.dumps(d, indent=1))
        print("pair", name, "auto ref" if d["pythonAuto"] else "no auto ref", flush=True)


def main():
    global ENGINE, STEMS
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["songs", "auto-ref", "pairs"])
    ap.add_argument("--engine", default=str(ENGINE))
    ap.add_argument("--stems", default=str(STEMS), help="htdemucs_ft stem folders (vocals.wav + lyrics json per song)")
    ap.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "DevTests/Fixtures/MashupRound9"))
    ap.add_argument("--scratch", default=None)
    ap.add_argument("--only", nargs="*")
    args = ap.parse_args()
    ENGINE = Path(args.engine)
    STEMS = Path(args.stems)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    scratch = Path(args.scratch) if args.scratch else None
    if args.cmd == "songs":
        songs = sorted({s for _, _, a, b, _ in PAIRS for s in (a, b)})
        for f in args.only or songs:
            export_song(f, out)
    elif args.cmd == "auto-ref":
        auto_ref(scratch)
    else:
        export_pairs(out, scratch)


if __name__ == "__main__":
    main()
