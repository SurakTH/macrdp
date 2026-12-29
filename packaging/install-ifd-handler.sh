#!/bin/bash
# Install (or uninstall) macrdp's PC/SC IFD handler into the system smart-card
# driver directory. Smart-card redirection (--enable-smartcard-redirection)
# needs this: it's the macOS-side virtual reader that macrdp bridges to the
# client's redirected smart card.
#
# The driver dir is root-owned, so this needs admin rights — you'll get a single
# GUI password prompt (no manual sudo). The handler bundle ships embedded in
# macrdp.app (Contents/Resources/ifd-macrdp.bundle); this finds it there, or
# builds one from the repo if run from a checkout.
#
# Usage:
#   packaging/install-ifd-handler.sh                       # install
#   packaging/install-ifd-handler.sh --uninstall           # remove
#   IFD_VID=0x2174 IFD_PID=0x2100 packaging/install-ifd-handler.sh   # set USB trigger
#
# Env:
#   APP_DIR=/Applications   where macrdp.app is installed (to find the bundle)
#   BUNDLE_PREFIX           reverse-DNS prefix (default io.github.surakth)
#   IFD_VID / IFD_PID       VID/PID of the USB device that triggers the driver
#                           load (macOS loads IFD drivers only on a matching USB
#                           hotplug). Defaults to the bundle's baked-in values.
set -euo pipefail

DRIVERS="/usr/local/libexec/SmartCardServices/drivers"
DEST="$DRIVERS/ifd-macrdp.bundle"
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SELF_DIR/.." && pwd)"
APP_DIR="${APP_DIR:-/Applications}"
BUNDLE_PREFIX="${BUNDLE_PREFIX:-io.github.surakth}"
IDENTITY="${CODESIGN_IDENTITY:--}"
if [ "$IDENTITY" = "-" ] || [ "$IDENTITY" = "macrdp-dev" ]; then TS="--timestamp=none"; else TS="--timestamp"; fi
TMP_PARENT=""
STAGE_DIR=""
trap 'rm -rf "${TMP_PARENT:-}" "${STAGE_DIR:-}"' EXIT

# Restart the PC/SC reader daemon via launchd (never pgrep -f + kill -9, which
# risks PID-reuse or matching unrelated processes). slotd ignores SIGTERM, so
# SIGKILL / kickstart -k forces launchd to respawn it with the new driver.
if [ "${1:-}" = "--uninstall" ]; then
    echo "==> Removing $DEST (admin required)"
    /usr/bin/osascript - "$DEST" <<'OSA' >/dev/null
on run argv
    set destPath to item 1 of argv
    set cmd to "rm -rf " & quoted form of destPath & "; rm -f '/Library/Application Support/macrdp/ifd-server.uid'; (launchctl kill SIGKILL system/com.apple.ifdreader 2>/dev/null || launchctl kickstart -k system/com.apple.ifdreader 2>/dev/null || true)"
    do shell script cmd with administrator privileges
end run
OSA
    echo "Removed. (slotd restarted; the reader is gone on its next load.)"
    exit 0
fi

# Validate optional IFD_VID / IFD_PID strictly up front (before any build or
# bundle lookup) so malformed input fails fast without side effects.
if [ -n "${IFD_VID:-}" ]; then
    [[ "$IFD_VID" =~ ^0x[0-9a-fA-F]{4}$ ]] || {
        echo "Invalid IFD_VID '$IFD_VID' (expected 0xXXXX hex)" >&2
        exit 1
    }
fi
if [ -n "${IFD_PID:-}" ]; then
    [[ "$IFD_PID" =~ ^0x[0-9a-fA-F]{4}$ ]] || {
        echo "Invalid IFD_PID '$IFD_PID' (expected 0xXXXX hex)" >&2
        exit 1
    }
fi

# 1. Locate the handler bundle: embedded next to this script (DMG/app install),
#    then the installed app, then a staged build, else build one from the repo.
SRC=""
for c in "$SELF_DIR/ifd-macrdp.bundle" \
         "$APP_DIR/S MacRDP.app/Contents/Resources/ifd-macrdp.bundle" \
         "$REPO_ROOT/target/S MacRDP.app/Contents/Resources/ifd-macrdp.bundle" \
         "$APP_DIR/macrdp.app/Contents/Resources/ifd-macrdp.bundle" \
         "$REPO_ROOT/target/macrdp.app/Contents/Resources/ifd-macrdp.bundle"; do
    [ -d "$c" ] && { SRC="$c"; break; }
done
if [ -z "$SRC" ]; then
    [ -f "$REPO_ROOT/ifd-handler/Cargo.toml" ] || {
        echo "No embedded ifd-macrdp.bundle found and no repo to build from." >&2
        echo "Install macrdp.app first (it embeds the bundle), or run from a checkout." >&2
        exit 1
    }
    echo "==> No embedded bundle found; building from ifd-handler/"
    ( cd "$REPO_ROOT" && cargo build --release --manifest-path ifd-handler/Cargo.toml )
    DY="$REPO_ROOT/ifd-handler/target/release/libifd_macrdp.dylib"
    [ -f "$DY" ] || { echo "build failed: $DY missing" >&2; exit 1; }
    VERSION="$("$REPO_ROOT/scripts/app-version.sh" --short)"
    [ -n "$VERSION" ] || { echo "could not read version via scripts/app-version.sh" >&2; exit 1; }
    SRC="$REPO_ROOT/target/ifd-macrdp.bundle"
    rm -rf "$SRC"; mkdir -p "$SRC/Contents/MacOS"
    python3 - "$REPO_ROOT/packaging/ifd-Info.plist" "$SRC/Contents/Info.plist" \
        "$VERSION" "$BUNDLE_PREFIX.macrdp.ifd" <<'PYPLIST'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    pl = plistlib.load(f)
pl['CFBundleVersion'] = sys.argv[3]
pl['CFBundleShortVersionString'] = sys.argv[3]
pl['CFBundleIdentifier'] = sys.argv[4]
with open(sys.argv[2], 'wb') as f:
    plistlib.dump(pl, f)
PYPLIST
    cp "$DY" "$SRC/Contents/MacOS/libifd_macrdp.dylib"
    codesign --force --options runtime "$TS" -s "$IDENTITY" "$SRC/Contents/MacOS/libifd_macrdp.dylib"
    codesign --force --options runtime "$TS" -s "$IDENTITY" "$SRC"
    codesign --verify --deep --strict "$SRC"
fi
echo "==> Source bundle: $SRC"

# 1b. If no trigger was given explicitly and we're interactive, offer to pick an
#     attached USB device (the helper lists them + prints the VID/PID). Skipping
#     it (or running non-interactively) keeps the bundle's default trigger.
if [ -z "${IFD_VID:-}" ] && [ -z "${IFD_PID:-}" ] && [ -t 0 ] && [ -x "$SELF_DIR/select-usb-trigger.sh" ]; then
    if SEL="$("$SELF_DIR/select-usb-trigger.sh")"; then
        IFD_VID="${SEL%% *}"
        IFD_PID="${SEL##* }"
    fi
fi

# 2. Optionally rebind the USB trigger VID/PID (patch a temp copy + re-sign, so
#    we don't mutate the signed, read-only app resource). Re-validate in case
#    interactive select-usb-trigger.sh populated them.
if [ -n "${IFD_VID:-}" ]; then
    [[ "$IFD_VID" =~ ^0x[0-9a-fA-F]{4}$ ]] || {
        echo "Invalid IFD_VID '$IFD_VID' (expected 0xXXXX hex)" >&2
        exit 1
    }
fi
if [ -n "${IFD_PID:-}" ]; then
    [[ "$IFD_PID" =~ ^0x[0-9a-fA-F]{4}$ ]] || {
        echo "Invalid IFD_PID '$IFD_PID' (expected 0xXXXX hex)" >&2
        exit 1
    }
fi
if [ -n "${IFD_VID:-}" ] || [ -n "${IFD_PID:-}" ]; then
    TMP_PARENT="$(mktemp -d /tmp/macrdp-ifd-patch.XXXXXX)"
    SRC_PATCHED="$TMP_PARENT/ifd-macrdp.bundle"
    cp -R "$SRC" "$SRC_PATCHED"
    PL="$SRC_PATCHED/Contents/Info.plist"
    [ -n "${IFD_VID:-}" ] && /usr/libexec/PlistBuddy -c "Set :ifdVendorID:0 ${IFD_VID}" "$PL"
    [ -n "${IFD_PID:-}" ] && /usr/libexec/PlistBuddy -c "Set :ifdProductID:0 ${IFD_PID}" "$PL"
    codesign --force --options runtime "$TS" -s "$IDENTITY" "$SRC_PATCHED/Contents/MacOS/libifd_macrdp.dylib"
    codesign --force --options runtime "$TS" -s "$IDENTITY" "$SRC_PATCHED"
    codesign --verify --deep --strict "$SRC_PATCHED"
    SRC="$SRC_PATCHED"
    echo "==> USB trigger rebound: VID=${IFD_VID:-(unchanged)} PID=${IFD_PID:-(unchanged)}"
fi

# 3. Hint (non-interactive only): which USB devices are attached, so a headless
#    caller knows what VID/PID to pass. Interactive runs already chose above via
#    select-usb-trigger.sh, so skip the raw dump there.
if [ -z "${IFD_VID:-}" ] && [ -z "${IFD_PID:-}" ]; then
    echo "==> Using the bundle's default USB trigger. To bind a specific device, pass"
    echo "    IFD_VID=0x.. IFD_PID=0x.. (find them with packaging/select-usb-trigger.sh)."
    echo "==> Attached USB devices (the driver loads on a hotplug matching its VID/PID):"
    ioreg -r -c IOUSBHostDevice 2>/dev/null \
        | grep -E '"(USB Vendor Name|idVendor|USB Product Name|idProduct)"' \
        | sed 's/^[[:space:]]*/      /' | head -40 || true
fi

# 4. Verify signature and stage into /tmp as a tar archive with a SHA-256
#    digest. The repo / app may live under ~/Documents (TCC-protected), so we
#    stage in /tmp for root to read, and root copies into a private root-owned
#    0700 dir and verifies the SHA-256 + signature before installing (closes
#    unprivileged-to-root /tmp TOCTOU).
codesign --verify --deep --strict "$SRC" || {
    echo "ERROR: source bundle failed codesign verification: $SRC" >&2
    exit 1
}
STAGE_DIR="$(mktemp -d /tmp/macrdp-ifd-stage.XXXXXX)"
STAGED="$STAGE_DIR/ifd-macrdp.bundle"
cp -R "$SRC" "$STAGED"
xattr -cr "$STAGED" 2>/dev/null || true
codesign --verify --deep --strict "$STAGED" || {
    echo "ERROR: staged bundle failed codesign verification" >&2
    exit 1
}
TAR_PATH="$STAGE_DIR/ifd.tar"
COPYFILE_DISABLE=1 tar -cf "$TAR_PATH" -C "$STAGE_DIR" ifd-macrdp.bundle
EXPECTED_SHA="$(shasum -a 256 "$TAR_PATH" | awk '{print $1}')"
[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "ERROR: failed to compute SHA-256 of staged archive" >&2
    exit 1
}
# Root-owned server identity is independent of /dev/console (which changes on
# lock/logout). Keep it outside the signed bundle so its signature stays intact,
# and pass the numeric UID directly via osascript argv instead of a /tmp file.
SERVER_UID="${SUDO_UID:-$(id -u)}"
[[ "$SERVER_UID" =~ ^[0-9]+$ ]] || { echo "Invalid server UID" >&2; exit 1; }

# 5. Install (privileged): copy tar into root-owned 0700 dir, verify SHA-256 and
#    signature, install atomically, write root-owned ifd-server.uid, restart slotd.
echo "==> Installing to $DEST (admin required)"
/usr/bin/osascript - "$DRIVERS" "$TAR_PATH" "$DEST" "$EXPECTED_SHA" "$SERVER_UID" <<'OSA' >/dev/null
on run argv
    set driversDir to item 1 of argv
    set tarPath to item 2 of argv
    set destPath to item 3 of argv
    set expectedSha to item 4 of argv
    set serverUid to item 5 of argv
    set newDest to destPath & ".new"
    set cmd to "set -eu; RTMP=\"$(mktemp -d /var/root/macrdp-ifd-install.XXXXXX)\"; trap 'rm -rf \"$RTMP\"' EXIT; chmod 700 \"$RTMP\"; cp " & quoted form of tarPath & " \"$RTMP/ifd.tar\"; ACTUAL=\"$(shasum -a 256 \"$RTMP/ifd.tar\" | awk '{print $1}')\"; [ \"$ACTUAL\" = " & quoted form of expectedSha & " ] || { echo 'SHA-256 mismatch on staged IFD bundle' >&2; exit 1; }; tar -xf \"$RTMP/ifd.tar\" -C \"$RTMP\"; codesign --verify --deep --strict \"$RTMP/ifd-macrdp.bundle\"; chown -R root:wheel \"$RTMP/ifd-macrdp.bundle\"; mkdir -p " & quoted form of driversDir & "; rm -rf " & quoted form of newDest & "; mv \"$RTMP/ifd-macrdp.bundle\" " & quoted form of newDest & "; rm -rf " & quoted form of destPath & "; mv " & quoted form of newDest & " " & quoted form of destPath & "; mkdir -p '/Library/Application Support/macrdp'; chown root:wheel '/Library/Application Support/macrdp'; chmod 755 '/Library/Application Support/macrdp'; printf '%s\\n' " & quoted form of serverUid & " > '/Library/Application Support/macrdp/ifd-server.uid.tmp'; chown root:wheel '/Library/Application Support/macrdp/ifd-server.uid.tmp'; chmod 644 '/Library/Application Support/macrdp/ifd-server.uid.tmp'; mv -f '/Library/Application Support/macrdp/ifd-server.uid.tmp' '/Library/Application Support/macrdp/ifd-server.uid'; (launchctl kill SIGKILL system/com.apple.ifdreader 2>/dev/null || launchctl kickstart -k system/com.apple.ifdreader 2>/dev/null || true)"
    do shell script cmd with administrator privileges
end run
OSA

# Verify the copy actually landed (osascript can mask some failures).
[ -f "$DEST/Contents/MacOS/libifd_macrdp.dylib" ] || {
    echo "ERROR: install did not land $DEST/Contents/MacOS/libifd_macrdp.dylib" >&2
    exit 1
}

cat <<EOF

Installed: $DEST

To use smart-card redirection:
  1. Run macrdp with --enable-smartcard-redirection (or set
     ENABLE_SMARTCARD_REDIRECTION=1 in config.env) and have the client redirect
     its reader (mstsc: Local Resources -> More -> Smart cards; FreeRDP: /smartcard).
  2. Plug in the trigger USB device (VID/PID in the bundle's Info.plist) — macOS
     only loads IFD drivers on a USB hotplug. Unplug/replug it now so slotd loads
     the freshly-installed driver.

Verify the reader registered:  system_profiler SPSmartCardsDataType
Uninstall:                     packaging/install-ifd-handler.sh --uninstall
EOF
