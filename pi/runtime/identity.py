_CLI_DESCRIPTION = """Runtime identity: which code, bitstream and model a run used, and the VERIFY gate.

  python3 identity.py prepare                      write identity.json from the files in this folder
  python3 identity.py check --receipt R.json       print the identity check (needs the built receiver)
  python3 identity.py receipt --sof C3.sof --log flash.log --exit-code 0 --output R.json

identity.json pins the C3 SOF, the NCNN manifest and the SHA-256 of every source
file. A programming receipt binds that identity to a successful Quartus run with
the same SOF. A run only starts if all of this matches and a VERIFY passed with it.
"""
import argparse
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
IDENTITY = HERE/'identity.json'
REVISION = 'mantis-r2-identity-c4-v1'
SOF_SHA256 = '74d0b896f17d8313ae610b883d56f29f458a2ef28cee526bd2d43904670f6c34'
PIOLIB_COMMIT = 'e0484c848f9c9d1aecc7bd0738930db97bcf18df'
MANIFEST_SHA256 = '6b60caa6f1005c6041884169a8b54a08fcef4c7518f30df3dbb6479b8023b5e5'
METHOD = 'local SOF hash plus a successful operator-run Quartus programming log; no firmware readback'
VERIFY_FRAMES = 200


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def sources():
    return {p.name: sha(p) for p in sorted(HERE.iterdir()) if p.suffix in ('.py', '.c', '.sh')}


def prepare():
    record = dict(revision=REVISION, SOF_sha256=SOF_SHA256, piolib_commit=PIOLIB_COMMIT,
                  ncnn_manifest_sha256=MANIFEST_SHA256, source_sha256=sources())
    with IDENTITY.open('x') as stream:
        json.dump(record, stream, indent=2)
        stream.write('\n')
    return record


def check(receipt=None, native=True):

    record = json.loads(IDENTITY.read_text())
    if (record.get('revision'), record.get('SOF_sha256'), record.get('piolib_commit'),
            record.get('ncnn_manifest_sha256')) != (REVISION, SOF_SHA256, PIOLIB_COMMIT, MANIFEST_SHA256):
        raise ValueError('identity.json is not the R2 identity for C3')
    if record['source_sha256'] != sources():
        changed = sorted(set(record['source_sha256']) ^ set(sources()) |
                         {n for n, h in sources().items() if record['source_sha256'].get(n) != h})
        raise ValueError('Runtime source differs from identity.json: '+', '.join(changed))
    result = dict(record, identity_record_sha256=sha(IDENTITY))
    if native:
        build = json.loads((HERE/'receiver_build.json').read_text())
        if (build['piolib_commit'] != PIOLIB_COMMIT or build['source_sha256'] != sha(HERE/'receiver.c')
                or build['binary_sha256'] != sha(HERE/'receiver')):
            raise ValueError('Receiver binary or its build receipt differs: run build_receiver.sh')
        result['native_build'] = build
        if receipt is None:
            raise ValueError('Live runs need --receipt (the programming receipt)')
        path = Path(receipt).expanduser().resolve()
        r = json.loads(path.read_text())
        if (r.get('revision') != 'mantis-r2-programming-v1' or r.get('quartus_exit_code') != 0
                or r.get('SOF_sha256') != SOF_SHA256 or r.get('identity_record_sha256') != result['identity_record_sha256']
                or r.get('verification_method') != METHOD):
            raise ValueError('Programming receipt does not bind this runtime and the C3 SOF')
        result.update(programming_receipt=r, programming_receipt_sha256=sha(path))
    return result


def gate(report_path, identity):

    path = Path(report_path).expanduser().resolve()
    report = json.loads(path.read_text())
    seen = report.get('identity', {})
    if (report.get('mode') != 'VERIFY' or report.get('result_status') != 'PASS'
            or report.get('verified_frames', 0) < VERIFY_FRAMES or report.get('crop_frames', 0) < 1
            or seen.get('identity_record_sha256') != identity['identity_record_sha256']
            or seen.get('programming_receipt_sha256') != identity.get('programming_receipt_sha256')):
        raise ValueError('Needs a VERIFY PASS (>=200 frames, >=1 CROP) made with this runtime and receipt')
    return dict(path=str(path), sha256=sha(path), verified_frames=report['verified_frames'],
                crop_frames=report['crop_frames'], SOF_sha256=SOF_SHA256)


def receipt(sof, log, exit_code, output):
    record = json.loads(IDENTITY.read_text())
    if exit_code != 0 or sha(sof) != SOF_SHA256 or not Path(log).stat().st_size:
        raise ValueError('Needs Quartus exit code 0, the exact C3 SOF and a non-empty programmer log')
    r = dict(revision='mantis-r2-programming-v1', SOF_sha256=SOF_SHA256, identity_record_sha256=sha(IDENTITY),
             runtime_revision=record['revision'], quartus_exit_code=0, programmer_log_sha256=sha(log),
             programmer_log_file=Path(log).name, verification_method=METHOD)
    with Path(output).open('x') as stream:
        json.dump(r, stream, indent=2)
        stream.write('\n')
    return r


def main():
    p = argparse.ArgumentParser(description=_CLI_DESCRIPTION, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='command', required=True)
    sub.add_parser('prepare')
    c = sub.add_parser('check')
    c.add_argument('--receipt', type=Path)
    c.add_argument('--no-native', action='store_true', help='skip the receiver binary (laptop)')
    r = sub.add_parser('receipt')
    r.add_argument('--sof', type=Path, required=True)
    r.add_argument('--log', type=Path, required=True)
    r.add_argument('--exit-code', type=int, required=True)
    r.add_argument('--output', type=Path, required=True)
    a = p.parse_args()
    if a.command == 'prepare':
        print(json.dumps(prepare(), indent=2))
    elif a.command == 'check':
        result = check(a.receipt, native=not a.no_native)
        print(json.dumps(dict(status='IDENTITY_PASS', identity_record_sha256=result['identity_record_sha256'],
                              sources=len(result['source_sha256'])), indent=2))
    else:
        print(json.dumps(receipt(a.sof, a.log, a.exit_code, a.output), indent=2))


if __name__ == '__main__':
    main()
