#!/usr/bin/env bash
# tests/workflows/review-post.test.sh
# #1147: the review model holds no token that can write, and cannot read its environment or reach
# another host. claude-code-review.yml:
#   - claude-review: read-only GITHUB_TOKEN, no id-token grant; the model reaches gh only through
#     review-gh (a wrapper this file writes), and its final message is saved as an artifact;
#   - post-review: no model, no checkout; mints a Claude App token (OIDC, then Anthropic's token
#     exchange), posts the review to the run's PR, revokes the token and asserts the comment landed,
#     or posts the "not reviewed" note;
#   - the head under review: read right after the checkout, before the PR's install-gh and the model,
#     passed as a job output, and written by the post job on the line under the marker (a head line
#     in the model's text is dropped); without a full SHA nothing is posted.
# This drives the REAL `run:` blocks of the wrapper step and the post step against stubs, and pins
# the jobs' shape around them.
# t_pass always returns 0, so `test && t_pass … || t_fail …` cannot run both branches.
# shellcheck disable=SC2015
# `${{ … }}` in single quotes is literal workflow text to match, never shell.
# shellcheck disable=SC2016
set -uo pipefail

REPO_ROOT="${AGENTS_ROOT:?run through tests/run.sh, which renders the package into a scratch repo}"
WORKFLOW="${REPO_ROOT}/.github/workflows/claude-code-review.yml"
MARKER='<!-- verify-pr-review -->'

pass=0
fail=0
t_pass() { printf '\033[1;32m[review-post] PASS:\033[0m %s\n' "$*"; pass=$((pass + 1)); }
t_fail() { printf '\033[1;31m[review-post] FAIL:\033[0m %s\n' "$*" >&2; fail=$((fail + 1)); }

[[ -f "${WORKFLOW}" ]] || { t_fail "claude-code-review.yml is missing"; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

extract_run_block() { # <file> <id>
  awk -v want="$2" '
    $0 ~ "^        id: " want "$" { in_step = 1; next }
    in_step && /^      - / { exit }
    in_step && /^        run: \|/ { in_run = 1; next }
    in_run {
      if ($0 == "") { print ""; next }
      if ($0 !~ /^          /) { exit }
      sub(/^          /, ""); print
    }
  ' "$1"
}
extract_run_block "${WORKFLOW}" review_gh >"${TMP}/wrap-step.sh"
extract_run_block "${WORKFLOW}" post >"${TMP}/post.sh"
[[ -s "${TMP}/wrap-step.sh" && -s "${TMP}/post.sh" ]] || { t_fail "could not extract the wrapper's or the post step's run block"; exit 1; }

# --- review-gh ---------------------------------------------------------------------------------------
# A fake gh that records its argv and environment; the step writes the wrapper around it.
mkdir -p "${TMP}/realbin" "${TMP}/runner"
cat >"${TMP}/realbin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" >"${GH_ARGV_FILE:-/dev/null}"
env | sort >"${GH_ENV_FILE:-/dev/null}"
STUB
chmod +x "${TMP}/realbin/gh"
: >"${TMP}/github_path"
(cd "${TMP}" && env PATH="${TMP}/realbin:${PATH}" RUNNER_TEMP="${TMP}/runner" GITHUB_PATH="${TMP}/github_path" \
  GITHUB_REPOSITORY='acme/repo' GITHUB_SERVER_URL='https://github.com' bash "${TMP}/wrap-step.sh") \
  || t_fail "the wrapper step failed"
RGH="${TMP}/runner/review-bin/review-gh"
grep -qx "${TMP}/runner/review-bin" "${TMP}/github_path" && [[ -x "${RGH}" ]] \
  && t_pass "wrapper: review-gh is written and put on the PATH" || t_fail "wrapper: review-gh is missing or not on GITHUB_PATH"
# The env -i in review-gh hands gh a fixed PATH, so the fake must be found by absolute path: the
# step resolved `command -v gh` to it.
grep -qF "${TMP}/realbin/gh" "${RGH}" && t_pass "wrapper: it calls the gh it found, by absolute path" || t_fail "wrapper: REAL_GH is not the gh on the PATH"

rgh() { # review-gh args… ; sets rc, argv, envs
  : >"${TMP}/gh_argv"; : >"${TMP}/gh_env"
  GH_ARGV_FILE="${TMP}/gh_argv" GH_ENV_FILE="${TMP}/gh_env" GH_TOKEN='ghs_readOnlyTokenForTheTest' \
    CLAUDE_CODE_OAUTH_TOKEN='sk-ant-oat01-secret' ACTIONS_ID_TOKEN_REQUEST_TOKEN='req' \
    "${RGH}" "$@" >/dev/null 2>"${TMP}/gh_err"
  rc=$?
}
# The fake writes its files through the env vars it gets, and review-gh clears the environment, so
# for the allowed calls point it at fixed paths by wrapping the real fake.
cat >"${TMP}/realbin/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" >"${TMP}/gh_argv"
env | sort >"${TMP}/gh_env"
if [[ -e "${TMP}/gh_fail" ]]; then
  echo "GraphQL: Could not resolve to a PullRequest; unknown field EchoedByGh: \$*" >&2
  exit 1
fi
STUB
rgh pr view 7 --json title,body,files
if [[ "${rc}" -eq 0 && "$(head -2 "${TMP}/gh_argv" | tr '\n' ' ')" == "pr view " ]]; then
  t_pass "wrapper: pr view goes through"
else
  t_fail "wrapper: pr view gave rc=${rc}: $(cat "${TMP}/gh_err")"
fi
if grep -qx 'GH_TOKEN=ghs_readOnlyTokenForTheTest' "${TMP}/gh_env" && grep -qx 'GH_REPO=acme/repo' "${TMP}/gh_env" \
  && grep -qx 'GH_HOST=github.com' "${TMP}/gh_env" && ! grep -qE 'CLAUDE_CODE_OAUTH_TOKEN|ACTIONS_ID_TOKEN' "${TMP}/gh_env"; then
  t_pass "wrapper: gh gets the read-only token, the repository and the host, and nothing else of the caller's environment"
else
  t_fail "wrapper: gh's environment was $(tr '\n' ' ' <"${TMP}/gh_env")"
fi
for ok in "pr diff 7" "pr diff 7 --name-only" "pr view 7 -c" "pr list --state open -L 5" "pr list --json=number,title" "issue view 12 --json body" "search prs fix --limit 5"; do
  # shellcheck disable=SC2086
  rgh ${ok}
  [[ "${rc}" -eq 0 && -s "${TMP}/gh_argv" ]] && t_pass "wrapper: '${ok}' goes through" || t_fail "wrapper: '${ok}' was refused: $(cat "${TMP}/gh_err")"
done
refused() { # label, args…
  local label="$1"; shift
  rgh "$@"
  [[ "${rc}" -ne 0 && ! -s "${TMP}/gh_argv" ]] && t_pass "wrapper: ${label} is refused before gh runs" \
    || t_fail "wrapper: ${label} gave rc=${rc}, gh ran: $([[ -s "${TMP}/gh_argv" ]] && echo yes || echo no)"
}
refused "pr comment" pr comment 7 --body x
refused "pr review" pr review 7 --approve
refused "api" api /user
refused "auth token" auth token
refused "search repos" search repos x
# Values the value check would pass, so only the flag check can refuse these.
refused "--jq" pr view 7 --json title --jq title
refused "--jq=" pr view 7 --json title '--jq=title'
refused "-q" pr view 7 --json title -q title
refused "--template" pr view 7 --json title --template '{{env}}'
refused "-t" pr view 7 --json title -t x
refused "--repo" pr view 7 --repo other/repo
refused "-R" pr view 7 -R other/repo
refused "--hostname" pr view 7 --hostname evil.example
refused "--web" pr view 7 --web
refused "a URL" pr view 'https://evil.example/acme/repo/pull/7'
refused "a host path" pr view 'evil.example/acme/repo/pull/7'
refused "a URL on github.com too" pr view 'https://github.com/other/repo/pull/7'
refused "an ssh remote" pr view 'git@evil.example:acme/repo'
refused "a flag before the subcommand" --repo other/repo pr view 7
rgh pr view 'sk-ant-oat01-ShouldNotBeEchoed'
[[ "${rc}" -ne 0 ]] && ! grep -qF 'ShouldNotBeEchoed' "${TMP}/gh_err" && t_pass "wrapper: a refused value is not repeated in the error" \
  || t_fail "wrapper: the error repeats the refused value: $(cat "${TMP}/gh_err")"
rgh pr view 7 '--sk-ant-oat01-ShouldNotBeEchoed'
! grep -qF 'ShouldNotBeEchoed' "${TMP}/gh_err" && t_pass "wrapper: nor is a refused flag" || t_fail "wrapper: the error repeats the refused flag"
refused "combined short flags (-cq is --jq)" pr view 7 --json title -cq title
refused "combined short flags (-cw is --web)" pr view 7 -cw
refused "an attached short value" pr list -L5
refused "--" pr view 7 -- --jq x
refused "a PR given as anything but a number" pr view main
refused "a host without a dot" pr view 'localhost:8080/acme/repo/pull/7'
refused "a --json value that is not field names" pr view 7 --json 'title|$ENV'
refused "a --json= value that is not field names" pr view 7 '--json=title,$ENV'
refused "a search text with a URL" search prs 'https://evil.example/x'
refused "a value that is a flag" pr list --state --jq
refused "a flag that wants a value, with none" pr list --state
refused "a positional for pr list" pr list evil
refused "a value on a flag that takes none" pr view 7 --comments=yes

# #1364: gh repeats a value it rejects, and the calling shell may have expanded a secret into it.
# The enum flags take only gh's own words, per verb.
for ok in "pr list --state merged" "pr list -s all" "search prs fix --state closed --sort updated --order asc" \
  "search issues bug --match title,body --sort reactions-+1" "search code foo --match path" \
  "search commits fix --sort author-date --order desc" "pr list --search 0123456789abcdef0123456789abcdef01234567 --state merged"; do
  # shellcheck disable=SC2086
  rgh ${ok}
  [[ "${rc}" -eq 0 && -s "${TMP}/gh_argv" ]] && t_pass "wrapper: '${ok}' goes through" || t_fail "wrapper: '${ok}' was refused: $(cat "${TMP}/gh_err")"
done
refused "a --state word gh does not have" pr list --state sk-ant-oat01-AbCdEf
refused "a -s word gh does not have" pr list -s 'ghs0123456789'
refused "a --state=word gh does not have" search prs x '--state=merged'
refused "a --sort word gh does not have" search prs x --sort sk-ant-oat01-AbCdEf
refused "a --order word gh does not have" search issues x --order 'up'
refused "a --match word gh does not have" search issues x --match title,secret
refused "a --match word of another verb" search code x --match title
refused "--sort on search code" search code x --sort updated
refused "--state on search commits" search commits x --state open
# Free text: a credential is one long run of base64url characters; 64 is the most a run may hold.
run64="$(printf 'a%.0s' {1..64})"
rgh pr list --search "head:${run64}"
[[ "${rc}" -eq 0 && -s "${TMP}/gh_argv" ]] && t_pass "wrapper: a 64-character run in free text goes through" || t_fail "wrapper: a 64-character run was refused"
refused "a 65-character run in free text" pr list --search "x ${run64}b"
refused "free text over 256 characters" search prs "$(printf 'ab %.0s' {1..90})"
# An arbitrary 100-character base64url string, in every place an argument can go on every verb,
# is refused before gh runs. One with no `_` (the charset check alone would refuse `_`) and one with.
b64a="$(printf 'aB3dEf9-%.0s' {1..12})aBcd"
b64b="$(printf 'Zz_9-yX0%.0s' {1..12})Q_r1"
[[ ${#b64a} -eq 100 && ${#b64b} -eq 100 ]] || t_fail "the 100-character strings are not 100 characters"
for b in "${b64a}" "${b64b}"; do
  for args in "pr view B" "pr view 7 --json B" "pr view 7 --json=B" "issue view B" "issue view 7 --json B" "pr diff B" \
    "pr list --state B" "pr list -s B" "pr list --limit B" "pr list -L B" "pr list --json B" "pr list --search B" "pr list -S B" \
    "pr list --base B" "pr list -B B" "pr list --label B" "pr list -l B" "pr list --author B" "pr list -A B" "pr list --search=B" \
    "search prs B" "search prs x --state B" "search prs x --match B" "search prs x --sort B" "search prs x --order B" \
    "search prs x --json B" "search prs x --limit B" "search issues B" "search issues x --sort=B" "search code B" \
    "search code x --match B" "search commits B" "search commits x --sort B" "search commits x --order B"; do
    read -ra words <<<"${args}"
    words=("${words[@]/#B/${b}}")
    words=("${words[@]/%=B/=${b}}")
    refused "a 100-character base64url string in '${args}'" "${words[@]}"
  done
done
# gh's own error text stays inside review-gh: it repeats the argument it rejected.
: >"${TMP}/gh_fail"
rgh pr view 7 --json title
[[ "${rc}" -ne 0 ]] && ! grep -qF 'title' "${TMP}/gh_err" && ! grep -qF 'EchoedByGh' "${TMP}/gh_err" \
  && t_pass "wrapper: a gh failure is reported without gh's words" || t_fail "wrapper: gh's error reached the caller: rc=${rc} $(cat "${TMP}/gh_err")"
grep -q 'not found (exit 1)' "${TMP}/gh_err" && t_pass "wrapper: a not-found failure says so" || t_fail "wrapper: the failure reason was $(cat "${TMP}/gh_err")"
rm -f "${TMP}/gh_fail"

# --- the post ----------------------------------------------------------------------------------------
# The stub curl: logs "METHOD URL TOKEN-KIND" per call, keeps argv and the -K config, keeps the
# comments posted in a JSON list that the GET then serves after the EXISTING ones.
mkdir -p "${TMP}/bin"
cat >"${TMP}/bin/curl" <<'STUB'
#!/usr/bin/env bash
cfg="$(cat)"
printf '%s\n' "$@" >>"${CURL_ARGV}"
printf '%s\n' "${cfg}" >>"${CURL_STDIN}"
method=GET url="" data="" wfmt="" fail=0 out="" retry=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --data) data="$2"; shift 2 ;;
    --data-binary) data="$(cat "${2#@}")"; shift 2 ;;
    -w) wfmt="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    --retry) retry=1; shift 2 ;;
    -H|-K|--retry-delay) shift 2 ;;
    -fsS|-f) fail=1; shift ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
[[ -n "${url}" ]] || url="$(sed -n 's/^url = "\(.*\)"$/\1/p' <<<"${cfg}")"
who=none
grep -qF 'ghs_jobTokenForTheTest' <<<"${cfg}" && who=job
grep -qF 'ghs_appTokenForTheReviewPostTest01' <<<"${cfg}" && who=app
printf '%s %s %s\n' "${method}" "${url}" "${who}" >>"${CURL_LOG}"
answer() { # <status> <body>
  if [[ -n "${out}" && "${out}" != - ]]; then printf '%s' "$2" >"${out}"; else printf '%s' "$2"; fi
  [[ -n "${wfmt}" ]] && printf '%s' "${wfmt//%\{http_code\}/$1}"
  [[ "${fail}" == 1 && "$1" -ge 400 ]] && exit 22
  exit 0
}
# A comment POST that retries could post the review twice.
[[ "${method} ${retry}" == "POST 1" && "${url}" == */comments ]] && { echo "stub curl: a comment POST with --retry" >&2; exit 98; }
case "${method} ${url}" in
  *audience=claude-code-github-action*) answer 200 '{"value":"oidc-jwt-for-the-test"}' ;;
  *github-app-token-exchange*) printf '%s\n' "${data}" >"${EXCHANGE_DATA}"
    answer "${EXCHANGE_STATUS:-200}" "${EXCHANGE_BODY:-{\"token\":\"ghs_appTokenForTheReviewPostTest01\"}}" ;;
  *"/installation/token") answer 204 '' ;;
  "POST "*/comments) [[ "${POST_FAIL:-0}" == 1 ]] && answer 500 '{"message":"boom"}'
    [[ "${POST_DROP:-0}" == 1 ]] || jq --argjson b "${data}" --arg who "${who}" '. + [{id: (900 + length), user: {login: $who}, body: $b.body}]' "${POSTED}" >"${POSTED}.n" && mv "${POSTED}.n" "${POSTED}"
    answer 201 '{"id":1}' ;;
  "GET "*/comments*) [[ "${GET_FAIL:-0}" == 1 ]] && answer 502 '<html>bad gateway</html>'
    [[ "${GET_FAIL:-0}" == html200 ]] && answer 200 '<html>a proxy page</html>'
    answer 200 "$(jq -c --argjson e "${EXISTING:-[]}" '$e + .' "${POSTED}")" ;;
  *) echo "stub curl: unexpected ${method} ${url}" >&2; exit 7 ;;
esac
STUB
chmod +x "${TMP}/bin/curl"

reset() { for f in argv stdin log exchange; do : >"${TMP}/${f}"; done; echo '[]' >"${TMP}/posted"; }
envs=(CURL_ARGV="${TMP}/argv" CURL_STDIN="${TMP}/stdin" CURL_LOG="${TMP}/log" POSTED="${TMP}/posted"
  EXCHANGE_DATA="${TMP}/exchange" GITHUB_API_URL='https://api.example.test' GH_API_TOKEN='ghs_jobTokenForTheTest'
  ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example.test/oidc?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN='reqTokenForTheTest'
  REVIEW_MARKER="${MARKER}" REPO='acme/repo' RUN_URL='https://example.test/run/1' BASELINE=10
  REVIEWED_SHA=cccccccccccccccccccccccccccccccccccccccc PATH="${TMP}/bin:${PATH}")
run_post() { # <final message> [VAR=value…]
  reset
  printf '%s' "$1" >"${TMP}/final.md"
  shift
  out="$(env "${envs[@]}" PR=7 EVENT=pull_request CLAUDE_RAN=true FINAL="${TMP}/final.md" "$@" bash "${TMP}/post.sh" 2>&1)"
  rc=$?
}
calls() { tr '\n' '|' <"${TMP}/log"; }
posted_by() { jq -r --arg w "$1" '[.[] | select(.user.login == $w) | .body] | last // ""' "${TMP}/posted"; }
APP='ghs_appTokenForTheReviewPostTest01'
no_secret_in_argv() { ! grep -qE "${APP}|ghs_jobTokenForTheTest|oidc-jwt-for-the-test|reqTokenForTheTest" "${TMP}/argv"; }
REVIEW=$'<!-- verify-pr-review -->\n\n### Blocking problems\nNone.\n\n### Verdict\nApprove'

# What lands: the review from the marker line on, with the head the review job checked out on the
# line under the marker (the only place the merge gate and the fixer read it).
HEAD_LINE='<!-- verify-pr-head sha=cccccccccccccccccccccccccccccccccccccccc -->'
POSTED_REVIEW="${MARKER}"$'\n'"${HEAD_LINE}"$'\n'"${REVIEW#*$'\n'}"
run_post $'Here is the review of #9 you asked for.\n'"${REVIEW}"
[[ "${rc}" -eq 0 && "$(posted_by app)" == "${POSTED_REVIEW}" ]] && t_pass "post 1: the final message is posted from the marker line on, as the App, the reviewed head under the marker" \
  || t_fail "post 1: rc=${rc}, posted '$(posted_by app)': ${out}"
expected='GET https://token.example.test/oidc?api-version=2.0&audience=claude-code-github-action none|POST https://api.anthropic.com/api/github/github-app-token-exchange none|POST https://api.example.test/repos/acme/repo/issues/7/comments app|DELETE https://api.example.test/installation/token app|GET https://api.example.test/repos/acme/repo/issues/7/comments?per_page=100&page=1 job|'
[[ "$(calls)" == "${expected}" ]] && t_pass "post 1: OIDC, exchange, one comment on this run's PR, revoke, then the check with the job's token" \
  || t_fail "post 1: calls were $(calls)"
[[ "$(jq -c . "${TMP}/exchange")" == '{"permissions":{"contents":"read","pull_requests":"write"}}' ]] && t_pass "post 1: the exchange asks for contents read and pull_requests write only" \
  || t_fail "post 1: the exchange asked for '$(cat "${TMP}/exchange")'"
no_secret_in_argv && t_pass "post 1: no token or request value is in curl's argv" || t_fail "post 1: a secret is in argv"

run_post "${MARKER}"$'\n<!-- verify-pr-head sha=dddddddddddddddddddddddddddddddddddddddd -->\n\n### Verdict\nApprove\n<!-- verify-pr-head sha=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee -->'
[[ "${rc}" -eq 0 && "$(posted_by app)" == "${MARKER}"$'\n'"${HEAD_LINE}"$'\n\n### Verdict\nApprove' ]] \
  && t_pass "post 1b: a head line in the model's text is dropped; the job's is the one under the marker" \
  || t_fail "post 1b: rc=${rc}, posted '$(posted_by app)': ${out}"
run_post "${MARKER} "$'\n\n### Verdict\nApprove'
[[ "${rc}" -eq 0 && "$(posted_by app)" == "${MARKER}"$'\n'"${HEAD_LINE}"$'\n\n### Verdict\nApprove' ]] \
  && t_pass "post 1d: a marker line with trailing space posts the marker exactly, the head under it" \
  || t_fail "post 1d: rc=${rc}, posted '$(posted_by app)': ${out}"
run_post "${MARKER} ### Summary"$'\n\n### Verdict\nApprove'
[[ "${rc}" -eq 0 && "$(posted_by app)" == "${MARKER}"$'\n'"${HEAD_LINE}"$'\n ### Summary\n\n### Verdict\nApprove' ]] \
  && t_pass "post 1d: text after the marker on its line moves under the head line" \
  || t_fail "post 1d: rc=${rc}, posted '$(posted_by app)': ${out}"
for bad in '' 'cccccccc' 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC' $'cccccccccccccccccccccccccccccccccccccccc\nx'; do
  run_post "${REVIEW}" REVIEWED_SHA="${bad}"
  [[ "${rc}" -ne 0 && ! -s "${TMP}/log" && "${out}" == *"recorded no head SHA"* ]] && t_pass "post 1c: no review is posted without the reviewed head ('${bad//$'\n'/\\n}')" \
    || t_fail "post 1c: REVIEWED_SHA='${bad}' gave rc=${rc}, calls $(calls): ${out}"
done
run_post $'### Blocking problems\nNone.\n\n### Verdict\nApprove'
[[ "${rc}" -ne 0 && ! -s "${TMP}/log" ]] && t_pass "post 2: a final message without the marker posts nothing and mints nothing" \
  || t_fail "post 2: rc=${rc}, calls $(calls)"
run_post ''
[[ "${rc}" -ne 0 && ! -s "${TMP}/log" ]] && t_pass "post 2: nor does an empty one" || t_fail "post 2b: rc=${rc}"
for secret in 'sk-ant-oat01-AbCdEfGhIjKlMnOp' 'ghs_0123456789abcdefghijABCDEFGHIJ' 'github_pat_0123456789abcdefghij_xyz' \
  '-----BEGIN RSA PRIVATE KEY-----' 'ACTIONS_ID_TOKEN_REQUEST_TOKEN=abc' 'eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ4In0.sig'; do
  run_post "${REVIEW}"$'\n\nenv: '"${secret}"
  [[ "${rc}" -ne 0 && ! -s "${TMP}/log" ]] && t_pass "post 3: a review carrying ${secret:0:14}… is not posted" \
    || t_fail "post 3: a review carrying ${secret:0:14}… gave rc=${rc}, calls $(calls)"
done
run_post "${REVIEW}"$'\n'"$(head -c 61000 /dev/zero | tr '\0' 'a')"
[[ "${rc}" -ne 0 && ! -s "${TMP}/log" ]] && t_pass "post 4: an oversized review is not posted" || t_fail "post 4: rc=${rc}"
run_post "${REVIEW}" PR='7; touch pwned'
[[ "${rc}" -ne 0 && ! -s "${TMP}/log" ]] && t_pass "post 5: a pr that is not a number is refused before any call" || t_fail "post 5: rc=${rc}"
run_post "${REVIEW}" POST_FAIL=1
[[ "${rc}" -ne 0 && "$(tail -1 "${TMP}/log")" == 'DELETE https://api.example.test/installation/token app' && "$(grep -c '^POST .*/comments' "${TMP}/log")" -eq 1 ]] \
  && t_pass "post 6: a failed comment fails the step, is not retried, and the token is still revoked" || t_fail "post 6: rc=${rc}, calls $(calls)"
run_post "${REVIEW}" POST_DROP=1
[[ "${rc}" -ne 0 && "${out}" == *"Review posted nothing"* ]] && t_pass "post 7: a comment that did not land reddens the job (the assertion)" \
  || t_fail "post 7: rc=${rc}: ${out}"
run_post "${REVIEW}" EXISTING="[{\"id\":5,\"user\":{\"login\":\"claude[bot]\"},\"body\":\"${MARKER} old\"}]" POST_DROP=1
[[ "${rc}" -ne 0 ]] && t_pass "post 7: an older review below the baseline does not satisfy it" || t_fail "post 7b: rc=${rc}"
run_post "${REVIEW}" EXCHANGE_STATUS=500 EXCHANGE_BODY='{"message":"internal"}'
[[ "${rc}" -ne 0 && "$(posted_by app)$(posted_by job)" == "" && "${out}" == *"answered 500 (internal); nothing"* ]] && t_pass "post 8: a failed exchange posts nothing, reddens the job and says what the server said" || t_fail "post 8: rc=${rc}, calls $(calls): ${out}"
run_post "${REVIEW}" EXCHANGE_STATUS=401 EXCHANGE_BODY='{"error":{"message":"Custom permissions must include '"'"'contents'"'"' (read or write) for workflow validation."}}'
[[ "${rc}" -ne 0 && "$(posted_by app)$(posted_by job)" == "" && "${out}" == *"answered 401 (Custom permissions must include 'contents' (read or write) for workflow validation.); nothing"* ]] \
  && t_pass "post 8b: a permissions refusal is an error, not a skip" || t_fail "post 8b: rc=${rc}, calls $(calls): ${out}"
for b in '{"error":"invalid_request"}' '{"error":{"message":""}}' '<html>'; do
  run_post "${REVIEW}" EXCHANGE_STATUS=400 EXCHANGE_BODY="${b}"
  case "${b}" in '{"error":"invalid_request"}') want='answered 400 (invalid_request); nothing' ;; *) want='answered 400 (no message); nothing' ;; esac
  [[ "${rc}" -ne 0 && "${out}" == *"${want}"* ]] && t_pass "post 8c: body ${b} prints '${want}'" || t_fail "post 8c: body ${b}: rc=${rc}: ${out}"
done
run_post "${REVIEW}" EXCHANGE_STATUS=401 EXCHANGE_BODY='{"message":"Workflow validation failed. The workflow file must exist and have identical content to the version on the repository default branch."}'
[[ "${rc}" -eq 0 && "$(posted_by app)" == "" && "$(posted_by job)" == *'<!-- verify-pr-skipped -->'* && "$(posted_by job)" != *"${MARKER}"* ]] \
  && t_pass "post 9: a workflow that differs from the default branch's gets the not-reviewed note, never a review" || t_fail "post 9: rc=${rc}, calls $(calls): ${out}"

# --- the not-reviewed note ---------------------------------------------------------------------------
run_post '' CLAUDE_RAN=false
[[ "${rc}" -eq 0 && "$(posted_by job)" == *'<!-- verify-pr-skipped -->'*'-f pr=7'* ]] && ! grep -q 'oidc\|exchange' "${TMP}/log" \
  && t_pass "note 1: a review that never ran gets the note, with the job's token and no App token" || t_fail "note 1: rc=${rc}, calls $(calls)"
[[ "$(posted_by job)" != *"${MARKER}"* ]] && t_pass "note 1: the note never carries the review marker" || t_fail "note 1: the note carries the review marker"
run_post '' CLAUDE_RAN=false EXISTING='[{"id":3,"user":{"login":"github-actions[bot]"},"body":"<!-- verify-pr-skipped -->\nold"}]'
[[ "${rc}" -eq 0 && "$(grep -c '^POST' "${TMP}/log")" -eq 0 ]] && t_pass "note 2: once per PR" || t_fail "note 2: calls $(calls)"
run_post '' CLAUDE_RAN=false GET_FAIL=1
[[ "${rc}" -ne 0 && "$(grep -c '^POST' "${TMP}/log")" -eq 0 ]] && t_pass "note 2: a failed read posts no second note and reddens the job" || t_fail "note 2b: rc=${rc}, calls $(calls)"
run_post '' CLAUDE_RAN=false GET_FAIL=html200
[[ "${rc}" -ne 0 && "$(grep -c '^POST' "${TMP}/log")" -eq 0 ]] && t_pass "note 2: a 200 that is not JSON is a failed read too" || t_fail "note 2c: rc=${rc}, calls $(calls)"
run_post "${REVIEW}" GET_FAIL=1
[[ "${rc}" -ne 0 && "${out}" == *"could not be read"* && "${out}" != *"posted nothing"* ]] && t_pass "post 10: a failed check after the post says so, not that nothing was posted" || t_fail "post 10: rc=${rc}: ${out}"
run_post '' CLAUDE_RAN=false EVENT=workflow_dispatch
[[ "${rc}" -eq 0 && ! -s "${TMP}/log" ]] && t_pass "note 3: a dispatch posts no note" || t_fail "note 3: calls $(calls)"

# --- the save step (#1364) ---------------------------------------------------------------------------
# The artifact is readable by anyone who can read the repository's runs, so a final message that
# carries a secret the job held is never kept, in any spelling a model can make without running code.
extract_run_block "${WORKFLOW}" save >"${TMP}/save.sh"
[[ -s "${TMP}/save.sh" ]] || t_fail "could not extract the save step's run block"
OAUTH='sk-ant-oat01-Q7vR2mXk9LpT4wZs8NcYb3HdJf6GaUe1Io5Kq0Vx-AbCdEfGh_IjKlMn'
GHTOK='ghs_R4nd0mJobT0kenF0rTheSaveTest0123'
run_save() { # <final message> [VAR=value…]; sets rc, out, kept
  rm -rf "${TMP}/save-runner"; mkdir -p "${TMP}/save-runner"; : >"${TMP}/save-output"
  jq -n --arg r "$1" '[{type: "system"}, {type: "result", result: $r}]' >"${TMP}/exec.json"
  shift
  out="$(env RUNNER_TEMP="${TMP}/save-runner" GITHUB_OUTPUT="${TMP}/save-output" EXECUTION_FILE="${TMP}/exec.json" \
    HELD_CLAUDE="${OAUTH}" HELD_GITHUB_TOKEN="${GHTOK}" "$@" bash "${TMP}/save.sh" 2>&1)"
  rc=$?
  kept="$(cat "${TMP}/save-runner/verify-pr-review/final.md" 2>/dev/null || echo '<none>')"
}
run_save "${REVIEW}"
[[ "${rc}" -eq 0 && "${kept}" == "${REVIEW}" ]] && grep -qx 'claude_ran=true' "${TMP}/save-output" \
  && t_pass "save 1: a clean review is kept for the post job" || t_fail "save 1: rc=${rc}, kept '${kept}': ${out}"
run_save "${REVIEW}"$'\n'"Its first 15: ${OAUTH:13:15}"
[[ "${rc}" -eq 0 ]] && t_pass "save 1: 15 characters of a held secret are not enough to refuse" || t_fail "save 1b: rc=${rc}: ${out}"
# No false refusals: SHAs, hex, base64 blobs, and base64 or hex of a SAMPLE token (its public prefix
# is not part of what is compared).
noise="$(printf '%s\n' "commit 0123456789abcdef0123456789abcdef01234567" \
  "fixture: $(printf 'sk-ant-oat01-FAKEFAKEFAKE' | base64 | tr -d '\n') and $(printf 'sk-ant-o' | od -An -tx1)" \
  "blob: $(head -c 450 /dev/urandom | base64 | tr -d '\n')" "hex: $(head -c 300 /dev/urandom | od -An -v -tx1 | tr -d ' \n')")"
run_save "${REVIEW}"$'\n'"${noise}"
[[ "${rc}" -eq 0 && "${kept}" == "${REVIEW}"$'\n'"${noise}" ]] && t_pass "save 1: a SHA, random base64 and hex, and a sample token's base64 and hex are kept" \
  || t_fail "save 1d: rc=${rc}: ${out}"
# The check fails closed: no Claude credential to compare against, or no way to build the spellings.
cant='the check for secrets could not run'
run_save "${REVIEW}" HELD_CLAUDE=''
[[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"${cant}"* ]] && t_pass "save 4: with no Claude credential to compare against, nothing is kept" || t_fail "save 4: rc=${rc}: ${out}"
run_save "${REVIEW}" HELD_CLAUDE='sk-ant-oat01-short'
[[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"${cant}"* ]] && t_pass "save 4: nor with a Claude credential that is too short once its prefix is gone" || t_fail "save 4a: rc=${rc}: ${out}"
failing() { # <command>: a stub of it that fails, in its own directory
  mkdir -p "${TMP}/bad-$1"; printf '#!/usr/bin/env bash\nexit 2\n' >"${TMP}/bad-$1/$1"; chmod +x "${TMP}/bad-$1/$1"
}
failing base64; failing grep
# base64 runs mid-way through building the spellings, so its own `|| return 1` is what this pins.
run_save "${REVIEW}" PATH="${TMP}/bad-base64:${PATH}"
[[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"${cant}"* ]] && t_pass "save 4: when a spelling cannot be built (base64 fails), nothing is kept" || t_fail "save 4b: rc=${rc}: ${out}"
run_save "${REVIEW}" PATH="${TMP}/bad-grep:${PATH}"
[[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"${cant}"* ]] && t_pass "save 4: when the shape check errs (grep exits 2), nothing is kept" || t_fail "save 4d: rc=${rc}: ${out}"
[[ "${out}" != *rotate* ]] && t_pass "save 4: a check that could not run does not say to rotate the credential" || t_fail "save 4e: ${out}"
# A long message with a shape at the top: grep stops at its first match, which must not read as clean.
# Only GNU grep (CI's) stops early enough to kill a writer piped into it; BSD grep passes either way.
run_save "eyJabcdefghijklmnopqrstuvw.eyJx"$'\n'"${REVIEW}"$'\n'"$(head -c 120000 /dev/zero | tr '\0' 'a' | fold -w 100)"
[[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"shaped like a credential"* ]] && t_pass "save 4: a 120 KB message with a credential's shape on its first line is not kept" || t_fail "save 4f: rc=${rc}: ${out:0:200}"
# Spellings bigger than a pipe's buffer: the writer must not die before awk has read them all.
big="$(head -c 15000 /dev/urandom | base64 | tr -d '\n+/=')"
run_save "${REVIEW}"$'\n'"leak: ${big:9000:40}" HELD_CLAUDE="${big}"
[[ "${rc}" -ne 0 && "${kept}" == '<none>' ]] && t_pass "save 4: a leak of a ${#big}-character secret is caught too" || t_fail "save 4c: rc=${rc}: ${out:0:200}"
rev_of() { awk '{ r = ""; for (i = length($0); i > 0; i--) r = r substr($0, i, 1); print r }' <<<"$1"; }
spellings=(
  "plain|${OAUTH}"
  "16 characters of it|${OAUTH:13:16}"
  "spaced out|$(sed 's/./& /g' <<<"${OAUTH:13:24}")"
  "split over lines|$(fold -w 7 <<<"${OAUTH:13:30}")"
  "upper-cased|$(tr '[:lower:]' '[:upper:]' <<<"${OAUTH:13:24}")"
  "reversed|$(rev_of "${OAUTH:13:24}")"
  "rot13|$(tr 'A-Za-z' 'N-ZA-Mn-za-m' <<<"${OAUTH:13:24}")"
  "base64|$(printf '%s' "${OAUTH}" | base64 | tr -d '\n')"
  "base64 after one more byte|$(printf 'x%s' "${OAUTH}" | base64 | tr -d '\n')"
  "base64 after two more bytes|$(printf 'xy%s' "${OAUTH}" | base64 | tr -d '\n')"
  "hex|$(printf '%s' "${OAUTH:13:24}" | od -An -tx1 | tr -d ' \n')"
  "the job token without its prefix|${GHTOK:4}"
  "an ANTHROPIC_API_KEY|sk-ant-api03-ZZ" # with HELD_CLAUDE set to a key below
  "a credential shape it never held|see sk-ant-abcdefgh in the env"
  "a credential shape split by a carriage return|see sk-ant-"$'\r'"abcdefgh in the env"
)
for s in "${spellings[@]}"; do
  label="${s%%|*}" text="${s#*|}"
  if [[ "${label}" == "an ANTHROPIC_API_KEY" ]]; then
    run_save "${REVIEW}"$'\n'"leak: x9Lm2Qp7Rt4Vw8Yz3Bn6" HELD_CLAUDE='sk-ant-api03-x9Lm2Qp7Rt4Vw8Yz3Bn6Cd'
  else
    run_save "${REVIEW}"$'\n'"leak: ${text}"
  fi
  if [[ "${rc}" -ne 0 && "${kept}" == '<none>' && "${out}" == *"Review not kept"* && "${out}" != *Q7vR2mXk9* && "${out}" != *x9Lm2Qp7* ]] \
    && ! grep -q 'claude_ran' "${TMP}/save-output"; then
    t_pass "save 2: a review carrying the secret ${label} is not kept, and the log does not repeat it"
  else
    t_fail "save 2: ${label}: rc=${rc}, kept '${kept:0:40}': ${out}"
  fi
done
run_save '' EXECUTION_FILE=''
[[ "${rc}" -eq 0 && "${kept}" == '' ]] && grep -qx 'claude_ran=false' "${TMP}/save-output" \
  && t_pass "save 3: Claude never ran: an empty file and claude_ran=false" || t_fail "save 3: rc=${rc}: ${out}"

# --- the jobs ----------------------------------------------------------------------------------------
job() { awk -v j="  $1:" '$0 == j {on = 1; print; next} on && /^  [A-Za-z_][A-Za-z0-9_-]*:[[:space:]]*$/ {on = 0} on' "${WORKFLOW}"; }
perms_of() { awk '/^    permissions:$/ {on = 1; next} on && /^      / {print; next} on {exit}' <<<"$1" | tr -d ' ' | sort | tr '\n' ' '; }
review_job="$(job claude-review)"
post_job="$(job post-review)"
nc() { grep -v '^[[:space:]]*#' <<<"$1"; }
[[ "$(perms_of "${review_job}")" == "contents:read issues:read pull-requests:read " ]] \
  && t_pass "job: the review job's token is read-only, and it has no id-token grant" || t_fail "job: the review job's permissions are '$(perms_of "${review_job}")'"
[[ "$(perms_of "${post_job}")" == "contents:read id-token:write pull-requests:write " ]] \
  && t_pass "job: the post job holds the write and OIDC grants" || t_fail "job: the post job's permissions are '$(perms_of "${post_job}")'"
[[ "$(grep -cx '      id-token: write' "${WORKFLOW}")" -eq 1 && "$(grep -cx '      pull-requests: write' "${WORKFLOW}")" -eq 1 ]] \
  && t_pass "job: id-token and pull-requests write appear once each, in the post job" || t_fail "job: a write grant appears outside the post job"
! grep -qE 'uses: (anthropics/claude-code-action|actions/checkout|\./)' <<<"$(nc "${post_job}")" \
  && t_pass "job: the post job runs no model and nothing from any checkout" || t_fail "job: the post job checks out code or runs a model"
grep -qx "    needs: claude-review" <<<"${post_job}" && grep -q 'uses: actions/download-artifact@' <<<"${post_job}" \
  && t_pass "job: the post job takes the review job's saved final message" || t_fail "job: the post job does not download the review"
order="$(grep -oE '^        id: (review_gh|drop_settings|claude-review|save)$' <<<"${review_job}" | sed 's/^        id: //' | tr '\n' '|')"
[[ "${order}" == "review_gh|drop_settings|claude-review|save|" ]] && t_pass "job: the wrapper, the dropped settings, the review, then the save" || t_fail "job: the steps run as ${order}"
grep -qx '        run: rm -f .claude/settings.json .claude/settings.local.json .mcp.json' <<<"$(awk '/^        id: drop_settings$/ {on = 1} on && /^      - / {exit} on' <<<"${review_job}")" \
  && t_pass "job: the checkout's Claude settings and .mcp.json are gone before the model starts" || t_fail "job: the drop step does not remove the checkout's settings"
[[ "$(grep -c 'uses: anthropics/claude-code-action' "${WORKFLOW}")" -eq 1 ]] && ! nc "$(cat "${WORKFLOW}")" | grep -q 'always()' \
  && t_pass "job: one model step, and nothing runs regardless of the steps before it" || t_fail "job: a second model step or an always()"
grep -q 'name: verify-pr-review' <<<"${review_job}" && t_pass "job: the review job uploads the final message" || t_fail "job: no upload of the review"
step_of() { awk -v id="$1" '$0 == "        id: " id {on = 1; next} on && /^      - / {exit} on' <<<"${review_job}"; }
grep -qx '          CLAUDE_CODE_SUBPROCESS_ENV_SCRUB: ${{ steps.scrub.outputs.value }}' <<<"$(step_of claude-review)" \
  && t_pass "job: the model step's env scrub (#1364) is what the scrub step decided" \
  || t_fail "job: the model step does not take CLAUDE_CODE_SUBPROCESS_ENV_SCRUB from the scrub step"
order="$(grep -oE '^        id: (drop_settings|scrub|claude-review)$' <<<"${review_job}" | sed 's/^        id: //' | tr '\n' '|')"
[[ "${order}" == "drop_settings|scrub|claude-review|" ]] && t_pass "job: the scrub is decided right before the model step" || t_fail "job: the steps run as ${order}"
# The scrub step's real block: on only where bwrap can make a sandbox (Claude Code will not start
# with the scrub on and no working bwrap), off explicitly and said so elsewhere.
extract_run_block "${WORKFLOW}" scrub >"${TMP}/scrub.sh"
[[ -s "${TMP}/scrub.sh" ]] || t_fail "could not extract the scrub step's run block"
BASH_BIN="$(command -v bash)"
scrub_with() { # <bwrap exit code, or "none"> ; sets value, out
  rm -rf "${TMP}/scrub-bin"; mkdir -p "${TMP}/scrub-bin"; : >"${TMP}/scrub-out"
  [[ "$1" == none ]] || { printf '#!%s\nexit %s\n' "${BASH_BIN}" "$1" >"${TMP}/scrub-bin/bwrap"; chmod +x "${TMP}/scrub-bin/bwrap"; }
  out="$(env -i PATH="${TMP}/scrub-bin" GITHUB_OUTPUT="${TMP}/scrub-out" "${BASH_BIN}" "${TMP}/scrub.sh" 2>&1)"
  value="$(sed -n 's/^value=//p' "${TMP}/scrub-out")"
}
scrub_with 0
[[ "${value}" == 1 && -z "${out}" ]] && t_pass "scrub: a bwrap that can sandbox turns the scrub on" || t_fail "scrub: working bwrap gave value='${value}': ${out}"
scrub_with 1
[[ "${value}" == 0 && "${out}" == *"Model shell not scrubbed"* ]] && t_pass "scrub: a bwrap that cannot sandbox turns it off, and says so" || t_fail "scrub: failing bwrap gave value='${value}': ${out}"
scrub_with none
[[ "${value}" == 0 && "${out}" == *"Model shell not scrubbed"* ]] && t_pass "scrub: no bwrap turns it off, and says so" || t_fail "scrub: no bwrap gave value='${value}': ${out}"
save_env="$(step_of save)"
grep -qx '          HELD_CLAUDE: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' <<<"${save_env}" \
  && grep -qx '          HELD_GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}' <<<"${save_env}" \
  && t_pass "job: the save step checks against every secret the review job holds" || t_fail "job: the save step is missing a held secret"
save_shapes="$(sed -n "s/^          SHAPES='\\(.*\\)'\$/\\1/p" <<<"${save_env}")"
post_shapes="$(sed -n "s/^          if grep -qE '\\(.*\\)' \"\\\${body}\"; then\$/\\1/p" <<<"${post_job}")"
[[ -n "${save_shapes}" && "${save_shapes}" == "${post_shapes}" ]] && t_pass "job: the save step and the post job check the same credential shapes" \
  || t_fail "job: the credential shapes differ: save '${save_shapes}' post '${post_shapes}'"
upload_if="$(awk '/^        id: save$/ {on = 1} on && /uses: actions\/upload-artifact/ {up = 1; next} up && /^        if: / {print; exit}' <<<"${review_job}")"
[[ "${upload_if}" != *always* && "${upload_if}" != *failure* && "${upload_if}" != *'!cancelled'* ]] \
  && t_pass "job: the upload runs only after the save step passed" || t_fail "job: the upload runs after a failed save: ${upload_if}"

# The head under review: read right after the checkout, before the PR's own install-gh action and the
# model run, a job output the post job takes; never from the review's text.
lines="$(grep -nE '^        id: reviewed_head$|^      - uses: \./\.github/actions/install-gh$|^        uses: actions/checkout@|^        id: claude-review$' <<<"${review_job}" | cut -d: -f2- | sed 's/^ *//' | tr '\n' '|')"
[[ "${lines}" == "uses: actions/checkout@v7|id: reviewed_head|- uses: ./.github/actions/install-gh|id: claude-review|" ]] \
  && t_pass "job: the reviewed head is read after the checkout, before install-gh and the model" || t_fail "job: the steps run as ${lines}"
grep -qx '      head_sha: ${{ steps.reviewed_head.outputs.sha }}' <<<"${review_job}" \
  && grep -qx '          REVIEWED_SHA: ${{ needs.claude-review.outputs.head_sha }}' <<<"${post_job}" \
  && t_pass "job: the post job takes the reviewed head from the review job's output" || t_fail "job: the reviewed head does not travel as the review job's output"
extract_run_block "${WORKFLOW}" reviewed_head >"${TMP}/reviewed.sh"
[[ -s "${TMP}/reviewed.sh" ]] || t_fail "could not extract the reviewed head step's run block"
git init -q "${TMP}/co" && git -C "${TMP}/co" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false commit -q --allow-empty -m x
co_head="$(git -C "${TMP}/co" rev-parse HEAD)"
reviewed_with() { # <event> <event head>; sets sha, out, rc
  : >"${TMP}/reviewed-out"
  out="$(cd "${TMP}/co" && env GITHUB_EVENT_NAME="$1" EVENT_HEAD="$2" GITHUB_OUTPUT="${TMP}/reviewed-out" bash "${TMP}/reviewed.sh" 2>&1)"
  rc=$?
  sha="$(sed -n 's/^sha=//p' "${TMP}/reviewed-out")"
}
reviewed_with workflow_dispatch ''
[[ "${rc}" -eq 0 && "${sha}" == "${co_head}" ]] && t_pass "reviewed head: a dispatch reviews the checked-out head" || t_fail "reviewed head: dispatch gave rc=${rc} sha='${sha}': ${out}"
reviewed_with pull_request dddddddddddddddddddddddddddddddddddddddd
[[ "${rc}" -eq 0 && "${sha}" == dddddddddddddddddddddddddddddddddddddddd ]] && t_pass "reviewed head: the automatic run reviews the head its merge ref was made from" || t_fail "reviewed head: pull_request gave rc=${rc} sha='${sha}': ${out}"
reviewed_with pull_request 'dddd; echo x'
[[ "${rc}" -ne 0 && -z "${sha}" ]] && t_pass "reviewed head: anything but a full SHA fails the job" || t_fail "reviewed head: a bad head gave rc=${rc} sha='${sha}'"

printf '\n[review-post] %d passed, %d failed\n' "${pass}" "${fail}"
[[ "${fail}" -eq 0 ]]
