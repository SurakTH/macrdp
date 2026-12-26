#!/bin/bash
# Build a signed (+ optionally notarized) distribution DMG containing the given
# .app bundle(s) plus an /Applications drop-link for drag-to-install.
#
# The apps SHOULD already be signed + notarized + stapled (run make-app.sh /
# make-tray-app.sh with NOTARIZE=1 first). This wraps them, signs the DMG, and
# notarizes + staples the DMG itself so the download passes Gatekeeper offline.
#
# Usage:
#   packaging/make-dmg.sh [App.app ...]
#     With no args, includes target/macrdp.app and target/macrdp Controller.app
#     if present.
#
# Env:
#   CODESIGN_IDENTITY="-"            "-" = ad-hoc (won't pass Gatekeeper); or a
#                                    "Developer ID Application: …" identity.
#   NOTARIZE=1 + NOTARY_PROFILE=<p>  notarize + staple the DMG.
#   OUT_DIR=<dir>                    output dir (default: target/, gitignored).
#   DMG_NAME=<name.dmg>              output filename (default: macrdp-<version>.dmg).
#   VOL_NAME=<name>                  mounted volume name (default: "macrdp <version>").
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_ROOT/packaging"
IDENTITY="${CODESIGN_IDENTITY:--}"
OUT_DIR="${OUT_DIR:-$REPO_ROOT/target}"
VERSION="$("$REPO_ROOT/scripts/app-version.sh" --display)"
[ -n "$VERSION" ] || { echo "could not read version via scripts/app-version.sh" >&2; exit 1; }

# Collect app bundles: explicit args, else the staged builds under target/.
apps=("$@")
if [ ${#apps[@]} -eq 0 ]; then
    for a in "$REPO_ROOT/target/S MacRDP.app" "$REPO_ROOT/target/S MacRDP Controller.app"; do
        [ -d "$a" ] && apps+=("$a")
    done
fi
[ ${#apps[@]} -gt 0 ] || { echo "no .app bundles given or found in target/ — build them first" >&2; exit 1; }
for a in "${apps[@]}"; do [ -d "$a" ] || { echo "not a bundle: $a" >&2; exit 1; }; done

DMG_NAME="${DMG_NAME:-s-macrdp-v$VERSION.dmg}"
VOL_NAME="${VOL_NAME:-S MacRDP $VERSION}"
DMG="$OUT_DIR/$DMG_NAME"
mkdir -p "$OUT_DIR"

echo "==> DMG v$VERSION (identity: $IDENTITY) including:"
for a in "${apps[@]}"; do echo "      - $(basename "$a")"; done

WORK="$(mktemp -d /tmp/macrdp-dmg.XXXXXX)"
MOUNT=""
cleanup() {
    if [ -n "${MOUNT:-}" ] && [ -d "$MOUNT" ]; then
        hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
STAGE="$WORK/dmg"
mkdir -p "$STAGE"
for a in "${apps[@]}"; do cp -R "$a" "$STAGE/"; done
cp "$PKG_DIR/INSTALL.txt" "$STAGE/Read Me.txt"
mkdir -p "$STAGE/Licenses"
cp "$REPO_ROOT/LICENSE-MIT" "$STAGE/Licenses/LICENSE-MIT"
cp "$REPO_ROOT/LICENSE-APACHE" "$STAGE/Licenses/LICENSE-APACHE"
cp "$REPO_ROOT/CREDITS.md" "$STAGE/Licenses/CREDITS.md"
ln -s /Applications "$STAGE/Applications"   # drag-to-install target

rm -f "$DMG"
# Build a read-write DMG, lay out the icons in Finder (best-effort — needs the
# build process to have Finder automation permission; falls back to an unstyled
# but functional layout if that's denied), then convert to compressed read-only.
# Optional background: packaging/dmg-background.png.
RW="$WORK/rw.dmg"
echo "==> hdiutil create (rw)"
hdiutil create -volname "$VOL_NAME" -srcfolder "$STAGE" -ov -format UDRW "$RW" >/dev/null
BG="$REPO_ROOT/packaging/dmg-background.png"
MOUNT="$(hdiutil attach "$RW" -nobrowse -noverify -noautoopen 2>/dev/null | grep -o '/Volumes/.*' | head -1 || true)"
if [ -n "$MOUNT" ]; then
    echo "==> styling DMG window (best-effort)"
    has_bg="0"
    if [ -f "$BG" ]; then
        mkdir -p "$MOUNT/.background"
        cp "$BG" "$MOUNT/.background/bg.png"
        has_bg="1"
    fi
    osascript - "$VOL_NAME" "$has_bg" >/dev/null 2>&1 <<'OSA' || echo "   (Finder styling skipped — automation not permitted)"
on run argv
  set volName to item 1 of argv
  set hasBg to item 2 of argv
  tell application "Finder"
    tell disk volName
      open
      set current view of container window to icon view
      set toolbar visible of container window to false
      set statusbar visible of container window to false
      set the bounds of container window to {200, 120, 860, 530}
      set theViewOptions to the icon view options of container window
      set arrangement of theViewOptions to not arranged
      set icon size of theViewOptions to 84
      if hasBg is "1" then
        set background picture of theViewOptions to file ".background:bg.png"
      end if
      try
        set position of item "S MacRDP.app" of container window to {155, 115}
      end try
      try
        set position of item "S MacRDP Controller.app" of container window to {155, 285}
      end try
      set position of item "Applications" of container window to {465, 115}
      try
        set position of item "Read Me.txt" of container window to {385, 285}
      end try
      try
        set position of item "Licenses" of container window to {540, 285}
      end try
      update without registering applications
      delay 1
      close
    end tell
  end tell
end run
OSA
    sync
    hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
    MOUNT=""
fi
echo "==> hdiutil convert (compressed)"
hdiutil convert "$RW" -format UDZO -o "$DMG" >/dev/null

if [ "$IDENTITY" != "-" ]; then
    echo "==> codesign DMG (secure timestamp)"
    codesign --force --timestamp -s "$IDENTITY" "$DMG"
    codesign --verify --strict "$DMG"
fi

if [ "${NOTARIZE:-0}" = "1" ]; then
    [ "$IDENTITY" != "-" ] || { echo "NOTARIZE=1 needs a real CODESIGN_IDENTITY (not ad-hoc)" >&2; exit 1; }
    "$PKG_DIR/notarize.sh" "$DMG"
fi

echo
echo "DMG ready: $DMG"
ls -lh "$DMG" | awk '{print "    size: "$5}'
