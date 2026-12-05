#!/usr/bin/env python3
"""Export compact, lyric-free parity fixtures for the Swift mashup planner (MashupPlanner.swift).

The Python engine in portfolio-engine/work/auto1 is the source of truth: round 9 plus the Dec 1 ending fixes
(rules 25-28) and the Dec 2 automatic picker (rules 29-34). This script turns its analysis inputs (work/an/*.json,
the fine-chroma caches, the word timestamps and the stems) and its automatic plans (work/auto1/out/*.json) into
Codable JSON the Swift tests read.

What the fixtures carry, and what they never carry:
  * Word TIMESTAMPS only, plus one boolean per word: "this word closes a line" (the engine's own test,
    `word.strip()[-1:] in ".,?!"`). No word text is written anywhere: lyrics are copyrighted.
  * Per-song measurements the planner needs: bars, fine chroma, a 10 ms vocal level envelope, a 10 ms level
    envelope of the whole record (all four stems summed, for rule 34's record stops) and a vocal timbre summary.
    These are measurements, not audio; no audio is written.
  * Plans with `turn_text` (lyrics) removed.

Two sets are produced from the same script:
  * MashupAuto1: code auto1, analysis work/an, htdemucs_ft stems, plans work/auto1/out (the defaults).
  * MashupAuto2, the phone-ready set: code free-stack, analysis work/an-m-sp-cqt0-g, Spleeter stems, plans
    work/free-stack/out-m-c, with MIXR_LEAD=first MIXR_CHROMA=cqt0 in the environment, `--no-approved` (the
    hand-set round-9 plans were made on other analyses and do not line up), PYTHONPATH=<engine>/work/pylib:
    <engine>/work/free-stack. Song files also carry the optional measured fields the analysis has (keyMargin, title,
    artist, hookKind, hookConfidence, phase). See the second usage block.

usage (from the repo root, with the portfolio-engine venv):
  PYTHONPATH=<engine>/work/pylib:<engine>/work/auto1 \
    <venv>/bin/python3 Scripts/export_mashup_fixtures.py songs [--engine DIR] [--stems DIR] [--out DIR]
  ...                Scripts/export_mashup_fixtures.py pairs [--engine DIR] [--stems DIR] [--out DIR]
  MashupAuto2 (add --analysis DIR --plans DIR --code free-stack --no-approved to both commands):
    MIXR_LEAD=first MIXR_CHROMA=cqt0 PYTHONPATH=<engine>/work/pylib:<engine>/work/free-stack <venv>/bin/python3 \\
      Scripts/export_mashup_fixtures.py songs --code free-stack --analysis <engine>/work/an-m-sp-cqt0-g \\
      --stems /Users/pranavi/Documents/Mixr/Stems/spleeter --out DevTests/Fixtures/MashupAuto2

`pairs` writes one fixture per pair: the automatic plan auto1 rendered (out/*.json), the picker's own notes from
auto_job (lead_because, tempo_because, key_because, switch_because, weak_match, ...), the ending measurements
(record stop span, seconds the singer is in front after it, the cut time, where the line in progress ends) computed
with auto1's own shape.py functions, and, for the four pairs that once shipped hand-set, the approved plan
(work/round9/out) for a closeness report only.
"""
import argparse
import base64
import json
import sys
from pathlib import Path

import numpy as np

ENGINE = Path("/Users/pranavi/Documents/Mixr/portfolio-engine")
CODE = "auto1"
STEMS = Path("/Users/pranavi/Documents/Mixr/Stems/htdemucs_ft")
ANALYSIS = None   # default ENGINE/work/an
PLANS = None      # default ENGINE/work/CODE/out
APPROVED = True   # False: write `approved: null` for every pair
SR = 44100
HOP = 0.01
STEM_NAMES = ("vocals", "drums", "bass", "other")

# (fixture name, auto1 output name (lead-x-guest), song A, song B, approved hand-set round-9 output or None)
PAIRS = [
    ("baby-x-oops", "britney-baby-one-more-time-x-britney-oops-i-did-it-again",
     "britney-baby-one-more-time", "britney-oops-i-did-it-again", "baby-x-oops"),
    ("cut-x-stupid", "cut-to-the-feeling-x-olivia-stupid-song", "Cut To The Feeling", "olivia-stupid-song", "cut-x-stupid"),
    ("levitating-x-blinding-lights", "levitating-x-blinding-lights", "Levitating", "Blinding Lights", "levitating-x-blinding-lights"),
    ("levitating-x-watermelon-sugar", "levitating-x-watermelon-sugar---harry-styles",
     "Levitating", "Watermelon Sugar - Harry Styles", "levitating-x-watermelon-sugar"),
    ("heat-waves-x-good-4-u", "heat-waves-x-good-4-u", "Heat Waves", "good 4 u", None),
    ("paramore-x-tatu", "paramore-all-i-wanted-x-tatu-all-the-things-she-said",
     "paramore-all-i-wanted", "tatu-all-the-things-she-said", None),
]
# The approved Levitating x Watermelon render was planned on an older analysis and transcript (work/an-round7,
# lyrics.base.json); its block numbers do not line up with the current analysis the automatic path uses.
APPROVED_ON_OTHER_ANALYSIS = {"levitating-x-watermelon-sugar"}


def slug(name):
    return name.lower().replace(" ", "-")


def analysis_dir():
    return Path(ANALYSIS) if ANALYSIS else ENGINE / "work" / "an"


def plans_dir():
    return Path(PLANS) if PLANS else ENGINE / "work" / CODE / "out"


def engine_modules():
    sys.path.insert(0, str(ENGINE / "work" / CODE))
    import engine as E
    import mashup as M
    import shape as S
    E.STEMS = STEMS
    M.AN_OVERRIDE.clear()
    S.LYRICS.clear()  # the automatic path analyses fresh: current analysis, current transcript
    return E, M, S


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


def timbre(y, labels, starts, per, bars):
    """mashup.voice_distance's timbre(): MFCC mean/std of the louder half of the first 24 chorus bars."""
    import librosa
    idx = [i for k, l in enumerate(labels) if l in ("chorus", "final") for i in range(starts[k], starts[k] + 4 * per)][:24]
    if not idx:
        return None
    seg = np.concatenate([y[int(bars[i]["t"] * SR): int((bars[i]["t"] + bars[i]["dur"]) * SR)] for i in idx])[::2]
    mf = librosa.feature.mfcc(y=seg, sr=SR // 2, n_mfcc=20)
    rms = librosa.feature.rms(y=seg)[0]
    mf = mf[:, (rms > np.percentile(rms, 50))[: mf.shape[1]]]
    return dict(mean=[float(v) for v in mf.mean(1)], std=[float(v) for v in mf.std(1)])


def export_song(folder, out):
    import soundfile as sf
    E, M, S = engine_modules()
    an = analysis_dir()
    a = json.loads((an / f"{folder}.json").read_text())
    words = S.words(folder) if hasattr(S, "words") else json.loads((STEMS / folder / "lyrics.json").read_text())["words"]
    fine = np.load(an / f"{folder}.fine.npz")
    audio = {k: sf.read(STEMS / folder / f"{k}.wav", dtype="float32", always_2d=True)[0] for k in STEM_NAMES}
    v = audio["vocals"]
    mono = v.mean(1)
    h = int(HOP * SR)
    mono_db = 20 * np.log10(np.sqrt((frames(mono, h).astype(np.float64) ** 2).mean(1)) + 1e-9)
    nf = len(v) // h
    stereo_pow = (v[: nf * h].reshape(nf, h * v.shape[1]).astype(np.float64) ** 2).mean(1)
    kw_pow = (frames(k_weight(mono), h) ** 2).mean(1)
    peak_ref = float(np.percentile(20 * np.log10(np.abs(mono[::h]) + 1e-9), 95))
    # The whole record, as shape.record_stop hears it: every stem's mono sum.
    mix = sum(audio[k].mean(1) for k in STEM_NAMES)
    mix_pow = (frames(mix, h).astype(np.float64) ** 2).mean(1)
    # Sections (for the timbre's chorus bars) exactly as the engine derives them.
    E.CACHE.clear()
    x = M.analysed(str(an), folder)
    tim = timbre(mono, x["labels"], [x["starts"][k] for k in x["body"]], x["per"], a["bars"])
    bars = [dict(t=b["t"], dur=b["dur"], rms=b["rms"], words=b["words"], vact=b.get("vact", 0.0), voc=b["voc"], harm=b["harm"])
            for b in a["bars"]]
    d = dict(
        schema=2,
        id=folder,
        provenance=dict(
            analysis=f"work/{an.name}/{folder}.json",
            transcript="lyrics.json (timestamps only; text stripped)",
            stems=f"{STEMS.name} stems (10 ms level envelopes + timbre summary only; no audio)",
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
        recordLevel=dict(hop=HOP, frames=int(len(mix_pow)), powerDb=b64_centi_db(10 * np.log10(mix_pow + 1e-20))),
        vocalTimbre=tim,
    )
    # Optional fields the on-device analysis adds; absent in the auto1 analysis, so Auto1 is regenerated unchanged.
    for k in ("keyMargin", "title", "artist", "hookKind", "hookConfidence", "phase"):
        if a.get(k) is not None:
            d[k] = a[k]
    (out / f"{slug(folder)}.song.json").write_text(json.dumps(d, separators=(",", ":")))
    print("song", folder, f"{(out / f'{slug(folder)}.song.json').stat().st_size / 1024:.0f} KB", flush=True)


def strip(meta):
    """A plan with no lyric text, and only the fields the parity tests read."""
    if meta is None:
        return None
    keep = ("style", "plan", "semis", "lead_semis", "lead", "guest", "bpm", "bar", "rates", "guest_share", "sections",
            "clashes", "conf", "grid", "guest_labels", "approved_layout", "report", "auto", "ending_measures")
    d = {k: meta[k] for k in keep if k in meta}
    return json.loads(json.dumps(d, default=float))


def ending_measures(E, M, S, an, meta):
    """The new ending rules' inputs, measured with auto1's own functions on the plan auto1 rendered."""
    lead = M.analysed(an, meta["lead"])
    s = lead["s"]
    bar = 240.0 / meta["bpm"]
    rate = s.bar * lead["per"] / bar
    n = len(meta["sections"])
    src0 = s.t(M.bar_of(lead, 0))
    src_end = src0 + 4 * n * bar * rate
    assert abs(src_end - meta["report"]["end_src"][0]) < 0.006, (src_end, meta["report"]["end_src"])
    lab0 = lead["labels"]
    fin0 = next((k for k in range(n) if lab0[k] == "final"), None)
    stop = S.record_stop(s, s.t(M.bar_of(lead, fin0)), src_end) if fin0 is not None else None
    front = S.in_front_after(s, stop[1]) if stop else None
    t0 = M.INTRO * bar
    t_cut = t0 + (sum(stop) / 2 - src0) / rate if stop and front < 2.0 else None
    through = S.line_through(meta["lead"], src_end, 2 * bar * rate, voice=s.audio["vocals"])
    return dict(final_block=fin0, record_stop=list(stop) if stop else None, in_front_after=front, t_cut=t_cut,
                line_through=through, last_voice=S.last_voice(s.audio["vocals"].T, len(s.audio["vocals"]) / SR))


def export_pairs(out):
    E, M, S = engine_modules()
    an = str(analysis_dir())
    for name, auto_name, a, b, approved in PAIRS:
        meta = json.loads((plans_dir() / f"{auto_name}.json").read_text())
        E.CACHE.clear()
        job = M.auto_job(an, a, b)
        for k in ("lead", "guest", "bpm", "style", "semis", "lead_semis"):
            assert job[k] == meta[k], (name, k, job[k], meta[k])
        auto = dict(job["auto"])
        auto.update({k: job.get(k) for k in ("a_turn", "chorus_only", "early_layer", "b_start")})
        meta["auto"] = auto
        meta["ending_measures"] = ending_measures(E, M, S, an, meta)
        old = json.loads((ENGINE / "work" / "round9" / "out" / f"{approved}.json").read_text()) if approved and APPROVED else None
        d = dict(schema=2, name=name, songs=[slug(a), slug(b)], python=strip(meta), approved=strip(old),
                 approvedOnOtherAnalysis=name in APPROVED_ON_OTHER_ANALYSIS)
        text = json.dumps(d, indent=1, default=float)
        assert "turn_text" not in text and '"word"' not in text
        (out / f"{name}.pair.json").write_text(text)
        em = meta["ending_measures"]
        print("pair", name, meta["report"]["ending"], "voice_fades", meta["report"].get("voice_fades"),
              "stop", em["record_stop"], "front", em["in_front_after"], "cut", em["t_cut"], "through", em["line_through"], flush=True)


def main():
    global ENGINE, STEMS, CODE, ANALYSIS, PLANS, APPROVED
    ap = argparse.ArgumentParser()
    ap.add_argument("cmd", choices=["songs", "pairs"])
    ap.add_argument("--engine", default=str(ENGINE))
    ap.add_argument("--code", default=CODE, help="engine folder under work/ (the Python source of truth)")
    ap.add_argument("--stems", default=str(STEMS), help="htdemucs_ft stem folders (four stems + lyrics.json per song)")
    ap.add_argument("--analysis", help="folder of <song>.json + <song>.fine.npz (default <engine>/work/an)")
    ap.add_argument("--plans", help="folder of the plans the engine rendered (default <engine>/work/<code>/out)")
    ap.add_argument("--no-approved", action="store_true", help="write approved: null (hand-set plans do not line up)")
    ap.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "DevTests/Fixtures/MashupAuto1"))
    ap.add_argument("--only", nargs="*")
    args = ap.parse_args()
    ENGINE, STEMS, CODE = Path(args.engine), Path(args.stems), args.code
    ANALYSIS, PLANS, APPROVED = args.analysis, args.plans, not args.no_approved
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    if args.cmd == "songs":
        songs = sorted({s for _, _, a, b, _ in PAIRS for s in (a, b)})
        for f in args.only or songs:
            export_song(f, out)
    else:
        export_pairs(out)


if __name__ == "__main__":
    main()
