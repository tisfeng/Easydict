"""Regression tests for overlapping Debug sessions in linked worktrees."""
import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("debug_app", Path(__file__).resolve().parents[1] / "agent-debug-app.py")
debug = importlib.util.module_from_spec(spec)
spec.loader.exec_module(debug)


class DebugOwnershipTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.a, self.b = (Path(temp.name).resolve() / name for name in ("A", "B with spaces"))
        records = b"".join(b"worktree " + bytes(root) + b"\0HEAD abc\0\0" for root in (self.a, self.b))
        listing = patch.object(debug.subprocess, "check_output", return_value=records)
        listing.start()
        self.addCleanup(listing.stop)
        self.active = {"pid": 42, "app_path": "/A.app", "debugger_attached": False}
        self.state = self.a / debug.STATE_RELATIVE_PATH
        debug.write_session_state(self.state, {
            "launched_pid": 42, "launched_app_path": "/A.app", "stopped_xcode_workspace": "/A.xcworkspace"
        })

    def test_default_launch_and_stop_leave_other_worktree_running(self):
        with (patch.object(debug, "verify_app_bundle", return_value=(True, "")),
              patch.object(debug.os, "access", return_value=True),
              patch.object(debug, "list_processes", return_value=[]),
              patch.object(debug, "find_debug_processes", return_value=([self.active], [])),
              patch.object(debug, "terminate_debug_app") as terminate,
              patch.object(debug.subprocess, "run") as launch):
            self.assertEqual(debug.cmd_launch(self.b, "/B.app", False), 1)
            self.assertEqual(debug.cmd_stop(self.b), 1)
            terminate.assert_not_called()
            launch.assert_not_called()
            self.assertEqual(debug.read_session_state(self.state)["launched_pid"], 42)

    def test_owner_and_stale_pid_do_not_block_replacement(self):
        self.assertIsNone(debug.other_debug_owner(self.a, [self.active]))
        self.assertIsNone(debug.other_debug_owner(self.b, [dict(self.active, app_path="/new.app")]))
        self.assertIsNone(debug.other_debug_owner(self.b, [dict(self.active, pid=43)]))

    def test_overlapping_cleanup_preserves_restore_until_other_worktree_exits(self):
        workspace = {"workspace_path": "/A.xcworkspace", "scheme": debug.DEFAULT_SCHEME}
        for owner_first in (True, False):
            with self.subTest(owner_first=owner_first):
                debug.write_session_state(self.state, {"stopped_xcode_workspace": "/A.xcworkspace"})
                debug.write_session_state(self.b / debug.STATE_RELATIVE_PATH, {
                    "launched_pid": 43, "launched_app_path": "/B.app"
                })
                live = [dict(self.active, pid=43, app_path="/B.app")]
                with (patch.object(debug, "find_debug_instances", side_effect=lambda: list(live)),
                      patch.object(debug, "terminate_debug_app", side_effect=lambda app: live.remove(app) is None),
                      patch.object(debug, "inspect_xcode_workspaces", return_value=[workspace]),
                      patch.object(debug, "run_xcode_applescript", return_value=(True, "")) as restore,
                      patch.object(debug, "_poll_until", return_value=44)):
                    if owner_first:
                        self.assertEqual(debug.cmd_cleanup(self.a, False, 0), 1)
                        self.assertTrue(self.state.exists())
                        restore.assert_not_called()
                    self.assertEqual(debug.cmd_cleanup(self.b, False, 0), 0)
                    self.assertEqual(debug.cmd_cleanup(self.a, False, 0), 0)
                    restore.assert_called_once()
                    self.assertFalse(self.state.exists())


if __name__ == "__main__":
    unittest.main()
