#!/usr/bin/env python3
"""Python reference for Mixr's on-device stem separator, and its fixtures.

Spleeter `4stems-16kHz` (Deezer, MIT) written out step by step with plain
numpy for the signal path and bare `tf.nn` operations for the four U-Nets,
reading the weights either from the TensorFlow checkpoint or from the weight
files the app ships (`Scripts/export_stem_weights.py`).

Run with the Spleeter virtualenv; nothing is downloaded:

    ~/Documents/Mixr/thirdparty/spleeter/venv/bin/python3 \
        Scripts/stem_separation_reference.py confirm --input some.wav

(`MODEL_PATH` defaults to ~/Documents/Mixr/thirdparty/spleeter/pretrained_models.)

Commands:

    confirm   Separates one 44.1 kHz stereo WAV with `spleeter.Separator` and
              with this file's standalone pipeline, and prints how closely
              they agree (the fixtures are worthless unless they do). Also
              reports folded against unfolded batch norm and what rounding
              the large kernels to float16 costs.
    fixtures  Runs `confirm` first and refuses to continue on a mismatch,
              then writes the fixtures used by `DevTests/StemSeparatorTests.swift`.
    padding   Prints TensorFlow's SAME padding for the three layer shapes the
              network uses, proved against explicit padding.

`Scripts/run_stem_tests.sh --fixtures` drives `fixtures` with the deterministic
synthetic clip that the Swift test harness generates. One clip per process:
a second `Separator.separate()` call returns the first clip again.
"""

import argparse
import hashlib
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import export_stem_weights as weights_export  # noqa: E402

INSTRUMENTS = weights_export.INSTRUMENTS
SAMPLE_RATE = 44100
FRAME_LENGTH = 4096
FRAME_STEP = 1024
SEGMENT_FRAMES = 512  # "T"
FREQUENCY_BINS = 1536  # "F"
STFT_BINS = FRAME_LENGTH // 2 + 1
SEPARATION_EXPONENT = 2
MASK_EPSILON = 1e-10  # EstimatorSpecBuilder.EPSILON
WINDOW_COMPENSATION = 2.0 / 3.0  # EstimatorSpecBuilder.WINDOW_COMPENSATION_FACTOR
BATCH_NORM_EPSILON = weights_export.BATCH_NORM_EPSILON

_tf = None


def tf():
    global _tf
    if _tf is None:
        os.environ.setdefault("TF_CPP_MIN_LOG_LEVEL", "2")
        import tensorflow

        _tf = tensorflow
    return _tf


# --------------------------------------------------------------------------
# Weights
# --------------------------------------------------------------------------


def checkpoint_weights(prefix=None):
    """{instrument: {name: float32 array}} straight from the checkpoint."""
    prefix = prefix or weights_export.default_checkpoint_prefix()
    reader = tf().train.load_checkpoint(prefix)
    out = {}
    for k, instrument in enumerate(INSTRUMENTS):
        out[instrument] = {
            name: reader.get_tensor(source)
            for name, source, _ in weights_export.instrument_tensor_names(k)
        }
    return out


def exported_weights(directory):
    """The app's weight files, widened to float32 where they are float16."""
    _, stored = weights_export.load_exported(directory)
    return {
        instrument: {name: value.astype(np.float32) for name, value in tensors.items()}
        for instrument, tensors in stored.items()
    }


# --------------------------------------------------------------------------
# U-Net (spleeter/model/functions/unet.py, inference)
# --------------------------------------------------------------------------


def folded_batch_norm(gamma, beta, mean, variance, epsilon=BATCH_NORM_EPSILON):
    """Per-channel scale and offset equal to inference batch normalisation."""
    scale = gamma.astype(np.float64) / np.sqrt(variance.astype(np.float64) + epsilon)
    offset = beta.astype(np.float64) - mean.astype(np.float64) * scale
    return scale.astype(np.float32), offset.astype(np.float32)


def _batch_norm(x, w, prefix, folded):
    gamma, beta = w[prefix + ".bn.gamma"], w[prefix + ".bn.beta"]
    mean, variance = w[prefix + ".bn.mean"], w[prefix + ".bn.variance"]
    if folded:
        scale, offset = folded_batch_norm(gamma, beta, mean, variance)
        return x * scale + offset
    return tf().nn.batch_normalization(x, mean, variance, beta, gamma, BATCH_NORM_EPSILON)


def unet(spectrogram, w, folded=False):
    """One instrument. `spectrogram` is [batch, frames, bins, 2] float32.

    Returns the estimated magnitude spectrogram (sigmoid mask times input).
    Encoder: 5x5 stride-2 SAME convolution, batch norm, ELU. The decoder
    reads the raw convolution outputs (before batch norm and ELU) as skips,
    and starts from the raw sixth convolution. Decoder: 5x5 stride-2 SAME
    transposed convolution, ELU, batch norm (dropout is the identity in
    inference), concatenated after the skip.
    """
    t = tf()
    x = t.convert_to_tensor(spectrogram, dtype=t.float32)
    skips = []
    h = x
    for i in range(1, 7):
        conv = t.nn.conv2d(h, w["enc%d.kernel" % i], strides=2, padding="SAME")
        conv = t.nn.bias_add(conv, w["enc%d.bias" % i])
        skips.append(conv)
        if i < 6:
            h = t.nn.elu(_batch_norm(conv, w, "enc%d" % i, folded))
    h = skips[5]
    for j in range(1, 7):
        kernel = w["dec%d.kernel" % j]
        shape = [h.shape[0], 2 * h.shape[1], 2 * h.shape[2], kernel.shape[2]]
        up = t.nn.conv2d_transpose(h, kernel, shape, strides=2, padding="SAME")
        up = t.nn.bias_add(up, w["dec%d.bias" % j])
        up = _batch_norm(t.nn.elu(up), w, "dec%d" % j, folded)
        h = t.concat([skips[5 - j], up], axis=-1) if j < 6 else up
    logits = t.nn.conv2d(h, w["out.kernel"], strides=1, padding="SAME", dilations=2)
    mask = t.sigmoid(t.nn.bias_add(logits, w["out.bias"]))
    return (mask * x).numpy()


# --------------------------------------------------------------------------
# Signal path (spleeter/model/__init__.py, EstimatorSpecBuilder, predict mode)
# --------------------------------------------------------------------------


def hann_window():
    """tf.signal.hann_window(4096, periodic=True)."""
    n = np.arange(FRAME_LENGTH, dtype=np.float64)
    return (0.5 - 0.5 * np.cos(2.0 * np.pi * n / FRAME_LENGTH)).astype(np.float32)


def frame_count(sample_count):
    """Frames of tf.signal.stft(pad_end=True) after the leading zero frame."""
    return -(-(sample_count + FRAME_LENGTH) // FRAME_STEP)


def stft(waveform):
    """[samples, 2] float32 -> [frames, 2049, 2] complex64.

    One frame of zeros goes in front of the audio, the tail is zero padded
    so that every hop starts a frame (`pad_end=True`), each frame gets the
    periodic Hann window and a 4096-point real FFT.
    """
    samples = waveform.shape[0]
    frames = frame_count(samples)
    padded = np.zeros(((frames - 1) * FRAME_STEP + FRAME_LENGTH, waveform.shape[1]), np.float32)
    padded[FRAME_LENGTH:FRAME_LENGTH + samples] = waveform
    index = np.arange(FRAME_LENGTH)[None, :] + FRAME_STEP * np.arange(frames)[:, None]
    framed = padded[index] * hann_window()[None, :, None]
    return np.fft.rfft(framed, axis=1).astype(np.complex64)


def inverse_stft(spectrum, samples):
    """[frames, 2049, 2] complex -> [samples, 2] float32.

    Inverse FFT, the same Hann window again, overlap-add, times 2/3 (four
    overlapping squared Hann windows sum to 3/2), then drop the leading
    frame of padding and everything after the input length.
    """
    frames = spectrum.shape[0]
    real = np.fft.irfft(spectrum, n=FRAME_LENGTH, axis=1) * hann_window()[None, :, None]
    out = np.zeros(((frames - 1) * FRAME_STEP + FRAME_LENGTH, spectrum.shape[2]), np.float64)
    for i in range(frames):
        out[i * FRAME_STEP:i * FRAME_STEP + FRAME_LENGTH] += real[i]
    out *= WINDOW_COMPENSATION
    return out[FRAME_LENGTH:FRAME_LENGTH + samples].astype(np.float32)


def segment_magnitudes(spectrum):
    """pad_and_partition + abs + keep the first F bins: [segments, T, F, 2]."""
    frames = spectrum.shape[0]
    pad = (-frames) % SEGMENT_FRAMES
    magnitude = np.abs(spectrum[:, :FREQUENCY_BINS, :]).astype(np.float32)
    magnitude = np.concatenate([magnitude, np.zeros((pad,) + magnitude.shape[1:], np.float32)])
    return magnitude.reshape(-1, SEGMENT_FRAMES, FREQUENCY_BINS, magnitude.shape[-1])


def ratio_masks(estimates):
    """{instrument: [frames, F, 2]} -> masks [frames, 2049, 2] (zeros above F)."""
    total = np.zeros_like(next(iter(estimates.values())))
    for instrument in INSTRUMENTS:
        total = total + estimates[instrument] ** SEPARATION_EXPONENT
    total = total + np.float32(MASK_EPSILON)
    masks = {}
    for instrument in INSTRUMENTS:
        mask = (
            estimates[instrument] ** SEPARATION_EXPONENT
            + np.float32(MASK_EPSILON / len(INSTRUMENTS))
        ) / total
        extension = np.zeros((mask.shape[0], STFT_BINS - FREQUENCY_BINS, mask.shape[2]), np.float32)
        masks[instrument] = np.concatenate([mask, extension], axis=1)
    return masks


def separate(waveform, weights, folded=False):
    """The whole reference pipeline: {instrument: [samples, 2] float32}."""
    spectrum = stft(waveform)
    frames = spectrum.shape[0]
    segments = segment_magnitudes(spectrum)
    estimates = {}
    for instrument in INSTRUMENTS:
        parts = [unet(segment[None], weights[instrument], folded)[0] for segment in segments]
        estimates[instrument] = np.concatenate(parts)[:frames]
    masks = ratio_masks(estimates)
    return {
        instrument: inverse_stft(masks[instrument] * spectrum, waveform.shape[0])
        for instrument in INSTRUMENTS
    }


def spleeter_separator(waveform):
    """What the app has to match: spleeter.separator.Separator.separate()."""
    os.environ.setdefault(
        "MODEL_PATH", os.path.expanduser("~/Documents/Mixr/thirdparty/spleeter/pretrained_models")
    )
    from spleeter.separator import Separator

    separator = Separator("spleeter:4stems-16kHz", multiprocess=False)
    return separator.separate(waveform)  # one clip per process


# --------------------------------------------------------------------------
# Measurements
# --------------------------------------------------------------------------


def signal_to_difference_db(reference, estimate):
    reference = np.asarray(reference, np.float64)
    difference = reference - np.asarray(estimate, np.float64)
    signal = float((reference ** 2).sum())
    noise = float((difference ** 2).sum())
    if noise == 0:
        return float("inf")
    if signal == 0:
        return float("-inf")
    return 10.0 * np.log10(signal / noise)


def read_wav(path):
    import soundfile

    data, rate = soundfile.read(path, always_2d=True, dtype="float32")
    if rate != SAMPLE_RATE or data.shape[1] != 2:
        raise SystemExit("%s: need 44.1 kHz stereo, got %d Hz, %d channels" % (path, rate, data.shape[1]))
    return data


def sha256_of_int16(waveform):
    pcm = np.clip(np.rint(waveform.astype(np.float64) * 32768.0), -32768, 32767).astype("<i2")
    return hashlib.sha256(pcm.tobytes()).hexdigest()


def padding_report():
    """TensorFlow's SAME padding for the network's three layer shapes."""
    t = tf()
    rng = np.random.RandomState(7)
    lines = []

    x = rng.randn(1, 8, 12, 3).astype(np.float32)
    kernel = rng.randn(5, 5, 3, 4).astype(np.float32)
    same = t.nn.conv2d(x, kernel, strides=2, padding="SAME").numpy()
    explicit = t.nn.conv2d(
        t.pad(x, [[0, 0], [1, 2], [1, 2], [0, 0]]), kernel, strides=2, padding="VALID"
    ).numpy()
    lines.append(("5x5 stride-2 SAME convolution, even input == pad 1 before, 2 after",
                  float(np.abs(same - explicit).max())))

    x = rng.randn(1, 4, 6, 4).astype(np.float32)
    kernel = rng.randn(5, 5, 3, 4).astype(np.float32)  # [h, w, out, in]
    same = t.nn.conv2d_transpose(x, kernel, [1, 8, 12, 3], strides=2, padding="SAME").numpy()
    full = t.nn.conv2d_transpose(x, kernel, [1, 11, 15, 3], strides=2, padding="VALID").numpy()
    lines.append(("5x5 stride-2 SAME transposed convolution == full output cropped 1 before, 2 after",
                  float(np.abs(same - full[:, 1:9, 1:13, :]).max())))

    x = rng.randn(1, 8, 12, 1).astype(np.float32)
    kernel = rng.randn(4, 4, 1, 2).astype(np.float32)
    same = t.nn.conv2d(x, kernel, strides=1, padding="SAME", dilations=2).numpy()
    explicit = t.nn.conv2d(
        t.pad(x, [[0, 0], [3, 3], [3, 3], [0, 0]]), kernel, strides=1, padding="VALID", dilations=2
    ).numpy()
    lines.append(("4x4 dilation-2 SAME convolution == pad 3 before, 3 after",
                  float(np.abs(same - explicit).max())))
    return lines


def confirm(waveform, export_dir, quiet=False):
    """Separator against the standalone pipeline.

    Returns (numbers, Separator stems, standalone stems with the app's weights).
    """
    def say(*args):
        if not quiet:
            print(*args, flush=True)

    # The eager standalone runs go first: Separator's estimator leaves a
    # finalised graph as the thread's default once it has predicted.
    float32_weights = checkpoint_weights()
    standalone = separate(waveform, float32_weights, folded=False)
    folded = separate(waveform, float32_weights, folded=True)
    shipped = separate(waveform, exported_weights(export_dir), folded=False)
    reference = spleeter_separator(waveform)

    report = {
        "standaloneVsSeparatorDB": {},
        "foldedVsUnfoldedDB": {},
        "shippedWeightsVsSeparatorDB": {},
    }
    say("standalone reimplementation against spleeter Separator.separate() (float32 checkpoint weights):")
    for instrument in INSTRUMENTS:
        value = signal_to_difference_db(reference[instrument], standalone[instrument])
        report["standaloneVsSeparatorDB"][instrument] = value
        say("  %-6s signal-to-difference %.1f dB" % (instrument, value))

    say("folded batch norm (scale, offset) against unfolded tf.nn.batch_normalization:")
    for instrument in INSTRUMENTS:
        value = signal_to_difference_db(standalone[instrument], folded[instrument])
        report["foldedVsUnfoldedDB"][instrument] = value
        say("  %-6s signal-to-difference %.1f dB" % (instrument, value))

    say("the app's weight files (large kernels rounded to float16) against Separator, same Python code:")
    for instrument in INSTRUMENTS:
        value = signal_to_difference_db(reference[instrument], shipped[instrument])
        report["shippedWeightsVsSeparatorDB"][instrument] = value
        say("  %-6s signal-to-difference %.1f dB" % (instrument, value))

    mix = sum(reference[instrument].astype(np.float64) for instrument in INSTRUMENTS)
    report["separatorSumVsInputDB"] = signal_to_difference_db(waveform, mix)
    say("sum of the four Separator stems against the input: %.1f dB" % report["separatorSumVsInputDB"])
    return report, reference, shipped


# --------------------------------------------------------------------------
# Fixtures for DevTests/StemSeparatorTests.swift
# --------------------------------------------------------------------------

LAYER_CASES_NAME = "layer_cases.json"
NETWORK_PARITY_NAME = "network_parity.json"
NETWORK_PARITY_DATA = "network_parity.f32"
END_TO_END_NAME = "end_to_end.json"

# The network fixture: a crop of the clip's magnitude spectrogram. The U-Net
# is fully convolutional, so any multiple of 64 frames and bins runs through
# the same weights; 128 x 384 keeps five float32 arrays under 2 MB.
NETWORK_FIRST_FRAME = 8
NETWORK_FRAMES = 128
NETWORK_BINS = 384

# Refuse to write fixtures unless the standalone pipeline is Separator.
MINIMUM_STANDALONE_DB = 90.0
MINIMUM_FOLDED_DB = 90.0


def _small_integers(shape, seed, low=-3, high=3):
    """Deterministic small integers: exact in float32, so the cases are exact."""
    state = seed
    out = np.empty(int(np.prod(shape)), np.float32)
    for i in range(out.size):
        state = (state * 1103515245 + 12345) & 0x7FFFFFFF
        out[i] = low + (state >> 16) % (high - low + 1)
    return out.reshape(shape)


def _case(name, operation, **arrays):
    case = {"name": name, "operation": operation}
    for key, value in arrays.items():
        if isinstance(value, np.ndarray):
            case[key] = {
                "shape": [int(d) for d in value.shape],
                "values": [float(v) for v in value.astype(np.float32).ravel()],
            }
        else:
            case[key] = value
    return case


def layer_cases():
    """Single layers computed by the Keras layer classes unet.py uses."""
    t = tf()
    layers = t.keras.layers
    cases = []

    x = _small_integers((1, 6, 10, 2), 11)
    kernel = _small_integers((5, 5, 2, 3), 12)
    bias = _small_integers((3,), 13)
    layer = layers.Conv2D(3, (5, 5), strides=(2, 2), padding="same")
    layer.build(x.shape)
    layer.set_weights([kernel, bias])
    y = layer(x).numpy()
    assert np.array_equal(
        y, t.nn.bias_add(t.nn.conv2d(x, kernel, strides=2, padding="SAME"), bias).numpy())
    cases.append(_case("conv 5x5 stride 2 same", "stridedConvolution",
                       input=x, kernel=kernel, bias=bias, output=y))

    x = _small_integers((1, 3, 5, 3), 21)
    kernel = _small_integers((5, 5, 2, 3), 22)  # [h, w, out, in]
    bias = _small_integers((2,), 23)
    layer = layers.Conv2DTranspose(2, (5, 5), strides=(2, 2), padding="same")
    layer.build(x.shape)
    layer.set_weights([kernel, bias])
    y = layer(x).numpy()
    assert y.shape == (1, 6, 10, 2)
    assert np.array_equal(
        y,
        t.nn.bias_add(
            t.nn.conv2d_transpose(x, kernel, [1, 6, 10, 2], strides=2, padding="SAME"), bias
        ).numpy())
    cases.append(_case("transposed conv 5x5 stride 2 same", "stridedTransposedConvolution",
                       input=x, kernel=kernel, bias=bias, output=y))

    x = _small_integers((1, 6, 10, 1), 31)
    kernel = _small_integers((4, 4, 1, 2), 32)
    bias = _small_integers((2,), 33)
    layer = layers.Conv2D(2, (4, 4), dilation_rate=(2, 2), padding="same")
    layer.build(x.shape)
    layer.set_weights([kernel, bias])
    y = layer(x).numpy()
    assert np.array_equal(
        y,
        t.nn.bias_add(t.nn.conv2d(x, kernel, strides=1, padding="SAME", dilations=2), bias).numpy())
    cases.append(_case("conv 4x4 dilation 2 same", "dilatedConvolution",
                       input=x, kernel=kernel, bias=bias, output=y))

    # Batch norm with statistics that are not the checkpoint's 0 and 1, so the
    # fold in the app is tested against a real normalisation.
    x = (_small_integers((1, 2, 3, 4), 41, -40, 40) / 8.0).astype(np.float32)
    gamma = np.array([0.5, 1.25, 2.0, 0.03125], np.float32)
    beta = np.array([-1.5, 0.25, 0.0, 2.0], np.float32)
    mean = np.array([0.75, -2.0, 0.0, 1.0], np.float32)
    variance = np.array([4.0, 0.25, 1.0, 0.0009765625], np.float32)
    layer = layers.BatchNormalization(axis=-1)
    layer.build(x.shape)
    layer.set_weights([gamma, beta, mean, variance])
    assert abs(layer.epsilon - BATCH_NORM_EPSILON) < 1e-12
    y = layer(x, training=False).numpy()
    scale, offset = folded_batch_norm(gamma, beta, mean, variance)
    assert np.allclose(y, x * scale + offset, rtol=1e-5, atol=1e-6)
    cases.append(_case("batch norm inference", "batchNorm", input=x, gamma=gamma, beta=beta,
                       mean=mean, variance=variance, epsilon=BATCH_NORM_EPSILON, output=y))

    x = np.array([-30.0, -8.0, -2.5, -1.0, -0.5, -0.125, -0.001, -1e-6, 0.0,
                  1e-6, 0.001, 0.5, 1.0, 2.5, 8.0, 30.0], np.float32).reshape(1, 2, 4, 2)
    y = layers.ELU()(x).numpy()
    cases.append(_case("elu", "elu", input=x, output=y))
    return cases


def write_json(path, value):
    with open(path, "w") as handle:
        json.dump(value, handle, indent=1, sort_keys=True)
        handle.write("\n")


def build_fixtures(input_path, out_dir, export_dir, matched_dir=None):
    import soundfile

    waveform = read_wav(input_path)
    samples = waveform.shape[0]
    os.makedirs(out_dir, exist_ok=True)

    # Everything eager happens before Separator runs (see `confirm`).
    cases = layer_cases()

    spectrum = stft(waveform)
    magnitude = segment_magnitudes(spectrum)[0]
    crop = np.ascontiguousarray(
        magnitude[NETWORK_FIRST_FRAME:NETWORK_FIRST_FRAME + NETWORK_FRAMES, :NETWORK_BINS, :])
    shipped_weights = exported_weights(export_dir)
    original_weights = checkpoint_weights()
    arrays = [("input", crop)]
    rounding = {}
    for instrument in INSTRUMENTS:
        expected = unet(crop[None], shipped_weights[instrument], folded=False)[0]
        original = unet(crop[None], original_weights[instrument], folded=False)[0]
        rounding[instrument] = signal_to_difference_db(original, expected)
        arrays.append((instrument, expected))
    del original_weights

    report, reference, shipped = confirm(waveform, export_dir)
    worst = min(report["standaloneVsSeparatorDB"].values())
    if worst < MINIMUM_STANDALONE_DB:
        raise SystemExit(
            "standalone pipeline is only %.1f dB from Separator: fixtures not written" % worst)
    worst = min(report["foldedVsUnfoldedDB"].values())
    if worst < MINIMUM_FOLDED_DB:
        raise SystemExit("folded batch norm is only %.1f dB from unfolded" % worst)

    write_json(os.path.join(out_dir, LAYER_CASES_NAME), {
        "source": "tf.keras.layers Conv2D, Conv2DTranspose, BatchNormalization, ELU (TensorFlow %s)"
                  % tf().__version__,
        "cases": cases,
    })

    offset = 0
    entries = []
    with open(os.path.join(out_dir, NETWORK_PARITY_DATA), "wb") as handle:
        for name, value in arrays:
            data = value.astype("<f4").tobytes(order="C")
            entries.append({"name": name, "offset": offset, "count": int(value.size)})
            handle.write(data)
            offset += len(data)
    write_json(os.path.join(out_dir, NETWORK_PARITY_NAME), {
        "file": NETWORK_PARITY_DATA,
        "dtype": "float32",
        "layout": "frames x bins x channels, row-major",
        "frames": NETWORK_FRAMES,
        "bins": NETWORK_BINS,
        "channels": 2,
        "firstFrame": NETWORK_FIRST_FRAME,
        "arrays": entries,
        "weights": "the app's weight files, batch norm unfolded (tf.nn.batch_normalization)",
        "float32CheckpointVsShippedWeightsDB": rounding,
    })

    stems = {}
    for instrument in INSTRUMENTS:
        stem = reference[instrument].astype(np.float64)
        peak = float(np.abs(stem).max())
        divisor = peak if peak > 0 else 1.0
        pcm = np.rint(stem / divisor * 32767.0).astype(np.int16)
        name = "end_to_end_%s.flac" % instrument
        path = os.path.join(out_dir, name)
        soundfile.write(path, pcm, SAMPLE_RATE, format="FLAC", subtype="PCM_16")
        decoded, _ = soundfile.read(path, always_2d=True, dtype="float32")
        scale = divisor * 32768.0 / 32767.0
        stored = signal_to_difference_db(stem, decoded.astype(np.float64) * scale)
        stems[instrument] = {
            "file": name,
            "storedSHA256": hashlib.sha256(pcm.astype("<i2").tobytes()).hexdigest(),
            "scale": scale,
            "peak": peak,
            "rmsDB": 10.0 * np.log10(max(float((stem ** 2).mean()), 1e-30)),
            "storageSignalToDifferenceDB": stored,
        }
    write_json(os.path.join(out_dir, END_TO_END_NAME), {
        "reference": "spleeter.separator.Separator('spleeter:4stems-16kHz').separate(), spleeter 2.4.0, "
                     "TensorFlow %s, float32 checkpoint weights" % tf().__version__,
        "storage": "per stem: 16-bit FLAC of stem / scale (scale = peak x 32768 / 32767); "
                   "storedSHA256 is of the interleaved little-endian int16 samples in the FLAC",
        "sampleRate": SAMPLE_RATE,
        "samples": samples,
        "inputSHA256": sha256_of_int16(waveform),
        "stems": stems,
        "python": report,
    })

    if matched_dir:
        os.makedirs(matched_dir, exist_ok=True)
        for instrument in INSTRUMENTS:
            soundfile.write(os.path.join(matched_dir, instrument + ".wav"), shipped[instrument],
                            SAMPLE_RATE, subtype="FLOAT")
        print("standalone stems with the app's weights (float32 WAV): %s" % matched_dir)
    total = sum(os.path.getsize(os.path.join(out_dir, f)) for f in os.listdir(out_dir))
    print("fixtures written to %s (%.2f MB)" % (out_dir, total / 1e6))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    default_export = os.path.join(HERE, "..", "Mixr", "Resources", "StemSeparation")
    default_fixtures = os.path.join(HERE, "..", "DevTests", "Fixtures", "StemSeparator")

    p = sub.add_parser("confirm")
    p.add_argument("--input", required=True)
    p.add_argument("--weights", default=default_export)

    p = sub.add_parser("fixtures")
    p.add_argument("--input", required=True, help="the clip written by the Swift harness")
    p.add_argument("--weights", default=default_export)
    p.add_argument("--out", default=default_fixtures)
    p.add_argument("--matched-out", default=None,
                   help="also write the standalone stems computed with the app's weights here")

    sub.add_parser("padding")

    args = parser.parse_args()
    if args.command == "padding":
        for text, error in padding_report():
            print("%-85s max |difference| %.3g" % (text, error))
        return 0
    if args.command == "confirm":
        confirm(read_wav(args.input), os.path.abspath(args.weights))
        return 0
    if args.command == "fixtures":
        build_fixtures(args.input, os.path.abspath(args.out), os.path.abspath(args.weights),
                       args.matched_out and os.path.abspath(args.matched_out))
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
