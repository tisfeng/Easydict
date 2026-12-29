"""Resolve adopted contributions and verify GitHub's attribution of a pushed commit."""
import re
import subprocess

import inbox as core


def contributor(source, credit):
    # The maintainer decides which suggestions were adopted and checks for opt-outs.
    # Keep accepting existing review and consent evidence from pending operations.
    keys = [key for key in ("contribution", "review", "consent") if credit.get(key)]
    if len(keys) != 1:
        raise ValueError("Expected one adopted contribution URL")
    kind = keys[0]
    url = credit[kind]
    notes = list(source["comments"])
    if kind == "contribution":
        notes.append(source)
    if kind != "consent" and source["kind"] == "pullRequest":
        notes.extend(source["reviews"])
        notes.extend(c for thread in source["reviewThreads"] for c in thread["comments"])
    elif kind == "review":
        raise ValueError("Expected a pull request review")
    for note in notes:
        actor = note.get("author") or {}
        if (note.get("url") == url and actor.get("__typename") == "User"
                and note.get("state") not in ("DISMISSED", "PENDING")
                and (note is source or (note.get("body") or "").strip())
                and not core._is_noise_bot_comment(note)):
            login = actor.get("login")
            if login and (kind != "consent" or login == (source.get("author") or {}).get("login")):
                return login
    raise ValueError("Check contributor identity and contribution URL")


def prepare(db, evidence):
    credits = evidence.get("credits")
    if not isinstance(credits, list):
        raise ValueError("Review contribution sources before merging")
    members = core.evidence_members(evidence)
    result = []
    seen = set()
    for credit in credits:
        n = core._parse_positive_number(credit["source"])
        source = core.get_item(db, n)
        if (not source or not members or not core.version_matches(source, members.get(n))
                or core.restriction(db, source, "credits", check_pause=False) or not credit.get("reason", "").strip()):
            raise ValueError("Missing or stale contribution source")
        login = contributor(source, credit)
        if not re.fullmatch(r"[a-zA-Z0-9-]+", login):
            raise ValueError("Invalid contributor login")
        user = core.api("users/" + login)
        uid = user.get("id")
        if (user.get("type") != "User" or user.get("login") != login
                or type(uid) is not int or uid <= 0 or uid in seen):
            raise ValueError("Invalid or duplicate GitHub contributor")
        seen.add(uid)
        name = " ".join((user.get("name") or "").split()) or login
        if any(c in name for c in "<>\0"):
            name = login
        address = f"{uid}+{login}@users.noreply.github.com"
        author = credit.get("author", f"{name} <{address}>")
        if (credit.get("userId", uid) != uid or credit.get("login", login) != login
                or not re.fullmatch(r"[^<>\r\n\x00]+ <[^<>\s\r\n\x00@]+@[^<>\s\r\n\x00@]+>", author)):
            raise ValueError("Invalid contributor author identity")
        result.append(dict(credit, author=author, userId=uid, login=login))
    return result


def check_trailers(credits, message, *, withdrawn=()):
    if not credits and not withdrawn:
        return
    trailers = subprocess.run(["git", "interpret-trailers", "--parse"], input=message or "",
                              text=True, capture_output=True, check=True, timeout=10).stdout.splitlines()
    authors = [line.partition(":")[2].strip() for line in trailers
               if line.partition(":")[0].casefold() == "co-authored-by"]
    emails = [a.split("<")[-1].rstrip(">").lower() for a in authors]
    if any(c["author"].split("<")[-1].rstrip(">").lower() in emails for c in withdrawn):
        raise ValueError("Remove withdrawn contributor trailer")
    for credit in credits:
        email = credit["author"].split("<")[-1].rstrip(">").lower()
        if credit["author"] not in authors or emails.count(email) != 1:
            raise ValueError("Missing, duplicate or invalid contributor trailer")


def verify(sha, credits):
    """Use the frozen pre-push identities even after the PR snapshot changes."""
    if not re.fullmatch("[0-9a-f]{40}", sha) or not credits:
        raise ValueError("Expected full commit SHA and prepared credits")
    commit = core.query(f'object(oid:"{sha}"){{... on Commit{{oid message authors(first:100){{'
                        'pageInfo{hasNextPage} nodes{email user{login databaseId}}}}}')["object"]
    if not commit or commit["oid"] != sha:
        raise ValueError("Missing commit")
    check_trailers(credits, commit["message"])
    verified = {}
    for credit in credits:
        login, uid = credit["login"], credit["userId"]
        email = credit["author"].split("<")[-1][:-1].lower()
        matches = [a.get("user") or {} for a in commit["authors"]["nodes"][1:]
                   if (a.get("email") or "").lower() == email
                   or (a.get("user") or {}).get("databaseId") == uid]
        if (not login or not uid or uid in verified.values() or not matches
                or not any(m.get("databaseId") == uid and m.get("login") == login for m in matches)):
            raise ValueError(f"GitHub did not confirm co-author {login} on {sha}")
        verified[login] = uid
    return dict(commit=sha, verified=verified)
