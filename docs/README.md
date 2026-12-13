# Autonomous agents (Gatehand)

Written by [Gatehand](https://github.com/codifydoo/gatehand); `bin/render.sh` overwrites this
file on update. Your settings live next to it: `policy.json`, `protected-paths.txt`, `project.md`,
`system/`, `toolchain/`, `dependencies/` and `hooks/`.

## What runs

| Workflow | What it does | Model |
|---|---|---|
| `agent-coder.yml` | Takes one `agent:ready` issue, implements it, opens a PR that says `Refs #N` | `roles.coder.model` |
| `agent-fixup.yml` | Fixes its own PR when CI fails (at most `maxCiFixes`) or a review asks for changes (`maxReviewFixes`) | `roles.fixer.model` |
| `claude-code-review.yml` | Reviews every PR once (on open and on ready-for-review); its verdict gates the merge | `review.model` |
| `agent-merge.yml` | Merges an agent PR when every condition below holds. A dry run until `AGENT_AUTO_MERGE` is `true` | none |
| `agent-pr-guard.yml` | The `agent pr guard` check: protected paths, `Refs #N`, no closing keywords, your hook's rules | none |
| `agent-sweep.yml` | Hourly: frees stale locks, moves issues whose PR merged or closed, recovers dead fix runs | none |
| `agent-inbox.yml` | Applies your `/approve`, `/reject`, `/rerun`, `/pause`, `/resume` on the inbox issue | none |
| `agent-digest.yml` | A weekly comment on the inbox: what waits for you, PRs, runs and cost, the queue | none |
| `agent-triage.yml` | Optional (`workflows.triage`): queues Low/Medium Claude Security findings a writer filed | none |

## How one coder run goes

1. **preflight** (seconds, App token, no model). Stops unless `AGENTS_ENABLED` is `true`, the run is
   on the `agent-runner` ref and that ref's copy of the workflow equals the default branch's, the
   breaker is closed, today's runs are under `runsPerDay` and open agent PRs under `maxOpenPrs`.
   Then it picks the issue (the one named, or the highest-priority oldest eligible `agent:ready`
   one), locks it, and reads it ONCE: title, body, and only comments by people with write access,
   framed as untrusted data. It checks again that nobody without write access changed it since.
2. **code** (the model). Runs your `system`, `toolchain` and `dependencies` actions, drops
   passwordless sudo, then `/agent-implement`. The model edits, tests and commits on a local branch.
   Its GitHub token reads repository contents only, every `gh` command is denied to it, and it
   cannot push, comment or label.
3. **publish** (App token, no model). A fresh checkout of the default branch takes the agent's
   commits from a git bundle, validates them (`agent-outbox.sh`: commit shape, bot authorship, no
   closing keywords, `Refs #N`, size caps, protected paths), pushes `<type>/agent-<slug>` and opens
   the PR. Then labels, an issue comment, an inbox request if needed, a ledger row, the breaker.
   Last, what the coder noticed but left alone (`followups.json`, at most `roles.coder.maxFollowups`,
   each with a `### Done when` section) is filed as `agent:candidate` issues for you to queue or
   close; the digest lists them.

The PR then goes through your CI and the Claude review like any other. The fixer and the merge gate
take it from there. The fixer reads the failure or the review, the PR as the coder described it, and
the issue itself when the run can still vouch for its text (the same snapshot rules as the coder).
When its fix makes the PR's description untrue, it rewrites the description too (the coder's footer
stays); a description that anyone but the agent bot last edited is left alone.

### Several coder runs at once

By default one coder run goes at a time. `roles.coder.parallelism` (default `1`, at most `20`) lets
up to N go at once; re-render after changing it, and fast-forward `agent-runner`.

- **Slots.** `agent-coder.yml` gets a `slot` input (`1`..N) and one concurrency group per slot,
  and its runs are titled `… (slot k)`. GitHub keeps one running and one waiting run per group and
  cancels the older waiting one, so the schedule's kick, the inbox's `/approve` and `/rerun` and the
  dashboard each put a run into a free slot. The kick starts one run per free slot, no more than the
  `agent:ready` issues nothing holds, and no more than `maxOpenPrs` and `runsPerDay` leave room for
  once the runs already going are counted. The hardened-runner add-on's `agent-kick.sh` cannot read
  the policy: install it with `AGENT_KICK_CODER_SLOTS=<N>`, or it keeps starting one run at a time.
- **A claim per issue.** Before it locks an issue, a run creates the ref
  `refs/agent-locks/issue-<n>`, which GitHub creates for one caller only; a run that loses moves on
  to the next issue. The claim is released last in finalize, after the labels and the ledger row, and
  the hourly sweep deletes a claim whose run has ended. The lock comment still counts the attempts.
- **The caps, again after the claim.** Each run re-reads `maxOpenPrs` and `runsPerDay` after it
  claims, counting every other claim as a run in flight, and releases its claim and stops when that
  is over a cap. Two runs can both stop for one free place; the next kick fills it.
- **The ledger.** Concurrent writes to the ledger branch are retried on the new tip, never forced;
  no row is lost or written twice, and two failures at once both count towards the breaker.
- **The infra grace.** One outage can fail every run at once, before any of their ledger rows
  land. So each of the day's `infraGracePerDay` units is also a ref,
  `refs/agent-locks/grace/coder/<day>/<k>`, that only one run can create; the sweep deletes past
  days' refs.
- **The cost.** More runs at once means more agent PRs against the same files at once, so more
  merge conflicts for the merge gate and the fixer to stall on, and more runs on your Claude
  account. Nothing keeps two runs off issues that touch the same files. Set `maxOpenPrs` to at
  least N (render warns otherwise), and on a self-hosted pool keep at least N agent runners online
  besides what the fixer uses (the doctor warns when fewer are).
- **Re-run all jobs, never only the failed ones.** "Re-run failed jobs" reuses preflight's pick
  without claiming the issue again, after finalize released it; with N above 1 another run can
  take the same issue meanwhile. "Re-run all jobs" claims afresh.

## Security model

The model never shares a job with a write-capable token, and nothing it wrote is executed by one.

- **Read-only model job.** `permissions: contents: read`, no `id-token`, and the read-only
  `GITHUB_TOKEN` handed to claude-code-action explicitly, so the action does not exchange OIDC for a
  write-capable Claude App token. `--disallowedTools` denies push, every `gh` command, curl, wget,
  ssh, docker, sudo, WebFetch and WebSearch (`policy.json` `tools.deny` adds more).
- **A separate publish job** with the App token runs only the default branch's scripts, in a new job.
  The App has no Workflows permission, so GitHub itself refuses any push touching `.github/workflows/`.
- **Sudo once, before agent code.** Your `system` action is the only setup step that may use sudo.
  In the fixer it runs before the agent PR's head is checked out, and passwordless sudo is gone
  before anything from that head runs. All setup actions come from the default branch's copy. On
  GitHub-hosted runners the job's user is also in the `docker` group, so dropping sudo does not make
  the job unprivileged there: the per-job VM and the read-only token are the boundary. On a
  self-hosted pool, give the runner no Docker access (`addons/hardened-runner`).
- **Protected paths.** Lines in `protected-paths.txt` need a writer's `agent:allow-protected` on the
  issue (one attempt only, and such a PR is never auto-merged); its `!` lines never open. Under
  that is a floor no file can lower (`AGENT_NEVER_FLOOR` in `agent-lib.sh`): `.github/`, `.claude/`,
  every `CLAUDE.md`, `.mcp.json`, every `.gitattributes`. The outbox and the PR guard both enforce it,
  both from the default branch's copy, read from the commit rather than the working tree. A rules
  file that cannot be read, holds a NUL byte or invalid UTF-8, or yields no rule closes every path.
- **The claim is preflight's only write to contents.** With `roles.coder.parallelism` above 1,
  preflight mints a second App token with `contents: write`, held by the pick step alone, for the
  claim: a commit reachable from no branch and the ref `refs/agent-locks/issue-<n>`. Preflight's own
  token stays read-only for contents, it runs no model and only the default branch's scripts, and
  the model's job stays read-only.
- **The `agent-runner` ref.** The model controls its own job, including the Actions runtime token
  later steps hold, so it could write cache entries. Runs are dispatched on `agent-runner`, whose
  cache scope the default branch and PRs never read, and the code job restores no caches.
- **The review model cannot write.** The `claude-review` job's token is read-only and it has no
  `id-token` grant. The model has no tool that writes, its reads stop at the checkout, and it reaches
  `gh` only through `review-gh`, which refuses `--jq`, `--template`, `--repo` and host arguments,
  takes only gh's own words for `--state`, `--sort`, `--order` and `--match`, limits free text, keeps
  gh's error text to itself and hides the environment from gh. Where bubblewrap works on the review
  runner, the shell that runs its commands has the Claude credential and the runner's tokens
  scrubbed from its environment (install it there to get that). Its final message is
  the review: the job keeps it as an artifact only when it carries none of the secrets the job held
  (checked in the spellings a model can make without running code) and no text shaped like a
  credential. The `post-review` job, which runs no model and checks out nothing, posts it to the
  run's PR as `claude[bot]` with a Claude App token it mints from its own OIDC token and revokes,
  and checks the credential shapes again. `/verify-pr` frames everything in the PR as data.
- **The review runs the PR's code.** `claude-code-review.yml` checks out the PR and runs its
  `.github/actions/install-gh` and `.claude/` with the Claude credential in reach (the job drops
  the checkout's Claude settings and `.mcp.json` before the model starts). A dispatch refuses
  a fork's PR before the checkout. An automatic run skips one too, but that is not a control: on
  `pull_request` GitHub runs the PR's own copy of the workflow, which a fork can edit, and GitHub
  gives that run no secrets and a read-only token (keep a private repository's "Fork pull request
  workflows" settings from sending write tokens or secrets). Fork code still runs on the review
  runner, so a public repository with a self-hosted review runner should choose "Require approval
  for all external contributors" (Settings, Actions, General; the default asks only for first-time
  contributors). To review a fork's PR, read it, push its head to a branch here, and open a PR from
  that branch.
- **Untrusted text.** Issue text is framed as data and stripped of invisible format characters. The
  body and comments are what GitHub *shows* of them: GitHub renders each one and only the visible text
  is kept, so nothing GitHub hides from the person who applied `agent:ready` (HTML comments, reference
  definitions, attribute values, link titles, alt text, math or diagram sources) reaches the model. A
  link's URL is kept after its text (GitHub shows it on hover). A failed render fails the run rather
  than fall back to the raw text. The same goes for review text and the PR description in the fixer's
  task (not CI logs). Only writers' comments reach the
  model, and the coder posts the exact task it was given on the issue, folded, so you can compare.
  Text the bot posts has `@mentions` and `<!--` neutralised.
- **Trust anchored on a person.** The coder takes an issue only if the latest `agent:ready` a person
  applied came from someone with write access, and nobody without write access edited it since.
  Inbox commands count only from `AGENT_OWNER_LOGIN`. A stop a writer set stands until a writer or the
  bot lifts it: the triage role can remove labels without write access, so a removal of `agent:hold`
  (and, for the fixer, of `agent:blocked` or `agent:needs-human`) by anyone else is ignored by the
  coder's pick, the fixer and the merge gate. The sweep acts on a lock only when the bot added its
  label for that lock's run, so a label someone else added never re-queues an issue.
- **The bot is the App, not its name.** The bot is recognised only as `<slug>[bot]` or `app/<slug>`,
  which no user account can hold. gh spells the App's comment author as the bare `<slug>`, an
  ordinary login; those comments are confirmed through the REST API before they count as the bot's.

Residual risks you accept by running this:

- **The model's own job.** A prompt-injected run controls its job and can read the Claude credential
  from its environment. If that matters to you, give the coder and fixer a capped key of their own
  (`claude.agentAuth: "api-key"`, secret `ANTHROPIC_API_KEY_AGENTS`): losing it then costs neither the
  review's credential nor your subscription. On self-hosted runners add an egress allowlist
  (`addons/hardened-runner`).
- **CI runs agent code.** An agent PR's code runs in your CI like any PR's, without a person reading
  it first. Keep secrets out of PR-triggered CI jobs, and on self-hosted runners keep the agent pool
  apart from the CI pool.
- **The review's verdict is a model's.** A planted instruction can no longer make the review post
  elsewhere or hand out a token, but a review that is fooled can still say Approve. The merge gate
  also needs green CI, the PR guard and no protected path, and it never merges a PR a writer let
  touch protected paths; set `AGENT_AUTO_MERGE` off if you want a person to merge every agent PR.
- **Shared subscription.** With `claude.auth: "oauth"` the runs count against the same Claude
  subscription as your interactive sessions (only the review's, once `claude.agentAuth` is
  `"api-key"`); `runsPerDay` is the guard.

## Setup

The install skill (`/gatehand:install`) walks through this; it is here for reference.

1. **Create the GitHub App** (Settings → Developer settings → GitHub Apps → New, or from the
   package's `docs/app-manifest.json`). Webhook off. Repository permissions: Contents, Issues, Pull
   requests and Actions read and write; Checks, Commit statuses and Metadata read. Nothing else, and
   **no Workflows**. Install it on this repository only. Its slug must match `policy.json`
   `botLogin` (`<slug>[bot]`).
2. **Install the Claude GitHub App** (https://github.com/apps/claude) on this repository: the review
   posts its verdict as `claude[bot]`.
3. **Secrets and variables:**

   ```bash
   gh secret set AGENT_APP_PRIVATE_KEY < path/to/app.private-key.pem
   gh variable set AGENT_APP_CLIENT_ID --body "<the App's Client ID>"
   gh variable set AGENT_BOT_ID --body "$(gh api 'users/<slug>[bot]' --jq .id)"
   gh variable set AGENT_OWNER_LOGIN --body "<your GitHub login>"
   gh secret set CLAUDE_CODE_OAUTH_TOKEN   # from `claude setup-token`; or ANTHROPIC_API_KEY with claude.auth "api-key"
   gh secret set ANTHROPIC_API_KEY_AGENTS  # only with claude.agentAuth "api-key": the coder's and fixer's own key
   ```

4. **Labels and the runner ref:**

   ```bash
   bash .github/scripts/agent-labels.sh
   git push origin origin/main:refs/heads/agent-runner
   ```

5. **Actions defaults:** Settings → Actions → General → Workflow permissions: "Read repository
   contents", and untick "Allow GitHub Actions to create and approve pull requests". Every workflow
   here declares its own permissions.
6. **Turn it on:** `gh variable set AGENTS_ENABLED --body true`. Leave `AGENT_AUTO_MERGE` unset until
   you have read a few of the merge gate's dry-run summaries.
7. **After the first agent PR:** pin the "Needs a human (agent inbox)" issue, and add `agent pr guard`
   to the default branch's required status checks (on a person's PR it is skipped, which counts as
   passing). A private repository on GitHub Free has no required checks; the merge gate still
   checks `agent pr guard` itself, but people's merges are then unguarded.

**After every change to `agent-coder.yml` or `agent-fixup.yml` on the default branch**, fast-forward
the runner ref, or the gate stops with `runner-ref-stale`:

```bash
git fetch origin main && git push origin origin/main:agent-runner
```

## Day to day

- **Queue work:** label an issue `agent:ready`, or file it with the "Agent task" template. It is taken
  only with an acceptance section (`Done when`, `Acceptance`, `Recommendation`, `Suggested fix` or
  `Expected`), not `size: L`, `agent:hold` or `question`, fewer than `maxAttemptsPerIssue` attempts,
  no merged PR that already names it, and, for a Claude Security import, at least one path in its
  `## Locations` list that the coder may change (not a `!` path in `protected-paths.txt`, nor a
  protected one unless the issue has `agent:allow-protected`). Triage does not queue an import whose
  every location is closed: it leaves one comment saying so. A dispatch by name takes it anyway.
- **Start a run now:** `gh workflow run agent-coder.yml --ref agent-runner [-f issue=<n>]`.
- **Keep an issue or an agent PR away from the agents:** `agent:hold`. If someone without write access
  removes it, the coder's auto-pick skips the issue and the merge gate does not merge the PR until a
  writer adds it back and removes it again (a repo-wide rename or deletion of the label is not
  detected, and the fixer still works a PR whose hold a non-writer lifted). Closing the issue or PR
  stops it too, and a reopen by anyone without write access does not count. A writer's Request
  changes or converting the PR to a draft also stop the merge, and only a writer lifts those.
- **Allow protected paths for one issue:** a writer adds `agent:allow-protected` to the issue.
- **Auto-merge:** `gh variable set AGENT_AUTO_MERGE --body true`. The gate merges an agent PR only
  when, on its current head: the agents are on and no breaker is tripped; it is the bot's, open, not
  a draft, mergeable, and carries none of `agent:hold`, `agent:blocked`, `agent:needs-human`,
  `agent:fixing`, `agent:allow-protected`; the latest removal of `agent:hold`, reopen and addition of
  `agent:pr` were each by the bot or a writer; every `requiredChecks` entry and `agent pr guard` passed
  in this PR's own check suites on the head (a commit that is also another PR's head carries that
  PR's runs, which do not count, and an Actions suite counts only when a workflow run of this
  repository made it, so a fork's PR from a branch of the same name lends none); the newest review verdict (by `claude[bot]` or a writer) is
  Approve and newer than the head reached this PR, dated by those same suites, and `claude[bot]`'s
  names the head SHA itself (the review workflow writes the commit it checked out on the line under
  the review marker; a review of an earlier head, or one naming none, is stale); no
  changed file is protected or in `humanPaths`; and the head contains the default branch's tip. A
  branch that is only behind is updated by the gate, at most once per head and never on top of its
  own update: the head that update made (or one a person merged the base into when the gate asked)
  merges on its own checks and review even when the default branch has moved again, so a busy default branch
  cannot keep a PR in rounds of update, CI and review. A ruleset that itself requires branches to
  be up to date (strict status checks) refuses such a merge; leave that off. The
  verdict is read twice, from the review's markdown and from GitHub's own render of it
  (`POST /markdown`, the token's rate limit, one call per review read), and the two must agree; a
  render that fails reads as no verdict, so the PR waits. It
  merges with a merge commit pinned to that head, never `--admin`. With `requiredChecks` empty it
  merges nothing. The issue then becomes
  `agent:done-pending-deploy`: close it yourself once the fix is live (on GitHub, or from the dashboard).

## The inbox

Everything that needs a person lands as a comment on the "Needs a human (agent inbox)" issue.
Answer with a comment that starts with a command; only `AGENT_OWNER_LOGIN` counts.

| Command | Effect |
|---|---|
| `/approve REQ-…` | Do what the request proposes |
| `/reject REQ-… [reason]` | Leave it as it is |
| `/rerun coder #N` | Re-queue #N and start the coder on it |
| `/pause <role>` · `/resume <role>` | Stop or restart a role (also resets its breaker) |

**A new inbox every ~2,000 comments.** GitHub refuses new comments on an issue past about 2,500,
which would stop both the requests and your answers. So when the agents are about to file a request
on an inbox with `policy.json` `inboxRotateAt` comments or more (2,000 by default; `0` turns this
off), they open a new inbox issue first. Every request listed under "Open requests" is posted again
there under the same `REQ-…` id and listed (a request over 60,000 bytes is cut, and every mention in
its copy is rewritten). The old issue gets one comment that links the new one
and is closed; its history stays. Until the move is complete the old issue stays the inbox, so a
move that fails half way is retried with the next request. **Pin the new inbox by hand and unpin the
old one**: the App cannot pin issues. Answer moved requests on the new inbox; a command for one of
them on the old issue is refused as already answered, while one for any other request there still
applies. A request answered on the old issue is also refused on the new one. If `AGENT_INBOX_ISSUE` is set, the
inbox it names is never replaced: the agents log a warning and `bin/doctor.sh` warns once it is past
the threshold. Unset the variable and the agents replace the inbox at their next request.

**Kill switch:** `gh variable set AGENTS_ENABLED --body false` stops every agent job at its next
start; the inbox still works.

## The dashboard

`/gatehand:dashboard` in Claude Code with the Gatehand plugin installed, or `python3 bin/dashboard.py`
from a checkout of the package, opens a page on your machine for every repository where Gatehand is
installed: what waits for you, agent PRs and why the merge gate holds each, the queue, runs, cost
and breakers. It needs `gh` signed in and Python 3.9 or later. Its buttons do what this page has you
type: the inbox commands (`/rerun coder #N` and "Requeue and rerun" included), `agent:hold`,
removing `agent:ready` from a queued issue, handing a fixed PR back to the merge gate, the two
variables above, starting or cancelling a run, and a review verdict on an agent PR. They act with
your own `gh` login, so every rule here applies as if you had done it on GitHub. Runs, verdicts and
the variables are previewed first. The inbox commands re-queue an issue and start the coder on it
exactly as if you had typed them; apart from those, the page never adds `agent:ready`, and a run it
dispatches itself is only ever an auto pick. Queueing a new issue stays on GitHub, next to the
issue's text. Nothing of it is installed in this repository; `docs/dashboard.md` in the package has
the details.

## When something is stuck

- **`runner-ref-stale`:** fast-forward `agent-runner` (see Setup).
- **`no-go:ledger-unreadable`:** the App token cannot read the `agent-ledger` branch. Check the App
  is installed with Contents access. The gate fails closed on purpose.
- **`refused` with a reason:** the outbox rule that fired is in the reason and on the issue; the
  agent's commits are in the run's `agent-outbox` artifact for 14 days.
- **A coder run that ended without its outbox files** (a no-op that names a missing `pr-body.md`,
  `summary.md` or `pr.json`, or one that made no commits): the log shows only the session's last
  message. `gh variable set AGENT_KEEP_TRANSCRIPT --body true` keeps each later run's whole session
  as an `agent-transcript` artifact for 14 days. It holds every tool result unmasked, so anyone
  who can read the repository can read whatever the agent printed: leave it off on a public
  repository, and delete the variable once you have what you need.
- **`untrusted-change`:** someone without write access changed the issue after the label. Read the
  change, re-apply `agent:ready` yourself, then `/rerun coder #N`.
- **An issue stuck in `agent:in-progress`:** the hourly sweep frees it once the lock expires and its
  run has ended. To free it sooner, swap the label back to `agent:ready` yourself. The sweep leaves it
  alone, saying why in its log, when the label was not added by the bot for the newest lock's run (a
  triage account added it, say) or the lock is older than the 1st of last month: those need you.
- **An agent PR that is green but not merged:** the newest "Agent merge" run's summary lists every
  reason it is waiting.
- **A requested review that never posted:** a dispatched review run can end green without a review.
  Once a request is 45 minutes old with no review answering it and none queued or running, the
  merge gate's next run requests it again, at most twice per head; then the inbox gets one `review`
  request for that head, and `gh workflow run "Claude Code Review" -f pr=<PR>` is yours to run.
- **A run that failed before the model started** (a mirror outage in your setup steps) costs no
  attempt, no daily run and no breaker step, `infraGracePerDay` times per role per day.
- **Nothing runs on its schedule:** GitHub fires a cron only from the default branch, may delay or
  drop it, and reports nothing when it does not fire. In one private repository on a Free personal
  account, the first scheduled run came eight hours after the install, and the hourly crons then
  fired only every four to eight hours; we have not confirmed why.
  `bin/doctor.sh` warns when the hourly sweep has never run on its schedule. Until it does,
  dispatch the workflows by hand (the coder on your runner ref, `gh workflow run agent-coder.yml
  --ref agent-runner` by default, and the sweep and merge gate on the default branch), or have a
  machine of yours dispatch them on time
  (`addons/hardened-runner`).

## Changing the rules

- **Numbers, models, schedules, runners, tools, Claude auth, `roles.coder.parallelism`:** edit `policy.json`, then re-render
  (`/gatehand:update`, or `bin/render.sh .` from a checkout of the package) and commit both.
- **Your project's rules and checks:** `project.md`. The coder and fixer read it on every run. Every
  check command must also be in `policy.json` `tools.allow`, as `Bash(<prefix>:*)`.
- **Setup:** `system/action.yml` (sudo, fixed packages only), `toolchain/action.yml`,
  `dependencies/action.yml`.
- **Behaviour the package does not have:** `hooks/lib.sh` (see `hooks/lib.sh.example`): extra
  guard rules, inbox request kinds for your own workflows, extra digest sections, your own line for
  a merged issue waiting to go live, and a rule that vouches for issues your own workflows file
  and queue as the bot.
- **Never edit the rendered package files** (the workflows, `.github/scripts/agent-*.sh`, the
  commands): an update refuses to overwrite a hand-edited file, and the change belongs in one of the
  places above.
