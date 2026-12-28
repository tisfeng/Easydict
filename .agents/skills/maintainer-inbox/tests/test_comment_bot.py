from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import comment_bot
import inbox


class BotIdentityTests(unittest.TestCase):
    def test_scoped_token(self):
        installation = dict(id=123, app_id=42, app_slug="easydict-bot", account=dict(login="tisfeng"))
        api = Mock(side_effect=[installation, dict(token="short", permissions=dict(issues="write"))])
        with patch.object(comment_bot, "_jwt", return_value=(42, "jwt")):
            self.assertEqual(comment_bot.installation_token(api, None, "issue"), "short")
            api.assert_called_with("app/installations/123/access_tokens",
                                   {"repositories": ["Easydict"], "permissions": {"issues": "write"}}, bearer="jwt")
            wrong = Mock(return_value=dict(installation, app_slug="another-bot"))
            with self.assertRaises(ValueError):
                comment_bot.installation_token(wrong, None, "issue")
            wrong.assert_called_once_with("repos/tisfeng/Easydict/installation", bearer="jwt")

    def test_pr_requests_only_pull_requests_and_rejects_issue_token(self):
        installation = dict(id=123, app_id=42, app_slug="easydict-bot", account=dict(login="tisfeng"))
        with patch.object(comment_bot, "_jwt", return_value=(42, "jwt")):
            api = Mock(side_effect=[installation, dict(token="pr", permissions=dict(pull_requests="write"))])
            self.assertEqual(comment_bot.installation_token(api, None, "pullRequest"), "pr")
            api.assert_called_with("app/installations/123/access_tokens",
                                   {"repositories": ["Easydict"], "permissions": {"pull_requests": "write"}}, bearer="jwt")
            api.side_effect = [installation, dict(token="issue", permissions=dict(issues="write"))]
            with self.assertRaises(ValueError):
                comment_bot.installation_token(api, None, "pullRequest")

    def test_resolution_requires_both_write_grants_for_easydict_only(self):
        installation = dict(id=123, app_id=42, app_slug="easydict-bot", account=dict(login="tisfeng"))
        grants = dict(pull_requests="write", contents="write")
        with patch.object(comment_bot, "_jwt", return_value=(42, "jwt")):
            for missing in grants:
                partial = dict(grants, **{missing: "read"})
                api = Mock(side_effect=[installation, dict(token="partial", permissions=partial)])
                with self.assertRaises(ValueError):
                    comment_bot.resolution_token(api, None)
                api.assert_called_with("app/installations/123/access_tokens",
                                       {"repositories": ["Easydict"], "permissions": grants}, bearer="jwt")

    def test_missing_key_never_posts(self):
        api = Mock()
        with tempfile.TemporaryDirectory() as directory, self.assertRaises(ValueError):
            comment_bot.installation_token(api, Path(directory), "issue")
        with self.assertRaises(ValueError):
            comment_bot.post(api, "issues/1", "text", "")
        api.assert_not_called()

    def test_receipt_requires_original_sender_and_body(self):
        action = dict(op="comment", token="tok", value="hello")
        comment = dict(url="url", body="hello\n\n<!-- maintainer-inbox:tok -->", author=dict(login="tisfeng"))
        item = dict(comments=[comment])
        self.assertTrue(inbox.observed(item, action)["matched"])
        action["sender"] = "easydict-bot"
        self.assertFalse(inbox.observed(item, action)["matched"])
        comment["author"] = {"login": "easydict-bot", "__typename": "User"}
        self.assertFalse(inbox.observed(item, action)["matched"])
        comment["author"]["__typename"] = "Bot"
        self.assertTrue(inbox.observed(item, action)["matched"])
        inbox.require_explanation(item, "url")
        comment["body"] = "edited " + comment["body"]
        self.assertFalse(inbox.observed(item, action)["matched"])

    def test_wrong_rest_sender_stops_close(self):
        api = Mock(return_value=dict(user=dict(login="tisfeng", type="User"), body="hi", html_url="url"))
        with self.assertRaises(ValueError):
            comment_bot.post(api, "issues/1", "hi", "short")
        api.assert_called_once_with("issues/1/comments", {"body": "hi"}, bearer="short")
