#!/usr/bin/env python3
"""Manage Easydict Debug app instances and Xcode debugging sessions safely."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
import time

DEBUG_BUNDLE_ID = "com.izual.Easydict-debug"
DEBUG_EXEC_SUFFIX = "/Easydict-debug.app/Contents/MacOS/Easydict-debug"
STATE_RELATIVE_PATH = Path(".tmp/agent-debug-session.json")
DEFAULT_SCHEME = "Easydict"


def load_packages_module(script_dir: Path):
    spec = importlib.util.spec_from_file_location(
        "prewarm_source_packages", script_dir / "prewarm-source-packages.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def default_app_path(repo_root: Path, script_dir: Path) -> Path:
    override = os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH")
    if override:
        derived_data = Path(override)
    else:
        packages = load_packages_module(script_dir)
        derived_data = (
            Path.home()
            / "Library/Developer/Xcode/DerivedData/Easydict-Agent"
            / packages.checkout_dir_name(repo_root)
        )
    return derived_data / "Build/Products/Debug/Easydict-debug.app"


def list_processes() -> list[tuple[int, int, str]]:
    res = subprocess.run(
        ["ps", "-axo", "pid=,ppid=,args="],
        text=True,
        capture_output=True,
        check=True,
    )
    procs: list[tuple[int, int, str]] = []
    for line in res.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        procs.append((pid, ppid, parts[2]))
    return procs


TEST_HOST_ANCESTOR_RE = re.compile(r"(?:^|/)(?:xcodebuild|xctest|XCTRunner)(?:\s|$)", re.IGNORECASE)


def _has_test_host_ancestor(pid: int, proc_map: dict[int, tuple[int, str]]) -> bool:
    visited: set[int] = set()
    cur = proc_map.get(pid, (0, ""))[0]
    while cur > 1 and cur not in visited:
        visited.add(cur)
        parent = proc_map.get(cur)
        if not parent:
            break
        ppid, pargs = parent
        if TEST_HOST_ANCESTOR_RE.search(pargs):
            return True
        cur = ppid
    return False


def find_debug_processes(
    procs: list[tuple[int, int, str]] | None = None
) -> tuple[list[dict], list[dict]]:
    """Return (ui_instances, test_hosts) for running Easydict-debug processes."""
    if procs is None:
        procs = list_processes()
    proc_map = {pid: (ppid, args) for pid, ppid, args in procs}

    # Passive debugger detection from running debugserver / lldb command lines.
    debugger_args = [args for _, _, args in procs if "debugserver" in args or "lldb" in args]

    instances: list[dict] = []
    test_hosts: list[dict] = []
    for pid, ppid, args in procs:
        idx = args.find(DEBUG_EXEC_SUFFIX)
        if idx == -1:
            continue
        end_idx = idx + len(DEBUG_EXEC_SUFFIX)
        if end_idx < len(args) and not args[end_idx].isspace():
            continue
        exec_token = args[:end_idx].strip()
        if not exec_token.startswith("/") or any(
            ch in exec_token for ch in ("\n", "\r", '"', "'", ";", "=", "|", "&", "`", "$")
        ):
            continue
        rest_args = args[end_idx:]
        app_bundle = exec_token[: -len("/Contents/MacOS/Easydict-debug")]

        is_test_host = (
            ".xctest/" in exec_token
            or "PlugIns/" in exec_token
            or "XCTest" in rest_args
            or _has_test_host_ancestor(pid, proc_map)
        )
        pid_pat = re.compile(rf"(?:--attach=|-p\s+|\s){pid}(?:\s|$)")
        parent_args = proc_map.get(ppid, (0, ""))[1]
        is_debugged = (
            any(pid_pat.search(dbg) for dbg in debugger_args)
            or "debugserver" in parent_args
            or "lldb" in parent_args
            or "Xcode" in parent_args
        )
        record = {
            "pid": pid,
            "ppid": ppid,
            "executable": exec_token,
            "app_path": app_bundle,
            "debugger_attached": is_debugged,
            "is_test_host": is_test_host,
        }
        if is_test_host:
            test_hosts.append(record)
        else:
            instances.append(record)
    return instances, test_hosts


def find_debug_instances(procs: list[tuple[int, int, str]] | None = None) -> list[dict]:
    """Return running com.izual.Easydict-debug UI app instances (excludes test hosts & release app)."""
    instances, _ = find_debug_processes(procs)
    return instances


def is_xcode_running() -> bool:
    res = subprocess.run(["pgrep", "-x", "Xcode"], capture_output=True, check=False)
    return res.returncode == 0


def run_xcode_applescript(script: str) -> tuple[bool, str]:
    if not is_xcode_running():
        return False, "Xcode is not running"
    res = subprocess.run(["osascript", "-e", script], text=True, capture_output=True, check=False)
    if res.returncode != 0:
        return False, (res.stderr or res.stdout).strip()
    return True, res.stdout.strip()


def inspect_xcode_workspaces() -> list[dict]:
    if not is_xcode_running():
        return []
    script = """
tell application "Xcode"
    set outLines to {}
    repeat with ws in workspace documents
        set wsPath to ""
        try
            set wsPath to path of ws
        end try
        set schemeName to ""
        try
            set schemeName to name of active scheme of ws
        end try
        set isRunning to false
        try
            repeat with actionRes in scheme action results of ws
                if status of actionRes is running then
                    set isRunning to true
                end if
            end repeat
        end try
        set end of outLines to (wsPath & tab & schemeName & tab & (isRunning as string))
    end repeat
    set AppleScript's text item delimiters to linefeed
    return outLines as text
end tell
"""
    ok, output = run_xcode_applescript(script)
    if not ok or not output:
        return []
    workspaces: list[dict] = []
    for line in output.splitlines():
        parts = line.split("\t")
        if len(parts) < 3 or not parts[0]:
            continue
        workspaces.append(
            {
                "workspace_path": parts[0],
                "scheme": parts[1],
                "scheme_running": parts[2].lower() == "true",
            }
        )
    return workspaces


def find_easydict_xcode_workspace(
    workspaces: list[dict] | None = None, *, require_running: bool = False
) -> tuple[dict | None, str | None]:
    if workspaces is None:
        workspaces = inspect_xcode_workspaces()
    easydict_ws = [
        ws
        for ws in workspaces
        if Path(ws["workspace_path"]).name in {"Easydict.xcworkspace", "Easydict.xcodeproj"}
        or ws.get("scheme") == DEFAULT_SCHEME
    ]
    if not easydict_ws:
        return None, None
    running = [ws for ws in easydict_ws if ws.get("scheme_running")]
    if len(running) == 1:
        return running[0], None
    if len(running) > 1:
        return None, "Multiple running Easydict Xcode workspace sessions; ownership ambiguous."
    if require_running:
        return None, "No running Easydict Xcode workspace session; ownership ambiguous."
    if len(easydict_ws) == 1:
        return easydict_ws[0], None
    return None, "Multiple open Easydict Xcode workspaces; ownership ambiguous."


def read_session_state(state_path: Path) -> dict:
    if not state_path.is_file():
        return {}
    try:
        data = json.loads(state_path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def write_session_state(state_path: Path, payload: dict) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        dir=state_path.parent,
        prefix=".debug-session-",
        suffix=".tmp",
        delete=False,
        mode="w",
        encoding="utf-8",
    ) as handle:
        json.dump(payload, handle, indent=2)
        handle.write("\n")
        tmp_path = Path(handle.name)
    os.replace(tmp_path, state_path)


def verify_app_bundle(app_path: Path) -> tuple[bool, str]:
    if not app_path.is_dir():
        return False, f"App bundle does not exist: {app_path}"
    plist_path = app_path / "Contents/Info.plist"
    if not plist_path.is_file():
        return False, f"Missing Info.plist: {plist_path}"
    try:
        with plist_path.open("rb") as handle:
            info = plistlib.load(handle)
    except Exception as exc:
        return False, f"Failed to parse Info.plist: {exc}"
    bundle_id = info.get("CFBundleIdentifier")
    if bundle_id != DEBUG_BUNDLE_ID:
        return False, f"Refusing non-debug bundle ID {bundle_id!r} (expected {DEBUG_BUNDLE_ID!r})"
    return True, bundle_id


def wait_for_pid_exit(pid: int, timeout: float = 10.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            pass
        time.sleep(0.2)
    return False


def terminate_debug_pid(pid: int, *, try_graceful_appleevent: bool = False) -> bool:
    if try_graceful_appleevent:
        subprocess.run(
            ["osascript", "-e", f'tell application id "{DEBUG_BUNDLE_ID}" to quit'],
            capture_output=True,
            check=False,
        )
        if wait_for_pid_exit(pid, timeout=3.0):
            return True
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return wait_for_pid_exit(pid, timeout=10.0)


def cmd_status(repo_root: Path, script_dir: Path, as_json: bool) -> int:
    instances, test_hosts = find_debug_processes()
    app_path = default_app_path(repo_root, script_dir)
    xcode_state, xcode_note = find_easydict_xcode_workspace()
    session_state = read_session_state(repo_root / STATE_RELATIVE_PATH)
    payload = {
        "bundle_id": DEBUG_BUNDLE_ID,
        "default_app_path": str(app_path),
        "default_app_exists": app_path.is_dir(),
        "running_instances": instances,
        "running_test_hosts": test_hosts,
        "xcode": xcode_state,
        "xcode_note": xcode_note,
        "session_state": session_state,
    }
    if as_json:
        print(json.dumps(payload, indent=2, ensure_ascii=False))
    else:
        print(f"Default app: {app_path} (exists={app_path.is_dir()})")
        print(f"Running {DEBUG_BUNDLE_ID} instances: {len(instances)} (test hosts: {len(test_hosts)})")
        for inst in instances:
            print(
                f"  PID={inst['pid']} attached={inst['debugger_attached']} path={inst['executable']}"
            )
        for host in test_hosts:
            print(f"  [test-host] PID={host['pid']} path={host['executable']}")
        if xcode_state:
            print(
                f"Xcode Easydict workspace: {xcode_state['workspace_path']} "
                f"(scheme={xcode_state['scheme']}, running={xcode_state['scheme_running']})"
            )
        elif xcode_note:
            print(f"Xcode Easydict workspace: {xcode_note}")
        else:
            print("Xcode Easydict workspace: none/not running")
    return 0


def cmd_stop(repo_root: Path) -> int:
    instances = find_debug_instances()
    if not instances:
        print(f"No running {DEBUG_BUNDLE_ID} instances found.")
        return 0

    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    attached = [inst for inst in instances if inst["debugger_attached"]]
    standalone = [inst for inst in instances if not inst["debugger_attached"]]

    if attached:
        if len(attached) > 1:
            print("Multiple debugger-attached Easydict-debug instances; ownership ambiguous.", file=sys.stderr)
            return 1
        xcode_state, xcode_note = find_easydict_xcode_workspace(require_running=True)
        if not xcode_state or not xcode_state.get("workspace_path"):
            reason = xcode_note or "Easydict Xcode workspace could not be confirmed."
            print(f"Debugger-attached instance found, but {reason}", file=sys.stderr)
            return 1
        ws_path = xcode_state["workspace_path"]
        ok, detail = run_xcode_applescript(
            f'tell application "Xcode" to stop (first workspace document whose path is {json.dumps(ws_path)})'
        )
        if not ok:
            print(f"Failed to stop Xcode debug session cleanly: {detail}", file=sys.stderr)
            return 1
        if not wait_for_pid_exit(attached[0]["pid"], timeout=12.0):
            print(f"Attached PID {attached[0]['pid']} did not exit after Xcode stop.", file=sys.stderr)
            return 1
        state.pop("launched_pid", None)
        state.pop("launched_app_path", None)
        state["stopped_xcode_workspace"] = ws_path
        state["stopped_xcode_scheme"] = xcode_state.get("scheme") or DEFAULT_SCHEME
        write_session_state(state_path, state)
        print(f"Stopped Xcode debug session for {ws_path} (PID {attached[0]['pid']}).")

    single_remaining = len(instances) == 1 and not attached
    for inst in standalone:
        if not terminate_debug_pid(inst["pid"], try_graceful_appleevent=single_remaining):
            print(f"Standalone PID {inst['pid']} did not exit cleanly.", file=sys.stderr)
            return 1
        if state.get("launched_pid") == inst["pid"]:
            state.pop("launched_pid", None)
            state.pop("launched_app_path", None)
            write_session_state(state_path, state)
        print(f"Stopped standalone {DEBUG_BUNDLE_ID} instance (PID {inst['pid']}).")

    return 0


def cmd_launch(repo_root: Path, script_dir: Path, app_path_arg: str | None, allow_multiple: bool) -> int:
    app_path = Path(app_path_arg).expanduser().resolve() if app_path_arg else default_app_path(repo_root, script_dir)
    ok, detail = verify_app_bundle(app_path)
    if not ok:
        print(detail, file=sys.stderr)
        return 1

    existing = find_debug_instances()
    if existing and not allow_multiple:
        pids = ", ".join(str(inst["pid"]) for inst in existing)
        print(
            f"Refusing to launch: {DEBUG_BUNDLE_ID} already running (PID: {pids}). Run stop first or pass --allow-multiple.",
            file=sys.stderr,
        )
        return 1

    before_pids = {inst["pid"] for inst in existing}
    open_cmd = ["open"]
    if allow_multiple:
        open_cmd.append("-n")
    open_cmd.append(str(app_path))
    res = subprocess.run(open_cmd, text=True, capture_output=True, check=False)
    if res.returncode != 0:
        print(f"Failed to launch {app_path}: {(res.stderr or res.stdout).strip()}", file=sys.stderr)
        return 1

    expected_exec = str(app_path / "Contents/MacOS/Easydict-debug")
    launched: dict | None = None
    deadline = time.monotonic() + 10.0
    while time.monotonic() < deadline:
        current = find_debug_instances()
        for inst in current:
            if inst["pid"] not in before_pids and inst["executable"] == expected_exec:
                launched = inst
                break
        if launched:
            break
        time.sleep(0.25)

    if not launched:
        print(f"Launched {app_path}, but failed to confirm running PID matching {expected_exec}.", file=sys.stderr)
        return 1

    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    state["launched_pid"] = launched["pid"]
    state["launched_app_path"] = str(app_path)
    write_session_state(state_path, state)
    print(f"Launched {DEBUG_BUNDLE_ID}: PID={launched['pid']} path={launched['executable']}")
    return 0


def _git_porcelain(repo_dir: Path) -> str | None:
    res = subprocess.run(
        ["git", "--no-optional-locks", "-C", str(repo_dir), "status", "--porcelain=v1"],
        text=True,
        capture_output=True,
        check=False,
    )
    return res.stdout if res.returncode == 0 else None


def cmd_cleanup(repo_root: Path, no_restore: bool, timeout_seconds: float) -> int:
    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    launched_pid = state.get("launched_pid")

    if launched_pid is not None:
        current = {inst["pid"]: inst for inst in find_debug_instances()}
        if launched_pid in current:
            if not terminate_debug_pid(int(launched_pid), try_graceful_appleevent=(len(current) == 1)):
                print(f"Failed to stop test instance PID {launched_pid}.", file=sys.stderr)
                return 1
            print(f"Exited test instance PID {launched_pid}.")
        else:
            print(f"Test instance PID {launched_pid} is already exited.")

    ws_path = state.get("stopped_xcode_workspace")
    if ws_path and not no_restore:
        target_ws = next(
            (
                ws
                for ws in inspect_xcode_workspaces()
                if Path(ws["workspace_path"]).resolve() == Path(ws_path).resolve()
            ),
            None,
        )
        if not target_ws:
            print(f"Xcode restore status: not_started (Xcode or workspace unavailable for {ws_path})", file=sys.stderr)
            return 1
        if target_ws.get("scheme_running") or find_debug_instances():
            print("Xcode restore status: not_started (user already started an active run/instance)")
            state_path.unlink(missing_ok=True)
            return 0
        if target_ws.get("scheme") != DEFAULT_SCHEME:
            print(
                f"Xcode restore status: not_started (active scheme {target_ws.get('scheme')!r} != {DEFAULT_SCHEME!r})",
                file=sys.stderr,
            )
            return 1

        ws_repo_root = Path(ws_path).resolve().parent
        is_cross_worktree = ws_repo_root != repo_root.resolve()
        pre_status = _git_porcelain(ws_repo_root) if is_cross_worktree else None

        ok, detail = run_xcode_applescript(
            f'tell application "Xcode" to run (first workspace document whose path is {json.dumps(ws_path)})'
        )
        if not ok:
            print(f"Xcode restore status: start_failed ({detail})", file=sys.stderr)
            return 1
        attached_pid: int | None = None
        deadline = time.monotonic() + timeout_seconds
        while time.monotonic() < deadline:
            attached = [inst for inst in find_debug_instances() if inst["debugger_attached"]]
            if attached:
                attached_pid = attached[0]["pid"]
                break
            time.sleep(0.5)

        if is_cross_worktree and pre_status is not None:
            post_status = _git_porcelain(ws_repo_root)
            if post_status != pre_status:
                print(
                    f"Cross-worktree note: original worktree status changed after Xcode run "
                    f"(likely SwiftFormat build phase in {ws_repo_root})."
                )
            else:
                print(f"Cross-worktree note: original worktree status unchanged ({ws_repo_root}).")

        if attached_pid is None:
            print("Xcode restore status: started_unconfirmed (did not observe attached Easydict-debug PID)", file=sys.stderr)
            return 1
        print(f"Xcode restore status: restored (PID={attached_pid}, workspace={ws_path})")

    state_path.unlink(missing_ok=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Manage Easydict-debug app instances and Xcode sessions.")
    subparsers = parser.add_subparsers(dest="command", required=True)

    status_p = subparsers.add_parser("status", help="Inspect running Easydict-debug instances and Xcode state.")
    status_p.add_argument("--json", action="store_true", help="Output JSON.")

    subparsers.add_parser("stop", help="Stop running Easydict-debug instances cleanly.")

    launch_p = subparsers.add_parser("launch", help="Launch built Easydict-debug.app and verify PID.")
    launch_p.add_argument("--app-path", help="Explicit path to Easydict-debug.app.")
    launch_p.add_argument("--allow-multiple", action="store_true", help="Pass open -n to allow multiple instances.")

    cleanup_p = subparsers.add_parser("cleanup", help="Exit launched instance and restore prior Xcode session if stopped.")
    cleanup_p.add_argument("--no-restore", action="store_true", help="Skip restoring previously stopped Xcode session.")
    cleanup_p.add_argument(
        "--timeout", type=float, default=90.0, help="Seconds to wait for Xcode re-attachment (default: 90)."
    )

    args = parser.parse_args(argv)
    script_dir = Path(__file__).resolve().parent
    repo_root = script_dir.parents[1].resolve()

    if args.command == "status":
        return cmd_status(repo_root, script_dir, args.json)
    if args.command == "stop":
        return cmd_stop(repo_root)
    if args.command == "launch":
        return cmd_launch(repo_root, script_dir, args.app_path, args.allow_multiple)
    if args.command == "cleanup":
        return cmd_cleanup(repo_root, args.no_restore, args.timeout)
    return 2


if __name__ == "__main__":
    sys.exit(main())
