# macrdp Controller (menu-bar app)

A small AppKit menu-bar (tray) app that **controls** the S' MacRDP LaunchAgent
and its `config.env` — start/stop the server, flip feature toggles, jump to the
permission panes, and open the log. It's a separate controller process, not the
server: quitting prompts whether to stop the server (**Quit & Stop Server**) or
leave it running under launchd (**Quit Controller Only**).

## Why a separate process (not UI inside the Rust binary)

macrdp's tokio runtime owns the main thread, but AppKit's menu bar **must** run
on the main thread — so an in-process UI would mean restructuring the carefully
tuned threading/QoS model. The controller sidesteps that entirely: it drives
the server through `launchctl` and the shared `config.env`. TCC is unaffected —
the Screen Recording / Accessibility grants belong to the macrdp *binary* (the
API caller), and this controller needs none of them.

## Build & install

Prereq: build the server bundle (`../packaging/make-app.sh`). You do **not**
need to run `install-launchagent.sh` — the controller **self-installs** the
LaunchAgent and onboards the Keychain password on first **Start** (see below).

```bash
./make-tray-app.sh                                  # -> /Applications/S MacRDP Controller.app
APP_DIR="$HOME/Applications" ./make-tray-app.sh     # or install without sudo
open "/Applications/S MacRDP Controller.app"        # Settings opens; menu icon stays after close
```

Built with plain SwiftPM (no `.xcodeproj`): `swift build -c release` produces
the `macrdptray` and `macrdpmenu` executables, and `make-tray-app.sh` wraps them
into a signed `.regular` Controller app bundle (embedding the `LSUIElement`
Menu Bar Helper `S MacRDP Menu.app`) in `target/` and installs it.

The bundle-ID prefix is configurable with `BUNDLE_PREFIX` (default `io.github.surakth`)
— the controller becomes `$BUNDLE_PREFIX.macrdp.controller` and derives the
server's LaunchAgent label by stripping `.controller` at runtime. **Use the same
`BUNDLE_PREFIX` here as in `../packaging/`**, or the controller drives the wrong
agent.

## First-run self-install

The intended end-user flow is just: drag both apps from the DMG into
`/Applications`, open the controller, click **Start**. On first Start the
controller:

1. **Locates `S MacRDP.app`** (sibling in the same folder, else `/Applications`,
   else `~/Applications`; Developer ID builds verify Team ID + bundle ID match).
2. **Prompts for your macOS account password** and stores it in the Keychain
   (`"s-macrdp"` service) directly via `Security.framework` (never passing the
   password on command-line arguments).
3. **Reconciles + loads the LaunchAgent** pointing at that server bundle. If an
   earlier install still points to a moved or deleted app, the controller safely
   unloads the stale job, atomically rewrites it, and loads the current path.
4. **Verifies that the server stays running** instead of treating a successful
   `kickstart` as proof; launch errors and privacy failures appear in Status.
5. **Reminds you to grant** Screen Recording + Accessibility, with a button to
   open the pane.

Start/Stop/Restart run on a bounded background queue, so a slow `launchctl`
operation cannot freeze AppKit. Status shows `Starting…` / `Stopping…` /
`Repairing…`, disables duplicate actions, and provides **Repair Installation**
for an explicit path/config reconciliation. Repair preserves `config.env`, the
TLS certificate, logs, and the Keychain password.

No Terminal, no `install-launchagent.sh`. For unattended/MDM deploys there's a
headless equivalent:

```bash
"S MacRDP Controller.app/Contents/MacOS/macrdptray" --install-agent   # locate + write + load agent
"S MacRDP Controller.app/Contents/MacOS/macrdptray" --print-paths     # diagnose resolved paths (no side effects)
```
(`--install-agent` assumes the Keychain password is set separately.)

## Settings window

Choose **Show macrdp Controller…** from the menu-bar icon. Changes are staged in the
window and written together when you click **Apply**, so changing several
options causes only one server restart. Apply merges all edits into one atomic
file update, preserving comments and unrelated settings. If saving fails, the
window keeps your edits and displays the error without restarting. If restarting
fails after a successful save, Apply remains available to retry activation.

After selecting a profile, customize FPS, bitrate, or feature toggles; the profile
indicator changes to **Custom**. Video includes an editable FPS field (empty means
automatic). Invalid FPS, bitrate, and client IP values prevent Apply. Turning off
H.264 also turns off dependent AVC444 and UDP video migration settings. Choosing
a bitrate removes old `--bitrate` overrides from Extra flags.

The sidebar groups tabs into **Monitor** (`Status`, `Performance`), **Configure**
(`Connection`, `Video`, `Display`, `Audio`, `Input`, `Redirection`), and **System**
(`Permissions`, `Advanced`). A **Presets…** button in the bottom action bar opens
the Personal Presets popover from any tab to save, load, rename, delete, or
**import/export `.json` files** covering Video, Audio, UDP, and Shortcut settings
(duplicate names on import are automatically renamed so existing presets are
never overwritten).

The **Video** tab owns the segmented codec switcher (**H.264** |
**H.265 (HEVC)** | **Bitmap**) and built-in profiles. Switching codecs remembers
each codec's own profile, bitrate, resolution, and video tuning separately in
`~/Library/Application Support/s-macrdp/codec_profiles.json` without modifying
Network, Audio, Virtual Display, Diagnostics, or Shortcut settings. Built-in
H.264/H.265 profiles enable NV12 capture, H.264 Main Profile (with automatic
Baseline fallback), responsive capture, adaptive bitrate, and TCP video pacing
(`3` frames for 1080p/1440p, `2` frames for 4K) so they perform well on both
Wi-Fi and LAN:

| Codec | Profile | Intended use |
|---|---|---|
| H.264 | **1080p / 60** | 1920 × 1080 H.264 Main Profile at 60 FPS, NV12, 3-frame TCP pacing, 25 Mbps adaptive ceiling. |
| H.264 | **1440p / 60** | 2560 × 1440 H.264 Main Profile at 60 FPS, NV12, 3-frame TCP pacing, 45 Mbps adaptive ceiling. |
| H.264 | **4K / 60** | 3840 × 2160 H.264 Main Profile at 60 FPS, NV12, 2-frame TCP pacing, 60 Mbps adaptive ceiling. |
| H.264 | **4K / 60 Sharp Text (LAN)** | 4K / 60 H.264 Main Profile with a 90 Mbps adaptive ceiling for fast wired LANs. |
| H.265 | **1080p / 60** | 1920 × 1080 HEVC at 60 FPS, NV12, 3-frame TCP pacing, 18 Mbps adaptive ceiling (max text sharpness). |
| H.265 | **1440p / 60** | 2560 × 1440 HEVC at 60 FPS, NV12, 3-frame TCP pacing, 32 Mbps adaptive ceiling (max text sharpness). |
| H.265 | **4K / 60** | 3840 × 2160 HEVC at 60 FPS with high-speed encoding, NV12, 2-frame TCP pacing, 55 Mbps adaptive ceiling. |
| Bitmap | **Sharp Text (HiDPI · 12 FPS)** | Sharpest static text/UI: HiDPI bitmap/RemoteFX at a stable 12 FPS. |

**Connection** focuses strictly on Network access (LAN toggle, Port, Allowed
client IPs) and Account Password. **Display** includes the one-click **Set Up
Headless Remote Desktop** quick setup. **Video → Advanced Video** holds TCP video
pacing, encoder queue depth, responsive capture, fast flush, NV12, and
experimental AVC444 diagnostics.

The Connection tab's **Port** field changes the RDP listening port (default
3390; valid range 1–65535). Apply saves it and restarts a running server, so
reconnect using the new address shown in Status. Toggling network access keeps
the selected port. Invalid or empty ports disable Apply.

Profiles do not expose the Mac to the network. Enable **Allow connections from
the network** separately, then optionally enter one or more exact client
addresses in **Allowed client IPs**. An empty allowlist accepts any authenticated
client; CIDR ranges are intentionally not accepted. The Status tab shows the
active profile, the address to enter in the RDP client, the allowlist, and
Start/Restart/Stop controls.

AVC444 remains hidden under **Video → Advanced Video** as an experimental
diagnostic toggle (H.264 only; unused when H.265 is negotiated). It defaults to
all-IDR encoding, which is heavy over TCP; leave it off for normal work.

## Menu

- **Status header** — running (with pid) / stopped / not installed; a
  **⚠️ error** line appears when stopped and the log shows a known failure (login
  failed / port in use / crash). The menu-bar icon dims when not running.
- **Set Up Remote Desktop** — one click applies the recommended config (virtual
  display + detach + H.264 + app-switcher HUD + per-connection workers) and
  starts. Shown until that config is active.
- **Show macrdp Controller…** — opens the full Settings/Status window, including the
  performance profiles, Allowed IP field, connection target, and server controls.
- **Start · Stop · Restart** — self-installs on first run, then `kickstart -k` /
  `bootout` the agent (with EIO retry, timeouts, stable-PID verification, and
  automatic repair when the installed server path changes).
- **Options** — H.264 / AAC / HiDPI / **Un-minimize on Cmd+Tab** / **App-switcher HUD** /
  **Per-connection workers (reconnect fix)** checkmarks, **Drive / Smart-card
  redirection** toggles, **UDP multitransport** + **↳ Move video to UDP (clean
  link only)** (experimental; mutually exclusive with per-connection workers,
  enforced with an alert), plus **Allow network connections** (flips `BIND` between
  `127.0.0.1` and `0.0.0.0`, preserving the port, with a confirmation before
  exposing to the LAN); shows the current listening address. All write
  `config.env` and live-`kickstart` if running.
- **Install smart-card handler…** — one-time privileged install of the PC/SC IFD
  handler (the redirection toggle only flips the server flag). Pops up a list of
  your **attached USB devices** to pick the load trigger (macOS loads the driver
  only on a USB hotplug matching its VID/PID), passes the choice to the embedded
  installer as `IFD_VID`/`IFD_PID`, and runs it (one admin prompt). Choose
  *Keep default trigger* to leave the bundle's baked-in IDs.
- **Display** — **Virtual display (headless)** toggle, a **Primary screen** radio
  (`PRIMARY_MODE`: *Keep local screen on — Mac as primary* (`none`) / *Keep
  local screen on — RDP as primary (Mac as extended display)* (`primary`) /
  *Blank local screen — move apps & menu bar to RDP* (`detach`) / *Blank local
  screen — keep Mac as primary (lockable)* (`shield`)), and a **Virtual display
  resolution** picker (1280×720 / 1600×900 / 1920×1080 default / 2560×1440 /
  3840×2160). Legacy gamma `capture` is hidden unless already configured
  because it no longer blanks Apple Silicon panels on macOS 27. All non-`none`
  modes auto-enable the virtual display; turning the virtual display off resets
  the mode to `none`.
- **Edit config… · Set/Change Account Password…** — edit flags; (re)store the
  Keychain password (`"s-macrdp"`). Missing passwords surface on launch, in a
  top Status banner, and in the menu bar.
- **Open Logs** — opens `~/Library/Logs/s-macrdp.log`.
- **Permissions** — Screen Recording / Accessibility with **live status** probed
  directly against `S MacRDP.app` via `macrdp --check-permissions` (falling back
  to the server log on older server builds); clicking **Refresh status** updates
  immediately and offers **Restart Server to Apply** if Screen Recording was
  granted while the server was already running.
- **Quit Controller Only (Keep Server Running) · Quit S' MacRDP (Stop Server)** —
  places the primary full-quit item (**Quit S' MacRDP (Stop Server)**) at the
  very bottom of the menu bar menu. Quitting (`Cmd+Q` or the bottom quit item)
  warns that active RDP sessions will disconnect, offers **Quit & Stop Server**,
  **Quit Controller Only**, or **Cancel**, and cleanly unloads the server
  LaunchAgent before exiting when stopping the server.

## Distribution (paid product)

Ad-hoc signing is local-only. For a shippable build, sign with a Developer ID
and notarize (same env contract as `packaging/`):

```bash
xcrun notarytool store-credentials macrdp-notary \
  --apple-id you@example.com --team-id TEAMID --password <app-specific-pw>

CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
  NOTARIZE=1 NOTARY_PROFILE=macrdp-notary ./make-tray-app.sh
```

This is dual-licensed under MIT OR Apache-2.0; selling a productized, notarized
build + support is compatible with those terms.
The Mac App Store is not viable for the server it controls (private
`CGVirtualDisplay` API + system-wide input/capture) — ship a direct download.

## Notes
- The controller runs permanently as a standard `.regular` macOS app (persistent Dock icon, `⌘+Tab`, and normal `NSWindow` Settings), while an embedded `LSUIElement = true` helper bundle (`Contents/Helpers/S MacRDP Menu.app`) owns the Menu Bar `NSStatusItem` over private anonymous pipes so clicking the Menu Bar icon works reliably across native macOS Full Screen Spaces without Space-switching bugs.
- To auto-launch the controller at login: System Settings → General →
  Login Items → add `S MacRDP Controller.app` (the server itself already
  autostarts via its own LaunchAgent).
