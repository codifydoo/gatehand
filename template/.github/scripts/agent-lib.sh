#!/usr/bin/env bash
# .github/scripts/agent-lib.sh
# Shared helpers for the autonomous-agent scripts (.github/scripts/agent-*.sh). SOURCED, never run.
#
# The agents' design (.github/agents/README.md, "Security model") rests on one rule: the model
# only writes files, and plain shell like this decides what reaches GitHub. So everything here is
# deterministic and testable without a model or the network: Gatehand's tests/workflows/agents-*.test.sh
# source this file and drive it against a stub `gh` and throwaway git repos.
#
# Requires bash 4+, git, jq, iconv, and `gh` for the functions that talk to GitHub. The runner image has
# git, curl, jq and python3; gh comes from .github/actions/install-gh.

AGENT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_ROOT="${AGENT_ROOT:-$(cd "${AGENT_LIB_DIR}/../.." && pwd)}"
AGENT_POLICY="${AGENT_POLICY:-${AGENT_ROOT}/.github/agents/policy.json}"
AGENT_PROTECTED_FILE="${AGENT_PROTECTED_FILE:-${AGENT_ROOT}/.github/agents/protected-paths.txt}"

agent_log() { printf '[agent] %s\n' "$*" >&2; }

# policy <jq-filter>: one value from policy.json, raw.
policy() { jq -r "$1" "${AGENT_POLICY}"; }

# agent_now_epoch: seconds since the epoch, UTC. AGENT_NOW_EPOCH pins it in tests.
agent_now_epoch() {
  if [[ -n "${AGENT_NOW_EPOCH:-}" ]]; then printf '%s\n' "${AGENT_NOW_EPOCH}"; else date -u +%s; fi
}
# agent_iso [epoch]: ISO-8601 UTC. jq, not `date -d`/`date -r`, because GNU and BSD date disagree
# on how to format an arbitrary epoch and these scripts are tested on both.
agent_iso() { jq -rn --argjson e "${1:-$(agent_now_epoch)}" '$e | todate'; }

# agent_run_attempt: RUN_ATTEMPT (GitHub's github.run_attempt of the attempt that took the lock), or
# nothing when it is unset or not a number. "Re-run all jobs" keeps the run id and counts this up, so
# the lock, no-attempt markers and ledger rows carry it as `run_attempt` to tell a re-run from its
# first attempt; a marker or row without it (written before it existed, or a local run) matches any
# attempt of its run.
agent_run_attempt() { if [[ "${RUN_ATTEMPT:-}" =~ ^[1-9][0-9]*$ ]]; then printf '%s' "${RUN_ATTEMPT}"; fi; }

# output <key> <value>: a step output when running in Actions, stdout otherwise. The value is
# flattened to ONE line: GITHUB_OUTPUT is `key=value` lines and a later line wins, so a newline in
# a value that carries agent text (a refusal reason quoting pr.json) could otherwise add or override
# outputs such as `outcome=` or `pr_url=`.
output() {
  local v
  v="$(printf '%s' "$2" | tr '\r\n' '  ')"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "${v}" >>"${GITHUB_OUTPUT}"
  else
    printf '%s=%s\n' "$1" "${v}"
  fi
}

# agent_oneline <max>: stdin -> one sanitised line of about <max> bytes. For text that quotes the
# agent or an issue and is then posted as the bot (refusal reasons, the inbox checklist). Cut BEFORE
# sanitising, never after (see agent_sanitize), so the result can run a few bytes over <max>.
agent_oneline() { tr '\r\n' '  ' | head -c "$1" | agent_sanitize; }

# --- text from the model or from issues --------------------------------------------------------------

# GitHub's closing keywords (docs: "Linking a pull request to an issue"), in the forms it accepts:
# `fixes #12`, `Fixes: #12`, `closes owner/repo#12` and `resolves https://github.com/o/r/issues/12`.
# House rule: agent PRs say `Refs #N`, never these. A merge is not a deploy, and the owner closes
# issues themselves after checking production.
AGENT_CLOSING_RE='(^|[^[:alnum:]_])(close[sd]?|fix(e[sd])?|resolve[sd]?)[[:space:]]*:?[[:space:]]+(([[:alnum:]_.-]+/[[:alnum:]_.-]+)?#[0-9]+|https?://github\.com/[^[:space:]]+/(issues|pull)/[0-9]+)'

# has_closing_keyword: reads stdin, exit 0 when a closing keyword is present. ALL of stdin is read
# before matching: `producer | grep -q` under pipefail reports FALSE when grep exits on an early match
# and the producer dies of SIGPIPE, so `Fixes #7` followed by 64 KB of padding would pass.
has_closing_keyword() {
  local text
  text="$(cat)"
  grep -Eiq -- "${AGENT_CLOSING_RE}" <<<"${text}"
}

# agent_sanitize: stdin -> stdout. Makes model- or issue-authored text safe to post as the bot:
#   - `<!--` becomes `&lt;!--` everywhere, code included, so the text can neither hide content nor
#     forge the HTML-comment markers (`<!-- agent:lock …`, `<!-- agent-req:…`) that these scripts
#     find by searching the RAW text;
#   - `@name` becomes `@-name` wherever GitHub could link it (after a space, `.`, `-`, `_`, a
#     backtick or any other character that is not an ASCII letter or digit: `_@name_` renders as
#     italics around a live mention, and `é@name` is a live mention too), so it pings nobody and
#     cannot summon a bot. An email address keeps its `@` because a letter or digit precedes it.
#
# EXCEPT INSIDE CODE, where GitHub links no mention: `pnpm --filter @acme/db` in a code span or
# a plain fenced block stays as written (rewriting it there turns a package name into `@-acme/db`). A span this code
# took for code and GitHub did not would leave a live mention, so the exemption has two locks and
# falls back to rewriting everything:
#   1. A conservative parser (AGENT_SANITIZE_PY) offers it only where it and GitHub should agree:
#      - nothing when the text has a control character (a carriage return, \f, \v, NUL) or a BOM, or,
#        outside fenced blocks and code spans, any
#        `<` (raw HTML, and autolinks in angle brackets, outrank code spans), any `$` (GitHub's math
#        turns `` $`a` `@x` `b`$ `` into one math run with a LIVE mention), an inline link (`](`:
#        its destination or title can hold a backtick), or a bare URL or `www.` running into a
#        backtick (GitHub's extended autolinks swallow backticks). Inside code these are code.
#        This parser only keeps the common cases predictable; it is not the guarantee: markdown
#        has more ways to pair a backtick differently (a footnote label holding one, say), and
#        those are what lock 2 is for;
#      - fenced blocks only when every fence line in the text starts in column 0 (an indented one can
#        belong to a list item that ends early), and only with no info string or a language from
#        AGENT_CODE_LANGS (```math renders as math and ```mermaid as a diagram, mentions live in both);
#      - code spans only when every backtick run outside fenced blocks closes on its own line (a span
#        may cross lines, and then pairing line by line is wrong), and never on a line with a `|`,
#        which a table splits into cells before it looks for spans.
#   2. GitHub's own renderer (POST /markdown, the comment flavour, in this repo's context) must link
#      exactly one mention: a control `@octocat` (AGENT_MENTION_CONTROL) put before the text, which
#      proves that this token's renderings link mentions at all. Anything else, an error or an unset
#      GH_REPO included, means everything is rewritten.
# Inside code, `@claude`, `@codex`, `@copilot`, `@cursor` and `@dependabot` are rewritten anyway:
# those bots act on the raw text, whatever it renders as (claude.yml starts on any body containing
# "@claude"; the Cursor and Claude apps are installed and read issue comments). Add a name here when
# a bot that reads raw text is installed.
#
# CAP FIRST, THEN SANITISE. Cutting sanitised text can cut a code span open (`` `pnpm @x `` with no
# closing backtick), and the kept mention is then live. Text the scripts add after a blank line (a
# footer, a marker) does not change how the sanitised part renders.
# AGENT_PYTHON overrides the interpreter; when it cannot run, sed rewrites everything, as before.
AGENT_CODE_LANGS='bash sh shell console text txt diff go ts typescript tsx js javascript jsx json jsonc yaml yml toml ini sql prisma dockerfile makefile caddyfile python py html css xml markdown md log'
AGENT_SANITIZE_PY="$(
  cat <<'PY'
import bisect, os, re, sys

data = sys.stdin.buffer.read().replace(b"<!--", b"&lt;!--")
MENTION = re.compile(rb"(?<![A-Za-z0-9])@(?=[A-Za-z0-9])")
ALWAYS = re.compile(rb"(?i)(claude|codex|copilot|cursor|dependabot)")
LANGS = set(os.environ.get("AGENT_CODE_LANGS", "").encode().split())
PUNCT = set(b"!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
RISKY = re.compile(rb"<|\$|\]\(|(?i:://|www\.|mailto:|xmpp:)[^\s<]*`")
BT = 0x60


def spans_of(line):
    """The code spans on one line, CommonMark style, and whether every backtick run closed."""
    spans, i, n, closed = [], 0, len(line), True
    while i < n:
        c = line[i]
        if c == 0x5C and i + 1 < n and line[i + 1] in PUNCT:
            i += 2
            continue
        if c != BT:
            i += 1
            continue
        j = i
        while j < n and line[j] == BT:
            j += 1
        k, end = j, None
        while k < n:
            if line[k] != BT:
                k += 1
                continue
            m = k
            while m < n and line[m] == BT:
                m += 1
            if m - k == j - i:
                end = m
                break
            k = m
        if end is None:
            closed = False
            i = j
        else:
            spans.append((i, end))
            i = end
    return spans, closed


def exempt(data):
    # A control character or a BOM anywhere: a bare \r ends a line for GitHub, and a BOM (cmark
    # skips one at the start of a document), \f, \v or a NUL can parse differently where the text
    # is posted than in the check below, which renders it after the control mention.
    if len(sys.argv) > 1 and sys.argv[1] == "plain" or re.search(rb"[\x00-\x08\x0b-\x1f\x7f]|\xef\xbb\xbf", data):
        return []
    lines, offs, pos = data.split(b"\n"), [], 0
    for line in lines:
        offs.append(pos)
        pos += len(line) + 1
    fences = not any(re.match(rb"[ \t]+(`{3,}|~{3,})", l) for l in lines)
    ranges, outside, fence = [], [], None
    for idx, line in enumerate(lines):
        if fences and fence is None:
            m = re.match(rb"(`{3,})([^`]*)$", line) or re.match(rb"(~{3,})(.*)$", line)
            if m:
                info = m.group(2).split()
                fence = (m.group(1)[:1], len(m.group(1)), not info or info[0] in LANGS)
                continue
        elif fences:
            m = re.match(rb"(`{3,}|~{3,})[ \t]*$", line)
            if m and m.group(1)[:1] == fence[0] and len(m.group(1)) >= fence[1]:
                fence = None
            elif fence[2]:
                ranges.append((offs[idx], offs[idx] + len(line)))
            continue
        outside.append(idx)
    inline, balanced, masked = [], True, []
    for idx in outside:
        line = lines[idx]
        spans, closed = spans_of(line)
        balanced = balanced and closed
        if b"|" not in line:
            inline += [(offs[idx] + a, offs[idx] + b) for a, b in spans]
        # The risky constructs are looked for OUTSIDE the spans found: a URL or a `<` inside a code
        # span is code on GitHub too, as long as nothing before it stole a backtick, and that thief
        # would itself be outside. With an unclosed run the spans are not trusted, so nothing is
        # masked then.
        out = bytearray(line)
        for a, b in spans:
            n = 0
            while line[a + n] == BT:
                n += 1
            out[a + n:b - n] = b"x" * (b - a - 2 * n)
        masked.append(bytes(out))
    if RISKY.search(b"\n".join(masked if balanced else [lines[i] for i in outside])):
        return []
    return sorted(ranges + (inline if balanced else []))


RANGES = exempt(data)
STARTS = [a for a, _ in RANGES]


def defang(m):
    p = m.start()
    k = bisect.bisect_right(STARTS, p) - 1
    if k >= 0 and p < RANGES[k][1] and not ALWAYS.match(data, p + 1):
        return b"@"
    return b"@-"


sys.stdout.buffer.write(MENTION.sub(defang, data))
PY
)"

# _agent_sanitize_py [plain] <in >out: the parser above; `plain` rewrites every mention.
_agent_sanitize_py() { AGENT_CODE_LANGS="${AGENT_CODE_LANGS}" "${AGENT_PYTHON:-python3}" -I -c "${AGENT_SANITIZE_PY}" "$@" 2>/dev/null; }

# renders_without_mentions <file>: exit 0 only when GitHub renders the control mention, a blank line
# and <file>, as a comment in GH_REPO, with exactly one linked user or team mention, the control's.
# Anything else (no GH_REPO, an API error, an empty answer, a rendering that links nothing) is 1.
AGENT_MENTION_CONTROL=octocat
renders_without_mentions() {
  local html links
  [[ -n "${GH_REPO:-}" ]] || return 1
  html="$({ printf '@%s\n\n' "${AGENT_MENTION_CONTROL}"; cat "$1"; } \
    | jq -Rs --arg c "${GH_REPO}" '{text: ., mode: "gfm", context: $c}' \
    | gh api -X POST markdown --input - 2>/dev/null)" || return 1
  links="$(grep -oE '<a [^>]*class="[^"]*(user|team)-mention[^>]*>' <<<"${html}")"
  [[ "$(grep -c . <<<"${links}")" -eq 1 ]] && grep -Fq "href=\"https://github.com/${AGENT_MENTION_CONTROL}\"" <<<"${links}"
}

# agent_defang <in >out: every mention rewritten, in code or not, and `<!--` escaped. Cutting its output
# cannot bring a mention back, which is what inbox_rotate relies on.
agent_defang() {
  local in out
  in="$(mktemp)" out="$(mktemp)"
  cat >"${in}"
  if ! _agent_sanitize_py plain <"${in}" >"${out}"; then
    agent_log "agent_sanitize: ${AGENT_PYTHON:-python3} did not run; rewriting every mention with sed"
    LC_ALL=C sed -E \
      -e 's/<!--/\&lt;!--/g' \
      -e 's/(^|[^[:alnum:]])@([[:alnum:]])/\1@-\2/g' <"${in}" >"${out}"
  fi
  cat "${out}"
  rm -f "${in}" "${out}"
}

agent_sanitize() {
  local in all code
  in="$(mktemp)" all="$(mktemp)" code="$(mktemp)"
  cat >"${in}"
  agent_defang <"${in}" >"${all}"
  if _agent_sanitize_py <"${in}" >"${code}" && ! cmp -s "${code}" "${all}" \
    && renders_without_mentions "${code}"; then
    cp "${code}" "${all}"
  fi
  cat "${all}"
  rm -f "${in}" "${all}" "${code}"
}

# agent_note_cap: the byte cap for a model's blocked note. The inbox request quotes the sanitised note
# line by line, which can triple it (an empty line becomes `> `), and inbox_rotate has to cut a request
# comment over 60000 bytes. 19000 keeps three times the note, the framing and the marker under that.
agent_note_cap() {
  local max
  max="$(policy '.maxCommentBytes')"
  if [[ "${max}" =~ ^[0-9]+$ ]] && ((max < 19000)); then printf '%s\n' "${max}"; else printf '19000\n'; fi
}

# agent_cap <bytes>: stdin -> stdout, truncated to at most <bytes>, with a note when it was.
agent_cap() {
  local max="$1" tmp
  tmp="$(mktemp)"
  cat >"${tmp}"
  if [[ "$(wc -c <"${tmp}")" -gt "${max}" ]]; then
    head -c "${max}" "${tmp}"
    printf '\n\n_(truncated at %s bytes)_\n' "${max}"
  else
    cat "${tmp}"
  fi
  rm -f "${tmp}"
}

# --- protected paths ---------------------------------------------------------------------------------

# glob_to_ere <glob>: `**` crosses `/`, `*` and `?` do not. Anchored both ends.
glob_to_ere() {
  local g="$1" out="" i c
  for ((i = 0; i < ${#g}; i++)); do
    c="${g:i:1}"
    case "${c}" in
      '*')
        if [[ "${g:i+1:1}" == '*' ]]; then
          out+='.*'
          i=$((i + 1))
        else
          out+='[^/]*'
        fi
        ;;
      '?') out+='[^/]' ;;
      '.' | '+' | '(' | ')' | '[' | ']' | '{' | '}' | '^' | '$' | '|' | \\) out+="\\${c}" ;;
      *) out+="${c}" ;;
    esac
  done
  printf '^%s$' "${out}"
}

# The floor: paths no agent PR may ever touch, whatever the repo's protected-paths.txt says. It is
# the package's, not the repo's, so deleting a `!` line from that file cannot open what the agents'
# own trust rests on: .github/ (the scripts, hooks and setup actions that run with the App token),
# .claude/ and every instructions file Claude Code loads, the fixer's .agents-main scratch path, and
# every .gitattributes, which decides how checkout writes files to disk (a working-tree-encoding line
# could turn the protected-paths file into UTF-16 for every later run).
AGENT_NEVER_FLOOR=('.github/**' '.claude/**' '**/CLAUDE.md' 'CLAUDE.local.md' '**/CLAUDE.local.md'
  '**/.claude/**' '.mcp.json' '.agents-main' '.agents-main/**' '.gitattributes' '**/.gitattributes')
# And a protected floor: the root CLAUDE.md steers every agent run and the review, so it always needs
# a writer's agent:allow-protected (which also keeps the PR from auto-merging), whatever the file says.
AGENT_PROTECTED_FLOOR=('CLAUDE.md')

# _protected_raw: the protected-paths file's bytes. The default file comes from the checked-out
# commit (every enforcer checks out the default branch or the PR's base), not the working tree, so no
# checkout conversion (eol, working-tree-encoding) changes what the enforcers read. The working tree
# only when AGENT_PROTECTED_FILE points elsewhere (tests) or the repository has no commit yet (a
# scratch render). Anything else git cannot do (a missing blob, no git, a repository it refuses)
# fails, never falls back to what checkout wrote: a UTF-7 working-tree-encoding passes every check
# below and still changes every rule.
_protected_raw() {
  local rel='.github/agents/protected-paths.txt'
  if [[ "${AGENT_PROTECTED_FILE}" != "${AGENT_ROOT}/${rel}" ]]; then
    cat -- "${AGENT_PROTECTED_FILE}"
  elif git -C "${AGENT_ROOT}" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    git -C "${AGENT_ROOT}" cat-file blob "HEAD:${rel}"
  elif git -C "${AGENT_ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
    cat -- "${AGENT_PROTECTED_FILE}"
  else
    return 1
  fi
}

# _protected_rules: the file's rule lines (comments, blanks, trailing whitespace and a UTF-8 BOM
# removed, `!` kept). Exit 1, printing nothing, when the file cannot be read, holds a NUL byte or
# invalid UTF-8, or yields no rule at all: grep reads a NUL-holding stream as binary and prints
# nothing, which once left only the floor standing. The callers then close everything.
_protected_rules() {
  local tmp rules rc=1
  tmp="$(mktemp)" || return 1
  if ! _protected_raw >"${tmp}" 2>/dev/null; then
    agent_log "protected paths: cannot read ${AGENT_PROTECTED_FILE}; closing every path"
  elif (($(tr -d '\000' <"${tmp}" | wc -c) != $(wc -c <"${tmp}"))); then
    agent_log "protected paths: ${AGENT_PROTECTED_FILE} holds a NUL byte; closing every path"
  elif ! iconv -f UTF-8 -t UTF-8 <"${tmp}" >/dev/null 2>&1; then
    agent_log "protected paths: ${AGENT_PROTECTED_FILE} is not valid UTF-8; closing every path"
  else
    rules="$(cat "${tmp}")"
    rules="${rules#$'\xEF\xBB\xBF'}"
    rules="$(printf '%s\n' "${rules}" | sed -e 's/[[:space:]]*$//' | grep -v -e '^#' -e '^$')"
    if [[ -z "${rules}" ]]; then
      agent_log "protected paths: ${AGENT_PROTECTED_FILE} has no rules; closing every path"
    else
      printf '%s\n' "${rules}"
      rc=0
    fi
  fi
  rm -f "${tmp}"
  return "${rc}"
}

# protected_rules_ok: exit 0 when the rules file reads cleanly. The gate and triage check it first,
# so an unreadable file stops runs with that reason instead of refusing every path one by one.
protected_rules_ok() { _protected_rules >/dev/null 2>&1; }

# protected_patterns: the floor, then every glob in the protected-paths file (a leading `!` dropped).
# never_patterns: the floor and the file's `!` lines, which `agent:allow-protected` cannot unlock.
# When _protected_rules refuses the file both add `**`, so every path is never-open until a person
# fixes it: an unreadable list must not read as a short one.
protected_patterns() {
  local rules
  printf '%s\n' "${AGENT_NEVER_FLOOR[@]}" "${AGENT_PROTECTED_FLOOR[@]}"
  if rules="$(_protected_rules)"; then printf '%s\n' "${rules}" | sed 's/^!//'; else printf '%s\n' '**'; fi
}
never_patterns() {
  local rules
  printf '%s\n' "${AGENT_NEVER_FLOOR[@]}"
  if rules="$(_protected_rules)"; then
    printf '%s\n' "${rules}" | sed -n 's/^!//p'
  else
    printf '%s\n' '**'
  fi
}

# _matches_any <path> <pattern-function>: exit 0 when <path> matches a glob the function prints.
_matches_any() {
  local p="$1" glob re
  while IFS= read -r glob; do
    re="$(glob_to_ere "${glob}")"
    [[ "${p}" =~ ${re} ]] && return 0
  done < <("$2")
  return 1
}

# is_protected <path> / is_never <path>
is_protected() { _matches_any "$1" protected_patterns; }
is_never() { _matches_any "$1" never_patterns; }

# _hits <pattern-function>: stdin is one path per line; prints those matching a glob the function
# prints. The globs are read once, not once per path: reading the rules file is no longer cheap.
_hits() {
  local p g re res=()
  while IFS= read -r g; do res+=("$(glob_to_ere "${g}")"); done < <("$1")
  while IFS= read -r p; do
    [[ -n "${p}" ]] || continue
    for re in "${res[@]}"; do
      if [[ "${p}" =~ ${re} ]]; then printf '%s\n' "${p}"; break; fi
    done
  done
}

# never_hits: stdin is one path per line; prints those that no label can unlock.
never_hits() { _hits never_patterns; }

# protected_hits: stdin is one path per line; prints the protected ones.
protected_hits() { _hits protected_patterns; }

# closed_path_res: {"never": [...], "protected": [...]}, the same globs as is_never and is_protected,
# as the anchored regexes glob_to_ere makes, for a jq check that has no bash to call
# (agent-state.sh JQ_ISSUE_DEFS `locations_closed`). Read from the file on every call, like the rest.
closed_path_res() {
  local g never="" prot=""
  while IFS= read -r g; do never+="$(glob_to_ere "${g}")"$'\n'; done < <(never_patterns)
  while IFS= read -r g; do prot+="$(glob_to_ere "${g}")"$'\n'; done < <(protected_patterns)
  jq -cn --arg n "${never}" --arg p "${prot}" \
    '{never: ($n | split("\n") | map(select(. != ""))), protected: ($p | split("\n") | map(select(. != "")))}'
}

# --- who is trusted ----------------------------------------------------------------------------------

# The agent bot, as the APIs spell it: `<slug>[bot]` (REST) and `app/<slug>` (gh's PR and issue
# authors). No user login can hold `[`, `]` or `/`. gh spells a Bot's COMMENT author as the bare
# `<slug>` (GraphQL `author { login }`), but that is an ordinary login a user account can register,
# so it is never the bot here: gh_issue_marked spells the bot's own comments `<slug>[bot]` first.
AGENT_BOT_SLUG="$(policy '.botLogin')"
AGENT_BOT_SLUG="${AGENT_BOT_SLUG%\[bot\]}"
is_agent_bot() { case "$1" in "${AGENT_BOT_SLUG}[bot]" | "app/${AGENT_BOT_SLUG}") return 0 ;; esac; return 1; }

# mark_bot_comments <issue-json>: the JSON (one issue, or an array of them, as `gh issue view/list
# --json number,…,comments` prints it) with each comment the agent bot wrote spelled `<slug>[bot]`.
# Only an issue with a bare `<slug>` comment is read again, from REST `issues/N/comments`, whose
# `user.login` is `<slug>[bot]` and `user.type` `Bot` for the App, and whose `node_id` is gh's
# comment `id`. A bare `<slug>` comment REST does not confirm stays as it is: a person's. Exit 1
# when a read fails, so a caller never counts the bot's markers as missing because of an outage.
mark_bot_comments() {
  local out="$1" n ids
  while IFS= read -r n; do
    [[ -n "${n}" ]] || continue
    ids="$(gh api --paginate "repos/${GH_REPO}/issues/${n}/comments?per_page=100" \
      --jq ".[] | select(.user.login == \"${AGENT_BOT_SLUG}[bot]\" and .user.type == \"Bot\") | .node_id")" || return 1
    out="$(jq --argjson n "${n}" --arg s "${AGENT_BOT_SLUG}" --arg ids "${ids}" '
      ($ids | split("\n") | map(select(. != ""))) as $bot
      | def mark: if .number == $n then .comments |= map(if (.author.login // "") == $s and ((.id // "") | IN($bot[]))
          then .author.login = $s + "[bot]" else . end) else . end;
      if type == "array" then map(mark) else mark end' <<<"${out}")" || return 1
  done < <(jq -r --arg s "${AGENT_BOT_SLUG}" '(if type == "array" then .[] else . end)
    | select([.comments[]? | .author.login // ""] | index($s)) | .number' <<<"${out}")
  printf '%s\n' "${out}"
}

# gh_issue_marked view|list <gh args…>: `gh issue view|list` with mark_bot_comments applied. Every
# read whose comments decide anything (the bot's markers, who may be quoted to the model) goes
# through here; `--json` must include `number`.
gh_issue_marked() {
  local json
  json="$(gh issue "$@")" || return 1
  mark_bot_comments "${json}"
}

# actor_trusted <login>: exit 0 for the agent bot or anyone with write access or more, 1 for anyone
# else, 2 when the lookup failed (not cached, so a later call asks again). Every caller that only
# needs a yes treats 2 as no; one that must not skip a writer by mistake (newest_review: a writer's
# newer verdict) checks for it. Write access, never author_association: COLLABORATOR and MEMBER
# include read-only and triage accounts.
declare -A AGENT_TRUST_CACHE=()
actor_trusted() {
  local who="$1" perm err
  [[ -n "${who}" ]] || return 1
  is_agent_bot "${who}" && return 0
  if [[ -z "${AGENT_TRUST_CACHE[${who}]:-}" ]]; then
    err="$(mktemp)"
    if ! perm="$(gh api "repos/${GH_REPO}/collaborators/${who}/permission" --jq '.permission' 2>"${err}")"; then
      # A 404 is an answer (no such user, or not a collaborator); anything else is not.
      if ! grep -q 'HTTP 404' "${err}"; then rm -f "${err}"; return 2; fi
      perm=none
    fi
    rm -f "${err}"
    case "${perm}" in admin | maintain | write) AGENT_TRUST_CACHE[${who}]=yes ;; *) AGENT_TRUST_CACHE[${who}]=no ;; esac
  fi
  [[ "${AGENT_TRUST_CACHE[${who}]}" == yes ]]
}

# pr_allow_protected <pr>: exit 0 when agent:allow-protected is on the PR and the agent bot put it
# there (the outbox does, at creation, only when a writer allowed it on the issue); 1 when not; 2
# when the labels or the timeline cannot be read, so a caller can tell a refusal from an outage.
pr_allow_protected() {
  local labels who
  labels="$(gh api "repos/${GH_REPO}/issues/$1/labels?per_page=100" --jq '.[].name')" || return 2
  grep -Fxq agent:allow-protected <<<"${labels}" || return 1
  who="$(gh api --paginate "repos/${GH_REPO}/issues/$1/timeline?per_page=100" \
    --jq '.[] | select(.event == "labeled" and .label.name == "agent:allow-protected") | .actor.login')" || return 2
  is_agent_bot "$(tail -1 <<<"${who}")"
}

# stop_lifts <issue-or-pr>: from ONE read of its timeline, who last removed agent:hold, last
# reopened it, last added agent:pr, last removed agent:blocked and last removed agent:needs-human, as
# `unlabeled|<login>`, `reopened|<login>`, `labeled|<login>`, `cleared-blocked|<login>` and
# `cleared-needs-human|<login>` lines, only for what happened (an empty login: an event with no
# actor). Each label's removal is kept apart, so a writer's later removal of one cannot hide a triage
# account's removal of the other. The latest is taken here, not in jq: gh
# runs --jq once per page. Exit 1 when the timeline cannot be read. A label renamed or deleted
# repo-wide leaves no `unlabeled` event, so that is not seen.
stop_lifts() {
  local events kind
  events="$(gh api --paginate "repos/${GH_REPO}/issues/$1/timeline?per_page=100" \
    --jq '.[] | select(.event == "reopened" or (.event == "labeled" and .label.name == "agent:pr")
        or (.event == "unlabeled" and (.label.name | IN("agent:hold", "agent:blocked", "agent:needs-human"))))
      | "\(if .event == "unlabeled" and .label.name != "agent:hold" then "cleared-" + (.label.name | ltrimstr("agent:")) else .event end)|\(.actor.login // "")"')" \
    || return 1
  for kind in unlabeled reopened labeled cleared-blocked cleared-needs-human; do
    grep "^${kind}|" <<<"${events}" | tail -1
  done
  return 0
}

# stop_blockers <issue-or-pr> [kind...]: a writer's stop stands until a writer or the agent bot lifts
# it (the triage role can remove labels and reopen, but sits below the write-access line). Of
# stop_lifts' events (the kinds named: unlabeled, reopened, labeled, cleared; the first three by
# default, so the merge gate's call is unchanged), the
# latest of each must be by someone actor_trusted says yes to; one line per one that is not, and
# `timeline unreadable` when it cannot be read. No such event is no blocker, so the bot's own agent:pr
# at a PR's creation passes. An event with no actor is untrusted; GitHub's `ghost` (a deleted
# account) has no write access, so actor_trusted says no to it. The merge gate asks for all three
# on a PR; the coder's pick asks for `unlabeled` and `reopened` on an issue, or a triage account
# could lift a writer's hold, or reopen an issue a writer closed, and the PR that follows would carry
# no lift of its own. The fixer asks for `unlabeled` and `cleared` on a PR: a triage account could
# otherwise lift a writer's hold, or the block the fixer set when it asked a person, and the next
# red CI or review would dispatch a fix. A kind it does not know is a blocker, so a typo never reads
# as "no stop".
stop_blockers() {
  local n="$1" lifts kind who t what fix
  shift
  [[ $# -gt 0 ]] || set -- unlabeled reopened labeled
  for kind in "$@"; do
    case "${kind}" in unlabeled | reopened | labeled | cleared) ;; *) echo "stop_blockers: unknown kind '${kind}'"; return 0 ;; esac
  done
  lifts="$(stop_lifts "${n}")" || { echo "timeline unreadable"; return 0; }
  while IFS='|' read -r kind who; do
    [[ -n "${kind}" ]] || continue
    [[ " $* " == *" ${kind} "* || ( "${kind}" == cleared-* && " $* " == *" cleared "* ) ]] || continue
    case "${kind}" in
      unlabeled) what="agent:hold was removed by" fix="a writer re-adds and removes it to lift the stop" ;;
      cleared-blocked) what="agent:blocked was removed by" fix="a writer re-adds and removes it to lift the stop" ;;
      cleared-needs-human) what="agent:needs-human was removed by" fix="a writer re-adds and removes it to lift the stop" ;;
      reopened) what="it was reopened by" fix="a writer closes and reopens it to lift the stop" ;;
      labeled) what="agent:pr was added by" fix="a writer removes and re-adds it to lift the stop" ;;
    esac
    if [[ -z "${who}" ]]; then echo "${what} a deleted account, which has no write access: ${fix}"; continue; fi
    actor_trusted "${who}" </dev/null
    t=$?
    case "${t}" in
      0) ;;
      2) echo "${what} ${who}, and whether they have write access could not be read" ;;
      *) echo "${what} ${who}, who has no write access: ${fix}" ;;
    esac
  done <<<"${lifts}"
}

# label_applier <issue-or-pr> <label>: who applied <label> most recently, from the timeline.
label_applier() {
  gh api --paginate "repos/${GH_REPO}/issues/$1/timeline?per_page=100" \
    --jq ".[] | select(.event == \"labeled\" and .label.name == \"$2\") | .actor.login" | tail -1
}

# merged_prs_referencing <issue>: the numbers of MERGED pull requests in this repository whose BODY
# says `Refs #N` or closes it (`Fixes`, `Closes`, `Resolves` in GitHub's forms, `#N`, `owner/repo#N`
# or the issue URL, alone or in a list: `Fixes #979, #980 and #981`), from its timeline's
# cross-referenced events, one per line, oldest first. A PR
# that only mentions the issue elsewhere (a review comment naming a follow-up)
# does not count, nor does one in another repository or an unmerged one. Exit 1 when the timeline
# cannot be read.
merged_prs_referencing() {
  local tl
  tl="$(gh api --paginate "repos/${GH_REPO}/issues/$1/timeline?per_page=100")" || return 1
  jq -rs --arg repo "${GH_REPO}" --arg n "$1" '
    ($repo | ascii_downcase) as $r
    | ($r | gsub("(?<c>[.\\\\^$|?*+()\\[\\]{}-])"; "\\\(.c)")) as $re
    | ("(" + $re + "#|https?://github\\.com/" + $re + "/issues/|#)") as $ref
    | ("(^|[^a-z0-9_])(refs?|references|close[sd]?|fix(e[sd])?|resolve[sd]?)\\s*:?\\s+("
        + $ref + "[0-9]+(\\s*,\\s*(and\\s+)?|\\s+and\\s+|\\s+))*" + $ref + $n + "([^0-9]|$)") as $pat
    | (add // []) | .[]
    | select(.event == "cross-referenced" and .source.type == "issue"
        and (.source.issue.pull_request.merged_at // null) != null
        and ((.source.issue.repository.full_name // "") | ascii_downcase) == $r
        and ((.source.issue.body // "") | ascii_downcase | test($pat)))
    | .source.issue.number' <<<"${tl}"
}

# --- labels ------------------------------------------------------------------------------------------

# name|color|description. The one list: the workflows create what is missing on first use, and
# .github/scripts/agent-labels.sh creates all of them up front.
AGENT_LABELS=(
  "agent:ready|0e8a16|Queued for the coder agent"
  "agent:in-progress|fbca04|Locked: a coder run is working on this"
  "agent:pr-open|1d76db|An open agent PR references this issue"
  "agent:done-pending-deploy|0e8a16|Its agent PR merged; close it once the fix is live"
  "agent:candidate|c5def5|Triage thinks an agent could take it; a person decides (add agent:ready)"
  "agent:blocked|b60205|The agent stopped; its last comment says why"
  "agent:needs-human|d93f0b|Waiting on an answer in the agent inbox"
  "agent:hold|000000|Agents never touch this"
  "agent:allow-protected|5319e7|A person allowed the agent to touch protected paths"
  "agent:pr|1d76db|Pull request opened by the coder agent"
  "agent:fixing|fbca04|Locked: the fixer agent is working on this PR"
  "size: S|c2e0c6|Small: one function or file"
  "size: M|bfd4f2|Medium: a few files in one area"
  "size: L|f9d0c4|Large: not for the agent"
)

# Repo-specific labels from policy.json `extraLabels` (same name|color|description shape), so a repo's
# own workflows can share ensure_labels and agent-labels.sh without editing this file.
while IFS= read -r _extra; do
  [[ -n "${_extra}" ]] && AGENT_LABELS+=("${_extra}")
done < <(policy '(.extraLabels // [])[]')
unset _extra

# ensure_labels: create any agent label the repo does not have yet. One list call, then one create
# per missing label, so a steady-state run costs a single API request.
ensure_labels() {
  local existing entry name color desc
  existing="$(gh label list --limit 300 --json name --jq '.[].name')" || return 1
  for entry in "${AGENT_LABELS[@]}"; do
    IFS='|' read -r name color desc <<<"${entry}"
    grep -Fxq -- "${name}" <<<"${existing}" && continue
    gh label create "${name}" --color "${color}" --description "${desc}" >/dev/null || return 1
  done
}

# --- the inbox issue ---------------------------------------------------------------------------------

# inbox_issue: the number of the open issue carrying the inbox marker; creates it when there is none
# (the owner pins it by hand: pinning is not part of the App's grant). Only an issue authored by
# the agent bot or by AGENT_OWNER_LOGIN counts, so anyone who can open an issue cannot paste the marker
# into one and receive every later request. AGENT_INBOX_ISSUE (the repo variable), when set, is
# trusted outright and skips the search. inbox_find is the same lookup without the create, for a
# caller that must not open an inbox (the digest posts with a token the lookup would not trust).
# An inbox with policy.inboxRotateAt comments or more is replaced first (inbox_rotate), unless
# AGENT_INBOX_ISSUE pins it.
# inbox_list: every open issue that counts as an inbox, lowest number first, as "number author" lines.
inbox_list() {
  local marker bot
  marker="$(policy '.inboxMarker')"
  bot="$(policy '.botLogin')"
  # gh prints an App author as `app/<slug>`; accept the REST spelling too.
  gh issue list --state open --limit 300 --json number,body,author --jq "
    [.[] | select((.body | contains(\"${marker}\"))
      and ((.author.login == \"app/${bot%\[bot\]}\") or (.author.login == \"${bot}\")
           or (.author.login == \"${AGENT_OWNER_LOGIN:-}\" and \"${AGENT_OWNER_LOGIN:-}\" != \"\")))]
    | sort_by(.number) | .[] | \"\(.number) \(.author.login)\""
}

inbox_find() {
  local list
  if [[ -n "${AGENT_INBOX_ISSUE:-}" ]]; then printf '%s\n' "${AGENT_INBOX_ISSUE}"; return 0; fi
  list="$(inbox_list)" || return 1
  awk 'NR == 1 { print $1 }' <<<"${list}"
}

# inbox_create [previous]: open a new inbox issue and print its number. <previous> is the inbox it
# replaces, named in the header so its history is one click away.
inbox_create() {
  local marker body num
  marker="$(policy '.inboxMarker')"
  body="$(mktemp)"
  cat >"${body}" <<EOF
${marker}
Requests from the autonomous agents land here as comments. Answer by commenting on this issue:

| Command | Effect |
|---|---|
| \`/approve REQ-…\` | do what the request proposes |
| \`/reject REQ-… [reason]\` | leave it as it is |
| \`/rerun coder #N\` | put issue #N back in the queue and start the coder on it |
| \`/pause coder\` · \`/resume coder\` | stop or restart the coder (also resets its circuit breaker) |

Only the owner's commands are applied. Runbook: \`.github/agents/README.md\`.
EOF
  [[ -n "${1:-}" ]] && printf '\nThis inbox continues #%s, closed when it neared GitHub'"'"'s limit on comments per issue.\n' "$1" >>"${body}"
  cat >>"${body}" <<'EOF'

## Open requests
<!-- agent-inbox:open:start -->
<!-- agent-inbox:open:end -->
EOF
  num="$(gh issue create --title "Needs a human (agent inbox)" --body-file "${body}" | grep -oE '[0-9]+$')"
  rm -f "${body}"
  [[ -n "${num}" ]] || return 1
  printf '%s\n' "${num}"
}

inbox_issue() {
  local num limit count new
  # AGENT_INBOX_RESOLVED: a number this job's own inbox_issue already returned (and checked).
  if [[ -n "${AGENT_INBOX_RESOLVED:-}" ]]; then printf '%s\n' "${AGENT_INBOX_RESOLVED}"; return 0; fi
  num="$(inbox_find)" || return 1
  if [[ -z "${num}" ]]; then inbox_create; return; fi
  # GitHub refuses every new comment on an issue past about 2,500 (undocumented; HTTP 403 "Commenting
  # is disabled on issues with more than 2500 comments"), which would stop both the requests and the
  # answers. Fail open: a count that cannot be read, or a threshold of 0, leaves the inbox as it is.
  limit="$(policy '.inboxRotateAt // 2000')"
  [[ "${limit}" =~ ^[0-9]+$ && "${limit}" -gt 0 ]] || { printf '%s\n' "${num}"; return 0; }
  count="$(gh api "repos/${GH_REPO:-}/issues/${num}" --jq '.comments' 2>/dev/null)" || count=""
  if [[ "${count}" =~ ^[0-9]+$ && "${count}" -ge "${limit}" ]]; then
    if [[ -n "${AGENT_INBOX_ISSUE:-}" ]]; then
      agent_log "WARNING: inbox #${num} has ${count} comments (policy.inboxRotateAt is ${limit}), and AGENT_INBOX_ISSUE pins it, so it is not replaced. GitHub refuses comments past about 2,500: unset AGENT_INBOX_ISSUE and the agents replace it at their next request"
    elif new="$(inbox_rotate "${num}" "${count}")" && [[ "${new}" =~ ^[0-9]+$ ]]; then
      num="${new}"
    else
      agent_log "inbox: #${num} has ${count} comments and could not be replaced; it is used as it is"
    fi
  fi
  printf '%s\n' "${num}"
}

# inbox_bot_bodies <issue>: the agent bot's comment bodies on <issue>, one JSON string a line.
inbox_bot_bodies() {
  gh api --paginate "repos/${GH_REPO}/issues/$1/comments?per_page=100" \
    --jq ".[] | select(.user.login == \"$(policy '.botLogin')\") | .body | @json"
}

# inbox_rotate <old> <comments>: replace the inbox <old> with a new one; prints the inbox to use, which
# is <old> itself until the move is complete.
#   1. The new inbox is the lowest open inbox above <old>, opened here when there is none. Two jobs
#      may rotate at once: issue numbers follow creation order, so every job settles on the lowest
#      new one, and any other the bot opened above it is closed.
#   2. Every open request listed on <old> is posted again on the new inbox, its comment copied (the
#      marker line first, under the SAME id); agent-inbox.sh only looks for a request on the issue the
#      command is posted on. Only the bot's own request comment is copied, and a rerun after a partial
#      failure copies only what is missing. The copy ends with `<!-- agent-req-moved from=<old> -->`
#      (after those of earlier moves), and agent-inbox.sh refuses it when it was answered on any inbox
#      it came from, whenever that answer came.
#   3. One notice on <old> links the new inbox and carries an agent-answer marker per moved request, so
#      a command posted on <old> (agent-inbox.yml still accepts it, closed or not) cannot apply a moved
#      request a second time. Then the moved requests are listed on the new inbox and <old> is closed.
# Until the moved requests are listed, <old> stays the inbox (open, and returned here), so nobody is
# pointed at a copy and the next request retries. A request answered on its copy before then is in
# the notice and not listed; the notice's own markers are not answers. The App cannot pin issues: the
# notice asks the owner to pin the new one.
inbox_rotate() {
  local old="$1" count="$2" bot list target n who old_body old_c new_c new_body line req c note prior
  local lines="" incomplete=0 moved_mark answers='<!-- agent-answer:'
  local carried=()
  bot="$(policy '.botLogin')"
  list="$(inbox_list)" || return 1
  target="$(awk -v o="${old}" '$1 + 0 > o + 0 { print $1; exit }' <<<"${list}")"
  if [[ -z "${target}" ]]; then
    target="$(inbox_create "${old}")" || return 1
    if list="$(inbox_list)"; then
      n="$(awk -v o="${old}" '$1 + 0 > o + 0 { print $1; exit }' <<<"${list}")"
      [[ -n "${n}" ]] && target="${n}"
    fi
  fi
  while read -r n who; do
    [[ -n "${n}" && "${n}" -gt "${target}" ]] || continue
    [[ "${who}" == "app/${bot%\[bot\]}" || "${who}" == "${bot}" ]] || continue
    gh issue close "${n}" --comment "Two agent jobs replaced the inbox at the same time; this is the spare one. The inbox is #${target}." >/dev/null \
      || agent_log "inbox: could not close the spare inbox #${n}"
  done <<<"${list}"

  if ! old_body="$(gh issue view "${old}" --json body --jq '.body')" || ! old_c="$(inbox_bot_bodies "${old}")" \
    || ! new_c="$(inbox_bot_bodies "${target}")"; then
    agent_log "inbox: could not read #${old} or #${target}; #${old} stays the inbox and the next request retries"
    printf '%s\n' "${old}"
    return 0
  fi
  moved_mark="<!-- agent-inbox-moved to=${target} -->"
  # answered_on <bodies> <REQ-id>: an answer marker outside a move notice.
  answered_on() {
    jq -se --arg m "${answers}$2 -->" --arg n '<!-- agent-inbox-moved ' \
      'any(.[]; (startswith($n) | not) and contains($m))' <<<"$1" >/dev/null
  }
  new_body="$(gh issue view "${target}" --json body --jq '.body')" || new_body=""
  while IFS= read -r line; do
    line="${line%$'\r'}"
    req="${line#- \[ \] }"
    req="${req%% *}"
    [[ "${req}" == REQ-* ]] || continue
    answered_on "${old_c}" "${req}" && continue
    if ! jq -se --arg m "<!-- agent-req:${req} " 'any(.[]; startswith($m))' <<<"${new_c}" >/dev/null; then
      c="$(jq -sr --arg m "<!-- agent-req:${req} " 'map(select(startswith($m))) | .[0] // empty' <<<"${old_c}")"
      if [[ -z "${c}" ]]; then
        agent_log "inbox: ${req} is listed on #${old}, but no request comment of the bot's carries it; not moved"
        continue
      fi
      note="$(mktemp)"
      # Copied whole when it fits. A longer one is cut, so a request near GitHub's 65,536-character
      # limit still fits with the note; but cutting sanitised text can cut a code span open and make a
      # mention in it live, so the cut copy has every mention rewritten first (its marker line kept).
      {
        if [[ "$(printf '%s' "${c}" | wc -c)" -le 60000 ]]; then
          printf '%s' "${c}"
        else
          printf '%s\n' "${c%%$'\n'*}"
          printf '%s' "${c#*$'\n'}" | agent_defang | agent_cap 60000
          # The cut may drop, and agent_defang escapes, the lines naming earlier inboxes; moved_from
          # (agent-inbox.sh) needs every one of them, so they are carried over as they were.
          prior="$(grep -E '^<!-- agent-req-moved from=[0-9]+ -->$' <<<"${c}" || true)"
          [[ -z "${prior}" ]] || printf '\n\n%s' "${prior}"
        fi
        printf '\n\n_Moved from #%s, the previous inbox._\n<!-- agent-req-moved from=%s -->\n' "${old}" "${old}"
      } >"${note}"
      if ! gh issue comment "${target}" --body-file "${note}" >/dev/null; then
        agent_log "inbox: could not move ${req} to #${target}"
        incomplete=1
        rm -f "${note}"
        continue
      fi
      rm -f "${note}"
    fi
    carried+=("${req}")
    answered_on "${new_c}" "${req}" && continue
    grep -Fq -- "- [ ] ${req} " <<<"${new_body}" || lines+="${line}"$'\n'
  done < <(grep -E '^- \[ \] REQ-' <<<"${old_body}")
  if [[ "${incomplete}" == 1 ]]; then
    agent_log "inbox: not every open request reached #${target}; #${old} stays the inbox and the next request retries"
    printf '%s\n' "${old}"
    return 0
  fi

  if ! jq -se --arg m "${moved_mark}" 'any(.[]; startswith($m))' <<<"${old_c}" >/dev/null; then
    note="$(mktemp)"
    {
      printf '%s\n' "${moved_mark}"
      printf 'This inbox has %s comments, and GitHub refuses new comments on an issue past about 2,500, so the agents now use #%s. **Pin #%s by hand** and unpin this one: the agents cannot pin issues.\n\n' \
        "${count}" "${target}" "${target}"
      if [[ "${#carried[@]}" -gt 0 ]]; then
        printf 'Open requests moved to #%s, to be answered there:' "${target}"
        # shellcheck disable=SC2016 # literal markdown backticks
        printf ' `%s`' "${carried[@]}"
        printf '. A command for one of them posted here is refused as already answered.\n'
      else
        printf 'No open requests were moved.\n'
      fi
      for req in "${carried[@]}"; do printf '%s%s -->\n' "${answers}" "${req}"; done
    } >"${note}"
    if ! gh issue comment "${old}" --body-file "${note}" >/dev/null; then
      agent_log "inbox: could not post the move notice on #${old}; it stays the inbox and the next request retries"
      rm -f "${note}"
      printf '%s\n' "${old}"
      return 0
    fi
    rm -f "${note}"
  fi
  if [[ -n "${lines}" ]] && ! inbox_add_line "${target}" "${lines%$'\n'}"; then
    agent_log "inbox: the moved requests are posted on #${target}, but not listed yet; #${old} stays the inbox and the next request retries"
    printf '%s\n' "${old}"
    return 0
  fi
  gh issue close "${old}" >/dev/null || agent_log "inbox: could not close #${old}"
  agent_log "inbox: #${old} has ${count} comments; the inbox is now #${target} (pin it by hand)"
  printf '%s\n' "${target}"
}

# inbox_add_line <issue> <line> / inbox_drop_line <issue> <REQ-id>: keep the "Open requests"
# checklist in the inbox body current. Best effort by design: the request comments are the record and
# this list is the at-a-glance view, so a lost update between two writers costs a stale line, not a
# lost request. That is also why no concurrency group serialises the writers: a third queued job in
# a group CANCELS the pending second one, which would lose a ledger row or a label change instead.
# An answered request's line is removed, not ticked, so the body (capped at 65,536 characters by
# GitHub) holds only what is open; the answer is in the bot's reply comment. Both writers also drop
# any `- [x] REQ-` line, which earlier versions left behind when they ticked a line.
inbox_add_line() {
  local issue="$1" line="$2" body rc
  body="$(mktemp)"
  gh issue view "${issue}" --json body --jq '.body' >"${body}" || { rm -f "${body}"; return 1; }
  # The line goes through the environment, not `awk -v`, which decodes backslash escapes and would
  # turn a sanitised `\074!--` back into a live `<!--`.
  if grep -q '<!-- agent-inbox:open:end -->' "${body}"; then
    L="${line}" awk '/^- \[x\] REQ-/ { next }
      /<!-- agent-inbox:open:end -->/ { print ENVIRON["L"] } { print }' "${body}" >"${body}.new"
  else
    { grep -v '^- \[x\] REQ-' "${body}"; printf '\n%s\n' "${line}"; } >"${body}.new"
  fi
  gh issue edit "${issue}" --body-file "${body}.new" >/dev/null
  rc=$?
  rm -f "${body}" "${body}.new"
  return "${rc}"
}

# inbox_request <kind> <role> <issue> <one-line summary> <body-file>: post one request on the inbox
# issue and list it as open. Prints the request id. The marker line is what agent-inbox.sh looks up
# when the owner answers, so its shape is a contract: `<!-- agent-req:ID role=R issue=N kind=K -->`.
# new_req_id: REQ-YYYYMMDD-xxxx, short enough to type in a reply.
new_req_id() {
  printf 'REQ-%s-%s\n' "$(jq -rn --argjson e "$(agent_now_epoch)" '$e | strftime("%Y%m%d")')" \
    "$(od -An -N2 -tx1 /dev/urandom | tr -d ' \n')"
}

inbox_request() {
  local kind="$1" role="$2" issue="$3" summary="$4" bodyfile="$5" inbox req comment
  inbox="$(inbox_issue)" || return 1
  req="${AGENT_REQ_ID:-$(new_req_id)}"
  comment="$(mktemp)"
  {
    printf '<!-- agent-req:%s role=%s issue=%s kind=%s -->\n' "${req}" "${role}" "${issue}" "${kind}"
    printf '### %s · %s · #%s\n\n' "${req}" "${role}" "${issue}"
    cat "${bodyfile}"
  } >"${comment}"
  if ! gh issue comment "${inbox}" --body-file "${comment}" >/dev/null; then
    rm -f "${comment}"
    return 1
  fi
  rm -f "${comment}"
  inbox_add_line "${inbox}" "- [ ] ${req} · ${role} · #${issue} · ${summary}" \
    || agent_log "inbox checklist not updated; the request comment itself is posted"
  printf '%s\n' "${req}"
}

inbox_drop_line() {
  local issue="$1" req="$2" body rc
  body="$(mktemp)"
  gh issue view "${issue}" --json body --jq '.body' >"${body}" || { rm -f "${body}"; return 1; }
  R="${req}" awk 'index($0, "- [ ] " ENVIRON["R"] " ") == 1 || /^- \[x\] REQ-/ { next }
    { print }' "${body}" >"${body}.new"
  gh issue edit "${issue}" --body-file "${body}.new" >/dev/null
  rc=$?
  rm -f "${body}" "${body}.new"
  return "${rc}"
}

# --- infrastructure failures: runs that never reached the model ---------------------------------------
#
# A run whose code job failed BEFORE the model step (a 504 on a toolchain download, an apt mirror
# outage) did no agent work, so it should cost the issue no attempt, the day no run and the breaker
# no step. These helpers decide that from the run's
# jobs API (finalize, in the publish job: main's scripts, the App token, a fresh container).
#
# TRUST: once the model runs it controls its job, including the Actions runtime token, so in
# principle it could rewrite how its own steps are reported. That would let it pass a real failure
# off as an infrastructure one. So the jobs-API evidence is only accepted
# roles.<role>.infraGracePerDay times per role per UTC day (infra_grace_left); past that the run is
# counted as before, which is what makes a lasting outage still trip the breaker.

# The steps that run before the model and none of the agent's code, as anchored EREs over GitHub's
# step names (a `name:` if the step has one, else "Run <uses>", which carries the action's SHA). An
# action's ref is matched as ref characters only, never `.+`: the name ends up in a bot comment, and
# a forged one must not be able to carry markup (a marker) into it.
# NEVER here: `drop sudo` (a security failure must step the breaker), `prepare the work branch`,
# and for the fixer `project dependencies`, which runs the PR head's code (install scripts).
# Gatehand's tests/workflows/agents-workflows.test.sh keeps these equal to the workflows' own steps.
# shellcheck disable=SC2034 # read by agent-state.sh and agent-fixup.sh, which source this file
CODER_PRE_AGENT_STEPS=(
  'Set up job' 'Run actions/checkout@[A-Za-z0-9._-]+' 'agent directory' 'project system packages' 'project toolchain'
  'project dependencies' 'Run actions/download-artifact@[A-Za-z0-9._-]+'
)
# shellcheck disable=SC2034
FIXER_PRE_AGENT_STEPS=(
  'Set up job' "main's system setup" 'project system packages' 'Run actions/checkout@[A-Za-z0-9._-]+' 'agent directory'
  "main's agent setup" "exclude main's agent setup from git" 'project toolchain'
)

# pre_agent_failure <jobs-json> <job-name> <agent-step> <allowed-ere>...: pure. Prints the name of
# the step that failed and exits 0 when ALL of these hold for the one job called <job-name>: its
# <agent-step> exists and was skipped, exactly one of its steps concluded `failure`, every step
# before that one succeeded, and the failed step's name matches one of the EREs. Anything else,
# including JSON it cannot read, exits 1: the run is then counted as before.
pre_agent_failure() {
  local jobs="$1" job="$2" agent="$3" allow
  shift 3
  allow="$(printf '%s\n' "$@" | jq -R . | jq -sc .)"
  jq -re --arg job "${job}" --arg agent "${agent}" --argjson allow "${allow}" '
    [.jobs[]? | select(.name == $job)] as $j
    | if ($j | length) != 1 then empty else ($j[0].steps // [] | sort_by(.number)) end
    | . as $steps
    | [$steps[] | select(.name == $agent)] as $a
    | [$steps | to_entries[] | select(.value.conclusion == "failure")] as $failed
    | if ($a | length) == 1 and $a[0].conclusion == "skipped" and ($failed | length) == 1 then
        $failed[0].key as $i
        | $failed[0].value.name as $name
        | if ([$steps[0:$i][] | .conclusion == "success"] | all)
             and ([$allow[] | . as $re | $name | test("^(" + $re + ")$")] | any)
          then $name else empty end
      else empty end' <<<"${jobs}" 2>/dev/null
}

# infra_grace_left <role> <runs-jsonl> <day>: pure. Exit 0 when today's ledger rows for <role> hold
# fewer `counted: false` rows than roles.<role>.infraGracePerDay (0 when unset).
infra_grace_left() {
  local role="$1" runs="$2" day="$3" grace used
  grace="$(policy ".roles[\"${role}\"].infraGracePerDay // 0")"
  used="$(printf '%s\n' "${runs}" | jq -s --arg d "${day}" --arg r "${role}" \
    '[.[] | select(type == "object" and .role == $r and .counted == false and ((.started_at // "") | startswith($d)))] | length')" || return 1
  [[ "${grace}" =~ ^[0-9]+$ && "${used}" =~ ^[0-9]+$ && "${used}" -lt "${grace}" ]]
}

# take_infra_grace <role> <day>: exit 0 when this run took one of the day's infraGracePerDay units,
# 2 when other runs took them all, 1 when that cannot be told. With several coder runs at once
# (roles.coder.parallelism > 1) one outage can fail them all together, and each would read the
# ledger before any of their rows landed and find the grace unused. So each unit is also a ref,
# refs/agent-locks/grace/<role>/<day>/<k>, which GitHub creates for one caller only; it points at the
# base branch's tip and changes nothing. The sweep deletes the refs of past days.
take_infra_grace() {
  local role="$1" day="$2" grace k sha err
  grace="$(policy ".roles[\"${role}\"].infraGracePerDay // 0")"
  [[ "${grace}" =~ ^[0-9]+$ && "${grace}" -gt 0 ]] || return 2
  sha="$(gh api "repos/${GH_REPO}/commits/$(policy '.baseBranch')" --jq '.sha')" && [[ -n "${sha}" ]] || return 1
  err="$(mktemp)"
  for ((k = 1; k <= grace; k++)); do
    if jq -n --arg r "refs/agent-locks/grace/${role}/${day}/${k}" --arg s "${sha}" '{ref: $r, sha: $s}' \
      | gh api -X POST "repos/${GH_REPO}/git/refs" --input - >/dev/null 2>"${err}"; then
      rm -f "${err}"
      return 0
    fi
    if ! { grep -q 'HTTP 422' "${err}" && grep -qi 'already exists' "${err}"; }; then
      agent_log "infra: could not take a grace unit: $(head -c 200 "${err}")"
      rm -f "${err}"
      return 1
    fi
  done
  rm -f "${err}"
  return 2
}

# infra_failure <role> <job-name> <agent-step> <allowed-ere>...: prints "<evidence>|<step>" and exits
# 0 when this run (RUN_ID) failed before its model step and may go uncounted. Exits 2, printing
# "grace-used|<step>", when it did but the role's grace for today is spent; 1 otherwise.
#   preflight   PREFLIGHT_RESULT is failure, CODE_RESULT is skipped and the task snapshot did not fail
#               (SNAPSHOT_RESULT; a failed snapshot is an untrusted-change refusal, never a free run):
#               only main's code ran, so no budget applies (the coder only; the fixer's preflight
#               failures keep their own path)
#   step        CODE_RESULT is failure and the jobs API shows a pre-model failure (pre_agent_failure),
#               within the role's daily grace
# Fails closed: an unreadable jobs API or ledger means the run counts.
infra_failure() {
  local role="$1" job="$2" agent="$3" jobs month day runs step
  shift 3
  if [[ "${PREFLIGHT_RESULT:-}" == failure && "${CODE_RESULT:-}" == skipped && "${SNAPSHOT_RESULT:-}" != failure ]]; then
    echo "preflight|preflight"
    return 0
  fi
  [[ "${CODE_RESULT:-}" == failure && -n "${RUN_ID:-}" && "${RUN_ID}" != local ]] || return 1
  jobs="$(gh api "repos/${GH_REPO}/actions/runs/${RUN_ID}/jobs?per_page=100")" || { agent_log "infra: the run's jobs are unreadable; counted"; return 1; }
  step="$(pre_agent_failure "${jobs}" "${job}" "${agent}" "$@")" || return 1
  step="$(printf '%s' "${step}" | agent_oneline 120)"
  month="$(jq -rn --argjson e "$(agent_now_epoch)" '$e | strftime("%Y-%m")')"
  day="$(jq -rn --argjson e "$(agent_now_epoch)" '$e | strftime("%Y-%m-%d")')"
  # ledger_file comes from agent-state.sh, which both callers source.
  runs="$(ledger_file "runs/${month}.jsonl")" || { agent_log "infra: the ledger is unreadable; counted"; return 1; }
  if ! infra_grace_left "${role}" "${runs}" "${day}"; then
    agent_log "infra: '${step}' failed before the agent started, but today's grace for ${role} is used; counted"
    echo "grace-used|${step}"
    return 2
  fi
  # Several coder runs at once: the ledger alone cannot tell, so take a unit (take_infra_grace).
  if [[ "${role}" == coder && "$(coder_parallelism)" -gt 1 ]]; then
    take_infra_grace "${role}" "${day}"
    case $? in
      0) ;;
      2)
        agent_log "infra: '${step}' failed before the agent started, but other runs took today's grace for ${role}; counted"
        echo "grace-used|${step}"
        return 2
        ;;
      *)
        # Fails closed: counted, as with an unreadable ledger, and said as such.
        agent_log "infra: '${step}' failed before the agent started, and today's grace could not be checked; counted"
        return 1
        ;;
    esac
  fi
  echo "step|${step}"
}

# --- coder slots (roles.coder.parallelism) ------------------------------------------------------------
#
# With roles.coder.parallelism N > 1, agent-coder.yml has a `slot` input (1..N) and one concurrency
# group per slot, and its run-name ends in ` (slot k)`. GitHub keeps one running and one pending run
# per group and cancels the older pending run for a newer one, so whoever dispatches a coder run
# picks a slot with nothing in it. With N = 1 there is no slot: one group, as before.

# coder_parallelism: roles.coder.parallelism, 1 when unset or not a positive number.
coder_parallelism() {
  local n
  n="$(policy '.roles.coder.parallelism // 1')"
  [[ "${n}" =~ ^[1-9][0-9]*$ ]] || n=1
  printf '%s\n' "${n}"
}

# Stranded coder runs. GitHub can leave a dispatched run `queued` with no jobs for good: it cannot
# be cancelled, force-cancelled (409) or deleted (403). It holds no runner and no concurrency group
# (a dispatch next to it runs), but it never completes, so a kick that counted every unfinished run
# as busy dispatched nothing for as long as it stayed (17 hours on one repository). A run is
# stranded when it is `queued` (not `pending`, the state of a run waiting on its concurrency group),
# last started (run_started_at, else created_at when it is null; any other value it cannot read
# keeps the run counted) CODER_STRANDED_MINUTES or more ago, and GitHub lists
# no jobs for it. A re-run keeps its created_at but gets a fresh run_started_at, so a re-run of an
# old run is not called stranded while it waits for its first job. Anything that
# cannot be read counts as a live run: a run wrongly called stranded could let a kick start a run
# that cancels a person's waiting dispatch.
CODER_STRANDED_MINUTES=60

# coder_unfinished_runs: one compact JSON object a line per dispatched coder run that has not
# completed, {id, status, display_title, created_at, run_started_at, html_url, stranded}. Exit 1 when the runs are
# unreadable.
coder_unfinished_runs() {
  local runs list line id age jobs stranded
  runs="$(gh api "repos/${GH_REPO}/actions/workflows/agent-coder.yml/runs?event=workflow_dispatch&per_page=100" \
    --jq '.workflow_runs')" || return 1
  # Into a variable, not a process substitution, whose exit status bash drops: a list jq stops
  # reading halfway would lose the runs after the bad element and read as "fewer runs going".
  list="$(jq -c '.[] | select(.status != "completed") | {id, status, display_title, created_at, run_started_at, html_url}' \
    <<<"${runs}" 2>/dev/null)" || return 1
  jq -e 'type == "array"' >/dev/null 2>&1 <<<"${runs}" || return 1
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    stranded=false
    IFS=$'\t' read -r id age < <(jq -r --argjson now "$(agent_now_epoch)" '[(.id // "" | tostring),
      (if .status == "queued" then (try ($now - ((if .run_started_at == null then .created_at else .run_started_at end) | fromdateiso8601)) catch (-1)) else -1 end | tostring)]
      | @tsv' <<<"${line}")
    if [[ "${id}" =~ ^[0-9]+$ && "${age}" =~ ^[0-9]+$ && "${age}" -ge $((CODER_STRANDED_MINUTES * 60)) ]]; then
      jobs="$(gh api "repos/${GH_REPO}/actions/runs/${id}/jobs?per_page=1" --jq '.total_count' 2>/dev/null)" || jobs=""
      [[ "${jobs}" == 0 ]] && stranded=true
    fi
    jq -c --argjson s "${stranded}" '. + {stranded: $s}' <<<"${line}"
  done <<<"${list}"
}

# coder_live_runs: coder_unfinished_runs less the stranded ones, which are named in a ::warning::
# annotation on stderr (the runner reads workflow commands there too, and $(…) keeps stdout).
# Exit 1 when the runs are unreadable.
coder_live_runs() {
  local all
  all="$(coder_unfinished_runs)" || return 1
  jq -r 'select(.stranded) | "::warning title=stranded coder run::GitHub left coder run \(.id) (\(.html_url // "no link")) queued with no jobs since \(.run_started_at // .created_at); it is not counted as a run going. It cannot be cancelled or deleted, only ignored."' <<<"${all}" >&2
  jq -c 'select(.stranded | not) | del(.stranded)' <<<"${all}"
}

# coder_active_runs: one line per live dispatched coder run (coder_live_runs), "<slot> <status>",
# where <slot> is read from the run's title and is `?` for a title without one (a run started before
# the workflow had slots, which holds a runner but no slot's group). Exit 1 when the runs are
# unreadable.
coder_active_runs() {
  local live
  live="$(coder_live_runs)" || return 1
  jq -r '"\((.display_title // "") | (capture(" \\(slot (?<s>[0-9]+)\\)$") | .s) // "?") \(.status)"' <<<"${live}"
}

# coder_free_slots <active-runs>: pure. The slots 1..N that no active run holds, in order.
coder_free_slots() {
  local n k
  n="$(coder_parallelism)"
  for ((k = 1; k <= n; k++)); do
    grep -qE "^${k} " <<<"$1" || printf '%s\n' "${k}"
  done
}

# coder_pick_slot [slot]...: the slot a dispatch should take, for `-f slot=<k>`; nothing with N = 1.
# The first free slot; failing that, the first one with a run going but none waiting (the new run
# waits behind it and cancels nothing); failing that, nothing (the workflow's default, slot 1). The
# [slot]s are runs this caller dispatched a moment ago, which the runs list may not show yet: each
# counts as a run waiting in that slot. Exit 1 when the runs are unreadable.
coder_pick_slot() {
  local n runs k s
  n="$(coder_parallelism)"
  [[ "${n}" -gt 1 ]] || return 0
  runs="$(coder_active_runs)" || return 1
  for s in "$@"; do runs+=$'\n'"${s} queued"; done
  k="$(coder_free_slots "${runs}")"
  k="${k%%$'\n'*}"
  if [[ -z "${k}" ]]; then
    for ((k = 1; k <= n; k++)); do
      grep -qE "^${k} (queued|pending|waiting|requested)$" <<<"${runs}" || break
    done
    [[ "${k}" -le "${n}" ]] || k=""
  fi
  [[ -z "${k}" ]] || printf '%s\n' "${k}"
}

# --- repo-local extensions ----------------------------------------------------------------------------
#
# .github/agents/hooks/lib.sh, when present, is sourced last. It is the adopter's file, never the
# package's: it may add functions the scripts call when defined (agent_hook_pr_guard <labels>
# <paths-file>, agent_hook_inbox_<kind>, agent_hook_digest_sections, agent_hook_digest_done_pending,
# agent_hook_labeler_trusted) or extend AGENT_LABELS. It lives
# under .github/, which AGENT_NEVER_FLOOR keeps out of every agent PR, and every script that sources
# this file runs from the default branch's checkout.
AGENT_HOOKS_DIR="${AGENT_HOOKS_DIR:-${AGENT_ROOT}/.github/agents/hooks}"
if [[ -f "${AGENT_HOOKS_DIR}/lib.sh" ]]; then
  # shellcheck source=/dev/null
  source "${AGENT_HOOKS_DIR}/lib.sh"
fi
