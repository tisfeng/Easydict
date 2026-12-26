"""Short-lived, repository-scoped GitHub App credentials for discussion replies."""
import base64
import json
import subprocess
import time

SLUG = "easydict-bot"


def _encode(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=")


def _jwt(directory):
    key = directory / (SLUG + ".pem")
    if key.is_symlink() or not key.is_file() or key.stat().st_mode & 0o077:
        raise ValueError("Missing or insecure easydict-bot.pem (requires mode 600)")
    app_id = int((directory / (SLUG + ".id")).read_text().strip())
    now = int(time.time())
    claims = {"iat": now - 60, "exp": now + 480, "iss": str(app_id)}
    data = _encode(b'{"alg":"RS256","typ":"JWT"}') + b"." + _encode(json.dumps(claims).encode())
    signature = subprocess.run(
        ["/usr/bin/openssl", "dgst", "-sha256", "-sign", str(key)],
        input=data, capture_output=True, check=True, timeout=10,
    ).stdout
    return app_id, (data + b"." + _encode(signature)).decode("ascii")


COMMENT_PERMISSIONS = {"issue": "issues", "pullRequest": "pull_requests"}


def installation_token(api, directory, kind):
    return _token(api, directory, {COMMENT_PERMISSIONS[kind]: "write"})


def resolution_token(api, directory):
    """Only resolving a review thread needs repository contents write access."""
    return _token(api, directory, {"pull_requests": "write", "contents": "write"})


def installation_info(api, directory):
    app_id, jwt = _jwt(directory)
    installation = api("repos/tisfeng/Easydict/installation", bearer=jwt)
    if (installation["app_id"] != app_id or installation["app_slug"] != SLUG
            or installation["account"]["login"] != "tisfeng" or installation.get("suspended_at")):
        raise ValueError("Unexpected or suspended Easydict GitHub App installation")
    return installation, jwt


def _token(api, directory, permissions):
    installation, jwt = installation_info(api, directory)
    result = api(f"app/installations/{int(installation['id'])}/access_tokens",
                 {"repositories": ["Easydict"], "permissions": permissions}, bearer=jwt)
    if not result.get("token") or not permissions.items() <= result["permissions"].items():
        raise ValueError(f"Missing Easydict permissions: {sorted(permissions)}")
    return result["token"]


def post(api, path, body, token):
    if not token:
        raise ValueError("Missing Easydict bot token")
    result = api(path + "/comments", {"body": body}, bearer=token)
    if (result["user"]["login"] != SLUG + "[bot]" or result["user"]["type"] != "Bot"
            or result["body"].strip() != body.strip()):
        raise ValueError("Unverified bot comment. Reconcile before retrying.")
    return result["html_url"]
