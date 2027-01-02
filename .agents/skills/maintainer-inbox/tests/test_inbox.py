#!/usr/bin/env python3
"""Core safety, migration, and query invariants for maintainer-inbox scripts/inbox.py."""
import json
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
SCRIPTS_DIR = Path(__file__).resolve().parents[1] / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
import inbox  # noqa: E402

def make_item(number, *, state="OPEN", comments=None, kind="issue"):
    base = {
        "number": number,
        "title": f"Item #{number}",
        "body": "Body",
        "url": f"https://github.com/tisfeng/Easydict/{'pull' if kind == 'pullRequest' else 'issues'}/{number}",
        "state": state,
        "stateReason": None,
        "author": {"login": "alice"},
        "createdAt": "2026-12-01T00:00:00Z",
        "updatedAt": "2026-12-04T00:00:00Z",
        "labels": [],
        "comments": comments or [],
        "kind": kind,
    }
    if kind == "pullRequest":
        base.update({"headRefOid": "abc123", "baseRefOid": "def456", "baseRefName": "dev", "files": [], "reviews": [], "reviewThreads": [], "closingIssuesReferences": []})
    return base

class InboxCoreInvariantsTest(unittest.TestCase):
    def setUp(self):
        credential = patch.object(inbox.comment_bot, "installation_token", return_value="bot-token")
        credential.start()
        self.addCleanup(credential.stop)
        self.tmpdir = tempfile.TemporaryDirectory()
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
    def tearDown(self):
        self.db.close()
        self.tmpdir.cleanup()
    def seed(self, *items):
        for item in items:
            inbox._upsert_item(self.db, item, fetched=True)
        inbox.kv_put(self.db, "week", inbox.today()[:4] + inbox.date.fromisoformat(inbox.today()).strftime("%W"))
        self.db.commit()
    def test_owner_notice_dedupes_same_day_or_version_without_lifetime_lockout(self):
        item = make_item(42, kind="pullRequest")
        self.seed(item)
        entry = dict(number=42, version=inbox.discussion_version(item), op="comment", purpose="request",
                     value="@tisfeng 这个选项需要默认开启吗？")
        rec, = inbox.preview(self.db, [entry])
        # Same-day or uncertain duplicate @tisfeng mention is blocked.
        for status in ("uncertain", "done"):
            saved = dict(rec, status=status, verifiedAt=inbox.now_iso())
            inbox._save_action(self.db, saved)
            with self.assertRaisesRegex(ValueError, "already notified"):
                inbox.preview(self.db, [entry])
        # Next day + new discussion version allows a follow-up @tisfeng mention.
        inbox._save_action(self.db, dict(rec, status="done", verifiedAt="2020-01-01T00:00:00+08:00"))
        item["headRefOid"] = "new"
        self.seed(item)
        entry.update(version=inbox.discussion_version(item), value="@tisfeng 新提交已更新，请确认。")
        self.assertEqual(inbox.preview(self.db, [entry])[0]["status"], "pending")

    def test_missing_bot_configuration_blocks_close_before_writes(self):
        item = make_item(88)
        self.seed(item)
        spec = dict(number=88, op="close", version=inbox.fingerprint(item, True),
                    state_reason="completed", comment="已解决。")
        action = inbox.preview(self.db, [spec])[0]["action"]
        self.assertEqual(action["sender"], "easydict-bot")
        with patch.object(inbox, "fetch", return_value=iter([item])), patch.object(inbox, "api") as api:
            inbox.comment_bot.installation_token.side_effect = FileNotFoundError("missing app id")
            api.return_value = {"login": "tisfeng"}
            args = inbox.argparse.Namespace(command="apply", approved=[action["token"]])
            self.assertEqual(inbox.run(self.db, args)[0]["error"], "missing app id")
            api.assert_called_once_with("user")
        self.assertIsNone(self.db.execute("SELECT inflight_token FROM items WHERE number=88").fetchone()[0])

    def test_offline_search_cjk_english_and_daily_exclusion(self):
        i1 = make_item(1)
        i1["body"] = "### 请先确认\n- [x] README\n\n### 问题描述\n\nOCR 识别中文乱码"
        i2 = dict(make_item(2), labels=[{"name": "fixed in next release"}])
        i3 = make_item(3, state="CLOSED")
        self.seed(i1, i2, i3, make_item(4))
        inbox.record(self.db, "decide", [{"number": 4, "version": inbox.fingerprint(make_item(4), True), "state": "release", "progress": "unchanged", "reason": "fixed"}])
        with patch.object(inbox, "api", side_effect=AssertionError):
            self.assertEqual(inbox.search(self.db, "ocr")[0]["description"], "OCR 识别中文乱码")
            self.assertEqual(inbox.search(self.db, "乱码")[0]["number"], 1)
            self.assertEqual(inbox.search(self.db, "#3")[0]["state"], "CLOSED")
            self.assertEqual(inbox.search(self.db, "99999999999999999999"), [])
            daily = inbox._list_rows(self.db, inbox.argparse.Namespace(daily=True))
            self.assertEqual([r["number"] for r in daily], [])
    def test_legacy_records_migration_preserves_state(self):
        legacy_db = sqlite3.connect(":memory:")
        legacy_db.execute("CREATE TABLE records(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        item = make_item(42)
        ver = inbox.fingerprint(item, True)
        tok = inbox.digest({"number": 42, "version": ver, "op": "comment", "purpose": "answer", "value": "hi"})
        rows = {
            "42": item,
            "open": [42],
            "group42": {"name": "OCR", "reason": "same root"},
            "log42": [{"number": 42, "state": "shown", "reason": "triage", "version": ver}],
            "wake42": False,
            "actions42": [tok],
            tok: {"action": {"number": 42, "op": "comment", "purpose": "answer", "value": "hi", "token": tok}, "status": "done", "receipt": "url"},
            "mailThrough": 1700000000,
        }
        for k, v in rows.items():
            legacy_db.execute("INSERT INTO records VALUES (?,?)", (k, inbox.encode(v)))
        legacy_db.commit()
        self.assertFalse(inbox.initialized(legacy_db))
        inbox.init_db(legacy_db)
        self.assertTrue(inbox.initialized(legacy_db))
        info = inbox.summary(legacy_db, 42)
        self.assertEqual(info["group"]["name"], "OCR")
        self.assertEqual(info["decision"], "shown")
        self.assertEqual(inbox.kv_get(legacy_db, "mailThrough"), 1700000000)
        self.assertEqual(inbox._show_item(legacy_db, 42)["actions"][0]["receipt"], "url")
        legacy_db.close()
    def test_mail_deduplication_bot_filter_and_isolated_retry(self):
        issue = dict(id="a", from_="alice <notifications@github.com>", subject="[tisfeng/Easydict] bug (Issue #1)")
        pr = dict(id="b", from_="bob <notifications@github.com>", subject="Re: [tisfeng/Easydict] pr (PR #2)")
        bot = dict(id="bot", from_='"github-actions[bot]" <notifications@github.com>', subject="[tisfeng/Easydict] ci (PR #3)")
        through = inbox.mail_window(self.db)["through"]
        with patch.object(inbox, "fetch_many", side_effect=[inbox.ApiError("offline"), ({2: make_item(2, kind="pullRequest")}, set())]):
            res = inbox.sync_mail(self.db, [issue, issue, pr, bot], through)
        self.assertEqual(res["refreshed"], [2])
        self.assertEqual(res["failed"][0]["number"], 1)
        with patch.object(inbox, "fetch_many", return_value=({1: make_item(1)}, set())) as f:
            res2 = inbox.sync_mail(self.db, [issue, pr, bot], through)
            self.assertEqual(res2["refreshed"], [1])
            self.assertEqual(inbox.sync_mail(self.db, [issue, pr, bot], through)["refreshed"], [])
            f.assert_called_once_with([1])
    def test_closed_member_refresh_invalidates_unchanged_pr_evidence(self):
        pr, member = make_item(2, kind="pullRequest"), make_item(1, state="CLOSED")
        self.seed(pr, member)
        inbox.record(self.db, "evidence", [dict(number=2, version=inbox.fingerprint(pr, True),
                     head=pr["headRefOid"], members={"1": inbox.fingerprint(member, True)},
                     scenarios=[{"status": "pass"}], reason="verified linked issue")])
        self.assertTrue(inbox.summary(self.db, 2)["evidence_current"])
        with patch.object(inbox, "fetch", side_effect=lambda kind: iter([pr] if kind == "pullRequest" else [])):
            with patch.object(inbox, "fetch_many", side_effect=inbox.ApiError("offline")):
                inbox.sync(self.db, force_full=True)
            self.assertFalse(inbox.summary(self.db, 2)["evidence_current"])
            with patch.object(inbox, "fetch_many", return_value=({1: dict(member, body="new steps")}, set())):
                inbox.sync(self.db, force_full=True)
            self.assertFalse(inbox.summary(self.db, 2)["evidence_current"])
            self.assertEqual(inbox.get_item(self.db, 1)["body"], "new steps")
        # Listed as open, then deleted before the batched detail query.
        with patch.object(inbox, "_collect_changed_open_numbers", side_effect=[({1}, [1]), ({2}, [])]), \
             patch.object(inbox, "fetch_many", side_effect=[({}, {1}), ({}, set())]):
            self.assertEqual(inbox.sync(self.db)["gone"], [1])
        self.assertEqual(inbox.get_item(self.db, 1)["state"], "GONE")

    def test_sync_not_found_gone_and_rollback_on_other_errors(self):
        i100, i101 = make_item(100), make_item(101)
        self.seed(i100, i101)
        tok = inbox.preview(self.db, [{"number": 101, "version": inbox.fingerprint(i101, True), "op": "comment", "purpose": "answer", "value": "hi"}])[0]["action"]["token"]
        self.db.commit()
        errors = [{"type": "NOT_FOUND", "path": ["repository", "n0"]}]
        for status in (502, 200):
            error = inbox.ApiError("not found", status=status, graphql_errors=errors, data={"repository": {"n0": None}})
            with patch.object(inbox, "fetch", side_effect=lambda kind: iter([i100] if kind == "issue" else [])), \
                 patch.object(inbox, "query", side_effect=error):
                if status == 502:
                    with self.assertRaises(inbox.ApiError):
                        inbox.sync(self.db, force_full=True)
                    self.db.rollback()
                    self.assertEqual(inbox.get_item(self.db, 101)["state"], "OPEN")
                else:
                    res = inbox.sync(self.db, force_full=True)
        self.assertEqual(res["gone"], [101])
        self.assertEqual(inbox.get_item(self.db, 101)["state"], "GONE")
        with patch.object(inbox, "fetch", return_value=iter([i101])):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, tok)
    def warn(self, item, entry, *, recover=False):
        action = inbox.preview(self.db, [dict(entry, op="quality-warn")])[0]["action"]
        summary, request, deadline = inbox.coord.without_intro(action["value"]).split("\n\n")
        self.assertIn(entry["summary"], summary)
        self.assertNotIn(entry["evidence"], summary)
        self.assertIn("导出日志", request)
        self.assertIn("24 小时", deadline)
        url = item["url"] + "#issuecomment-10"
        note = dict(url=url, createdAt="2026-12-03T00:00:00Z", updatedAt="2026-12-03T00:02:00Z",
                    author=dict(login="easydict-bot", __typename="Bot"),
                    body=action["value"] + "\n\n<!-- maintainer-inbox:" + action["token"] + " -->")
        live = dict(item, comments=[note])
        reads = [iter([item]), iter([live])]
        if recover:
            reads.insert(1, inbox.ApiError("timeout"))
        with patch.object(inbox, "fetch", side_effect=reads), \
             patch.object(inbox.comment_bot, "post", return_value=url) as post:
            if recover:
                from types import SimpleNamespace
                with self.assertRaises(inbox.ApiError):
                    inbox.apply_one(self.db, action["token"])
                self.db.rollback()
                self.assertFalse(inbox.quality.status(self.db)["warnings"])
                inbox.run(self.db, SimpleNamespace(command="reconcile", confirmed_unsent=action["token"]))
            inbox.apply_one(self.db, action["token"])
            post.assert_called_once()
        self.assertEqual(inbox.quality.status(self.db)["warnings"]["3"]["state"], "checkLabel")
        import workflow
        with patch.object(inbox, "_resolve_label_name", side_effect=lambda label: label):
            step = workflow.run(self.db, dict(op="labels", number=3, version=inbox.fingerprint(live, True),
                                              state="need more info", explanation=url))[0]["action"]
        self.assertEqual(step["add"], ["need more info"])
        live = dict(live, labels=item["labels"] + [{"name": step["add"][0]}])
        self.seed(live)
        return live

    def test_old_bug_reproduction_before_quality_pass(self):
        import workflow
        item = make_item(3)
        item["author"]["__typename"] = "User"
        item["labels"] = [{"name": "bug"}]
        self.seed(item)
        inbox.kv_put(self.db, "qualitySince", "2026-12-20T00:00:00+00:00")
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, item)), action="assessed"))
        entry = dict(number=3, version=inbox.fingerprint(item, True))
        self.assertTrue(inbox.needs_quality_check(self.db, item))
        self.assertFalse(inbox.needs_quality_check(self.db, dict(item, labels=[])))
        with self.assertRaisesRegex(ValueError, "verify Bug logs"):
            workflow.run(self.db, dict(entry, op="reserve"))
        workflow.run(self.db, dict(entry, op="ui-defer", reason="冷启动后截图"))
        task = workflow.run(self.db, dict(entry, op="reserve", purpose="reproduction"))
        self.assertTrue(task["reproductionOnly"])
        workflow.run(self.db, dict(entry, op="finish", result="未能复现"))
        warning = dict(entry, op="quality-warn", reviewed=True, reason="缺少日志", problem="logs",
                       logsVerified=False, attempt="not-reproduced", summary="按描述测试后暂未复现。", evidence="冷启动后截图未重现")
        workflow.run(self.db, dict(entry, op="ui-done", outcome="cancelled", reason="结束本轮复现"))
        for change in (dict(attempt="blocked"), dict(logsVerified=True), dict(evidence=""), dict(confirmation="source")):
            with self.assertRaisesRegex(ValueError, "inconclusive"):
                inbox.preview(self.db, [dict(warning, **change)])
        for op, field in [("comment", "warning"), ("close", "quality")]:
            old = {"op": op, field: {"bug": True}}
            with self.assertRaisesRegex(ValueError, "Preview again"):
                inbox.guard(self.db, item, old)
            inbox.guard(self.db, item, old, matched=True)
        live = self.warn(item, warning)
        edited = dict(live, labels=[{"name": "need more info"}])
        self.assertTrue(inbox.needs_quality_check(self.db, edited))
        with self.assertRaisesRegex(ValueError, "verify Bug logs"):
            inbox.guard(self.db, edited, dict(op="ui-defer"))
        entry.update(version=inbox.fingerprint(live, True))
        with self.assertRaisesRegex(ValueError, "verify Bug logs"):
            workflow.run(self.db, dict(entry, op="reserve", purpose="reproduction"))
        workflow.run(self.db, dict(entry, op="quality-pass", confirmation="reproduced", evidence="第二次冷启动截图后确认闪退"))
        self.assertFalse(inbox.needs_quality_check(self.db, live))
        self.assertFalse(inbox.quality.status(self.db)["warnings"])
        with self.assertRaisesRegex(ValueError, "reproduction task"):
            workflow.run(self.db, dict(entry, op="handoff"))
        self.assertFalse(workflow.run(self.db, dict(entry, op="reserve"))["reproductionOnly"])

    def test_quality_warning_deadline_and_early_completion(self):
        import workflow
        item = make_item(3)
        item["author"]["__typename"] = "User"
        item["labels"] = [{"name": "bug"}]
        self.seed(item)
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, item)), action="assessed"))
        entry = dict(number=3, version=inbox.fingerprint(item, True), problem="logs", reviewed=True, logsVerified=False, attempt="not-reproduced", summary="按描述测试后暂未复现。",
                     evidence="按原步骤验证未复现", reason="缺少日志。")
        with self.assertRaisesRegex(ValueError, "24-hour"):
            inbox.preview(self.db, [dict(entry, op="quality-close")])
        live = self.warn(item, entry, recover=True)
        entry.update(version=inbox.fingerprint(live, True))
        due = inbox.datetime.fromisoformat("2026-12-04T00:00:00+00:00").timestamp()
        with patch("time.time", return_value=due - 1):
            self.assertEqual(inbox.quality.status(self.db)["warnings"]["3"]["state"], "waiting")
            with self.assertRaisesRegex(ValueError, "24-hour"):
                inbox.preview(self.db, [dict(entry, op="quality-close")])
            with self.assertRaisesRegex(ValueError, "Use quality-close"):
                inbox.preview(self.db, [dict(entry, op="close", state_reason="not_planned", comment="缺少日志")])
            with self.assertRaisesRegex(ValueError, "Already warned"):
                inbox.preview(self.db, [dict(entry, op="quality-warn")])
        with patch("time.time", return_value=due):
            self.assertEqual(inbox.quality.status(self.db)["warnings"]["3"]["state"], "due")
            self.assertEqual(workflow.run(self.db, dict(op="begin", fullAfter=3600))["qualityDue"], [3])
        for body, op in [("still missing", "quality-incomplete"), ("https://example.org/log.zip", "quality-pass")]:
            changed = dict(live, body=body)
            self.seed(changed)
            inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, changed)), action="assessed"))
            entry.update(version=inbox.fingerprint(changed, True))
            self.assertEqual(inbox.quality.status(self.db)["warnings"]["3"]["state"], "reassess")
            with self.assertRaisesRegex(ValueError, "24-hour"):
                inbox.preview(self.db, [dict(entry, op="quality-close")])
            with patch("time.time", return_value=due - 1):
                workflow.run(self.db, dict(entry, op=op, evidence=body, logsVerified=op == "quality-pass"))
            if op == "quality-incomplete":
                self.assertEqual(inbox.quality.status(self.db)["warnings"]["3"]["deadline"], due)
        self.assertFalse(inbox.quality.status(self.db)["warnings"])
        self.assertFalse(inbox.needs_quality_check(self.db, changed))

    def test_unreproduced_allows_dev_or_stable_test_with_core_safety_guards(self):
        inbox.kv_put(self.db, "patrol", dict(realtime=True, numbers=[3]))
        import workflow
        item = dict(make_item(3), author=dict(login="alice", __typename="User"), labels=[{"name": "bug"}])
        self.seed(item)
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, item)), action="assessed"))
        entry = dict(number=3, op="quality-close", version=inbox.discussion_version(item),
                     problem="unreproduced",
                     reportedVersion="2.9.1", safeToClose=True, comment="未复现，请升级重试。")
        with patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="scheduled", EASYDICT_MAINTENANCE_SCOPE=""), \
             patch.object(inbox, "api", return_value=dict(user=dict(login="alice", id=101), state="open")), \
             patch.object(workflow, "mode", return_value="normal"):
            test = dict(op="ui-done", number=3, version=entry["version"], outcome="verified",
                        reason="macOS menu and shortcut", attempt="not-reproduced", testedVersion="2.10.0")
            workflow.run(self.db, dict(op="ui-pending", number=3, reason="verify reproduction"))
            workflow.run(self.db, dict(op="reserve", number=3, lane="ui", purpose="reproduction"))
            workflow.run(self.db, dict(op="bind", number=3, thread="verify", worktree="/verify", branch="fix/menu"))
            workflow.run(self.db, dict(test, channel="dev"))
            workflow.run(self.db, dict(op="finish", number=3, result="not reproduced"))
            with self.assertRaisesRegex(ValueError, "Verify Bug logs"):
                inbox.preview(self.db, [entry])
            workflow.run(self.db, dict(op="quality-pass", number=3, version=entry["version"],
                                      logsVerified=True, evidence="Reviewed the attached application log"))
            # P2: dev build verification is accepted (no strict channel=="stable" / latest-release lock).
            with self.assertRaises(ValueError):
                inbox.preview(self.db, [dict(entry, safeToClose=False)])
            action = inbox.preview(self.db, [entry])[0]["action"]
            self.assertEqual(action["state_reason"], "not_planned")
            self.assertEqual(action["quality"]["label"], "cannot reproduce")
            with self.assertRaises(ValueError):
                inbox.guard(self.db, dict(item, body="new evidence"), action)
            with self.assertRaises(ValueError):
                inbox.guard(self.db, dict(item, labels=item["labels"] + [dict(name="P0")]), action)
            inbox.kv_put(self.db, "qualityWarning:3", {"token": "pending"})
            with self.assertRaises(ValueError):
                inbox.preview(self.db, [entry])

    def test_unreproduced_backfill_tracks_original_closure_without_reposting(self):
        stamp = "2026-12-05T00:00:00Z"
        url = make_item(3)["url"] + "#issuecomment-1"
        item = dict(make_item(3), state="CLOSED", stateReason="NOT_PLANNED", closedAt=stamp,
                    labels=[dict(name="bug")], comments=[dict(author=dict(login="tisfeng"), body="未复现", url=url)])
        self.seed(item)
        entry = dict(number=3, op="quality-tag", version=inbox.fingerprint(item, True), reviewed=True,
                     attempt="not-reproduced", evidence="menu and shortcut", explanation=url)
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [entry])
        remote = dict(name="cannot reproduce", user=dict(login="alice", id=101), state="closed", state_reason="not_planned", closed_at=stamp)
        tagged = dict(item, labels=item["labels"] + [dict(name="cannot reproduce")])
        with patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="manual", EASYDICT_MAINTENANCE_SCOPE="3:quality-tag"), \
             patch.object(inbox, "api", return_value=remote) as api, \
             patch.object(inbox, "fetch", side_effect=[iter([item]), iter([tagged])]):
            with self.assertRaises(ValueError):
                inbox.preview(self.db, [dict(entry, explanation="unknown")])
            api.reset_mock()
            action = inbox.preview(self.db, [entry])[0]["action"]
            api.assert_called_once_with("repos/tisfeng/Easydict/issues/3")
            inbox.apply_one(self.db, action["token"])
            self.assertEqual(api.call_args_list[1].args, ("repos/tisfeng/Easydict/issues/3",))
            self.assertEqual(api.call_args.args, ("repos/tisfeng/Easydict/issues/3/labels", {"labels": ["cannot reproduce"]}))
        self.assertFalse(inbox.observed(dict(tagged, labels=tagged["labels"] + [dict(name="insufficient information")]),
                                        action)["matched"])
        self.seed(dict(tagged, body="updated steps"))
        self.assertEqual(inbox.quality.status(self.db)["reassess"]["3"]["label"], "cannot reproduce")

    @patch("time.time", lambda: inbox.datetime.fromisoformat("2026-12-05T00:00:00+00:00").timestamp())
    def test_quality_closure_and_legacy_recovery(self):
        import workflow
        item = make_item(3)
        item["author"]["__typename"] = "User"
        item["labels"] = [{"name": "bug"}]
        item["body"] = "### Runtime log(zip file)\n\nMenu icon does not hide"
        self.seed(item)
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, item)), action="assessed"))
        entry = dict(op="quality-close", number=3, version=inbox.fingerprint(item, True),
                     problem="logs", reviewed=True, logsVerified=False, attempt="not-reproduced", summary="按描述测试后暂未复现。",
                     evidence="按原步骤验证未复现", reason="缺少运行日志。")
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [entry])
        self.assertFalse(workflow.issue_progress(self.db)[3]["quality"]["zipCandidate"])
        with self.assertRaisesRegex(ValueError, "verify Bug logs"):
            workflow.run(self.db, dict(entry, op="quality-pass", evidence="截图"))
        with self.assertRaisesRegex(ValueError, "verify Bug logs"):
            inbox.guard(self.db, item, dict(op="label", value="investigating"))
        item = self.warn(item, entry)
        entry.update(version=inbox.fingerprint(item, True))
        user = dict(id=101, login="alice")
        stamp = "2026-12-05T00:00:00Z"
        with patch.object(inbox, "api", return_value=dict(user=user, state="open")):
            action = inbox.preview(self.db, [entry])[0]["action"]
        self.assertIn("@alice", action["comment"])
        self.assertIn("ZIP", action["comment"])
        self.assertIn("重新打开", action["comment"])
        url = item["url"] + "#issuecomment-1"
        published = dict(item, comments=item["comments"] + [dict(url=url, author=dict(login="easydict-bot", __typename="Bot"),
                                              body=action["comment"] + "\n\n<!-- maintainer-inbox:" + action["token"] + " -->")])
        closed = dict(published, state="CLOSED", stateReason="NOT_PLANNED", closedAt=stamp,
                      labels=[{"name": "bug"}, {"name": "insufficient information"}])
        partial = dict(closed, labels=closed["labels"] + [{"name": "need more info"}])
        self.assertFalse(inbox.observed(partial, action)["matched"])
        from types import SimpleNamespace
        reads = [iter([item]), iter([published]), iter([published]), iter([published]),
                 iter([published]), inbox.ApiError("timeout"), iter([closed])]
        calls = [{"name": "insufficient information"}, inbox.ApiError("rejected", status=422), dict(user=user, state="open"),
                 {"name": "insufficient information"}, inbox.ApiError("lost"), dict(user=user, state="open"),
                 {"name": "insufficient information"}, {"closed_at": stamp}]
        with patch.object(inbox, "fetch", side_effect=reads), \
             patch.object(inbox.comment_bot, "post", return_value=url) as post, \
             patch.object(inbox, "api", side_effect=calls) as api:
            with self.assertRaisesRegex(ValueError, "422"):
                inbox.apply_one(self.db, action["token"])
            self.seed(published)
            retry = dict(entry, version=inbox.fingerprint(published, True))
            token = inbox.preview(self.db, [retry])[0]["action"]["token"]
            with self.assertRaisesRegex(inbox.ApiError, "lost"):
                inbox.apply_one(self.db, token)
            inbox.run(self.db, SimpleNamespace(command="reconcile", confirmed_unsent=token))
            token = inbox.preview(self.db, [retry])[0]["action"]["token"]
            with self.assertRaisesRegex(inbox.ApiError, "timeout"):
                inbox.apply_one(self.db, token)
            inbox.run(self.db, SimpleNamespace(command="reconcile", confirmed_unsent=token))
            inbox.apply_one(self.db, token)
            post.assert_called_once()
            self.assertEqual(api.call_args.args[1]["labels"], ["bug", "insufficient information"])
        self.assertNotIn("alerts", inbox.quality.status(self.db))
        self.assertFalse(inbox.quality.status(self.db)["reassess"])
        reply = dict(author=dict(login="other"), body="https://example.org/unrelated.zip")
        self.assertFalse(inbox.quality.evidence(dict(closed, comments=[reply]))["zipCandidate"])
        self.seed(dict(closed, comments=[dict(reply, author=item["author"])]))
        self.assertTrue(inbox.quality.status(self.db)["reassess"]["3"]["zipCandidate"])
        self.seed(dict(closed, body="new", closedAt="2026-12-07T00:00:00Z"))
        self.assertFalse(inbox.quality.status(self.db)["reassess"])
        with patch.object(inbox, "api", return_value=dict(user=user, state="closed", closed_at=stamp, state_reason="not_planned")):
            self.seed(closed)
            source = dict(number=3, op="quality-reopen", version=inbox.fingerprint(closed, True),
                          complete=True, confirmation="source", evidence="已定位关闭路径与触发条件")
            self.assertEqual(inbox.preview(self.db, [source])[0]["action"]["confirmation"], "source")
        fixed = dict(closed, labels=[{"name": "bug"}, {"name": "low quality"}], body=item["body"] + "\n[log.zip](https://example.org/log.zip)")
        self.seed(fixed)
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(inbox.human_inputs(self.db, fixed)), action="assessed"))
        self.assertTrue(inbox.quality.status(self.db)["reassess"]["3"]["zipCandidate"])
        reopen = dict(number=3, op="quality-reopen", version=inbox.fingerprint(fixed, True),
                      complete=True, evidence="已读日志")
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [reopen])
        remote = dict(user=user, state="closed", closed_at=stamp, state_reason="not_planned")
        with patch.object(inbox, "api", return_value=remote) as api, \
             patch.object(inbox, "fetch", side_effect=[iter([fixed]), iter([dict(item, labels=[{"name": "bug"}], body=fixed["body"])])]):
            token = inbox.preview(self.db, [dict(reopen, logsVerified=True)])[0]["action"]["token"]
            inbox.apply_one(self.db, token)
            self.assertEqual(api.call_args.args[1]["labels"], ["bug"])
        self.assertIsNone(inbox.kv_get(self.db, "quality:3"))

    def test_compound_close_and_write_safety_recovery(self):
        item = make_item(1)
        pr = make_item(2, state="MERGED", kind="pullRequest")
        self.seed(item, pr)
        ver = inbox.fingerprint(item, True)
        with self.assertRaises(ValueError):
            inbox.preview(self.db, [{"number": 1, "version": ver, "op": "close", "state_reason": "completed"}])
        tok = inbox.preview(self.db, [{"number": 1, "version": ver, "op": "close", "comment": "统一在 #99 跟进。", "state_reason": "duplicate", "duplicate_of": 99}])[0]["action"]["token"]
        calls = []
        def fake_api(path, payload=None, method=None, **kwargs):
            calls.append((method or ("POST" if payload is not None else "GET"), path))
            if path == "repos/tisfeng/Easydict/issues/99":
                return {"state": "open", "id": 9901}
            if path.endswith("/comments"):
                self.assertEqual(kwargs, {"bearer": "bot-token"})
                return {"user": {"login":"easydict-bot[bot]", "type":"Bot"}, "body":payload["body"], "html_url": "https://github.com/tisfeng/Easydict/issues/1#issuecomment-1"}
            if path == "repos/tisfeng/Easydict/issues/1" and len(calls) == 3:
                raise inbox.ApiError("timeout", status=502)
            return {"state": "closed"}
        published = dict(item, comments=[dict(url="https://github.com/tisfeng/Easydict/issues/1#issuecomment-1", author={"login":"easydict-bot","__typename":"Bot"},
                                             body=f"{inbox.coord.INTRO}统一在 #99 跟进。\n\n<!-- maintainer-inbox:{tok} -->")])
        with patch.object(inbox, "fetch", side_effect=[iter([item]), iter([published]), iter([published]), iter([item])]), patch.object(inbox, "api", side_effect=fake_api):
            with self.assertRaises(inbox.ApiError):
                inbox.apply_one(self.db, tok)
            self.assertEqual(self.db.execute("SELECT inflight_token FROM items WHERE number=1").fetchone()[0], tok)
            with self.assertRaisesRegex(ValueError, "Reconcile"):
                inbox.apply_one(self.db, tok)
            item["state"], item["stateReason"] = "CLOSED", "DUPLICATE"
            with patch.object(inbox, "query", return_value={"issue":{"duplicateOf":{"url":"https://github.com/tisfeng/Easydict/issues/99"}}}):
                res = inbox.apply_one(self.db, tok)
            self.assertEqual(res["status"], "done")
            self.assertEqual(res["receipt"], "https://github.com/tisfeng/Easydict/issues/1#issuecomment-1")
            self.assertEqual(sum(1 for _, p in calls if p.endswith("/comments")), 1)
            self.assertIsNone(self.db.execute("SELECT inflight_token FROM items WHERE number=1").fetchone()[0])
        # Definite 422 unlocks inflight and marks failed; MERGED PR refuses close.
        i3 = make_item(3)
        self.seed(i3)
        t3 = inbox.preview(self.db, [{"number": 3, "version": inbox.fingerprint(i3, True), "op": "comment", "purpose": "answer", "value": "x"}])[0]["action"]["token"]
        with patch.object(inbox, "fetch", return_value=iter([i3])), patch.object(inbox, "api", side_effect=inbox.ApiError("Validation Failed", status=422)):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, t3)
        self.assertIsNone(self.db.execute("SELECT inflight_token FROM items WHERE number=3").fetchone()[0])
        self.assertEqual(json.loads(self.db.execute("SELECT record_json FROM actions WHERE token=?", (t3,)).fetchone()[0])["status"], "failed")
        pr_open = make_item(4, kind="pullRequest")
        self.seed(pr_open)
        close = dict(number=4, version=inbox.fingerprint(pr_open, True), op="close")
        with self.assertRaisesRegex(ValueError, "explanation"):
            inbox.preview(self.db, [close])
        tp = inbox.preview(self.db, [dict(close, comment="已在 #3 实现，关闭这个 PR。")])[0]["action"]["token"]
        with patch.object(inbox, "fetch", return_value=iter([make_item(4, state="MERGED", kind="pullRequest")])):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, tp)
    def test_pr_close_reuses_verified_comment(self):
        pr = make_item(7, kind="pullRequest")
        self.seed(pr)
        close = dict(number=7, version=inbox.fingerprint(pr, True), op="close")
        tok = inbox.preview(self.db, [dict(close, comment="已在 #3 实现。")])[0]["action"]["token"]
        comment = dict(url="c7", author={"login":"easydict-bot","__typename":"Bot"}, body=f"{inbox.coord.INTRO}已在 #3 实现。\n\n<!-- maintainer-inbox:{tok} -->")
        posted = dict(pr, comments=[comment])
        with patch.object(inbox, "fetch", side_effect=[iter([pr]), iter([posted])]), patch.object(
                inbox, "api", side_effect=[dict(html_url="c7", user=dict(login="easydict-bot[bot]", type="Bot"), body=comment["body"]), inbox.ApiError("unprocessable", status=422)]) as api:
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, tok)
            self.assertTrue(api.call_args_list[0].args[0].endswith("/issues/7/comments"))
            self.assertTrue(api.call_args_list[1].args[0].endswith("/pulls/7"))
        for key, value in (("url", "other"), ("body", "edited " + comment["body"])):
            edited = dict(pr, comments=[dict(comment, **{key: value})])
            self.seed(edited)
            with self.assertRaisesRegex(ValueError, "explanation"):
                inbox.preview(self.db, [dict(close, version=inbox.fingerprint(edited, True), comment_token=tok)])
        self.seed(posted)
        retry = inbox.preview(self.db, [dict(close, version=inbox.fingerprint(posted, True), comment_token=tok)])
        same = inbox.preview(self.db, [dict(close, version=inbox.fingerprint(posted, True), comment="已在 #3 实现。")])
        self.assertEqual(same, retry)
        with patch.object(inbox, "fetch", return_value=iter([posted])), patch.object(inbox, "api") as api:
            inbox.apply_one(self.db, retry[0]["action"]["token"])
            api.assert_called_once_with("repos/tisfeng/Easydict/pulls/7", {"state":"closed"}, "PATCH")

    def test_new_activity_releases_only_unsent_close(self):
        pr = make_item(8, kind="pullRequest")
        self.seed(pr)
        close = dict(number=8, version=inbox.fingerprint(pr, True), op="close", comment="已有实现。")
        tok = inbox.preview(self.db, [close])[0]["action"]["token"]
        body = f"{inbox.coord.INTRO}已有实现。\n\n<!-- maintainer-inbox:{tok} -->"
        posted = dict(pr, headRefOid="changed", comments=[dict(url="c8", body=body,
                      author={"login": "easydict-bot", "__typename": "Bot"})])
        receipt = dict(html_url="c8", user=dict(login="easydict-bot[bot]", type="Bot"), body=body)
        with patch.object(inbox, "fetch", side_effect=[iter([pr]), iter([posted])]), \
                patch.object(inbox, "api", return_value=receipt) as api:
            with self.assertRaisesRegex(ValueError, "New activity"):
                inbox.apply_one(self.db, tok)
            api.assert_called_once()
        self.assertIsNone(inbox.summary(self.db, 8)["inflight"])
        row = self.db.execute("SELECT record_json FROM actions WHERE token=?", (tok,)).fetchone()
        self.assertEqual(inbox.json.loads(row[0])["resolution"], "comment_only")

    def test_reconcile_after_pr_close_timeout(self):
        pr = make_item(8, kind="pullRequest")
        self.seed(pr)
        close = dict(number=8, version=inbox.fingerprint(pr, True), op="close", comment="已有实现。")
        tok = inbox.preview(self.db, [close])[0]["action"]["token"]
        posted = dict(pr, comments=[dict(url="c8", author={"login":"easydict-bot","__typename":"Bot"},
                                         body=f"{inbox.coord.INTRO}已有实现。\n\n<!-- maintainer-inbox:{tok} -->")])
        with patch.object(inbox, "fetch", side_effect=[iter([pr]), iter([posted]), iter([posted])]), patch.object(
                inbox, "api", side_effect=[dict(html_url="c8", user=dict(login="easydict-bot[bot]", type="Bot"), body=posted["comments"][0]["body"]), inbox.ApiError("timeout", status=502)]):
            with self.assertRaises(inbox.ApiError):
                inbox.apply_one(self.db, tok)
            result = inbox.run(self.db, inbox.argparse.Namespace(command="reconcile", confirmed_unsent=tok))
            self.assertEqual(result["resolution"], "comment_only")
        self.seed(posted)
        retry = inbox.preview(self.db, [dict(close, version=inbox.fingerprint(posted, True))])
        self.assertEqual(retry[0]["action"]["comment_token"], tok)
        with patch.object(inbox, "fetch", return_value=iter([posted])), patch.object(inbox, "api") as api:
            inbox.apply_one(self.db, retry[0]["action"]["token"])
            api.assert_called_once_with("repos/tisfeng/Easydict/pulls/8", {"state":"closed"}, "PATCH")

    def test_local_connect_proxy(self):
        self.assertEqual(inbox._local_proxy("http://127.0.0.1:6152"), ("127.0.0.1", 6152))
        for url in ("", "http://external.test:80", "http://127.0.0.1:99999",
                    "http://user@localhost:8080", "https://localhost:443"):
            self.assertIsNone(inbox._local_proxy(url))

    def test_retry_boundary_for_graphql_and_rest(self):
        self.assertTrue(inbox._read_only("GET", "/repos/example", None))
        self.assertTrue(inbox._read_only("POST", "/graphql", {"query": " query { viewer { login } }"}))
        for method in ("POST", "PATCH", "DELETE"):
            self.assertFalse(inbox._read_only(method, "/repos/example", {}))
        for document in ("mutation { closeIssue }", "query A { viewer { login } } mutation B { closeIssue }", None):
            self.assertFalse(inbox._read_only("POST", "/graphql", {"query": document}))
        for status in (502, 503, 504, 200):
            self.assertTrue(inbox._retry_response(status, None))
        for status in (301, 401, 403, 404, 422, 429):
            self.assertFalse(inbox._retry_response(status, None))
        self.assertFalse(inbox._retry_response(200, {"errors": [{"type": "NOT_FOUND"}]}))

    def test_only_reads_retry_transport_failures(self):
        def response(status, data):
            return Mock(status=status, headers={}, read=Mock(return_value=data))

        replies = iter([TimeoutError(), TimeoutError(), response(200, b'{"ok":true}'),
                        response(301, b'{"message":"Moved"}'), response(403, b"\xff"),
                        response(502, b"Bad Gateway"), inbox.http.client.IncompleteRead(b"partial"),
                        response(200, b'{"data":{}}')])
        connection = Mock(getresponse=Mock(side_effect=replies))
        with patch.object(inbox, "_github_token", return_value="tok"), \
             patch.object(inbox, "_github_connection", return_value=connection), \
             patch.object(inbox, "_HTTP_CONN", None):
            with self.assertRaises(inbox.ApiError):
                inbox.api("repos/tisfeng/Easydict/issues/1/comments", {"body": "x"})
            self.assertEqual(connection.request.call_count, 1)
            self.assertIsNone(inbox._HTTP_CONN)
            self.assertEqual(inbox.api("repos/tisfeng/Easydict/issues/1"), {"ok": True})
            with self.assertRaises(inbox.ApiError) as redirect:
                inbox.api("repos/tisfeng/Easydict/issues/1")
            self.assertEqual(redirect.exception.status, 301)
            with self.assertRaises(inbox.ApiError) as rejected:
                inbox.api("graphql", {"query": "mutation { closeIssue }"})
            self.assertEqual(rejected.exception.status, 403)
            self.assertEqual(inbox.graphql("query { viewer { login } }"), {"data": {}})

    def test_failed_close_reuses_comment_and_unsent_action_can_retry(self):
        i5 = make_item(5)
        self.seed(i5)
        t5 = inbox.preview(self.db, [{"number": 5, "version": inbox.fingerprint(i5, True), "op": "close", "state_reason": "completed", "comment": "Fixed in 2.28.0", "release": "2.28.0"}])[0]["action"]["token"]
        i5_with_c = make_item(5, comments=[{"author": {"login":"easydict-bot","__typename":"Bot"}, "body": f"{inbox.coord.INTRO}Fixed in 2.28.0\n\n<!-- maintainer-inbox:{t5} -->", "url": "c5"}])
        with patch.object(inbox, "fetch", side_effect=[iter([i5]), iter([i5_with_c])]), patch.object(inbox, "api", side_effect=[dict(html_url="c5", user=dict(login="easydict-bot[bot]", type="Bot"), body=i5_with_c["comments"][0]["body"]), inbox.ApiError("unprocessable", status=422)]):
            with self.assertRaises(ValueError):
                inbox.apply_one(self.db, t5)
        self.seed(i5_with_c)
        t5b = inbox.preview(self.db, [{"number": 5, "version": inbox.fingerprint(i5_with_c, True), "op": "close", "state_reason": "completed", "comment_token": t5}])[0]["action"]["token"]
        with patch.object(inbox, "fetch", return_value=iter([i5_with_c])), patch.object(inbox, "api", return_value={"state": "closed"}):
            self.assertEqual(inbox.apply_one(self.db, t5b)["status"], "done")
        i6 = make_item(6)
        self.seed(i6)
        t6 = inbox.preview(self.db, [{"number": 6, "version": inbox.fingerprint(i6, True), "op": "comment", "purpose": "answer", "value": "hi"}])[0]["action"]["token"]
        self.db.execute("UPDATE items SET inflight_token=? WHERE number=6", (t6,))
        with patch.object(inbox, "fetch", return_value=iter([i6])):
            rec = inbox.run(self.db, inbox.argparse.Namespace(command="reconcile", confirmed_unsent=t6))
        self.assertEqual(rec["status"], "pending")

    def test_persisted_hold_survives_new_participant_comment(self):
        item = make_item(77)
        item["author"]["__typename"] = "User"
        self.seed(item)
        inbox.kv_put(self.db, "direction:77", dict(action="human-hold", snapshot=inbox.digest(inbox.human_inputs(self.db, item))))
        self.assertEqual(inbox.pause_reason(self.db, item), "human-hold")
        item["comments"].append(dict(author={"login": "bob", "__typename": "User"}, url="c1", body="me too", updatedAt="2026-12-05T00:00:00Z"))
        self.seed(item)
        # Advisory attention flips to human-review, but persisted human-hold remains active.
        self.assertEqual(inbox.attention(self.db, item), "human-review")
        self.assertEqual(inbox.pause_reason(self.db, item), "human-hold")

    def test_review_label_echo_matches_discussion_version_preview_round_trip(self):
        pr = make_item(78, kind="pullRequest")
        self.seed(pr)
        inbox.kv_put(self.db, "codex:78", dict(head=pr["headRefOid"], deadline=int(inbox.time.time()) + 1200))
        with patch.object(inbox.coord, "label_due", return_value=0), \
             patch.object(inbox, "_resolve_label_name", return_value=inbox.coord.LABEL):
            rec, = inbox.preview(self.db, [dict(number=78, version=inbox.discussion_version(pr), op="label", value=inbox.coord.LABEL)])
        now_stamp = inbox.now_iso()
        inbox._save_action(self.db, dict(rec, status="done", resolution="executed", verifiedAt=now_stamp))
        self.db.execute("UPDATE items SET wake=0 WHERE number=78")
        labeled = dict(pr, labels=[dict(name=inbox.coord.LABEL)], updatedAt=now_stamp)
        inbox._upsert_item(self.db, labeled, fetched=True)
        self.assertEqual(self.db.execute("SELECT wake FROM items WHERE number=78").fetchone()[0], 0)

if __name__ == "__main__":
    unittest.main()
