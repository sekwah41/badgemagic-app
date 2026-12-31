#!/usr/bin/env python3
"""Flash connected CH582 badges in USB ISP mode using the installed wchisp."""

import argparse
from dataclasses import dataclass
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

from usb_isp import running_badges, request_isp, isp_ports, isp_port_map, running_ports


@dataclass(frozen=True)
class Badge:
    index: int
    uid: str
    port: tuple | None = None


COMMAND_TIMEOUT = 15
FLASH_TIMEOUT = 120


def stop_process(process):
    """Stop this invocation and its children without an unbounded cleanup wait."""
    for force in (False, True):
        try:
            if os.name == "posix":
                os.killpg(process.pid, signal.SIGKILL if force else signal.SIGTERM)
            elif force:
                process.kill()
            else:
                process.terminate()
        except ProcessLookupError:
            pass
        try:
            process.communicate(timeout=1)
            return True
        except subprocess.TimeoutExpired:
            pass
    return False


def run_command(command, *, live=False, timeout=COMMAND_TIMEOUT):
    # Let wchisp inherit the terminal for live operations. Its native animated
    # write/verify bars are hidden when stderr is redirected into a pipe.
    process = subprocess.Popen(
        command,
        stdin=subprocess.DEVNULL,
        stdout=None if live else subprocess.PIPE,
        stderr=None if live else subprocess.STDOUT,
        text=True,
        start_new_session=os.name == "posix",
    )
    try:
        output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired as error:
        stopped = stop_process(process)
        cleanup = "stopped the flasher" if stopped else "flasher did not exit after being killed"
        raise RuntimeError(
            f"{' '.join(command)} timed out after {timeout:g}s; {cleanup}."
        ) from error
    except BaseException:
        stop_process(process)
        raise
    output = re.sub(r"\x1b\[[0-9;]*m", "", output or "")
    if process.returncode:
        raise RuntimeError(
            f"{' '.join(command)} failed (exit {process.returncode}):\n{output.strip()}"
        )
    return output


def wchisp(*arguments, live=False, timeout=COMMAND_TIMEOUT):
    if "--retry" in arguments:
        timeout += int(arguments[arguments.index("--retry") + 1])
    return run_command(["wchisp", "--usb", *arguments], live=live, timeout=timeout)


def discover(wait=0):
    output = wchisp("--retry", str(wait), "probe")
    badges = []
    try:
        ports_by_address = isp_port_map()
    except RuntimeError:
        ports_by_address = {}  # Keep manual ISP workflows usable without PyUSB.
    for index, chip in re.findall(r"Device #(\d+): (\w+)\[", output):
        if chip != "CH582":
            continue
        info = wchisp("--verbose", "--device", index, "info", "--chip", "CH582")
        uid = re.search(r"Chip UID: ([0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2})+)", info)
        if uid is None:
            raise RuntimeError(f"Could not read the chip UID for USB device #{index}")
        # rusb identifies the exact device opened by this invocation. Use that
        # bus/address pair to attach a port, rather than assuming PyUSB ordering.
        location = re.search(r"Found USB Device Bus\s+(\d+) Device\s+(\d+):", info)
        port = ports_by_address.get(tuple(map(int, location.groups()))) if location else None
        badges.append(Badge(int(index), uid[1].upper(), port))
    if len({badge.uid for badge in badges}) != len(badges):
        raise RuntimeError("Duplicate chip UIDs; cannot identify badges individually")
    return badges


def locate(uid, attempts=3):
    last_error = None
    for attempt in range(attempts):
        try:
            for badge in discover():
                if badge.uid == uid:
                    return badge.index
        except RuntimeError as error:
            last_error = error
        if attempt + 1 < attempts:
            print(f"Waiting for USB discovery to settle for {uid}...", flush=True)
            time.sleep(0.3)
    detail = f": {last_error}" if last_error else ""
    raise RuntimeError(f"Badge {uid} is no longer connected in USB ISP mode{detail}")


def wait_for_application(port, timeout=5):
    deadline = time.monotonic() + timeout
    while True:
        try:
            if port in running_ports() and port not in isp_ports():
                return True
        except RuntimeError:
            pass  # A short disconnect is expected while the badge boots.
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.2)


def reset_badge(badge, attempts=3):
    last_error = "Reset was not acknowledged"
    for attempt in range(attempts):
        print(f"Reset attempt {attempt + 1}/{attempts}: {badge.uid}", flush=True)
        try:
            if badge.port is not None and badge.port in running_ports() and badge.port not in isp_ports():
                print(f"Running: {badge.uid}", flush=True)
                return
            index = locate(badge.uid)
            # wchisp's reset subcommand discards its own reset error and can
            # exit 0 without a reset. Capture its acknowledgement explicitly.
            output = wchisp("--device", str(index), "reset")
            if output:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)
            acknowledged = "Device reset" in output
            last_error = "Badge did not acknowledge reset"
        except RuntimeError as error:
            acknowledged = False
            last_error = str(error)

        if badge.port is not None:
            print(f"Waiting for {badge.uid} to boot on USB port {badge.port}...", flush=True)
            if wait_for_application(badge.port):
                print(f"Running: {badge.uid}", flush=True)
                return
            last_error = "Badge did not reappear as a running USB device"
        elif acknowledged:
            print(f"Reset acknowledged: {badge.uid} (USB port confirmation unavailable)", flush=True)
            time.sleep(0.3)  # Let the old ISP node disappear before the next scan.
            return
        if attempt + 1 < attempts:
            time.sleep(0.3)
    raise RuntimeError(f"Reset could not be confirmed for {badge.uid}: {last_error}; press its reset button")


def prepare_badges(wait, dry_run, reboot):
    # Confirm wchisp works before asking any firmware to clear its boot block.
    print("Scanning connected badges...", flush=True)
    badges = discover(0)
    running = running_badges() if reboot else []
    print(f"Found {len(badges)} badge(s) already in ISP; {len(running)} running USB badge(s).", flush=True)
    if dry_run:
        for badge in running:
            print(f"Would reboot into ISP: {badge.uid}")
        if not badges and not running:
            raise RuntimeError("No badges found in USB ISP mode or running with USB ISP support")
        return badges, []
    if not running:
        if not badges and wait:
            print(f"Waiting up to {wait}s for badges in ISP mode...", flush=True)
            badges = discover(wait)
        return badges, []

    initial_ids = {badge.uid for badge in badges}
    expected = {badge.uid: getattr(badge, "port", None) for badge in running}
    print(f"Requesting ISP for {len(running)} badge(s); this clears their first 4 KiB of firmware.", flush=True)
    request_errors = {}
    for number, badge in enumerate(running, 1):
        print(f"Entering ISP {number}/{len(running)}: {badge.uid}", flush=True)
        try:
            request_isp(badge)
        except RuntimeError as error:
            # The request can time out after the badge starts rebooting. Still
            # look for its UID, and complete flashes for the other ready badges.
            request_errors[badge.uid] = str(error)
    # Allow USB to re-enumerate even when the initial scan uses --wait 0.
    deadline = time.monotonic() + max(wait, 5)
    last_status = None
    next_status_at = 0
    while True:
        try:
            badges = discover(0)
        except RuntimeError as error:
            # USB can disappear between enumeration and opening a device.
            print(f"Waiting for USB re-enumeration: {error}", file=sys.stderr)
        # GET_UNIQUE_ID() in app firmware differs from the ISP configuration
        # UID printed by wchisp. Match physical USB ports, never these two IDs.
        ports = set()
        if any(port is not None for port in expected.values()):
            try:
                ports = isp_ports()
            except RuntimeError as error:
                print(error, file=sys.stderr, flush=True)
        missing = {uid for uid, port in expected.items() if port is not None and port not in ports}
        known_ready = sum(port is not None and port in ports for port in expected.values())
        unknown_ids = [uid for uid, port in expected.items() if port is None]
        current_ids = {badge.uid for badge in badges}
        # Some USB backends cannot report port paths. Count newly appearing ISP
        # devices for those backends; flash-all already targets every ISP badge.
        unknown_ready = min(len(unknown_ids), max(0, len(current_ids - initial_ids) - known_ready))
        missing.update(unknown_ids[unknown_ready:])
        missing_initial = initial_ids - current_ids
        ready = len(expected) - len(missing)
        status = (ready, tuple(sorted(current_ids)))
        now = time.monotonic()
        if status != last_status or now >= next_status_at:
            remaining = max(0, deadline - now)
            print(f"ISP ready: {ready}/{len(expected)} requested; {len(badges)} total in ISP "
                  f"({remaining:.0f}s left)", flush=True)
            last_status = status
            next_status_at = now + 1
        if not missing and not missing_initial and len(badges) >= len(initial_ids) + len(expected):
            return badges, []
        if now >= deadline:
            errors = [request_errors[uid] for uid in sorted(missing) if uid in request_errors]
            if missing:
                errors.append("Badges did not reappear in ISP mode (app IDs): " + ", ".join(sorted(missing)))
            if missing_initial:
                errors.append("Previously connected ISP badges disappeared: " + ", ".join(sorted(missing_initial)))
            if not errors:
                errors.append("Not all requested badges could be identified by the ISP flasher")
            return badges, errors
        time.sleep(0.2)


def flash_all(firmware, wait=60, dry_run=False, reboot=True, flash_timeout=FLASH_TIMEOUT):
    firmware = Path(firmware).resolve(strict=True)
    if not firmware.is_file() or firmware.stat().st_size == 0:
        raise RuntimeError(f"Firmware is not a nonempty file: {firmware}")
    badges, errors = prepare_badges(wait, dry_run, reboot)
    for error in errors:
        print(error, file=sys.stderr, flush=True)
    if not badges and not dry_run:
        raise RuntimeError(
            "No CH582 badges found in USB ISP mode. Connect the badges and "
            "hold KEY2 to enter ISP mode, then run again."
        )
    print(f"Firmware: {firmware}", flush=True)
    for badge in badges:
        print(f"  ISP badge: {badge.uid} (USB index {badge.index})", flush=True)
    if dry_run:
        print("Dry run: no badges were flashed or reset.")
        return
    print(f"Flashing batch: {len(badges)} badge(s).", flush=True)

    flashed = []
    for number, badge in enumerate(badges, 1):
        print(f"Flashing {number}/{len(badges)}: {badge.uid}", flush=True)
        try:
            index = locate(badge.uid)
            # Keep USB devices present until every transfer finishes. Verification
            # is enabled by default; a failed transfer is never counted as flashed.
            wchisp("--device", str(index), "flash", "--no-reset", str(firmware),
                   live=True, timeout=flash_timeout)
            flashed.append(badge)
            print(f"Verified {number}/{len(badges)}: {badge.uid}", flush=True)
        except RuntimeError as error:
            errors.append(str(error))
            print(error, file=sys.stderr, flush=True)

    reset, reset_errors = reset_badges(flashed)
    errors.extend(reset_errors)
    print(f"Flashed and verified {len(flashed)}/{len(badges)} badge(s); reset {reset}.")
    if errors:
        if reset_errors and len(flashed) == len(badges) and len(errors) == len(reset_errors):
            raise RuntimeError("Batch incomplete: firmware verified, but some resets were not confirmed. "
                               "Run just reset-all to retry resets without flashing again.")
        raise RuntimeError("Batch incomplete; see errors above. Re-run with --no-reboot for badges still in ISP mode.")


def reset_badges(badges):
    reset = 0
    errors = []
    for number, badge in enumerate(badges, 1):
        print(f"Resetting {number}/{len(badges)}: {badge.uid}", flush=True)
        try:
            reset_badge(badge)
            reset += 1
        except RuntimeError as error:
            errors.append(str(error))
            print(error, file=sys.stderr, flush=True)
    return reset, errors


def reset_all(dry_run=False):
    badges = discover()
    print(f"Found {len(badges)} badge(s) in ISP mode awaiting reset.", flush=True)
    if dry_run:
        for badge in badges:
            print(f"Would reset: {badge.uid}", flush=True)
        return
    reset, errors = reset_badges(badges)
    print(f"Reset {reset}/{len(badges)} badge(s).", flush=True)
    if errors:
        raise RuntimeError("Some badge resets could not be confirmed; see errors above")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("firmware", type=Path, nargs="?")
    parser.add_argument("--wait", type=int, default=60, help="Seconds to wait for USB ISP devices")
    parser.add_argument("--dry-run", action="store_true", help="List badges without flashing or resetting")
    parser.add_argument("--reset-only", action="store_true", help="Reset badges already in ISP without flashing or erasing")
    parser.add_argument("--no-reboot", action="store_true", help="Only flash badges already in ISP mode")
    parser.add_argument("--flash-timeout", type=float, default=FLASH_TIMEOUT,
                        help="Maximum seconds per badge flash, including verification (default: 120)")
    args = parser.parse_args()
    if not args.reset_only and args.firmware is None:
        parser.error("firmware is required unless --reset-only is used")
    if args.wait < 0:
        parser.error("--wait must be nonnegative")
    if not 0 < args.flash_timeout < float("inf"):
        parser.error("--flash-timeout must be positive and finite")
    try:
        if args.reset_only:
            reset_all(args.dry_run)
        else:
            flash_all(args.firmware, args.wait, args.dry_run, not args.no_reboot, args.flash_timeout)
    except KeyboardInterrupt:
        print("\nInterrupted; stopped the active flasher. Badges in ISP mode can be retried with --no-reboot.", file=sys.stderr)
        return 130
    except (RuntimeError, OSError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
