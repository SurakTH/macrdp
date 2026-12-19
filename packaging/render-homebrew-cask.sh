#!/usr/bin/env bash
# Render the Homebrew Cask definition for S' MacRDP (SurakTH/macrdp self-tap, Casks/s-macrdp.rb).
#
# Usage:
#   packaging/render-homebrew-cask.sh \
#     --version 0.10.9.5 \
#     --tag v0.10.9.5 \
#     --sha256 <64-hex> \
#     --dmg-name s-macrdp-v0.10.9.5-aarch64-apple-darwin.dmg \
#     [--output out/s-macrdp.rb]
set -euo pipefail

VERSION=""
TAG=""
SHA256=""
DMG_NAME=""
OUTPUT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:-}"; shift 2 ;;
        --tag) TAG="${2:-}"; shift 2 ;;
        --sha256) SHA256="${2:-}"; shift 2 ;;
        --dmg-name) DMG_NAME="${2:-}"; shift 2 ;;
        --output) OUTPUT="${2:-}"; shift 2 ;;
        -h|--help)
            sed -n '2,10p' "$0"
            exit 0
            ;;
        *)
            echo "render-homebrew-cask: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

VERSION="${VERSION#v}"
[ -n "$VERSION" ] || { echo "render-homebrew-cask: --version is required" >&2; exit 2; }
[ -n "$TAG" ] || { echo "render-homebrew-cask: --tag is required" >&2; exit 2; }
[ -n "$DMG_NAME" ] || { echo "render-homebrew-cask: --dmg-name is required" >&2; exit 2; }

if ! printf '%s' "$SHA256" | grep -qE '^[0-9a-f]{64}$'; then
    echo "render-homebrew-cask: --sha256 must be 64 lowercase hex characters" >&2
    exit 2
fi

if ! printf '%s' "$VERSION" | grep -qE '^[0-9A-Za-z._+-]+$'; then
    echo "render-homebrew-cask: --version contains invalid characters: $VERSION" >&2
    exit 2
fi

if ! printf '%s' "$TAG" | grep -qE '^[0-9A-Za-z._+-]+$'; then
    echo "render-homebrew-cask: --tag contains invalid characters: $TAG" >&2
    exit 2
fi

if ! printf '%s' "$DMG_NAME" | grep -qE '^[0-9A-Za-z._+-]+$'; then
    echo "render-homebrew-cask: --dmg-name contains invalid characters: $DMG_NAME" >&2
    exit 2
fi

render() {
    cat <<RUBY
cask "s-macrdp" do
  version "$VERSION"
  sha256 "$SHA256"

  url "https://github.com/SurakTH/macrdp/releases/download/$TAG/$DMG_NAME"
  name "S' MacRDP"
  desc "Native RDP server for macOS with experimental H.265 (HEVC) and performance presets"
  homepage "https://github.com/SurakTH/macrdp"

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "S MacRDP.app"
  app "S MacRDP Controller.app"

  uninstall launchctl: "io.github.surakth.macrdp"

  zap trash: [
    "~/Library/Application Support/s-macrdp",
    "~/Library/LaunchAgents/io.github.surakth.macrdp.plist",
    "~/Library/Logs/s-macrdp-audit.log*",
    "~/Library/Logs/s-macrdp.err.log",
    "~/Library/Logs/s-macrdp.log*",
  ]

  caveats <<~EOS
    S' MacRDP community CI builds are ad-hoc signed (not Apple notarized).
    On first launch, if macOS Gatekeeper asks to confirm opening the apps,
    right-click S MacRDP.app and S MacRDP Controller.app in /Applications
    and choose Open (or allow them in System Settings -> Privacy & Security).

    Grant Screen & System Audio Recording and Accessibility permissions to
    S MacRDP.app in System Settings -> Privacy & Security, then restart the
    server from S' MacRDP Controller.

    Side-by-side coexistence: S' MacRDP uses separate app bundles, config
    (~/Library/Application Support/s-macrdp), logs, and Keychain service
    ("s-macrdp") from upstream macrdp. Both default to port 3390; change
    the port in the Controller if you want to run both at the same time.
  EOS
end
RUBY
}

if [ -n "$OUTPUT" ]; then
    mkdir -p "$(dirname "$OUTPUT")"
    render > "$OUTPUT"
else
    render
fi
