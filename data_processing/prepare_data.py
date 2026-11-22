"""Prepare the IEEE 9-bus waveform CSVs for the CNN and Random Forest."""

from __future__ import annotations

import argparse
import csv
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np

LABELS = ("AG", "BG", "CG", "AB", "BC", "CA", "ABG", "BCG", "CAG", "ABC", "NF")
OUTPUTS = ("A", "B", "C", "ground")
LABEL_BITS = np.array([[flag in label for flag in "ABCG"] for label in LABELS], dtype=np.float32)
CHANNELS = ("Va", "Vb", "Vc", "Ia", "Ib", "Ic")
FEATURE_NAMES = (
    *(f"RMS_{channel}" for channel in CHANNELS), "residual_current_RMS",
    "magnitude_V0", "magnitude_V1", "magnitude_V2", "magnitude_I0", "magnitude_I1", "magnitude_I2",
    "cos_I0_V1", "sin_I0_V1", "cos_I2_V1", "sin_I2_V1",
)
SAMPLES_PER_CYCLE = 64
SAMPLE_RATE_HZ = 3840
WINDOW_LENGTH = 192
SPLIT_SEED = 360
HELD_OUT_LINE = "L89"
VALIDATION_FRACTION = 0.2
NOISE_SCALE = 0.02
MAX_SHIFT = 16


def read_waveform(path: Path) -> np.ndarray:
    """Read the default one-cycle pre-fault, two-cycle post-fault window."""
    with path.open(newline="") as handle:
        columns = tuple(next(csv.reader(handle), []))
        if columns != ("time_s", *CHANNELS):
            raise ValueError(f"{path}: expected time_s and six V/I channels in MATLAB export order")
        samples = np.loadtxt(handle, delimiter=",", dtype=np.float64)
    if samples.shape != (WINDOW_LENGTH, len(CHANNELS) + 1) or not np.isfinite(samples).all():
        raise ValueError(f"{path}: expected {WINDOW_LENGTH} rows of finite time and V/I values")
    time = (np.arange(WINDOW_LENGTH) - SAMPLES_PER_CYCLE) / SAMPLE_RATE_HZ
    if not np.allclose(samples[:, 0], time, rtol=0, atol=1e-8):
        raise ValueError(f"{path}: expected an inception-aligned window at {SAMPLE_RATE_HZ} Hz")
    return np.ascontiguousarray(samples[:, 1:].T, dtype=np.float32)


def load_waveforms(dataset_dir: Path) -> dict[str, np.ndarray]:
    """Keep index.csv order so the seeded split matches the report's split."""
    index_path = dataset_dir / "index.csv"
    with index_path.open(newline="") as handle:
        reader = csv.DictReader(handle)
        required = {"caseId", "label", "faultLine", "file"}
        if not required.issubset(reader.fieldnames or []):
            raise ValueError(f"{index_path}: expected columns {', '.join(sorted(required))}")
        rows = list(reader)
    if not rows:
        raise ValueError(f"{index_path}: no completed cases")
    case_ids = np.array([int(row["caseId"]) for row in rows], dtype=np.int64)
    files = [dataset_dir / row["file"] for row in rows]
    if len(set(case_ids)) != len(rows) or len(set(files)) != len(rows):
        raise ValueError(f"{index_path}: duplicate case IDs or waveform files")
    unknown = {row["label"] for row in rows}.difference(LABELS)
    if unknown:
        raise ValueError(f"{index_path}: unsupported labels {', '.join(sorted(unknown))}")
    return {
        "case_ids": case_ids,
        "labels": np.array([LABELS.index(row["label"]) for row in rows], dtype=np.int64),
        "fault_lines": np.array([row["faultLine"] for row in rows]),
        "waveforms": np.stack([read_waveform(path) for path in files]),
    }


def split_indices(lines: np.ndarray, labels: np.ndarray) -> dict[str, np.ndarray]:
    """Hold out all L89 cases, then split the other lines by fault class."""
    held_out = np.flatnonzero(lines == HELD_OUT_LINE)
    pool = np.flatnonzero(lines != HELD_OUT_LINE)
    rng = np.random.default_rng(SPLIT_SEED)
    train_parts, validation_parts = [], []
    for label in range(len(LABELS)):
        order = rng.permutation(pool[labels[pool] == label])
        count = round(len(order) * VALIDATION_FRACTION)
        validation_parts.append(order[:count])
        train_parts.append(order[count:])
    return {
        "train": np.concatenate(train_parts),
        "validation": np.concatenate(validation_parts),
        "held_out": held_out,
    }


def add_noise(waveforms: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    """Apply light Gaussian noise in normalized channel units."""
    return waveforms + rng.normal(0.0, NOISE_SCALE, size=waveforms.shape).astype(np.float32)


def augment_waveforms(waveforms: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    """Shift each normalized training window without wrapping, then add noise."""
    offsets = rng.integers(-MAX_SHIFT, MAX_SHIFT + 1, size=len(waveforms))
    shifted = np.zeros_like(waveforms)
    for offset in np.unique(offsets):
        selected = offsets == offset
        if offset > 0:
            shifted[selected, :, offset:] = waveforms[selected, :, :-offset]
        elif offset < 0:
            shifted[selected, :, :offset] = waveforms[selected, :, -offset:]
        else:
            shifted[selected] = waveforms[selected]
    return add_noise(shifted, rng)


def symmetrical_components(a, b, c):
    """Return the zero, positive, and negative sequence of three phasors."""
    rotation = np.exp(2j * np.pi / 3)
    return (
        (a + b + c) / 3,
        (a + rotation * b + rotation**2 * c) / 3,
        (a + rotation**2 * b + rotation * c) / 3,
    )


def angle_features(component: np.ndarray, reference: np.ndarray) -> np.ndarray:
    difference = np.angle(component) - np.angle(reference)
    return np.column_stack((np.cos(difference), np.sin(difference)))


def electrical_features(waveforms: np.ndarray) -> np.ndarray:
    """Extract 17 features from the first post-fault cycle in volts and amps."""
    cycle = waveforms[:, :, SAMPLES_PER_CYCLE:2 * SAMPLES_PER_CYCLE]
    rms = np.sqrt(np.mean(cycle**2, axis=2))
    residual = np.sqrt(np.mean(np.sum(cycle[:, 3:, :], axis=1)**2, axis=1))
    # One DFT coefficient at the fundamental frequency of this cycle.
    coefficient = np.exp(-2j * np.pi * np.arange(SAMPLES_PER_CYCLE) / SAMPLES_PER_CYCLE) / SAMPLES_PER_CYCLE
    voltage = [cycle[:, channel, :] @ coefficient for channel in range(3)]
    current = [cycle[:, channel, :] @ coefficient for channel in range(3, 6)]
    v0, v1, v2 = symmetrical_components(*voltage)
    i0, i1, i2 = symmetrical_components(*current)
    magnitudes = np.column_stack([np.abs(component) for component in (v0, v1, v2, i0, i1, i2)])
    return np.column_stack((rms, residual, magnitudes, angle_features(i0, v1), angle_features(i2, v1)))


def prepare_data(dataset_dir: Path) -> dict[str, np.ndarray]:
    data = load_waveforms(dataset_dir)
    splits = split_indices(data["fault_lines"], data["labels"])
    for name in ("train", "validation"):
        if len(np.unique(data["labels"][splits[name]])) != len(LABELS):
            raise ValueError(f"The {name} split needs all 11 classes. Use the full sweep, not the MATLAB smoke test.")

    raw = data["waveforms"]
    train = raw[splits["train"]]
    mean = train.mean(axis=(0, 2))
    std = np.maximum(train.std(axis=(0, 2)), np.float32(1e-6))
    normalized = (raw - mean[:, None]) / std[:, None]
    noisy_validation = add_noise(normalized[splits["validation"]], np.random.default_rng(SPLIT_SEED))
    features = electrical_features(raw)
    noisy_features = electrical_features(noisy_validation * std[:, None] + mean[:, None])
    if not all(np.isfinite(values).all() for values in (normalized, features, noisy_features)):
        raise ValueError("Preprocessing produced non-finite values")
    return {
        **data, **splits,
        "waveforms": normalized,
        "features": features,
        "noisy_validation": noisy_validation,
        "noisy_validation_features": noisy_features,
        "mean": mean,
        "std": std,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dataset-dir", type=Path, default=Path("dataset"), help="Folder with index.csv and waveforms/")
    parser.add_argument("--output", type=Path, default=Path("results/processed.npz"), help="Prepared .npz file")
    args = parser.parse_args()
    if args.output.suffix != ".npz":
        parser.error("--output must end in .npz")
    try:
        data = prepare_data(args.dataset_dir)
    except (OSError, ValueError) as error:
        parser.error(str(error))

    args.output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=args.output.parent) as temporary_dir:
        staged = Path(temporary_dir) / "processed.npz"
        np.savez(staged, **data)
        staged.replace(args.output)

    labels = data["labels"]
    print(f"{'Split':<12}{'Total':>6}" + "".join(f"{label:>5}" for label in LABELS))
    for name in ("train", "validation", "held_out"):
        split = data[name]
        counts = np.bincount(labels[split], minlength=len(LABELS))
        print(f"{name:<12}{len(split):>6}" + "".join(f"{count:>5}" for count in counts))
    print(f"Prepared {len(labels)} cases in {args.output}")


if __name__ == "__main__":
    main()