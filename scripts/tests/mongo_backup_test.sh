#!/usr/bin/env bash
# Synthetic only. No production commands or locations are used.
set -euo pipefail
SOURCE="$(cd "$(dirname "$0")/.." && pwd)/mongo_backup.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/bin" "$TEST_DIR/backups" "$TEST_DIR/logs"
python3 - "$SOURCE" "$TEST_DIR" <<'PYTHON'
import os
from pathlib import Path
import sys

source, root = sys.argv[1:]
root = Path(root)
script = Path(source).read_text().replace('/root/backups/mongodb', str(root / 'backups'))
script = script.replace('/var/log/mongo-backup', str(root / 'logs'))
(root / 'backup.sh').write_text(script)
(root / 'bin/docker').write_text("""#!/usr/bin/env python3
import os
import sys
if sys.argv[1] == 'ps':
    print('mongodb')
else:
    sys.stdout.write('synthetic')
    sys.stdout.flush()
    os.utime(sys.stdout.fileno(), (2000000000, 2000000000))
""")
(root / 'bin/hostname').write_text('#!/bin/sh\necho testhost\n')
(root / 'bin/date').write_text("""#!/bin/sh
case "$*" in
  '-u +%s') echo 2000000000 ;;
  '-u +%Y-%m-%dT%H:%M:%SZ') echo 2033-05-18T03:33:20Z ;;
  *) echo 2033-05-18_03-33-20 ;;
esac
""")
(root / 'bin/rclone').write_text(r"""#!/usr/bin/env python3
import datetime
import json
from pathlib import Path
import sys
root = Path(__file__).resolve().parent.parent
args = sys.argv[1:]
assert args[1:2] == ['gdrive-crypt:mongodb'] or args[0] in ('copy', 'cryptcheck')
with (root / 'calls').open('a') as stream:
    stream.write(json.dumps(args) + '\n')
mode = (root / 'mode').read_text()
if args[0] in ('copy', 'cryptcheck'):
    names = Path(args[args.index('--files-from') + 1]).read_text().splitlines()
    assert len(names) == 2 and names[1] == names[0] + '.json'
    assert args[2] == 'gdrive-crypt:mongodb'
    if mode == args[0]:
        sys.exit(19)
if args[0] == 'lsjson':
    rows = []
    for name, age, fraction in [('mongo_old.archive.gz', 30 * 86400 + 1, '.123456789'),
                      ('mongo_old.archive.gz.json', 0, '.12'),
                      ('mongo_boundary.archive.gz', 30 * 86400, '.000000000'),
                      ('unrelated', 99 * 86400, '')]:
        stamp = datetime.datetime.fromtimestamp(2000000000 - age, datetime.timezone.utc)
        rows.append(dict(Path=name, ModTime=stamp.strftime('%Y-%m-%dT%H:%M:%S') + fraction + 'Z', IsDir=False))
    print(json.dumps(rows))
if args[0] == 'delete':
    assert '--drive-use-trash=false' not in args
    names = Path(args[args.index('--files-from') + 1]).read_text().splitlines()
    assert names == ['mongo_old.archive.gz', 'mongo_old.archive.gz.json']
    (root / 'deleted').write_text('pair')
""")
for path in (root / 'bin').iterdir():
    path.chmod(0o755)
for name, age in [('mongo_old.archive.gz', 7 * 86400 + 1),
                  ('mongo_old.archive.gz.json', 0),
                  ('mongo_boundary.archive.gz', 7 * 86400),
                  ('mongo_legacy.archive.gz', 7 * 86400 + 1),
                  ('unrelated', 99 * 86400)]:
    path = root / 'backups' / name
    path.write_text('fixture')
    os.utime(path, (2000000000 - age, 2000000000 - age))
(root / 'backups/latest.archive.gz').symlink_to('mongo_boundary.archive.gz')
PYTHON
export PATH="$TEST_DIR/bin:$PATH"
for failure in copy cryptcheck; do
  printf '%s' "$failure" > "$TEST_DIR/mode"
  if bash "$TEST_DIR/backup.sh" > "$TEST_DIR/output" 2>&1; then
    echo "Expected $failure failure" >&2
    exit 1
  fi
  [[ -f "$TEST_DIR/backups/mongo_old.archive.gz" ]]
  [[ -f "$TEST_DIR/backups/mongo_old.archive.gz.json" ]]
  [[ ! -f "$TEST_DIR/deleted" ]]
  [[ "$(readlink "$TEST_DIR/backups/latest.archive.gz")" == mongo_boundary.archive.gz ]]
done
printf success > "$TEST_DIR/mode"
bash "$TEST_DIR/backup.sh" > "$TEST_DIR/output" 2>&1
[[ -f "$TEST_DIR/deleted" ]]
[[ ! -f "$TEST_DIR/backups/mongo_old.archive.gz" ]]
[[ ! -f "$TEST_DIR/backups/mongo_old.archive.gz.json" ]]
[[ ! -f "$TEST_DIR/backups/mongo_legacy.archive.gz" ]]
[[ -f "$TEST_DIR/backups/mongo_boundary.archive.gz" ]]
[[ -f "$TEST_DIR/backups/unrelated" ]]
python3 - "$TEST_DIR" <<'PYTHON'
import hashlib
import json
from pathlib import Path
import sys
root = Path(sys.argv[1])
archive = (root / 'backups/latest.archive.gz').resolve()
assert archive.name == 'mongo_testhost_2033-05-18_03-33-20.archive.gz'
assert archive.is_file() and Path(str(archive) + '.json').is_file()
assert archive.stat().st_mtime == 2000000000
assert Path(str(archive) + '.json').stat().st_mtime == 2000000000
manifest = json.loads(Path(str(archive) + '.json').read_text())
assert manifest == dict(version=1, source='testhost',
                       startedAt='2033-05-18T03:33:20Z',
                       finishedAt='2033-05-18T03:33:20Z',
                       archiveSha256=hashlib.sha256(archive.read_bytes()).hexdigest(),
                       consistent=False)
assert not list((root / 'backups').glob('.backup.*'))
PYTHON
printf 'mongo_backup synthetic checks passed\n'
