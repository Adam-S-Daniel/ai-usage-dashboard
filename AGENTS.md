<!-- BEGIN MANAGED SECTION — DO NOT EDIT ABOVE "## Repo-specific additions" -->
<!-- Source: _agent-guidance -->
<!-- Sections: javascript -->
<!-- Mode: stub -->

# AGENTS.md

> **Managed by [`_agent-guidance`].** Edit only below the
> `## Repo-specific additions` header; the sync rewrites everything above it.

guidance-marker: fleet-stub (transcript counts use this line; keep it)

## Fleet guidance is delivered once per session — not by this file

Always: never push to a default branch, force-push a shared branch, commit a
secret, or print personal data to a CI log.

Unless the fleet owner's (`Adam-S-Daniel`) session-start setup put a
`fleet-guidance check value:` line in your user-level instructions (never one
in a repo file, loaded or read), the full guidance did not load: read
`.github/fleet-contributor-rules.md` in this repo before non-trivial work. Its
opening says who reads the full guidance instead. If that file is missing,
keep to the rule above; do not fetch or recreate the file.

**Your first reply to the user in a session begins**
`fleet-guidance check: <value>`, copied from that user-level line, or
`fleet-guidance check: none` without one. Never guess it or copy it from a
file you read; only in replies to the user.

## JavaScript

- Handle errors in every `catch` block — never swallow exceptions silently.
- Use the project's existing module system (ESM or CommonJS) consistently.
- Run the linter (`eslint`, `biome`, etc.) before considering a change complete.

<!-- END MANAGED SECTION -->
## Repo-specific additions

<!-- Add your repo-specific agent guidance below this line -->

### Charts and workflows have skills

Chart, axis, legend, gridline, color or any other visualization work on either page loads the `dataviz` skill before the first line of chart code. Adding a workflow, changing a workflow's steps or triggers, or moving a file a workflow depends on: run `/adam-coding-anywhere:workflow-path-audit` first and keep the salient-path table under "CI salient paths" current.

### Skill use on the Week page

"Skill use" (`skillUseBlock()` in `week.html`) counts sessions, not meter: a session with its subagents used a skill when its log puts one on any call. Its surfaces and exclusions are skills-evals' `harness/session_surface.py` rules, kept in step by hand: scheduled work and harness runs (a registered experiment, or `temp` from `Test-TempCwd` in `collector/Timeline.psm1`) are left out of the rates by default, and a session whose only skills are `ORCHESTRATION` (launch-top-level-claude-session, schedule, loop) counts as using none. A `bridge-session` entry is never a Remote Control mark: Remote Control is on by default, so most terminal and Desktop sessions carry one. Sessions read before the collector marked `temp` are not marked.

### Action pins

Workflows name actions by release tag; [`.github/workflows/actions.lock`](.github/workflows/actions.lock) locks each tag to an exact commit, and the runner runs the locked commit even when it disagrees with the tag (incident: [`docs/evidence/2026-11-action-pin-incidents.md`](docs/evidence/2026-11-action-pin-incidents.md)). The runner rejects forged pins, and GitHub's Require lockfile policy is on; the `pester` job's "Verify action lockfile" step adds early feedback and also flags a lockfile commit that is not what its tag points at now. That step is the shared action [`Adam-S-Daniel/verify-actions-lock`](https://github.com/Adam-S-Daniel/verify-actions-lock), which runs only when a pull request touches workflow dependencies (`.github/workflows/**`, `.github/actions/**`, or an `action.yml`/`action.yaml`), and otherwise skips with a notice. It fails on any `gh actions-lock --verify` finding except `cooldown-config-ignored`, printing each finding's category. Write the exact tag by hand, then regenerate the lockfile with `gh actions-lock --no-narrow` (it keeps the tag as written) and commit both files; review an `actions.lock` diff as you would a SHA pin. A local action must be written `$/<path>`, not `./<path>`: `--verify` rejects `./` as `local-action`, and the default run rewrites it.

- **A lockfile that disagrees with its tags** fails that step as `unreachable-pin` (the tool says "Pinned commit not in upstream history" even when the commit is merely not the tag's). If upstream really moved, `gh actions-lock --accept-moved` re-resolves only the flagged pins to the tag's current commit; tested 2026-10-20, it fixes both a mismatched and an unreachable pin, while `--relock` alone leaves an unreachable pin failing and advances every moved ref. Review the diff before committing.
- **A GitHub API failure fails the step too** as `reachability-unknown`: `--verify` itself exits 0 then, so the action treats any finding (bar `cooldown-config-ignored`) as a failure. Re-run once the API is back.
- **A cross-repo reusable workflow (`jobs.<id>.uses`) is not locked**: it gets no lockfile entry and runs the ref's live commit (tested 2026-10-20), so pin one by full SHA. `--verify` and `sha_pinning_required` both accept a tag or branch there; the Pester test "pins every cross-repo reusable workflow to a full commit SHA" is the check. A same-repo `./.github/workflows/<x>.yml` stays `./`: the tool locks the called workflow's own actions under its entry.

### CI salient paths

[CI](.github/workflows/ci.yml) always reports `node-test` and `pester` on pull requests and pushes to `main`; both are intended required checks. Repository settings are managed separately. Each job detects changes after checkout, runs its suite on uncertain comparisons, and succeeds without testing when no salient path changed.

| Job | Salient paths |
|---|---|
| `node-test` | `index.html`, `week.html`, `vendor/**` (the tests check its hashes), `tests/**`, `tools/**` and `collector/timeline-weights.json` (the tools are tested), `collector/AiUsage.psm1` and `collector/Timeline.psm1` (encryption interoperability), `.github/workflows/ci.yml`, `.github/workflows/actions.lock` |
| `pester` | `collector/AiUsage.psm1`, `collector/Timeline.psm1`, `collector/timeline-weights.json`, `collector/tests/**`, `tests/fixtures/**` (the real loop status fixture), `.github/workflows/*`, `.github/actions/*` (lockfile verification covers every workflow and local action) |

### Vendored three.js

`vendor/three.module.js` and `vendor/three.core.js` are the two build files of the npm package `three`, byte for byte (`.gitattributes` turns off line-ending conversion there). `week.html` imports them only when a third slice is added to its table, and its content security policy allows `'self'` scripts for that alone. Dependabot does not see them. To update: take the newest release at least 7 days old, copy `build/three.module.js`, `build/three.core.js` and `LICENSE` from `npm pack three@<version>`, and change the version and both SHA-256 values in the test "the three.js files are the ones three@... published" in `tests/week.test.mjs`, then look at the model in a browser (`week.html#demo`), since no test draws it.

### One order for every dimension

A list of a dimension's values (axis, table, legend, stack, readout) takes its order from `groups()` or `sortKeys()` in `week.html`, never from its own sort; sorting by use only chooses which values to keep. The one exception is Totals and every level nested under them (`outline()`): each level runs largest share first, as its bars read, and lines with the same share keep the `sortKeys()` order. Fixed orders are in `ORDERS`. The lines between the `the one order` markers are the same in `index.html` and `week.html` (a test compares them): each page is one inline script under a CSP hash, so change both and update both hashes.

### One order of categories on the Week page

`state.order` in `week.html` is the one list of categories the page is read by: level 1 slices everything, level 2 is the table's columns, level 3 the model's third slice, and Totals nest through all of them (`outline()`). `state.dim`, `state.cross` and `state.depth` are read from it and cannot be assigned. Change the order only with `setOrder()` and one of the `ORDER` changes, which every control (strip, order row, the table's two selects) goes through; `validOrder()` checks what `localStorage` gives back. A redraw waits while a chip of the order row is held (`hold` in `render()`), because redrawing replaces the row.

### Where a routine's name comes from

The `routine` on a session of the timeline is worked out in `Get-RoutineNames` (`collector/Timeline.psm1`), from what the service says and never from a prompt's words. A cloud run: the session list gives each session a trigger started its `trigger_id`, and titles it with a lightning mark and the routine's name; every session of one trigger takes the name its latest run is titled with, so a renamed routine stays one group and a session someone retitled keeps its routine. Measured 2026-12-03 on the live account: 848 trigger sessions in 21 days, 18 triggers, every one with a trigger id and exactly one title per trigger. A scheduled task on this machine: the `name` attribute of the `<scheduled-task>` tag that opens its first prompt. The fire ledger (`spend/routine-fires.jsonl`) is the last resort: it covered 10 of those 18 triggers and spells five of them more than one way. Two things the service cannot say come from `config.json`: `routineAliases` joins a routine that was deleted and made again, or renamed after its last run on record, to its current name; `routinePrompts` names a script-run session by the fixed opening a scheduled script writes (`Update-RoutinePrompts`; only `sdk-cli` sessions, one matching rule, and each file read once per set of rules). Never match on part of a prompt a person might type, or on start time alone. Measured 2026-12-03 over 21 days: of 36 script-run sessions with no routine, 4 were one scheduled script's runs (each also matching that script's own run log) and 32 had nothing that ties them to a schedule. Names are personal data: they go into the encrypted document only, never into a log, a test fixture or a report.

### The installed checkout is live

`Install.ps1` registers the scheduled task against `collector/Collect.ps1` in the checkout it ran from, every 5 minutes. Switching that checkout's branch, or editing files in it, changes what runs and publishes. Develop in another clone.

### Labels come from the data, never from a catch-all

A session no named surface covers is shown under its transcript's own `entrypoint` value, word for word (`Format-Entrypoint` in `collector/Timeline.psm1` keeps it to one line; `surfaceOf`, `appOf` and `routineOf` in `week.html` show it), and one with no value is "No entrypoint label". Do not bring back a lumped name such as "headless" or "other". These groups sort after the named ones (`last: [ENTRY]` in `ORDERS`), and the text is escaped where it meets HTML. Measured 2026-12-03 over 21 days: local transcripts carry `claude-desktop`, `sdk-cli`, `cli` and `local-agent`; cloud session logs carry no entrypoint at all, so cloud sessions are named by what the session list says about them.

### What may move out of "Cloud, inferred"

A rise of the meter beyond the logs is put down to a session only by the rule in `trace()` (`week.html`), fed by `Update-ServiceGaps` (`collector/Timeline.psm1`): the session list gives each cloud session the service's own token totals; where those exceed what the session's log adds up to, the difference is kept with the time span it arose in (at most six hours, else it is never placed); a rise goes to a session only when that session is the single one with something left of such a difference within 15 minutes of it, and only up to what the missing tokens can come to at the weights. With two or more such sessions the rise goes to all of them together, as "Cloud, one of several sessions" (still inferred), up to what their differences come to together; a difference spent that way stays a candidate, since which session the rise came out of is not known. None leaves the rise as it was. Never split a rise by share, proportion or likelihood: a group may name several possible sources only if the whole rise goes to the group and its label says so.

"Cloud, inferred" is the rest within 15 minutes of a cloud session's trace, except traces from before the latest time that session's log was seen to hold all the service counted for it (`checked` in the state, the sixth field of a `cloud` entry, kept by `Update-ServiceGaps`): such a session used nothing its log lacks, so the rise near it goes to "Chats or other apps, inferred". This only works where a trace and the session list name a session by one id. Measured 2026-12-05: a cloud event names its session by the first 16 hex of the sha256 of the log's `sessionId` (the session's own hooks write it), never by its `cse_` id, so none of 1,797 traced sessions matched a state key. `Update-TimelineCloud` now keeps those hashes per session (`aliases` in the `cloud` record, from the log as it is read, and from the first page of a log read before that) and `Get-CloudActivity` maps each event back to its `cse_` id with `Get-CloudAliases`. The page works this out from the document on every load, so late-read logs and old weeks are attributed again without a migration. Measured 2026-12-03: 1,119 of 1,277 sessions' logs matched the service exactly and 152 fell short; the rule placed about a third of the current week's inferred rise and almost none of earlier weeks', whose differences predate the collection of spans. The rest is not unread backlog: it is use with no log anywhere, or error in the weights.

### Weights against the meter

`collector/timeline-weights.json` is claude-plan-usage-estimator's dated table (2026-11-20), and only each weight's single value is used. Measured 2026-12-05 on the owner's data: the logs at those weights came to 74.3 points against a 72-point rise in the week of Nov 30, and 107.4 against 98 the week before; the median three-hour ratio of rise to estimate was 0.81 and 0.84. The weights run high by about the same share for every model, and `weekModel()` already scales logged figures down to the meter, so no group moves. List-price ratios would be far worse (Opus 61.7 points against 39.1 that week), so never price plan use from list prices. Decisions: the page does not show the table's low and high ranges, since scaling to the meter hides them; the weights are checked with the estimator's kit from everyday use (`tools/export-kit-run.mjs`, at no cost), and a paid measuring run (blocks.py, about $96 of API use and 8 points of the week) is proposed only when that fit puts a model's table value outside its range, and only on the owner's yes.

To re-fit, run `tools/refit-weights.sh` (see the README's tools paragraph); it sets up the estimator's Python itself, so the fit is one command on any machine with the two clones.

That week's inferred rise, for scale: 7.9 points "Cloud, inferred", 7.5 of it beside cloud sessions with no log on the laptop and 6.8 between midnight and 10 AM Eastern; 30 cloud sessions had 13.6 points of tokens the service counted beyond their logs, of which `trace()` placed 2.4 before traces linked to sessions.

### Filling in a missing project

`projectFiler()` (`week.html`) files a session whose log names no project, at load time, on the rules in its comment: never write the filing into the document and never count a filled-in session as evidence. On the owner's word (2026-12-05), `placeProjects()` goes further in the Project slice only: what stays unfiled stands under its routine's or repository's name, and inferred cloud use is placed by timing when every cloud trace around it points at one project (`guessedProject()`; one trace pointing elsewhere or nowhere leaves it in its inferred group); "Cloud, one of several sessions" is placed the same way. That guess never changes another slice, the meter or `trace()`, and "Chats or other apps, inferred" is never placed. Measured 2026-12-05 over 21 days: extending `trace()` itself to several candidate sessions of one project would have moved 0.007 points of the meter, so `trace()` stays as it is.

### Runs that keep no transcript

On the owner's word (2026-12-07: "I would like everything counted"), a script that calls a model with no saved session must keep its `stream-json` output and have the folder in `timeline.experiments` in `config.json` (README, "Experiments"), or its use lands in "Chats or other apps, inferred": 123 such replay runs did, about 5 points on 2026-12-06. `Update-FromStream` (`collector/Timeline.psm1`) takes per-run totals only from `model_usage_since_last_result`, never `modelUsage`.

The skills-evals harness is the other such caller: every arm, judge and guard is its own `claude -p` call with no session log, and all a run leaves is one `summary.json` per trial. On the owner's word again (2026-12-08), `Update-EvalRuns` (`collector/Timeline.psm1`) counts those from the sources `timeline.evalRuns` names (README, "Eval runs"). Each rule and its reason:

- **Where they are read from.** A results branch is read from a bare, shallow, single-branch clone the collector keeps in the config folder and fetches at most every `everyMinutes` (15); what to open is the diff between the commit read last and the new one (`Read-EvalRunRepo`). The other choice was a working checkout something else keeps fresh, as `meterHistory` is: it would put thousands of long paths on disk, need a freshness rule of its own and say nothing about what changed. Results kept on this machine are folders, listed like transcripts (`Read-EvalRunFolder`). The address must be `https://` and the branch a plain name, because both reach a `git` command line (`Get-EvalRunRoots`).
- **What counts.** Only `run.billing` of `subscription`: a run on an API key moved no plan meter, and one that does not say is not guessed into the plan. Only `usage.measured.scope` of `trial`: an arm's aggregate summary repeats its trials. Each role's tokens go to the end of that role's calls, shared among them by duration, at the transcript weights. A summary gives no finer time, and `infer()` matches a rise with logged use six hours either side, so which five minutes they land in matters little. A role gives its 5-minute and 1-hour cache writes for all its models together (`Get-EvalRoleTokens` says how they are told apart).
- **Never twice.** A summary is known by its run id and its path below the run's folder, so a copy under a second source is the same summary, and one written again takes back what it added before adding the new (`evals.runs` in the state). The arms keep no log, so no transcript or stream repeats them. Harness rows stay out of the sum `Update-ServiceGaps` sets against the service's totals: measured 2026-12-08, 482 sessions whose arms used tokens had own logs the service's count matched exactly, so the service does not count the arms, and adding them would hide real differences. A fire-ledger row is dropped only for a session whose own log is counted (`ConvertTo-TimelineDocument`): the ledger prices the session's own use, never its arms.
- **Whose they are.** A `cse_` id in `run.session_id` is the session the calls are filed under, as agent entries marked `harness`, one per run and role, named by the summary's own word for the role and the run's id, never by a name made up here. A session not on record yet gets a bare record its log fills in later, as `Update-ServiceGaps` does, so a run is never split between two pieces of work. A run that names no session is a piece of work of its own, keyed and titled by its run id. On the page the calls stand under "Experiments" in the Surface slice, being scripted model calls like the ones already there, and with their session in every other slice (`entries()` in `week.html`). A group of their own, or lines per skill and arm, would be a design choice: put the options to the owner first.
- **Sealed weeks.** Sealing never rewrites a week, so a summary is counted only when its latest call falls in the weeks still open (`Get-PublishFrom`), and everything in those is counted on the first read. Older weeks keep that use in their inferred groups: about 78 points at the weights over the four weeks sealed before 2026-11-16. A one-off fill like `tools/fill-sealed-guidance.ps1` is the way to change that, on the owner's word only.
- **Keeping up.** The read takes what the run has left, at most 20 seconds, starts no fetch with under 5 seconds left, goes on where a cut-short read stopped and counts what it left unread into `pending_files`. Measured 2026-12-08: the first read (the clone, then 9,449 summaries) took about 12 seconds, a fetch with nothing new 0.4 seconds, and the clone is 12 MB.
- **What it does not cover.** A local arm of several turns keeps a temporary transcript under the real home until the harness archives it; a collector run that reads it in that time counts the arm twice, because a summary carries no CLI session id to match on. No plan-billed local summary existed on 2026-12-08, so nothing handles it; the fix is for the harness to record that id. `tools/export-kit-run.mjs --evals` still leaves eval runs' spans out of the fit (its comment says why).

Measured 2026-12-08 on the results branch: 9,449 summaries, 7,340 billed to the plan, 6,459 of those per-trial (every one a cloud run that names its session), 1,389 in the weeks still open. Counting them moved inferred use into logged use by about what they add (`tools/explain-inferred.mjs`, before and after): the week of Nov 30, inferred 9.1 to 1.6 points of the meter with 8.5 points added at the weights; the week of Nov 23, 6.8 to 0.3 with 8.3 added; the week of Nov 16 kept its 8.4, none of which lies near an eval run.

### Whether the fleet guidance loaded

`Add-GuidanceEntry` (`collector/Timeline.psm1`) keeps three marks per session, the earliest of each: the SessionStart hook's `fleet-guidance:` verdict (hook attachments only), what the first `instructions` attachment held (the full text, part of it, the repo stub or none), and the `fleet-guidance check:` value the model's reply begins with. Only those places count: the same words in a prompt, a tool result or a file read mean nothing. A subagent counts with its session (some load no memory by design). `Get-GuidanceFacts` turns the marks into `guide`, `guide_v` and `guide_at`. A version id is the first 8 hex of the sha256 of `agents-md/base.md` and the check value the last 8; a Windows checkout installs it with CRLF, which hashes differently, so `Update-GuidanceVersions` records both forms. Measured 2026-12-05: of 11 ids in 21 days of local logs that matched no LF text, all 11 matched a CRLF or branch-only one. Cloud logs carry the same attachments; sessions read before this get their first page asked once (`guided`), counted in `pending_cloud` until done. Sealing never rewrites a week, so weeks sealed before the marks existed are filled only by `tools/fill-sealed-guidance.ps1` (the owner asked for it, 2026-12-05): it adds `guide`, `guide_v` and `guide_at`, and nothing else, to sealed sessions that have no `guide`, from the transcripts and cloud logs still there; copies each week as it was to `archive/before-guidance/` first; keeps its cloud answers and its own version table in `archive/guidance-fill/` (delete `cloud.json` there to ask again); and prints counts only. A session with no evidence stays "Not recorded"; never infer one from its date or neighbors. `Send-TimelineArchive` compares each week's content hash with the name it last sent, so a changed week is published again under a new name while the index lists the old one until then; no gist file is removed.

### One piece of work as a slice

Session (`session` in `DIMS`, `week.html`) slices the meter by piece of work: a session with its subagents, keyed `session:` and its `key` (else its short `id`), so two sessions with one title stay two groups (their labels add the short id); a routine run known only from the fire ledger is keyed `routine:` and its name. That is the unit of Top work (`topWork()`) and of the Claude Duet credit block, and what a Duet task, a project thread or a terminal session is. The owner asked for the Duet block's per-task detail in the slices; it is a slice of its own, not a level under Project: the order already nests (Project then Session lists a project's sessions in Totals; Surface "Claude Duet" then Session lists Duet's tasks), and a slice also crosses in the table and the model and filters like any other. Subagents count with their session, as under Parent surface; Surface then Session splits them out. What Duet's credit paid for never touched the meter, so it stays out of this slice as out of every other; the Duet block lists all of it by session in dollars, the five largest and then the rest under a toggle (`state.duetAll`). A week has hundreds of sessions, so the legend of any slice shows at most `LEGEND_MAX` (24) groups: the week's largest, the one shown alone and the inferred groups (`legendGroups()`); Totals and the table reach the rest.

### Keeping up, and saying so when not

One collector run must finish inside the scheduled task's 3-minute limit, and the task never overlaps itself (`MultipleInstances IgnoreNew`). Cloud logs are fetched 16 at a time (`Get-ClaudeSessionFetchMany`, read-only GETs) within what is left of the run's time; local transcripts within `budgetSeconds`. The document carries `pending_cloud` and `pending_files`, and `week.html` shows a notice above everything while either is above zero or `complete` is false, and nothing when caught up. Any new reader of logs must count what it left unread into one of those. Nothing here may call a model or spend allowance.
### Calibrating the Duet credit by Duet's own figure

Measured 2026-12-05 at 11 AM Eastern: Duet's settings said $322.91 of the $500 week used; the collector's 10:54 AM run had $296.56 at list prices (an older screenshot's $282.04 differed by $14.52 of timing alone). So the logs held about 92% of what Duet counted; the likely rest is work no session log holds (Duet's own calls around a chat, tool fees) and logs not read yet, none of it verified. Decisions: (1) calibrate by a ratio, not an offset, since the missing work grows with Duet's own use; (2) take the ratio from the week's latest reading at least an hour old, because logs for the hour before a fresh reading may still be unread and would inflate it; (3) fill each credit week up to `weeklyUsd / ratio`, so the cutoff after which Duet work counts against the plan moves with Duet's figure; (4) keep each piece of work at list prices and scale only the week's total; (5) never price plan use from these dollars (see Weights against the meter). Readings come from `duetCredit.readings` in `config.json` and, when the usage endpoint reports the credit, from `duet-readings.json`; whether it does was not known on 2026-12-05 (the endpoint answered 429 from 10:19 AM, with `Retry-After` about 18 minutes, while the collector called it every 5 minutes). The collector now honors `Retry-After` on that endpoint. claude.ai pages are closed to browser automation, so the settings figure is never scraped.

### Links to the work

The owner asked (2026-12-05) to drill down from more places on the Week page to a link that opens the Claude session, thread or conversation behind a number. Only addresses whose shape was seen working are built, and only from ids the collector already holds:

- **Claude Code session** (`https://claude.ai/code/session_<id>`): the shape the service writes in its own `Claude-Session:` commit trailers and "Generated by Claude Code" PR footers, for cloud sessions and project threads alike. The session list's `cse_` id and the `session_` id share one id space (`Get-CloudActivity`, `Update-TimelineCloud` already map one to the other). A local session gets one only when it ran with a Remote Control bridge (`bridge` in the state).
- **Claude Duet**: only the channel is linked, `https://claude.ai/messages/<chan_id>` (the address the app itself gives a channel), or `https://claude.ai/messages` for the main chat (project "Claude"). No working address for a Duet thread or task was found, so a Duet session never gets a `claude.ai/code` link.
- **Not linked**: Cowork tasks, terminal or desktop sessions without a bridge (no address exists), routine runs known only from the fire ledger, and the inferred groups.

The collector publishes `link` (`Get-SessionLink`, `session_` form) and `channel` (`Get-ChannelId`) per session, each matched against a strict pattern so nothing else can become an address. These are the first full ids in the document; like every name they are inside the encrypted document only, and a transcript's local id is never published. The page builds each address from a fixed prefix plus a checked id (`linkOf()`), never from a string in the data, so a document cannot point the page elsewhere. Links open in a new tab, `rel="noopener noreferrer"`.

Where they show (`openLink()`): a line in Top work, a session line in Totals, the filter bar when exactly one session is shown, a details card, the "May also have been running" list and the Claude Duet credit list. Table cells, legend chips and model blocks reach them through the filter bar. The demo's sample addresses open nothing.
