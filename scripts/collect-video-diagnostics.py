#!/usr/bin/env python3
"""Collect local macrdp counters; never captures pixels or keyboard contents."""
import argparse
import datetime
import json
import os
import socket
import sys
import tempfile
import time
from pathlib import Path

COUNTERS = (
    "keyboard_events", "capture_samples", "capture_content", "capture_idle",
    "encode_submitted", "encode_deferred", "encoded_pictures",
    "encode_output_errors", "transport_retired",
)


def default_socket_path():
    env_path = os.environ.get("MACRDP_STATS_SOCKET", "").strip()
    if env_path:
        return Path(env_path)
    primary = Path.home() / "Library" / "Application Support" / "s-macrdp" / "stats.sock"
    if len(str(primary).encode("utf-8")) < 100:
        return primary
    uid = os.geteuid()
    fallback = Path(tempfile.gettempdir()) / f"s-macrdp-stats-{uid}" / "stats.sock"
    if len(str(fallback).encode("utf-8")) < 100:
        return fallback
    return Path(f"/tmp/s-macrdp-stats-{uid}/stats.sock")


def read_snapshot(sock_path):
    # Connect only to the local owner-only AF_UNIX stats socket (0600).
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stream:
        stream.settimeout(1)
        stream.connect(str(sock_path))
        data = bytearray()
        deadline = time.monotonic() + 2
        while b"\n" not in data:
            if time.monotonic() > deadline:
                raise TimeoutError("stats response exceeded two seconds")
            chunk = stream.recv(4096)
            if not chunk:
                break
            data.extend(chunk)
            if len(data) > 65536:
                raise ValueError("stats response exceeds 64 KiB")
    snapshot = json.loads(data)
    if not isinstance(snapshot, dict) or snapshot.get("diagnostics_version") != 1:
        raise ValueError("server does not have video diagnostics; install the diagnostic build")
    if any(type(snapshot.get(key)) is not int or snapshot[key] < 0 for key in COUNTERS):
        raise ValueError("missing or invalid diagnostic counters")
    return snapshot


def deltas(previous, current):
    if previous is None or previous.get("process_id") != current.get("process_id"):
        return None
    if any(current[key] < previous[key] for key in COUNTERS):
        return None
    return {key: current[key] - previous[key] for key in COUNTERS}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--socket",
        type=Path,
        default=default_socket_path(),
        help="Path to the macrdp AF_UNIX stats socket (default: $MACRDP_STATS_SOCKET or ~/Library/Application Support/s-macrdp/stats.sock)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=None,
        help="Deprecated: live stats now use AF_UNIX stats.sock instead of TCP loopback.",
    )
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.port is not None:
        print(
            f"Note: --port {args.port} is ignored; reading AF_UNIX socket {args.socket} instead.",
            file=sys.stderr,
        )
    if not 1 <= args.seconds <= 3600:
        parser.error("seconds must be 1..3600")
    previous = None
    successful = 0
    started = time.monotonic()
    # Refuse to overwrite an earlier diagnostic recording.
    with args.output.open("x", encoding="utf-8") as output:
        while time.monotonic() - started < args.seconds:
            record = {"time": datetime.datetime.now(datetime.timezone.utc).isoformat()}
            try:
                current = read_snapshot(args.socket)
                record.update(snapshot=current, delta=deltas(previous, current))
                previous = current
                successful += 1
            except (OSError, ValueError) as error:
                record["error"] = str(error)
                previous = None
            output.write(json.dumps(record) + "\n")
            output.flush()
            time.sleep(0.25)
    if successful == 0:
        print(
            f"No diagnostic snapshots received from {args.socket}. Check --stats-endpoint; errors saved to {args.output}",
            file=sys.stderr,
        )
        return 2
    print(f"Saved {successful} diagnostic snapshots to {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
