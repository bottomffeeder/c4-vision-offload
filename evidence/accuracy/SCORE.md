# Part 5 scoring (step 4) and criteria check (step 5): 2026-11-30T23:38:41+08:00

Labels: frozen 2026-11-30T23:27:14+08:00 (selection `b66cd50a`, labels_final `197b2f7e`, review `51999946`), hashes verified before scoring. Detections: C4R board cohort (frozen v7 runtime on the Pi), PASS attempts only. Score > 0.25, person; one-to-one IoU >= 0.50 on the human FULL boxes in sensor coordinates. Tool `score_part5.py` (sha256 `6beb3e52c9d2`).

Person conditions (pooled for criterion C): WALK, STILL, EDGE, TWO, LIGHT, LOWLIGHT. EMPTY and NONPERSON were staged without a person; any person labelled in them still counts in their own rows and in Overall.

## Criteria

| Criterion | Verdict | Data |
|---|---|---|
| C: every scored frame passes VERIFY integrity | MET | 480 scored frames, all from clips the part5 audit marks PASS (24/24); each frame's replayed pixels equal its original |
| C: A2 recall within 10 points of A0 (pooled) | NOT MET | A0 81.2 %, A2 52.6 %, difference -28.53 points |
| C: A2 precision within 5 points of A0 (pooled) | NOT MET | A0 96.2 %, A2 76.2 %, difference -20.00 points |
| C: false EMPTY per condition (no threshold) | REPORTED | EMPTY 0, NONPERSON 0, WALK 0, STILL 0, EDGE 1, TWO 0, LIGHT 0, LOWLIGHT 3 |
| C overall | **NOT MET** | |
| D: review, agreement, resolution, freeze before scoring | **MET** | 48/48 reviewed, 48 agreed (rate 1.0), 0 unclear flags, 0 disagreements; labels frozen 2026-11-30T23:27:14+08:00; this scoring ran 2026-11-30T23:38:41+08:00 and is the first comparison of detector output with the labels |
| J: clamp what-if | GEOMETRY ONLY: detector results on the changed crops are not available offline | 44 of 480 crops change; payload x1.1093; pooled recall bounds [0.5265, 0.6176] |

## Results

### Pooled over person conditions (360 frames, 340 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 276 | 11 | 64 | 81.2 % [0.7661, 0.8519] | 96.2 % [0.9325, 0.9807] | 0.8804 | 0/295 (0) | 0/65 |
| A1 | 179 | 56 | 161 | 52.6 % [0.4719, 0.5806] | 76.2 % [0.702, 0.8147] | 0.6226 | 4/295 (4) | 0/65 |
| A2 | 179 | 56 | 161 | 52.6 % [0.4719, 0.5806] | 76.2 % [0.702, 0.8147] | 0.6226 | 4/295 (4) | 0/65 |

### Overall, all 8 conditions (480 frames, 348 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 282 | 15 | 66 | 81.0 % [0.7651, 0.8502] | 95.0 % [0.9181, 0.9715] | 0.8744 | 0/303 (0) | 1/177 |
| A1 | 181 | 59 | 167 | 52.0 % [0.4662, 0.5737] | 75.4 % [0.6947, 0.8073] | 0.6156 | 4/303 (4) | 1/177 |
| A2 | 181 | 59 | 167 | 52.0 % [0.4662, 0.5737] | 75.4 % [0.6947, 0.8073] | 0.6156 | 4/303 (4) | 1/177 |

### EMPTY (60 frames, 0 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 0 | 0 | 0 | n/a  | n/a  | n/a | 0/0 (0) | 0/60 |
| A1 | 0 | 0 | 0 | n/a  | n/a  | n/a | 0/0 (0) | 0/60 |
| A2 | 0 | 0 | 0 | n/a  | n/a  | n/a | 0/0 (0) | 0/60 |

### NONPERSON (60 frames, 8 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 6 | 4 | 2 | 75.0 % [0.3491, 0.9681] | 60.0 % [0.2624, 0.8784] | 0.6667 | 0/8 (0) | 1/52 |
| A1 | 2 | 3 | 6 | 25.0 % [0.0319, 0.6509] | 40.0 % [0.0527, 0.8534] | 0.3077 | 0/8 (0) | 1/52 |
| A2 | 2 | 3 | 6 | 25.0 % [0.0319, 0.6509] | 40.0 % [0.0527, 0.8534] | 0.3077 | 0/8 (0) | 1/52 |

### WALK (60 frames, 44 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 38 | 1 | 6 | 86.4 % [0.7265, 0.9483] | 97.4 % [0.8652, 0.9994] | 0.9157 | 0/44 (0) | 0/16 |
| A1 | 22 | 12 | 22 | 50.0 % [0.3456, 0.6544] | 64.7 % [0.4649, 0.8025] | 0.5641 | 0/44 (0) | 0/16 |
| A2 | 22 | 12 | 22 | 50.0 % [0.3456, 0.6544] | 64.7 % [0.4649, 0.8025] | 0.5641 | 0/44 (0) | 0/16 |

### STILL (60 frames, 52 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 50 | 0 | 2 | 96.2 % [0.8679, 0.9953] | 100.0 % [0.9289, 1.0] | 0.9804 | 0/52 (0) | 0/8 |
| A1 | 27 | 21 | 25 | 51.9 % [0.3763, 0.6599] | 56.2 % [0.4118, 0.7052] | 0.54 | 0/52 (0) | 0/8 |
| A2 | 27 | 21 | 25 | 51.9 % [0.3763, 0.6599] | 56.2 % [0.4118, 0.7052] | 0.54 | 0/52 (0) | 0/8 |

### EDGE (60 frames, 49 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 23 | 1 | 26 | 46.9 % [0.3253, 0.6173] | 95.8 % [0.7888, 0.9989] | 0.6301 | 0/49 (0) | 0/11 |
| A1 | 16 | 0 | 33 | 32.6 % [0.1995, 0.4754] | 100.0 % [0.7941, 1.0] | 0.4923 | 1/49 (1) | 0/11 |
| A2 | 16 | 0 | 33 | 32.6 % [0.1995, 0.4754] | 100.0 % [0.7941, 1.0] | 0.4923 | 1/49 (1) | 0/11 |

### TWO (60 frames, 96 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 79 | 6 | 17 | 82.3 % [0.7317, 0.8933] | 92.9 % [0.8527, 0.9737] | 0.8729 | 0/51 (0) | 0/9 |
| A1 | 72 | 14 | 24 | 75.0 % [0.6512, 0.8328] | 83.7 % [0.742, 0.908] | 0.7912 | 0/51 (0) | 0/9 |
| A2 | 72 | 14 | 24 | 75.0 % [0.6512, 0.8328] | 83.7 % [0.742, 0.908] | 0.7912 | 0/51 (0) | 0/9 |

### LIGHT (60 frames, 48 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 47 | 3 | 1 | 97.9 % [0.8893, 0.9995] | 94.0 % [0.8345, 0.9875] | 0.9592 | 0/48 (0) | 0/12 |
| A1 | 42 | 8 | 6 | 87.5 % [0.7475, 0.9527] | 84.0 % [0.7089, 0.9283] | 0.8571 | 0/48 (0) | 0/12 |
| A2 | 42 | 8 | 6 | 87.5 % [0.7475, 0.9527] | 84.0 % [0.7089, 0.9283] | 0.8571 | 0/48 (0) | 0/12 |

### LOWLIGHT (60 frames, 51 persons)

| Arm | TP | FP | FN | Recall (95 % CI) | Precision (95 % CI) | F1 | False EMPTY frames (persons) | No-person frames with an FP |
|---|---:|---:|---:|---|---|---:|---|---|
| A0 | 39 | 0 | 12 | 76.5 % [0.6251, 0.8721] | 100.0 % [0.9097, 1.0] | 0.8667 | 0/51 (0) | 0/9 |
| A1 | 0 | 1 | 51 | 0.0 % [0.0, 0.0698] | 0.0 % [0.0, 0.975] | 0.0 | 3/51 (3) | 0/9 |
| A2 | 0 | 1 | 51 | 0.0 % [0.0, 0.0698] | 0.0 % [0.0, 0.975] | 0.0 | 3/51 (3) | 0/9 |

## Paired comparisons (exact McNemar on the same labelled persons)

| Set | Pair | Persons | Only first | Only second | p |
|---|---|---:|---:|---:|---:|
| pooled | A0 vs A2 | 340 | 102 | 5 | 0.0 |
| pooled | A0 vs A1 | 340 | 102 | 5 | 0.0 |
| pooled | A1 vs A2 | 340 | 0 | 0 | 1.0 |
| NONPERSON | A0 vs A2 | 8 | 4 | 0 | 0.125 |
| WALK | A0 vs A2 | 44 | 16 | 0 | 3.1e-05 |
| STILL | A0 vs A2 | 52 | 23 | 0 | 0.0 |
| EDGE | A0 vs A2 | 49 | 9 | 2 | 0.06543 |
| TWO | A0 vs A2 | 96 | 10 | 3 | 0.092285 |
| LIGHT | A0 vs A2 | 48 | 5 | 0 | 0.0625 |
| LOWLIGHT | A0 vs A2 | 51 | 39 | 0 | 0.0 |

## A2 crop coverage of each labelled person (fraction of the box inside the FPGA window; EMPTY = 0)

| Condition | Persons | Median | Min | Fully inside | Below 0.5 | Zero |
|---|---:|---:|---:|---:|---:|---:|
| NONPERSON | 8 | 0.5191 | 0.049 | 0 | 4 | 0 |
| WALK | 44 | 0.6033 | 0.0417 | 1 | 15 | 0 |
| STILL | 52 | 0.5612 | 0.1989 | 0 | 18 | 0 |
| EDGE | 49 | 0.7851 | 0.0 | 3 | 16 | 1 |
| TWO | 96 | 0.7735 | 0.0323 | 14 | 5 | 0 |
| LIGHT | 48 | 0.9622 | 0.134 | 22 | 6 | 0 |
| LOWLIGHT | 51 | 0.0554 | 0.0 | 0 | 51 | 3 |

## A2 outcome per labelled person by cause (diagnostic, never a replacement for scoring)

| Condition | Found | Skipped as EMPTY | Cut by the crop | Missed on a crop that reached YOLO |
|---|---:|---:|---:|---:|
| NONPERSON | 2 | 0 | 6 | 0 |
| WALK | 22 | 0 | 22 | 0 |
| STILL | 27 | 0 | 25 | 0 |
| EDGE | 16 | 1 | 32 | 0 |
| TWO | 72 | 0 | 20 | 4 |
| LIGHT | 42 | 0 | 6 | 0 |
| LOWLIGHT | 0 | 3 | 48 | 0 |

A2 misses that A0 found: 106. A1 vs A2 on the scored frames: {'compared': 480, 'empty_decision_mismatch': 0, 'window_mismatch': 0}.

## Criterion J (clamp what-if)

GEOMETRY ONLY: detector results on the changed crops are not available offline. Rule: for a valid ROI with successful projection select P if 10*area(C) <= 3*area(P), else C (C4 otherwise). J recall/precision/F1 need the frozen detector (NCNN FP16 on the Pi) run on the changed crops; no hardware in this session and no NCNN on the laptop. Unchanged frames give A2's result exactly.

- Crops changed: 44 of 480 (EMPTY 0, NONPERSON 13, WALK 5, STILL 10, EDGE 5, TWO 0, LIGHT 1, LOWLIGHT 10)
- Crop pixel bytes: A2 44050042, J 48863854 (x1.1093)
- Labelled persons on changed frames: 35 (A2 found 0)
- Pooled person-condition recall under J lies in [0.5265, 0.6176] (all changed-frame persons missed / all found).

## Detections used

Attempts (PASS in COHORT_status.jsonl): ARMS_FULL_01_try1, ARMS_FULL_02_try1, ARMS_FULL_03_try1, ARMS_FULL_05_try1, ARMS_FULL_07_try1, ARMS_FULL_08_try1, ARMS_FULL_09_try1, ARMS_FULL_10_try1, ARMS_FULL_11_try1, ARMS_FULL_12_try1, ARMS_FULL_13_try2, ARMS_FULL_15_try1, ARMS_FULL_17_try1, ARMS_FULL_18_try1, ARMS_FULL_19_try1, ARMS_FULL_20_try1, ARMS_FULL_21_try1, ARMS_FULL_23_try1, ARMS_FULL_24_try1, ARMS_FULL_25_try1, ARMS_FULL_26_try1, ARMS_FULL_29_try1, ARMS_FULL_30_try1, ARMS_FULL_31_try1, ARMS_SKIP_01_try1, ARMS_SKIP_02_try1, ARMS_SKIP_03_try1, ARMS_SKIP_05_try1, ARMS_SKIP_07_try1, ARMS_SKIP_08_try1, ARMS_SKIP_09_try1, ARMS_SKIP_10_try1, ARMS_SKIP_11_try1, ARMS_SKIP_12_try1, ARMS_SKIP_13_try1, ARMS_SKIP_15_try1, ARMS_SKIP_17_try1, ARMS_SKIP_18_try1, ARMS_SKIP_19_try1, ARMS_SKIP_20_try1, ARMS_SKIP_21_try1, ARMS_SKIP_23_try1, ARMS_SKIP_24_try1, ARMS_SKIP_25_try1, ARMS_SKIP_26_try1, ARMS_SKIP_29_try1, ARMS_SKIP_30_try2, ARMS_SKIP_31_try1.
Superseded / not used: ARMS_FULL_13_try1 (FAIL); ARMS_SKIP_30_try1 (NO END RECORD).
Binding: A0/A1 FULL echo pixels == original PFR4 pixels; A2 crop pixels == original window; A2 ROI fields == frozen reference; background CRC equal.
