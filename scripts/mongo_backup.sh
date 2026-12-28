#!/usr/bin/env bash
# Daily production backup: dump all databases, keep 7 days locally, upload an
# encrypted copy to Google Drive (rclone remote gdrive-crypt), verify it and
# keep 30 days there. Run from root's crontab on the database host; see
# README.md -> Automated Backups.
#
# No credentials here: mongodump runs inside the container with the root
# credentials the container already has (MONGO_INITDB_ROOT_*).

set -Eeuo pipefail
umask 077

# === CONFIG ===
CONTAINER_NAME="mongodb"
BACKUP_DIR="/root/backups/mongodb"
LOG_DIR="/var/log/mongo-backup"
RETENTION_DAYS=7
REMOTE="gdrive-crypt:mongodb"
REMOTE_RETENTION_DAYS=30

# === RUNTIME ===
DATE="$(date +%F_%H-%M-%S)"
HOSTNAME_SHORT="$(hostname -s)"
BACKUP_FILE="${BACKUP_DIR}/mongo_${HOSTNAME_SHORT}_${DATE}.archive.gz"
LOG_FILE="${LOG_DIR}/backup_${DATE}.log"
LATEST_LINK="${BACKUP_DIR}/latest.archive.gz"
MANIFEST_FILE="${BACKUP_FILE}.json"
WORK_DIR=""

mkdir -p "${BACKUP_DIR}" "${LOG_DIR}"

log() {
  echo "[$(date '+%F %T')] $*" | tee -a "${LOG_FILE}"
}

cleanup() {
  local exit_code=$?
  if [[ -n "${WORK_DIR}" ]]; then
    rm -rf -- "${WORK_DIR}"
  fi
  if [[ $exit_code -ne 0 ]]; then
    log "ERROR: backup failed with exit code ${exit_code}"
  fi
}
trap cleanup EXIT

log "=== Mongo backup started ==="

for cmd in docker rclone python3; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    log "ERROR: ${cmd} command not found"
    exit 1
  fi
done

if ! docker ps --format '{{.Names}}' | grep -Fxq "${CONTAINER_NAME}"; then
  log "ERROR: container '${CONTAINER_NAME}' is not running"
  exit 1
fi

# All temporary files stay inside the existing backup directory.
WORK_DIR="$(mktemp -d "${BACKUP_DIR}/.backup.XXXXXX")"
TMP_FILE="${WORK_DIR}/dump"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log "Creating dump from container '${CONTAINER_NAME}'..."
if ! docker exec "${CONTAINER_NAME}" sh -c 'mongodump \
  --username "$MONGO_INITDB_ROOT_USERNAME" \
  --password "$MONGO_INITDB_ROOT_PASSWORD" \
  --authenticationDatabase admin \
  --archive \
  --gzip' > "${TMP_FILE}"; then
  log "ERROR: mongodump failed"
  exit 1
fi
FINISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [[ ! -s "${TMP_FILE}" ]]; then
  log "ERROR: backup file is empty"
  exit 1
fi

python3 - "${TMP_FILE}" "${WORK_DIR}/manifest" "${HOSTNAME_SHORT}" "${STARTED_AT}" "${FINISHED_AT}" <<'PYTHON'
import hashlib
import json
import sys

archive, manifest, source, started, finished = sys.argv[1:]
digest = hashlib.sha256()
with open(archive, "rb") as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
with open(manifest, "x") as stream:
    json.dump(dict(version=1, source=source, startedAt=started,
                   finishedAt=finished, archiveSha256=digest.hexdigest(),
                   consistent=False), stream)
    stream.write("\n")
PYTHON
# Matching mtimes also preserve the pair's retention age on the remote.
touch -r "${TMP_FILE}" "${WORK_DIR}/manifest"
mv "${TMP_FILE}" "${BACKUP_FILE}"
mv "${WORK_DIR}/manifest" "${MANIFEST_FILE}"
printf '%s\n' "$(basename "${BACKUP_FILE}")" "$(basename "${MANIFEST_FILE}")" > "${WORK_DIR}/pair"

log "Uploading archive and manifest to ${REMOTE}..."
rclone copy "${BACKUP_DIR}" "${REMOTE}" --files-from "${WORK_DIR}/pair" --log-level ERROR
log "Verifying both uploaded files..."
rclone cryptcheck "${BACKUP_DIR}" "${REMOTE}" --one-way \
  --files-from "${WORK_DIR}/pair" --log-level ERROR
# A failed upload/check keeps the local pair and previous latest; no rotation.
ln -sfn "${BACKUP_FILE}" "${LATEST_LINK}"

# Take one exact cutoff for both stores. List only the backup prefix, never
# the separate applications-deletion-journal prefix. No Drive-wide cleanup.
ROTATION_NOW="$(date -u +%s)"
rclone lsjson "${REMOTE}" --files-only --max-depth 1 --log-level ERROR > "${WORK_DIR}/remote.json"
python3 - "${BACKUP_DIR}" "${WORK_DIR}" "${ROTATION_NOW}" "${RETENTION_DAYS}" "${REMOTE_RETENTION_DAYS}" <<'PYTHON'
import datetime
import json
import os
import re
import sys

root, work, now, local_days, remote_days = sys.argv[1:]

def expired(entries, days):
    cutoff = int(now) - int(days) * 86400
    pairs = {}
    for name, modified in entries:
        # Direct children only; exclude symlinks, temporary files and latest.
        if "/" in name or "\n" in name or "\r" in name or not name.startswith("mongo_"):
            continue
        base = name[:-5] if name.endswith(".archive.gz.json") else name
        if not base.endswith(".archive.gz"):
            continue
        pairs.setdefault(base, {})[name] = modified
    for base, members in sorted(pairs.items()):
        # Archive time governs the whole pair; legacy archives remain eligible.
        if members.get(base, members.get(base + ".json")) < cutoff:
            yield from sorted(members)

with open(os.path.join(work, "remote.json")) as stream:
    remote = json.load(stream)
def remote_timestamp(value):
    # Python 3.7-3.10 require 3 or 6 fractional digits; rclone emits up to 9.
    value = re.sub(r"\.(\d+)", lambda match: "." + (match[1] + "000000")[:6], value)
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()

entries = [(item["Path"], remote_timestamp(item["ModTime"]))
    for item in remote if not item["IsDir"]]
with open(os.path.join(work, "remote-expired"), "w") as stream:
    for name in expired(entries, remote_days):
        stream.write(name + "\n")
with os.scandir(root) as items:
    entries = [(item.name, item.stat(follow_symlinks=False).st_mtime)
               for item in items if item.is_file(follow_symlinks=False)]
with open(os.path.join(work, "local-expired"), "w") as stream:
    for name in expired(entries, local_days):
        stream.write(name + "\n")
PYTHON
log "Removing remote backup pairs older than ${REMOTE_RETENTION_DAYS} days..."
if [[ -s "${WORK_DIR}/remote-expired" ]]; then
  rclone delete "${REMOTE}" --files-from "${WORK_DIR}/remote-expired" --log-level ERROR
fi
log "Removing local backup pairs older than ${RETENTION_DAYS} days..."
while IFS= read -r name; do
  rm -- "${BACKUP_DIR}/${name}"
done < "${WORK_DIR}/local-expired"

log "=== Mongo backup finished successfully ==="
