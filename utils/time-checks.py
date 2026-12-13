"""Measure local Nix check builds with their dependencies in the store."""

import argparse
import json
from pathlib import Path
from statistics import median
import re
import subprocess
import time


def derivations(system, names):
    if any(not re.fullmatch(r"[a-zA-Z0-9_-]+", name) for name in names):
        raise SystemExit("Invalid check name")
    paths = " ".join(f'checks."{name}".drvPath' for name in names)
    command = ["nix", "eval", "--json", f".#checks.{system}", "--apply", f"checks: [ {paths} ]"]
    return dict(zip(names, json.loads(subprocess.check_output(command)), strict=True))


def measure(drv):
    build = ["nix", "build", "--no-link", "--max-jobs", "2", "--cores", "2", drv + "^*"]
    subprocess.run(build, check=True)
    samples = []
    for _ in range(3):
        start = time.monotonic()
        subprocess.run([*build, "--rebuild"], check=True)
        samples.append(time.monotonic() - start)
    return median(samples)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--record", type=Path, help="write a new baseline file")
    mode.add_argument("--compare", type=Path, help="repeat all checks in a baseline file")
    parser.add_argument("checks", nargs="*", help="check names for --record")
    args = parser.parse_args()
    if bool(args.checks) != bool(args.record):
        parser.error("supply check names only with --record")

    system = subprocess.check_output(
        ["nix", "eval", "--impure", "--raw", "--expr", "builtins.currentSystem"], text=True
    )
    if args.record:
        if args.record.exists():
            parser.error(f"{args.record} already exists")
        times = {}
        for name, drv in derivations(system, args.checks).items():
            times[name] = measure(drv)
            print(f"{name}  {times[name]:.2f}s", flush=True)
        with args.record.open("x") as output:
            json.dump({"system": system, "seconds": times}, output, indent=2)
        return

    baseline = json.loads(args.compare.read_text())
    if baseline["system"] != system:
        parser.error(f"the baseline is for {baseline['system']}, not {system}")
    failed = False
    for name, drv in derivations(system, baseline["seconds"]).items():
        previous = baseline["seconds"][name]
        current = measure(drv)
        slower = current > previous * 1.25 and current - previous > 2
        failed |= slower
        print(f"{name}  {previous:.2f}s -> {current:.2f}s" + ("  SLOW" if slower else ""), flush=True)
    raise SystemExit(int(failed))


if __name__ == "__main__":
    main()
