#!/usr/bin/env python3
"""Check internal links, anchors, and referenced local assets in the built site."""

from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urljoin, urlsplit

ROOT = Path(__file__).resolve().parent.parent / "dist"
SITE = "https://easydict.app"
MEDIA_ATTRIBUTES = {"img": ("src",), "video": ("src", "poster"), "source": ("src",)}


class Page(HTMLParser):
    def __init__(self, text):
        super().__init__(convert_charrefs=True)
        self.ids = set()
        self.links = []
        self.feed(text)

    def handle_starttag(self, tag, attrs):
        data = dict(attrs)
        if identifier := data.get("id"):
            self.ids.add(identifier)
        attributes = ("href",) if tag in ("a", "link") else MEDIA_ATTRIBUTES.get(tag, ())
        self.links.extend(data[name] for name in attributes if data.get(name))


def main():
    pages = {}
    for file in ROOT.rglob("*.html"):
        path = "/" + file.relative_to(ROOT).as_posix()
        if path.endswith("/index.html"):
            path = path.removesuffix("index.html")
        pages[path] = Page(file.read_text(encoding="utf-8"))
    if not pages:
        raise SystemExit("No built pages found. Run npm run build first.")

    errors = []
    for route, page in sorted(pages.items()):
        for href in page.links:
            target = urlsplit(urljoin(SITE + route, href))
            if target.scheme not in ("http", "https") or target.netloc not in ("easydict.app", "dev.easydict.app"):
                continue
            path = unquote(target.path)
            if path.endswith("/index.html"):
                path = path.removesuffix("index.html")
            destination = pages.get(path)
            if destination is None and not (ROOT / path.lstrip("/")).is_file():
                errors.append(f"{route}: missing target {href}")
            elif destination is not None and target.fragment and unquote(target.fragment) not in destination.ids:
                errors.append(f"{route}: missing anchor {href}")
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Verified internal links and assets across {len(pages)} pages.")


if __name__ == "__main__":
    main()
