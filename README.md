# AI usage dashboard

Phone-friendly page showing Claude plan limits, ChatGPT (Codex) plan limits, and Claude platform API tokens and cost.
Each limit is drawn against how much of its period has elapsed.

- `index.html`: static page on GitHub Pages. Reads `usage.json` from a secret gist, encrypted (AES-256-GCM) by the collector. No data is stored in this repo.
- `collector/`: PowerShell 7 script run by Windows Task Scheduler every 5 minutes. It reads the usage numbers and updates the gist. No AI involved.

## Install (Windows, PowerShell 7, `gh` logged in)

    pwsh D:\repos\adam-s-daniel\ai-usage-dashboard\collector\Install.ps1

First run creates the public repo (code only), turns on Pages, creates the secret gist, and registers the scheduled task.
Open the printed link on your phone: `<pages url>#<gist id>.<key>`. The key lives only in the URL fragment, which browsers never send to a server, so GitHub and anyone who learns the gist id see only ciphertext. The id and key are remembered in this device's browser storage for the site's origin.

Run `Install.ps1 -Rotate` the first time after upgrading (the old gist's revision history is still plaintext), and whenever the link may have leaked. It creates a new gist and key, publishes to it, then deletes the old gist and its history. Open the new link afterward; a bare `#<gist id>` link still works for a gist that was never encrypted.

## Claude platform access (optional)

Preferred: Workload Identity Federation. No Anthropic secret is stored on the laptop.

    pwsh D:\repos\adam-s-daniel\ai-usage-dashboard\collector\Install.ps1 -SetupWif

This creates a non-exportable RSA key in the TPM and prints the issuer URL, public key, subject and audience to enter in the Console (Settings > Workload identity). The rule must target an admin-role service account with scope `org:admin`. Paste the rule, organization and service account IDs back at the prompts. Each run, the collector signs a 2-minute JWT with the TPM key and trades it for a short-lived token.

What federation does not do: shrink what the credential can reach. The rule's `org:admin` scope is full Admin API access, and it reaches further than an admin API key: only an `org:admin` OAuth token can manage service accounts, federation issuers and federation rules. Code running as you on this machine can sign with the TPM key while it is here, and with that scope could register a second issuer of its own. If the machine is ever compromised, archive the rule and issuer, then review the organization's issuers, rules and service accounts.

Fallback: `-SetAdminKey` prompts for an API key with hidden input and stores it in `~/.config/ai-usage/adminkey.xml`, encrypted with Windows DPAPI for your user account. Federation takes priority when both are set up.

## Data sources

| Section | Source | Login used |
|---|---|---|
| Claude | `api.anthropic.com/api/oauth/usage` (undocumented) | Claude Code login, Windows or running WSL |
| ChatGPT | `chatgpt.com/backend-api/wham/usage` (undocumented, Codex limits) | `~/.codex/auth.json` |
| Claude platform | Admin API usage and cost reports | TPM key + federation (or DPAPI-encrypted API key) |
| Loop guards (optional) | The `loopStatus` command's JSON on stdout | None; the command is deterministic and spends no AI allowance |

The collector never uses a refresh token or writes a login file. If a login expires, the page keeps the last numbers and says so until you open Claude Code or Codex, unless `claudeRenew` (below) is on for Claude.

## Configuration

`~/.config/ai-usage/config.json` accepts an optional `days`: how many days of Claude platform history to fetch. The default is 30 and the maximum is 300 (larger values are capped). The collector reads at most 10 pages of 31 daily buckets (310), so 300 is the most it can carry. A missing, zero, negative or non-numeric value means 30. This is only how far back each run asks: every day the API ever gave is kept in `platform-history.json` and published (see History).

`claudeRenew` is optional: `true` keeps the Claude login in WSL current without anyone opening Claude Code, whose access token lasts about 8 hours. When every Claude login the collector can read has expired, WSL is already running and it holds a login, the collector runs one `claude -p` request there (Haiku, no tools, no MCP servers, no saved session) and Claude Code renews its own login. It spends a little of the plan's allowance, about once per token lifetime while the machine is otherwise idle. A try that does not renew is repeated at most once an hour (`claude-renew.txt` in the config folder holds the last try), and a failed one is noted in `error.log`. It cannot help when WSL is stopped or the login was revoked; run `claude` and log in then.

`claudePaceFrom` is optional and temporary: `{"start": "<ISO time>", "until": "<ISO time>"}`, both with an offset (`Z` or `-05:00`). Use it after pressing Claude's manual weekly-limit reset, which zeroes the meter while the API keeps reporting the usual weekly reset time. Between `start` and `until`, each Claude weekly window that resets after `start` and no later than `until` is paced from `start` to its reset instead of over a full 7 days, and the page says "since reset" beside it. Set `start` to when you pressed the reset and `until` to the normal weekly reset. From `until` on it does nothing, so pacing returns to the full week by itself; remove the key whenever convenient. A malformed value makes the Claude section show `claude: claudePaceFrom in config.json is invalid; see the README` until it is fixed.

The page and the collector agree on size by construction. The collector sums the platform usage and cost lines to one row per (date, model), which is all the page draws, and publishes compact JSON. The page accepts up to 10,000 rows per list, 300 distinct models, 200-character strings and 4 MB of text (the encrypted envelope, which is about a third larger than the JSON inside it). The collector applies the same row, model and string limits, and checks the final published text against 3.5 MB: 300 days with 33 models a day is about 2.2 MB encrypted. When the final text exceeds the size limit, the collector keeps earlier platform rows with an error if they fit; otherwise it publishes only the platform error (the other sources still publish). Lower `days` in that case. The page rejects a negative cost, so a (date, model) total that nets below zero (a credit) is published as 0 and counted in the platform source's `floored_credits`. The page still accepts the older, un-aggregated shape in gists published earlier.

A failed source publishes only a short fixed phrase and the source name (`claude: HTTP 401`, `codex: timeout`, `platform: DNS failure`, `claude: request failed`), never the raw exception text, which could echo a URL, header or response body.

The local `~/.config/ai-usage/usage.json` is plaintext compact JSON followed by a newline. The collector and installer read it with `Get-Content -Raw | ConvertFrom-Json`, which accepts compact and pretty JSON. The gist receives compact JSON encrypted in an envelope when a key is configured.

`meterHistory` is optional: `{"clone": "<path>", "branch": "<branch>", "path": "<csv path>", "pushEveryMinutes": 60}`. With it, each run adds the Claude weekly and extra meter readings it has not recorded yet to `meter-pending.csv` in the config folder (one row each: `ts_utc,meter_name,percent,resets_at`). At most every `pushEveryMinutes`, it appends them to `path` on `branch` in the git clone at `clone` and pushes. A push that loses a race is redone on the freshly fetched branch, up to 4 times; rows stay pending until a push lands, and failures go to `error.log`. Use a clone that nothing else edits, with `user.name` and `user.email` set; the collector resets its branch to the remote's on each try. Only usage numbers and times are written, never the gist key. Name the repository only in `config.json`.

`loopStatus` is optional: `{"command": ["wsl.exe", "-e", "bash", "-lc", "<command that runs loop_status.py collect ...>"], "timeoutSeconds": 120}`. With it, each run adds a `loop` source and the page shows a "Loop guards" section: the self-improvement loop's allowance guard verdict, weekly pace against its line and stop, the 5-hour stop, the loop's estimated spend in % of the weekly allowance (its runs' own calls priced from tokens, improve runs and the scheduled jobs so far; older status documents without the estimate show only the guard's booked figure) beside what the guard books against the loop's share (a safety margin on every run, never above the account meter, plus the scheduled jobs' whole week up front), the next weekly reset and a catch-up forecast, with a collapsible step-by-step catch-up calculation (open subjects, backlog, capacity, keep-up, room, weeks) and an eval capacity that replays the guard's pace hold over recent weeks of real use (evals still run while other use is under the pace line, even in a week whose total passes the stop). The forecast's rates average a basis window of past data (skills-evals `evals/forecast.yml`, 28 days by default); when the status carries several precomputed windows (`forecast.by_window`), buttons switch between them, the page names the window in use, and the choice is remembered on that device. Without it, there is no `loop` source and the page hides the section. `command` is an argument array (no shell parsing) that is run directly, so put the shell command in one `bash -lc` string, for example one that runs `python3 /home/example/repos/skills-evals/scripts/loop_status.py collect` (use your own path in your own config; never commit it). Its stdout must be the schema 1 JSON document that `scripts/loop_status.py collect` in the skills-evals repository prints; any other schema, output over 256 KB, a non-zero exit or a run longer than `timeoutSeconds` (default 120) is an error, and the page keeps the last good status beside it. When the fresh Claude reading has a weekly window, the collector appends `--week-used <percent> --week-at <time> --week-resets <time>` so the guard sees the live meter. The command runs on every collector run, so it should finish well under the 5-minute interval. It costs no AI allowance: only deterministic scripts may run there. Only stdout is read; stderr is discarded and never logged, and a failure publishes only a fixed phrase such as `loop: status command failed (exit 1)`.

## The week (optional)

`week.html` (linked from the main page as "The week") draws one weekly window: the rate per hour, per day, or both overlaid, then the account meter against an even pace, totals and top work, and a zoom section with five-minute bars and one lane per piece of work. Everything can be sliced by surface (subagents apart or with their session), project, repository, skill (the one the log puts on a call, not on its whole session; rows with several are their own group, the rest "No skill"), the app that ran it, what it was driven from (iPhone, browser, desktop app, terminal), what started the turn (a person, a schedule, another session, a background task), where it ran (Windows, WSL, cloud, Cowork), scheduled or not, routine (the named schedule that started a session: a cloud run's name is the one the service titles its session with, every run of one trigger taking its latest; a scheduled task on this machine names itself in its first prompt; scheduled work with no name on record is "Unnamed routine", and the rest "Not a routine"), model, effort, confidence or prompt size (each call's tokens filed under its context size in bands of 100k: 0-99k, 100-199k and so on; calls read before the collector recorded sizes are "Not recorded") or cost per call (the estimate in dollars, at the weights' dollars for 1% of the week, averaged over one piece of work's calls on one model, effort and prompt size in five minutes, in bands from under 1¢ to $5 or more), and any one group shown alone; a filter stays when the slice changes. The categories in use form one order, shown as a row of chips under the strip: drag a chip by its grip to move it (or focus the grip and press Left or Right), take one out with ✕, add another with +; a tap on the strip sets the first level, and the order is kept on the device. Totals nest in that order: each line opens to the next level's groups within it, down to the last level, and a tap on a nested line shows only that combination. A two-way table reads the first level against the second. A third level builds a model above the table: each cell becomes a stack with one block per group of the third level, which can be turned by dragging, read by tapping a block, and thinned to one group. The model is drawn with [three.js](https://threejs.org/) 0.187.0, kept in `vendor/` exactly as published and fetched only when the order has a third level; the page's content security policy allows scripts from its own origin for that, and from nowhere else. Where a session's log names no project, the page files it under one when its other facts are clear: Duet's work as Claude Duet, else by the project its routine's or its repository's other sessions name (at least 2 sessions and 90% of those naming any; a repository with a project's own name counts unless another project holds more of it). A routine and a repository that disagree, or a pull request in another project's repository, leave it unfiled. A routine run known only from the fire ledger is filed by its routine. Nothing is stored: the document keeps what the logs said, and the card says how the project was found. What stays unfiled stands under "Routine · name", else "Repo · name"; only work with neither is "No project". Use inferred to be the cloud's ("Cloud, inferred" and "Cloud, one of several sessions") is placed by timing in the project that every cloud trace within about 15 minutes of it points at, and stays in its group when any trace points elsewhere or nowhere; use with no trace stays "Chats or other apps, inferred". It is laid out for a phone first. Times are US Eastern. Turn it on with `"timeline": {}` in `~/.config/ai-usage/config.json`; optional keys are `publishEveryMinutes` (30), `days` (21, at most 28) and `budgetSeconds` (45, the most one run spends reading transcripts; the first read finishes over a few runs). Two more optional keys name routines, and hold names, so they belong in this file and never in the repository: `routinePrompts` (`[{"name": "...", "startsWith": "..."}]`) names a script-run (`sdk-cli`) session whose first prompt opens with that fixed text, 40 characters at least, and `routineAliases` (`{"old name": "current name"}`, case counts) shows a routine's older name as its current one. Without the `timeline` key nothing is read and the page says how to turn it on.

In the zoom, each session lane also draws how full its context window was at the end of each five minutes (a call's prompt: fresh input plus cache writes and reads), and two lists name the fullest work at the end of the window and at its peak, flagging anything past 80% and counting compactions (a drop by half or more). The window is taken as 1M for every model except `claude-haiku-4-5` (200k). To set another model's size, add `"contextWindows": {"<model name>": <tokens>}` under `timeline` in `config.json` (a name prefix such as `claude-opus-5` matches its models). Rows saved before sizes were collected are rebuilt once: the collector reads its transcripts and cloud logs again from the start (no model is asked) over a few runs, shows the old rows meanwhile, and swaps in the new ones when the read is complete. Only history still on disk or in the cloud is rebuilt.

It invokes no model and spends no usage. `collector/Timeline.psm1` reads files on the machine and, unless `"cloud": false`, makes read-only GETs of your own cloud session list and session logs with the Claude Code login the collector already reads (never refreshed). Those endpoints are undocumented, like the usage one.

| What you see | Where it comes from | Confidence |
|---|---|---|
| Cumulative line | the weekly meter readings the collector already takes, plus the `meterHistory` CSV | the meter itself |
| Project threads, desktop, CLI, Cowork, subagents | Claude Code transcripts (Windows, WSL while it is running, and the desktop app's Cowork folder); tokens turned into percent of the week with `collector/timeline-weights.json` | high or medium; low where the weights are mostly assumed |
| A group named by an entrypoint, such as `sdk-cli` | a session none of the named surfaces covers is shown under the `entrypoint` value its own transcript carries, word for word (a script run of the CLI says `sdk-cli`); one whose transcript carries none is "No entrypoint label". These groups come after the named ones | as for local transcripts |
| Cloud sessions (project threads, coordinators, web, phone, and everything a trigger started: scheduled, API and webhook runs, from their own list) | each session's own log, read 16 at a time for as long as the run's time allows (about 340 sessions in one run, measured 2026-12-03, against some 60 new ones a day), so a first read takes a few runs. While any log is unread, the page says so in a notice at the top, with the count. Routine sessions are not in the session list: they are found by id in the routine fire ledger, so one the ledger has not recorded is not read | as for local transcripts |
| Claude Duet | cloud sessions carrying Duet's app label (`config:app:com.anthropic.aibo`): its chats, threads and routines, shown as one surface, with its channels marked as Duet among the projects | as for cloud sessions |
| Claude Duet credit | with `duetCredit` set (below): Duet's tokens at list prices, up to the week's amount, calibrated by Duet's own figure when a reading exists | an estimate; calibrated where read |
| Cloud routines not read that way | `spend/routine-fires.jsonl` in the `meterHistory` clone, priced from its dollar cost | medium |
| Traced to a cloud session | the meter rose beyond the logs, and exactly one cloud session for which the service counted more tokens than its log holds (and some of that is still unplaced) was active within 15 minutes; the rise goes to that session, up to what the missing tokens can come to. Never split, never guessed | low |
| Cloud, one of several sessions (inferred) | as above, but two or more such sessions were active within 15 minutes: the rise goes to them together, up to what their missing tokens can come to together, and is never split among them | low |
| Cloud, inferred | the meter rose beyond the logs within 15 minutes of a cloud session's event in the clone's `events/`, and no session could be named. A trace from a time when that session's log was known to hold everything the service counted for it does not count: that session used nothing the log lacks | low |
| Chats or other apps, inferred | the meter rose with no such trace: claude.ai or desktop chats, another device, or error in the weights | low |

Each numbered rise on the climb says what the meter's rise was made of: the session or routine that took at least half of it, else how many shared it and the largest, or, when more than half has no log, whether it is cloud use with no log (inferred) or of unknown source. claude.ai chat and other devices leave no log, so they are never told apart.

The routine and inferred-cloud rows exist only as far as the `meterHistory` clone is a usage-events clone. Codex use is not on this page.

Two read-only tools in `tools/` run the page's own script offline (Node 22; neither calls a model). `node tools/explain-inferred.mjs --gist gist.json` (the gist saved with `gh api gists/<id>`, key in `AI_USAGE_KEY`) breaks a week's inferred use down by what it sat beside. `node tools/export-kit-run.mjs --gist gist.json --out RUN` writes the stretches of everyday use with no known outside use (no cloud trace, scheduled run or uncounted tokens within 15 minutes, no reading gap over an hour, every model weighted) as a run for the measuring kit of [claude-plan-usage-estimator](https://github.com/Adam-S-Daniel/claude-plan-usage-estimator), one segment per stretch; `python kit/fit.py RUN` there fits each model's weights to the meter, and `node tools/export-kit-run.mjs --compare RUN/fit.json` sets the fitted ranges beside `timeline-weights.json`. The run holds times, model names, token counts and meter percents only. Use the logs cannot see, such as a chat, can still fall in a stretch, so a range that leaves out the table's value is a lead, not a correction.

The data is more files in the same gist, one per UTC day (`timeline-2026-01-31.json`) and a small index (`timeline.json`): gzip, then the same AES-256-GCM key as `usage.json`; never published without a key. It holds session titles, the client and trigger labels the log puts on each prompt (never its text), Claude project names and ids (taken from the line of a session's prompt context that names its project, or a wake's project id), whether a schedule started the run (from the first prompt's marker), repository folder and branch names, pull request numbers, tool and skill names, and each subagent's short description (120 characters at most, written by the Claude that started it). No prompt or reply text, with one exception: a project thread that never named itself is titled with the first telling line (90 characters at most) of the task it was given. The gist keeps every revision, so only days that changed are sent, at most every `publishEveryMinutes`: usually today's file and the index. `Install.ps1 -Rotate` replaces both gists, dropping the old revisions; the sealed weeks are sent again from the local archive.

## History

**Nothing is deleted.** The page stays fast because it loads only recent days until someone looks further back.

| Where | What it holds |
|---|---|
| `timeline-state.json` | the working state: the last 42 days |
| `archive/block-<monday>.json` (config folder) | each week, sealed once when it leaves the daily files: one document, as the page draws it |
| `archive/raw-<monday>.json` | the raw rows, meter readings and session records, written before they leave the working state |
| first gist | the daily files from the Monday on or before `days` ago, and the index |
| second gist (`archiveGistId` in `config.json`, made by `Install.ps1`) | the sealed weeks, encrypted with the same key. The week page asks for a week's file by name when you go back to it, and never lists this gist |
| `platform-history.json` | every day of Claude platform usage and cost; the main page shows the last 31 days until "Show all history" |

A daily file is removed from the first gist only after the second one holds its week. With no `archiveGistId` nothing is removed there. Back up the `archive` folder: it is the full local copy. Claude Code removes its own old transcripts after `cleanupPeriodDays` (30 by default); what the collector has already read stays here either way.

### Claude Duet's weekly credit (temporary)

Claude Duet has a promotional credit, $500 a week until January 8, 2027 at 11:59 PM Pacific, that pays for most Duet work before the plan's limits do. No endpoint the collector reads reports it. `"duetCredit": {}` inside `timeline` in `config.json` turns on an estimate: Duet's logged tokens (and the ones the service counted beyond the log) at list prices (`list_usd_per_million` in `collector/timeline-weights.json`), in time order within each credit week, until the week's amount is used up. What the credit paid for is taken out of everything measured in percent of the week, including the scaling to the meter, and shown in dollars; Duet work after the amount is used up counts against the plan as before. It also leaves the Week page's zoom lanes and context fullness. The main page gets a "Claude Duet credit" card, a run behind the logs.

| Key | Default | Meaning |
|---|---|---|
| `start` | `2026-11-24T00:00:00-05:00` | when the credit began. Earlier Duet work counts against the plan, so the week it begins in is only partly covered |
| `reset` | `2026-11-30T12:00:00-05:00` | any one weekly reset; credit weeks are 7 days each from it, before and after |
| `until` | `2027-01-09T00:00:00-08:00` | the credit's end; Duet work from here on counts against the plan |
| `hideAfter` | `2027-01-01T00:00:00-05:00` | from here the main page's card and the running week's block are gone. Past weeks of the credit period still show it |
| `weeklyUsd` | `500` | the weekly amount |
| `readings` | none | Duet's own figure, typed in from its settings: `[{"at": "2026-12-05T11:00:00-05:00", "leftUsd": 177.09}]` (or `"usedUsd"`). Each calibrates its week (below) |
| `usageKey` | none | the name of the usage endpoint's window that is the credit, if it reports one. Without it the collector takes the window whose limit is `weeklyUsd` and whose reset falls on a credit week's end |

Times need an offset. Leave the key in `config.json` after the credit ends: removing it puts the weeks still on record back to counting Duet against the plan. Older weeks keep their credit marks (see History).

The estimate runs low: on 2026-12-05 at 11 AM Eastern Duet said $322.91 used where the logs at list prices came to $296.56, so the logs held about 92% of what Duet counted. The rest is most likely work no session log holds (Duet's own calls around a chat, tool fees such as web search) and logs not read yet. So a reading of Duet's own figure calibrates the week: the ratio of Duet's figure to the estimate up to the reading's time, taken from the week's latest reading at least an hour old (later logs can still arrive for a newer one). The week's figure is the estimate times that ratio, and the credit is taken to run out when the estimate reaches the weekly amount divided by it, so work after that counts against the plan. A week with no reading takes the latest ratio before it; a ratio outside 0.5 to 3 is taken as a mistyped reading and ignored. Readings come from `readings` above, and from the usage endpoint when it reports the credit: the collector keeps those in `~/.config/ai-usage/duet-readings.json` (when the figure changes and at least every half hour, 60 days). As of 2026-12-05 it is not known whether the endpoint reports it; the last answer read did not. The main page's card shows the calibrated figure, Duet's latest reading, and a warning when the week's pace so far would use the amount up before the reset. The Week page's block shows the same, with a small chart of what the credit paid through the week and Duet's readings as dots.

`node tools/explain-duet.mjs --doc plain.json --said 322.91 --at 2026-12-05T11:00:00-05:00` breaks a credit week's estimate down (logged rows and service-counted spans, by model, token kind and session kind, rows on a model with no price) and compares it with Duet's figure. Like `explain-inferred.mjs` it reads a decrypted document offline and prints dollars and counts only.

When the usage endpoint answers 429, the collector waits as long as its `Retry-After` says (10 minutes without one, at most an hour) before calling it again, in `~/.config/ai-usage/claude-retry-after.txt`; the main page keeps the last reading meanwhile and says it is rate-limited.

## Tests and CI

    node --test tests/*.test.mjs
    pwsh -NoProfile -File collector/tests/Run-Tests.ps1

[CI](.github/workflows/ci.yml) runs both suites on Ubuntu for pull requests and pushes to `main`, with `node-test` and `pester` intended as required checks. Changes outside each suite's salient paths report success without running that suite. The workflow policy test uses `ConvertFrom-Yaml`: CI installs the pinned `powershell-yaml` 0.4.12 module before Pester and fails if the parser is unavailable. Locally, when the module is absent, only the workflow policy assertions are visibly skipped.

The jobs and their steps omit `timeout-minutes` because GitHub reports timed-out jobs as `cancelled`, which can block a required check.

## Uninstall

    Unregister-ScheduledTask AiUsageCollector
    certutil -csp "Microsoft Platform Crypto Provider" -delkey ai-usage-wif   # only if you set up federation

Also archive the federation rule and issuer in the Console.

## Agent setup

`skills.lock` pins the skill bundles from [adam-agentskills](https://github.com/Adam-S-Daniel/adam-agentskills) that cloud agent sessions in this repo install. `AGENTS.md` and the `skills-bootstrap` hook are delivered by [_agent-guidance](https://github.com/Adam-S-Daniel/_agent-guidance). Edit `AGENTS.md` only below its `## Repo-specific additions` header, and leave the hook alone.
