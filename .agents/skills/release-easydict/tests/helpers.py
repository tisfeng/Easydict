"""Shared fast test fixtures (cached Ed25519 keypair, template Git repos, fake runners)."""

from __future__ import annotations

import atexit
import base64
from functools import lru_cache
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
from typing import Any, Callable
import zipfile


ROOT = Path(__file__).resolve().parents[4]
SCRIPTS = ROOT / ".agents/skills/release-easydict/scripts"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"


def run_cmd(
    command: list[str], *, cwd: Path | None = None, env: dict[str, str] | None = None, check: bool = True
) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(command, cwd=cwd, env=env, check=False, text=True, capture_output=True)
    if check and res.returncode != 0:
        raise AssertionError(
            f"command failed ({res.returncode}): {command}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
        )
    return res


@lru_cache(maxsize=1)
def find_openssl() -> str:
    for candidate in (
        os.environ.get("OPENSSL_BIN", "").strip(),
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/opt/homebrew/bin/openssl",
        shutil.which("openssl") or "",
    ):
        if candidate and Path(candidate).is_file():
            probe = subprocess.run([candidate, "pkeyutl", "-help"], capture_output=True, text=True, check=False)
            if "-rawin" in (probe.stdout + probe.stderr):
                return candidate
    raise RuntimeError("OpenSSL with -rawin support is required for tests")


@lru_cache(maxsize=1)
def cached_ed25519_keypair() -> tuple[Path, str]:
    """Generate one Ed25519 keypair per test process to avoid repeated openssl genpkey spawns."""
    ext = os.environ.get("EASYDICT_TEST_KEYPAIR_DIR", "").strip()
    if ext:
        ep = Path(ext)
        priv, pub_txt = ep / "ed25519-priv.pem", ep / "ed25519-pub.b64"
        if priv.is_file() and pub_txt.is_file():
            return priv, pub_txt.read_text(encoding="ascii").strip()
    tmp = Path(tempfile.mkdtemp(prefix="easydict-test-ed25519-"))
    atexit.register(lambda: shutil.rmtree(tmp, ignore_errors=True))
    priv = tmp / "ed25519-priv.pem"
    pub = tmp / "ed25519-pub.der"
    openssl = find_openssl()
    run_cmd([openssl, "genpkey", "-algorithm", "ED25519", "-out", str(priv)])
    run_cmd([openssl, "pkey", "-in", str(priv), "-pubout", "-outform", "DER", "-out", str(pub)])
    pub_b64 = base64.b64encode(pub.read_bytes()[-32:]).decode("ascii")
    (tmp / "ed25519-pub.b64").write_text(pub_b64, encoding="ascii")
    return priv, pub_b64


def build_signed_zip(
    archive_path: Path, version: str = "7.8.9", build: str = "42", min_sys: str = "13.0",
    *, priv_key: Path | None = None, pub_b64: str | None = None,
) -> tuple[str, str]:
    if priv_key is None or pub_b64 is None:
        priv_key, pub_b64 = cached_ed25519_keypair()
    plist_bytes = plistlib.dumps({
        "CFBundleShortVersionString": version,
        "CFBundleVersion": build,
        "LSMinimumSystemVersion": min_sys,
        "SUPublicEDKey": pub_b64,
    })
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("Easydict.app/Contents/Info.plist", plist_bytes)
        zf.writestr("Easydict.app/Contents/MacOS/Easydict", b"binary")
    sig_path = archive_path.with_suffix(".sig")
    run_cmd([find_openssl(), "pkeyutl", "-sign", "-rawin", "-inkey", str(priv_key), "-in", str(archive_path), "-out", str(sig_path)])
    sig_b64 = base64.b64encode(sig_path.read_bytes()).decode("ascii")
    sig_path.unlink(missing_ok=True)
    return sig_b64, pub_b64


def appcast_item_xml(version: str, build: str, channel: str, length: str, signature: str, repo: str = "tisfeng/Easydict") -> str:
    ch = f"<sparkle:channel>{channel}</sparkle:channel>" if channel else ""
    return (
        f"    <item>\n      <title>{version}</title>\n      {ch}\n"
        f"      <pubDate>Mon, 24 Aug 2026 00:00:00 +0800</pubDate>\n"
        f"      <sparkle:version>{build}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>\n"
        f"      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>\n"
        f'      <enclosure url="https://github.com/{repo}/releases/download/{version}/Easydict.zip" '
        f'length="{length}" type="application/octet-stream" sparkle:edSignature="{signature}" />\n'
        f"    </item>"
    )


def appcast_document(*items: str) -> str:
    body = "\n".join(items)
    return (
        f'<?xml version="1.0" encoding="UTF-8"?>\n'
        f'<rss xmlns:sparkle="{SPARKLE_NS}" version="2.0">\n'
        f"  <channel>\n    <title>Easydict</title>\n{body}\n  </channel>\n</rss>\n"
    )


def build_assets_payload(artifact_dir: Path) -> list[dict[str, Any]]:
    types = {
        "Easydict.zip": "application/zip",
        "Easydict.dmg": "application/x-apple-diskimage",
        "SHA256SUMS.txt": "text/plain; charset=utf-8",
    }
    out = []
    for name, ctype in types.items():
        p = artifact_dir / name
        out.append({
            "name": name, "state": "uploaded", "size": p.stat().st_size,
            "contentType": ctype, "digest": f"sha256:{hashlib.sha256(p.read_bytes()).hexdigest()}",
        })
    return out


class FakeRunner:
    """In-process subprocess.run replacement recording calls and dispatching to handlers."""

    def __init__(self, handler: Callable[[list[str]], tuple[int, str, str]]) -> None:
        self.handler = handler
        self.calls: list[list[str]] = []

    def __call__(self, command: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        self.calls.append(list(command))
        rc, out, err = self.handler(command)
        return subprocess.CompletedProcess(command, rc, out, err)


def configure_git_repo(repo: Path) -> None:
    run_cmd(["git", "config", "user.name", "Release Test"], cwd=repo)
    run_cmd(["git", "config", "user.email", "release@example.com"], cwd=repo)
    run_cmd(["git", "config", "commit.gpgsign", "false"], cwd=repo)


_TEMPLATE_CACHE: dict[str, tuple[Path, Path, str]] = {}


def _rewrite_origin_url(repo: Path, remote: Path) -> None:
    cfg_path = repo / ".git/config"
    lines = cfg_path.read_text(encoding="utf-8").splitlines(keepends=True)
    in_origin = False
    out: list[str] = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("["):
            in_origin = stripped == '[remote "origin"]'
        elif in_origin and stripped.startswith("url ="):
            line = f"\turl = {remote}\n"
        out.append(line)
    cfg_path.write_text("".join(out), encoding="utf-8")


def create_template_repo(base_dir: Path, *, repo_slug: str = "tisfeng/Easydict") -> tuple[Path, Path, str]:
    ext = os.environ.get("EASYDICT_TEST_TEMPLATE_DIR", "").strip()
    if ext and repo_slug == "tisfeng/Easydict":
        ep = Path(ext)
        if (ep / "repository/.git/HEAD").is_file() and (ep / "origin.git/HEAD").is_file() and (ep / "pub.b64").is_file():
            repo, remote = clone_template_repo(ep / "repository", ep / "origin.git", base_dir)
            return repo, remote, (ep / "pub.b64").read_text(encoding="ascii").strip()
    cached = _TEMPLATE_CACHE.get(repo_slug)
    if cached is None:
        cache_dir = Path(tempfile.mkdtemp(prefix="easydict-test-tpl-"))
        atexit.register(lambda d=cache_dir: shutil.rmtree(d, ignore_errors=True))
        _, pub_b64 = cached_ed25519_keypair()
        c_remote = cache_dir / "origin.git"
        c_repo = cache_dir / "repository"
        run_cmd(["git", "init", "--bare", str(c_remote)])
        run_cmd(["git", "init", "-b", "dev", str(c_repo)])
        configure_git_repo(c_repo)
        (c_repo / ".gitignore").write_text(".tmp/\n", encoding="utf-8")
        (c_repo / "base.txt").write_text("base\n", encoding="utf-8")
        (c_repo / ".agents/skills/release-easydict/marker.txt").parent.mkdir(parents=True)
        (c_repo / ".agents/skills/release-easydict/marker.txt").write_text("tooling\n", encoding="utf-8")
        info_plist = c_repo / "Easydict/App/Info.plist"
        info_plist.parent.mkdir(parents=True)
        info_plist.write_bytes(plistlib.dumps({
            "CFBundleShortVersionString": "7.8.8",
            "CFBundleVersion": "40",
            "LSMinimumSystemVersion": "13.0",
            "SUPublicEDKey": pub_b64,
        }))
        (c_repo / "appcast.xml").write_text(
            appcast_document(appcast_item_xml("7.8.8", "40", "", "10", "prev", repo=repo_slug)),
            encoding="utf-8",
        )
        run_cmd(["git", "add", "."], cwd=c_repo)
        run_cmd(["git", "commit", "-m", "base"], cwd=c_repo)
        run_cmd(["git", "branch", "main"], cwd=c_repo)
        run_cmd(["git", "remote", "add", "origin", str(c_remote)], cwd=c_repo)
        run_cmd(["git", "push", "origin", "dev", "main"], cwd=c_repo)
        cached = (c_repo, c_remote, pub_b64)
        _TEMPLATE_CACHE[repo_slug] = cached
    c_repo, c_remote, pub_b64 = cached
    repo, remote = clone_template_repo(c_repo, c_remote, base_dir)
    return repo, remote, pub_b64


def clone_template_repo(template_repo: Path, template_remote: Path, target_dir: Path) -> tuple[Path, Path]:
    remote = target_dir / "origin.git"
    repo = target_dir / "repository"
    shutil.copytree(template_remote, remote)
    shutil.copytree(template_repo, repo)
    _rewrite_origin_url(repo, remote)
    return repo, remote


def commit_remote_branch(remote: Path, branch: str, files: dict[str, str], message: str) -> str:
    ref = f"refs/heads/{branch}"
    parent = run_cmd(["git", "--git-dir", str(remote), "rev-parse", ref]).stdout.strip()
    with tempfile.TemporaryDirectory() as td:
        env = {
            **os.environ,
            "GIT_INDEX_FILE": str(Path(td) / "index"),
            "GIT_AUTHOR_NAME": "Release Test",
            "GIT_AUTHOR_EMAIL": "release@example.com",
            "GIT_COMMITTER_NAME": "Release Test",
            "GIT_COMMITTER_EMAIL": "release@example.com",
        }
        run_cmd(["git", "--git-dir", str(remote), "read-tree", parent], env=env)
        lines: list[str] = []
        for rel, content in files.items():
            res = subprocess.run(
                ["git", "--git-dir", str(remote), "hash-object", "-w", "--stdin"],
                input=content, text=True, capture_output=True, check=True, env=env,
            )
            lines.append(f"100644 blob {res.stdout.strip()}\t{rel}\n")
        subprocess.run(
            ["git", "--git-dir", str(remote), "update-index", "--index-info"],
            input="".join(lines), text=True, capture_output=True, check=True, env=env,
        )
        tree = run_cmd(["git", "--git-dir", str(remote), "write-tree"], env=env).stdout.strip()
        commit = run_cmd(["git", "--git-dir", str(remote), "commit-tree", tree, "-p", parent, "-m", message], env=env).stdout.strip()
        run_cmd(["git", "--git-dir", str(remote), "update-ref", ref, commit, parent], env=env)
        return commit
