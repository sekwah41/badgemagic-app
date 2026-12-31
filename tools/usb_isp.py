#!/usr/bin/env python3
"""Query running Badge Magic devices or request USB ISP mode.

Entering ISP clears the first 4 KiB of code flash. Complete the firmware flash
before unplugging. The query and --dry-run never change device state.
"""

import argparse
from dataclasses import dataclass
import sys
import time

REQUEST, VALUE, INDEX = 0x52, 0x424D, 0x4953
INFO_HEADER = b"BMISP\x01\x01\x00"  # Protocol 1, flag 1: entering ISP erases boot block.


@dataclass(frozen=True)
class RunningBadge:
    """Application ID and USB port; the ISP bootloader reports a different ID."""

    device: object
    uid: str
    port: tuple | None = None


def usb_port(device):
    # A USB address changes across reset; the bus and physical port path do not.
    try:
        ports = tuple(device.port_numbers or ())
        return (device.bus, ports) if ports else None
    except (AttributeError, NotImplementedError, OSError):
        return None


def isp_port_map():
    core, _ = usb_modules()
    try:
        return {(device.bus, device.address): port
                for device in core.find(find_all=True, idProduct=0x55E0)
                if device.idVendor in (0x4348, 0x1A86)
                if (port := usb_port(device)) is not None}
    except core.USBError as error:
        raise RuntimeError(f"Cannot enumerate ISP USB ports: {error}") from error


def running_ports():
    core, _ = usb_modules()
    try:
        return {port
                for device in core.find(find_all=True, idVendor=0x0416, idProduct=0x5020)
                if (port := usb_port(device)) is not None}
    except core.USBError as error:
        raise RuntimeError(f"Cannot enumerate running USB ports: {error}") from error


def isp_ports():
    core, _ = usb_modules()
    try:
        devices = core.find(find_all=True, idProduct=0x55E0)
        return {port for device in devices
                if device.idVendor in (0x4348, 0x1A86)
                if (port := usb_port(device)) is not None}
    except core.USBError as error:
        raise RuntimeError(f"Cannot enumerate ISP USB ports: {error}") from error


def usb_modules():
    try:
        import usb.core
        import usb.util
    except ImportError as error:
        raise RuntimeError(
            "USB reboot needs PyUSB and libusb. Use the project's .venv Python "
            "or install pyusb; --no-reboot keeps manual ISP entry available."
        ) from error
    return usb.core, usb.util


def running_badges(*, wait=0, required=False):
    core, util = usb_modules()
    badges = []
    deadline = time.monotonic() + wait
    while True:
        try:
            devices = list(core.find(find_all=True, idVendor=0x0416, idProduct=0x5020))
        except core.USBError as error:
            raise RuntimeError(f"Cannot enumerate running badges: {error}") from error
        if devices or time.monotonic() >= deadline:
            break
        time.sleep(0.2)
    if not devices and required:
        raise RuntimeError(
            "No running Badge Magic USB device (0416:5020) is visible. "
            "If the display works, the badge is not enumerating over USB. "
            "Reconnect USB, or install the updated USB firmware using manual ISP entry."
        )
    for device in devices:
        try:
            info = bytes(device.ctrl_transfer(0xC0, REQUEST, VALUE, INDEX, 16, timeout=300))
            if len(info) == 16 and info[:8] == INFO_HEADER:
                uid = "-".join(f"{byte:02X}" for byte in info[8:])
                badges.append(RunningBadge(device, uid, usb_port(device)))
            else:
                print("Skipping USB badge without ISP support; enter ISP with KEY2.", file=sys.stderr)
        except core.USBError as error:
            print(f"USB badge cannot report ISP support ({error}); enter ISP with KEY2.", file=sys.stderr)
        finally:
            util.dispose_resources(device)
    if len({badge.uid for badge in badges}) != len(badges):
        raise RuntimeError("Duplicate running badge UIDs; cannot identify badges individually")
    if not badges and required:
        raise RuntimeError(
            f"Found {len(devices)} Badge Magic USB device(s), but none answered the ISP "
            "capability query. Check the errors above; older firmware needs a manual update."
        )
    return badges


def request_isp(badge):
    core, util = usb_modules()
    try:
        # Device-recipient EP0 control request needs no CDC/HID driver detachment.
        badge.device.ctrl_transfer(0x40, REQUEST, VALUE, INDEX, b"", timeout=1000)
    except core.USBError as error:
        raise RuntimeError(f"Could not request ISP mode for {badge.uid}: {error}") from error
    finally:
        util.dispose_resources(badge.device)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--wait", type=int, default=5, help="Seconds to wait for normal USB enumeration (default: 5)")
    args = parser.parse_args()
    if args.wait < 0:
        parser.error("--wait must be nonnegative")
    try:
        badges = running_badges(wait=args.wait, required=True)
        if not badges:
            raise RuntimeError("No running badges with USB ISP support found")
        if not args.dry_run:
            print("Entering ISP clears the first 4 KiB of firmware. Complete a flash afterward.", flush=True)
        failed = []
        for badge in badges:
            print(f"{'Would enter' if args.dry_run else 'Entering'} ISP: {badge.uid}", flush=True)
            if not args.dry_run:
                try:
                    request_isp(badge)
                except RuntimeError as error:
                    failed.append(badge.uid)
                    print(error, file=sys.stderr, flush=True)
        if failed:
            raise RuntimeError("ISP requests failed for " + ", ".join(failed) +
                               "; flash badges already in ISP with flash-all --no-reboot")
        if not args.dry_run:
            print("ISP requested. Complete the flash now with flash-all --no-reboot.")
    except (RuntimeError, OSError) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
