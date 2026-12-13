#!/usr/bin/env bash
# tests/workflows/agents-state.test.sh
# .github/scripts/agent-state.sh: the coder's gate, its choice of issue, and the labels it leaves.
# Pinned, and why:
#   1. The gate stops on the kill switch, a missing bot id, an open breaker, the daily cap and the
#      open-PR cap, and FAILS CLOSED when the ledger cannot be read (an outage must not read as
#      "zero runs today").
#   2. Auto-pick takes the highest priority, then the oldest, and skips held, locked, size: L,
#      over-attempted and acceptance-less issues; only the BOT's lock comments count as attempts.
#      It takes an issue only if a writer applied the latest agent:ready and no non-writer renamed
#      or edited it since; only writers' comments are passed on. Nor if the latest removal of
#      agent:hold, or the latest reopen, was by anyone else (or the timeline or their access cannot
#      be read): a writer's hold or close stands until a writer lifts it; agent:pr on an issue is no
#      stop; stop_blockers refuses a kind it does not know. A named dispatch skips the rest.
#   (1b) The gate refuses a run on the default branch, and one whose runner-ref workflow is stale.
#   (1c) head_pushed_at with a PR reads only that PR's check suites (head_branch its head ref or
#      refs/pull/N/head; an Actions suite only when a workflow run of this repository made it, never
#      a fork's PR's from a branch of the same name) and is undated (3) before one exists; review_head reads the reviewed SHA
#      only from the line under the marker; request_review takes no review of another head, or of
#      none named, as the answer to a request.
#   (2d) Only `<slug>[bot]` and `app/<slug>` are the bot. gh spells a Bot's comment author as the bare
#      slug, a login a user can register, so comment reads go through gh_issue_marked, which spells
#      the App's own comments `<slug>[bot]` from REST (user.type Bot, the same node id) and fails
#      when REST cannot be read. A user holding the slug is looked up like anyone: its comments stay
#      out of the task, its locks and fast-track marker count for nothing, its labels are a person's,
#      and its hold lift or agent:allow-protected does not count.
#   (2e) show-task posts the task file on the issue, fenced longer than any backtick run in it, with
#      the `agent-task` marker the sanitiser skips, capped under maxCommentBytes; a failed post or an
#      empty task never stops the run.
#   (2c) An import whose every location is in a path the coder may not touch (a never glob, or a
#      protected one without agent:allow-protected) is skipped by the pick; a location it cannot
#      read, or none, counts as open, and so does any line of the list that is not one readable bullet;
#      a body that is not an import is never skipped this way; a dispatch by name still takes it. jq's copy of the globs
#      agrees with is_never/is_protected.
#   3. Finalize leaves exactly one state: a PR → agent:pr-open; a question or a protected path →
#      agent:blocked + agent:needs-human with an inbox request; a failure with attempts left →
#      back to agent:ready; the last failed attempt → blocked with a request. It never closes.
#   (3b) A run that failed before the model costs no attempt: the bot's no-attempt marker voids its
#      lock. The lock, the marker and the ledger row carry GitHub's run_attempt, and the marker voids
#      only the lock of the same run attempt: "Re-run all jobs" keeps the run id, and a re-run that
#      reached the model must count even when its first attempt's marker is on the issue. A lock or
#      marker without run_attempt (older) matches every attempt of its run.
#   (3c) The kick (N = 1) dispatches only when no coder run is queued or running, but a run GitHub
#      stranded (queued an hour or more with no jobs) does not count and is named in a ::warning::.
#      Fresh, in_progress, pending, with jobs, or unreadable (no id, no created_at, a failed jobs
#      call) still counts: a wrong "stranded" could cancel a person's waiting dispatch.
# AGENT_TRUST_CACHE is reset here and read by the sourced agent-state.sh.
# shellcheck disable=SC2034
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${AGENTS_ROOT:?run through tests/run.sh, which renders the package into a scratch repo}"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/agents-gh-stub.sh"
export AGENT_STATE_NO_MAIN=1
# shellcheck source=/dev/null
source "${REPO_ROOT}/.github/scripts/agent-state.sh"
set +e

pass=0
fail=0
t_pass() { printf '\033[1;32m[agents-state] PASS:\033[0m %s\n' "$*"; pass=$((pass + 1)); }
t_fail() { printf '\033[1;31m[agents-state] FAIL:\033[0m %s\n' "$*" >&2; fail=$((fail + 1)); }
expect() { if [[ "$2" == "$3" ]]; then t_pass "$1"; else t_fail "$1: expected '$3', got '$2'"; fi; }
expect_call() { if stub_gh_calls | grep -Fq -- "$2"; then t_pass "$1"; else t_fail "$1: no gh call containing '$2'"; fi; }
expect_no_call() { if stub_gh_calls | grep -Fq -- "$2"; then t_fail "$1: unexpected gh call '$2'"; else t_pass "$1"; fi; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}" "${STUB_DIR:-}"' EXIT
export GH_REPO=o/r AGENT_NOW_EPOCH=1793880000 # 2026-11-05T12:00:00Z

# --- 1. gate ---------------------------------------------------------------------------------------
expect "gate: all clear" "$(gate_decide true 123 '' 0 2 0 2 ok)" "go"
expect "gate: dispatched on the default branch" "$(gate_decide true 123 '' 0 2 0 2 default | cut -d' ' -f1)" "no-go:wrong-ref"
expect "gate: the runner ref's workflow is stale" "$(gate_decide true 123 '' 0 2 0 2 stale | cut -d' ' -f1)" "no-go:runner-ref-stale"
stub_gh_init
stub_gh_json 'api repos/o/r/contents/.github/workflows/agent-coder.yml?ref=agent-runner *' '{"sha":"aaa"}'
stub_gh_json 'api repos/o/r/contents/.github/workflows/agent-coder.yml?ref=main *' '{"sha":"aaa"}'
expect "ref: agent-runner with main's workflow is ok" "$(RUN_REF=agent-runner DEFAULT_BRANCH=main ref_state)" ok
expect "ref: main is the default branch" "$(RUN_REF=main DEFAULT_BRANCH=main ref_state)" default
expect "ref: any other branch is refused" "$(RUN_REF=feature DEFAULT_BRANCH=main ref_state)" stale
stub_gh_reset_rules
stub_gh_json 'api repos/o/r/contents/.github/workflows/agent-coder.yml?ref=agent-runner *' '{"sha":"aaa"}'
stub_gh_json 'api repos/o/r/contents/.github/workflows/agent-coder.yml?ref=main *' '{"sha":"bbb"}'
expect "ref: a workflow that differs from main's is stale" "$(RUN_REF=agent-runner DEFAULT_BRANCH=main ref_state)" stale
stub_gh_reset_rules
stub_gh_on 'api repos/o/r/contents/*' '' 1 'gh: HTTP 502'
expect "ref: an API failure is unreadable, not stale" "$(RUN_REF=agent-runner DEFAULT_BRANCH=main ref_state)" unreadable
expect "gate: an unreadable protected-paths file stops it" "$(gate_decide true 123 '' 0 2 0 2 ok unreadable | cut -d' ' -f1)" "no-go:protected-paths-unreadable"
expect "gate: an unreadable ref stops it" "$(gate_decide true 123 '' 0 2 0 2 unreadable | cut -d' ' -f1)" "no-go:ref-unreadable"
expect "gate: kill switch" "$(gate_decide false 123 '' 0 2 0 2 | cut -d' ' -f1)" "no-go:disabled"
expect "gate: unset kill switch" "$(gate_decide '' 123 '' 0 2 0 2 | cut -d' ' -f1)" "no-go:disabled"
expect "gate: bot id missing" "$(gate_decide true '' '' 0 2 0 2 | cut -d' ' -f1)" "no-go:misconfigured"
expect "gate: breaker open" "$(gate_decide true 123 2026-11-05T00:00:00Z 0 2 0 2 | cut -d' ' -f1)" "no-go:breaker-open"
expect "gate: daily cap" "$(gate_decide true 123 '' 2 2 0 2 | cut -d' ' -f1)" "no-go:daily-cap"
expect "gate: open-PR cap" "$(gate_decide true 123 '' 0 2 2 2 | cut -d' ' -f1)" "no-go:open-pr-limit"

# stub_gh_on rules for the ref check, added to every gate case below
ref_ok() {
  stub_gh_json 'api repos/o/r/contents/.github/workflows/agent-coder.yml?ref=*' '{"sha":"aaa"}'
  stub_gh_json 'pr list *' '[]'
}
run_gate() { : >"${TMP}/out"; GITHUB_OUTPUT="${TMP}/out" AGENTS_ENABLED=true AGENT_BOT_ID=123 RUN_REF=agent-runner DEFAULT_BRANCH=main cmd_gate coder >/dev/null 2>&1; }
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/state/breaker.json*' '' 1 'gh: Not Found (HTTP 404)'
stub_gh_on 'api * repos/o/r/contents/runs/2026-11.jsonl*' \
  "$(printf '%s\n%s\n' '{"role":"coder","started_at":"2026-11-05T08:00:00Z"}' '{"role":"coder","started_at":"2026-11-04T08:00:00Z"}')"
ref_ok
run_gate
expect "gate end to end: a missing ledger and one run today is a go" "$(grep '^go=' "${TMP}/out")" "go=true"
printf 'deploy/**\n' | iconv -f UTF-8 -t UTF-16 >"${TMP}/utf16-rules"
AGENT_PROTECTED_FILE="${TMP}/utf16-rules" run_gate
expect "gate end to end: an unreadable protected-paths file stops it" "$(grep '^reason=' "${TMP}/out" | cut -d' ' -f1)" "reason=protected-paths-unreadable"
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/state/breaker.json*' '{"coder":{"tripped_at":"2026-11-05T09:00:00Z"}}'
stub_gh_on 'api * repos/o/r/contents/runs/*' '' 1 'gh: Not Found (HTTP 404)'
ref_ok
run_gate
expect "gate end to end: a tripped breaker stops it" "$(grep '^go=' "${TMP}/out")" "go=false"
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/*' '' 1 'gh: HTTP 502: Bad Gateway'
run_gate
expect "gate end to end: an unreadable ledger fails closed" "$(grep '^reason=' "${TMP}/out")" "reason=ledger-unreadable"
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/state/*' '' 1 'gh: Not Found (HTTP 404)'
# The cap is policy.json's, so raising it there does not leave this test behind.
coder_cap="$(jq -r '.roles.coder.runsPerDay' "${REPO_ROOT}/.github/agents/policy.json")"
runs_today() { local i; for ((i = 0; i < $1; i++)); do printf '{"role":"coder","started_at":"2026-11-05T%02d:00:00Z"}\n' "$((i % 24))"; done; }
stub_gh_on 'api * repos/o/r/contents/runs/*' "$(runs_today "$((coder_cap - 1))")"
ref_ok
run_gate
expect "gate end to end: one run under the cap of ${coder_cap} is a go" "$(grep '^go=' "${TMP}/out")" "go=true"
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/state/*' '' 1 'gh: Not Found (HTTP 404)'
stub_gh_on 'api * repos/o/r/contents/runs/*' "$(runs_today "${coder_cap}")"
ref_ok
run_gate
expect "gate end to end: ${coder_cap} runs today hits the cap of ${coder_cap}" "$(grep '^reason=' "${TMP}/out" | cut -d' ' -f1)" "reason=daily-cap"
stub_gh_reset_rules
stub_gh_on 'api * repos/o/r/contents/state/*' '' 1 'gh: Not Found (HTTP 404)'
stub_gh_on 'api * repos/o/r/contents/runs/*' \
  "$(printf '%s\n%s\n%s\n%s\n' '{"role":"coder","started_at":"2026-11-05T08:00:00Z"}' '{"role":"coder","started_at":"2026-11-05T09:00:00Z"}' '{"role":"coder","started_at":"2026-11-05T10:00:00Z","counted":false}' '{"role":"coder","started_at":"2026-11-05T11:00:00Z"}')"
ref_ok
run_gate
expect "gate end to end: a run that never reached the model is not a run for the cap" "$(grep '^go=' "${TMP}/out")" "go=true"

# --- 2. pick ---------------------------------------------------------------------------------------
issue() { # issue <n> <created> <labels-csv> <body> [locks]
  local labels
  labels="$(jq -cn --arg l "$3" '$l | split(",") | map(select(. != "") | {name: .})')"
  jq -cn --argjson n "$1" --arg c "$2" --argjson labels "${labels}" --arg b "$4" --argjson k "${5:-0}" \
    '{number: $n, state: "OPEN", createdAt: $c, labels: $labels, body: $b,
      comments: ([range(0; $k) | {author: {login: "gatehand[bot]"}, body: "<!-- agent:lock role=coder run=1 attempt=1 expires=x -->"}]
        + [{author: {login: "outsider"}, body: "<!-- agent:lock role=coder run=9 attempt=9 expires=x -->"},
           {author: {login: "outsider"}, body: "<!-- agent:lock role=coder run=9 attempt=9 expires=x -->"}])}'
}
DONE=$'## What\nx\n\n### Done when\ny'
issues="$(jq -s . <(issue 1 2026-10-01T00:00:00Z 'agent:ready,priority: low' "${DONE}") \
  <(issue 2 2026-11-01T00:00:00Z 'agent:ready,priority: high' "${DONE}") \
  <(issue 3 2026-09-01T00:00:00Z 'agent:ready,priority: critical,agent:hold' "${DONE}") \
  <(issue 4 2026-09-01T00:00:00Z 'agent:ready,priority: critical' 'no acceptance here') \
  <(issue 5 2026-09-01T00:00:00Z 'agent:ready,priority: critical' "${DONE}" 2) \
  <(issue 6 2026-09-01T00:00:00Z 'agent:ready,priority: critical,size: L' "${DONE}") \
  <(issue 7 2026-08-01T00:00:00Z 'agent:ready,priority: high' $'## Recommendation\nz'))"
expect "pick: highest priority, then oldest; skips hold, no acceptance, 2 attempts, size L" \
  "$(pick_auto "${issues}" 2 2>/dev/null)" 7
expect "pick: the skip reasons are logged" "$(pick_auto "${issues}" 2 2>&1 >/dev/null | grep -c '^\[agent\] skip #')" 4
expect "pick: among equal priority the oldest wins" \
  "$(pick_auto "$(jq '[.[] | select(.number != 7)]' <<<"${issues}")" 2 2>/dev/null)" 2
expect "pick: nothing eligible prints nothing" \
  "$(pick_auto "$(jq '[.[] | select(.number == 3 or .number == 4)]' <<<"${issues}")" 2 2>/dev/null)" ""
expect "explicit: a named open issue is fine without acceptance" "$(explicit_ok "$(issue 4 x 'priority: low' 'none')")" ""
expect "explicit: a held issue is refused" "$(explicit_ok "$(issue 4 x 'agent:hold' "${DONE}")")" "held, locked or already has a PR"
expect "explicit: a closed issue is refused" "$(explicit_ok "$(jq '.state = "CLOSED"' <<<"$(issue 4 x '' "${DONE}")")")" "not open"

# The labeler check runs the script's real jq over raw timeline and GraphQL JSON (stub_gh_json).
ev() { jq -cn --arg e "$1" --arg l "$2" --arg a "$3" --arg t "$4" '{event: $e, label: {name: $l}, actor: {login: $a}, created_at: $t}'; }
edits() { # edits "<iso>|<login>" ... -> the GraphQL response; EDITS_TOTAL overrides totalCount
  local e a=() ; for e in "$@"; do a+=("$(jq -cn --arg at "${e%%|*}" --arg ed "${e#*|}" '{editedAt: $at, editor: {login: $ed}}')"); done
  jq -cn --argjson n "$(printf '%s\n' "${a[@]}" | jq -s .)" --argjson t "${EDITS_TOTAL:-null}" \
    '{data: {repository: {issue: {userContentEdits: {totalCount: ($t // ($n | length)), nodes: $n}}}}}'
}
labeler_case() { # labeler_case <timeline-json> <perm-of-everyone-else> [edit…] -> yes/no
  local tl="$1" perm="$2"
  shift 2
  stub_gh_reset_rules
  AGENT_TRUST_CACHE=()
  stub_gh_json 'api --paginate repos/o/r/issues/8/timeline*' "${tl}"
  stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
  stub_gh_json 'api repos/o/r/collaborators/*/permission*' "{\"permission\":\"${perm}\"}"
  if [[ $# -gt 0 ]]; then stub_gh_json 'api graphql *' "$(edits "$@")"; else stub_gh_json 'api graphql *' "$(edits)"; fi
  if [[ -n "${FT_VIEW:-}" ]]; then stub_gh_on 'issue view 8 --json number,author,createdAt,comments' "${FT_VIEW}"; fi
  # REST says who wrote each comment: IC_1 is the App's unless FT_REST says otherwise.
  local app_rest='[{"node_id":"IC_1","user":{"login":"gatehand[bot]","type":"Bot"}}]'
  stub_gh_json 'api --paginate repos/o/r/issues/8/comments*' "${FT_REST:-${app_rest}}"
  if labeler_trusted 8 2>/dev/null; then echo yes; else echo no; fi
}
# ft_view <author> [comment-author] [comment-body]: the issue view triage_fast_tracked reads. gh spells
# a Bot's comment author as the bare slug; REST (FT_REST) says whose it is.
FT_MARK='<!-- agent-triage:fast-track -->
A low-severity Claude Security finding by a writer: queued for the coder agent.'
ft_view() {
  jq -cn --arg a "$1" --arg ca "${2:-gatehand}" --arg cb "${3-${FT_MARK}}" \
    '{number: 8, author: {login: $a}, createdAt: "2026-11-05T08:00:00Z", comments: [{id: "IC_1", author: {login: $ca}, body: $cb}]}'
}
T0=2026-11-05T10:00:00Z
T1=2026-11-05T11:00:00Z
T2=2026-11-05T12:00:00Z
by() { jq -s . <(ev labeled agent:ready "$1" "${T0}"); }
expect "labeler: a write collaborator is trusted" "$(labeler_case "$(by bob)" write)" yes
expect "labeler: a read-only collaborator is not" "$(labeler_case "$(by outsider)" read)" no
expect "labeler: a triage collaborator is not" "$(labeler_case "$(by outsider)" triage)" no
expect "labeler: no labeled event at all is not" "$(labeler_case '[]' write)" no
expect "labeler: only the bot ever labelled it: not trusted" "$(labeler_case "$(by 'gatehand[bot]')" read)" no
expect "labeler: the LATEST person's agent:ready label counts" \
  "$(labeler_case "$(jq -s . <(ev labeled agent:ready owner-login 2026-11-01T00:00:00Z) <(ev labeled agent:ready outsider "${T0}"))" read)" no
expect "labeler: another label by an untrusted actor does not matter" \
  "$(labeler_case "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev labeled bug outsider "${T1}"))" read)" yes
expect "labeler: a rename by a non-writer after the label is not trusted" \
  "$(labeler_case "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev renamed '' outsider "${T1}"))" read)" no
expect "labeler: the bot's re-label does NOT reset the window over a non-writer's edit" \
  "$(labeler_case "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev renamed '' outsider "${T1}") <(ev labeled agent:ready 'gatehand[bot]' "${T2}"))" read)" no
expect "labeler: a body edit by a non-writer after the label is not trusted" \
  "$(labeler_case "$(by owner-login)" read "${T1}|outsider")" no
expect "labeler: a non-writer's edit hidden behind a writer's later edit is still caught" \
  "$(labeler_case "$(by owner-login)" read "${T1}|outsider" "${T2}|owner-login")" no
expect "labeler: a body edit before the label is fine" \
  "$(labeler_case "$(by owner-login)" read "2026-11-05T09:00:00Z|outsider")" yes
expect "labeler: a body edit by a writer after the label is fine" \
  "$(labeler_case "$(by owner-login)" read "${T1}|owner-login")" yes
expect "labeler: a non-writer's edit in the SAME second as the label counts as after it" \
  "$(labeler_case "$(by owner-login)" read "${T0}|outsider")" no
expect "labeler: a non-writer's rename in the same second as the label counts as after it" \
  "$(labeler_case "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev renamed '' outsider "${T0}"))" read)" no
expect "labeler: more edits than one page holds is not trusted" \
  "$(EDITS_TOTAL=101 labeler_case "$(by owner-login)" read)" no
# Triage's fast track: only the bot labelled it, and its fast-track comment is there.
BOTLABEL="$(jq -s . <(ev labeled agent:ready 'gatehand[bot]' "${T0}"))"
expect "fast track: the bot's label + its triage comment + a writer's own issue is trusted" \
  "$(FT_VIEW="$(ft_view owner-login)" labeler_case "${BOTLABEL}" read)" yes
expect "fast track: the triage comment written by anyone but the bot is not" \
  "$(FT_VIEW="$(ft_view owner-login outsider)" labeler_case "${BOTLABEL}" read)" no
expect "fast track: a bot comment without the fast-track marker is not" \
  "$(FT_VIEW="$(ft_view owner-login gatehand 'The coder agent picked this up.')" labeler_case "${BOTLABEL}" read)" no
expect "fast track: the bot's candidate marker is not a fast track" \
  "$(FT_VIEW="$(ft_view owner-login gatehand '<!-- agent-triage:candidate -->
A high-severity Claude Security finding: marked agent:candidate.')" labeler_case "${BOTLABEL}" read)" no
expect "fast track: an issue a read-only collaborator opened is not" \
  "$(FT_VIEW="$(ft_view outsider)" labeler_case "${BOTLABEL}" read)" no
expect "fast track: an issue the bot itself opened is not" \
  "$(FT_VIEW="$(ft_view app/gatehand)" labeler_case "${BOTLABEL}" read)" no
expect "fast track: a non-writer's edit since it was opened (even before the label) is not" \
  "$(FT_VIEW="$(ft_view owner-login)" labeler_case "${BOTLABEL}" read "2026-11-05T09:00:00Z|outsider")" no
expect "fast track: a non-writer's rename since it was opened is not" \
  "$(FT_VIEW="$(ft_view owner-login)" labeler_case "$(jq -s . <(ev renamed '' outsider 2026-11-05T09:00:00Z) <(ev labeled agent:ready 'gatehand[bot]' "${T0}"))" read)" no
expect "fast track: a writer's later edit is fine" \
  "$(FT_VIEW="$(ft_view owner-login)" labeler_case "${BOTLABEL}" read "${T1}|owner-login")" yes
# The repo's own rule (agent_hook_labeler_trusted, .github/agents/hooks/lib.sh): asked only when no
# writer's label and no fast track vouches, and its answer stands.
agent_hook_labeler_trusted() { echo "hook asked for $1" >>"${TMP}/hook-calls"; [[ "${HOOK_VOUCH:-}" == yes ]]; }
: >"${TMP}/hook-calls"
expect "labeler hook: no hook answer, only the bot labelled it: not trusted" "$(labeler_case "${BOTLABEL}" read)" no
expect "labeler hook: the hook vouches for an issue only the bot labelled" "$(HOOK_VOUCH=yes labeler_case "${BOTLABEL}" read)" yes
expect "labeler hook: it was asked about that issue" "$(sort -u "${TMP}/hook-calls")" "hook asked for 8"
: >"${TMP}/hook-calls"
expect "labeler hook: a writer's own label never asks it" "$(labeler_case "$(by owner-login)" read)" yes
expect "labeler hook: not asked when a writer's label vouches" "$(cat "${TMP}/hook-calls")" ""
# A person without write access labelled it: the hook is never the way around that, so a bot-filed
# issue (a coder follow-up) cannot be queued by a triage collaborator through a repo's rule.
expect "labeler hook: a non-writer's label is not trusted even if the hook would vouch" \
  "$(HOOK_VOUCH=yes labeler_case "$(by outsider)" triage)" no
expect "labeler hook: ...and it was not asked" "$(cat "${TMP}/hook-calls")" ""
# An unreadable timeline: no answer from the repo's rule either.
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'api --paginate repos/o/r/issues/8/timeline*' '' 1 'HTTP 502'
if HOOK_VOUCH=yes labeler_trusted 8 2>/dev/null; then t_fail "labeler hook: an unreadable timeline was trusted"; else t_pass "labeler hook: an unreadable timeline is not trusted"; fi
expect "labeler hook: ...and it was not asked" "$(cat "${TMP}/hook-calls")" ""
unset -f agent_hook_labeler_trusted
expect "fast track: a read-only collaborator's later agent:ready does not undo it" \
  "$(FT_VIEW="$(ft_view owner-login)" labeler_case "$(jq -s . <(ev labeled agent:ready 'gatehand[bot]' "${T0}") <(ev labeled agent:ready outsider "${T1}"))" read)" yes
# end to end: the higher-priority issue was labelled by a read-only collaborator, so the next one wins
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue list *' "$(jq -s . <(issue 2 2026-11-01T00:00:00Z 'agent:ready,priority: high' "${DONE}") <(issue 1 2026-10-01T00:00:00Z 'agent:ready,priority: low' "${DONE}"))"
stub_gh_json 'api --paginate repos/o/r/issues/2/timeline*' "$(by outsider)"
stub_gh_json 'api --paginate repos/o/r/issues/1/timeline*' "$(by owner-login)"
stub_gh_json 'api repos/o/r/collaborators/outsider/permission*' '{"permission":"read"}'
stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
stub_gh_json 'api graphql *' "$(edits)"
: >"${TMP}/out"
GITHUB_OUTPUT="${TMP}/out" cmd_pick "" 2>/dev/null
expect "pick: an issue queued by a read-only collaborator is passed over" "$(grep '^issue=' "${TMP}/out")" "issue=1"
# A writer's agent:hold on an issue stands until a writer lifts it: busy reads only the current label,
# so a triage account that removed it would get the issue picked, and the PR that follows carries no
# lift of its own for the merge gate to see. Same two issues, both queued by the owner; #2 ranks first.
# The stub serves a timeline of four as two pages, so the latest lift sits on the second.
pick_hold() { # pick_hold <timeline-json-for-#2> [FAIL] -> issue=N
  stub_gh_reset_rules
  AGENT_TRUST_CACHE=()
  stub_gh_on 'issue list *' "$(jq -s . <(issue 2 2026-11-01T00:00:00Z 'agent:ready,priority: high' "${DONE}") <(issue 1 2026-10-01T00:00:00Z 'agent:ready,priority: low' "${DONE}"))"
  [[ "${2:-}" == FAIL ]] && stub_gh_on 'api --paginate repos/o/r/issues/2/timeline*reopened*' '' 1 'gh: HTTP 502'
  stub_gh_json 'api --paginate repos/o/r/issues/2/timeline*' "$1"
  stub_gh_json 'api --paginate repos/o/r/issues/1/timeline*' "$(by owner-login)"
  stub_gh_on 'api repos/o/r/collaborators/lifter/permission*' '' 1 'gh: HTTP 502'
  stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
  stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"read"}'
  stub_gh_json 'api graphql *' "$(edits)"
  : >"${TMP}/out"
  GITHUB_OUTPUT="${TMP}/out" cmd_pick "" 2>"${TMP}/err"
  grep '^issue=' "${TMP}/out"
}
hold_tl() { # hold_tl <earlier lifter> <latest lifter>: queued by the owner, held and lifted twice
  jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev unlabeled agent:hold "$1" "${T1}") \
    <(ev labeled agent:hold owner-login "${T1}") <(ev unlabeled agent:hold "$2" "${T2}")
}
expect "pick: an issue whose agent:hold a triage account lifted last is passed over" "$(pick_hold "$(hold_tl owner-login outsider)")" "issue=1"
expect "pick: and the log names who lifted it" \
  "$(grep -c 'skip #2: agent:hold was removed by outsider, who has no write access' "${TMP}/err")" 1
expect "pick: a hold a writer lifted last (after a triage account's) is taken" "$(pick_hold "$(hold_tl outsider owner-login)")" "issue=2"
expect "pick: an issue never held is taken" "$(pick_hold "$(by owner-login)")" "issue=2"
expect "pick: a timeline the hold check cannot read skips the issue (fails closed)" "$(pick_hold "$(hold_tl outsider owner-login)" FAIL)" "issue=1"
expect "pick: a lifter whose access cannot be read skips the issue" "$(pick_hold "$(hold_tl owner-login lifter)")" "issue=1"
# A writer closed it (as not planned, labels left on) and a triage account reopened it.
expect "pick: an issue a triage account reopened after a writer closed it is passed over" \
  "$(pick_hold "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev closed '' owner-login "${T1}") <(ev reopened '' outsider "${T2}"))")" "issue=1"
expect "pick: and the log says who reopened it" "$(grep -c 'skip #2: it was reopened by outsider, who has no write access' "${TMP}/err")" 1
expect "pick: one a writer reopened is taken" \
  "$(pick_hold "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev closed '' outsider "${T1}") <(ev reopened '' owner-login "${T2}"))")" "issue=2"
# agent:pr on an issue means nothing to the pick: only the hold and the close are its stops.
expect "pick: agent:pr added to the issue by a triage account does not stop the pick" \
  "$(pick_hold "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev labeled agent:pr outsider "${T1}"))")" "issue=2"
# stop_blockers refuses a kind it does not know, rather than finding nothing to stop.
stub_gh_reset_rules
stub_gh_json 'api --paginate repos/o/r/issues/9/timeline*' '[]'
expect "stop_blockers: an unknown kind is a blocker, never silence" "$(stop_blockers 9 unlabeled reopend)" "stop_blockers: unknown kind 'reopend'"
# A merged PR that references the issue means it is already fixed on main (an issue was once
# picked after a merged PR had fixed it). Same two issues, both labelled by the owner; #2 ranks first.
XREF_BODY=$'## What\nx\n\nRefs #2'
xref() { # xref <pr> <merged_at|null> [repo] [body]
  jq -cn --argjson n "$1" --arg m "$2" --arg r "${3:-o/r}" --arg b "${4:-${XREF_BODY}}" \
    '{event: "cross-referenced", created_at: "2026-11-01T00:00:00Z",
      source: {type: "issue", issue: {number: $n, repository: {full_name: $r}, body: $b,
        pull_request: {url: "x", merged_at: (if $m == "null" then null else $m end)}}}}'
}
pick_with_xref() { # pick_with_xref <timeline-json-for-#2> [extra rule glob for #2's merged lookup] -> issue=N
  stub_gh_reset_rules
  AGENT_TRUST_CACHE=()
  stub_gh_on 'issue list *' "$(jq -s . <(issue 2 2026-11-01T00:00:00Z 'agent:ready,priority: high' "${DONE}") <(issue 1 2026-10-01T00:00:00Z 'agent:ready,priority: low' "${DONE}"))"
  [[ -n "${2:-}" ]] && stub_gh_on "$2" '' 1 'gh: HTTP 502'
  stub_gh_json 'api --paginate repos/o/r/issues/2/timeline*' "$1"
  stub_gh_json 'api --paginate repos/o/r/issues/1/timeline*' "$(by owner-login)"
  stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
  stub_gh_json 'api graphql *' "$(edits)"
  : >"${TMP}/out"
  GITHUB_OUTPUT="${TMP}/out" cmd_pick "" 2>"${TMP}/err"
  grep '^issue=' "${TMP}/out"
}
expect "pick: an issue a merged PR references is passed over" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 850 2026-10-27T20:51:00Z))")" "issue=1"
expect "pick: and the log names the PR" "$(grep -c 'skip #2: merged PR #850 already references it' "${TMP}/err")" 1
expect "pick: an open or closed-unmerged PR that references it does not count" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 851 null))")" "issue=2"
expect "pick: a merged PR in another repository does not count" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 9 2026-10-27T20:51:00Z other/repo))")" "issue=2"
expect "pick: a cross-reference from a plain issue does not count" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(jq -c '.source.issue |= del(.pull_request)' <<<"$(xref 1045 x)"))")" "issue=2"
expect "pick: a merged PR that only mentions the issue (a review comment's follow-up) does not count" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 851 2026-10-27T20:51:00Z o/r 'Follow-up in #2, not done here.'))")" "issue=2"
expect "pick: one whose body says Fixes o/r#2 counts" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 852 2026-10-27T20:51:00Z o/r 'Fixes o/r#2'))")" "issue=1"
expect "pick: one whose body says resolves the issue URL counts" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 853 2026-10-27T20:51:00Z o/r 'resolves https://github.com/o/r/issues/2'))")" "issue=1"
expect "pick: a batch PR's list counts (Fixes o/r#5, o/r#2.)" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 857 2026-10-27T20:51:00Z o/r 'Fixes o/r#5, o/r#2.'))")" "issue=1"
expect "pick: so does Refs #5 and #2" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 858 2026-10-27T20:51:00Z o/r 'Refs #5 and #2'))")" "issue=1"
expect "pick: a list that breaks off does not reach #2" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 859 2026-10-27T20:51:00Z o/r 'Refs #5, see #2 later'))")" "issue=2"
expect "pick: a bare number is not a reference" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 856 2026-10-27T20:51:00Z o/r 'Fixes 2 flaky tests'))")" "issue=2"
expect "pick: Refs #20 is not Refs #2" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 854 2026-10-27T20:51:00Z o/r 'Refs #20'))")" "issue=2"
expect "pick: another repo's #2 is not this one" \
  "$(pick_with_xref "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(xref 855 2026-10-27T20:51:00Z o/r 'Fixes other/r#2'))")" "issue=2"
expect "pick: a timeline the merged-PR check cannot read skips the issue (fails closed)" \
  "$(pick_with_xref "$(by owner-login)" 'api --paginate repos/o/r/issues/2/timeline?per_page=100')" "issue=1"
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue view 2 *' "$(issue 2 2026-11-01T00:00:00Z 'agent:ready' "${DONE}")"
stub_gh_json 'api --paginate repos/o/r/issues/2/timeline*' "$(jq -s . <(xref 850 2026-10-27T20:51:00Z))"
: >"${TMP}/out"
GITHUB_OUTPUT="${TMP}/out" cmd_pick 2 2>/dev/null
expect "pick: a dispatch that names the issue still takes it" "$(grep '^issue=' "${TMP}/out")" "issue=2"
# --- 2c. an import whose every location is closed to the coder --------------------------------------
# A Claude Security import names its files in `## Locations`. When the coder may touch none of them,
# a run can only end blocked: three in a row once did, and tripped the breaker. The pick (and its
# re-check after a claim; the kick with parallelism above 1) skips such an issue; a dispatch by name
# still takes it. The
# fixture list has a non-floor `!` glob and a plain glob, so the file is read, not just the floor.
printf '%s\n' 'CLAUDE.md' '!ops/**' 'deploy/**' '!db/*.sql' '!db/v?/x' >"${TMP}/closed-paths"
saved_protected="${AGENT_PROTECTED_FILE}"
AGENT_PROTECTED_FILE="${TMP}/closed-paths"
locbody() { # locbody <bullet>...: an import-shaped body; a bullet starting `=` is used as written
  local b=$'> Imported from Claude Security.\n\n## Description\n\nx\n\n## Locations\n\n' l
  for l in "$@"; do
    if [[ "${l}" == =* ]]; then b+="${l#=}"$'\n'; else b+="- [\`${l}:10-20\`](https://github.com/o/r/blob/abc/${l}#L10-L20)"$'\n'; fi
  done
  printf '%s\n## Recommendation\n\nFix it.\n' "${b}"
}
closed_of() { # closed_of <labels-csv> <bullet>... -> the closed paths, space-separated, or "open"
  local labels="$1"
  shift
  jq -r --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS}"'locations_closed($res) // ["open"] | join(" ")' \
    <<<"$(issue 9 x "${labels}" "$(locbody "$@")")"
}
expect "closed: every location under .github/" "$(closed_of '' .github/workflows/a.yml .github/scripts/b.sh)" ".github/scripts/b.sh .github/workflows/a.yml"
expect "closed: a never glob from the file counts (not just the floor)" "$(closed_of '' .github/a.yml ops/run.sh)" ".github/a.yml ops/run.sh"
expect "closed: a protected glob counts while the issue has no agent:allow-protected" \
  "$(closed_of '' .github/a.yml deploy/x.sh)" ".github/a.yml deploy/x.sh"
expect "closed: with agent:allow-protected the protected one is open" "$(closed_of 'agent:allow-protected' .github/a.yml deploy/x.sh)" open
expect "closed: but agent:allow-protected opens no never path" "$(closed_of 'agent:allow-protected' .github/a.yml ops/x.sh)" ".github/a.yml ops/x.sh"
expect "closed: one location the coder may change makes it open" "$(closed_of '' .github/a.yml src/app.ts)" open
expect "closed: a bullet it cannot read as a path counts as open" "$(closed_of '' .github/a.yml '=- somewhere in the workflows')" open
# Paths every glob would close, so only the path filter makes them open.
expect "closed: a path with a space counts as open" "$(closed_of '' '.github/my file.yml')" open
expect "closed: an absolute path counts as open" "$(closed_of '' .github/a.yml /x/CLAUDE.md)" open
# Each odd line names a closed path, so only reading it as unread can make the issue open.
for odd in '  - [`.github/b.yml:5`](u)' '1. [`.github/b.yml:5`](u)' '+ [`.github/b.yml:5`](u)' 'Also .github/b.yml' '```' '- [`.github/b.yml:5`] (u)'; do
  expect "closed: a line it cannot read as one bullet (${odd}) counts as open" "$(closed_of '' .github/a.yml "=${odd}")" open
done
expect "closed: a body that is not a Claude Security import is never skipped this way" \
  "$(jq -r --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS}"'locations_closed($res) // "open"' \
    <<<"$(issue 9 x '' "$(locbody .github/a.yml | tail -n +2)")")" open
expect "closed: a .. path counts as open" "$(closed_of '' .github/a.yml .github/../src/a.ts)" open
expect "closed: no Locations section is open" \
  "$(jq -r --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS}"'locations_closed($res) // "open"' <<<"$(issue 9 x '' "${DONE}")")" open
expect "closed: an empty Locations section is open" "$(closed_of '')" open
expect "closed: bullets after the next ## heading are not locations" \
  "$(closed_of '' .github/a.yml '=' '=## Notes' '=' '=- [`src/x.ts:1-2`](u)')" ".github/a.yml"
expect "closed: a ### heading inside the section does not end it (and, unread, counts as open)" \
  "$(closed_of '' .github/a.yml '=### More' '=- [`src/b.ts:1`](u)')" open
expect "closed: CRLF line ends are read" \
  "$(jq -r --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS}"'locations_closed($res) // ["open"] | join(" ")' \
    <<<"$(jq -c '.body |= gsub("\n"; "\r\n")' <<<"$(issue 9 x '' "$(locbody .github/a.yml)")")")" ".github/a.yml"
# One matcher, two engines: jq reads glob_to_ere's regexes the way bash's =~ does.
agree=ok
for p in .github/a.yml .github .githubx/a ops/a ops opsx/a deploy/a/b.sh deploy CLAUDE.md docs/CLAUDE.md a/.claude/x \
  .mcp.json src/a.ts README.md .agents-main .agents-main/x 'src/a+b(c).ts' 'x.github/a' \
  db/a.sql db/x/a.sql db/.sql db/a.sqlx db/v1/x db/v12/x db/v/x; do
  want=open
  if is_never "${p}" || is_protected "${p}"; then want=closed; fi
  got="$(jq -rn --arg p "${p}" --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS}"'if ($p | closed_path($res; false)) then "closed" else "open" end')"
  [[ "${got}" == "${want}" ]] || { agree="${p}: bash ${want}, jq ${got}"; break; }
done
expect "closed: jq's check agrees with is_never/is_protected on every path tried" "${agree}" ok
# The pick: the closed issue ranks first, so only the skip keeps it from being taken.
closed_issues="$(jq -s . <(issue 1 2026-09-01T00:00:00Z 'agent:ready,priority: critical' "$(locbody .github/workflows/a.yml deploy/x.sh)") \
  <(issue 2 2026-10-01T00:00:00Z 'agent:ready,priority: low' "$(locbody .github/workflows/a.yml src/app.ts)"))"
expect "pick: an issue whose every location is closed is passed over" "$(pick_auto "${closed_issues}" 2 2>/dev/null)" 2
expect "pick: and the log says why, naming the paths" \
  "$(pick_auto "${closed_issues}" 2 2>&1 >/dev/null | grep -c 'skip #1: every location it names is in a path an agent may not touch (.github/workflows/a.yml, deploy/x.sh)')" 1
expect "pick: with agent:allow-protected on it, the same issue is taken" \
  "$(pick_auto "$(jq '.[0].labels += [{name: "agent:allow-protected"}]' <<<"${closed_issues}")" 2 2>/dev/null)" 1
expect "explicit: a dispatch by name still takes it" "$(explicit_ok "$(jq -c '.[0]' <<<"${closed_issues}")")" ""
AGENT_PROTECTED_FILE="${saved_protected}"
# snapshot: writers' comments only, from one fetch, re-checked after it
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' \
  '{"number":7,"title":"t","body":"b","labels":[],"comments":[{"author":{"login":"owner-login"},"body":"writer says"},{"author":{"login":"outsider"},"body":"reader says"}]}'
stub_gh_json 'api repos/o/r/collaborators/outsider/permission*' '{"permission":"read"}'
stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
stub_gh_json 'api --paginate repos/o/r/issues/7/timeline*' '[]'
stub_gh_json 'api graphql *' "$(edits)"
cmd_snapshot 7 "${TMP}/task.md" "${T0}" 2>/dev/null
expect "snapshot: a writer's comment is in the task" "$(grep -c 'writer says' "${TMP}/task.md")" 1
expect "snapshot: a read-only commenter's is not" "$(grep -c 'reader says' "${TMP}/task.md")" 0
stub_gh_reset_rules
stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' '{"number":7,"title":"t","body":"b","labels":[],"comments":[]}'
stub_gh_json 'api repos/o/r/collaborators/outsider/permission*' '{"permission":"read"}'
stub_gh_json 'api --paginate repos/o/r/issues/7/timeline*' '[]'
stub_gh_json 'api graphql *' "$(edits "${T1}|outsider")"
AGENT_TRUST_CACHE=()
if cmd_snapshot 7 "${TMP}/task2.md" "${T0}" 2>/dev/null; then t_fail "snapshot: an outsider's edit since the run started was not caught"; else t_pass "snapshot: an outsider's edit since the run started fails it"; fi
# The read-back runs AFTER the fetch, or it checks the issue as it was before the read.
stub_gh_reset_rules
stub_gh_reset_calls
stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' '{"number":7,"title":"t","body":"b","labels":[],"comments":[]}'
stub_gh_json 'api --paginate repos/o/r/issues/7/timeline*' '[]'
stub_gh_json 'api graphql *' "$(edits)"
cmd_snapshot 7 "${TMP}/task3.md" "${T0}" 2>/dev/null
view_at="$(stub_gh_calls | grep -n '^issue view 7 ' | head -1 | cut -d: -f1)"
gql_at="$(stub_gh_calls | grep -n '^api graphql ' | tail -1 | cut -d: -f1)"
if [[ -n "${view_at}" && -n "${gql_at}" && "${gql_at}" -gt "${view_at}" ]]; then
  t_pass "snapshot: the edit check runs after the fetch"
else
  t_fail "snapshot: the edit check (call ${gql_at:-none}) does not follow the fetch (call ${view_at:-none})"
fi
# A failed sanitize leaves no copy of the issue behind: the fixer's task file is a mktemp.
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' '{"number":7,"title":"t","body":"b","labels":[],"comments":[]}'
mkdir -p "${TMP}/failing" && printf '#!/usr/bin/env bash\nexit 1\n' >"${TMP}/failing/agent-sanitize-input.sh"
saved_script_dir="${SCRIPT_DIR}"
SCRIPT_DIR="${TMP}/failing"
if cmd_snapshot 7 "${TMP}/task4.md" "${T0}" 2>/dev/null; then t_fail "snapshot: a failed sanitize passed"; else t_pass "snapshot: a failed sanitize fails it"; fi
SCRIPT_DIR="${saved_script_dir}"
expect "snapshot: a failed sanitize leaves no issue JSON behind" "$([[ -e "${TMP}/task4.md.json" ]] && echo left || echo gone)" gone
# snap_case <since> <timeline-json> [edit…] -> yes/no: which window the read-back checks.
snap_case() {
  local since="$1" tl="$2"
  shift 2
  stub_gh_reset_rules
  AGENT_TRUST_CACHE=()
  stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' '{"number":7,"title":"t","body":"b","labels":[],"comments":[],"createdAt":"2026-11-01T00:00:00Z"}'
  stub_gh_json 'api --paginate repos/o/r/issues/7/timeline*' "${tl}"
  stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
  stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"read"}'
  if [[ $# -gt 0 ]]; then stub_gh_json 'api graphql *' "$(edits "$@")"; else stub_gh_json 'api graphql *' "$(edits)"; fi
  if cmd_snapshot 7 "${TMP}/snap.md" "${since}" 2>/dev/null; then echo yes; else echo no; fi
}
expect "snapshot (auto-pick): an outsider's edit after the trusted label fails it" \
  "$(snap_case label "$(by owner-login)" "${T1}|outsider")" no
expect "snapshot (auto-pick): untouched since the trusted label passes" "$(snap_case label "$(by owner-login)")" yes
expect "snapshot (named): an outsider's edit after the owner's label fails it, though it predates the run" \
  "$(snap_case "${T2}" "$(by owner-login)" "${T1}|outsider")" no
expect "snapshot (named): with only the bot's label, an outsider's edit at any time refuses (window from creation)" \
  "$(snap_case "${T2}" "$(by 'gatehand[bot]')" "${T1}|outsider")" no
expect "snapshot (named): with no label at all, the same" "$(snap_case "${T2}" '[]' "${T1}|outsider")" no
expect "snapshot (named): with no label and only writers' edits, it passes" "$(snap_case "${T2}" '[]' "${T1}|owner-login")" yes
expect "snapshot (named): a person's label after the run started does not shrink the window" \
  "$(snap_case "${T0}" "$(jq -s . <(ev labeled agent:ready owner-login "${T2}"))" "${T1}|outsider")" no
T3=2026-11-05T13:00:00Z
expect "snapshot (named): a later label by a non-writer does not move the window past an outsider's edit" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev labeled agent:ready outsider "${T2}"))" "${T1}|outsider")" no
expect "snapshot (named): nor does a later label by a workflow token" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev labeled agent:ready 'github-actions[bot]' "${T2}"))" "${T1}|outsider")" no
expect "snapshot (named): with no writer's label, the oldest person's label anchors it, not the run's start" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready outsider "${T0}"))" "${T2}|outsider")" no
expect "snapshot (named): an outsider re-labelling after their own edit does not move the fallback" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready outsider "${T0}") <(ev labeled agent:ready outsider "${T2}"))" "${T1}|outsider")" no
# A failed permission lookup must not read as "no writer labelled it" and widen the window.
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue view 7 --json number,title,body,labels,author,comments,createdAt' '{"number":7,"title":"t","body":"b","labels":[],"comments":[]}'
stub_gh_json 'api --paginate repos/o/r/issues/7/timeline*' "$(by owner-login)"
stub_gh_on 'api repos/o/r/collaborators/*/permission*' '' 1 'gh: HTTP 502'
stub_gh_json 'api graphql *' "$(edits "${T1}|outsider")"
if cmd_snapshot 7 "${TMP}/snap.md" "${T3}" 2>/dev/null; then
  t_fail "snapshot (named): a failed permission lookup let an outsider's edit through"
else
  t_pass "snapshot (named): a failed permission lookup still checks from the owner's label"
fi
expect "snapshot (named): the owner re-applying the label after an edit vouches for it" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready owner-login "${T0}") <(ev labeled agent:ready owner-login "${T2}"))" "${T1}|outsider")" yes
expect "snapshot (named): a later label by a writer does move it" \
  "$(snap_case "${T3}" "$(jq -s . <(ev labeled agent:ready outsider "${T0}") <(ev labeled agent:ready owner-login "${T2}"))" "${T1}|outsider")" yes

# --- 2d. who the agent bot is -----------------------------------------------------------------------
# gh spells a Bot's COMMENT author as the bare slug, which is a login any user account can register.
# Only `<slug>[bot]` and `app/<slug>` are the bot; gh_issue_marked spells the App's own comments
# `<slug>[bot]` from REST (user.type Bot, the same node id) and leaves a user's bare slug alone.
for l in 'gatehand[bot]' 'app/gatehand'; do
  if is_agent_bot "${l}"; then t_pass "is_agent_bot: ${l} is the bot"; else t_fail "is_agent_bot: ${l} is not the bot"; fi
done
if is_agent_bot gatehand; then t_fail "is_agent_bot: the bare slug passed as the bot"; else t_pass "is_agent_bot: the bare slug is not the bot"; fi
stub_gh_reset_rules
stub_gh_reset_calls
AGENT_TRUST_CACHE=()
stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"read"}'
if actor_trusted gatehand; then t_fail "actor_trusted: a read-only user holding the bare slug was trusted"; else t_pass "actor_trusted: a user holding the bare slug is not trusted without write access"; fi
expect_call "actor_trusted: ...its access is looked up like anyone's" "collaborators/gatehand/permission"
IMPOSTOR='{"number":9,"comments":[
  {"id":"IC_a","author":{"login":"gatehand"},"body":"<!-- agent:lock role=coder run=1 attempt=1 expires=x -->","createdAt":"2026-11-05T09:00:00Z"},
  {"id":"IC_b","author":{"login":"gatehand"},"body":"<!-- agent:lock role=coder run=2 attempt=1 expires=x -->","createdAt":"2026-11-05T09:30:00Z"},
  {"id":"IC_c","author":{"login":"owner-login"},"body":"a writer","createdAt":"2026-11-05T10:00:00Z"}]}'
IMPOSTOR_REST='[{"node_id":"IC_a","user":{"login":"gatehand[bot]","type":"Bot"}},{"node_id":"IC_b","user":{"login":"gatehand","type":"User"}},{"node_id":"IC_c","user":{"login":"owner-login","type":"User"}}]'
stub_gh_reset_rules
stub_gh_json 'api --paginate repos/o/r/issues/9/comments*' "${IMPOSTOR_REST}"
marked="$(mark_bot_comments "${IMPOSTOR}")"
expect "marked: the App's comment is spelled <slug>[bot]" "$(jq -r '.comments[0].author.login' <<<"${marked}")" 'gatehand[bot]'
expect "marked: a user's bare slug stays a person's" "$(jq -r '.comments[1].author.login' <<<"${marked}")" gatehand
expect "marked: so only the App's lock counts as an attempt" "$(jq -r "${JQ_ISSUE_DEFS} locks" <<<"${marked}")" 1
expect "unmarked: a bare-slug lock counts for nothing" "$(jq -r "${JQ_ISSUE_DEFS} locks" <<<"${IMPOSTOR}")" 0
stub_gh_reset_calls
marked="$(mark_bot_comments "[${IMPOSTOR}, {\"number\":10,\"comments\":[{\"id\":\"IC_d\",\"author\":{\"login\":\"owner-login\"},\"body\":\"b\"}]}]")"
expect "marked (a list): the App's comment of #9" "$(jq -r '.[0].comments[0].author.login' <<<"${marked}")" 'gatehand[bot]'
expect_no_call "marked (a list): an issue with no bare-slug comment is not read again" "issues/10/comments"
stub_gh_reset_rules
stub_gh_on 'api --paginate repos/o/r/issues/9/comments*' '' 1 'gh: HTTP 502'
if mark_bot_comments "${IMPOSTOR}" >/dev/null 2>&1; then t_fail "marked: an unreadable REST read passed"; else t_pass "marked: an unreadable REST read fails, never counts as no lock"; fi
stub_gh_reset_rules
stub_gh_on 'issue view 9 --json number,state,title,body,labels,createdAt,comments' "${IMPOSTOR}"
stub_gh_json 'api --paginate repos/o/r/issues/9/comments*' "${IMPOSTOR_REST}"
expect "gh_issue_marked: a view comes back marked" \
  "$(gh_issue_marked view 9 --json number,state,title,body,labels,createdAt,comments | jq -r '[.comments[].author.login] | join(",")')" 'gatehand[bot],gatehand,owner-login'
# The task: the impostor's comments are a person's (no write access), so they stay out.
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_on 'issue view 9 --json number,title,body,labels,author,comments,createdAt' \
  "$(jq -c '.title = "t" | .body = "b" | .labels = [] | .createdAt = "2026-11-01T00:00:00Z"
    | .comments[0].body = "said by the App" | .comments[1].body = "said by the impostor"' <<<"${IMPOSTOR}")"
stub_gh_json 'api --paginate repos/o/r/issues/9/comments*' "${IMPOSTOR_REST}"
stub_gh_json 'api --paginate repos/o/r/issues/9/timeline*' "$(by owner-login)"
stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"read"}'
stub_gh_json 'api graphql *' "$(edits)"
if cmd_snapshot 9 "${TMP}/imp.md" label 2>/dev/null && grep -q 'said by the App' "${TMP}/imp.md" && ! grep -q 'said by the impostor' "${TMP}/imp.md"; then
  t_pass "snapshot: the App's comment is in the task, the bare-slug user's is not"
else
  t_fail "snapshot: $(cat "${TMP}/imp.md" 2>/dev/null | tail -5)"
fi
expect "fast track: the marker from a user holding the bare slug is not the bot's" \
  "$(FT_REST='[{"node_id":"IC_1","user":{"login":"gatehand","type":"User"}}]' FT_VIEW="$(ft_view owner-login)" labeler_case "${BOTLABEL}" read)" no
expect "fast track: nor when REST cannot say whose it is" \
  "$(FT_REST='[]' FT_VIEW="$(ft_view owner-login)" labeler_case "${BOTLABEL}" read)" no
stub_gh_reset_rules
stub_gh_json 'api --paginate repos/o/r/issues/8/timeline*' "$(jq -s . <(ev labeled agent:ready gatehand "${T0}") <(ev labeled agent:ready 'gatehand[bot]' "${T1}"))"
expect "person_labels: a label by a user holding the bare slug is a person's; the App's is not" "$(person_labels 8)" "gatehand|${T0}"
stub_gh_reset_rules
AGENT_TRUST_CACHE=()
stub_gh_json 'api --paginate repos/o/r/issues/8/timeline*' "$(jq -s . <(ev unlabeled agent:hold gatehand "${T0}"))"
stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"triage"}'
expect "stop_blockers: a hold lifted by a user holding the bare slug still stands" \
  "$(stop_blockers 8 unlabeled)" "agent:hold was removed by gatehand, who has no write access: a writer re-adds and removes it to lift the stop"
stub_gh_reset_rules
stub_gh_json 'api repos/o/r/issues/8/labels*' '[{"name":"agent:allow-protected"}]'
stub_gh_json 'api --paginate repos/o/r/issues/8/timeline*' "$(jq -s . <(ev labeled agent:allow-protected gatehand "${T0}"))"
pr_allow_protected 8
expect "pr_allow_protected: agent:allow-protected added by a user holding the bare slug opens nothing" "$?" 1

# --- 2e. the task, shown to the person who vouched for it ---------------------------------------------
# show-task posts task.md on the issue, fenced, with a marker the sanitiser skips. The fence is
# longer than any backtick run in the task, the text is capped, and a failed post is not fatal.
stub_gh_reset_rules
stub_gh_reset_calls
printf 'line one\n```\nfenced ```` four\n```\n' >"${TMP}/task-show.md"
RUN_ID=4242 cmd_show_task 9 "${TMP}/task-show.md"
body="$(stub_gh_last_body 'issue comment 9 *')"
expect "show-task: one comment, with the agent-task marker first" "$(head -1 <<<"${body}")" "<!-- agent-task run=4242 -->"
expect "show-task: fenced longer than the task's longest backtick run" "$(grep -c '^````` text$' <<<"${body}")" 1
expect "show-task: the task inside, as written" "$(grep -c '^fenced ```` four$' <<<"${body}")" 1
stub_gh_reset_calls
: >"${TMP}/task-empty.md"
cmd_show_task 9 "${TMP}/task-empty.md"
expect_no_call "show-task: an empty task posts nothing" "issue comment 9"
python3 -c 'print("x" * 70000)' >"${TMP}/task-big.md"
stub_gh_reset_calls
cmd_show_task 9 "${TMP}/task-big.md"
expect "show-task: a long task is capped under maxCommentBytes" \
  "$(( $(stub_gh_last_body 'issue comment 9 *' | wc -c) <= $(policy '.maxCommentBytes') ))" 1
stub_gh_on 'issue comment 9 *' '' 1 'gh: HTTP 502'
cmd_show_task 9 "${TMP}/task-show.md" 2>/dev/null
expect "show-task: a failed post is logged, not fatal" "$?" 0

# --- 3. finalize -----------------------------------------------------------------------------------
expect "plan: pr-opened (allow-protected is one-shot)" "$(finalize_plan pr-opened '' 1 2)" "agent:pr-open|agent:in-progress,agent:allow-protected|"
expect "plan: blocked" "$(finalize_plan blocked '' 1 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|blocked"
expect "plan: refused on a protected path files a 'protected' request" "$(finalize_plan refused 'protected:scripts/x.sh' 1 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|protected"
expect "plan: refused on a never path stops and asks" "$(finalize_plan refused 'never:.github/actions/x' 1 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|blocked"
expect "plan: refused otherwise retries" "$(finalize_plan refused 'bad title' 1 2)" "agent:ready|agent:in-progress,agent:allow-protected|"
expect "plan: failed with attempts left retries" "$(finalize_plan failed 'x' 1 2)" "agent:ready|agent:in-progress,agent:allow-protected|"
expect "plan: the last failed attempt asks" "$(finalize_plan failed 'x' 2 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|failed"
expect "plan: an untrusted change is never re-queued by the bot" "$(finalize_plan refused 'untrusted-change: x' 1 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|untrusted"
expect "plan: an untrusted change on the last attempt is the same" "$(finalize_plan refused 'untrusted-change: x' 2 2)" "agent:blocked,agent:needs-human|agent:in-progress,agent:allow-protected|untrusted"
expect "plan: a run that never reached the model is re-queued and keeps allow-protected" "$(finalize_plan failed 'x' 2 2 false)" "agent:ready|agent:in-progress|"

git init -q --bare "${TMP}/ledger.git"
export LEDGER_REMOTE="${TMP}/ledger.git" AGENT_LEDGER_BACKOFF=0 AGENT_INBOX_ISSUE=99 AGENT_REQ_ID=REQ-20261105-abcd
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
labels_all="$(printf '%s\n' "${AGENT_LABELS[@]}" | cut -d'|' -f1)"
finalize_with() { # finalize_with <outcome> <attempt> [reason]
  stub_gh_reset_calls
  stub_gh_reset_rules
  stub_gh_on 'label list *' "${labels_all}"
  stub_gh_on 'issue view 7 --json labels *' "${ISSUE_LABELS:-agent:in-progress}"
  stub_gh_on 'issue view 99 --json body *' $'intro\n<!-- agent-inbox:open:start -->\n<!-- agent-inbox:open:end -->'
  if [[ -n "${FIN_EXTRA:-}" ]]; then "${FIN_EXTRA}"; fi
  if [[ -n "${JOBS_FAIL:-}" ]]; then stub_gh_on 'api repos/o/r/actions/runs/*/jobs*' '' 1 'gh: HTTP 502'; fi
  if [[ -n "${JOBS:-}" ]]; then stub_gh_json 'api repos/o/r/actions/runs/*/jobs*' "${JOBS}"; fi
  # One second per finalize: two finalizes at the same instant would write the same row, which the
  # ledger then keeps once (agent-ledger.sh _append_row), and ledger_rows reads the newest.
  AGENT_NOW_EPOCH=$((AGENT_NOW_EPOCH + 1))
  OUTCOME="$1" ATTEMPT="$2" REASON="${3:-}" ISSUE=7 RUN_ID="${FIN_RUN:-555}" FINAL_DIR="${TMP}/final" \
    PR_URL=https://github.com/o/r/pull/42 PR_NUMBER=42 cmd_finalize >/dev/null 2>&1
}
mkdir -p "${TMP}/final"
finalize_with pr-opened 1
expect_call "pr-opened: agent:pr-open replaces agent:in-progress" "issue edit 7 --add-label agent:pr-open --remove-label agent:in-progress"
expect_no_call "pr-opened: no inbox request" "issue comment 99"
expect "pr-opened: a ledger row was written" \
  "$(git --git-dir="${TMP}/ledger.git" show agent-ledger:runs/2026-11.jsonl | jq -r 'select(.run_id=="555") | "\(.outcome) \(.issue) \(.pr)"')" "pr-opened 7 42"
# Three runs (556-558) in a row without a PR: the breaker counts each run's failure once.
FIN_RUN=556 finalize_with failed 1 "the code job ended as failure"
expect_call "failed with attempts left: back to agent:ready" "issue edit 7 --add-label agent:ready --remove-label agent:in-progress"
expect_no_call "failed with attempts left: no inbox request" "issue comment 99"
printf 'Fixing this needs scripts/runner-bootstrap.sh.\n' >"${TMP}/final/blocked.md"
FIN_RUN=557 finalize_with blocked 1
expect_call "blocked: agent:blocked + agent:needs-human" "issue edit 7 --add-label agent:blocked --add-label agent:needs-human --remove-label agent:in-progress"
req="$(stub_gh_last_body 'issue comment 99 *')"
expect "blocked: the inbox request carries the marker agent-inbox.sh looks up" \
  "$(head -1 <<<"${req}")" "<!-- agent-req:REQ-20261105-abcd role=coder issue=7 kind=blocked -->"
expect "blocked: the request names its own id in the commands" "$(grep -c '/approve REQ-20261105-abcd' <<<"${req}")" 1
expect "blocked: the agent's note is quoted" "$(grep -c '^> Fixing this needs' <<<"${req}")" 1
expect_call "blocked: the request is listed in the inbox body" "issue edit 99 --body-file"
rm -f "${TMP}/final/blocked.md"
FIN_RUN=558 finalize_with failed 2 "x"
expect_call "last attempt failed: blocked" "issue edit 7 --add-label agent:blocked --add-label agent:needs-human --remove-label agent:in-progress"
if stub_gh_any_body "<!-- agent-req:REQ-20261105-abcd role=coder issue=7 kind=failed -->"; then
  t_pass "last attempt failed: a 'failed' request"
else
  t_fail "last attempt failed: no 'failed' request was posted"
fi
# failed, blocked, failed: three runs in a row without a PR, the policy threshold.
if stub_gh_any_body "kind=breaker -->"; then
  t_pass "the third run in a row without a PR trips the breaker and files a breaker request"
else
  t_fail "three runs without a PR filed no breaker request"
fi
expect_no_call "finalize never closes an issue" "issue close"
finalize_with failed 1 $'two\nlines @claude'
if stub_gh_any_body "two lines @-claude"; then t_pass "finalize: the reason is posted as one sanitised line"; else t_fail "finalize: the reason was posted raw"; fi
finalize_with refused 1 "untrusted-change: someone without write access changed the issue"
expect_call "untrusted change: blocked, not re-queued" "issue edit 7 --add-label agent:blocked --add-label agent:needs-human --remove-label agent:in-progress"
note="$(stub_gh_last_body 'issue comment 7 *')"
# shellcheck disable=SC2016 # the backticks are literal markdown in the comment text
if grep -Fq 're-apply `agent:ready` yourself' <<<"${note}" && grep -Fq '/rerun coder #7' <<<"${note}" && ! grep -q 'back in the queue\|No attempts left' <<<"${note}"; then
  t_pass "untrusted change: the issue comment says to re-apply the label yourself"
else
  t_fail "untrusted change: the issue comment was '${note}'"
fi
if stub_gh_any_body "kind=untrusted -->"; then t_pass "untrusted change: an 'untrusted' inbox note is filed"; else t_fail "untrusted change: no inbox note"; fi

# --- 3b. a run that failed before the model step costs nothing (agent-lib.sh infra_failure) ---------
# The code job's steps as agent-coder.yml names them; the jobs API reports a composite action as one
# step under its `name:`. A 504 on a toolchain download fails 'project toolchain'. codesteps moves
# the one failure to another step.
CODE_STEPS=('Set up job' 'Run actions/checkout@v7' 'agent directory' 'project system packages' 'project toolchain'
  'project dependencies' 'Run actions/download-artifact@v8' 'prepare the work branch' 'drop sudo' 'implement'
  'package the work' 'Run actions/upload-artifact@v7')
codesteps() { # codesteps <failed-step> [job-name]
  printf '%s\n' "${CODE_STEPS[@]}" | jq -R . | jq -sc --arg f "$1" --arg j "${2:-implement (agent)}" '
    (index($f)) as $i | to_entries
    | map({number: (.key + 1), name: .value,
           conclusion: (if .key < $i then "success" elif .key == $i then "failure" else "skipped" end)})
    + [{number: 30, name: "Post Run actions/checkout@v7", conclusion: "success"}, {number: 33, name: "Complete job", conclusion: "success"}]
    | {jobs: [{name: "preflight (gate, pick, lock)", conclusion: "success", steps: []},
              {name: $j, conclusion: "failure", steps: .}]}'
}
expect "pre-agent: a toolchain download failure qualifies" "$(pre_agent_failure "$(codesteps 'project toolchain')" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}")" "project toolchain"
expect "pre-agent: so does a pinned action's step name" "$(CODE_STEPS[1]='Run actions/checkout@b906affcce14559ad1aafd4ab0e942779e9f58b1'; pre_agent_failure "$(codesteps 'Run actions/checkout@b906affcce14559ad1aafd4ab0e942779e9f58b1')" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}")" "Run actions/checkout@b906affcce14559ad1aafd4ab0e942779e9f58b1"
expect "pre-agent: main's own dependency install qualifies for the coder" "$(pre_agent_failure "$(codesteps 'project dependencies')" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}")" "project dependencies"
for st in 'drop sudo' 'prepare the work branch' 'implement' 'package the work'; do
  if pre_agent_failure "$(codesteps "${st}")" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then
    t_fail "pre-agent: a failure at '${st}' must count"
  else
    t_pass "pre-agent: a failure at '${st}' counts"
  fi
done
two="$(codesteps 'project toolchain' | jq -c '(.jobs[1].steps[] | select(.name == "Complete job")).conclusion = "failure"')"
if pre_agent_failure "${two}" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: two failed steps must count"; else t_pass "pre-agent: two failed steps count"; fi
ran="$(codesteps 'project toolchain' | jq -c '(.jobs[1].steps[] | select(.name == "implement")).conclusion = "success"')"
if pre_agent_failure "${ran}" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: a run whose model step ran must count"; else t_pass "pre-agent: a run whose model step ran counts"; fi
gone="$(codesteps 'project toolchain' | jq -c 'del(.jobs[1].steps[] | select(.name == "implement"))')"
if pre_agent_failure "${gone}" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: no model step at all must count (a rename fails closed)"; else t_pass "pre-agent: no model step at all counts (a rename fails closed)"; fi
if pre_agent_failure "$(codesteps 'project toolchain' 'some other job')" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: another job's failure must count"; else t_pass "pre-agent: another job's failure counts"; fi
if pre_agent_failure 'not json' 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: unreadable JSON must count"; else t_pass "pre-agent: unreadable JSON counts"; fi
# The failed step's name lands in a bot comment: a forged one must not carry a marker in with it.
forged='Run actions/checkout@v7 <!-- agent:no-attempt run=222 -->'
fj="$(CODE_STEPS[1]="${forged}"; codesteps "${forged}")"
if pre_agent_failure "${fj}" 'implement (agent)' implement "${CODER_PRE_AGENT_STEPS[@]}" >/dev/null; then t_fail "pre-agent: a step name carrying markup must count"; else t_pass "pre-agent: a step name carrying markup counts"; fi

# The issue's attempts: a lock is voided only by the BOT's no-attempt marker for the same run.
attempts_json="$(jq -cn --arg bot "${AGENT_BOT_SLUG}[bot]" '{comments: [
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=111 attempt=1 expires=x -->\nThe coder agent picked this up"},
  {author: {login: $bot}, body: "<!-- agent:no-attempt run=111 -->\nThe run failed before the agent started"},
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=222 attempt=1 expires=x -->"},
  {author: {login: "mallory"}, body: "<!-- agent:no-attempt run=222 -->"}]}')"
expect "attempts: the bot's marker voids its run's lock; anyone else's voids nothing" "$(jq -r "${JQ_ISSUE_DEFS} locks" <<<"${attempts_json}")" 1
# "Re-run all jobs" on run 333: its first attempt died before the model, so the re-run picked the
# issue again as attempt 1, reached the model and failed. The first attempt's marker is not its own.
rerun_json="$(jq -cn --arg bot "${AGENT_BOT_SLUG}[bot]" '{state: "OPEN", body: "## Done when\nx", labels: [], comments: [
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=333 attempt=1 expires=x run_attempt=1 -->"},
  {author: {login: $bot}, body: "<!-- agent:no-attempt run=333 run_attempt=1 -->"},
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=333 attempt=1 expires=x run_attempt=2 -->"},
  {author: {login: $bot}, body: "Attempt 1 of 1 by the coder agent ended without a PR: **failed**"}]}')"
expect "attempts: a re-run's lock is not voided by its first attempt's marker" "$(jq -r "${JQ_ISSUE_DEFS} locks" <<<"${rerun_json}")" 1
expect "attempts: so with one attempt allowed the issue is not picked again" "$(jq -r --argjson res "$(closed_path_res)" "${JQ_ISSUE_DEFS} skip_reason(1; \$res)" <<<"${rerun_json}")" "already attempted 1 times"
expect "attempts: a marker voids its own run attempt's lock" \
  "$(jq -c '.comments += [{author: {login: "'"${AGENT_BOT_SLUG}"'[bot]"}, body: "<!-- agent:no-attempt run=333 run_attempt=2 -->"}]' <<<"${rerun_json}" | jq -r "${JQ_ISSUE_DEFS} locks")" 0
old_json="$(jq -cn --arg bot "${AGENT_BOT_SLUG}[bot]" '{comments: [
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=444 attempt=1 expires=x run_attempt=2 -->"},
  {author: {login: $bot}, body: "<!-- agent:no-attempt run=444 -->"},
  {author: {login: $bot}, body: "<!-- agent:lock role=coder run=445 attempt=1 expires=x -->"},
  {author: {login: $bot}, body: "<!-- agent:no-attempt run=445 run_attempt=3 -->"}]}')"
expect "attempts: a marker or lock without run_attempt matches any attempt of its run" "$(jq -r "${JQ_ISSUE_DEFS} locks" <<<"${old_json}")" 0

ledger_rows() { git --git-dir="${TMP}/ledger.git" show agent-ledger:runs/2026-11.jsonl | jq -c 'select(.run_id == "555")' | tail -1; }
coder_breaker() { git --git-dir="${TMP}/ledger.git" show agent-ledger:state/breaker.json | jq -r '.coder.consecutive // 0'; }
both=$'agent:in-progress\nagent:allow-protected'
ISSUE_LABELS="${both}" CODE_RESULT=failure JOBS="$(codesteps 'implement')" finalize_with failed 1 "the code job ended as failure"
expect_call "control: a counted failure takes the one-shot allow-protected off" "--remove-label agent:allow-protected"
before="$(coder_breaker)"
ISSUE_LABELS="${both}" CODE_RESULT=failure JOBS="$(codesteps 'project toolchain')" finalize_with failed 2 "the code job ended as failure"
expect_call "infra: back to agent:ready even on the last attempt" "issue edit 7 --add-label agent:ready --remove-label agent:in-progress"
expect_no_call "infra: and allow-protected stays, since its attempt never happened" "--remove-label agent:allow-protected"
note="$(stub_gh_last_body 'issue comment 7 *')"
expect "infra: the issue comment starts with the bot's no-attempt marker" "$(head -1 <<<"${note}")" "<!-- agent:no-attempt run=555 -->"
if grep -Fq '**project toolchain**' <<<"${note}"; then t_pass "infra: and names the failed step"; else t_fail "infra: the comment was '${note}'"; fi
expect_no_call "infra: no inbox request" "issue comment 99"
expect "infra: the ledger row is not counted and names the step" "$(ledger_rows | jq -r '"\(.counted) \(.infra_step) \(.outcome)"')" "false project toolchain failed"
expect "infra: no breaker step" "$(coder_breaker)" "${before}"
RUN_ATTEMPT=2 CODE_RESULT=failure JOBS="$(codesteps 'project toolchain')" finalize_with failed 1 "the code job ended as failure"
expect "infra: on a re-run the marker names its run attempt" "$(stub_gh_last_body 'issue comment 7 *' | head -1)" "<!-- agent:no-attempt run=555 run_attempt=2 -->"
expect "infra: and so does the ledger row" "$(ledger_rows | jq -r '"\(.run_attempt) \(.counted)"')" "2 false"
RUN_ATTEMPT='2 -->' CODE_RESULT=failure JOBS="$(codesteps 'project toolchain')" finalize_with failed 1 "the code job ended as failure"
expect "infra: a run attempt that is not a number is left out" "$(stub_gh_last_body 'issue comment 7 *' | head -1)" "<!-- agent:no-attempt run=555 -->"
CODE_RESULT=failure JOBS="$(codesteps 'implement')" finalize_with failed 1 "the code job ended as failure"
expect "infra: a failure of the model step itself is counted" "$(ledger_rows | jq -r '"\(.counted) \(.infra_step)"')" "true null"
CODE_RESULT=failure JOBS_FAIL=1 finalize_with failed 1 "the code job ended as failure"
expect "infra: unreadable jobs are counted (fails closed)" "$(ledger_rows | jq -r .counted)" true
PREFLIGHT_RESULT=failure CODE_RESULT=skipped finalize_with failed 1 "the code job ended as skipped"
expect "infra: a preflight failure is not counted, with no budget" "$(ledger_rows | jq -r '"\(.counted) \(.infra_step)"')" "false preflight"
expect_no_call "infra: and needs no jobs API" "actions/runs/"
SNAPSHOT_RESULT=failure PREFLIGHT_RESULT=failure CODE_RESULT=skipped finalize_with failed 1 "the code job ended as skipped"
expect "infra: a preflight whose snapshot failed is never a free run" "$(ledger_rows | jq -r .counted)" true
CODE_RESULT=failure JOBS="$(codesteps 'project toolchain')" finalize_with refused 1 "untrusted-change: someone without write access changed the issue"
expect_call "infra: an untrusted change is still blocked, never reclassified" "issue edit 7 --add-label agent:blocked --add-label agent:needs-human --remove-label agent:in-progress"
expect_no_call "infra: and its jobs are not read" "actions/runs/"
grace_used() { stub_gh_on 'api * repos/o/r/contents/runs/*' '{"run_id":"9","role":"coder","started_at":"2026-11-05T08:00:00Z","counted":false}'; }
FIN_EXTRA=grace_used CODE_RESULT=failure JOBS="$(codesteps 'project toolchain')" finalize_with failed 1 "the code job ended as failure"
expect "infra: past the day's grace the run is counted, and the reason says why" "$(ledger_rows | jq -r '"\(.counted) \(.reason)"')" "true infrastructure (project toolchain); today's grace is used, so it counts"
expect "infra: the coder's daily grace is one" "$(policy '.roles.coder.infraGracePerDay')" 1

# A breaker request names the role that tripped, so its /resume resets the right breaker.
if ROLE=fixer request_body breaker 0 "3 fixer runs in a row ended without a push" /dev/null | grep -Fq '/resume fixer'; then
  t_pass "breaker request: the fixer's names /resume fixer"
else
  t_fail "breaker request: the fixer's does not name /resume fixer"
fi
if ROLE=fixer request_body breaker 0 "x" /dev/null | grep -q 'coder'; then t_fail "breaker request: the fixer's mentions the coder"; else t_pass "breaker request: and never the coder"; fi

# head_pushed_at: the head's first check suite, unless the PR was force-pushed back to it later. With
# a PR, only that PR's suites (head_branch its head ref or refs/pull/N/head): a commit another branch
# pushed earlier reached this PR only when this PR's own suites say, and before any exists the head
# is undated (exit 3), never dated by the other branch or the committer date.
SHA=cccccccccccccccccccccccccccccccccccccccc
pushed_case() { # pushed_case <graphql-json|FAIL> [own-suites-json]
  local own=',{"id":1,"head_branch":"fix/agent-x","created_at":"2026-11-05T10:05:00Z"},{"id":2,"head_branch":"refs/pull/44/head","created_at":"2026-11-05T10:00:00Z"}'
  [[ $# -lt 2 ]] || own="$2"
  stub_gh_reset_rules
  stub_gh_json 'api repos/o/r/commits/*/check-suites*' '{"check_suites":[{"created_at":"2026-11-05T10:05:00Z"},{"created_at":"2026-11-05T10:00:00Z"}]}'
  stub_gh_json 'api --paginate repos/o/r/commits/*/check-suites*' "{\"check_suites\":[{\"id\":3,\"head_branch\":\"fix/agent-other\",\"created_at\":\"2026-11-05T09:00:00Z\"}${own}]}"
  local runs='{"workflow_runs":[{"check_suite_id":1,"head_repository":{"full_name":"o/r"}},{"check_suite_id":2,"head_repository":{"full_name":"o/r"}},{"check_suite_id":3,"head_repository":{"full_name":"o/r"}}]}'
  stub_gh_json 'api --paginate repos/o/r/actions/runs?head_sha=*' "${RUNS:-${runs}}"
  if [[ "$1" == FAIL ]]; then stub_gh_on 'api graphql *' '' 1 'gh: HTTP 502'; else stub_gh_json 'api graphql *' "$1"; fi
}
fp() { jq -cn --arg t "$1" --arg o "$2" '{data: {repository: {pullRequest: {timelineItems: {nodes: [{createdAt: $t, afterCommit: {oid: $o}}]}}}}}'; }
pushed_case "$(fp 2026-11-05T11:10:00Z "${SHA}")"
expect "head_pushed_at: without a PR, the first check suite" "$(head_pushed_at "${SHA}")" 2026-11-05T10:00:00Z
expect "head_pushed_at: a later force-push back to this SHA is when it came back" "$(head_pushed_at "${SHA}" 44 fix/agent-x)" 2026-11-05T11:10:00Z
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)"
expect "head_pushed_at: a force-push to another SHA before the first suite does not count" "$(head_pushed_at "${SHA}" 44 fix/agent-x)" 2026-11-05T10:00:00Z
expect "head_pushed_at: another branch's earlier suite on the same commit is not this PR's push" "$(head_pushed_at "${SHA}" 45 fix/agent-other)" 2026-11-05T09:00:00Z
# Left by a force-push to another SHA after its first suite, then back by a fast-forward: the head
# came back after that force-push, dated by the PR's first suite since, undated until there is one.
pushed_case "$(fp 2026-11-05T10:02:00Z dddddddddddddddddddddddddddddddddddddddd)"
expect "head_pushed_at: back by a push after a force-push away: the PR's first suite since" "$(head_pushed_at "${SHA}" 44 fix/agent-x)" 2026-11-05T10:05:00Z
pushed_case "$(fp 2026-11-05T11:10:00Z dddddddddddddddddddddddddddddddddddddddd)"
head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1
expect "head_pushed_at: back after a force-push away, no suite since: undated (3), not its first suite" "$?" 3
pushed_case "$(jq -cn --arg s "${SHA}" '{data: {repository: {pullRequest: {timelineItems: {nodes: [
  {createdAt: "2026-11-05T11:10:00Z", afterCommit: {oid: $s}}, {createdAt: "2026-11-05T11:20:00Z", afterCommit: {oid: "dddddddddddddddddddddddddddddddddddddddd"}}]}}}}}')"
head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1
expect "head_pushed_at: an earlier force-push back to it does not hide a later one away" "$?" 3
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)" ',{"id":1,"head_branch":"fix/agent-x","created_at":"2026-11-05T10:05:00Z"}'
expect "head_pushed_at: the PR's branch suite dates it, not the earlier one of another branch" "$(head_pushed_at "${SHA}" 44 fix/agent-x)" 2026-11-05T10:05:00Z
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)" ',{"id":2,"head_branch":"refs/pull/44/head","created_at":"2026-11-05T10:00:00Z"}'
expect "head_pushed_at: a suite tagged refs/pull/44/head is the PR's" "$(head_pushed_at "${SHA}" 44 fix/agent-x)" 2026-11-05T10:00:00Z
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)" ''
head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1
expect "head_pushed_at: no suite of the PR on the head yet: undated (3), not the other branch's time" "$?" 3
pushed_case FAIL
if head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1; then t_fail "head_pushed_at: an unreadable timeline reads as fine"; else t_pass "head_pushed_at: an unreadable timeline fails"; fi
pushed_case "$(fp 2026-11-05T08:00:00Z "${SHA}")"
stub_gh_on 'api --paginate repos/o/r/commits/*/check-suites*' '' 1 'gh: HTTP 502'
stub_gh_reset_rules
stub_gh_on 'api --paginate repos/o/r/commits/*/check-suites*' '' 1 'gh: HTTP 502'
head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1
expect "head_pushed_at: unreadable suites fail (1)" "$?" 1
if head_pushed_at "${SHA}" 44 >/dev/null 2>&1; then t_fail "head_pushed_at: a PR without its head ref was dated"; else t_pass "head_pushed_at: a PR without its head ref is not dated"; fi
# pr_head_suites: an Actions suite is the PR's only when a workflow run of this repository made it.
# A fork's PR from a branch named like #44's, on the same commit, tags its suite with the bare name.
export RUNS='{"workflow_runs":[{"check_suite_id":1,"head_repository":{"full_name":"o/r"}},{"check_suite_id":4,"head_repository":{"full_name":"fork/r"}}]}'
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)" \
  ',{"id":1,"head_branch":"fix/agent-x","created_at":"2026-11-05T10:05:00Z","app":{"slug":"github-actions"}},{"id":4,"head_branch":"fix/agent-x","created_at":"2026-11-05T09:30:00Z","app":{"slug":"github-actions"}},{"id":5,"head_branch":"fix/agent-x","created_at":"2026-11-05T09:40:00Z","app":{"slug":"github-actions"}},{"id":6,"head_branch":"fix/agent-x","created_at":"2026-11-05T09:50:00Z","app":{"slug":"cursor"}}'
expect "pr_head_suites: a fork's run's suite and a run-less Actions suite are not the PR's; another app's is" \
  "$(pr_head_suites "${SHA}" 44 fix/agent-x)" $'1 2026-11-05T10:05:00Z github-actions\n6 2026-11-05T09:50:00Z cursor'
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)" \
  ',{"id":4,"head_branch":"fix/agent-x","created_at":"2026-11-05T09:30:00Z","app":{"slug":"github-actions"}}'
head_pushed_at "${SHA}" 44 fix/agent-x >/dev/null 2>&1
expect "head_pushed_at: a fork's suite alone leaves the head undated (3)" "$?" 3
unset RUNS
pushed_case "$(fp 2026-11-05T08:00:00Z dddddddddddddddddddddddddddddddddddddddd)"
stub_gh_reset_rules
stub_gh_json 'api --paginate repos/o/r/commits/*/check-suites*' '{"check_suites":[{"id":1,"head_branch":"fix/agent-x","created_at":"2026-11-05T10:05:00Z"}]}'
stub_gh_on 'api --paginate repos/o/r/actions/runs?head_sha=*' '' 1 'gh: HTTP 502'
if pr_head_suites "${SHA}" 44 fix/agent-x >/dev/null 2>&1; then t_fail "pr_head_suites: unreadable runs read as fine"; else t_pass "pr_head_suites: unreadable runs fail"; fi
# review_head: the line the post-review job writes under the marker, and only there.
rh() { printf '%s' "$1" >"${TMP}/rh.md"; review_head "${TMP}/rh.md"; }
expect "review_head: the SHA under the marker" "$(rh $'<!-- verify-pr-review -->\n<!-- verify-pr-head sha='"${SHA}"$' -->\n\n### Verdict\nApprove')" "${SHA}"
expect "review_head: CRLF line ends too" "$(rh $'<!-- verify-pr-review -->\r\n<!-- verify-pr-head sha='"${SHA}"$' -->\r\n')" "${SHA}"
expect "review_head: the line anywhere else is not it" "$(rh $'<!-- verify-pr-review -->\n\n<!-- verify-pr-head sha='"${SHA}"' -->')" ""
expect "review_head: not under the marker" "$(rh $'x\n<!-- verify-pr-head sha='"${SHA}"' -->')" ""
expect "review_head: a short SHA is none" "$(rh $'<!-- verify-pr-review -->\n<!-- verify-pr-head sha=ccccccc -->')" ""
expect "review_head: a long one is none" "$(rh $'<!-- verify-pr-review -->\n<!-- verify-pr-head sha='"${SHA}"'c -->')" ""
expect "review_head: no line, nothing" "$(rh $'<!-- verify-pr-review -->\n\n### Verdict\nApprove')" ""
# review_runs reads every page, from the day before the push on.
stub_gh_reset_calls
stub_gh_reset_rules
review_runs 44 2026-11-05T10:00:00Z >/dev/null 2>&1
expect_call "review_runs: every page, from the day before the push" \
  "api --paginate repos/o/r/actions/workflows/claude-code-review.yml/runs?per_page=100&created=%3E%3D2026-11-04"
# actor_trusted: a failed lookup is neither yes nor no, and is not cached.
AGENT_TRUST_CACHE=()
stub_gh_reset_rules
stub_gh_on 'api repos/o/r/collaborators/bob/permission*' '' 1 'gh: HTTP 502'
actor_trusted bob 2>/dev/null
expect "actor_trusted: a failed lookup says so (2)" "$?" 2
stub_gh_reset_rules
stub_gh_json 'api repos/o/r/collaborators/bob/permission*' '{"permission":"write"}'
if actor_trusted bob; then t_pass "actor_trusted: and is asked again, not cached as no"; else t_fail "actor_trusted: a failed lookup was cached"; fi
stub_gh_reset_rules
stub_gh_on 'api repos/o/r/collaborators/nobody/permission*' '' 1 'gh: Not Found (HTTP 404)'
actor_trusted nobody 2>/dev/null
expect "actor_trusted: a 404 is a no (1)" "$?" 1
# cmd_kick: the schedule's dispatch, never on top of a queued or running coder run.
kick_case() { # kick_case <runs-json> [rc]
  stub_gh_reset_calls
  stub_gh_reset_rules
  if [[ "${2:-0}" != 0 ]]; then stub_gh_on 'api repos/o/r/actions/workflows/agent-coder.yml/runs*' '' "$2" 'gh: HTTP 502'
  else stub_gh_json 'api repos/o/r/actions/workflows/agent-coder.yml/runs*' "$1"; fi
  cmd_kick >/dev/null 2>&1
  echo "$?" >"${TMP}/kick.rc"
}
kick_case '{"workflow_runs":[{"status":"completed"},{"status":"completed"}]}'
expect_call "kick: nothing queued or running: an auto-pick run is dispatched on the runner ref" "workflow run agent-coder.yml --ref agent-runner"
expect_call "kick: counting dispatched runs only" "agent-coder.yml/runs?event=workflow_dispatch"
for st in queued in_progress waiting pending requested; do
  kick_case "{\"workflow_runs\":[{\"status\":\"completed\"},{\"status\":\"${st}\"}]}"
  expect_no_call "kick: a coder run ${st}: no dispatch (it would cancel a pending one)" "workflow run"
done
kick_case '' 1
expect "kick: an unreadable run list fails" "$(cat "${TMP}/kick.rc")" 1
stub_gh_reset_calls
stub_gh_reset_rules
stub_gh_on 'api repos/o/r/actions/workflows/agent-coder.yml/runs*' ''
cmd_kick >/dev/null 2>&1
expect "kick: an answer that is not a run list fails too" "$?" 1
expect_no_call "kick: and dispatches nothing" "workflow run"
# A run GitHub stranded: queued for an hour or more with no jobs (sproobo-v6 run 45652338490 stayed
# so 17 hours, and the kick dispatched nothing all that time). It is not counted, and is named in a
# warning; a run that is fresh, running, pending on its group, has jobs or cannot be read still is.
run_json() { # run_json <id> <status> <created_at> [run_started_at]
  jq -cn --argjson i "$1" --arg s "$2" --arg c "$3" --arg r "${4:-}" \
    '{id: $i, status: $s, created_at: $c, display_title: "Agent coder: auto pick", html_url: "https://github.com/o/r/actions/runs/\($i)"}
     + (if $r == "" then {} else {run_started_at: $r} end)'
}
kick_jobs_case() { # kick_jobs_case <runs> <jobs-json|fail>: <runs> are run_json lines
  stub_gh_reset_calls
  stub_gh_reset_rules
  if [[ "$2" == fail ]]; then stub_gh_on 'api repos/o/r/actions/runs/*/jobs*' '' 1 'gh: HTTP 502'
  else stub_gh_json 'api repos/o/r/actions/runs/*/jobs*' "$2"; fi
  stub_gh_json 'api repos/o/r/actions/workflows/agent-coder.yml/runs*' "$(jq -sc '{workflow_runs: .}' <<<"$1")"
  # The clock as at the top: finalize_with moves it a second per call.
  AGENT_NOW_EPOCH=1793880000 cmd_kick >/dev/null 2>"${TMP}/kick.err"
  echo "$?" >"${TMP}/kick.rc"
}
OLD=2026-11-05T10:00:00Z # two hours before the pinned clock (12:00Z)
NO_JOBS='{"total_count":0,"jobs":[]}'
kick_jobs_case "$(run_json 111 queued "${OLD}")" "${NO_JOBS}"
expect_call "kick: a run queued two hours with no jobs is stranded: the kick dispatches" "workflow run agent-coder.yml --ref agent-runner"
expect_call "kick: after asking GitHub for that run's jobs" "api repos/o/r/actions/runs/111/jobs"
if grep -Fq '::warning title=stranded coder run::GitHub left coder run 111 (https://github.com/o/r/actions/runs/111) queued with no jobs since 2026-11-05T10:00:00Z' "${TMP}/kick.err"; then
  t_pass "kick: the stranded run is named in a warning annotation"
else t_fail "kick: no warning naming the stranded run in: $(cat "${TMP}/kick.err")"; fi
expect "kick: and exits 0" "$(cat "${TMP}/kick.rc")" 0
kick_jobs_case "$(run_json 112 queued 2026-11-05T11:01:00Z)" "${NO_JOBS}"
expect_no_call "kick: a run queued 59 minutes with no jobs is busy" "workflow run"
expect_no_call "kick: and its jobs are not asked for" "actions/runs/112/jobs"
kick_jobs_case "$(run_json 113 queued 2026-11-05T11:00:00Z)" "${NO_JOBS}"
expect_call "kick: one queued exactly 60 minutes with no jobs is stranded" "workflow run agent-coder.yml"
kick_jobs_case "$(run_json 114 queued "${OLD}")" '{"total_count":1}'
expect_no_call "kick: an old queued run that has a job (waiting for a runner) is busy" "workflow run"
kick_jobs_case "$(run_json 115 in_progress "${OLD}")" "${NO_JOBS}"
expect_no_call "kick: an old in_progress run is busy" "workflow run"
expect_no_call "kick: and its jobs are not asked for" "actions/runs/115/jobs"
kick_jobs_case "$(run_json 116 pending "${OLD}")" "${NO_JOBS}"
expect_no_call "kick: an old run pending on its concurrency group is busy, jobs or not" "workflow run"
kick_jobs_case "$(run_json 117 queued "${OLD}")" fail
expect_no_call "kick: an old queued run whose jobs cannot be read is busy" "workflow run"
kick_jobs_case "$(run_json 118 queued "${OLD}" | jq -c 'del(.created_at)')" "${NO_JOBS}"
expect_no_call "kick: a queued run without created_at is busy" "workflow run"
kick_jobs_case "$(run_json 119 queued "${OLD}" | jq -c 'del(.id)')" "${NO_JOBS}"
expect_no_call "kick: a queued run without an id is busy" "workflow run"
# Age runs from run_started_at: a re-run keeps its old created_at but starts afresh.
kick_jobs_case "$(run_json 122 queued 2026-11-04T10:00:00Z 2026-11-05T11:50:00Z)" "${NO_JOBS}"
expect_no_call "kick: a re-run of an old run, started 10 minutes ago, is busy" "workflow run"
expect_no_call "kick: and its jobs are not asked for" "actions/runs/122/jobs"
kick_jobs_case "$(run_json 123 queued 2026-11-04T10:00:00Z 2026-11-05T10:30:00Z)" "${NO_JOBS}"
expect_call "kick: a re-run started 90 minutes ago with no jobs is stranded" "workflow run agent-coder.yml"
if grep -Fq 'GitHub left coder run 123 (https://github.com/o/r/actions/runs/123) queued with no jobs since 2026-11-05T10:30:00Z' "${TMP}/kick.err"; then
  t_pass "kick: the warning gives the time it last started"
else t_fail "kick: the warning does not give run_started_at in: $(cat "${TMP}/kick.err")"; fi
kick_jobs_case "$(run_json 124 queued "${OLD}" | jq -c '. + {run_started_at: null}')" "${NO_JOBS}"
expect_call "kick: run_started_at null falls back to created_at: stranded" "workflow run agent-coder.yml"
for bad in '""' '"x"' 0 false; do
  kick_jobs_case "$(run_json 125 queued "${OLD}" | jq -c --argjson b "${bad}" '. + {run_started_at: $b}')" "${NO_JOBS}"
  expect_no_call "kick: run_started_at ${bad} (unreadable) does not fall back to an old created_at: busy" "workflow run"
done
kick_jobs_case "$(run_json 111 queued "${OLD}"; run_json 120 queued 2026-11-05T11:50:00Z)" "${NO_JOBS}"
expect_no_call "kick: a stranded run next to a fresh queued one: still busy" "workflow run"
kick_jobs_case "$(echo 1; run_json 121 in_progress "${OLD}")" "${NO_JOBS}"
expect_no_call "kick: a run list with a non-object in it dispatches nothing" "workflow run"
expect "kick: and fails" "$(cat "${TMP}/kick.rc")" 1

# cmd_lock: the lock comment is what the sweep tells this run's lock from the last one's by, so a
# comment that cannot be posted fails the lock (and with it preflight; finalize then releases it).
stub_gh_reset_calls
stub_gh_reset_rules
stub_gh_on 'label list *' "${labels_all}"
stub_gh_on 'issue comment 7 *' '' 1 'gh: HTTP 502'
if ROLE=coder RUN_ID=555 cmd_lock 7 1 >/dev/null 2>&1; then t_fail "a lock whose comment failed reads as taken"; else t_pass "a lock whose comment failed fails"; fi
stub_gh_reset_rules
stub_gh_on 'label list *' "${labels_all}"
if ROLE=coder RUN_ID=555 cmd_lock 7 1 >/dev/null 2>&1; then t_pass "a lock whose comment posted succeeds"; else t_fail "a posted lock failed"; fi
expect "the lock marker without RUN_ATTEMPT" "$(stub_gh_last_body 'issue comment 7 *' | head -1 | sed -E 's/expires=[^ ]+/expires=E/')" "<!-- agent:lock role=coder run=555 attempt=1 expires=E -->"
ROLE=coder RUN_ID=555 RUN_ATTEMPT=3 cmd_lock 7 1 >/dev/null 2>&1
expect "the lock marker names its run attempt" "$(stub_gh_last_body 'issue comment 7 *' | head -1 | sed -E 's/expires=[^ ]+/expires=E/')" "<!-- agent:lock role=coder run=555 attempt=1 expires=E run_attempt=3 -->"

# request_review: once per head, again when that request went nowhere (a dispatched review that
# ended without posting, 2026-11-10), at most twice, then once in the inbox. Now is 12:00; a request
# is stale after 45 minutes, so 11:30 is recent and 11:00 is not.
RR_SHA=1111111111111111111111111111111111111111
RR_CALL='workflow run Claude Code Review -f pr=44'
rr_marker() { printf '<!-- agent-review-dispatched sha=%s -->\nwhy' "${2:-${RR_SHA}}"; }
rr_comments() { # rr_comments "<login>|<created_at>|<body>" ... -> the REST comments array
  local c rest a=() i=0
  for c in "$@"; do
    i=$((i + 1)); rest="${c#*|}"
    a+=("$(jq -cn --argjson id "${i}" --arg u "${c%%|*}" --arg t "${rest%%|*}" --arg b "${rest#*|}" '{id: $id, user: {login: $u}, created_at: $t, updated_at: $t, body: $b}')")
  done
  if [[ ${#a[@]} -eq 0 ]]; then echo '[]'; else printf '%s\n' "${a[@]}" | jq -s .; fi
}
RR_RUNS_NONE='{"workflow_runs":[]}'
# rr_case <comments-json>: request_review as the merge gate calls it (RR_AGAIN= for the fixer's call).
# RR_RUNS: the review runs; RR_JOB: "<started> <completed>" of run 70's claude-review job; RR_INBOX:
# the inbox's comments; RR_FAIL: a glob that fails.
rr_case() {
  stub_gh_reset_calls
  stub_gh_reset_rules
  AGENT_TRUST_CACHE=()
  if [[ -n "${RR_FAIL:-}" ]]; then stub_gh_on "${RR_FAIL}" '' 1 'gh: HTTP 502'; fi
  stub_gh_json 'api --paginate repos/o/r/issues/44/comments*' "$1"
  local id
  while IFS= read -r id; do
    stub_gh_json "api repos/o/r/issues/comments/${id} *" "$(jq -c --argjson i "${id}" '.[] | select(.id == $i) | {body}' <<<"$1")"
  done < <(jq -r '.[].id' <<<"$1")
  stub_gh_json 'api --paginate repos/o/r/actions/workflows/claude-code-review.yml/runs*' "${RR_RUNS:-${RR_RUNS_NONE}}"
  # RR_POST: "<started> <completed>" of the same attempt's post-review job, which posts the comment.
  # RR_JOBS: the jobs list as it stands, in place of RR_JOB and RR_POST.
  [[ -z "${RR_JOBS:-}" ]] || stub_gh_json 'api repos/o/r/actions/runs/70/jobs*' "{\"jobs\":${RR_JOBS}}"
  stub_gh_json 'api repos/o/r/actions/runs/70/jobs*' "$(jq -cn --arg w "${RR_JOB:-}" --arg p "${RR_POST:-}" '($w | split(" ")) as $j | ($p | split(" ")) as $q
    | {jobs: ((if $w == "" then [] else [{name: "claude-review", run_attempt: 1, started_at: $j[0], completed_at: $j[1]}] end)
      + (if $p == "" then [] else [{name: "post-review", run_attempt: 1, started_at: $q[0], completed_at: $q[1]}] end))}')"
  stub_gh_json 'api repos/o/r/collaborators/owner-login/permission*' '{"permission":"admin"}'
  stub_gh_json 'api repos/o/r/collaborators/*/permission*' '{"permission":"read"}'
  stub_gh_json 'api --paginate repos/o/r/issues/99/comments*' "${RR_INBOX:-[]}"
  stub_gh_on 'pr view 44 --json body*' '{"body":"x\n\nRefs #7\n\n<!-- agent-run:coder run=900 issue=7 -->"}'
  stub_gh_on 'issue view 99 --json body *' $'intro\n<!-- agent-inbox:open:start -->\n<!-- agent-inbox:open:end -->'
  AGENT_INBOX_ISSUE=99 request_review 44 "${RR_SHA}" "CI passed on the fixer's ${RR_SHA:0:9}" ${RR_AGAIN-again} >"${TMP}/rr.out" 2>"${TMP}/rr.err"
  echo "$?" >"${TMP}/rr.rc"
}
rr_dispatches() { stub_gh_calls | grep -c "^${RR_CALL}"; }

rr_case '[]'
expect "request_review: the first request for a head dispatches the review" "$(rr_dispatches)" 1
if stub_gh_last_body 'issue comment 44 *' | grep -Fq "<!-- agent-review-dispatched sha=${RR_SHA} -->"$'\n'"CI passed on the fixer's ${RR_SHA:0:9}, so a fresh Claude review was requested."; then
  t_pass "request_review: and records it on the PR with the caller's reason"
else
  t_fail "request_review: recorded '$(stub_gh_last_body 'issue comment 44 *')'"
fi
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:30:00Z|$(rr_marker)")"
expect "request_review: a request 30 minutes old is not repeated" "$(rr_dispatches)" 0
expect_no_call "request_review: nor recorded again" "issue comment 44"
if grep -Fq "a review of ${RR_SHA:0:9} was already requested" "${TMP}/rr.out"; then t_pass "request_review: and says it was already requested"; else t_fail "request_review: said '$(cat "${TMP}/rr.out")'"; fi
rr_case "$(rr_comments "claude[bot]|2026-11-05T09:00:00Z|<!-- verify-pr-review -->" "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
expect "request_review: a request an hour old with no review since: requested again" "$(rr_dispatches)" 1
if stub_gh_last_body 'issue comment 44 *' | grep -Fq "<!-- agent-review-dispatched sha=${RR_SHA} -->" \
  && stub_gh_last_body 'issue comment 44 *' | grep -Fq "requested at 2026-11-05T11:00:00Z posted nothing" \
  && stub_gh_last_body 'issue comment 44 *' | grep -Fq "(request 2 of 3)"; then
  t_pass "request_review: recorded as the second request for the head, naming the one that went nowhere"
else
  t_fail "request_review: recorded '$(stub_gh_last_body 'issue comment 44 *')'"
fi
expect "request_review: and the retry succeeds" "$(cat "${TMP}/rr.rc")" 0
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T10:00:00Z|$(rr_marker)" "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
expect "request_review: two stale requests: a third, the last allowed" "$(rr_dispatches)" 1
if stub_gh_last_body 'issue comment 44 *' | grep -Fq "(request 3 of 3)"; then t_pass "request_review: recorded as 3 of 3"; else t_fail "request_review: recorded '$(stub_gh_last_body 'issue comment 44 *')'"; fi
RR_STALE="$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
RR_AGAIN= rr_case "${RR_STALE}"
expect "request_review: the fixer's call never repeats a request, however old" "$(rr_dispatches)" 0
# Whether a review posted after the request answers it: the review bot's must come from a job that
# started after the request (review_attribution) and be unedited; a writer's counts as it is.
RR_RUN70='{"workflow_runs":[{"id":70,"display_title":"Claude review of PR #44","created_at":"2026-11-05T11:00:01Z","status":"completed"}]}'
RR_ANSWER="$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)" "claude[bot]|2026-11-05T11:10:00Z|<!-- verify-pr-review -->"$'\n'"<!-- verify-pr-head sha=${RR_SHA} -->")"
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T11:01:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER}"
expect "request_review: a review its own job posted after the request: answered, not requested again" "$(rr_dispatches)" 0
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T11:01:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER//sha=${RR_SHA}/sha=2222222222222222222222222222222222222222}"
expect "request_review: a review of another head posted after the request: no answer, requested again" "$(rr_dispatches)" 1
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T11:01:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER//$'\\n'<!-- verify-pr-head sha=${RR_SHA} -->/}"
expect "request_review: a review-bot review naming no head: no answer, requested again" "$(rr_dispatches)" 1
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T10:50:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER}"
expect "request_review: a review posted after the request by a job that started before it: no answer, requested again" "$(rr_dispatches)" 1
RR_RUNS="${RR_RUN70}" rr_case "${RR_ANSWER}"
expect "request_review: a review no job of the PR wrote: no answer, requested again" "$(rr_dispatches)" 1
# #1147: the post-review job posts the comment after the claude-review job has ended.
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T11:01:00Z 2026-11-05T11:05:00Z" RR_POST="2026-11-05T11:06:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER}"
expect "request_review: a review the post job posted, after a review job that started after the request: answered" "$(rr_dispatches)" 0
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T10:50:00Z 2026-11-05T10:58:00Z" RR_POST="2026-11-05T10:59:00Z 2026-11-05T11:12:00Z" rr_case "${RR_ANSWER}"
expect "request_review: a review the post job posted, whose review job started before the request: requested again" "$(rr_dispatches)" 1
# "Re-run failed jobs" on a failed post-review: attempt 2 has only post-review, and posts attempt 1's
# review of the old head. Its window starts where attempt 1's review did, so it is stale even while
# a later full attempt's window also holds the comment.
RR_RUNS="${RR_RUN70}" RR_JOBS='[{"name":"claude-review","run_attempt":1,"started_at":"2026-11-05T10:50:00Z","completed_at":"2026-11-05T10:58:00Z"},
  {"name":"post-review","run_attempt":2,"started_at":"2026-11-05T11:09:00Z","completed_at":"2026-11-05T11:11:00Z"},
  {"name":"claude-review","run_attempt":3,"started_at":"2026-11-05T11:01:00Z","completed_at":"2026-11-05T11:20:00Z"}]' rr_case "${RR_ANSWER}"
expect "request_review: a re-run post job's comment is as old as the review it posts: requested again" "$(rr_dispatches)" 1
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T11:01:00Z 2026-11-05T11:12:00Z" \
  rr_case "$(jq -c '(.[] | select(.user.login == "claude[bot]") | .updated_at) = "2026-11-05T11:20:00Z"' <<<"${RR_ANSWER}")"
expect "request_review: the review bot's review edited after it posted: no answer, requested again" "$(rr_dispatches)" 1
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)" "owner-login|2026-11-05T11:10:00Z|<!-- verify-pr-review -->")"
expect "request_review: a writer's review after the request: answered" "$(rr_dispatches)" 0
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)" "outsider|2026-11-05T11:10:00Z|<!-- verify-pr-review -->")"
expect "request_review: an outsider's review after the request: no answer, requested again" "$(rr_dispatches)" 1
RR_RUNS='{"workflow_runs":[{"id":70,"display_title":"Claude review of PR #44","created_at":"2026-11-05T11:00:01Z","status":"queued"}]}' \
  rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
expect "request_review: a stale request whose run is still queued: not requested again" "$(rr_dispatches)" 0
RR_RUNS='{"workflow_runs":[{"id":70,"display_title":"Claude review of PR #45","created_at":"2026-11-05T11:00:01Z","status":"in_progress"}]}' \
  rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
expect "request_review: another PR's running review does not hold this one back" "$(rr_dispatches)" 1
rr_case "$(rr_comments "outsider|2026-11-05T11:30:00Z|$(rr_marker)")"
expect "request_review: a marker someone else pasted is no request" "$(rr_dispatches)" 1
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:30:00Z|$(rr_marker x 2222222222222222222222222222222222222222)")"
expect "request_review: a request for another head is no request for this one" "$(rr_dispatches)" 1
# The cap: three requests that all went nowhere, and the head goes to a person, once.
RR_THREE="$(rr_comments "gatehand[bot]|2026-11-05T10:00:00Z|$(rr_marker)" "gatehand[bot]|2026-11-05T10:30:00Z|$(rr_marker)" "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
rr_case "${RR_THREE}"
expect "request_review: the cap reached: no fourth request" "$(rr_dispatches)" 0
if stub_gh_last_body 'issue comment 99 *' | grep -Fq "<!-- agent-review-ask pr=44 sha=${RR_SHA} -->" \
  && stub_gh_last_body 'issue comment 99 *' | grep -Eq "<!-- agent-req:REQ-[0-9]{8}-[0-9a-f]{4} role=merger issue=7 kind=review -->" \
  && stub_gh_last_body 'issue comment 99 *' | grep -Fq 'gh workflow run "Claude Code Review" -f pr=44'; then
  t_pass "request_review: the cap reached: a review request in the agent inbox, with what to do"
else
  t_fail "request_review: inbox got '$(stub_gh_last_body 'issue comment 99 *')'"
fi
expect_no_call "request_review: and nothing on the PR" "issue comment 44"
expect_no_call "request_review: nor a label" "issues/44/labels"
expect "request_review: the inbox request succeeds" "$(cat "${TMP}/rr.rc")" 0
RR_RUNS="${RR_RUN70}" RR_JOB="2026-11-05T10:50:00Z 2026-11-05T11:12:00Z" \
  rr_case "$(jq -c '. + [{id: 9, user: {login: "claude[bot]"}, created_at: "2026-11-05T11:10:00Z", updated_at: "2026-11-05T11:10:00Z", body: "<!-- verify-pr-review -->"}]' <<<"${RR_THREE}")"
if stub_gh_calls | grep -q '^issue comment 99 ' && [[ "$(rr_dispatches)" == 0 ]]; then
  t_pass "request_review: the cap reached with only an older job's review since: still the inbox, no fourth request"
else
  t_fail "request_review: cap with an older job's review: $(cat "${TMP}/rr.out")"
fi
RR_INBOX="$(jq -cn --arg b "<!-- agent-review-ask pr=44 sha=${RR_SHA} -->" '[{user: {login: "gatehand[bot]"}, body: $b}]')" rr_case "${RR_THREE}"
expect_no_call "request_review: a head already in the inbox: not asked twice" "issue comment 99"
expect "request_review: nor requested" "$(rr_dispatches)" 0
RR_INBOX="$(jq -cn --arg b "<!-- agent-review-ask pr=44 sha=${RR_SHA} -->" '[{user: {login: "outsider"}, body: $b}]')" rr_case "${RR_THREE}"
if stub_gh_calls | grep -q '^issue comment 99 '; then t_pass "request_review: an ask marker someone else pasted does not count"; else t_fail "request_review: a pasted ask marker suppressed the inbox request"; fi
RR_FAIL='issue comment 99 *' rr_case "${RR_THREE}"
expect "request_review: an inbox request that failed fails, so the next run asks again" "$(cat "${TMP}/rr.rc")" 1
rr_case "$(rr_comments "gatehand[bot]|2026-11-05T10:00:00Z|$(rr_marker)" "gatehand[bot]|2026-11-05T10:30:00Z|$(rr_marker)" "gatehand[bot]|2026-11-05T11:30:00Z|$(rr_marker)")"
expect "request_review: three requests, the last one recent: it still has time" "$(rr_dispatches)" 0
expect_no_call "request_review: and nobody is asked yet" "issue comment 99"
RR_FAIL='api --paginate repos/o/r/issues/44/comments*' rr_case '[]'
expect "request_review: unreadable comments fail" "$(cat "${TMP}/rr.rc")" 1
expect "request_review: and request nothing" "$(rr_dispatches)" 0
RR_FAIL='api --paginate repos/o/r/actions/workflows/claude-code-review.yml/runs*' rr_case "$(rr_comments "gatehand[bot]|2026-11-05T11:00:00Z|$(rr_marker)")"
expect "request_review: unreadable review runs on a stale request fail" "$(cat "${TMP}/rr.rc")" 1
expect "request_review: and request nothing" "$(rr_dispatches)" 0

printf '\n[agents-state] %d passed, %d failed\n' "${pass}" "${fail}"
[[ "${fail}" -eq 0 ]]
