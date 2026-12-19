import sqlite3
import unittest

from test_inbox import inbox, make_item
import coordination
import outreach
import thread_reply


class OutreachTests(unittest.TestCase):
    def test_owner_release_receipt_does_not_hide_followup(self):
        item = make_item(42)
        receipt = "[2.1 正式版](https://github.com/tisfeng/Easydict/releases/tag/2.1)\n" \
                  "<!-- easydict-release-notification:2.1:stable:issue:42 -->"
        note = dict(author={"login": "tisfeng", "__typename": "User"}, body=receipt, url="first")
        item["comments"] = [note, dict(note, body="请继续处理", url="next")]
        self.assertEqual([n["url"] for n in coordination.signals(item)], ["next"])
        note["body"] += "\n还有回归"
        self.assertEqual(len(coordination.signals(item)), 2)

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
        self.assertEqual(inbox.discussion_body(db, item, "notice"), "notice")

    def test_bot_review_retry_stops_on_any_new_discussion(self):
        comments = [dict(id="a", body="question", state="SUBMITTED")]
        decision = dict(reply_body="fixed", expected_thread_fp=thread_reply.review.thread_state_fingerprint(comments))
        thread = dict(isResolved=False, viewerCanResolve=True, comments=dict(nodes=comments, totalCount=1))
        self.assertEqual(thread_reply.evaluate(thread, decision), "reply")
        comments.append(dict(id="b", body="fixed", state="SUBMITTED",
                             author={"login": "easydict-bot", "__typename": "Bot"}))
        thread["comments"]["totalCount"] += 1
        self.assertEqual(thread_reply.evaluate(thread, decision), "reuse")
        comments.append(dict(id="c", body="still broken", state="SUBMITTED"))
        thread["comments"]["totalCount"] += 1
        with self.assertRaisesRegex(ValueError, "changed"):
            thread_reply.evaluate(thread, decision)
