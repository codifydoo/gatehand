#!/usr/bin/env python3
# .github/scripts/agent-visible-text.py
# The text GitHub shows for a piece of markdown, so the model reads what the person who vouched for an
# issue (agent:ready) or a review read on github.com, and nothing GitHub hid from them.
#
# GitHub renders it (`gh api -X POST markdown`, gfm, in GH_REPO's context), and this keeps only what a
# browser shows of that HTML: text nodes, with the block structure written back as plain markdown-like
# text (headings, lists, task boxes, quotes, tables, code blocks fenced). No attribute reaches the
# model but a plain link's `href`, which GitHub shows on hover (`text (url)`); an image is `[image]`,
# its alt text and URL left out. Left out with a note, because the browser draws them or hides them:
# math (`$…$`, drawn from TeX that can hide text), diagrams (mermaid, geojson, topojson, stl, whose
# sources can carry hidden comments), screen-reader-only text and `<rp>`. HTML comments, reference
# definitions, link titles and attribute values never reach the HTML text in the first place.
#
# Asking GitHub, rather than predicting its renderer, is the point: every hand-written predictor this
# replaced kept some construct GitHub hides. A failed render is an error (exit 1, or RenderError when
# loaded as a module), never the raw text.
#
# Usage: python3 -I agent-visible-text.py < markdown > text          (GH_TOKEN, GH_REPO)
#        python3 -I agent-visible-text.py --html < rendered.html > text
#        or load it by path and call visible(markdown) (agent-sanitize-input.sh, agent-fixup.sh).
import json
import os
import re
import subprocess
import sys
import unicodedata
from html.parser import HTMLParser

NOTE = "[not shown here: %s]"
BLOCK = {"p", "div", "section", "details", "summary", "table", "thead", "tbody", "tfoot", "blockquote",
         "ul", "ol", "dl", "dd", "dt", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "pre", "li", "tr",
         "figure", "figcaption", "markdown-accessiblity-table", "caption"}
DIAGRAMS = {"mermaid", "geojson", "topojson", "stl", "math"}
# Characters that show nothing (beyond category Cf/Cc and combining marks): the default-ignorable
# ranges agent-sanitize-input.sh drops, the Hangul fillers, the braille blank and U+FFFD (which the
# sanitiser also drops). A link whose text is only these has nothing a reader could hover.
INVISIBLE = ((0x034F, 0x034F), (0x115F, 0x1160), (0x17B4, 0x17B5), (0x180B, 0x180F), (0x2065, 0x2065),
             (0x2800, 0x2800), (0x3164, 0x3164), (0xFE00, 0xFE0F), (0xFFA0, 0xFFA0), (0xFFF0, 0xFFFD),
             (0xE0000, 0xE0FFF))
DEPTH = 4  # quote and list indentation written at most this deep, so nesting cannot blow up the text
VOID = {"br", "hr", "img", "input", "wbr", "source", "area", "col", "embed", "meta", "link", "param", "track"}


class RenderError(Exception):
    pass


def shows(t):
    """t has a character a reader can see."""
    for ch in t:
        if ch.isspace() or unicodedata.category(ch) in ("Cf", "Cc", "Mn", "Me"):
            continue
        cp = ord(ch)
        if any(lo <= cp <= hi for lo, hi in INVISIBLE):
            continue
        return True
    return False


class _Text(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.lines = []        # finished lines
        self.cur = ""          # the line being written
        self.skip = []         # tags whose subtree is left out; text is dropped while non-empty
        self.stack = []        # open tags, for skip depth and list/quote context
        self.lists = []        # ["ul"|"ol", counter]
        self.quote = 0
        self.pre = 0
        self.links = []        # [href or None, its text (text nodes only), has an image, a footnote reference]
        self.rows = []         # table rows being read, innermost last: {"cells": [...], "open": bool}

    # -- output ----------------------------------------------------------------------------------
    def _prefix(self):
        return "> " * min(self.quote, DEPTH) + "  " * min(max(0, len(self.lists) - 1), DEPTH)

    def write(self, t):
        if self.skip:
            return
        if self.rows and self.rows[-1]["open"]:
            self.rows[-1]["cells"][-1] += t
            return
        if not self.cur:
            if not self.pre:
                t = t.lstrip(" ")
                if not t:
                    return
            self.cur = self._prefix()
        self.cur += t

    def newline(self, blank=False):
        if self.cur.strip():
            self.lines.append(self.cur.rstrip())
        self.cur = ""
        if blank and self.lines and self.lines[-1] != "":
            self.lines.append("")

    # -- parsing ---------------------------------------------------------------------------------
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        cls = (a.get("class") or "").split()
        hide = None
        if tag == "math-renderer":
            hide = "math, which the browser draws"
        elif tag == "section" and "js-render-needs-enrichment" in cls:
            hide = "a %s diagram, which the browser draws" % (a.get("data-type") or "rendered")
        elif tag == "pre" and (a.get("lang") or "").lower() in DIAGRAMS:
            hide = "a %s diagram, which the browser draws" % a["lang"].lower()
        elif any(c[len("highlight-source-"):] in DIAGRAMS for c in cls if c.startswith("highlight-source-")):
            # Rendered without a repository context, a diagram comes back as highlighted source.
            hide = "a diagram, which the browser draws"
        elif ("sr-only" in cls or tag in ("rp", "svg", "template", "script", "style")
              or a.get("aria-hidden") == "true" or "data-footnote-backref" in a):
            hide = ""
        if tag not in VOID:
            self.stack.append((tag, hide is not None))
        if hide is not None:
            if hide and not self.skip:
                self.write(NOTE % hide)
            if tag not in VOID:
                self.skip.append(tag)
            return
        if self.skip:
            return
        if tag in BLOCK and not (tag in ("p", "div") and re.fullmatch(r"(> )*( )*(- |\d+\. )(\[[ x]\] )?[ ]*", self.cur)):
            self.newline(blank=tag in ("p", "pre", "blockquote", "table", "ul", "ol", "hr",
                                       "h1", "h2", "h3", "h4", "h5", "h6", "details")
                         and not self.lists)
        if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
            self.write("#" * int(tag[1]) + " ")
        elif tag == "blockquote":
            self.quote += 1
        elif tag in ("ul", "ol"):
            start = a.get("start") or "1"
            # At most 9 digits, as CommonMark: GitHub keeps a raw `start` of any length.
            ok = tag == "ol" and start.isascii() and start.isdigit() and len(start) <= 9
            self.lists.append([tag, int(start) - 1 if ok else 0])
        elif tag == "li":
            kind = self.lists[-1] if self.lists else ["ul", 0]
            kind[1] += 1
            self.write("%d. " % kind[1] if kind[0] == "ol" else "- ")
        elif tag == "input" and a.get("type") == "checkbox":
            self.write("[x] " if "checked" in a else "[ ] ")
        elif tag == "pre":
            self.pre += 1
            self.write("```")
            self.newline()
        elif tag == "code" and not self.pre:
            self.write("`")
        elif tag == "br":
            if self.rows and self.rows[-1]["open"]:
                self.write(" ")
            else:
                self.newline()
        elif tag == "hr":
            self.write("---")
            self.newline(blank=True)
        elif tag == "img":
            if self.links:
                self.links[-1][2] = True
            self.write("[image]")
        elif tag in ("del", "s", "strike"):
            self.write("~~")
        elif tag == "tr":
            self.rows.append({"cells": [], "open": False})
        elif tag in ("td", "th") and self.rows:
            self.rows[-1]["cells"].append("")
            self.rows[-1]["open"] = True
        elif tag == "a":
            plain = not cls and not any(k.startswith("data-") for k in a)
            href = a.get("href") if plain else None
            if href and href.startswith("#"):
                href = None
            fn = "data-footnote-ref" in a
            self.links.append([href, "", False, fn])
            if fn:
                self.write("[^")

    def handle_endtag(self, tag):
        if tag in VOID:
            return
        # Close up to the matching open tag (the HTML GitHub returns is well formed; this is a guard).
        while self.stack:
            open_tag, hidden = self.stack.pop()
            if hidden and self.skip and self.skip[-1] == open_tag:
                self.skip.pop()
            elif not self.skip:
                self._close(open_tag)
            if open_tag == tag:
                break

    def _close(self, tag):
        if tag == "blockquote":
            self.newline(blank=True)
            self.quote = max(0, self.quote - 1)
        elif tag in ("ul", "ol"):
            self.newline()
            if self.lists:
                self.lists.pop()
            if not self.lists:
                self.newline(blank=True)
        elif tag == "pre":
            self.newline()
            self.write("```")
            self.newline(blank=True)
            self.pre = max(0, self.pre - 1)
        elif tag == "code" and not self.pre:
            self.write("`")
        elif tag in ("del", "s", "strike"):
            self.write("~~")
        elif tag in ("td", "th"):
            if self.rows:
                self.rows[-1]["open"] = False
        elif tag == "tr":
            row = self.rows.pop() if self.rows else {"cells": []}
            line = "| " + " | ".join(re.sub(r"\s+", " ", c).strip() for c in row["cells"]) + " |"
            if self.rows and self.rows[-1]["open"]:
                self.write(" " + line + " ")  # a table inside a cell: its rows inline in that cell
            else:
                self.newline()
                self.write(line)
                self.newline()
        elif tag == "a":
            href, text, img, fn = self.links.pop() if self.links else (None, "", False, False)
            if fn:
                self.write("]")
            elif href and not img and shows(text) and href != text.strip():
                self.write(" (%s)" % href)
        elif tag in BLOCK:
            self.newline(blank=tag in ("p", "table", "details", "h1", "h2", "h3", "h4", "h5", "h6") and not self.lists)

    def handle_data(self, data):
        if self.skip:
            return
        # A link's text for shows(): the page's own text only, never the markers or notes this
        # converter writes (`~~`, a backtick), or an empty <del> would pass for visible text.
        if self.links:
            self.links[-1][1] += data
        if self.pre:
            parts = data.split("\n")
            for k, part in enumerate(parts):
                if k:
                    self.newline()
                    if self.pre:
                        self.cur = self._prefix()
                if part:
                    self.write(part)
            return
        self.write(re.sub(r"\s+", " ", data))

    def text(self):
        self.newline()
        out = "\n".join(self.lines).strip("\n")
        return re.sub(r"\n{3,}", "\n\n", out) + "\n" if out else ""


def from_html(html):
    p = _Text()
    p.feed(html)
    p.close()
    return p.text()


def render(markdown):
    """GitHub's HTML for <markdown>, through gh (GH_TOKEN, GH_REPO for the context)."""
    if not os.environ.get("GH_REPO"):
        # Without the repository's context a diagram comes back as highlighted source, not as one.
        raise RenderError("GH_REPO is not set")
    req = {"text": markdown, "mode": "gfm", "context": os.environ["GH_REPO"]}
    try:
        r = subprocess.run(["gh", "api", "-X", "POST", "markdown", "--input", "-"], input=json.dumps(req),
                           capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as e:
        raise RenderError("could not run gh: %s" % e)
    if r.returncode != 0:
        raise RenderError("GitHub could not render the text (gh exit %d)" % r.returncode)
    return r.stdout


def visible(markdown):
    if not (markdown or "").strip():
        return ""
    html = render(markdown)
    try:
        return from_html(html)
    except Exception as e:  # any converter failure is a failed render: never the raw text
        raise RenderError("could not read the rendered text: %s" % type(e).__name__)


if __name__ == "__main__":
    data = sys.stdin.read()
    try:
        sys.stdout.write(from_html(data) if sys.argv[1:] == ["--html"] else visible(data))
    except RenderError as e:
        sys.stderr.write("agent-visible-text: %s\n" % e)
        sys.exit(1)
