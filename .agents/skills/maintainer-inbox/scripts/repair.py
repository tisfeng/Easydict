"""Validate a small, independently reviewed correction to an existing PR."""
import re

import conflict
from maintenance_time import task_mode as mode


ALLOWED_EXTS = (b".swift", b".m", b".h", b".xcstrings", b".strings", b".md")


def candidate(head, base, tree):
    git = conflict.git
    if (not re.fullmatch("[0-9a-f]{40}", tree) or git("cat-file", "-t", tree) != b"tree\n"
            or git("merge-base", base, head).strip().decode() != base):
        raise ValueError("Expected a tree on a synchronized PR")
    raw = git("diff-tree", "--no-renames", "-r", "--raw", "-z", head, tree).split(b"\0")
    paths = []
    for header, path in zip(raw[::2], raw[1::2]):
        if not path or path.startswith(b".") or b"/." in path:
            raise ValueError("Hidden or unsafe path not allowed in repair")
        is_mod = header.startswith(b":100644 100644 ") and header.endswith(b" M")
        is_new_test = (header.startswith(b":000000 100644 ") and header.endswith(b" A")
                       and path.startswith(b"EasydictTests/"))
        if (not (is_mod or is_new_test)
                or not path.startswith((b"Easydict/", b"EasydictTests/"))
                or not path.endswith(ALLOWED_EXTS)):
            raise ValueError("Only edit regular source/localization/doc files or add tests under Easydict/ or EasydictTests/")
        paths.append(path.decode())
    if not paths:
        raise ValueError("Empty repair")
    git("diff", "--no-ext-diff", "--no-textconv", "--check", head, tree)
    return dict(tree=tree, paths=paths, repair=True)


def require_evidence(req, ui_pending):
    if ui_pending and req.get("uiRequired") is not True:
        raise ValueError("Pending UI verification requires candidate evidence")
    if req.get("risk") not in ("low", "medium") or not isinstance(req.get("uiRequired"), bool):
        raise ValueError("Assess risk and UI impact")
    if req["uiRequired"] and mode() != "normal":
        raise ValueError("Defer application verification until normal mode")
    keys = ["riskReason", "validation", "independentReview", "reproduction", "build"]
    if req["uiRequired"]:
        keys.append("uiVerification")
    for key in keys:
        if not isinstance(req.get(key), str) or not req[key].strip():
            raise ValueError(f"Missing {key}")
    return {k: req[k] for k in keys + ["risk", "uiRequired"]}
