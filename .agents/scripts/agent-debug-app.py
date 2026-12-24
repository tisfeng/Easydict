#!/usr/bin/python3 -B
"""Manage Easydict Debug app instances and Xcode debugging sessions safely."""

from __future__ import annotations

import argparse, fcntl, json, os, plistlib, re, signal, subprocess, sys, time
from pathlib import Path

import xcode_packages as packages
import xcode_verification as verification

DEBUG_BUNDLE_ID = "com.izual.Easydict-debug"
DEBUG_EXEC_SUFFIX = "/Easydict-debug.app/Contents/MacOS/Easydict-debug"
STATE_RELATIVE_PATH = Path(".tmp/agent-debug-session.json")
DEFAULT_SCHEME = "Easydict"
XCODE_BUNDLE_ID = "com.apple.dt.Xcode"
XCODE_PROC_RE = re.compile(r"(?:^|/)Xcode[^/]*\.app/Contents/MacOS/Xcode(?:\s|$)")
TEST_HOST_ANCESTOR_RE = re.compile(r"(?:^|/)(?:xcodebuild|xctest|XCTRunner)(?:\s|$)", re.IGNORECASE)
_XCODE_WS_SCRIPT = (
    f'tell application id "{XCODE_BUNDLE_ID}"\nset out to {{}}\nrepeat with ws in workspace documents\n'
    'set {p, s, r} to {"", "", false}\ntry\nset p to path of ws\nend try\ntry\nset s to name of active scheme of ws\nend try\n'
    'try\nrepeat with ar in scheme action results of ws\nif status of ar is running then set r to true\nend repeat\nend try\n'
    'set end of out to (p & tab & s & tab & (r as string))\nend repeat\n'
    "set AppleScript's text item delimiters to linefeed\nreturn out as text\nend tell"
)


def _err(msg: str) -> int:
    print(msg, file=sys.stderr)
    return 1


def default_app_path(repo_root: Path) -> Path:
    if override := os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH"):
        return Path(override) / "Build/Products/Debug/Easydict-debug.app"
    dd_name = packages.checkout_dir_name(repo_root)
    return Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent" / dd_name / "Build/Products/Debug/Easydict-debug.app"


def check_signature(app: Path, team: str | None) -> bool:
    if subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(app)]).returncode:
        return False
    if not team:
        return True
    details = subprocess.run(["/usr/bin/codesign", "-dv", str(app)], capture_output=True, text=True)
    return details.returncode == 0 and f"TeamIdentifier={team}" in details.stderr.splitlines()


def list_processes() -> list[tuple[int, int, str]]:
    res = subprocess.run(["ps", "-axo", "pid=,ppid=,args="], text=True, capture_output=True, check=True)
    return [(int(p[0]), int(p[1]), p[2]) for l in res.stdout.splitlines() if len(p := l.strip().split(None, 2)) == 3 and p[0].isdigit() and p[1].isdigit()]


def _has_test_host_ancestor(pid: int, proc_map: dict[int, tuple[int, str]]) -> bool:
    visited, cur = set(), proc_map.get(pid, (0, ""))[0]
    while cur > 1 and cur not in visited and (parent := proc_map.get(cur)):
        visited.add(cur)
        if TEST_HOST_ANCESTOR_RE.search(parent[1]):
            return True
        cur = parent[0]
    return False


def _is_test_host(pid: int) -> bool:
    # macOS also launches XCTest hosts via launchd, without test arguments or an xcodebuild ancestor.
    result = subprocess.run(["ps", "eww", "-p", str(pid), "-o", "command="], capture_output=True)
    if result.returncode and not wait_for_pid_exit(pid, timeout=0):
        raise SystemExit(f"Cannot determine whether PID {pid} is an XCTest host.")
    return bool(re.search(rb"\sXCTest(?:SessionIdentifier|ConfigurationFilePath|BundlePath)=", result.stdout))


def find_debug_processes(procs: list[tuple[int, int, str]] | None = None) -> tuple[list[dict], list[dict]]:
    """Return (ui_instances, test_hosts) for running Easydict-debug processes."""
    procs = list_processes() if procs is None else procs
    proc_map = {pid: (ppid, args) for pid, ppid, args in procs}
    dbg_args = [a for _, _, a in procs if "debugserver" in a or "lldb" in a]
    instances, test_hosts = [], []
    for pid, ppid, args in procs:
        if (idx := args.find(DEBUG_EXEC_SUFFIX)) == -1:
            continue
        end_idx = idx + len(DEBUG_EXEC_SUFFIX)
        if (end_idx < len(args) and not args[end_idx].isspace()) or not (exe := args[:end_idx].strip()).startswith("/"):
            continue
        is_host = ".xctest/" in exe or "PlugIns/" in exe or "XCTest" in args[end_idx:] or _has_test_host_ancestor(pid, proc_map) or _is_test_host(pid)
        p_args = proc_map.get(ppid, (0, ""))[1]
        pid_pat = re.compile(rf"(?:^|[\s=]){pid}(?:\s|$)")
        is_dbg = any(pid_pat.search(d) for d in dbg_args) or any(t in p_args for t in ("debugserver", "lldb", "Xcode"))
        rec = {"pid": pid, "ppid": ppid, "executable": exe, "app_path": exe[:-len("/Contents/MacOS/Easydict-debug")], "debugger_attached": is_dbg, "is_test_host": is_host}
        (test_hosts if is_host else instances).append(rec)
    return instances, test_hosts


def find_debug_instances(procs: list[tuple[int, int, str]] | None = None) -> list[dict]:
    return find_debug_processes(procs)[0]


def _xcode_in_procs(procs: list[tuple[int, int, str]]) -> bool:
    return any(a == "Xcode" or bool(XCODE_PROC_RE.search(a)) for _, _, a in procs)


def run_xcode_applescript(script: str, *, xcode_running: bool | None = None) -> tuple[bool, str]:
    if not (_xcode_in_procs(list_processes()) if xcode_running is None else xcode_running):
        return False, "Xcode is not running"
    res = subprocess.run(["osascript", "-e", script], text=True, capture_output=True, check=False)
    return (True, res.stdout.strip()) if res.returncode == 0 else (False, (res.stderr or res.stdout).strip())


def inspect_xcode_workspaces(xcode_running: bool | None = None) -> list[dict]:
    ok, output = run_xcode_applescript(_XCODE_WS_SCRIPT, xcode_running=xcode_running)
    return [{"workspace_path": p[0], "scheme": p[1], "scheme_running": p[2].lower() == "true"} for l in output.splitlines() if ok and output and len(p := l.split("\t")) >= 3 and p[0]]


def find_easydict_xcode_workspace(workspaces: list[dict] | None = None, *, xcode_running: bool | None = None) -> tuple[dict | None, str | None]:
    workspaces = inspect_xcode_workspaces(xcode_running=xcode_running) if workspaces is None else workspaces
    ws_list = [w for w in workspaces if Path(w["workspace_path"]).name == "Easydict.xcodeproj" or w.get("scheme") == DEFAULT_SCHEME]
    if not ws_list:
        return None, None
    running = [w for w in ws_list if w.get("scheme_running")]
    if len(running) == 1:
        return running[0], None
    if len(running) > 1:
        return None, "Multiple running Easydict Xcode workspace sessions; ownership ambiguous."
    return (ws_list[0], None) if len(ws_list) == 1 else (None, "Multiple open Easydict Xcode workspaces; ownership ambiguous.")


def read_session_state(state_path: Path) -> dict:
    try:
        return data if isinstance(data := json.loads(state_path.read_text(encoding="utf-8")), dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def write_session_state(state_path: Path, payload: dict) -> None:
    state_path.parent.mkdir(parents=True, exist_ok=True)
    state_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def verify_app_bundle(app_path: Path) -> tuple[bool, str]:
    if not (plist_path := app_path / "Contents/Info.plist").is_file():
        return False, f"App bundle or Info.plist missing: {app_path}"
    try:
        with plist_path.open("rb") as handle:
            bundle_id = plistlib.load(handle).get("CFBundleIdentifier")
    except Exception as exc:
        return False, f"Failed to parse Info.plist: {exc}"
    return (True, bundle_id) if bundle_id == DEBUG_BUNDLE_ID else (False, f"Refusing non-debug bundle ID {bundle_id!r} (expected {DEBUG_BUNDLE_ID!r})")


def _poll_until(predicate, timeout: float):
    delay, deadline = 0.02, time.monotonic() + timeout
    while True:
        if result := predicate():
            return result
        if (rem := deadline - time.monotonic()) <= 0:
            return None
        time.sleep(min(delay, rem))
        delay = min(delay * 2, 0.2)


def wait_for_pid_exit(pid: int, timeout: float = 10.0) -> bool:
    def gone() -> bool:
        try:
            os.kill(pid, 0)
            return False
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
    return bool(_poll_until(gone, timeout))


def terminate_debug_app(instance: dict) -> bool:
    """Quit only the original Debug PID, never another bundle instance or its debugger."""
    pid = instance["pid"]
    current = next((app for app in find_debug_instances() if app["pid"] == pid), None)
    if not current:
        return wait_for_pid_exit(pid, timeout=1)
    if current["executable"] != instance["executable"] or not verify_app_bundle(Path(current["app_path"]))[0]:
        return False
    script = (
        'ObjC.import("AppKit");'
        f'const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier({pid});'
        f'if (ObjC.unwrap(app.bundleIdentifier) !== "{DEBUG_BUNDLE_ID}") throw Error("Unexpected app");'
        'app.terminate;'
    )
    result = subprocess.run(["osascript", "-l", "JavaScript", "-e", script], capture_output=True)
    if result.returncode:
        return wait_for_pid_exit(pid, timeout=1)
    if wait_for_pid_exit(pid, timeout=3):
        return True
    if not any(i["pid"] == pid and i["executable"] == instance["executable"] for i in find_debug_instances()):
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return wait_for_pid_exit(pid)


def debug_workspace(instance: dict) -> Path | None:
    """Resolve the owning workspace even when Xcode reports no running scheme action."""
    app = Path(instance["app_path"])
    try:
        with (app.parents[3] / "info.plist").open("rb") as handle:
            return Path(plistlib.load(handle)["WorkspacePath"]).resolve()
    except (OSError, KeyError, TypeError, plistlib.InvalidFileException):
        return None


def cmd_status(repo_root: Path, as_json: bool) -> int:
    procs = list_processes()
    instances, test_hosts = find_debug_processes(procs)
    app_path = default_app_path(repo_root)
    xcode_state, xcode_note = find_easydict_xcode_workspace(xcode_running=_xcode_in_procs(procs))
    session_state = read_session_state(repo_root / STATE_RELATIVE_PATH)
    if as_json:
        print(json.dumps({"bundle_id": DEBUG_BUNDLE_ID, "default_app_path": str(app_path), "default_app_exists": app_path.is_dir(), "running_instances": instances, "running_test_hosts": test_hosts, "xcode": xcode_state, "xcode_note": xcode_note, "session_state": session_state}, indent=2, ensure_ascii=False))
        return 0
    print(f"Default app: {app_path} (exists={app_path.is_dir()})\nRunning {DEBUG_BUNDLE_ID} instances: {len(instances)} (test hosts: {len(test_hosts)})")
    for i in instances:
        print(f"  PID={i['pid']} attached={i['debugger_attached']} path={i['executable']}")
    for h in test_hosts:
        print(f"  [test-host] PID={h['pid']} path={h['executable']}")
    print(f"Xcode Easydict workspace: {xcode_state['workspace_path']} (scheme={xcode_state['scheme']}, running={xcode_state['scheme_running']})" if xcode_state else f"Xcode Easydict workspace: {xcode_note or 'none/not running'}")
    return 0


def other_debug_owner(repo_root: Path, instances: list[dict]) -> Path | None:
    """Check existing per-worktree records under the shared command lock."""
    if not instances:
        return None
    records = subprocess.check_output(
        ["git", "-C", str(repo_root), "worktree", "list", "--porcelain", "-z"]
    )
    for field in records.split(b"\0"):
        if not field.startswith(b"worktree "):
            continue
        root = Path(os.fsdecode(field.removeprefix(b"worktree "))).resolve()
        if root == repo_root:
            continue
        path = root / STATE_RELATIVE_PATH
        try:
            state = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            continue
        except (OSError, ValueError) as exc:
            raise SystemExit(f"Cannot verify Debug ownership in {path}: {exc}") from exc
        if not isinstance(state, dict):
            raise SystemExit(f"Invalid Debug session in {path}")
        if any(i["pid"] == state.get("launched_pid") and i["app_path"] == state.get("launched_app_path")
               for i in instances):
            return root
    return None


def cmd_stop(repo_root: Path) -> int:
    procs = list_processes()
    instances, test_hosts = find_debug_processes(procs)
    if not instances:
        print(f"No running {DEBUG_BUNDLE_ID} instances found.")
        return 0
    if owner := other_debug_owner(repo_root, instances):
        return _err(f"Debug is managed by {owner}. Wait for cleanup in that worktree.")
    for instance in instances:
        ok, detail = verify_app_bundle(Path(instance["app_path"]))
        if not ok:
            return _err(detail)

    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    attached = [i for i in instances if i["debugger_attached"]]
    if attached:
        owners = {debug_workspace(i) for i in attached}
        if len(owners) != 1 or None in owners:
            return _err("Cannot identify a single workspace for attached Debug instances.")
        owner = owners.pop()
        workspace = next((ws for ws in inspect_xcode_workspaces() if Path(ws["workspace_path"]).resolve() == owner), None)
        if not workspace or workspace["scheme"] != DEFAULT_SCHEME:
            return _err(f"Cannot confirm the Easydict scheme for {owner}.")
        if any(debug_workspace(host) == owner for host in test_hosts):
            return _err("The same workspace is running tests. Retry when they finish.")
        ws_path = workspace["workspace_path"]
        ok, detail = run_xcode_applescript(
            f'tell application id "{XCODE_BUNDLE_ID}" to stop (first workspace document whose path is {json.dumps(ws_path)})'
        )
        if not ok:
            return _err(f"Failed to stop Xcode debug session cleanly: {detail}")
        state["stopped_xcode_workspace"], state["stopped_xcode_scheme"] = ws_path, DEFAULT_SCHEME
        write_session_state(state_path, state)
        _poll_until(lambda: not any(i["debugger_attached"] for i in find_debug_instances()), timeout=3)

    # Xcode Stop may leave earlier runs attached. Recheck each original PID before requesting exit.
    for instance in instances:
        if not terminate_debug_app(instance):
            return _err(f"Debug PID {instance['pid']} did not exit. No replacement launched.")
        if state.get("launched_pid") == instance["pid"]:
            state.pop("launched_pid", None)
            state.pop("launched_app_path", None)
            write_session_state(state_path, state)
        print(f"Stopped {DEBUG_BUNDLE_ID} PID={instance['pid']}")
    if find_debug_instances():
        return _err("Another Debug instance appeared during shutdown. No replacement launched.")
    return 0


def cmd_launch(repo_root: Path, app_path_arg: str | None, allow_multiple: bool) -> int:
    app_path = Path(app_path_arg).expanduser().resolve() if app_path_arg else default_app_path(repo_root)
    ok, detail = verify_app_bundle(app_path)
    if not ok:
        return _err(detail)
    expected_exec = str(app_path / "Contents/MacOS/Easydict-debug")
    if not os.access(expected_exec, os.X_OK):
        return _err(f"Missing Debug executable: {expected_exec}")
    if not allow_multiple and cmd_stop(repo_root):
        return 1
    existing, test_hosts = find_debug_processes()
    before_pids = {i["pid"] for i in existing}
    if before_pids and not allow_multiple:
        return _err("Another Debug instance appeared before launch.")
    # LaunchServices would otherwise activate the XCTest host instead of launching the UI.
    res = subprocess.run(["open", *(["-n"] if allow_multiple or test_hosts else []), str(app_path)], text=True, capture_output=True, check=False)
    if res.returncode != 0:
        return _err(f"Failed to launch {app_path}: {(res.stderr or res.stdout).strip()}")
    if not (launched := _poll_until(lambda: next((i for i in find_debug_instances() if i["pid"] not in before_pids and i["executable"] == expected_exec), None), timeout=10.0)):
        return _err(f"Launched {app_path}, but failed to confirm running PID matching {expected_exec}.")
    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    running = find_debug_instances()
    if not any(i["pid"] == launched["pid"] and i["executable"] == expected_exec for i in running):
        return _err("Debug process exited during launch.")
    if not allow_multiple and len(running) != 1:
        terminate_debug_app(launched)
        return _err("A concurrent Debug launch was detected. Check status before retrying.")
    state["launched_pid"], state["launched_app_path"] = launched["pid"], str(app_path)
    write_session_state(state_path, state)
    print(f"Launched {DEBUG_BUNDLE_ID}: PID={launched['pid']} path={launched['executable']}")
    return 0


def cmd_cleanup(repo_root: Path, no_restore: bool, timeout_seconds: float) -> int:
    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
    if (launched_pid := state.get("launched_pid")) is not None:
        current = {i["pid"]: i for i in find_debug_instances()}
        if launched_pid in current:
            if current[launched_pid]["app_path"] != state.get("launched_app_path") or not terminate_debug_app(current[launched_pid]):
                return _err(f"Failed to stop test instance PID {launched_pid}.")
            print(f"Exited test instance PID {launched_pid}.")
        else:
            print(f"Test instance PID {launched_pid} is already exited.")
    if (ws_path := state.get("stopped_xcode_workspace")) and not no_restore:
        target_ws = next((w for w in inspect_xcode_workspaces() if Path(w["workspace_path"]).resolve() == Path(ws_path).resolve()), None)
        if not target_ws:
            return _err(f"Xcode restore status: not_started (Xcode or workspace unavailable for {ws_path})")
        running = find_debug_instances()
        if owner := other_debug_owner(repo_root, running):
            return _err(f"Debug is managed by {owner}. Restore pending. Retry cleanup after it exits.")
        if target_ws.get("scheme_running") or running:
            print("Xcode restore status: not_started (user already started an active run/instance)")
            state_path.unlink(missing_ok=True)
            return 0
        if target_ws.get("scheme") != DEFAULT_SCHEME:
            return _err(f"Xcode restore status: not_started (active scheme {target_ws.get('scheme')!r} != {DEFAULT_SCHEME!r})")
        ok, detail = run_xcode_applescript(f'tell application id "{XCODE_BUNDLE_ID}" to run (first workspace document whose path is {json.dumps(ws_path)})', xcode_running=True)
        if not ok:
            return _err(f"Xcode restore status: start_failed ({detail})")
        if (attached := _poll_until(lambda: next((i["pid"] for i in find_debug_instances() if i["debugger_attached"]), None), timeout=timeout_seconds)) is None:
            return _err("Xcode restore status: started_unconfirmed (did not observe attached Easydict-debug PID)")
        print(f"Xcode restore status: restored (PID={attached}, workspace={ws_path})")
    state_path.unlink(missing_ok=True)
    return 0


UI_QUEUE_PATH = Path.home() / "Library/Application Support/Agent-UI/debug-queue.json"
UI_QUEUE_LOCK_PATH = UI_QUEUE_PATH.with_suffix(".lock")


def default_session() -> str | None:
    for key in ("CODEX_THREAD_ID", "ANTIGRAVITY_CONVERSATION_ID"):
        if value := (os.getenv(key) or "").strip():
            return value
    return None


def ui_queue(path: Path, root: Path, session: str | None, command: str) -> int:
    """Called under the shared command lock. A ticket survives individual CLI calls."""
    tickets = json.loads(path.read_text()) if path.exists() else []
    if command == "queue":
        print(json.dumps(tickets))
        return 0
    if not session or not session.strip():
        return _err("Supply a unique --session for this validation.")
    owner = (str(root), session)
    index = next((i for i, t in enumerate(tickets) if (t["root"], t["session"]) == owner), None)
    if command == "acquire":
        if index is None:
            index = len(tickets)
            tickets.append(dict(app=DEBUG_BUNDLE_ID, root=str(root), session=session, since=int(time.time())))
        else:
            print(json.dumps(dict(acquired=index == 0, ahead=index)))
            return 75 if index else 0
    elif command == "cancel":
        if not index:
            return _err("Only a waiting ticket can be cancelled.")
        tickets.pop(index)
    elif index != 0:
        return _err("Acquire the UI session first. Inspect queue for ownership.")
    elif command == "release":
        if (root / STATE_RELATIVE_PATH).exists():
            return _err("Debug state remains. Complete cleanup before release.")
        tickets.pop(0)
    else:
        return 0
    temp = path.with_suffix(".tmp")
    temp.write_text(json.dumps(tickets))
    temp.replace(path)
    if command == "acquire":
        print(json.dumps(dict(acquired=index == 0, ahead=index)))
        return 75 if index else 0
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Manage Easydict-debug app instances and Xcode sessions.")
    parser.add_argument("--session", default=default_session())
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("status").add_argument("--json", action="store_true")
    for name in ("queue", "acquire", "cancel", "release", "stop"):
        sub.add_parser(name)
    lp = sub.add_parser("launch")
    lp.add_argument("--app-path")
    lp.add_argument("--require-team", help="Require the local development Team ID for permission-sensitive checks.")
    lp.add_argument("--allow-multiple", action="store_true")
    cp = sub.add_parser("cleanup")
    cp.add_argument("--no-restore", action="store_true")
    cp.add_argument("--timeout", type=float, default=90.0)
    args, repo_root = parser.parse_args(argv), Path(__file__).resolve().parents[2]
    maintainer_dir = Path.home() / "Library/Application Support/Easydict-Maintainer"
    queue = UI_QUEUE_PATH
    def quiet():
        if args.command in ("cancel", "release"):
            return False
        import runpy
        import sqlite3
        maintenance = os.getenv("EASYDICT_MAINTENANCE") == "1"
        relay = maintainer_dir / "relay.json"
        sessions = {args.session, os.getenv("CODEX_THREAD_ID"), os.getenv("ANTIGRAVITY_CONVERSATION_ID")} - {None}
        if relay.exists() and sessions and not maintenance:
            config = json.loads(relay.read_text())
            maintenance = bool(sessions.intersection((config["thread"], config.get("scheduledThread"))))
            inbox = maintainer_dir / "inbox.sqlite3"
            if not maintenance and inbox.exists():
                with sqlite3.connect(inbox.as_uri() + "?mode=ro", uri=True) as db:
                    maintenance = any(thread in sessions for thread, in db.execute(
                        "SELECT json_extract(value,'$.thread') FROM kv WHERE key GLOB 'task:*'"))
        policy = repo_root / ".agents/skills/maintainer-inbox/scripts/maintenance_time.py"
        return maintenance and runpy.run_path(str(policy))["task_mode"]() != "normal"

    if args.command == "status":
        if quiet():
            return _err("Quiet hours: defer Xcode inspection.")
        return cmd_status(repo_root, args.json)
    queue.parent.mkdir(parents=True, exist_ok=True)
    # Keep the existing process lock short; the ticket covers the entire UI session.
    lock = UI_QUEUE_LOCK_PATH
    lock.parent.mkdir(parents=True, exist_ok=True)
    with lock.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        if quiet():
            return _err("Quiet hours: defer UI work and preserve session for later cleanup.")
        result = ui_queue(queue, repo_root, args.session, args.command)
        if result or args.command in ("queue", "acquire", "cancel", "release"):
            return result
        if args.command == "stop":
            return cmd_stop(repo_root)
        if args.command == "launch":
            default = default_app_path(repo_root).resolve()
            app = Path(args.app_path).expanduser().resolve() if args.app_path else default
            if args.require_team is not None and not re.fullmatch("[A-Z0-9]{10}", args.require_team):
                return _err("Expected a ten-character Team ID.")
            if app != default:
                # Explicit isolated builds (e.g. Release with Debug identity) are checked by the caller.
                if args.require_team and not check_signature(app, args.require_team):
                    return _err("Unexpected signing team for the explicit application.")
                return cmd_launch(repo_root, str(app), args.allow_multiple)
            if os.getenv("XCODE_XCCONFIG_FILE"):
                return _err("Unset XCODE_XCCONFIG_FILE before launching the default Debug app.")
            dd = app.parents[3]
            if not verification.ui_current(repo_root, dd):
                # Keep the FIFO ticket, but let other sessions inspect and join the queue.
                fcntl.flock(handle, fcntl.LOCK_UN)
                print("No current local Debug product. Building before launch.", flush=True)
                result = subprocess.run([str(repo_root / ".agents/scripts/xcode-build.sh"), "build"], cwd=repo_root)
                if result.returncode:
                    return result.returncode
                fcntl.flock(handle, fcntl.LOCK_EX)
                if quiet() or ui_queue(queue, repo_root, args.session, "launch"):
                    return _err("UI session no longer available. Debug app left unchanged.")
            try:
                with packages.checkout_lock(dd, create=False):
                    if not verification.ui_current(repo_root, dd):
                        return _err("Debug inputs or product changed. Retry launch.")
                    if not check_signature(app, args.require_team):
                        return _err("Invalid Debug signature or unexpected signing team. Check the local signing setup.")
                    return cmd_launch(repo_root, str(app), args.allow_multiple)
            except OSError as error:
                return _err(f"Cannot safely launch the Debug app: {error}")
        return cmd_cleanup(repo_root, args.no_restore, args.timeout)


if __name__ == "__main__":
    sys.exit(main())
