#!/usr/bin/env bash
#
# Phoenixx OS — one-shot provisioning for an Oracle Cloud Always Free VM.
#
# Turns a bare Ubuntu instance into the running app on your subdomain: Node,
# nginx, TLS, a systemd service, a firewall hole and a nightly backup timer.
#
# Run it ON THE VM, from a checkout of this repo:
#
#   sudo bash deploy/oracle/setup.sh --domain app.example.com --email you@example.com
#
# Safe to re-run. It never overwrites /etc/phoenixx/phoenixx.env once that
# exists, so the JWT secrets and any provider credentials survive a second run,
# and it never re-seeds a database that already has rows. To ship new code
# afterwards use deploy.sh, not this.

set -euo pipefail

# ---------------------------------------------------------------- settings
APP_USER=phoenixx
APP_DIR=/opt/phoenixx           # code; replaced wholesale on every deploy
DATA_DIR=/var/lib/phoenixx      # database, PDFs, backups; a deploy never touches it
ENV_FILE=/etc/phoenixx/phoenixx.env
APP_PORT=4010
NODE_MAJOR=22

DOMAIN=""
EMAIL=""
REPO=""
BRANCH="main"
SKIP_TLS=0

# ---------------------------------------------------------------- output
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'; c_off=$'\033[0m'
step() { printf '\n%s==>%s %s\n' "$c_grn" "$c_off" "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '%s !! %s%s\n' "$c_ylw" "$*" "$c_off"; }
die()  { printf '\n%s !! %s%s\n\n' "$c_red" "$*" "$c_off" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: sudo bash deploy/oracle/setup.sh --domain <host> [options]

Required:
  --domain <host>     Subdomain to serve on, e.g. app.example.com.
                      Its DNS A record must already point at this VM.

Options:
  --email <address>   Contact address for Let's Encrypt expiry warnings.
                      Required unless --skip-tls.
  --repo <git-url>    Clone the app from here instead of copying the checkout
                      this script was run from. Lets deploy.sh pull updates.
  --branch <name>     Branch to deploy with --repo. Default: main
  --skip-tls          Stop after HTTP. Use when DNS has not propagated yet;
                      re-run later without the flag to add the certificate.
  -h, --help          This message.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)   DOMAIN="${2:-}"; shift 2 ;;
    --email)    EMAIL="${2:-}";  shift 2 ;;
    --repo)     REPO="${2:-}";   shift 2 ;;
    --branch)   BRANCH="${2:-}"; shift 2 ;;
    --skip-tls) SKIP_TLS=1;      shift ;;
    -h|--help)  usage; exit 0 ;;
    *)          usage; die "Unknown argument: $1" ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

# ---------------------------------------------------------------- preflight
step "Checking the machine"

[[ $EUID -eq 0 ]] || die "Run this with sudo."
[[ -n "$DOMAIN" ]] || { usage; die "--domain is required."; }
[[ $SKIP_TLS -eq 1 || -n "$EMAIL" ]] || die "--email is required unless you pass --skip-tls."

command -v apt-get >/dev/null 2>&1 || die "This script targets Ubuntu and this machine has no apt. Recreate the instance with the Canonical Ubuntu 22.04 or 24.04 image — Oracle Linux needs different package and firewall commands."

ARCH="$(uname -m)"
if [[ "$ARCH" == aarch64 ]]; then info "Architecture: $ARCH (Ampere ARM)"; else info "Architecture: $ARCH (AMD x86_64)"; fi

MEM_KB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
MEM_MB=$(( MEM_KB / 1024 ))
info "Memory: ${MEM_MB} MB"

# The web build (vite + typescript + tailwind) is the memory high-water mark of
# the whole deploy. On the 1 GB AMD micro shape it gets killed by the OOM reaper
# without swap, and the failure looks like an unexplained "Killed" mid-build.
SWAP_KB=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
if [[ $MEM_MB -lt 1900 && $SWAP_KB -lt 262144 ]]; then
  step "Adding 2 GB of swap (only ${MEM_MB} MB of RAM; the web build needs the headroom)"
  if [[ ! -f /swapfile ]]; then
    fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
  fi
  swapon /swapfile 2>/dev/null || true
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  # Prefer RAM. The swap is an overflow valve for the build, not a place to live.
  sysctl -qw vm.swappiness=10
  grep -q '^vm.swappiness' /etc/sysctl.conf || echo 'vm.swappiness=10' >> /etc/sysctl.conf
  info "swap active: $(free -m | awk '/Swap/{print $2}') MB"
fi

# Certbot proves control of the domain over port 80. If DNS is not pointing here
# yet, say so now rather than after ten minutes of installing packages.
if [[ $SKIP_TLS -eq 0 ]]; then
  PUBLIC_IP="$(curl -s --max-time 5 https://api.ipify.org || true)"
  RESOLVED="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1; exit}' || true)"
  if [[ -z "$RESOLVED" ]]; then
    warn "$DOMAIN does not resolve yet — TLS will fail."
    warn "Add the A record and wait for it, or pass --skip-tls to set up HTTP now."
    read -rp "    Continue anyway? [y/N] " ans; [[ "$ans" =~ ^[Yy]$ ]] || exit 1
  elif [[ -n "$PUBLIC_IP" && "$RESOLVED" != "$PUBLIC_IP" ]]; then
    warn "$DOMAIN resolves to $RESOLVED but this VM's public IP is $PUBLIC_IP."
    warn "Either DNS has not propagated, or the A record points somewhere else."
    read -rp "    Continue anyway? [y/N] " ans; [[ "$ans" =~ ^[Yy]$ ]] || exit 1
  else
    info "DNS: $DOMAIN -> $RESOLVED (matches this VM)"
  fi
fi

# ---------------------------------------------------------------- packages
step "Installing packages"
export DEBIAN_FRONTEND=noninteractive

# Answer iptables-persistent's two prompts before apt can ask them, or the
# install blocks forever on a machine nobody is watching.
echo 'iptables-persistent iptables-persistent/autosave_v4 boolean true' | debconf-set-selections
echo 'iptables-persistent iptables-persistent/autosave_v6 boolean true' | debconf-set-selections

apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg git rsync sqlite3 openssl nginx iptables-persistent >/dev/null
info "nginx, git, sqlite3, rsync"

# Ubuntu ships Node 18/20; the app needs 22.13+ for the built-in node:sqlite.
NEED_NODE=1
if command -v node >/dev/null 2>&1; then
  CUR="$(node -p 'process.versions.node' 2>/dev/null || echo 0)"
  if [[ "$(printf '%s\n22.13.0\n' "$CUR" | sort -V | head -1)" == "22.13.0" ]]; then
    NEED_NODE=0
    info "Node $CUR already installed"
  fi
fi
if [[ $NEED_NODE -eq 1 ]]; then
  info "Installing Node ${NODE_MAJOR}.x from NodeSource"
  curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" | bash - >/dev/null 2>&1
  apt-get install -y -qq nodejs >/dev/null
  info "Node $(node -p 'process.versions.node')"
fi

node -e 'const [a,b]=process.versions.node.split(".").map(Number); if(a<22||(a===22&&b<13)) process.exit(1)' \
  || die "Node $(node -p 'process.versions.node') is too old — the app needs 22.13+ for node:sqlite."

# ---------------------------------------------------------------- user, dirs
step "Creating the service account and data directories"

if ! id -u "$APP_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin "$APP_USER"
  info "created user: $APP_USER (no shell, no login)"
else
  info "user $APP_USER already exists"
fi

# Data lives outside the code directory on purpose: a deploy replaces $APP_DIR
# wholesale, and nothing in it should be able to take the database with it.
mkdir -p "$APP_DIR" "$DATA_DIR/data" "$DATA_DIR/storage" "$DATA_DIR/backups" "$(dirname "$ENV_FILE")"
chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$DATA_DIR"
chmod 750 "$DATA_DIR"
info "code:  $APP_DIR"
info "data:  $DATA_DIR  (database, PDFs, backups)"

# ---------------------------------------------------------------- source
step "Putting the application in place"

if [[ -n "$REPO" ]]; then
  if [[ -d "$APP_DIR/.git" ]]; then
    info "existing checkout, fetching $BRANCH"
    sudo -u "$APP_USER" git -C "$APP_DIR" fetch --depth 1 origin "$BRANCH"
    sudo -u "$APP_USER" git -C "$APP_DIR" checkout -B "$BRANCH" "origin/$BRANCH"
  else
    info "cloning $REPO ($BRANCH)"
    find "$APP_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    sudo -u "$APP_USER" git clone --depth 1 --branch "$BRANCH" "$REPO" "$APP_DIR"
  fi
else
  [[ -f "$SRC_ROOT/phoenixx-os/package.json" ]] || die "Cannot find phoenixx-os/ next to this script. Run setup.sh from inside a checkout of the repo, or pass --repo <git-url>."
  info "copying the checkout at $SRC_ROOT"
  # node_modules is excluded from the copy and therefore from --delete too, so
  # dependencies already installed on the VM survive and npm ci does the delta.
  rsync -a --delete \
    --exclude 'node_modules' --exclude 'dist' --exclude '.env' \
    --exclude 'android/build' --exclude 'ios/App/build' \
    "$SRC_ROOT/" "$APP_DIR/"
  chown -R "$APP_USER:$APP_USER" "$APP_DIR"
fi

# ---------------------------------------------------------------- env
step "Writing the environment file"

if [[ -f "$ENV_FILE" ]]; then
  info "$ENV_FILE already exists — secrets and credentials in it are preserved"
  # The domain can legitimately change on a re-run; these two are safe to rewrite.
  sed -i "s|^API_BASE_URL=.*|API_BASE_URL=https://$DOMAIN|" "$ENV_FILE"
  sed -i "s|^WEB_BASE_URL=.*|WEB_BASE_URL=https://$DOMAIN|" "$ENV_FILE"
else
  # From the kernel CSPRNG, 64 hex characters each. These are the token-signing
  # keys: anyone holding them can mint a session for any tenant.
  ACCESS_SECRET="$(openssl rand -hex 32)"
  REFRESH_SECRET="$(openssl rand -hex 32)"

  cat > "$ENV_FILE" <<ENVEOF
# Phoenixx OS production environment — generated by deploy/oracle/setup.sh.
# Read by systemd, not by a shell: KEY=value, no export, no quotes, no \$VARS.
# Edit freely; setup.sh will not overwrite this file on a re-run.

NODE_ENV=production
PORT=$APP_PORT
API_BASE_URL=https://$DOMAIN
WEB_BASE_URL=https://$DOMAIN

JWT_ACCESS_SECRET=$ACCESS_SECRET
JWT_REFRESH_SECRET=$REFRESH_SECRET
ACCESS_TOKEN_TTL=15m
REFRESH_TOKEN_TTL=30d

DB_FILE=$DATA_DIR/data/phoenixx.db
STORAGE_DIR=$DATA_DIR/storage

SERVE_WEB=true
SEED_ON_BOOT=false
EXTRA_CORS_ORIGINS=

JOBS_ENABLED=true
JOB_TICK_MS=60000

WHATSAPP_PROVIDER=log
WHATSAPP_TOKEN=
WHATSAPP_PHONE_ID=
EMAIL_PROVIDER=log
SMTP_HOST=
SMTP_PORT=587
SMTP_USER=
SMTP_PASS=
MAIL_FROM=no-reply@$DOMAIN
TEAMS_WEBHOOK_URL=

RAZORPAY_KEY_ID=
RAZORPAY_KEY_SECRET=
STRIPE_SECRET_KEY=
ENVEOF
  info "created $ENV_FILE with fresh JWT secrets"
fi

# Readable by the service account, by nobody else.
chown root:"$APP_USER" "$ENV_FILE"
chmod 640 "$ENV_FILE"

# ---------------------------------------------------------------- build
step "Installing dependencies and building the web app"
info "this is the slow part — several minutes on a micro instance"

BUILD_ENV=()
# vite's default heap is a fraction of total RAM; on the 1 GB shape it has to be
# told it may use most of the box, with the swap above as the safety net.
if [[ $MEM_MB -lt 1900 ]]; then BUILD_ENV+=(NODE_OPTIONS=--max-old-space-size=896); fi

# NODE_ENV is deliberately unset here. With it set to production, npm omits
# devDependencies — which is where typescript, vite and tailwind live, so the
# build would fail on a missing binary.
sudo -u "$APP_USER" env "${BUILD_ENV[@]}" npm --prefix "$APP_DIR/phoenixx-os" ci --include=dev --no-audit --no-fund
sudo -u "$APP_USER" env "${BUILD_ENV[@]}" npm --prefix "$APP_DIR/phoenixx-os" run build

[[ -f "$APP_DIR/phoenixx-os/web/dist/index.html" ]] || die "The web build produced no dist/index.html."
info "built phoenixx-os/web/dist"

# ---------------------------------------------------------------- service
step "Installing the systemd units"

install -m 644 "$APP_DIR/deploy/oracle/phoenixx-os.service"     /etc/systemd/system/phoenixx-os.service
install -m 644 "$APP_DIR/deploy/oracle/phoenixx-backup.service" /etc/systemd/system/phoenixx-backup.service
install -m 644 "$APP_DIR/deploy/oracle/phoenixx-backup.timer"   /etc/systemd/system/phoenixx-backup.timer
install -m 755 "$APP_DIR/deploy/oracle/backup.sh"               /usr/local/bin/phoenixx-backup
systemctl daemon-reload
systemctl enable --now phoenixx-os >/dev/null
info "phoenixx-os.service enabled (starts on boot)"

# ---------------------------------------------------------------- seed
# Only ever against a database that does not exist yet. A re-run of setup.sh on
# a live installation must not touch the data.
if [[ ! -f "$DATA_DIR/data/phoenixx.db" ]]; then
  step "Seeding the demo workspace (first run — the database is empty)"
  systemctl stop phoenixx-os
  sudo -u "$APP_USER" bash -c "set -a; . '$ENV_FILE'; set +a; cd '$APP_DIR/phoenixx-os/server' && node src/seed.js"
  systemctl start phoenixx-os
  info "seeded — sign in with the demo accounts listed in phoenixx-os/README.md"
else
  info "database already exists at $DATA_DIR/data/phoenixx.db — not seeding"
  systemctl restart phoenixx-os
fi

# ---------------------------------------------------------------- nginx
step "Configuring nginx"

sed "s|__DOMAIN__|$DOMAIN|g" "$APP_DIR/deploy/oracle/nginx-phoenixx.conf" \
  > /etc/nginx/sites-available/phoenixx
ln -sfn /etc/nginx/sites-available/phoenixx /etc/nginx/sites-enabled/phoenixx
# Ubuntu's stock catch-all would otherwise answer for the domain first.
rm -f /etc/nginx/sites-enabled/default
nginx -t 2>&1 | sed 's/^/    /'
systemctl reload nginx
info "serving $DOMAIN -> 127.0.0.1:$APP_PORT"

# ---------------------------------------------------------------- firewall
step "Opening ports 80 and 443 in the instance firewall"

# This is the step everyone misses on Oracle Cloud. There are TWO firewalls: the
# VCN security list in the web console (you open that yourself, see README) and
# these iptables rules baked into Oracle's Ubuntu image, which reject everything
# except SSH. Opening only the console side gives a connection that just hangs.
open_port() {
  local ipt="$1" port="$2" line
  "$ipt" -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null && return 0
  # The rule has to go ABOVE the blanket REJECT at the end of the chain;
  # appending would put it after, where it is never reached.
  line="$("$ipt" -L INPUT --line-numbers -n 2>/dev/null | awk '$2=="REJECT"||$2=="DROP"{print $1; exit}')"
  if [[ -n "$line" ]]; then
    "$ipt" -I INPUT "$line" -p tcp --dport "$port" -j ACCEPT
  else
    "$ipt" -A INPUT -p tcp --dport "$port" -j ACCEPT
  fi
}
for port in 80 443; do
  open_port iptables "$port" || warn "could not add IPv4 rule for $port"
  open_port ip6tables "$port" 2>/dev/null || true
done
if netfilter-persistent save >/dev/null 2>&1; then
  info "rules saved (survive reboot)"
else
  warn "could not persist iptables rules — they will be lost on reboot"
fi

# Some images carry ufw as well; if it is active it is a third gate.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null
  info "ufw is active — allowed there too"
fi

# ---------------------------------------------------------------- tls
if [[ $SKIP_TLS -eq 1 ]]; then
  step "Skipping TLS as asked"
  warn "The app is on http://$DOMAIN — plain HTTP."
  warn "Android and iOS release builds refuse cleartext, so the mobile app will"
  warn "not work until you re-run this script without --skip-tls."
else
  step "Getting the TLS certificate"
  apt-get install -y -qq certbot python3-certbot-nginx >/dev/null

  # --nginx edits the site file to add the :443 block and the redirect, and
  # installs the renewal hook. certbot owns those lines from here on.
  if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos \
       -m "$EMAIL" --redirect 2>&1 | sed 's/^/    /'; then
    info "certificate installed; the renewal timer is enabled by default"
    systemctl reload nginx
  else
    warn "certbot failed. The app is still up on http://$DOMAIN."
    warn "Almost always one of: the VCN security list has no ingress rule for 80,"
    warn "or DNS for $DOMAIN does not point at this VM yet."
    warn "Fix that, then run: sudo certbot --nginx -d $DOMAIN --redirect"
  fi
fi

# ---------------------------------------------------------------- backups
step "Enabling nightly backups"
systemctl enable --now phoenixx-backup.timer >/dev/null
info "03:20 daily -> $DATA_DIR/backups"
warn "Backups on the same disk are not backups. Read 'Getting them off the box'"
warn "in deploy/oracle/README.md before there is real data to lose."

# ---------------------------------------------------------------- done
if [[ $SKIP_TLS -eq 1 ]]; then SCHEME=http; else SCHEME=https; fi
step "Done"
cat <<DONE

    App:      $SCHEME://$DOMAIN
    Health:   $SCHEME://$DOMAIN/api/v1/health

    Logs:     journalctl -u phoenixx-os -f
    Restart:  sudo systemctl restart phoenixx-os
    Update:   sudo bash $APP_DIR/deploy/oracle/deploy.sh
    Backup:   sudo phoenixx-backup

    Next: point the mobile app at this host and rebuild the APK —
      phoenixx-os-mobile/.env  ->  VITE_API_URL=$SCHEME://$DOMAIN

DONE

if curl -fsS --max-time 10 "http://127.0.0.1:$APP_PORT/api/v1/health" >/dev/null 2>&1; then
  info "health check passed"
else
  warn "the app did not answer its health check — journalctl -u phoenixx-os -n 50"
fi
