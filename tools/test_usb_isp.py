import contextlib
import io
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import usb_isp


class UsbError(Exception):
    pass


class UsbIspTest(unittest.TestCase):
    def setUp(self):
        self.device = Mock()
        self.device.bus = 1
        self.device.port_numbers = (2, 3)
        self.device.ctrl_transfer.return_value = usb_isp.INFO_HEADER + bytes(range(8))
        self.core = SimpleNamespace(USBError=UsbError, find=Mock(return_value=[self.device]))
        self.util = Mock()
        self.patch = patch.object(usb_isp, "usb_modules", return_value=(self.core, self.util))
        self.patch.start()
        self.addCleanup(self.patch.stop)

    def test_query_is_read_only_and_reads_uid(self):
        badges = usb_isp.running_badges()
        self.assertEqual(badges[0].uid, "00-01-02-03-04-05-06-07")
        self.assertEqual(badges[0].port, (1, (2, 3)))
        self.core.find.assert_called_once_with(find_all=True, idVendor=0x0416, idProduct=0x5020)
        self.device.ctrl_transfer.assert_called_once_with(0xC0, 0x52, 0x424D, 0x4953, 16, timeout=300)
        self.util.dispose_resources.assert_called_once_with(self.device)

    def test_unknown_firmware_is_never_rebooted(self):
        self.device.ctrl_transfer.return_value = b"not Badge Magic"
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(usb_isp.running_badges(), [])
        self.assertEqual(self.device.ctrl_transfer.call_count, 1)

    def test_older_firmware_stalling_query_is_skipped(self):
        self.device.ctrl_transfer.side_effect = UsbError("stall")
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(usb_isp.running_badges(), [])
        self.util.dispose_resources.assert_called_once_with(self.device)

    def test_isp_ports_only_include_bootloader_vendors(self):
        self.device.idVendor = 0x4348
        other = SimpleNamespace(idVendor=0x1234)
        self.core.find.return_value = [self.device, other]
        self.assertEqual(usb_isp.isp_ports(), {(1, (2, 3))})
        self.core.find.assert_called_once_with(find_all=True, idProduct=0x55E0)
        self.device.ctrl_transfer.assert_not_called()

    def test_isp_port_map_keys_by_bus_and_address(self):
        self.device.idVendor = 0x4348
        self.device.address = 4
        self.assertEqual(usb_isp.isp_port_map(), {(1, 4): (1, (2, 3))})
        self.device.ctrl_transfer.assert_not_called()

    def test_running_port_scan_does_not_send_a_reboot(self):
        self.assertEqual(usb_isp.running_ports(), {(1, (2, 3))})
        self.core.find.assert_called_once_with(find_all=True, idVendor=0x0416, idProduct=0x5020)
        self.device.ctrl_transfer.assert_not_called()

    def test_missing_port_path_allows_count_fallback(self):
        self.device.port_numbers = ()
        self.assertIsNone(usb_isp.usb_port(self.device))

    def test_unsupported_port_lookup_allows_count_fallback(self):
        class NoPortBackend:
            @property
            def port_numbers(self):
                raise NotImplementedError()
        self.assertIsNone(usb_isp.usb_port(NoPortBackend()))

    def test_missing_usb_device_has_an_enumeration_error(self):
        self.core.find.return_value = []
        with self.assertRaisesRegex(RuntimeError, "0416:5020.*visible"):
            usb_isp.running_badges(required=True)
        self.device.ctrl_transfer.assert_not_called()

    def test_present_device_without_capability_has_a_distinct_error(self):
        self.device.ctrl_transfer.return_value = b"unsupported"
        with contextlib.redirect_stderr(io.StringIO()), \
             self.assertRaisesRegex(RuntimeError, "none answered the ISP"):
            usb_isp.running_badges(required=True)

    def test_waits_for_usb_reenumeration_without_rebooting(self):
        self.core.find.side_effect = [[], [self.device]]
        with patch.object(usb_isp.time, "monotonic", side_effect=[0, 0]), \
             patch.object(usb_isp.time, "sleep") as sleep:
            badges = usb_isp.running_badges(wait=5, required=True)
        self.assertEqual(len(badges), 1)
        sleep.assert_called_once_with(0.2)
        self.device.ctrl_transfer.assert_called_once()
        self.assertEqual(self.device.ctrl_transfer.call_args.args[0], 0xC0)

    def test_reboot_sends_exact_vendor_request_and_releases_device(self):
        badge = usb_isp.RunningBadge(self.device, "AA-01")
        usb_isp.request_isp(badge)
        self.device.ctrl_transfer.assert_called_once_with(0x40, 0x52, 0x424D, 0x4953, b"", timeout=1000)
        self.util.dispose_resources.assert_called_once_with(self.device)

    def test_cli_dry_run_never_sends_reboot(self):
        badge = usb_isp.RunningBadge(self.device, "AA-01")
        with patch.object(usb_isp.sys, "argv", ["usb_isp.py", "--dry-run"]), \
             patch.object(usb_isp, "running_badges", return_value=[badge]), \
             patch.object(usb_isp, "request_isp") as reboot, \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(usb_isp.main(), 0)
            reboot.assert_not_called()

    def test_cli_attempts_remaining_badges_after_one_reboot_fails(self):
        badges = [usb_isp.RunningBadge(self.device, uid) for uid in ("AA-01", "BB-02")]
        with patch.object(usb_isp.sys, "argv", ["usb_isp.py"]), \
             patch.object(usb_isp, "running_badges", return_value=badges), \
             patch.object(usb_isp, "request_isp", side_effect=[RuntimeError("failed"), None]) as reboot, \
             contextlib.redirect_stdout(io.StringIO()), \
             contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(usb_isp.main(), 1)
            self.assertEqual(reboot.call_count, 2)

    def test_reboot_failure_is_reported_and_releases_device(self):
        self.device.ctrl_transfer.side_effect = UsbError("permission denied")
        with self.assertRaisesRegex(RuntimeError, "AA-01"):
            usb_isp.request_isp(usb_isp.RunningBadge(self.device, "AA-01"))
        self.util.dispose_resources.assert_called_once_with(self.device)


if __name__ == "__main__":
    unittest.main()
