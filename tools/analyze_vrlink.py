#!/usr/bin/env python3
"""Parse SteamVR driver_vrlink.txt to diagnose Wi-Fi/network vs GPU/CPU issues.

Usage:
    python analyze_vrlink.py
    python analyze_vrlink.py --log "C:/Program Files (x86)/Steam/logs/driver_vrlink.txt" --minutes 15
    python analyze_vrlink.py --period-scan
"""
from __future__ import annotations

import argparse
import datetime as dt
import math
import re
import sys
from collections import Counter
from pathlib import Path

TS_RE = re.compile(
    r"^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun)\s+"
    r"(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+"
    r"(\d{1,2})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})\.(\d{3})"
)
MONTHS = {
    "Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
    "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12,
}


def default_log_path() -> Path:
    candidates = [
        Path(r"C:\Program Files (x86)\Steam\logs\driver_vrlink.txt"),
        Path.home() / ".local/share/Steam/logs/driver_vrlink.txt",
        Path.home() / ".steam/steam/logs/driver_vrlink.txt",
    ]
    for c in candidates:
        if c.exists():
            return c
    return candidates[0]


def parse_ts(line: str) -> float | None:
    m = TS_RE.match(line)
    if not m:
        return None
    mon, day, year, hh, mm, ss, ms = (
        MONTHS[m.group(1)], int(m.group(2)), int(m.group(3)),
        int(m.group(4)), int(m.group(5)), int(m.group(6)), int(m.group(7)),
    )
    try:
        return dt.datetime(year, mon, day, hh, mm, ss, ms * 1000).timestamp()
    except (ValueError, OverflowError, OSError):
        return None


def rayleigh(times: list[float], period: float) -> tuple[float, float]:
    cx = sum(math.cos(2.0 * math.pi * (t / period)) for t in times)
    cy = sum(math.sin(2.0 * math.pi * (t / period)) for t in times)
    r = math.hypot(cx, cy) / len(times)
    ang = (math.degrees(math.atan2(cy, cx)) + 360.0) % 360.0
    return r, ang


def main() -> int:
    ap = argparse.ArgumentParser(description="Analyze SteamVR driver_vrlink.txt streaming health.")
    ap.add_argument("--log", type=Path, default=default_log_path(), help="Path to driver_vrlink.txt")
    ap.add_argument("--minutes", type=float, default=0.0, help="Only analyze the last N minutes (0 = whole file)")
    ap.add_argument("--bandwidth", type=float, default=250.0, help="Fixed Mbps threshold for all bandwidth histograms")
    ap.add_argument("--period-scan", action="store_true", help="Run Rayleigh periodicity scan around 1.0 s on resets/bad-links")
    args = ap.parse_args()
    if not math.isfinite(args.minutes) or args.minutes < 0:
        ap.error("--minutes must be finite and nonnegative")
    if not math.isfinite(args.bandwidth) or args.bandwidth <= 0:
        ap.error("--bandwidth must be finite and positive")

    stamped: list[tuple[float, str]] = []
    try:
        with args.log.open(encoding="utf-8", errors="replace") as log:
            for line in log:
                ts = parse_ts(line)
                if ts is not None:
                    stamped.append((ts, line))
    except OSError as error:
        print(f"Could not read log {args.log}: {error.strerror}", file=sys.stderr)
        return 1

    if not stamped:
        print("No timestamped VRLink lines found.")
        return 0

    stamped.sort(key=lambda entry: entry[0])
    if args.minutes > 0:
        cutoff = stamped[-1][0] - args.minutes * 60.0
        stamped = [(t, l) for t, l in stamped if t >= cutoff]

    t0, t1 = stamped[0][0], stamped[-1][0]
    print(f"Log: {args.log}")
    print(f"Window: {dt.datetime.fromtimestamp(t0)} -> {dt.datetime.fromtimestamp(t1)} ({len(stamped)} lines)")

    pa_blocks = 0
    pa_frames = 0
    outcomes: Counter[str] = Counter()
    causes: Counter[str] = Counter()
    by_min: dict[str, Counter[str]] = {}
    reset_ts: list[float] = []
    bad_ts: list[float] = []
    pings: list[float] = []
    bw_low_pcts: list[float] = []
    target_bw = args.bandwidth

    for ts, line in stamped:
        hm = dt.datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")
        by_min.setdefault(hm, Counter())

        if "ReportStreamReset()" in line:
            by_min[hm]["Reset"] += 1
            reset_ts.append(ts)

        if "Bad link event:" in line:
            by_min[hm]["Bad"] += 1
            bad_ts.append(ts)
            mp = re.search(r"ping (\d+(?:\.\d+)?) ms", line)
            if mp:
                pings.append(float(mp.group(1)))

        if "Link BW hist:" in line:
            mh = re.search(r"w (\d+(?:\.\d+)?)\s+(\d+(?:,\d+)*)", line)
            if mh:
                width = float(mh.group(1))
                vals = [int(x) for x in mh.group(2).split(",")]
                tot = sum(vals)
                if width > 0 and tot > 0:
                    low = sum(v for i, v in enumerate(vals) if i * width < target_bw)
                    bw_low_pcts.append(100.0 * low / tot)

        if "[ProblemAttribution]" in line:
            m1 = re.search(r"(\d+) frames, outcomes: (.*)", line)
            if m1:
                pa_blocks += 1
                pa_frames += int(m1.group(1))
                for k, v in re.findall(r"([A-Za-z]+) (\d+)", m1.group(2)):
                    outcomes[k] += int(v)
            m2 = re.search(r"causes: (.*)", line)
            if m2:
                for k, v in re.findall(r"([A-Za-z]+) (\d+)", m2.group(1)):
                    iv = int(v)
                    causes[k] += iv
                    if k in ("HostRxLoss", "ClientRxLoss", "RetransmitRequested", "WgpGap",
                             "NetworkSlow", "Holdoff", "DecodeSlow", "RenderGpuSlow"):
                        by_min[hm][k] += iv

    mins = (t1 - t0) / 60.0

    def rate(count: int) -> str:
        return f"{count / mins:.2f}/min" if mins > 0 else "no elapsed time"

    print(f"\nAttribution: {pa_blocks} blocks ({pa_frames} frames); log window {mins:.2f} min")
    print(f"StreamResets: {len(reset_ts)} ({rate(len(reset_ts))}) | BadLink: {len(bad_ts)} ({rate(len(bad_ts))})")
    if pings:
        ps = sorted(pings)
        print(f"Ping (bad-link): min={ps[0]:.1f} med={ps[len(ps)//2]:.1f} p95={ps[int(len(ps)*0.95)]:.1f} max={ps[-1]:.1f} ms")
    if bw_low_pcts:
        print(f"Link BW < {target_bw:g} Mbps across {len(bw_low_pcts)} windows: avg={sum(bw_low_pcts)/len(bw_low_pcts):.2f}% max={max(bw_low_pcts):.2f}%")

    if outcomes:
        print("Outcomes: " + ", ".join(f"{k}={v} ({rate(v)})" for k, v in outcomes.most_common()))
    if causes:
        top = ["ClientRxLoss", "HostRxLoss", "RetransmitRequested", "WgpGap",
               "NetworkSlow", "Holdoff", "DecodeSlow", "RenderGpuSlow", "AppSlow"]
        print("Key causes: " + ", ".join(f"{k}={causes[k]} ({rate(causes[k])})" for k in top if causes[k]))

    print("\nMinute | Resets | Bad | HostRx | ClientRx | Retrans | WgpGap | NetSlow | Holdoff | GpuSlow")
    for hm in sorted(by_min):
        c = by_min[hm]
        print(
            f" {hm} | {c['Reset']:6d} | {c['Bad']:3d} | {c['HostRxLoss']:6d} | {c['ClientRxLoss']:8d} | "
            f"{c['RetransmitRequested']:7d} | {c['WgpGap']:6d} | {c['NetworkSlow']:7d} | "
            f"{c['Holdoff']:7d} | {c['RenderGpuSlow']:7d}"
        )

    if args.period_scan:
        periods = [i / 1e5 for i in range(99000, 101001, 5)]
        for label, arr in [("StreamResets", reset_ts), ("BadLink", bad_ts)]:
            if len(arr) >= 6 and arr[-1] > arr[0]:
                offsets = [ts - arr[0] for ts in arr]
                period, (strength, phase) = max(
                    ((period, rayleigh(offsets, period)) for period in periods),
                    key=lambda result: result[1][0],
                )
                z = len(arr) * strength**2
                pval = min(1.0, len(periods) * math.exp(-z))
                print(
                    f"\nPeriod scan ({label}, n={len(arr)}): best period={period:.5f}s "
                    f"R={strength:.4f} phase={phase:.1f}deg from first event "
                    f"(approx. scan-adjusted p~{pval:.2e})"
                )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
