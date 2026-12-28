# dom-db

`dom-db` provisions the MongoDB stack used by the DOM project. It includes:

- MongoDB 8.0.40 (pinned to `mongo:8.0.40`)
- `mongo-express` for web-based database access
- persistent external Docker volumes for database storage
- one-time database initialization through [mongo-init.js](./mongo-init.js)

This repository is focused on practical day-to-day operations: starting the stack, stopping it, creating dumps, and restoring data.

## Environment Variables

Create a local `.env` file with the variables expected by [docker-compose.yml](./docker-compose.yml):

```env
MONGO_INITDB_ROOT_USERNAME=
MONGO_INITDB_ROOT_PASSWORD=
ME_CONFIG_BASICAUTH_USERNAME=
ME_CONFIG_BASICAUTH_PASSWORD=
MONGO_EXPRESS_OUTPUT_PORT=
```

Do not copy production secrets into documentation or commit them to the repository.

## Prerequisites

- Docker and Docker Compose installed locally
- External Docker volumes `domDB` and `domDBConfig` created before startup
- A populated `.env` file in the project root

## First-Time Setup

Create the external volumes if they do not already exist:

```bash
docker volume create domDB
docker volume create domDBConfig
```

If you need existing data, restore it from a dump before using the stack normally.

## Start

Run the containers in detached mode:

```bash
docker-compose up -d
```

## Stop

Stop and remove the running containers:

```bash
docker-compose down
```

## Access

- MongoDB is exposed on `127.0.0.1:27017`
- `mongo-express` is published on `<MONGO_EXPRESS_OUTPUT_PORT>` on all interfaces (in production `8180`, reachable from the internet behind HTTP basic auth). Docker-published ports bypass ufw. Planned hardening: bind it to `127.0.0.1` and publish it through nginx with TLS; do not change the binding before that proxy exists, or the UI is only reachable over an SSH tunnel
- Container names:
  - MongoDB: `mongodb`
  - Admin UI: `mongo-express`

## Dump and Restore

Create a database dump:

```bash
docker exec -i mongodb /usr/bin/mongodump \
  --username <USER> \
  --password <PASSWORD> \
  --authenticationDatabase admin \
  --db <DB_NAME> \
  --archive > <ARCHIVE_FILE_PATH>
```

Restore only into an explicitly isolated MongoDB process with traffic, workers and external sends disabled. Never import `local` from an archive. The following examples use a separately approved target container, not the working `mongodb` container.

Restore a database from a dump:

```bash
docker exec -i <ISOLATED_CONTAINER> /usr/bin/mongorestore \
  --username <USER> \
  --password <PASSWORD> \
  --authenticationDatabase admin \
  --nsInclude="<DB_NAME>.*" --nsExclude="local.*" \
  --archive < <ARCHIVE_FILE_PATH>
```

Restore a gzipped archive:

```bash
docker exec -i <ISOLATED_CONTAINER> mongorestore \
  --username <USER> \
  --password '<PASSWORD>' \
  --authenticationDatabase admin \
  --nsInclude="<DB_NAME>.*" --nsExclude="local.*" \
  --archive --gzip < <ARCHIVE_FILE_PATH>.gz
```

## Restore Into a Different Database Name

Use namespace remapping when the source and target database names differ:

```bash
docker exec -i <ISOLATED_CONTAINER> /usr/bin/mongorestore \
  --username <USER> \
  --password <PASSWORD> \
  --authenticationDatabase admin \
  --nsInclude="<OLD_NAME>.*" --nsExclude="local.*" \
  --nsFrom="<OLD_NAME>.*" \
  --nsTo="<NEW_NAME>.*" \
  --archive < <ARCHIVE_FILE_PATH>
```

## Automated Backups (production)

Production backups run on the `dom` host from
[scripts/mongo_backup.sh](./scripts/mongo_backup.sh), deployed with this
repository (root crontab, daily at 03:15, log in `/var/log/mongo-backup/`):

```cron
15 3 * * * <deploy dir>/scripts/mongo_backup.sh >> /var/log/mongo-backup/cron.log 2>&1
```

`<deploy dir>` is the compose working directory:
`docker inspect mongodb --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}'`.
The script holds no credentials: mongodump runs inside the `mongodb` container
with the root credentials the container already has. The host also needs
`python3` version 3.7 or newer (standard library only) for JSON manifests, SHA-256 and exact rotation
cutoffs, alongside the existing Docker and rclone commands.

What it does:

1. `mongodump --archive --gzip` of all databases from the `mongodb` container
   into `/root/backups/mongodb/mongo_<host>_<date>.archive.gz` (kept 7 days).
2. Creates a matching `.archive.gz.json` manifest with `version: 1`, host
   `source`, UTC `startedAt` / `finishedAt`, lowercase `archiveSha256`, and
   `consistent: false`. An ordinary all-database dump under load is not a
   consistent snapshot; `local` is excluded by ordinary mongodump.
3. Uploads both files to `gdrive-crypt:mongodb` and verifies both with
   `rclone cryptcheck`. Only then advances `latest.archive.gz` and rotates.
   A failed dump leaves no published empty archive. Upload/check failures retain
   the local pair and previous latest, return nonzero, and skip all rotation.
   A partial remote upload is unverified: inspect the log and retry the exact
   pair before treating it as usable. Rotation errors also fail the run; a
   partially deleted pair is handled at the next successful rotation.
4. Rotates direct `mongo_*.archive.gz` files and their manifests together,
   using the archive modification time and exact elapsed seconds: older than
   7 × 86400 locally and 30 × 86400 remotely. Orphan manifests use their own
   modification time. Legacy archives without manifests are preserved until
   their normal cutoff; they do not acquire consistency evidence retroactively.
   Remote rotation uses the existing Drive trash behavior for files under
   `gdrive-crypt:mongodb`. Trash may retain them another 30 days. No global
   trash cleanup is performed. The separate
   `gdrive-crypt:applications-deletion-journal` prefix is never touched.

Off-host storage:

- `gdrive` is an rclone Google Drive remote using its own OAuth client (Desktop
  app) in the Google Cloud project `dom-backups`, published, scope `drive.file`
  (rclone sees only files it created). Its `root_folder_id` is the
  `dom-backups` folder, currently inside the Drive folder `DOM`; the folder can
  be moved in Drive without changing rclone.
- `gdrive-crypt` is an rclone `crypt` remote over `gdrive:`. File contents and
  names are encrypted; Google only stores ciphertext.
- The rclone config and both crypt passwords (`password`, `password2`) are kept
  in the team password manager. Without them the backups cannot be decrypted.
  Never commit them or paste them into chats.

Restore from Google Drive only into an approved isolated target (commands are
operator examples, not permission to create a database or modify working data):

```bash
rclone copyto gdrive-crypt:mongodb/<file>.archive.gz /tmp/restore/<file>.archive.gz
rclone copyto gdrive-crypt:mongodb/<file>.archive.gz.json /tmp/restore/<file>.archive.gz.json
gzip -t /tmp/restore/<file>.archive.gz
# Compare sha256sum output with archiveSha256 in the manifest before import.
sha256sum /tmp/restore/<file>.archive.gz
docker exec -i <ISOLATED_CONTAINER> mongorestore -u <USER> -p '<PASSWORD>' \
  --authenticationDatabase admin --archive --gzip \
  --nsInclude='domData.*' --nsExclude='local.*' < /tmp/restore/<file>.archive.gz
```

Operator recovery and release gates:

- Keep restored data isolated from traffic, background writers and external
  sends. Never import `local`, including from a manually created archive;
  independently recover and verify the deletion journal and checkpoint.
- Follow `dom-api/docs/application-deletion-journal.md` for a consistent copy
  and the reconciliation CLI `check / apply / verify`. Stop all writers,
  supervisors and TTL before the consistent snapshot; bind archive hash,
  source, UTC interval and independent checkpoint to the evidence. A cron
  manifest with `consistent:false` must never be relabelled as consistent.
  Missing metadata, coverage gaps or failed verification keep recovery isolated.
- Course recovery requires a separate admission and the evidence in
  `dom-api/docs/course-migration-recovery.md`; deletion-journal verification
  alone does not approve course restoration. Resume TTL, traffic and external
  sends only at their explicit operator gates after reconciliation.
- Check logs and actual UTC ages for the 7/30-day policy after successful runs,
  including paired manifests, failures and old Drive trash. Daily scheduling
  means removal occurs at the next successful run after the cutoff, not at the
  exact expiration instant. Do not claim physical deletion from Drive trash
  or provider storage without target evidence. Keep journal retention (90 days)
  separate from ordinary backup retention.
- Release API → compatible Bot → Web; return of participation and final purge
  each require separate owner admission, with purge last. Roll back Web → Bot
  → API only to compatible versions preserving journal and pending operations;
  otherwise fix forward under isolation. Never restart an old writer that can
  purge without the journal.
- Push to `master` in dom-db triggers automatic deployment. Changes here require
  a separate release authorization; local edits and tests prove no production
  change or target retention outcome. Cron, backup path, secrets and deployment
  destination remain unchanged.

A small synthetic shell regression is available at
`scripts/tests/mongo_backup_test.sh`; it substitutes Docker/rclone/date and uses
only a temporary directory. Run explicitly with `bash scripts/tests/mongo_backup_test.sh`.

If the Google token stops working (`invalid_grant`): `rclone config reconnect
gdrive:`, answer `n` to the browser question, run the printed `rclone authorize`
command on a machine with a browser and paste the token back.

## Notes

- The init script in `/docker-entrypoint-initdb.d` only runs the first time the MongoDB data directory is initialized.
- The `domDB` and `domDBConfig` volumes are marked as external in [docker-compose.yml](./docker-compose.yml), so startup will fail if they do not already exist.
- Never start this stack with a lower MongoDB major version than the one that last wrote to `domDB` (for example, do not run MongoDB 7 against data already upgraded to FCV 8.0).
- Do not run `docker compose down -v` unless you intentionally want to destroy local database volumes and data.
- `.env.prod` is intended for deployment and runtime handling. Treat it as an operational reference, not something to reproduce inside the README.

## Legacy Reference

Older Russian-language operational notes are preserved in [docs/archive/README](./docs/archive/README) for historical reference.
