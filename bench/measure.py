#!/usr/bin/env python3
"""Measure running macOS bundles without reading arguments, windows or account data."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import math
import plistlib
import re
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


def output(*args):
    return subprocess.check_output(args, text=True)


def cpu_time(stamp):
    total = 0.0
    for component in stamp.split(":"):
        total = total * 60 + float(component)
    return total


def processes(app):
    prefix = str(app / "Contents") + "/"
    rows = output("ps", "-axo", "pid=,time=,comm=").splitlines()
    group = {}
    for line in rows:
        pid, stamp, command = line.split(None, 2)
        if command.startswith(prefix):
            group[pid] = cpu_time(stamp)
    if not group:
        raise SystemExit(f"Open {app.name} before measuring it.")
    return group


def footprints(group, seconds=0):
    command = ["footprint", "-f", "bytes", "--noCategories"]
    if seconds:
        command.extend(["--sample", "1", "--sample-duration", str(seconds)])
    text = subprocess.run([*command, *group], capture_output=True, text=True,
                          timeout=seconds + 30, check=True).stdout
    label = "Summary Footprint:" if len(group) > 1 else "Footprint:"
    samples = [int(value) for value in re.findall(label + r"\s+(\d+) B\b", text)]
    if not samples:
        raise SystemExit("Missing footprint; try again with the apps idle.")
    return samples


def snapshot(app):
    group = processes(app)
    return {
        "processes": len(group),
        "footprint_bytes": footprints(group)[0],
        "bundle_kib": int(output("du", "-sk", str(app)).split()[0]),
    }


def render_times(app, runs):
    """End-to-end time through writing a real offscreen frame and exiting."""
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    binary = app / "Contents/MacOS" / info["CFBundleExecutable"]
    with tempfile.TemporaryDirectory() as folder:
        frame = Path(folder) / "frame.png"
        samples = []
        for _ in range(runs + 1):
            start = time.monotonic_ns()
            subprocess.run(
                [binary, "--demo", "--headless-render", frame, "--frames", "1"],
                check=True, capture_output=True, timeout=15,
            )
            samples.append(round((time.monotonic_ns() - start) / 1_000_000, 1))
            if frame.read_bytes()[:8] != b"\x89PNG\r\n\x1a\n":
                raise SystemExit("The demo did not render a PNG.")
            frame.unlink()
    return samples[1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--splack", type=Path, default=Path("Splack.app"))
    parser.add_argument("--slack", type=Path, default=Path("/Applications/Slack.app"))
    parser.add_argument("--splack-only", action="store_true", help="sample Splack without opening Slack")
    parser.add_argument("--seconds", type=int, default=30, help="idle CPU sample duration")
    parser.add_argument("--sample-memory", action="store_true", help="also sample footprint once a second")
    parser.add_argument("--renders", type=int, default=0, help="additional offscreen demo launches")
    args = parser.parse_args()
    if args.seconds < 0 or args.renders < 0:
        parser.error("Use nonnegative durations and counts.")
    if args.sample_memory and not args.seconds:
        parser.error("--sample-memory needs a positive duration.")
    bundles = {"Splack": args.splack.resolve()}
    if not args.splack_only:
        bundles["Slack"] = args.slack.resolve()
    result = {key: snapshot(path) for key, path in bundles.items()}
    if args.seconds:
        first = {key: processes(path) for key, path in bundles.items()}
        start = time.monotonic()
        if args.sample_memory:
            with ThreadPoolExecutor(max_workers=len(bundles)) as pool:
                runs = {key: pool.submit(footprints, group, args.seconds) for key, group in first.items()}
                samples = {key: sorted(run.result()) for key, run in runs.items()}
        else:
            time.sleep(args.seconds)
        last = {key: processes(path) for key, path in bundles.items()}
        elapsed = time.monotonic() - start
        for key in bundles:
            common = first[key].keys() & last[key].keys()
            if not common:
                raise SystemExit(f"{key} restarted during the CPU sample.")
            if args.sample_memory:
                if common != first[key].keys():
                    raise SystemExit(f"A {key} process exited during the sample. Retry between requests.")
                values = samples[key]
                result[key].update(footprint_samples=len(values), min_footprint_bytes=values[0],
                                   median_footprint_bytes=statistics.median(values),
                                   p95_footprint_bytes=values[math.ceil(len(values) * .95) - 1],
                                   max_footprint_bytes=values[-1])
            cpu = sum(last[key][p] - first[key][p] for p in common)
            result[key].update(cpu_seconds=round(cpu, 2), elapsed_seconds=round(elapsed, 2),
                               persistent_processes=len(common), cpu_percent=round(100 * cpu / elapsed, 2))
    if args.renders:
        times = render_times(bundles["Splack"], args.renders)
        result["Splack"].update(render_ms=times, median_render_ms=statistics.median(times))
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
