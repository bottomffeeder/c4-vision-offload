#!/usr/bin/env python3
_CLI_DESCRIPTION = """One measured MANTIS run.

  A0  full frame   FPGA in FULL mode; YOLO on every whole frame (no ROI).
  A1  Pi ROI       FPGA in FULL mode; the Pi computes the ROI (FastROI), crops, skips empty frames.
  A2  FPGA ROI     FPGA in CROP_SKIP mode; only CROPs carry pixels, EMPTY frames are 128-byte notes.

Calibration (frames 1-4), then a warm-up, then the timed measurement window.
Example:  python run.py --arm A2 --seconds 180 --scene E1_A2_01 --output ~/mantis_runs/E1_A2_01 \\
              --receipt C3-r2-receipt.json --gate ~/mantis_runs/VERIFY_01/comparison.json --confirm-empty
"""
import argparse
import json
import os
from pathlib import Path
import resource
import statistics
import threading
import time

import numpy as np

import identity
import image
from detector import input_size
from link import Receiver, associate
from packet import FULL_BOX, ROI_FIELDS, decode
from roi import FastROI, background

ARMS = {'A0': ('full', 'FULL'), 'A1': ('pi', 'FULL'), 'A2': ('fpga', 'CROP_SKIP')}
PACKET_CEILING = 60000
FULL_PIXELS = 307200


def stats(values):
    values = [float(v) for v in values if v is not None]
    return dict(count=len(values), median=statistics.median(values) if values else None,
                p95=float(np.percentile(values, 95)) if values else None)


def rate(times):
    return (len(times)-1)/(times[-1]-times[0]) if len(times) > 1 and times[-1] > times[0] else None


def write_json(path, value):
    with Path(path).open('x') as stream:
        json.dump(value, stream, indent=2, allow_nan=False)
        stream.write('\n')


def main(argv=None):
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--arm', choices=ARMS, required=True)
    p.add_argument('--seconds', type=float, required=True, help='measurement window, 1..1800 s')
    p.add_argument('--warmup-seconds', type=float, default=10)
    p.add_argument('--scene', required=True, help='run label recorded in the results')
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--receipt', type=Path, required=True, help='programming receipt (identity.py receipt)')
    p.add_argument('--gate', type=Path, required=True, help='comparison.json of a VERIFY PASS with this runtime')
    p.add_argument('--manifest', type=Path, default=Path('~/fpga-yolo-models/ncnn008/manifest.json'))
    p.add_argument('--precision', choices=('fp16', 'fp32'), default='fp16')
    p.add_argument('--yolo-threads', type=int, choices=(1, 2, 3, 4), default=4)
    p.add_argument('--rotation', type=int, choices=image.ROTATIONS, default=0, help='camera mounting, clockwise')
    p.add_argument('--sensors', choices=('off', 'on'), default='off')
    p.add_argument('--radar-uart', choices=('off', 'on'), default='off')
    p.add_argument('--trigger', choices=('none', 'fusion'), default='none')
    p.add_argument('--live-preview', action='store_true', help='demo: live_crop.png; the run is not measurement-eligible')
    p.add_argument('--live-preview-hz', type=float, default=5)
    p.add_argument('--confirm-empty', action='store_true', help='required: the scene is empty and the camera fixed')
    a = p.parse_args(argv)
    if not a.confirm_empty or not a.scene.strip():
        p.error('--confirm-empty and --scene are required')
    if not 1 <= a.seconds <= 1800 or not 0 <= a.warmup_seconds <= 60 or not 1 <= a.live_preview_hz <= 5:
        p.error('--seconds 1..1800, --warmup-seconds 0..60, --live-preview-hz 1..5')
    if (a.sensors == 'off' and (a.radar_uart == 'on' or a.trigger == 'fusion')) or (a.trigger == 'fusion' and a.arm != 'A2'):
        p.error('--radar-uart and --trigger fusion need --sensors on; the trigger needs arm A2')
    arm, mode = ARMS[a.arm]

    ident = identity.check(a.receipt)
    gate = identity.gate(a.gate, ident)
    out = a.output.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=False)
    transport = dict(receiver_revision='mantis-r2-receiver-c3-v7',
                     body_dma_policy='packet-bounded-prequeue2-over32768',
                     DMA_buffer_bytes=32768, DMA_buffer_count=2,
                     scheduling='inherited; no priority or affinity override',
                     runner_affinity_at_start=sorted(os.sched_getaffinity(0)) if hasattr(os, 'sched_getaffinity') else None)
    from fusion import PARAMETERS
    write_json(out/'run_metadata.json', dict(
        revision='mantis-r2-run-v1', arm=arm, arm_label=a.arm, mode=mode, scene=a.scene, seconds=a.seconds,
        warmup_seconds=a.warmup_seconds, rotation=a.rotation, sensors=a.sensors, radar_uart=a.radar_uart,
        trigger=a.trigger, fusion_parameters=PARAMETERS, live_preview=a.live_preview, yolo_threads=a.yolo_threads,
        precision=a.precision, transport=transport, identity_record_sha256=ident['identity_record_sha256'],
        programming_receipt_sha256=ident['programming_receipt_sha256'], verify_gate=gate,
        coordinates='packets, ROI2 and the Pi ROI are in sensor space; rotation applies only to YOLO input and pictures'))

    lock = threading.Lock()
    log = (out/'frames.jsonl').open('x')
    frames, results = {}, []
    receiver = worker = telemetry = sensors = fusion = None
    error = cpu = None
    start = end = cpu_first = None
    sensor_report = trigger_report = worker_report = native_association = None
    evidence = {}

    def write(row):
        with lock:
            log.write(json.dumps(row, allow_nan=False)+'\n')
            log.flush()

    def on_result(result):
        source = frames[result['received_index']]
        if source['frame_id'] != result['frame_id'] or source['box'] != result['box']:
            raise ValueError('YOLO result does not match the frame it came from')
        results.append(result)
        write(result)
        if fusion:
            fusion.result(result)

    try:
        from worker import Worker
        manifest = a.manifest.expanduser().resolve()
        worker = Worker(dict(manifest=str(manifest), manifest_sha256=identity.MANIFEST_SHA256, threads=a.yolo_threads,
                             precision=a.precision, rotation=a.rotation, preview_hz=a.live_preview_hz,
                             preview_path=str(out/'live_crop.png') if a.live_preview else None), on_result)
        if a.sensors == 'on':
            from fusion import LiveFusion, Sensors
            sensors = Sensors(out, a.radar_uart)
            if a.trigger == 'fusion':
                fusion = LiveFusion(out, sensors)
        print(f'YOLO ready. MODE {mode}; keep the scene empty for four calibration frames.', flush=True)
        receiver = Receiver(out, mode, PACKET_CEILING)
        from telemetry import Telemetry
        pids = dict(runner=os.getpid(), receiver=receiver.process.pid, worker=worker.process.pid)
        if sensors:
            pids['sensor_logger'] = sensors.process.pid
        telemetry = Telemetry(out/'cpu.jsonl', lambda: pids)
        telemetry.start()

        def receive(expected, background_crc=None):
            packet = receiver.packet(min(time.monotonic()+120, end) if end else time.monotonic()+120)
            raw, m = decode(packet)
            if m['frame_id'] != expected or (background_crc and m['background_crc32'] != background_crc):
                raise ValueError(f'Frame {m["frame_id"]} out of sequence or from another calibration (expected {expected})')
            return packet, raw, m


        raws, received = [], []
        for fid in range(1, 5):
            if sensors:
                sensors.check()
            packet, raw, m = receive(fid)
            if m['kind'] != ('EMPTY' if mode == 'CROP_SKIP' else 'FULL') or not m['calibration']:
                raise ValueError('Calibration frame has the wrong kind for this MODE')
            (out/f'calibration{fid}.packet').write_bytes(packet)
            raws.append(raw)
            received.append(m)
            write(dict(event='calibration', frame_id=fid, kind=m['kind'], receive_timestamp_monotonic=time.monotonic()))
        crc = received[-1]['background_crc32']
        bg = None
        if mode == 'FULL':
            bg, own_crc = background(raws)
            if own_crc != crc:
                raise ValueError(f'Pi background CRC {own_crc} differs from the FPGA ({crc})')
            (out/'background.luma.bin').write_bytes(bg.tobytes())
        fast = FastROI(bg) if arm == 'pi' else None
        start = time.monotonic()+a.warmup_seconds
        end = start+a.seconds
        print(f'Calibration PASS (background pixels received: {mode == "FULL"}). Warm-up {a.warmup_seconds:g} s, '
              f'then {a.seconds:g} s of measurement; stops by itself.', flush=True)


        for fid in range(5, PACKET_CEILING+1):
            if worker.error:
                raise ValueError(worker.error)
            if sensors and not fusion:
                sensors.poll()
            if time.monotonic() >= end:
                break
            try:
                packet, raw, m = receive(fid, crc)
            except TimeoutError:
                if time.monotonic() >= end:
                    break
                raise
            now = time.monotonic()
            if cpu_first is None and now >= start:
                cpu_first = telemetry.sample('measurement_start')
            index = fid-4
            row = dict(event='capture', received_index=index, frame_id=fid, kind=m['kind'],
                       receive_timestamp_monotonic=now, in_measurement_window=start <= now <= end,
                       link_packet_bytes=m['packet_bytes'], link_payload_bytes=m['payload_bytes'],
                       raw_crc32=m['raw_crc32'], width=m['width'], height=m['height'],
                       roi={k: m[k] for k in ROI_FIELDS+('roi_not_computed', 'speculative_hit', 'speculative_fallback',
                                                          'selected_lane', 'fifo_hw_bucket', 'processing_cycles',
                                                          'median_cycles', 'capture_cycles', 'period_cycles',
                                                          'fpga_latency_cycles')})

            if arm == 'full':
                box = FULL_BOX
            elif arm == 'pi':
                t0 = time.monotonic()
                computed = fast(raw)
                row['pi_roi_seconds'] = time.monotonic()-t0
                row['pi_roi'] = computed
                box = None if computed['candidate_bbox'] is None else (
                    computed['raw_bbox'] if computed['projection_fallback'] else computed['candidate_bbox'])
            else:
                box = m['box'] if m['kind'] == 'CROP' else None
            row.update(box=box, imgsz_used=None if box is None else input_size(box, box == FULL_BOX),
                       host_crop=arm == 'pi' and box is not None and box != FULL_BOX,
                       selection='skipped' if box is None else 'full_frame' if box == FULL_BOX else 'roi')
            if row['host_crop']:
                row['selected_pixels'] = (box[2]-box[0]+1)*(box[3]-box[1]+1)
            else:
                row['selected_pixels'] = 0 if box is None else m['width']*m['height']
            frames[index] = row
            if fusion and fusion.frame(row):
                row['selection'] = 'trigger_gated'
            if row['selection'] == 'skipped':
                worker.clear()
            elif row['selection'] != 'trigger_gated':
                row['mailbox_accepted'] = worker.offer(raw, row)
            if raw and row['selection'] != 'trigger_gated':
                evidence.setdefault('first', (raw, m))
                evidence['latest'] = (raw, m)
            write(row)
        else:
            raise ValueError(f'{PACKET_CEILING}-packet ceiling reached before the measurement window ended')
        cpu_last = telemetry.sample('measurement_end')
        telemetry.finish()
        cpu = telemetry.summary(cpu_first, cpu_last) if cpu_first else None
        receiver.close()
        report = json.loads((out/'receiver.json').read_text())
        native_association = associate(report, received+[dict(frame_id=r['frame_id'], kind=r['kind'],
                                        packet_bytes=r['link_packet_bytes'], raw_crc32=r['raw_crc32'])
                                        for r in frames.values()], complete=False)
        worker_report = worker.finish()
        if worker_report['error'] or worker_report['exitcode']:
            raise ValueError(worker_report['error'] or 'YOLO process exit failure')
        if fusion:
            trigger_report = fusion.close(time.monotonic())
        if sensors:
            sensor_report = sensors.close()
    except (Exception, KeyboardInterrupt) as exc:
        error = f'{type(exc).__name__}: {exc}'
        if receiver and receiver.last_packet:
            (out/'last.packet').write_bytes(receiver.last_packet)
    finally:
        if telemetry and not telemetry.file.closed:
            telemetry.finish()
        if receiver and not receiver.closed:
            receiver.close()
        if receiver and receiver.partial:
            (out/'incomplete_tail.bin').write_bytes(receiver.partial)
        if worker and worker_report is None:
            worker_report = worker.finish(5)
        if fusion and not fusion.closed:
            try:
                trigger_report = fusion.close(time.monotonic())
            except Exception as exc:
                error = f'{error}; fusion: {exc}'
        if sensors and sensor_report is None:
            try:
                sensor_report = sensors.close(require_success=error is None)
            except Exception as exc:
                error = f'{error}; sensors: {exc}'
        log.close()


    for name, item in evidence.items():
        try:
            image.save_png(out/f'{name}.png', *item, a.rotation)
        except Exception as exc:
            error = f'{error}; evidence picture: {exc}' if error else f'evidence picture: {exc}'
    window = [r for r in frames.values() if r['in_measurement_window']]
    done = [r for r in results if frames[r['received_index']]['in_measurement_window'] and r['completed_at_monotonic'] <= end]
    cpu_bad = cpu is None or cpu['telemetry_incomplete'] or cpu['throttle_invalid']
    quiet = all(r['selection'] in ('skipped', 'trigger_gated') for r in window)
    enough = len(done) > 1 or (a.sensors == 'on' and arm == 'fpga' and (bool(done) or quiet))
    status = 'INVALID' if error or cpu_bad else 'VALID' if a.seconds >= 10 and len(window) > 1 and enough \
        else 'INSUFFICIENT_DURATION_OR_RESULTS'
    computed = [r for r in window if not r['roi']['roi_not_computed']]
    summary = dict(
        revision='mantis-r2-summary-v1', status=status, error=error,
        eligible_for_measurement=status == 'VALID' and not a.live_preview,
        arm=arm, arm_label=a.arm, mode=mode, scene=a.scene, requested_seconds=a.seconds,
        warmup_seconds=a.warmup_seconds, measurement_start_monotonic=start, measurement_end_monotonic=end,
        rotation=a.rotation, yolo_threads=a.yolo_threads, precision=a.precision, transport=transport,
        identity=dict(identity_record_sha256=ident['identity_record_sha256'], SOF_sha256=ident['SOF_sha256'],
                      programming_receipt_sha256=ident['programming_receipt_sha256'],
                      receiver_binary_sha256=ident['native_build']['binary_sha256']),
        verify_gate=gate,
        measurement_capture_frames=len(window),
        measurement_kind_counts={k: sum(r['kind'] == k for r in window) for k in ('FULL', 'CROP', 'EMPTY')},
        measurement_completed_inferences=len(done),
        measurement_skip_count=sum(r['selection'] == 'skipped' for r in window),
        trigger_gated_frames=sum(r['selection'] == 'trigger_gated' for r in window),
        capture_interval_fps=rate([r['receive_timestamp_monotonic'] for r in window]),
        inference_result_interval_fps=rate([r['completed_at_monotonic'] for r in done]),
        validation_to_result_seconds=stats(r['validation_to_result_seconds'] for r in done),
        yolo_seconds=stats(r['yolo_seconds'] for r in done),
        conversion_seconds=stats(r['conversion_seconds'] for r in done),
        queue_age_seconds=stats(r['queue_age_seconds'] for r in done),
        pi_roi_seconds_every_validated_frame=stats(r.get('pi_roi_seconds') for r in window) if arm == 'pi' else None,
        post_capture_tail_seconds=stats(r['roi']['processing_cycles']/50e6 for r in computed) if arm == 'fpga' else None,
        fpga_commit_to_end_seconds=stats(r['roi']['fpga_latency_cycles']/50e6 for r in window),
        pixel_packet_commit_to_end_seconds=stats(r['roi']['fpga_latency_cycles']/50e6 for r in window
                                                 if r['link_payload_bytes'] > 0),
        sensor_cadence_hz=50e6/statistics.median(periods) if (periods := [r['roi']['period_cycles'] for r in window
                                                                          if r['roi']['period_cycles']]) else None,
        hit_frames=sum(r['roi']['speculative_hit'] for r in window),
        fallback_frames=sum(r['roi']['speculative_fallback'] for r in window),
        selected_fraction_of_frame=stats(r['selected_pixels']/FULL_PIXELS for r in window if r['selection'] in ('roi', 'full_frame')),
        link_packet_bytes_per_frame=stats(r['link_packet_bytes'] for r in window),
        total_measurement_link_bytes=sum(r['link_packet_bytes'] for r in window),
        mailbox_lock_drops=(worker_report or {}).get('mailbox_lock_drops'),
        replaced_pending_frames=(worker_report or {}).get('replaced_pending_frames'),
        cpu=cpu, throttle_invalid=bool(cpu and cpu['throttle_invalid']),
        receiver=native_association, model_runtime=(worker_report or {}).get('runtime'),
        live_preview=a.live_preview, live_preview_completion=(worker_report or {}).get('completion'),
        sensors=dict(enabled=a.sensors == 'on', radar_uart=a.radar_uart, logger=sensor_report,
                     gap_count=sensor_report['sequence_gap_count'] if sensor_report else None),
        trigger=trigger_report, trigger_policy=a.trigger, fusion_parameters=PARAMETERS,
        runner_peak_rss_bytes=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss*1024,
        scope='Validation-to-result runs from packet validation on the Pi to the YOLO result (excludes exposure, '
              'capture and link time). Results completing after the window are excluded. Skipped frames are those '
              'the arm sends to no YOLO (A2 EMPTY, A1 no ROI). The FPGA-side data-movement time per frame that carries '
              'pixels is pixel_packet_commit_to_end_seconds (D4: writer commit to the first END byte accepted). '
              'capture_interval_fps / sensor_cadence_hz is the share of sensor frames delivered. No power measurement in this file.')
    write_json(out/'summary.json', summary)
    print(f'{status}: capture {summary["capture_interval_fps"] or 0:.1f} fps, YOLO {summary["inference_result_interval_fps"] or 0:.1f} '
          f'results/s, {len(window)} frames; {out}', flush=True)
    if error:
        print(error, flush=True)
    return 0 if status == 'VALID' else 1


if __name__ == '__main__':
    raise SystemExit(main())
