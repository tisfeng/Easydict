#!/usr/bin/env python3
"""Manage Easydict Debug app instances and Xcode debugging sessions safely."""

from __future__ import annotations

import argparse, hashlib, json, os, plistlib, re, signal, subprocess, sys, time
from pathlib import Path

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


def default_app_path(repo_root: Path, _script_dir: Path | None = None) -> Path:
    if override := os.environ.get("EASYDICT_AGENT_DERIVED_DATA_PATH"):
        return Path(override) / "Build/Products/Debug/Easydict-debug.app"
    resolved = str(repo_root.resolve())
    home = (os.environ.get("HOME") or str(Path.home())).rstrip("/") + "/"
    slug = (resolved[len(home):] if resolved.startswith(home) else resolved.lstrip("/")).lstrip(".")
    dd_name = f"{re.sub(r'[^A-Za-z0-9._-]', '_', slug)[:64]}-{hashlib.sha256(os.fsencode(resolved)).hexdigest()[:12]}"
    return Path.home() / "Library/Developer/Xcode/DerivedData/Easydict-Agent" / dd_name / "Build/Products/Debug/Easydict-debug.app"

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
        is_host = ".xctest/" in exe or "PlugIns/" in exe or "XCTest" in args[end_idx:] or _has_test_host_ancestor(pid, proc_map)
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


def find_easydict_xcode_workspace(workspaces: list[dict] | None = None, *, require_running: bool = False, xcode_running: bool | None = None) -> tuple[dict | None, str | None]:
    workspaces = inspect_xcode_workspaces(xcode_running=xcode_running) if workspaces is None else workspaces
    ws_list = [w for w in workspaces if Path(w["workspace_path"]).name in {"Easydict.xcworkspace", "Easydict.xcodeproj"} or w.get("scheme") == DEFAULT_SCHEME]
    if not ws_list:
        return None, None
    running = [w for w in ws_list if w.get("scheme_running")]
    if len(running) == 1:
        return running[0], None
    if len(running) > 1 or require_running:
        return None, ("Multiple running Easydict Xcode workspace sessions; ownership ambiguous." if len(running) > 1 else "No running Easydict Xcode workspace session; ownership ambiguous.")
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


def terminate_debug_pid(pid: int, *, try_graceful_appleevent: bool = False) -> bool:
    if try_graceful_appleevent:
        subprocess.run(["osascript", "-e", f'tell application id "{DEBUG_BUNDLE_ID}" to quit'], capture_output=True)
        if wait_for_pid_exit(pid, timeout=3.0):
            return True
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return wait_for_pid_exit(pid, timeout=10.0)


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


def cmd_stop(repo_root: Path) -> int:
    procs = list_processes()
    if not (instances := find_debug_instances(procs)):
        print(f"No running {DEBUG_BUNDLE_ID} instances found.")
        return 0
    state_path, attached = repo_root / STATE_RELATIVE_PATH, [i for i in instances if i["debugger_attached"]]
    state = read_session_state(state_path)
    if attached:
        if len(attached) > 1:
            return _err("Multiple debugger-attached Easydict-debug instances; ownership ambiguous.")
        xcode_running = _xcode_in_procs(procs)
        xcode_state, xcode_note = find_easydict_xcode_workspace(require_running=False, xcode_running=xcode_running)
        if not xcode_state or not xcode_state.get("workspace_path"):
            return _err(f"Debugger-attached instance found, but {xcode_note or 'Easydict Xcode workspace could not be confirmed.'}")
        ws_path = xcode_state["workspace_path"]
        ok, detail = run_xcode_applescript(f'tell application id "{XCODE_BUNDLE_ID}" to stop (first workspace document whose path is {json.dumps(ws_path)})', xcode_running=xcode_running)
        if not ok:
            return _err(f"Failed to stop Xcode debug session cleanly: {detail}")
        if not wait_for_pid_exit(attached[0]["pid"], timeout=12.0):
            return _err(f"Attached PID {attached[0]['pid']} did not exit after Xcode stop.")
        state.pop("launched_pid", None)
        state.pop("launched_app_path", None)
        state["stopped_xcode_workspace"], state["stopped_xcode_scheme"] = ws_path, xcode_state.get("scheme") or DEFAULT_SCHEME
        write_session_state(state_path, state)
        print(f"Stopped Xcode debug session for {ws_path} (PID {attached[0]['pid']}).")
    for inst in [i for i in instances if not i["debugger_attached"]]:
        if not terminate_debug_pid(inst["pid"], try_graceful_appleevent=(len(instances) == 1 and not attached)):
            return _err(f"Standalone PID {inst['pid']} did not exit cleanly.")
        if state.get("launched_pid") == inst["pid"]:
            state.pop("launched_pid", None)
            state.pop("launched_app_path", None)
            write_session_state(state_path, state)
        print(f"Stopped standalone {DEBUG_BUNDLE_ID} instance (PID {inst['pid']}).")
    return 0


def cmd_launch(repo_root: Path, app_path_arg: str | None, allow_multiple: bool) -> int:
    app_path = Path(app_path_arg).expanduser().resolve() if app_path_arg else default_app_path(repo_root)
    ok, detail = verify_app_bundle(app_path)
    if not ok:
        return _err(detail)
    existing = find_debug_instances()
    if existing and not allow_multiple:
        return _err(f"Refusing to launch: {DEBUG_BUNDLE_ID} already running (PID: {', '.join(str(i['pid']) for i in existing)}). Run stop first or pass --allow-multiple.")
    before_pids = {i["pid"] for i in existing}
    res = subprocess.run(["open", *(["-n"] if allow_multiple else []), str(app_path)], text=True, capture_output=True, check=False)
    if res.returncode != 0:
        return _err(f"Failed to launch {app_path}: {(res.stderr or res.stdout).strip()}")
    expected_exec = str(app_path / "Contents/MacOS/Easydict-debug")
    if not (launched := _poll_until(lambda: next((i for i in find_debug_instances() if i["pid"] not in before_pids and i["executable"] == expected_exec), None), timeout=10.0)):
        return _err(f"Launched {app_path}, but failed to confirm running PID matching {expected_exec}.")
    state_path = repo_root / STATE_RELATIVE_PATH
    state = read_session_state(state_path)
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
            if not terminate_debug_pid(int(launched_pid), try_graceful_appleevent=(len(current) == 1)):
                return _err(f"Failed to stop test instance PID {launched_pid}.")
            print(f"Exited test instance PID {launched_pid}.")
        else:
            print(f"Test instance PID {launched_pid} is already exited.")
    if (ws_path := state.get("stopped_xcode_workspace")) and not no_restore:
        target_ws = next((w for w in inspect_xcode_workspaces() if Path(w["workspace_path"]).resolve() == Path(ws_path).resolve()), None)
        if not target_ws:
            return _err(f"Xcode restore status: not_started (Xcode or workspace unavailable for {ws_path})")
        if target_ws.get("scheme_running") or find_debug_instances():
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Manage Easydict-debug app instances and Xcode sessions.")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("status").add_argument("--json", action="store_true")
    sub.add_parser("stop")
    lp = sub.add_parser("launch")
    lp.add_argument("--app-path")
    lp.add_argument("--allow-multiple", action="store_true")
    cp = sub.add_parser("cleanup")
    cp.add_argument("--no-restore", action="store_true")
    cp.add_argument("--timeout", type=float, default=90.0)
    args, repo_root = parser.parse_args(argv), Path(__file__).resolve().parents[2]
    return {"status": lambda: cmd_status(repo_root, args.json), "stop": lambda: cmd_stop(repo_root), "launch": lambda: cmd_launch(repo_root, args.app_path, args.allow_multiple), "cleanup": lambda: cmd_cleanup(repo_root, args.no_restore, args.timeout)}[args.command]()


if __name__ == "__main__":
    sys.exit(main())
