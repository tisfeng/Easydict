from __future__ import annotations

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


SCRIPT_PATH = Path(__file__).resolve().parents[1] / "scripts" / "pr_review_api.py"
SPEC = importlib.util.spec_from_file_location("pr_review_api", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
api = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = api
SPEC.loader.exec_module(api)


def make_graphql_pr(
    *,
    head: str = "head-1",
    base_oid: str = "base-1",
    threads: list[dict] | None = None,
    has_next_threads: bool = False,
    closing_nodes: list[dict] | None = None,
    body: str = "Fixes #10",
    checks_conclusion: str = "SUCCESS",
) -> dict:
    return {
        "repository": {
            "pullRequest": {
                "id": "PR_1",
                "number": 42,
                "url": "https://github.com/owner/repo/pull/42",
                "title": "fix(core): test snapshot",
                "body": body,
                "state": "OPEN",
                "isDraft": False,
                "mergeable": "MERGEABLE",
                "mergeStateStatus": "CLEAN",
                "updatedAt": "2026-12-07T00:00:00Z",
                "author": {"login": "alice"},
                "baseRefName": "main",
                "baseRefOid": base_oid,
                "headRefName": "fix/test",
                "headRefOid": head,
                "isCrossRepository": False,
                "headRepository": {"name": "repo", "nameWithOwner": "owner/repo"},
                "headRepositoryOwner": {"login": "owner"},
                "files": {"nodes": [{"path": "a.py", "additions": 1, "deletions": 0, "changeType": "MODIFIED"}], "pageInfo": {"hasNextPage": False, "endCursor": None}},
                "commits": {"nodes": [{"commit": {"oid": head, "messageHeadline": "fix: test"}}]},
                "closingIssuesReferences": {"nodes": closing_nodes or [], "pageInfo": {"hasNextPage": False, "endCursor": None}},
                "comments": {"nodes": [], "pageInfo": {"hasNextPage": False, "endCursor": None}},
                "reviews": {"nodes": [], "pageInfo": {"hasNextPage": False, "endCursor": None}},
                "reviewThreads": {
                    "nodes": threads if threads is not None else [],
                    "pageInfo": {"hasNextPage": has_next_threads, "endCursor": "c1" if has_next_threads else None},
                },
                "headRollup": {
                    "nodes": [{
                        "commit": {
                            "oid": head,
                            "statusCheckRollup": {
                                "contexts": {
                                    "nodes": [{
                                        "__typename": "CheckRun",
                                        "name": "ci",
                                        "status": "COMPLETED",
                                        "conclusion": checks_conclusion,
                                        "detailsUrl": "https://github.com/owner/repo/runs/1",
                                        "checkSuite": {"workflowRun": {"workflow": {"name": "CI"}}},
                                    }]
                                }
                            },
                        }
                    }]
                },
            }
        }
    }


def make_thread(tid: str, *, resolved: bool = False, has_next_comments: bool = False) -> dict:
    return {
        "id": tid,
        "isResolved": resolved,
        "isOutdated": False,
        "viewerCanResolve": True,
        "path": "a.py",
        "line": 10,
        "originalLine": 10,
        "comments": {
            "nodes": [{
                "id": f"C_{tid}", "databaseId": 1, "url": "https://github.com/owner/repo/pull/42#discussion_r1",
                "body": "Fix bug", "createdAt": "2026-12-07T00:00:00Z", "updatedAt": "2026-12-07T00:00:00Z",
                "state": "SUBMITTED", "viewerDidAuthor": False, "author": {"login": "bob"}, "commit": {"oid": "head-1"},
            }],
            "pageInfo": {"hasNextPage": has_next_comments, "endCursor": "cc1" if has_next_comments else None},
        },
    }


class PRReviewAPITests(unittest.TestCase):
    def test_collect_reuses_closing_issue_body_and_handles_pagination_and_mentions(self) -> None:
        closing = [{
            "id": "I_10", "number": 10, "url": "https://github.com/owner/repo/issues/10",
            "title": "Bug", "body": "Desc", "state": "OPEN", "updatedAt": "2026-12-07T00:00:00Z",
            "repository": {"nameWithOwner": "owner/repo"}, "comments": {"totalCount": 0},
        }]
        calls: list[dict] = []

        def fake_graphql(query: str, **variables: object) -> dict:
            calls.append(variables)
            if "headRollup" in query:
                return make_graphql_pr(
                    threads=[make_thread("T1", has_next_comments=True)],
                    has_next_threads=True,
                    closing_nodes=closing,
                    body="Fixes #10 and see #11\n```\n#999\n```",
                )
            if "reviewThreads(first:100,after:$cursor)" in query:
                return {"repository": {"pullRequest": {"headRefOid": "head-1", "reviewThreads": {"nodes": [make_thread("T2", resolved=True)], "pageInfo": {"hasNextPage": False, "endCursor": None}}}}}
            if "PullRequestReviewThread" in query:
                return {"node": {"comments": {"nodes": [{"id": "C_T1_2", "databaseId": 2, "url": "u", "body": "reply", "createdAt": "t", "updatedAt": "t", "state": "SUBMITTED", "viewerDidAuthor": True, "author": {"login": "alice"}, "commit": {"oid": "head-1"}}], "pageInfo": {"hasNextPage": False, "endCursor": None}}}}
            if "issueOrPullRequest" in query:
                self.assertEqual(variables["number"], 11)
                return {"repository": {"issueOrPullRequest": None}}
            raise AssertionError(f"unexpected query: {query}")

        with patch.object(api, "graphql", side_effect=fake_graphql):
            snap = api.collect_snapshot("owner/repo", 42, [], [])

        self.assertEqual(snap["summary"]["threads"], {"total": 2, "open": 1, "resolved": 1, "outdated": 0})
        self.assertEqual(snap["summary"]["checks"], {"total": 1, "buckets": {"pass": 1}})
        # #999 inside code fence is ignored; #10 reused closing body; #11 returned unavailable -> partial coverage.
        issues = {i["number"]: i for i in snap["context"]["issues"]}
        self.assertEqual(set(issues), {10, 11})
        self.assertEqual(issues[10]["read_status"], "read")
        self.assertEqual(issues[11]["read_status"], "unavailable")
        self.assertEqual(snap["summary"]["context"]["coverage"], "partial")
        self.assertEqual(len(snap["threads"]["threads"][0]["comments"]), 2)

    def test_refresh_reports_unchanged_then_changed_sections(self) -> None:
        with patch.object(api, "graphql", return_value=make_graphql_pr(threads=[make_thread("T1")])):
            initial = api.collect_snapshot("owner/repo", 42, [], [])

        args = api.argparse.Namespace(
            repo="owner/repo", pr=42, issue=[], issue_comments=[], out=None,
            expected_head="head-1", expected_base_sha="base-1",
            expected_pr_fp=initial["fingerprints"]["pr"],
            expected_context_fp=initial["fingerprints"]["context"],
            expected_threads_fp=initial["fingerprints"]["threads"],
            expected_checks_fp=initial["fingerprints"]["checks"],
        )
        with patch.object(api, "graphql", return_value=make_graphql_pr(threads=[make_thread("T1")])):
            same = api.refresh_snapshot(args)
        self.assertTrue(same["unchanged"])
        self.assertNotIn("pr", same)

        with patch.object(api, "graphql", return_value=make_graphql_pr(head="head-2", threads=[make_thread("T1")])):
            moved = api.refresh_snapshot(args)
        self.assertFalse(moved["unchanged"])
        self.assertIn("head", moved["changed_fields"])
        self.assertIn("pr", moved)
        self.assertIn("threads", moved)

    def test_apply_threads_batches_replies_and_resolves_and_handles_reuse(self) -> None:
        plan = {
            "repo": "owner/repo",
            "number": 42,
            "headRefOid": "head-1",
            "decisions": [
                {"thread_id": "T1", "assessment": "fixed", "evidence_head": "head-1", "evidence": "a.py:10", "permalink": "u1", "reply_body": "Fixed in abc."},
                {"thread_id": "T2", "assessment": "not_applicable", "evidence_head": "head-1", "evidence": "b.py:2", "permalink": "u2", "reply_body": "Already replied."},
                {"thread_id": "T3", "assessment": "fixed", "evidence_head": "head-1", "evidence": "c.py:3", "permalink": "u3", "reply_body": "Done"},
            ],
        }
        queries: list[str] = []

        def fake_graphql(query: str, **variables: object) -> dict:
            queries.append(query)
            if "nodes(ids:" in query:
                return {
                    "repository": {"pullRequest": {"id": "PR_1", "state": "OPEN", "headRefOid": "head-1"}},
                    "nodes": [
                        {"id": "T1", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"nodes": []}},
                        {"id": "T2", "isResolved": False, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"nodes": [{"id": "CR2", "url": "https://u/cr2", "body": "Already replied.", "state": "SUBMITTED", "viewerDidAuthor": True}]}},
                        {"id": "T3", "isResolved": True, "viewerCanResolve": True, "pullRequest": {"id": "PR_1"}, "comments": {"nodes": []}},
                    ],
                }
            if "addPullRequestReviewThreadReply" in query:
                # Only T1 should be replied to (T2 reused, T3 already resolved).
                self.assertEqual(variables, {"t0": "T1", "b0": "Fixed in abc."})
                return {"r0": {"comment": {"id": "CR1", "url": "https://u/cr1", "body": "Fixed in abc.", "state": "SUBMITTED", "viewerDidAuthor": True}}}
            if "resolveReviewThread" in query:
                self.assertEqual(variables, {"s0": "T1", "s1": "T2"})
                return {"s0": {"thread": {"id": "T1", "isResolved": True}}, "s1": {"thread": {"id": "T2", "isResolved": True}}}
            raise AssertionError(f"unexpected query: {query}")

        with patch.object(api, "graphql", side_effect=fake_graphql):
            results = api.apply_threads(plan)

        self.assertEqual(len(queries), 3)
        self.assertEqual([r["status"] for r in results], ["resolved", "resolved", "already_resolved"])
        self.assertEqual([r["reply_status"] for r in results], ["posted", "reused", "not_attempted"])

    def test_apply_threads_stops_on_stale_pr(self) -> None:
        plan = {
            "repo": "owner/repo", "number": 42, "headRefOid": "head-1",
            "decisions": [{"thread_id": "T1", "assessment": "fixed", "evidence_head": "head-1", "evidence": "x", "permalink": "u", "reply_body": "ok"}],
        }
        with patch.object(api, "graphql", return_value={"repository": {"pullRequest": {"id": "PR_1", "state": "OPEN", "headRefOid": "head-2"}}, "nodes": []}):
            results = api.apply_threads(plan)
        self.assertEqual(results[0]["status"], "stale_pr")

    def test_emit_output_writes_out_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "snap.json"
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                api.emit_output({"schema_version": 2, "mode": "collect", "repo": "o/r", "number": 1, "pr": {"big": 1}}, str(out_path))
            self.assertTrue(out_path.is_file())
            compact = json.loads(buf.getvalue())
            self.assertNotIn("pr", compact)
            self.assertEqual(compact["out_file"], str(out_path.resolve()))


if __name__ == "__main__":
    unittest.main()
