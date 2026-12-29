#!/usr/bin/env bash
# install-audio-plugin.sh — install (or remove) the "macrdp Microphone" CoreAudio
# AudioServerPlugIn into the system HAL plug-ins directory and restart coreaudiod
# so it loads. The audio analogue of install-ifd-handler.sh.
#
# The plug-in is a plain CFPlugIn `.driver` — no entitlement, no provisioning
# profile — so installing is a file copy into a root-owned system dir plus a
# coreaudiod restart. A single GUI admin prompt covers the privileged step (no
# manual sudo). macrdp.app ships the driver and this script side by side in
# Contents/Resources (packaging/make-app.sh); the menu-bar controller runs the
# embedded copy. From a checkout, packaging/make-audio-plugin.sh builds it to
# target/macrdp-mic.driver.
#
# Usage:
#   packaging/install-audio-plugin.sh              # install
#   packaging/install-audio-plugin.sh --uninstall  # remove
#
# Env:
#   APP_DIR=/Applications   where macrdp.app is installed (to find an embedded copy)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_DIR="${APP_DIR:-/Applications}"

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DEST="$HAL_DIR/macrdp-mic.driver"
STAGE_DIR=""
trap 'rm -rf "${STAGE_DIR:-}"' EXIT

if [ "${1:-}" = "--uninstall" ]; then
    echo "==> removing $DEST + restarting coreaudiod"
    /usr/bin/osascript - "$DEST" <<'OSA' >/dev/null
on run argv
    set destPath to item 1 of argv
    set cmd to "rm -rf " & quoted form of destPath & "; launchctl kill SIGTERM system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod 2>/dev/null || true"
    do shell script cmd with administrator privileges
end run
OSA
    echo "    done — 'macrdp Microphone' will disappear from input pickers."
    exit 0
fi

# Locate the built bundle: next to this script (running from inside
# macrdp.app/Contents/Resources), then an installed/staged macrdp.app, then the
# fresh build under target/.
SRC=""
for cand in \
    "$SCRIPT_DIR/macrdp-mic.driver" \
    "$APP_DIR/S MacRDP.app/Contents/Resources/macrdp-mic.driver" \
    "$REPO_ROOT/target/S MacRDP.app/Contents/Resources/macrdp-mic.driver" \
    "$APP_DIR/macrdp.app/Contents/Resources/macrdp-mic.driver" \
    "$REPO_ROOT/target/macrdp.app/Contents/Resources/macrdp-mic.driver" \
    "$REPO_ROOT/target/macrdp-mic.driver"; do
    if [ -d "$cand" ]; then SRC="$cand"; break; fi
done
if [ -z "$SRC" ]; then
    echo "error: macrdp-mic.driver not found — build it first:" >&2
    echo "         packaging/make-audio-plugin.sh" >&2
    exit 1
fi
echo "==> installing $SRC"

# Verify the source bundle signature before staging.
codesign --verify --deep --strict "$SRC" || {
    echo "error: source bundle failed codesign verification: $SRC" >&2
    exit 1
}

# Stage a clean copy in /tmp (readable by root without TCC gates; strip
# quarantine + any xattrs the copy might carry), pack it into a tar archive, and
# verify its SHA-256 + code signature inside a root-owned 0700 directory before
# installing (closes /tmp TOCTOU between staging and root installation).
STAGE_DIR="$(mktemp -d /tmp/macrdp-audio-stage.XXXXXX)"
STAGED="$STAGE_DIR/macrdp-mic.driver"
cp -R "$SRC" "$STAGED"
xattr -cr "$STAGED" 2>/dev/null || true
codesign --verify --deep --strict "$STAGED" || {
    echo "error: staged bundle failed codesign verification" >&2
    exit 1
}
TAR_PATH="$STAGE_DIR/driver.tar"
COPYFILE_DISABLE=1 tar -cf "$TAR_PATH" -C "$STAGE_DIR" macrdp-mic.driver
EXPECTED_SHA="$(shasum -a 256 "$TAR_PATH" | awk '{print $1}')"
[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "error: failed to compute SHA-256 of staged archive" >&2
    exit 1
}

/usr/bin/osascript - "$HAL_DIR" "$TAR_PATH" "$DEST" "$EXPECTED_SHA" <<'OSA' >/dev/null
on run argv
    set halDir to item 1 of argv
    set tarPath to item 2 of argv
    set destPath to item 3 of argv
    set expectedSha to item 4 of argv
    set newDest to destPath & ".new"
    set cmd to "set -eu; RTMP=\"$(mktemp -d /var/root/macrdp-audio-install.XXXXXX)\"; trap 'rm -rf \"$RTMP\"' EXIT; chmod 700 \"$RTMP\"; cp " & quoted form of tarPath & " \"$RTMP/driver.tar\"; ACTUAL=\"$(shasum -a 256 \"$RTMP/driver.tar\" | awk '{print $1}')\"; [ \"$ACTUAL\" = " & quoted form of expectedSha & " ] || { echo 'SHA-256 mismatch on staged driver' >&2; exit 1; }; tar -xf \"$RTMP/driver.tar\" -C \"$RTMP\"; codesign --verify --deep --strict \"$RTMP/macrdp-mic.driver\"; chown -R root:wheel \"$RTMP/macrdp-mic.driver\"; mkdir -p " & quoted form of halDir & "; rm -rf " & quoted form of newDest & "; mv \"$RTMP/macrdp-mic.driver\" " & quoted form of newDest & "; rm -rf " & quoted form of destPath & "; mv " & quoted form of newDest & " " & quoted form of destPath & "; (launchctl kill SIGTERM system/com.apple.audio.coreaudiod 2>/dev/null || killall coreaudiod 2>/dev/null || true)"
    do shell script cmd with administrator privileges
end run
OSA

[ -f "$DEST/Contents/MacOS/macrdp-mic" ] || {
    echo "ERROR: install did not land $DEST/Contents/MacOS/macrdp-mic" >&2
    exit 1
}

echo ""
echo "==> installed $DEST"
echo "    'macrdp Microphone' should now appear in Audio MIDI Setup and app input"
echo "    pickers (Zoom / FaceTime / QuickTime). It is silent until macrdp is"
echo "    running with --enable-microphone-redirection and a client is streaming"
echo "    its mic; then it carries the client's audio."
echo ""
echo "Uninstall:  packaging/install-audio-plugin.sh --uninstall"
