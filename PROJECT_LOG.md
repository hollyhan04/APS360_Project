# Project log

The main decisions behind the final models and results, and why each was made. The proposal was the
plan; this file records what was actually built. Final numbers are in the final report.

## 2026-10-09 — Simulating the 9-bus training data

**Start from the Simscape Electrical IEEE 9-bus example.** It already has the 230 kV lines, machines
and loads. `buildFaultModel` copies it to `IEEE9BusFaults.slx`, so the example stays untouched, and
replaces each of the six lines with a fault-site subsystem (line split at the fault point, fault
resistors on phases a, b, c and ground, and a voltage/current relay at the sending end).

**Eleven balanced classes, 3,300 events.** AG, BG, CG, AB, BC, CA, ABG, BCG, CAG, ABC and NF, with
300 events each. The proposal suggested 4,000–6,000 events; 300 per class was enough for a small
CNN and kept the sweep to about 7 hours.

**Reproducible, resumable sweeps.** The whole case plan is drawn from one seed (360) and written to
`cases.csv` before any simulation. A rerun skips finished cases, and a folder planned with different
settings is rejected.

**What each case varies.** Faulted line (six lines), fault position (10–90%), load (0.85–1.15 ×
nominal, five levels), inception angle (64 points per cycle), fault resistance 0.01–20 Ω and ground
resistance 0.01–300 Ω. Resistances are log-uniform so low and high values are equally covered. Early
smoke tests with narrower ranges and fixed load were trivially easy, which is why the ranges were
widened and load was varied.

**Window: 3,840 Hz, one cycle before and two after inception, from the faulted line's relay.**
64 samples per cycle captures the waveform shape. Each event is a 192-sample window of `Va Vb Vc Ia
Ib Ic`. NF events save a window from a random line. Resistance, position and load are kept as
metadata only, never as model inputs, because a relay does not know them.

**Fast Restart for speed.** Changing line length at run time broke the load-flow initialization, so
position and load are set before compiling and the sweep groups cases by them. Fault type,
resistance and timing change without recompiling.

**Not modeled:** current-transformer saturation, nonlinear arcs, line outages and evolving faults.
The waveforms are clean simulation output.

## 2026-10-23 — Data preparation and training setup

**Split.** Line L89 (513 events) is held out. The other five lines are split 80/20 per class into
2,228 training and 559 validation events. Channels are normalized with training-set statistics.

**Augmentation.** The CNN trains with Gaussian noise of 0.02 standard deviations (about 34 dB SNR,
within the 30–40 dB range used for ordinary measurement noise in Yumurtaci et al., 2016, and Omar
et al., 2020) and time shifts of up to 16 samples. A heavier noise and distortion setting was
tried and set aside: it lowered clean accuracy without making the task meaningfully harder.

**Four binary outputs (TA suggestion).** Instead of one 11-way label, the models predict four flags
`[A, B, C, ground]` (e.g. AG = 1001, NF = 0000) with `BCEWithLogitsLoss` and a 0.5 threshold. An
event is correct only if all four flags match; flag patterns that are not one of the 11 classes
count as errors. Macro-F1 is computed over the 11 classes.

**CNN selection.** Eight configurations (depth 2/3, width 32/64, kernel 5/9, learning rate 1e-3 or
3e-4) were compared on clean validation macro-F1. The final CNN has two convolution blocks, 32
channels, kernel 5, dropout 0.3 and 12,292 parameters, trained with Adam for 30 epochs (seed 360).

## 2026-11-13 — Choosing the baseline

**The vanilla RNN was dropped.** Reading the 192 samples one step at a time, it reached only 11.6%
validation accuracy, and 46.2% with gradient clipping (Pascanu et al., 2013). The fault evidence is
a local change at inception, which a convolution sees directly but a plain RNN struggles to carry
to the last step (Bengio et al., 1994).

**A Random Forest on relay features replaced it.** 50 trees, default settings, seed 360, on 17
features of the first post-fault cycle: six channel RMS values, residual-current RMS, symmetrical-
component magnitudes, and angle sine/cosine values from a one-cycle DFT. These are the quantities a
digital relay computes. It is trained on clean features. (An RBF SVM on the same features scored
similarly; a 200-tree forest gave the same L89 accuracy as 50 trees, so the smaller one was kept.)

**9-bus results.** Both models are near 100% on validation and L89 (CNN 99.42%, forest 99.03% on
L89). Because L89 results were inspected during development, L89 is a development check, not the
final test. Final training runs are in `model_training/`.

## 2026-11-27 — IEEE 14-bus test set

**A second grid as the final test.** The models were frozen on Nov 21. The test set was built
afterwards and scored once, with no retraining or tuning.

`buildFaultModel14.m` starts from a public IEEE 14-bus Specialized Power Systems model, converts it
from per-unit at 50 Hz to 60 Hz on a 230 kV / 100 MVA base (the 9-bus transmission voltage), rebuilds
the 15 lines from the IEEE R, X, B data using the 9-bus zero-sequence ratios, and adds a relay, a
movable fault point and a fault block to each line. A fixed-step discrete solver keeps each case
under 2 s. No-fault bus voltages are 0.975–1.037 pu.

`runFaultSweep14(1100)` generated 1,100 events (100 per class, all 15 lines, seed 1414) with the same
ranges and window format as the 9-bus data, so only the grid changes.

**Results** (`data_processing/evaluate_ieee14.py`, `results/ieee14_test/`). CNN 85.91% (macro-F1
0.8896); forest 88.18% (0.8838). With 0.02 noise: CNN 85.64%, forest 85.36%. Ground detection
transfers almost perfectly (98.9% and 100%). Most errors are phase-to-phase faults: the CNN outputs
only the first phase (e.g. AB as A only), while the forest adds the third phase (AB or BC as ABC).

**Stress test with weaker ground faults.** A second 1,100-event 14-bus set (seed 2024) with ground
resistance up to 1,000 Ω was scored the same way. Above the 300 Ω training range the CNN gets 23% of
ground faults right and the forest 82%; the CNN mostly misses the ground flag. This set is a stress
test only and is not used as a main result.

## 2026-12-04 — Final decisions

**Resistance ranges kept.** 0.01–20 Ω (phase) and 0.01–300 Ω (ground) cover typical transmission-line
faults: multiphase fault resistance is mostly low arc resistance, while ground faults can reach a few
hundred ohms through tower footings or trees (Henville and Chowdhury, 2021). The planned harder 9-bus
sweep was not run, and the models were not retrained. Training on a wider range, normalizing each
window by its own pre-fault cycle, and training on several grids are left as future work.

**Repository contents.** The repository holds the code, trained models and result summaries needed
to reproduce the report. The datasets (about 130 MB of CSVs) are not included and can be regenerated
with the sweep scripts. The MathWorks 9-bus example is not redistributed; `buildFaultModel` rebuilds
the fault model from it. The 14-bus source model is included with its BSD-3 license.

## Sources

- Bengio, Y., Simard, P., and Frasconi, P. (1994). Learning long-term dependencies with gradient descent is difficult. *IEEE Transactions on Neural Networks*, 5(2), 157–166.
- Henville, C., and Chowdhury, R. (2021). Coordination of resistive reach of phase and ground distance elements. *Western Protective Relay Conference*, Spokane, WA.
- Omar, A. M. S., Osman, M. K., Ibrahim, M. N., Hussain, Z., and Abidin, A. F. (2020). Fault classification on transmission line using LSTM network. *Indonesian Journal of Electrical Engineering and Computer Science*, 20(1), 231–238. https://doi.org/10.11591/ijeecs.v20.i1.pp231-238
- Pascanu, R., Mikolov, T., and Bengio, Y. (2013). On the difficulty of training recurrent neural networks. *Proceedings of the 30th International Conference on Machine Learning*, 1310–1318.
- Yumurtaci, M., et al. (2016). Classification of short-circuit faults in high-voltage energy transmission line using energy of instantaneous active power components-based common vector approach. *Turkish Journal of Electrical Engineering & Computer Sciences*, 24, 1901–1915. https://doi.org/10.3906/elk-1312-131

