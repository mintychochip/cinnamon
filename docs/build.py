#!/usr/bin/env python3
"""Build the docs site from README.md, docs/*.md and the source. Standard library only.

    python3 docs/build.py            # writes zig-out/docs
    python3 docs/build.py --check    # writes nothing, fails on stale docs

The README is the home page and each `##` section of a docs/*.md file is a page.
The command list comes from src/ui/interactive.zig and the CLI reference from
src/main.zig, so neither has a second copy to maintain. Pages work from file://
and any static host.
"""

import argparse
import html
import json
import re
import shutil
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HERE = ROOT / "docs"
REPO = "https://github.com/mintychochip/cinnamon/blob/main/"

# Sidebar order, by heading, with an optional shorter page title.
# A section missing here still gets a page, under "More"; --check reports it.
NAV = [
    ("Start", [
        ("Cinnamon", "Overview"),
        ("Providers", None),
        ("Inside Paseo and other clients", "Paseo and other clients"),
    ]),
    ("Everyday use", [
        ("Using the terminal", "Conversations"),
        ("Keys and passwords in the composer", "Keys and passwords"),
        ("Keys that already live somewhere", "Keys stored elsewhere"),
        ("The prompt", None),
        ("Slash commands", None),
        ("The transcript", None),
        ("Images, CAD models and video", "Images, CAD and video"),
        ("Bar charts", None),
        ("Usage", "Token usage"),
        ("Christmas mode and the pet", "Christmas and the pet"),
    ]),
    ("Configure and extend", [
        ("Settings", None),
        ("Folder trust", None),
        ("Skills", None),
        ("Plugins", None),
        ("Browser and terminal", None),
        ("Language servers", None),
    ]),
    ("How it works", [
        ("Two tools, and where the turns go", "Tools and turns"),
        ("Task runtime", None),
        ("Tool traces", None),
        ("How it stays small", None),
        ("Measured", "Measurements"),
    ]),
    ("Reference", [
        ("Command line", None),
        ("The TUI library", "TUI library"),
        ("Model picker radar", None),
    ]),
]

# Files that stay one page instead of splitting at each `##`.
WHOLE = {"README.md", "docs/model-radar.md"}

problems = []


def slug(text):
    text = re.sub(r"[`*]|\]\([^)]*\)|\[", "", text).lower()
    return re.sub(r"[^\w\- ]", "", text).strip().replace(" ", "-")


def esc(text):
    return html.escape(text, quote=True)


def plain(text):
    return re.sub(r"\]\([^)]*\)|[`*\[\]]", "", text)


class Page:
    def __init__(self, source, heading, body):
        self.source, self.heading, self.body = source, heading, body
        self.shift = 0 if source in WHOLE else 1
        self.title, self.group = heading, "More"
        self.file = slug(heading) + ".html"
        self.anchors, self.toc, self.index = set(), [], []


class Renderer:
    """The Markdown these docs use: no HTML, no reference links."""

    def __init__(self, page, resolve, commands, images):
        self.page, self.resolve, self.commands, self.images = page, resolve, commands, images
        self.linked = set()
        self.add_section(page.title, "")

    def add_section(self, title, anchor):
        self.page.index.append([self.page.title, title, self.page.file + (anchor and "#" + anchor), []])

    def anchor(self, name):
        unique, n = name, 0
        while unique in self.page.anchors:
            n += 1
            unique = f"{name}-{n}"
        self.page.anchors.add(unique)
        return unique

    def code_span(self, text, linkable=True):
        out = f"<code>{esc(text)}</code>"
        found = re.match(r"/([a-z]+)(?=\s|$)", text)
        target = found and self.commands.get(found[1])
        if not linkable or not target or found[1] in self.linked or target.startswith(self.page.file):
            return out
        self.linked.add(found[1])
        return f'<a href="{target}">{out}</a>'

    def inline(self, text):
        held = []

        def hold(markup):
            held.append(markup)
            return f"\0{len(held) - 1}\0"

        def code(m):
            return hold(self.code_span(re.sub(r"\s+", " ", m[2]).strip()))

        def link(m):
            # A code span inside a link must not become a second, nested link.
            label = re.sub(r"\0(\d+)\0", lambda k: hold(re.sub(r"</?a\b[^>]*>", "", held[int(k[1])])), m[1])
            return hold(f'<a href="{esc(self.resolve(m[2], self.page))}">') + label + hold("</a>")

        text = re.sub(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)", code, text, flags=re.S)
        text = esc(text)
        text = re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", link, text)
        text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text, flags=re.S)
        text = re.sub(r"(?<![\w*])\*(?=\S)([^*]+?)(?<=\S)\*(?![\w*])", r"<em>\1</em>", text)
        while "\0" in text:
            text = re.sub(r"\0(\d+)\0", lambda m: held[int(m[1])], text)
        return text

    def code_block(self, lines):
        while lines and not lines[-1].strip():
            lines.pop()
        text = esc("\n".join(lines))
        # Trailing comments carry the explanation, so set them apart.
        text = re.sub(r"(?m)((?:^|\s{2,})# .*)$", r"<i>\1</i>", text)
        return f'<pre tabindex="0"><code>{text}</code></pre>'

    def command_anchor(self, item):
        """`/goal --review TEXT` opens an item that other pages can link to."""
        found = re.match(r"`/([a-z]+)([^`]*)`", item)
        if not found:
            return None
        words = [found[1]] + re.findall(r"(?<!\S)(?:--)?[a-z]+(?!\S)", found[2].split("[")[0])
        name = self.anchor("-".join(w.lstrip("-") for w in words))
        self.page.toc.append((name, "/" + " ".join(words)))
        self.add_section("/" + " ".join(words), name)
        return name

    def image(self, alt, url):
        path = ((ROOT / self.page.source).parent / url).resolve()
        if not path.is_relative_to(ROOT) or not path.is_file():
            problems.append(f"{self.page.source}: missing image {url}")
            return ""
        data = path.read_bytes()
        self.images[path.name] = data
        size = ""
        if data[:3] == b"GIF":
            size = ' width="%d" height="%d"' % struct.unpack("<HH", data[6:10])
        return f'<p><img src="{esc(path.name)}" alt="{esc(alt)}"{size} loading="lazy"></p>'

    def table(self, rows):
        cells = [[c.strip() for c in r.strip().strip("|").split("|")] for r in rows]
        right = ["num" if c.endswith(":") and not c.startswith(":") else "" for c in cells[1]]

        def row(tag, values):
            made = "".join(f'<{tag}{" class=num" if k else ""}>{self.inline(v)}</{tag}>' for v, k in zip(values, right))
            return f"<tr>{made}</tr>"

        body = "".join(row("td", r) for r in cells[2:])
        return f'<div class="scroll" tabindex="0"><table><thead>{row("th", cells[0])}</thead><tbody>{body}</tbody></table></div>'

    def render(self, lines, top=True):
        out, i = [], 0
        while i < len(lines):
            line = lines[i]
            if not line.strip():
                i += 1
            elif fence := re.match(r"(`{3,})", line):
                end = i + 1
                while end < len(lines) and lines[end].rstrip() != fence[1]:
                    end += 1
                if end == len(lines):
                    problems.append(f"{self.page.heading}: unclosed code fence")
                out.append(self.code_block(lines[i + 1:end]))
                i = end + 1
            elif line.startswith("    "):
                end = i
                while end < len(lines) and (lines[end].startswith("    ") or not lines[end].strip()):
                    end += 1
                out.append(self.code_block([l[4:] for l in lines[i:end]]))
                i = end
            elif picture := re.fullmatch(r"!\[([^\]]*)\]\(([^)\s]+)\)", line.strip()):
                out.append(self.image(picture[1], picture[2]))
                i += 1
            elif line.startswith(">"):
                end = i
                while end < len(lines) and lines[end].startswith(">"):
                    end += 1
                quote = [re.sub(r"^> ?", "", l) for l in lines[i:end]]
                label = ""
                if note := re.fullmatch(r"\[!(\w+)\]", quote[0].strip()):
                    label, quote = f"<strong>{note[1].capitalize()}</strong>", quote[1:]
                out.append(f"<blockquote>{label}{self.render(quote, top=False)}</blockquote>")
                i = end
            elif head := re.match(r"(#{2,6}) (.+)", line):
                name, level = self.anchor(slug(head[2])), len(head[1]) - self.page.shift
                if level == 2:
                    self.page.toc.append((name, plain(head[2])))
                self.add_section(plain(head[2]), name)
                out.append(f'<h{level} id="{name}">{self.inline(head[2])} <a class="self" href="#{name}" aria-label="Link to this section">#</a></h{level}>')
                i += 1
            elif marker := re.match(r"(-|\d+\.) +", line):
                tag, items = ("ul" if marker[1] == "-" else "ol"), []
                while i < len(lines) and (marker := re.match(r"-  *" if tag == "ul" else r"\d+\. +", lines[i])):
                    width = len(marker[0])
                    item = [lines[i][width:]]
                    i += 1
                    while i < len(lines) and (lines[i].startswith(" " * width) or not lines[i].strip()):
                        item.append(lines[i][width:])
                        i += 1
                    name = self.command_anchor(item[0]) if top else None
                    attrs = f' id="{name}" class="command"' if name else ""
                    items.append(f"<li{attrs}>{self.render(item, top=False)}</li>")
                out.append(f"<{tag}>{''.join(items)}</{tag}>")
            elif line.startswith("|") and i + 1 < len(lines) and re.match(r"\|[\s:|-]+$", lines[i + 1]):
                end = i
                while end < len(lines) and lines[end].startswith("|"):
                    end += 1
                out.append(self.table(lines[i:end]))
                i = end
            else:
                end = i + 1
                while end < len(lines) and lines[end].strip() and not re.match(r"`{3,}|#{1,6} |- |\d+\. |\||>|!\[", lines[end]):
                    end += 1
                text = "\n".join(l.strip() for l in lines[i:end])
                self.page.index[-1][3].append(re.sub(r"\s+", " ", plain(text)))
                out.append(f"<p>{self.inline(text)}</p>")
                i = end
        return "\n".join(out)


def headings(lines, levels):
    """(line number, text) of each heading outside a code fence."""
    fence = None
    for n, line in enumerate(lines):
        if mark := re.match(r"`{3,}", line):
            fence = mark[0] if fence is None else None if line.rstrip() == fence else fence
        elif not fence and (head := re.match(rf"#{{{levels}}} (.+)", line)):
            yield n, head[1]


def read_pages():
    pages = []
    for path in [ROOT / "README.md", *sorted(HERE.glob("*.md"))]:
        source = path.relative_to(ROOT).as_posix()
        # The way back to the README is for GitHub; the site has a sidebar.
        lines = [l for l in path.read_text().splitlines() if not l.startswith("[← Back to the README]")]
        starts = list(headings(lines, "1" if source in WHOLE else "1,2"))
        for (at, heading), (end, _) in zip(starts, starts[1:] + [(len(lines), "")]):
            if any(l.strip() for l in lines[at + 1:end]):
                pages.append(Page(source, heading, lines[at + 1:end]))
    pages[0].file = "index.html"
    for page in pages:
        if sum(p.file == page.file for p in pages) > 1:
            problems.append(f'two pages are called "{page.heading}"')
    return pages


def read_commands():
    source = (ROOT / "src/ui/interactive.zig").read_text()
    table = re.search(r"^const commands = \[_\]struct.*?^\};", source, re.S | re.M)
    found = re.findall(r'\.action = \.@?"?(\w+)"?,\s*\.description = "((?:[^"\\]|\\.)*)"', table[0]) if table else []
    if not found or len(found) != table[0].count(".action ="):
        problems.append("could not read every command in src/ui/interactive.zig")
    if table and re.search(r"\"Reply speed: \" \+\+ Typing\.range", table[0]):
        limits = re.search(r"const range = \"([^\"]*)\"", (ROOT / "src/ui/typing.zig").read_text())
        if limits:
            found = [(n, d + limits[1] if n == "wpm" else d) for n, d in found]
        else:
            problems.append("no speed range found in src/ui/typing.zig")
    return found


def read_help():
    source = (ROOT / "src/main.zig").read_text()
    found = re.search(r"(?:^ *\\\\.*\n)*^ *\\\\usage: cmn \[options\].*\n(?:^ *\\\\.*\n)*", source, re.M)
    if not found:
        problems.append("no help text found in src/main.zig")
        return []
    return [re.sub(r"^ *\\\\", "", l) for l in found[0].splitlines()]


def arrange(pages):
    """Titles and sidebar groups. Returns the pages in reading order."""
    by_heading = {p.heading: p for p in pages}
    ordered = []
    for group, entries in NAV:
        for heading, title in entries:
            page = by_heading.pop(heading, None)
            if not page:
                problems.append(f'docs/build.py lists "{heading}", which is not a section in the docs')
                continue
            page.title, page.group = title or heading, group
            ordered.append(page)
    for page in by_heading.values():
        problems.append(f'{page.source} section "{page.heading}" is not in NAV in docs/build.py')
        ordered.append(page)
    return ordered


def command_targets(pages, commands):
    """Where each command is explained: its own entry, else the first page naming it."""
    targets = {}
    main = next((p for p in pages if p.heading == "Slash commands"), None)
    for name, _ in commands:
        entry = re.compile(rf"^- `/{name}\b")
        mention = re.compile(rf"`\.?/{name}\b")
        if main and any(entry.match(l) for l in main.body):
            targets[name] = f"{main.file}#{name}"
            continue
        home = next((p for p in pages if p not in (main, pages[0]) and any(mention.search(l) for l in p.body)), None)
        if home:
            targets[name] = home.file
        elif not (main and any(mention.search(l) for l in main.body)):
            problems.append(f"/{name} is not in the docs")
    return targets


def command_list(commands, targets):
    rows = []
    for name, description in commands:
        label = f"<code>/{name}</code>"
        if name in targets:
            label = f'<a href="{targets[name]}">{label}</a>'
        text = description.replace('\\"', '"').replace("\\\\", "\\")
        rows.append(f"<div><dt>{label}</dt><dd>{esc(text)}</dd></div>")
    return f'<dl class="commands">{"".join(rows)}</dl>'


def sidebar(pages, current):
    out, group = [], None
    for page in pages:
        if page.group != group:
            out.append(("</ul>" if group else "") + f"<h2>{esc(page.group)}</h2><ul>")
            group = page.group
        here = ' aria-current="page"' if page is current else ""
        out.append(f'<li><a href="{page.file}"{here}>{esc(page.title)}</a></li>')
    return "".join(out) + "</ul>"


def layout(page, content, pages):
    at = pages.index(page)
    turn = []
    if at:
        turn.append(f'<a rel="prev" href="{pages[at - 1].file}"><span>Previous</span>{esc(pages[at - 1].title)}</a>')
    if at + 1 < len(pages):
        turn.append(f'<a rel="next" href="{pages[at + 1].file}"><span>Next</span>{esc(pages[at + 1].title)}</a>')
    toc = ""
    if len(page.toc) > 1:
        links = "".join(f'<li><a href="#{a}">{esc(t)}</a></li>' for a, t in page.toc)
        toc = f'<nav class="toc" aria-label="On this page"><h2>On this page</h2><ul>{links}</ul></nav>'
    source = page.source
    if page.shift and page.source.endswith(".md"):
        source += "#" + slug(page.heading)
    title = "cinnamon docs" if page.file == "index.html" else f"{page.title} · cinnamon docs"
    nav = sidebar(pages, page)
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{esc(title)}</title>
<link rel="icon" href="data:,">
<link rel="stylesheet" href="style.css">
<script src="search.js" defer></script>
</head>
<body>
<a class="skip" href="#content">Skip to content</a>
<header>
<a class="brand" href="index.html">cinnamon</a>
<search hidden><input type="search" placeholder="Search docs" aria-label="Search docs" autocomplete="off" spellcheck="false"><kbd>/</kbd><div class="results" hidden></div></search>
</header>
<div class="frame">
<nav class="side" aria-label="Pages">{nav}</nav>
<main id="content">
<details class="menu"><summary>All pages</summary><nav aria-label="Pages">{nav}</nav></details>
<h1>{esc(page.title)}</h1>
{content}
<nav class="turn" aria-label="Previous and next page">{"".join(turn)}</nav>
<p class="source"><a href="{REPO}{source}">View the source of this page</a></p>
</main>
{toc}
</div>
</body>
</html>
"""


def build():
    pages = read_pages()
    pages.append(Page("src/main.zig", "Command line", ["    " + l for l in read_help()]))
    commands = read_commands()
    pages = arrange(pages)
    targets = command_targets(pages, commands)

    # Links between the Markdown files, to where each part lives on the site.
    places = {}
    for page in pages:
        places.setdefault(page.source, page.file)
        places[f"{page.source}#{slug(page.heading)}"] = page.file
        for _, heading in headings(page.body, "2,6"):
            places.setdefault(f"{page.source}#{slug(heading)}", f"{page.file}#{slug(heading)}")

    def resolve(url, page):
        if re.match(r"[a-z]+:", url):
            return url
        path, _, anchor = url.partition("#")
        target = ((ROOT / page.source).parent / path).resolve() if path else ROOT / page.source
        if not target.is_relative_to(ROOT) or not target.exists():
            problems.append(f"{page.source}: link to missing file {url}")
            return url
        name = target.relative_to(ROOT).as_posix()
        key = name + (anchor and "#" + anchor)
        if key in places:
            return places[key]
        if name in places:
            problems.append(f"{page.source}: broken link {url}")
        return REPO + key

    files, index, images = {}, [], {}
    for page in pages:
        content = Renderer(page, resolve, targets, images).render(page.body)
        if page.heading == "Slash commands":
            content = command_list(commands, targets) + content
            for name, description in commands:
                if "#" not in targets.get(name, "#"):
                    index.append([page.title, "/" + name, targets[name], description])
        files[page.file] = content
        index += [[a, b, c, " ".join(d)] for a, b, c, d in page.index]
    ids = {p.file: p.anchors for p in pages}
    for name, content in files.items():
        for target in re.findall(r'href="([^":]+\.html)(?:#([^"]+))?"', content):
            if target[0] not in ids or (target[1] and target[1] not in ids[target[0]]):
                problems.append(f"{name}: broken link {target[0]}#{target[1]}")
    files = {p.file: layout(p, files[p.file], pages) for p in pages}
    data = json.dumps(index, ensure_ascii=False, separators=(",", ":"))
    files["index.js"] = f"window.cinnamonIndex={data}\n"
    for asset in ("style.css", "search.js"):
        files[asset] = (HERE / asset).read_text()
    return {name: text.encode() for name, text in files.items()} | images


def main():
    parser = argparse.ArgumentParser(description="Build the docs site.")
    parser.add_argument("--out", type=Path, default=ROOT / "zig-out/docs")
    parser.add_argument("--check", action="store_true", help="write nothing, fail on stale docs")
    args = parser.parse_args()
    files = build()
    for problem in problems:
        print(f"docs: {problem}", file=sys.stderr)
    if args.check:
        sys.exit(1 if problems else 0)
    out = args.out.resolve()
    # Only ever clear a directory this script made.
    if out.exists() and any(out.iterdir()):
        if not (out / "index.js").exists():
            sys.exit(f"docs: {out} has other files in it")
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)
    for name, text in files.items():
        (out / name).write_bytes(text)
    pages = sum(name.endswith(".html") for name in files)
    text = sum(len(d) for n, d in files.items() if n.endswith((".html", ".css", ".js")))
    images = sum(map(len, files.values())) - text
    print(f"{pages} pages, {text / 1024:.0f} KB plus {images / 1024:.0f} KB of images: {out / 'index.html'}")


if __name__ == "__main__":
    main()
