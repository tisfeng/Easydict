#!/usr/bin/env python3
"""Core safety and concurrency invariants for maintainer-inbox scripts/inbox.py."""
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


def make_item(number, *, state="OPEN", comments=None):
    return {
        "number": number,
        "title": f"Item #{number}",
        "body": "Body",
        "url": f"https://github.com/tisfeng/Easydict/issues/{number}",
        "state": state,
        "stateReason": None,
        "author": {"login": "alice"},
        "createdAt": "2026-12-01T00:00:00Z",
        "updatedAt": "2026-12-04T00:00:00Z",
        "labels": [],
        "comments": comments or [],
        "kind": "issue",
    }


def _concurrent_reserve_worker(root_str, caller, numbers, topic, queue):
    inbox.ROOT = Path(root_str)
    payload = {"op": "reserve", "caller": caller, "numbers": numbers, "topic": topic}
    buf, orig_stdin = io.StringIO(), sys.stdin
    try:
        sys.stdin = io.StringIO(json.dumps(payload))
        with patch.object(sys, "argv", ["inbox.py", "chat"]), redirect_stdout(buf):
            inbox.main()
        queue.put(("ok", json.loads(buf.getvalue())))
    except Exception as exc:  # pragma: no cover
        queue.put(("err", repr(exc)))
    finally:
        sys.stdin = orig_stdin


class InboxCoreInvariantsTest(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)
        self.db = sqlite3.connect(":memory:")
        self.db.execute("CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")

    def tearDown(self):
        self.db.close()
        self.tmpdir.cleanup()

    def test_search_reads_old_snapshots_without_network(self):
        item = make_item(1)
        item["body"] = "### 请先确认\n- [x] README\n\n### 问题描述\n\nOCR 乱码"
        self.seed(item, make_item(2, state="CLOSED"))
        with patch.object(inbox, "api", side_effect=AssertionError):
            self.assertEqual(inbox.search(self.db, "ocr")[0]["description"], "OCR 乱码")
            self.assertEqual(len(inbox.search(self.db, "")), 1)
            self.assertEqual(inbox.search(self.db, "#2")[0]["state"], "CLOSED")

    def test_manual_import_retries_only_failed_number(self):
        issue = dict(from_="alice notifications@github.com", subject="[tisfeng/Easydict] test (Issue #1)")
        pr = dict(from_="bob <notifications@github.com>", subject="[tisfeng/Easydict] test (PR #2)")
        messages = [issue, issue, pr, dict(issue, subject="Re: [tisfeng/Easydict] reply (Issue #3)"),
                    dict(pr, subject="[other/Easydict] test (PR #4)"),
                    dict(issue, from_="other@example.com", subject="[tisfeng/Easydict] test (Issue #5)")]
        through = inbox.mail_window(self.db)["through"]
        with patch.object(inbox, "fetch", side_effect=[inbox.ApiError("offline"),
                          iter([dict(make_item(2), kind="pullRequest")])]):
            result = inbox.sync_mail(self.db, messages, through)
        self.assertEqual(result["refreshed"], [2])
        self.assertIn("offline", result["failed"][0]["reason"])
        self.assertIsNone(inbox.get(self.db, 1))
        self.assertEqual(inbox.get(self.db, "mailThrough"), through)
        with patch.object(inbox, "fetch", side_effect=lambda k, n: iter([dict(make_item(n), kind=k)])) as fetch:
            self.assertEqual(inbox.sync_mail(self.db, messages, through)["refreshed"], [1])
            self.assertEqual(inbox.sync_mail(self.db, messages, through)["refreshed"], [])
            fetch.assert_called_once_with("issue", 1)
        self.assertIn("resolved_at", inbox.get(self.db, "mailFailure1"))
        self.assertEqual(inbox.get(self.db, 2)["kind"], "pullRequest")

    def test_mail_replies_deduplicate_by_delivery_and_survive_failed_drain(self):
        issue = dict(id="a", from_="alice <notifications@github.com>",
                     subject="Re: [tisfeng/Easydict] test (Issue #1)")
        pr = dict(issue, id="b", subject="Re: [tisfeng/Easydict] review (PR #2)")
        bot = dict(issue, id="bot", from_='"github-actions[bot]" <notifications@github.com>')
        inbox.put(self.db, "mailCreated1", True)
        with self.db:
            self.assertEqual(inbox.mail_events(self.db, [issue, pr, bot, issue])["pending"], 2)
        with patch.object(inbox, "fetch", side_effect=inbox.ApiError("offline")):
            self.assertEqual(len(inbox.drain_mail(self.db)["failed"]), 2)
        with patch.object(inbox, "fetch", side_effect=lambda k, n: iter([dict(make_item(n), kind=k)])):
            self.assertEqual(inbox.drain_mail(self.db)["refreshed"], [1, 2])
            self.assertEqual(inbox.mail_events(self.db, [issue, pr, bot])["pending"], 0)
            inbox.mail_events(self.db, [dict(issue, id="c")])
            self.assertEqual(inbox.drain_mail(self.db)["refreshed"], [1])

    def test_daily_excludes_release_items_even_after_changes(self):
        self.seed(dict(make_item(1), labels=[{"name": "fixed in next release"}]), make_item(2), make_item(3))
        inbox.put(self.db, "log2", [{"state": "release"}])
        inbox.put(self.db, "wake2", True)
        rows = inbox._list_rows(self.db, inbox.argparse.Namespace(daily=True))
        self.assertEqual([r["number"] for r in rows], [3])
        pr = dict(make_item(4), kind="pullRequest")
        inbox._record_item(self.db, 4, pr)
        merged = dict(pr, state="MERGED", mergeCommit={"oid": "abc"},
                      closingIssuesReferences=[{"url": make_item(1)["url"]}])
        inbox._record_item(self.db, 4, merged)
        inbox._record_item(self.db, 4, merged)
        updates = inbox._show_item(self.db, 4)["updates"]
        self.assertEqual(len(updates), 2)
        self.assertEqual(updates[-1]["previous_state"], "OPEN")
        self.assertEqual(updates[-1]["merge_commit"], "abc")

    def test_close_requires_confirmed_unchanged_explanation_and_reuses_it(self):
        item = make_item(1)
        self.seed(item)

        def preview(op, **fields):
            entry = dict(number=1, version=inbox.fingerprint(item, True), op=op, **fields)
            return inbox.preview(self.db, [entry])[0]["action"]["token"]

        reply = dict(value="2.23.0 已支持回译。", closure=dict(state_reason="completed", release="2.23.0"))
        with self.assertRaises(ValueError):
            preview("comment", **dict(reply, value="已完成"))
        with self.assertRaises(ValueError):
            preview("close")
        token = preview("comment", **reply)
        with patch.object(inbox, "fetch", side_effect=lambda *args: iter([item])), patch.object(inbox, "api") as api:
            api.side_effect = inbox.ApiError("timeout")
            with self.assertRaises(inbox.ApiError):
                inbox.apply_one(self.db, token)
            with self.assertRaises(ValueError):
                preview("close", comment_token=token)
            item["comments"].append(dict(author={"login": "tisfeng"}, url="receipt",
                                         body=api.call_args.args[1]["body"]))
            self.seed(item)
            self.assertEqual(preview("comment", **reply), token)
            self.assertEqual(inbox.apply_one(self.db, token)["resolution"], "recovered")
            close = preview("close", comment_token=token)
            api.side_effect = inbox.ApiError("rejected", status=422)
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, close)
            self.assertEqual(preview("comment", **reply), token)
            retry = preview("close", comment_token=token)
            self.assertNotEqual(close, retry)
            original = item["comments"][0]["body"]
            item["comments"][0]["body"] = "已编辑"
            self.seed(item)
            with self.assertRaises(ValueError):
                preview("close", comment_token=token)
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, retry)
            item["comments"][0]["body"] = original
            api.side_effect = None
            inbox.apply_one(self.db, retry)
            self.assertEqual([call.args[0].endswith("/comments") for call in api.call_args_list],
                             [True, False, False])

    def test_duplicate_reuses_existing_comment_and_binds_native_target(self):
        body = "也是重启后图标消失的问题，统一在 #2 跟进。"
        item = make_item(1, comments=[dict(author={"login": "tisfeng"}, body=body, url="receipt")])
        self.seed(item)
        entry = dict(number=1, version=inbox.fingerprint(item, True))
        comment = dict(entry, op="comment", value=body, closure=dict(state_reason="duplicate", duplicate_of=2))
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [dict(comment, value="统一在 #20 跟进。")])
        token = inbox.preview(self.db, [comment])[0]["action"]["token"]
        with patch.object(inbox, "fetch", side_effect=lambda *args: iter([item])), patch.object(inbox, "api") as api:
            self.assertEqual(inbox.apply_one(self.db, token)["status"], "already_satisfied")
            api.assert_not_called()
            close = dict(entry, op="close", comment_token=token)
            with self.assertRaises(ValueError):
                inbox.preview(self.db, [dict(close, duplicate_of=3)])
            action = inbox.preview(self.db, [close])[0]["action"]
            api.return_value = dict(state="open", id=123)
            inbox.apply_one(self.db, action["token"])
            self.assertEqual(api.call_args.args[1],
                             dict(state="closed", state_reason="duplicate", duplicate_issue_id=123))

    def seed(self, *items):
        opened = []
        for item in items:
            num = item["number"]
            inbox.put(self.db, num, item)
            if item["state"] == "OPEN":
                opened.append(num)
        inbox.put(self.db, "open", sorted(opened))
        inbox.put(self.db, "week", inbox.today()[:4] + inbox.date.fromisoformat(inbox.today()).strftime("%W"))
        self.db.commit()

    def test_write_safety_status_parsing_and_comment_recovery(self):
        body_http = "HTTP/2.0 502 Bad Gateway\r\nContent-Type: text/plain\r\n\r\nHTTP/2.0 422\r\n\r\n{\"status\":422}"
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(["gh"], 1, stdout=body_http, stderr="err")):
            with self.assertRaises(inbox.ApiError) as ctx_502:
                inbox.api("repos/tisfeng/Easydict/issues/800/comments", {"body": "x"})
        self.assertEqual(ctx_502.exception.status, 502)
        self.assertFalse(inbox._is_definite_rejection(ctx_502.exception))

        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess(["gh"], 1, stdout='{"status":422}', stderr="err")):
            with self.assertRaises(inbox.ApiError) as ctx_none:
                inbox.api("repos/tisfeng/Easydict/issues/800/comments", {"body": "x"})
        self.assertIsNone(ctx_none.exception.status)
        self.assertFalse(inbox._is_definite_rejection(ctx_none.exception))

        issue1, issue2 = make_item(800), make_item(801)
        self.seed(issue1, issue2)
        ver1, ver2 = inbox.fingerprint(issue1, True), inbox.fingerprint(issue2, True)
        tok1 = inbox.preview(self.db, [{"number": 800, "version": ver1, "op": "comment", "value": "a"}])[0]["action"]["token"]
        tok2 = inbox.preview(self.db, [{"number": 801, "version": ver2, "op": "comment", "value": "b"}])[0]["action"]["token"]

        with patch.object(inbox, "fetch", return_value=iter([issue1])), \
             patch.object(inbox, "api", side_effect=inbox.ApiError("Validation Failed", status=422)):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, tok1)
        self.assertEqual(inbox.get(self.db, tok1)["status"], "failed")
        self.assertIsNone(inbox.get(self.db, "inflight800"))
        retry_entry = inbox.preview(self.db, [{"number": 800, "version": ver1, "op": "comment", "value": "a"}])[0]
        self.assertNotEqual(retry_entry["action"]["token"], tok1)
        self.assertEqual(retry_entry["status"], "pending")

        with patch.object(inbox, "fetch", return_value=iter([issue2])), \
             patch.object(inbox, "api", side_effect=inbox.ApiError("timeout", status=None)):
            with self.assertRaises(inbox.ApiError):
                inbox.apply_one(self.db, tok2)
        self.assertEqual(inbox.get(self.db, tok2)["status"], "uncertain")
        self.assertEqual(inbox.get(self.db, "inflight801"), tok2)
        self.assertEqual(inbox.preview(self.db, [{"number": 801, "version": ver2, "op": "comment", "value": "b"}])[0]["action"]["token"], tok2)

        live2 = make_item(801, comments=[{
            "id": "c1", "url": "https://github.com/tisfeng/Easydict/issues/801#issuecomment-1",
            "author": {"login": "tisfeng", "__typename": "User"},
            "body": f"b\n\n<!-- maintainer-inbox:{tok2} -->", "updatedAt": "2026-12-04T01:00:00Z",
        }])
        with patch.object(inbox, "fetch", return_value=iter([live2])):
            recovered = inbox.apply_one(self.db, tok2)
        self.assertEqual(recovered["resolution"], "recovered")
        self.assertEqual(recovered["receipt"], "https://github.com/tisfeng/Easydict/issues/801#issuecomment-1")
        self.assertIsNone(inbox.get(self.db, "inflight801"))

    def test_sync_not_found_gone_and_pending_invalidation(self):
        issue_100, issue_101 = make_item(100), make_item(101)
        self.seed(issue_100, issue_101)
        ver_101 = inbox.fingerprint(issue_101, True)
        old_token = inbox.preview(self.db, [{"number": 101, "version": ver_101, "op": "comment", "value": "hi"}])[0]["action"]["token"]
        self.db.commit()

        for err in (
            inbox.ApiError("mixed", status=200, graphql_errors=[
                {"type": "NOT_FOUND", "path": ["repository", "issue"]},
                {"type": "FORBIDDEN", "path": ["repository", "issue", "comments"]},
            ]),
            inbox.ApiError("Bad Gateway", status=502, graphql_errors=[{"type": "NOT_FOUND", "path": ["repository", "issue"]}]),
        ):
            with patch.object(inbox, "issues", return_value=iter([(issue_100, False)])), \
                 patch.object(inbox, "fetch", side_effect=lambda k, n=None, e=err: iter([]) if n is None else (_ for _ in ()).throw(e)):
                with self.assertRaises(inbox.ApiError):
                    inbox.sync(self.db)
                self.db.rollback()
            self.assertEqual(inbox.get(self.db, 101)["state"], "OPEN")

        not_found = inbox.ApiError("not found", status=200, graphql_errors=[{"type": "NOT_FOUND", "path": ["repository", "issue"]}])
        with patch.object(inbox, "issues", return_value=iter([(issue_100, False)])), \
             patch.object(inbox, "fetch", side_effect=lambda k, n=None: iter([]) if n is None else (_ for _ in ()).throw(not_found)):
            res = inbox.sync(self.db)
        self.assertEqual(res["gone"], [101])
        self.assertEqual(inbox.get(self.db, "open"), [100])
        self.assertEqual(inbox.get(self.db, old_token)["status"], "invalidated")

        with patch.object(inbox, "fetch", return_value=iter([issue_101])):
            inbox.sync_numbers(self.db, [101])
        with patch.object(inbox, "fetch", return_value=iter([issue_101])):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, old_token)
        repreview = inbox.preview(self.db, [{"number": 101, "version": ver_101, "op": "comment", "value": "hi"}])[0]
        self.assertNotEqual(repreview["action"]["token"], old_token)
        self.assertEqual(repreview["status"], "pending")

    def test_chat_role_exclusivity_and_multiprocess_reserve(self):
        inbox.put(self.db, 900, make_item(900))
        inbox.put(self.db, 901, make_item(901))
        inbox.chat(self.db, {"op": "primary", "hostId": "h1", "threadId": "main-1", "projectId": "p1"})
        token = inbox.chat(self.db, {"op": "reserve", "caller": "main-1", "numbers": [900, 901], "topic": "测试专题"})["route"]["token"]
        inbox.chat(self.db, {"op": "bind", "caller": "main-1", "token": token, "hostId": "h1", "threadId": "t-900"})

        with self.assertRaises(ValueError):
            inbox.chat(self.db, {"op": "migrate-primary", "oldThreadId": "main-1", "hostId": "h1", "threadId": "t-900", "projectId": "p1", "confirmedByMaintainer": True})
        with self.assertRaises(ValueError):
            inbox.chat(self.db, {"op": "unbind", "caller": "main-1", "numbers": [901], "expectedThreadId": "wrong", "confirmedByMaintainer": True})
        with self.assertRaises(ValueError):
            inbox.chat(self.db, {"op": "unbind", "caller": "main-1", "numbers": [900], "expectedThreadId": "t-900", "confirmedByMaintainer": True})

        with sqlite3.connect(self.root / "inbox.sqlite3") as file_db:
            file_db.execute("CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            inbox.put(file_db, 950, make_item(950))
            inbox.chat(file_db, {"op": "primary", "hostId": "h1", "threadId": "main-p", "projectId": "p1"})
            file_db.commit()

        q = Queue()
        procs = [Process(target=_concurrent_reserve_worker, args=(str(self.root), "main-p", [950], "并发测试", q)) for _ in range(4)]
        for proc in procs:
            proc.start()
        for proc in procs:
            proc.join(timeout=15)
            self.assertEqual(proc.exitcode, 0)
        outcomes = [q.get(timeout=5) for _ in procs]
        self.assertTrue(all(kind == "ok" for kind, _ in outcomes), outcomes)
        self.assertEqual([p["action"] for _, p in outcomes].count("create"), 1)
        self.assertEqual([p["action"] for _, p in outcomes].count("wait"), 3)
        self.assertEqual(len({p["route"]["token"] for _, p in outcomes}), 1)


if __name__ == "__main__":
    unittest.main()
