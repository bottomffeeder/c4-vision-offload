#!/usr/bin/env python3
_CLI_DESCRIPTION = """Audit retained VERIFY packets and optionally export paired labeling rasters, offline."""
import argparse
import hashlib
import json
from pathlib import Path
import sys
import subprocess
sys.dont_write_bytecode = True


def main():
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION)
    p.add_argument('--runtime', type=Path, required=True)
    p.add_argument('--session', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--export-every', type=int, default=0)
    p.add_argument('--latest', type=int, help='Session is a copied runs root; audit its N newest PASS VERIFY folders')
    a = p.parse_args()
    if a.export_every < 0:
        p.error('export-every must be nonnegative')
    if a.latest:
        runtime_sha = hashlib.sha256((a.runtime/'identity.json').read_bytes()).hexdigest()
        candidates = []
        for report in a.session.glob('VERIFY_*/comparison.json'):
            data = json.loads(report.read_text())
            if (data.get('result_status') == 'PASS' and data.get('verified_frames', 0) >= 200 and
                    data.get('identity', {}).get('identity_record_sha256') == runtime_sha):
                candidates.append(report)
        chosen = sorted(candidates, key=lambda p: p.stat().st_mtime)[-a.latest:]
        if a.latest < 1 or len(chosen) != a.latest:
            p.error('Not enough retained PASS scenes')
        a.output.mkdir(parents=True, exist_ok=False)
        (a.output/'selection.json').write_text(json.dumps(list(map(str, chosen)), indent=2)+'\n')
        for report in chosen:
            subprocess.run([sys.executable, '-B', __file__, '--runtime', str(a.runtime), '--session', str(report.parent),
                            '--output', str(a.output/report.parent.name), '--export-every', str(a.export_every)], check=True)
        return
    sys.path.insert(0, str(a.runtime.resolve()))
    import identity
    import image
    from packet import check, verify_pair, ROI_FIELDS
    from roi import background, reference, FastROI
    from PIL import Image
    ident = identity.check(native=False)
    a.output.mkdir(parents=True, exist_ok=False)
    source = json.loads((a.session/'comparison.json').read_text())
    if source.get('identity', {}).get('identity_record_sha256') != ident['identity_record_sha256']:
        raise ValueError('VERIFY belongs to a different receiver/runtime identity')
    count = source['requested_frames']
    cal, counts, records, manifest, labels, checks = [], {'CROP': 0, 'FULL': 0}, [], [], [], []
    bg = quick = None
    crc = None
    for fid in range(1, count+5):
        paths = [a.session/f'frame{fid:04d}_{family}.packet' for family in ('pfr5', 'pfr4')]
        packets = [path.read_bytes() for path in paths]
        for path, raw in zip(paths, packets):
            manifest.append(dict(file=str(path.resolve()), bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest()))
        (crop, m), (full, n) = [check(raw, 'VERIFY') for raw in packets]
        verify_pair(*packets, crop, full, m, n)
        if m['frame_id'] != fid:
            raise ValueError(f'Wrong source ID at {fid}')
        records += [m, n]
        if fid <= 4:
            if m['kind'] != 'FULL' or not m['calibration']:
                raise ValueError('Invalid calibration')
            cal.append(full)
            if fid == 4:
                bg, crc = background(cal)
                if crc != m['background_crc32'] or crc != source['background_crc32']:
                    raise ValueError('Background CRC mismatch')
                quick = FastROI(bg)
                if (a.session/'background.luma.bin').exists() and (a.session/'background.luma.bin').read_bytes() != bg.tobytes():
                    raise ValueError('Stored background differs from exact rounded four-frame background')
            continue
        if m['background_crc32'] != crc:
            raise ValueError('Background changed')
        expected, fast = reference(full, bg), quick(full)
        bad = [k for k in ROI_FIELDS if m[k] != expected[k] or fast[k] != expected[k]]
        if bad:
            raise ValueError(f'Frame {fid}: {bad}')
        counts[m['kind']] += 1
        checks.append(dict(frame_id=fid, kind=m['kind'], box=m['box'],
                           tail_cycles=m['processing_cycles'], hit=m['speculative_hit'],
                           lane=m['selected_lane'], roi={k: m[k] for k in ROI_FIELDS}))
        if a.export_every and (fid-5) % a.export_every == 0:
            for tag, raw, meta in (('full', full, n), ('received', crop, m)):
                picture = image.rotate(image.rgb(raw, meta['width'], meta['height']), 270)
                Image.fromarray(picture).save(a.output/f'frame{fid:04d}_{tag}.png')
            labels.append(dict(frame_id=fid, source_session=str(a.session.resolve()), rotation=270,
                               crop_sensor_box=m['box'], crop_kind=m['kind'],
                               full_image=f'frame{fid:04d}_full.png', received_image=f'frame{fid:04d}_received.png',
                               person_present=None, person_boxes_display_xyxy=None,
                               notes='Label from FULL image first; display coordinates after rotation; not YOLO truth'))
        if (fid-4) % 50 == 0:
            print(a.session.name, fid-4, '/', count, flush=True)
    if source['result_status'] != 'PASS' or source['verified_frames'] != count or source['crop_frames'] != counts['CROP']:
        raise ValueError('Retained report differs from independently decoded counts')
    for actual, stored in zip(checks, source['checks'], strict=True):
        for key, value in actual.items():
            if value != stored[key]:
                raise ValueError(f"Recorded check differs: frame {actual['frame_id']} {key}")
    from link import associate
    native = json.loads((a.session/'receiver.json').read_text())
    associated = associate(native, records, True)
    result = dict(status='PASS', frames=count, counts=counts, background_crc32=crc,
                  report_identity=source['identity'], parser_identity=ident['identity_record_sha256'],
                  scope='Offline CRC, all ROI fields, two Pi implementations, crop/full pixels and native association. Not a live gate or throughput run.',
                  native=associated, leading_link_fill_bursts=native.get('leading_link_fill_bursts'),
                  source_comparison_sha256=hashlib.sha256((a.session/'comparison.json').read_bytes()).hexdigest())
    for name, data in [('audit.json', result), ('packet_manifest.json', manifest), ('labels.json', labels)]:
        (a.output/name).write_text(json.dumps(data, indent=2)+'\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
