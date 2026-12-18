from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("pr_review_api", Path(__file__).resolve().parents[1] / "scripts" / "pr_review_api.py")
assert SPEC and SPEC.loader
api = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = api
SPEC.loader.exec_module(api)

NO_NEXT = {"hasNextPage": False, "endCursor": None}


def make_pr(*, head: str = "head-1", base_oid: str = "base-1", threads: list[dict] | None = None,
            body: str = "plain", check_conclusion: str = "SUCCESS", checks_next: bool = False,
            files_next: bool = False, threads_next: bool = False, closing: list[dict] | None = None) -> dict:
    return {"repository": {"pullRequest": {
        "id": "PR_1", "number": 42, "url": "https://github.com/o/r/pull/42", "title": "fix: test", "body": body,
        "state": "OPEN", "isDraft": False, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "updatedAt": "2026-12-07T00:00:00Z",
        "author": {"login": "alice"}, "baseRefName": "main", "baseRefOid": base_oid, "headRefName": "fix/t", "headRefOid": head,
        "isCrossRepository": False, "headRepository": {"name": "r", "nameWithOwner": "o/r"}, "headRepositoryOwner": {"login": "o"},
        "files": {"nodes": [{"path": "a.py", "additions": 1, "deletions": 0, "changeType": "MODIFIED"}], "pageInfo": {"hasNextPage": files_next, "endCursor": "f1" if files_next else None}},
        "commits": {"nodes": [{"commit": {"oid": head, "messageHeadline": "fix"}}], "pageInfo": NO_NEXT},
        "closingIssuesReferences": {"nodes": closing or [], "pageInfo": NO_NEXT},
        "comments": {"nodes": [], "pageInfo": NO_NEXT},
        "reviews": {"nodes": [], "pageInfo": NO_NEXT},
        "reviewThreads": {"nodes": threads or [], "pageInfo": {"hasNextPage": threads_next, "endCursor": "t1" if threads_next else None}},
        "headRollup": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {"contexts": {
            "nodes": [{"__typename": "CheckRun", "name": "ci", "status": "COMPLETED", "conclusion": check_conclusion, "detailsUrl": "https://u/1", "checkSuite": None}],
            "pageInfo": {"hasNextPage": checks_next, "endCursor": "c1" if checks_next else None},
        }}}}]},
    }}}


def make_thread(tid: str, *, resolved: bool = False, next_comments: bool = False) -> dict:
    return {
        "id": tid, "isResolved": resolved, "isOutdated": False, "viewerCanResolve": True, "path": "a.py", "line": 10, "originalLine": 10,
        "comments": {
            "nodes": [{"id": f"C_{tid}", "databaseId": 1, "url": "https://u/c1", "body": "Fix bug", "createdAt": "t", "updatedAt": "t", "state": "SUBMITTED", "viewerDidAuthor": False, "author": {"login": "bob"}, "commit": {"oid": "head-1"}}],
            "pageInfo": {"hasNextPage": next_comments, "endCursor": "cc1" if next_comments else None},
        },
    }


class PRReviewAPITests(unittest.TestCase):
    def test_mentions_adjacent_to_chinese_and_numeric_colours(self) -> None:
        text = "解决#123问题，颜色 #123456，color: #333; a/color#123; see https://github.com/x/y/issues/42/ and #654321"
        self.assertEqual(api.find_mentioned_issues(text, "o/r"), [("a/color", 123), ("o/r", 123), ("o/r", 654321), ("x/y", 42)])

    def test_collect_pagination_truncation_and_null_continuation(self) -> None:
        closing = [{"id": "I10", "number": 10, "url": "https://github.com/o/r/issues/10", "title": "Bug", "body": "D", "state": "OPEN", "updatedAt": "t", "repository": {"nameWithOwner": "o/r"}, "comments": {"totalCount": 0}}]

        def fake_gql(q: str, **v: object) -> dict:
            if "closingIssuesReferences" in q:
                return make_pr(threads=[make_thread("T1", next_comments=True)], threads_next=True, checks_next=True, files_next=True, closing=closing, body="Fixes #10, #11\n```\n#99\n```")
            if "reviewThreads(first:100,after:$cursor)" in q:
                return {"repository": {"pullRequest": {"headRefOid": "head-1", "reviewThreads": {"nodes": [make_thread("T2", resolved=True)], "pageInfo": NO_NEXT}}}}
            if "PullRequestReviewThread" in q:
                return {"node": {"comments": {"nodes": [{"id": "C2", "databaseId": 2, "url": "u", "body": "r", "createdAt": "t", "updatedAt": "t", "state": "SUBMITTED", "viewerDidAuthor": True, "author": {"login": "a"}, "commit": {"oid": "head-1"}}], "pageInfo": NO_NEXT}}}
            if "contexts(first:100,after:$cursor)" in q:
                return {"repository": {"pullRequest": {"headRefOid": "head-1", "headRollup": {"nodes": [{"commit": {"oid": "head-1", "statusCheckRollup": {"contexts": {"nodes": [{"__typename": "CheckRun", "name": "ci-2", "status": "COMPLETED", "conclusion": "FAILURE", "detailsUrl": "https://u/2", "checkSuite": None}], "pageInfo": NO_NEXT}}}}]}}}}
            if "issueOrPullRequest" in q:
                return {"repository": {"issueOrPullRequest": None}}
            raise AssertionError(q)

        with patch.object(api, "graphql", side_effect=fake_gql):
            snap = api.collect_snapshot("o/r", 42, [], [])
        self.assertEqual(snap["summary"]["threads"], {"total": 2, "open": 1, "resolved": 1, "outdated": 0})
        self.assertEqual(snap["summary"]["checks"], {"total": 2, "buckets": {"fail": 1, "pass": 1}})
        self.assertEqual(snap["summary"]["truncated"], {"files": True, "commits": False})
        self.assertEqual({i["number"] for i in snap["context"]["issues"]}, {10, 11})
        self.assertEqual(len(snap["threads"]["threads"][0]["comments"]), 2)

        # Null continuation page must fail rather than silently truncate.
        def null_page(q: str, **v: object) -> dict:
            return make_pr(checks_next=True) if "closingIssuesReferences" in q else {"repository": {"pullRequest": {"headRefOid": "head-1", "headRollup": {"nodes": [{"commit": {"oid": "head-1", "statusCheckRollup": None}}]}}}}
        with patch.object(api, "graphql", side_effect=null_page), self.assertRaisesRegex(api.ReviewAPIError, "Incomplete statusCheckRollup"):
            api.collect_snapshot("o/r", 42, [], [])

    def test_refresh_snapshot_drift_and_partial_args_guard(self) -> None:
        with patch.object(api, "graphql", return_value=make_pr(threads=[make_thread("T1")])):
            initial = api.collect_snapshot("o/r", 42, [], [])
        with tempfile.TemporaryDirectory() as tmp:
            sp = Path(tmp) / "snap.json"
            sp.write_text(json.dumps(initial), encoding="utf-8")
            with patch.object(api, "graphql", return_value=make_pr(threads=[make_thread("T1")])):
                same = api.refresh_snapshot(api.argparse.Namespace(snapshot=str(sp), issue=[], issue_comments=[]))
            self.assertTrue(same["unchanged"] and same["full_check"])
            with patch.object(api, "graphql", return_value=make_pr(head="head-2", threads=[make_thread("T1")])):
                moved = api.refresh_snapshot(api.argparse.Namespace(snapshot=str(sp), issue=[], issue_comments=[]))
            self.assertFalse(moved["unchanged"])
            self.assertIn("head", moved["changed_fields"])

        partial_args = api.argparse.Namespace(repo="o/r", pr=42, expected_head="head-1", snapshot=None, issue=[], issue_comments=[])
        with patch.object(api, "graphql", return_value=make_pr(base_oid="base-2", check_conclusion="FAILURE")):
            partial = api.refresh_snapshot(partial_args)
        self.assertFalse(partial["unchanged"] or partial["full_check"])
        self.assertEqual(partial["unchecked_fields"], ["base", "pr", "context", "threads", "checks"])

    def test_apply_threads_guards_and_partial_resolve_receipts(self) -> None:
        # Missing/empty expected_thread_fp is rejected before any GraphQL call.
        bad = {"repo": "o/r", "number": 42, "headRefOid": "head-1", "decisions": [{"thread_id": "T1", "assessment": "fixed", "evidence_head": "head-1", "evidence": "x", "permalink": "u", "reply_body": "ok"}]}
        with self.assertRaisesRegex(api.ReviewAPIError, "expected_thread_fp"):
            api.validate_plan(bad)

        c1 = {"id": "C1", "url": "https://u/c1", "body": "Fix", "state": "SUBMITTED", "updatedAt": "t1", "viewerDidAuthor": False}
        fp1 = api.thread_state_fingerprint([c1], total_count=1)
        dec = lambda tid, reply: {"thread_id": tid, "assessment": "fixed", "evidence_head": "head-1", "expected_thread_fp": fp1, "evidence": "a:1", "permalink": "u", "reply_body": reply}

        # Stale PR blocks all mutations.
        with patch.object(api, "graphql", return_value={"repository": {"pullRequest": {"id": "PR_1", "state": "OPEN", "headRefOid": "head-2"}}, "nodes": []}):
            self.assertEqual(api.apply_threads({"repo": "o/r", "number": 42, "headRefOid": "head-1", "decisions": [dec("T1", "ok")]})[0]["status"], "stale_pr")

        # Mixed batch: wrong_pr, cannot_resolve, already_resolved, stale follow-up, safe retry, fresh post + partial resolve error.
        plan = {"repo": "o/r", "number": 42, "headRefOid": "head-1", "decisions": [
            dec("T_WRONG", "r"), dec("T_PERM", "r"), dec("T_DONE", "r"), dec("T_FOLLOW", "Fixed."), dec("T_RETRY", "Retried."), dec("T_POST", "Posted."),
        ]}

        def fake_gql(q: str, *, allow_partial: bool = False, **v: object) -> dict:
            if "nodes(ids:" in q:
                return {"repository": {"pullRequest": {"id": "PR_1", "state": "OPEN", "headRefOid": "head-1"}}, "nodes": [
                    {"id": "T_WRONG", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_OTHER"}, "comments": {"totalCount": 1, "nodes": [c1]}},
                    {"id": "T_PERM", "isResolved": False, "viewerCanResolve": False, "pullRequest": {"id": "PR_1"}, "comments": {"totalCount": 1, "nodes": [c1]}},
                    {"id": "T_DONE", "isResolved": True, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"totalCount": 1, "nodes": [c1]}},
                    {"id": "T_FOLLOW", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"totalCount": 3, "nodes": [
                        c1, {"id": "C2", "url": "https://u/c2", "body": "Fixed.", "state": "SUBMITTED", "updatedAt": "t2", "viewerDidAuthor": True},
                        {"id": "C3", "url": "https://u/c3", "body": "Other path?", "state": "SUBMITTED", "updatedAt": "t3", "viewerDidAuthor": False},
                    ]}},
                    {"id": "T_RETRY", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"totalCount": 2, "nodes": [
                        c1, {"id": "CR_R", "url": "https://u/retry", "body": "Retried.", "state": "SUBMITTED", "updatedAt": "t2", "viewerDidAuthor": True},
                    ]}},
                    {"id": "T_POST", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"totalCount": 1, "nodes": [c1]}},
                ]}
            if "addPullRequestReviewThreadReply" in q:
                self.assertEqual(v, {"t0": "T_POST", "b0": "Posted."})
                return {"r0": {"comment": {"id": "CR_P", "url": "https://u/post", "body": "Posted.", "state": "SUBMITTED", "viewerDidAuthor": True}}}
            if "resolveReviewThread" in q:
                self.assertTrue(allow_partial)
                return {"_partial_errors": [{"message": "denied"}], "s0": {"thread": {"id": "T_RETRY", "isResolved": True}}, "s1": None}
            raise AssertionError(q)

        with patch.object(api, "graphql", side_effect=fake_gql):
            res = api.apply_threads(plan)
        self.assertEqual([r["status"] for r in res], ["wrong_pr", "cannot_resolve", "already_resolved", "stale_thread", "resolved", "resolve_failed"])
        self.assertEqual((res[4]["reply_status"], res[4]["isResolved"]), ("reused", True))
        self.assertEqual((res[5]["reply_status"], res[5]["reply_url"], res[5]["isResolved"]), ("posted", "https://u/post", None))


if __name__ == "__main__":
    unittest.main()
