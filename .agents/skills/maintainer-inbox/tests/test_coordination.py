import hashlib
import hmac
import json
import os
import sqlite3
import time
import unittest
from unittest.mock import patch

from test_inbox import inbox, make_item
import coordination as coord
import webhook_listener as listener
import webhook_relay as relay
import workflow


class CoordinationTests(unittest.TestCase):
    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)

    def test_owner_event_reaches_front_of_full_relay_page(self):
        with relay.connect(":memory:") as db:
            db.executemany("INSERT INTO queue VALUES (?, 'issues', '[1]', 1, 0)", [(n,) for n in range(100)])
            db.executemany("INSERT INTO timing VALUES (?, 'edited', 0)", [(n,) for n in range(100)])
            data = dict(repository=dict(full_name=inbox.REPO, id=566323731), action="submitted",
                        sender=dict(login="tisfeng"), pull_request=dict(number=2))
            raw = json.dumps(data).encode()
            signature = "sha256=" + hmac.new(b"test", raw, hashlib.sha256).hexdigest()
            relay.deliver(db, "pull_request_review", "00000000-0000-0000-0000-000000000002", raw, signature, b"test")
            self.assertEqual(relay.schedule(db, int(time.time()))["ready"][0]["numbers"], [2])

    def test_relay_independent_deadlines_and_cap(self):
        with relay.connect(":memory:") as db:
            for key, n, stamp, delay in [(1, 2, 0, 180), (2, 1, 0, 180), (3, 2, 160, 120),
                                         (4, 1, 10, 30), (5, 1, 15, 120)]:
                db.execute("INSERT INTO queue VALUES (?, 'issues', ?, ?, 0)", (key, json.dumps([n]), stamp))
                db.execute("INSERT INTO timing VALUES (?, 'edited', ?)", (key, delay))
            result = relay.schedule(db, 50)
            self.assertEqual(result["waiting"], {"2": 280})
            self.assertEqual(len(result["ready"]), 3)
            db.execute("UPDATE timing SET delay=60 WHERE id='4'")
            self.assertEqual(relay.schedule(db, 50)["waiting"]["1"], 70)
            db.execute("UPDATE queue SET created=550 WHERE id='3'")
            self.assertEqual(relay.schedule(db, 599)["waiting"], {"2": 600})
            self.assertEqual(len(relay.schedule(db, 600)["ready"]), 5)

    def test_codex_requires_current_head_and_bot_and_expires(self):
        pr = make_item(2, kind="pullRequest")
        data = dict(code_review=dict(commit_sha="abc123", status="completed", has_unresolved_findings=False))
        note = dict(author={"login":coord.CODEX, "__typename":"User"},
                    body="<!-- codex-review-state:v1 " + json.dumps(data) + " -->")
        pr["comments"].append(note)
        self.assertEqual(coord.codex_summary(pr), "missing")
        note["author"]["__typename"] = "Bot"
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.codex_state(self.db, pr), "clear")
        pr["headRefOid"] = "next"
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.pause_reason(self.db, pr), "await-codex")
        self.assertTrue(listener.due(self.db, time.time() + 1801))
        inbox.kv_put(self.db, "codex:2", dict(head="next", deadline=0, waiting=True))
        self.assertEqual(workflow.patrol(self.db, dict(op="begin", fullAfter=60))["codexDue"], [2])
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(inbox.codex_state(self.db, pr), "timeout")
        self.assertFalse(listener.due(self.db, time.time()))

    def test_short_review_is_private_but_still_blocks_work(self):
        pr = dict(make_item(2, kind="pullRequest"), updatedAt=inbox.now_iso())
        inbox._upsert_item(self.db, pr, True)
        clock = inbox.kv_get(self.db, "codex:2")
        self.assertTrue(listener.due(self.db, time.time() + 601))
        self.assertEqual(inbox.pause_reason(self.db, pr), "await-codex")
        action = dict(op="label", value=coord.LABEL, number=2, version=inbox.fingerprint(pr, True))
        with self.assertRaisesRegex(ValueError, "Codex review state"):
            inbox.guard(self.db, pr, action)
        clock["deadline"] -= 601
        inbox.kv_put(self.db, "codex:2", clock)
        self.assertEqual(workflow.coordination_status(self.db)["codexLabelChanges"][2]["op"], "label")
        inbox.guard(self.db, pr, action)
        inbox._save_action(self.db, dict(status="done", resolution="executed", action=dict(action, token="t")))
        self.db.execute("UPDATE items SET wake=0")
        labeled = dict(pr, labels=[dict(name=coord.LABEL)])
        inbox._upsert_item(self.db, labeled, True)
        self.assertEqual(self.db.execute("SELECT wake FROM items").fetchone()[0], 0)
        inbox._upsert_item(self.db, dict(labeled, headRefOid="new"), True)
        self.assertEqual(self.db.execute("SELECT wake FROM items").fetchone()[0], 1)
        self.assertFalse(workflow.coordination_status(self.db)["codexLabelChanges"])

    def test_inventory_ignores_missing_day_and_unknown_conflicts(self):
        inbox.kv_put(self.db, "inventoryBaseline", dict(at="2026-12-20", total=8, conflicts=["1", "2"]))
        inbox.kv_put(self.db, "lastInventory", dict(at="2026-12-21", total=7, clean=["2"]))
        snapshot = workflow.outcomes(self.db, "2026-12-21")["inventory"]
        self.assertEqual((snapshot["net"], snapshot["clearedConflicts"]), (-1, [2]))
        inbox.kv_put(self.db, "lastInventory", dict(at="2026-12-22", total=6, clean=["1", "2"]))
        self.assertIsNone(workflow.outcomes(self.db, "2026-12-22")["inventory"])

    def test_backlog_rotates_and_respects_holds(self):
        for n in range(1, 9):
            item = dict(make_item(n), labels=[dict(name="needs triage"), dict(name="P1" if n == 8 else "P2")])
            inbox._upsert_item(self.db, item)
        inbox.kv_put(self.db, "manualHold:1", "label")
        self.assertEqual(workflow.audit(self.db)["backlogBatch"], [8, 2, 3, 4, 5])
        inbox.record(self.db, "decide", [dict(number=8, state="test", progress="unchanged", reason="pending test",
                                              triageEvidence="reviewed logs", version=inbox.summary(self.db, 8)["version"])])
        self.assertEqual(workflow.audit(self.db)["backlogBatch"], [2, 3, 4, 5, 6])
        self.assertEqual(workflow.digest(self.db)["outcomes"]["triaged"], [8])

    def test_owner_feedback_precedes_p0_until_acknowledged(self):
        owner = dict(login="tisfeng", __typename="User")
        review = dict(author=owner, url="review", updatedAt="1", body="LGTM",
                      state="APPROVED", commit=dict(oid="abc123"))
        pr = dict(make_item(3, kind="pullRequest"), reviews=[review])
        issue = make_item(2, comments=[dict(author=owner, url="comment", body="check", updatedAt="1")])
        for item in (dict(make_item(1, kind="pullRequest"), labels=[dict(name="P0")]), issue, pr):
            inbox._upsert_item(self.db, item, True)
        actions = {1: dict(action="merge"), 3: dict(action="await-codex")}
        self.assertEqual(workflow.priority(self.db, actions), [3, 1])
        self.assertEqual(workflow.owner_priority(self.db), [2, 3])
        self.assertEqual(workflow.owner_queue(self.db, [3])["ownerPriority"], [3])
        self.assertEqual(workflow.owner_queue(self.db, [])["ownerPriority"], [])
        workflow.run(self.db, dict(op="direction", action="ack", number=3, version=inbox.discussion_version(pr)))
        self.assertEqual(workflow.priority(self.db, actions), [1, 3])
        pr["reviewThreads"] = [dict(isResolved=False, comments=[dict(author=owner, url="line", updatedAt="2")])]
        inbox._upsert_item(self.db, pr, True)
        inbox.kv_put(self.db, "manualHold:2", "paused")
        self.assertEqual(workflow.owner_priority(self.db), [3])

    def test_new_review_during_patrol_does_not_consume_next_batch(self):
        claimed = "00000000-0000-0000-0000-000000000001"
        new = "00000000-0000-0000-0000-000000000002"
        inbox.kv_put(self.db, "patrol", dict(id="active", deliveries=[claimed], numbers=[1], started=time.time()))
        rows = [dict(id=claimed, event="issues", numbers=[1]), dict(id=new, event="pull_request_review", numbers=[2])]
        listener.note_arrivals(self.db, rows)
        req = dict(op="owner-check", id="active")
        with patch.object(inbox, "sync_numbers", return_value=dict(missingMergeSnapshot=[])) as sync:
            with self.assertRaisesRegex(ValueError, "ownership"):
                workflow.run(self.db, dict(req, id="old"))
            self.assertEqual(workflow.run(self.db, req)["synced"], [2])
            listener.note_arrivals(self.db, rows)
            self.assertEqual(workflow.run(self.db, req)["synced"], [])
            sync.assert_called_once_with(self.db, [2])
        self.assertEqual(inbox.kv_get(self.db, "patrol")["deliveries"], [claimed])

    def test_owner_goal_survives_ack_and_wait_until_manual_removal(self):
        issue = make_item(3, comments=[dict(author={"login": "tisfeng", "__typename": "User"},
                                            url="comment", body="开发 PR", updatedAt="1")])
        issue["labels"] = [{"name": "P2"}, {"name": "in progress"}]
        urgent = dict(make_item(1), labels=[{"name": "P0"}])
        for item in (issue, urgent):
            inbox._upsert_item(self.db, item, True)
            inbox.kv_put(self.db, f"uiPending:{item['number']}", dict(reason="verify"))
        req = dict(op="direction", number=3, version=inbox.discussion_version(issue), action="accepted")
        workflow.run(self.db, req)
        self.assertEqual(workflow.owner_priority(self.db), [])
        with self.assertRaises(ValueError):
            workflow.run(self.db, dict(req, ownerGoal="deliver-pr"))
        workflow.run(self.db, dict(req, source="comment", ownerGoal="deliver-pr"))
        workflow.run(self.db, dict(req, action="ack"))
        change, = workflow.owner_queue(self.db)["ownerLabelChanges"]
        self.assertEqual(change["op"], "label")
        issue["labels"].append({"name": change["value"]})
        inbox._upsert_item(self.db, issue, True)
        with patch.object(workflow, "mode", return_value="quiet"):
            self.assertEqual(workflow.audit(self.db)["verifyFirst"], [])
        with patch.object(workflow, "mode", return_value="normal"):
            self.assertEqual(workflow.audit(self.db)["verifyFirst"], [3, 1])
        issue["labels"].pop()
        inbox._upsert_item(self.db, issue, True)
        self.assertEqual(workflow.owner_queue(self.db)["ownerPriority"], [])
        self.assertEqual(workflow.owner_queue(self.db)["ownerLabelChanges"], [])

    def test_cancellation_is_not_acceptance_and_invalidates_pending_label(self):
        issue = make_item(8, comments=[dict(author={"login": "tisfeng", "__typename": "User"},
                                            url="owner", body="撤销", updatedAt="1")])
        inbox._upsert_item(self.db, issue, True)
        inbox.kv_put(self.db, "ownerGoal:8", dict(goal="deliver-pr"))
        change, = workflow.owner_queue(self.db)["ownerLabelChanges"]
        workflow.run(self.db, dict(op="direction", number=8, version=change["version"], action="accepted",
                                   source="owner", ownerGoal="cancel"))
        self.assertEqual(inbox.attention(self.db, issue), "assessed")
        with self.assertRaisesRegex(ValueError, "Owner priority changed"):
            inbox.guard(self.db, issue, change)

    def test_manual_label_prioritizes_without_granting_merge_or_overriding_hold(self):
        pr = make_item(4, kind="pullRequest")
        pr["labels"] = [{"name": inbox.OWNER_LABEL}]
        inbox._upsert_item(self.db, pr, True)
        self.assertEqual(workflow.owner_priority(self.db), [4])
        self.assertIsNone(inbox.attention(self.db, pr))
        inbox.kv_put(self.db, "manualHold:4", "label")
        self.assertEqual(workflow.owner_priority(self.db), [])

    def test_fix_receipt_cannot_retire_merge_goal_or_stale_head(self):
        pr = make_item(4, kind="pullRequest")
        pr["labels"] = [{"name": inbox.OWNER_LABEL}]
        pr["comments"] = [dict(author={"login": "tisfeng", "__typename": "User"},
                               url="fix", body="先修复", updatedAt="1")]
        inbox._upsert_item(self.db, pr, True)
        req = dict(op="owner-delivered", number=4, version=inbox.discussion_version(pr),
                   head=pr["headRefOid"], evidence="verified")
        inbox.kv_put(self.db, "ownerGoal:4", dict(goal="merge"))
        workflow.run(self.db, dict(op="direction", number=4, version=req["version"], action="accepted",
                                   source="fix", ownerGoal="fix"))
        with self.assertRaises(ValueError):
            workflow.run(self.db, req)
        inbox.kv_put(self.db, "ownerGoal:4", dict(goal="fix"))
        with self.assertRaises(ValueError):
            workflow.run(self.db, dict(req, head="old"))
        result = workflow.run(self.db, req)
        self.assertEqual(result["ownerPriority"], [])
        self.assertEqual(result["ownerLabelChanges"][0]["op"], "unlabel")

    def test_owner_edit_and_removal_require_reassessment(self):
        issue = make_item(3, comments=[dict(author={"login":"tisfeng", "__typename":"User"},
                                            url="comment", updatedAt="1")])
        self.assertEqual(inbox.attention(self.db, issue), "owner-review")
        inbox.kv_put(self.db, "direction:3", dict(snapshot=inbox.digest(coord.signals(issue)), action="accepted"))
        self.assertEqual(inbox.attention(self.db, issue), "accepted")
        issue["comments"][0]["updatedAt"] = "2"
        self.assertEqual(inbox.attention(self.db, issue), "owner-review")
        issue["comments"].clear()
        self.assertEqual(inbox.attention(self.db, issue), "human-review")

    def test_request_in_body_and_hold_block_public_actions(self):
        issue = make_item(9)
        issue["author"]["__typename"] = "User"
        issue["body"] = "请人工介入"
        inbox._upsert_item(self.db, issue, True)
        self.assertEqual(inbox.attention(self.db, issue), "human-review")
        workflow.run(self.db, dict(op="direction", number=9, version=inbox.fingerprint(issue, True),
                                   action="human-hold", intent="请求人工", responsible="maintainer", reason="请求人工", next="等待回应", source=issue["url"]))
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            with self.assertRaisesRegex(ValueError, "Keep hold"):
                workflow.run(self.db, dict(op="direction", number=9, version=inbox.discussion_version(issue),
                                           action="human-hold", decisionOnly=True, source=issue["url"],
                                           reason="still waiting", next="wait", intent="wait", responsible="maintainer"))
            for op in ("comment", "title", "label", "close"):
                with self.assertRaisesRegex(ValueError, "human-hold"):
                    inbox.guard(self.db, issue, dict(op=op, value="investigating"))
        issue["body"] += "，请复核"
        self.assertEqual(inbox.attention(self.db, issue), "human-review")

        inbox._upsert_item(self.db, issue, True)
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            with self.assertRaisesRegex(ValueError, "Keep hold"):
                workflow.run(self.db, dict(op="direction", number=9, version=inbox.discussion_version(issue),
                                           action="assessed", intent="补充", responsible="bot", reason="补充",
                                           next="复核", source=issue["url"]))
        # Manual runs can release holds locally and preserve releaseVersion.
        released = workflow.run(self.db, dict(op="direction", number=9, version=inbox.discussion_version(issue),
                                              action="release", releaseVersion="2.10.0"))
        self.assertEqual(released["action"], "assessed")
        self.assertEqual(released["releaseVersion"], "2.10.0")

    def test_old_owner_comment_cannot_clear_legacy_pause(self):
        item = make_item(8)
        note = dict(author={"__typename": "User", "login": "tisfeng"}, url="c",
                    body="暂缓", updatedAt="2026-12-01T01:00:00Z")
        item["comments"] = [note]
        inbox._upsert_item(self.db, item, True)
        inbox.kv_put(self.db, "direction:8", dict(action="paused", at="2026-12-01T10:00:00+08:00",
                                                 source={"url": "c", "kind": "owner"}))
        req = dict(op="direction", number=8, version=inbox.discussion_version(item), action="accepted",
                   intent="继续", responsible="bot", reason="可做", releaseReason="同意", next="复核", source="c")
        with patch.dict(os.environ, EASYDICT_MAINTENANCE_TRIGGER="webhook"):
            with self.assertRaisesRegex(ValueError, "Keep hold"):
                workflow.run(self.db, req)
        note.update(updatedAt="2026-12-01T03:00:00Z", body="可以继续")
        inbox._upsert_item(self.db, item, True)
        req["version"] = workflow.run(self.db, dict(op="context", number=8))["version"]
        with self.assertRaisesRegex(ValueError, "Keep hold"):
            workflow.run(self.db, req)
        workflow.run(self.db, dict(req, action="release"))
        self.assertEqual(workflow.run(self.db, req)["action"], "accepted")

    @patch.dict(os.environ)
    def test_owner_feedback_cannot_suspend_or_release_automation(self):
        for n, kind in enumerate(("issue", "pullRequest"), 20):
            item = make_item(n, kind=kind)
            item["comments"].append(dict(author=dict(login="tisfeng", __typename="User"),
                                         url="owner", body="确认", updatedAt=inbox.now_iso()))
            inbox._upsert_item(self.db, item, True)
            req = dict(op="direction", number=n, version=inbox.discussion_version(item), source="owner")
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "webhook"
            self.assertEqual(inbox.attention(self.db, item), "owner-review")
            for action in ("hold", "paused", "taken-over", "human-hold", "release"):
                with self.assertRaisesRegex(ValueError, "Manual direction"):
                    workflow.run(self.db, dict(req, action=action))
            with self.assertRaisesRegex(ValueError, "Manual takeover"):
                workflow.run(self.db, dict(req, op="owner-takeover", reason="确认"))
            workflow.run(self.db, dict(req, action="ack"))
            self.assertIsNone(inbox.pause_reason(self.db, item))
            os.environ["EASYDICT_MAINTENANCE_TRIGGER"] = "manual"
            workflow.run(self.db, dict(req, action="taken-over", reason="explicit"))
            self.assertTrue(inbox.pause_reason(self.db, item))
            workflow.run(self.db, dict(req, action="release"))
            self.assertIsNone(inbox.pause_reason(self.db, item))
            self.assertFalse(inbox.protected(self.db, item))

    def test_ordinary_feedback_needs_context_not_escalation(self):
        data = dict(sender={"login": "user"}, comment={"body": "请维护者介入"})
        self.assertEqual(relay.delay("issue_comment", data), 120)
        item = make_item(7)
        item["comments"] = [dict(author={"__typename": "User", "login": "user"}, url="c",
                                 body="请求路径。如果维护者有其他建议", updatedAt="1")]
        inbox._upsert_item(self.db, item, True)
        self.assertEqual(coord.signals(item)[0]["kind"], "participant")
        workflow.run(self.db, dict(op="direction", number=7, version=inbox.discussion_version(item),
                                   action="ack", reason="技术讨论，未请求接管"))
        self.assertIsNone(inbox.pause_reason(self.db, item))
        # New human comment surfaces as advisory attention, not a global freeze.
        item["comments"][0]["body"] = "新版本还是会崩溃"
        self.assertEqual(inbox.attention(self.db, item), "human-review")
        self.assertIsNone(inbox.pause_reason(self.db, item))

    def test_translation_does_not_invalidate_ordinary_reply_or_hide_human_activity(self):
        pr = make_item(7, kind="pullRequest")
        inbox._upsert_item(self.db, pr)
        action = inbox.preview(self.db, [dict(number=7, version=inbox.fingerprint(pr, True), op="comment",
                                               purpose="answer", value="答复")])[0]["action"]
        note = dict(author={"__typename":"Bot", "login":"github-actions"}, body="<!-- issues-translate-action:issue:7 -->")
        live = dict(pr, comments=[note], updatedAt="later")
        self.assertEqual(action["discussionVersion"], inbox.discussion_version(live))
        ci = dict(live, comments=[dict(note, body="CI failed")])
        self.assertEqual(inbox.fingerprint(pr), inbox.fingerprint(live))
        self.assertNotEqual(inbox.fingerprint(pr), inbox.fingerprint(ci))
        self.assertNotEqual(action["discussionVersion"], inbox.discussion_version(ci))
        self.assertNotEqual(action["version"], inbox.fingerprint(live, True))
        for changed in (dict(live, baseRefOid="new"), dict(live, labels=[dict(name="no bot")]),
                        dict(live, comments=[dict(note, author={"__typename":"User","login":"alice"})])):
            self.assertNotEqual(action["discussionVersion"], inbox.discussion_version(changed))

    def test_translation_candidate_excludes_human_quote(self):
        msg = dict(id="1", from_="github-actions[bot] <notifications@github.com>",
                   subject="Re: [tisfeng/Easydict] Title (Issue #4)",
                   snippet="github-actions[bot] left a comment (tisfeng/Easydict#4) Bot automatically translated this content.")
        inbox.mail_events(self.db, [msg, dict(msg, id="2", from_="Alice <notifications@github.com>")])
        self.assertEqual(workflow.coordination_status(self.db)["translationCandidates"], ["1"])
