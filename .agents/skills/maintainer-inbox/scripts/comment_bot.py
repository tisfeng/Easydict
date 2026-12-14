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
    permission = COMMENT_PERMISSIONS[kind]
    app_id, jwt = _jwt(directory)
    installation = api("repos/tisfeng/Easydict/installation", bearer=jwt)
    if (installation["app_id"] != app_id or installation["app_slug"] != SLUG
            or installation["account"]["login"] != "tisfeng" or installation.get("suspended_at")):
        raise ValueError("Unexpected or suspended Easydict GitHub App installation")
    result = api(f"app/installations/{int(installation['id'])}/access_tokens",
                 {"repositories": ["Easydict"], "permissions": {permission: "write"}}, bearer=jwt)
    if not result.get("token") or result["permissions"].get(permission) != "write":
        raise ValueError(f"Missing Easydict {permission} write credential")
    return result["token"]


def post(api, path, body, token):
    if not token:
        raise ValueError("Missing Easydict bot token")
    result = api(path + "/comments", {"body": body}, bearer=token)
    if (result["user"]["login"] != SLUG + "[bot]" or result["user"]["type"] != "Bot"
            or result["body"].strip() != body.strip()):
        raise ValueError("Unverified bot comment. Reconcile before retrying.")
    return result["html_url"]
