#!/usr/bin/env bash
#
# Phoenixx OS — ship new code to the Oracle VM.
#
#   sudo bash /opt/phoenixx/deploy/oracle/deploy.sh            # git pull, build, restart
#   sudo bash /opt/phoenixx/deploy/oracle/deploy.sh --from /home/ubuntu/src
#
# Assumes setup.sh has already run. It only touches code: the environment file,
# the database and the storage directory are left exactly as they are.
#
# There is one instance, so there is a gap of a few seconds between stop and
# healthy. That is the deliberate trade of the single-process design — see
# phoenixx-os/docs/DEPLOY.md.

set -euo pipefail

APP_USER=phoenixx
APP_DIR=/opt/phoenixx
DATA_DIR=/var/lib/phoenixx
ENV_FILE=/etc/phoenixx/phoenixx.env
APP_PORT=4010

BRANCH=""
FROM=""
SKIP_BACKUP=0

c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'; c_off=$'\033[0m'
step() { printf '\n%s==>%s %s\n' "$c_grn" "$c_off" "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%s !! %s%s\n' "$c_ylw" "$*" "$c_off"; }
die()  { printf '\n%s !! %s%s\n\n' "$c_red" "$*" "$c_off" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --branch)      BRANCH="${2:-}"; shift 2 ;;
    --from)        FROM="${2:-}";   shift 2 ;;
    --skip-backup) SKIP_BACKUP=1;   shift ;;
    -h|--help)
      cat <<'USAGE'
Usage: sudo deploy.sh [options]

  --branch <name>   Check out this branch before building (git deploys only).
  --from <dir>      Copy code from this local directory instead of git pull.
                    Use when the VM has no access to the repository.
  --skip-backup     Do not snapshot the database first. Not recommended: a
                    deploy runs migrations against it on the next start.
USAGE
      exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Run this with sudo."
[[ -d "$APP_DIR/phoenixx-os" ]] || die "$APP_DIR does not look like an installation. Run setup.sh first."
[[ -f "$ENV_FILE" ]] || die "$ENV_FILE is missing. Run setup.sh first."

# ---------------------------------------------------------------- backup
# The app runs migrate() on every boot, so new code can change the schema the
# moment it starts. Snapshot first; it costs a second and it is the only way
# back if a migration turns out to be wrong.
if [[ $SKIP_BACKUP -eq 0 ]]; then
  step "Snapshotting the database before anything changes"
  if [[ -x /usr/local/bin/phoenixx-backup ]]; then
    # A failed backup stops the deploy on purpose. The usual cause is a failed
    # integrity check, and deploying migrations onto a database that cannot be
    # snapshotted is how a bad afternoon becomes an unrecoverable one.
    if ! /usr/local/bin/phoenixx-backup --label predeploy | sed 's/^/    /'; then
      die "The pre-deploy backup failed — nothing has been changed.
     Check: journalctl -u phoenixx-backup -n 20
     Override only if you understand why: $0 --skip-backup"
    fi
  else
    warn "phoenixx-backup is not installed — skipping. Re-run setup.sh to add it."
  fi
fi

# ---------------------------------------------------------------- code
step "Fetching the new code"

if [[ -n "$FROM" ]]; then
  [[ -f "$FROM/phoenixx-os/package.json" ]] || die "$FROM does not contain phoenixx-os/."
  info "copying from $FROM"
  rsync -a --delete \
    --exclude 'node_modules' --exclude 'dist' --exclude '.env' \
    --exclude 'android/build' --exclude 'ios/App/build' \
    "$FROM/" "$APP_DIR/"
  chown -R "$APP_USER:$APP_USER" "$APP_DIR"
elif [[ -d "$APP_DIR/.git" ]]; then
  CURRENT="$(sudo -u "$APP_USER" git -C "$APP_DIR" rev-parse --short HEAD)"
  TARGET="${BRANCH:-$(sudo -u "$APP_USER" git -C "$APP_DIR" rev-parse --abbrev-ref HEAD)}"
  info "current: $CURRENT   branch: $TARGET"
  sudo -u "$APP_USER" git -C "$APP_DIR" fetch --depth 1 origin "$TARGET"
  sudo -u "$APP_USER" git -C "$APP_DIR" checkout -B "$TARGET" "origin/$TARGET"
  NEW="$(sudo -u "$APP_USER" git -C "$APP_DIR" rev-parse --short HEAD)"
  if [[ "$CURRENT" == "$NEW" ]]; then
    info "already at $NEW — nothing new to deploy, rebuilding anyway"
  else
    info "$CURRENT -> $NEW"
  fi
else
  die "$APP_DIR is not a git checkout. Pass --from <dir> with the new code, or re-run setup.sh with --repo."
fi

# ---------------------------------------------------------------- build
step "Installing dependencies and building"

MEM_MB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
BUILD_ENV=()
if [[ $MEM_MB -lt 1900 ]]; then BUILD_ENV+=(NODE_OPTIONS=--max-old-space-size=896); fi

# NODE_ENV stays unset: production would omit the devDependencies the build needs.
# Built BEFORE the service is stopped, so a broken build costs no downtime at all.
sudo -u "$APP_USER" env "${BUILD_ENV[@]}" npm --prefix "$APP_DIR/phoenixx-os" ci --include=dev --no-audit --no-fund
sudo -u "$APP_USER" env "${BUILD_ENV[@]}" npm --prefix "$APP_DIR/phoenixx-os" run build

[[ -f "$APP_DIR/phoenixx-os/web/dist/index.html" ]] || die "The web build produced no dist/index.html — not restarting. The running version is untouched."

# ---------------------------------------------------------------- units
# Unit and nginx files are part of the repo, so a deploy can legitimately change
# them. Only reload when they actually differ, to keep the output honest.
if ! cmp -s "$APP_DIR/deploy/oracle/phoenixx-os.service" /etc/systemd/system/phoenixx-os.service; then
  step "The systemd unit changed — reinstalling it"
  install -m 644 "$APP_DIR/deploy/oracle/phoenixx-os.service" /etc/systemd/system/phoenixx-os.service
  install -m 644 "$APP_DIR/deploy/oracle/phoenixx-backup.service" /etc/systemd/system/phoenixx-backup.service
  install -m 644 "$APP_DIR/deploy/oracle/phoenixx-backup.timer" /etc/systemd/system/phoenixx-backup.timer
  install -m 755 "$APP_DIR/deploy/oracle/backup.sh" /usr/local/bin/phoenixx-backup
  systemctl daemon-reload
fi

# Strips either scheme: a --skip-tls installation still has http:// in here.
DOMAIN="$(sed -n 's|^WEB_BASE_URL=https\?://||p' "$ENV_FILE" | tr -d '/')"
if [[ -n "$DOMAIN" ]]; then
  RENDERED="$(mktemp)"
  sed "s|__DOMAIN__|$DOMAIN|g" "$APP_DIR/deploy/oracle/nginx-phoenixx.conf" > "$RENDERED"
  # certbot rewrites the installed file to add the :443 block, so it will never
  # match the template again. Only act when there is no certificate yet.
  if [[ ! -d "/etc/letsencrypt/live/$DOMAIN" ]] && ! cmp -s "$RENDERED" /etc/nginx/sites-available/phoenixx; then
    step "The nginx template changed — reinstalling it"
    cp "$RENDERED" /etc/nginx/sites-available/phoenixx
    nginx -t && systemctl reload nginx
  elif [[ -d "/etc/letsencrypt/live/$DOMAIN" ]] && ! cmp -s "$RENDERED" "$APP_DIR/.nginx-template-deployed" 2>/dev/null; then
    cp "$RENDERED" "$APP_DIR/.nginx-template-deployed"
    warn "nginx-phoenixx.conf changed in the repo, but certbot owns the installed"
    warn "file now. Apply it by hand, or: sudo ./setup.sh --domain $DOMAIN --email <you>"
  fi
  rm -f "$RENDERED"
fi

# ---------------------------------------------------------------- restart
step "Restarting"
systemctl restart phoenixx-os

# The job runner and the SSE bus come up with the process; give it a moment
# before deciding it failed.
for i in $(seq 1 20); do
  if curl -fsS --max-time 3 "http://127.0.0.1:$APP_PORT/api/v1/health" >/dev/null 2>&1; then
    info "healthy after ${i}s"
    step "Deployed"
    [[ -n "$DOMAIN" ]] && info "https://$DOMAIN"
    exit 0
  fi
  sleep 1
done

warn "The app did not become healthy within 20 seconds."
warn "Last 40 log lines:"
journalctl -u phoenixx-os -n 40 --no-pager | sed 's/^/    /'
die "Deploy finished but the service is not answering. Roll back with: git -C $APP_DIR checkout <previous-sha> && $0 --skip-backup"
