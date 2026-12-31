import contextlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import flash_all


class FlashAllTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.firmware = Path(self.temp.name) / "firmware.bin"
        self.firmware.write_bytes(b"firmware")
        self.devices = ["AA-01", "BB-02", "CC-03"]
        self.commands = []
        self.fail_uid = None
        self.output = contextlib.ExitStack()
        self.addCleanup(self.output.close)
        self.output.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.output.enter_context(contextlib.redirect_stderr(io.StringIO()))

    def wchisp(self, *args):
        self.commands.append(args)
        if args[-1] == "probe":
            return "\n".join(
                f"[INFO] Device #{i}: CH582[0x8216]"
                for i, _ in enumerate(self.devices)
            ) + f"\n[INFO] Device #{len(self.devices)}: CH583[0x8316]"
        index = int(args[1])
        uid = self.devices[index]
        if args[2] == "info":
            return f"[INFO] Chip UID: {uid}"
        if args[2] == "flash":
            self.assertIn("--no-reset", args)
            self.assertNotIn("--no-verify", args)
            if uid == self.fail_uid:
                raise RuntimeError("simulated flash failure")
            return "Verify OK\n"
        if args[2] == "reset":
            self.devices.pop(index)
            self.devices.reverse()  # Simulate USB index reordering after a reset.
            return ""
        self.fail(f"Unexpected command: {args}")

    def run_batch(self, **kwargs):
        with patch.object(flash_all, "wchisp", side_effect=self.wchisp):
            flash_all.flash_all(self.firmware, wait=0, **kwargs)

    def test_flashes_every_badge_before_resets_and_tracks_changing_indexes(self):
        self.run_batch()
        writes = [args for args in self.commands if args[0] == "--device" and args[2] in {"flash", "reset"}]
        self.assertEqual([args[2] for args in writes], ["flash"] * 3 + ["reset"] * 3)
        self.assertEqual([args[1] for args in writes], ["0", "1", "2", "0", "1", "0"])
        self.assertEqual(self.devices, [])

    def test_dry_run_only_reads_and_ignores_other_chips(self):
        self.run_batch(dry_run=True)
        self.assertEqual(len(self.devices), 3)
        self.assertFalse(any(args[2] in {"flash", "reset"} for args in self.commands))

    def test_no_badges_is_an_error_and_does_not_write(self):
        self.devices.clear()
        with self.assertRaisesRegex(RuntimeError, "No CH582 badges"):
            self.run_batch()
        self.assertEqual(len(self.commands), 1)

    def test_failure_does_not_prevent_remaining_badges_from_flashing(self):
        self.fail_uid = "BB-02"
        with self.assertRaisesRegex(RuntimeError, "Batch incomplete"):
            self.run_batch()
        self.assertEqual(self.devices, ["BB-02"])
        self.assertEqual(sum(args[2] == "flash" for args in self.commands), 3)

    def test_disconnected_badge_does_not_target_replacement(self):
        with patch.object(flash_all, "discover", return_value=[flash_all.Badge(0, "DD-04")]):
            with self.assertRaisesRegex(RuntimeError, "no longer connected"):
                flash_all.locate("AA-01")

    def test_duplicate_uids_are_rejected(self):
        self.devices = ["AA-01", "AA-01"]
        with self.assertRaisesRegex(RuntimeError, "Duplicate chip UIDs"):
            self.run_batch()

    def test_missing_firmware_does_not_access_usb(self):
        self.firmware.unlink()
        with self.assertRaises(FileNotFoundError):
            self.run_batch()
        self.assertEqual(self.commands, [])


if __name__ == "__main__":
    unittest.main()
