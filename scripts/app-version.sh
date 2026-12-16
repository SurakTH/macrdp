#!/usr/bin/env bash
# Resolve the macrdp application version across packaging scripts and CI.
#
# Modes:
#   --short    Numeric dotted version for macOS bundle keys (e.g. 0.10.9.4)
#   --display  Human-facing version: 0.10.9.4 on release tags, or 0.10.9.4+<sha> on dev builds
#   --commit   7-char git short SHA (empty if not a git checkout)
set -euo pipefail

MODE="${1:---display}"
case "$MODE" in
  --short|--display|--commit) ;;
  *)
    echo "usage: $0 [--short|--display|--commit]" >&2
    exit 2
    ;;
esac

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [ -f "$REPO_ROOT/VERSION" ]; then
  BASE_VERSION="$(tr -d ' \t\r\n' < "$REPO_ROOT/VERSION")"
else
  BASE_VERSION=""
fi
if [ -z "$BASE_VERSION" ]; then
  BASE_VERSION="$(grep -m1 '^version' "$REPO_ROOT/Cargo.toml" | cut -d'"' -f2)"
fi
[ -n "$BASE_VERSION" ] || { echo "could not determine base version" >&2; exit 1; }

GIT_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short=7 HEAD 2>/dev/null || true)"

SHORT_VERSION="$BASE_VERSION"
DISPLAY_VERSION="$BASE_VERSION"
RESOLVED_RELEASE=0

if [ -n "${MACRDP_VERSION:-}" ]; then
  RAW="${MACRDP_VERSION#v}"
  if printf '%s\n' "$RAW" | grep -qE '^[0-9]+(\.[0-9]+)+([-.][0-9A-Za-z._-]+)?$'; then
    SHORT_VERSION="${RAW%%[-+]*}"
    DISPLAY_VERSION="$RAW"
    RESOLVED_RELEASE=1
  fi
fi

if [ "$RESOLVED_RELEASE" = "0" ]; then
  EXACT_TAG="$(git -C "$REPO_ROOT" describe --tags --exact-match HEAD 2>/dev/null || true)"
  if [ "$EXACT_TAG" = "v$BASE_VERSION" ] || [ "$EXACT_TAG" = "$BASE_VERSION" ]; then
    DISPLAY_VERSION="$BASE_VERSION"
  elif [ -n "$GIT_COMMIT" ]; then
    DISPLAY_VERSION="${BASE_VERSION}+${GIT_COMMIT}"
  else
    DISPLAY_VERSION="$BASE_VERSION"
  fi
fi

case "$MODE" in
  --short)   printf '%s\n' "$SHORT_VERSION" ;;
  --display) printf '%s\n' "$DISPLAY_VERSION" ;;
  --commit)  printf '%s\n' "$GIT_COMMIT" ;;
esac
