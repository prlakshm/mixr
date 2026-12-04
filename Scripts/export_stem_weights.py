#!/usr/bin/env python3
"""Export the Spleeter 4stems checkpoint as weight files for Mixr (float16 kernels).

Run with the Spleeter virtualenv (TensorFlow + numpy), nothing is downloaded:

    MODEL_PATH=~/Documents/Mixr/thirdparty/spleeter/pretrained_models \
    ~/Documents/Mixr/thirdparty/spleeter/venv/bin/python3 Scripts/export_stem_weights.py

Output (default `Mixr/Resources/StemSeparation/`):

    StemSeparatorWeights-vocals.bin   little-endian tensors, one after another
    StemSeparatorWeights-drums.bin
    StemSeparatorWeights-bass.bin
    StemSeparatorWeights-other.bin
    StemSeparatorWeights.json         manifest: tensor names, shapes, dtypes,
                                      byte offsets

Nothing is folded or re-laid-out here. Every tensor in a weight file is one
TensorFlow checkpoint variable, written in the checkpoint's own element order
(C order of the TensorFlow shape):

    convolution kernels            [kernelH, kernelW, in,  out]
    transposed-convolution kernels [kernelH, kernelW, out, in ]
    batch-norm gamma, beta, moving_mean, moving_variance  [channels]

Precision. The seven kernels with at least 100,000 elements (99.0 % of all
values) are rounded to float16. Everything smaller (biases, batch-norm
vectors and the six small kernels, 96,711 values per instrument) stays
float32: that costs 0.19 MB per file. On the two 12.5 s clips it was measured
on (one synthetic, one local excerpt of a song) it brought the stems 12 to
16 dB closer to the float32 reference than rounding everything: a rounded
bias or batch-norm scale shifts a whole feature map the same way, while the
rounding of a large kernel averages out. `Scripts/stem_separation_reference.py
confirm` prints the agreement of the files as written;
`--float16-min-elements 0` writes every tensor as float16 instead.

The batch normalisation is folded into a per-channel scale and offset by the
app when it loads the file (`StemSeparatorWeights.swift`); the rendered-PCM
tests check that the folded network equals the unfolded reference.

Two checkpoint variables per instrument are left out because inference never
reads them: the batch normalisation after the sixth encoder convolution (its
output is discarded in `spleeter/model/functions/unet.py`), and `global_step`.
"""

import argparse
import hashlib
import json
import os
import sys

import numpy as np

INSTRUMENTS = ["vocals", "drums", "bass", "other"]
ENCODER_LAYERS = 6
DECODER_LAYERS = 6
MAX_FILE_BYTES = 50 * 1024 * 1024
FLOAT16_MIN_ELEMENTS = 100_000
TENSOR_ALIGNMENT = 4
BATCH_NORM_EPSILON = 1e-3  # tf.keras.layers.BatchNormalization default

MODEL_CONFIG = {
    "name": "spleeter:4stems-16kHz",
    "sampleRate": 44100,
    "frameLength": 4096,
    "frameStep": 1024,
    "segmentFrames": 512,
    "frequencyBins": 1536,
    "channels": 2,
    "separationExponent": 2,
    "maskExtension": "zeros",
    "maskEpsilon": 1e-10,
    "windowCompensation": 2.0 / 3.0,
    "activation": "ELU",
    "batchNormEpsilon": BATCH_NORM_EPSILON,
}


def default_checkpoint_prefix():
    root = os.environ.get(
        "MODEL_PATH",
        os.path.expanduser("~/Documents/Mixr/thirdparty/spleeter/pretrained_models"),
    )
    return os.path.join(os.path.expanduser(root), "4stems", "model")


def _layer_name(prefix, index):
    """Keras default layer names: `conv2d`, `conv2d_1`, `conv2d_2`, ..."""
    return prefix if index == 0 else "%s_%d" % (prefix, index)


def instrument_tensor_names(instrument_index):
    """Ordered (name in the app, TensorFlow variable, layout) for one U-Net.

    Layers are created instrument by instrument in `apply_unet`, so the
    k-th instrument owns conv2d[7k .. 7k+6], conv2d_transpose[6k .. 6k+5]
    and batch_normalization[12k .. 12k+11].
    """
    k = instrument_index
    names = []

    def batch_norm(app_prefix, bn_index):
        bn = _layer_name("batch_normalization", bn_index)
        for app, tf_name in (
            ("gamma", "gamma"),
            ("beta", "beta"),
            ("mean", "moving_mean"),
            ("variance", "moving_variance"),
        ):
            names.append(("%s.bn.%s" % (app_prefix, app), "%s/%s" % (bn, tf_name), "C"))

    for i in range(1, ENCODER_LAYERS + 1):
        conv = _layer_name("conv2d", 7 * k + i - 1)
        names.append(("enc%d.kernel" % i, conv + "/kernel", "HWIO"))
        names.append(("enc%d.bias" % i, conv + "/bias", "C"))
        if i < ENCODER_LAYERS:  # the sixth encoder batch norm is never read
            batch_norm("enc%d" % i, 12 * k + i - 1)
    for j in range(1, DECODER_LAYERS + 1):
        deconv = _layer_name("conv2d_transpose", 6 * k + j - 1)
        names.append(("dec%d.kernel" % j, deconv + "/kernel", "HWOI"))
        names.append(("dec%d.bias" % j, deconv + "/bias", "C"))
        batch_norm("dec%d" % j, 12 * k + ENCODER_LAYERS + j - 1)
    final = _layer_name("conv2d", 7 * k + 6)
    names.append(("out.kernel", final + "/kernel", "HWIO"))
    names.append(("out.bias", final + "/bias", "C"))
    return names


def unused_variables(instrument_index):
    bn = _layer_name("batch_normalization", 12 * instrument_index + ENCODER_LAYERS - 1)
    return ["%s/%s" % (bn, s) for s in ("gamma", "beta", "moving_mean", "moving_variance")]


def weight_file_name(instrument):
    return "StemSeparatorWeights-%s.bin" % instrument


MANIFEST_NAME = "StemSeparatorWeights.json"


def export(checkpoint_prefix, out_dir, float16_min_elements=FLOAT16_MIN_ELEMENTS):
    os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")
    import tensorflow as tf

    reader = tf.train.load_checkpoint(checkpoint_prefix)
    available = {name: shape for name, shape in tf.train.list_variables(checkpoint_prefix)}
    os.makedirs(out_dir, exist_ok=True)

    used = set()
    manifest = {
        "format": "mixr.stem-weights.v1",
        "model": MODEL_CONFIG,
        "byteOrder": "little",
        "float16MinimumElements": float16_min_elements,
        "source": "TensorFlow checkpoint 4stems/model (Deezer Spleeter, MIT licence)",
        "instruments": [],
    }
    worst = {"relative": 0.0, "absolute": 0.0}
    counts = {"float16": 0, "float32": 0}
    for k, instrument in enumerate(INSTRUMENTS):
        blob = bytearray()
        tensors = []
        for app_name, tf_name, layout in instrument_tensor_names(k):
            if tf_name not in available:
                raise SystemExit("checkpoint has no variable %s" % tf_name)
            value = reader.get_tensor(tf_name)
            if value.dtype != np.float32:
                raise SystemExit("%s is %s, expected float32" % (tf_name, value.dtype))
            dtype = "float16" if value.size >= float16_min_elements else "float32"
            if dtype == "float16":
                stored = value.astype("<f2")
                if not np.all(np.isfinite(stored)):
                    raise SystemExit("%s does not fit float16" % tf_name)
                back = stored.astype(np.float64)
                exact = value.astype(np.float64)
                worst["absolute"] = max(worst["absolute"], float(np.abs(back - exact).max()))
                energy = float((exact ** 2).sum())
                if energy > 0:
                    worst["relative"] = max(
                        worst["relative"], float(np.sqrt(((back - exact) ** 2).sum() / energy))
                    )
            else:
                stored = value.astype("<f4")
            blob += b"\0" * (-len(blob) % TENSOR_ALIGNMENT)
            tensors.append(
                {
                    "name": app_name,
                    "source": tf_name,
                    "layout": layout,
                    "dtype": dtype,
                    "shape": [int(d) for d in value.shape],
                    "offset": len(blob),
                    "count": int(value.size),
                }
            )
            blob += stored.tobytes(order="C")
            counts[dtype] += int(value.size)
            used.add(tf_name)
        if len(blob) >= MAX_FILE_BYTES:
            raise SystemExit("%s is %d bytes, over the 50 MB limit" % (instrument, len(blob)))
        path = os.path.join(out_dir, weight_file_name(instrument))
        with open(path, "wb") as handle:
            handle.write(blob)
        manifest["instruments"].append(
            {
                "name": instrument,
                "file": weight_file_name(instrument),
                "byteCount": len(blob),
                "sha256": hashlib.sha256(bytes(blob)).hexdigest(),
                "tensors": tensors,
                "unusedCheckpointVariables": unused_variables(k),
            }
        )
        print("%-6s %s  %d bytes (%.2f MB), %d tensors" % (
            instrument, path, len(blob), len(blob) / 1e6, len(tensors)))

    expected_unused = {"global_step"}
    for k in range(len(INSTRUMENTS)):
        expected_unused.update(unused_variables(k))
    leftover = set(available) - used
    if leftover != expected_unused:
        raise SystemExit(
            "unexpected checkpoint coverage: not exported %s" % sorted(leftover ^ expected_unused)
        )

    with open(os.path.join(out_dir, MANIFEST_NAME), "w") as handle:
        json.dump(manifest, handle, indent=1, sort_keys=True)
        handle.write("\n")
    print("manifest", os.path.join(out_dir, MANIFEST_NAME))
    total = counts["float16"] + counts["float32"]
    print(
        "float16: %d values (%.2f %%), float32: %d values" % (
            counts["float16"], 100.0 * counts["float16"] / total, counts["float32"])
    )
    print(
        "float16 rounding: worst tensor relative RMS error %.3g, worst absolute error %.3g"
        % (worst["relative"], worst["absolute"])
    )
    verify(checkpoint_prefix, out_dir)


def load_exported(out_dir):
    """Reads the exported files back: {instrument: {name: array as stored}}."""
    with open(os.path.join(out_dir, MANIFEST_NAME)) as handle:
        manifest = json.load(handle)
    weights = {}
    for entry in manifest["instruments"]:
        with open(os.path.join(out_dir, entry["file"]), "rb") as handle:
            blob = handle.read()
        if len(blob) != entry["byteCount"]:
            raise SystemExit("%s: size differs from the manifest" % entry["file"])
        if hashlib.sha256(blob).hexdigest() != entry["sha256"]:
            raise SystemExit("%s: sha256 differs from the manifest" % entry["file"])
        tensors = {}
        for t in entry["tensors"]:
            code = {"float16": "<f2", "float32": "<f4"}[t["dtype"]]
            flat = np.frombuffer(blob, dtype=code, count=t["count"], offset=t["offset"])
            tensors[t["name"]] = flat.reshape(t["shape"])
        weights[entry["name"]] = tensors
    return manifest, weights


def verify(checkpoint_prefix, out_dir):
    """Re-reads the written files and compares every tensor to the checkpoint."""
    os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")
    import tensorflow as tf

    reader = tf.train.load_checkpoint(checkpoint_prefix)
    manifest, weights = load_exported(out_dir)
    checked = 0
    for k, instrument in enumerate(INSTRUMENTS):
        entry = manifest["instruments"][k]
        if entry["name"] != instrument:
            raise SystemExit("manifest instrument order differs")
        end = 0
        for t in entry["tensors"]:
            if t["offset"] != end + (-end % TENSOR_ALIGNMENT):
                raise SystemExit("%s/%s: unexpected offset" % (instrument, t["name"]))
            width = {"float16": 2, "float32": 4}[t["dtype"]]
            end = t["offset"] + width * t["count"]
            original = reader.get_tensor(t["source"])
            stored = weights[instrument][t["name"]]
            if list(original.shape) != t["shape"]:
                raise SystemExit("%s: shape differs from the checkpoint" % t["source"])
            expected = original.astype(np.float16) if t["dtype"] == "float16" else original
            if stored.dtype != expected.dtype or not np.array_equal(stored, expected):
                raise SystemExit("%s: stored values differ from the checkpoint" % t["source"])
            checked += 1
        if end != entry["byteCount"]:
            raise SystemExit("%s: trailing bytes" % instrument)
    print("verified %d tensors against the checkpoint (float32 bit-exact, float16 = rounded float32)" % checked)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    here = os.path.dirname(os.path.abspath(__file__))
    parser.add_argument("--checkpoint", default=default_checkpoint_prefix())
    parser.add_argument(
        "--out", default=os.path.join(here, "..", "Mixr", "Resources", "StemSeparation")
    )
    parser.add_argument(
        "--float16-min-elements",
        type=int,
        default=FLOAT16_MIN_ELEMENTS,
        help="tensors with at least this many elements are stored as float16 (0: all)",
    )
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()
    out_dir = os.path.abspath(args.out)
    if args.verify_only:
        verify(args.checkpoint, out_dir)
    else:
        export(args.checkpoint, out_dir, args.float16_min_elements)
    return 0


if __name__ == "__main__":
    sys.exit(main())
