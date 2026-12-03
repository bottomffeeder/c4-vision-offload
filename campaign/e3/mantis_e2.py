#!/usr/bin/env python3
_CLI_DESCRIPTION = """MANTIS operator launcher for runtime R2. It only builds and supervises R2 command lines; it never
edits or imports the runtime, so the R2 identity stays valid.

  mantis status                      pre-flight report; starts nothing
  mantis verify [--frames 200]       VERIFY + gate; on PASS that gate becomes the default
  mantis run PRESET [ARM] [options]  one run, e.g.  mantis run F3   |   mantis run E1 A2
  mantis campaign PRESET [--reps 3]  A0 A1 A2, A2 A1 A0, ... with the cool-down between runs
  mantis list                        every run and VERIFY with its status
  mantis show [RUN]                  key numbers of one run (default: the newest)
  mantis idle [SECONDS]              power baseline with nothing running (default 180 s)
  mantis bench [--repeats 40]        YOLO time on the Pi for every input size (no camera or FPGA needed)
  mantis report PRESET               mean +/- SD per arm over all repetitions, A2 ratios, CSV for the paper
  mantis lcd [RUN ...]               results screen on the LCD (refused while a run is active)
  mantis install                     first-time setup: config, folders and the 'mantis' alias

Arms: A0 = full frame (no ROI), A1 = Pi software ROI, A2 = FPGA ROI. Presets live in the config.
Runs, VERIFYs and logs go to ~/mantis_runs/. Run and VERIFY open inside tmux, so an SSH drop
does not stop them: reconnect and type  tmux attach -t mantis
"""
import argparse
import hashlib
import json
import math
import os
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
APP_DIR = Path(__file__).resolve().parent
CONFIG_PATH = APP_DIR/'config.json'
PROMPT = b'Press/release SW1 ONCE now'
CAL_RUN = b'Calibration PASS ('
CAL_VERIFY = b'Calibration PASS: background CRC matches'
ARMS = {'A0': ('full', False), 'A1': ('pi', True), 'A2': ('fpga', True)}
RUNNER_PATTERN = 'run.py --arm|verify.py --receipt|measure_live.py|measure_oriented_live.py|production007_capture.py'


E2_SCRIPT = [(15, 'SCRIPT: ENTER the room now and walk to the marked spot'),
             (45, 'SCRIPT: CROSS slowly to the far side'),
             (75, 'SCRIPT: STAND STILL facing the camera'),
             (135, 'SCRIPT: WALK back and EXIT the room'),
             (165, 'SCRIPT: stay OUT until the run ends')]
E2_SIMPLE_SCRIPT = [(30, 'SCRIPT: ENTER VIEW, walk to your marked spot and stay there'),
                    (150, 'SCRIPT: RETURN TO YOUR OFF-CAMERA SPOT and stay there')]


F3_SCRIPT = [(30, 'DOOR: open and close (1 of 3)'), (50, 'DOOR: open and close (2 of 3)'),
             (70, 'DOOR: open and close (3 of 3)'),
             (100, 'CURTAIN or FAN: move / switch (1 of 3)'), (120, 'CURTAIN or FAN: move / switch (2 of 3)'),
             (140, 'CURTAIN or FAN: move / switch (3 of 3)'),
             (170, 'OBJECT: pull across the view (1 of 2)'), (200, 'OBJECT: pull across the view (2 of 2)'),
             (230, 'PHOTO OF A PERSON: pull INTO view and hold'), (260, 'PHOTO: pull OUT of view'),
             (290, 'LAMP: ON'), (310, 'LAMP: OFF'), (320, 'LAMP: ON'), (340, 'LAMP: OFF (last item)')]

F5_SCRIPT = [(30, 'ENTER the room and move about'), (75, 'EXIT the room and stay out'),
             (165, 'ENTER the room and move about'), (210, 'EXIT the room and stay out'),
             (300, 'ENTER the room and move about'), (345, 'EXIT the room and stay out')]

DEFAULT_CONFIG = {
    'runtime_dir': '~/mantis-r2',
    'python': '~/.venvs/fpga-yolo/bin/python',
    'identity': 'identity.json',
    'receipt': 'C3-r2-receipt.json',
    'gate_report': '~/mantis_runs/VERIFY_C3/comparison.json',
    'gate_history': [],
    'runs_dir': '~/mantis_runs',
    'lcd_app': '~/mantis/mantis_status.py',
    'yolo': {'ncnn_precision': 'fp16', 'ncnn_manifest': '~/fpga-yolo-models/ncnn008/manifest.json', 'yolo_threads': 4},
    'rotation': 0,
    'warmup_seconds': 10,
    'sensors': 'on',
    'radar_uart': 'off',
    'governor': 'performance',
    'reset_delay_seconds': 2.5,
    'config_version': 5,
    'cooldown_min_seconds': 60,
    'cooldown_target_c': 50.0,
    'cooldown_max_seconds': 600,
    'start_temp_limit_c': 60.0,
    'presets': {
        'F3': {'arm': 'A2', 'seconds': 360, 'sensors': True, 'cues': F3_SCRIPT,
               'note': 'Disturbances from OUTSIDE the room; nobody inside. Follow the timed cues.'},
        'F4': {'arm': 'A2', 'seconds': 1800, 'sensors': True, 'note': '30-minute empty soak; nobody enters.'},
        'F5': {'arm': 'A2', 'seconds': 360, 'sensors': True, 'trigger': 'fusion', 'cues': F5_SCRIPT,
               'note': 'Live trigger: three walk-ins. Follow the timed cues.'},
        'E1': {'seconds': 180, 'attest_once_ok': True, 'note': 'Empty room, nobody present the whole run.'},
        'E2': {'seconds': 180, 'cues': E2_SCRIPT, 'note': 'Scripted person: follow the timed SCRIPT banners.'},
        'E3': {'seconds': 180, 'load': 2, 'cues': E2_SCRIPT,
               'note': 'E2 script with a fixed 2-core background load (stress-ng).'},
        'TEST': {'seconds': 60, 'note': 'Quick check of the pipeline; not campaign or fusion data.'},
        'DEMO': {'arm': 'A2', 'seconds': 300, 'sensors': True, 'preview': True, 'lcd': True,
                 'note': 'Demo with live crop preview; NOT eligible for measurement.'},
    },
}


def x(path):
    return Path(os.path.expanduser(str(path)))


def load_config():
    if not CONFIG_PATH.exists():
        sys.exit(f'No config at {CONFIG_PATH}. Run: /usr/bin/python3 {APP_DIR/"mantis.py"} install')
    cfg = json.loads(CONFIG_PATH.read_text())
    if cfg.get('config_version', 1) < 2:
        for key in ('presets', 'cooldown_seconds'):
            cfg.pop(key, None)
        cfg['config_version'] = 2
    if cfg.get('config_version') < 3:
        if cfg.get('gate_report'):
            cfg['gate_history'] = cfg.get('gate_history', [])+[cfg['gate_report']]
        for key in ('runtime_dir', 'identity', 'receipt', 'gate_report', 'yolo', 'sensors'):
            cfg.pop(key, None)
        cfg['config_version'] = 3
        save_config(cfg)
        print('[mantis] config updated to version 3 (runtime R2: ~/mantis-r2; run  mantis verify  before measuring)')
    if cfg.get('config_version') < 4:
        if cfg.get('gate_report'):
            cfg['gate_history'] = cfg.get('gate_history', [])+[cfg['gate_report']]
        for key in ('receipt', 'gate_report', 'yolo'):
            cfg.pop(key, None)
        cfg['config_version'] = 4
        save_config(cfg)
        print('[mantis] config updated to version 4 (C3 + R2 C3 profile, ncnn007; run  mantis verify  before measuring)')
    if cfg.get('config_version') < 5:
        if cfg.get('gate_report'):
            cfg['gate_history'] = cfg.get('gate_history', [])+[cfg['gate_report']]
        for key in ('gate_report', 'yolo'):
            cfg.pop(key, None)
        cfg['config_version'] = 5
        save_config(cfg)
        print('[mantis] config updated to version 5 (models ncnn008; run  mantis verify  before measuring)')
    merged = json.loads(json.dumps(DEFAULT_CONFIG))
    merged.update(cfg)
    merged['presets'] = {**DEFAULT_CONFIG['presets'], **cfg.get('presets', {})}
    return merged


def save_config(cfg):
    tmp = CONFIG_PATH.with_suffix('.tmp')
    tmp.write_text(json.dumps(cfg, indent=2)+'\n')
    os.replace(tmp, CONFIG_PATH)


def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def parse_mwh(text):

    text = re.sub(r'\x1b(?:\]|P|\^|_).*?(?:\x07|\x1b\\)', '', str(text), flags=re.S)
    text = re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', text)
    if any(ord(c) < 32 or 127 <= ord(c) < 160 for c in text):
        return None
    text = text.strip()
    if not re.fullmatch(r'(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)', text):
        return None
    try:
        value = float(text)
    except (ValueError, OverflowError):
        return None
    return value if math.isfinite(value) and 0 <= value <= sys.float_info.max/3.6 else None


def read_mwh(prompt):
    try:
        value = parse_mwh(input(prompt))
    except EOFError:
        value = None
    if value is None:
        print('Meter reading skipped (blank, terminal reply or non-numeric input); no value recorded.')
    return value


def banner(text, bell=True):
    line = '='*min(78, max(40, len(text)+4))
    sys.stdout.write(('\a' if bell else '')+f'\n{line}\n  {text}\n{line}\n')
    sys.stdout.flush()


ESCAPES = re.compile(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b.|[^\x20-\x7e]')


ARM_TEXT = {
    'A0': ('A0  FULL FRAMES', 'FPGA sends every full frame; the Pi runs YOLO on all of it (no ROI).'),
    'A1': ('A1  PI SOFTWARE ROI', 'FPGA sends full frames; the Pi finds the motion itself and runs YOLO on its crop.'),
    'A2': ('A2  FPGA ROI (MANTIS)', 'FPGA finds the motion and sends only the crop, or nothing when the scene is empty.'),
}


def arm_pause(preset, i, total, arm, previous):

    title, what = ARM_TEXT.get(arm, (arm, ''))
    change = 'ARM CHANGE' if previous and previous != arm else ('FIRST RUN' if not previous else 'SAME ARM')
    line = '#'*78
    sys.stdout.write('\a' + f'\n{line}\n#  {change}: run {i} of {total}  ({preset})\n#\n#  NEXT  ->  {title}\n'
                     f'#  {what}\n#\n'
                     + (f'#  previous run: {previous}\n#\n' if previous else '')
                     + '#  Before you continue:\n'
                     + '#    1. Step OUT of view; the scene must be empty for calibration.\n'
                     + '#    2. Do not touch the camera or the board.\n'
                     + '#    3. Follow the timed cue banners during the run exactly as in every other run.\n'
                     + '#  The launcher sets the FPGA mode itself; there is nothing to switch by hand.\n'
                     + f'{line}\n')
    sys.stdout.flush()
    if not sys.stdin.isatty():
        return True
    try:
        import termios
        termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
    except (ImportError, OSError):
        pass
    try:
        reply = input('Press Enter to start this run (or type q then Enter to stop here): ')
    except EOFError:
        return False
    return ESCAPES.sub('', reply).strip().lower() not in ('q', 'quit', 'stop')


def ask(question, default=False):

    if not sys.stdin.isatty():
        return default
    try:
        import termios
        termios.tcflush(sys.stdin.fileno(), termios.TCIFLUSH)
    except (ImportError, OSError):
        pass
    raw = input(question+(' [Y/n] ' if default else ' [y/N] '))
    words = re.findall(r'[a-z]+', ESCAPES.sub('', raw).lower())
    if not words:
        return default
    if words[-1] in ('y', 'yes'):
        return True
    if words[-1] not in ('n', 'no'):
        print(f'(read {raw!r}, not a yes; answer y or n)')
        return ask(question, default)
    return False


def next_name(runs, stem):
    taken = [int(m.group(1)) for p in runs.glob(stem+'_*') if (m := re.fullmatch(re.escape(stem)+r'_(\d+)', p.name))]
    return f'{stem}_{max(taken, default=0)+1:02d}'


def summary_of(folder):
    try:
        return json.loads((folder/'summary.json').read_text())
    except (OSError, ValueError):
        return None


def meminfo_mb():
    for line in Path('/proc/meminfo').read_text().splitlines():
        if line.startswith('MemAvailable:'):
            return int(line.split()[1])//1024
    return None


def temperature_c():
    r = sh(['vcgencmd', 'measure_temp'])
    m = re.search(r'([\d.]+)', r.stdout or '')
    return float(m.group(1)) if m else None


def throttled():
    r = sh(['vcgencmd', 'get_throttled'])
    m = re.search(r'0x([0-9a-fA-F]+)', r.stdout or '')
    return int(m.group(1), 16) if m else None


def governors():
    return sorted({p.read_text().strip() for p in Path('/sys/devices/system/cpu').glob('cpu[0-9]*/cpufreq/scaling_governor')})


GOVERNOR_HELPER = '/usr/local/sbin/mantis-governor'


def governor_allowed():
    return sh(['sudo', '-n', '-l', GOVERNOR_HELPER]).returncode == 0


def set_governor(name):
    return sh(['sudo', '-n', GOVERNOR_HELPER, name]).returncode == 0


def running(pattern):
    r = sh(['pgrep', '-af', pattern])
    return [line for line in r.stdout.splitlines() if 'mantis.py' not in line and 'pgrep' not in line]


def preflight(cfg, minutes, need_gate=True, load=0, apply_governor=True, demo_lcd=False):

    problems, facts = [], {}
    if cfg.get('campaign_receiver'):
        from campaign_c4 import campaign_guard
        problems.extend(campaign_guard(cfg, need_gate=need_gate))
    rt = x(cfg['runtime_dir'])
    for label, path in (('runtime', rt), ('identity', rt/cfg['identity']), ('receipt', rt/cfg['receipt']),
                        ('python', x(cfg['python']))):
        if not path.exists():
            problems.append(f'{label} missing: {path}')
    if need_gate and not x(cfg['gate_report']).exists():
        problems.append(f'VERIFY gate report missing: {cfg["gate_report"]} (run: mantis verify)')
    if busy := running(RUNNER_PATTERN):
        problems.append('a runner is already active: '+busy[0][:90])
    if running('mantis_status.py'):
        if demo_lcd:
            sh(['pkill', '-f', 'mantis_status.py']); time.sleep(1)
        else:
            problems.append('the LCD app is running; it must be off during measured runs (pkill -f mantis_status.py)')
    mem = meminfo_mb(); facts['mem_available_mb'] = mem
    need = 500 + 20*minutes
    if mem is not None and mem < need:
        problems.append(f'free memory {mem} MB < {need} MB needed for {minutes:.0f} min (reboot or close programs)')
    x(cfg['runs_dir']).mkdir(parents=True, exist_ok=True)
    free_gb = shutil.disk_usage(x(cfg['runs_dir'])).free/1e9; facts['disk_free_gb'] = round(free_gb, 1)
    if free_gb < 1 + 0.02*minutes:
        problems.append(f'only {free_gb:.1f} GB free disk')
    t = throttled(); facts['throttled'] = None if t is None else hex(t)
    if t is not None and t & 0xF:
        problems.append(f'Pi is throttling right now ({hex(t)}): check power supply and cooling')
    temp = temperature_c(); facts['start_temp_c'] = temp
    if temp is not None and temp > cfg['start_temp_limit_c']:
        problems.append(f'Pi at {temp:.1f} C (limit {cfg["start_temp_limit_c"]} C): let it cool first')
    gov = governors(); facts['governor_before'] = gov
    if cfg['governor'] and gov != [cfg['governor']]:
        if not apply_governor:
            facts['governor'] = gov+[f'(run/verify switch it to {cfg["governor"]})']
        elif set_governor(cfg['governor']):
            facts['governor'] = governors()
        else:
            problems.append(f'CPU governor is {gov} and could not be set to {cfg["governor"]}: '
                            'run once  sudo sh ~/mantis/setup-governor.sh')
    else:
        facts['governor'] = gov
    if load and not shutil.which('stress-ng'):
        problems.append('--load needs stress-ng (sudo apt install stress-ng)')
    return problems, facts


def cooldown(cfg, baseline_idle=False):

    if cfg.get('campaign_session') and not baseline_idle and not cfg.get('cooldown_baseline'):
        raise SystemExit('Measure mantis idle 180, then campaign_c4.py calibrate before bench or measured runs')
    stamp = x(cfg['runs_dir'])/'.last_end'
    try:
        last_end = float(stamp.read_text())
    except (OSError, ValueError):
        last_end = time.time()-cfg['cooldown_min_seconds']
    started = time.time()
    while True:
        waited_since_end = time.time()-last_end
        temp = temperature_c()
        if temp is None:
            raise SystemExit('Cooldown temperature unavailable; no run started')
        hot = not baseline_idle and temp > cfg['cooldown_target_c']
        if waited_since_end >= cfg['cooldown_min_seconds'] and not hot:
            return dict(wait_seconds=time.time()-started, seconds_since_last_end=waited_since_end,
                        start_temp_c=temp, target_c=None if baseline_idle else cfg['cooldown_target_c'],
                        baseline=cfg.get('cooldown_baseline'))
        if time.time()-started > cfg['cooldown_max_seconds']:
            raise SystemExit('Cooldown timed out; improve cooling, never silently run above target')
        sys.stdout.write(f'\r  cool-down: {waited_since_end:4.0f} s since last run, SoC '
                         f'{"--" if temp is None else f"{temp:.1f}"} C (target <= {cfg["cooldown_target_c"]:.0f} C) ')
        sys.stdout.flush(); time.sleep(2)
    if time.time()-started > 1:
        print()


def reset_lines():
    sh(['pinctrl', 'set', '16', 'ip', 'pd'])
    sh(['pinctrl', 'set', '4', 'ip', 'pu'])


def pulse_reset():
    subprocess.run(['pinctrl', 'set', '4', 'op', 'dl'], check=True)
    time.sleep(0.2)
    subprocess.run(['pinctrl', 'set', '4', 'ip', 'pu'], check=True)


def supervise(cmd, cwd, log_path, cfg, cal_marker, windows=None, on_cal=None, activity_markers=None):

    master, slave = pty.openpty()
    proc = subprocess.Popen(cmd, cwd=cwd, stdin=slave, stdout=slave, stderr=slave, close_fds=True)
    os.close(slave)
    log = log_path.open('ab')
    out = sys.stdout.buffer
    watch = [master]

    marker_fd = sys.stdin.fileno() if activity_markers is not None else None
    if marker_fd is not None:
        watch.append(marker_fd)
    tail, events = b'', []
    cue_log = []
    prompted = calibrated = False
    interrupted = []

    def emit(data):
        out.write(data); out.flush(); log.write(data); log.flush()

    def on_sigint(*_):
        if not interrupted:
            interrupted.append(True)
            emit(b'\n[mantis] Ctrl+C: the runner is stopping cleanly (it marks the run INVALID)\n')
    previous = signal.signal(signal.SIGINT, on_sigint)
    try:
        while True:
            now = time.monotonic()
            timeout = max(0., min(t for t, _ in events)-now) if events else None
            try:
                ready, _, _ = select.select(watch, [], [], timeout)
            except InterruptedError:
                continue
            if master in ready:
                try:
                    data = os.read(master, 4096)
                except OSError:
                    data = b''
                if not data:
                    break
                emit(data)
                tail = (tail+data)[-512:]
                if not prompted and PROMPT in tail:
                    prompted = True
                    pulse_reset()
                    emit(f'\n[mantis] FPGA reset pulsed (GPIO4). Enter in {cfg["reset_delay_seconds"]} s; '
                         f'frame 1 follows the FPGA self-test (~15-20 s).\n'.encode())
                    events.append((time.monotonic()+cfg['reset_delay_seconds'], 'enter'))
                if not calibrated and cal_marker in tail:
                    calibrated = True
                    if on_cal:
                        on_cal()
                    for delay, action in (windows or []):
                        events.append((time.monotonic()+delay, action))
            if marker_fd in ready:
                try:
                    key = os.read(marker_fd, 4096)
                except OSError:
                    key = b''
                    emit(b'\n[mantis] Activity input unavailable. Record the observed interval after the run.\n')
                if not key:
                    watch.remove(marker_fd)
                else:
                    action = {b'i': 'entry', b'o': 'exit'}.get(key.strip().lower())
                    if action:
                        marker = dict(t_mono=time.monotonic(), cue=f'Operator marked {action}',
                                      activity=action)
                        activity_markers.append(marker)
                        cue_log.append(marker)
                        emit(f"\n[mantis] {marker['cue']}. Measurement continues.\n".encode())
            now = time.monotonic()
            for item in [e for e in events if e[0] <= now]:
                events.remove(item)
                if item[1] == 'enter':
                    os.write(master, b'\n'); emit(b'[mantis] Enter sent\n')
                else:
                    banner(item[1])
                    log.write(f'\n[mantis] t_mono={time.monotonic():.3f} {item[1]}\n'.encode()); log.flush()
                    cue_log.append(dict(t_mono=round(time.monotonic(), 3), cue=item[1]))
    finally:
        code = proc.wait()
        signal.signal(signal.SIGINT, previous)
        os.close(master); log.close()
        if cue_log:
            log_path.with_suffix('.cues.json').write_text(json.dumps(cue_log, indent=1)+'\n')
    return code


def in_tmux_or_reexec(name):
    if os.environ.get('TMUX') or os.environ.get('MANTIS_NO_TMUX') or not sys.stdin.isatty():
        return
    if not shutil.which('tmux'):
        print('tmux not installed: continuing without SSH-drop protection (sudo apt install tmux)')
        return
    inner = shlex.join([sys.executable, str(Path(__file__).resolve())]+sys.argv[1:])
    inner += "; echo; read -p 'Finished. Press Enter to close this window. ' _"
    if sh(['tmux', 'has-session', '-t', 'mantis']).returncode == 0:
        subprocess.run(['tmux', 'new-window', '-t', 'mantis', '-n', name, inner], check=True)
        os.execvp('tmux', ['tmux', 'attach', '-t', 'mantis'])
    os.execvp('tmux', ['tmux', 'new-session', '-s', 'mantis', '-n', name, inner])


def cmd_status(cfg, a):
    problems, facts = preflight(cfg, minutes=10, apply_governor=False)
    rt = x(cfg['runtime_dir'])
    print('MANTIS status')
    print(f'  runtime     {rt}')
    print(f'  receipt     {cfg["receipt"]}')
    print(f'  gate        {cfg["gate_report"]}')
    print(f'  memory      {facts.get("mem_available_mb")} MB available')
    print(f'  disk        {facts.get("disk_free_gb")} GB free')
    print(f'  temperature {facts.get("start_temp_c")} C   throttled {facts.get("throttled")}')
    print(f'  governor    {" ".join(facts.get("governor") or [])}')
    current = (facts.get('governor') or [''])[0]
    if current != cfg['governor'] and not governor_allowed():
        problems.append('the governor helper is not installed: run once  sudo sh ~/mantis/setup-governor.sh')
    print(f'  sensors     {cfg["sensors"]}   radar UART {cfg["radar_uart"]}')
    if not problems and (x(cfg['python'])).exists():
        r = sh([str(x(cfg['python'])), 'identity.py', 'check', '--receipt', cfg['receipt']], cwd=rt)
        print('  identity   ', 'IDENTITY_PASS' if '"IDENTITY_PASS"' in r.stdout else 'FAIL: '+(r.stderr or r.stdout)[-200:])
    print('READY' if not problems else 'NOT READY:\n  - '+'\n  - '.join(problems))
    return 0 if not problems else 1


def cmd_verify(cfg, a):
    runs = x(cfg['runs_dir']); runs.mkdir(parents=True, exist_ok=True)
    name = next_name(runs, 'VERIFY')
    in_tmux_or_reexec(name)
    problems, facts = preflight(cfg, minutes=2, need_gate=False)
    if problems:
        sys.exit('NOT READY:\n  - '+'\n  - '.join(problems))
    rt, py, out = x(cfg['runtime_dir']), str(x(cfg['python'])), runs/name
    banner(f'{name}: keep the scene EMPTY and the camera fixed until "Calibration PASS"', bell=False)
    if not ask('Scene EMPTY and camera FIXED for calibration?'):
        print('Cancelled; nothing started.'); return 3
    reset_lines()
    cmd = [py, 'verify.py', '--receipt', cfg['receipt'], '--frames', str(a.frames), '--output', str(out),
           '--rotation', str(cfg['rotation']), '--confirm-empty']
    logs = runs/'logs'; logs.mkdir(exist_ok=True)
    (logs/f'{name}.launch.json').write_text(json.dumps(dict(command=cmd, facts=facts, started=time.time()), indent=2))
    code = supervise(cmd, rt, logs/f'{name}.console.log', cfg, CAL_VERIFY,
                     on_cal=lambda: banner('Calibration PASS: now stand in view and move an arm until FINISHED'))
    (x(cfg['runs_dir'])/'.last_end').write_text(str(time.time()))
    if code != 0:
        print(f'VERIFY failed (exit {code}); the default gate is unchanged. Folder kept: {out}')
        return code
    try:
        report = json.loads((out/'comparison.json').read_text())
    except (OSError, ValueError):
        report = {}
    if (report.get('result_status') == 'PASS' and report.get('verified_frames', 0) >= 200
            and report.get('crop_frames', 0) >= 1):
        candidate = dict(cfg, gate_report=str(out/'comparison.json'), campaign_gate=dict(
            session=cfg.get('campaign_session'), scene=cfg.get('campaign_scene'),
            selected_at_unix=time.time(), path=str((out/'comparison.json').resolve()),
            sha256=hashlib.sha256((out/'comparison.json').read_bytes()).hexdigest()))
        if cfg.get('campaign_receiver'):
            from campaign_c4 import campaign_guard
            if issues := campaign_guard(candidate):
                print('Gate not selected: '+'; '.join(issues))
                return 1
            cfg['campaign_gate'] = candidate['campaign_gate']
        cfg['gate_history'] = cfg.get('gate_history', [])+[cfg['gate_report']]
        cfg['gate_report'] = str(out/'comparison.json').replace(str(HOME), '~', 1)
        save_config(cfg)
        print(f'Default gate is now {cfg["gate_report"]}')
        (runs/'.done').mkdir(exist_ok=True); (runs/'.done'/name).touch()
        return 0
    print('Gate did not pass; the default gate is unchanged.')
    return 1


def build_run(cfg, preset_name, arm, a):
    p = cfg['presets'].get(preset_name)
    if p is None:
        sys.exit(f'Unknown preset {preset_name}. Known: {", ".join(cfg["presets"])}')
    arm = (arm or p.get('arm') or '').upper()
    if arm not in ARMS:
        sys.exit(f'{preset_name} needs an arm: A0 (full), A1 (Pi ROI) or A2 (FPGA ROI)')
    if p.get('arm') and arm != p['arm']:
        sys.exit(f'{preset_name} is defined for {p["arm"]} only')
    seconds = a.seconds or p['seconds']
    load = a.load if a.load is not None else p.get('load', 0)
    sensors = cfg['sensors'] if p.get('sensors') else 'off'
    trigger = p.get('trigger', 'none')
    preview = bool(p.get('preview'))
    runtime_arm, skip = ARMS[arm]
    stem = f'{preset_name}_{arm}'+(f'_L{load}' if load else '')
    y = cfg['yolo']
    walk_markers = getattr(a, 'walk_markers', False)
    if walk_markers and (preset_name not in ('E2', 'E3') or not sys.stdin.isatty()):
        sys.exit('--walk-markers requires an interactive E2 or E3 run')
    simple_e2 = getattr(a, 'simple_e2', False)
    if simple_e2 and (preset_name not in ('E2', 'E3') or seconds != 180):
        sys.exit('--simple-e2 requires the 180-second E2 or E3 preset')
    script = E2_SIMPLE_SCRIPT if simple_e2 else p.get('cues', [])
    cues = [(t, c) for t, c in script if t < seconds]
    note = (f'{preset_name}: enter at 0:30, stay at your marked spot, leave at 2:30.'
            + (f' {load} background CPU workers run.' if load else '')
            if simple_e2 else p.get('note', ''))
    return dict(preset=preset_name, arm=arm, runtime_arm=runtime_arm, skip=skip, seconds=seconds, load=load,
                sensors=sensors, trigger=trigger, preview=preview, stem=stem, note=note, yolo=y,
                cues=cues, attest_once_ok=bool(p.get('attest_once_ok')), lcd=bool(p.get('lcd')),
                walk_markers=walk_markers, simple_e2=simple_e2)


def save_walk_activity(out, summary, markers):
    start = summary.get('measurement_start_monotonic')
    end = summary.get('measurement_end_monotonic')
    in_window = [m for m in markers if start is not None and end is not None and start <= m['t_mono'] < end]
    if [m['activity'] for m in in_window] != ['entry', 'exit']:
        print('[mantis] Expected one entry and one exit mark during measurement. '
              'Record the observed interval later with campaign_c4.py activity.')
        return
    entry, leave = [m['t_mono']-start for m in in_window]
    if leave <= entry:
        print('[mantis] Entry and exit marks have no elapsed time. Record the observed interval later.')
        return
    record = dict(source='operator live keyboard marks; not automatic ground truth',
                  presence_intervals_seconds=[[entry, leave]], occupancy_fraction=(leave-entry)/(end-start),
                  notes='', entered_at_unix=time.time(), marks=in_window)
    path = out/'operator_activity.json'
    if path.exists():
        print('[mantis] Existing activity annotation retained. Marks are in the cue log.')
        return
    try:
        from campaign_c4 import save
        save(path, record)
    except OSError as exc:
        print(f'[mantis] Activity record could not be saved: {exc}. Marks are in the cue log.')
    else:
        print(f'[mantis] Recorded entry at {entry:.1f} s and exit at {leave:.1f} s.')


def run_one(cfg, spec, name, attest=True, ask_power=True):
    runs = x(cfg['runs_dir'])
    minutes = (spec['seconds']+cfg['warmup_seconds'])/60
    cooldown_record = cooldown(cfg)
    problems, facts = preflight(cfg, minutes, load=spec['load'], demo_lcd=spec.get('lcd', False))
    if problems:
        print('NOT READY:\n  - '+'\n  - '.join(problems)); return 2
    banner(f'{name}: {spec["note"]}', bell=False)
    print(f'  arm {spec["arm"]} ({spec["runtime_arm"]}{", skip empty" if spec["skip"] else ""}), '
          f'{spec["seconds"]} s after {cfg["warmup_seconds"]} s warm-up, sensors {spec["sensors"]}, '
          f'trigger {spec["trigger"]}{", load "+str(spec["load"])+" cores" if spec["load"] else ""}'
          f'{", LIVE PREVIEW (not measurement-eligible)" if spec["preview"] else ""}')
    if attest and not ask('Scene EMPTY and camera FIXED for calibration?'):
        print('Cancelled; nothing started.'); return 3
    y, rt, py, out = spec['yolo'], x(cfg['runtime_dir']), str(x(cfg['python'])), runs/name
    cmd = [py, 'run.py', '--arm', spec['arm'], '--seconds', str(spec['seconds']),
           '--warmup-seconds', str(cfg['warmup_seconds']), '--scene', name, '--output', str(out),
           '--receipt', cfg['receipt'], '--gate', str(x(cfg['gate_report'])),
           '--manifest', str(x(y['ncnn_manifest'])), '--precision', y['ncnn_precision'],
           '--yolo-threads', str(y['yolo_threads']), '--rotation', str(cfg['rotation']),
           '--confirm-empty', '--sensors', spec['sensors']]
    if spec['sensors'] == 'on':
        cmd += ['--radar-uart', cfg['radar_uart']]
    if spec['trigger'] == 'fusion':
        cmd += ['--trigger', 'fusion']
    if spec['preview']:
        cmd += ['--live-preview']
    logs = runs/'logs'; logs.mkdir(parents=True, exist_ok=True)
    context = dict(session=cfg.get('campaign_session'), scene=cfg.get('campaign_scene'),
                   preset=spec['preset'], seconds=spec['seconds'], load=spec['load'],
                   planned_presence_seconds=[] if spec['preset'] == 'E1' else [[15, 135]],
                   planned_presence_scope='cue schedule only; operator records actual occupancy separately',
                   rotation=cfg['rotation'], cooldown=cooldown_record,
                   receiver=cfg.get('campaign_receiver'), scene_gate=cfg.get('campaign_gate'))
    if spec['simple_e2']:
        context['e2_protocol'] = 'simple-v1'
        context['planned_presence_seconds'] = [[t for t, _ in spec['cues']]]
    launch = dict(command=cmd, spec=spec, facts=facts, gate=cfg['gate_report'], started=time.time(), context=context)
    (logs/f'{name}.launch.json').write_text(json.dumps(launch, indent=2))
    stress = []

    def start_load():
        banner(f'CALIBRATION DONE. Warm-up {cfg["warmup_seconds"]} s, then the measurement window. {spec["note"]}')
        if spec['load']:
            stress.append(subprocess.Popen(['stress-ng', '--cpu', str(spec['load']), '--timeout',
                                            f'{cfg["warmup_seconds"]+spec["seconds"]+30}s', '--quiet']))
    reset_lines()
    lcd = None
    if spec.get('lcd'):

        lcd = subprocess.Popen(['/usr/bin/python3', str(x(cfg['lcd_app'])), '--run', str(out)],
                               stdout=(logs/f'{name}.lcd.log').open('w'), stderr=subprocess.STDOUT)
        print(f'[mantis] LCD live view started (demo run)', flush=True)
    start_cue = 'MEASUREMENT STARTED: reset the power meter energy counter now'
    if spec['simple_e2']:
        start_cue += ', then walk to your off-camera spot'
    windows = [(cfg['warmup_seconds'], start_cue),
               (cfg['warmup_seconds']+spec['seconds'], 'MEASUREMENT ENDED: photograph the power meter now')]
    activity_markers = [] if spec.get('walk_markers') else None
    if activity_markers is not None:
        windows += [(cfg['warmup_seconds']+t, 'PACE GUIDE: '+cue.split(': ', 1)[-1].replace(' now', ''))
                    for t, cue in spec['cues']]
        print('[mantis] Use the timed cues as guides. During measurement, type i then Enter '
              'as you enter the view and o then Enter once you leave it.')
    else:
        windows += [(cfg['warmup_seconds']+t, cue) for t, cue in spec['cues']]
    if activity_markers is None and not spec['simple_e2']:
        windows += [(cfg['warmup_seconds']+t-5, 'GET READY, in 5 s: '+cue.split(': ', 1)[-1])
                    for t, cue in spec['cues'] if t >= 5]
    try:
        code = supervise(cmd, rt, logs/f'{name}.console.log', cfg, CAL_RUN, windows, on_cal=start_load,
                         activity_markers=activity_markers)
    finally:
        for s in stress:
            s.terminate(); s.wait()
        (runs/'.last_end').write_text(str(time.time()))
    s = summary_of(out)
    if out.exists():
        (out/'campaign_context.json').write_text(json.dumps(context, indent=2)+'\n')
    if s:
        if activity_markers is not None:
            save_walk_activity(out, s, activity_markers)
        print_summary(name, s)
    if s and not ask_power:
        print(f'Add the meter reading later from its photo:  mantis power {name} <mWh>')
    if s and ask_power and sys.stdin.isatty():
        value = read_mwh('Meter energy over the measurement window, in mWh (Enter to skip): ')
        if value is not None:
            watts = value*3.6/spec['seconds']
            (out/'operator_power.json').write_text(json.dumps(dict(
                energy_mWh=value, window_seconds=spec['seconds'], average_W=round(watts, 3),
                source='USB-C meter energy counter, reset at MEASUREMENT STARTED and read at MEASUREMENT ENDED',
                entered_at_unix=time.time()), indent=2)+'\n')
            print(f'Average power {watts:.2f} W saved to operator_power.json')
    (runs/'.done').mkdir(exist_ok=True); (runs/'.done'/name).touch()
    if lcd is not None:
        if lcd.poll() is None:
            print('The LCD now shows this run\'s results. It stays on until you close this window '
                  '(or: pkill -f mantis_status.py).')
        else:
            print(f'The LCD app stopped early; see {logs}/{name}.lcd.log')
    return code


def cmd_run(cfg, a):
    spec = build_run(cfg, a.preset.upper(), a.arm, a)
    runs = x(cfg['runs_dir']); runs.mkdir(parents=True, exist_ok=True)
    name = next_name(runs, spec['stem'])
    in_tmux_or_reexec(name)
    return run_one(cfg, spec, name)


def quiet_complete_run(out):

    try:
        s = json.loads((out/'summary.json').read_text())
    except (OSError, ValueError):
        return False
    frames = s.get('measurement_capture_frames') or 0
    return (s.get('status') == 'INSUFFICIENT_DURATION_OR_RESULTS' and not s.get('error') and frames > 1
            and s.get('measurement_skip_count') == frames and s.get('arm') in ('fpga', 'pi'))


def cmd_campaign(cfg, a):
    preset = a.preset.upper()
    resume = f'mantis campaign {preset} --reps {a.reps}'
    if a.walk_markers or a.simple_e2:
        cue_mode = '--simple-e2' if a.simple_e2 else '--walk-markers'
        resume = shlex.join([sys.executable, str(Path(__file__).resolve()), 'campaign', preset,
                             '--reps', str(a.reps), cue_mode])
    order = []
    for r in range(a.reps):
        order += ['A0', 'A1', 'A2'] if r % 2 == 0 else ['A2', 'A1', 'A0']
    order = order[a.skip:]
    in_tmux_or_reexec(f'{preset}-campaign')
    print(f'Campaign {preset}: {len(order)} runs in this order: {" ".join(order)}'
          f'{f" (first {a.skip} skipped)" if a.skip else ""}')
    runs = x(cfg['runs_dir']); runs.mkdir(parents=True, exist_ok=True)
    attest_each = True
    if a.attest_once:
        if not build_run(cfg, preset, 'A0', a)['attest_once_ok']:
            sys.exit(f'--attest-once is only for empty-room presets; {preset} has a person in it.')
        if not ask(f'The room stays EMPTY and the camera FIXED for all {len(order)} runs (about '
                   f'{len(order)*5} min)?'):
            print('Cancelled; nothing started.'); return 3
        attest_each = False
    previous = None
    for i, arm in enumerate(order, 1):
        spec = build_run(cfg, preset, arm, a)
        name = next_name(runs, spec['stem'])
        if not a.no_pause and not arm_pause(preset, i, len(order), arm, previous):
            done = a.skip+i-1
            print(f'Paused by you before run {i}. Resume with:  {resume} --skip {done}')
            return 0
        previous = arm
        banner(f'Campaign {preset}: run {i}/{len(order)} -> {name}', bell=False)
        code = run_one(cfg, spec, name, attest=attest_each, ask_power=attest_each)
        if code != 0 and quiet_complete_run(runs/name):
            print(f'[mantis] {name}: complete quiet run (every frame filtered, no YOLO work); the runtime labels it '
                  f'INSUFFICIENT_DURATION_OR_RESULTS. Kept as a replicate for the analysis; campaign continues.')
            code = 0
        if code != 0:
            done = a.skip+i-1
            print(f'Stopped after a failed run. Resume with:  {resume} --skip {done}')
            return code
    print(f'Campaign {preset} complete.')
    return 0


def print_summary(name, s):
    def med(key, scale=1e3):
        v = (s.get(key) or {}).get('median'); return '--' if v is None else f'{v*scale:.1f}'

    def p95(key, scale=1e3):
        v = (s.get(key) or {}).get('p95'); return '--' if v is None else f'{v*scale:.1f}'
    frames = s.get('measurement_capture_frames') or 0
    link = s.get('total_measurement_link_bytes')
    temps = (s.get('cpu') or {}).get('temperature_c') or []
    print(f'\n{name}: {s.get("status")}  arm {s.get("arm")} ({s.get("mode")})  '
          f'{"eligible" if s.get("eligible_for_measurement") else "NOT eligible"}')
    print(f'  capture {(s.get("capture_interval_fps") or 0):.1f} fps   YOLO {(s.get("inference_result_interval_fps") or 0):.1f} results/s')
    print(f'  receive->result median {med("validation_to_result_seconds")} ms, p95 {p95("validation_to_result_seconds")} ms'
          f'   YOLO median {med("yolo_seconds")} ms')
    if s.get('arm') == 'pi':
        print(f'  Pi ROI median {med("pi_roi_seconds_every_validated_frame")} ms')
    print(f'  link {"--" if not frames or link is None else f"{link/frames/1e3:.1f} KB"} per frame (average)'
          f'   skipped {100*(s.get("measurement_skip_count") or 0)/frames if frames else 0:.0f} %')
    cpu_percent = (s.get('cpu') or {}).get('system_busy_percent')
    cpu_label = '--' if cpu_percent is None else f'{cpu_percent:.0f}'
    print(f'  Pi CPU {cpu_label} %   peak temp '
          f'{max(temps) if temps else "--"} C   runner RSS {(s.get("runner_peak_rss_bytes") or 0)/2**20:.0f} MB')
    if s.get('error'):
        print('  error:', s['error'])


def cmd_list(cfg, a):
    runs = x(cfg['runs_dir'])
    for d in sorted([p for p in runs.iterdir() if p.is_dir() and not p.name.startswith('.') and p.name != 'logs'],
                    key=lambda p: p.stat().st_mtime) if runs.exists() else []:
        s = summary_of(d)
        if s:
            power = d/'operator_power.json'
            extra = f'{json.loads(power.read_text())["average_W"]:.2f} W' if power.exists() else ''
            print(f'{d.name:22} {s.get("status", "?"):8} {s.get("arm", ""):5} {(s.get("requested_seconds") or 0):6.0f} s '
                  f'{"" if s.get("eligible_for_measurement") else "demo "}{extra}')
        elif (d/'bench_yolo.json').exists():
            print(f'{d.name:22} BENCH')
        elif (d/'comparison.json').exists():
            print(f'{d.name:22} VERIFY   {"(default gate)" if x(cfg["gate_report"]).parent == d else ""}')
        else:
            print(f'{d.name:22} incomplete or running')
    return 0


def cmd_show(cfg, a):
    runs = x(cfg['runs_dir'])
    if a.run:
        folder = runs/a.run
    else:
        cands = [p for p in runs.iterdir() if (p/'summary.json').exists()] if runs.exists() else []
        if not cands:
            sys.exit('No finished runs yet.')
        folder = max(cands, key=lambda p: (p/'summary.json').stat().st_mtime)
    s = summary_of(folder)
    if not s:
        sys.exit(f'No summary in {folder}')
    print_summary(folder.name, s)
    power = folder/'operator_power.json'
    if power.exists():
        pw = json.loads(power.read_text())
        print(f'  power {pw["average_W"]:.2f} W average ({pw["energy_mWh"]} mWh over {pw["window_seconds"]} s)')
    return 0


def cmd_power(cfg, a):
    value = parse_mwh(a.mwh)
    if value is None:
        print('Invalid meter reading; nothing recorded.')
        return 2
    out = x(cfg['runs_dir'])/a.run
    s = summary_of(out)
    if not s:
        sys.exit(f'No finished run {a.run}')
    secs = s['requested_seconds']
    (out/'operator_power.json').write_text(json.dumps(dict(
        energy_mWh=value, window_seconds=secs, average_W=round(value*3.6/secs, 3),
        source='USB-C meter energy counter over the measurement window (entered afterwards)',
        entered_at_unix=time.time()), indent=2)+'\n')
    print(f'{a.run}: {value*3.6/secs:.2f} W average saved')
    return 0


def cmd_idle(cfg, a):

    runs = x(cfg['runs_dir']); runs.mkdir(parents=True, exist_ok=True)
    name = next_name(runs, 'IDLE')
    in_tmux_or_reexec(name)
    if a.seconds < 180:
        raise SystemExit('Campaign idle baseline requires at least 180 seconds')
    cooldown_record = cooldown(cfg, baseline_idle=True)
    problems, facts = preflight(cfg, minutes=a.seconds/60, need_gate=False)
    if problems:
        sys.exit('NOT READY:\n  - '+'\n  - '.join(problems))

    for _ in range(10):
        out = runs/next_name(runs, 'IDLE')
        try:
            out.mkdir()
        except FileExistsError:
            continue
        break
    else:
        sys.exit('Unable to reserve a new idle run directory')
    name = out.name
    banner(f'{name}: idle power baseline for {a.seconds} s. Nothing runs; leave the box alone.', bell=False)
    banner('MEASUREMENT STARTED: reset the power meter energy counter now')
    start = time.time(); mono_start = time.monotonic(); temps = []; samples = []
    throttle_start = throttled()
    while (left := a.seconds-(time.time()-start)) > 0:
        if (t := temperature_c()) is not None:
            temps.append(t)
            samples.append(dict(elapsed_seconds=time.monotonic()-mono_start, celsius=t))
        sys.stdout.write(f'\r  {left:4.0f} s left '); sys.stdout.flush(); time.sleep(min(2, max(left, 0)))
    print(); banner('MEASUREMENT ENDED: photograph the power meter now')
    (out/'idle.json').write_text(json.dumps(dict(kind='idle_baseline', seconds=a.seconds, facts=facts,
        temperature_c=temps, temperature_samples=samples, throttle_start=throttle_start,
        throttle_end=throttled(), cooldown=cooldown_record,
        campaign_session=cfg.get('campaign_session'), started_at_unix=start), indent=2)+'\n')
    value = read_mwh('Meter energy over the window, in mWh (Enter to skip): ') if sys.stdin.isatty() else None
    if value is not None:
        (out/'operator_power.json').write_text(json.dumps(dict(energy_mWh=value, window_seconds=a.seconds,
            average_W=round(value*3.6/a.seconds, 3), source='USB-C meter energy counter, idle baseline',
            entered_at_unix=time.time()), indent=2)+'\n')
        print(f'Idle baseline {value*3.6/a.seconds:.2f} W')
    (runs/'.last_end').write_text(str(time.time()))
    (runs/'.done').mkdir(exist_ok=True); (runs/'.done'/name).touch()
    return 0


def cmd_bench(cfg, a):

    script = APP_DIR/'bench_yolo.py'
    if not script.exists():
        sys.exit(f'Copy pi/tools/bench_yolo.py to {script} first')
    runs = x(cfg['runs_dir']); runs.mkdir(parents=True, exist_ok=True)
    name = next_name(runs, 'BENCH')
    cooldown(cfg)
    problems, facts = preflight(cfg, minutes=5, need_gate=False)
    if problems:
        sys.exit('NOT READY:\n  - '+'\n  - '.join(problems))
    out = runs/name; out.mkdir()
    banner(f'{name}: YOLO benchmark, about 3 minutes. Leave the Pi alone.', bell=False)
    y = cfg['yolo']
    rc = subprocess.call([str(x(cfg['python'])), str(script), '--runtime', str(x(cfg['runtime_dir'])),
                          '--manifest', str(x(y['ncnn_manifest'])), '--precision', y['ncnn_precision'],
                          '--threads', str(y['yolo_threads']), '--repeats', str(a.repeats),
                          '--output', str(out/'bench_yolo.json')])
    (out/'facts.json').write_text(json.dumps(dict(facts, exit_code=rc, end_temp_c=temperature_c()), indent=2)+'\n')
    (runs/'.last_end').write_text(str(time.time()))
    print(f'{name}: saved {out/"bench_yolo.json"}' if rc == 0 else f'{name}: FAILED (exit {rc})')
    return rc


REPORT_METRICS = [
    ('latency_med_ms', lambda s: (s.get('validation_to_result_seconds') or {}).get('median', None) and
     s['validation_to_result_seconds']['median']*1e3),
    ('latency_p95_ms', lambda s: (s.get('validation_to_result_seconds') or {}).get('p95', None) and
     s['validation_to_result_seconds']['p95']*1e3),
    ('decisions_per_s', lambda s: s.get('inference_result_interval_fps')),
    ('delivered_pct', lambda s: 100*s['capture_interval_fps']/s['sensor_cadence_hz']
     if s.get('capture_interval_fps') and s.get('sensor_cadence_hz') else None),
    ('fpga_to_pi_ms', lambda s: (s.get('pixel_packet_commit_to_end_seconds') or {}).get('median', None) and
     s['pixel_packet_commit_to_end_seconds']['median']*1e3),
    ('pi_cpu_pct', lambda s: (s.get('cpu') or {}).get('system_busy_percent')),
    ('link_kb_per_frame', lambda s: s['total_measurement_link_bytes']/s['measurement_capture_frames']/1e3
     if s.get('measurement_capture_frames') and s.get('total_measurement_link_bytes') is not None else None),
    ('skipped_pct', lambda s: 100*s.get('measurement_skip_count', 0)/s['measurement_capture_frames']
     if s.get('measurement_capture_frames') else None),
    ('roi_ready_ms', lambda s: ((s.get('post_capture_tail_seconds') or {}).get('median') if s.get('arm') == 'fpga'
     else (s.get('pi_roi_seconds_every_validated_frame') or {}).get('median') if s.get('arm') == 'pi' else None)),
    ('peak_temp_c', lambda s: max((s.get('cpu') or {}).get('temperature_c') or [None]) if (s.get('cpu') or {}).get('temperature_c') else None),
]


def cmd_report(cfg, a):

    import csv
    import statistics
    preset = a.preset.upper()
    runs = x(cfg['runs_dir'])
    rows, skipped = [], []
    for d in sorted(runs.glob(f'{preset}_A[012]*')):
        s = summary_of(d)
        if not s:
            continue
        if s.get('status') != 'VALID' or not s.get('eligible_for_measurement'):
            skipped.append(f'{d.name} ({s.get("status")}{"" if s.get("eligible_for_measurement") else ", demo"})'); continue
        if cfg.get('campaign_receiver'):
            from campaign_c4 import RECEIVER
            ctx = json.loads((d/'campaign_context.json').read_text()) if (d/'campaign_context.json').exists() else {}
            if (any((s.get('identity') or {}).get(k) != RECEIVER[k] for k in
                    ('identity_record_sha256', 'receiver_binary_sha256', 'programming_receipt_sha256')) or
                    ctx.get('session') != cfg.get('campaign_session') or ctx.get('scene') != cfg.get('campaign_scene') or
                    (s.get('verify_gate') or {}).get('sha256') != (cfg.get('campaign_gate') or {}).get('sha256')):
                skipped.append(f'{d.name} (different receiver/receipt/session/scene gate)'); continue
        r = dict(run=d.name, arm=d.name.split('_')[1], identity=(s.get('identity') or {}).get('identity_record_sha256', '')[:8],
                 gate=(s.get('verify_gate') or {}).get('sha256', '')[:8])
        r['_cohort'] = ((s.get('identity') or {}).get('identity_record_sha256'),
                        (s.get('identity') or {}).get('receiver_binary_sha256'),
                        (s.get('identity') or {}).get('programming_receipt_sha256'),
                        (s.get('verify_gate') or {}).get('sha256'))
        for key, read in REPORT_METRICS:
            try:
                r[key] = read(s)
            except (KeyError, TypeError, ZeroDivisionError):
                r[key] = None
        if r.get('roi_ready_ms') is not None:
            r['roi_ready_ms'] *= 1e3
        pw = d/'operator_power.json'
        r['power_w'] = json.loads(pw.read_text())['average_W'] if pw.exists() else None
        rows.append(r)
    if not rows:
        sys.exit(f'No VALID runs for {preset} yet.')
    cols = [k for k, _ in REPORT_METRICS]+['power_w']
    idents = {r.pop('_cohort') for r in rows}
    print(f'{preset}: {len(rows)} valid runs' + (f'; excluded (still reported): {", ".join(skipped)}' if skipped else ''))
    if len(idents) > 1:
        print('REFUSED pooled means: different receiver/runtime/receipt/gate cohorts. '
              'Use analyze_campaign_c4.py for separate cohort tables:', idents)
        return 2
    stats = {}
    print(f'{"metric":20}' + ''.join(f'{arm:>22}' for arm in ('A0', 'A1', 'A2')))
    for c in cols:
        line = f'{c:20}'
        for arm in ('A0', 'A1', 'A2'):
            vals = [r[c] for r in rows if r['arm'] == arm and r[c] is not None]
            if vals:
                m = statistics.fmean(vals); sd = statistics.stdev(vals) if len(vals) > 1 else 0.0
                stats[(c, arm)] = m
                line += f'{f"{m:.4g} +/- {sd:.2g} (n={len(vals)})":>22}'
            else:
                line += f'{"--":>22}'
        print(line)
    print('Ratios of means (lower-is-better metrics: values > 1 favour A2):')
    for c in ('latency_med_ms', 'latency_p95_ms', 'pi_cpu_pct', 'link_kb_per_frame', 'fpga_to_pi_ms', 'roi_ready_ms', 'power_w'):
        for base in ('A1', 'A0'):
            if stats.get((c, base)) and stats.get((c, 'A2')):
                print(f'  {c:18} {base}/A2 = {stats[(c, base)]/stats[(c, "A2")]:.3g}')
    for base in ('A1', 'A0'):
        if stats.get(('decisions_per_s', base)) and stats.get(('decisions_per_s', 'A2')):
            print(f'  {"decisions_per_s":18} A2/{base} = {stats[("decisions_per_s", "A2")]/stats[("decisions_per_s", base)]:.3g}')
    out = runs/f'report_{preset}.csv'
    with out.open('w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=['run', 'arm', 'identity', 'gate']+cols); w.writeheader(); w.writerows(rows)
    print(f'Per-run table: {out}')
    return 0


def cmd_lcd(cfg, a):
    if running(RUNNER_PATTERN):
        sys.exit('A run is active; the LCD stays off during measured runs.')
    runs = x(cfg['runs_dir'])
    paths = [str(runs/r) for r in a.runs] or [str(runs)]
    os.execvp('/usr/bin/python3', ['/usr/bin/python3', str(x(cfg['lcd_app'])), '--results', *paths])


def cmd_install(_, a):
    if CONFIG_PATH.exists():
        print(f'Config kept: {CONFIG_PATH}')
    else:
        save_config({k: v for k, v in DEFAULT_CONFIG.items() if k != 'presets'}); print(f'Config written: {CONFIG_PATH}')
    cfg = load_config()
    for d in (x(cfg['runs_dir']), x(cfg['runs_dir'])/'logs', x(cfg['runs_dir'])/'.done'):
        d.mkdir(parents=True, exist_ok=True)
    rc = HOME/'.bashrc'
    alias = f"alias mantis='/usr/bin/python3 {APP_DIR/'mantis.py'}'"
    text = rc.read_text() if rc.exists() else ''
    if alias not in text:
        rc.write_text(text+('\n' if text and not text.endswith('\n') else '')+alias+'\n')
    missing = [t for t in ('tmux', 'pinctrl', 'vcgencmd') if not shutil.which(t)]
    print('Installed. Open a new terminal (or: source ~/.bashrc), then type: mantis status')
    if missing:
        print('Missing tools:', ', '.join(missing))
    return 0


def main():
    p = argparse.ArgumentParser(prog='mantis', description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='cmd', required=True)
    sub.add_parser('status')
    v = sub.add_parser('verify'); v.add_argument('--frames', type=int, default=200)
    r = sub.add_parser('run'); r.add_argument('preset'); r.add_argument('arm', nargs='?')
    r.add_argument('--seconds', type=int); r.add_argument('--load', type=int, choices=(0, 1, 2, 3))
    c = sub.add_parser('campaign'); c.add_argument('preset'); c.add_argument('--reps', type=int, default=3)
    c.add_argument('--skip', type=int, default=0); c.add_argument('--seconds', type=int)
    c.add_argument('--attest-once', action='store_true', help='empty-room presets: confirm once for the whole campaign')
    c.add_argument('--load', type=int, choices=(0, 1, 2, 3))
    c.add_argument('--no-pause', action='store_true', help='skip the stop before each run (unattended empty-room presets)')
    for command in (r, c):
        cues = command.add_mutually_exclusive_group()
        cues.add_argument('--walk-markers', action='store_true',
                          help='E2/E3: record actual entry and exit with i/o followed by Enter')
        cues.add_argument('--simple-e2', action='store_true',
                          help='180-second E2 or E3: enter at 0:30, stay at one spot, leave at 2:30')
    sub.add_parser('list')
    s = sub.add_parser('show'); s.add_argument('run', nargs='?')
    w = sub.add_parser('power'); w.add_argument('run'); w.add_argument('mwh', type=float)
    l = sub.add_parser('lcd'); l.add_argument('runs', nargs='*')
    i = sub.add_parser('idle'); i.add_argument('seconds', type=int, nargs='?', default=180)
    rp = sub.add_parser('report'); rp.add_argument('preset')
    b = sub.add_parser('bench'); b.add_argument('--repeats', type=int, default=40)
    sub.add_parser('install')
    a = p.parse_args()
    if a.cmd == 'install':
        return cmd_install(None, a)
    cfg = load_config()
    return dict(status=cmd_status, verify=cmd_verify, run=cmd_run, campaign=cmd_campaign, list=cmd_list,
                show=cmd_show, power=cmd_power, lcd=cmd_lcd, idle=cmd_idle, report=cmd_report,
                bench=cmd_bench)[a.cmd](cfg, a)


if __name__ == '__main__':
    sys.exit(main())
