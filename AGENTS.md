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

Chart, axis, legend, gridline, color or any other visualization work on either page loads the `dataviz` skill before the first line of chart code. Adding a workflow, changing a workflow's steps or triggers, or moving a file a workflow depends on: keep the salient-path table under "CI salient paths" current.

### PowerShell is required by the tests

Some `tests/*.test.mjs` run the collector's PowerShell modules. A missing `pwsh` fails them; it is never a skip. `tests/pwsh.mjs` finds it and, on Linux, installs it with `tools/ensure-pwsh.sh` (`PWSH_VERSION` overrides the pinned release). In a fresh container or cloud session just run `node --test tests/*.test.mjs`; if the install cannot run, run the script by hand. Never reintroduce `t.skip` for a missing `pwsh`, and report any non-zero "skipped" count as a problem. Details: [tooling notes](docs/agents-notes/tooling.md).

### Skill use on the Week page

`skillUseBlock()` (`week.html`) counts sessions, not meter. Keep its surfaces and exclusions in step by hand with skills-evals' `harness/session_surface.py`. A `bridge-session` entry is never a Remote Control mark. Read [what is counted](docs/agents-notes/week-page.md) before changing it.

### Action pins

Workflows name actions by release tag; [`.github/workflows/actions.lock`](.github/workflows/actions.lock) locks each tag to an exact commit, and the runner runs the locked commit even when it disagrees with the tag. The `pester` job's "Verify action lockfile" step ([`Adam-S-Daniel/verify-actions-lock`](https://github.com/Adam-S-Daniel/verify-actions-lock)) fails on any `gh actions-lock --verify` finding except `cooldown-config-ignored`. Write the exact tag by hand, then regenerate the lockfile with `gh actions-lock --no-narrow` and commit both files; review an `actions.lock` diff as you would a SHA pin. A local action must be written `$/<path>`, not `./<path>`.

- **A lockfile that disagrees with its tags** fails as `unreachable-pin`. If upstream really moved, `gh actions-lock --accept-moved` re-resolves only the flagged pins; `--relock` alone leaves an unreachable pin failing and advances every moved ref. Review the diff before committing.
- **A GitHub API failure fails the step too** as `reachability-unknown`: re-run once the API is back.
- **A cross-repo reusable workflow (`jobs.<id>.uses`) is not locked** and runs the ref's live commit, so pin one by full SHA (the Pester test "pins every cross-repo reusable workflow to a full commit SHA" is the check). A same-repo `./.github/workflows/<x>.yml` stays `./`.

When the step runs and how these behave: [tooling notes](docs/agents-notes/tooling.md); incidents: [action pin incidents](docs/evidence/2026-11-action-pin-incidents.md).

### CI salient paths

[CI](.github/workflows/ci.yml) always reports `node-test` and `pester` on pull requests and pushes to `main`; both are intended required checks. Repository settings are managed separately. [`tools/ci-salient.sh`](tools/ci-salient.sh) holds both lists below; a job runs its suite on uncertain comparisons and succeeds without testing when no salient path changed. Why some paths are listed: [tooling notes](docs/agents-notes/tooling.md).

| Job | Salient paths |
|---|---|
| `node-test` | `index.html`, `week.html`, `vendor/**`, `tests/**`, `docs/ports/**`, `tools/**`, `collector/timeline-weights.json`, `collector/AiUsage.psm1`, `collector/Timeline.psm1`, `.github/workflows/ci.yml`, `.github/workflows/actions.lock` |
| `pester` | `collector/AiUsage.psm1`, `collector/Timeline.psm1`, `collector/timeline-weights.json`, `collector/tests/**`, `tests/fixtures/**`, `docs/ports/**`, `tools/fill-sealed-evals.ps1`, `tools/ci-salient.sh`, `.github/workflows/*`, `.github/actions/*` |

`docs/ports/` holds the versioned file contracts other tools read or write (usage feed, loop status, meter latest, account export, collector run); a key or meaning never changes inside a version.

### Vendored three.js

`vendor/three.module.js` and `vendor/three.core.js` are the two build files of the npm package `three`, byte for byte. Dependabot does not see them. To update: take the newest release at least 7 days old, copy `build/three.module.js`, `build/three.core.js` and `LICENSE` from `npm pack three@<version>`, and change the version and both SHA-256 values in the test "the three.js files are the ones three@... published" in `tests/week.test.mjs`, then look at the model in a browser (`week.html#demo`), since no test draws it. `week.html` imports them only for a third slice, and its content security policy allows `'self'` scripts for that alone. Background: [tooling notes](docs/agents-notes/tooling.md).

### One order for every dimension

A list of a dimension's values (axis, table, legend, stack, readout) takes its order from `groups()` or `sortKeys()` in `week.html`, never from its own sort; sorting by use only chooses which values to keep. The one exception is Totals and every level nested under them (`outline()`): each level runs largest share first, as its bars read, and lines with the same share keep the `sortKeys()` order. Fixed orders are in `ORDERS`. The lines between the `the one order` markers are the same in `index.html` and `week.html` (a test compares them): each page is one inline script under a CSP hash, so change both and update both hashes.

### One order of categories on the Week page

`state.order` in `week.html` is the one list of categories the page is read by; `state.dim`, `state.cross` and `state.depth` are read from it and cannot be assigned. Change the order only with `setOrder()` and one of the `ORDER` changes, which every control goes through; `validOrder()` checks what `localStorage` gives back. A redraw waits while a chip of the order row is held (`hold` in `render()`). What each level drives: [Week page notes](docs/agents-notes/week-page.md).

### Where a routine's name comes from

`Get-RoutineNames` (`collector/Timeline.psm1`) works out a session's `routine` from what the service says, never from a prompt's words. Never match on part of a prompt a person might type, or on start time alone. `routineAliases` and `routinePrompts` in `config.json` supply only what the service cannot say. Names are personal data: they go into the encrypted document only, never into a log, a test fixture or a report. Read [how each source names a routine](docs/agents-notes/collector.md) before changing it.

### The installed checkout is live

`collector/Install.ps1` registers the scheduled task against `collector/Collect.ps1` in the checkout it ran from, every 5 minutes. Switching that checkout's branch, or editing files in it, changes what runs and publishes. Develop in another clone.

With `selfUpdate: true` in the install's config (README, "selfUpdate"), a merged change reaches that checkout within about 15 minutes. Check that setting before merging. When a new collector version needs new data or configuration, put it in place before merging, with the scheduled task disabled while you do.

### Labels come from the data, never from a catch-all

A session no named surface covers is shown under its transcript's own `entrypoint` value, word for word (`Format-Entrypoint` in `collector/Timeline.psm1`; `surfaceOf`, `appOf` and `routineOf` in `week.html`), and one with no value is "No entrypoint label". Do not bring back a lumped name such as "headless" or "other". These groups sort after the named ones (`last: [ENTRY]` in `ORDERS`), and the text is escaped where it meets HTML. Which entrypoints occur: [Week page notes](docs/agents-notes/week-page.md).

### What may move out of "Cloud, inferred"

A rise of the meter beyond the logs is put down to a session only by the rule in `trace()` (`week.html`), fed by `Update-ServiceGaps` (`collector/Timeline.psm1`). Never split a rise by share, proportion or likelihood: a group may name several possible sources only if the whole rise goes to the group and its label says so. Read [`docs/agent-rules/cloud-inferred.md`](docs/agent-rules/cloud-inferred.md) before changing `trace()`, `Update-ServiceGaps`, `Update-TimelineCloud`, `Get-CloudActivity` or `Get-CloudAliases`.

### Weights against the meter

`collector/timeline-weights.json` holds claude-plan-usage-estimator's accepted dated tables, chosen by the time of a call (its index, pinned at `tests/fixtures/usage-core/usage_weights/data/index.json`, says when each prices from; a model the table in force lacks takes the earliest later table that has it), and only each weight's single value is used. `tools/build-weights.mjs` generates it from the pinned table; never edit it by hand. The weights run high, and `weekModel()` already scales logged figures down to the meter. Never price plan use from list prices, which fit the meter far worse (the one exception, an eval harness's calls on a model with no weights: `docs/eval-runs.md`). The page does not show the table's low and high ranges; the weights are checked with the estimator's kit from everyday use (`tools/export-kit-run.mjs`, at no cost), and a paid measuring run is proposed only when that fit puts a model's table value outside its range, and only on the owner's yes. To re-fit, run `tools/refit-weights.sh` (README, tools paragraph). Fit figures and why: [weights notes](docs/agents-notes/weights-and-credit.md) and [collector measurements](docs/evidence/2026-12-collector-measurements.md).

### Filling in a missing project

`projectFiler()` (`week.html`) files a session whose log names no project, at load time: never write the filing into the document and never count a filled-in session as evidence. The further guesses of `placeProjects()` and `guessedProject()` apply to the Project slice only: they never change another slice, the meter or `trace()`, and "Chats or other apps, inferred" is never placed. Do not extend `trace()` to several candidate sessions of one project. Read [the placing rules](docs/agents-notes/week-page.md) before changing any of this.

### Runs that keep no transcript

Everything is counted (the owner's word). A script that calls a model with no saved session keeps its `stream-json` output in a folder listed in `timeline.experiments` (README, "Experiments"); `Update-FromStream` (`collector/Timeline.psm1`) takes per-run totals only from `model_usage_since_last_result`, never `modelUsage`. `Update-EvalRuns` counts skills-evals harness runs from `timeline.evalRuns` (README, "Eval runs"), and never calls a model. Read [`docs/eval-runs.md`](docs/eval-runs.md) before changing that reader and keep it in step. A summary with a `usage_feed` block is filed from the block alone (`docs/ports/usage-feed.md`); the reader of a summary's own fields serves only files without one, and goes 35 days after the switch. Read [`docs/agent-rules/runs-without-transcript.md`](docs/agent-rules/runs-without-transcript.md) before changing `Update-FromStream`, `Update-EvalRuns`, `tools/fill-sealed-evals.ps1` or the Eval slice.

### Whether the fleet guidance loaded

`Add-GuidanceEntry` (`collector/Timeline.psm1`) keeps three marks per session, the earliest of each, and only from their own places (hook attachments, the first `instructions` attachment, the start of the model's reply): the same words in a prompt, a tool result or a file read mean nothing. A hook's or setup script's word alone is `unconfirmed`, never loaded. `Update-GuidanceVersions` records LF and CRLF forms of each version. Sealing never rewrites a week; only `tools/fill-sealed-guidance.ps1` fills older sealed weeks, adding `guide`, `guide_v` and `guide_at` and nothing else, and prints counts only. A session with no evidence stays "Not recorded"; never infer one from its date or neighbors. `Send-TimelineArchive` never removes a gist file. Read [the full rules](docs/agents-notes/collector.md) before changing any of this.

### One piece of work as a slice

Session (`session` in `DIMS`, `week.html`) is a slice of its own, not a level under Project: a session with its subagents, keyed by `session:` and `key` (else `id`), never by title; a routine run known only from the fire ledger is keyed `routine:` and its name. Duet-credit work stays out of it, as out of every slice. The legend of any slice shows at most `LEGEND_MAX` (24) groups. Read [the slice's rules](docs/agents-notes/week-page.md) before changing it.

### Keeping up, and saying so when not

One collector run must finish inside the scheduled task's 3-minute limit, and the task never overlaps itself (`MultipleInstances IgnoreNew`). Cloud logs are fetched 16 at a time (read-only GETs) within what is left of the run's time; local transcripts within `budgetSeconds`. The document carries `pending_cloud` and `pending_files`, and `week.html` shows a notice above everything while either is above zero or `complete` is false, and nothing when caught up. Any new reader of logs must count what it left unread into one of those. Listing every cloud session and making the document are the long stages, so one run never does both once the first has: [how the runs share the work](docs/agents-notes/collector.md). Nothing here may call a model or spend allowance.

### Calibrating the Duet credit by Duet's own figure

Decisions: (1) calibrate by a ratio, not an offset; (2) take the ratio from the week's latest reading at least an hour old; (3) fill each credit week up to `weeklyUsd / ratio`; (4) keep each piece of work at list prices and scale only the week's total; (5) never price plan use from these dollars. Readings come from `duetCredit.readings` in `config.json` and, when the usage endpoint reports the credit, from `duet-readings.json`. The collector honors `Retry-After` on that endpoint. claude.ai pages are closed to browser automation, so the settings figure is never scraped. Reasons and figures: [credit notes](docs/agents-notes/weights-and-credit.md).

### Links to the work

The Week page links a number to its Claude session, thread or conversation only with an address whose shape was seen working, built by `linkOf()` from a fixed prefix plus an id checked against a strict pattern, never from a string in the data, and opened in a new tab with `rel="noopener noreferrer"`. The collector publishes `link` (`Get-SessionLink`) and `channel` (`Get-ChannelId`) inside the encrypted document only; a transcript's local id is never published. Read [`docs/agent-rules/links-to-the-work.md`](docs/agent-rules/links-to-the-work.md) before adding or changing a link.

### Series looks

Read [`docs/series-looks.md`](docs/series-looks.md) before changing a group's color, pattern or motion. A group's look is made in `makeGroups()` (`week.html`) and drawn only through `sw()`, `bit()` and `fill()` (and `patterned()` in the 3D model). Series colors come from `tools/series-palette.mjs` (a test compares). Diagonal stripes belong to inferred use alone. Shimmer is light moving over a mark, never a change of color, one way only; a group moves everywhere it is drawn or nowhere (nested Totals lines excepted), and chart marks name their group (`data-mv`), never matched by fill. The motion lab row (`motionLab`) stays until the owner picks an engine and count. Every 2D motion moves only by `transform` and `opacity`; only what is near the view moves, and chart clips are `clip-path:path()`, never `url(#...)`.

### Checking motion in Safari's engine

After changing anything that draws or moves a group, run `node tools/check-motion.mjs` (Chromium and WebKit, `week.html#demo`): the owner reads the page on an iPhone. `tools/ensure-webkit.sh` installs WebKit first. What it checks: [tooling notes](docs/agents-notes/tooling.md).
