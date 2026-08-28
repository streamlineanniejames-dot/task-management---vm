#!/usr/bin/env bash
#
# Phoenixx OS — snapshot the database and the generated files.
#
# Installed as /usr/local/bin/phoenixx-backup and run nightly by
# phoenixx-backup.timer. Also safe to run by hand at any time:
#
#   sudo phoenixx-backup
#   sudo phoenixx-backup --label before-migration
#
# The app does NOT have to be stopped. sqlite3's `.backup` uses SQLite's online
# backup API, which takes a consistent snapshot of a database that is being
# written to — a plain `cp` does not, and can copy a torn page or miss the WAL.

set -euo pipefail

ENV_FILE=/etc/phoenixx/phoenixx.env
DATA_DIR=/var/lib/phoenixx
BACKUP_DIR="$DATA_DIR/backups"

# Days to keep. The database snapshots are small and compress hard; the storage
# tarball is whatever your PDFs and attachments weigh, so it is kept for less.
KEEP_DB_DAYS="${KEEP_DB_DAYS:-14}"
KEEP_STORAGE_DAYS="${KEEP_STORAGE_DAYS:-7}"
BACKUP_STORAGE="${BACKUP_STORAGE:-1}"

LABEL=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --label) LABEL="${2:-}"; shift 2 ;;
    -h|--help)
      cat <<'USAGE'
Usage: sudo phoenixx-backup [--label <name>]

  --label <name>   Tag the filenames, e.g. --label predeploy. Labelled
                   backups are still subject to the retention window.

Environment overrides:
  KEEP_DB_DAYS=14        retention for database snapshots
  KEEP_STORAGE_DAYS=7    retention for the storage tarball
  BACKUP_STORAGE=0       skip the storage tarball entirely
USAGE
      exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ $EUID -eq 0 ]] || { echo "Run this with sudo." >&2; exit 1; }
[[ -f "$ENV_FILE" ]] || { echo "$ENV_FILE is missing — run setup.sh first." >&2; exit 1; }

# The environment file is plain KEY=value, so it sources cleanly.
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

DB="${DB_FILE:-$DATA_DIR/data/phoenixx.db}"
STORAGE="${STORAGE_DIR:-$DATA_DIR/storage}"
STAMP="$(date +%Y%m%d-%H%M%S)"
SUFFIX=""
[[ -n "$LABEL" ]] && SUFFIX="-$LABEL"

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

if [[ ! -f "$DB" ]]; then
  echo "No database at $DB — nothing to back up."
  exit 0
fi

# Refuse to write a snapshot that would fill the disk and take the app down
# with it: the copy needs roughly the size of the database itself.
DB_KB=$(du -k "$DB" | cut -f1)
FREE_KB=$(df -Pk "$BACKUP_DIR" | awk 'NR==2{print $4}')
if (( FREE_KB < DB_KB * 3 )); then
  echo "Refusing to run: only $((FREE_KB/1024)) MB free, database is $((DB_KB/1024)) MB." >&2
  echo "Free space or lower KEEP_DB_DAYS (currently $KEEP_DB_DAYS)." >&2
  exit 1
fi

# ---- database ------------------------------------------------------------
OUT="$BACKUP_DIR/phoenixx-$STAMP$SUFFIX.db"
sqlite3 "$DB" ".backup '$OUT'"

# Prove the copy is readable before the old ones get pruned. A backup nobody
# has verified is a guess.
if ! sqlite3 "$OUT" 'PRAGMA integrity_check;' | grep -qx 'ok'; then
  echo "Integrity check FAILED on $OUT — keeping it for inspection, pruning nothing." >&2
  exit 1
fi

gzip -f "$OUT"
echo "database  $(basename "$OUT.gz")  $(du -h "$OUT.gz" | cut -f1)"

# ---- generated files -----------------------------------------------------
# PDFs are regenerable from the database, but uploaded attachments are not.
if [[ "$BACKUP_STORAGE" == "1" && -d "$STORAGE" ]]; then
  TAR="$BACKUP_DIR/storage-$STAMP$SUFFIX.tar.gz"
  tar -czf "$TAR" -C "$(dirname "$STORAGE")" "$(basename "$STORAGE")"
  echo "storage   $(basename "$TAR")  $(du -h "$TAR" | cut -f1)"
fi

# ---- retention -----------------------------------------------------------
find "$BACKUP_DIR" -name 'phoenixx-*.db.gz'   -mtime "+$KEEP_DB_DAYS"      -delete
find "$BACKUP_DIR" -name 'storage-*.tar.gz'   -mtime "+$KEEP_STORAGE_DAYS" -delete

echo "kept      $(find "$BACKUP_DIR" -name 'phoenixx-*.db.gz' | wc -l) database snapshots in $BACKUP_DIR"

# ---- offsite -------------------------------------------------------------
# A copy on the same disk survives a bad migration or a wrong DELETE. It does
# not survive the instance being terminated, and Oracle does reclaim idle Always
# Free instances. Set BACKUP_RCLONE_REMOTE in the environment file to push a
# copy out — Oracle's own Object Storage has a 20 GB Always Free allowance, so
# this costs nothing:
#
#   rclone config           # create a remote called `oci`
#   then add to /etc/phoenixx/phoenixx.env:
#   BACKUP_RCLONE_REMOTE=oci:phoenixx-backups
if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]] && command -v rclone >/dev/null 2>&1; then
  if rclone copy "$BACKUP_DIR" "$BACKUP_RCLONE_REMOTE" --max-age "$((KEEP_DB_DAYS))d" 2>&1; then
    echo "offsite   synced to $BACKUP_RCLONE_REMOTE"
  else
    echo "offsite   FAILED syncing to $BACKUP_RCLONE_REMOTE" >&2
  fi
elif [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]]; then
  echo "offsite   BACKUP_RCLONE_REMOTE is set but rclone is not installed" >&2
fi
