"""Score the saved 9-bus CNN and Random Forest on the unseen IEEE 14-bus test set.

Nothing is fitted or tuned here. The CNN uses the normalization stored in its
checkpoint (9-bus training cases), and the forest uses the same 17 electrical
features in volts and amps. Scoring follows the training notebooks: a case is
correct when all four flags match, macro-F1 is averaged over the 11 labels, and
unsupported flag patterns count as errors.

Example:
    python evaluate_ieee14.py \
        --dataset-dir ../dataset_ieee14 \
        --cnn ../results/cnn_training/<run>/cnn.pt \
        --forest ../results/baseline_training/<run>/random_forest.joblib \
        --output-dir ../results/ieee14_test
"""

from __future__ import annotations

import argparse
import csv
import json
from pathlib import Path

import joblib
import numpy as np
import torch
from torch import nn

from prepare_data import (
    CHANNELS, LABELS, LABEL_BITS, NOISE_SCALE, OUTPUTS, SPLIT_SEED, WINDOW_LENGTH,
    add_noise, electrical_features, load_waveforms,
)


class FaultCNN(nn.Module):
    """Same architecture as train_cnn.ipynb."""

    def __init__(self, depth: int, width: int, kernel: int, dropout: float):
        super().__init__()
        blocks, channels = [], len(CHANNELS)
        for _ in range(depth):
            blocks.extend((
                nn.Conv1d(channels, width, kernel_size=kernel, padding=kernel // 2),
                nn.ReLU(),
                nn.MaxPool1d(kernel_size=2),
            ))
            channels = width
        self.features = nn.Sequential(*blocks)
        self.dropout = nn.Dropout(dropout)
        self.classifier = nn.Linear(width * (WINDOW_LENGTH // 2**depth), len(OUTPUTS))

    def forward(self, waveforms: torch.Tensor) -> torch.Tensor:
        return self.classifier(self.dropout(torch.flatten(self.features(waveforms), start_dim=1)))


def macro_f1(labels: np.ndarray, predicted: np.ndarray) -> float:
    scores = []
    for label in range(len(LABELS)):
        true, guess = labels == label, predicted == label
        matches = np.sum(true & guess)
        precision = matches / np.sum(guess) if guess.any() else 0.0
        recall = matches / np.sum(true) if true.any() else 0.0
        scores.append(2 * precision * recall / (precision + recall) if precision + recall else 0.0)
    return float(np.mean(scores))


def score(labels: np.ndarray, probabilities: np.ndarray, bits: np.ndarray) -> dict:
    matches = np.all(bits[:, None, :] == LABEL_BITS[None, :, :], axis=2)
    predicted = np.where(matches.any(axis=1), matches.argmax(axis=1), -1)
    return {
        "metrics": {
            "cases": int(len(labels)),
            "exact_match_accuracy": float(np.mean(predicted == labels)),
            "event_macro_f1": macro_f1(labels, predicted),
            "per_output_accuracy": dict(zip(OUTPUTS, np.mean(bits == LABEL_BITS[labels], axis=0).tolist())),
            "unsupported_pattern_count": int(np.sum(predicted < 0)),
            "per_class_accuracy": {
                LABELS[label]: float(np.mean(predicted[labels == label] == label)) for label in range(len(LABELS))
            },
        },
        "probabilities": probabilities,
        "bits": bits,
        "predicted": predicted,
    }


@torch.no_grad()
def cnn_predict(checkpoint: dict, waveforms: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    config = checkpoint["config"]
    model = FaultCNN(config["depth"], config["width"], config["kernel"], checkpoint["dropout"])
    model.load_state_dict(checkpoint["state_dict"])
    model.eval()
    logits = torch.cat([model(torch.from_numpy(waveforms[start:start + 256])) for start in range(0, len(waveforms), 256)])
    return logits.sigmoid().numpy(), (logits >= 0).numpy()


def forest_predict(bundle: dict, features: np.ndarray) -> tuple[np.ndarray, np.ndarray]:
    model = bundle["model"]
    probabilities = np.column_stack([
        probability @ classes for probability, classes in zip(model.predict_proba(features), model.classes_)
    ])
    return probabilities, probabilities >= bundle["threshold"]


def confusion(labels: np.ndarray, predicted: np.ndarray) -> list[list[int]]:
    """Rows are true labels; columns are the 11 labels plus 'unsupported'."""
    matrix = np.zeros((len(LABELS), len(LABELS) + 1), dtype=int)
    for true, guess in zip(labels, predicted):
        matrix[true, guess if guess >= 0 else len(LABELS)] += 1
    return matrix.tolist()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dataset-dir", type=Path, default=Path("../dataset_ieee14"))
    parser.add_argument("--cnn", type=Path, required=True, help="cnn.pt saved by train_cnn.ipynb")
    parser.add_argument("--forest", type=Path, required=True, help="random_forest.joblib saved by train_baseline.ipynb")
    parser.add_argument("--output-dir", type=Path, default=Path("../results/ieee14_test"))
    args = parser.parse_args()

    data = load_waveforms(args.dataset_dir)
    raw, labels = data["waveforms"], data["labels"]
    checkpoint = torch.load(args.cnn, map_location="cpu", weights_only=False)
    forest = joblib.load(args.forest)
    if tuple(checkpoint["channels"]) != CHANNELS or tuple(forest["outputs"]) != OUTPUTS:
        raise ValueError("Saved models do not match prepare_data.py channels or outputs")

    mean = np.asarray(checkpoint["mean"], dtype=np.float32)
    std = np.asarray(checkpoint["std"], dtype=np.float32)
    normalized = (raw - mean[:, None]) / std[:, None]
    noisy = add_noise(normalized, np.random.default_rng(SPLIT_SEED))
    features = electrical_features(raw)
    noisy_features = electrical_features(noisy * std[:, None] + mean[:, None])

    results = {
        "cnn": {
            "ieee14": score(labels, *cnn_predict(checkpoint, normalized)),
            "ieee14_noisy": score(labels, *cnn_predict(checkpoint, noisy)),
        },
        "random_forest": {
            "ieee14": score(labels, *forest_predict(forest, features)),
            "ieee14_noisy": score(labels, *forest_predict(forest, noisy_features)),
        },
    }

    lines = np.unique(data["fault_lines"])
    summary = {
        "test_set": str(args.dataset_dir),
        "cnn_checkpoint": str(args.cnn),
        "forest_model": str(args.forest),
        "noise_scale": NOISE_SCALE,
        "class_counts": {LABELS[k]: int(np.sum(labels == k)) for k in range(len(LABELS))},
        "metrics": {model: {split: result["metrics"] for split, result in splits.items()}
                    for model, splits in results.items()},
        "per_line_accuracy": {
            model: {line: float(np.mean(splits["ieee14"]["predicted"][data["fault_lines"] == line]
                                        == labels[data["fault_lines"] == line])) for line in lines}
            for model, splits in results.items()
        },
        "confusion_columns": [*LABELS, "unsupported"],
        "confusion": {model: confusion(labels, splits["ieee14"]["predicted"]) for model, splits in results.items()},
    }

    args.output_dir.mkdir(parents=True, exist_ok=True)
    (args.output_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    with (args.output_dir / "predictions.csv").open("w", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["model", "split", "case_id", "fault_line", "true_label", "predicted_label",
                         *(f"probability_{name}" for name in OUTPUTS)])
        for model, splits in results.items():
            for split, result in splits.items():
                for case, line, true, guess, probability in zip(
                    data["case_ids"], data["fault_lines"], labels, result["predicted"], result["probabilities"],
                ):
                    writer.writerow([model, split, int(case), line, LABELS[true],
                                     LABELS[guess] if guess >= 0 else "unsupported", *probability.round(6).tolist()])

    for model, splits in summary["metrics"].items():
        for split, metrics in splits.items():
            print(f"{model:<14}{split:<14}accuracy {metrics['exact_match_accuracy']:.2%}  "
                  f"macro-F1 {metrics['event_macro_f1']:.4f}  unsupported {metrics['unsupported_pattern_count']}")
    print(f"Saved {args.output_dir / 'summary.json'} and predictions.csv")


if __name__ == "__main__":
    main()
