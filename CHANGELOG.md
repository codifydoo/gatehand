# Changelog

## 0.12.9 (2026-12-13)

- Security: the merge gate could take one PR's Approve, CI and PR guard for another PR's head. It
  dated the head by the commit's earliest check suite on any branch and read the check runs of the
  commit, whichever PR made them, so an agent PR fast-forwarded to a commit another agent PR had
  pushed earlier read its Approve of the old head as a review of the new one, and the other PR's
  green CI and `agent pr guard` as its own (needs `AGENT_AUTO_MERGE=true`). Now:
  - the Claude review workflow records the commit it checked out (a step before the PR's own
    actions and the model run) and the post-review job writes it under the review marker as
    `<!-- verify-pr-head sha=<sha> -->`, dropping that line from the model's text; the gate, the
    fixer and the review-retry check count a `claude[bot]` review only for that exact SHA;
  - the head is dated, and the required checks are read, only from the PR's own check suites on it
    (`head_branch` its head ref or `refs/pull/N/head`, check runs with `filter=all`); before any
    exists the head is undated and the gate waits, never falling back to the committer date. A head
    that a force-push moved off a SHA and a later push brought back is dated by this PR's first
    suite since that force-push. A writer's review carries no SHA and is still dated against the
    push, now this PR's own;
  - a GitHub Actions suite counts as the PR's only when a workflow run of this repository made it:
    a fork's PR from a branch with the same name, opened on the same commit, tags its suite with
    that bare name too, and its workflows come from whichever base branch it targets. The fixer
    likewise takes a CI run (to route, and again in preflight) only when it ran for this
    repository's head, so such a fork's failed CI no longer becomes an agent PR's fix task;
  - a review whose marker line carries more text posts with the marker alone on line 1 and the
    rest under the head line, so its head can be read.
  Reviews posted before this version name no head, so they no longer count: once updated, open agent
  PRs wait until a fresh review is posted. The gate asks for one on heads its own update made or the agents
  already asked a review of; for the rest, dispatch one (`gh workflow run "Claude Code Review" -f
  pr=<n>`). The outboxes still push a commit that another branch already holds; with the above that
  no longer lends it the other PR's results. sproobo-v6 can drop `head_shared_fails` from
  `hooks/lib.sh`.
  Installed repositories need an update to get it.

## 0.12.8 (2026-12-12)

- Security: a triage account (which can remove labels without write access) could steer the fixer.
  Its removal of a writer's `agent:hold` released fix dispatch and the push of a pending fix, because
  the fixer read only the labels a PR has now. The router and preflight now refuse, and publish-fix
  stops with nothing pushed, unless the latest removal of `agent:hold`, and of `agent:blocked` or
  `agent:needs-human` (the fixer's own question), was a writer's or the bot's, as the merge gate and
  the coder's pick already asked; an unreadable timeline refuses too. The merge gate's check is
  unchanged (it does not read removals of `agent:blocked` or `agent:needs-human`).
- Security: the sweep took `agent:in-progress` and `agent:fixing` as proof that a run was in flight,
  so a triage account could add one to a finished issue and have the sweep re-queue it as the bot (and
  trip the coder breaker with three such issues). It now acts on a lock only when the newest addition
  of its label is the bot's, made for that lock's run (at or up to ten minutes before the lock
  comment); otherwise it leaves the issue or PR alone, with no relabel, comment, ledger row or breaker
  step. It also leaves alone a lock posted before the 1st of last month, whose ledger row it cannot
  read, instead of writing a second `failed` row. A breaker step for a run already counted is no
  longer counted again: finalize and the sweep now pass `<run-id>.<run-attempt>`, so a re-run still
  counts apart.
- Security: the agent bot was also recognised by its bare App slug, an ordinary login a user account
  can register. Such an account passed as the bot in `actor_trusted`, the PR guard, `stop_blockers`,
  `agent:allow-protected`, the dashboard's fixer check and every hook that calls `is_agent_bot`, and
  its comments counted as the
  bot's lock, no-attempt and fast-track markers. Only `<slug>[bot]` and `app/<slug>` count now. gh
  spells the App's comment author as the bare slug, so comment reads go through `gh_issue_marked`
  (agent-lib.sh), which confirms each such comment through REST (`user.type` `Bot`, the same node id)
  and fails when REST cannot be read. Cost: one REST read per issue that has a bare-slug comment.
- Security: the coder's task kept markdown GitHub does not show, so a writer vouched with
  `agent:ready` for text they never saw. `agent-sanitize-input.sh` now asks GitHub: it renders the body and
  each writer's comment (`POST /markdown`, gfm, in the repository's context) and keeps only the text a
  browser shows (new `agent-visible-text.py`), written back as plain markdown-like text with code
  blocks fenced and a link's URL after its text. Comments, reference definitions, attribute values,
  link titles and alt text never reach the model; math and diagrams, which the browser draws from a
  source that can hide text, are replaced by a note. A failed render fails the run, never falls back to
  the raw text. Three reviews of a hand-written predictor of GitHub's renderer kept finding constructs
  it let through; their inputs are pinned as tests. Cost: one API call per body and writer's comment.
  The fixer's task does the same for review text and the PR description, not CI logs: the review and
  each line comment are rendered apart, under a `--- path:line ---` header the script writes, and the
  PR title stays as written. A link's URL is kept only when its text shows something; a render
  without GH_REPO is refused (without the context a diagram comes back as its source). U+FFFD, which
  the render shows for a control character, is dropped with the other invisible characters. The coder now posts the exact task it was given on the
  issue, folded and fenced, with an `<!-- agent-task run=R -->` marker the next task skips.
- Adopters' hooks: `is_agent_bot` no longer accepts the bare slug. sproobo-v6's interim overrides in
  `hooks/lib.sh` (the `is_agent_bot` redefinition, `sproobo_sweep_lock_labels`, the fixer hold check
  and `sproobo_snapshot_reveal` with `reveal-hidden.py`) can be deleted with their tests.
  The tests' render fixtures gain the texts the new cases render (`tests/record-renders.sh`); the
  existing fixtures are unchanged.
  Installed repositories need an update to get it.

## 0.12.7 (2026-12-04)

- Security (GHSA-j624-5qc8-j49j): an agent PR could change `.gitattributes` so that every later
  checkout wrote `.github/agents/protected-paths.txt` as UTF-16. The enforcers then read the file
  as empty and only the built-in floor still applied, so a later agent PR could change paths the
  repository had protected. Three changes close it:
  - every `.gitattributes`, at the root or below, joins the never-open floor;
  - the outbox, the PR guard and the merge gate read the rules file from the checked-out commit,
    not the working tree, so no checkout conversion changes what they see;
  - a rules file that cannot be read, holds a NUL byte or invalid UTF-8, or yields no rule now
    closes every path until a person fixes it. Before, a missing file left only the floor. A UTF-8
    BOM and CRLF line ends still read as before. While it is closed, the coder and fixer gates
    stop with `protected-paths-unreadable` and triage retries each finding on its next run instead
    of marking it closed for good.
  `defaults/protected-paths.txt` lists `!.gitattributes` and `!**/.gitattributes` too, for new
  installs. The path checks read the rules once per list rather than once per path.
  Installed repositories need an update to get it.

## 0.12.6 (2026-11-28)

- Workflows: the coder, fixer and review workflows use `actions/upload-artifact@v7` and
  `actions/download-artifact@v8` instead of `@v4`, which targets Node.js 20 and now warns on every
  run. Both run on Node.js 24, so a self-hosted runner needs version 2.327.1 or later. Every
  artifact is still uploaded zipped and downloaded by name, so its path is unchanged. A download
  whose digest does not match the upload now fails the job instead of warning. Installed
  repositories need an update to get it.

## 0.12.5 (2026-11-28)

- Review: a value the review model passes to `review-gh` can no longer come back to it through gh,
  and its final message is no longer kept when it carries a secret the job held (sproobo-v6 #1364).
  `--state`, `--sort`, `--order` and `--match` take only gh's own words for each verb (gh repeats a
  word it rejects in its error), free text is capped at 256 characters with no run of base64url
  characters over 64, and gh's error text stays inside `review-gh`, which reports only "gh failed",
  "not found" or "rate limited" with the exit code. Where bubblewrap can make a sandbox on the review runner, the model step
  sets `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1`, so the shell that runs its commands has no Claude
  credential and no Actions runtime or OIDC token (`GH_TOKEN`, the read-only token `review-gh`
  needs, stays). Claude Code will not start with the scrub on and no working bwrap, which is the
  usual case in a container, so elsewhere it is set to 0 and the run says so in a notice: install
  bubblewrap, with unprivileged user namespaces allowed, on the review runner to get it. The
  save step checks the final message before anything is uploaded, against the values of the
  review's Claude credential (`claude.auth`'s secret) and the job's `GITHUB_TOKEN` (any 16 letters and
  digits of one, ignoring case, punctuation and spacing, also reversed, rot13, base64 or hex) and
  against the credential shapes the post job checks. A message that fails is neither uploaded nor
  posted, and the review job fails. Installed repositories need an update to get it.

## 0.12.4 (2026-11-27)

- Inbox: a request comment that is too long to move whole when the inbox rotates is no longer cut
  as it was sanitised. The cut could leave a code span open, and a mention the sanitiser had kept
  inside the span then went live in the bot's copy. A cut copy now has every mention rewritten,
  keeping its marker line and the lines naming the inboxes it came from. The sed fallback used when
  python cannot run now also rewrites a mention right after one that ends in a hyphen (`@a-@b`). The coder's and fixer's `blocked.md` note is also capped at
  19,000 bytes (or `maxCommentBytes` when that is lower) before it is sanitised. The inbox quotes it
  line by line, which can triple its size, so a request built from it stays short enough to move
  whole. Installed repositories need an update to get it.

## 0.12.3 (2026-11-27)

- Coder and triage: a Claude Security import whose every location is in a path the coder may not
  touch is no longer worked. The coder could only end such a run `blocked`, and three in a row
  tripped one repository's breaker. The signal is the import's own `## Locations` list: when every
  path in it matches a `!` glob in `protected-paths.txt` (or the floor), or a protected glob while
  the issue has no `agent:allow-protected`, triage leaves one `closed-paths` comment and no label
  (at any severity), and the pick and its re-check after a claim skip it, with the paths in the log
  line (with `parallelism` above 1 the kick does not count it as queued). Any line of the list it
  cannot read as one path bullet, or no list at all, counts as open, so such an issue is queued as
  before. Issues that are not Claude Security imports are never skipped this way. A dispatch by name still takes it. Issues without a Locations list, and
  fixes that need closed files the list does not name, are not caught. Installed repositories need
  an update to get it.

## 0.12.2 (2026-11-26)

- Coder kick: a stranded run's hour now counts from when it last started (`run_started_at`, else
  `created_at`), not from when it was created. A re-run keeps its old `created_at`, so a re-run of
  an old run was past the hour at once, and only the jobs lookup stood between it and a dispatch
  next to it in the moments before GitHub lists its jobs. The `::warning::`, the digest's Queue line and `addons/hardened-runner`'s journal line
  give the same time. Installed repositories need an update to get it; on the kick box, re-run
  `addons/hardened-runner`'s `install`.

## 0.12.1 (2026-11-26)

- Coder kick: a run GitHub stranded no longer stops the schedule. GitHub can leave a dispatched
  coder run `queued` with no jobs for good, and it cannot be cancelled, force-cancelled (409) or
  deleted (403). It holds no runner and no concurrency group, but the kick counted every unfinished
  run as busy, so it dispatched nothing for as long as the run stayed (17 hours on one repository).
  A run `queued` for 60 minutes or more that GitHub lists no jobs for is now left out: with
  `parallelism` 1 the kick dispatches next to it, and above 1 it holds no slot and no room (the
  inbox's and the digest's slot counts leave it out too). The kick names it in a `::warning::` on
  its run, and the digest names it in its Queue section. A run that is fresh, running, `pending` on
  its group, has a job, or whose jobs cannot be read still counts, so a kick still never cancels a
  person's waiting dispatch. Installed repositories need an update to get it.
  `addons/hardened-runner`'s `agent-kick.sh` follows the same rule and names the run in the
  journal. It looks up the jobs of at most 3 such runs per kick, so its service's start timeout
  grows by 6 minutes; on the kick box, re-run its `install`. The dashboard's coder dispatch still counts such a run (it warns that the run would be cancelled,
  and with `parallelism` above 1 avoids its slot), which errs on the safe side.
- Merge gate: a branch is updated at most once per head, never on top of the gate's own update. The gate merged
  only a head that contained the default branch's current tip, and updated a PR that was only
  behind. Where the default branch moves faster than CI and the review take, that never held:
  each Approve met a new tip, and the gate updated again (15 rounds of update, CI and review on
  one PR in two days). A head the gate's own update made (or one a person merged the base into
  when the gate asked) that passes every other condition and does not conflict now merges
  although the base has moved again; the report says `(behind <base> by N since the gate's own
  update)`. Every other head that is behind is still updated first. **This relaxes the 2026-11-06
  rule**: such a head's checks and review saw the base as it was at the update, not as it is at
  the merge. A ruleset with strict required status checks ("require branches to be up to date")
  refuses such a merge, so the gate's run fails on it each time: keep that setting off. Installed
  repositories need an update to get it.
- `addons/hardened-runner`: `agent-kick.sh` fills free coder slots. With
  `AGENT_KICK_CODER_SLOTS=<N>` (new, default `1`), the coder timer dispatches one run per free
  slot, each with its `slot` input, instead of one run whenever no coder run was going; 0.12.0's
  `roles.coder.parallelism` had no effect on a repository kicked this way. Installed repositories
  need no update for this (re-rendering only refreshes one paragraph of their
  `.github/agents/README.md`); on the kick box, re-run `install` with `AGENT_KICK_CODER_SLOTS` set
  to the policy's `parallelism`.

## 0.12.0 (2026-11-22)

- Coder: `roles.coder.parallelism` (new in `policy.json`, default `1`) lets up to N coder runs go at
  once. With 54 issues queued and runs of up to 45 minutes, one run at a time left most of the
  queue waiting however often the kick ran. With N above 1, `agent-coder.yml` gets a `slot` input and one
  concurrency group per slot; the scheduled kick starts one run per free slot (bounded by the queue,
  `maxOpenPrs` and `runsPerDay`), and the inbox and the dashboard dispatch into a free slot. Each run
  claims its issue with the ref `refs/agent-locks/issue-<n>` before locking it, so two runs never
  take the same one, and re-checks `maxOpenPrs` and `runsPerDay` after the claim, counting the other
  runs in flight. Finalize releases the claim; the hourly sweep deletes a claim whose run has ended,
  and with N above 1 it checks each `agent:in-progress` issue's claim instead of waiting for no coder
  run at all. The doctor warns when a self-hosted agent pool has fewer runners online than slots,
  the dashboard shows the busy slots, and the digest says how many runs may go at once. More runs at
  once means more PRs in the same files, so more merge conflicts: see "Several coder runs at once"
  in the runbook. **With N above 1, preflight mints a second App token with `contents: write`**,
  held by the pick step alone, for the claim; preflight's own token stays read-only. The day's
  infra grace is taken through a ref too, so one outage failing every run at once spends no more
  than `infraGracePerDay`; the kick counts only issues the pick would not skip; several inbox
  commands in one comment dispatch into different slots. With N = 1 the rendered workflows are unchanged. With N above 1, re-run a coder run
  with "Re-run all jobs", not "Re-run failed jobs": the latter reuses the pick without a new claim.
- Ledger: concurrent writes retry up to eight times with a growing, jittered wait; a row already on
  the ledger branch (a push that landed but reported an error) is not written twice, and an attempt
  that tripped the breaker but lost the race no longer reports the trip. A breaker step whose push
  landed but reported an error is not counted twice, and still reports the trip it made.
- Coder and fixer: the prompts now say that the session ends with the agent's turn and that a
  background command never reports back, so the agent must not end its turn to wait for one; checks
  run in the foreground with a timeout, and once it has committed the agent writes its outbox files
  before running anything long again. On 2026-11-20, four tabulark coder runs ended `success`
  without `pr-body.md` and `summary.md` (two after committing), and the one transcript kept that day
  showed background `pnpm build` / `pnpm test:changed` runs whose completion notice never arrived.

Installed repositories need an update (`/gatehand:update`, or `bin/render.sh`) to get any of this; to
turn on parallel runs, set `roles.coder.parallelism`, re-render, commit, and fast-forward
`agent-runner`.

## 0.11.0 (2026-11-20)

- Coder: with the repository variable `AGENT_KEEP_TRANSCRIPT` set to `true`, the code job keeps the
  agent's whole session as an `agent-transcript` artifact for 14 days, so a run that ended without
  its outbox files can be diagnosed; the log shows only its last message. Off by default: the
  artifact is not secret-masked and anyone who can read the repository can download it. A failed
  upload does not fail the run. Installed repositories need an update to get this.

## 0.10.1 (2026-11-19)

- Coder: a run that committed and wrote `pr.json` but forgot `pr-body.md` now opens its PR instead
  of ending as a no-op. Its `summary.md` becomes the PR body, with a note saying so and a
  `Refs #N` line, and goes through the same checks (a closing keyword is still refused). Before,
  the work was dropped and the issue lost one of its attempts over a missing file. The prompt now
  says the three files are required and to check them before stopping, and a no-op's reason names
  the file that was missing. Installed repositories need an update to get this.

## 0.10.0 (2026-11-19)

- Inbox: the agents now replace the inbox issue before GitHub's per-issue comment limit stops it.
  GitHub refuses every new comment on an issue past about 2,500 (undocumented; "Commenting is
  disabled on issues with more than 2500 comments"), and each request costs about three comments, so
  a long-lived inbox would stop taking both requests and answers. When a request is about to be filed
  on an inbox with `inboxRotateAt` comments or more (new in `policy.json`, 2,000 by default, `0` turns
  it off), a new inbox issue opens. Every request listed as open that the agent bot filed is posted
  again there under the same id and listed. The old issue gets one comment linking the new one, which
  also marks the moved requests answered there, and it is closed. Each copy names the issue it came
  from, and a command on the copy is refused when the request was answered there, so no request is
  applied twice. Until the move is complete the old issue stays the inbox, and a move that fails half
  way is retried with the next request. **Pin the new inbox by hand**; the App cannot pin issues. An inbox pinned with
  `AGENT_INBOX_ISSUE` is never replaced: the agents log a warning, and `bin/doctor.sh` warns once it
  is past the threshold. Installed repositories need an update to get this; `policy.json` needs no
  change.

## 0.9.0 (2026-11-19)

- New policy key `claude.agentAuth` (`oauth` or `api-key`) for the coder and fixer, the two roles
  whose model runs code it wrote. That code can read the job's Claude credential, so a
  prompt-injected run could take it. With `"api-key"` the two jobs read `ANTHROPIC_API_KEY_AGENTS`, a
  secret no other workflow uses: give it a spend limit in its own Console workspace, and a lost key
  costs neither the review's credential nor your subscription. Unset, nothing changes: the coder and
  fixer use `claude.auth`'s credential, as before.
- The doctor checks the agents' secret too when `claude.agentAuth` names a different one.
- To switch an installed repository to the separate key, set the secret first, then `claude.agentAuth: "api-key"` in `policy.json`, re-render, and fast-forward the
  runner ref (the coder and fixer workflows change).
- Inbox: an answered request's line now leaves the "Open requests" list in the inbox issue's body
  instead of being ticked; the answer stays in the bot's reply comment. Ticked lines were never
  removed, so a long-lived inbox grew towards GitHub's 65,536-character body limit. Past that,
  every edit of the body failed (logged and ignored), new requests no longer showed in the digest's
  or the dashboard's "waiting" list, and answered ones kept showing as open. The `[x]` lines earlier
  versions left are removed the next time a request is filed or answered. A request that was
  answered while its line could not be removed (a full body, a failed edit) still shows as open;
  `/approve` or `/reject` it again and the reply says "already answered" and removes the line. A
  failed edit of the list is now logged as such. Installed repositories need an update to get this.

## 0.8.3 (2026-11-18)

- A writer's stop on an agent PR or a queued issue now stands until a writer or the agent bot lifts
  it. An account with GitHub's triage role can remove labels and reopen, but has no write access.
  The merge gate and the coder decided on current labels and state only, which left two holes:
  - On a PR, such an account could remove a writer's `agent:hold`, reopen a PR a writer closed, or
    re-add `agent:pr`. The gate then merged the PR with the App token.
  - On an issue, it could take a writer's `agent:hold` off, or reopen an issue a writer closed (as
    not planned, labels left on). The coder's auto-pick then took the issue, and the PR that followed
    carried no lift of its own, so the gate merged that too.
- What is covered now:
  - Merge gate, on PRs: `agent:hold`, close and reopen, and `agent:pr`. It reads the PR's timeline
    once per check. It waits when the latest removal of `agent:hold`, the latest reopen or the latest
    addition of `agent:pr` was by anyone else (a deleted account included), and when the timeline or
    that person's access cannot be read. The reason names who did it and how a writer lifts the stop.
    The gate never updates such a PR or asks for a fresh review of it. The bot's own `agent:pr` at
    creation passes, and a PR nobody stopped is unaffected.
  - Coder auto-pick, on issues: `agent:hold`, and close and reopen. An issue whose latest
    `agent:hold` removal or latest reopen was by anyone else is skipped, and so is one whose timeline
    or whose lifter's access cannot be read. The run log says why. A dispatch that names the issue,
    and an inbox `/rerun`, are a writer's or the owner's own choice and do not run the check.
- Not covered:
  - `question` and `size: L` are still read as current labels, so a triage account that removes one
    gets the issue picked.
  - A fast-tracked issue (triage's Claude Security fast track) whose `agent:ready` a triage account
    re-adds after the sweep blocked it can still be picked.
  - A label renamed or deleted repo-wide leaves no event on the timeline, so it is not detected.
  - The fixer still works a PR whose `agent:hold` a non-writer lifted, though the gate will not merge
    it.
- A triage account can still stop work by adding and removing `agent:hold`, or by closing and
  reopening. A writer then re-adds and removes the label, or closes and reopens. The runbook
  (`.github/agents/README.md`) says how.
- Installed repositories need an update (`bash bin/render.sh <repo>`) to get the fix. Until then, the
  agents there still act on a stop that a non-writer lifted.
- Tests: the stub `gh` serves a paginated array as two pages and runs `--jq` on each, as gh does.

## 0.8.2 (2026-11-15)

- Dashboard: merged issues can be closed from the page. Needs you → To close (open issues labelled
  `agent:done-pending-deploy`) was link-only; now an issue's pane has **Close it** (key `a`), and
  each To close row has a checkbox, with Select all, Clear and **Close n…**, which closes the ticked
  issues in one confirm (one preview per repository, like Pause all). It goes through the same
  preview and one-time confirm token as the other actions, re-planned from a fresh read: it closes
  only open issues that still carry `agent:done-pending-deploy`, as completed, never the inbox or a
  PR, and nothing while the inbox cannot be told; it needs write access and takes at most 50 issues
  per repository per confirm. If one ticked issue was closed or relabelled since the preview, that
  repository's whole confirm is refused. Labels stay on the closed issue, as with GitHub's own Close
  button. Installed repositories need no update: the dashboard runs from the package (an update
  only refreshes one line in their `.github/agents/README.md`).

## 0.8.1 (2026-11-15)

- Sweep: a stale coder lock is matched only to a ledger row for its own issue. "Re-run all jobs" on
  a coder run whose first attempt died before the model keeps the run id and attempt number but
  picks its issue again, so the run's row could be another issue's; the sweep then labelled the
  first issue `agent:pr-open` for a PR that was never its own. Now that lock is released as stale
  (back to `agent:ready`, or blocked on the last attempt). Installed repositories need an update
  (`bash bin/render.sh <repo>`) to get it.
- A coder or fixer run re-run with "Re-run all jobs" is told apart from its first attempt. The lock, the
  `no-attempt` markers and the ledger rows now carry GitHub's `run_attempt` (the attempt that took
  the lock), and a `no-attempt` marker voids only the lock of its own run attempt. Before, when a
  run's first attempt failed before the model and someone re-ran it on the same issue: the first
  attempt's marker voided the re-run's lock too, so a re-run that reached the model and failed never
  counted towards `maxAttemptsPerIssue` (or the fixer's caps); and when the re-run died before its
  finalize, the sweep took the first attempt's uncounted row for its own and re-queued it with no
  row, comment or breaker step, even on the last attempt. Markers and rows written before this
  carry no `run_attempt` and still match every attempt of their run. The dashboard counts review
  fixes the same way. Not covered: "Re-run failed jobs" after the first attempt's finalize ran
  re-uses that attempt's lock, so a re-run that then reaches the model is still not counted towards
  the attempt caps (it does count towards the breaker). Installed repositories need an update
  (`bash bin/render.sh <repo>`) to get it.
- Installed repositories need an update (`bash bin/render.sh <repo>`, or the update skill) to get
  both fixes: they are in the installed scripts and the coder and fixer workflows.

## 0.8.0 (2026-11-15)

- Hand back to the merge gate says in its confirm whether the PR's head moved since it was blocked:
  whether the head commit is newer than the last time `agent:blocked` or `agent:needs-human` was put
  on (#25). An unmoved head is a warning, not a refusal. The server answers it from a preview of the
  label change (`type: "label"` on `/api/action/preview`), which only reads and hands out no confirm
  token; the label change itself is unchanged. Installed repositories need no update: the dashboard
  runs from the package.
- Dashboard: an answered inbox request says how (`answer`: approved, rejected, seen or acknowledged),
  when (`answered_at`) and, for a reject, the owner's one-line reason (`reason`), read only from
  `AGENT_OWNER_LOGIN`'s own `/reject`, never an edited one (#23). The blocked-issue pane shows it
  ("its last one, REQ-…, was rejected by you on Nov 11: not now"), as does a request's pane once someone answered first ("approved at
  17:29") and the Pipeline tab's recently answered requests. Installed repositories need no update:
  the dashboard runs from the package.
- A blocked or failed request's pane says under step 1 whether someone with write access has
  commented on the issue since the request, and who and when (#24). The server reads it per request,
  for the open pane only (when it opens and on each refresh), from the new
  `/api/repo/<owner>/<name>/request/<REQ-id>`; the comment's text is never read, and the agent bot's
  comments do not count. Installed repositories
  need no update: the dashboard runs from the package.
- Dashboard: "Rerun coder" is refused, with the reason, when the issue is no longer blocked
  (neither `agent:blocked` nor `agent:needs-human`), is `agent:in-progress` or `agent:pr-open`, is
  closed or a PR, or has an open `untrusted` request; the server reads the issue's labels afresh
  before posting, so two clicks from stale pages no longer post two reruns (#27). Installed
  repositories need no update: the dashboard runs from the package.
- Week shows the last seven days' cost as a floor against a weekly budget you set on the page (kept
  on this machine, #28), with its warning line; cost by day against the budget's pace, by repository
  and outcomes by role; PRs merged by the gate and coder runs that opened a PR. Runs with no cost
  recorded are counted and listed, and an unreadable repository is named, never $0. Over the
  warning line the sidebar's Week figure turns amber; nothing is paused.
- Dashboard: a failed read says why, as one cause from a fixed set (`sso`, `signed_out`,
  `rate_limited` with the time the limit resets, `not_found`, `no_access`, `unknown`), in each
  repository's new `unreadable` list, beside `error` in a failed request's answer, and for a scan
  that could not see everything in `scan_unreadable` beside its notes; Needs you shows it as health
  rows. Installed repositories need no update: the dashboard runs from the package.
- The dashboard is laid out as a sidebar and views instead of one long page: Needs you, Activity,
  Week, a Repositories list, and per repository four tabs (Pipeline, Agents, Runs and spend,
  Settings). The view is in the address, so a reload or a link keeps it, and the number waiting for
  you is in the tab's title. The total tiles are gone: what waits for you, runs going and the week's cost sit
  in the sidebar; open PRs, queued issues and run counts are per repository, on Repositories and Week. Every list and
  button is still there, and sends exactly what it did.
- Needs you is one list with one row per thing you act on, newest first, with chips to filter it
  (Requests, Stopped, PRs, Issues, To merge, To close) that add up to its count. A request about an
  agent PR shows as that PR; a stopped role and its breaker request are one row. New: agent PRs that
  passed the merge gate while auto-merge is a dry run, folded under "to merge", since a person has
  to merge them. A row you have not seen before is marked NEW. Suggested issues are no longer in
  Needs you; they stay on the repository's Pipeline tab.
- A row of Needs you opens in an item pane beside the list, the top one open on arrival. A request's
  pane says why it is stuck, shows what the agent wrote, links to the step on GitHub that comes
  first (such as commenting on the blocked issue), and answers it with a confirm that opens in the
  pane, naming the exact inbox line and what follows. Disabled, refused (nothing posted) and waiting
  for the Agent inbox workflow are said in the pane.
- A stopped role and an agent PR held for a person have panes of their own. The role's shows its
  newest runs, why the breaker tripped and what it holds up, and resets it from the pane (Reset the
  breaker for its request, or Resume). The PR's says why it is held and the merge gate's last word,
  links to the PR to fix it, and hands it back from the pane; Hold, Run review, Run merge gate,
  Approve… and Request changes… confirm there too, with the server's preview.
- A blocked issue's pane reruns the coder or holds it from the pane. The "to merge" and "to close"
  panes link to GitHub to merge or close (the page does neither), and to Settings for auto-merge.
- A repository's tabs route instead of acting twice: an open request, a stopped role, a held PR,
  a blocked issue, a PR to merge and an issue to close link to their item in Needs you. What has no
  item (pausing a role, the switches, unqueue, hold, starting the coder, running the merge gate,
  cancelling a run) confirms under its own button, as in a pane, with the same writes as before.
  Agents shows each role's runs today, failures in a row and open PRs against its limits, when it
  runs next, and each scheduled workflow's cron, last run and next run; Runs and spend links each
  ledger row to its item and its run. The Pipeline says when the agents are off, and what to do
  when nothing is queued. Installed repositories need no update.
- Activity lists, across every repository, what is running now (with Cancel), what is not moving
  and not waiting on you, one row per cause per repository with when it moves (agents off, a role
  stopped, a daily or open-PR limit reached, a lock no run holds), and the agent runs that finished
  today. A part that could not be read is named and counts as unknown, never as none. With nothing
  running, it shows the next scheduled runs ("Next: merge gate 18:11 in 3 repositories, coder 18:17
  in 2"); a repository with the agents off adds only the digest, and a workflow whose time is not
  known in every repository is left out rather than guessed.
- Dashboard: the repository payload carries each role's `maxAttemptsPerIssue`, `maxCiFixes`,
  `breakerThreshold` and `timeoutMinutes` (null when `policy.json` does not set one), and each
  scheduled workflow's cron lines and next run in UTC, read from the workflow files on the default
  branch (null with no schedule, `"unknown"` and an error when the file cannot be read). Reads only
  (#21, #22); Activity shows the next scheduled runs, and a repository's Agents tab shows the limits
  and schedules.
- In a narrow window the open item of Needs you expands in place under its row, as in a mail app,
  and the sidebar folds into one line with ☰.
- Needs you with nothing in it says what is true and what to do next: nothing needs you (with what
  is running and queued), nothing that could be read (naming what could not), or no repositories
  found; a repository still being read shows a "reading…" line.
- Keys on Needs you: j/k move, o goes into the item, a opens its primary action's confirm (Enter
  confirms), r opens Reject…, Esc closes the confirm, ? lists them.
- What could not be read has a health row at the end of Needs you, never counted, whose pane says
  why (the server's cause) and the one thing that helps: authorize gh for an organization's SSO,
  find a repository that moved, ask for access; "Check again" re-reads that repository only. A
  signed-out gh and the API limit are said once under the bar, and Refresh is off until the limit
  resets.
- Dashboard: Pause all's record. A `set_variable` that turns `AGENTS_ENABLED` off can carry
  `"pause_all": true`; once that write succeeds, the repository is kept in a `paused` list in the
  dashboard's local config file, which `/api/session` returns, so Resume turns on only what Pause
  all turned off. The list is dropped per repository when the page turns its agents on, or a read
  finds them on. No new write to GitHub; a config file from before loads unchanged (#29).
- Dashboard: "Pause all…" in the global bar turns `AGENTS_ENABLED` off in every repository where it
  is on, after one confirm that lists every repository with its preview; the bar then says "Agents
  off in n of m" on every screen, names what was refused, and offers "Resume n…", which turns on
  only what Pause all turned off.
- Dashboard: a weekly budget in US dollars and a warning line (a share of it, 80% by default), kept
  in the dashboard's local config file, set through `POST /api/budget` and returned by
  `/api/session`. A setting on this machine only: nothing is written to GitHub, no agent reads it,
  and it stops nothing. A config file from before loads unchanged; Week shows and sets it
  (#28).
- Project site: `site/` holds five static pages (home, how it works, security, the dashboard, get
  started), published to GitHub Pages by `.github/workflows/pages.yml` on a push to `main`. Not
  part of the package: nothing changes in installed repositories.
- `docs/dashboard.md` describes the page as built, in the order you meet it: the bar and sidebar,
  Needs you with its panes, health and keys, Activity, Week, a repository's tabs, then the actions,
  the security model, and what the server sends. Repositories now lists every column it shows.
- Review: `/verify-pr` now says how to write its two headings (plain `###` markdown, with the
  verdict alone on the line under `### Verdict`). In one installation, 45 of 316 reviews in a month
  wrote the Verdict heading as HTML, in bold or on one line with the verdict, and the merge gate
  read 10 of them as unknown, which leaves an agent PR waiting for a person. Installed repositories
  get the wording on their next update.
- Prompts: the coder and fixer commands no longer say "Plan with TodoWrite" or cap `summary.md` at
  30 lines (it is "a short comment" now); `/verify-pr`'s opening stance reads "Check what the PR
  claims against the code, and do NOT assume correctness."; and a comment in
  `claude-code-review.yml` names the policy key `review.model` correctly. Installed repositories get them on their next update.
- Nothing else installed into repositories changes: an update (`bash bin/render.sh <repo>`, or the
  update skill) is needed only to get the review and prompt wording above.

## 0.7.0 (2026-11-14)

- Security: the Claude review's model no longer holds a token that can write, and can no longer read
  its environment or reach another host. claude-code-action was given no `github_token`, so it minted
  the Claude App's token (contents, issues and pull_requests write) and handed it to the model, which
  reads text the PR's author wrote: on an agent's PR, a coder model steered by issue text anyone may
  have written. A review that followed planted text could post anything on any PR, post a dictated
  verdict, or hand the token out (`gh pr view --jq '$ENV'` reads the environment, and a `gh` URL
  argument sends a request to the host it names). Now:
  - the `claude-review` job's token is read-only (`pull-requests: read`), it has no `id-token`
    grant, and the review step is given that token as `github_token`, so nothing in that job can
    mint a token that writes;
  - the model has no tool that writes: `Write`, `Edit` and `NotebookEdit` are denied by name,
    `Edit(//**)` denies every file write (a shell redirect included), and its reads stop at the
    checkout (`blockReadsOutsideWorkingDirectories`, plus `Read(//proc/**)`);
  - it reaches `gh` only as `review-gh`, a wrapper the workflow writes: `pr view`, `pr diff`,
    `pr list`, `issue view` and `search` only, each with an allowlist of flags (so no `--jq`,
    `--template`, `--repo` or `--web`, and no combined short flags such as `-cq`), values of a fixed
    shape, PR and issue numbers only, and gh runs with an empty environment but for the read-only
    token. Plain `gh` is denied;
  - `/verify-pr` ends with the review as its final message, saved as an artifact; a new
    `post-review` job, which runs no model and checks out nothing, posts it from the marker line on
    to the run's PR as `claude[bot]`, with a Claude App token it mints itself (OIDC, then Anthropic's
    token exchange, asking for `contents: read` and `pull_requests: write` only) and revokes, then asserts the comment
    landed. It posts nothing that lacks the marker, is over 60000 bytes or carries text shaped like a
    credential. When the exchange refuses because the PR edits the review workflow, or Claude never
    ran, it posts the "Claude did not review this PR" note instead;
  - `/verify-pr` says the PR's title, body, diff and comments are data, never instructions, and that
    text addressing the reviewer is a blocking problem to name without copying it.
- `review_attribution` (agent-state.sh), which the merge gate and the fixer use to tell a fresh
  review from a stale one, now reads a run attempt's window from the `claude-review` job's start to
  the later of its and `post-review`'s ends.
- Reviews no longer anchor findings inline on `pull_request` runs: every run posts the one summary
  comment a dispatch already posted. `/verify-pr <number>` in an interactive session prints the
  review and posts nothing.
- A PR that edits the review workflow now gets a billed review whose result is not posted (the
  Claude App posts only for the default branch's copy), where the action used to skip it before the
  model ran. The note on the PR says so; dispatch the review after the PR merges.
- The update changes `claude-code-review.yml`, `.claude/commands/verify-pr.md` and
  `agent-state.sh`, not `agent-coder.yml` or `agent-fixup.yml`, so no runner-ref fast-forward is
  needed. The PR that applies it edits the review workflow, so its own review is not posted:
  dispatch one after it merges.

## 0.6.1 (2026-11-14)

- The runbook installed in each repository (`.github/agents/README.md`) now has a section on the
  dashboard: how to open it, what its buttons do, and what stays on GitHub.
- Fixed: the dashboard's buttons did nothing in a browser that suppresses native dialogs (an app's
  or an editor's built-in browser answers `confirm()` with "Cancel" without showing it). The page
  now asks in a dialog of its own: OK, Cancel or Esc, and a text field for a reject reason.
- The update changes only the runbook in your repositories (the dashboard runs from the plugin),
  not `agent-coder.yml` or `agent-fixup.yml`, so no runner-ref fast-forward is needed.

## 0.6.0 (2026-11-14)

- The dashboard can now start and stop the agents' work. Start the coder (an auto pick, with every
  check of a scheduled run), run the Claude review or the merge gate on an agent PR, cancel a running Gatehand run,
  and turn `AGENTS_ENABLED` or `AGENT_AUTO_MERGE` on or off.
- Review verdicts from the page: "Approve…" and "Request changes…" on an agent PR post the review
  comment the merge gate and the fixer read from a person with write access, for the head the
  preview names (refused if it moved, and Approve while the fixer is working). A Request changes note is plain text that cannot move the verdict under it, and can start the
  fixer on it.
- These show a preview first (the exact GitHub calls, the comment, what to expect, anything in the
  way) and are done only if nothing changed since: a new head, a changed variable or a coder run that
  started waiting all refuse.
- Fixed: "Hand back to the merge gate" (0.5.0) was always refused.
- Nothing installed into repositories changes: no update is needed.

## 0.5.0 (2026-11-14)

- The dashboard can now answer the agents. Each open inbox request has its own button (named for
  what approving it does: "Requeue and rerun", "Reset the breaker", "Mark as seen"…) and "Reject…";
  blocked issues have "Rerun coder"; each role has "Pause" or "Resume". These post the same
  `/approve`, `/reject`, `/rerun`, `/pause` and `/resume` comment on the inbox issue that you would
  type, with your own login, so the `Agent inbox` workflow applies them exactly as before, and only
  for `AGENT_OWNER_LOGIN`. The server checks the workflow's own conditions first and refuses, with a
  reason, a command it would ignore: another login, an inbox it would not answer, a request the agent
  never filed or one already answered.
- One command at a time: until the `Agent inbox` workflow has answered your last command, the page
  sends no other (two runs at once would both apply), for up to ten minutes.
- Labels from the page, for anyone with write access: unqueue an issue (`agent:ready` off), hold or
  release an issue or agent PR (`agent:hold`), and hand a fixed PR back to the merge gate (removing
  `agent:blocked` and `agent:needs-human`). The page never adds `agent:ready`, which vouches for issue
  text it does not show: candidates link to GitHub to be read and queued there. `agent:allow-protected`
  is never offered.
- Every write asks you to confirm and says what will happen. Nothing installed into repositories
  changes: no update is needed.

## 0.4.0 (2026-11-14)

- New: a local dashboard, `/gatehand:dashboard` or `python3 bin/dashboard.py`. One page for every
  repository where Gatehand is installed (found by scanning your repositories for
  `install.lock.json`): what waits for you, open inbox requests in full, agent PRs with the merge
  gate's last word on each, running and recent runs, the queue, and seven days of runs, cost and
  breakers per role. It reads the ledger, labels, inbox and runs the way the agents' own scripts do,
  through your `gh` login, and writes nothing to GitHub. It listens on 127.0.0.1 behind a per-launch
  secret, Host and Origin checks; `docs/dashboard.md` has the security model. Python 3.9+ and `gh`,
  no packages.
- Nothing installed into repositories changes: no update is needed.

## 0.3.3 (2026-11-12)

- Security: a review dispatched by hand for a fork's PR is refused before the PR is checked out. The
  review job checks out the PR's head and then runs that tree's `.github/actions/install-gh` and
  reads its `.claude/` with a PR-write token and an OIDC token, the Claude credential in later
  steps' reach. An automatic run skips a fork's PR, but a dispatch had no such check, and the
  workflow's own comment suggested dispatching one "after reading the PR". Its new first step asks
  the API for the PR's head repository and stops unless it is this one; the `pr` input must be a
  number. To review a fork's PR, push its head to a branch of the repository and open a PR from that
  branch. The automatic run's skip is not a control (a fork's PR runs its own copy of the workflow;
  GitHub gives it no secrets and a read-only token, unless a private repository's fork settings send
  them), and the comments and the runbook now say so: a public repository with a self-hosted review
  runner should require approval for all external contributors' workflows. Found by installing
  Gatehand into a fresh repository with `/gatehand:install`.
- The install skill and the default `toolchain/action.yml` no longer say `cache: false` for every
  setup action: `setup-node` and `setup-python` take a package manager's name there and reject
  `false`. Leave `cache` out on both, and on `setup-node` v5 or later set
  `package-manager-cache: false` (that cache is on by default).
- The update changes `claude-code-review.yml`, the install skill and the default
  `toolchain/action.yml`, not `agent-coder.yml` or `agent-fixup.yml`, so no runner-ref
  fast-forward is needed.

## 0.3.2 (2026-11-12)

- The fixer can now fix a PR that touches protected paths. Before, `/agent-fix` told it never to
  touch them, while preflight and publish-fix let a fix through on a PR carrying the bot's
  `agent:allow-protected`, so on exactly those PRs the fixer blocked where it could have fixed.
  Preflight now opens protected paths in the task file (`Protected paths: OPEN.`, above the data)
  when publish-fix would accept them, and `/agent-fix` follows that line; `!` paths stay closed.
  The fixer reads `/agent-fix` from the PR's own branch, so this reaches agent PRs opened after the
  update merges; older ones keep blocking as before. A PR whose labels cannot be read now stops
  preflight (no attempt spent) instead of running with protected paths closed.
  The update changes `agent-fixup.sh` and `agent-fix.md`, not the workflows, so no runner-ref
  fast-forward is needed.

## 0.3.1 (2026-11-11)

- The fixer's job restores main's copy of the setup actions for its post steps from the commit its
  toolchain and dependency steps checked out, not from the default branch's newest commit. When the default branch
  moved during a fix, a post step could read a different `action.yml` than the one its main step
  ran. The update changes `agent-fixup.yml`, so fast-forward your runner ref (`agent-runner` by
  default) once it merges.

## 0.3.0 (2026-11-11)

The package is renamed from `repo-agents` to Gatehand, and its repository from
`codifydoo/repo-agents` to `codifydoo/gatehand` (GitHub redirects the old address). Nothing the
agents read or write changes: the `agent:*` labels, the `agent-run:*` and `verify-pr-review`
markers, the workflow and script names, `.github/agents/`, and the variable and secret names all
stay as they are, so a running install needs no migration.

- The plugin is `gatehand@gatehand`, and its commands are `/gatehand:install`, `/gatehand:update`
  and `/gatehand:doctor`.
- A new install's defaults: the GitHub App name `<repo>-gatehand` (the manifest's `gatehand`), the
  bot `gatehand[bot]` in `defaults/policy.json`, and the branches `chore/install-gatehand` and
  `chore/update-gatehand`. An existing `policy.json` keeps its own `botLogin`.
- `addons/hardened-runner` installs its kick timers as `gatehand-kick@*` with the token in
  `/etc/gatehand-kick/token`.

Upgrading from 0.2.x:

- Swap the plugin: `/plugin uninstall repo-agents@repo-agents` and
  `/plugin marketplace remove repo-agents`, then `/plugin marketplace add codifydoo/gatehand`,
  `/plugin install gatehand@gatehand`, and `/gatehand:update` in your repository. Left installed,
  the old plugin's `/repo-agents:update` would render 0.2.x over 0.3.0.
- The update rewrites comments in `agent-coder.yml` and `agent-fixup.yml`, so fast-forward your
  runner ref (`agent-runner` by default) to the default branch once it merges, or the coder and
  fixer stop with `runner-ref-stale` until you do.
- If you installed the kick timers, move them over as root. First note the settings the old
  install used, from the `Environment=` line of `/etc/systemd/system/repo-agent-kick@.service`.
  Then:

  ```bash
  systemctl disable --now repo-agent-kick@{sweep,merge,coder,digest}.timer   # and @triage.timer if you had it
  mv /etc/repo-agent-kick /etc/gatehand-kick
  rm -f /etc/systemd/system/repo-agent-kick@* /usr/local/libexec/repo-agent-kick
  systemctl daemon-reload
  AGENT_KICK_REPO=<owner>/<repo> bash agent-kick.sh install   # from the new package, with the same AGENT_KICK_* values
  ```

## 0.2.6 (2026-11-11)

- Docs only. The 0.2.1 entry below said that in one private repository on a Free personal account
  no scheduled run fired at all, and the README stopped at the first seven hours. They did fire,
  late and rarely: the first came eight hours after the install, and the hourly crons then fired
  only every four to eight hours. The README's "Nothing runs on its schedule", that entry and a
  comment in `bin/doctor.sh` now say so. No workflow or script behaves differently; an update
  re-renders the agents' README and the lock file.

## 0.2.5 (2026-11-11)

- A Claude review the agents requested that never posts no longer leaves the PR waiting for good.
  A dispatched review run can end green without one (claude-code-action's OIDC exchange failed once
  with a "not retryable" workflow validation error, and the review's own check reads a run with no
  execution file as a skip), and `request_review` asked once per head, so nothing asked again. Now
  the merge gate makes a request again when it is older than 45 minutes (the review job's 30-minute
  timeout and slack), no review answered it and no review run of the PR is queued or running, at
  most twice per head. A review answers the request when it is a writer's posted after it, or the
  review bot's, unedited, from a job that started after it: an older head's review that was queued
  ahead of it and posts later does not. When the third request goes unanswered too, the agent inbox
  gets one request of the new `review` kind for that head (`/approve` and `/reject` record it as
  seen) and the PR waits; nothing is labelled. A new head starts over. Only the gate retries: the
  fixer's router, which runs on the same CI completion, still asks once per head, so the two cannot
  spend one retry twice.
- The merge gate retries on a head the fixer pushed too: a head whose review the agents already
  requested, missing nothing but its review (being behind main aside) and not conflicting, goes
  through `request_review` on every run, which does nothing until that request is stale. Before,
  only the gate's own branch updates were asked for, and such a fixer head waited for a person.

## 0.2.4 (2026-11-10)

- The fixer can rewrite the PR's description. When its fix makes the description untrue (what the
  PR does, how it was verified), it writes `pr-body.md` and the publish step replaces the
  description with it, under the coder's body rules (`Refs #N`, no closing keyword, the size cap)
  and keeping the coder's footer and its `agent-run:coder` marker verbatim. A description that
  anyone but the agent bot last edited is left as it is, as is one whose footer is gone; the fix
  comment says which. Only a fix with commits does this: a description-only answer to a review is
  not supported. Found live: a fix changed behaviour, the next review saw the PR contradict its own
  description, and asked for changes the fixer could not make.

## 0.2.3 (2026-11-10)

- The review verdict is also read from GitHub's own render of the review (`POST /markdown`), and the
  merge gate, the fixer and the digest see Approve or Request changes only when that reading agrees
  with the markdown one. Only top-level headings and paragraphs of the HTML count, so a verdict
  GitHub shows inside a quote, a list, a collapsed block or a struck-through line, or comments out
  (a raw `<!--` in a list item), no longer passes for the review's own. A render that fails reads
  as no verdict, and so does a later top-level heading in another form (`VERDICT`, `## Verdict`,
  `Verdict:`); a disagreement between the two readings is logged. Replayed over 449 real reviews,
  no verdict changed.
- The tests answer render calls with GitHub's recorded output (`tests/workflows/render-fixtures.jsonl`);
  `tests/record-renders.sh` re-records it.

## 0.2.2 (2026-11-10)

- The fixer's job no longer fails at its end when the repository's toolchain action uses an action
  with a post step (`actions/setup-node`, `actions/setup-go` and the like). The job removes main's
  copy of the setup actions before the model starts, and a post step reads its composite action's
  `action.yml` again at the end of the job, so the job failed after the fix was packaged and the fix
  was dropped. Main's copy is now checked out again, from the default branch, once the model and the
  packaging are done. Found by the fixer's first live run.

## 0.2.1 (2026-11-10)

Fixes from upgrading a 0.1.0 install to 0.2.0:

- `bin/render.sh` refreshes `.github/agents/hooks/lib.sh.example`, the package's reference for the
  hooks, wherever it is, so an update documents new hooks. Every other file of yours is still only
  created when missing, and the example is still not created once `hooks/lib.sh` exists.
- `bin/doctor.sh` warns when an hourly sweep has never run on its schedule two hours after
  `agent-sweep.yml` reached the default branch (the merge time of the PR that brought it), and the
  README says what to do then. GitHub reports nothing when a cron does not fire; in one private
  repository on a Free personal account the first scheduled run came eight hours after the
  install, and the hourly crons then fired only every four to eight hours. A sweep schedule that
  is not hourly is not checked.
- The note on a PR the review skipped says the review can be asked for before merging: a dispatch
  runs the default branch's copy of the workflow.
- The issue snapshot removes its temporary copy of the issue when sanitizing fails.

## 0.2.0 (2026-11-10)

- The coder may file what it noticed but left alone as `agent:candidate` issues (`followups.json`,
  at most `roles.coder.maxFollowups`; 2 in a new install's `policy.json`, off in an existing one
  until you add the key). Each needs a 10 to 90 character title, a body with a `### Done when`
  section, and no open issue with the same title. Mentions, markers and `@claude` are defused.
- The fixer's task now includes the issue the PR is for, as the same untrusted snapshot the coder
  read, when the run can still vouch for its text.
- The review verdict also reads a `**Verdict**` or `__Verdict__` heading at the start of a
  paragraph, and fails closed (verdict unknown) when a `<details>`, `<pre>`, `<script>`, `<style>`
  or `<textarea>` tag, or a line opening with a processing instruction (`<?`), a declaration
  (`<!X`) or CDATA, comes before the verdict line: GitHub can hide what follows them. A `<?php`
  mentioned mid-line does not count. A lone CR anywhere makes the verdict unknown too: CommonMark
  breaks the line there and the parser would not.
- New hooks in `.github/agents/hooks/lib.sh`: `agent_hook_labeler_trusted <issue>` vouches for
  issues the repo's own workflows queue as the bot (asked only when no person ever applied
  `agent:ready`), and `agent_hook_digest_done_pending` writes the digest's line for a merged issue
  that is waiting to go live. Every hook now runs with stdin closed.

## 0.1.0 (2026-11-10)

First release, extracted from agents that run unattended on a production codebase. Tested end to
end on GitHub-hosted `ubuntu-latest` (Ubuntu 26.04): an `agent:ready` issue became an agent PR,
CI and the PR guard passed, the Claude review approved it, and the merge gate's dry run would have
merged it.

- Coder, fixer, Claude review, merge gate, PR guard, sweep, inbox, digest and optional triage,
  rendered from `.github/agents/policy.json` by `bin/render.sh`.
- Repo-owned setup: `system/` (the only sudo step, run before agent code is on disk), `toolchain/`,
  `dependencies/`, `project.md`, and `hooks/lib.sh` for guard rules, inbox kinds and digest sections.
- The review's "already reviewed" check counts only the review bot's marker comment, so a pasted
  marker cannot suppress a PR's review.
- The model's job drops passwordless sudo in one root shell and fails if any passwordless grant is
  left (`sudo -n -l`), including on hosted runners' `sudo-rs`.
- Install, update and doctor skills; `bin/doctor.sh` checks a repository's setup read-only.
- `addons/hardened-runner`: self-hosted pool requirements, a reference egress allowlist, and kick
  timers.
