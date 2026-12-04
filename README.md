# C4 Vision Offload

Source companion for the bachelor's thesis *Design and Evaluation of a Cyclone 10 LP FPGA Front End for Offloading Region-of-Interest Extraction from a Raspberry Pi 5 in Vision-Based Intrusion Detection*.

C4 captures RGB565 frames from the OV7670 camera. An 8-bit parallel link transfers full images, crops, or an EMPTY notice to a Raspberry Pi 5. The three campaign configurations share the same camera, FPGA, link, receiver, and detector.

| Mode | FPGA sends | Raspberry Pi processes |
| --- | --- | --- |
| A0 | Full frames | Full images |
| A1 | Full frames | Computes the region of interest in software and submits selected crops |
| A2 | FPGA-selected crops or an EMPTY notice | Submits received crops and skips detection for EMPTY |

## Source map

| Start here | Purpose |
| --- | --- |
| [Quartus project](fpga/quartus/camera_parallel_frontend_c4.qpf) | Cyclone 10 LP project, pin assignments, and timing constraints |
| [FPGA top level](fpga/rtl/c4/c4_frame_writer.sv) | Camera capture, background reference, region selection, memory scheduling, and packet generation |
| [Packet builder](fpga/rtl/c4/c4_packet_bytes.sv) and [parallel transmitter](fpga/rtl/parallel_camera_burst200_gap20.sv) | Packet layout and link handshaking |
| [Native receiver](pi/runtime/receiver.c) and [packet parser](pi/runtime/packet.py) | RP1 programmable I/O, direct memory access, and packet validation |
| [Software ROI](pi/runtime/roi.py), [image conversion](pi/runtime/image.py), and [detector](pi/runtime/detector.py) | Raspberry Pi preprocessing and NCNN inference |
| [Run modes](pi/runtime/run.py) and [verification](pi/runtime/verify.py) | A0/A1/A2 measurement pipeline and paired-packet checks |
| [E1/E2](campaign/e1-e2/) and [E3](campaign/e3/) | Archived campaign launchers and E1/E2 analysis |
| [VERIFY audit](campaign/verification/audit_c4_verify.py) | Offline audit for saved C4 verification packets |

The shared runtime contains optional sensor code. The thesis campaign ran with sensors and fusion disabled. The repository contains source and project constraints. The [Appendix F evidence bundle](evidence/) provides selected measurement tables, simulation ledgers, and score reports. Model weights, raw run recordings, images, generated bitstreams, evidence receipts, and the separate C4R and C4D builds are excluded.

## Build and inspect

Open the project in Quartus Prime Lite 20.1 with Cyclone 10 LP device support. The project targets `10CL025YU256I7G` and uses the selected seed 2 settings. From `fpga/quartus`, run `quartus_map camera_parallel_frontend_c4 --analysis_and_elaboration` to check elaboration.

The native receiver targets Raspberry Pi 5 on Linux. Its build script expects the [Raspberry Pi piolib checkout](https://github.com/raspberrypi/utils/tree/e0484c848f9c9d1aecc7bd0738930db97bcf18df/piolib) and the matching `libpio.a` at the paths defined in [build_receiver.sh](pi/runtime/build_receiver.sh). The Python runtime uses NumPy, OpenCV, and NCNN. Live inference requires the matching model manifest and weights. Archived launcher scripts also expect the original Pi configuration and campaign receipts.

The offline Python check accepts a directory of retained `VERIFY` packet pairs. Run from `pi/runtime` with NumPy and OpenCV installed, replacing the two paths with local directories. The output directory must be new.

```sh
python3 identity.py prepare
python3 verify.py --from /path/to/verify-packets --output /path/to/new-check
```

## Provenance

The FPGA file set follows the project selected from source commit `e955b3ff585291a8c9a8c8df4fb280540c77b722`. The runtime file set follows the frozen v7 profile with original identity SHA-256 `4e354b32bfde44686025aeda89e88d7d25afd2dab751989aabfc58b3f69588e2`.

This is a comment-stripped source snapshot for inspection. Tool directives expressed as comments and shell interpreter lines are retained where they affect the build or execution. The edited source has different hashes. The original campaign receipts and its gate apply to the frozen sources and artifacts, and the release does not change those checks.
