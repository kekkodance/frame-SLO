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
import os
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
    return dt.datetime(year, mon, day, hh, mm, ss, ms * 1000).timestamp()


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
    ap.add_argument("--period-scan", action="store_true", help="Run Rayleigh periodicity scan around 1.0 s on resets/bad-links")
    args = ap.parse_args()

    if not args.log.exists():
        print(f"Log file not found: {args.log}", file=sys.stderr)
        return 1

    lines = args.log.read_text(encoding="utf-8", errors="ignore").splitlines()
    stamped: list[tuple[float, str]] = []
    for line in lines:
        ts = parse_ts(line)
        if ts is not None:
            stamped.append((ts, line))

    if not stamped:
        print("No timestamped VRLink lines found.")
        return 0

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
    target_bw: float = 250.0

    for ts, line in stamped:
        hm = dt.datetime.fromtimestamp(ts).strftime("%H:%M")
        by_min.setdefault(hm, Counter())

        mbw = re.search(r"Link BW: Est ([0-9.]+) Mbit/s", line)
        if mbw:
            target_bw = float(mbw.group(1))

        if "ReportStreamReset()" in line:
            by_min[hm]["Reset"] += 1
            reset_ts.append(ts)

        if "Bad link event:" in line:
            by_min[hm]["Bad"] += 1
            bad_ts.append(ts)
            mp = re.search(r"ping ([0-9.]+) ms", line)
            if mp:
                pings.append(float(mp.group(1)))

        if "Link BW hist:" in line:
            mh = re.search(r"w ([0-9.]+)\s+([0-9,]+)", line)
            if mh:
                width = float(mh.group(1))
                vals = [int(x) for x in mh.group(2).split(",") if x.strip()]
                tot = sum(vals)
                if tot > 0:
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

    mins = pa_frames / 90.0 / 60.0 if pa_frames else max((t1 - t0) / 60.0, 1e-6)
    print(f"\nAttribution: {pa_blocks} blocks ({pa_frames} frames ~ {mins:.2f} min @ 90 Hz)")
    print(f"StreamResets: {len(reset_ts)} ({len(reset_ts)/mins:.2f}/min) | BadLink: {len(bad_ts)} ({len(bad_ts)/mins:.2f}/min)")
    if pings:
        ps = sorted(pings)
        print(f"Ping (bad-link): min={ps[0]:.1f} med={ps[len(ps)//2]:.1f} p95={ps[int(len(ps)*0.95)]:.1f} max={ps[-1]:.1f} ms")
    if bw_low_pcts:
        print(f"Link BW < {target_bw:.0f} Mbps across {len(bw_low_pcts)} windows: avg={sum(bw_low_pcts)/len(bw_low_pcts):.2f}% max={max(bw_low_pcts):.2f}%")

    if outcomes:
        print("Outcomes (/min): " + ", ".join(f"{k}={v} ({v/mins:.1f}/m)" for k, v in outcomes.most_common()))
    if causes:
        top = ["ClientRxLoss", "HostRxLoss", "RetransmitRequested", "WgpGap",
               "NetworkSlow", "Holdoff", "DecodeSlow", "RenderGpuSlow", "AppSlow"]
        print("Key causes (/min): " + ", ".join(f"{k}={causes[k]} ({causes[k]/mins:.1f}/m)" for k in top if causes[k]))

    print("\nMinute | Resets | Bad | HostRx | ClientRx | Retrans | WgpGap | NetSlow | Holdoff | GpuSlow")
    for hm in sorted(by_min):
        c = by_min[hm]
        print(
            f" {hm} | {c['Reset']:6d} | {c['Bad']:3d} | {c['HostRxLoss']:6d} | {c['ClientRxLoss']:8d} | "
            f"{c['RetransmitRequested']:7d} | {c['WgpGap']:6d} | {c['NetworkSlow']:7d} | "
            f"{c['Holdoff']:7d} | {c['RenderGpuSlow']:7d}"
        )

    if args.period_scan:
        for label, arr in [("StreamResets", reset_ts), ("BadLink", bad_ts)]:
            if len(arr) >= 6:
                best = max(
                    (rayleigh(arr, i / 1e5)[0], i / 1e5, rayleigh(arr, i / 1e5)[1])
                    for i in range(99000, 101001, 5)
                )
                z = len(arr) * (best[0] ** 2)
                pval = math.exp(-z)
                print(f"\nPeriod scan ({label}, n={len(arr)}): best_p={best[1]:.5f}s R={best[0]:.4f} phase={best[2]:.1f}deg (Rayleigh p~{pval:.2e})")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
