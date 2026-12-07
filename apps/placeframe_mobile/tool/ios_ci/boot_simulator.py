#!/usr/bin/env python3
"""Boot an iPhone simulator for the iOS CI job (task #594) and write its UDID to $GITHUB_OUTPUT as `udid`.

Picks the newest available iOS runtime and the newest iPhone (a plain model if there is one)
on it, so the job does not break when GitHub changes the Xcode version on macos-latest.
Run on macOS only: python3 tool/ios_ci/boot_simulator.py
"""

import json
import os
import subprocess
import sys


def simctl(*args: str) -> str:
    return subprocess.run(["xcrun", "simctl", *args], check=True, capture_output=True, text=True).stdout


def version_key(runtime: dict) -> tuple:
    return tuple(int(p) for p in runtime["version"].split(".") if p.isdigit())


def main() -> int:
    runtimes = [
        r for r in json.loads(simctl("list", "runtimes", "--json"))["runtimes"]
        if r.get("isAvailable") and r.get("platform", r["name"].split()[0]) == "iOS"
    ]
    if not runtimes:
        print("No available iOS simulator runtime", file=sys.stderr)
        return 1
    runtime = max(runtimes, key=version_key)
    devices = json.loads(simctl("list", "devices", "available", "--json"))["devices"].get(runtime["identifier"], [])
    phones = [d for d in devices if d["name"].startswith("iPhone")]
    if not phones:
        print(f"No iPhone simulator on {runtime['name']}", file=sys.stderr)
        return 1
    # A plain model is a name of two words ("iPhone 17"), not "iPhone 17 Pro", "iPhone 16e" or "iPhone SE (3rd...)".
    plain = [d for d in phones if len(d["name"].split()) == 2 and d["name"].split()[1].isdigit()]
    device = (plain or phones)[-1]
    print(f"Simulator: {device['name']} ({runtime['name']}) {device['udid']}")
    if device["state"] != "Booted":
        simctl("boot", device["udid"])
    simctl("bootstatus", device["udid"], "-b")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a") as f:
            f.write(f"udid={device['udid']}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
