#!/usr/bin/env python3
_CLI_DESCRIPTION = """Offline fusion evaluation of A2 runs with sensors: replay every rule, score against operator truth.

  python fusion_eval.py --runs RUN [RUN ...] --write-truth-template --out truth_draft.json
  (edit the draft: occupancy / still / empty intervals, disturbances; set requires_operator_review false)
  python fusion_eval.py --runs RUN [RUN ...] --truth truth.json --out eval.json

For trigger runs it also re-applies the live journal and checks it reproduces the
live decisions exactly. Times are absolute CLOCK_MONOTONIC seconds.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import statistics

import identity
from fusion import PARAMETERS, RULES, Fusion, person_confidence, sensor_events

EVENT_TYPES = ('transition', 'alert', 'episode_end')
GUARD = 2.0


def jsonl(path, optional=False):
    if optional and not path.exists():
        return []
    rows = []
    for line in path.read_text().splitlines(keepends=True):
        if not line.endswith('\n'):
            raise ValueError(f'Incomplete line in {path}')
        rows.append(json.loads(line))
    return rows


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def load_run(path):
    path = Path(path).expanduser().resolve()
    summary = json.loads((path/'summary.json').read_text())
    meta = json.loads((path/'run_metadata.json').read_text())
    if summary['status'] != 'VALID' or summary['live_preview'] or summary['mode'] != 'CROP_SKIP':
        raise ValueError(f'Needs a VALID, non-demo A2 run: {path}')
    if not summary['sensors']['enabled'] or summary['sensors']['gap_count'] != 0:
        raise ValueError(f'Needs sensors on with zero gaps: {path}')
    if meta['fusion_parameters'] != PARAMETERS or meta['identity_record_sha256'] != sha(identity.IDENTITY):
        raise ValueError(f'Run was made with other parameters or another runtime: {path}')
    sensors = [dict(row, _line=i) for i, row in enumerate(jsonl(path/'sensors.jsonl'), 1)]
    rows = jsonl(path/'frames.jsonl')
    frames = [r for r in rows if r['event'] == 'capture']
    results = [r for r in rows if r['event'] == 'inference']
    by_index = {r['received_index']: r for r in frames}
    for r in results:
        if by_index[r['received_index']]['frame_id'] != r['frame_id'] or by_index[r['received_index']]['selection'] == 'trigger_gated':
            raise ValueError('A result does not match its frame, or a gated frame has a result')
    inputs = sensor_events(sensors)
    inputs += [dict(method='frame', value=r['kind'], t=r['receive_timestamp_monotonic'], source=['frame', r['received_index']])
               for r in frames]
    inputs += [dict(method='yolo', value=person_confidence(r), t=r['completed_at_monotonic'], source=['result', r['received_index']])
               for r in results]
    names = ('summary.json', 'run_metadata.json', 'sensors.jsonl', 'frames.jsonl', 'markers.jsonl', 'fusion_live.jsonl')
    return dict(path=path, summary=summary, meta=meta, sensors=sensors, frames=frames, results=results, inputs=inputs,
                start=summary['measurement_start_monotonic'], end=summary['measurement_end_monotonic'],
                evidence_sha256={n: sha(path/n) for n in names if (path/n).exists()})


def replay(rule, run):

    machine, allowed, accepted = Fusion(rule), {}, []
    for e in sorted(run['inputs'], key=lambda e: e['t']):
        if e['t'] > run['end']:
            continue
        if e['method'] == 'frame':
            allowed[e['source'][1]] = machine.frame(e['value'], e['t'])
        elif e['method'] == 'yolo':
            if rule == 'layered' and not allowed.get(e['source'][1]):
                continue
            machine.yolo(e['value'], e['t'])
            accepted.append(e)
        else:
            getattr(machine, e['method'])(e['value'], e['t'])
    machine.advance(run['end'])
    return machine, accepted


def live_replay(run):

    if run['meta']['trigger'] != 'fusion':
        return dict(live_replay_match=None, reason='not a trigger run')
    journal = jsonl(run['path']/'fusion_live.jsonl')
    lookup = {tuple(e['source']): e for e in run['inputs']}
    gated = {r['received_index']: r['selection'] == 'trigger_gated' for r in run['frames']}
    machine, used, difference = Fusion(), set(), None
    try:
        for n, row in enumerate(journal, 1):
            if row['type'] == 'fusion_input':
                key = tuple(row['source'])
                source = lookup[key]
                if key in used or any(row[k] != source[k] for k in ('method', 'value', 't')):
                    raise ValueError(f'Journal row {n} does not match the original evidence')
                used.add(key)
                value = getattr(machine, row['method'])(row['value'], row['t'])
                if row['method'] == 'frame' and gated[key[1]] != (row['value'] == 'CROP' and not value):
                    raise ValueError(f'Live gate differs for frame {key[1]}')
            elif row['type'] == 'fusion_clock':
                machine.advance(row['t'])
        missing = {tuple(e['source']) for e in run['inputs'] if e['method'] in ('frame', 'yolo')} - used
        if missing:
            raise ValueError(f'Journal omitted {len(missing)} frame/result inputs')
        live = [r for r in journal if r['type'] in EVENT_TYPES]
        if live != machine.events:
            i = next(i for i, (x, y) in enumerate(zip(live+[None], machine.events+[None])) if x != y)
            difference = dict(index=i, live=(live+[None])[i], replay=(machine.events+[None])[i])
    except (ValueError, KeyError) as exc:
        difference = dict(error=str(exc))
    return dict(live_replay_match=difference is None, first_difference=difference, consumed_inputs=len(used))


def overlap(a, b):
    return max(0., min(a[1], b[1])-max(a[0], b[0]))


def occupied(machine, start, end):
    state, last, out = 'IDLE', machine.start, []
    for row in (r for r in machine.events if r['type'] == 'transition'):
        if state == 'OCCUPIED' and min(row['t'], end) > max(last, start):
            out.append([max(last, start), min(row['t'], end)])
        state, last = row['to'], row['t']
    if state == 'OCCUPIED' and last is not None and end > max(last, start):
        out.append([max(last, start), end])
    return out


def check_truth(truth, run):
    if truth.get('requires_operator_review', True):
        raise ValueError('Truth is still a draft (requires_operator_review)')
    for key in ('occupancy', 'still', 'empty'):
        last = run['start']
        for a, b in truth[key]:
            if not (math.isfinite(a) and math.isfinite(b) and last <= a < b <= run['end']):
                raise ValueError(f'{key} intervals must be ordered, disjoint and inside the window')
            last = b
    if any(overlap(o, e) for o in truth['occupancy'] for e in truth['empty']):
        raise ValueError('Occupied and empty truth overlap')
    if any(not any(overlap(s, o) >= s[1]-s[0]-1e-9 for o in truth['occupancy']) for s in truth['still']):
        raise ValueError('A still interval lies outside occupancy')


def first(times, a, b):
    return next((t for t in sorted(times) if a <= t <= b), None)


def metrics(machine, accepted, run, truth):
    start, end, p = run['start'], run['end'], machine.parameters
    alerts_all = [r['t'] for r in machine.events if r['type'] == 'alert']
    alerts = [t for t in alerts_all if start <= t <= end]
    armed = [r['t'] for r in machine.events if r['type'] == 'transition' and r['to'] == 'ARMED']
    rises = {line: [r['t_mono_ns']/1e9 for r in run['sensors'] if r.get('type') == 'edge' and r.get('line') == line
                    and r['level'] == 1 and not r.get('before_initial_sample')] for line in ('pir', 'radar_ot2')}
    crops = [r['receive_timestamp_monotonic'] for r in run['frames'] if r['kind'] == 'CROP']
    person = [e['t'] for e in accepted if e['value'] >= p['conf_alert']]
    entries = []
    for a, b in truth['occupancy']:
        t = {k: first(v, a-GUARD, b) for k, v in dict(pir=rises['pir'], radar=rises['radar_ot2'], armed=armed,
                                                     crop=crops, person=person, alert=alerts_all).items()}
        entries.append(dict(t_in=a, t_out=b, latency_seconds={k: v-a if v is not None else None for k, v in t.items()},
                            detected_within_10s=t['alert'] is not None and t['alert'] <= a+10))
    guarded = [t for t in alerts if any(a-GUARD <= t <= a for a, _ in truth['occupancy'])]
    false_alerts = sum(any(a <= t < b for a, b in truth['empty']) and t not in guarded for t in alerts)
    empty_seconds = sum(b-a for a, b in truth['empty'])
    segments = occupied(machine, start, end)
    still = [dict(interval=[a, b], seconds=b-a, held_seconds=sum(overlap([a, b], s) for s in segments),
                  splits=max(0, sum(overlap([a, b], s) > 0 for s in segments)-1)) for a, b in truth['still']]
    still_seconds = sum(s['seconds'] for s in still)
    inside = [e for e in accepted if start <= e['t'] <= end]
    hours = (end-start)/3600

    def latency(key):
        v = [e['latency_seconds'][key] for e in entries if e['latency_seconds'][key] is not None]
        return dict(count=len(v), median_seconds=statistics.median(v) if v else None, max_seconds=max(v) if v else None)
    return dict(entries=len(entries), detected_entries=sum(e['detected_within_10s'] for e in entries),
                entry_latency={k: latency(k) for k in ('pir', 'radar', 'armed', 'crop', 'person', 'alert')},
                per_entry=entries, alerts=len(alerts), false_alerts=false_alerts, empty_seconds=empty_seconds,
                false_alerts_per_empty_hour=false_alerts*3600/empty_seconds if empty_seconds else None,
                still_intervals=still, still_held_fraction=sum(s['held_seconds'] for s in still)/still_seconds if still_seconds else None,
                still_splits=sum(s['splits'] for s in still),
                disturbances=[dict(e, fpga_CROP=any(e['t'] <= t <= e['t']+10 for t in crops),
                                   yolo_person=any(e['t'] <= t <= e['t']+10 for t in person),
                                   alert=any(e['t'] <= t <= e['t']+10 for t in alerts)) for e in truth['disturbances']],
                yolo_results_per_hour=len(inside)/hours, events=machine.events)


def cue_agreement(run, truth):

    machine, cursor, t = Fusion(), 0, run['start']
    sensors = sorted((e for e in run['inputs'] if e['method'] in ('pir', 'radar')), key=lambda e: e['t'])
    crops = sorted(r['receive_timestamp_monotonic'] for r in run['frames'] if r['kind'] == 'CROP')
    person = sorted(r['completed_at_monotonic'] for r in run['results'] if person_confidence(r) >= PARAMETERS['conf_alert'])
    confusion = {k: dict(TP=0, FP=0, TN=0, FN=0, unlabelled=0) for k in ('pir', 'radar', 'CROP', 'person')}
    while t+1 <= run['end']:
        while cursor < len(sensors) and sensors[cursor]['t'] <= t:
            getattr(machine, sensors[cursor]['method'])(sensors[cursor]['value'], sensors[cursor]['t'])
            cursor += 1
        machine.advance(t)
        c = machine.cues()
        cues = dict(pir=c['pir'], radar=c['radar'], CROP=first(crops, t, t+1-1e-9) is not None,
                    person=first(person, t, t+1-1e-9) is not None)
        occupied_now = any(a <= t < b for a, b in truth['occupancy'])
        labelled = occupied_now or any(a <= t < b for a, b in truth['empty'])
        for key, value in cues.items():
            confusion[key]['unlabelled' if not labelled else 'TP' if value and occupied_now else 'FP' if value
                           else 'FN' if occupied_now else 'TN'] += 1
        t += 1
    return confusion


def truth_template(run):
    markers = sorted(jsonl(run['path']/'markers.jsonl', optional=True), key=lambda r: r['t_mono_ns'])
    occupancy, still, disturbances, entered, seated = [], [], [], None, None
    for row in markers:
        t, label = row['t_mono_ns']/1e9, row['label']
        if not run['start'] <= t <= run['end']:
            continue
        if label == 'in' and entered is None:
            entered = t
        elif label == 'out' and entered is not None:
            occupancy.append([entered, t])
            if seated is not None:
                still.append([seated, t])
            entered = seated = None
        elif label == 'still' and entered is not None:
            seated = t
        elif label == 'move' and seated is not None:
            still.append([seated, t])
            seated = None
        elif label == 'disturb':
            disturbances.append(dict(t=t, what='EDIT: describe it'))
    return dict(requires_operator_review=True, measurement_window=[run['start'], run['end']], occupancy=occupancy,
                still=still, empty=[], disturbances=disturbances, unfinished_in=entered, unfinished_still=seated,
                instructions='Check every interval against your notes, add the empty intervals, resolve unfinished '
                             'markers, describe disturbances, then set requires_operator_review to false.')


def main(argv=None):
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--runs', type=Path, nargs='+', required=True)
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument('--truth', type=Path)
    g.add_argument('--write-truth-template', action='store_true')
    p.add_argument('--out', type=Path, required=True)
    a = p.parse_args(argv)
    runs = [load_run(r) for r in a.runs]
    out, failed = dict(revision='mantis-r2-fusion-eval-v1', parameters=PARAMETERS, guard_seconds=GUARD, runs={}), False
    if a.write_truth_template:
        out['runs'] = {r['path'].name: truth_template(r) for r in runs}
    else:
        truth = json.loads(a.truth.read_text())
        out['truth_sha256'] = sha(a.truth)
        print('run | rule | entries found <=10 s | alert latency median/max s | false alerts per empty hour | still held | splits')
        for run in runs:
            entry = truth['runs'][run['path'].name]
            check_truth(entry, run)
            live = live_replay(run)
            failed |= live['live_replay_match'] is False
            rules = {}
            for rule in RULES:
                rules[rule] = r = metrics(*replay(rule, run), run, entry)
                lat = r['entry_latency']['alert']
                print(f'{run["path"].name} | {rule} | {r["detected_entries"]}/{r["entries"]} | {lat["median_seconds"]}/'
                      f'{lat["max_seconds"]} | {r["false_alerts_per_empty_hour"]} | {r["still_held_fraction"]} | {r["still_splits"]}')
            out['runs'][run['path'].name] = dict(live, rules=rules, cue_agreement=cue_agreement(run, entry),
                                                 evidence_sha256=run['evidence_sha256'],
                                                 measured_cpu=run['summary']['cpu'])
    with a.out.expanduser().open('x') as stream:
        json.dump(out, stream, indent=2)
    print(a.out)
    return 1 if failed else 0


if __name__ == '__main__':
    raise SystemExit(main())
