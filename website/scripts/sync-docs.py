#!/usr/bin/env python3
"""Import public Easydict docs from a committed revision into Astro."""

import argparse
import json
from pathlib import Path
import posixpath
import re
import subprocess

ROOT = Path(__file__).resolve().parent.parent
DEST = ROOT / "src" / "docs-content"
MAP_FILE = ROOT / "docs-map.json"
APP_REPOSITORY = "https://github.com/tisfeng/Easydict"
LOCALES = ("en", "zh")


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], encoding="utf-8")


def source_path(locale, filename):
    if filename == "CONTRIBUTING.md":
        return filename
    return f"docs/user-docs/{locale}/{filename}"


def public_routes(documents, locale):
    prefix = "/zh" if locale == "zh" else ""
    return {
        source_path(locale, item["file"]): f"{prefix}/docs/{item['slug'] + '/' if item['slug'] else ''}"
        for item in documents
    }


def rewrite_links(content, routes, source, files, revision):
    def replace(match):
        target, fragment = match.group(1), match.group(2) or ""
        if target.startswith(("https://", "http://")):
            return match.group(0)
        path = posixpath.normpath(posixpath.join(posixpath.dirname(source), target))
        if path == "CONTRIBUTING.md" and source.startswith("docs/user-docs/en/") and fragment == "#开始开发":
            fragment = "#build-the-app"
        if path in routes:
            return f"]({routes[path]}{fragment})"
        if path in files:
            return f"]({APP_REPOSITORY}/blob/{revision}/{path}{fragment})"
        raise ValueError(f"Unmapped link: {source}: {target}{fragment}")

    return re.sub(r"\]\(([^()\s#]+\.md)(#[^()\s]+)?\)", replace, content)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path, help="Path to the Easydict app checkout")
    parser.add_argument("revision", help="Commit, tag, or branch to import")
    args = parser.parse_args()

    revision = git(args.repo, "rev-parse", "--verify", f"{args.revision}^{{commit}}").strip()
    files = set(git(args.repo, "ls-tree", "-r", "--name-only", revision).splitlines())
    documents = json.loads(MAP_FILE.read_text(encoding="utf-8"))
    route_maps = {locale: public_routes(documents, locale) for locale in LOCALES}
    generated = {}
    for locale in LOCALES:
        expected = {item["file"] for item in documents} - {"CONTRIBUTING.md"}
        base = f"docs/user-docs/{locale}/"
        actual = {name.removeprefix(base) for name in files
                  if name.startswith(base) and name.endswith(".md")}
        if actual != expected:
            raise ValueError(f"Update docs-map.json for {locale}: missing {expected - actual}, new {actual - expected}")
        routes = route_maps["en"] | route_maps["zh"] | route_maps[locale]
        for item in documents:
            file = item["file"]
            source = source_path(locale, file)
            if file == "CONTRIBUTING.md":
                original = (ROOT / "scripts" / "contributing.en.md").read_text(encoding="utf-8") \
                    if locale == "en" else git(args.repo, "show", f"{revision}:{file}")
            else:
                original = git(args.repo, "show", f"{revision}:{source}")
            first, _, body = original.lstrip("\ufeff").partition("\n")
            if not first.startswith("# "):
                raise ValueError(f"Expected an H1 in {locale}/{file}")
            title = json.dumps(first[2:].strip(), ensure_ascii=False)
            clean_body = re.sub(r"(?m)(?<![ \t])[ \t]$", "", body.lstrip("\n"))
            # Astro renders GitHub alert markers literally. Keep the blockquote.
            clean_body = clean_body.replace("> [!NOTE]\n> ", "> ")
            rendered = rewrite_links(clean_body, routes, source, files, revision)
            slug = item["slug"] or "index"
            generated[DEST / locale / f"{slug}.md"] = f"---\ntitle: {title}\n---\n\n{rendered}"
    for path, text in generated.items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
    (DEST / "source.json").write_text(
        json.dumps({"repository": APP_REPOSITORY, "revision": revision}, indent=2) + "\n",
        encoding="utf-8",
    )
    print(f"Imported {len(generated)} documents from {revision}")


if __name__ == "__main__":
    main()
