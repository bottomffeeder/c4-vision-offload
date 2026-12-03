#!/usr/bin/env python3
_CLI_DESCRIPTION = """PIR and radar logger (its own process, system Python with libgpiod v2), and operator markers.

  /usr/bin/python3 sensors.py log --out RUN/sensors.jsonl [--radar-uart on]
  python3 sensors.py mark --run RUN          type in / out / still / move / disturb, one per line

The logger records every kernel edge on GPIO5 (PIR) and GPIO15 (radar OT2) with its
CLOCK_MONOTONIC timestamp, so the runner and the offline evaluator see the same events.
Opening any other GPIO is refused. A kernel sequence gap ends the run (FAIL).
"""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import select
import signal
import sys
import time

REVISION = 'mantis-r2-sensors-v1'
LINES = {5: 'pir', 15: 'radar_ot2'}
FORBIDDEN = frozenset({2, 3, 4, 6, *range(7, 12), 14, *range(16, 26), 27})
MARKERS = ('in', 'out', 'still', 'move', 'disturb', '')


def emit(stream, row):
    stream.write(json.dumps(row, separators=(',', ':'))+'\n')
    stream.flush()


class Level:

    def __init__(self, level, t):
        self.level, self.start, self.last, self.last_event = level, t, t, t
        self.high = self.low = self.transitions = self.repeated = 0
        self.longest = {0: 0, 1: 0}

    def edge(self, level, t):
        if t < self.last_event:
            raise ValueError('Out-of-order edge timestamp')
        self.last_event = t
        if level == self.level:
            self.repeated += 1
            return
        span = t-self.last
        self.longest[self.level] = max(self.longest[self.level], span)
        if self.level:
            self.high += span
        else:
            self.low += span
        self.level, self.last, self.transitions = level, t, self.transitions+1

    def summary(self, end):
        span = max(0, end-self.last)
        longest = dict(self.longest)
        longest[self.level] = max(longest[self.level], span)
        return dict(observed_seconds=(end-self.start)/1e9, seconds_high=(self.high+span*self.level)/1e9,
                    seconds_low=(self.low+span*(1-self.level))/1e9, transition_count=self.transitions,
                    final_level=self.level, repeated_level_edges=self.repeated,
                    longest_high_seconds=longest[1]/1e9, longest_low_seconds=longest[0]/1e9)


def open_uart():
    import termios
    path = Path('/dev/ttyAMA4')
    if not path.exists():
        raise RuntimeError('/dev/ttyAMA4 missing (uart4-pi5 overlay)')
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOCTTY)
    attrs = termios.tcgetattr(fd)
    attrs[0] = attrs[1] = attrs[3] = 0
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[4] = attrs[5] = termios.B115200
    attrs[6][termios.VMIN] = attrs[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    return fd


def log(out, radar_uart):
    import gpiod
    from gpiod.line import Bias, Clock, Direction, Edge, Value
    if set(LINES) & FORBIDDEN:
        raise RuntimeError('GPIO request guard')
    out = Path(out).expanduser().resolve()
    summary_path = out.with_suffix('.summary.json')
    if out.exists() or summary_path.exists():
        raise ValueError('Logger output already exists')
    stop, status, error = [], 'FAIL', None
    for name in ('SIGTERM', 'SIGINT', 'SIGHUP'):
        signal.signal(getattr(signal, name), lambda signum, frame: stop.append(signum))
    request = uart = chip = None
    start = end = None
    gaps = edges = before = sequence = 0
    levels = {}
    with out.open('x') as journal:
        try:
            for path in sorted({os.path.realpath(p) for p in Path('/dev').glob('gpiochip*')}):
                c = gpiod.Chip(path)
                if chip is None and c.get_info().label == 'pinctrl-rp1':
                    chip = c
                else:
                    c.close()
            if chip is None:
                raise RuntimeError('No GPIO chip labelled pinctrl-rp1')
            settings = gpiod.LineSettings(direction=Direction.INPUT, edge_detection=Edge.BOTH, bias=Bias.DISABLED,
                                          event_clock=Clock.MONOTONIC)
            uart = open_uart() if radar_uart else None
            request = chip.request_lines(config={pin: settings for pin in LINES}, consumer='mantis-sensors',
                                         event_buffer_size=128)
            values = request.get_values(list(LINES))
            start = time.monotonic_ns()
            emit(journal, dict(type='ready', revision=REVISION, t_mono_ns=start, radar_uart=radar_uart,
                               start_time_utc=datetime.now(timezone.utc).isoformat(),
                               gpiod_version=getattr(gpiod, '__version__', 'unreported')))
            for pin, value in zip(LINES, values):
                level = int(value == Value.ACTIVE)
                levels[pin] = Level(level, start)
                emit(journal, dict(type='initial', line=LINES[pin], gpio=pin, level=level, t_mono_ns=start))

            def drain():
                nonlocal sequence, gaps, edges, before
                for event in request.read_edge_events(max_events=64):
                    pin, t = event.line_offset, event.timestamp_ns
                    level = int(event.event_type == gpiod.EdgeEvent.Type.RISING_EDGE)
                    gap = event.global_seqno != sequence+1
                    sequence, edges, gaps = event.global_seqno, edges+1, gaps+gap
                    emit(journal, dict(type='edge', line=LINES[pin], gpio=pin, level=level, t_mono_ns=t,
                                       global_seqno=sequence, sequence_gap=gap, before_initial_sample=t < start,
                                       after_window=end is not None and t > end))
                    if gap:
                        raise ValueError('Kernel edge sequence gap')
                    if t < start:
                        before += 1
                    elif end is None or t <= end:
                        levels[pin].edge(level, t)

            while not stop:
                ready = select.select([request.fd]+([uart] if uart is not None else []), [], [], .1)[0]
                if request.fd in ready:
                    drain()
                if uart is not None and uart in ready and (data := os.read(uart, 4096)):
                    emit(journal, dict(type='radar_uart', t_mono_ns=time.monotonic_ns(), hex=data.hex()))
            end = time.monotonic_ns()
            for _ in range(16):
                if not request.wait_edge_events(timeout=0):
                    break
                drain()
            status = 'STOPPED'
        except Exception as exc:
            error = f'{type(exc).__name__}: {exc}'
            emit(journal, dict(type='error', error=error, t_mono_ns=time.monotonic_ns()))
        finally:
            end = end or time.monotonic_ns()
            if request is not None:
                request.release()
            if chip is not None:
                chip.close()
            if uart is not None:
                os.close(uart)
    summary = dict(revision=REVISION, status=status, error=error, start_mono_ns=start, end_mono_ns=end,
                   sequence_gap_count=gaps, raw_edge_count=edges, pre_initial_sample_edges=before, marker_count=0,
                   lines={LINES[pin]: dict(level.summary(end), gpio=pin) for pin, level in levels.items()})
    with summary_path.open('x') as stream:
        json.dump(summary, stream, indent=2)
    return 0 if status == 'STOPPED' and not gaps else 1


def mark(run):
    path = Path(run).expanduser().resolve()/'markers.jsonl'
    if not path.parent.is_dir():
        sys.exit('Run folder does not exist yet')
    index = sum(1 for _ in path.open()) if path.exists() else 0
    print('Type in / out / still / move / disturb (or Enter) and press Enter. Ctrl+C ends.', flush=True)
    with path.open('a') as stream:
        try:
            while True:
                label = input().strip()
                if label not in MARKERS:
                    print('Not recorded: use in, out, still, move, disturb or blank.', flush=True)
                    continue
                index += 1
                row = dict(type='marker', index=index, label=label, t_mono_ns=time.monotonic_ns())
                emit(stream, row)
                print(json.dumps(row), flush=True)
        except (KeyboardInterrupt, EOFError):
            return 0


def main():
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    lg = sub.add_parser('log')
    lg.add_argument('--out', required=True)
    lg.add_argument('--radar-uart', choices=('off', 'on'), default='off')
    mk = sub.add_parser('mark')
    mk.add_argument('--run', required=True)
    a = p.parse_args()
    return log(a.out, a.radar_uart == 'on') if a.command == 'log' else mark(a.run)


if __name__ == '__main__':
    raise SystemExit(main())
