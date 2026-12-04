#!/usr/bin/env python3
"""Offline unit and concurrency tests for maintainer-inbox scripts/inbox.py."""
import argparse
from contextlib import redirect_stdout
import io
import json
from multiprocessing import Process, Queue
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS_DIR = Path(__file__).resolve().parents[1] / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import inbox  # noqa: E402


def make_item(
    number,
    *,
    kind="issue",
    state="OPEN",
    title=None,
    body="Body text",
    updated_at="2026-12-04T00:00:00Z",
    labels=None,
    comments=None,
    state_reason=None,
    head_oid="head1",
    base_oid="base1",
):
    item = {
        "number": number,
        "title": title or f"Item #{number}",
        "body": body,
        "url": f"https://github.com/tisfeng/Easydict/{'pull' if kind == 'pullRequest' else 'issues'}/{number}",
        "state": state,
        "author": {"login": "alice"},
        "createdAt": "2026-12-01T00:00:00Z",
        "updatedAt": updated_at,
        "labels": [{"name": name} for name in (labels or [])],
        "comments": comments or [],
        "kind": kind,
    }
    if kind == "pullRequest":
        item.update(
            {
                "headRefOid": head_oid,
                "baseRefOid": base_oid,
                "baseRefName": "dev",
                "isDraft": False,
                "reviewDecision": None,
                "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "SUCCESS"}}}]},
                "files": [],
                "reviews": [],
                "reviewThreads": [],
            }
        )
    else:
        item["stateReason"] = state_reason
    return item


def _concurrent_reserve_worker(root_str, caller, numbers, topic, queue):
    inbox.ROOT = Path(root_str)
    payload = {
        "op": "reserve",
        "caller": caller,
        "numbers": numbers,
        "topic": topic,
    }
    buf = io.StringIO()
    orig_stdin = sys.stdin
    try:
        sys.stdin = io.StringIO(json.dumps(payload))
        with patch.object(sys, "argv", ["inbox.py", "chat"]), redirect_stdout(buf):
            inbox.main()
        queue.put(("ok", json.loads(buf.getvalue())))
    except Exception as exc:  # pragma: no cover - diagnostic fallback
        queue.put(("err", repr(exc)))
    finally:
        sys.stdin = orig_stdin


class InboxTestCase(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)
        self.db = sqlite3.connect(":memory:")
        self.db.execute("CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")

    def tearDown(self):
        self.db.close()
        self.tmpdir.cleanup()

    def seed(self, *items):
        opened = []
        for item in items:
            num = item["number"]
            inbox.put(self.db, num, item)
            inbox.put(self.db, f"syncedAt{num}", "2026-12-04T20:00:00+08:00")
            if item["state"] == "OPEN":
                opened.append(num)
        inbox.put(self.db, "open", sorted(opened))
        inbox.put(self.db, "week", inbox.today()[:4] + inbox.date.fromisoformat(inbox.today()).strftime("%W"))
        self.db.commit()

    def test_sync_marks_exact_not_found_gone_and_invalidates_pending_tokens(self):
        issue_100 = make_item(100)
        issue_101 = make_item(101)
        self.seed(issue_100, issue_101)
        ver_101 = inbox.fingerprint(issue_101, True)
        old_token = inbox.preview(self.db, [{"number": 101, "version": ver_101, "op": "comment", "value": "hi"}])[0]["action"]["token"]

        def fake_issues(db, force_full=False):
            yield issue_100, False

        # Mixed error (NOT_FOUND + FORBIDDEN) must NOT mark GONE; sync must roll back.
        mixed_err = inbox.ApiError(
            "mixed",
            graphql_errors=[
                {"type": "NOT_FOUND", "path": ["repository", "issue"]},
                {"type": "FORBIDDEN", "path": ["repository", "issue", "comments"]},
            ],
        )
        self.db.commit()
        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", side_effect=lambda kind, number=None: iter([]) if number is None else (_ for _ in ()).throw(mixed_err)):
            with self.assertRaises(inbox.ApiError):
                inbox.sync(self.db)
            self.db.rollback()
        self.assertEqual(inbox.get(self.db, 101)["state"], "OPEN")
        self.assertEqual(inbox.get(self.db, old_token)["status"], "pending")

        # HTTP 502 containing GraphQL NOT_FOUND body must NOT mark GONE; sync must roll back.
        not_found_502 = inbox.ApiError(
            "Bad Gateway",
            status=502,
            graphql_errors=[{"type": "NOT_FOUND", "path": ["repository", "issue"]}],
        )
        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", side_effect=lambda kind, number=None: iter([]) if number is None else (_ for _ in ()).throw(not_found_502)):
            with self.assertRaises(inbox.ApiError):
                inbox.sync(self.db)
            self.db.rollback()
        self.assertEqual(inbox.get(self.db, 101)["state"], "OPEN")

        # Pure HTTP 200 GraphQL NOT_FOUND on exact path marks GONE and invalidates old pending token.
        not_found = inbox.ApiError(
            "Could not resolve to an Issue with the number of 101.",
            status=200,
            graphql_errors=[{"type": "NOT_FOUND", "path": ["repository", "issue"]}],
        )
        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", side_effect=lambda kind, number=None: iter([]) if number is None else (_ for _ in ()).throw(not_found)):
            res = inbox.sync(self.db)

        self.assertEqual(res["open"], 1)
        self.assertEqual(res["gone"], [101])
        self.assertIn(101, res["changed"])
        self.assertEqual(inbox.get(self.db, 101)["state"], "GONE")
        self.assertEqual(inbox.get(self.db, old_token)["status"], "invalidated")

        # If 101 becomes readable again with the identical snapshot: old_token stays invalidated,
        # while re-preview mints a fresh pending attempt token!
        with patch.object(inbox, "fetch", return_value=iter([issue_101])):
            inbox.sync_numbers(self.db, [101])
        with patch.object(inbox, "fetch", return_value=iter([issue_101])):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, old_token)
        repreview = inbox.preview(self.db, [{"number": 101, "version": ver_101, "op": "comment", "value": "hi"}])[0]
        self.assertNotEqual(repreview["action"]["token"], old_token)
        self.assertEqual(repreview["status"], "pending")

        # Now mark 101 GONE cleanly and verify subsequent sync no longer wedges on 101.
        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", side_effect=lambda kind, number=None: iter([]) if number is None else (_ for _ in ()).throw(not_found)):
            res_gone = inbox.sync(self.db)
        self.assertEqual(res_gone["gone"], [101])

        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", return_value=iter([])):
            res2 = inbox.sync(self.db)
        self.assertEqual(res2["gone"], [])

    def test_sync_fails_and_rolls_back_on_transient_error(self):
        issue_100 = make_item(100)
        issue_101 = make_item(101)
        self.seed(issue_100, issue_101)
        self.db.commit()

        def fake_issues(db, force_full=False):
            yield issue_100, False

        err_502 = inbox.ApiError("Bad Gateway", status=502)
        with patch.object(inbox, "issues", side_effect=fake_issues), \
             patch.object(inbox, "fetch", side_effect=lambda kind, number=None: iter([]) if number is None else (_ for _ in ()).throw(err_502)):
            with self.assertRaises(inbox.ApiError):
                inbox.sync(self.db)
            self.db.rollback()

        self.assertEqual(inbox.get(self.db, "open"), [100, 101])
        self.assertEqual(inbox.get(self.db, 101)["state"], "OPEN")

    def test_number_validation_blocks_zero_and_non_ascii_and_bad_refs(self):
        with self.assertRaises(ValueError):
            inbox.sync_numbers(self.db, [0])
        with self.assertRaises(ValueError):
            inbox._parse_positive_number("²")
        with self.assertRaises(ValueError):
            inbox._parse_positive_number(999999999999999)

        pr = make_item(
            210,
            kind="pullRequest",
            title="PR title without hash",
            body="Normal ref #12 and huge #99999999999999999",
            comments=[{"author": {"login": "bob", "__typename": "User"}, "body": "See #34 and #999999999999999"}],
        )
        self.seed(pr)
        info = inbox.summary(self.db, 210)
        self.assertEqual(info["references"], [12])
        self.assertEqual(info["comment_references"], [34])

        # Corrupted non-ASCII digit in legacy members still returns evidence_current=False without crashing list
        inbox.put(self.db, "evidence210", {"version": info["version"], "members": {"²": "abc"}, "scenarios": [{"status": "pass"}]})
        rows = inbox._list_rows(self.db, argparse.Namespace(all=True, queue=False, states=None))
        self.assertEqual(len(rows), 1)
        self.assertFalse(rows[0]["evidence_current"])

        # Legacy invalid number (e.g. 0) in `open`, `inflight0`, `log0` does not crash list or sync
        inbox.put(self.db, 0, make_item(0))
        inbox.put(self.db, "inflight0", "tok0")
        inbox.put(self.db, "log0", [{"state": "shown", "reason": "legacy"}])
        inbox.put(self.db, "open", [0, 210])
        rows_after = inbox._list_rows(self.db, argparse.Namespace(all=True, queue=True, states=None))
        self.assertEqual([r["number"] for r in rows_after], [210])
        with patch.object(inbox, "issues", return_value=iter([])), \
             patch.object(inbox, "fetch", return_value=iter([pr])):
            inbox.sync(self.db)
        self.assertEqual(inbox.get(self.db, "open"), [210])

    def test_sync_numbers_and_preview_diff_preserved_even_after_sync(self):
        cached = make_item(200, updated_at="2026-12-04T00:00:00Z", body="old body")
        self.seed(cached)
        old_ver = inbox.fingerprint(cached, True)
        action = inbox.preview(self.db, [{"number": 200, "version": old_ver, "op": "comment", "value": "hi"}])[0]
        token = action["action"]["token"]

        live = make_item(200, updated_at="2026-12-04T00:00:00Z", body="edited body")
        # Even if sync_numbers updates local cache to live before apply_one, field_digests preserves diff ("body")
        with patch.object(inbox, "fetch", return_value=iter([live])):
            res = inbox.sync_numbers(self.db, [200])
        self.assertEqual(res["changed"], [200])

        with patch.object(inbox, "fetch", return_value=iter([live])):
            with self.assertRaises(ValueError) as ctx:
                inbox.apply_one(self.db, token)
        self.assertIn("sync --numbers 200", str(ctx.exception))
        self.assertIn("body", str(ctx.exception))
        self.assertNotIn("version mismatch", str(ctx.exception))

        new_ver = inbox.summary(self.db, 200)["version"]
        new_action = inbox.preview(self.db, [{"number": 200, "version": new_ver, "op": "comment", "value": "hi"}])[0]
        self.assertNotEqual(new_action["action"]["token"], token)

        # Preview -> human comment -> sync -> apply old token must NOT misreport github-actions bot only
        human_comment = {
            "id": "hc1",
            "url": "https://github.com/tisfeng/Easydict/issues/200#issuecomment-2",
            "author": {"login": "bob", "__typename": "User"},
            "body": "human reply",
            "updatedAt": "2026-12-04T02:00:00Z",
        }
        live_human = make_item(200, updated_at="2026-12-04T02:00:00Z", body="edited body", comments=[human_comment])
        with patch.object(inbox, "fetch", return_value=iter([live_human])):
            inbox.sync_numbers(self.db, [200])
        with patch.object(inbox, "fetch", return_value=iter([live_human])):
            with self.assertRaises(ValueError) as ctx_h:
                inbox.apply_one(self.db, new_action["action"]["token"])
        self.assertIn("comments, updatedAt", str(ctx_h.exception))
        self.assertNotIn("github-actions bot only", str(ctx_h.exception))

    def test_sync_closed_evidence_members_recovers_stale_flag_on_subsequent_success(self):
        closed_issue = make_item(10, kind="issue", state="CLOSED", state_reason="COMPLETED", body="v1")
        pr = make_item(20, kind="pullRequest", state="OPEN")
        self.seed(pr)
        inbox.put(self.db, 10, closed_issue)
        pr_ver = inbox.fingerprint(pr, True)
        member_ver = inbox.fingerprint(closed_issue, True)
        inbox.record(self.db, "evidence", [{
            "number": 20,
            "version": pr_ver,
            "reason": "verified",
            "members": {"10": member_ver},
            "scenarios": [{"input": "a", "expected": "b", "actual": "b", "status": "pass", "path": "p"}],
        }])

        # First sync: member refresh fails -> evidence_stale=True
        with patch.object(inbox, "issues", return_value=iter([])), \
             patch.object(inbox, "fetch", side_effect=lambda k, n=None: iter([pr]) if (k == "pullRequest" and n is None) else (_ for _ in ()).throw(inbox.ApiError("boom", status=500))):
            res1 = inbox.sync(self.db)
        self.assertEqual(res1["evidence_stale"], [20])
        self.assertTrue(inbox.summary(self.db, 20)["evidence_stale"])
        self.assertFalse(inbox.summary(self.db, 20)["evidence_current"])

        # Second sync: member refresh succeeds with unchanged snapshot -> evidence_stale clears & evidence_current returns True
        with patch.object(inbox, "issues", return_value=iter([])), \
             patch.object(inbox, "fetch", side_effect=lambda k, n=None: iter([pr]) if (k == "pullRequest" and n is None) else iter([closed_issue])):
            res2 = inbox.sync(self.db)
        self.assertEqual(res2["evidence_stale"], [])
        self.assertFalse(inbox.summary(self.db, 20)["evidence_stale"])
        self.assertTrue(inbox.summary(self.db, 20)["evidence_current"])
        self.assertIsNotNone(inbox._show_item(self.db, 20)["member_synced_at"]["10"])

    def test_list_filters_and_closed_pending_manual_recovery(self):
        open_active = make_item(300)
        open_shown = make_item(301)
        open_author = make_item(302)
        closed_inflight = make_item(303, state="CLOSED")
        closed_shown = make_item(304, state="CLOSED")
        closed_manual = make_item(305, state="CLOSED")
        self.seed(open_active, open_shown, open_author)
        inbox.put(self.db, 303, closed_inflight)
        inbox.put(self.db, 304, closed_shown)
        inbox.put(self.db, 305, closed_manual)

        inbox.record(self.db, "decide", [
            {"number": 301, "version": inbox.fingerprint(open_shown, True), "state": "shown", "reason": "r"},
            {"number": 302, "version": inbox.fingerprint(open_author, True), "state": "author", "reason": "r"},
            {"number": 304, "version": inbox.fingerprint(closed_shown, True), "state": "shown", "reason": "triage"},
            {"number": 305, "version": inbox.fingerprint(closed_manual, True), "state": "done", "pending_manual": True, "reason": "spam closed, block pending"},
        ])
        inbox.put(self.db, "wake304", False)
        inbox.put(self.db, "inflight303", "tok303")
        inbox.put(self.db, "wake303", False)

        default_nums = [r["number"] for r in inbox._list_rows(self.db, argparse.Namespace(all=False, queue=False, states=None))]
        self.assertEqual(default_nums, [300, 303, 305])

        queue_nums = [r["number"] for r in inbox._list_rows(self.db, argparse.Namespace(all=False, queue=True, states=None))]
        self.assertEqual(queue_nums, [300, 301, 303, 304, 305])

        author_nums = [r["number"] for r in inbox._list_rows(self.db, argparse.Namespace(all=False, queue=False, states=["author"]))]
        self.assertEqual(author_nums, [302])

    def test_record_group_delete_and_members_validation(self):
        pr = make_item(400, kind="pullRequest")
        self.seed(pr)
        ver = inbox.fingerprint(pr, True)

        inbox.record(self.db, "group", [{"number": 400, "version": ver, "name": "ocr", "reason": "same area"}])
        self.assertEqual(inbox.summary(self.db, 400)["group"]["name"], "ocr")
        inbox.record(self.db, "group", [{"number": 400, "version": ver, "name": "   ", "reason": "unlink"}])
        self.assertIsNone(inbox.summary(self.db, 400)["group"])

        with self.assertRaises(ValueError):
            inbox.record(self.db, "evidence", [{
                "number": 400, "version": ver, "reason": "r",
                "members": [123],
                "scenarios": [{"input": "x", "expected": "y", "actual": "y", "status": "pass"}],
            }])
        with self.assertRaises(ValueError):
            inbox.record(self.db, "decide", {"number": 400})

    def test_label_canonicalization_and_case_insensitive_recovery(self):
        issue = make_item(500)
        self.seed(issue)
        ver = inbox.fingerprint(issue, True)
        with patch.object(inbox, "api", return_value={"name": "bug"}):
            actions = inbox.preview(self.db, [{"number": 500, "version": ver, "op": "label", "value": "BUG"}])
        self.assertEqual(actions[0]["action"]["value"], "bug")
        token = actions[0]["action"]["token"]

        record = inbox.get(self.db, token)
        record["status"] = "uncertain"
        inbox.put(self.db, token, record)
        inbox.put(self.db, "inflight500", token)
        live = make_item(500, labels=["Bug"])
        with patch.object(inbox, "fetch", return_value=iter([live])):
            res = inbox.apply_one(self.db, token)
        self.assertEqual(res["status"], "done")
        self.assertEqual(res["resolution"], "recovered")
        self.assertIsNone(inbox.get(self.db, "inflight500"))

    def test_close_state_reason_and_pr_merged_not_reported_as_satisfied(self):
        issue = make_item(600, kind="issue")
        pr = make_item(601, kind="pullRequest")
        self.seed(issue, pr)
        issue_ver = inbox.fingerprint(issue, True)
        pr_ver = inbox.fingerprint(pr, True)

        with self.assertRaises(ValueError):
            inbox.preview(self.db, [{"number": 600, "version": issue_ver, "op": "close", "state_reason": "duplicate"}])
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [{"number": 601, "version": pr_ver, "op": "close", "state_reason": "not_planned"}])

        action = inbox.preview(self.db, [{"number": 600, "version": issue_ver, "op": "close", "state_reason": "not_planned"}])[0]["action"]
        token = action["token"]

        closed_completed = make_item(600, state="CLOSED", state_reason="COMPLETED")
        self.assertFalse(inbox.observed(closed_completed, action)["matched"])
        closed_not_planned = make_item(600, state="CLOSED", state_reason="NOT_PLANNED")
        self.assertTrue(inbox.observed(closed_not_planned, action)["matched"])

        # PR MERGED with pending close invalidates with already_merged; uncertain close keeps uncertain & inflight
        pr_tok = inbox.preview(self.db, [{"number": 601, "version": pr_ver, "op": "close"}])[0]["action"]["token"]
        merged_pr = make_item(601, kind="pullRequest", state="MERGED")
        with patch.object(inbox, "fetch", return_value=iter([merged_pr])), \
             patch.object(inbox, "api", side_effect=AssertionError("should not write")):
            with self.assertRaises(ValueError) as ctx:
                inbox.apply_one(self.db, pr_tok)
        self.assertIn("already merged", str(ctx.exception))
        self.assertEqual(inbox.get(self.db, pr_tok)["resolution"], "already_merged")

        pr2 = make_item(602, kind="pullRequest")
        self.seed(pr2)
        pr2_tok = inbox.preview(self.db, [{"number": 602, "version": inbox.fingerprint(pr2, True), "op": "close"}])[0]["action"]["token"]
        rec2 = inbox.get(self.db, pr2_tok)
        rec2["status"] = "uncertain"
        inbox.put(self.db, pr2_tok, rec2)
        inbox.put(self.db, "inflight602", pr2_tok)
        merged_pr2 = make_item(602, kind="pullRequest", state="MERGED")
        with patch.object(inbox, "fetch", return_value=iter([merged_pr2])):
            with self.assertRaises(ValueError) as ctx2:
                inbox.apply_one(self.db, pr2_tok)
        self.assertIn("uncertain", str(ctx2.exception))
        self.assertEqual(inbox.get(self.db, pr2_tok)["status"], "uncertain")
        self.assertEqual(inbox.get(self.db, "inflight602"), pr2_tok)

        captured = []

        def fake_api(path, payload=None, method=None):
            captured.append((path, payload, method))
            return {"state": "closed"}

        with patch.object(inbox, "fetch", return_value=iter([issue])), \
             patch.object(inbox, "api", side_effect=fake_api):
            res = inbox.apply_one(self.db, token)
        self.assertEqual(res["resolution"], "executed")
        self.assertEqual(captured, [("repos/tisfeng/Easydict/issues/600", {"state": "closed", "state_reason": "not_planned"}, "PATCH")])

    def test_comment_recovery_populates_receipt_and_already_satisfied_distinct(self):
        issue = make_item(700)
        self.seed(issue)
        ver = inbox.fingerprint(issue, True)
        token = inbox.preview(self.db, [{"number": 700, "version": ver, "op": "comment", "value": "Thanks"}])[0]["action"]["token"]

        record = inbox.get(self.db, token)
        record["status"] = "uncertain"
        inbox.put(self.db, token, record)
        inbox.put(self.db, "inflight700", token)
        live = make_item(700, comments=[{
            "id": "c1",
            "url": "https://github.com/tisfeng/Easydict/issues/700#issuecomment-1",
            "author": {"login": "tisfeng", "__typename": "User"},
            "body": f"Thanks\n\n<!-- maintainer-inbox:{token} -->",
            "updatedAt": "2026-12-04T01:00:00Z",
        }])
        with patch.object(inbox, "fetch", return_value=iter([live])):
            out = inbox.apply_one(self.db, token)
        self.assertEqual(out["status"], "done")
        self.assertEqual(out["resolution"], "recovered")
        self.assertEqual(out["receipt"], "https://github.com/tisfeng/Easydict/issues/700#issuecomment-1")

        issue2 = make_item(701)
        self.seed(issue2)
        ver2 = inbox.fingerprint(issue2, True)
        tok2 = inbox.preview(self.db, [{"number": 701, "version": ver2, "op": "close", "state_reason": "completed"}])[0]["action"]["token"]
        live2 = make_item(701, state="CLOSED", state_reason="COMPLETED")
        with patch.object(inbox, "fetch", return_value=iter([live2])), \
             patch.object(inbox, "api", side_effect=AssertionError("should not write")):
            out2 = inbox.apply_one(self.db, tok2)
        self.assertEqual(out2["status"], "already_satisfied")
        self.assertEqual(out2["resolution"], "already_satisfied")

    def test_http_status_line_parsing_and_retry_preview_after_failed(self):
        # gh api --include places the real HTTP status in the header; body message containing HTTP 422 must not fool 502!
        stdout_502 = (
            "HTTP/2.0 502 Bad Gateway\r\n"
            "Content-Type: application/json\r\n\r\n"
            '{"message": "upstream HTTP 422"}'
        )
        fake_proc = subprocess.CompletedProcess(["gh"], 1, stdout=stdout_502, stderr="gh: upstream HTTP 422 (HTTP 502)")
        with patch.object(subprocess, "run", return_value=fake_proc):
            with self.assertRaises(inbox.ApiError) as ctx:
                inbox.api("repos/tisfeng/Easydict/issues/800/comments", {"body": "x"})
        self.assertEqual(ctx.exception.status, 502)
        self.assertFalse(inbox._is_definite_rejection(ctx.exception))

        # Body starting with "HTTP/2.0 422" after real "HTTP/2.0 502" header must NOT overwrite 502
        stdout_body_http = (
            "HTTP/2.0 502 Bad Gateway\r\n"
            "Content-Type: text/plain\r\n\r\n"
            "HTTP/2.0 422\r\n\r\n{\"status\": 422}"
        )
        fake_proc2 = subprocess.CompletedProcess(["gh"], 1, stdout=stdout_body_http, stderr="gh: error")
        with patch.object(subprocess, "run", return_value=fake_proc2):
            with self.assertRaises(inbox.ApiError) as ctx2:
                inbox.api("repos/tisfeng/Easydict/issues/800/comments", {"body": "x"})
        self.assertEqual(ctx2.exception.status, 502)

        # Body-only {"status": 422} without an HTTP status line MUST keep status=None (never unlock)
        fake_proc3 = subprocess.CompletedProcess(["gh"], 1, stdout='{"status": 422}', stderr="gh: error")
        with patch.object(subprocess, "run", return_value=fake_proc3):
            with self.assertRaises(inbox.ApiError) as ctx3:
                inbox.api("repos/tisfeng/Easydict/issues/800/comments", {"body": "x"})
        self.assertIsNone(ctx3.exception.status)
        self.assertFalse(inbox._is_definite_rejection(ctx3.exception))

        # Unparseable status stays None and does not unlock inflight
        issue = make_item(800)
        issue2 = make_item(801)
        self.seed(issue, issue2)
        ver1 = inbox.fingerprint(issue, True)
        tok1 = inbox.preview(self.db, [{"number": 800, "version": ver1, "op": "comment", "value": "a"}])[0]["action"]["token"]
        tok2 = inbox.preview(self.db, [{"number": 801, "version": inbox.fingerprint(issue2, True), "op": "comment", "value": "b"}])[0]["action"]["token"]

        err_422 = inbox.ApiError("Validation Failed", status=422)
        with patch.object(inbox, "fetch", return_value=iter([issue])), \
             patch.object(inbox, "api", side_effect=err_422):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, tok1)
        self.assertEqual(inbox.get(self.db, tok1)["status"], "failed")
        self.assertIsNone(inbox.get(self.db, "inflight800"))

        # Re-previewing after definite failure mints a new pending attempt token while keeping old failed record
        retry_entry = inbox.preview(self.db, [{"number": 800, "version": ver1, "op": "comment", "value": "a"}])[0]
        retry_tok = retry_entry["action"]["token"]
        self.assertNotEqual(retry_tok, tok1)
        self.assertEqual(retry_entry["status"], "pending")
        self.assertEqual(inbox.get(self.db, tok1)["status"], "failed")

        # Unknown status / timeout keeps uncertain & inflight
        with patch.object(inbox, "fetch", return_value=iter([issue2])), \
             patch.object(inbox, "api", side_effect=inbox.ApiError("ambiguous", status=None)):
            with self.assertRaises(inbox.ApiError):
                inbox.apply_one(self.db, tok2)
        self.assertEqual(inbox.get(self.db, tok2)["status"], "uncertain")
        self.assertEqual(inbox.get(self.db, "inflight801"), tok2)

        # Re-previewing an uncertain action MUST NOT mint a new token
        same_entry = inbox.preview(self.db, [{"number": 801, "version": inbox.fingerprint(issue2, True), "op": "comment", "value": "b"}])[0]
        self.assertEqual(same_entry["action"]["token"], tok2)
        self.assertEqual(same_entry["status"], "uncertain")

    def test_fetch_review_thread_pagination_checks_graphql_errors(self):
        pr_page = {
            "data": {
                "repository": {
                    "pullRequests": {
                        "pageInfo": {"hasNextPage": False, "endCursor": None},
                        "nodes": [{
                            "number": 888,
                            "title": "PR",
                            "body": "",
                            "url": "https://github.com/tisfeng/Easydict/pull/888",
                            "state": "OPEN",
                            "author": {"login": "alice"},
                            "createdAt": "2026-12-01T00:00:00Z",
                            "updatedAt": "2026-12-04T00:00:00Z",
                            "headRefOid": "h1",
                            "baseRefOid": "b1",
                            "baseRefName": "dev",
                            "isDraft": False,
                            "reviewDecision": None,
                            "commits": {"nodes": []},
                            "labels": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
                            "comments": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
                            "files": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
                            "reviews": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []},
                            "reviewThreads": {
                                "pageInfo": {"hasNextPage": False, "endCursor": None},
                                "nodes": [{
                                    "id": "thread-1",
                                    "isResolved": False,
                                    "comments": {
                                        "pageInfo": {"hasNextPage": True, "endCursor": "c1"},
                                        "nodes": [{"id": "rc1", "updatedAt": "2026-12-04T00:00:00Z"}],
                                    },
                                }],
                            },
                        }],
                    }
                }
            }
        }
        thread_err = {"data": None, "errors": [{"message": "rate limit"}]}
        with patch.object(inbox, "api", side_effect=[pr_page, thread_err]):
            with self.assertRaises(inbox.ApiError):
                list(inbox.fetch("pullRequest"))

    def test_chat_role_exclusivity_unbind_guard_and_multiprocess_reserve(self):
        inbox.put(self.db, 900, make_item(900))
        inbox.put(self.db, 901, make_item(901))
        inbox.chat(self.db, {"op": "primary", "hostId": "h1", "threadId": "main-1", "projectId": "p1"})

        res = inbox.chat(self.db, {"op": "reserve", "caller": "main-1", "numbers": [900, 901], "topic": "测试专题"})
        token = res["route"]["token"]
        inbox.chat(self.db, {"op": "bind", "caller": "main-1", "token": token, "hostId": "h1", "threadId": "t-900"})

        # Cannot migrate primary to an already-bound dedicated threadId
        with self.assertRaises(ValueError):
            inbox.chat(self.db, {
                "op": "migrate-primary",
                "oldThreadId": "main-1",
                "hostId": "h1",
                "threadId": "t-900",
                "projectId": "p1",
                "confirmedByMaintainer": True,
            })

        # Unbind requires matching expectedThreadId
        with self.assertRaises(ValueError):
            inbox.chat(self.db, {
                "op": "unbind",
                "caller": "main-1",
                "numbers": [901],
                "expectedThreadId": "wrong-thread",
                "confirmedByMaintainer": True,
            })

        # Cannot unbind main while alias 901 remains
        with self.assertRaises(ValueError):
            inbox.chat(self.db, {
                "op": "unbind",
                "caller": "main-1",
                "numbers": [900],
                "expectedThreadId": "t-900",
                "confirmedByMaintainer": True,
            })

        out = inbox.chat(self.db, {
            "op": "unbind",
            "caller": "main-1",
            "numbers": [901],
            "expectedThreadId": "t-900",
            "confirmedByMaintainer": True,
        })
        self.assertEqual(out["unbound"], [901])
        self.assertIsNone(inbox.get(self.db, "chat901"))

        migrated = inbox.chat(self.db, {
            "op": "migrate-primary",
            "oldThreadId": "main-1",
            "hostId": "h2",
            "threadId": "main-2",
            "projectId": "p1",
            "confirmedByMaintainer": True,
        })
        self.assertEqual(migrated["threadId"], "main-2")

        # Multi-process flock concurrency test on SQLite file
        with sqlite3.connect(self.root / "inbox.sqlite3") as file_db:
            file_db.execute("CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            inbox.put(file_db, 950, make_item(950))
            inbox.chat(file_db, {"op": "primary", "hostId": "h1", "threadId": "main-p", "projectId": "p1"})
            file_db.commit()

        q = Queue()
        procs = [
            Process(target=_concurrent_reserve_worker, args=(str(self.root), "main-p", [950], "并发测试", q))
            for _ in range(4)
        ]
        for proc in procs:
            proc.start()
        for proc in procs:
            proc.join(timeout=15)
            self.assertEqual(proc.exitcode, 0)

        outcomes = [q.get(timeout=5) for _ in procs]
        self.assertTrue(all(kind == "ok" for kind, _ in outcomes), outcomes)
        actions = [payload["action"] for _, payload in outcomes]
        tokens = {payload["route"]["token"] for _, payload in outcomes}
        self.assertEqual(actions.count("create"), 1)
        self.assertEqual(actions.count("wait"), 3)
        self.assertEqual(len(tokens), 1)


if __name__ == "__main__":
    unittest.main()
