#!/usr/bin/env bash
#
# Isolated end-to-end hardening smoke test for Phases 1–3.
# - Runs entirely in a temp directory on loopback (:3399) with no TCC grants,
#   no admin prompts, and zero writes to /Applications or LaunchAgents.
# - Verifies:
#   1. Release macrdp server startup, TLS key mode 0600 + no ACL, AF_UNIX
#      stats.sock (0600 in 0700 dir), collect-video-diagnostics.py snapshot,
#      and absence of legacy TCP loopback stats port 40245.
#   2. macrdphud & macrdpshield AF_UNIX sockets (0600), no legacy TCP 40243/40244,
#      resilience against oversized/malformed frames, and exit + unlink on parent death.
#   3. install-ifd-handler.sh strict IFD_VID/IFD_PID validation.
#   4. Isolated app bundle staging (S MacRDP.app & S MacRDP Controller.app) into
#      a temp APP_DIR: Info.plist lint, codesign --verify --deep --strict,
#      SystemConfiguration linkage on macrdp-mic.driver, and headless --print-paths.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PORT="${MACRDP_SMOKE_PORT:-3399}"
WORK="$(mktemp -d /tmp/macrdp-smoke.XXXXXX)"
SRV_PID=""
HUD_PID=""
SHIELD_PID=""
DUMMY_PARENT=""

cleanup() {
    for p in "$SRV_PID" "$HUD_PID" "$SHIELD_PID" "$DUMMY_PARENT"; do
        if [[ -n "$p" ]]; then
            kill "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$WORK"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "PASS: $*"
}

BIN="$REPO/target/release/macrdp"
[[ -x "$BIN" ]] || fail "missing $BIN — run cargo build --release first"

# ---------------------------------------------------------------------------
# 1. Server startup, TLS key permissions, AF_UNIX stats.sock, no TCP 40245
# ---------------------------------------------------------------------------
echo "==> [1/4] Testing macrdp server TLS + AF_UNIX stats.sock"
SOCK_DIR="$WORK/sock"
STATS_SOCK="$SOCK_DIR/stats.sock"
CERT_DIR="$WORK/certs"
LOG_DIR="$WORK/logs"
AUDIT_FILE="$WORK/audit.jsonl"
SRV_LOG="$WORK/macrdp.log"

MACRDP_HEALTHCHECK=0 MACRDP_STATS_SOCKET="$STATS_SOCK" "$BIN" \
    --bind "127.0.0.1:$PORT" --skip-auth --allow-sleep \
    --username "smoketest" --password "smoke-secret" \
    --stats-endpoint --cert-dir "$CERT_DIR" --log-dir "$LOG_DIR" --audit-file "$AUDIT_FILE" \
    >"$SRV_LOG" 2>&1 &
SRV_PID=$!

TCC_BLOCKED=0
for _ in $(seq 1 40); do
    if nc -z 127.0.0.1 "$PORT" 2>/dev/null && [[ -S "$STATS_SOCK" ]]; then
        break
    fi
    if [[ -f "$LOG_DIR/s-macrdp.log" ]] && grep -q "Screen Recording permission NOT granted" "$LOG_DIR/s-macrdp.log"; then
        TCC_BLOCKED=1
        break
    fi
    kill -0 "$SRV_PID" 2>/dev/null || { cat "$SRV_LOG" "$LOG_DIR/s-macrdp.log" 2>/dev/null || true; fail "macrdp exited early"; }
    sleep 0.25
done

if [[ "$TCC_BLOCKED" == "1" ]]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
    SRV_PID=""
    if [[ "${MACRDP_REQUIRE_TCC:-0}" == "1" ]]; then
        fail "Screen Recording TCC not granted to current terminal (MACRDP_REQUIRE_TCC=1)"
    fi
    echo "SKIP: [1/4] macrdp live startup requires Screen Recording TCC in this terminal (re-run in an authorized Terminal with MACRDP_REQUIRE_TCC=1)"
else
    nc -z 127.0.0.1 "$PORT" 2>/dev/null || { cat "$SRV_LOG" "$LOG_DIR/s-macrdp.log" 2>/dev/null || true; fail "macrdp did not bind 127.0.0.1:$PORT"; }
    [[ -S "$STATS_SOCK" ]] || { cat "$SRV_LOG" "$LOG_DIR/s-macrdp.log" 2>/dev/null || true; fail "stats.sock not created at $STATS_SOCK"; }

    SOCK_DIR_MODE="$(stat -f '%Lp' "$SOCK_DIR")"
    SOCK_MODE="$(stat -f '%Lp' "$STATS_SOCK")"
    [[ "$SOCK_DIR_MODE" == "700" ]] || fail "stats parent dir mode is $SOCK_DIR_MODE, expected 700"
    [[ "$SOCK_MODE" == "600" ]] || fail "stats.sock mode is $SOCK_MODE, expected 600"
    pass "stats.sock mode 0600 inside 0700 parent dir"

    if lsof -nP -a -p "$SRV_PID" -iTCP:40245 -sTCP:LISTEN >/dev/null 2>&1; then
        fail "legacy TCP stats port 40245 is still listening"
    fi
    pass "legacy TCP port 40245 is NOT listening"

    KEY_FILE="$CERT_DIR/key.pem"
    [[ -f "$KEY_FILE" ]] || fail "TLS key not generated at $KEY_FILE"
    KEY_MODE="$(stat -f '%Lp' "$KEY_FILE")"
    [[ "$KEY_MODE" == "600" ]] || fail "TLS key mode is $KEY_MODE, expected 600"
    if ls -le "$KEY_FILE" | grep -q '^ 0:'; then
        fail "TLS key has unexpected extended ACL"
    fi
    pass "TLS private key mode 0600 with no extended ACL"

    DIAG_OUT="$WORK/diag.jsonl"
    python3 "$REPO/scripts/collect-video-diagnostics.py" --socket "$STATS_SOCK" --seconds 2 --output "$DIAG_OUT"
    [[ -s "$DIAG_OUT" ]] || fail "collect-video-diagnostics.py produced empty output"
    pass "collect-video-diagnostics.py read live JSON snapshots over AF_UNIX stats.sock"

    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
    SRV_PID=""
    if [[ -e "$STATS_SOCK" ]]; then
        fail "stats.sock was not cleaned up on SIGTERM shutdown"
    fi
    pass "stats.sock cleaned up cleanly on server shutdown"
fi

# ---------------------------------------------------------------------------
# 2. Helper IPC: macrdphud & macrdpshield AF_UNIX + malformed frame handling
# ---------------------------------------------------------------------------
echo "==> [2/4] Testing macrdphud & macrdpshield AF_UNIX IPC hardening"
( cd "$REPO/gui" && swift build -c release --product macrdphud >/dev/null && swift build -c release --product macrdpshield >/dev/null )
HUD_BIN="$REPO/gui/.build/release/macrdphud"
SHIELD_BIN="$REPO/gui/.build/release/macrdpshield"
[[ -x "$HUD_BIN" && -x "$SHIELD_BIN" ]] || fail "helper release binaries missing"

HELPER_DIR="$WORK/helpers"
mkdir -m 700 "$HELPER_DIR"
HUD_SOCK="$HELPER_DIR/hud.sock"
SHIELD_SOCK="$HELPER_DIR/shield.sock"

# Spawn dummy parent sleep process to verify parent-death exit + unlink.
sleep 300 &
DUMMY_PARENT=$!

MACRDP_HUD_SOCKET="$HUD_SOCK" MACRDP_HUD_PARENT="$DUMMY_PARENT" "$HUD_BIN" >"$WORK/hud.log" 2>&1 &
HUD_PID=$!
MACRDP_SHIELD_SOCKET="$SHIELD_SOCK" MACRDP_SHIELD_PARENT="$DUMMY_PARENT" "$SHIELD_BIN" >"$WORK/shield.log" 2>&1 &
SHIELD_PID=$!

for _ in $(seq 1 40); do
    [[ -S "$HUD_SOCK" && -S "$SHIELD_SOCK" ]] && break
    sleep 0.1
done
[[ -S "$HUD_SOCK" ]] || { cat "$WORK/hud.log"; fail "macrdphud did not bind $HUD_SOCK"; }
[[ -S "$SHIELD_SOCK" ]] || { cat "$WORK/shield.log"; fail "macrdpshield did not bind $SHIELD_SOCK"; }

[[ "$(stat -f '%Lp' "$HUD_SOCK")" == "600" ]] || fail "hud.sock is not 0600"
[[ "$(stat -f '%Lp' "$SHIELD_SOCK")" == "600" ]] || fail "shield.sock is not 0600"
if lsof -nP -a -p "$HUD_PID" -iTCP:40243 -sTCP:LISTEN >/dev/null 2>&1; then
    fail "macrdphud still listening on legacy TCP 40243"
fi
if lsof -nP -a -p "$SHIELD_PID" -iTCP:40244 -sTCP:LISTEN >/dev/null 2>&1; then
    fail "macrdpshield still listening on legacy TCP 40244"
fi
pass "macrdphud & macrdpshield bind 0600 AF_UNIX sockets (no TCP 40243/40244)"

python3 - "$HUD_SOCK" "$SHIELD_SOCK" <<'PY'
import socket, struct, sys

hud_sock, shield_sock = sys.argv[1], sys.argv[2]

# Oversized SHOW count (999 > MAX_HUD_APPS=128) must be rejected without crashing macrdphud.
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(2)
    s.connect(hud_sock)
    s.sendall(struct.pack(">BIHH", 1, 0, 0, 999))
# Follow-up valid HIDE (opcode 3) proves helper is still alive and serving.
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(2)
    s.connect(hud_sock)
    s.sendall(b"\x03")

# Oversized exclude_count (99 > 32) must be rejected without crashing macrdpshield.
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(2)
    s.connect(shield_sock)
    s.sendall(struct.pack(">BH", 1, 99))
# Follow-up valid HIDE (opcode 3) must return the 3-byte ack [0, 0, 0].
with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
    s.settimeout(2)
    s.connect(shield_sock)
    s.sendall(b"\x03")
    reply = s.recv(3)
    assert reply == b"\x00\x00\x00", f"unexpected shield HIDE reply: {reply!r}"
PY
kill -0 "$HUD_PID" 2>/dev/null || fail "macrdphud crashed on oversized frame"
kill -0 "$SHIELD_PID" 2>/dev/null || fail "macrdpshield crashed on oversized frame"
pass "macrdphud & macrdpshield reject oversized frames and remain healthy"

kill "$DUMMY_PARENT" 2>/dev/null || true
wait "$DUMMY_PARENT" 2>/dev/null || true
DUMMY_PARENT=""
for _ in $(seq 1 40); do
    if ! kill -0 "$HUD_PID" 2>/dev/null && ! kill -0 "$SHIELD_PID" 2>/dev/null; then
        break
    fi
    sleep 0.2
done
! kill -0 "$HUD_PID" 2>/dev/null || fail "macrdphud did not exit after parent death"
! kill -0 "$SHIELD_PID" 2>/dev/null || fail "macrdpshield did not exit after parent death"
HUD_PID=""
SHIELD_PID=""
[[ ! -e "$HUD_SOCK" && ! -e "$SHIELD_SOCK" ]] || fail "helper sockets left behind after parent death"
pass "helpers exited and unlinked sockets on parent death"

# ---------------------------------------------------------------------------
# 3. Installer input validation (no admin prompt triggered)
# ---------------------------------------------------------------------------
echo "==> [3/4] Testing installer script validation and syntax"
bash -n "$REPO/packaging/install-audio-plugin.sh" "$REPO/packaging/install-ifd-handler.sh" \
    "$REPO/packaging/install-launchagent.sh" "$REPO/scripts/store-keychain-password.sh" \
    || fail "installer/keychain script syntax error"
if IFD_VID='0x1234;id' "$REPO/packaging/install-ifd-handler.sh" >/dev/null 2>&1; then
    fail "install-ifd-handler.sh accepted invalid IFD_VID"
fi
if IFD_PID='nothex' "$REPO/packaging/install-ifd-handler.sh" >/dev/null 2>&1; then
    fail "install-ifd-handler.sh accepted invalid IFD_PID"
fi
if "$REPO/scripts/store-keychain-password.sh" >/dev/null 2>&1; then
    fail "store-keychain-password.sh accepted missing arguments"
fi
pass "installer scripts pass syntax check and reject malformed input before admin prompt"

# ---------------------------------------------------------------------------
# 4. Isolated app bundle staging (NEVER touches /Applications)
# ---------------------------------------------------------------------------
echo "==> [4/4] Staging S MacRDP.app & S MacRDP Controller.app into temp APP_DIR"
APP_OUT="$WORK/Apps"
mkdir -p "$APP_OUT"

APP_DIR="$APP_OUT" SKIP_BUILD=1 CODESIGN_IDENTITY="-" "$REPO/packaging/make-app.sh" >/dev/null
APP_DIR="$APP_OUT" CODESIGN_IDENTITY="-" "$REPO/gui/make-tray-app.sh" >/dev/null

SERVER_APP="$APP_OUT/S MacRDP.app"
CTRL_APP="$APP_OUT/S MacRDP Controller.app"
[[ -d "$SERVER_APP" && -d "$CTRL_APP" ]] || fail "staged app bundles missing"

for plist in \
    "$SERVER_APP/Contents/Info.plist" \
    "$SERVER_APP/Contents/Resources/ifd-macrdp.bundle/Contents/Info.plist" \
    "$SERVER_APP/Contents/Resources/macrdp-mic.driver/Contents/Info.plist" \
    "$CTRL_APP/Contents/Info.plist" \
    "$CTRL_APP/Contents/Helpers/S MacRDP Menu.app/Contents/Info.plist"; do
    plutil -lint "$plist" >/dev/null || fail "invalid plist: $plist"
done
pass "all staged Info.plist files passed plutil -lint"

codesign --verify --deep --strict "$SERVER_APP" || fail "S MacRDP.app signature verification failed"
codesign --verify --deep --strict "$CTRL_APP" || fail "S MacRDP Controller.app signature verification failed"
pass "both staged app bundles passed codesign --verify --deep --strict"

MIC_PLIST="$SERVER_APP/Contents/Resources/macrdp-mic.driver/Contents/Info.plist"
MIC_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$MIC_PLIST")"
[[ "$MIC_BUNDLE_ID" == "io.github.surakth.macrdp.mic" ]] || fail "unexpected macrdp-mic.driver CFBundleIdentifier: $MIC_BUNDLE_ID"
pass "macrdp-mic.driver CFBundleIdentifier is $MIC_BUNDLE_ID"

MIC_BIN="$SERVER_APP/Contents/Resources/macrdp-mic.driver/Contents/MacOS/macrdp-mic"
otool -L "$MIC_BIN" | grep -q "SystemConfiguration.framework" || fail "macrdp-mic.driver missing SystemConfiguration linkage"
pass "macrdp-mic.driver links SystemConfiguration.framework"

PATHS_OUT="$("$CTRL_APP/Contents/MacOS/macrdptray" --print-paths)"
echo "$PATHS_OUT" | grep -q "server app: $SERVER_APP" || {
    echo "$PATHS_OUT"
    fail "staged controller --print-paths did not locate sibling S MacRDP.app"
}
pass "staged S MacRDP Controller.app --print-paths located sibling S MacRDP.app"

echo ""
echo "ALL HARDENING SMOKE CHECKS PASSED"
