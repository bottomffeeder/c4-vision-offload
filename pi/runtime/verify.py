#!/usr/bin/env python3
_CLI_DESCRIPTION = """VERIFY: prove the FPGA's crops and ROI fields bit-exact against the Pi, frame by frame.

In VERIFY mode the FPGA sends every frame twice: its normal packet (PFR5: the crop),
then the whole stored frame (PFR4). For each frame the Pi checks that
  1. both packets carry the same ROI2 record and capture timing,
  2. the crop pixels equal the same rectangle cut from the full frame,
  3. reference() and FastROI, computed from the full frame and the Pi's own
     background, reproduce every FPGA ROI field.
A run may only start with a VERIFY PASS made by this exact runtime (identity.gate).

  python verify.py --receipt R.json --output ~/mantis_runs/VERIFY_01 --confirm-empty      (live, ~1 min)
  python verify.py --from ~/mantis_runs/VERIFY_01 --output /tmp/recheck                     (offline recheck)
"""
import argparse
import json
from pathlib import Path
import statistics
import time

import identity
import image
from packet import ROI_FIELDS, check, decode, verify_pair
from roi import FastROI, background, reference


class Folder:

    def __init__(self, folder):
        self.folder = Path(folder).expanduser().resolve()

    def pair(self, fid):
        return [(self.folder/f'frame{fid:04d}_{family}.packet').read_bytes() for family in ('pfr5', 'pfr4')]


def main(argv=None):
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--frames', type=int, default=identity.VERIFY_FRAMES, help='frames after calibration (gate: >= 200)')
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--receipt', type=Path)
    p.add_argument('--from', dest='source', type=Path, help='re-check the saved packets of an earlier VERIFY')
    p.add_argument('--rotation', type=int, choices=image.ROTATIONS, default=0)
    p.add_argument('--confirm-empty', action='store_true', help='live: the scene is empty and the camera fixed')
    a = p.parse_args(argv)
    if not 1 <= a.frames <= 1000 or (not a.source and not (a.receipt and a.confirm_empty)):
        p.error('1..1000 frames; a live VERIFY needs --receipt and --confirm-empty')
    ident = identity.check(a.receipt, native=not a.source)
    out = a.output.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=False)
    receiver = folder = None
    checks, records, error, association = [], [], None, None
    crc = bg = fast = None
    calibration = []
    counts = dict(CROP=0, FULL=0)
    started = time.monotonic()
    try:
        if a.source:
            folder = Folder(a.source)
        else:
            from link import Receiver, associate
            receiver = Receiver(out, 'VERIFY', 2*(a.frames+4))
        for fid in range(1, a.frames+5):
            if folder:
                first, second = folder.pair(fid)
                (crop, m5), (full, m4) = check(first, 'VERIFY'), check(second, 'VERIFY')
            else:
                first = receiver.packet(time.monotonic()+120)
                second = receiver.packet(time.monotonic()+120)
                (crop, m5), (full, m4) = decode(first), decode(second)
                for name, data in ((f'frame{fid:04d}_pfr5.packet', first), (f'frame{fid:04d}_pfr4.packet', second)):
                    (out/name).write_bytes(data)
            records += [m5, m4]
            if m5['frame_id'] != fid or (fid > 4 and m5['background_crc32'] != crc):
                raise ValueError(f'Frame {m5["frame_id"]} out of sequence or from another calibration (expected {fid})')
            compared = verify_pair(first, second, crop, full, m5, m4)
            if fid <= 4:
                if m5['kind'] != 'FULL' or not m5['calibration']:
                    raise ValueError('Calibration frame is not FULL')
                image.save_png(out/f'calibration{fid}.png', full, m4, a.rotation)
                calibration.append(full)
                if fid == 4:
                    bg, crc = background(calibration)
                    if crc != m5['background_crc32']:
                        raise ValueError(f'Pi background CRC {crc} differs from the FPGA ({m5["background_crc32"]})')
                    (out/'background.luma.bin').write_bytes(bg.tobytes())
                    fast = FastROI(bg)
                    print('Calibration PASS: background CRC matches. Now stand in view and move until FINISHED.', flush=True)
                continue
            expected, quick = reference(full, bg), fast(full)
            mismatched = [k for k in ROI_FIELDS if m5[k] != expected[k] or quick[k] != expected[k]]
            if mismatched:
                raise ValueError(f'Frame {fid}: Pi and FPGA ROI differ in {mismatched}: '
                                 f'FPGA {[m5[k] for k in mismatched]}, Pi {[expected[k] for k in mismatched]}')
            counts[m5['kind']] += 1
            checks.append(dict(frame_id=fid, kind=m5['kind'], box=m5['box'], compared_bytes=compared,
                               tail_cycles=m5['processing_cycles'], hit=m5['speculative_hit'],
                               lane=m5['selected_lane'], roi={k: m5[k] for k in ROI_FIELDS}))
            if (fid-4) % 25 == 0 or fid == a.frames+4:
                print(f'VERIFY {fid-4}/{a.frames}: {counts["CROP"]} CROP, {counts["FULL"]} FULL, all exact', flush=True)
        if receiver:
            receiver.close(stop=False)
            association = associate(json.loads((out/'receiver.json').read_text()), records, True)
    except (Exception, KeyboardInterrupt) as exc:
        error = f'{type(exc).__name__}: {exc}'
    finally:
        if receiver and not receiver.closed:
            receiver.close()
    status = 'FAIL' if error or len(checks) != a.frames else 'PASS' if counts['CROP'] else 'INCONCLUSIVE_NO_CROP'
    tails = [c['tail_cycles']/50e6 for c in checks]
    report = dict(revision='mantis-r2-verify-v1', mode='VERIFY', result_status=status, error=error,
                  offline_recheck_of=str(folder.folder) if folder else None,
                  identity=dict(identity_record_sha256=ident['identity_record_sha256'], SOF_sha256=ident['SOF_sha256'],
                                programming_receipt_sha256=ident.get('programming_receipt_sha256')),
                  requested_frames=a.frames, verified_frames=len(checks), crop_frames=counts['CROP'],
                  full_frames=counts['FULL'], background_crc32=crc, receiver=association,
                  speculation_hits=sum(c['hit'] for c in checks),
                  post_capture_tail_seconds=dict(median=statistics.median(tails), maximum=max(tails)) if tails else None,
                  seconds=time.monotonic()-started, checks=checks)
    with (out/'comparison.json').open('x') as stream:
        json.dump(report, stream, indent=2)
    print(f'VERIFY {status}: {len(checks)}/{a.frames} frames ({counts["CROP"]} CROP); {out/"comparison.json"}', flush=True)
    if error:
        print(error, flush=True)
    return 0 if status == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(main())
