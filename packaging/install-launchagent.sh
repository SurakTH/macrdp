#!/bin/bash
# Install + (re)load the macrdp LaunchAgent for the current user.
#
# Seeds ~/Library/Application Support/macrdp/config.env from the example on
# first run, renders the LaunchAgent plist from the template, and bootstraps it.
#
# Env overrides:
#   APP_DIR=/Applications     # where macrdp.app was installed (default /Applications)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_ROOT/packaging"
APP_DIR="${APP_DIR:-/Applications}"
# MUST match the BUNDLE_PREFIX used by make-app.sh (and gui/make-tray-app.sh),
# or the controller targets a different label than the agent installed here.
BUNDLE_PREFIX="${BUNDLE_PREFIX:-io.github.surakth}"
LABEL="$BUNDLE_PREFIX.macrdp"
UID_NUM="$(id -u)"

APP="$APP_DIR/S MacRDP.app"
[ -d "$APP" ] || { echo "S MacRDP.app not found at $APP — run packaging/make-app.sh first" >&2; exit 1; }

# 1. Seed config.env if absent, keeping the support directory and config private.
SUPPORT="$HOME/Library/Application Support/s-macrdp"
[ ! -L "$SUPPORT" ] || { echo "refusing symlink support dir: $SUPPORT" >&2; exit 1; }
mkdir -p "$SUPPORT" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
chmod 700 "$SUPPORT"
CONFIG="$SUPPORT/config.env"
if [ ! -f "$CONFIG" ]; then
    install -m 600 "$PKG_DIR/config.env.example" "$CONFIG"
    echo "==> seeded $CONFIG (mode 0600; edit to taste)"
else
    echo "==> keeping existing $CONFIG"
fi

# 2. Render the LaunchAgent plist from the template via plistlib so XML
#    metacharacters in paths ($HOME, $APP_DIR, $LABEL) are escaped safely,
#    and write atomically via a same-directory temp file + os.replace.
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
python3 - "$PKG_DIR/launchagent.plist.template" "$PLIST" "$LABEL" "$APP_DIR" "$HOME" <<'PYPLIST'
import os, plistlib, sys, tempfile
template_path, out_path, label, app_dir, home = sys.argv[1:6]
with open(template_path, 'rb') as f:
    spec = plistlib.load(f)
def replace_strings(obj):
    if isinstance(obj, str):
        return obj.replace('__LABEL__', label).replace('__APP_DIR__', app_dir).replace('__HOME__', home)
    if isinstance(obj, list):
        return [replace_strings(x) for x in obj]
    if isinstance(obj, dict):
        return {k: replace_strings(v) for k, v in obj.items()}
    return obj
fd, tmp_path = tempfile.mkstemp(prefix='.macrdp-plist.', dir=os.path.dirname(out_path))
try:
    with os.fdopen(fd, 'wb') as f:
        plistlib.dump(replace_strings(spec), f)
    os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, out_path)
except BaseException:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYPLIST
echo "==> wrote $PLIST"

# 3. (Re)bootstrap the agent. `bootstrap` immediately after `bootout` can fail
#    with "Input/output error" (EIO, 5) while launchd is still tearing the old
#    job down — a race that otherwise leaves the agent UNloaded (server doesn't
#    come back). Retry a few times; the final attempt runs without suppressing
#    stderr so a genuine failure is surfaced (and aborts via set -e).
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
bootstrapped=0
for _ in 1 2 3 4 5; do
    if launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null; then
        bootstrapped=1
        break
    fi
    sleep 1
done
[ "$bootstrapped" = 1 ] || launchctl bootstrap "gui/$UID_NUM" "$PLIST"
launchctl enable "gui/$UID_NUM/$LABEL"
launchctl kickstart -k "gui/$UID_NUM/$LABEL"

echo
echo "Loaded $LABEL."
echo "  status:  launchctl print gui/$UID_NUM/$LABEL | grep -E 'state|pid'"
echo "  logs:    tail -f ~/Library/Logs/s-macrdp.log"
echo "  apply config change:  launchctl kickstart -k gui/$UID_NUM/$LABEL"
echo "  stop:    launchctl bootout gui/$UID_NUM/$LABEL"
