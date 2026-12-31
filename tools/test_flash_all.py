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
        self.fail_reset_uid = None
        self.fail_probe_after_reset = False
        self.fail_probe_once = False
        self.output = contextlib.ExitStack()
        self.addCleanup(self.output.close)
        self.output.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.output.enter_context(contextlib.redirect_stderr(io.StringIO()))
        self.output.enter_context(patch.object(flash_all, "running_badges", return_value=[]))
        self.output.enter_context(patch.object(flash_all, "isp_port_map", return_value={}))
        self.output.enter_context(patch.object(flash_all.time, "sleep"))

    def wchisp(self, *args, **kwargs):
        args = tuple(arg for arg in args if arg != "--verbose")
        self.commands.append(args)
        if args[-1] == "probe":
            if self.fail_probe_once:
                self.fail_probe_once = False
                raise RuntimeError("USB reset still disconnecting")
            return "\n".join(
                f"[INFO] Device #{i}: CH582[0x8216]"
                for i, _ in enumerate(self.devices)
            ) + f"\n[INFO] Device #{len(self.devices)}: CH583[0x8316]"
        index = int(args[1])
        uid = self.devices[index]
        if args[2] == "info":
            return f"[INFO] Chip UID: {uid}"
        if args[2] == "flash":
            self.assertTrue(kwargs["live"])
            self.assertGreater(kwargs["timeout"], 0)
            self.assertIn("--no-reset", args)
            self.assertNotIn("--no-verify", args)
            if uid == self.fail_uid:
                raise RuntimeError("simulated flash failure")
            return "Verify OK\n"
        if args[2] == "reset":
            self.assertFalse(kwargs.get("live", False))
            if uid == self.fail_reset_uid:
                raise RuntimeError("reset timed out")
            self.devices.pop(index)
            self.devices.reverse()  # Simulate USB index reordering after a reset.
            if self.fail_probe_after_reset:
                self.fail_probe_once = True
            return "Device reset\n"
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

    def test_all_three_reset_when_discovery_flaps_after_each_reset(self):
        self.fail_probe_after_reset = True
        self.run_batch()
        self.assertEqual(self.devices, [])
        self.assertEqual(sum(args[2] == "reset" for args in self.commands), 3)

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

    def test_stuck_reset_is_reported_and_remaining_badges_are_reset(self):
        self.fail_reset_uid = "BB-02"
        with self.assertRaisesRegex(RuntimeError, "Batch incomplete"):
            self.run_batch()
        self.assertEqual(self.devices, ["BB-02"])
        self.assertEqual(sum(args[2] == "reset" for args in self.commands), 5)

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


    def test_reboots_running_badges_and_waits_for_isp_devices(self):
        badge = flash_all.Badge(0, "DD-04")
        with patch.object(flash_all, "running_badges", return_value=[badge]), \
             patch.object(flash_all, "discover", side_effect=[[], [], [badge]]), \
             patch.object(flash_all, "request_isp") as reboot, \
             patch.object(flash_all.time, "sleep"):
            self.assertEqual(flash_all.prepare_badges(0, False, True), ([badge], []))
            reboot.assert_called_once_with(badge)

    def test_matches_physical_ports_when_app_and_isp_ids_differ(self):
        from usb_isp import RunningBadge
        running = [RunningBadge(None, "79-4B-CB-C7-54-29-42-57", (1, (2,))),
                   RunningBadge(None, "79-D6-CB-C7-54-84-5D-47", (1, (3,)))]
        isp = [flash_all.Badge(0, "A2-6A-2A-1A-A7-10-73-95"),
               flash_all.Badge(1, "D9-69-2A-1A-A7-10-AA-94")]
        with patch.object(flash_all, "running_badges", return_value=running), \
             patch.object(flash_all, "discover", side_effect=[[], isp]), \
             patch.object(flash_all, "request_isp"), \
             patch.object(flash_all, "isp_ports", return_value={(1, (2,)), (1, (3,))}):
            self.assertEqual(flash_all.prepare_badges(0, False, True), (isp, []))

    def test_third_badge_already_in_isp_is_included_without_rebooting(self):
        from usb_isp import RunningBadge
        existing = flash_all.Badge(0, "AA-01")
        running = [RunningBadge(None, "APP-1", (1, (2,))),
                   RunningBadge(None, "APP-2", (1, (3,)))]
        all_isp = [existing, flash_all.Badge(1, "BB-02"), flash_all.Badge(2, "CC-03")]
        with patch.object(flash_all, "running_badges", return_value=running), \
             patch.object(flash_all, "discover", side_effect=[[existing], all_isp]), \
             patch.object(flash_all, "request_isp") as reboot, \
             patch.object(flash_all, "isp_ports", return_value={(1, (1,)), (1, (2,)), (1, (3,))}):
            self.assertEqual(flash_all.prepare_badges(0, False, True), (all_isp, []))
            self.assertEqual(reboot.call_count, 2)

    def test_count_fallback_handles_different_ids_without_port_support(self):
        from usb_isp import RunningBadge
        running = [RunningBadge(None, "APP-1"), RunningBadge(None, "APP-2")]
        isp = [flash_all.Badge(0, "AA-01"), flash_all.Badge(1, "BB-02")]
        with patch.object(flash_all, "running_badges", return_value=running), \
             patch.object(flash_all, "discover", side_effect=[[], isp]), \
             patch.object(flash_all, "request_isp"):
            self.assertEqual(flash_all.prepare_badges(0, False, True), (isp, []))

    def test_unrelated_isp_port_does_not_satisfy_requested_badge(self):
        from usb_isp import RunningBadge
        running = [RunningBadge(None, "APP-1", (1, (2,)))]
        unrelated = [flash_all.Badge(0, "AA-01")]
        with patch.object(flash_all, "running_badges", return_value=running), \
             patch.object(flash_all, "discover", side_effect=[[], unrelated]), \
             patch.object(flash_all, "request_isp"), \
             patch.object(flash_all, "isp_ports", return_value={(1, (9,))}), \
             patch.object(flash_all.time, "monotonic", side_effect=[0, 6]):
            _, errors = flash_all.prepare_badges(0, False, True)
        self.assertIn("APP-1", errors[0])

    def test_transient_usb_discovery_error_during_reboot_is_retried(self):
        badge = flash_all.Badge(0, "DD-04")
        with patch.object(flash_all, "running_badges", return_value=[badge]), \
             patch.object(flash_all, "discover", side_effect=[[], RuntimeError("USB reconnecting"), [badge]]), \
             patch.object(flash_all, "request_isp"), \
             patch.object(flash_all.time, "sleep"):
            self.assertEqual(flash_all.prepare_badges(0, False, True), ([badge], []))

    def test_dry_run_never_reboots_running_badges(self):
        badge = flash_all.Badge(0, "DD-04")
        with patch.object(flash_all, "running_badges", return_value=[badge]), \
             patch.object(flash_all, "discover", return_value=[]), \
             patch.object(flash_all, "request_isp") as reboot:
            self.assertEqual(flash_all.prepare_badges(0, True, True), ([], []))
            reboot.assert_not_called()

    def test_reenumeration_timeout_withholds_flashing(self):
        badge = flash_all.Badge(0, "DD-04")
        with patch.object(flash_all, "running_badges", return_value=[badge]), \
             patch.object(flash_all, "discover", return_value=[]), \
             patch.object(flash_all, "request_isp"), \
             patch.object(flash_all.time, "monotonic", side_effect=[0, 6]):
            badges, errors = flash_all.prepare_badges(0, False, True)
            self.assertEqual(badges, [])
            self.assertIn("did not reappear", errors[0])

    def test_one_failed_reboot_still_flashes_other_ready_badges(self):
        running = [flash_all.Badge(0, "AA-01"), flash_all.Badge(1, "DD-04")]
        with patch.object(flash_all, "running_badges", return_value=running), \
             patch.object(flash_all, "request_isp", side_effect=[None, RuntimeError("reboot failed")]), \
             patch.object(flash_all.time, "monotonic", side_effect=[0, 6]):
            with self.assertRaisesRegex(RuntimeError, "Batch incomplete"):
                self.run_batch()
        self.assertEqual(self.devices, [])

    def test_no_reboot_does_not_load_usb_module(self):
        with patch.object(flash_all, "running_badges") as running:
            self.run_batch(reboot=False)
            running.assert_not_called()


if __name__ == "__main__":
    unittest.main()
