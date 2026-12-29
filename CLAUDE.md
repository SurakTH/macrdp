# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

> Layout note: this file is a lean index. The rules-and-gotchas docs are pulled in via
> `@import` below and load every session; the reference docs load ON DEMAND — read the
> matching one before working in its area. Keep each topic file self-contained and add
> new long-form material to the matching file rather than growing this one.
> - `@docs/macos-gotchas.md` — TCC, CGVirtualDisplay, QoS, activation (always loaded)
> - `@docs/known-quirks.md` — hard-won client/codec/audio behavioural notes (always loaded)
> - `@docs/conventions.md` — conventions worth keeping when adding code (always loaded)
> - `docs/features.md` — what works today, per-feature caveats. Read before changing or
>   describing a feature's behaviour.
> - `docs/architecture.md` — module map + cross-cutting design (TLS, auth, session and
>   process model, audio rate). Read before adding a module or touching a cross-cutting path.
> - `docs/cli.md` — build/run/test commands, the full CLI flag + env-var reference.
>   Read before adding or changing a flag, or when a command/tunable is needed.
> - `docs/oss-rdp-server-comparison.md` — the verified evidence behind the "first OSS
>   RDP server to…" claims (and what NOT to claim). Read before repeating any of them.
> - `docs/ironrdp-divergences.md` — macrdp's divergences in the `ironrdp-*` crates, which
>   come from clintcan/IronRDP (branch `macrdp`). Read before changing an IronRDP crate.

## Status

**S' MacRDP** (`SurakTH/macrdp`) — independent fork track maintained from
upstream `clintcan/macrdp` `v0.10.9` (current release: **`v0.10.9.11`**). Key fork
features preserved on this track: experimental H.265/HEVC420 via vendored
`vendor/ironrdp-egfx`, VideoToolbox buffer reuse and 2 frames-in-flight tuning,
Core Audio Tap 10 ms PCM capture, fixed 4K Virtual Display sizing and shortcut
routing, Personal Presets, unified `VERSION` stamping, and side-by-side macOS
isolation (`S MacRDP.app`, `S MacRDP Controller.app`,
`~/Library/Application Support/s-macrdp`, `~/Library/Logs/s-macrdp*.log`,
Keychain service `"s-macrdp"`).
Upstream security fixes from `v0.12.0` – `v0.19.2` are triaged and selectively
backported without merging; see `docs/security-review.md` for the full table.
Per-release upstream history remains in `docs/release-history.md`.

## Before you call a change "live"

- **`/Applications/S MacRDP.app` is not `target/release/macrdp`.** Restarting the LaunchAgent
  re-launches the *installed* bundle; it never rebuilds. And a quiet startup proves
  nothing, because `config.env` silently ignores unknown keys, so a stale binary just
  drops a new setting. Rebuild, verify and watch the log using the steps in `docs/cli.md`
  ("Deploying a change to the installed bundle").
- **Synthetic-input bugs: ask the user what they *saw*.** The log often records only a
  pass/fail outcome. Five different auto-unlock failures logged identically; "the field
  shook" or "one dot short" is what found the causes.
- **Connect-edge features need a real disconnect + reconnect to test.** Auto-unlock,
  restore-windows and the connect-time gather run on the session watcher's 0→1 edge;
  locking and unlocking inside a session that stays open never runs them.

## Project goal

A native RDP server for macOS written in Rust on top of [`ironrdp`](https://github.com/Devolutions/IronRDP). Functionally analogous to `xrdp` on Linux: Windows / cross-platform RDP clients connect to the Mac and see its desktop, with keyboard/mouse forwarded back.

Not a client, not a VNC bridge, not a proxy — the server terminates the RDP protocol itself and renders/feeds the local macOS session.

@docs/macos-gotchas.md

@docs/known-quirks.md

@docs/conventions.md
