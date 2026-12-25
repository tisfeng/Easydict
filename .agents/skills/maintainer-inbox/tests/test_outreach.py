import json
import sqlite3
import unittest

from test_inbox import inbox, make_item
import coordination
import outreach
import introductions
import thread_reply


class OutreachTests(unittest.TestCase):
    def test_owner_release_receipt_does_not_hide_followup(self):
        item = make_item(42)
        receipt = "[2.1 正式版](https://github.com/tisfeng/Easydict/releases/tag/2.1)\n" \
                  "<!-- easydict-release-notification:2.1:stable:issue:42 -->"
        note = dict(author={"login": "tisfeng", "__typename": "User"}, body=receipt, url="first")
        item["comments"] = [note, dict(note, body="请继续处理", url="next")]
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        self.assertEqual(len(inbox.human_inputs(db, item)), 2)
        record = dict(action=dict(op="comment", value="已回复"), receipt="first")
        db.execute("INSERT INTO actions VALUES ('token',42,'done',?)", (json.dumps(record),))
        note["body"] = "已回复\n\n<!-- maintainer-inbox:token -->"
        item["comments"][1]["body"] = note["body"]
        self.assertEqual([n["url"] for n in inbox.human_inputs(db, item)], ["next"])
        note["body"] += "\n还有回归"
        self.assertEqual(len(inbox.human_inputs(db, item)), 2)

    def test_uncertain_receipt_requires_real_bot_on_same_thread(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        inbox.init_db(db)
        marker = "<!-- easydict-linked-pr:8:issue:3 -->"
        note = dict(author={"login": "github-actions", "__typename": "Bot"}, body=marker,
                    url="https://github.com/tisfeng/Easydict/issues/3#issuecomment-77")
        item = make_item(3, comments=[note])
        outreach.checkpoint(db, marker, 3, "pending")
        with self.assertRaisesRegex(ValueError, "uncertain"):
            outreach.send(db, item, marker, marker)
        self.assertTrue(inbox.discussion_body(db, item, "notice").startswith(coordination.INTRO))
        note["author"]["login"] = "easydict-bot"
        self.assertEqual(outreach.send(db, item, marker, marker)["id"], 77)
        with self.assertRaisesRegex(ValueError, "first Bot introduction"):
            inbox.discussion_body(db, item, "notice")

    def test_repair_first_bot_comment_preserves_legacy_receipt(self):
        url = "https://github.com/tisfeng/Easydict/pull/3#issuecomment-8"
        body = "原文\n\n<!-- maintainer-inbox:old -->"
        first = dict(author={"login": "easydict-bot", "__typename": "Bot"},
                     body=body, url=url, updatedAt="now")
        translation = dict(first, author={"login": "github-actions", "__typename": "Bot"},
                           body=coordination.INTRO + body)
        second = dict(first, url=url[:-1] + "9", body="后续")
        item = make_item(3, kind="pullRequest", comments=[translation, first, second])
        plan = introductions.target(item)
        self.assertEqual(plan["url"], url)
        self.assertEqual(plan["after"], coordination.INTRO + body)
        remote = dict(id=8, html_url=url, issue_url="https://api.github.com/repos/tisfeng/Easydict/issues/3",
                      user=dict(type="Bot", login="easydict-bot[bot]"), body=body, updated_at="now")
        introductions.verify(remote, plan, "before")
        for change in [dict(body="edited"), dict(updated_at="later"), dict(id=9),
                       dict(user=dict(type="User", login="easydict-bot[bot]"))]:
            with self.assertRaises(ValueError):
                introductions.verify(dict(remote, **change), plan, "before")
        first["body"] = plan["after"]
        self.assertIsNone(introductions.target(item))
        self.assertEqual(inbox.discussion_body(None, item, "新回复"), "新回复")
        action = dict(sender="easydict-bot", value="原文")
        self.assertEqual(inbox._observed_comment(item, "old", action), url)
        for prefix in (coordination.PREVIOUS_INTRO, coordination.LEGACY_INTRO):
            first["body"] = prefix + body
            self.assertIsNone(introductions.target(item))
            self.assertEqual(inbox._observed_comment(item, "old", action), url)
            self.assertEqual(inbox.discussion_body(None, item, "新回复"), "新回复")
        first["body"] += "改动"
        self.assertIsNone(inbox._observed_comment(item, "old", action))
        first["body"], second["body"] = body, plan["after"]
        self.assertIsNone(introductions.target(item))

    def test_bot_review_retry_stops_on_any_new_discussion(self):
        comments = [dict(id="a", body="question", state="SUBMITTED")]
        decision = dict(reply_body="fixed", expected_thread_fp=thread_reply.review.thread_state_fingerprint(comments))
        thread = dict(isResolved=False, viewerCanResolve=False, comments=dict(nodes=comments, totalCount=1))
        self.assertEqual(thread_reply.evaluate(thread, decision), "reply")
        comments.append(dict(id="b", body="fixed", state="SUBMITTED", url="https://github.com/a/b/pull/1#discussion_r42",
                             author={"login": "easydict-bot", "__typename": "Bot"}))
        thread["comments"]["totalCount"] += 1
        self.assertEqual(thread_reply.evaluate(thread, decision), "reuse")
        after_reply = dict(decision, expected_thread_fp=thread_reply.review.thread_state_fingerprint(comments))
        comments.append(dict(id="translation", body="<!-- issues-translate-action:review-comment:42 -->",
                             author={"login": "github-actions", "__typename": "Bot"}, state="SUBMITTED"))
        thread["comments"]["totalCount"] += 1
        self.assertEqual(thread_reply.evaluate(thread, decision), "reuse")
        self.assertEqual(thread_reply.evaluate(thread, after_reply), "reuse")
        comments.append(dict(id="c", body="still broken", state="SUBMITTED"))
        thread["comments"]["totalCount"] += 1
        with self.assertRaisesRegex(ValueError, "changed"):
            thread_reply.evaluate(thread, decision)

    def test_review_resolution_requires_bot_receipt_and_never_falls_back(self):
        thread = dict(isResolved=True, resolvedBy=dict(login="tisfeng"))
        self.assertFalse(thread_reply.resolved_by_bot(thread))
        thread["resolvedBy"] = dict(login="easydict-bot[bot]", __typename="User")
        self.assertTrue(thread_reply.resolved_by_bot(thread))
        with self.assertRaisesRegex(ValueError, "Missing Bot token"):
            thread_reply.bot_graphql(None, "mutation {}")
