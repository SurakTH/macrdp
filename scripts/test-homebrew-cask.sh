#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RENDER="$PROJECT_DIR/packaging/render-homebrew-cask.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SAMPLE_SHA="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
CASK="$WORK/s-macrdp.rb"

bash "$RENDER" \
    --version "v0.10.9.5" \
    --tag "v0.10.9.5" \
    --sha256 "$SAMPLE_SHA" \
    --dmg-name "s-macrdp-v0.10.9.5-aarch64-apple-darwin.dmg" \
    --output "$CASK"

ruby -c "$CASK" >/dev/null

for expected in \
    'cask "s-macrdp" do' \
    'version "0.10.9.5"' \
    "sha256 \"$SAMPLE_SHA\"" \
    'url "https://github.com/SurakTH/macrdp/releases/download/v0.10.9.5/s-macrdp-v0.10.9.5-aarch64-apple-darwin.dmg"' \
    'depends_on macos: :sonoma' \
    'app "S MacRDP.app"' \
    'app "S MacRDP Controller.app"' \
    'uninstall launchctl: "io.github.surakth.macrdp"' \
    '"~/Library/Application Support/s-macrdp"'; do
    grep -Fq "$expected" "$CASK" || {
        echo "test-homebrew-cask: missing expected line: $expected" >&2
        exit 1
    }
done

if grep -Fq -- '--no-quarantine' "$CASK"; then
    echo "test-homebrew-cask: Cask must not recommend --no-quarantine" >&2
    exit 1
fi

if grep -Fq 'depends_on macos: ">=' "$CASK"; then
    echo "test-homebrew-cask: Cask must not use deprecated string comparison format for depends_on macos:" >&2
    exit 1
fi

if bash "$RENDER" \
    --version "0.10.9.5" \
    --tag "v0.10.9.5" \
    --sha256 "not-a-sha" \
    --dmg-name "s-macrdp-v0.10.9.5-aarch64-apple-darwin.dmg" \
    >/dev/null 2>&1; then
    echo "test-homebrew-cask: expected invalid sha256 to fail" >&2
    exit 1
fi

echo "homebrew cask renderer: all checks passed"
