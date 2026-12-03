import json
import math
from pathlib import Path
import signal
import subprocess
import threading
import time

PARAMETERS = dict(hold_pir=15., hold_radar=0., hold_vision=5., conf_alert=.50, confirm_k=2, confirm_n=3)
RULES = ('vision', 'pir', 'radar', 'and', 'or', 'layered')


class Fusion:
    def __init__(self, rule='layered', parameters=None):
        if rule not in RULES:
            raise ValueError('Unknown fusion rule')
        p = self.parameters = dict(PARAMETERS, **(parameters or {}))
        if (set(p) != set(PARAMETERS) or not 0 <= p['conf_alert'] <= 1 or not 1 <= p['confirm_k'] <= p['confirm_n']
                or any(not math.isfinite(p[k]) or p[k] < 0 for k in ('hold_pir', 'hold_radar', 'hold_vision'))):
            raise ValueError('Invalid fusion parameters')
        self.rule, self.state = rule, 'IDLE'
        self.t = self.start = None
        self.pir_level = self.radar_level = False
        self.pir_rise = self.radar_fall = self.vision_at = self.candidate_at = -math.inf
        self.votes, self.events, self.episodes = [], [], 0
        self.state_seconds = dict(IDLE=0., ARMED=0., OCCUPIED=0.)

    def _emit(self, kind, previous, cause):
        self.events.append({'type': kind, 'from': previous, 'to': self.state, 't': self.t, 'cause': cause,
                            'rule': self.rule, 'episode': self.episodes, 'parameters': dict(self.parameters)})

    def cues(self, t=None):
        t = self.t if t is None else t
        if t is None:
            return dict(pir=False, radar=False, vision=False)
        p = self.parameters
        return dict(pir=self.pir_level or t < self.pir_rise+p['hold_pir'],
                    radar=self.radar_level or t < self.radar_fall+p['hold_radar'],
                    vision=t < self.vision_at+p['hold_vision'])

    def _sensor_cue(self):
        c = self.cues()
        return {'pir': c['pir'], 'radar': c['radar'], 'and': c['pir'] and c['radar'],
                'or': c['pir'] or c['radar'], 'layered': c['pir'] or c['radar'], 'vision': False}[self.rule]

    def _state(self, state, cause):
        if state != self.state:
            old, self.state = self.state, state
            self._emit('transition', old, cause)
            if old == 'OCCUPIED':
                self._emit('episode_end', old, cause)
            if state == 'IDLE':
                self.votes.clear()

    def _occupy(self, cause):
        if self.state != 'OCCUPIED':
            self.episodes += 1
            old = self.state
            self._state('OCCUPIED', cause)
            self._emit('alert', old, cause)

    def _reconcile(self, cause):
        sensor = self._sensor_cue()
        if self.rule in ('pir', 'radar', 'and', 'or'):
            self._occupy(cause) if sensor else self._state('IDLE', cause)
        elif self.state == 'OCCUPIED':
            if not (sensor or self.cues()['vision']):
                self._state('IDLE', cause)
        elif self.rule == 'layered':
            self._state('ARMED' if sensor else 'IDLE', cause)
        elif self.state == 'ARMED' and self.t >= self.candidate_at+self.parameters['hold_vision']:
            self._state('IDLE', cause)

    def advance(self, t):

        if not math.isfinite(t):
            raise ValueError('Finite monotonic seconds required')
        if self.t is None:
            self.t = self.start = t
        target, p = max(t, self.t), self.parameters
        while self.t < target:
            deadlines = (self.pir_rise+p['hold_pir'], self.radar_fall+p['hold_radar'],
                         self.vision_at+p['hold_vision'], self.candidate_at+p['hold_vision'])
            nxt = min([d for d in deadlines if self.t < d <= target]+[target])
            self.state_seconds[self.state] += nxt-self.t
            self.t = nxt
            self._reconcile('hold_expired')
        return self.state

    def pir(self, level, t):
        self.advance(t)
        if level and not self.pir_level:
            self.pir_rise = t
        self.pir_level = bool(level)
        self._reconcile('pir')

    def radar(self, level, t):
        self.advance(t)
        if not level and self.radar_level:
            self.radar_fall = t
        self.radar_level = bool(level)
        self._reconcile('radar')

    def frame(self, kind, t):

        if kind not in ('EMPTY', 'CROP'):
            raise ValueError('Fusion needs CROP_SKIP frames (EMPTY or CROP)')
        self.advance(t)
        return kind == 'CROP' and (self.rule != 'layered' or self.state != 'IDLE')

    def yolo(self, person_conf_max, t):
        if not math.isfinite(person_conf_max) or not 0 <= person_conf_max <= 1:
            raise ValueError('Invalid person confidence')
        self.advance(t)
        if self.rule not in ('vision', 'layered') or (self.rule == 'layered' and self.state == 'IDLE'):
            return
        p = self.parameters
        positive = person_conf_max >= p['conf_alert']
        if positive:
            self.candidate_at = t
        self.votes = (self.votes+[(positive, t)])[-p['confirm_n']:]

        if len(self.votes) == p['confirm_n'] and sum(v for v, _ in self.votes) >= p['confirm_k']:
            self.vision_at = max(stamp for vote, stamp in self.votes if vote)
            if self.t < self.vision_at+p['hold_vision']:
                self._occupy('person_confirmed')
        elif self.rule == 'vision' and positive and self.state == 'IDLE':
            self._state('ARMED', 'person_candidate')

    def summary(self):
        return dict(rule=self.rule, parameters=dict(self.parameters), state=self.state,
                    alerts=sum(e['type'] == 'alert' for e in self.events), episodes=self.episodes,
                    state_seconds=dict(self.state_seconds), start=self.start, end=self.t)


def person_confidence(result):
    return max((d['confidence'] for d in result.get('detections') or ()), default=0.)


def sensor_events(rows):

    out = []
    for row in rows:
        method = {'pir': 'pir', 'radar_ot2': 'radar'}.get(row.get('line'))
        if method and row.get('type') in ('initial', 'edge') and not row.get('before_initial_sample') \
                and not row.get('after_window'):
            out.append(dict(method=method, value=row['level'], t=row['t_mono_ns']/1e9, source=['sensor', row['_line']]))
    return out


class Sensors:

    def __init__(self, output, radar_uart):
        self.output = Path(output)
        self.path, self.offset, self.partial, self.lines = self.output/'sensors.jsonl', 0, b'', 0
        self.pending, self.summary = [], None
        self.err = (self.output/'sensor_logger.stderr.txt').open('xb')
        self.process = subprocess.Popen(['/usr/bin/python3', str(Path(__file__).with_name('sensors.py')), 'log',
                                         '--out', str(self.path), '--radar-uart', radar_uart],
                                        stdin=subprocess.DEVNULL, stdout=self.err, stderr=self.err)
        deadline = time.monotonic()+5
        try:
            while not (self.pending and self.pending[0]['type'] == 'ready'):
                self.check()
                if time.monotonic() > deadline:
                    raise TimeoutError('Sensor logger did not start within 5 s')
                time.sleep(.01)
                self.pending += self._tail()
        except Exception:
            self.close(require_success=False)
            raise

    def _tail(self):
        if not self.path.exists():
            return []
        with self.path.open('rb') as stream:
            stream.seek(self.offset)
            data = stream.read()
        self.offset += len(data)
        *lines, self.partial = (self.partial+data).split(b'\n')
        rows = []
        for line in lines:
            self.lines += 1
            rows.append(dict(json.loads(line), _line=self.lines))
        return rows

    def check(self):
        if self.process.poll() is not None:
            raise ValueError(f'Sensor logger stopped ({self.process.returncode}); see sensor_logger.stderr.txt')

    def poll(self):
        self.check()
        rows, self.pending = self.pending+self._tail(), []
        for row in rows:
            if row.get('type') == 'error' or row.get('sequence_gap'):
                raise ValueError('Sensor logger failure: '+json.dumps(row))
        return rows

    def close(self, require_success=True):
        running = self.process.poll() is None
        try:
            if running:
                self.process.send_signal(signal.SIGTERM)
            code = self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            raise ValueError('Sensor logger did not stop')
        finally:
            self.err.close()
        path = self.output/'sensors.summary.json'
        self.summary = json.loads(path.read_text()) if path.exists() else None
        if require_success and (not running or code or not self.summary or self.summary['status'] != 'STOPPED'
                                or self.summary['sequence_gap_count']):
            raise ValueError('Sensor logger did not finish cleanly: '+json.dumps(self.summary))
        return self.summary


class LiveFusion:

    def __init__(self, output, sensors):
        self.lock, self.machine, self.sensors = threading.RLock(), Fusion(), sensors
        self.file = (Path(output)/'fusion_live.jsonl').open('x')
        self.cursor = self.gated = self.inferences = 0
        self.closed = False

    def _write(self, row):
        self.file.write(json.dumps(row)+'\n')
        self.file.flush()

    def _flush(self):
        for row in self.machine.events[self.cursor:]:
            self._write(row)
        self.cursor = len(self.machine.events)

    def _apply(self, event):
        self._write(dict(type='fusion_input', **event, late_by_seconds=max(0., (self.machine.t or event['t'])-event['t'])))
        value = getattr(self.machine, event['method'])(event['value'], event['t'])
        self._flush()
        return value

    def _clock(self, t):
        self._write(dict(type='fusion_clock', t=t))
        self.machine.advance(t)
        self._flush()

    def _sensors(self):
        for event in sorted(sensor_events(self.sensors.poll()), key=lambda e: e['t']):
            self._apply(event)

    def frame(self, record):

        with self.lock:
            self._sensors()
            self._clock(time.monotonic())
            allowed = self._apply(dict(method='frame', value=record['kind'], t=record['receive_timestamp_monotonic'],
                                       source=['frame', record['received_index']]))
            gated = record['kind'] == 'CROP' and not allowed
            self.gated += gated
            return gated

    def result(self, result):
        with self.lock:
            if self.closed:
                raise ValueError('Result after the fusion journal closed')
            events = sensor_events(self.sensors.poll())
            events.append(dict(method='yolo', value=person_confidence(result), t=result['completed_at_monotonic'],
                               source=['result', result['received_index']]))
            for event in sorted(events, key=lambda e: e['t']):
                self._apply(event)
            self.inferences += 1

    def close(self, end):
        with self.lock:
            self._sensors()
            self._clock(end)
            self.file.close()
            self.closed = True
            return dict(self.machine.summary(), gated_frame_count=self.gated, inferences_run=self.inferences)
