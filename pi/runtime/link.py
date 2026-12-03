import json
import os
from pathlib import Path
import re
import select
import subprocess
import sys
import threading
import time

from packet import MODES, total_bytes

HERE = Path(__file__).resolve().parent


class ModeControl:

    def __init__(self, mode):
        import fcntl
        self.fcntl, self.file = fcntl, open('/tmp/crop005-mode.lock', 'a')
        try:
            fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            self.file.close()
            raise ValueError('Another receiver owns the link; run one session at a time')
        try:
            credit = subprocess.check_output(['pinctrl', 'get', '16'], text=True, timeout=5)
            if not re.search(r'\|\s*lo\b', credit):
                raise ValueError('CREDIT (GPIO16) is not low: another receiver is still running')
            for pin, bit in ((2, 0), (3, 1)):
                level = 'dh' if MODES[mode] >> bit & 1 else 'dl'
                subprocess.run(['pinctrl', 'set', str(pin), 'op', level], check=True, capture_output=True, timeout=5)
            self.readback = subprocess.check_output(['pinctrl', 'get', '2-3'], text=True, timeout=5)
            for pin, bit in ((2, 0), (3, 1)):
                level = 'hi' if MODES[mode] >> bit & 1 else 'lo'
                if not re.search(rf'^\s*{pin}:\s+op\b.*\|\s*{level}\b', self.readback, re.M):
                    raise ValueError('MODE readback differs: '+self.readback)
        except Exception:
            self.close()
            raise

    def close(self):

        if not self.file.closed:
            self.fcntl.flock(self.file, self.fcntl.LOCK_UN)
            self.file.close()


class Receiver:

    def __init__(self, output, mode, packets):
        self.output, self.mode, self.closed = Path(output), mode, False
        self.last_packet, self.partial = None, b''
        self.mode_control = ModeControl(mode)
        (self.output/'mode.json').write_text(json.dumps(dict(mode=mode, mode_bits=MODES[mode],
                                                             readback=self.mode_control.readback), indent=2)+'\n')
        self.log = (self.output/'native.stderr.txt').open('x')
        try:
            self.process = subprocess.Popen(
                [str(HERE/'receiver'), '--mode', mode, '--trials', str(packets), '--timeout', '120',
                 '--output', str(self.output/'receiver.json'), '--failed', str(self.output/'failed.packet')],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        except Exception:
            self.log.close()
            self.mode_control.close()
            raise
        self.tee = threading.Thread(target=self._tee, daemon=True)
        self.tee.start()

    def _tee(self):
        for line in iter(self.process.stderr.readline, b''):
            text = line.decode('utf-8', 'replace')
            self.log.write(text)
            self.log.flush()
            sys.stderr.write(text)
            sys.stderr.flush()

    def _read(self, amount, deadline, data=b''):
        data, fd = bytearray(data), self.process.stdout.fileno()
        while len(data) < amount:
            left = deadline-time.monotonic()
            if left <= 0:
                self.partial = bytes(data)
                raise TimeoutError('Packet deadline')
            if select.select([fd], [], [], min(.25, left))[0]:
                chunk = os.read(fd, amount-len(data))
                if not chunk:
                    self.partial = bytes(data)
                    raise ValueError(f'Receiver stopped at {len(data)}/{amount} bytes (see native.stderr.txt)')
                data += chunk
        return bytes(data)

    def packet(self, deadline):
        header = self._read(32, deadline)
        self.last_packet = self._read(total_bytes(header), deadline, header)
        return self.last_packet

    def close(self, stop=True):

        if self.closed:
            return self.process.returncode
        if stop and self.process.poll() is None:
            self.process.terminate()
        try:
            code = self.process.wait(timeout=8 if stop else 125)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(3)
            raise ValueError('Receiver did not stop in time')
        finally:
            self.tee.join(2)
            self.process.stdout.close()
            self.process.stderr.close()
            self.log.close()
            self.mode_control.close()
            self.closed = True
        return code


def associate(report, records, complete):

    trials = report['trials']
    if report['reported_pio_clock_hz'] != 200_000_000 or len(trials) < len(records):
        raise ValueError('Receiver report is missing packets or used another PIO clock')
    for trial, m in zip(trials, records):
        if (not trial['forwarded'] or trial['frame_id'] != m['frame_id'] or trial['kind'] != m['kind']
                or trial['packet_bytes'] != m['packet_bytes'] or trial['payload_crc32'] != m['raw_crc32']):
            raise ValueError(f'Receiver and Python disagree about packet {trial["trial"]}')
    if complete and not (report['passed'] and report['forwarded'] == len(records)):
        raise ValueError('Receiver did not deliver the full packet count')
    return dict(associated_packets=len(records), receiver_passed=report['passed'],
                receiver_forwarded=report['forwarded'], receiver_acquired=report['acquired'])
