#!/usr/bin/env python3
"""Flash connected CH582 badges in USB ISP mode using the installed wchisp."""

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import subprocess
import sys


@dataclass(frozen=True)
class Badge:
    index: int
    uid: str


def wchisp(*arguments):
    result = subprocess.run(
        ["wchisp", "--usb", *arguments],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=False,
    )
    output = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout)
    if result.returncode:
        raise RuntimeError(f"wchisp {' '.join(arguments)} failed:\n{output.strip()}")
    return output


def discover(wait=0):
    output = wchisp("--retry", str(wait), "probe")
    badges = []
    for index, chip in re.findall(r"Device #(\d+): (\w+)\[", output):
        if chip != "CH582":
            continue
        info = wchisp("--device", index, "info", "--chip", "CH582")
        uid = re.search(r"Chip UID: ([0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2})+)", info)
        if uid is None:
            raise RuntimeError(f"Could not read the chip UID for USB device #{index}")
        badges.append(Badge(int(index), uid[1].upper()))
    if len({badge.uid for badge in badges}) != len(badges):
        raise RuntimeError("Duplicate chip UIDs; cannot identify badges individually")
    return badges


def locate(uid):
    for badge in discover():
        if badge.uid == uid:
            return badge.index
    raise RuntimeError(f"Badge {uid} is no longer connected in USB ISP mode")


def flash_all(firmware, wait=60, dry_run=False):
    firmware = Path(firmware).resolve(strict=True)
    if not firmware.is_file() or firmware.stat().st_size == 0:
        raise RuntimeError(f"Firmware is not a nonempty file: {firmware}")
    badges = discover(wait)
    if not badges:
        raise RuntimeError(
            "No CH582 badges found in USB ISP mode. Connect the badges and "
            "hold KEY2 to enter ISP mode, then run again."
        )
    print(f"Found {len(badges)} badge(s). Firmware: {firmware}", flush=True)
    for badge in badges:
        print(f"  {badge.uid} (USB index {badge.index})", flush=True)
    if dry_run:
        print("Dry run: no badges were flashed or reset.")
        return

    flashed = []
    errors = []
    for number, badge in enumerate(badges, 1):
        print(f"Flashing {number}/{len(badges)}: {badge.uid}", flush=True)
        try:
            index = locate(badge.uid)
            # Keep USB devices present until every transfer finishes. Verification
            # is enabled by default; a failed transfer is never counted as flashed.
            output = wchisp("--device", str(index), "flash", "--no-reset", str(firmware))
            print(output, end="" if output.endswith("\n") else "\n", flush=True)
            flashed.append(badge)
        except RuntimeError as error:
            errors.append(str(error))
            print(error, file=sys.stderr, flush=True)

    reset = 0
    for badge in flashed:
        try:
            # Re-enumerate by UID because earlier resets can change USB indexes.
            index = locate(badge.uid)
            wchisp("--device", str(index), "reset")
            reset += 1
        except RuntimeError as error:
            errors.append(str(error))
            print(error, file=sys.stderr, flush=True)
    print(f"Flashed and verified {len(flashed)}/{len(badges)} badge(s); reset {reset}.")
    if errors:
        raise RuntimeError("Batch incomplete; see errors above. Failed badges were not reset.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("firmware", type=Path)
    parser.add_argument("--wait", type=int, default=60, help="Seconds to wait for USB ISP devices")
    parser.add_argument("--dry-run", action="store_true", help="List badges without flashing or resetting")
    args = parser.parse_args()
    if args.wait < 0:
        parser.error("--wait must be nonnegative")
    try:
        flash_all(args.firmware, args.wait, args.dry_run)
    except (RuntimeError, OSError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
