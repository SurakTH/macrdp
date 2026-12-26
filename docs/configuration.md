# Configuration & CLI reference

Every flag macrdp accepts, the auth-hardening environment variables, headless
mode, and a set of ready-to-run examples. For the LaunchAgent / `config.env`
packaging side, see [../packaging/README.md](../packaging/README.md).

## Full flag reference

```
--bind 0.0.0.0:3390       Listen address (3390 by default; 3389 needs root)
--username NAME           Defaults to $USER
--password PASS           Skip the interactive prompt (visible in `ps`)
--password-file PATH      Read the password from a file (mode 600, owned by
                          you, no ACL; otherwise refused). Not visible in `ps`.
                          One trailing newline is stripped. Config key
                          PASSWORD_FILE (set USE_KEYCHAIN=0 with it; a
                          config.env made by the menu-bar app has
                          USE_KEYCHAIN=1, so change it to 0)
--skip-auth               Bypass PAM (testing only)
--keychain                Read password from macOS Keychain (service=s-macrdp)
--allow-ip IP[,IP...]     Only accept clients with an exact IPv4/IPv6 address in
                          this allowlist. Use commas or repeat the flag for more
                          than one address. Other addresses are rejected before
                          authentication; loopback (127.0.0.1/::1) is always
                          allowed. Exact addresses only (no CIDR ranges).
-v, --verbose             Show all the noisy logs the default filter hides
--allow-sleep             Let the Mac sleep / auto-lock normally (default
                          is to spawn `caffeinate` so an idle Mac doesn't
                          drop the connection mid-session)
--width / --height        Override autodetected display size
--hidpi                   Capture the primary display at backing (Retina) pixel
                          resolution instead of logical points (e.g. 3024×1964
                          vs 1512×982) for crisp native pixels. ~4× the pixels;
                          best with --enable-h264. Ignored with --width/--height
                          or --virtual-display. See [video.md](video.md). macOS-only.
--no-client-resolution    Serve the Mac's native size instead of adopting the
                          resolution the client requests at connect. By default,
                          when mirroring without --width/--height/--hidpi/
                          --virtual-display, macrdp serves exactly what the client
                          asks for (so mstsc presents 1:1, no client-side rescale).
                          Pass this to serve native and let the client scale.
--stretch                 On the auto-size path, stretch the Mac screen to fill
                          the client frame. By default, when the client's
                          resolution has a different aspect ratio than the Mac,
                          macrdp preserves the Mac's aspect ratio with black bars
                          (letterbox/pillarbox) and maps mouse input into the
                          centered picture. Pass this for the old fill-and-distort
                          behavior. No effect with --width/--height or at a
                          matching aspect ratio. See [video.md](video.md).
--max-client-size WxH     Cap the resolution a client can request on the
                          auto-adopt path (e.g. 2560x1440). A request above the
                          cap is clamped per-dimension and the session is served
                          at the clamped size. Defense-in-depth resource bound:
                          without it an authenticated client can request up to
                          the protocol maximum 8192x8192 — a ~256 MB framebuffer
                          per frame. Each dimension must be in [200, 8192]. No
                          effect with --no-client-resolution or an explicit
                          --width/--height/--hidpi/--virtual-display (those pin
                          the size). Config key: MAX_CLIENT_SIZE.
--unminimize-on-switch    On Cmd+Tab, un-minimize the target app's window (bring
                          it back from the Dock) instead of just activating the
                          app. Off by default (matches native macOS, which leaves
                          a minimized window minimized). macOS-only.
--alt-tab-switch          Also accept Option+Tab (Alt+Tab from the client) as an
                          app-switch trigger, in addition to Cmd+Tab. Off by
                          default. For clients/configs that forward Alt+Tab but
                          gate Win+Tab (e.g. mstsc's "Apply Windows key
                          combinations" when windowed). Option+Shift+Tab cycles
                          backward. macOS-only.
--alt-backtick-switch     Also accept Option+` (Alt+` from the client) as a
                          window-cycle trigger for the current app, in addition
                          to Cmd+`. Off by default. The Option+Tab analogue of
                          --alt-tab-switch, for clients that forward Alt+` but
                          gate Win-key combos. Option+Shift+` cycles backward.
                          macOS-only.
--alt-q-quit              Deliver Option+Q (Alt+Q from the client) as Cmd+Q, so
                          a Windows client can quit the focused app without the
                          Windows key. Off by default (Option+Q then reaches
                          apps as a normal key). Plain Option only —
                          Option+Shift+Q is NOT sent as Cmd+Shift+Q (log out).
                          macOS-only.
--alt-space-spotlight     Also accept Option+Space (Alt+Space from the client)
                          as the Spotlight trigger, in addition to Cmd+Space.
                          Off by default. For macOS clients, whose own Spotlight
                          takes Cmd+Space first. macOS-only.
--app-switcher-hud        Show a visual app-switcher overlay (icon row, like
                          macOS's native Cmd+Tab) on the remote during Cmd+Tab /
                          Option+Tab. Off by default. macrdp spawns a small helper
                          that draws a real on-screen panel, which ScreenCaptureKit
                          captures — so the client sees it. The switch behaves the
                          same with or without it. macOS-only.
--map-ctrl-to-cmd         Remap Windows editing shortcuts from Ctrl to Cmd so
                          Windows muscle memory works on macOS: Ctrl+C/V/X/A/Z/S/
                          F/N/T/W/O/P/R/G (and Shift variants, e.g. Ctrl+Shift+Z =
                          redo) fire as the Cmd equivalent. Off by default (then
                          Ctrl reaches remote apps unchanged, so macOS shortcuts
                          need the client's Win/Super key). Cmd+Q is never produced
                          (Q excluded); nav keys untouched. Always suppressed when a
                          terminal is frontmost so Ctrl+C stays SIGINT. macOS-only.
--no-remap-apps LIST      Comma-separated bundle ids where --map-ctrl-to-cmd is
                          suppressed, on top of the built-in terminal list. For
                          apps with an embedded terminal that can't be auto-detected
                          (front app is the IDE, not a TTY), e.g.
                          --no-remap-apps com.microsoft.VSCode. macOS-only.
--reverse-scroll          Reverse the mouse-wheel direction (vertical and
                          horizontal) for the remote session. For a Mac with
                          natural scrolling on: macOS applies it to macrdp's
                          scroll events too, and a local tool that un-reverses
                          the physical wheel (LinearMouse etc.) doesn't see
                          them. Off by default. macOS-only.
--keyboard-layout SPEC    Force a keyboard layout for non-US clients instead of
                          auto-detecting it from the client. By default the
                          layout is auto-detected from the client's announced
                          KLID (US/unknown keep the positional keycode path);
                          pass a name (`french`, `de`, `azerty`), a Windows KLID
                          (`0x040C`), or a macOS input-source id to force one, or
                          `none` to disable translation. Keys are translated via
                          UCKeyTranslate and posted as Unicode; the Mac's own
                          input source is untouched. macOS-only.
--fps N                   Frame rate cap (default 15, or 60 with --enable-h264
                          — see [video.md](video.md) for why H.264 wants the higher rate)
--enable-h264             Stream the display as H.264 over EGFX (AVC420),
                          hardware-encoded via VideoToolbox, instead of legacy
                          bitmaps. Falls back to legacy automatically for
                          clients that don't negotiate H.264. See [video.md](video.md).
--avc444                  Prefer dual-view H.264 4:4:4 (requires
                          --enable-h264 and a positive RDPGFX V10+ AVC
                          capability). AVC420-only clients automatically use
                          the normal single-stream path. Heavier than AVC420;
                          use `./start.sh avc444` for the tuned preset. Config
                          key: AVC444=1 (with ENABLE_H264=1).
--bitrate N               Target H.264 bitrate in Mbps (default 6; only with
                          --enable-h264). Raise it (8–12) for sharper detail if
                          you have bandwidth headroom. With --adaptive-bitrate it
                          is the ceiling, not a fixed target. Config key: BITRATE
                          (the menu-bar controller's Video tab sets it).
--keyframe-interval SECS  H.264 periodic keyframe (IDR) interval in seconds
                          (default 2; only with --enable-h264). Safety net for
                          transient decode glitches; fractional values OK.
--keyframe-on-change      Force on-change H.264 keyframes (OFF by default; only
                          with --enable-h264): an IDR on large changes (window-
                          to-front, scroll, app launch) and briefly after a click.
                          The periodic interval + flush-burst already cover this,
                          so enable it only if big updates lag. See [video.md](video.md).
--flush-frames N          Trailing pictures at frame cadence after each change,
                          and again after the 100 ms quiet-period IDR (default 4;
                          only with --enable-h264). Helps drain presentation
                          buffering without waiting for quiet first. 0 disables
                          both bursts. See [video.md](video.md).
--flush-interval-ms N     Experimental trailing-picture/retry interval, 8–1000 ms.
                          Default unset: use the capture frame interval. Does not
                          change capture FPS, frame budget, or the quiet IDR delay.
                          Config key: FLUSH_INTERVAL_MS (empty restores stable cadence).
                          Faster typing may come with transient image artifacts.
--enable-aac              Compress system audio as AAC-LC over RDPSND
                          (WAVE_FORMAT_AAC_MS) instead of raw PCM — ~11x less
                          audio bandwidth. Clients that don't decode AAC fall
                          back to PCM automatically. Off by default (adds
                          ~40–50 ms latency). macOS-only. See [audio.md](audio.md).
--aac-bitrate BPS         AAC target bitrate in bits/sec (default 128000; only
                          with --enable-aac). 96000 saves the most bandwidth,
                          192000 is near-transparent.
--no-lazy-paste           Opt out of lazy Windows→Mac file paste (default ON).
                          With lazy, temp files are pre-sized but empty when the
                          copy lands and stream bytes only on Cmd-V, with macOS's
                          native "Preparing to paste" progress dialog. Pass this
                          to fall back to the eager path (downloads everything
                          on copy, auto-fires Cmd-V into Finder when done).
                          See [file-copy.md](file-copy.md).
--no-rich-clipboard       Copy plain text and images only. By default formatted
                          text also crosses the clipboard in both directions
                          (Word, Outlook or a browser <-> Mail, Notes, Pages),
                          at the cost of fetching the formatted version as well
                          on every Windows copy. Config key: RICH_CLIPBOARD=0.
--enable-drive-redirection  Let the connecting client redirect its local
                          drive(s) (mstsc: Local Resources → Drives; FreeRDP:
                          /drive:NAME,PATH); the Mac mounts each as a real
                          read-write volume in Finder (in-process NFS + built-in
                          mount_nfs, no root/kext/FUSE). Off by default. See
                          [drive-redirection.md](drive-redirection.md). macOS-only.
--enable-smartcard-redirection  Let the connecting client redirect its
                          smart-card reader (mstsc: Local Resources → More →
                          Smart cards; FreeRDP: /smartcard) so macOS apps can use
                          the card through it (MS-RDPESC). Off by default.
                          Requires installing the PC/SC IFD handler once + a USB
                          trigger device — see [smart-card-redirection.md](smart-card-redirection.md).
                          macOS-only.
--enable-usb-redirection  EXPERIMENTAL. Let the connecting client redirect a
                          physical USB device; macrdp presents it as a REAL local
                          device — e.g. a redirected flash drive mounts in Finder.
                          Off by default. The client must opt in too. mstsc gates
                          this behind Group Policy: enable "Allow RDP redirection of
                          other supported RemoteFX USB devices from this computer"
                          (Computer Config → Admin Templates → Windows Components →
                          Remote Desktop Services → Remote Desktop Connection Client →
                          RemoteFX USB Device Redirection) and reboot — only then does
                          the device show under Local Resources → More → USB. FreeRDP:
                          /usb:... (no policy needed). Generic USB redirection
                          (MS-RDPEUSB) via a user-space virtual USB host controller,
                          so it needs the entitled signed+provisioned build (a plain
                          build no-ops). Mass storage is verified; other device
                          classes are untested. macOS-only. See
                          [usb-redirection-feasibility.md](usb-redirection-feasibility.md).
--enable-camera-redirection  Let the connecting client redirect its WEBCAM; macrdp
                          presents it as a REAL macOS camera — "macrdp Camera"
                          appears in Photo Booth / Zoom / FaceTime / Teams showing
                          the client's live video. Off by default (and the default
                          runtime path is byte-identical when off). **For a webcam,
                          use this rather than --enable-usb-redirection** — mstsc
                          routes webcams over this channel (MS-RDPECAM) and refuses
                          the raw-USB reads the USB path would need.
                          The client must opt in too: mstsc = Local Resources → More
                          → "Video capturing devices", ticked BEFORE connecting.
                          REQUIRES the "macrdp Camera" system extension to be
                          installed + activated ONCE — it ships inside
                          macrdp Controller.app; open the controller and choose
                          "Enable macrdp Camera…", then approve it in System Settings
                          → General → Login Items & Extensions → Camera Extensions.
                          That needs the signed + notarized build (the entitlement is
                          self-serviceable — no Apple approval). Without the
                          extension macrdp still negotiates and decodes; it just has
                          no camera to feed. Pipeline: H.264 over the RDCamera DVC →
                          VideoToolbox decode → CoreMediaIO sink (zero-copy).
                          For debugging, `CAMERA_DUMP=1` in config.env (env
                          `MACRDP_CAMERA_DUMP=1`) additionally writes the raw H.264
                          stream (~10 MiB cap) + the first few decoded frames as PNG
                          to $TMPDIR and logs average luma; off by default.
                          macOS-only. See
                          [camera-extension-setup.md](camera-extension-setup.md).
--enable-microphone-redirection  EXPERIMENTAL. Let the connecting client redirect
                          its MICROPHONE; macrdp presents it as a real macOS input
                          device — "macrdp Microphone" appears in System Settings →
                          Sound → Input and in Zoom / FaceTime / QuickTime / Teams,
                          carrying the client's live audio. Off by default (and the
                          default runtime path is byte-identical when off).
                          The client must opt in too: mstsc = Local Resources →
                          Remote audio → Settings → "Record from this computer";
                          FreeRDP = /microphone.
                          REQUIRES the "macrdp Microphone" driver to be installed
                          ONCE — S MacRDP.app bundles it; open the controller →
                          Settings → Redirection → Microphone → "Install macrdp
                          Microphone…" (one admin prompt; Core Audio restarts,
                          briefly interrupting sound). The same place updates or
                          removes it. Without the driver macrdp still receives the
                          audio; it just has no device to feed.
                          Privacy: other user accounts on this Mac can listen to the
                          mic while a session is streaming (they cannot inject
                          audio, and nothing is kept after the session ends).
                          44.1 kHz only for now (16-bit PCM) — mstsc offers it; a
                          client that can't gets no mic (macrdp logs why).
                          For debugging, `MIC_DUMP=1` in config.env (env
                          `MACRDP_MIC_DUMP=1`) writes the received audio to a WAV
                          file under $TMPDIR instead of feeding the device.
                          macOS-only.
--no-mute-on-minimize     Opt out of muting audio while the client window is
                          minimized (default ON). When the client sends the
                          standard `SuppressOutput` PDU on minimize, the server
                          stops emitting Wave PDUs so the client's audio queue
                          drains naturally; on refocus, audio resumes in sync
                          with the freshly IDR'd video. Pass this to keep audio
                          flowing through a minimize (preserves "minimized
                          YouTube keeps playing on the Mac speakers") at the
                          cost of accepting that drift on refocus. See [audio.md](audio.md).
--cert-dir PATH           Persisted self-signed TLS cert (default ~/Library/Application Support/s-macrdp)
--cert PATH / --key PATH  Operator-supplied TLS cert + key (PEM) — serve a real CA / ACME /
                          Let's Encrypt cert instead of self-signed. Both required; no
                          silent self-sign fallback. Config: TLS_CERT / TLS_KEY.
--log-dir PATH            Directory for the rotating log file (macrdp.log + N
                          logrotate-style archives). Defaults to ~/Library/Logs when
                          headless (e.g. under the LaunchAgent), or stdout when
                          interactive. Size-bounded; see MACRDP_LOG_MAX_BYTES /
                          MACRDP_LOG_MAX_FILES below. Config: LOG_DIR.
--audit-file PATH         Additionally write the security audit events (connection
                          accept/reject/auth/disconnect) to PATH as JSON lines for a
                          SIEM/SOC log collector. OFF by default; audit lines still
                          appear in macrdp.log. Self-rotating. MACRDP_AUDIT_JSON=1
                          enables it at the default <log-dir>/macrdp-audit.log.
                          Config: AUDIT_FILE. See docs/siem-forwarding.md.
--virtual-display         Serve a headless virtual display at --width × --height
                          instead of mirroring the primary panel — local screen
                          stays untouched. Requires --width and --height.
--make-primary            Promote the virtual display to system primary (the one
                          with the menu bar). Only valid with --virtual-display.
--detach-primary          Cover physical displays and move app windows to the
                          virtual display while a client is connected. Restores
                          the local workspace on disconnect.
--capture-primary         Alternative to --detach-primary: exclusive
                          CGDisplayCapture of every physical display, then
                          gamma-clamp to black. Panels stay backlit but render
                          solid black. Mutually exclusive with
                          --detach-primary. Only with --virtual-display.
                          ⚠ SECURITY: while this is engaged the Mac CANNOT BE
                          LOCKED — Apple menu > Lock Screen silently does nothing
                          (loginwindow can't draw onto a CGDisplayCaptured
                          display). The black panel is gamma trickery, not a lock,
                          and reverts to a live unlocked desktop if macrdp exits.
                          Treat the machine as physically unsecured while a
                          session is engaged. Experimentally confirmed; see
                          known-quirks.md.
--enable-udp-multitransport  Opt-in. Offer RDP UDP multitransport
                          (MS-RDPEMT over reliable RDPEUDP) and bind a UDP
                          listener on the same address/port as TCP. On its own,
                          EGFX still rides TCP (a proven safe spike) — add
                          --udp-migrate-egfx to move the video. Input/audio/
                          clipboard always ride TCP. As far as is known, the
                          first OSS RDP *server* with a working UDP data path.
                          Off by default.
--udp-migrate-egfx        EXPERIMENTAL, opt-in (needs --enable-udp-multitransport).
                          Migrate the H.264/EGFX video channel onto the reliable
                          UDP tunnel via MS-RDPEDYC Soft-Sync (verified on mstsc).
                          Clean-link optimal: the reliable tunnel is an ordered
                          stream, so under packet loss it head-of-line-blocks
                          like TCP — but an auto-recovery watchdog de-migrates
                          EGFX back to TCP on a wedge (no more freeze-until-
                          reconnect; audio always rode TCP). Off by default.
--adaptive-bitrate        Opt-in. Congestion-responsive H.264 rate control on
                          both the UDP tunnel and the TCP path (only with
                          --enable-h264): an AIMD controller reads the client's
                          frame-ack lag (EWMA-smoothed) + retransmits and live-
                          adjusts the encoder bitrate within [floor, --bitrate
                          ceiling] — backs off under congestion, climbs back when
                          clear. So --bitrate becomes a ceiling, not a fixed
                          target: set it high (e.g. 8) and let it adapt. Off by
                          default.
--enable-lossy-audio      Opt-in (implies --enable-udp-multitransport;
                          needs --enable-aac + --enable-h264). Stream RDPSND audio
                          over a LOSSY UDP/DTLS tunnel instead of TCP — the loss-
                          resilient audio path. AAC Wave2 data rides a lossy
                          RDPEUDP flow (deliver-on-arrival, no retransmit) and each
                          datagram is sent TWICE (the client's DTLS anti-replay
                          dedups), so an independent-loss link of rate p drops a
                          payload only at p^2. Verified smooth on mstsc at
                          5/10/15% loss where single-send glitches. Off by default.
--stats-endpoint          Expose a private owner-only (0600 AF_UNIX, peer-UID
                          verified) READ-ONLY live-telemetry socket the menu-bar
                          controller's Status and Performance tabs read: current
                          H.264/HEVC bitrate + ceiling, link RTT, standing queue,
                          fps, frames sent, session size. One JSON line per
                          connect, then closes — NO disk writes (the snapshot is
                          in-memory, updated in the encode path). Default OFF; the
                          runtime path is a byte-identical no-op when off. Carries
                          no client IP/hostname. Socket MACRDP_STATS_SOCKET
                          (default ~/Library/Application Support/s-macrdp/stats.sock).
                          Config keys: STATS_ENDPOINT, STATS_SOCKET.
```

`RUST_LOG=debug` for verbose logging.

### Auth hardening (environment variables, on by default)

In front of the NLA/CredSSP gate, macrdp rate-limits and (briefly, escalating) locks out
source IPs that hammer the port, and writes a per-connection audit line. **Loopback
(`127.0.0.1`/`::1`) is always exempt**, so this only bites when `--bind` exposes the server
to other hosts — you can't lock yourself out locally. The defaults are conservative; these
are env-only (no CLI flags) and can be set via `config.env` (the matching keys are shown) or
the LaunchAgent plist's `EnvironmentVariables`:

`--allow-ip` is a separate, stricter gate and remains enforced even if
`MACRDP_CONN_GUARD=0`. This is useful when listening on the LAN but only one or
two known clients should connect. Supply exact client addresses (not CIDR
ranges), separated by commas or by repeating the flag:

```bash
# Permit one LAN client.
./macrdp --bind 0.0.0.0:3390 --allow-ip 192.168.1.20

# Permit multiple clients (the repeated form works too).
./macrdp --bind 0.0.0.0:3390 \
  --allow-ip 192.168.1.20,192.168.1.21 \
  --allow-ip 2001:db8::20
```

If a client receives its address via DHCP, reserve that address in the router or
update the allowlist when it changes. Loopback (`127.0.0.1`/`::1`) stays allowed
so local testing and recovery remain possible.

```
MACRDP_CONN_GUARD=1               # master switch (0/off = disable rate-limit + lockout)   [config.env: CONN_GUARD]
MACRDP_AUDIT_LOG=1                # connection audit log (independent of the guard)          [AUDIT_LOG]
MACRDP_GUARD_RL_MAX=10            # max attempts per window per IP (0 = no rate-limit)        [GUARD_RL_MAX]
MACRDP_GUARD_RL_WINDOW_SECS=60    # rate-limit sliding window                                 [GUARD_RL_WINDOW_SECS]
MACRDP_GUARD_FAIL_THRESHOLD=5     # consecutive failures before lockout (0 = no lockout)      [GUARD_FAIL_THRESHOLD]
MACRDP_GUARD_FAILFAST_SECS=3      # only errored connections that fail this fast (pre-handshake) count toward lockout  [GUARD_FAILFAST_SECS]
MACRDP_GUARD_COOLDOWN_BASE_SECS=30  # first lockout length, doubles per extra failure          [GUARD_COOLDOWN_BASE_SECS]
MACRDP_GUARD_COOLDOWN_MAX_SECS=900  # lockout escalation cap (15 min)                          [GUARD_COOLDOWN_MAX_SECS]
```

The lockout **escalates and auto-expires** (no manual unlock): with the defaults it triggers
at the 5th consecutive failure, then 30s → 60 → 120 → 240 → 480 → 900s (cap) as the IP keeps
failing past each cooldown; **a clean session — or any connection that got past the handshake
— resets that IP to 0**. It's heuristic: only a connection that errored *and* failed within
the fail-fast window (~3s, i.e. never authenticated) counts as a failure, so a reconnecting
real client (mstsc reconnect-blank, flaky link) and a single benign disconnect (mstsc's
first-connect cert-prompt "Broken pipe") never lock you out. Audit lines are
tagged `macrdp::audit`: `grep 'macrdp::audit' ~/Library/Logs/s-macrdp.log` shows
`event="accept|reject|auth|disconnect"` with `src_ip`/`src_port`, and (for rejects) the reason
and retry-after. The `auth` event is the explicit CredSSP/NLA login verdict
(`outcome="success"` or `"did_not_complete"` + a `reason`), emitted once per connection when
authentication resolves (single-process path). **Upgrade note:** these human-readable audit fields were renamed for a stable
schema — `ip`→`src_ip`, `port`→`src_port`, plus new `schema_version`/`macrdp_version`/`host` —
so re-point any parser you run against the `macrdp.log` audit lines (the structured JSON stream
below is the intended parse target going forward).

**For a SIEM/SOC**, point `--audit-file` (or `MACRDP_AUDIT_JSON=1`) at a dedicated file to
get those same audit events as structured **JSON lines** (with a versioned `schema_version`,
`src_ip`/`src_port`, `event`, `reason`, `outcome`, …) on their own self-rotating stream — the
format a log collector (Vector / Fluent Bit / rsyslog / Splunk UF / Elastic Agent) tails and
forwards. The JSON stream is emitted independent of `RUST_LOG`, so a quiet operational filter
never suppresses security events. macOS ships no first-class network-syslog daemon (unified
logging replaced it), so a collector agent is the supported path off-box. Full schema +
copy-paste collector configs: **`docs/siem-forwarding.md`**.

(Log rotation is likewise env-tunable: `MACRDP_LOG_MAX_BYTES` (default 10 MiB) and
`MACRDP_LOG_MAX_FILES` (default 5); see `--log-dir`. The audit file has its own
`MACRDP_AUDIT_LOG_MAX_BYTES` / `MACRDP_AUDIT_LOG_MAX_FILES`.)

### Blank recovery + auto-reconnect (on by default with `--enable-h264`)

The mstsc reconnect-blank auto-heal: on a detected blank the server sends a bare
core Deactivation–Reactivation that makes mstsc re-map its retained surface and
present again **in place** (~1-2 s, no disconnect); a connection drop — healed by
the client's auto-reconnect cookie — is only the fallback. Detection is
**link-aware**: the server measures each connection's TCP RTT and, on slow links
(≥ 80 ms) where the detection signal is unreliable, stands down instead of
dropping a working session. The defaults are right for almost everyone; tune via
`config.env` (keys shown) or the matching `MACRDP_*` env vars:

```
BLANK_RECOVERY=1              # master switch (0 = disable the detector entirely)   [env: MACRDP_BLANK_RECOVERY]
BLANK_RECOVERY_REACTIVATE=1   # 1 = reactivate-in-place (heals mstsc); 0 = drop-only  [MACRDP_BLANK_RECOVERY_REACTIVATE]
BLANK_RECOVERY_MAX_RTT_MS=80  # stand down at/above this link RTT (0 = always armed)  [MACRDP_BLANK_RECOVERY_MAX_RTT_MS]
AUTO_RECONNECT=1              # 0 = don't provision the auto-reconnect cookie         [MACRDP_AUTO_RECONNECT]
```

The expert window/timing tunables — same `config.env` keys, rarely needed (the
defaults are right for almost everyone):

```
BLANK_RECOVERY_ARM_MS=3000              # skip the connect-time churn before the detector evaluates     [MACRDP_BLANK_RECOVERY_ARM_MS]
BLANK_RECOVERY_MIN_QOE=24               # all-zero QoE reports (~3 s) to declare an ACTIVE blank         [MACRDP_BLANK_RECOVERY_MIN_QOE]
BLANK_RECOVERY_MAX_WAIT_MS=4000         # wall-clock fast-path: declare a STATIC blank after this many ms  [MACRDP_BLANK_RECOVERY_MAX_WAIT_MS]
BLANK_RECOVERY_MIN_WALL_REPORTS=1       # min all-zero reports the fast-path needs (skips QoE-less clients)  [MACRDP_BLANK_RECOVERY_MIN_WALL_REPORTS]
BLANK_RECOVERY_HEAL_CONFIRM_MS=8000     # after a reactivation, wait this long for a sustained heal before the fallback drop  [MACRDP_BLANK_RECOVERY_HEAL_CONFIRM_MS]
BLANK_RECOVERY_POST_ATTEMPT_ZEROS=3     # after a reactivation, drop on this many zero-render reports...  [MACRDP_BLANK_RECOVERY_POST_ATTEMPT_ZEROS]
BLANK_RECOVERY_POST_ATTEMPT_WINDOW_MS=10000  # ...within this window (0 disables)              [MACRDP_BLANK_RECOVERY_POST_ATTEMPT_WINDOW_MS]
BLANK_RECOVERY_RETRY_MS=4000            # spacing between recovery attempts                              [MACRDP_BLANK_RECOVERY_RETRY_MS]
BLANK_RECOVERY_MAX_ATTEMPTS=1           # forced to >=2 when REACTIVATE=1 so the drop can be attempt 2   [MACRDP_BLANK_RECOVERY_MAX_ATTEMPTS]
BLANK_RECOVERY_MAX_CONSECUTIVE_DROPS=3  # storm guard: stop dropping after N blank-drops with no heal between  [MACRDP_BLANK_RECOVERY_MAX_CONSECUTIVE_DROPS]
```

QoE-less clients (FreeRDP) and high-RTT links are never touched. A deeper
"established-session" tier — `BLANK_RECOVERY_{MIN_RENDER_REPORTS, ESTABLISHED_REPORTS,
ESTABLISHED_MIN_QOE, ESTABLISHED_MAX_WAIT_MS, ESTABLISHED_WALL_REPORTS}` — tolerates the
brief zero-EDR windows a healthy client produces mid-session; see the blank-recovery
notes in `docs/known-quirks.md` for the full story and the tuning history.

## Headless mode

`--virtual-display --width W --height H` allocates a headless display via undocumented `CGVirtualDisplay*` private API and serves it over RDP instead of mirroring the Mac's panel. Behaves like plugging in an external monitor — the remote session gets its own desktop at the requested resolution, and you keep using the Mac locally as normal. Add `--make-primary` to give the virtual display the menu bar so new app windows open there.

To let the RDP virtual display act as your primary desktop while a client is connected, pick one:

- **`--primary-on-connect`** — **Keep local screen on — RDP as primary (Mac as extended display)** in Controller (`PRIMARY_MODE=primary`). Promotes the virtual display to `(0, 0)` (menu bar + Dock) on connect while leaving the physical Mac screen visibly active as an extended secondary display (does not blank or pull windows off the local screen), and restores the Mac as primary on disconnect or shutdown (supports `--restore-windows-on-disconnect` / `RESTORE_WINDOWS_ON_DISCONNECT=1` to sweep windows back onto the Mac screen on disconnect).
- **`--detach-primary`** — **Blank local screen — move apps & menu bar to RDP** in Controller (`PRIMARY_MODE=detach`). Covers physical displays with black windows, moves app windows onto the virtual display, and moves them back after the last client disconnects. Physical displays remain enabled so macOS can show the local workspace when the covers are removed.
- **`--shield-primary`** — **Blank local screen — keep Mac as primary (lockable)** in Controller (`PRIMARY_MODE=shield`). Covers the Mac screen with an opaque black window while keeping the Mac as primary so Lock Screen remains visible locally (trade-off: menu bar and Dock remain on the blanked Mac screen).
- **`--capture-primary`** — *(deprecated on macOS 27)* takes exclusive `CGDisplayCapture` of every physical display and forces the gamma LUT to map every input to black. Gamma blanking no longer blanks Apple Silicon built-in panels on macOS 27.

Old configurations with `PRIMARY_MODE=detach` use **Blank — move apps to
remote** automatically. The old display-disable operation could leave the
MacBook panel missing after disconnect.

> **⚠ Security caveat for `--capture-primary`: the Mac cannot be locked while it's engaged.**
> Choosing Apple menu → Lock Screen (or ⌃⌘Q) appears to work but silently does nothing — the
> Mac stays fully unlocked, so anyone with physical access can move the mouse and land in your
> session. `CGDisplayCapture` takes exclusive ownership of the panels and `loginwindow` cannot
> draw its lock screen onto a captured display. The blank screen is a gamma clamp, **not** a
> security boundary — it restores to a live, unlocked desktop if macrdp exits or is killed.
> Experimentally isolated (capture off → locks normally; killing our `caffeinate` changes
> nothing), so it is specific to capture mode — **a plain `--virtual-display` session locks
> fine**. To secure the Mac, disconnect (capture releases on last-client disconnect) or don't
> use capture mode. Remote unlock is impossible regardless: macOS blocks synthetic input to the
> login window. See [known-quirks.md](known-quirks.md).

## Examples

```bash
# Default — loopback only, mirror primary panel, prompt for password.
./macrdp

# Accept LAN connections, force a non-$USER account.
# NETWORK EXPOSURE: --bind 0.0.0.0 opens the port to your LAN. Keep it on a
# network you control. Do NOT port-forward / expose it to the public internet —
# even with TLS + NLA/CredSSP + rate-limit/lockout, the production answer for any
# RDP server is to reach it over a VPN or an RD Gateway, never a raw public IP.
./macrdp --bind 0.0.0.0:3390 --username clint

# Accept LAN connections only from these two client addresses. Other remote
# addresses are rejected before authentication; loopback remains available.
./macrdp --bind 0.0.0.0:3390 \
  --allow-ip 192.168.1.20,192.168.1.21

# Higher frame rate, custom cert dir.
./macrdp --fps 30 --cert-dir ~/.macrdp-certs

# H.264 video over EGFX — much lower bandwidth AND crisper than legacy bitmaps.
# Recommended for mstsc / Microsoft Remote Desktop / FreeRDP / Thincast: the
# default legacy bitmap path looks grainy on those clients by comparison.
./macrdp --enable-h264

# Make Windows shortcuts (Ctrl+C/V/X/…) drive macOS copy/paste; keep VSCode's
# integrated terminal on real Ctrl.
./macrdp --map-ctrl-to-cmd --no-remap-apps com.microsoft.VSCode

# Verbose logs (DEBUG level).
./macrdp -v

# Headless virtual display at 1440p — local Mac screen stays available.
./macrdp --virtual-display --width 2560 --height 1440

# Same, but the virtual display owns the menu bar (drive it as your main desktop).
./macrdp --virtual-display --width 2560 --height 1440 --make-primary

# Cover the physical panels and move app windows to the virtual display.
./macrdp --virtual-display --width 2560 --height 1440 --detach-primary

# Exclusive capture with gamma blanking.
./macrdp --virtual-display --width 2560 --height 1440 --capture-primary

# Non-interactive launch (used by dist/install.sh): password from Keychain.
./macrdp --keychain

# Quick dev test on loopback — skips PAM, accepts --password verbatim.
./macrdp --skip-auth --password test

# Use the eager Windows→Mac file paste path (default is lazy / on-demand).
./macrdp --no-lazy-paste
```

## Controller video controls

Stable uses the 1920×1080 AVC420 settings tested in Windows Remote Desktop
over wired LAN. It uses 60 FPS, a 60 Mbps adaptive encoder target, TCP, one
frame in flight, and two trailing pictures. Responsive capture, fast flush, and
NV12 are off. For a slower connection, adjust the target in Video → Bitrate.
Select the profile to review the changes, then choose Apply to save and restart
a running managed server.

Video → Capture resolution controls the physical-screen capture via
`CAPTURE_SIZE=WIDTHxHEIGHT`. Presets cover 720p through 4K, with a custom field.
Dimensions must be even and within 200–8192. Empty restores automatic sizing
and removes old width/height pins from EXTRA_FLAGS. Virtual displays retain
their independent VD_WIDTH/VD_HEIGHT and ignore CAPTURE_SIZE.

Fast flush is optional. Its interval accepts 8–1000 ms, with quick choices at
8, 10, 12, and 16 ms; enabling a fresh toggle starts at 10 ms. The tested client
felt faster at 8 ms but sometimes showed image artifacts. Disabling the toggle
restores capture cadence. Normal profiles also turn the experiment off.

In **Video → Advanced Video**, **Encoder queue depth** controls how many
frames can be in the encode and send pipeline at once. An empty field uses
the server default of 2. For a 4K/60 comparison, keep resolution, bitrate,
transport and flush settings fixed, then compare depths 1 and 2 during the
same scrolling or motion sequence. Check both frame rate and input response.

**Video → TCP video pacing** limits how far H.264/H.265 on TCP can run ahead of
client acknowledgements. The switch suggests 3 outstanding frames when enabled,
and the field accepts an explicit limit. Enter 0 to disable it. The server reads
`H264_MAX_UNACKED_FRAMES` (CLI `--h264-max-unacked-frames`). Older configs
with only `TCP_VIDEO_BACKPRESSURE=1` use a limit of 3. When both keys are
present, the numeric value takes precedence. Status shows the saved limit.
Compare limits with resolution, encoder depth, and bitrate held constant.

**Video → Advanced Video → NV12 capture for AVC420 and HEVC** reduces capture
CPU use on large displays and uses the same periodic and recovery keyframe
schedule as BGRA (enabled by default in the 4K and HEVC profiles).

Both **Connection** and **Video** use a segmented **H.264 | H.265 (HEVC) |
Bitmap** switcher that remembers each codec's profile, bitrate, resolution, and
tuning independently in `codec_profiles.json`. The built-in H.265 profiles use
adaptive ceilings of **20 Mbps** (`1080p/60 HEVC Preview`), **35 Mbps**
(`1440p/60 HEVC Preview`), and **60 Mbps** (`4K/60 HEVC Preview`), and all
built-in profiles enable **Core Audio Tap** (`AUDIO_CORE_TAP=1`) by default.

**Connection → 4K/60 Preview** stages a 3840 × 2160 physical capture, a 60 FPS
limit, NV12, and an adaptive bitrate ceiling of 60 Mbps over TCP. It keeps the
encoder queue at two frames and uses the standard flush cadence. A virtual display
keeps its own resolution and may follow the client request. Choose Stable to
restore the profile for 1080p typing. Use **Performance** to compare queued
FPS, acknowledgement latency, and encoder or pacing skips during the same
motion sequence.

**Connection → 4K/60 Sharp Text (LAN)** raises the adaptive ceiling to 100 Mbps
for finer lettering during scrolling. It uses the same capture, encoder queue and
flush settings as 4K/60 Preview. The higher ceiling suits a fast wired link.

**Display → Virtual display → Resolution** includes 3840 × 2160 (4K).
Enable **Keep the selected resolution** (`VD_FIXED_SIZE=1`) to retain that
size when the client connects or resizes its window. With it off, macrdp can
adopt the client's requested dimensions.

**Display → Virtual display → Scaling** offers Standard (1×), Retina (2×)
and Automatic (`VD_HIDPI=auto`). Automatic follows the client scale
announcement. At 2×, 3840 × 2160 pixels give a 1920 × 1080 point workspace.
This setting applies to the virtual display. Physical-screen capture
continues to use its independent resolution setting.

The virtual display has its own Spaces when **Displays have separate Spaces**
is enabled in macOS. Create a second Space on the virtual display to use
Ctrl+Left/Right there. **Blank — keep apps on Mac (can't lock)** takes
exclusive control of the physical display and can prevent Mission Control
from opening, even while you are viewing the virtual display. Choose
**Keep local screen on** to use Mission Control and Spaces over RDP.

To diagnose a slow remote Ctrl+Arrow, use
`RUST_LOG=info,macrdp::input::macos::system_shortcuts=debug`. The shortcut log
reports queue time and System Events execution time. Compare those with the
visible transition in the client. The shortcut timer starts after macrdp
receives the keystroke. A nearby `dispatch_pdu delayed acquiring this.lock`
warning reports time spent waiting before RDP dispatches an inbound message.
Compare the remote shortcut with the same shortcut on the Mac's keyboard
to check how much of the transition comes from macOS itself.

**Input** includes Option+Space for Spotlight and Option+Backtick for cycling
windows in the active app. **Redirection → Clipboard** controls HTML/RTF
formatting, which defaults to on. **Advanced → Connection quality** sends
latency and bandwidth measurements to client apps that can display them.
**Audio → Audio transport** offers loss-resilient UDP audio with AAC and
H.264 enabled. It offers UDP automatically and shares the channel-switch
operation with the optional UDP video mode, so choose one of those modes.

Status distinguishes saved settings from the live session size and the
configured capture FPS limit. A separate terminal test detected via diagnostics
is shown as external; Start/Repair will not compete with that server.

### Personal presets and Performance

In **Connection → Personal presets**, enter a name and choose **Save New** to
save the current draft. **Load** stages the selected preset; review it and use
**Apply** to save server settings (and restart a running managed server).
**Manage** can replace, rename or delete a preset. Saving, renaming and deleting
presets do not restart the server or change config.env.

Presets are stored atomically in `~/Library/Application Support/s-macrdp/presets.json`
with private file permissions. They include video, audio and shortcut options,
including the TCP frame limit, NV12, and the input shortcuts. Older presets with
the pacing switch load into the equivalent numeric limit. Network addresses,
accounts, arbitrary EXTRA_FLAGS and display takeover settings are excluded.
Virtual-display sizing and scaling remain in Display.

**Performance** polls the loopback statistics endpoint every two seconds while
visible. Enable **Advanced → Live statistics endpoint**, then Apply if needed.
Use a matching statistics port for a terminal-started server. The page shows:

- Logical H.264 frames queued per second, including trailing flush pictures.
- Compressed video payload Mbps, separate from the encoder target bitrate.
- Average submission-to-callback encoder time for the sampled interval.
- Encoder submissions that reused a captured image for flush, repaint or retry,
  when the server provides this counter.
- Fresh frame-ACK round-trip and queue-delay measurements, plus deferred
  captures, encoder errors and server CPU/memory.

Graphs keep at most 30 samples / 60 seconds in memory. Missing telemetry,
server restart, reconnect, resize or a long polling gap resets rate calculations.
An idle screen can report zero queued FPS. Old servers remain readable, but new
rate/encode measurements require the updated server. These metrics do not
measure client presentation or end-to-end key-to-screen latency. Payload rates
exclude network headers, retransmits and other channels. The ACK graph has
a gap when no new timed acknowledgement arrives during a poll interval.
Monitoring does not alter video settings.

The Video tab's **Bitrate ceiling (Mbps)** field accepts typed whole-number
values above the former 50 Mbps UI limit (for example 75, 100 or 200). Empty
uses the server default of 6 Mbps. The highest representable whole-number Mbps
value is 2147 because VideoToolbox receives a signed 32-bit bits-per-second
value; Apply blocks larger values instead of overflowing that conversion.
This remains a target ceiling, not an unlimited-bandwidth mode. Apply saves the
change and restarts a running managed server; existing saved values are retained.

**Video → Responsive capture** (`RESPONSIVE_CAPTURE=1`, or
`MACRDP_RESPONSIVE_CAPTURE=1` for a direct CLI launch) is an opt-in H.264
experiment. It queues up to two ScreenCaptureKit samples instead of four and
lets one ready content sample take priority over a duplicate flush picture.
An idle callback does not postpone the flush. It does not alter the FPS limit,
bitrate or flush interval. It can skip intermediate motion when the server is
busy; compare it with the option off using the same settings. Keep Fast flush
off for that comparison so only one variable changes.

If an H.264 session's picture stops updating, press **Ctrl+Alt+Shift+R**
inside the Windows RDP window. macrdp wakes the capture loop and requests a
full repaint from its latest retained frame, even on a static desktop. It
also requests the existing audio resync. If the client still shows a black
screen after reconnect, fully close and reopen the Windows RDP window.

Performance distinguishes a stopped managed server, disabled statistics, a
statistics endpoint that could not be read, and an available endpoint waiting
for H.264. A matching current server clears the graph when its video session
ends. With an older server, the Controller can still display legacy telemetry,
but may not be able to tell whether those values are from an ended session.


### Recovering from a changed Mac password

The Controller and packaged launchd installers enable
`MACRDP_PARK_ON_AUTH_FAILURE=1` for their managed jobs. If the Keychain entry is
missing or rejected, macrdp waits before setting up the capture or listener.
It rereads Keychain every 30 seconds without checking a rejected password again
unless the value has changed. **Status → Update Account Password…** is shown
while the managed server waits. You can also use **Connection → Account**. Terminal
launches still exit on credential failure unless this environment option is set.


### Windows connection shortcut

In Controller, open **Status → Export .rdp…** and save the shortcut. Open it in
Windows Remote Desktop and sign in as usual. The file contains only the current
Mac address and RDP port; it does not change the server or include credentials.
Export is unavailable when the displayed address is a wildcard, loopback, or
has not been resolved. Export a new file if the Mac address or port changes.
