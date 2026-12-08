# Fault Type Classification on the IEEE 9-Bus System

APS360 project: classify transmission-line fault types from short three-phase voltage and current
waveforms. The primary model is a 1D CNN; the baseline is a Random Forest on 17 electrical features.
Both are trained on simulated faults on the IEEE 9-bus system and tested, without retraining, on a
second grid, the IEEE 14-bus system.

Decisions and reasons are in [PROJECT_LOG.md](PROJECT_LOG.md).

## Pipeline

1. **Simulate training data** on the IEEE 9-bus system (MATLAB/Simulink).
2. **Prepare** the waveforms: windows, labels, splits, features (`data_processing/prepare_data.py`).
3. **Train** the Random Forest and the CNN (`model_training/*.ipynb`).
4. **Test on a new grid**: build the IEEE 14-bus fault model, simulate a test set, and score the
   frozen models (`data_processing/evaluate_ieee14.py`).

## Requirements

- MATLAB R2023b (other recent releases are untested) with Simulink, Simscape, and Simscape
  Electrical (the 14-bus model uses its Specialized Power Systems library)
- Python 3.10 with NumPy, PyTorch, scikit-learn, joblib, and Matplotlib
- Jupyter or Google Colab for the notebooks

## Labels and scoring

Each event has one of 11 classes: AG, BG, CG, AB, BC, CA, ABG, BCG, CAG, ABC, NF (no fault). Both
models predict four binary flags, `[A, B, C, ground]`; for example, AG is `[1, 0, 0, 1]`. An event
is correct only when all four flags match. Macro-F1 is averaged over the 11 classes, and flag
patterns that are not one of the 11 classes count as errors.

## 1. Simulate the 9-bus training data

1. Open the example and copy `IEEE9BusSystem.slx` into this folder:

   ```matlab
   openExample("simscapeelectrical/IEEE9BusSystemExample")
   ```

2. Build the fault model and run the sweep:

   ```matlab
   buildFaultModel("IEEE9BusSystem.slx", "IEEE9BusFaults.slx")
   runFaultSweep(22)      % smoke test, a few minutes
   runFaultSweep(3300)    % full dataset: 300 cases per class, about 7 hours
   ```

   Give the smoke test its own folder, for example `OutputFolder="dataset_smoke"`.

## Files

| File | Purpose |
|---|---|
| `buildFaultModel.m` | Copies the 9-bus example into `IEEE9BusFaults.slx` with a fault site on each line |
| `runFaultSweep.m` | Plans the cases, simulates them, and writes the dataset |
| `buildFaultModel14.m` | Builds `IEEE14BusFaults.slx` from the 14-bus package (60 Hz, 230 kV, fault site on each line) |
| `runFaultSweep14.m` | Simulates the 14-bus test set in the same format as the 9-bus data |
| `ieee14_package/` | Source IEEE 14-bus Simulink model and its license |
| `data_processing/prepare_data.py` | Reads the MATLAB export; builds windows, labels, splits, features, and `processed.npz` |
| `data_processing/evaluate_ieee14.py` | Scores the saved CNN and Random Forest on a 14-bus dataset |
| `model_training/train_baseline.ipynb` | Trains the Random Forest baseline |
| `model_training/train_cnn.ipynb` | Trains the 1D CNN |
| `trained_models/` | The final CNN (`cnn.pt`) and Random Forest (`random_forest.joblib`) |
| `results/` | Scores on the 14-bus test sets (`summary.json`) |
| `PROJECT_LOG.md` | Decisions made so far, and why |

`buildFaultModel` does not modify the original example. Each of the six 230 kV lines becomes a
subsystem in the same place. Inside it, the line is split and a four-resistor fault (phases a, b, c
and ground) plus a voltage and current relay are attached. See `help runFaultSweep` for options.

## What each case varies

| Setting | Default |
|---|---|
| Fault class | AG, BG, CG, AB, BC, CA, ABG, BCG, CAG, ABC, NF, equal counts |
| Faulted line | One of L45, L46, L57, L69, L78, L89 |
| Fault position | 10%, 30%, 50%, 70%, 90% from the sending bus |
| Load level | 0.85, 0.925, 1.0, 1.075, 1.15 × nominal |
| Inception angle | One of 64 points around the cycle |
| Fault resistance | 0.01–20 Ω, log-uniform (blank for NF) |
| Ground resistance | 0.01–300 Ω, log-uniform (blank unless the fault includes ground) |

Fault type, resistance, and start time change from case to case without recompiling. Fault position
and load level are compile-time, so the sweep groups cases by those two and recompiles once per group.

## Dataset

`runFaultSweep` writes to `dataset/` (about 80 MB for 3,300 cases; not stored in this repository):

| File | Contents |
|---|---|
| `cases.csv` | Full plan, written once and reused if you resume |
| `sweep_settings.json` | Settings that plan was drawn with |
| `index.csv` | One row per finished case: label, settings, and waveform file |
| `failures.csv` | Cases that errored, only if any |
| `waveforms/case_NNNNNN.csv` | 192 samples: `time_s`, `Va Vb Vc` (V), `Ia Ib Ic` (A) |

`time_s = 0` is fault inception. The window is 1 cycle before and 2 cycles after, taken from the
relay at the sending end of the faulted line. Train from `index.csv`. Waveform columns are the model
inputs; `label` is the target. The other columns are metadata.

## Running the sweep

About 7 s per case, plus about 45 s each time a group recompiles. Stop with Ctrl+C, or by creating an
empty `STOP` file in the output folder. Run the same command to resume; finished cases are skipped.
Do not move the output folder while a sweep is running. A folder planned with different settings is
rejected; use a new `OutputFolder`.

## 2. Prepare the data

```bash
cd data_processing
python prepare_data.py --dataset-dir ../dataset --output ../results/processed.npz
```

This checks every waveform file, holds out line L89 (513 events), and splits the rest 80/20 within
each class into 2,228 training and 559 validation events. Channels are normalized with training-set
statistics. It also computes the 17 Random Forest features (per-channel RMS, residual current, and
symmetrical-component magnitudes and angles).

## 3. Train the models

The notebooks are set up for Google Colab. In Google Drive, put each notebook, `prepare_data.py`,
and `results/processed.npz` in `My Drive/APS360/`, then run all cells. Each run saves its model,
scores, predictions, and learning curve in a new folder under `results/baseline_training/` or
`results/cnn_training/`.

- `train_baseline.ipynb`: 50-tree Random Forest on the 17 features.
- `train_cnn.ipynb`: 1D CNN on the six normalized waveforms, four sigmoid outputs, Adam,
  30 epochs, seed 360. Training adds Gaussian noise (σ = 0.02) and time shifts of up to 16 samples.
  Set `TUNE = True` to repeat the search over eight configurations.

The models used in the report are in `trained_models/`.

## 4. Test on the IEEE 14-bus system

The test grid starts from a public IEEE 14-bus Simulink model (`ieee14_package/`, BSD-3 license,
© Bharath Y.K.). `buildFaultModel14` converts it from per-unit at 50 Hz to 60 Hz on a 230 kV,
100 MVA base, rebuilds the 15 transmission lines from the standard IEEE R, X, B data, and adds a
relay, a movable fault point, and a fault block to each line. The original package is not modified.

```matlab
buildFaultModel14("ieee14_package/Fourteen_bus.mdl", "IEEE14BusFaults.slx")
runFaultSweep14(22, OutputFolder="dataset_ieee14_smoke")   % smoke test
runFaultSweep14(1100)                                      % test set: 100 cases per class, about 30 min
```

The test set uses the same fault classes, positions, load levels, inception angles, and resistance
ranges as the training data, so only the grid changes. It was generated after both models were
frozen and was not used for any training or tuning. Score the saved models:

```bash
cd data_processing
python evaluate_ieee14.py --dataset-dir ../dataset_ieee14 \
    --cnn ../trained_models/cnn.pt --forest ../trained_models/random_forest.joblib \
    --output-dir ../results/ieee14_test
```

This writes `summary.json` (accuracy, macro-F1, per-class and per-line accuracy, confusion
matrices) and `predictions.csv`, for clean inputs and with σ = 0.02 noise added.

## Results

| Test data (events) | Random Forest accuracy / macro-F1 | 1D CNN accuracy / macro-F1 |
|---|---|---|
| 9-bus validation (559) | 99.64% / 0.9964 | 100.00% / 1.0000 |
| 9-bus L89 held-out line (513) | 99.03% / 0.9904 | 99.42% / 0.9947 |
| **IEEE 14-bus test (1,100)** | **88.18% / 0.8838** | **85.91% / 0.8896** |
| IEEE 14-bus test + noise (1,100) | 85.36% / 0.8689 | 85.64% / 0.8873 |

Both models detect ground involvement on the new grid almost perfectly; most errors are
two-phase faults predicted as one- or three-phase faults. The CNN is more robust to noise, while
the forest scores slightly higher on clean 14-bus data. See the final report for the full analysis.

## Credits

- IEEE 9-bus model: MathWorks Simscape Electrical example `IEEE9BusSystemExample`.
- IEEE 14-bus model: Bharath Y.K., BSD-3 license (`ieee14_package/license.txt`).
- IEEE 14-bus system data: Illinois Center for a Smarter Electric Grid (ICSEG).

