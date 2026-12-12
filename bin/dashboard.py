#!/usr/bin/env python3
"""bin/dashboard.py: a local dashboard for every repository where Gatehand is installed.

    python3 bin/dashboard.py [--port N] [--no-open] [--print-url] [--idle-minutes M] [--ready-file F]

Serves one page on 127.0.0.1 and reads GitHub through the `gh` CLI, so it sees exactly what your own
`gh` login sees. Nothing it shows is computed by an agent: the numbers come from each repository's
ledger branch, its issues and PRs, its Actions runs and variables, read the way the agents' own
scripts read them (agent-digest.sh, agent-state.sh, agent-lib.sh).

Reading writes nothing. Its writes to GitHub are the page's buttons, each a fixed shape built here
and done with your own login after you confirm: an inbox command posted on the inbox issue, one of a
few agent label changes, and, after a preview of the exact calls, starting or cancelling an agent
workflow run, a review verdict on an agent PR, turning AGENTS_ENABLED or AGENT_AUTO_MERGE on or
off, or closing merged issues that carry agent:done-pending-deploy (see "actions" below). Locally it writes only its list of repositories, in
${XDG_CONFIG_HOME:-~/.config}/gatehand/dashboard.json.

Security (docs/dashboard.md): it listens on 127.0.0.1 only; every /api/ request must carry the
per-launch secret, which travels in the URL fragment and is never printed unless --print-url; the
Host header must name this server (DNS rebinding); a POST must be same-origin JSON (CSRF). The page is
static, under a CSP that allows only its own script and style, and renders every GitHub text as text.
The gh token never enters this process: every call is a `gh` subprocess with an argv list.
"""
import argparse
import hmac
import http.server
import json
import math
import os
import re
import secrets
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import webbrowser
from datetime import datetime, timedelta, timezone

PKG = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STATIC_DIR = os.path.join(PKG, "dashboard")
STATIC = {  # path -> (file, content type); nothing else is served from disk
    "/": ("index.html", "text/html; charset=utf-8"),
    "/app.js": ("app.js", "text/javascript; charset=utf-8"),
    "/app.css": ("app.css", "text/css; charset=utf-8"),
}
CSP = ("default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; "
       "base-uri 'none'; form-action 'none'; frame-ancestors 'none'")

LOCK_PATH = ".github/agents/install.lock.json"
POLICY_PATH = ".github/agents/policy.json"
# The workflows Gatehand installs (template/.github/workflows): a run of any other workflow is not shown.
WORKFLOWS = {
    ".github/workflows/agent-coder.yml": "coder",
    ".github/workflows/agent-fixup.yml": "fixer",
    ".github/workflows/claude-code-review.yml": "review",
    ".github/workflows/agent-merge.yml": "merge gate",
    ".github/workflows/agent-pr-guard.yml": "PR guard",
    ".github/workflows/agent-sweep.yml": "sweep",
    ".github/workflows/agent-inbox.yml": "inbox",
    ".github/workflows/agent-digest.yml": "digest",
    ".github/workflows/agent-triage.yml": "triage",
}
# The scheduled ones, by their policy.json `schedules` key. The installed file's cron is the truth:
# policy.json's takes effect only once the workflows are re-rendered.
SCHEDULED = {"coder": "agent-coder.yml", "merge": "agent-merge.yml", "sweep": "agent-sweep.yml",
             "digest": "agent-digest.yml", "triage": "agent-triage.yml"}
# The per-role limits the page shows beside the action that spends another run.
ROLE_LIMITS = ("runsPerDay", "maxOpenPrs", "maxReviewFixes", "maxAttemptsPerIssue", "maxCiFixes",
               "breakerThreshold", "timeoutMinutes", "parallelism")
# A coder run's slot, from the end of its title (agent-coder.yml run-name with roles.coder.parallelism > 1).
SLOT_RE = re.compile(r" \(slot ([0-9]+)\)$")
VARIABLES = ("AGENTS_ENABLED", "AGENT_AUTO_MERGE", "AGENT_OWNER_LOGIN", "AGENT_INBOX_ISSUE")
OWNER_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$")
NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
REQ_MARK_RE = re.compile(r"<!-- agent-req:(REQ-[0-9]{8}-[0-9a-f]{4}) role=([a-z]+) issue=([0-9]+) kind=([a-z]+) -->")
ANSWER_RE = re.compile(r"<!-- agent-answer:(REQ-[0-9]{8}-[0-9a-f]{4}) -->")
PRIORITY_ORDER = {"critical": 0, "high": 1, "medium": 2, "low": 3}
MAX_ISSUE_PAGES = 5  # 500 open issues, as agent-digest.sh's `gh issue list --limit 500`
MAX_DISCOVERY_PAGES = 30
CACHE_TTL = 60
GH_TIMEOUT = 60

# --- gh ---------------------------------------------------------------------------------------------


class GhError(Exception):
    def __init__(self, args, rc, err, types=()):
        self.not_found = "HTTP 404" in err
        self.forbidden = "HTTP 403" in err
        self.rc, self.err = rc, err
        self.cause = read_cause(rc, err, types)
        self.resource = "graphql" if list(args[:2]) == ["api", "graphql"] else "core"  # which rate limit
        super().__init__("gh %s: %s" % (" ".join(args[:3]), (err.strip() or "exit %d" % rc)[:300]))


# Why a read failed, for the page to offer the one thing that helps. Matched on what gh prints:
# `gh api` writes "gh: <GitHub's message> (HTTP <status>)", or "gh: HTTP <status>" for a body with
# no message, then "Authorize in your web browser: <url>" when GitHub answered with a SAML SSO
# challenge (its X-GitHub-SSO header); a gh with no login prints "To get started with GitHub CLI,
# please run:  gh auth login" and exits 4. A GraphQL error carries a type. Anything else is
# "unknown": a cause is never guessed. docs/dashboard.md lists what each one means.
CAUSES = ("sso", "signed_out", "rate_limited", "not_found", "no_access", "unknown")
CAUSE_RULES = (  # first match wins: a SAML 403 is not "no access", a rate-limited 403 neither
    ("signed_out", re.compile(r"\bHTTP 401\b|\bgh auth login\b")),
    ("sso", re.compile(r"Authorize in your web browser:|\bSAML enforcement\b")),
    ("rate_limited", re.compile(r"\bHTTP 429\b|\bAPI rate limit (?:already )?exceeded\b|\bsecondary rate limit\b"
                                r"|\babuse detection mechanism\b", re.I)),  # the last: GitHub's older name for a secondary limit
    ("not_found", re.compile(r"\bHTTP 404\b")),
    ("no_access", re.compile(r"\bHTTP 403\b")),
)
CAUSE_TYPES = {"RATE_LIMITED": "rate_limited", "NOT_FOUND": "not_found", "FORBIDDEN": "no_access"}


def read_cause(rc, err, types=()):
    if rc == 4:  # gh's own exit code for "not logged in"
        return "signed_out"
    for cause, pattern in CAUSE_RULES[:3]:  # these beat a GraphQL type: a SAML refusal is typed FORBIDDEN
        if pattern.search(err):
            return cause
    for t in types:
        if t in CAUSE_TYPES:
            return CAUSE_TYPES[t]
    return next((c for c, p in CAUSE_RULES[3:] if p.search(err)), "unknown")


RATE_TTL = 30
_rate = {"at": None, "resources": None}
_rate_lock = threading.Lock()


def rate_reset(resource):
    """When the exhausted rate limit (core or graphql) resets, from GET /rate_limit (which does not
    count against it), read at most every RATE_TTL seconds. None when that limit is not exhausted (a
    secondary limit, whose end GitHub does not say) or cannot be read: never a guessed time."""
    with _rate_lock:
        if _rate["at"] is None or time.monotonic() - _rate["at"] > RATE_TTL:
            try:
                got = gh_json(["api", "rate_limit"])
                _rate["resources"] = got.get("resources") if isinstance(got, dict) else None
            except GhError:
                _rate["resources"] = None
            _rate["at"] = time.monotonic()
        res = _rate["resources"]
        r = res.get(resource) if isinstance(res, dict) else None
    if not isinstance(r, dict) or r.get("remaining") != 0 or not isinstance(r.get("reset"), int):
        return None
    if r["reset"] <= now_utc().timestamp():  # a reading from before that limit reset
        return None
    try:
        return iso(datetime.fromtimestamp(r["reset"], timezone.utc))
    except (OverflowError, OSError, ValueError):  # a time no clock can hold: unknown, not a crash
        return None


def cause_of(e):
    """A failed read's cause as the page gets it: {"cause": one of CAUSES}, and for "rate_limited"
    also "resets_at" (ISO time, or null when unknown)."""
    return cause_entry(e.cause, e.resource)


def cause_entry(cause, resource):
    c = {"cause": cause}
    if cause == "rate_limited":
        c["resets_at"] = rate_reset(resource)
    return c


GH_SLOTS = threading.BoundedSemaphore(8)


def gh(args, stdin=None):
    """Run `gh <args>` and return stdout. Raises GhError on failure. argv only, never a shell."""
    with GH_SLOTS:
        try:
            p = subprocess.run(["gh"] + list(args), input=stdin, capture_output=True, text=True, timeout=GH_TIMEOUT)
        except (OSError, subprocess.TimeoutExpired) as e:
            raise GhError(args, -1, str(e))
    if p.returncode != 0:
        e = GhError(args, p.returncode, p.stderr)
        e.stdout = p.stdout  # gh api graphql prints the partial data of a response with errors
        raise e
    return p.stdout


def gh_json(args, stdin=None):
    out = gh(args, stdin)
    try:
        return json.loads(out) if out.strip() else None
    except ValueError:
        raise GhError(args, 0, "not JSON: " + out[:100])


def gh_or_404(args):
    """The parsed response; None on a 404 (not there yet). Any other failure raises, so "unreadable"
    never reads as "empty" (agent-digest.sh gh_or_404)."""
    try:
        return gh_json(args)
    except GhError as e:
        if e.not_found:
            return None
        raise


def gql_types(data):
    """The `type` of each error in a GraphQL response (NOT_FOUND, FORBIDDEN, RATE_LIMITED, ...)."""
    errs = data.get("errors") if isinstance(data, dict) else None
    return [str(x.get("type")) for x in errs if isinstance(x, dict) and x.get("type")] if isinstance(errs, list) else []


def graphql(query, partial=False, **variables):
    """The response's data. Any GraphQL error raises, unless partial: then (data, [{message, type}])
    for a response that still carries data (one node a SAML-protected organisation hides, say)."""
    # Variables first, then the query: the order the test stub's globs expect. -f only: -F would
    # read a value starting with @ as a file.
    # An int goes as -F (typed): digits cannot start with @.
    args = ["api", "graphql"]
    for k in sorted(variables):
        v = variables[k]
        args += ["-F", "%s=%d" % (k, v)] if isinstance(v, int) else ["-f", "%s=%s" % (k, v)]
    args += ["-f", "query=" + query]
    try:
        data = gh_json(args) or {}
    except GhError as e:
        try:
            data = json.loads(getattr(e, "stdout", "") or "null")
        except ValueError:
            data = None
        if not (partial and isinstance(data, dict) and data.get("data")):
            types = gql_types(data)
            if types:  # gh printed only the messages; the response's types say more
                e.cause = read_cause(e.rc, e.err, types)
            raise
    errors = [str(x.get("message")) for x in data.get("errors") or [] if isinstance(x, dict)]
    if errors and not (partial and data.get("data")):
        raise GhError(args, 0, "; ".join(errors), gql_types(data))
    if partial:
        return data.get("data") or {}, [{"message": str(x.get("message")), "type": x.get("type")}
                                        for x in data.get("errors") or [] if isinstance(x, dict)]
    return data.get("data") or {}


def rest_pages(path, max_pages):
    """Every item of a paged REST list (per_page=100), at most max_pages pages."""
    items = []
    sep = "&" if "?" in path else "?"
    for page in range(1, max_pages + 1):
        chunk = gh_json(["api", "%s%sper_page=100&page=%d" % (path, sep, page)]) or []
        items.extend(chunk)
        if len(chunk) < 100:
            return items, False
    return items, True


# --- time --------------------------------------------------------------------------------------------


def now_utc():
    e = os.environ.get("AGENT_NOW_EPOCH")  # tests, as the agents' scripts
    return datetime.fromtimestamp(int(e), timezone.utc) if e else datetime.now(timezone.utc)


def iso(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def cron_field(s, lo, hi):
    """The values one cron field matches: *, N, N-M, lists, and /step on any of them (the operators
    GitHub documents). ValueError on anything else, so a field it cannot read is never a guess."""
    vals = set()
    for part in s.split(","):
        rng, slash, step = part.partition("/")
        if slash and not (re.fullmatch(r"[0-9]+", step) and int(step) > 0):  # ASCII digits only
            raise ValueError("bad step in %r" % s)
        step = int(step) if slash else 1
        if rng == "*":
            a, b = lo, hi
        elif re.fullmatch(r"[0-9]+-[0-9]+", rng):
            a, b = (int(x) for x in rng.split("-"))
        elif re.fullmatch(r"[0-9]+", rng):
            a, b = int(rng), (hi if slash else int(rng))
        else:
            raise ValueError("cannot read %r" % s)
        if not lo <= a <= b <= hi:
            raise ValueError("%r is out of %d-%d" % (s, lo, hi))
        vals.update(range(a, b + 1, step))
    return vals


CRON_SEARCH_DAYS = 366 * 9  # a 29 February schedule can wait eight years (2096 to 2104)


def next_cron_run(cron, now):
    """The first minute after `now` (UTC) that a five-field cron matches; None if none within
    CRON_SEARCH_DAYS. As POSIX cron: when both day of month and day of week are restricted, a day
    matching either runs. ValueError for a cron it cannot read."""
    f = cron.split()
    if len(f) != 5:
        raise ValueError("%r is not five fields" % cron)
    mins, hours = sorted(cron_field(f[0], 0, 59)), sorted(cron_field(f[1], 0, 23))
    dom, months = cron_field(f[2], 1, 31), cron_field(f[3], 1, 12)
    dow = {x % 7 for x in cron_field(f[4], 0, 7)}  # 0 and 7 are both Sunday
    either = not f[2].startswith("*") and not f[4].startswith("*")
    start = now.replace(second=0, microsecond=0) + timedelta(minutes=1)
    for i in range(CRON_SEARCH_DAYS):
        day = start.date() + timedelta(days=i)
        if day.month not in months:
            continue
        on_dom, on_dow = day.day in dom, day.isoweekday() % 7 in dow
        if not ((on_dom or on_dow) if either else (on_dom and on_dow)):
            continue
        for h in hours:
            for m in mins:
                t = datetime(day.year, day.month, day.day, h, m, tzinfo=timezone.utc)
                if t >= start:
                    return t
    return None


ON_RE = re.compile(r"""^(?:on|"on"|'on')\s*:\s*(.*)$""")
# A list item, as GitHub requires: `cron:` without the `- ` is a mapping, and the workflow never runs.
# A plain value cannot open with an anchor, alias, tag, block scalar or flow value: those do not read.
CRON_LINE_RE = re.compile(r"""^\s*-\s*cron\s*:\s*(?:"([^"]*)"|'([^']*)'|([^\s"'#&*!|>\[{][^#]*?))\s*(?:#.*)?$""")


def workflow_crons(text):
    """The cron strings under a workflow file's top-level `on: schedule:`; [] when it has none.
    A line reader for the block style Gatehand renders: any other shape of `on:` or `schedule:`
    (flow style, an anchor, alias or tag, a key it does not expect) raises ValueError, so it reads as
    unknown, never as none."""
    lines = text.lstrip("﻿").splitlines()
    live = lambda l: l.strip() and not l.lstrip().startswith("#")
    indent = lambda l: len(l) - len(l.lstrip(" "))
    start = next((i for i, l in enumerate(lines) if ON_RE.match(l)), None)
    if start is None:
        return []
    inline = ON_RE.match(lines[start]).group(1).split("#", 1)[0].strip()
    if inline[:1] in ("&", "*", "!"):  # on: &a, on: *a, on: !!map: what it holds is not on these lines
        raise ValueError("`on:` uses an anchor, alias or tag")
    if inline:  # on: push, on: [push, schedule], on: {...}
        if "schedule" in inline:
            raise ValueError("`on:` is not in block style")
        return []
    block = []
    for l in lines[start + 1:]:
        if live(l) and indent(l) == 0:
            break
        block.append(l)
    keys = [l for l in block if live(l)]
    if not keys:
        return []
    child = indent(keys[0])
    for i, l in enumerate(block):
        m = re.match(r"""^ {%d}(?:schedule|"schedule"|'schedule')\s*:\s*(.*)$""" % child, l)
        if not m:
            if live(l) and indent(l) == child and "schedule" in l.split("#", 1)[0]:  # a key shape not foreseen
                raise ValueError("cannot read %r under `on:`" % l.strip()[:80])
            continue
        if m.group(1).split("#", 1)[0].strip():
            raise ValueError("`schedule:` is not in block style")
        crons = []
        for item in block[i + 1:]:
            if not live(item):
                continue
            # The items may sit at the key's own indent ("- cron:" under "schedule:"), valid YAML.
            if indent(item) < child or (indent(item) == child and not item.lstrip().startswith("-")):
                break
            c = CRON_LINE_RE.match(item)
            if not c:
                raise ValueError("cannot read %r under `schedule:`" % item.strip()[:80])
            crons.append(next(g for g in c.groups() if g is not None).strip())
        if not crons:
            raise ValueError("`schedule:` has no cron")
        return crons
    return []


# --- what the agents' scripts compute, ported ---------------------------------------------------------


def parse_ledger(text, since):
    """agent-digest.sh load: rows whose started_at (else ended_at) is at or after `since`. One
    malformed line costs that line, not the ledger."""
    rows = []
    for line in (text or "").splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict) and str(row.get("started_at") or row.get("ended_at") or "") >= since:
            rows.append(row)
    return rows


def role_stats(rows, roles, today):
    """agent-digest.sh section_runs per role, plus agent-state.sh cmd_gate's runs-today count (a row
    with counted == false never reached the model and is not a run for the cap)."""
    def total(vals):
        nums = [v for v in vals if isinstance(v, (int, float)) and not isinstance(v, bool)]
        return sum(nums) if nums else None

    out = {}
    names = sorted({str(r.get("role") or "?") for r in rows} | set(roles))
    for role in names:
        mine = [r for r in rows if str(r.get("role") or "?") == role]
        outcomes = {}
        for r in mine:
            o = str(r.get("outcome") or "none")
            outcomes[o] = outcomes.get(o, 0) + 1
        cfg = roles.get(role) or {}
        out[role] = {
            "runs": len(mine),
            "outcomes": sorted(outcomes.items(), key=lambda kv: (-kv[1], kv[0])),
            "not_counted": sum(1 for r in mine if r.get("counted") is False),
            "turns": total(r.get("turns") for r in mine),
            "duration_ms": total(r.get("duration_ms") for r in mine),
            "cost_usd": total(r.get("cost_usd") for r in mine),
            "today": sum(1 for r in mine if r.get("counted") is not False
                         and str(r.get("started_at") or "").startswith(today)),
            "cap": cfg.get("runsPerDay") if isinstance(cfg, dict) else None,
            "max_open_prs": cfg.get("maxOpenPrs") if isinstance(cfg, dict) else None,
        }
    return out


def inbox_checklist(body):
    """The unticked lines of the inbox body's "Open requests" list (agent-digest.sh section_waiting):
    `- [ ] REQ · role · #N · summary`."""
    out, on = [], False
    for line in (body or "").replace("\r", "").split("\n"):
        if "<!-- agent-inbox:open:start -->" in line:
            on = True
            continue
        if "<!-- agent-inbox:open:end -->" in line:
            on = False
        if on and line.startswith("- [ ] REQ-"):
            parts = line[len("- [ ] "):].split(" · ", 3)
            issue = parts[2].lstrip("#") if len(parts) > 2 else ""
            out.append({
                "id": parts[0],
                "role": parts[1] if len(parts) > 1 else "",
                "issue": int(issue) if issue.isdigit() else None,
                "summary": parts[3] if len(parts) > 3 else "",
            })
    return out


# How agent-inbox.sh apply_one records an answer, as mark_answered takes it: an approve is "seen" for a
# request about a PR, "acknowledged" for an untrusted one, else "approved"; a reject is "rejected".
ANSWER_HOWS = ("approved", "rejected", "seen", "acknowledged")
SEEN_KINDS = {"fixer", "merger", "review"}


def owner_command(body, req):
    """The verb and reason of the first /approve or /reject of req in an inbox comment, in the grammar
    agent-inbox.sh parse_commands accepts (one per line; a reason is the rest of a /reject line), or
    None. The comment must start with a command, as agent-inbox.yml tests it."""
    body = body or ""
    if not body.startswith("/"):
        return None
    for line in body.split("\n"):
        line = line[:-1] if line.endswith("\r") else line
        if re.fullmatch(r"/approve[ \t\v\f]+%s[ \t\v\f]*" % re.escape(req), line):
            return "approve", ""
        m = re.fullmatch(r"/reject[ \t\v\f]+%s(?:[ \t\v\f]+(.*))?" % re.escape(req), line)
        if m:
            return "reject", one_line(m.group(1), 300)
    return None


def applied_command(cmds, mine, req, when):
    """The owner's command a reply at `when` applied for req: the first one naming it after the bot's
    last earlier reply about it (a failed apply says "send it again"; one sent while a run was still
    going got "already answered"), else the last one before the reply. None when there is none, or
    when it was edited since: the workflow applied the text as first posted, which is not what is
    read now, and anyone with write access can edit a comment."""
    when = when or ""
    tag = "`%s`" % req
    prev = max((b.get("created_at") or "" for b in mine
                if (b.get("created_at") or "") < when and tag in (b.get("body") or "")), default="")
    found = [(k, owner_command(k.get("body"), req)) for k in cmds if (k.get("created_at") or "") <= when]
    found = [x for x in found if x[1]]
    after = [x for x in found if (x[0].get("created_at") or "") > prev]
    k, cmd = after[0] if after else (found[-1] if found else (None, None))
    return None if k is None or k.get("edited") else cmd


def inbox_requests(comments, bot, owner=""):
    """Requests the agent bot filed on the inbox, newest first, each marked answered or not
    (agent-inbox.sh find_request / answered). Only the bot's own comments count: anyone can paste a
    marker. An answered one also says how (`answer`, as agent-inbox.sh recorded it: approved,
    rejected, seen or acknowledged) and when (`answered_at`, the bot's reply), and a rejected one the
    reason from the owner's /reject (`reason`, text). Only the owner's commands are read for that:
    the inbox workflow applies no one else's (applied_command)."""
    mine = [c for c in comments if (c.get("user") or {}).get("login") == bot]
    by_time = lambda c: c.get("created_at") or ""
    answers = {}  # REQ -> the bot's reply that recorded it: the first one, as agent-inbox.sh answered()
    for c in sorted(mine, key=by_time):
        for req in ANSWER_RE.findall(c.get("body") or ""):
            answers.setdefault(req, c)
    cmds = sorted((c for c in comments if owner and (c.get("user") or {}).get("login") == owner), key=by_time)
    out, seen = [], set()
    for c in mine:
        body = (c.get("body") or "").replace("\r", "")
        first = body.split("\n", 1)[0]
        m = REQ_MARK_RE.fullmatch(first.strip())
        if not m or m.group(1) in seen:
            continue
        seen.add(m.group(1))
        rest = body.split("\n", 1)[1] if "\n" in body else ""
        if rest.lstrip().startswith("### "):  # the `### REQ · role · #N` heading repeats the marker
            rest = rest.lstrip().split("\n", 1)[1] if "\n" in rest.lstrip() else ""
        req, kind, reply = m.group(1), m.group(4), answers.get(m.group(1))
        how = when = reason = None
        if reply:
            when = reply.get("created_at")
            cmd = applied_command(cmds, mine, req, when)
            said = re.search(r"(?m)^- `%s` (%s)\b" % (re.escape(req), "|".join(ANSWER_HOWS)), reply.get("body") or "")
            if said:
                how = said.group(1)
            elif cmd:  # a repository hook's kind writes its own reply line
                how = "rejected" if cmd[0] == "reject" else (
                    "seen" if kind in SEEN_KINDS else "acknowledged" if kind == "untrusted" else "approved")
            if how == "rejected" and cmd and cmd[0] == "reject":
                reason = cmd[1] or None
        out.append({
            "id": req, "role": m.group(2), "issue": int(m.group(3)), "kind": kind,
            "answered": reply is not None, "answer": how, "answered_at": when, "reason": reason,
            "created_at": c.get("created_at"), "url": c.get("html_url"), "body": rest.strip()[:6000],
        })
    out.sort(key=lambda r: r["created_at"] or "", reverse=True)
    return out


def find_inbox(issues, marker, bot, owner):
    """agent-lib.sh inbox_find, without AGENT_INBOX_ISSUE (the caller checks that first): the
    lowest-numbered open issue whose body carries the marker and whose author is the agent bot or
    AGENT_OWNER_LOGIN."""
    ok = {bot} | ({owner} if owner else set())
    hits = [i for i in issues if "pull_request" not in i and marker in (i.get("body") or "")
            and (i.get("user") or {}).get("login") in ok]
    return min(hits, key=lambda i: i["number"]) if hits else None


def merge_gate_lines(log):
    """`#N: …` lines of an Agent merge job log (agent-merge.sh cmd_run's report), by PR, last wins."""
    out = {}
    for line in (log or "").splitlines():
        m = re.match(r"^(?:\S+Z )?#([0-9]+): (.+)$", line.rstrip("\r"))
        if m:
            out[int(m.group(1))] = m.group(2)[:500]
    return out


def waiting_items(d):
    """agent-digest.sh section_waiting, as data: what in this repository waits for a person. A part
    that could not be read is an item of its own (kind "unknown"), as the digest's "Could not …"
    lines are, so an outage never reads as "nothing waits"."""
    items = []
    unknown = lambda text: items.append({"kind": "unknown", "text": text, "url": d["url"]})
    if d.get("inbox_state") == "unknown":
        unknown("Could not tell which issue is the inbox, so its open requests are not listed.")
    if d.get("breakers") is None:
        unknown("Could not read the breaker state on the ledger branch, so a stopped role would not show here.")
    if d.get("issues") is None:
        unknown("Could not list the open issues, so blocked ones are not listed.")
    if d.get("inbox") is not None:
        for r in d["inbox"]["checklist"]:
            items.append({"kind": "request", "text": "%s · %s · #%s · %s" % (r["id"], r["role"], r["issue"], r["summary"]),
                          "url": d["inbox"]["url"]})
    for role, b in sorted((d.get("breakers") or {}).items()):
        if isinstance(b, dict) and b.get("tripped_at") is not None:
            items.append({"kind": "breaker", "text": "The %s is stopped since %s UTC: %s." % (
                role, str(b["tripped_at"])[:16].replace("T", " "), b.get("reason") or "no reason recorded"),
                "url": d["inbox"]["url"] if d.get("inbox") else d["url"]})
    issues = d.get("issues")
    if issues is not None:
        for i in issues["blocked"]:
            items.append({"kind": "blocked", "text": "#%d %s: %s." % (i["number"], i["title"], ", ".join(
                l for l in i["labels"] if l in ("agent:blocked", "agent:needs-human"))), "url": i["url"]})
        for p in d.get("prs") or []:
            stuck = [l for l in p["labels"] if l in ("agent:blocked", "agent:needs-human")]
            if stuck:
                items.append({"kind": "blocked", "text": "PR #%d %s: %s." % (p["number"], p["title"], ", ".join(stuck)),
                              "url": p["url"]})
        if issues["candidate"]:
            items.append({"kind": "candidate", "text": "%d agent:candidate issue(s) to queue (add agent:ready) or close." % len(issues["candidate"]),
                          "url": d["url"] + "/issues?q=is%3Aopen+label%3Aagent%3Acandidate"})
        for i in issues["done_pending_deploy"]:
            items.append({"kind": "deploy", "text": "#%d %s: merged. Close it once the fix is live." % (i["number"], i["title"]),
                          "url": i["url"]})
    return items


# --- reading one repository ---------------------------------------------------------------------------

REPO_Q1 = """query($owner:String!,$name:String!){repository(owner:$owner,name:$name){
nameWithOwner url viewerPermission isArchived defaultBranchRef{name}
policy:object(expression:"HEAD:.github/agents/policy.json"){...on Blob{text isTruncated}}
lock:object(expression:"HEAD:.github/agents/install.lock.json"){...on Blob{text isTruncated}}
""" + "".join('wf_%s:object(expression:"HEAD:.github/workflows/%s"){...on Blob{text isTruncated}}\n' % kv
              for kv in SCHEDULED.items()) + "}}"

REPO_Q2 = """query($owner:String!,$name:String!,$cur:String!,$prev:String!,$breaker:String!,$wfRunner:String!,$wfMain:String!){
repository(owner:$owner,name:$name){
cur:object(expression:$cur){...on Blob{text isTruncated}}
prev:object(expression:$prev){...on Blob{text isTruncated}}
breaker:object(expression:$breaker){...on Blob{text isTruncated}}
wfRunner:object(expression:$wfRunner){oid}
wfMain:object(expression:$wfMain){oid}}}"""


def blob_text(repo, blob, ref, path):
    """A GraphQL blob's text; the REST raw contents when GraphQL truncated it; None when absent."""
    if blob is None:
        return None
    if not blob.get("isTruncated"):
        return blob.get("text") or ""
    try:
        return gh(["api", "-H", "Accept: application/vnd.github.raw",
                   "repos/%s/contents/%s?ref=%s" % (repo, path, urllib.parse.quote(ref, safe=""))])
    except GhError as e:
        if e.not_found:
            return None
        raise


def item_issue(i):
    labels = [l.get("name") for l in i.get("labels") or [] if isinstance(l, dict)]
    pri = next((l[len("priority: "):] for l in labels if l and l.startswith("priority: ")), None)
    return {"number": i["number"], "title": i.get("title") or "", "url": i.get("html_url"), "labels": labels,
            "priority": pri, "created_at": i.get("created_at"), "updated_at": i.get("updated_at")}


def read_repo(repo):
    owner, name = repo.split("/", 1)
    d = {"repo": repo, "url": "https://github.com/" + repo, "errors": [], "unreadable": [], "fetched_at": iso(now_utc())}

    def fail(part, text, e=None):
        """An entry under errors; for a failed gh read also one under unreadable, with its cause."""
        d["errors"].append(text)
        if isinstance(e, GhError):
            d["unreadable"].append(dict(cause_of(e), part=part, error=text))
    now = now_utc()
    since = iso(now - timedelta(days=7))
    today = now.strftime("%Y-%m-%d")

    # 1. The repository, its policy and the installed version.
    try:
        r = (graphql(REPO_Q1, owner=owner, name=name) or {}).get("repository")
    except GhError as e:
        fail("repository", "repository: %s" % e, e)
        r = None
    if not r:
        if not d["errors"]:  # GitHub answered, with no repository: what it says for both
            d["errors"].append("repository: not found, or your gh login cannot see it")
            d["unreadable"].append({"cause": "not_found", "part": "repository", "error": d["errors"][-1]})
        # Nothing else can be read either: everything that could wait for you is unknown.
        d["waiting"] = [{"kind": "unknown", "text": "Could not read this repository, so nothing in it is listed.", "url": d["url"]}]
        return d
    d["url"] = r.get("url") or d["url"]
    d["viewer_permission"] = r.get("viewerPermission")
    d["archived"] = bool(r.get("isArchived"))
    default = (r.get("defaultBranchRef") or {}).get("name") or "main"
    d["default_branch"] = default
    policy, policy_ok = {}, False
    try:
        text = blob_text(repo, r.get("policy"), default, POLICY_PATH)
        if text is None:
            raise ValueError("not on %s" % default)
        policy = json.loads(text)
        if not isinstance(policy, dict):
            raise ValueError("not an object")
        policy_ok = True
    except (GhError, ValueError) as e:
        fail("policy.json", "policy.json: %s; the defaults are assumed, and the inbox is not looked for" % e, e)
        policy = {}
    try:
        lock = json.loads(blob_text(repo, r.get("lock"), default, LOCK_PATH) or "null")
        d["version"] = lock.get("version") if isinstance(lock, dict) else None
    except (GhError, ValueError) as e:
        fail("install.lock.json", "install.lock.json: %s" % e, e)
        d["version"] = None
    if r.get("lock") is None:
        d["errors"].append("no %s on %s: Gatehand is not installed here" % (LOCK_PATH, default))
    d["policy_ok"] = policy_ok
    bot = policy.get("botLogin") or "gatehand[bot]"
    roles = policy.get("roles") if isinstance(policy.get("roles"), dict) else {}
    ledger = policy.get("ledgerBranch") or "agent-ledger"
    runner = policy.get("runnerRef") or "agent-runner"
    d["policy"] = {
        "botLogin": bot, "baseBranch": policy.get("baseBranch") or default, "ledgerBranch": ledger,
        "runnerRef": runner, "inboxMarker": policy.get("inboxMarker") or "<!-- agent-inbox -->",
        "reviewMarker": policy.get("reviewMarker") or "<!-- verify-pr-review -->",
        "branchTypes": policy.get("branchTypes") if isinstance(policy.get("branchTypes"), list) else None,
        # A limit policy.json does not set is null, never a default.
        "roles": {k: {x: v.get(x) for x in ROLE_LIMITS} for k, v in roles.items() if isinstance(v, dict)},
        "requiredChecks": policy.get("requiredChecks") if isinstance(policy.get("requiredChecks"), list) else None,
    }

    # Schedules, from the workflow files on the default branch, in UTC as GitHub runs them: null for
    # a workflow with no schedule (or not installed: triage is optional); "unknown", and said so,
    # for one that cannot be read.
    d["schedules"] = {}
    for key, f in SCHEDULED.items():
        path = ".github/workflows/" + f
        try:
            blob = r.get("wf_" + key)
            # GraphQL gives no text for a binary blob, and {} for a tree: unreadable, not empty.
            if blob is not None and not blob.get("isTruncated") and not isinstance(blob.get("text"), str):
                raise ValueError("not a text file")
            text = blob_text(repo, blob, default, path)
            crons = workflow_crons(text) if text is not None else []
        except (GhError, ValueError) as e:
            d["errors"].append("%s: %s; its schedule is unknown" % (path, e))
            d["schedules"][key] = "unknown"
            continue
        if not crons:
            d["schedules"][key] = None
            continue
        nexts = []
        for c in crons:
            try:
                t = next_cron_run(c, now)
                if t is None:
                    raise ValueError("%r matches no day in the next %d years" % (c, CRON_SEARCH_DAYS // 366))
                nexts.append(t)
            except ValueError as e:
                d["errors"].append("%s: cron %s; its next run is unknown" % (path, e))
                nexts = None
                break
        d["schedules"][key] = {"cron": crons, "next_run": iso(min(nexts)) if nexts else None}

    # 2. The ledger (this month and last, enough for seven days), the breaker, the runner ref.
    months = sorted({now.strftime("%Y-%m"), (now - timedelta(days=7)).strftime("%Y-%m")})
    try:
        q = (graphql(REPO_Q2, owner=owner, name=name,
                     cur="%s:runs/%s.jsonl" % (ledger, months[-1]), prev="%s:runs/%s.jsonl" % (ledger, months[0]),
                     breaker="%s:state/breaker.json" % ledger,
                     wfRunner="%s:.github/workflows/agent-coder.yml" % runner,
                     wfMain="%s:.github/workflows/agent-coder.yml" % default) or {}).get("repository") or {}
    except GhError as e:
        fail("ledger", "ledger: %s" % e, e)
        q = None
    d["runs"] = d["stats"] = d["breakers"] = d["runner_ref"] = None
    if q is not None:
        try:
            text = ""
            for key, month in (("prev", months[0]), ("cur", months[-1])) if len(months) > 1 else (("cur", months[0]),):
                text += (blob_text(repo, q.get(key), ledger, "runs/%s.jsonl" % month) or "") + "\n"
            rows = parse_ledger(text, since)
            rows.sort(key=lambda x: str(x.get("started_at") or x.get("ended_at") or ""), reverse=True)
            d["runs"] = rows
            d["stats"] = role_stats(rows, roles, today)
        except GhError as e:
            fail("ledger runs", "ledger runs: %s" % e, e)
        try:  # read apart from the runs, as the digest does: one unreadable file costs only its own part
            btext = blob_text(repo, q.get("breaker"), ledger, "state/breaker.json")
            b = json.loads(btext) if btext and btext.strip() else {}
            if not isinstance(b, dict):
                raise ValueError("not an object")
            d["breakers"] = b
        except (GhError, ValueError) as e:
            fail("ledger breaker.json", "ledger breaker.json: %s" % e, e)
        wr, wm = q.get("wfRunner"), q.get("wfMain")
        d["runner_ref"] = "missing" if wr is None else ("ok" if wm and wr.get("oid") == wm.get("oid") else "stale")

    # 3. Repository variables: readable with write access on most repos; unknown, not "off", when not.
    try:
        v = gh_json(["api", "repos/%s/actions/variables?per_page=100" % repo]) or {}
        have = {x.get("name"): x.get("value") for x in v.get("variables") or []}
        d["vars"] = {k: have.get(k) for k in VARIABLES}
    except GhError as e:
        d["vars"] = None
        fail("variables", "variables: %s" % ("your login cannot read this repository's Actions variables"
                                             if e.cause in ("no_access", "not_found") else e), e)
    owner_login = (d["vars"] or {}).get("AGENT_OWNER_LOGIN") or ""
    d["owner_login"] = owner_login if d["vars"] is not None else None

    # 4. Open issues and PRs (one REST list: the issues endpoint carries PRs too), and the inbox.
    try:
        items, truncated = rest_pages("repos/%s/issues?state=open" % repo, MAX_ISSUE_PAGES)
        if truncated:
            d["errors"].append("issues: more than %d open, only the newest are counted" % (MAX_ISSUE_PAGES * 100))
        issues = [i for i in items if "pull_request" not in i]
        has = lambda i, l: any((x or {}).get("name") == l for x in i.get("labels") or [])
        cat = {
            "ready": [i for i in issues if has(i, "agent:ready")],
            "in_progress": [i for i in issues if has(i, "agent:in-progress")],
            "pr_open": [i for i in issues if has(i, "agent:pr-open")],
            "blocked": [i for i in issues if has(i, "agent:blocked") or has(i, "agent:needs-human")],
            "candidate": [i for i in issues if has(i, "agent:candidate")],
            "done_pending_deploy": [i for i in issues if has(i, "agent:done-pending-deploy")],
            "hold": [i for i in issues if has(i, "agent:hold")],
        }
        d["issues"] = {k: sorted((item_issue(i) for i in v), key=lambda x: x["number"]) for k, v in cat.items()}
        d["issues"]["ready"].sort(key=lambda x: (PRIORITY_ORDER.get(x["priority"], 4), x["number"]))
        d["prs"] = sorted((item_issue(i) for i in items if "pull_request" in i and has(i, "agent:pr")),
                          key=lambda x: x["number"])
        # Which issue is the inbox depends on AGENT_INBOX_ISSUE, AGENT_OWNER_LOGIN and the bot's login:
        # without the variables or the policy, any answer would be a guess, so it is "unknown".
        inbox = None
        if d["vars"] is None or not policy_ok:
            d["inbox_state"] = "unknown"
            d["errors"].append("inbox: cannot tell which issue it is without %s" % (
                "the repository variables (AGENT_INBOX_ISSUE, AGENT_OWNER_LOGIN)" if d["vars"] is None else "policy.json's botLogin"))
        else:
            want = d["vars"].get("AGENT_INBOX_ISSUE") or ""
            if want.isdigit():  # the repo variable is trusted outright (agent-lib.sh inbox_find)
                inbox = next((i for i in issues if i["number"] == int(want)), None)
                if inbox is None:
                    inbox = gh_or_404(["api", "repos/%s/issues/%s" % (repo, want)])
            else:
                inbox = find_inbox(issues, d["policy"]["inboxMarker"], bot, owner_login)
            d["inbox_state"] = "ok" if inbox else "none"
            if not inbox:
                d["errors"].append("inbox: no open inbox issue found")
        d["inbox"] = None if not inbox else {
            "number": inbox["number"], "url": inbox.get("html_url"), "checklist": inbox_checklist(inbox.get("body")),
        }
    except GhError as e:
        fail("issues", "issues: %s" % e, e)
        d["issues"] = d["prs"] = d["inbox"] = None
        d["inbox_state"] = "unknown"

    # 5. Gatehand's Actions runs: what is running now (asked by status, so a long coder run is not lost
    # behind the many short runs every CI completion starts), and the latest finished ones.
    def mine(status, n):
        runs = (gh_json(["api", "repos/%s/actions/runs?status=%s&per_page=%d" % (repo, status, n)]) or {}).get("workflow_runs") or []
        return [{
            "id": x.get("id"), "name": x.get("display_title") or x.get("name"), "agent": WORKFLOWS[x.get("path")],
            "status": x.get("status"), "conclusion": x.get("conclusion"), "event": x.get("event"),
            "url": x.get("html_url"), "created_at": x.get("created_at"), "updated_at": x.get("updated_at"),
        } for x in runs if isinstance(x, dict) and x.get("path") in WORKFLOWS]
    try:
        # Every state agent-state.sh counts as active: a dispatch waiting behind its concurrency group
        # is "pending", not "queued".
        active = [x for st in ("in_progress", "queued", "pending", "waiting", "requested") for x in mine(st, 100)]
        d["active_runs"] = sorted({x["id"]: x for x in active}.values(), key=lambda x: x["created_at"] or "", reverse=True)
        d["recent_runs"] = [x for x in mine("completed", 50) if x["conclusion"] != "skipped"][:15]
    except GhError as e:
        fail("runs", "runs: %s" % e, e)
        d["active_runs"] = d["recent_runs"] = None
    # The coder's slots: how many runs may go at once, and which slots the dispatched runs going hold
    # (agent-lib.sh coder_active_runs). A run whose title names no slot holds a runner but no slot.
    d["coder_slots"] = None
    if d["active_runs"] is not None:
        coder = [x for x in d["active_runs"] if x["agent"] == "coder" and x["event"] == "workflow_dispatch"]
        held = sorted({int(m.group(1)) for m in (SLOT_RE.search(x["name"] or "") for x in coder) if m})
        d["coder_slots"] = {"parallelism": coder_parallelism(d), "busy": held, "runs": len(coder)}

    d["waiting"] = waiting_items(d)
    return d


INBOX_Q = """query($owner:String!,$name:String!,$number:Int!,$cursor:String){repository(owner:$owner,name:$name){
issue(number:$number){comments(last:100,before:$cursor){pageInfo{hasPreviousPage startCursor}
nodes{author{__typename login} body createdAt lastEditedAt url}}}}}"""
MAX_INBOX_PAGES = 10


AWAIT_SECONDS = 600


def read_inbox(repo, number, bot, owner_login=""):
    """The inbox's requests, from its newest comments back (a long-lived inbox has thousands; the
    newest are the ones that matter, and an answer always comes after its request). Also whether a
    command of the owner's is still waiting for the inbox workflow: the bot replies to every comment
    that carries commands, so an owner's command newer than the bot's last comment (and under ten
    minutes old: a workflow that never ran must not block forever) is not applied yet."""
    owner, name = repo.split("/", 1)
    comments, cursor, truncated = [], None, False
    for page in range(MAX_INBOX_PAGES):
        kw = {"cursor": cursor} if cursor else {}
        c = ((((graphql(INBOX_Q, owner=owner, name=name, number=number, **kw) or {}).get("repository") or {})
              .get("issue") or {}).get("comments") or {})
        for n in c.get("nodes") or []:
            a = (n or {}).get("author") or {}
            # GraphQL spells an App's login without "[bot]", and a person could own that bare name;
            # only a Bot author gets the suffix, so the comparison below is the REST one.
            login = (a.get("login") or "") + ("[bot]" if a.get("__typename") == "Bot" else "")
            comments.append({"user": {"login": login}, "body": n.get("body"), "created_at": n.get("createdAt"),
                             "html_url": n.get("url"), "edited": bool(n.get("lastEditedAt"))})
        info = c.get("pageInfo") or {}
        if not info.get("hasPreviousPage"):
            break
        cursor = info.get("startCursor")
        truncated = page == MAX_INBOX_PAGES - 1
    requests = inbox_requests(comments, bot, owner_login)
    # The bot's last REPLY: its request comments (the merge gate, the fixer, the coder file them at
    # any time) say nothing about whether the owner's command has been applied.
    last_bot = max((c["created_at"] or "" for c in comments if c["user"]["login"] == bot
                    and not REQ_MARK_RE.fullmatch(((c["body"] or "").replace("\r", "").split("\n", 1)[0]).strip())), default="")
    floor = iso(now_utc() - timedelta(seconds=AWAIT_SECONDS))
    waiting = [c for c in comments if owner_login and c["user"]["login"] == owner_login
               and (c["created_at"] or "") > max(last_bot, floor) and (c["body"] or "").startswith("/")]  # as agent-inbox.yml tests it
    pending = {m for c in waiting for m in re.findall(r"(?m)^/(?:approve|reject)[ \t]+(REQ-[0-9]{8}-[0-9a-f]{4})", c["body"] or "")}
    for r in requests:
        r["pending"] = r["id"] in pending and not r["answered"]
    return {"requests": requests, "truncated": truncated, "awaiting_reply": bool(waiting)}


# No body: a comment's text never reaches the dashboard, only who wrote it and when.
ISSUE_COMMENTS_Q = """query($owner:String!,$name:String!,$number:Int!,$cursor:String){repository(owner:$owner,name:$name){
issue(number:$number){comments(last:100,before:$cursor){pageInfo{hasPreviousPage startCursor}
nodes{author{__typename login} createdAt}}}}}"""
MAX_ISSUE_COMMENT_PAGES = 3
ANSWERABLE = ("blocked", "failed")  # the kinds whose answer is a comment on the issue itself
LOGIN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$")  # a person's login, an EMU's `name_short` too


def has_write(repo, login, cache, fresh=False):
    """agent-lib.sh actor_trusted, without the bot: write access or more, never author_association
    (COLLABORATOR and MEMBER include read-only and triage accounts). A 404 is no; any other failure
    raises, so an outage never reads as "not a writer"."""
    if not LOGIN_RE.fullmatch(login or ""):  # an App ("x[bot]") or a deleted account: never a collaborator
        return False
    got = cache.get("perm:%s:%s" % (repo, login.lower()), lambda: gh_or_404(
        ["api", "repos/%s/collaborators/%s/permission" % (repo, login)]), fresh, ttl=600)
    return (got or {}).get("permission") in ("admin", "maintain", "write")


def read_writer_comment(repo, req, bot, cache, fresh=False):
    """For an open blocked or failed request: who with write access last commented on its issue after
    the request was filed, and when ({login, at}), or None. The newest comments first, back to the
    request, at most MAX_ISSUE_COMMENT_PAGES pages; past that, and with no writer among them, the
    answer is not known and writer_comment is left out. The agent bot's own comments do not count.
    On Refresh (fresh) each commenter's access is looked up again, once per read."""
    owner, name = repo.split("/", 1)
    since = req.get("created_at") or ""
    out = {"id": req["id"], "issue": req["issue"]}
    if not since:
        return out  # when the request was filed is not known: neither is what came after it
    cursor, writer = None, {}
    for _ in range(MAX_ISSUE_COMMENT_PAGES):
        kw = {"cursor": cursor} if cursor else {}
        c = ((((graphql(ISSUE_COMMENTS_Q, owner=owner, name=name, number=req["issue"], **kw) or {}).get("repository") or {})
              .get("issue") or {}).get("comments") or {})
        nodes = [n for n in c.get("nodes") or [] if n]
        for n in sorted(nodes, key=lambda n: n.get("createdAt") or "", reverse=True):
            at = n.get("createdAt") or ""
            if at <= since:
                out["writer_comment"] = None
                return out
            a = n.get("author") or {}
            login = (a.get("login") or "") + ("[bot]" if a.get("__typename") == "Bot" else "")
            if login and login != bot and login not in writer:
                writer[login] = has_write(repo, login, cache, fresh)
            if writer.get(login):
                out["writer_comment"] = {"login": login, "at": at}
                return out
        info = c.get("pageInfo") or {}
        if not info.get("hasPreviousPage"):
            out["writer_comment"] = None
            return out
        cursor = info.get("startCursor")
    return out  # more comments since the request than were read, none of them a writer's: unknown


ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")


def job_log(repo, job_id):
    """A job's log as plain text. gh refuses to print a log with terminal escapes unless told to; this
    output never reaches a terminal, and the escapes are stripped before anything reads it."""
    args = ["api", "repos/%s/actions/jobs/%d/logs" % (repo, job_id)]
    try:
        out = gh(args[:1] + ["--allow-escape-sequences"] + args[1:])
    except GhError as e:
        if "unknown flag" not in str(e):  # a gh older than the flag never refuses either
            raise
        out = gh(args)
    return ANSI_RE.sub("", out)


GATE_RUNS = 3


def read_gate(repo):
    """The merge gate's last word on each PR: the `#N: …` lines of the newest Agent merge runs that
    ran, newest first. Most runs are skipped (the workflow starts on every CI and review run), and a
    run dispatched for one PR reports only that PR, so the hourly scheduled runs are asked for too
    and up to GATE_RUNS runs are read; a PR's newest line wins."""
    base = "repos/%s/actions/workflows/agent-merge.yml/runs?status=completed" % repo
    runs = {}
    for q in ("&per_page=30", "&event=schedule&per_page=5"):
        for r in (gh_json(["api", base + q]) or {}).get("workflow_runs") or []:
            if isinstance(r, dict) and r.get("conclusion") in ("success", "failure"):
                runs[r["id"]] = r
    ran = sorted(runs.values(), key=lambda r: r.get("created_at") or "", reverse=True)[:GATE_RUNS]
    if not ran:
        return {"run": None, "prs": {}, "note": "no Agent merge run that ran among the newest 30, nor a scheduled one"}
    lines = {}
    for run in ran:
        jobs = (gh_json(["api", "repos/%s/actions/runs/%d/jobs" % (repo, run["id"])]) or {}).get("jobs") or []
        for j in jobs:
            if j.get("conclusion") not in ("success", "failure"):
                continue
            try:
                for pr, line in merge_gate_lines(job_log(repo, j["id"])).items():
                    lines.setdefault(pr, {"text": line, "url": run.get("html_url"), "at": run.get("created_at")})
            except GhError as e:
                if not e.not_found:  # an expired log reads as no report, anything else is an error
                    raise
    run = ran[0]
    return {"run": {"id": run["id"], "url": run.get("html_url"), "created_at": run.get("created_at"),
                    "conclusion": run.get("conclusion")}, "prs": {str(k): v for k, v in lines.items()}}


# --- actions: writes, as the signed-in user ----------------------------------------------------------
#
# Every action is something the user could do by hand on GitHub, done with their own gh login, so
# every guard the agents apply to a person applies unchanged. The checks below only refuse early,
# with a reason, what the agents would ignore anyway (a command by someone other than
# AGENT_OWNER_LOGIN, a label by someone without write access), and what this page should never send.

REQ_ID_RE = re.compile(r"REQ-[0-9]{8}-[0-9a-f]{4}")
INBOX_LITERAL = "<!-- agent-inbox -->"  # agent-inbox.yml checks this literal, not policy.inboxMarker
WRITERS = ("WRITE", "MAINTAIN", "ADMIN")
# (op, label) -> what it may be put on or taken off: "issue", "pr" or both.
LABEL_ACTIONS = {
    # No ("add", "agent:ready"): that label vouches for the issue's text as it stands (the agents trust
    # everything written before a writer applied it), and this page does not show that text. Queueing
    # stays on GitHub, next to the text.
    ("remove", "agent:ready"): {"issue"},
    ("add", "agent:hold"): {"issue", "pr"},     # agents never touch it
    ("remove", "agent:hold"): {"issue", "pr"},
    ("remove", "agent:blocked"): {"pr"},        # a person fixed the PR: back to the merge gate
    ("remove", "agent:needs-human"): {"pr"},
}
STUCK_LABELS = ("agent:blocked", "agent:needs-human")  # what a hand-back takes off


def one_line(s, n):
    """A reason as agent-inbox.sh takes it: one line of printable text, at most n characters."""
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", str(s or "")).strip()
    return s[:n].rstrip()


def inbox_command_line(cmd, body, roles):
    """The one command line to post, in exactly the grammar agent-inbox.sh parse_commands accepts;
    ApiError for anything else."""
    if cmd in ("approve", "reject"):
        req = body.get("req")
        if not isinstance(req, str) or not REQ_ID_RE.fullmatch(req):
            raise ApiError(400, "req must be REQ-YYYYMMDD-xxxx")
        if cmd == "approve":
            return "/approve %s" % req
        reason = one_line(body.get("reason"), 300)
        return ("/reject %s %s" % (req, reason)).rstrip()
    if cmd == "rerun":
        n = body.get("issue")
        if not isinstance(n, int) or isinstance(n, bool) or n <= 0:
            raise ApiError(400, "issue must be a positive number")
        return "/rerun coder #%d" % n
    if cmd in ("pause", "resume"):
        role = body.get("role")
        if role not in roles:
            raise ApiError(400, "role must be one of the policy.json roles: %s" % (", ".join(sorted(roles)) or "none"))
        return "/%s %s" % (cmd, role)
    raise ApiError(400, "command must be approve, reject, rerun, pause or resume")


INBOX_LOCKS = {}
INBOX_LOCKS_GUARD = threading.Lock()


def do_inbox_command(repo, d, viewer, body):
    """Post one inbox command as the viewer, after the checks agent-inbox.yml and agent-inbox.sh make.
    One at a time per repository, from the read to the post: two clicks (or two tabs) must not both
    find no command waiting and both post."""
    with INBOX_LOCKS_GUARD:
        lock = INBOX_LOCKS.setdefault(repo.lower(), threading.Lock())
    with lock:
        return _do_inbox_command(repo, d, viewer, body)


def _do_inbox_command(repo, d, viewer, body):
    if d.get("vars") is None:
        raise ApiError(409, "cannot read this repository's variables, so cannot tell who may answer")
    owner = d["vars"].get("AGENT_OWNER_LOGIN") or ""
    if not owner:
        raise ApiError(409, "AGENT_OWNER_LOGIN is not set in %s: nobody's commands are applied" % repo)
    if viewer != owner:  # exact: agent-inbox.sh compares case-sensitively
        raise ApiError(403, "only %s (AGENT_OWNER_LOGIN) can answer in %s; you are %s" % (owner, repo, viewer))
    if not d.get("policy_ok"):
        raise ApiError(409, "cannot read policy.json in %s" % repo)
    if not d.get("inbox"):
        raise ApiError(409, "no inbox issue found in %s" % repo)
    line = inbox_command_line(body.get("command"), body, set(d["policy"]["roles"]))
    number = d["inbox"]["number"]
    # The issue as the workflow will see it: open, an issue, the literal marker, opened by the bot or the owner.
    issue = gh_json(["api", "repos/%s/issues/%d" % (repo, number)]) or {}
    if issue.get("state") != "open" or "pull_request" in issue:
        raise ApiError(409, "#%d is not an open issue" % number)
    if INBOX_LITERAL not in (issue.get("body") or ""):
        raise ApiError(409, "#%d does not carry %s, so the inbox workflow would not run" % (number, INBOX_LITERAL))
    if (issue.get("user") or {}).get("login") not in (d["policy"]["botLogin"], owner):
        raise ApiError(409, "#%d was not opened by the agent bot or %s, so the inbox workflow would not run" % (number, owner))
    got = read_inbox(repo, number, d["policy"]["botLogin"], owner)
    if got["awaiting_reply"]:
        # Two inbox runs at once each read the bot's comments before either replies, so both would
        # apply: an Approve sent twice, or an Approve and a Reject, would both happen.
        raise ApiError(409, "your last command on #%d has no answer from the Agent inbox workflow yet; wait for it" % number)
    if body.get("command") in ("approve", "reject"):
        reqs = got["requests"]
        r = next((x for x in reqs if x["id"] == body["req"]), None)
        if r is None:
            raise ApiError(404, "%s is not a request the agent made in #%d" % (body["req"], number))
        if r["answered"]:
            raise ApiError(409, "%s is already answered" % body["req"])
    if body.get("command") == "rerun":
        rerun_refusal(repo, body["issue"], got["requests"])
    out = gh_json(["api", "repos/%s/issues/%d/comments" % (repo, number), "--input", "-"],
                  stdin=json.dumps({"body": line})) or {}
    return {"posted": line, "url": out.get("html_url"), "inbox": number}


def rerun_refusal(repo, n, requests):
    """A rerun names no request, so nothing else stops a second one from a page not yet refreshed:
    the issue's labels, read afresh, must still say it is blocked and not taken."""
    item = gh_json(["api", "repos/%s/issues/%d" % (repo, n)]) or {}
    if "pull_request" in item:
        raise ApiError(409, "#%d is a PR; the coder reruns issues" % n)
    if item.get("state") != "open":
        raise ApiError(409, "#%d is not open" % n)
    labels = {(l or {}).get("name") for l in item.get("labels") or []}
    if "agent:in-progress" in labels:
        raise ApiError(409, "#%d is agent:in-progress: the coder is already on it" % n)
    if "agent:pr-open" in labels:
        raise ApiError(409, "#%d is agent:pr-open: the coder already opened a PR for it" % n)
    # agent:needs-human too: the page lists it as blocked, and /rerun takes both labels off.
    if not labels & {"agent:blocked", "agent:needs-human"}:
        raise ApiError(409, "#%d is no longer blocked (a rerun or a person got there first): refresh the page" % n)
    r = next((x for x in requests if x["kind"] == "untrusted" and x["issue"] == n and not x["answered"]), None)
    if r:
        raise ApiError(409, "#%d has an open untrusted request (%s): re-apply agent:ready on GitHub and "
                       "Acknowledge it first; a rerun before that would be refused" % (n, r["id"]))


def label_target(repo, d, body):
    """The checks a label change passes before it is made: (op, label, number, the issue or PR)."""
    if d.get("viewer_permission") not in WRITERS:
        raise ApiError(403, "labels count only from people with write access to %s; you have %s"
                       % (repo, str(d.get("viewer_permission") or "unknown").lower()))
    op, label, n = body.get("op"), body.get("label"), body.get("number")
    where = LABEL_ACTIONS.get((op, label))
    if where is None:
        raise ApiError(400, "not a label change this page makes: %s %s" % (op, label))
    if not isinstance(n, int) or isinstance(n, bool) or n <= 0:
        raise ApiError(400, "number must be a positive number")
    # The inbox is not work for the agents (held or unqueued, it means nothing; queued, the coder would
    # take it). While it cannot be told which issue the inbox is, no issue can be ruled out.
    if d.get("inbox_state") == "unknown":
        raise ApiError(409, "cannot tell which issue is the inbox in %s, so no label is changed" % repo)
    if d.get("inbox") and d["inbox"]["number"] == n:
        raise ApiError(409, "#%d is the agent inbox" % n)
    item = gh_json(["api", "repos/%s/issues/%d" % (repo, n)]) or {}
    kind = "pr" if "pull_request" in item else "issue"
    if item.get("state") != "open":
        raise ApiError(409, "#%d is not open" % n)
    if kind not in where:
        raise ApiError(400, "%s %s is for %s only, and #%d is %s" % (
            op, label, " or ".join("a PR" if w == "pr" else "an issue" for w in sorted(where)), n, "a PR" if kind == "pr" else "an issue"))
    return op, label, n, item


def do_label(repo, d, body):
    """Add or take off one agent label as the viewer, who must have write access (a label by anyone
    else is ignored by the agents)."""
    op, label, n, _ = label_target(repo, d, body)
    if op == "add":
        gh_json(["api", "repos/%s/issues/%d/labels" % (repo, n), "--input", "-"], stdin=json.dumps({"labels": [label]}))
    else:
        try:
            gh(["api", "-X", "DELETE", "repos/%s/issues/%d/labels/%s" % (repo, n, urllib.parse.quote(label, safe=""))])
        except GhError as e:
            if not e.not_found:  # not there: already off
                raise
    return {"done": "%s %s %s #%d" % ("added" if op == "add" else "removed", label, "on" if op == "add" else "from", n)}


def preview_label(repo, d, body):
    """What the page's confirm says before a label change, read and nothing written. For a hand-back
    (a stuck label off a PR): whether the PR's head moved since it was blocked. No confirm token: the
    label change itself is made as before, checked again on fresh state."""
    op, label, n, item = label_target(repo, d, body)
    head = None
    if op == "remove" and label in STUCK_LABELS:  # LABEL_ACTIONS allows these on a PR only
        head = head_since_stuck(repo, n, [l for l in STUCK_LABELS if l in pr_labels(item)])
    return {"summary": "%s %s %s #%d" % ("put" if op == "add" else "take", label, "on" if op == "add" else "off", n),
            "head": head}


def gh_time(s):
    """A GitHub timestamp (2026-11-14T10:00:00Z, or with an offset) in UTC; None if it is not one."""
    try:
        t = datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except ValueError:
        return None
    return t.astimezone(timezone.utc) if t.tzinfo else None


def head_since_stuck(repo, n, stuck):
    """Whether PR #n's head commit is newer than the last time one of the stuck labels still on it was
    put on. Handing back a head nobody touched blocks it again (CI still red, the fixer out of tries,
    the base still not merged in), unless that was fixed another way, so the answer is a warning, never a refusal. The commit's
    committer date stands for when it was pushed: GitHub records no time for a plain push.
    {"moved": true, false or null (cannot tell), "text": the line the confirm shows}."""
    def unknown(why):
        return {"moved": None, "text": "cannot tell whether PR #%d's head moved since it was blocked: %s" % (n, why)}
    if not stuck:
        return unknown("it carries neither %s" % " nor ".join(STUCK_LABELS))
    try:
        events, more = rest_pages("repos/%s/issues/%d/events" % (repo, n), 10)
        sha = ((gh_json(["api", "repos/%s/pulls/%d" % (repo, n)]) or {}).get("head") or {}).get("sha") or ""
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            return unknown("its head could not be read")
        commit = gh_json(["api", "repos/%s/git/commits/%s" % (repo, sha)]) or {}  # without the diff
    except GhError as e:
        return unknown(str(e))
    if more:
        return unknown("it has more than 1,000 events, so the newest label may not be among those read")
    put = [(gh_time(e.get("created_at")), (e.get("label") or {}).get("name")) for e in events
           if isinstance(e, dict) and e.get("event") == "labeled" and (e.get("label") or {}).get("name") in stuck]
    if not put or any(t is None for t, _ in put):
        return unknown("no readable record of when %s was put on" % " or ".join(stuck))
    at, name = max(put)
    committed = gh_time((commit.get("committer") or {}).get("date"))
    if committed is None:
        return unknown("the date of its head commit %s could not be read" % sha[:9])
    if committed > at:
        return {"moved": True, "text": "the head moved: %s was committed %s, after %s was put on %s"
                % (sha[:9], iso(committed), name, iso(at))}
    return {"moved": False, "text": "the head has not moved: %s was committed %s, before %s was put on %s. Handed back "
            "as it is, it is blocked again, unless what stopped it was fixed another way" % (sha[:9], iso(committed), name, iso(at))}


# --- actions with a preview: runs, verdicts, switches ------------------------------------------------
#
# These change what the agents do next: start or stop a run, give the merge gate a verdict, turn the
# agents or auto-merge on or off. So the page asks for a preview first (the exact GitHub calls, the
# comment, what to expect) and gets a one-time confirm token. The action is done only if, planned
# again from fresh state, it is exactly what was previewed: a PR whose head moved, a variable someone
# changed, a run that ended or a waiting run that appeared all refuse, and the page previews again.

CONFIRM_TTL = 300
NOTE_MAX = 2000
FIXER_SOURCE = "comment-<the id of the review comment above>"  # filled in once the comment is posted
SWITCHES = {
    "AGENTS_ENABLED": {
        "true": "the agents run again: the coder on its schedule, the fixer, the merge gate, the sweep and triage",
        "false": "the coder, fixer, merge gate, sweep and triage skip their runs from now on; runs already going finish. "
                 "The inbox, the Claude review of new PRs, the PR guard and the digest still run",
    },
    "AGENT_AUTO_MERGE": {
        "true": "the merge gate merges an agent PR once CI, the review and every rule agree",
        "false": "the merge gate goes back to a dry run: it reports what it would merge and merges nothing",
    },
}
DISPATCH_FILES = {"coder": "agent-coder.yml", "review": "claude-code-review.yml", "merge": "agent-merge.yml",
                  "fixer": "agent-fixup.yml"}
WAITING_STATES = ("queued", "pending", "waiting", "requested")


def need_writer(repo, d, what):
    if d.get("viewer_permission") not in WRITERS:
        raise ApiError(403, "%s needs write access to %s; you have %s"
                       % (what, repo, str(d.get("viewer_permission") or "unknown").lower()))


def pos_int(v, what):
    if not isinstance(v, int) or isinstance(v, bool) or v <= 0:
        raise ApiError(400, "%s must be a positive number" % what)
    return v


def call(method, path, body=None):
    return {"method": method, "path": path, "body": body}


def dispatch_call(repo, wf, ref, inputs):
    body = {"ref": ref}
    if inputs:
        body["inputs"] = inputs
    return call("POST", "repos/%s/actions/workflows/%s/dispatches" % (repo, DISPATCH_FILES[wf]), body)


def agents_on(d, what):
    """Refuse what the workflow would skip: every agent workflow but the inbox and the review runs only
    with AGENTS_ENABLED exactly true."""
    if d.get("vars") is None:
        raise ApiError(409, "cannot read AGENTS_ENABLED, so cannot tell whether %s would run" % what)
    if d["vars"].get("AGENTS_ENABLED") != "true":
        raise ApiError(409, "the agents are off (AGENTS_ENABLED is not true), so %s would be skipped: turn them on first" % what)


def runner_ok(d, what):
    """The coder and the fixer refuse a run unless the runner ref carries main's workflow
    (agent-state.sh ref_state)."""
    if not d.get("policy_ok"):
        raise ApiError(409, "cannot read policy.json, so the runner ref is unknown")
    if d["policy"]["runnerRef"] == (d.get("default_branch") or "main"):
        raise ApiError(409, "%s would refuse to run: policy.runnerRef is the default branch" % what)
    state = d.get("runner_ref")
    if state != "ok":
        raise ApiError(409, "%s would refuse to run: %s" % (what, {
            "stale": "%s is behind main; fast-forward it" % d["policy"]["runnerRef"],
            "missing": "there is no %s branch" % d["policy"]["runnerRef"],
        }.get(state, "cannot tell whether %s is current" % d["policy"]["runnerRef"])))


def open_pr(repo, n):
    pr = gh_or_404(["api", "repos/%s/pulls/%d" % (repo, n)])
    if not pr:
        raise ApiError(404, "#%d is not a PR in %s" % (n, repo))
    if pr.get("state") != "open":
        raise ApiError(409, "PR #%d is not open" % n)
    return pr


def pr_labels(pr):
    return {(l or {}).get("name") for l in pr.get("labels") or []}


def coder_parallelism(d):
    n = ((d.get("policy") or {}).get("roles") or {}).get("coder", {}).get("parallelism")
    return n if isinstance(n, int) and not isinstance(n, bool) and n > 0 else 1


def pick_slot(n, runs):
    """agent-lib.sh coder_pick_slot: the first slot no run holds, else the first with a run going but
    none waiting, else None (the workflow's default, slot 1)."""
    held = {}
    for r in runs:
        m = SLOT_RE.search(r.get("display_title") or "")
        if m and r.get("status") != "completed":
            held.setdefault(int(m.group(1)), set()).add(r.get("status"))
    for k in range(1, n + 1):
        if k not in held:
            return k
    for k in range(1, n + 1):
        if not held[k] & set(WAITING_STATES):
            return k
    return None


def plan_dispatch(repo, d, viewer, body):
    wf = body.get("workflow")
    if wf not in ("coder", "review", "merge"):
        raise ApiError(400, "workflow must be coder, review or merge")
    need_writer(repo, d, "Starting a workflow")
    warnings = []
    if wf == "coder":
        # The auto pick only. A run named for an issue is the owner's choice and skips the pick's checks,
        # among them that a writer applied agent:ready (labeler_trusted): the page would vouch for issue
        # text it does not show. Name an issue on GitHub, next to its text.
        if body.get("issue") is not None:
            raise ApiError(400, "the page starts only the auto pick: a run named for an issue skips the check that a "
                                "writer vouched for its text; start one on GitHub after reading the issue")
        agents_on(d, "a coder run")
        runner_ok(d, "The coder")
        # One waiting run per concurrency group: GitHub cancels the older waiting run for the newer
        # (agent-state.sh cmd_kick).
        n = coder_parallelism(d)
        runs = (gh_json(["api", "repos/%s/actions/workflows/agent-coder.yml/runs?event=workflow_dispatch&per_page=%d"
                         % (repo, 100 if n > 1 else 30)]) or {}).get("workflow_runs") or []
        inputs = {}
        if n > 1:
            # One group per slot: only a run in the slot this one takes can make it wait, or be cancelled.
            slot = pick_slot(n, runs)
            inputs = {"slot": str(slot or 1)}
            runs = [r for r in runs if (SLOT_RE.search(r.get("display_title") or "") or [None, "1"])[1] == inputs["slot"]]
        for r in sorted(runs, key=lambda r: r.get("id") or 0):
            if r.get("status") == "in_progress":
                warnings.append("%s is running: this run waits for it to finish" % r.get("display_title"))
            elif r.get("status") in WAITING_STATES:
                warnings.append("%s is already waiting to start: GitHub cancels it and keeps this one instead"
                                % r.get("display_title"))
        return {"summary": "Start the coder on the next queued issue, on %s" % d["policy"]["runnerRef"],
                "effect": "the coder picks the oldest highest-priority agent:ready issue a writer queued, with every check "
                          "of a scheduled run, if the gate allows a run (the day's cap, the breaker, open PRs)",
                "warnings": warnings, "calls": [dispatch_call(repo, "coder", d["policy"]["runnerRef"], inputs)],
                "done": "started the coder on the next queued issue"}
    default = d.get("default_branch") or "main"
    if wf == "review":
        n = pos_int(body.get("pr"), "pr")
        pr = open_pr(repo, n)
        if ((pr.get("head") or {}).get("repo") or {}).get("full_name") != repo:
            raise ApiError(409, "PR #%d comes from a fork, and the review workflow refuses a fork's PR" % n)
        sha = (pr.get("head") or {}).get("sha") or ""
        return {"summary": "Run the Claude review of PR #%d (head %s)" % (n, sha[:9]),
                "effect": "Claude reviews the PR's current head and posts its verdict; while the agents are on, the merge "
                          "gate waits for it and a Request changes starts the fixer",
                "warnings": warnings, "calls": [dispatch_call(repo, "review", default, {"pr": str(n)})],
                "done": "started the Claude review of PR #%d" % n}
    agents_on(d, "the merge gate")
    n = body.get("pr")
    inputs = {}
    if n is not None:
        n = pos_int(n, "pr")
        open_pr(repo, n)
        inputs = {"pr": str(n)}
    live = (d.get("vars") or {}).get("AGENT_AUTO_MERGE") == "true"
    what = "PR #%d" % n if inputs else "every open agent PR"
    return {"summary": "Run the merge gate on %s" % what,
            "effect": ("it merges %s if CI, the review and every rule agree" if live
                       else "a dry run (AGENT_AUTO_MERGE is not true): it reports what it would do with %s and merges nothing") % what,
            "warnings": warnings, "calls": [dispatch_call(repo, "merge", default, inputs)],
            "done": "started the merge gate on " + what}


def plan_cancel(repo, d, viewer, body):
    need_writer(repo, d, "Cancelling a run")
    n = pos_int(body.get("run"), "run")
    run = gh_or_404(["api", "repos/%s/actions/runs/%d" % (repo, n)])
    if not run:
        raise ApiError(404, "run %d is not in %s" % (n, repo))
    agent = WORKFLOWS.get(run.get("path"))
    if agent is None:
        raise ApiError(400, "run %d is not one of Gatehand's workflows" % n)
    if run.get("status") == "completed":
        raise ApiError(409, "run %d has already finished" % n)
    effect = {
        "coder": "the run stops; its last job releases the issue and records the attempt (the hourly sweep does "
                 "that once the lock expires if the job cannot). Once the agent's job has finished, a cancel does not "
                 "stop publishing: the PR still opens",
        "fixer": "the run stops; its last job unlocks the PR and, seeing a person cancelled it, does not retry. Once the "
                 "agent's job has finished, a cancel does not stop publishing: the fix is still pushed, and a fix that "
                 "pushed nothing may be retried",
    }.get(agent, "the run stops; the next one starts from where things are")
    return {"summary": "Cancel %s (%s)" % (run.get("display_title") or "run %d" % n, run.get("status")),
            "effect": effect, "warnings": [],
            "calls": [call("POST", "repos/%s/actions/runs/%d/cancel" % (repo, n))], "done": "cancelled run %d" % n}


def verdict_note(note):
    """A person's Request changes note as plain text that cannot move the verdict under it: no HTML
    (a `<details>` or `<!--` makes both of agent-state.sh's verdict readers give up, an unclosed tag
    puts the verdict out of sight) and no code fence (it would swallow the verdict)."""
    if not isinstance(note, str):
        raise ApiError(400, "note must be text")
    note = note.replace("\r\n", "\n").replace("\r", "\n").strip("\n")
    if not note.strip():
        raise ApiError(400, "say what to change: the fixer works from this note")
    if len(note) > NOTE_MAX:
        raise ApiError(400, "the note is longer than %d characters" % NOTE_MAX)
    if re.search(r"[\x00-\x08\x0b-\x1f\x7f]", note):
        raise ApiError(400, "the note has control characters")
    if "<" in note or "```" in note or "~~~" in note:
        raise ApiError(400, "the note cannot hold HTML (<) or a code fence (``` or ~~~); write those on GitHub")
    return note


def verdict_comment(marker, viewer, sha, verdict, note):
    """The review comment: the marker, who and which head, the note, and `### Verdict` last, so it is
    the heading both of agent-state.sh's readers take."""
    parts = [marker, "Review by %s, from the Gatehand dashboard, of head `%s`." % (viewer, sha)]
    if note:
        parts += ["", "### What to change", "", note]
    parts += ["", "### Verdict", "", "Approve" if verdict == "approve" else "Request changes", ""]
    return "\n".join(parts)


def fixer_ref_ok(repo, d):
    """The fixer's own gate compares agent-fixup.yml on the runner ref and the default branch
    (agent-fixup.sh, WORKFLOW_FILE=agent-fixup.yml ref_state)."""
    if not d.get("policy_ok"):
        raise ApiError(409, "cannot read policy.json, so the runner ref is unknown")
    runner, default = d["policy"]["runnerRef"], d.get("default_branch") or "main"
    if runner == default:  # ref_state: "default", and the gate says wrong-ref
        raise ApiError(409, "the fixer would refuse to run: policy.runnerRef is the default branch")
    path = "repos/%s/contents/.github/workflows/agent-fixup.yml?ref=%s"
    a = gh_or_404(["api", path % (repo, urllib.parse.quote(runner, safe=""))])
    b = gh_or_404(["api", path % (repo, urllib.parse.quote(default, safe=""))])
    if not a:
        raise ApiError(409, "the fixer would refuse to run: there is no agent-fixup.yml on %s" % runner)
    if not b or a.get("sha") != b.get("sha"):
        raise ApiError(409, "the fixer would refuse to run: %s's agent-fixup.yml is not %s's; fast-forward it" % (runner, default))


def fixer_gate(d):
    """The rest of the fixer's gate (agent-state.sh gate_decide): its breaker and its daily cap."""
    if d.get("breakers") is None or d.get("stats") is None:
        raise ApiError(409, "cannot read the ledger, so cannot tell whether the fixer's breaker or daily cap allow a run")
    b = d["breakers"].get("fixer")
    if isinstance(b, dict) and b.get("tripped_at"):
        raise ApiError(409, "the fixer is stopped (its breaker tripped): resume it first")
    cap = (d["policy"]["roles"].get("fixer") or {}).get("runsPerDay")
    today = (d["stats"].get("fixer") or {}).get("today") or 0
    if isinstance(cap, int) and not isinstance(cap, bool) and today >= cap:
        raise ApiError(409, "the fixer has used today's %d runs" % cap)


def fixer_refusal(d, pr):
    """agent-fixup.sh pr_refusal: why the fixer would not touch this PR, or ''."""
    bot = d["policy"]["botLogin"]
    slug = bot[:-len("[bot]")] if bot.endswith("[bot]") else bot
    labels = pr_labels(pr)
    types = d["policy"].get("branchTypes") or []
    head = (pr.get("head") or {}).get("ref") or ""
    # Never the bare slug: a user account can hold that login (agent-lib.sh is_agent_bot).
    if (pr.get("user") or {}).get("login") not in ("app/" + slug, slug + "[bot]"):
        return "it is not the agent bot's PR"
    if pr.get("draft"):
        return "it is a draft"
    if ((pr.get("head") or {}).get("repo") or {}).get("full_name") != d["repo"]:
        return "it is from a fork"
    if (pr.get("base") or {}).get("ref") != d["policy"]["baseBranch"]:
        return "it is not against %s" % d["policy"]["baseBranch"]
    if not any(re.fullmatch(r"%s/agent-[a-z0-9-]+" % re.escape(str(t)), head) for t in types):
        return "branch %s is not an agent branch" % head
    stuck = sorted({"agent:hold", "agent:blocked", "agent:needs-human", "agent:fixing"} & labels)
    if stuck:
        return "it has %s" % " and ".join(stuck)
    return ""


def review_fixes(repo, n, bot):
    """agent-fixup.sh fix_locks <pr> review: the review fixes the bot started on the PR, less those
    its finalize voided because they never reached the model. Only the bot's comments count. A
    marker voids the lock of its own run and run attempt; one without run_attempt, or a lock without
    it, matches every attempt of the run."""
    items, _ = rest_pages("repos/%s/issues/%d/comments" % (repo, n), 30)
    bodies = "\n".join(c.get("body") or "" for c in items if (c.get("user") or {}).get("login") == bot)
    voided = re.findall(r"<!-- agent:fix-no-attempt run=([0-9A-Za-z]+)(?: run_attempt=([0-9]+))? -->", bodies)
    locks = re.findall(r"<!-- agent:fix-lock kind=review [^\n]*? run=([0-9A-Za-z]+) [^\n]*?(?: run_attempt=([0-9]+))? -->", bodies)
    return len([(r, t) for r, t in locks
                if not any(vr == r and (not vt or not t or vt == t) for vr, vt in voided)])


def plan_verdict(repo, d, viewer, body):
    need_writer(repo, d, "A review verdict")
    if not d.get("policy_ok"):
        raise ApiError(409, "cannot read policy.json, so the review marker and the bot are unknown")
    bot = d["policy"]["botLogin"]
    if viewer.lower() in {bot.lower(), bot.lower().replace("[bot]", "")}:
        raise ApiError(403, "a verdict by the agent bot never counts")
    verdict = body.get("verdict")
    if verdict not in ("approve", "request-changes"):
        raise ApiError(400, "verdict must be approve or request-changes")
    n = pos_int(body.get("pr"), "pr")
    pr = open_pr(repo, n)
    if "agent:pr" not in pr_labels(pr):
        raise ApiError(409, "PR #%d is not an agent PR (no agent:pr label)" % n)
    sha = (pr.get("head") or {}).get("sha") or ""
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ApiError(502, "could not read PR #%d's head" % n)
    note = None
    if verdict == "approve":
        if "agent:fixing" in pr_labels(pr):
            # A push is on its way: the verdict could land after it and count for a head nobody read.
            raise ApiError(409, "the fixer is working on PR #%d: approve once its push is in and you have read it" % n)
        if body.get("note"):
            raise ApiError(400, "an Approve takes no note")
        if body.get("start_fixer"):
            raise ApiError(400, "the fixer answers a Request changes, not an Approve")
    else:
        note = verdict_note(body.get("note"))
    comment = verdict_comment(d["policy"]["reviewMarker"], viewer, sha, verdict, note)
    calls = [call("POST", "repos/%s/issues/%d/comments" % (repo, n), {"body": comment})]
    warnings = []
    live = (d.get("vars") or {}).get("AGENT_AUTO_MERGE") == "true"
    if verdict == "approve":
        effect = ("the merge gate counts it as the newest review of %s: with CI green and every rule met it merges PR #%d"
                  % (sha[:9], n)) if live else (
            "the merge gate counts it as the newest review of %s; auto-merge is off, so it only reports that it would merge" % sha[:9])
        done = "approved PR #%d at %s" % (n, sha[:9])
    else:
        effect = "the merge gate holds PR #%d until a newer review approves" % n
        done = "requested changes on PR #%d at %s" % (n, sha[:9])
        if not body.get("start_fixer"):
            # agent-fixup.sh route_reviews, after any Claude review run, fixes every agent PR whose newest
            # review asks for changes: a person's included.
            effect += ("; the fixer may still take your note up after the next Claude review run in %s, which routes "
                       "every agent PR whose newest review asks for changes" % repo)
        else:
            # A person's comment does not route the fixer by itself (agent-fixup.yml routes after a Claude
            # review run); a dispatch naming the comment does, and the fixer checks it is still the newest.
            agents_on(d, "the fixer")
            fixer_gate(d)
            fixer_ref_ok(repo, d)
            why = fixer_refusal(d, pr)
            if why:
                raise ApiError(409, "the fixer would not take PR #%d: %s" % (n, why))
            cap = (d["policy"]["roles"].get("fixer") or {}).get("maxReviewFixes")
            cap = cap if isinstance(cap, int) and not isinstance(cap, bool) else 1
            if review_fixes(repo, n, bot) >= cap:
                raise ApiError(409, "the fixer has used its %d review fix(es) on PR #%d: it would block the PR and ask you "
                                    "in the inbox instead" % (cap, n))
            calls.append(dispatch_call(repo, "fixer", d["policy"]["runnerRef"],
                                       {"pr": str(n), "kind": "review", "source": FIXER_SOURCE}))
            effect += ", and the fixer works on your note (within its review-fix cap)"
            done += ", and started the fixer"
    warnings.append("A push to PR #%d after this makes the verdict stale: the gate needs a review newer than the head" % n)
    return {"summary": "%s PR #%d at head %s, as %s" % ("Approve" if verdict == "approve" else "Request changes on", n, sha[:9], viewer),
            "effect": effect, "warnings": warnings, "calls": calls, "comment": comment, "done": done}


def plan_variable(repo, d, viewer, body):
    name, value = body.get("name"), body.get("value")
    if name not in SWITCHES:
        raise ApiError(400, "name must be %s" % " or ".join(sorted(SWITCHES)))
    if value not in ("true", "false"):
        raise ApiError(400, "value must be \"true\" or \"false\"")
    # Pause all is this same write; the marker only decides whether the dashboard remembers it.
    pause_all = body.get("pause_all", False)
    if not isinstance(pause_all, bool):
        raise ApiError(400, "pause_all must be true or false")
    if pause_all and (name, value) != ("AGENTS_ENABLED", "false"):
        raise ApiError(400, "pause_all is only for setting AGENTS_ENABLED to false")
    need_writer(repo, d, "Changing %s" % name)
    if d.get("vars") is None:
        raise ApiError(409, "cannot read %s's variables, so cannot tell what %s is now" % (repo, name))
    cur = d["vars"].get(name)
    if cur == value:
        raise ApiError(409, "%s is already %s" % (name, cur))
    if pause_all and cur != "true":  # already off (unset or anything but true): not Pause all's to resume
        raise ApiError(409, "the agents are already off (AGENTS_ENABLED is %s)" % ("unset" if cur is None else cur))
    c = (call("POST", "repos/%s/actions/variables" % repo, {"name": name, "value": value}) if cur is None
         else call("PATCH", "repos/%s/actions/variables/%s" % (repo, name), {"name": name, "value": value}))
    return {"summary": "Set %s from %s to %s" % (name, "unset" if cur is None else cur, value),
            "effect": SWITCHES[name][value], "warnings": [], "calls": [c], "done": "set %s to %s" % (name, value),
            "pause_all": pause_all}


CLOSE_MAX = 50


def plan_close(repo, d, viewer, body):
    """Close merged issues once their fix is live: only open issues carrying agent:done-pending-deploy
    in the read just made (the agents never close one; a person decides the fix is live). Each is a
    plain close as completed, the same as GitHub's own Close button; its labels stay."""
    nums = body.get("numbers")
    if not isinstance(nums, list) or not 1 <= len(nums) <= CLOSE_MAX:
        raise ApiError(400, "numbers must be a list of 1 to %d issue numbers" % CLOSE_MAX)
    for n in nums:
        pos_int(n, "each issue number")
    if len(set(nums)) != len(nums):
        raise ApiError(400, "an issue number is listed twice")
    need_writer(repo, d, "Closing an issue")
    if d.get("issues") is None:
        raise ApiError(409, "cannot read %s's open issues, so cannot tell which still wait to be closed" % repo)
    if d.get("inbox_state") == "unknown":
        raise ApiError(409, "cannot tell which issue is the inbox in %s, so nothing is closed" % repo)
    if d.get("inbox") and d["inbox"]["number"] in nums:
        raise ApiError(409, "#%d is the agent inbox" % d["inbox"]["number"])
    pending = {i["number"] for i in d["issues"].get("done_pending_deploy") or []}
    gone = [n for n in nums if n not in pending]
    if gone:
        raise ApiError(409, "%s %s not an open issue with agent:done-pending-deploy any more (closed or relabelled since): refresh"
                       % (", ".join("#%d" % n for n in gone), "is" if len(gone) == 1 else "are"))
    nums = sorted(nums)
    which = ", ".join("#%d" % n for n in nums)
    return {"summary": "close %s as completed" % which,
            "effect": "%s closed on GitHub, as by its own Close button; the agents do nothing more with %s"
                      % ("it is" if len(nums) == 1 else "they are", "it" if len(nums) == 1 else "them"),
            "warnings": [], "done": "closed %s" % which,
            "calls": [call("PATCH", "repos/%s/issues/%d" % (repo, n), {"state": "closed", "state_reason": "completed"}) for n in nums]}


PLANNERS = {"dispatch": plan_dispatch, "cancel_run": plan_cancel, "review_verdict": plan_verdict,
            "set_variable": plan_variable, "close_issues": plan_close}


def run_calls(calls):
    """Make the planned calls in order. One that fails after another succeeded says what was done."""
    done, comment_id = [], None
    for c in calls:
        b = c["body"]
        if b and (b.get("inputs") or {}).get("source") == FIXER_SOURCE:
            b = dict(b, inputs=dict(b["inputs"], source="comment-%d" % comment_id))
        args = ["api", "-X", c["method"], c["path"]] + (["--input", "-"] if b is not None else [])
        try:
            out = gh_json(args, stdin=json.dumps(b) if b is not None else None)
        except GhError as e:
            if done:
                raise ApiError(502, "done: %s; then failed: %s %s: %s" % ("; ".join(done), c["method"], c["path"], e))
            raise
        if c["path"].endswith("/comments"):
            comment_id = (out or {}).get("id")
            if not isinstance(comment_id, int):
                raise ApiError(502, "posted the comment, but GitHub did not say its id, so nothing else was done")
        done.append("%s %s" % (c["method"], c["path"]))
    return done


def call_text(c):
    if c["path"].endswith("/comments"):
        return "%s %s (the comment below)" % (c["method"], c["path"])
    return "%s %s%s" % (c["method"], c["path"], " " + json.dumps(c["body"], sort_keys=True) if c["body"] is not None else "")


# --- discovery and the repository list ---------------------------------------------------------------

DISCOVER_Q = """query($cursor:String){viewer{repositories(first:100,after:$cursor,
affiliations:[OWNER,COLLABORATOR,ORGANIZATION_MEMBER],ownerAffiliations:[OWNER,COLLABORATOR,ORGANIZATION_MEMBER]){
pageInfo{hasNextPage endCursor}
nodes{nameWithOwner isArchived lock:object(expression:"HEAD:.github/agents/install.lock.json"){oid}}}}}"""


def discover():
    """Every repository your login can see that has Gatehand's lock file on its default branch, notes
    on what the scan could not see (an organisation that hides its repositories from this token, a scan
    cut short), and for each note that is a failed read, its cause: {"cause", "error": the note}."""
    found, notes, unreadable, cursor = [], [], [], None
    for page_no in range(MAX_DISCOVERY_PAGES):
        kw = {"cursor": cursor} if cursor else {}
        data, errors = graphql(DISCOVER_Q, partial=True, **kw)
        for e in errors[:3]:
            msg = e["message"][:300]  # as Config loads a note: the note and its entry stay equal
            if msg not in notes:
                notes.append(msg)
                cause = read_cause(0, e["message"], [str(e["type"])] if e["type"] else [])
                unreadable.append(dict(cause_entry(cause, "graphql"), error=msg))
        page = (data.get("viewer") or {}).get("repositories") or {}
        found += [n["nameWithOwner"] for n in page.get("nodes") or []
                  if n and n.get("lock") and not n.get("isArchived") and valid_repo(n.get("nameWithOwner", ""))]
        info = page.get("pageInfo") or {}
        if not info.get("hasNextPage"):
            break
        cursor = info.get("endCursor")
        if page_no == MAX_DISCOVERY_PAGES - 1:
            notes.append("stopped after %d repositories; add the others by hand" % (MAX_DISCOVERY_PAGES * 100))
    return sorted(set(found), key=str.lower), notes, unreadable


def valid_repo(s):
    if not isinstance(s, str) or s.count("/") != 1:
        return False
    o, n = s.split("/")
    # fullmatch: `$` alone would let a trailing newline through.
    return bool(OWNER_RE.fullmatch(o)) and bool(NAME_RE.fullmatch(n)) and n not in (".", "..")


def config_path():
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "gatehand", "dashboard.json")


def scan_entry(x):
    """A kept scan cause in cause_entry's shape, whatever the file held."""
    c = {"cause": x["cause"], "error": x["error"][:300]}
    if x["cause"] == "rate_limited":
        r = x.get("resets_at")
        try:  # only a real UTC time in iso()'s form: a hand-edited file never yields a guessed time
            c["resets_at"] = iso(datetime.strptime(r, "%Y-%m-%dT%H:%M:%SZ")) if r.isascii() else None
        except (TypeError, ValueError, AttributeError):
            c["resets_at"] = None
    return c


BUDGET_WARN_DEFAULT = 0.8


def budget_number(v, name, top=None):
    """A budget field: None (not set), or a finite number of zero or more (at most `top`). A bool is
    not a number here, and json.loads lets NaN and Infinity through."""
    if v is None:
        return None
    try:  # an int too big for a float (json.loads takes 4,000 digits) is not a budget either
        ok = not isinstance(v, bool) and isinstance(v, (int, float)) and math.isfinite(v) and v >= 0 and (top is None or v <= top)
    except OverflowError:
        ok = False
    if not ok:
        raise ValueError("%s must be a number from 0%s, or null" % (name, " to %g" % top if top is not None else " up"))
    return v


class Config:
    """discovered (the last scan), added (by hand), excluded (removed by hand; a rescan keeps them out),
    paused (the repositories whose agents Pause all turned off, so Resume turns on only those),
    and the viewer's weekly budget (budget_usd, US dollars) and its warning line (budget_warn, a share
    of it): settings on this machine only, which warn and stop nothing, and which no agent reads."""

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.data = {"discovered": [], "added": [], "excluded": [], "paused": [], "scanned_at": None,
                     "budget_usd": None, "budget_warn": None}
        self.paused_at = {}  # in memory: when each repository was last added to "paused" (time.monotonic)
        try:
            with open(path) as f:
                got = json.load(f)
            for k in ("discovered", "added", "excluded", "paused"):
                if isinstance(got.get(k), list):
                    self.data[k] = [r for r in got[k] if valid_repo(r)]
            self.data["scanned_at"] = got.get("scanned_at") if isinstance(got.get("scanned_at"), str) else None
            notes = got.get("scan_notes")
            self.data["scan_notes"] = [str(n)[:300] for n in notes] if isinstance(notes, list) else []
            causes = got.get("scan_unreadable")
            self.data["scan_unreadable"] = [scan_entry(x) for x in causes if isinstance(x, dict)
                                            and x.get("cause") in CAUSES and isinstance(x.get("error"), str)
                                            ] if isinstance(causes, list) else []
            for k, top in (("budget_usd", None), ("budget_warn", 1)):
                try:  # a value hand-edited out of shape is not set, and the rest of the file still loads
                    self.data[k] = budget_number(got.get(k), k, top)
                except ValueError:
                    pass
        except (OSError, ValueError, AttributeError):
            pass

    def budget(self):
        with self.lock:
            warn = self.data["budget_warn"]
            return {"weekly_usd": self.data["budget_usd"],
                    "warn_at": BUDGET_WARN_DEFAULT if warn is None else warn}

    def repos(self):
        with self.lock:
            ex = {r.lower() for r in self.data["excluded"]}
            seen, out = set(), []
            for r in self.data["discovered"] + self.data["added"]:
                if r.lower() not in ex and r.lower() not in seen:
                    seen.add(r.lower())
                    out.append(r)
            return sorted(out, key=str.lower)

    def has(self, repo):
        return repo.lower() in {r.lower() for r in self.repos()}

    def set_paused(self, repo, on, read_since=None):
        """Add repo to the Pause all record, or take it off. read_since (time.monotonic) is when the read
        that says the agents are on began: one that began before the repository was added says nothing
        about the pause. Writes the file only on a change."""
        key = repo.lower()
        def apply(c):
            if not on and read_since is not None and read_since <= self.paused_at.get(key, float("-inf")):
                return False
            if (key in {r.lower() for r in c["paused"]}) == on:
                return False
            if on:
                self.paused_at[key] = time.monotonic()
            c["paused"] = [r for r in c["paused"] if r.lower() != key] + ([repo] if on else [])
        self.update(apply)

    def update(self, fn):
        """fn changes the data under the lock; returning False means no change, and nothing is written."""
        with self.lock:
            if fn(self.data) is False:
                return
            os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
            fd, tmp = tempfile.mkstemp(dir=os.path.dirname(self.path), prefix=".dashboard.")
            try:
                os.fchmod(fd, 0o600)
                with os.fdopen(fd, "w") as f:
                    json.dump(self.data, f, indent=2)
                os.replace(tmp, self.path)
            except BaseException:
                if os.path.exists(tmp):
                    os.unlink(tmp)
                raise


# --- cache -------------------------------------------------------------------------------------------


class Cache:
    """Values for CACHE_TTL seconds; one computation per key at a time, so a burst of page loads costs
    one set of API calls."""

    def __init__(self):
        self.lock = threading.Lock()
        self.vals = {}
        self.key_locks = {}

    def get(self, key, fn, fresh=False, ttl=CACHE_TTL):
        return self.get_stamped(key, fn, fresh, ttl)[0]

    def get_stamped(self, key, fn, fresh=False, ttl=CACHE_TTL):
        """The value, and when the read that made it began (time.monotonic)."""
        with self.lock:
            kl = self.key_locks.setdefault(key, threading.Lock())
        with kl:
            hit = self.vals.get(key)
            if hit and not fresh and hit[0] > time.monotonic():
                return hit[1], hit[2]
            began = time.monotonic()
            val = fn()
            self.vals[key] = (time.monotonic() + ttl, val, began)
            return val, began

    def drop(self, prefix):
        with self.lock:
            for k in [k for k in self.vals if k.startswith(prefix)]:
                del self.vals[k]


# --- HTTP --------------------------------------------------------------------------------------------


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = False

    def __init__(self, addr, token, config):
        super().__init__(addr, Handler)
        self.token = token
        self.config = config
        self.cache = Cache()
        self.last_seen = time.monotonic()
        self.confirms = {}  # one-time confirm token -> (expires, what was previewed)
        self.confirms_lock = threading.Lock()
        self.hosts = {"127.0.0.1:%d" % self.server_address[1], "localhost:%d" % self.server_address[1]}


class ApiError(Exception):
    def __init__(self, status, msg):
        super().__init__(msg)
        self.status = status


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "gatehand-dashboard"
    sys_version = ""

    def log_message(self, fmt, *args):  # quiet: the request line can carry nothing secret, but it is noise
        if os.environ.get("GATEHAND_DASHBOARD_DEBUG"):
            sys.stderr.write("dashboard: " + (fmt % args) + "\n")

    def send(self, status, body, ctype="application/json; charset=utf-8"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def check_host(self):
        # DNS rebinding: a page on evil.example resolved to 127.0.0.1 still sends its own Host.
        if self.headers.get("Host", "") not in self.server.hosts:
            raise ApiError(421, "wrong Host")

    def check_token(self):
        got = self.headers.get("X-Gatehand-Token", "")
        if not hmac.compare_digest(got.encode(), self.server.token.encode()):
            raise ApiError(401, "missing or wrong session token: open the URL the dashboard printed or opened")

    def check_post(self):
        # CSRF: a cross-site form or fetch either sends a foreign Origin or cannot send JSON without a
        # preflight, which this server never answers.
        if self.headers.get("Origin", "") != "http://" + self.headers.get("Host", ""):
            raise ApiError(403, "cross-origin request refused")
        if self.headers.get("Content-Type", "").split(";")[0].strip().lower() != "application/json":
            raise ApiError(415, "JSON only")

    def body_json(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 65536:
            raise ApiError(413, "too large")
        try:
            v = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            raise ApiError(400, "not JSON")
        if not isinstance(v, dict):
            raise ApiError(400, "not an object")
        return v

    def handle_errors(self, fn):
        try:
            self.check_host()
            fn()
        except ApiError as e:
            self.send(e.status, {"error": str(e)})
        except GhError as e:  # a failed read: the page's d.failed, the inbox's and the gate's error
            self.send(502, dict(cause_of(e), error=str(e)))
        except Exception as e:  # never a traceback to the page
            sys.stderr.write("dashboard: %s: %r\n" % (self.path.split("?")[0], e))
            self.send(500, {"error": "internal error, see the dashboard's terminal"})

    def do_GET(self):
        self.handle_errors(self.get)

    def do_HEAD(self):
        self.handle_errors(self.get)

    def do_POST(self):
        self.handle_errors(self.post)

    def do_PUT(self):
        self.send(405, {"error": "method not allowed"})

    do_DELETE = do_PATCH = do_OPTIONS = do_PUT

    def route(self):
        u = urllib.parse.urlsplit(self.path)
        q = urllib.parse.parse_qs(u.query)
        return u.path, q

    def repo_from(self, owner, name):
        repo = "%s/%s" % (urllib.parse.unquote(owner), urllib.parse.unquote(name))
        if not valid_repo(repo) or not self.server.config.has(repo):
            raise ApiError(404, "not a repository on this dashboard")
        return next(r for r in self.server.config.repos() if r.lower() == repo.lower())

    def get(self):
        path, q = self.route()
        if path in STATIC:
            fname, ctype = STATIC[path]
            with open(os.path.join(STATIC_DIR, fname), "rb") as f:
                return self.send(200, f.read(), ctype)
        if not path.startswith("/api/"):
            raise ApiError(404, "not found")
        self.check_token()
        self.server.last_seen = time.monotonic()
        fresh = q.get("fresh") == ["1"]
        cache = self.server.cache
        if path == "/api/ping":  # the page says it is open, even in a background tab; no GitHub call
            return self.send(200, {"ok": True})
        if path == "/api/session":
            cfg = self.server.config
            scan_error = scan_cause = None
            if cfg.data["scanned_at"] is None:
                try:
                    self.rescan()
                except GhError as e:  # the page still loads, with the list it has and why
                    scan_error, scan_cause = str(e), cause_of(e)
            user = cache.get("user", lambda: gh_json(["api", "user"]) or {}, ttl=3600)
            rate = cache.get("rate", lambda: ((gh_json(["api", "rate_limit"]) or {}).get("resources") or {}), fresh=fresh)
            return self.send(200, dict(self.repo_list(), viewer=user.get("login"), scan_error=scan_error,
                                       scan_cause=scan_cause, budget=cfg.budget(), rate={k: rate.get(k) for k in ("core", "graphql")},
                                       now=iso(now_utc())))
        m = re.fullmatch(r"/api/repo/([^/]+)/([^/]+)(/inbox|/gate|/request/(REQ-[0-9]{8}-[0-9a-f]{4}))?", path)
        if not m:
            raise ApiError(404, "not found")
        repo = self.repo_from(m.group(1), m.group(2))
        if m.group(3) is None:
            d, began = cache.get_stamped("repo:" + repo, lambda: read_repo(repo), fresh)
            self.note_switch(repo, d, began)
            return self.send(200, d)
        if m.group(3) == "/gate":
            return self.send(200, cache.get("gate:" + repo, lambda: read_gate(repo), fresh))
        d = cache.get("repo:" + repo, lambda: read_repo(repo))
        if not d.get("inbox"):
            raise ApiError(404, "no inbox issue in %s" % repo)
        bot = d["policy"]["botLogin"]
        owner = (d.get("vars") or {}).get("AGENT_OWNER_LOGIN") or ""
        got = cache.get("inbox:" + repo, lambda: read_inbox(repo, d["inbox"]["number"], bot, owner), fresh and not m.group(4))
        if not m.group(4):
            return self.send(200, dict(got, inbox=d["inbox"]))
        # One request, read when its pane opens or on Refresh: whether a writer has commented on its
        # issue since. Only an open request the bot filed, of a kind answered on the issue.
        req = next((r for r in got["requests"] if r["id"] == m.group(4)), None)
        if not req or req["answered"] or req["kind"] not in ANSWERABLE:
            raise ApiError(404, "%s is not an open blocked or failed request in %s" % (m.group(4), repo))
        return self.send(200, cache.get("writer:%s:%s" % (repo, req["id"]),
                                        lambda: read_writer_comment(repo, req, bot, cache, fresh), fresh))

    def fresh_state(self, body):
        """The repository, the login gh acts as now and the repository read afresh: every action is
        decided on these, never on what the page saw."""
        repo = body.get("repo")
        if not valid_repo(repo) or not self.server.config.has(repo):
            raise ApiError(404, "not a repository on this dashboard")
        repo = next(r for r in self.server.config.repos() if r.lower() == repo.lower())
        cache = self.server.cache
        # The login gh will post as now (gh auth switch mid-session).
        viewer = (cache.get("user", lambda: gh_json(["api", "user"]) or {}, fresh=True, ttl=3600) or {}).get("login") or ""
        d, began = cache.get_stamped("repo:" + repo, lambda: read_repo(repo), fresh=True)
        self.note_switch(repo, d, began)
        if body.get("viewer") != viewer:  # the page's confirm named the login it will act as
            raise ApiError(409, "gh is now signed in as %s, not %s as this page says: reload the page" % (viewer, body.get("viewer")))
        return repo, viewer, d

    def note_switch(self, repo, d, began):
        """Someone turned the agents on elsewhere: Pause all no longer holds this repository off. Only a
        read that began after the pause counts (one cached from before it, or in flight, does not)."""
        if (d.get("vars") or {}).get("AGENTS_ENABLED") == "true":
            self.server.config.set_paused(repo, False, read_since=began)

    def plan(self, repo, viewer, d, body):
        p = PLANNERS[body["type"]](repo, d, viewer, body)
        # What a confirm token stands for: this plan, for this repository and login.
        return p, json.dumps([repo, viewer, p], sort_keys=True)

    def preview(self, body):
        if body.get("type") == "label":  # only what the confirm says: no token, a label change needs none
            repo, viewer, d = self.fresh_state(body)
            return self.send(200, preview_label(repo, d, body))
        if body.get("type") not in PLANNERS:
            raise ApiError(400, "type must be label or %s" % ", ".join(sorted(PLANNERS)))
        repo, viewer, d = self.fresh_state(body)
        p, key = self.plan(repo, viewer, d, body)
        token = secrets.token_urlsafe(16)
        now = time.monotonic()
        with self.server.confirms_lock:
            for t in [t for t, (exp, _) in self.server.confirms.items() if exp < now]:
                del self.server.confirms[t]
            self.server.confirms[token] = (now + CONFIRM_TTL, key)
        self.send(200, {"summary": p["summary"], "effect": p["effect"], "warnings": p["warnings"],
                        "calls": [call_text(c) for c in p["calls"]], "comment": p.get("comment"), "confirm": token,
                        "expires_in": CONFIRM_TTL})

    def action(self, body):
        kind = body.get("type")
        if kind in PLANNERS:
            # The token is spent whatever happens next: a refused confirm is previewed again.
            with self.server.confirms_lock:
                got = self.server.confirms.pop(str(body.get("confirm") or ""), None)
            if got is None or got[0] < time.monotonic():
                raise ApiError(409, "no preview for this, or it has expired: preview it again")
        repo, viewer, d = self.fresh_state(body)
        try:
            if kind == "inbox_command":
                out = do_inbox_command(repo, d, viewer, body)
            elif kind == "label":
                out = do_label(repo, d, body)
            elif kind in PLANNERS:
                p, key = self.plan(repo, viewer, d, body)
                if not hmac.compare_digest(key.encode(), got[1].encode()):
                    raise ApiError(409, "this has changed since the preview (a new head, a run, a variable): preview it again")
                run_calls(p["calls"])
                out = {"done": p["done"]}
                if kind == "set_variable" and p["calls"][0]["body"]["name"] == "AGENTS_ENABLED":
                    # Only after this repository's own write succeeded; any turn-on ends the pause.
                    self.server.config.set_paused(repo, p["pause_all"])
            else:
                raise ApiError(400, "type must be inbox_command, label or %s" % ", ".join(sorted(PLANNERS)))
        finally:  # a write that failed half way changed something too
            for k in ("repo:", "inbox:", "gate:"):
                self.server.cache.drop(k + repo)
        sys.stderr.write("dashboard: %s %s: %s\n" % (viewer, repo, out.get("posted") or out.get("done")))
        self.send(200, dict(out, ok=True))

    def repo_list(self):
        c = self.server.config
        on = {r.lower() for r in c.repos()}
        return {"repos": c.repos(), "excluded": list(c.data["excluded"]), "scanned_at": c.data["scanned_at"],
                "scan_notes": list(c.data.get("scan_notes") or []),
                "scan_unreadable": list(c.data.get("scan_unreadable") or []),
                "paused": [r for r in c.data["paused"] if r.lower() in on]}

    def rescan(self):
        found, notes, unreadable = discover()
        def apply(c):
            if notes:  # a scan that could not see everything keeps what earlier scans found
                found_l = {r.lower() for r in found}
                kept = [r for r in c["discovered"] if r.lower() not in found_l]
                if kept:
                    notes.append("kept %d repositories found by an earlier scan" % len(kept))
                c["discovered"] = sorted(found + kept, key=str.lower)
            else:
                c["discovered"] = found
            c["scan_notes"] = notes
            c["scan_unreadable"] = unreadable  # resets_at is a time, so it still reads right later
            c["scanned_at"] = iso(now_utc())
        self.server.config.update(apply)

    def set_budget(self, body):
        """The weekly budget, a setting in the local config file only: nothing goes to GitHub. The body
        is exactly {"weekly_usd": number >= 0 or null to clear, "warn_at"?: share 0..1, or null for the
        default}; a missing warn_at keeps the line as it is."""
        extra = sorted(set(body) - {"weekly_usd", "warn_at"})
        if extra or "weekly_usd" not in body:
            raise ApiError(400, "the budget is {weekly_usd, warn_at}: %s" % (
                "unknown field %s" % ", ".join(extra) if extra else "weekly_usd is missing (null clears it)"))
        try:
            usd = budget_number(body["weekly_usd"], "weekly_usd")
            warn = budget_number(body.get("warn_at"), "warn_at", 1)
        except ValueError as e:
            raise ApiError(400, str(e))

        got = {}

        def apply(c):  # under the config's lock: the answer is this request's own write
            c["budget_usd"] = usd
            if "warn_at" in body:
                c["budget_warn"] = warn
            got.update(weekly_usd=usd, warn_at=BUDGET_WARN_DEFAULT if c["budget_warn"] is None else c["budget_warn"])
        self.server.config.update(apply)
        self.send(200, {"budget": got})

    def post(self):
        path, _ = self.route()
        if not path.startswith("/api/"):
            raise ApiError(404, "not found")
        self.check_token()
        self.check_post()
        self.server.last_seen = time.monotonic()
        body = self.body_json()
        if path == "/api/action":
            return self.action(body)
        if path == "/api/action/preview":
            return self.preview(body)
        if path == "/api/budget":
            return self.set_budget(body)
        if path != "/api/repos":
            raise ApiError(404, "not found")
        op, repo = body.get("op"), body.get("repo")
        cfg = self.server.config
        if op == "rescan":
            self.rescan()
        elif op in ("add", "remove"):
            if not valid_repo(repo):
                raise ApiError(400, "repo must be owner/name")
            if op == "add":
                got = (graphql(REPO_Q1, owner=repo.split("/")[0], name=repo.split("/")[1]) or {}).get("repository")
                if not got:
                    raise ApiError(404, "%s: not found, or your gh login cannot see it" % repo)
                if not got.get("lock"):
                    raise ApiError(400, "%s has no %s on its default branch" % (repo, LOCK_PATH))
                repo = got["nameWithOwner"]
                def add(c):
                    c["excluded"] = [r for r in c["excluded"] if r.lower() != repo.lower()]
                    if repo.lower() not in {r.lower() for r in c["added"]}:
                        c["added"].append(repo)
                cfg.update(add)
            else:
                def remove(c):
                    c["added"] = [r for r in c["added"] if r.lower() != repo.lower()]
                    if repo.lower() not in {r.lower() for r in c["excluded"]}:
                        c["excluded"].append(repo)
                cfg.update(remove)
                self.server.cache.drop("repo:" + repo)
        else:
            raise ApiError(400, "op must be add, remove or rescan")
        self.send(200, self.repo_list())


def main(argv=None):
    ap = argparse.ArgumentParser(description="Gatehand dashboard: every repository with Gatehand, on one local page.")
    ap.add_argument("--port", type=int, default=0, help="port on 127.0.0.1 (default: a free one)")
    ap.add_argument("--no-open", action="store_true", help="do not open a browser (prints the URL instead)")
    ap.add_argument("--print-url", action="store_true", help="print the URL with its session secret")
    ap.add_argument("--idle-minutes", type=int, default=120, help="stop after this long with no page open (0: never)")
    ap.add_argument("--ready-file", help="write {port, token} here (mode 0600) once listening; for scripts and tests")
    ap.add_argument("--config", help="the repository list, the Pause all record and the weekly budget (default: %s)" % config_path())
    a = ap.parse_args(argv)

    token = secrets.token_urlsafe(32)
    srv = Server(("127.0.0.1", a.port), token, Config(a.config or config_path()))
    port = srv.server_address[1]
    base = "http://127.0.0.1:%d/" % port
    url = base + "#t=" + token
    if a.ready_file:
        # A fresh file only: an existing one (another user's, or a symlink) would keep its own owner
        # and mode, so it is removed first and the open refuses anything that reappears.
        try:
            os.unlink(a.ready_file)
        except FileNotFoundError:
            pass
        fd = os.open(a.ready_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump({"port": port, "token": token}, f)
    launcher = None
    if a.print_url or a.no_open:
        print("Gatehand dashboard: %s" % url, flush=True)
    else:
        print("Gatehand dashboard on %s (opening your browser; the address there carries this session's secret)" % base,
              flush=True)
        # Not the address itself: the browser's command line (xdg-open, firefox) is readable by every
        # local user. A private file that redirects to it is opened instead, as Jupyter does.
        launcher = tempfile.mkdtemp(prefix="gatehand-dashboard-")
        page = os.path.join(launcher, "open.html")
        fd = os.open(page, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write('<!doctype html><meta charset="utf-8"><meta name="referrer" content="no-referrer">'
                    '<meta http-equiv="refresh" content="0;url=%s"><title>Gatehand dashboard</title>'
                    '<p><a href="%s">Open the Gatehand dashboard</a></p>' % (url, url))
        if not webbrowser.open("file://" + urllib.parse.quote(page)):
            print("Gatehand dashboard: no browser could be started; stop this and run it again with --print-url", flush=True)
        else:
            print("  (no page? a sandboxed browser may not read %s: run again with --print-url)" % launcher, flush=True)

        def forget():  # the browser has read it by then; the token must not outlive the need on disk
            time.sleep(120)
            shutil.rmtree(launcher, ignore_errors=True)
        threading.Thread(target=forget, daemon=True).start()

    if a.idle_minutes > 0:
        def idle():
            while True:
                time.sleep(30)
                if time.monotonic() - srv.last_seen > a.idle_minutes * 60:
                    print("Gatehand dashboard: no page open for %d min, stopping" % a.idle_minutes, flush=True)
                    srv.shutdown()
                    return
        threading.Thread(target=idle, daemon=True).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
        if launcher:
            shutil.rmtree(launcher, ignore_errors=True)


if __name__ == "__main__":
    main()
