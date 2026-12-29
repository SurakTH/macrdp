#!/usr/bin/env bash
# Install macrdp as a per-user launchd agent that auto-starts at login.
#
# What this does:
#   1. Builds the release binary if needed.
#   2. Signs it (ad-hoc by default; pass CODESIGN_IDENTITY with a persistent
#      certificate or use packaging/make-app.sh if you want TCC grants to
#      survive rebuilds).
#   3. Copies it to ~/.local/bin (override with $MACRDP_BIN_DIR).
#   4. Stores the Mac password in the macOS Keychain under service "s-macrdp".
#   5. Writes ~/Library/LaunchAgents/<BUNDLE_PREFIX>.macrdp.plist atomically
#      with the resolved binary path.
#   6. Loads the agent with launchctl.
#
# Re-run after `cargo build --release` to refresh the installed binary.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN_DIR="${MACRDP_BIN_DIR:-$HOME/.local/bin}"
BIN_PATH="$BIN_DIR/macrdp"
BUNDLE_PREFIX="${BUNDLE_PREFIX:-io.github.surakth}"
LABEL="$BUNDLE_PREFIX.macrdp"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
KEYCHAIN_SERVICE="s-macrdp"
IDENTITY="${CODESIGN_IDENTITY:--}"
UID_NUM="$(id -u)"

echo "==> Building release binary"
(cd "$REPO_ROOT" && cargo build --release)

echo "==> Signing ($IDENTITY)"
if [ "$IDENTITY" = "-" ] || [ "$IDENTITY" = "macrdp-dev" ]; then TS="--timestamp=none"; else TS="--timestamp"; fi
codesign --force --options runtime "$TS" -s "$IDENTITY" "$REPO_ROOT/target/release/macrdp"

echo "==> Installing to $BIN_PATH"
mkdir -p "$BIN_DIR"
install -m 755 "$REPO_ROOT/target/release/macrdp" "$BIN_PATH"

# Store password via Security.framework helper (keeps secret off argv).
if ! security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$USER" >/dev/null 2>&1; then
    echo "==> Storing Mac password in Keychain (service=$KEYCHAIN_SERVICE, account=$USER)"
    echo -n "Mac password for $USER: "
    read -rs PW
    echo
    printf '%s' "$PW" | "$REPO_ROOT/scripts/store-keychain-password.sh" "$USER" "$BIN_PATH"
    unset PW
else
    echo "==> Keychain entry already exists; leaving it alone"
fi

echo "==> Writing $PLIST_PATH"
mkdir -p "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
# plistlib escapes XML metacharacters in installation/home paths; write atomically.
python3 - "$REPO_ROOT/dist/com.user.macrdp.plist.template" "$PLIST_PATH" "$LABEL" "$BIN_PATH" "$HOME" <<'PYPLIST'
import os, plistlib, sys, tempfile
template_path, out_path, label, bin_path, home = sys.argv[1:6]
with open(template_path, 'rb') as source:
    spec = plistlib.load(source)
spec['Label'] = label
spec['ProgramArguments'][0] = bin_path
for key in ('StandardOutPath', 'StandardErrorPath'):
    spec[key] = spec[key].replace('HOME_PATH', home)
fd, tmp_path = tempfile.mkstemp(prefix='.macrdp-plist.', dir=os.path.dirname(out_path))
try:
    with os.fdopen(fd, 'wb') as output:
        plistlib.dump(spec, output)
    os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, out_path)
except BaseException:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYPLIST

# Unload first (and clean up any legacy com.user.macrdp label) before bootstrapping.
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true
if [ "$LABEL" != "com.user.macrdp" ]; then
    launchctl bootout "gui/$UID_NUM/com.user.macrdp" 2>/dev/null || true
fi
echo "==> Loading agent"
bootstrapped=0
for _ in 1 2 3 4 5; do
    if launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH" 2>/dev/null; then
        bootstrapped=1
        break
    fi
    sleep 1
done
[ "$bootstrapped" = 1 ] || launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

cat <<EOF

Installed. The agent will start automatically at login.

Verify:   launchctl print gui/$UID_NUM/$LABEL | head
Logs:     $HOME/Library/Logs/s-macrdp.out.log  $HOME/Library/Logs/s-macrdp.err.log
Stop:     launchctl bootout gui/$UID_NUM/$LABEL
Restart:  launchctl kickstart -k gui/$UID_NUM/$LABEL

First-run TCC prompts (Screen Recording + Accessibility) will fire
against $BIN_PATH; grant them in System Settings → Privacy & Security
and run \`launchctl kickstart -k gui/$UID_NUM/$LABEL\` again.
Note: ad-hoc ("-") builds re-prompt TCC after rebuilds; for persistent
grants use packaging/make-app.sh with a signing certificate.
EOF
