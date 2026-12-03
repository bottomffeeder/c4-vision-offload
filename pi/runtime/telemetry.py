import json
import os
from pathlib import Path
import resource
import subprocess
import threading
import time

THERMAL = Path('/sys/class/thermal/thermal_zone0/temp')
PAGE = os.sysconf('SC_PAGE_SIZE')


def process_ticks(pid):
    text = Path(f'/proc/{pid}/stat').read_text()
    f = text[text.rfind(')')+2:].split()
    rss = int(Path(f'/proc/{pid}/statm').read_text().split()[1])*PAGE
    return dict(pid=pid, user_ticks=int(f[11]), system_ticks=int(f[12]), start_ticks=int(f[19]), rss_bytes=rss)


def system_ticks():
    v = [int(x) for x in Path('/proc/stat').read_text().split('\n', 1)[0].split()[1:9]]
    return dict(total_ticks=sum(v), idle_ticks=v[3]+v[4])


class Telemetry:
    def __init__(self, path, processes):
        self.processes, self.samples, self.helpers = processes, [], 0.
        self.lock, self.stop = threading.Lock(), threading.Event()
        self.hz, self.cores = os.sysconf('SC_CLK_TCK'), os.cpu_count() or 1
        self.file = Path(path).open('x')
        self.thread = threading.Thread(target=self._loop, daemon=True)

    def sample(self, label='periodic'):
        with self.lock:
            errors = []
            row = dict(event='telemetry', label=label, monotonic=time.monotonic(), unix=time.time(),
                       process_cpu={}, system_cpu=None, temperature_c=None, throttled=None, errors=errors)
            try:
                row['system_cpu'] = system_ticks()
            except (OSError, ValueError) as exc:
                errors.append(f'system: {exc}')
            for name, pid in self.processes().items():
                try:
                    row['process_cpu'][name] = process_ticks(pid)
                except (OSError, ValueError) as exc:
                    errors.append(f'{name}: {exc}')
            try:
                row['temperature_c'] = int(THERMAL.read_text())/1000
            except (OSError, ValueError) as exc:
                errors.append(f'temperature: {exc}')
            before = resource.getrusage(resource.RUSAGE_CHILDREN)
            try:
                out = subprocess.run(['vcgencmd', 'get_throttled'], capture_output=True, text=True,
                                     timeout=2, check=True).stdout.strip()
                if not out.startswith('throttled='):
                    raise ValueError(out)
                row['throttled'] = int(out.split('=')[1], 16)
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                errors.append(f'get_throttled: {exc}')
            after = resource.getrusage(resource.RUSAGE_CHILDREN)

            self.helpers += max(0., after.ru_utime+after.ru_stime-before.ru_utime-before.ru_stime)
            row['telemetry_helpers_cpu_seconds'] = self.helpers
            self.samples.append(row)
            self.file.write(json.dumps(row)+'\n')
            self.file.flush()
            return row

    def start(self):
        self.sample('run_start')
        self.thread.start()

    def _loop(self):
        due = time.monotonic()+1
        while not self.stop.wait(max(0., due-time.monotonic())):
            self.sample()
            due += 1
            if due < time.monotonic():
                due = time.monotonic()+1

    def finish(self):
        self.stop.set()
        self.thread.join(4)
        self.sample('run_end')
        self.file.close()

    def summary(self, first, last):
        elapsed = last['monotonic']-first['monotonic']
        a, b = first['system_cpu'], last['system_cpu']
        busy = (100*(1-(b['idle_ticks']-a['idle_ticks'])/(b['total_ticks']-a['total_ticks']))
                if a and b and b['total_ticks'] > a['total_ticks'] else None)
        per = {}
        for name, s in first['process_cpu'].items():
            e = last['process_cpu'].get(name)
            if not e or (s['pid'], s['start_ticks']) != (e['pid'], e['start_ticks']):
                per[name] = dict(available=False, percent_one_core=None)
                continue
            seconds = (e['user_ticks']-s['user_ticks']+e['system_ticks']-s['system_ticks'])/self.hz
            peak = max(x['process_cpu'][name]['rss_bytes'] for x in self.samples
                       if first['monotonic'] <= x['monotonic'] <= last['monotonic'] and name in x['process_cpu'])
            per[name] = dict(available=True, cpu_seconds=seconds, percent_one_core=100*seconds/elapsed,
                             percent_machine=100*seconds/elapsed/self.cores, peak_rss_bytes=peak)
        helpers = last['telemetry_helpers_cpu_seconds']-first['telemetry_helpers_cpu_seconds']
        complete = bool(per) and all(p['available'] for p in per.values())
        total = sum(p['percent_one_core'] for p in per.values())+100*helpers/elapsed if complete else None
        window = [s for s in self.samples if first['monotonic'] <= s['monotonic'] <= last['monotonic']]
        flags = [s['throttled'] for s in self.samples if s['throttled'] is not None]
        start = self.samples[0]['throttled'] if self.samples else None
        current = any(f & 0xF for f in flags)
        new_history = start is not None and any((f & 0xF0000) & ~(start & 0xF0000) for f in flags)
        return dict(window_seconds=elapsed, cores=self.cores, system_busy_percent=busy, per_process=per,
                    telemetry_helpers_cpu_seconds=helpers, aggregate_pipeline_percent_one_core=total,
                    aggregate_pipeline_percent_machine=total/self.cores if total is not None else None,
                    run_start_throttled=start, throttle_flags=sorted(set(flags)),
                    throttle_invalid=current or new_history,
                    sum_of_process_peak_rss_bytes=sum(p['peak_rss_bytes'] for p in per.values()) if complete else None,
                    telemetry_incomplete=any(s['errors'] for s in window) or busy is None or not complete or not flags,
                    temperature_c=[s['temperature_c'] for s in window])
