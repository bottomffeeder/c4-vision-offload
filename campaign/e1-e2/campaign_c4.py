#!/usr/bin/env python3
_CLI_DESCRIPTION = """External campaign configuration and operator records. Never changes the frozen runtime."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import statistics
import time

SOF = '74d0b896f17d8313ae610b883d56f29f458a2ef28cee526bd2d43904670f6c34'
RECEIVER = dict(
    runtime_dir='~/mantis-r2-c4v7', receipt='C4-r2-v7-receipt.json',
    revision='mantis-r2-receiver-c3-v7',
    identity_record_sha256='4e354b32bfde44686025aeda89e88d7d25afd2dab751989aabfc58b3f69588e2',
    programming_receipt_sha256='c28c6521f4eb8e55718c03fa58ad8444ed9d62a14a00856ed7ed533a1936e5df',
    receiver_binary_sha256='a7963da411896b8b0fa054c62a732d9bd5b3f7b1c2bd83c66204efc674f26f7b',
    SOF_sha256=SOF)


def campaign_guard(cfg, need_gate=True):

    if not cfg.get('campaign_receiver'):
        return []
    try:
        if cfg['campaign_receiver'] != RECEIVER:
            raise ValueError('Campaign receiver pin differs from frozen C4 v7')
        rt = Path(cfg['runtime_dir']).expanduser().resolve()
        if rt != Path(RECEIVER['runtime_dir']).expanduser().resolve() or cfg['receipt'] != RECEIVER['receipt']:
            raise ValueError('All campaign arms require ~/mantis-r2-c4v7 and C4-r2-v7-receipt.json')
        for name, key in (('identity.json', 'identity_record_sha256'),
                          (cfg['receipt'], 'programming_receipt_sha256'),
                          ('receiver', 'receiver_binary_sha256')):
            if hashlib.sha256((rt/name).read_bytes()).hexdigest() != RECEIVER[key]:
                raise ValueError('Frozen campaign receiver mismatch: '+name)
        if need_gate:
            selected = cfg.get('campaign_gate') or {}
            gate_path = Path(cfg['gate_report']).expanduser().resolve()
            raw = gate_path.read_bytes()
            gate = json.loads(raw)
            if (selected.get('session') != cfg['campaign_session'] or
                    selected.get('scene') != cfg['campaign_scene'] or
                    selected.get('selected_at_unix', 0) < cfg['campaign_configured_at_unix'] or
                    selected.get('path') != str(gate_path) or
                    selected.get('sha256') != hashlib.sha256(raw).hexdigest()):
                raise ValueError('Fresh VERIFY required in the current university session/scene')
            if (gate.get('mode') != 'VERIFY' or gate.get('result_status') != 'PASS' or
                    gate.get('verified_frames', 0) < 200 or gate.get('crop_frames', 0) < 1 or
                    any(gate.get('identity', {}).get(k) != RECEIVER[k] for k in
                        ('identity_record_sha256', 'programming_receipt_sha256', 'SOF_sha256'))):
                raise ValueError('Campaign VERIFY must PASS >=200 frames, >=1 CROP, matching frozen v7')
    except (OSError, ValueError, KeyError, TypeError) as e:
        return [f'Campaign v7 gate: {e}']
    return []


def read(path):
    return json.loads(Path(path).expanduser().read_text())


def save(path, value):
    path = Path(path).expanduser()
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(value, indent=2, allow_nan=False)+'\n')
    temp.replace(path)


def idle_rule(idle):

    samples = idle.get('temperature_samples', [])
    duration = idle.get('seconds', 0)
    temps = [s['celsius'] for s in samples if duration-60 <= s['elapsed_seconds'] <= duration]
    if duration < 180 or len(temps) < 25 or any(not math.isfinite(t) for t in temps):
        raise ValueError('Need >=180 s idle and >=25 valid samples in its final 60 s')
    if idle.get('throttle_start') is None or idle.get('throttle_end') is None:
        raise ValueError('Missing idle throttle evidence')
    if idle['throttle_start'] & 15 or idle['throttle_end'] & 15:
        raise ValueError('Idle has current throttle/voltage flags')
    median = statistics.median(temps)
    target = round(median+3, 3)
    if target > 60:
        raise ValueError('Idle median + 3 C exceeds the unchanged 60 C start limit; improve cooling and repeat idle')
    return dict(rule='median of final 60 s of >=180 s idle + 3 C; no cap or override',
                idle_median_c=median, margin_c=3, target_c=target, sample_count=len(temps))


def main():
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION)
    p.add_argument('--config', type=Path, default=Path.home()/'mantis/config.json')
    sub = p.add_subparsers(dest='command', required=True)
    c = sub.add_parser('configure')
    c.add_argument('--session', default='UNI_C4_01')
    c.add_argument('--scene', default='UNI_FIXED_01')
    sub.add_parser('calibrate')
    sub.add_parser('activity')
    a = p.parse_args()
    cfg = read(a.config)
    runs = Path(cfg.get('runs_dir', '~/mantis_runs')).expanduser()
    if a.command == 'configure':
        session = runs/'campaign_sessions'/a.session
        if session.exists():
            raise ValueError('Session already exists; preserve it and choose a new session name')
        session.mkdir(parents=True)
        save(session/'config_before.json', cfg)
        configured_at = time.time()
        cfg.update(runtime_dir=RECEIVER['runtime_dir'], receipt=RECEIVER['receipt'], rotation=270,
                   gate_report=str(session/'VERIFY_REQUIRED.json'), config_version=5,
                   warmup_seconds=10, governor='performance', start_temp_limit_c=60,
                   cooldown_min_seconds=60, cooldown_max_seconds=600,
                   campaign_session=a.session, campaign_scene=a.scene, cooldown_baseline=None,
                   campaign_receiver=dict(RECEIVER), campaign_gate=None,
                   campaign_configured_at_unix=configured_at,
                   yolo=dict(ncnn_precision='fp16', ncnn_manifest='~/fpga-yolo-models/ncnn008/manifest.json',
                             yolo_threads=4))

        cfg.setdefault('gate_history', []).append(read(session/'config_before.json').get('gate_report'))
        for key in ('E1', 'E2', 'E3'):
            cfg.get('presets', {}).pop(key, None)
        save(a.config, cfg)
        save(session/'configured.json', dict(time_unix=time.time(), config=cfg, expected_sof=SOF))
        print('Configured C4 v7 for ALL arms / rotation 270 / four threads. '
              'Gate deliberately pending: run mantis verify --frames 200 in this uni scene, then idle baseline.')
    elif a.command == 'calibrate':
        session = cfg.get('campaign_session')
        configured_at = cfg.get('campaign_configured_at_unix')
        if not session or configured_at is None:
            raise ValueError('Configure a campaign session before measuring idle')
        folders = sorted((d for d in runs.glob('IDLE_*') if (d/'idle.json').exists()),
                         key=lambda d: (d/'idle.json').stat().st_mtime)
        if not folders:
            raise ValueError('Run mantis idle 180 first')
        source = folders[-1]/'idle.json'
        idle = read(source)
        if idle.get('campaign_session') != session or idle['started_at_unix'] < configured_at:
            raise ValueError('Latest idle baseline is outside this session. Run mantis idle 180 again')
        if time.time()-idle['started_at_unix'] > 3600:
            raise ValueError('Idle baseline older than one hour; measure it again')
        rule = idle_rule(idle)
        if cfg.get('cooldown_baseline'):
            raise ValueError('Target already frozen for this session; do not retune between arms')
        rule.update(source=str(source), sha256=hashlib.sha256(source.read_bytes()).hexdigest(),
                    calibrated_at_unix=time.time(), session=session)
        cfg.update(cooldown_baseline=rule, cooldown_target_c=rule['target_c'])
        save(a.config, cfg)
        save(runs/'campaign_sessions'/session/'cooldown.json', rule)
        print(json.dumps(rule, indent=2))
    else:

        for context in sorted(runs.glob('*/campaign_context.json')):
            data = read(context)
            if data.get('session') != cfg.get('campaign_session'):
                continue
            path = context.parent/'operator_activity.json'
            if path.exists():
                continue
            print(context.parent.name, data['preset'], 'planned presence:', data['planned_presence_seconds'])
            text = input('Observed entry:exit seconds after MEASUREMENT STARTED (comma separated), or unknown: ').strip()
            intervals = None
            if text.lower() != 'unknown':
                intervals = [list(map(float, t.split(':'))) for t in text.split(',') if t]
                last = 0
                for start, end in intervals:
                    if not (0 <= last <= start < end <= data['seconds']):
                        raise ValueError('Intervals must be finite, nonoverlapping and inside the measurement window')
                    last = end
            notes = input('Deviations, lighting, motion, meter or other notes: ')
            save(path, dict(source='operator retrospective annotation; not automatic ground truth',
                            presence_intervals_seconds=intervals,
                            occupancy_fraction=None if intervals is None else sum(e-s for s, e in intervals)/data['seconds'],
                            notes=notes, entered_at_unix=time.time()))
        print('Activity records saved; unknown occupancy stays missing.')


if __name__ == '__main__':
    main()
