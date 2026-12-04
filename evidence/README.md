# Evidence for Appendix F

This folder accompanies the source code. The records below follow the manuscript’s objectives. The campaign tables, simulation ledgers, and result reports are copies of the archived outputs. The qualification files contain the saved numeric fields needed for the delivery-rate calculation. Appendix C of the manuscript gives the evidence index. Appendix D gives the full formulas.

| Objective | Start here | What to check |
| --- | --- | --- |
| 1. Camera and foreground | [Board timing report](link/D4_RESULT_20261130.md) and [stage ledger](simulation/criterion_f_stages.csv) | Divide the 50 MHz clock by the 1,599,360-clock frame period. The ledger contains 128 synthetic and 20 retained real-frame cases. |
| 2. Crop retrieval | [Directed crop ledger](simulation/criterion_f_boxes.csv) | Check the 1,186 case verdicts, byte counts, and expected payload hashes. The manuscript also reports the separate archived comparison of 48 hardware crops. |
| 3. Parallel link | [Qualification summary](link/TEST_A0_04/summary.json), [validation timestamps](link/TEST_A0_04/frames.jsonl), and [stall report](link/D4_RESULT_20261130.md) | Divide the 9,041 intervals by the span between the first and last validation. The report describes seven observable board waits. |
| 4. Pi integration | [Frame counts](campaign/frame-fate.csv) and [CPU records](campaign/cpu-rss.csv) | Filter to the 180 s rows for the traffic and skip counts. Use the `runner+receiver` rows for processor use. |
| 5. Mode comparison | [Workload means](campaign/workload-summary.csv), [frame counts](campaign/frame-fate.csv), [run latency](campaign/latency-per-run.csv), [energy](campaign/energy.csv), [main accuracy](accuracy/SCORE.md), and [lighting supplement](accuracy/LIGHTING_RESULT.md) | Follow the worked examples in Appendix F. The main accuracy and lighting supplement results use separate clip sets. |

The qualification JSONL retains the original frame IDs and monotonic timestamps for the 300 s measurement window. Its companion summary retains the relevant measurement fields and records the two endpoint timestamps. The frame files contain no image data. The bundle also excludes clips, raw packet payloads, model files, and annotation images. Result reports may name files preserved in the local archive.

The working example for the E2 traffic reduction uses the arithmetic mean across the three accepted runs per mode. Each run contributes its packet bytes divided by its validated inputs. The denominator includes EMPTY notices. The E2 A2 and A1 means are 213.524 and 614.528 kB per input.
