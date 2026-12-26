#!/usr/bin/env bash
#
# Clean Posterrama install for Debian 13 (trixie) minimal.
#
# Installs from the bmonnette/posterrama fork (branch: fixes), which already
# carries both fixes, so the admin setup screen works on first load:
#
#   1. Helmet's default `upgrade-insecure-requests` CSP directive, which breaks
#      every stylesheet and fetch() when the server is reached over plain HTTP
#      by IP (browsers exempt localhost, so it only bites real users).
#      Also allows cdnjs so the Font Awesome icons load.
#   2. The admin-only guard on /api/plex/sessions and /api/jellyfin/sessions,
#      which makes "Now Playing" silently dead on any screen that isn't logged
#      in as admin.
#
# Uses Debian's own nodejs 20 (no NodeSource, no curl | bash).
# Point REPO/TAG elsewhere to install a different fork or branch.
#
# Usage:  sudo bash install-posterrama.sh
# Env:    APP_DIR, APP_USER, APP_PORT, TAG to override defaults.

set -euo pipefail

APP_USER="${APP_USER:-posterrama}"
APP_DIR="${APP_DIR:-/opt/posterrama}"
APP_PORT="${APP_PORT:-4000}"
TAG="${TAG:-main}"
REPO="${REPO:-https://github.com/bmonnette/posterrama.git}"
SKIP_APT="${SKIP_APT:-false}"
SKIP_STARTUP="${SKIP_STARTUP:-false}"
# NOT exported: a root-run `pm2` that sees PM2_HOME spawns a root God Daemon
# owning the app's PM2_HOME. Every later `sudo -u $APP_USER pm2 ...` then talks
# to that root daemon, the app runs as root, and its logs become root-owned -
# which makes the next boot fail with EACCES. Pass it explicitly instead.
PM2_HOME="$APP_DIR/.pm2"

say()  { echo -e "\033[1;34m==>\033[0m $*"; }
ok()   { echo -e "\033[0;32m  ok\033[0m $*"; }
die()  { echo -e "\033[0;31mERROR:\033[0m $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo: sudo bash $0"

# ---------------------------------------------------------------- preflight
say "Preflight"

if [ -e "$APP_DIR" ] && [ -n "$(ls -A "$APP_DIR" 2>/dev/null)" ]; then
    die "$APP_DIR already exists and is not empty.
     Refusing to create a second install - that is what caused the
     two-copies-fighting-over-one-port problem. Remove or rename it first:
       pm2 delete all 2>/dev/null; rm -rf $APP_DIR"
fi

if command -v ss >/dev/null 2>&1 && ss -lntH "sport = :$APP_PORT" | grep -q .; then
    die "Something is already listening on port $APP_PORT:
$(ss -lptnH "sport = :$APP_PORT")
     Stop it first, or re-run with APP_PORT=xxxx."
fi

others=$(pgrep -af 'PM2.*God Daemon' 2>/dev/null || true)
[ -n "$others" ] && { echo "  note: existing PM2 daemons found:"; echo "$others" | sed 's/^/    /'; }
ok "no conflicting install"

# ---------------------------------------------------------------- packages
if [ "$SKIP_APT" != "true" ]; then
    say "Installing packages (nodejs, npm, git, build tools)"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # build-essential + python3-dev are required: bcrypt is a native module and
    # will compile from source when no prebuilt binary matches this platform.
    # sudo is NOT present on a truly minimal Debian install (root password only,
    # no admin user created), and this script uses it to drop to the service user.
    apt-get install -y -qq nodejs npm git ca-certificates curl sudo \
        build-essential python3 python3-dev >/dev/null
fi

command -v node >/dev/null || die "node not found after install"
NODE_MAJOR=$(node -p "process.versions.node.split('.')[0]")
[ "$NODE_MAJOR" -ge 18 ] || die "Node $NODE_MAJOR found; Posterrama needs >= 18"
ok "node $(node -v), npm $(npm -v)"

# ---------------------------------------------------------------- user
say "Creating service user '$APP_USER'"
if id "$APP_USER" >/dev/null 2>&1; then
    ok "user already exists"
else
    useradd --system --create-home --home-dir "$APP_DIR" --shell /bin/bash "$APP_USER"
    ok "created"
fi
mkdir -p "$APP_DIR"
chown "$APP_USER:$APP_USER" "$APP_DIR"

# ---------------------------------------------------------------- source
say "Cloning Posterrama $TAG"
git clone --quiet --depth 1 --branch "$TAG" "$REPO" "$APP_DIR/src.tmp"
shopt -s dotglob
mv "$APP_DIR/src.tmp"/* "$APP_DIR"/
shopt -u dotglob
rmdir "$APP_DIR/src.tmp"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"
ok "$(cd "$APP_DIR" && git describe --tags 2>/dev/null || echo "$TAG")"

# ---------------------------------------------------------------- verify source
say "Checking the source carries both fixes"
grep -q 'upgradeInsecureRequests' "$APP_DIR/middleware/index.js" \
    || die "Checkout lacks the CSP fix - wrong repo or branch? ($REPO $TAG)"
grep -q 'sessionsDisplayAuth' "$APP_DIR/server.js" \
    || die "Checkout lacks the sessions fix - wrong repo or branch? ($REPO $TAG)"
( cd "$APP_DIR" && node --check server.js && node --check middleware/index.js ) \
    || die "source fails syntax check"
ok "both fixes present, syntax verified"

# ---------------------------------------------------------------- deps
say "Installing dependencies (production only)"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"
# --omit=dev: puppeteer is a devDependency used only by scripts/test-memory.js and
# would otherwise download a ~150MB Chrome during install. Runtime deps are complete.
sudo -u "$APP_USER" -H bash -lc "cd '$APP_DIR' && npm install --omit=dev --no-audit --no-fund --loglevel=error"
ok "dependencies installed"

# ---------------------------------------------------------------- pm2
say "Setting up PM2"
command -v pm2 >/dev/null 2>&1 || npm install -g pm2 --loglevel=error >/dev/null
ok "pm2 $(env -u PM2_HOME pm2 -v 2>/dev/null)"

# The app reads SERVER_PORT; without this APP_PORT would only affect our checks.
if [ ! -f "$APP_DIR/.env" ]; then
    echo "SERVER_PORT=$APP_PORT" > "$APP_DIR/.env"
    chown "$APP_USER:$APP_USER" "$APP_DIR/.env"
    chmod 600 "$APP_DIR/.env"
fi

# Pre-create every directory the app writes to, owned by the service user.
# If any of these get created later by a root-run process, the app dies with
# EACCES on an unhandled error event and crash-loops rather than degrading.
mkdir -p "$APP_DIR"/logs "$APP_DIR"/sessions "$APP_DIR"/cache \
         "$APP_DIR"/image_cache "$APP_DIR"/media "$PM2_HOME"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

sudo -u "$APP_USER" -H PM2_HOME="$PM2_HOME" bash -lc "cd '$APP_DIR' && pm2 start ecosystem.config.js"

# Boot service. We write the unit ourselves rather than using `pm2 startup`:
# that command runs as root and, via --hp, writes into $APP_DIR/.pm2 as root,
# leaving root-owned log files that make the NEXT boot fail with EACCES.
# This unit also starts from ecosystem.config.js instead of `pm2 resurrect`,
# so boot does not depend on a dump file being present and current.
if [ "$SKIP_STARTUP" != "true" ] && [ -d /run/systemd/system ]; then
    PM2_BIN=$(command -v pm2)
    UNIT="/etc/systemd/system/posterrama.service"

    # Retire any unit left by a previous pm2-startup-based install.
    if systemctl list-unit-files "pm2-$APP_USER.service" >/dev/null 2>&1; then
        systemctl disable --now "pm2-$APP_USER" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/pm2-$APP_USER.service"
        rm -rf "/etc/systemd/system/pm2-$APP_USER.service.d"
    fi

    cat > "$UNIT" <<EOF
[Unit]
Description=Posterrama
Documentation=https://github.com/bmonnette/posterrama
After=network-online.target
Wants=network-online.target

[Service]
Type=forking
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$APP_DIR
Environment=PM2_HOME=$PM2_HOME
PIDFile=$PM2_HOME/pm2.pid
ExecStart=$PM2_BIN start ecosystem.config.js
ExecReload=$PM2_BIN reload ecosystem.config.js
ExecStop=$PM2_BIN kill
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable posterrama >/dev/null 2>&1
    ok "boot service posterrama.service enabled, runs as $APP_USER"
else
    echo "  note: no systemd detected; skipping boot service"
fi

# Final ownership sweep. Anything created by a root-run step above (pm2 included)
# gets handed back to the service user, or the next boot fails with EACCES.
chown -R "$APP_USER:$APP_USER" "$APP_DIR"
ok "ownership normalised to $APP_USER"

# ---------------------------------------------------------------- verify source
say "Checking the source carries both fixes"
grep -q 'upgradeInsecureRequests' "$APP_DIR/middleware/index.js" \
    || die "Checkout lacks the CSP fix - wrong repo or branch? ($REPO $TAG)"
grep -q 'sessionsDisplayAuth' "$APP_DIR/server.js" \
    || die "Checkout lacks the sessions fix - wrong repo or branch? ($REPO $TAG)"
( cd "$APP_DIR" && node --check server.js && node --check middleware/index.js ) \
    || die "source fails syntax check"
ok "both fixes present, syntax verified"

# ---------------------------------------------------------------- deps
say "Installing dependencies (production only)"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"
# --omit=dev: puppeteer is a devDependency used only by scripts/test-memory.js and
# would otherwise download a ~150MB Chrome during install. Runtime deps are complete.
sudo -u "$APP_USER" -H bash -lc "cd '$APP_DIR' && npm install --omit=dev --no-audit --no-fund --loglevel=error"
ok "dependencies installed"

# ---------------------------------------------------------------- pm2
say "Setting up PM2"
command -v pm2 >/dev/null 2>&1 || npm install -g pm2 --loglevel=error >/dev/null
ok "pm2 $(pm2 -v 2>/dev/null)"

# The app reads SERVER_PORT; without this APP_PORT would only affect our checks.
if [ ! -f "$APP_DIR/.env" ]; then
    echo "SERVER_PORT=$APP_PORT" > "$APP_DIR/.env"
    chown "$APP_USER:$APP_USER" "$APP_DIR/.env"
    chmod 600 "$APP_DIR/.env"
fi

# Pre-create every directory the app writes to, owned by the service user.
# If any of these get created later by a root-run process, the app dies with
# EACCES on an unhandled error event and crash-loops rather than degrading.
mkdir -p "$APP_DIR"/logs "$APP_DIR"/sessions "$APP_DIR"/cache \
         "$APP_DIR"/image_cache "$APP_DIR"/media "$PM2_HOME"
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

sudo -u "$APP_USER" -H PM2_HOME="$PM2_HOME" bash -lc "cd '$APP_DIR' && pm2 start ecosystem.config.js"

# Boot service. `pm2 startup` can generate a unit that runs as root, which then
# recreates the app's log directories root-owned and breaks every later boot.
# Pin the user with a drop-in instead of trusting the generated unit, and run
# the generator without PM2_HOME inherited from this script's environment.
if [ "$SKIP_STARTUP" != "true" ] && [ -d /run/systemd/system ]; then
    env -u PM2_HOME pm2 startup systemd -u "$APP_USER" --hp "$APP_DIR" >/dev/null 2>&1 || true
    mkdir -p "/etc/systemd/system/pm2-$APP_USER.service.d"
    cat > "/etc/systemd/system/pm2-$APP_USER.service.d/user.conf" <<EOF
[Service]
User=$APP_USER
Group=$APP_USER
Environment=PM2_HOME=$PM2_HOME
EOF
    systemctl daemon-reload
    if systemctl is-enabled "pm2-$APP_USER" >/dev/null 2>&1; then
        ok "boot service pm2-$APP_USER enabled, running as $APP_USER"
    else
        echo "  note: boot service present but not enabled; run: systemctl enable pm2-$APP_USER"
    fi
else
    echo "  note: no systemd detected; skipping boot service"
fi

# ---------------------------------------------------------------- verify
say "Verifying"
code=000
for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$APP_PORT/admin/setup" 2>/dev/null) || code=000
    [ -z "$code" ] && code=000
    if [ "$code" = "200" ] || [ "$code" = "302" ]; then break; fi
    sleep 2
done
if [ "$code" != "200" ] && [ "$code" != "302" ]; then die "server did not answer on port $APP_PORT (code $code)
     Check: sudo -u $APP_USER PM2_HOME=$PM2_HOME pm2 logs posterrama --lines 40"; fi
ok "HTTP $code from /admin/setup"

csp=$(curl -sI "http://127.0.0.1:$APP_PORT/admin/setup" | grep -i '^content-security-policy' || true)
echo "$csp" | grep -q 'upgrade-insecure-requests' && die "CSP fix did not take effect - patched files are not the running code"
echo "$csp" | grep -q 'cdnjs.cloudflare.com' || die "CSP fix did not take effect (cdnjs missing)"
ok "CSP correct (no upgrade-insecure-requests, cdnjs allowed)"

for ep in /api/plex/sessions /api/jellyfin/sessions; do
    c=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$APP_PORT$ep")
    [ "$c" = "200" ] || die "$ep returned $c unauthenticated; Now Playing will not work on displays"
    ok "$ep -> 200 unauthenticated"
done

procuser=$(ps -eo user:32,args | grep "[n]ode server.js" | awk '{print $1}' | head -1)
if [ -n "$procuser" ] && [ "$procuser" != "$APP_USER" ]; then
    die "app is running as '$procuser', not '$APP_USER' - a root PM2 daemon has taken over
     \$PM2_HOME. Run: pkill -f 'PM2 v' ; chown -R $APP_USER:$APP_USER $APP_DIR ; re-run this script."
fi
ok "app process runs as ${procuser:-$APP_USER}"

IP=$(hostname -I 2>/dev/null | awk '{print $1}')
cat <<EOF

────────────────────────────────────────────────────────────
Posterrama installed from $REPO ($TAG).

  Setup:  http://${IP:-<server-ip>}:$APP_PORT/admin/setup
  Dir:    $APP_DIR      User: $APP_USER
  Logs:   sudo -u $APP_USER PM2_HOME=$PM2_HOME pm2 logs posterrama
  Restart:sudo systemctl restart posterrama

Create the admin account first, then add Plex/Jellyfin in the panel.

Do NOT use the in-app updater: it replaces the app directory and would
discard your fixes. To update, commit to your fork and then:
  sudo -u $APP_USER git -C $APP_DIR pull --ff-only
────────────────────────────────────────────────────────────
EOF
