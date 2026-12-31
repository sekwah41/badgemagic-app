import contextlib
import io
import unittest
from unittest.mock import patch

import flash_all


class ResetTest(unittest.TestCase):
    def setUp(self):
        self.context = contextlib.ExitStack()
        self.addCleanup(self.context.close)
        self.context.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.context.enter_context(contextlib.redirect_stderr(io.StringIO()))
        self.context.enter_context(patch.object(flash_all.time, "sleep"))
        self.port = (1, (2,))
        self.badge = flash_all.Badge(0, "AA-01", self.port)

    def test_locate_retries_transient_discovery_after_another_reset(self):
        with patch.object(flash_all, "discover", side_effect=[
            RuntimeError("previous USB device is disconnecting"),
            [flash_all.Badge(1, "AA-01", self.port)],
        ]):
            self.assertEqual(flash_all.locate("AA-01"), 1)

    def test_zero_exit_without_reset_ack_is_retried(self):
        with patch.object(flash_all, "locate", return_value=0), \
             patch.object(flash_all, "wchisp", side_effect=["Opening USB device #0\n", "Device reset\n"]) as command:
            flash_all.reset_badge(flash_all.Badge(0, "AA-01"))
        self.assertEqual(command.call_count, 2)

    def test_zero_exit_without_reset_ack_is_never_counted_as_success(self):
        with patch.object(flash_all, "locate", return_value=0), \
             patch.object(flash_all, "wchisp", return_value="Opening USB device #0\n") as command:
            with self.assertRaisesRegex(RuntimeError, "Reset could not be confirmed"):
                flash_all.reset_badge(flash_all.Badge(0, "AA-01"))
        self.assertEqual(command.call_count, 3)

    def test_ack_without_running_device_is_not_success(self):
        with patch.object(flash_all, "running_ports", return_value=set()), \
             patch.object(flash_all, "locate", return_value=0), \
             patch.object(flash_all, "wchisp", return_value="Device reset\n") as command, \
             patch.object(flash_all, "wait_for_application", return_value=False):
            with self.assertRaisesRegex(RuntimeError, "did not reappear"):
                flash_all.reset_badge(self.badge)
        self.assertEqual(command.call_count, 3)

    def test_running_device_after_reset_error_is_confirmed(self):
        with patch.object(flash_all, "running_ports", return_value=set()), \
             patch.object(flash_all, "locate", return_value=0), \
             patch.object(flash_all, "wchisp", side_effect=RuntimeError("reset reply lost")), \
             patch.object(flash_all, "wait_for_application", return_value=True):
            flash_all.reset_badge(self.badge)

    def test_already_running_badge_is_not_reset_again(self):
        with patch.object(flash_all, "running_ports", return_value={self.port}), \
             patch.object(flash_all, "isp_ports", return_value=set()), \
             patch.object(flash_all, "wchisp") as command:
            flash_all.reset_badge(self.badge)
        command.assert_not_called()

    def test_wait_follows_disconnect_then_running_application(self):
        with patch.object(flash_all, "running_ports", side_effect=[set(), {self.port}]), \
             patch.object(flash_all, "isp_ports", return_value=set()):
            self.assertTrue(flash_all.wait_for_application(self.port))

    def test_cached_normal_device_while_still_in_isp_is_not_success(self):
        with patch.object(flash_all, "running_ports", return_value={self.port}), \
             patch.object(flash_all, "isp_ports", return_value={self.port}):
            self.assertFalse(flash_all.wait_for_application(self.port, timeout=0))

    def test_reset_only_cli_never_reboots_into_isp_or_flashes(self):
        with patch.object(flash_all.sys, "argv", ["flash_all.py", "--reset-only"]), \
             patch.object(flash_all, "discover", return_value=[self.badge]), \
             patch.object(flash_all, "reset_badge") as reset, \
             patch.object(flash_all, "request_isp") as enter_isp, \
             patch.object(flash_all, "flash_all") as flash:
            self.assertEqual(flash_all.main(), 0)
        reset.assert_called_once_with(self.badge)
        enter_isp.assert_not_called()
        flash.assert_not_called()

    def test_reset_only_dry_run_does_not_send_reset(self):
        with patch.object(flash_all.sys, "argv", ["flash_all.py", "--reset-only", "--dry-run"]), \
             patch.object(flash_all, "discover", return_value=[self.badge]), \
             patch.object(flash_all, "reset_badge") as reset:
            self.assertEqual(flash_all.main(), 0)
        reset.assert_not_called()

    def test_reset_only_attempts_every_badge_despite_one_failure(self):
        badges = [flash_all.Badge(i, f"AA-0{i}") for i in range(3)]
        with patch.object(flash_all, "discover", return_value=badges), \
             patch.object(flash_all, "reset_badge", side_effect=[None, RuntimeError("reset failed"), None]) as reset:
            with self.assertRaisesRegex(RuntimeError, "could not be confirmed"):
                flash_all.reset_all()
        self.assertEqual(reset.call_count, 3)

    def test_discovery_attaches_port_from_the_device_actually_opened(self):
        def command(*args, **kwargs):
            if args[-1] == "probe":
                return "Device #0: CH582[0x8216]\nDevice #1: CH582[0x8216]\n"
            index = args[args.index("--device") + 1]
            if index == "0":
                return "Found USB Device Bus 001 Device 004: ID 4348:55e0\nChip UID: AA-01\n"
            return "Found USB Device Bus 000 Device 002: ID 4348:55e0\nChip UID: BB-02\n"
        with patch.object(flash_all, "wchisp", side_effect=command), \
             patch.object(flash_all, "isp_port_map", return_value={(0, 2): (0, (1,)), (1, 4): self.port}):
            badges = flash_all.discover()
        self.assertEqual(badges, [self.badge, flash_all.Badge(1, "BB-02", (0, (1,)))])


if __name__ == "__main__":
    unittest.main()
