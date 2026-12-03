#!/usr/bin/env python3
_CLI_DESCRIPTION = """Offline campaign tables. A run is the replicate; mixed profiles are never pooled."""
import argparse
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import statistics as stats
from campaign_c4 import RECEIVER

SOF = '74d0b896f17d8313ae610b883d56f29f458a2ef28cee526bd2d43904670f6c34'


def load(path, default=None):
    return json.loads(path.read_text()) if path.exists() else default


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) else None


def div(a, b):
    return a/b if number(a) is not None and number(b) is not None and b != 0 else None


def metric(s, key):
    return number((s.get(key) or {}).get('median'))


def stats_of(values):
    v = [x for x in values if number(x) is not None]
    return dict(n=len(v), mean=stats.mean(v) if v else None, sd=stats.stdev(v) if len(v) > 1 else None)


def row(path):
    s = load(path)
    d = path.parent
    cpu = s.get('cpu') or {}
    ctx = load(d/'campaign_context.json', {})
    act = load(d/'operator_activity.json', {})
    power = load(d/'operator_power.json', {})
    r2 = s.get('revision') == 'mantis-r2-summary-v1'
    frames = s.get('measurement_capture_frames')

    quiet = (s.get('status') == 'INSUFFICIENT_DURATION_OR_RESULTS' and not s.get('error')
             and (frames or 0) > 1 and s.get('measurement_skip_count') == frames
             and s.get('arm') in ('fpga', 'pi'))
    reasons = []
    if not quiet and (s.get('status') != 'VALID' or not s.get('eligible_for_measurement') or s.get('error')):
        reasons.append('invalid/ineligible/error')
    if s.get('live_preview') or d.name.startswith('DEMO'):
        reasons.append('demo/preview')
    if s.get('throttle_invalid') or cpu.get('throttle_invalid') or cpu.get('telemetry_incomplete'):
        reasons.append('throttle/incomplete telemetry')
    if not r2:
        reasons.append('legacy schema: compatibility data only')
    if (s.get('identity') or {}).get('SOF_sha256') != SOF:
        reasons.append('not campaign C4 SOF')
    seconds = number(s.get('requested_seconds'))
    if not seconds:
        seconds = div(s.get('measurement_completed_inferences'), s.get('inference_result_interval_fps'))
        reasons.append('missing requested duration; inferred duration is not campaign evidence')
    arm = s.get('arm_label') or {'full': 'A0', 'pi': 'A1', 'fpga': 'A2'}.get(s.get('arm'))
    preset = ctx.get('preset') or d.name.split('_')[0]
    baseline = (ctx.get('cooldown') or {}).get('baseline') or {}
    if not ctx.get('session') or not baseline.get('sha256'):
        reasons.append('no campaign session/cooldown record')
    identity = s.get('identity') or {}
    model = s.get('model_runtime') or {}
    gate = s.get('verify_gate') or {}
    if any(identity.get(k) != RECEIVER[k] for k in
           ('identity_record_sha256', 'receiver_binary_sha256', 'programming_receipt_sha256')):
        reasons.append('not frozen campaign v7 receiver/receipt; historical cohort only')
    scene_gate = ctx.get('scene_gate') or {}
    if (ctx.get('receiver') != RECEIVER or scene_gate.get('session') != ctx.get('session') or
            scene_gate.get('scene') != ctx.get('scene') or not scene_gate.get('sha256') or
            scene_gate.get('sha256') != gate.get('sha256')):
        reasons.append('no matching fresh session/scene VERIFY record')

    cohort = dict(preset=preset, session=ctx.get('session'), scene=ctx.get('scene'), load=ctx.get('load'),
                  identity=identity, gate=gate.get('sha256'), model=model.get('manifest_sha256'),
                  rotation=s.get('rotation', s.get('CAMERA_ROTATION')), threads=s.get('yolo_threads'),
                  precision=s.get('precision', s.get('ncnn_precision')), cooldown_sha=baseline.get('sha256'),
                  receiver=ctx.get('receiver'), scene_gate=scene_gate,
                  seconds=seconds, warmup=s.get('warmup_seconds'), schema=s.get('revision'))
    cohort_id = hashlib.sha256(json.dumps(cohort, sort_keys=True).encode()).hexdigest()[:12]
    temps = [v for v in cpu.get('temperature_c', []) if number(v) is not None]
    energy = number(power.get('energy_mWh'))
    pseconds = number(power.get('window_seconds'))
    power_ok = energy is not None and energy >= 0 and pseconds == seconds
    selected = s.get('selected_fraction_of_frame') or (s.get('roi_size') or {}).get('non_skipped_selected_fraction') or {}
    r = dict(run=d.name, path=str(d.resolve()), summary_sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
             cohort=cohort_id, preset=preset, arm=arm, status=s.get('status'),
             campaign_eligible=not reasons, quiet_rule_applied=quiet and not reasons,
             exclusions='; '.join(reasons),
             frames=frames, seconds=seconds, capture_fps=s.get('capture_interval_fps'),
             inference_interval_fps=s.get('inference_result_interval_fps'),
             yolo_calls=s.get('measurement_completed_inferences'),
             yolo_calls_per_second=div(s.get('measurement_completed_inferences'), seconds),
             yolo_median_ms=None if metric(s, 'yolo_seconds') is None else metric(s, 'yolo_seconds')*1000,
             validation_result_median_ms=None if metric(s, 'validation_to_result_seconds') is None else metric(s, 'validation_to_result_seconds')*1000,
             validation_result_p95_ms=(s.get('validation_to_result_seconds') or {}).get('p95'),
             writer_commit_end_median_ms=None if metric(s, 'pixel_packet_commit_to_end_seconds') is None else metric(s, 'pixel_packet_commit_to_end_seconds')*1000,
             pi_roi_median_ms=None if metric(s, 'pi_roi_seconds_every_validated_frame') is None else metric(s, 'pi_roi_seconds_every_validated_frame')*1000,
             system_cpu_percent=cpu.get('system_busy_percent'),
             pipeline_cpu_machine_percent=cpu.get('aggregate_pipeline_percent_machine'),
             mean_temp_c=stats.mean(temps) if temps else None, max_temp_c=max(temps) if temps else None,
             mean_temp_kelvin=stats.mean(temps)+273.15 if temps else None,
             power_w=energy*3.6/pseconds if power_ok and pseconds else None,
             power_note='matched meter window' if power_ok else 'missing/invalid/mismatched meter window',
             link_bytes_per_frame=div(s.get('total_measurement_link_bytes'), frames),
             skip_count=s.get('measurement_skip_count'), skip_fraction=div(s.get('measurement_skip_count'), frames),
             roi_size_median=selected.get('median'), occupancy_fraction=act.get('occupancy_fraction'),
             occupancy_source=act.get('source'),
             planned_occupancy_fraction=div(sum(e-b for b, e in ctx.get('planned_presence_seconds', [])), seconds))
    if r['quiet_rule_applied']:
        r.update(inference_interval_fps=0, yolo_calls_per_second=0, yolo_median_ms=None,
                 validation_result_median_ms=None, validation_result_p95_ms=None)
    if r['validation_result_p95_ms'] is not None:
        r['validation_result_p95_ms'] *= 1000
    for name, data in cpu.get('per_process', {}).items():
        for key in ('percent_one_core', 'percent_machine'):
            r[f'cpu_{name}_{key}'] = data.get(key)
    for kind, count in s.get('measurement_kind_counts', {}).items():
        r['kind_'+kind] = count
    positives = total = 0
    start, end = s.get('measurement_start_monotonic'), s.get('measurement_end_monotonic')
    if start is not None and end is not None and (d/'frames.jsonl').exists():
        for line in (d/'frames.jsonl').open():
            event = json.loads(line)
            t = event.get('completed_at_monotonic')
            if event.get('event') == 'inference' and t is not None and start <= t < end:
                total += 1
                positives += any(x.get('confidence', 0) >= .5 for x in event.get('detections', []))
    r['yolo_positive_result_fraction_proxy'] = div(positives, total)
    return r, cohort


def write_csv(path, rows):
    if not rows:
        path.write_text('')
        return
    keys = list(dict.fromkeys(k for r in rows for k in r))
    with path.open('w', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=keys)
        writer.writeheader()
        writer.writerows(rows)


def main():
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION)
    p.add_argument('--root', type=Path, action='append', required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--diagnostic', action='store_true', help='Chart valid existing runs without campaign context; NOT thesis data')
    a = p.parse_args()
    a.output.mkdir(parents=True, exist_ok=False)
    paths = sorted({p.resolve() for root in a.root for p in root.rglob('summary.json')})
    rows, cohorts, errors = [], {}, []
    for path in paths:
        try:
            r, c = row(path)
            rows.append(r)
            cohorts[r['cohort']] = c
        except Exception as e:
            errors.append(dict(path=str(path), error=f'{type(e).__name__}: {e}'))
    write_csv(a.output/'runs.csv', rows)
    groups, ratios = [], []

    excluded = {'seconds', 'frames'}
    metrics = {k for r in rows for k, v in r.items() if number(v) is not None}-excluded
    quiet_rule_runs = sum(r['quiet_rule_applied'] for r in rows)
    if quiet_rule_runs:
        metrics.update(('yolo_median_ms', 'validation_result_median_ms', 'validation_result_p95_ms'))
    metrics = sorted(metrics)
    for cid in sorted(cohorts):
        valid = [r for r in rows if r['cohort'] == cid and (r['campaign_eligible'] or
                 a.diagnostic and r['status'] == 'VALID' and 'demo/preview' not in r['exclusions']
                 and 'throttle/incomplete telemetry' not in r['exclusions'])]
        means = {}
        for arm in ('A0', 'A1', 'A2'):
            rs = [r for r in valid if r['arm'] == arm]
            if not rs:
                continue
            arm_quiet_runs = sum(r['quiet_rule_applied'] for r in rs)
            means[arm] = {}
            for key in metrics:
                st = stats_of([r.get(key) for r in rs])
                means[arm][key] = st
                groups.append(dict(cohort=cid, arm=arm, metric=key, run_count=len(rs),
                                   quiet_rule_runs=arm_quiet_runs, **st))
        for base in ('A0', 'A1'):
            for key in metrics:
                x, y = means.get('A2', {}).get(key, {}), means.get(base, {}).get(key, {})
                if not x or not y:
                    continue
                ratios.append(dict(cohort=cid, metric=key, comparison='A2/'+base,
                                   ratio=div(x.get('mean'), y.get('mean')),
                                   delta=None if x.get('mean') is None or y.get('mean') is None else x['mean']-y['mean'],
                                   sufficient_replicates=min(x.get('n', 0), y.get('n', 0)) >= 3,
                                   note='Celsius: use delta; ratio only meaningful for Kelvin' if key.endswith('_temp_c') else 'ratio of arm means; not paired inference'))
                if key.endswith('_temp_c'):
                    ratios[-1]['ratio'] = None
    write_csv(a.output/'arms.csv', groups)
    write_csv(a.output/'ratios.csv', ratios)
    report = dict(source_roots=list(map(str, a.root)), diagnostic_only=a.diagnostic,
                  rows=len(rows), eligible=sum(r['campaign_eligible'] for r in rows),
                  quiet_rule_runs=quiet_rule_runs,
                  quiet_rule=('Accept INSUFFICIENT_DURATION_OR_RESULTS for arm fpga or pi with no error, '
                              'more than one measured capture, and every measured capture skipped. '
                              'All other campaign checks still apply. YOLO rate is zero and inference '
                              'latency is undefined for these runs.'),
                  errors=errors, cohorts=cohorts, scope='Validation-to-result excludes exposure, capture and link. D4 is separate; never sum medians. Occupancy annotation is self-report; YOLO-positive fraction is not truth. One replicate has undefined SD. Ratios with fewer than 3 runs per arm are descriptive only. Missing power is never imputed.')
    (a.output/'summary.json').write_text(json.dumps(report, indent=2, allow_nan=False)+'\n')
    os.environ.setdefault('MPLCONFIGDIR', str((a.output/'.mpl-cache').resolve()))
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    chart_metrics = ['pipeline_cpu_machine_percent', 'power_w', 'mean_temp_c', 'validation_result_median_ms',
                     'yolo_calls_per_second', 'link_bytes_per_frame', 'occupancy_fraction']
    for cid in cohorts:
        fig, axes = plt.subplots(2, 4, figsize=(15, 7))
        found = False
        for ax, key in zip(axes.flat, chart_metrics):
            gs = [g for g in groups if g['cohort'] == cid and g['metric'] == key and g['n']]
            if gs:
                found = True
                ax.bar([g['arm'] for g in gs], [g['mean'] for g in gs], yerr=[g['sd'] or 0 for g in gs], capsize=4)
                for i, g in enumerate(gs):
                    ax.text(i, g['mean'], f"n={g['n']}"+(' SD undefined' if g['sd'] is None else ''), fontsize=7)
            else:
                ax.text(.5, .5, 'No eligible data', ha='center')
            ax.set_title(key.replace('_', ' '), fontsize=9)
        axes.flat[-1].axis('off')
        fig.suptitle(f'{cid}: run means +/- sample SD; '+('DIAGNOSTIC ONLY' if a.diagnostic else 'eligible data only'))
        fig.tight_layout()
        if found:
            fig.savefig(a.output/f'{cid}.png', dpi=150)
            fig.savefig(a.output/f'{cid}.svg')
        plt.close(fig)
    print(json.dumps({k: report[k] for k in ('rows', 'eligible', 'quiet_rule_runs', 'errors')}))


if __name__ == '__main__':
    main()
