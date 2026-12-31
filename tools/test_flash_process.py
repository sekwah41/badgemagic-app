import contextlib
import io
import os
import subprocess
import sys
import time
import unittest
from unittest.mock import Mock, patch

import flash_all


class FlasherProcessTest(unittest.TestCase):
    def process(self, output="", returncode=0):
        process = Mock()
        process.returncode = returncode
        process.communicate.return_value = (output, None)
        return process

    def test_live_mode_inherits_terminal_for_native_animated_bars(self):
        process = self.process(None)
        with patch.object(flash_all.subprocess, "Popen", return_value=process) as popen:
            flash_all.wchisp("--device", "0", "flash", "--no-reset", "firmware.bin", live=True, timeout=45)
        options = popen.call_args.kwargs
        self.assertIsNone(options["stdout"])
        self.assertIsNone(options["stderr"])
        self.assertEqual(options["stdin"], subprocess.DEVNULL)
        self.assertEqual(options["start_new_session"], os.name == "posix")
        process.communicate.assert_called_once_with(timeout=45)

    def test_capture_mode_still_parses_probe_and_strips_color(self):
        process = self.process("\x1b[32mDevice #0: CH582[0x8216]\x1b[0m\n")
        with patch.object(flash_all.subprocess, "Popen", return_value=process) as popen:
            result = flash_all.wchisp("--retry", "60", "probe")
        self.assertEqual(result, "Device #0: CH582[0x8216]\n")
        self.assertEqual(popen.call_args.kwargs["stdout"], subprocess.PIPE)
        process.communicate.assert_called_once_with(timeout=75)

    def test_real_hung_child_is_stopped_and_reaped(self):
        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "timed out"):
            flash_all.run_command(
                [sys.executable, "-c", "import time; time.sleep(30)"], timeout=0.1
            )
        self.assertLess(time.monotonic() - started, 3)

    def test_real_child_output_is_captured_without_hardware(self):
        output = flash_all.run_command([sys.executable, "-c", "print('Verify OK')"], timeout=5)
        self.assertEqual(output.strip(), "Verify OK")

    def test_failed_live_flash_never_reports_success(self):
        process = self.process(None, returncode=1)
        with patch.object(flash_all.subprocess, "Popen", return_value=process):
            with self.assertRaisesRegex(RuntimeError, "exit 1"):
                flash_all.wchisp("flash", "firmware.bin", live=True)

    def test_interrupt_stops_child_before_propagating(self):
        process = self.process()
        process.communicate.side_effect = KeyboardInterrupt
        with patch.object(flash_all.subprocess, "Popen", return_value=process), \
             patch.object(flash_all, "stop_process") as stop:
            with self.assertRaises(KeyboardInterrupt):
                flash_all.wchisp("flash", "firmware.bin", live=True)
            stop.assert_called_once_with(process)

    def test_unresponsive_child_escalates_and_cleanup_is_bounded(self):
        process = self.process()
        process.pid = 999999
        process.communicate.side_effect = subprocess.TimeoutExpired("test flasher", 1)
        with patch.object(flash_all.os, "killpg") as killpg:
            flash_all.stop_process(process)
        self.assertEqual(process.communicate.call_count, 2)
        if os.name == "posix":
            self.assertEqual([call.args[1] for call in killpg.call_args_list],
                             [flash_all.signal.SIGTERM, flash_all.signal.SIGKILL])

    def test_cli_timeout_rejects_nonfinite_or_nonpositive_values(self):
        for value in ("0", "-1", "nan", "inf"):
            with self.subTest(value=value), \
                 patch.object(sys, "argv", ["flash_all.py", "firmware.bin", "--flash-timeout", value]), \
                 contextlib.redirect_stderr(io.StringIO()), \
                 self.assertRaises(SystemExit) as error:
                flash_all.main()
            self.assertEqual(error.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
