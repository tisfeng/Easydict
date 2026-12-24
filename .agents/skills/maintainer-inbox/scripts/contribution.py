"""Resolve adopted contributions and verify GitHub's attribution of a pushed commit."""
import re
import subprocess

import inbox as core


def contributor(source, credit):
    # The maintainer decides which suggestions were adopted and checks for opt-outs.
    review = credit.get("review")
    if review and source["kind"] == "pullRequest" and not credit.get("consent"):
        notes = source["reviews"] + source["comments"] + [
            c for thread in source["reviewThreads"] for c in thread["comments"]]
        url = review
    elif not review and credit.get("consent"):
        notes = source["comments"]
        url = credit["consent"]
    else:
        raise ValueError("Expected an adopted review or source author consent")
    for note in notes:
        actor = note.get("author") or {}
        if (note.get("url") == url and actor.get("__typename") == "User"
                and note.get("state") not in ("DISMISSED", "PENDING")
                and (note.get("body") or "").strip() and not core._is_noise_bot_comment(note)):
            login = actor.get("login")
            if login and (review or login == (source.get("author") or {}).get("login")):
                return login
    raise ValueError("Check contributor identity and review or consent")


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
        if (not source or not members or members.get(n) != core.fingerprint(source, True)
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
        prefix = rf"(?:{uid}\+)?" if credit.get("consent") else rf"{uid}\+"
        pattern = rf"[^<>\r\n\x00]+ <{prefix}{re.escape(login)}@users\.noreply\.github\.com>"
        if (credit.get("userId", uid) != uid or credit.get("login", login) != login
                or not re.fullmatch(pattern, author, re.I)):
            raise ValueError("Invalid contributor noreply identity")
        result.append(dict(credit, author=author, userId=uid, login=login))
    return result


def check_trailers(credits, message):
    if not credits:
        return
    trailers = subprocess.run(["git", "interpret-trailers", "--parse"], input=message or "",
                              text=True, capture_output=True, check=True, timeout=10).stdout.splitlines()
    authors = [line.partition(":")[2].strip() for line in trailers
               if line.partition(":")[0].casefold() == "co-authored-by"]
    for credit in credits:
        login = re.escape(credit["login"])
        pattern = rf"<(?:[0-9]+\+)?{login}@users\.noreply\.github\.com>$"
        if credit["author"] not in authors or sum(bool(re.search(pattern, a, re.I)) for a in authors) != 1:
            raise ValueError("Missing, duplicate or invalid contributor trailer")


def verify(sha, credits):
    """Use the frozen pre-push identities even after the PR snapshot changes."""
    if not re.fullmatch("[0-9a-f]{40}", sha) or not credits:
        raise ValueError("Expected full commit SHA and prepared credits")
    commit = core.query(f'object(oid:"{sha}"){{... on Commit{{oid message authors(first:100){{'
                        'pageInfo{hasNextPage} nodes{email user{login databaseId}}}}}')["object"]
    if not commit or commit["oid"] != sha or commit["authors"]["pageInfo"]["hasNextPage"]:
        raise ValueError("Missing commit or incomplete GitHub authors")
    check_trailers(credits, commit["message"])
    verified = {}
    for credit in credits:
        login, uid = credit["login"], credit["userId"]
        email = credit["author"].split("<")[-1][:-1].lower()
        matches = [a.get("user") or {} for a in commit["authors"]["nodes"][1:]
                   if (a.get("email") or "").lower() == email]
        if (not login or not uid or uid in verified.values() or len(matches) != 1
                or matches[0].get("databaseId") != uid or matches[0].get("login") != login):
            raise ValueError(f"GitHub did not confirm co-author {login} on {sha}")
        verified[login] = uid
    return dict(commit=sha, verified=verified)
