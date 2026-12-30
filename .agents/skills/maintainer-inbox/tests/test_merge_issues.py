"""Use a real Git graph and a local inbox. No GitHub writes."""
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from contextlib import chdir
from unittest.mock import patch

from test_inbox import inbox, make_item
import merge_issues as guard
import workflow


class MergeChecks(unittest.TestCase):
    def test_merge_reply_mentions_match_verified_contributions_once(self):
        root = "https://github.com/tisfeng/Easydict"
        author = dict(login="carol", __typename="User")
        snapshot = dict(number=1, merged="a" * 40, issues={f"{root}/issues/{n}": "OPEN" for n in (2, 3)},
                        credits=[dict(source=3, login="alice"), dict(source=1, login="bob")],
                        creditReceipt=dict(verified={"alice": 1, "bob": 2}))
        body = (f"[PR #1]({root}/pull/1) 已合并，下版发布。感谢大家！"
                f"[共同作者]({root}/commit/{snapshot['merged']})")
        replies = {"2": f"[PR #1]({root}/pull/1) 已合并，下版发布。",
                   "1": f"已合并，感谢 @carol 和[共同作者]({root}/commit/{snapshot['merged']}) @bob",
                   "3": body + " @alice"}
        self.assertEqual(set(guard.reply_plan(snapshot, author, replies)), {"1", "2", "3"})
        with self.assertRaisesRegex(ValueError, "Include the PR"):
            guard.reply_plan(snapshot, author, {"3": body + " @alice"})
        for wrong in (" @alice2", " @alice @bob", " <!-- @alice -->", " `@alice`"):
            with self.assertRaises(ValueError):
                guard.reply_plan(snapshot, author, {**replies, "3": body + wrong})
        with self.assertRaises(ValueError):
            guard.reply_plan(snapshot, author, {**replies, "3": replies["3"].replace("a" * 40, "b" * 40)})
        snapshot["replyPlan"] = guard.reply_plan(snapshot, author, replies)
        note = dict(author=dict(login="tisfeng"), body=replies["2"], url="posted")
        with patch.object(inbox, "fetch", return_value=iter([make_item(2, comments=[note])])):
            with self.assertRaisesRegex(ValueError, "Preserve the published"):
                guard.reply_plan(snapshot, author, {"1": replies["1"], "3": replies["3"]})

    def test_historical_issue_already_thanked_author(self):
        body = "[PR #1](https://github.com/tisfeng/Easydict/pull/1) 合并完成，感谢大家和 @alice，下版发布。"
        snapshot = dict(number=1, issues={"https://github.com/tisfeng/Easydict/issues/2": "OPEN"},
                        credits=[], replyPlan={"2": inbox.digest(body)}, replyReceipts={"2": "posted"})
        author = dict(login="alice", __typename="User")
        guard.reply_plan(snapshot, author, {"1": "已合并到 dev", "2": body})
        with self.assertRaisesRegex(ValueError, "mentions"):
            guard.reply_plan(snapshot, author, {"1": "已合并，感谢 @alice", "2": body})

    def test_pr_only_requires_exact_unpublished_merge_result(self):
        snapshot = dict(number=1, issues={"https://github.com/tisfeng/Easydict/issues/2": "OPEN"},
                        replyPlan={"1": "pr", "2": "progress"})
        with self.assertRaisesRegex(ValueError, "Preview all"):
            guard.verify_replies(snapshot, [])
        with self.assertRaisesRegex(ValueError, "Preview all"):
            guard.verify_replies(snapshot, [2], partial={"2": "progress"})

        item = make_item(1, kind="pullRequest", state="MERGED")
        item["mergeCommit"] = {"oid": "a" * 40}
        inbox._upsert_item(self.db, item)
        body = "已合并，感谢 @alice，下一版发布。"
        action = dict(number=1, op="comment", purpose="result", value=body,
                      version=inbox.discussion_version(item))
        snapshot = dict(number=1, merged="a" * 40, issues={}, credits=[])
        with self.assertRaisesRegex(ValueError, "Preview all"):
            guard.verify_replies(snapshot, [])
        snapshot["replyPlan"] = guard.reply_plan(snapshot, dict(login="alice", __typename="User"), {"1": body})
        inbox.kv_put(self.db, "mergeIssues:1", snapshot)
        self.assertTrue(inbox.preview(self.db, [action]))
        for change in (dict(value=body + "改"), dict(purpose="notice")):
            with self.assertRaises(ValueError):
                inbox.preview(self.db, [{**action, **change}])
        item["mergeCommit"]["oid"] = "b" * 40
        with self.assertRaisesRegex(ValueError, "exact merged"):
            inbox.guard(self.db, item, action)
        item["mergeCommit"]["oid"] = snapshot["merged"]
        item["comments"].append(dict(author=dict(login="tisfeng"), body=body, url="posted"))
        with self.assertRaisesRegex(ValueError, "Reuse"):
            inbox.guard(self.db, item, action)

    def setUp(self):
        self.db = sqlite3.connect(":memory:")
        inbox.init_db(self.db)
        self.addCleanup(self.db.close)

    def test_closing_keywords_and_neutral_links(self):
        for keyword in ("close", "closes", "closed", "fix", "fixes", "fixed", "resolve", "resolves", "resolved"):
            for target in ("#12", "tisfeng/Easydict#12", "elsewhere/repo#4",
                           "https://github.com/tisfeng/Easydict/issues/12"):
                with self.subTest(keyword=keyword, target=target), self.assertRaisesRegex(ValueError, "pr_body line 2"):
                    guard.inspect({"pr_body": f"Context\n{keyword.upper()}: {target}"})
        self.assertEqual(guard.inspect({"pr_body": "Refs #1, [#2](https://github.com/tisfeng/Easydict/issues/2)",
                                        "commit": "fix(mdict): fix parsing\n\nRelated other/repo#9"}), {1, 2})

    def test_markdown_examples_masked_only_for_closed_pr_body_blocks(self):
        self.assertEqual(guard.inspect({"pr_body": "Fixes `parse()` #12 and ``Fixes #13 `example` ``"}), {12})
        body = "Example: `Fixes #99`\n> Closes #98\n~~~\nFixes #97\n~~~\n<!-- Closes #96 -->\n<details>Fixes #95</details>\nRefs #12"
        self.assertEqual(guard.inspect({"pr_body": body}), {12})
        # Commit messages, candidate messages, and unclosed blocks in pr_body are NOT masked
        for sources in (
            {"commit": body},
            {"candidate": body},
            {"pr_body": body + "\nFixes #8"},
            {"pr_body": "unmatched `Fixes #9"},
            {"pr_body": "<!-- unclosed comment\nFixes #90"},
            {"pr_body": "<details>unclosed details\nFixes #91"},
            {"pr_body": "```\nunclosed fence\nFixes #92"},
        ):
            with self.assertRaisesRegex(ValueError, "Automatic issue closure"):
                guard.inspect(sources)

    def test_credit_checks_follow_the_actual_candidate_and_remote_identity(self):
        author = "Alice <123+alice@users.noreply.github.com>"
        message = "Pin languages\n\nCo-authored-by: " + author
        source = make_item(2)
        source["author"]["__typename"] = "User"
        inbox._upsert_item(self.db, source)
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), patch.object(guard, "ROOT", Path(tmp)):
            def commit(*parents, text="No credits"):
                return guard.git("-c", "user.name=Test", "-c", "user.email=test@example.org",
                                 "commit-tree", tree, *(arg for p in parents for arg in ("-p", p)), "-m", text).strip()

            guard.git("init", "-q")
            tree = guard.git("write-tree").strip()
            base = commit()
            head = commit(base)
            merged = commit(base, head, text=message)
            pr = dict(state="OPEN", baseRefName="dev", baseRefOid=base, headRefOid=head, title="Pin", body="",
                      commits=dict(totalCount=1), closingIssuesReferences=dict(totalCount=0))
            request = dict(op="merge-before", number=1, base=base, head=head, local=head,
                           members={"2": inbox.fingerprint(source, True)},
                           credits=[dict(source=2, contribution=source["url"], reason="Pin languages", author=author)])
            with patch.object(guard, "current", return_value=(pr, base)), \
                 patch.object(inbox, "fetch_many", return_value=({2: source}, [])), \
                 patch.object(inbox, "api", return_value=dict(type="User", id=123, login="alice")):
                with self.assertRaisesRegex(ValueError, "contributor trailer"), self.db:
                    workflow.run(self.db, request)
                with self.assertRaisesRegex(ValueError, "previously reviewed"):
                    workflow.run(self.db, dict(request, local=commit(base, head), credits=[]))
                with self.assertRaisesRegex(ValueError, "Manual confirmation"):
                    workflow.run(self.db, dict(request, credits=[], withdrawals={"123": ""}))
                withdrawal = dict(request, credits=[], withdrawals={"123": "Alice declined credit"})
                with patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="webhook"):
                    with self.assertRaisesRegex(ValueError, "Manual confirmation"):
                        workflow.run(self.db, withdrawal)
                workflow.run(self.db, dict(request, method="squash", local=None, message=message))
                for local in (head, commit(base, head)):
                    with self.assertRaisesRegex(ValueError, "contributor trailer"):
                        workflow.run(self.db, dict(request, local=local))
                snapshot = workflow.run(self.db, dict(request, local=merged))
                self.assertEqual(snapshot["refspec"], merged + ":refs/heads/dev")
            pr.update(state="MERGED", mergeCommit=dict(oid=merged))
            remote = dict(oid=merged, message=message, authors=dict(nodes=[{}]))
            with patch.object(guard, "current", return_value=(pr, merged)), \
                 patch.object(inbox, "query", return_value={"object": remote}):
                with self.assertRaisesRegex(ValueError, "did not confirm"):
                    guard.after(self.db, 1)
                self.assertEqual(workflow.audit(self.db)["pendingMergeChecks"], [1])
                remote["authors"]["nodes"].append(dict(user=dict(login="alice", databaseId=123)))
                self.assertEqual(guard.after(self.db, 1)["creditReceipt"]["verified"], {"alice": 123})
            pr.update(state="OPEN", mergeCommit=None)
            with patch.object(guard, "current", return_value=(pr, base)), \
                 patch.dict("os.environ", EASYDICT_MAINTENANCE_TRIGGER="manual"):
                with self.assertRaisesRegex(ValueError, "withdrawn contributor trailer"), self.db:
                    workflow.run(self.db, dict(withdrawal, members={}, local=merged))
                with self.assertRaisesRegex(ValueError, "withdrawn contributor trailer"):
                    workflow.run(self.db, dict(request, local=merged, credits=[], members={}))
                workflow.run(self.db, dict(request, credits=[], members={}))

    def test_history_and_recovery(self):
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), patch.object(guard, "ROOT", Path(tmp)):
            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", tmp, "-c", "user.name=Test", "-c", "user.email=test@example.org",
                     "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args], text=True).strip()

            git("init", "-q", "-b", "dev")
            git("commit", "-qm", "unrelated old fix #99", "--allow-empty")
            base = git("rev-parse", "HEAD")
            git("switch", "-qc", "topic")
            git("commit", "-qm", "styles\n\nCloses #1424", "--allow-empty")
            bad = git("rev-parse", "HEAD")
            git("commit", "-qm", "cleanup", "--allow-empty")
            with self.assertRaisesRegex(ValueError, bad + " line 3"):
                guard.inspect(guard.messages(base, git("rev-parse", "HEAD")))

            git("switch", "-qc", "safe", base)
            git("commit", "-qm", "Refs #1424", "--allow-empty")
            head = git("rev-parse", "HEAD")
            git("switch", "-q", "dev")
            git("merge", "--no-ff", "-qm", "merge", head)
            merged = git("rev-parse", "HEAD")
            pr = dict(state="OPEN", baseRefName="dev", baseRefOid=base, headRefOid=head, title="styles", body="Related #1423",
                      commits=dict(totalCount=1), closingIssuesReferences=dict(totalCount=0))
            request = dict(op="merge-before", number=1, base=base, head=head, local=merged, credits=[])
            url = f"https://github.com/{inbox.REPO}/issues/1424"
            issues = {"i1424": dict(__typename="Issue", url=url, state="OPEN"),
                      "i1423": dict(__typename="Issue", url=url[:-1]+"3", state="CLOSED")}
            with patch.object(guard, "current", return_value=(pr, base)), patch.object(inbox, "query", return_value=issues):
                with self.assertRaisesRegex(ValueError, "contribution sources"):
                    workflow.run(self.db, dict(request, credits=None))
                with self.assertRaisesRegex(ValueError, "method=squash"):
                    workflow.run(self.db, dict(request, local=None, message="styles"))
                self.assertEqual(workflow.run(self.db, dict(request, local=head))["local"], head)
                with self.assertRaisesRegex(ValueError, "actual commit"):
                    workflow.run(self.db, dict(request, message="Resolves #1423"))
                pr["closingIssuesReferences"] = dict(totalCount=1, nodes=[{"url": url}])
                with self.assertRaisesRegex(ValueError, "closing links"):
                    workflow.run(self.db, request)
                pr["closingIssuesReferences"] = dict(totalCount=0)
                with self.assertRaisesRegex(ValueError, "changed"):
                    workflow.run(self.db, dict(request, head=bad))
                pr["commits"]["totalCount"] = 2
                with self.assertRaisesRegex(ValueError, "Incomplete PR history"):
                    workflow.run(self.db, request)
                pr["commits"]["totalCount"] = 1
                # Shallow clone is rejected
                with patch.object(guard, "git", return_value="true\n"):
                    with self.assertRaisesRegex(ValueError, "Full git history required"):
                        guard.messages(base, head)
                # A GitHub squash may have a different message from the approved one.
                workflow.run(self.db, dict(request, method="squash", local=None, message="styles"))
            squash = git("commit-tree", "HEAD^{tree}", "-p", base, "-m", "Fixes #1424")
            changed = dict(pr, state="MERGED", mergeCommit=dict(oid=squash))
            late = git("commit-tree", "HEAD^{tree}", "-p", squash, "-m", "late")
            with patch.object(guard, "current", return_value=(dict(changed, mergeCommit=dict(oid=late)), late)):
                with self.assertRaisesRegex(ValueError, "Squash parent"):
                    guard.after(self.db, 1)
            with patch.object(guard, "current", return_value=(changed, squash)), patch.object(inbox, "query", return_value=issues):
                with self.assertRaisesRegex(ValueError, squash):
                    guard.after(self.db, 1, [])
            with patch.object(guard, "current", return_value=(pr, base)), patch.object(inbox, "query", return_value=issues):
                self.assertEqual(workflow.run(self.db, request)["count"], 2)

            pr.update(state="MERGED", mergeCommit=dict(oid=merged))
            post = dict(op="merge-after", number=1)
            inbox._upsert_item(self.db, make_item(1, kind="pullRequest", state="MERGED"))
            inbox._upsert_item(self.db, make_item(1424))
            with patch.object(guard, "current", return_value=(pr, merged)), patch.object(inbox, "query", return_value=issues):
                issues["i1424"]["state"] = "CLOSED"
                with self.assertRaisesRegex(ValueError, "Unexpected closure.*1424"):
                    workflow.run(self.db, post)
                self.assertEqual(workflow.audit(self.db)["pendingMergeChecks"], [1])
                issues["i1424"]["state"] = "OPEN"
                pr["body"] = "Closes #9"
                with self.assertRaisesRegex(ValueError, "pr_body"):
                    workflow.run(self.db, dict(post, fixed=[]))
                # Post-merge extra newly introduced ref that is CLOSED is caught
                pr["body"] = "Related #1423, Refs #1425"
                extra_issues = dict(issues, i1425=dict(__typename="Issue", url=url[:-1] + "5", state="CLOSED"))
                with patch.object(inbox, "query", return_value=extra_issues):
                    with self.assertRaisesRegex(ValueError, "Merge references changed"):
                        workflow.run(self.db, post)
                pr["body"] = "Related #1423 (typo corrected)"
                checked = workflow.run(self.db, post)
                self.assertNotEqual(checked["description"], checked["finalDescription"])
                self.assertNotIn("verifiedAt", checked)
                self.assertEqual(inbox.kv_get(self.db, "mailReview:1")["event"], "merged")
                issue = dict(html_url=url, state="open", labels=[dict(name="in progress")])
                with patch.object(inbox, "api", return_value=issue):
                    with self.assertRaisesRegex(ValueError, "awaiting release"):
                        workflow.run(self.db, dict(post, fixed=[1424]))
                    issue["labels"] = [dict(name="fixed in next release"), dict(name="P2")]
                    with self.assertRaisesRegex(ValueError, "Preview all"):
                        workflow.run(self.db, dict(post, fixed=[1424]))
                    body = "感谢大家！[PR #1](https://github.com/tisfeng/Easydict/pull/1) 已合并，下版发布。"
                    pr_body = "已合并到 dev。"
                    workflow.run(self.db, dict(post, replies={"1424": body, "1": pr_body}))
                    with self.assertRaisesRegex(ValueError, "Preview all"):
                        workflow.run(self.db, dict(post, fixed=[]))
                    note = dict(author=dict(login="easydict-bot", __typename="Bot"), body=body, url=url + "#issuecomment-5")
                    target = make_item(1424, comments=[note])
                    thread = make_item(1, kind="pullRequest", state="MERGED")
                    with patch.object(inbox, "fetch", side_effect=lambda kind, n: iter([thread if kind == "pullRequest" else target])):
                        with self.assertRaisesRegex(ValueError, "Preview the exact"):
                            inbox.guard(self.db, target, dict(op="comment", purpose="result", value=body + "改"))
                        with self.assertRaisesRegex(ValueError, "Reuse"):
                            inbox.guard(self.db, target, dict(op="comment", purpose="result", value=body))
                        note["body"] = "edited"
                        with self.assertRaisesRegex(ValueError, "Missing verified"):
                            workflow.run(self.db, dict(post, fixed=[1424]))
                        note["body"] = inbox.coord.INTRO + body + "\n\n<!-- maintainer-inbox:abc -->"
                        with self.assertRaisesRegex(ValueError, "Missing verified.*thread 1$"):
                            workflow.run(self.db, dict(post, fixed=[1424]))
                        thread["comments"].append(dict(note, body=pr_body, url="pr-receipt"))
                        result = workflow.run(self.db, dict(post, fixed=[1424]))
                        self.assertEqual(result["replyReceipts"]["1"], "pr-receipt")
                        self.assertEqual(result["replyReceipts"]["1424"], note["url"])
                    self.assertEqual(inbox.kv_get(self.db, "mailReview:1424")["event"], "fixed")
                self.assertFalse(workflow.audit(self.db)["pendingMergeChecks"])

                # Replaying unchanged references keeps the receipt. A new one needs review.
                self.assertEqual(workflow.run(self.db, post)["fixed"], [1424])
                pr["body"] += ", Refs #1425"
                issues["i1425"] = dict(__typename="Issue", url=url[:-1] + "5", state="OPEN")
                extra_checked = workflow.run(self.db, post)
                self.assertIn(url[:-1] + "5", extra_checked["issues"])
                self.assertNotIn("verifiedAt", extra_checked)
                self.assertNotIn("fixed", extra_checked)
                self.assertEqual(workflow.audit(self.db)["pendingMergeChecks"], [1])

    def test_abandoned_merge_is_retired_only_after_confirmed_closure(self):
        inbox.kv_put(self.db, "mergeIssues:1", {"number": 1})
        pr = dict(state="OPEN", mergeCommit=None)
        with patch.object(guard, "current", return_value=(pr, "dev")):
            with self.assertRaisesRegex(ValueError, "not confirmed"):
                guard.after(self.db, 1)
            pr["state"] = "CLOSED"
            self.assertEqual(guard.after(self.db, 1)["status"], "closed-without-merge")
            self.assertFalse(workflow.audit(self.db)["pendingMergeChecks"])

    def test_release_pending_cannot_be_closed_by_ordinary_actions(self):
        item = dict(make_item(5), labels=[dict(name="fixed in next release")])
        inbox._upsert_item(self.db, item)
        with self.assertRaisesRegex(ValueError, "Awaiting release"):
            inbox.preview(self.db, [dict(op="close", number=5, version=inbox.fingerprint(item, True),
                                         state_reason="completed", comment="Fixed")])
        inbox.guard(self.db, item, {}, operation="close")  # Verified release executor.
