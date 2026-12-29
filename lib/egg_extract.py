#!/usr/bin/env python3
"""Extract Pterodactyl egg JSON or download links from an HTML download page.

Usage:
    egg_extract.py <page.html> <final_page_url> <out.json>

Output JSON:
    {
      "embedded": [ <egg objects found inside the HTML> ],
      "links": [ "<absolute candidate URLs, best first>" ]
    }
"""
import html as htmlmod
import json
import re
import sys
from urllib.parse import urljoin, urlparse, urlunparse


def looks_like_egg(obj):
    if isinstance(obj, dict):
        meta = obj.get("meta")
        version = meta.get("version") if isinstance(meta, dict) else None
        nm = obj.get("name")
        return isinstance(version, str) and version.startswith("PTDL") and isinstance(nm, str) and nm.strip() != ""
    return False


def find_eggs(data):
    """Return list of egg objects from a decoded JSON value."""
    if looks_like_egg(data):
        return [data]
    if isinstance(data, list) and data and all(isinstance(x, dict) for x in data):
        eggs = [x for x in data if looks_like_egg(x)]
        if len(eggs) == len(data):
            return eggs
    return []


def try_json(text):
    text = text.strip()
    if not text or text[0] not in "{[":
        return None
    try:
        return json.loads(text)
    except Exception:
        return None


def main(argv):
    if len(argv) != 4:
        print("usage: egg_extract.py <page.html> <final_url> <out.json>", file=sys.stderr)
        return 2
    page_path, base_url, out_path = argv[1], argv[2], argv[3]
    try:
        with open(page_path, "r", encoding="utf-8", errors="replace") as fh:
            page = fh.read()
    except OSError as exc:
        print(f"cannot read {page_path}: {exc}", file=sys.stderr)
        return 1

    embedded = []

    # 1) JSON script blocks and <pre> blocks
    for pattern in (
        r"<script[^>]*type=[\"']application/(?:ld\+)?json[\"'][^>]*>(.*?)</script>",
        r"<pre[^>]*>(.*?)</pre>",
        r"<code[^>]*>(.*?)</code>",
    ):
        for match in re.finditer(pattern, page, flags=re.S | re.I):
            raw = htmlmod.unescape(match.group(1))
            data = try_json(raw)
            if data is not None:
                eggs = find_eggs(data)
                for egg in eggs:
                    if egg not in embedded:
                        embedded.append(egg)
                if eggs:
                    continue

    # 2) Whole page as JSON (e.g. API-like HTML response)
    whole = try_json(page)
    if whole is not None:
        for egg in find_eggs(whole):
            if egg not in embedded:
                embedded.append(egg)

    # 3) Candidate download links
    links = []
    seen = set()

    def add(raw):
        if not raw:
            return
        raw = htmlmod.unescape(raw).strip()
        if not raw or raw.startswith(("#", "javascript:", "mailto:", "tel:", "data:")):
            return
        absolute = urljoin(base_url, raw)
        parsed = urlparse(absolute)
        if parsed.scheme not in ("http", "https"):
            return
        # normalise fragment off
        absolute = urlunparse((parsed.scheme, parsed.netloc, parsed.path, parsed.params, parsed.query, ""))
        if absolute not in seen:
            seen.add(absolute)
            links.append(absolute)

    attr_patterns = [
        r"""href\s*=\s*["']([^"']+)["']""",
        r"""data-(?:url|href|download|file|link)\s*=\s*["']([^"']+)["']""",
        r"""action\s*=\s*["']([^"']+)["']""",
        r"""window\.location(?:\.href)?\s*=\s*["']([^"']+)["']""",
    ]
    raw_candidates = []
    for pattern in attr_patterns:
        raw_candidates.extend(re.findall(pattern, page, flags=re.I))
    raw_candidates.extend(re.findall(r"""https?://[^\s"'<>()]+""", page))

    for raw in raw_candidates:
        low = raw.lower()
        if any(key in low for key in ("process-download", ".json", "download", "dl.autoresbot", "egg")):
            add(raw)

    def score(url):
        low = url.lower()
        s = 0
        if "process-download" in low:
            s -= 100
        if low.endswith(".json") or ".json?" in low:
            s -= 50
        if "dl.autoresbot" in low:
            s -= 40
        if "download" in low:
            s -= 20
        if "egg" in low:
            s -= 10
        if any(x in low for x in ("/blog/", "facebook", "twitter", "whatsapp", "telegram", "instagram", "youtube")):
            s += 100
        return s

    links.sort(key=score)

    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump({"embedded": embedded, "links": links}, fh, ensure_ascii=False)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
