#!/usr/bin/env python3
"""Python reference and fixture writer for the on-device song analysis (Mixr/Models/MashupSongAnalyzer.swift).

The Python prototype in portfolio-engine/work/free-stack is the source of truth (analyze.py with MIXR_CHROMA=cqt0,
clash.fine, upgrade_analysis.key_margin and the per-bar sung-word rule, hooks_auto.find_hooks); the 10 ms envelopes
come from Scripts/export_mashup_fixtures.py. This script re-states those pieces on bar starts given as input and
calls the real librosa functions, so the Swift port is measured against librosa itself.

  song_analysis_reference.py fixtures WORK_DIR OUT_DIR
      WORK_DIR holds what the Swift harness wrote (vocals/drums/bass/other.wav, clip.json). OUT_DIR gets reference.json
      and three small binary files (committed, under 2 MB in all).
  song_analysis_reference.py songs OUT_JSON
      Local measurement of the eleven songs: reads the prototype's analysis files, converts what the Swift harness
      compares against (fine chroma, envelopes) to raw float32 files next to OUT_JSON. Writes nothing into the repo.

Lyrics are copyrighted: word text is never printed or written. Fixtures use made-up words only.
"""
import json
import os
import sys
from pathlib import Path

import librosa
import numpy as np
import soundfile as sf

FREE = Path(os.environ.get("MIXR_FREE_STACK", "/Users/pranavi/Documents/Mixr/portfolio-engine/work/free-stack"))
sys.path.insert(0, str(FREE))
import hooks_auto as H  # noqa: E402

SR, RATE, HOP, FINE_HOP, STEPS = 44100, 11025, 512, 256, 8
STEMS = ("vocals", "drums", "bass", "other")
MAJ = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
MIN = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])
ANALYSIS_DIR = Path(os.environ.get("MIXR_ANALYSIS", "/Users/pranavi/Documents/Mixr/portfolio-engine/work/an-m-sp-cqt0-g"))
STEMS_DIR = Path(os.environ.get("MIXR_STEMS", "/Users/pranavi/Documents/Mixr/Stems/spleeter"))
SONGS = ["Blinding Lights", "Cut To The Feeling", "Heat Waves", "Levitating", "Watermelon Sugar - Harry Styles",
         "britney-baby-one-more-time", "britney-oops-i-did-it-again", "good 4 u", "olivia-stupid-song",
         "paramore-all-i-wanted", "tatu-all-the-things-she-said"]


# ---------------------------------------------------------------- measurements (words-independent)

def load_stems(d):
    raw = {k: sf.read(Path(d) / f"{k}.wav", dtype="float32", always_2d=True)[0] for k in STEMS}
    return raw, {k: v.mean(1) for k, v in raw.items()}


def cqt_chroma(x, hop):
    """analyze.py's MIXR_CHROMA=cqt0 branch: constant-Q without the tuning estimate, then chroma_cqt on that C."""
    C = np.abs(librosa.cqt(x, sr=RATE, hop_length=hop, fmin=librosa.note_to_hz("C1"), n_bins=252,
                           bins_per_octave=36, tuning=0.0))
    return C, librosa.feature.chroma_cqt(C=C, sr=RATE, hop_length=hop, bins_per_octave=36, n_octaves=7)


def lyric_coverage(v, sr, wt):
    """analyze.lyric_coverage, verbatim."""
    n = len(v) // sr
    d = 20 * np.log10(np.sqrt((v[: n * sr].reshape(n, sr) ** 2).mean(1)) + 1e-9)
    s = d > np.percentile(d, 95) - 20
    w = np.zeros(n, bool)
    for x in wt:
        w[max(int(x) - 1, 0): int(x) + 2] = True
    return float((s & w).sum() / max(s.sum(), 1)), s


def key_of(prof):
    return max(((np.corrcoef(np.roll(t, r), prof)[0, 1], r, n) for r in range(12) for t, n in ((MAJ, "maj"), (MIN, "min"))))


def key_margin(bars):
    """upgrade_analysis.key_margin: bar-length weighted mean of the bars' harmonic chroma."""
    w = np.array([b["dur"] for b in bars])
    prof = (np.array([b["harm"] for b in bars]) * w[:, None]).sum(0) / w.sum()
    sc = sorted(((float(np.corrcoef(np.roll(t, r), prof)[0, 1]), r, n) for r in range(12) for t, n in ((MAJ, "maj"), (MIN, "min"))), reverse=True)
    return round(sc[0][0] - sc[1][0], 3)


def k_weight(x):
    """BS.1770 K-weighting with pyloudnorm's own filter stages (Scripts/export_mashup_fixtures.py)."""
    import pyloudnorm as pyln
    m = pyln.Meter(SR)
    y = x.astype(np.float64).copy()
    for stage in m._filters.values():
        y = stage.apply_filter(y)
    return y


def envelopes(raw, mono):
    """Scripts/export_mashup_fixtures.py export_song(): vocal envelopes, sample peak reference, whole-record level."""
    h = int(0.01 * SR)

    def frames(x):
        n = len(x) // h
        return x[: n * h].reshape(n, h)

    v = raw["vocals"]
    mono_db = 20 * np.log10(np.sqrt((frames(mono["vocals"]).astype(np.float64) ** 2).mean(1)) + 1e-9)
    nf = len(v) // h
    stereo_pow = (v[: nf * h].reshape(nf, h * v.shape[1]).astype(np.float64) ** 2).mean(1)
    kw_pow = (frames(k_weight(mono["vocals"])) ** 2).mean(1)
    peak_ref = float(np.percentile(20 * np.log10(np.abs(mono["vocals"][::h]) + 1e-9), 95))
    mix = sum(mono[k] for k in STEMS)
    mix_pow = (frames(mix).astype(np.float64) ** 2).mean(1)
    return dict(monoDb=mono_db, stereoPowerDb=10 * np.log10(stereo_pow + 1e-20), kWeightedPowerDb=10 * np.log10(kw_pow + 1e-20),
                samplePeakRefDb=peak_ref, recordPowerDb=10 * np.log10(mix_pow + 1e-20))


def measure(stems_dir, bar_starts):
    """Everything that does not depend on the transcript."""
    raw, y = load_stems(stems_dir)
    tl = len(y["vocals"]) / SR
    downs = np.array(bar_starts, float)
    edges = np.r_[downs, min(tl, downs[-1] + np.median(np.diff(downs)))]
    small = {k: librosa.resample(v, orig_sr=SR, target_sr=RATE) for k, v in y.items()}
    harm = small["bass"] + small["other"]
    C_h, chroma_h = cqt_chroma(harm, HOP)
    _, chroma_v = cqt_chroma(small["vocals"], HOP)
    bars = []
    # the words and vact fields are filled by apply_words (vact needs the per-second sung flags)
    _, sung = lyric_coverage(y["vocals"], SR, np.zeros(0))
    for a, b in zip(edges[:-1], edges[1:]):
        sa, sb = int(a * SR), int(b * SR)
        fa, fb = int(a * RATE / HOP), max(int(a * RATE / HOP) + 1, int(b * RATE / HOP))
        bars.append({
            "t": float(a), "dur": float(b - a),
            "rms": {k: float(np.sqrt(np.mean(v[sa:sb] ** 2) + 1e-12)) for k, v in y.items()},
            "vact": round(float(sung[int(a): max(int(b), int(a) + 1)].mean()) if int(a) < len(sung) else 0.0, 2),
            "harm": np.round(chroma_h[:, fa:fb].mean(1), 3).tolist(),
            "voc": np.round(chroma_v[:, fa:fb].mean(1), 3).tolist(),
        })
    best = key_of(chroma_h.mean(1))
    durs = np.array([b["dur"] for b in bars])
    base = dict(
        duration=tl, barSeconds=float(np.median(durs)), bpm=240.0 / float(np.median(durs)),
        gridConfidence=float(1 - np.std(durs[5:-5]) / np.median(durs)),
        key=dict(pitchClass=best[1], mode=best[2], confidence=float(best[0])),
        keyMargin=key_margin(bars), bars=bars, fine=fine(small, bars), env=envelopes(raw, y), vocals44=y["vocals"],
        harm11=harm)
    return base


def fine(small, bars):
    """clash.fine with MIXR_CHROMA=cqt0 (tuning 0): chroma at hop 256, eight steps per bar, vocal RMS weight."""
    v, h = small["vocals"], small["bass"] + small["other"]
    cv = librosa.feature.chroma_cqt(y=v, sr=RATE, hop_length=FINE_HOP, tuning=0.0)
    ch = librosa.feature.chroma_cqt(y=h, sr=RATE, hop_length=FINE_HOP, tuning=0.0)
    rms = librosa.feature.rms(y=v, frame_length=FINE_HOP * 2, hop_length=FINE_HOP)[0]
    n = min(cv.shape[1], ch.shape[1], len(rms))
    voc, harm, vw = [], [], []
    for b in bars:
        for s in range(STEPS):
            t0 = b["t"] + b["dur"] * s / STEPS
            t1 = b["t"] + b["dur"] * (s + 1) / STEPS
            f0 = min(int(t0 * RATE / FINE_HOP), n - 1)
            f1 = min(max(f0 + 1, int(t1 * RATE / FINE_HOP)), n)
            voc.append(cv[:, f0:f1].mean(1))
            harm.append(ch[:, f0:f1].mean(1))
            vw.append(rms[f0:f1].mean())
    return dict(voc=np.array(voc), harm=np.array(harm), vw=np.array(vw))


def apply_words(base, words, title):
    """The transcript-dependent fields: lyric coverage, sung-word counts, title hooks, word times and line-end flags."""
    wt = np.array([w["t"] for w in words]) if words else np.zeros(0)
    cover, _ = lyric_coverage(base["vocals44"], SR, wt)
    thin = cover < 0.75
    bars = []
    for b in base["bars"]:
        n = int(((wt >= b["t"]) & (wt < b["t"] + b["dur"])).sum())
        bars.append(dict(words=max(n, int(thin and b["vact"] >= 0.5))))
    h = H.find_hooks([dict(t=w["t"], word=w["text"]) for w in words], title) if words and title else dict(kind=None, times=[], confidence=0.0)
    if h["kind"] != "title":
        h = dict(kind=None, times=[], confidence=0.0)
    return dict(
        lyricCoverage=round(cover, 2) if words else 0.0,
        barWords=[b["words"] for b in bars],
        hooks=[round(float(t), 3) for t in h["times"]], hookKind=h["kind"], hookConfidence=round(float(h["confidence"]), 2) if h["kind"] else None,
        wordTimes=[float(w["t"]) for w in (words or [])],
        wordEndsLine=[w["text"].strip()[-1:] in ".,?!" for w in (words or [])])


# ---------------------------------------------------------------- fixtures

def hook_cases():
    """Made-up word lists and titles for the title search: exact, misheard ending, one wrong word, gap words,
    spelled numbers, brackets and artist in the title, a single sighting, and no words at all."""
    rng = np.random.RandomState(7)
    pool = "river lamp ember kite harbor velvet orchard comet pebble marble meadow lantern glass copper willow thistle drift".split()
    cases = []

    def filler(n):
        return [pool[i] for i in rng.randint(0, len(pool), n)]

    def build(title_words, positions, total=60, edits=None):
        words = filler(total)
        for k, p in enumerate(positions):
            tw = list((edits or {}).get(k, title_words))
            words[p:p + len(tw)] = tw
        return [dict(t=round(2.0 + 0.45 * i, 3), text=w + ("," if i % 7 == 3 else ".") if i % 5 == 0 else w) for i, w in enumerate(words)]

    spec = [
        ("Copper Willow", ["copper", "willow"], [5, 25, 45], None),
        ("Copper Willow", ["copper", "willow"], [10], None),                                           # once: no hooks
        ("Marble Meadow Drift", ["marble", "meadow", "drift"], [4, 30], {1: ["marble", "pebble", "drift"]}),   # one wrong word
        ("Velvet Comet", ["velvet", "comet"], [6, 34], {1: ["velvety", "comets"]}),                    # misheard endings
        ("Glass Lantern (Remix) - Some Artist", ["glass", "lantern"], [8, 40], None),                 # brackets, artist
        ("Kite 4 U", ["kite", "for", "you"], [12, 28, 50], None),                                     # spelling map
        ("Ember Harbor Lamp", ["ember", "harbor", "lamp"], [3, 20, 41], {1: ["ember", "river", "harbor", "lamp"]}),  # gap word
        ("Thistle", ["thistle"], [9, 33], None),
    ]
    for title, tw, pos, edits in spec:
        words = build(tw, pos, edits=edits)
        h = H.find_hooks([dict(t=w["t"], word=w["text"]) for w in words], title)
        if h["kind"] != "title":
            h = dict(kind=None, times=[], confidence=0.0)
        cases.append(dict(title=title, words=words, kind=h["kind"], hooks=[round(float(t), 3) for t in h["times"]],
                          confidence=round(float(h["confidence"]), 2)))
    return cases


def flat(a):
    """Nine significant digits (the weights are tiny numbers: fixed decimals would round them)."""
    return [float(f"{float(x):.9g}") for x in np.asarray(a).ravel()]


def fixtures(work, out):
    work, out = Path(work), Path(out)
    out.mkdir(parents=True, exist_ok=True)
    clip = json.loads((work / "clip.json").read_text())
    base = measure(work, clip["barStarts"])
    harm = base["harm11"].astype("<f4")
    harm.tofile(out / "harm11025.f32")
    C, chroma = cqt_chroma(harm, FINE_HOP)
    # The constant-Q magnitude on that very input, every 8th frame (frames x 252), and the whole chroma at hop 256 (frames x 12).
    C[:, ::8].T.astype("<f4").tofile(out / "cqt_harm_every8.f32")
    chroma.T.astype("<f4").tofile(out / "chroma_harm.f32")
    cases = []
    for c in clip["cases"]:
        r = apply_words(base, c["words"], c["title"])
        cases.append(dict(name=c["name"], title=c["title"], artist=c["artist"], **r))
    env = base["env"]
    f = base["fine"]
    ref = dict(
        clip=clip, harmFrames=int(C.shape[1]), cqtStride=8, harmSamples=int(len(harm)),
        common=dict(duration=base["duration"], barSeconds=base["barSeconds"], bpm=base["bpm"], gridConfidence=base["gridConfidence"],
                    key=base["key"], keyMargin=base["keyMargin"], bars=base["bars"]),
        fine=dict(voc=flat(f["voc"]), harm=flat(f["harm"]), vw=flat(f["vw"]), steps=int(len(f["vw"]))),
        envelope=dict(monoDb=flat(env["monoDb"]), stereoPowerDb=flat(env["stereoPowerDb"]), kWeightedPowerDb=flat(env["kWeightedPowerDb"]),
                      samplePeakRefDb=env["samplePeakRefDb"], recordPowerDb=flat(env["recordPowerDb"])),
        cases=cases, hookCases=hook_cases())
    (out / "reference.json").write_text(json.dumps(ref, separators=(",", ":")))
    total = sum(p.stat().st_size for p in out.iterdir())
    print(f"wrote {out} ({total / 1024:.0f} KB)")


# ---------------------------------------------------------------- local songs

def songs(out_json):
    out_json = Path(out_json)
    bin_dir = out_json.parent / (out_json.stem + ".d")
    bin_dir.mkdir(parents=True, exist_ok=True)
    entries = []
    for folder in SONGS:
        a = json.loads((ANALYSIS_DIR / f"{folder}.json").read_text())
        fz = np.load(ANALYSIS_DIR / f"{folder}.fine.npz")
        raw, y = load_stems(STEMS_DIR / folder)
        env = envelopes(raw, y)
        files = {}
        for name, arr in (("fineVoc", fz["voc"]), ("fineHarm", fz["harm"]), ("fineWeight", fz["vw"]), ("monoDb", env["monoDb"]),
                          ("stereoPowerDb", env["stereoPowerDb"]), ("kWeightedPowerDb", env["kWeightedPowerDb"]),
                          ("recordPowerDb", env["recordPowerDb"])):
            p = bin_dir / f"{folder}.{name}.f32"
            np.asarray(arr, dtype="<f4").tofile(p)
            files[name] = str(p)
        entries.append(dict(
            name=folder, dir=str(STEMS_DIR / folder), lyrics=str(STEMS_DIR / folder / "lyrics.json"), title=a.get("title"), artist=a.get("artist"),
            barStarts=[b["t"] for b in a["bars"]], files=files, samplePeakRefDb=env["samplePeakRefDb"],
            ref=dict(duration=a["duration"], bar=a["bar"], bpm=a["bpm"], gridConfidence=a["gridConfidence"], keyPc=a["keyPc"], keyMode=a["keyMode"],
                     keyConf=a["keyConf"], keyMargin=a.get("keyMargin"), lyricCoverage=a.get("lyricCoverage"), hooks=a["hooks"],
                     hookKind=a.get("hookKind"), hookConfidence=a.get("hookConfidence"),
                     bars=[dict(rms=b["rms"], words=b["words"], vact=b["vact"], voc=b["voc"], harm=b["harm"]) for b in a["bars"]])))
        print(f"  prepared {folder[:30]}", file=sys.stderr, flush=True)
    out_json.write_text(json.dumps(entries))


if __name__ == "__main__":
    if len(sys.argv) >= 4 and sys.argv[1] == "fixtures":
        fixtures(sys.argv[2], sys.argv[3])
    elif len(sys.argv) >= 3 and sys.argv[1] == "songs":
        songs(sys.argv[2])
    else:
        print(__doc__)
        sys.exit(2)
