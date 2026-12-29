#!/bin/bash
# Build the S' MacRDP Controller app: `swift build` the SwiftPM executables
# (`macrdptray` + embedded `macrdpmenu` helper), wrap them into
# `S MacRDP Controller.app` (regular Dock app with an embedded LSUIElement
# Menu Bar Helper), sign, and install.
#
# Env overrides:
#   APP_DIR=/Applications              # install location (default /Applications)
#   CODESIGN_IDENTITY="-"             # "-" = ad-hoc; or a Developer ID name
#   SKIP_BUILD=1                       # reuse gui/.build/release/macrdptray + macrdpmenu
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUI_DIR="$REPO_ROOT/gui"
APP_DIR="${APP_DIR:-/Applications}"
IDENTITY="${CODESIGN_IDENTITY:--}"
APP_NAME="S MacRDP Controller.app"
# MUST match the BUNDLE_PREFIX used by packaging/{make-app,install-launchagent}.sh.
# The controller derives the server's LaunchAgent label by stripping ".controller"
# from its own bundle id at runtime, so this prefix decides which agent it drives.
BUNDLE_PREFIX="${BUNDLE_PREFIX:-io.github.surakth}"
CONTROLLER_ID="$BUNDLE_PREFIX.macrdp.controller"

VERSION="$("$REPO_ROOT/scripts/app-version.sh" --short)"
DISPLAY_VERSION="$("$REPO_ROOT/scripts/app-version.sh" --display)"
GIT_COMMIT="$("$REPO_ROOT/scripts/app-version.sh" --commit)"
[ -n "$VERSION" ] || { echo "could not read version via scripts/app-version.sh" >&2; exit 1; }

echo "==> S' MacRDP Controller v$DISPLAY_VERSION  (bundle: $VERSION, id: $CONTROLLER_ID, identity: $IDENTITY, install: $APP_DIR)"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
    # Command Line Tools for macOS 27.2 ships a SwiftUI interface that references
    # SwiftUIMacros.StateMacro without bundling libSwiftUIMacros.dylib. When full
    # Xcode isn't active and SDKROOT wasn't explicitly chosen, fall back to an
    # installed CLT SDK that doesn't require StateMacro.
    if [ -z "${SDKROOT:-}" ]; then
        DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
        DEFAULT_SDK="$(xcrun --show-sdk-path 2>/dev/null || true)"
        HAS_SWIFTUI_MACROS=0
        for plugin in \
            "$DEV_DIR/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" \
            "$DEV_DIR/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" \
            "$DEV_DIR/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib"; do
            [ -f "$plugin" ] && { HAS_SWIFTUI_MACROS=1; break; }
        done
        if [ "$HAS_SWIFTUI_MACROS" = "0" ] && [ -n "$DEFAULT_SDK" ] \
            && grep -rql "StateMacro" \
                "$DEFAULT_SDK/System/Library/Frameworks/SwiftUICore.framework" \
                "$DEFAULT_SDK/System/Library/Frameworks/SwiftUI.framework" 2>/dev/null; then
            SDK_DIR="$(dirname "$DEFAULT_SDK")"
            FALLBACK_SDK=""
            while IFS= read -r cand; do
                [ -z "$cand" ] && continue
                [ -L "$cand" ] && continue
                if ! grep -rql "StateMacro" \
                    "$cand/System/Library/Frameworks/SwiftUICore.framework" \
                    "$cand/System/Library/Frameworks/SwiftUI.framework" 2>/dev/null; then
                    FALLBACK_SDK="$cand"
                    break
                fi
            done < <(find "$SDK_DIR" -maxdepth 1 -name 'MacOSX*.sdk' -print 2>/dev/null | sort -rV)
            if [ -n "$FALLBACK_SDK" ]; then
                export SDKROOT="$FALLBACK_SDK"
                echo "==> CLT lacks libSwiftUIMacros.dylib; using fallback SDKROOT=$SDKROOT"
            fi
        fi
    fi
    echo "==> swift build -c release --product macrdptray && --product macrdpmenu"
    ( cd "$GUI_DIR" && swift build -c release --product macrdptray && swift build -c release --product macrdpmenu )
else
    echo "==> reusing existing release macrdptray + macrdpmenu (SKIP_BUILD=1)"
fi
BIN="$GUI_DIR/.build/release/macrdptray"
MENU_BIN="$GUI_DIR/.build/release/macrdpmenu"
[ -x "$BIN" ] || { echo "build produced no binary at $BIN" >&2; exit 1; }
[ -x "$MENU_BIN" ] || { echo "build produced no binary at $MENU_BIN" >&2; exit 1; }

STAGE="$REPO_ROOT/target/$APP_NAME"   # target/ is gitignored
echo "==> staging $STAGE"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" "$STAGE/Contents/Helpers"

python3 - "$STAGE/Contents/Info.plist" \
    "$CONTROLLER_ID" "$VERSION" "$DISPLAY_VERSION" "$GIT_COMMIT" <<'PYPLIST'
import plistlib, sys
dst, controller_id, version, display_version, git_commit = sys.argv[1:6]
spec = {
    'CFBundleName': "S' MacRDP Controller",
    'CFBundleDisplayName': "S' MacRDP Controller",
    'CFBundleIdentifier': controller_id,
    'CFBundleExecutable': 'macrdptray',
    'CFBundlePackageType': 'APPL',
    'CFBundleVersion': version,
    'CFBundleShortVersionString': version,
    'MacRDPDisplayVersion': display_version,
    'MacRDPGitCommit': git_commit,
    'CFBundleDevelopmentRegion': 'en',
    'LSApplicationCategoryType': 'public.app-category.utilities',
    'LSMinimumSystemVersion': '13.0',
    'LSMultipleInstancesProhibited': True,
    'NSHighResolutionCapable': True,
    'NSHumanReadableCopyright': 'macrdp contributors; MIT OR Apache-2.0',
}
with open(dst, 'wb') as f:
    plistlib.dump(spec, f)
PYPLIST

cp "$BIN" "$STAGE/Contents/MacOS/macrdptray"
chmod +x "$STAGE/Contents/MacOS/macrdptray"

# Embedded Menu Bar Helper (LSUIElement=true) so NSStatusItem stays clickable
# in every native Full Screen Space while the main Controller stays a full
# .regular Dock app.
MENU_APP="$STAGE/Contents/Helpers/S MacRDP Menu.app"
mkdir -p "$MENU_APP/Contents/MacOS"
python3 - "$MENU_APP/Contents/Info.plist" \
    "$CONTROLLER_ID.menu" "$VERSION" "$DISPLAY_VERSION" "$GIT_COMMIT" <<'PYMENUPLIST'
import plistlib, sys
dst, menu_id, version, display_version, git_commit = sys.argv[1:6]
spec = {
    'CFBundleName': "S' MacRDP Menu",
    'CFBundleDisplayName': "S' MacRDP Menu",
    'CFBundleIdentifier': menu_id,
    'CFBundleExecutable': 'macrdpmenu',
    'CFBundlePackageType': 'APPL',
    'CFBundleVersion': version,
    'CFBundleShortVersionString': version,
    'MacRDPDisplayVersion': display_version,
    'MacRDPGitCommit': git_commit,
    'CFBundleDevelopmentRegion': 'en',
    'LSMinimumSystemVersion': '13.0',
    'LSUIElement': True,
    'NSHighResolutionCapable': True,
    'NSHumanReadableCopyright': 'macrdp contributors; MIT OR Apache-2.0',
}
with open(dst, 'wb') as f:
    plistlib.dump(spec, f)
PYMENUPLIST
cp "$MENU_BIN" "$MENU_APP/Contents/MacOS/macrdpmenu"
chmod +x "$MENU_APP/Contents/MacOS/macrdpmenu"

# App icon (optional): packaging/macrdpController.png or packaging/icon.png.
ICON_SRC=""
for c in "$REPO_ROOT/packaging/macrdpController.png" "$REPO_ROOT/packaging/icon.png"; do
    [ -f "$c" ] && { ICON_SRC="$c"; break; }
done
if [ -n "$ICON_SRC" ]; then
    "$REPO_ROOT/packaging/make-icns.sh" "$ICON_SRC" "$STAGE/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$STAGE/Contents/Info.plist" \
        2>/dev/null || /usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile AppIcon' "$STAGE/Contents/Info.plist"
    # Mirror AppIcon into the embedded Menu Bar Helper so macOS 26/27
    # System Settings -> Menu Bar shows the proper icon next to "S' MacRDP Menu".
    mkdir -p "$MENU_APP/Contents/Resources"
    cp "$STAGE/Contents/Resources/AppIcon.icns" "$MENU_APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c 'Add :CFBundleIconFile string AppIcon' "$MENU_APP/Contents/Info.plist" \
        2>/dev/null || /usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile AppIcon' "$MENU_APP/Contents/Info.plist"
    echo "==> app icon: $(basename "$ICON_SRC")"
fi

# Ad-hoc ("-") and self-signed "macrdp-dev" don't use a secure timestamp;
# a real Developer ID must (notarization requires it).
if [ "$IDENTITY" = "-" ] || [ "$IDENTITY" = "macrdp-dev" ]; then TS="--timestamp=none"; else TS="--timestamp"; fi

# Optional: embed + activate the macrdp Camera CoreMediaIO system extension
# (camera redirection Phase 3). CAMERA_EXTENSION=1 builds the extension via
# packaging/make-camera-extension.sh, embeds it in Contents/Library/
# SystemExtensions/, and signs THIS controller with the system-extension.install
# entitlement + a provisioning profile so OSSystemExtensionRequest can activate it.
# Unset (the normal controller build) → no extension, no entitlements, unchanged.
CTRL_ENT_ARGS=()
CTRL_ENT_LABEL=""
if [ "${CAMERA_EXTENSION:-0}" = "1" ]; then
    [ "$IDENTITY" != "-" ] || echo "==> WARNING: ad-hoc camera-extension build won't activate (Developer ID + profiles needed)" >&2
    TEAM_ID="${TEAM_ID:-$(printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p')}"
    APP_GROUP="${APP_GROUP:-${TEAM_ID:-TEAMIDXXXX}.$BUNDLE_PREFIX.macrdp}"
    # Build + sign the extension bundle (its own entitlements/profile).
    OUT_DIR="$REPO_ROOT/target" TEAM_ID="${TEAM_ID:-}" APP_GROUP="$APP_GROUP" \
        CODESIGN_IDENTITY="$IDENTITY" BUNDLE_PREFIX="$BUNDLE_PREFIX" \
        "$REPO_ROOT/packaging/make-camera-extension.sh"
    # The extension bundle is named after its CFBundleIdentifier (required — see
    # make-camera-extension.sh); mirror that here.
    EXT_SRC="$REPO_ROOT/target/$BUNDLE_PREFIX.macrdp.controller.camera.systemextension"
    [ -d "$EXT_SRC" ] || { echo "extension not built at $EXT_SRC" >&2; exit 1; }
    mkdir -p "$STAGE/Contents/Library/SystemExtensions"
    cp -R "$EXT_SRC" "$STAGE/Contents/Library/SystemExtensions/"
    echo "==> embedded $(basename "$EXT_SRC")"
    # Controller entitlements: just system-extension.install (unsandboxed, no App
    # Group — the group lives only on the extension; see macrdp-controller.entitlements).
    CTRL_ENT_ARGS=(--entitlements "$REPO_ROOT/packaging/macrdp-controller.entitlements")
    CTRL_ENT_LABEL=", entitlements"
    # Embed the controller's own provisioning profile (system-extension capability).
    if [ -n "${PROVISION_PROFILE:-}" ]; then
        [ -f "$PROVISION_PROFILE" ] || { echo "PROVISION_PROFILE not found: $PROVISION_PROFILE" >&2; exit 1; }
        cp "$PROVISION_PROFILE" "$STAGE/Contents/embedded.provisionprofile"
        echo "==> embedded controller provisioning profile"
    elif [ "$IDENTITY" != "-" ]; then
        echo "==> WARNING: CAMERA_EXTENSION=1 without PROVISION_PROFILE — activation needs the controller profile" >&2
    fi
fi

echo "==> codesign (hardened runtime, ts: $TS$CTRL_ENT_LABEL)"
# Sign embedded helper bundle inside-out before sealing the outer Controller app.
codesign --force --options runtime "$TS" -s "$IDENTITY" "$MENU_APP/Contents/MacOS/macrdpmenu"
codesign --force --options runtime "$TS" -s "$IDENTITY" "$MENU_APP"
codesign --force --options runtime "$TS" ${CTRL_ENT_ARGS[@]+"${CTRL_ENT_ARGS[@]}"} -s "$IDENTITY" "$STAGE/Contents/MacOS/macrdptray"
# NOTE: no --deep on the sign — the embedded helpers / .systemextension are
# already signed with their OWN entitlements; a --deep re-sign would strip them.
# Signing the outer bundle seals the pre-signed nested bundles by reference.
codesign --force --options runtime "$TS" ${CTRL_ENT_ARGS[@]+"${CTRL_ENT_ARGS[@]}"} -s "$IDENTITY" "$STAGE"
codesign --verify --deep --strict "$STAGE"

# Optional notarization (NOTARIZE=1, real Developer ID + NOTARY_PROFILE).
if [ "${NOTARIZE:-0}" = "1" ]; then
    [ "$IDENTITY" != "-" ] || { echo "NOTARIZE=1 needs a real CODESIGN_IDENTITY (not ad-hoc)" >&2; exit 1; }
    "$REPO_ROOT/packaging/notarize.sh" "$STAGE"
fi

echo "==> installing to $APP_DIR/$APP_NAME"
if ! mkdir -p "$APP_DIR" 2>/dev/null || [ ! -w "$APP_DIR" ]; then
    echo "    $APP_DIR not writable — re-run with sudo or set APP_DIR=\$HOME/Applications" >&2
    exit 1
fi
rm -rf "$APP_DIR/$APP_NAME"
cp -R "$STAGE" "$APP_DIR/$APP_NAME"
codesign --verify --deep --strict "$APP_DIR/$APP_NAME"

echo
echo "Done. Installed: $APP_DIR/$APP_NAME"
echo "Launch it:  open \"$APP_DIR/$APP_NAME\"   (a display icon appears in the menu bar)"
echo "Note: install S MacRDP.app beside it; Start self-installs or repairs the LaunchAgent."
