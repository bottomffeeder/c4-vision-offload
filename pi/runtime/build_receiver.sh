#!/bin/sh
set -eu
cd "$(dirname "$0")"
vendor="$HOME/parallel-probe-utils"
library="$HOME/parallel-probe-utils-build/libpio.a"
commit=e0484c848f9c9d1aecc7bd0738930db97bcf18df
test "$(git -C "$vendor" rev-parse HEAD)" = "$commit" || { echo 'Pinned piolib checkout required' >&2; exit 1; }
test -f "$library" || { echo 'Existing validated libpio.a required' >&2; exit 1; }
test ! -e receiver || { echo 'receiver already built; move it away first (receipts are never overwritten)' >&2; exit 1; }
cc -O2 -std=c11 -Wall -Wextra -Werror -I "$vendor/piolib/include" "-DLIBPIO_COMMIT=\"$commit\"" \
    receiver.c "$library" -pthread -o receiver
python3 - "$commit" <<'PY'
import hashlib, json, platform, sys, time
from pathlib import Path
sha = lambda name: hashlib.sha256(Path(name).read_bytes()).hexdigest()
receipt = dict(revision='mantis-r2-native-v1', piolib_commit=sys.argv[1], source_sha256=sha('receiver.c'),
               binary_sha256=sha('receiver'), built_at_unix=time.time(), machine=platform.machine())
Path('receiver_build.json').write_text(json.dumps(receipt, indent=2)+'\n')
print('Built receiver', receipt['binary_sha256'])
PY
