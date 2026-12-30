Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

# Weekly timeline: what Claude work happened in each 5-minute bucket. Nothing here invokes a model or spends usage.
# Inputs:
#   - the account's own cloud session list and logs (read-only GETs)
#   - Claude Code transcripts (~/.claude/projects, plus the running WSL distro's), read incrementally
#   - the weekly meter readings the collector already takes (and its meter-history CSV, when configured)
#   - the Claude desktop app's session files, for titles
#   - the usage-events clone used by meterHistory, for cloud session starts and routine runs
# Only metadata is kept: times, token counts, model, effort, tool names, session titles, repository folder names.
# Reply text is never kept; the one piece of prompt text is Get-TaskLine's title for an untitled project thread.

$script:BucketSeconds = 300
# History is never deleted. KeepDays is only how long the working state holds a row: what leaves it is written to
# <config>/archive first (see Remove-OldTimelineData), after its week was sealed for the page (see Save-TimelineBlocks).
$script:KeepDays = 42
$script:WeekSeconds = 604800

function Get-Key($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } else { return $null } }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

# ConvertFrom-Json turns ISO strings into [datetime]; both forms become Unix seconds. $null when unreadable.
function ConvertTo-Epoch($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetimeoffset]) { return $Value.ToUnixTimeSeconds() }
    if ($Value -is [datetime]) { return ([datetimeoffset]$Value.ToUniversalTime()).ToUnixTimeSeconds() }
    $t = [datetimeoffset]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetimeoffset]::TryParse([string]$Value, [cultureinfo]::InvariantCulture, $styles, [ref]$t)) { return $t.ToUnixTimeSeconds() }
    $null
}

function New-TimelineState {
    [ordered]@{
        v = 1; next_file = 0; files = @{}; seen = @{}; rows = @{}; sessions = @{}; agents = @{}
        meter = @{}; cloud = @{}; last_publish = $null; last_hash = $null; ctx_rebuild = 'done'
    }
}

function Read-TimelineState([string]$Path) {
    if (Test-Path -LiteralPath $Path) {
        try {
            $s = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable -Depth 20
            if ($s.v -eq 1) { return $s }
        }
        catch { Write-Warning 'timeline state is unreadable; starting over' }
    }
    New-TimelineState
}

# State written before prompt sizes were collected holds rows without them. Once, every transcript and cloud log is read
# again from the start (no model is asked; the same local files and read-only requests as ever) into new rows, while the
# old rows stay in rows_prev and keep being shown until the new ones are complete, so nothing on the page shrinks.
function Start-ContextRebuild($State) {
    if ((Get-Key $State 'ctx_rebuild') -eq 'done') { return }
    $State['ctx_rebuild'] = 'done'
    if (-not $State.rows.Count) { return }
    $State['rows_prev'] = $State.rows
    $State.rows = @{}; $State.seen = @{}
    foreach ($f in $State.files.Values) { $f.off = 0; $f.first = $false }
    # What the run summaries added went with the rows: they are read again too.
    if ($State.Contains('evals')) { $State.Remove('evals') }
    # Their counters are of the files read since, and every one is read again. The record of the shadow step's comparison,
    # which reading again cannot remake, and the time of the switch stay.
    if ($State.Contains('feed_shadow')) {
        $held = $State['feed_shadow']; $kept = @{}
        foreach ($name in 'since', 'compared', 'differing', 'differing_identity', 'differing_entry', 'differing_rows', 'last_differing', 'switched') { if ($held.Contains($name)) { $kept[$name] = $held[$name] } }
        $State['feed_shadow'] = $kept
    }
    if ($State.Contains('usage_rejected')) { $State.Remove('usage_rejected') }
    # Every session is to be read again, so every one must be listed.
    if ($State.Contains('cloud_list')) { $State.Remove('cloud_list') }
    if ($State.Contains('cloud')) { foreach ($c in $State.cloud.Values) { $c.cursor = $null; $c.sub_cursor = $null; $c.at = 0; $c.first = $false; $c.Remove('history'); $c.Remove('hist_cursor') } }
}

# The state as the document is made from it: the old rows while a rebuild is still reading.
function Get-TimelineView($State) {
    if (-not (Get-Key $State 'rows_prev')) { return $State }
    $view = [ordered]@{}
    foreach ($k in $State.Keys) { $view[$k] = $State[$k] }
    $view.rows = $State.rows_prev
    $view
}

function Save-TimelineState($State, [string]$Path) {
    $tmp = "$Path.tmp"
    $State | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# ---------- transcripts ----------

function Get-SessionRecord($State, [string]$Id) {
    if (-not $State.sessions.Contains($Id)) {
        $State.sessions[$Id] = @{ title = $null; title_rank = 0; entrypoint = $null; thread = $false; remote = $false; repo = $null; branch = $null; root = $null; prs = @(); project = $null; scheduled = $false }
    }
    $State.sessions[$Id]
}

# A higher rank wins: a title the person typed, then the generated one, then the agent name, then the desktop app's.
function Set-SessionTitle($Session, [string]$Title, [int]$Rank) {
    if (-not $Title -or $Rank -lt [int](Get-Key $Session 'title_rank')) { return }
    $t = ($Title -replace '\s+', ' ').Trim()
    if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
    $Session.title = $t; $Session.title_rank = $Rank
}

# The repository folder, never the whole path: the last folder of the working directory, with a worktree folded
# into the repository it belongs to.
# A session run in a temporary folder is a harness's or a script's throwaway run, never a person's work: /tmp on Linux and
# WSL, a Temp folder on Windows, and macOS's per-user temporary folders. The Week page leaves such runs out of skill use.
function Test-TempCwd([string]$Cwd) {
    if (-not $Cwd) { return $false }
    $c = $Cwd -replace '\\', '/'
    [bool]($c -match '^/tmp(/|$)' -or $c -match '^/private/var/folders/' -or $c -match '^/var/folders/' -or $c -match '/AppData/Local/Temp(/|$)' -or $c -match '^[A-Za-z]:/(Windows/)?Temp(/|$)')
}

function Get-RepoName([string]$Cwd) {
    if (-not $Cwd) { return $null }
    $c = $Cwd -replace '[\\/]\.claude[\\/]worktrees[\\/].*$', ''
    $parts = @($c -split '[\\/]' | Where-Object { $_ })
    if ($parts.Count) { $parts[-1] } else { $null }
}

# A project thread's transcript opens with the coordinator's relay or a wake. Only the first prompt is checked,
# so a transcript that merely quotes one later is not taken for a thread.
function Test-ThreadPrompt($Entry) {
    $content = Get-Key $Entry 'content'
    if ($null -eq $content) { $content = Get-Key (Get-Key $Entry 'message') 'content' }
    $texts = if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    foreach ($t in $texts) {
        if ($t -and $t -match '^\s*<(wake\s|relay from="coordinator"|coordinator-relay|project_claude_message)') { return $true }
    }
    $false
}

# One line of a task as plain words, or nothing when the line says nothing about the work: markup, a banner, or the
# attribution a pull request body is told to open with. Links go before the cut, so none is ever cut apart.
function Format-TaskLine([string]$Raw) {
    $line = $Raw -replace '\s+', ' ' -replace '!?\[([^\[\]]*)\]\([^)]*\)', '$1' -replace '!?\[([^\[\]]*)\]\([^)]*$', '$1'
    $line = $line.Trim()
    if ($line -match '^(&lt;|<|={3}|-{3}|\*{3}|~{3}|🤖)' -or $line -match '^[_*>\s]*(Requested by\b|Generated with\b)') { return $null }
    # Without a list, quote or heading mark, a shouted heading in front, emphasis, or the long part of a GitHub address.
    $line = $line -creplace '^(>\s*|[-*]\s+|\d+\.\s+)', '' -creplace '^(#+\s*)?([A-Z][A-Z ]{3,}[.:])?\s*', ''
    $line = $line -replace '`', '' -replace '\*\*', '' -replace '(?<!\w)[_*](?=\S)(.+?)(?<=\S)[_*](?!\w)', '$1' -replace 'https://github\.com/[^/\s]+/', ''
    $line = $line.Trim()
    # A line that only introduces the task says nothing about it.
    if (-not $line -or $line -match '^(The note below|This is a |Hi\b|Hello\b|You (are|continue|will)\b|(Start|Begin) (every|each|the) (PR|pull request)\b|then (a )?(#+ )?TL;?DR\b|TL;?DR$)|:$') { return $null }
    if ($line.Length -gt 90) {
        # At a word's end, unless that would throw away most of the line.
        $space = $line.LastIndexOf(' ', 89)
        $line = $line.Substring(0, $(if ($space -ge 45) { $space } else { 89 })).TrimEnd() + '…'
    }
    $line
}

# For a project thread with no title of its own: the first line of the task it was given. This is the one place any
# prompt text is kept, 90 characters at most, and the page marks it as taken from the task.
function Get-TaskLine($Entry) {
    $content = Get-Key $Entry 'content'
    if ($null -eq $content) { $content = Get-Key (Get-Key $Entry 'message') 'content' }
    $texts = if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    foreach ($t in $texts) {
        if ($t -and $t -match '(?s)<(?:note|cited[^>]*|message[^>]*)>(?<body>[^<]+)') {
            foreach ($raw in $Matches.body -split '\r?\n') {
                $line = Format-TaskLine $raw
                if ($line) { return $line }
            }
        }
    }
    $null
}

# Task lines kept before attribution boilerplate and markdown were passed over: each is taken once more from the
# opening prompt of its transcript. A file that cannot be reached now is tried again on a later run.
function Update-TaskLines($State) {
    $wanted = @{}
    foreach ($sid in $State.sessions.Keys) {
        $s = $State.sessions[$sid]
        if ((Get-Key $s 'thread') -and [int](Get-Key $s 'title_rank') -eq 0 -and [int](Get-Key $s 'task_v') -lt 2) { $wanted["$sid.jsonl"] = $sid }
    }
    if (-not $wanted.Count) { return }
    foreach ($path in @($State.files.Keys)) {
        $sid = $wanted[($path -split '[\\/]')[-1]]
        if (-not $sid -or -not (Test-Path -LiteralPath $path)) { continue }
        $s = $State.sessions[$sid]
        try {
            foreach ($text in [IO.File]::ReadLines($path)) {
                if (-not ($text.Contains('"type":"user"') -or $text.Contains('"type":"queue-operation"'))) { continue }
                try { $e = $text | ConvertFrom-Json -AsHashtable -Depth 100 }
                catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
                if ((Get-Key $e 'type') -notin 'user', 'queue-operation' -or (Get-Key $e 'isMeta')) { continue }
                if (-not ((Get-Key $e 'content') ?? (Get-Key (Get-Key $e 'message') 'content'))) { continue }
                $s['title'] = $null
                $line = Get-TaskLine $e
                if ($line) { Set-SessionTitle $s $line 0 }
                break
            }
            $s['task_v'] = 2
        }
        catch { Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
    }
}

# Which Claude project a session belongs to. A local log names it in the system prompt it keeps; a cloud log carries
# it in its prompts, sometimes as the id only (a wake). Names are remembered by project id, so a session that shows
# only the id gets the name another one showed. Only the name and id are kept.
function Add-ProjectRef($State, $Session, $Entry) {
    if ((Get-Key $Session 'project') -and (Get-Key $Session 'channel')) { return }
    $type = [string](Get-Key $Entry 'type')
    $texts = if ($type -eq 'attachment') { @(Get-Key (Get-Key $Entry 'attachment') 'systemPrompt') }
    elseif ($type -eq 'user' -and -not (Get-Key $Entry 'toolUseResult')) {
        $content = Get-Key (Get-Key $Entry 'message') 'content'
        if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    }
    foreach ($text in @($texts)) {
        if ($text -isnot [string]) { continue }
        $id = $null
        if ($text -match '(?m)^Project: "(?<name>[^"\r\n]{1,80})" \(id: `?(?<id>chan_[A-Za-z0-9]+)') {
            $id = $Matches.id
            $Session['project'] = $Matches.name
            if (-not $State.Contains('projects')) { $State['projects'] = @{} }
            $State.projects[$id] = $Matches.name
        }
        elseif ($text -match '^\s*<wake\s[^>]*>\s*<project id="(?<id>chan_[A-Za-z0-9]+)"') { $id = $Matches.id }
        if ($id) { $Session['channel'] = $id; return }
    }
}

function Get-ProjectOf($State, $Session) {
    $name = Get-Key $Session 'project'
    if ($name) { return $name }
    $id = [string](Get-Key $Session 'channel')
    if ($id) { Get-Key (Get-Key $State 'projects') $id }
}

# The first prompt of a run that a schedule started says so itself.
function Test-ScheduledPrompt($Entry) {
    $content = (Get-Key $Entry 'content') ?? (Get-Key (Get-Key $Entry 'message') 'content')
    $texts = if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    [bool]@($texts | Where-Object { $_ -and $_ -match '^\s*<scheduled-task[\s>]' }).Count
}

# A routine's name as it is published: one line, 80 characters at most. Nothing when there is no name.
function Format-RoutineName([string]$Name) {
    $n = ($Name -replace '\s+', ' ').Trim()
    if ($n.Length -gt 80) { $n = $n.Substring(0, 80).TrimEnd() }
    if ($n) { $n }
}

# A scheduled task on this machine names itself in the tag that opens its first prompt. Only that name is read.
function Get-ScheduledTaskName($Entry) {
    $content = (Get-Key $Entry 'content') ?? (Get-Key (Get-Key $Entry 'message') 'content')
    $texts = if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    foreach ($t in $texts) {
        if ($t -and $t -match '^\s*<scheduled-task\s[^>]*?\bname="(?<name>[^"<>]{1,200})"') { return Format-RoutineName $Matches.name }
    }
}

# config.json "timeline" "routinePrompts": [{"name": "...", "startsWith": "..."}] names a script-run session whose first
# prompt opens with a fixed text that one scheduled script writes. The opening has to be long (40 characters at least),
# so that it cannot match by chance.
function Get-RoutinePromptRules($Settings) {
    foreach ($rule in @(Get-Key $Settings 'routinePrompts')) {
        $name = Format-RoutineName ([string](Get-Key $rule 'name'))
        $opening = [string](Get-Key $rule 'startsWith')
        if ($name -and $opening.Length -ge 40) { @{ name = $name; startsWith = $opening } }
    }
}

# config.json "timeline" "routineAliases": {"old name": "current name"}. Names are compared letter for letter, case too.
function Get-RoutineAliases($Settings) {
    $aliases = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $given = Get-Key $Settings 'routineAliases'
    if ($given -isnot [System.Collections.IDictionary] -and $given -isnot [pscustomobject]) { return , $aliases }
    $pairs = if ($given -is [System.Collections.IDictionary]) { $given.GetEnumerator() | ForEach-Object { @{ k = $_.Key; v = $_.Value } } } else { $given.PSObject.Properties | ForEach-Object { @{ k = $_.Name; v = $_.Value } } }
    foreach ($p in @($pairs)) {
        $old = Format-RoutineName ([string]$p.k); $new = Format-RoutineName ([string]$p.v)
        if ($old -and $new) { $aliases[$old] = $new }
    }
    , $aliases
}

# Names a session from its first prompt, once for each set of rules: a local scheduled task read before names were
# collected, and a script-run session (`sdk-cli`) whose prompt a rule knows. Only the opening of the file is read.
function Update-RoutinePrompts($State, [object[]]$Rules = @()) {
    $version = Get-ShortHash (@(@($Rules) | ForEach-Object { "$($_.name)`n$($_.startsWith)" }) -join "`n`n")
    foreach ($path in @($State.files.Keys)) {
        $f = $State.files[$path]
        if ((Get-Key $f 'routine_rules') -eq $version -or $path -match '[\/]subagents[\/]') { continue }
        $sid = [IO.Path]::GetFileNameWithoutExtension($path)
        $s = $State.sessions[$sid]
        if (-not $s -or (Get-Key $s 'routine')) { continue }
        $script = (Get-Key $s 'entrypoint') -eq 'sdk-cli'
        if (-not $script -and -not (Get-Key $s 'scheduled')) { continue }
        # A stopped WSL distro leaves its files for a later run.
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            foreach ($line in [IO.File]::ReadLines($path)) {
                if (-not ($line.Contains('"type":"user"') -or $line.Contains('"type":"queue-operation"'))) { continue }
                try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
                catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
                $content = (Get-Key $e 'content') ?? (Get-Key (Get-Key $e 'message') 'content')
                if (-not $content -or (Get-Key $e 'isMeta')) { continue }
                $name = Get-ScheduledTaskName $e
                if (-not $name -and $script) {
                    $text = if ($content -is [string]) { $content } else { [string](@($content | ForEach-Object { Get-Key $_ 'text' })[0]) }
                    $rule = @($Rules | Where-Object { $text.StartsWith($_.startsWith, [StringComparison]::Ordinal) })
                    if ($rule.Count -eq 1) { $name = $rule[0].name }
                }
                if ($name) { $s['scheduled'] = $true; $s['routine'] = $name }
                break
            }
            $f['routine_rules'] = $version
        }
        catch { Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
    }
}

# The service titles each run of a cloud routine with a lightning mark and the routine's name. A title without the
# mark (a session someone renamed, say) names nothing.
function Get-RoutineTitle([string]$Title) {
    if ($Title -match "^\s*`u{26A1}`u{FE0F}?\s*(?<name>\S.*)$") { Format-RoutineName $Matches.name }
}

# What the session list says about a session a trigger started: that it was scheduled, and which trigger it was.
function Set-RoutineFacts($Session, $Listed) {
    if (-not (Get-Key $Listed 'routine')) { return }
    $Session['scheduled'] = $true
    $trigger = [string](Get-Key $Listed.item 'trigger_id')
    if ($trigger -match '^trig_[A-Za-z0-9_-]{1,80}$') { $Session['trigger'] = $trigger }
}

# The name of the routine that started each session, by session id (sessions); and by trigger id (triggers), for the runs
# known only from the fire ledger. Every run of one trigger takes the name its latest run is titled with, so a routine that
# was renamed stays one group. A session with no trigger on record has its own title, or the task name its first
# prompt gave. The ledger names what none of those do. $Aliases then turns an older name into the current one.
function Get-RoutineNames($State, $Cloud, $Aliases) {
    $titled = { param($s) if ((Get-Key $s 'scheduled') -and (Get-Key $s 'root') -eq 'cloud') { Get-RoutineTitle ([string](Get-Key $s 'title')) } }
    $byTrigger = @{}; $seenAt = @{}
    foreach ($sid in @($State.sessions.Keys | Sort-Object)) {
        $s = $State.sessions[$sid]
        $trigger = [string](Get-Key $s 'trigger')
        if (-not $trigger) { continue }
        $name = & $titled $s
        $at = [long](Get-Key (Get-Key (Get-Key $State 'cloud') $sid) 'at')
        if ($name -and (-not $byTrigger.Contains($trigger) -or $at -gt $seenAt[$trigger])) { $byTrigger[$trigger] = $name; $seenAt[$trigger] = $at }
    }
    $ledger = @{}; $ledgerRun = @{}
    foreach ($run in @($Cloud.routines)) {
        $ledgerRun[[string]$run.id] = $run
        $trigger = [string](Get-Key $run 'trigger'); $name = Format-RoutineName ([string]$run.name)
        if ($trigger -and $name) { $ledger[$trigger] = $name }
    }
    $names = @{ sessions = @{}; triggers = @{} }
    foreach ($trigger in $ledger.Keys) { $names.triggers[$trigger] = $ledger[$trigger] }
    foreach ($trigger in $byTrigger.Keys) { $names.triggers[$trigger] = $byTrigger[$trigger] }
    foreach ($sid in $State.sessions.Keys) {
        $s = $State.sessions[$sid]
        $run = $ledgerRun[$sid]
        $trigger = [string]((Get-Key $s 'trigger') ?? (Get-Key $run 'trigger'))
        $name = if ($trigger) { $byTrigger[$trigger] }
        if (-not $name) { $name = Format-RoutineName ([string](Get-Key $s 'routine')) }
        if (-not $name) { $name = & $titled $s }
        if (-not $name -and $trigger) { $name = $ledger[$trigger] }
        if (-not $name -and $run) { $name = Format-RoutineName ([string]$run.name) }
        if ($name) { $names.sessions[$sid] = $name }
    }
    if ($Aliases) {
        foreach ($map in $names.sessions, $names.triggers) {
            foreach ($key in @($map.Keys)) { if ($Aliases.ContainsKey($map[$key])) { $map[$key] = $Aliases[$map[$key]] } }
        }
    }
    $names
}

# A prompt, as a mark in the session's time line: which client sent it (only a person's prompt has one) and what kind
# of thing started the turn. Both are the log's own labels; no prompt text is read. Calls take the latest mark before
# them. Keyed by time, so reading an entry twice changes nothing.
function Add-PromptMark($Session, $Entry) {
    if ((Get-Key $Entry 'type') -ne 'user' -or (Get-Key $Entry 'isMeta') -or (Get-Key $Entry 'toolUseResult') -or (Get-Key $Entry 'isSidechain')) { return }
    $origin = [string](Get-Key (Get-Key $Entry 'origin') 'kind')
    $turn = [string](Get-Key $Entry 'turnOrigin')
    $platform = [string](Get-Key $Entry 'clientPlatform')
    if (-not ($origin -or $turn -or $platform -or (Get-Key $Entry 'promptSource'))) { return }
    $at = ConvertTo-Epoch (Get-Key $Entry 'timestamp')
    if ($null -eq $at) { return }
    $trigger = if ($turn) { $turn } else { $origin }
    $client = ''
    if ($trigger -eq 'human' -or (-not $trigger -and $platform)) {
        $entrypoint = [string](Get-Key $Entry 'entrypoint')
        $client = if ($platform) { $platform } elseif ($entrypoint -eq 'cli' -and (Get-Key $Entry 'promptSource') -eq 'typed') { 'terminal' } else { '' }
    }
    if (-not $Session.Contains('marks')) { $Session['marks'] = @{} }
    if ($Session.marks.Count -ge 2000) { return }
    $Session.marks["$at"] = @(($client -replace '[^A-Za-z_-]', ''), ($trigger -replace '[^A-Za-z_-]', ''))
}

# $Ctx is one call's prompt size (see Get-PromptSize) at $At; the row keeps the largest (cx) and the latest (cl, at ct).
function Add-RowTokens($State, [string]$RowKey, [long[]]$Tokens, [int]$Calls, [long]$Ctx = 0, [long]$At = 0) {
    if (-not $State.rows.Contains($RowKey)) { $State.rows[$RowKey] = @{ n = 0; k = @(0, 0, 0, 0, 0); tools = @{}; skills = @() } }
    $r = $State.rows[$RowKey]
    $r.n += $Calls
    $r.k = @(0..4 | ForEach-Object { [long]$r.k[$_] + $Tokens[$_] })
    # Rows saved before context tracking have no cx, cl or ct.
    if ($Ctx -gt 0) {
        if ($Ctx -gt [long](Get-Key $r 'cx')) { $r.cx = $Ctx }
        if ($null -eq (Get-Key $r 'ct') -or $At -ge [long](Get-Key $r 'ct')) { $r.cl = $Ctx; $r.ct = $At }
    }
}

# What one call sent: fresh input plus both cache writes plus cache reads, from Get-UsageTokens (output is not in it).
function Get-PromptSize([long[]]$Tokens) { $Tokens[0] + $Tokens[1] + $Tokens[2] + $Tokens[3] }

# One count of a `usage` object, read as claude-plan-usage-estimator reads it (usage_weights/records.py): a field that
# is missing or null is 0, a fraction is cut off, and a boolean, a text, a negative or anything else that is no number
# throws.
function Get-UsageCount($Object, [string]$Name) {
    $v = Get-Key $Object $Name
    if ($null -eq $v) { return [long]0 }
    if ($v.GetType() -notin [long], [int], [double], [decimal], [single], [bigint], [uint], [ulong], [short], [ushort], [byte], [sbyte]) { throw [ArgumentException]::new("usage: $Name is not a number") }
    if ($v -lt 0) { throw [ArgumentException]::new("usage: $Name is negative") }
    if ($v -is [double] -or $v -is [single] -or $v -is [decimal]) { return [long][Math]::Truncate($v) }
    [long]$v
}

# A `usage` object as counts by name, the estimator's tokens_from_usage: the cache writes split by lifetime where
# `cache_creation` says how, and what the split does not explain (all of it, with no split) under `cache_write`, a key
# that is there only when above zero. Throws on a count Get-UsageCount refuses.
function Get-UsageCounts($Usage) {
    $out = [ordered]@{
        input = Get-UsageCount $Usage 'input_tokens'; output = Get-UsageCount $Usage 'output_tokens'
        cache_read = Get-UsageCount $Usage 'cache_read_input_tokens'; cache_write_5m = [long]0; cache_write_1h = [long]0
    }
    $total = Get-UsageCount $Usage 'cache_creation_input_tokens'
    $cc = Get-Key $Usage 'cache_creation'
    if ($cc -is [System.Collections.IDictionary] -or $cc -is [System.Management.Automation.PSCustomObject]) {
        $out.cache_write_5m = Get-UsageCount $cc 'ephemeral_5m_input_tokens'
        $out.cache_write_1h = Get-UsageCount $cc 'ephemeral_1h_input_tokens'
    }
    $rest = $total - $out.cache_write_5m - $out.cache_write_1h
    if ($rest -gt 0) { $out['cache_write'] = $rest }
    $out
}

# The five counts a row keeps: input, 5-minute cache write, 1-hour cache write, cache read, output. A write of unknown
# lifetime goes with the 5-minute ones, the weight the estimator prices it at.
function Get-UsageTokens($Usage) {
    $c = Get-UsageCounts $Usage
    , [long[]]@($c.input, ($c.cache_write_5m + [long]$c['cache_write']), $c.cache_write_1h, $c.cache_read, $c.output)
}

# A call left out for a count Get-UsageCounts refuses. Only how many is kept; Update-Timeline says it once a run.
function Add-RejectedUsage($State) { $State['usage_rejected'] = [int](Get-Key $State 'usage_rejected') + 1 }

# $Advisors, when given, collects each advisor call this entry added, as @{ model; tokens; key }.
function Add-AssistantEntry($State, $Entry, [string]$FileId, [string]$SessionId, [string]$AgentId, $Source, $Advisors = $null) {
    $msg = Get-Key $Entry 'message'
    $usage = Get-Key $msg 'usage'
    $model = [string](Get-Key $msg 'model')
    if ($null -eq $usage -or -not $model -or $model -eq '<synthetic>') { return }
    $at = ConvertTo-Epoch (Get-Key $Entry 'timestamp')
    if ($null -eq $at) { return }
    $id = [string]((Get-Key $Entry 'requestId') ?? (Get-Key $msg 'id') ?? (Get-Key $Entry 'uuid'))
    if (-not $id) { return }
    # One request is written as one line per content block, each repeating the usage (output grows while it streams),
    # and a forked or resumed session copies lines into a second file. So: counted once, by the file that had it first,
    # and only the growth in output tokens is added afterward.
    $seen = $State.seen[$id]
    # A recount by request (Read-CloudRecount) counts the requests it was given and no other: another one's row can have
    # the same key as one of theirs.
    if (-not $seen -and $State.Contains('recount')) { return }
    # A source that repeats another's request is marked: its own rows no longer add up to all it did (see Update-ServiceGaps).
    if ($seen -and $seen.f -ne $FileId) { if ($Source) { $Source['shared'] = $true }; return }
    # A count that cannot be read leaves out this line's tokens and nothing else. A request not yet on record is not
    # marked as seen, so a later good line of it is counted in full.
    $tokens = $null
    try { $tokens = Get-UsageTokens $usage }
    catch { Add-RejectedUsage $State }
    if ($null -eq $tokens -and -not $seen) { return }
    $iterations = @(Get-Key $usage 'iterations')
    # The advisor calls to take from this line: all of them on first sight, later only those left out before.
    $due = @()
    if (-not $seen) {
        $due = @(if ($iterations.Count) { 0..($iterations.Count - 1) })
        $bucket = $at - ($at % $script:BucketSeconds)
        $effort = [string](Get-Key $Entry 'effort')
        # A call is filed by its prompt size in bands of 50k tokens, so the page can slice tokens by how full the context
        # was (in 100k bands, two of these each) and say what calls at 150k or more used. Rows filed before 2026-12-18 are
        # in 100k bands; the page reads a row's largest size either way, so both kinds of key live side by side.
        $band = [long][Math]::Floor((Get-PromptSize $tokens) / 50000)
        $rowKey = "$bucket|$SessionId|$AgentId|$model|$effort|$band"
        Add-RowTokens $State $rowKey $tokens 1 (Get-PromptSize $tokens) $at
        $seen = @{ f = $FileId; k = $rowKey; o = $tokens[4]; t = '' }
        $State.seen[$id] = $seen
    }
    else {
        $due = @(Get-Key $seen 'a' | Where-Object { $null -ne $_ })
        if ($null -ne $tokens -and $tokens[4] -gt $seen.o -and $State.rows.Contains($seen.k)) {
            Add-RowTokens $State $seen.k ([long[]]@(0, 0, 0, 0, ($tokens[4] - $seen.o))) 0
            $seen.o = $tokens[4]
        }
    }
    # Advisor calls ride inside the request's usage with their own model. One with a bad count is noted on the request
    # (`a`, its place in the list), so a later good line still counts it.
    $late = @(foreach ($i in $due) {
            $it = if ($i -lt $iterations.Count) { $iterations[$i] }
            if ($null -eq $it -or (Get-Key $it 'type') -ne 'advisor_message') { continue }
            $am = [string](Get-Key $it 'model')
            if (-not $am) { continue }
            try { $used = Get-UsageTokens $it }
            catch { Add-RejectedUsage $State; $i; continue }
            $advisorKey = "$(([string]$seen.k).Split('|')[0])|$SessionId|$AgentId|$am|advisor"
            Add-RowTokens $State $advisorKey $used 1
            if ($null -ne $Advisors) { $Advisors.Add(@{ model = $am; tokens = $used; key = $advisorKey }) }
        })
    if ($late.Count) { $seen['a'] = $late } elseif ($seen.Contains('a')) { $seen.Remove('a') }
    if ($State.rows.Contains($seen.k)) {
        $row = $State.rows[$seen.k]
        $skill = [string](Get-Key $Entry 'attributionSkill')
        if ($skill -and @($row.skills) -notcontains $skill -and @($row.skills).Count -lt 5) { $row.skills = @($row.skills) + $skill }
        $tools = $row.tools
        foreach ($block in @(Get-Key $msg 'content')) {
            if ((Get-Key $block 'type') -ne 'tool_use') { continue }
            $name = [string](Get-Key $block 'name')
            if (-not $name) { continue }
            # A line can be read more than once: a cloud log is read again from its last saved page, most often its
            # start, each time the session has done something (found 2026-12-30: cloud rows held 5.3 tool calls a request,
            # local ones 1.2). So each tool call is counted once, by the end of its id, kept on the request (`t`). A
            # request on record from before that has no `t`: its tools were counted when it was first read.
            $call = [string](Get-Key $block 'id')
            if ($call) {
                if (-not $seen.Contains('t')) { continue }
                $call = $call.Substring([Math]::Max(0, $call.Length - 6)) + ','
                if (([string]$seen.t).Contains($call, [StringComparison]::Ordinal)) { continue }
                $seen.t = "$($seen.t)$call"
            }
            $tools[$name] = 1 + [int]$tools[$name]
        }
    }
}

# The record of one file being read: how far it has been read, and when it was last written.
function Get-FileRecord($State, [string]$Path) {
    $f = $State.files[$Path]
    if (-not $f) {
        $State.next_file++
        $f = @{ id = "$($State.next_file)"; off = 0; first = $false; at = 0; facts = 4 }
        $State.files[$Path] = $f
    }
    $f
}

# What was appended to a file since last time, whole lines only: @{ text; start } ($start is where it began), or $null.
function Read-NewText($f, [string]$Path) {
    $f.at = [datetimeoffset]::new([IO.File]::GetLastWriteTimeUtc($Path)).ToUnixTimeSeconds()
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
    try {
        if ($stream.Length -lt $f.off) { $f.off = 0 }   # rewritten file; seen request ids keep counts from doubling
        if ($stream.Length -eq $f.off) { return }
        $null = $stream.Seek($f.off, 'Begin')
        $bytes = [byte[]]::new($stream.Length - $f.off)
        $read = 0
        while ($read -lt $bytes.Length) {
            $n = $stream.Read($bytes, $read, $bytes.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
    }
    finally { $stream.Dispose() }
    $end = if ($read) { [Array]::LastIndexOf($bytes, [byte]10, $read - 1) } else { -1 }
    if ($end -lt 0) { return }
    $text = [Text.Encoding]::UTF8.GetString($bytes, 0, $end + 1)
    $start = $f.off
    $f.off += $end + 1
    @{ text = $text; start = $start }
}

# Reads what was appended to one transcript since last time (whole lines only) into the state.
function Update-FromTranscript {
    param($State, [string]$Path, [string]$Root)
    $f = Get-FileRecord $State $Path
    $new = Read-NewText $f $Path
    if (-not $new) { return }
    $text = $new.text

    $agentId = ''
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    if ($name -like 'agent-*' -and $Path -match '[\\/]subagents[\\/]') { $agentId = $name.Substring(6) }

    foreach ($line in $text.Split("`n", [StringSplitOptions]::RemoveEmptyEntries)) {
        # Cheap substring tests first: most bytes are tool results that never need parsing.
        $assistant = $line.Contains('"type":"assistant"') -and $line.Contains('"usage"')
        $meta = $line.Contains('"type":"custom-title"') -or $line.Contains('"type":"ai-title"') -or
            $line.Contains('"type":"agent-name"') -or $line.Contains('"type":"pr-link"') -or $line.Contains('"type":"bridge-session"')
        $prompt = -not $f.first -and ($line.Contains('"type":"user"') -or $line.Contains('"type":"queue-operation"'))
        $mark = -not $agentId -and $line.Contains('"type":"user"') -and ($line.Contains('"promptSource"') -or $line.Contains('"turnOrigin"') -or $line.Contains('"clientPlatform"'))
        $snapshot = -not $agentId -and (($line.Contains('"prompt_snapshot"') -and $line.Contains('Project: ')) -or
            ($line.Contains('"type":"user"') -and ($line.Contains('Project: ') -or $line.Contains('<project id='))))
        $guide = -not $agentId -and (Test-GuidanceLine $line)
        if (-not ($assistant -or $meta -or $prompt -or $snapshot -or $mark -or $guide)) { continue }
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
        catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
        $sid = [string](Get-Key $e 'sessionId')
        if ($sid) { Add-TranscriptEntry -State $State -Entry $e -Source $f -SessionId $sid -AgentId $agentId -Root $Root -MetaPath ([IO.Path]::ChangeExtension($Path, '.meta.json')) }
    }
}

# One parsed transcript entry. $Source is the record of where it came from: its id (a request is counted by the one
# source that had it first) and whether the opening prompt has been seen.
function Add-TranscriptEntry {
    param($State, $Entry, $Source, [string]$SessionId, [string]$AgentId, [string]$Root, [string]$MetaPath)
    $e = $Entry
    $s = Get-SessionRecord $State $SessionId
    if (-not $AgentId -and -not (Get-Key $e 'isSidechain')) { Add-GuidanceEntry $s $e }
    switch ([string](Get-Key $e 'type')) {
        'attachment' { if (-not $AgentId) { Add-ProjectRef $State $s $e } }
        'custom-title' { Set-SessionTitle $s (Get-Key $e 'customTitle') 4 }
        'ai-title' { Set-SessionTitle $s (Get-Key $e 'aiTitle') 3 }
        'agent-name' { if (-not $AgentId) { Set-SessionTitle $s (Get-Key $e 'agentName') 2 } }
        # The cloud's own id for a session that runs here, so it is not read twice.
        'bridge-session' { $s.remote = $true; $s.bridge = [string](Get-Key $e 'bridgeSessionId') }
        'pr-link' {
            $pr = "$(Get-Key $e 'prRepository')#$(Get-Key $e 'prNumber')"
            if ($s.prs -notcontains $pr -and @($s.prs).Count -lt 12) { $s.prs = @($s.prs) + $pr }
        }
        { $_ -in 'user', 'queue-operation' } {
            if (-not $AgentId) { Add-PromptMark $s $e; Add-ProjectRef $State $s $e }
            $has = (Get-Key $e 'content') ?? (Get-Key (Get-Key $e 'message') 'content')
            if (-not $Source.first -and -not $AgentId -and $has -and -not (Get-Key $e 'isMeta')) {
                $Source.first = $true
                if (Test-ScheduledPrompt $e) { $s['scheduled'] = $true; $task = Get-ScheduledTaskName $e; if ($task) { $s['routine'] = $task } }
                if (Test-ThreadPrompt $e) {
                    $s.thread = $true
                    $line = Get-TaskLine $e
                    if ($line) { Set-SessionTitle $s $line 0 }
                }
            }
        }
        'assistant' {
            if (-not $s.entrypoint) { $s.entrypoint = [string](Get-Key $e 'entrypoint') }
            if (-not $s.repo) { $s.repo = Get-RepoName (Get-Key $e 'cwd') }
            if ($null -eq (Get-Key $s 'temp') -and (Get-Key $e 'cwd')) { $s['temp'] = Test-TempCwd ([string](Get-Key $e 'cwd')) }
            $branch = [string](Get-Key $e 'gitBranch')
            if ($branch -and $branch -ne 'HEAD') { $s.branch = $branch }
            $s.root = $Root
            if ($AgentId -and -not $State.agents.Contains($AgentId)) {
                $agent = @{ type = [string](Get-Key $e 'attributionAgent'); desc = $null }
                if ($MetaPath -and (Test-Path -LiteralPath $MetaPath)) {
                    try {
                        $m = Get-Content -Raw -LiteralPath $MetaPath | ConvertFrom-Json -AsHashtable
                        if ($m.agentType) { $agent.type = [string]$m.agentType }
                        $agent.desc = [string](Get-Key $m 'description')
                    }
                    catch { Write-Verbose 'skipped an unreadable agent meta file' }
                }
                $State.agents[$AgentId] = $agent
            }
            # A thread that names itself says best what it is doing.
            foreach ($block in @(Get-Key (Get-Key $e 'message') 'content')) {
                if (([string](Get-Key $block 'name')) -like 'mcp__*__rename_thread') {
                    Set-SessionTitle $s (Get-Key (Get-Key $block 'input') 'title') 5
                }
            }
            Add-AssistantEntry $State $e $Source.id $SessionId $AgentId $Source
        }
    }
}

# ---------- experiments ----------
# A script run that keeps no transcript (`claude -p --no-session-persistence`, or one resumed from a scratch copy) leaves
# nothing under projects/, but one that saves its `--output-format stream-json --verbose` output says what it used. The
# folders holding such files are named in config.json "timeline" "experiments", and each name is one piece of work.

# A folder inside WSL as @{ running; found = @(its path there, its Windows path) }. Never boots WSL.
function Resolve-WslFolder([string]$Dir) {
    if (-not $IsWindows -or -not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) { return @{ running = $true; found = @() } }
    $running = ((wsl.exe --list --running --quiet 2>$null) -join '') -replace "`0", ''
    if (-not $running.Trim()) { return @{ running = $false; found = @() } }
    # The folder is an argument of the script, never part of its text. It is read from the home folder, so `~/` is dropped
    # here: PowerShell would otherwise turn it into the Windows home.
    $from = $Dir -replace '^~/', ''
    @{ running = $true; found = @(wsl.exe -e sh -c 'cd && cd -- "$1" 2>/dev/null && pwd && wslpath -w .' sh $from 2>$null) }
}

# config.json "timeline" "experiments": [{"name": "...", "path": "<folder>"} or {"name": "...", "wsl": "<folder in WSL>"}],
# as roots to read. A folder that is gone is left out; a stopped WSL distro leaves its folder for a later run.
function Get-ExperimentRoots {
    param($Settings, [scriptblock]$ResolveWsl = { param($Dir) Resolve-WslFolder $Dir })
    foreach ($entry in @(Get-Key $Settings 'experiments')) {
        if ($null -eq $entry) { continue }
        $name = ([string](Get-Key $entry 'name') -replace '\s+', ' ').Trim()
        if ($name.Length -gt 80) { $name = $name.Substring(0, 80) }
        $path = [string](Get-Key $entry 'path'); $wsl = [string](Get-Key $entry 'wsl')
        if (-not $name -or [bool]$path -eq [bool]$wsl) { Write-Warning 'timeline: an "experiments" entry needs a name and either "path" or "wsl"'; continue }
        if ($path) {
            if (Test-Path -LiteralPath $path -PathType Container) {
                @{ name = 'experiments'; experiment = $name; place = $(if ($IsWindows) { 'windows' } else { 'linux' }); path = (Resolve-Path -LiteralPath $path).ProviderPath; ok = $true }
            }
            continue
        }
        $at = & $ResolveWsl $wsl
        if (-not $at.running) { @{ name = 'experiments'; experiment = $name; place = 'wsl'; path = $null; ok = $false } }
        elseif (@($at.found).Count -eq 2) { @{ name = 'experiments'; experiment = $name; place = 'wsl'; distro_path = [string]$at.found[0]; path = [string]$at.found[1]; ok = $true } }
    }
}

function Get-ModelName([string]$Model) { $Model -replace '\[.*\]$', '' -replace '-\d{8}$', '' }

# Reads what was appended to one saved stream since last time. Each call is counted as it appears; the result line that
# closes a run then adds what the calls' own figures leave out (output tokens are a placeholder there, and a helper
# model's calls are not listed), from its `model_usage_since_last_result`. `modelUsage` is never used: on a resumed
# session it can hold the whole original session again. Only a run on the plan's login counts (apiKeySource "none"), and
# a call a transcript already holds is not counted twice.
function Update-FromStream {
    param($State, [string]$Path, [string]$Name, [string]$Place)
    $f = Get-FileRecord $State $Path
    $new = Read-NewText $f $Path
    if (-not $new) { return }
    # Read from the start (new, or rewritten): nothing known about an earlier read applies.
    if ($new.start -eq 0) { $f.Remove('plan'); $f.Remove('run') }
    $key = 'experiment-' + (Get-ShortHash $Name).ToLowerInvariant()
    $keep = {
        $s = Get-SessionRecord $State $key
        $s.title = $Name; $s.title_rank = 4; $s.entrypoint = 'sdk-cli'; $s.root = $Place; $s['experiment'] = $true
    }
    foreach ($line in $new.text.Split("`n", [StringSplitOptions]::RemoveEmptyEntries)) {
        if (-not ($line.Contains('"type":"assistant"') -or $line.Contains('"type":"result"') -or $line.Contains('"subtype":"init"'))) { continue }
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
        catch { Write-Verbose 'skipped an unreadable stream line'; continue }
        # A transcript line names its session `sessionId`; only a stream says `session_id`.
        if ($e -isnot [System.Collections.IDictionary] -or -not (Get-Key $e 'session_id')) { continue }
        $type = [string](Get-Key $e 'type')
        if ($type -eq 'system' -and (Get-Key $e 'subtype') -eq 'init') {
            $f['plan'] = (Get-Key $e 'apiKeySource') -eq 'none' -and (Get-Key $e 'served_by_anthropic') -ne $false
            continue
        }
        if (-not (Get-Key $f 'plan')) { continue }
        if (-not (Get-Key $f 'run')) { $f['run'] = @{ used = @{}; rows = @{}; other = $false } }
        $run = $f['run']
        if ($type -eq 'assistant') {
            $msg = Get-Key $e 'message'
            $id = [string]((Get-Key $e 'request_id') ?? (Get-Key $msg 'id'))
            if (-not $id) { continue }
            $seen = $State.seen[$id]
            if ($seen -and $seen.f -ne $f.id) { $run.other = $true; continue }
            $first = -not $seen
            $before = if ($seen) { [long]$seen.o } else { 0 }
            $when = (Get-Key $e 'timestamp') ?? (Get-Key $e 'written_at')
            $advisors = [Collections.Generic.List[object]]::new()
            Add-AssistantEntry $State @{ message = $msg; timestamp = $when; requestId = $id } $f.id $key '' $null $advisors
            $seen = $State.seen[$id]
            if (-not $seen) { continue }
            & $keep
            $model = Get-ModelName ([string](Get-Key $msg 'model'))
            if (-not $run.used.Contains($model)) { $run.used[$model] = @(0, 0, 0, 0, 0) }
            # A first sight that was added has counts that read; a later line adds only the growth in output.
            $add = if ($first) { Get-UsageTokens (Get-Key $msg 'usage') } else { [long[]]@(0, 0, 0, 0, ([long]$seen.o - $before)) }
            $run.used[$model] = @(0..4 | ForEach-Object { [long]$run.used[$model][$_] + $add[$_] })
            $run.rows[$model] = $seen.k
            # An advisor call has a row of its own (see Add-AssistantEntry), so the result must not add it again.
            foreach ($a in $advisors) {
                $advisor = Get-ModelName $a.model
                if (-not $run.used.Contains($advisor)) { $run.used[$advisor] = @(0, 0, 0, 0, 0) }
                $run.used[$advisor] = @(0..4 | ForEach-Object { [long]$run.used[$advisor][$_] + $a.tokens[$_] })
                $run.rows[$advisor] = $a.key
            }
        }
        elseif ($type -eq 'result') {
            $uuid = [string](Get-Key $e 'uuid')
            $at = ConvertTo-Epoch ((Get-Key $e 'written_at') ?? (Get-Key $e 'timestamp'))
            # A result read before (a copied or rewritten file) adds nothing, nor does a run a transcript already holds.
            if ($uuid -and -not $State.seen[$uuid] -and -not $run.other) {
                $totals = @{}
                $since = Get-Key $e 'model_usage_since_last_result'
                foreach ($m in @(if ($since) { $since.Keys })) {
                    $u = $since[$m]; $model = Get-ModelName $m
                    if (-not $totals.Contains($model)) { $totals[$model] = [long[]]::new(6) }
                    $kinds = 'inputTokens', 'cacheCreationEphemeral5mInputTokens', 'cacheCreationEphemeral1hInputTokens', 'cacheReadInputTokens', 'outputTokens', 'cacheCreationInputTokens'
                    for ($i = 0; $i -lt 6; $i++) { $totals[$model][$i] += [long](Get-Key $u $kinds[$i]) }
                }
                $filed = $null
                foreach ($model in $totals.Keys) {
                    $t = $totals[$model]
                    $have = if ($run.used.Contains($model)) { [long[]]@($run.used[$model]) } else { [long[]]::new(5) }
                    $rest = [long[]]@(0..4 | ForEach-Object { [Math]::Max([long]0, $t[$_] - $have[$_]) })
                    # With only the sum of the cache writes, what the calls do not show of it is taken as 5-minute writes.
                    if (-not ($t[1] + $t[2])) { $rest[1] = [Math]::Max([long]0, $t[5] - $have[1] - $have[2]); $rest[2] = 0 }
                    if (-not ($rest | Measure-Object -Sum).Sum) { continue }
                    if ($run.rows.Contains($model) -and $State.rows.Contains($run.rows[$model])) {
                        $filed = $run.rows[$model]
                        Add-RowTokens $State $filed $rest 0
                    }
                    elseif ($null -ne $at) {
                        $filed = "$($at - ($at % $script:BucketSeconds))|$key||$model||0"
                        Add-RowTokens $State $filed $rest 1
                        & $keep
                    }
                }
                if ($filed) { $State.seen[$uuid] = @{ f = $f.id; k = $filed; o = 0 } }
            }
            $f.Remove('run')
        }
    }
}

# ---------- eval runs ----------
# skills-evals' harness (harness/run_eval.py) runs each agent, judge and guard of a trial as its own `claude -p` and
# keeps no session log of them: a run billed to the plan moves the meter with nothing under projects/ and nothing in the
# log of the session that started it. What it keeps is one summary.json per trial ("Run metadata and usage", schema 1):
# how the run was billed, the session it ran in, each role's tokens by model, and when each call started and ended.
# config.json "timeline" "evalRuns" names where those are: the results branch, read from a bare clone kept beside the
# state (a free read of a public repository), and folders of results on this machine. Nothing here asks a model.
#
# Counted: a summary whose run says billing "subscription" and whose usage is one trial's (scope "trial"; an arm's
# aggregate repeats its trials'). Each role's tokens go to the five minutes its calls ended in, under the session the
# run names, as that role's own line (an agent entry marked `harness`), so the session's routine, project and title are
# the run's. A run that names no session is a piece of work of its own, named by its run id.
#
# Never twice. A summary is known by its run id and its text: the same one counts once wherever it sits (a copy under
# another root, the file moved, two files that changed places). A file also stands at one place among its run's files
# (its path below the folder the run is named by, the same under any root), and a place holds one summary: a later
# version of it there, under any root, takes the earlier one's place. A count is taken back only on its own run's word:
# the summary written again, or written so that it is no plan-billed trial (billed otherwise, an aggregate), and then
# only when no other file still holds that summary. A file that is deleted, that can no longer be read as a summary
# (cut off, too large), or that another run has since written over leaves the earlier run's count as it was: that run
# still happened. A call from before the daily files begin is never filed: its week is sealed, and sealed weeks are
# never made again.

$script:EvalRole = '^[a-z][a-z0-9_-]{0,23}\z'
$script:EvalRunId = '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'
$script:EvalSession = '^cse_[A-Za-z0-9]{8,80}\z'
$script:EvalModel = '^[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,79}\z'
# What a run tested and how, in the summary's own words: a skill's name (with its bundle, where it gives one) or a
# guidance section's id, and the arm's name.
$script:EvalTarget = '^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}\z'
$script:EvalArm = '^[A-Za-z0-9][A-Za-z0-9._-]{0,47}\z'
# The form rows are filed in. 2: a row's agent entry says what its run tested and in which arm, and a row keeps the
# dollars its summary records beside its tokens. 3: an agent entry also says which named source filed its run (`feed`,
# the name the source had then). 4: it says which source filed it by the source's key (`src`, whatever its name is or
# becomes), and the name is looked up when the account export is made (docs/ports/account-export.md): a run read before
# its source was given a name was left out of every feed for good in form 3. A summary filed in an earlier form is filed
# again as it is read (Add-EvalSummary), and every source is read once more for that (Update-EvalRuns).
$script:EvalForm = 4
# The most dollars one role of one trial is taken to have cost: a figure beyond it is no cost of a call.
$script:EvalMaxDollars = 10000.0
# The harness writes three roles, at most 32 calls and under 64 KiB a summary (its USAGE_ROLES, USAGE_MAX_CALLS and
# ingest cap). A file far beyond that is not one of its summaries and is left out whole, so no one file can fill the
# document with names or rows.
$script:EvalMaxBytes = 256KB
$script:EvalMaxRoles = 8
$script:EvalMaxModels = 8
$script:EvalMaxCalls = 64
$script:EvalMaxRows = 200

# config.json "timeline" "evalRuns": [{"repo": "https://...", "branch": "<branch>"}, {"path": "<folder>"} or
# {"wsl": "<folder in WSL>"}], as sources to read. A repository is read over https only, from a clone in $ConfigDir that
# is fetched at most every "everyMinutes" (15). A folder that is gone is left out; a stopped WSL distro leaves its
# folder for a later run.
# An entry may also have a "name", a slug of 32 characters at most (`^[a-z][a-z0-9-]{0,31}$`) that no other entry has,
# kept on its root as `feed_name`. It names the source in the account export (usage-hourly.json, Export-UsageHourly);
# a source without one is read all the same and is not exported. A name that is not a slug is left out with a warning.
function Get-EvalRunRoots {
    param($Settings, [string]$ConfigDir, [scriptblock]$ResolveWsl = { param($Dir) Resolve-WslFolder $Dir })
    $read = 0; $named = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $name = {
        param($Entry, $Root)
        $given = Get-Key $Entry 'name'
        if ($null -ne $given) {
            if ($given -is [string] -and $given -cmatch '^[a-z][a-z0-9-]{0,31}\z' -and $named.Add($given)) { $Root['feed_name'] = $given }
            else { Write-Warning 'timeline: an "evalRuns" "name" must be a slug (lowercase letters, digits and hyphens, from a letter, 32 characters at most) that no other entry has; it is left out' }
        }
        $Root
    }
    foreach ($entry in @(Get-Key $Settings 'evalRuns')) {
        if ($null -eq $entry) { continue }
        if (++$read -gt 8) { Write-Warning 'timeline: only the first 8 "evalRuns" entries are read'; break }
        $repo = [string](Get-Key $entry 'repo'); $path = [string](Get-Key $entry 'path'); $wsl = [string](Get-Key $entry 'wsl')
        if (@($repo, $path, $wsl | Where-Object { $_ }).Count -ne 1) { Write-Warning 'timeline: an "evalRuns" entry needs one of "repo" (with "branch"), "path" or "wsl"'; continue }
        if ($repo) {
            $branch = [string](Get-Key $entry 'branch')
            # Both become arguments of git: nothing that could be read as an option, another transport or a path.
            if ($repo -cnotmatch '^https://[A-Za-z0-9][A-Za-z0-9._~/-]{0,300}\z' -or $branch -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._/-]{0,120}\z' -or $branch.Contains('..')) {
                Write-Warning 'timeline: an "evalRuns" repository needs an https address and a "branch"'; continue
            }
            $every = 0
            if (-not [int]::TryParse([string](Get-Key $entry 'everyMinutes'), [ref]$every) -or $every -lt 1) { $every = 15 }
            $key = (Get-ShortHash "$repo|$branch").ToLowerInvariant()
            & $name $entry @{ name = 'eval runs'; kind = 'git'; key = $key; repo = $repo; branch = $branch; clone = (Join-Path $ConfigDir "eval-runs-$key.git"); every = [Math]::Min($every, 1440); ok = $true }
            continue
        }
        if ($path) {
            if (Test-Path -LiteralPath $path -PathType Container) {
                $full = (Resolve-Path -LiteralPath $path).ProviderPath
                & $name $entry @{ name = 'eval runs'; kind = 'folder'; key = (Get-ShortHash $full).ToLowerInvariant(); place = $(if ($IsWindows) { 'windows' } else { 'linux' }); path = $full; ok = $true }
            }
            continue
        }
        $at = & $ResolveWsl $wsl
        $key = (Get-ShortHash "wsl|$wsl").ToLowerInvariant()
        if (-not $at.running) { & $name $entry @{ name = 'eval runs'; kind = 'folder'; key = $key; place = 'wsl'; path = $null; ok = $false } }
        elseif (@($at.found).Count -eq 2) { & $name $entry @{ name = 'eval runs'; kind = 'folder'; key = $key; place = 'wsl'; distro_path = [string]$at.found[0]; path = [string]$at.found[1]; ok = $true } }
    }
}

# A count as a summary gives it: a whole number from 0 to 1e12, 0 when absent, $null when it is anything else.
function Get-EvalCount($Value) {
    if ($null -eq $Value) { return 0L }
    if ($Value -is [bool] -or $Value -is [string] -or $Value -is [datetime]) { return $null }
    $d = 0.0
    try { $d = [double]$Value } catch { return $null }
    if ([double]::IsNaN($d) -or $d -lt 0 -or $d -gt 1e12 -or $d -ne [Math]::Floor($d)) { return $null }
    [long]$d
}

# Dollars as a summary gives them: a number from 0 up to what one role can cost, $null when absent or anything else.
function Get-EvalDollars($Value) {
    # A number, as JSON has one.
    if ($Value -isnot [ValueType] -or $Value -is [bool] -or $Value -is [datetime] -or $Value -is [char]) { return $null }
    $d = 0.0
    try { $d = [double]$Value } catch { return $null }
    if ([double]::IsNaN($d) -or $d -lt 0 -or $d -gt $script:EvalMaxDollars) { return $null }
    $d
}

# $Total shared among parts by weight, in whole numbers that add up to it.
function Split-EvalCount([long]$Total, [long[]]$Weights) {
    $sum = 0L
    foreach ($w in $Weights) { $sum += $w }
    $out = [long[]]::new($Weights.Count); $run = 0L; $given = 0L
    for ($i = 0; $i -lt $Weights.Count; $i++) {
        $run += $Weights[$i]
        $upto = if ($i -eq $Weights.Count - 1) { $Total } else { [long][Math]::Floor([decimal]$Total * $run / $sum) }
        $out[$i] = $upto - $given; $given = $upto
    }
    , $out
}

# One role's tokens by model, each as input, 5-minute write, 1-hour write, cache read, output; $null when a figure is
# not a count or a name is not a model's. A model gives its cache writes as one sum and the role gives the two kinds for
# the role as a whole. Measured 2026-12-08 over 11,117 role blocks of plan-billed trials: the role's two kinds were
# never both above zero; with several models they added up either to all the models' writes or to exactly one model's.
# So: when they are one model's sum, they are that model's and the others' writes are taken as 5-minute ones (as
# Update-FromStream does where a kind is not given); otherwise the 1-hour writes go to the models with most writes first.
# The names in a summary are data: a dictionary's own Keys and Count are asked for as methods throughout, since a key
# named "Keys" or "Count" would answer for the property.
function Get-EvalRoleTokens($Block) {
    $use = [ordered]@{}; $writes = @{}; $total = 0L
    $models = Get-Key $Block 'models'
    foreach ($name in @($models.get_Keys() | Sort-Object)) {
        $u = $models[$name]
        if ([string]$name -cnotmatch $script:EvalModel -or $u -isnot [Collections.IDictionary]) { return $null }
        $in = Get-EvalCount (Get-Key $u 'input_tokens'); $w = Get-EvalCount (Get-Key $u 'cache_creation_input_tokens')
        $back = Get-EvalCount (Get-Key $u 'cache_read_input_tokens'); $out = Get-EvalCount (Get-Key $u 'output_tokens')
        if ($null -eq $in -or $null -eq $w -or $null -eq $back -or $null -eq $out) { return $null }
        $model = Get-ModelName ([string]$name)
        if (-not $use.Contains($model)) { $use[$model] = [long[]]::new(5); $writes[$model] = 0L }
        $use[$model][0] += $in; $use[$model][3] += $back; $use[$model][4] += $out
        $writes[$model] += $w; $total += $w
    }
    $kinds = Get-Key $Block 'cache_creation'
    $five = Get-EvalCount (Get-Key $kinds 'ephemeral_5m_input_tokens'); $hour = Get-EvalCount (Get-Key $kinds 'ephemeral_1h_input_tokens')
    if ($kinds -isnot [Collections.IDictionary] -or $null -eq $five -or $null -eq $hour) { $five = $total; $hour = 0L }
    $order = @($use.get_Keys() | Sort-Object @{ e = { $writes[$_] }; Descending = $true }, @{ e = { $_ } })
    $one = if ($five + $hour -lt $total) { $order | Where-Object { $writes[$_] -eq $five + $hour } | Select-Object -First 1 }
    $left = $hour
    foreach ($model in $order) {
        $w = [long]$writes[$model]
        $h = if ($one) { if ($model -eq $one) { [Math]::Min($w, $hour) } else { 0L } } else { [Math]::Min($w, $left) }
        $left -= $h
        $use[$model][1] = $w - $h; $use[$model][2] = $h
    }
    $use
}

# A time as a summary gives it. The harness writes UTC with a "Z"; one that names no zone is read as UTC too, never as
# this machine's own time.
function ConvertTo-EvalEpoch($Value) {
    if ($Value -is [datetime] -and $Value.Kind -eq [DateTimeKind]::Unspecified) { $Value = [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
    ConvertTo-Epoch $Value
}

# One summary as what it adds: @{ run; session; location; subject; target; arm; latest; rows = @(@{ bucket; role;
# model; effort; n; k; usd }) }. $null unless it is one trial of a run billed to the plan. `subject` is `skill` or
# `guidance` and `target` that skill's name or that section's id, as the summary's own `skill`, or `subject` and
# `section`, give them; `arm` is its `arm`. Each is empty where the summary does not say or says it in no form a name
# has: the calls count all the same. A role's tokens are shared among its calls by how long each ran and filed at each
# call's end (the trial's end where no call says when). The calls counted are the turns the role reports: each model
# beside the one with most tokens is given one, and that one the rest. `usd` is what the summary says those calls
# cost; a role with a cost and no token counts is one row under no model (an empty name), with no tokens.
function ConvertFrom-EvalSummary {
    param([string]$Text)
    # Cheap test first: a summary billed to an API key need not be parsed.
    if ($Text -notmatch '"billing"\s*:\s*"subscription"') { return }
    try { $s = $Text | ConvertFrom-Json -AsHashtable -Depth 64 }
    catch { Write-Verbose 'skipped an unreadable run summary'; return }
    $about = Get-Key $s 'run'; $m = Get-Key (Get-Key $s 'usage') 'measured'
    if ($about -isnot [Collections.IDictionary] -or $m -isnot [Collections.IDictionary]) { return }
    # A name is a string: a number, a list or an object in its place is not turned into one. Each is read from the
    # dictionary itself, since what a function returns has a list of one item unwrapped into that item. How the run
    # was billed and what the summary covers are read so too: a list that holds the word is not the word.
    if ($about['billing'] -isnot [string] -or $about['billing'] -cne 'subscription' -or $m['scope'] -isnot [string] -or $m['scope'] -cne 'trial') { return }
    $id = $about['id']
    if ($id -isnot [string] -or $id -cnotmatch $script:EvalRunId) { return }
    $sid = $about['session_id']
    if ($sid -isnot [string] -or $sid -cnotmatch $script:EvalSession) { $sid = $null }
    $harness = Get-Key $s 'harness'
    $effort = if ($harness -is [Collections.IDictionary]) { $harness['effort'] }
    # `advisor` in that field of a row is the collector's own mark for an advisor's call, never a run's effort.
    if ($effort -isnot [string] -or $effort -cnotmatch '^[a-z]{1,12}\z' -or $effort -ceq 'advisor') { $effort = '' }
    $place = $about['location']
    if ($place -isnot [string]) { $place = '' }
    # What was tested: a guidance section where the summary says its subject is the guidance, else a skill.
    $subject = ''; $target = ''
    if ($s['subject'] -is [string] -and $s['subject'] -ceq 'guidance') {
        if ($s['section'] -is [string] -and $s['section'] -cmatch $script:EvalTarget) { $subject = 'guidance'; $target = $s['section'] }
    }
    elseif ($s['skill'] -is [string] -and $s['skill'] -cmatch $script:EvalTarget) { $subject = 'skill'; $target = $s['skill'] }
    $arm = $s['arm']
    if ($arm -isnot [string] -or $arm -cnotmatch $script:EvalArm) { $arm = '' }
    # When each role's calls ended, and how long each ran.
    $spans = @{}; $seen = 0
    foreach ($c in @(Get-Key $m 'calls')) {
        if ($c -isnot [Collections.IDictionary]) { continue }
        if (++$seen -gt $script:EvalMaxCalls) { return }
        $role = $c['role']
        $at = ConvertTo-EvalEpoch ((Get-Key $c 'ended_at') ?? (Get-Key $c 'started_at'))
        if ($role -isnot [string] -or $role -cnotmatch $script:EvalRole -or $null -eq $at) { continue }
        if (-not $spans.Contains($role)) { $spans[$role] = [Collections.Generic.List[object]]::new() }
        $spans[$role].Add(@([long]$at, [Math]::Max(1L, [long]((Get-EvalCount (Get-Key $c 'duration_ms')) ?? 0))))
    }
    $end = ConvertTo-EvalEpoch ((Get-Key $m 'ended_at') ?? (Get-Key (Get-Key $s 'usage') 'ended_at'))
    $rows = [ordered]@{}; $latest = $null; $roles = 0
    foreach ($role in @($m.get_Keys() | Sort-Object)) {
        $block = $m[$role]
        if ([string]$role -cnotmatch $script:EvalRole -or $block -isnot [Collections.IDictionary]) { continue }
        $models = Get-Key $block 'models'
        $named = $models -is [Collections.IDictionary] -and $models.get_Count()
        if ($named -and (++$roles -gt $script:EvalMaxRoles -or $models.get_Count() -gt $script:EvalMaxModels)) { return }
        $use = if ($named) { Get-EvalRoleTokens $block }
        # What each model's calls cost in dollars, where the summary says: kept beside the tokens, and what the calls
        # are priced from where the weight table has no weights for the model (ConvertTo-TimelineDocument).
        # A cost is read from the dictionary itself, like a name: a list that holds one number is not a number.
        $cost = @{}
        if ($use) {
            foreach ($name in @($models.get_Keys())) {
                $d = Get-EvalDollars ($models[$name]['cost_usd'])
                if ($d) { $model = Get-ModelName ([string]$name); $cost[$model] = [double]$cost[$model] + $d }
            }
        }
        else {
            # No token counts: none were kept (a result without them, a summary from before they were), or one is not
            # a count. The role's calls are then known only by what they cost, and stand under no model. With no cost
            # either there is nothing to count them by, and they are left out (skills-evals' own estimate does the same).
            $d = Get-EvalDollars ($block['cost_usd'])
            if (-not $d -or -not (Get-EvalCount (Get-Key $block 'calls'))) { continue }
            if (-not $named -and ++$roles -gt $script:EvalMaxRoles) { return }
            $use = [ordered]@{ '' = [long[]]::new(5) }; $cost[''] = $d
        }
        $at = [Collections.Generic.List[object]]::new()
        if ($spans.Contains([string]$role)) { foreach ($span in $spans[[string]$role]) { $at.Add($span) } }
        elseif ($null -ne $end) { $at.Add(@([long]$end, 1L)) }
        $size = @{}
        foreach ($model in @($use.get_Keys())) { $size[$model] = [long]($use[$model] | Measure-Object -Sum).Sum }
        $names = @($use.get_Keys() | Where-Object { $size[$_] -gt 0 -or $cost[$_] -gt 0 } | Sort-Object @{ e = { $size[$_] }; Descending = $true }, @{ e = { $_ } })
        if (-not $at.Count -or -not $names.Count) { continue }
        $turns = Get-EvalCount (Get-Key $block 'num_turns')
        if (-not $turns) { $turns = Get-EvalCount (Get-Key $block 'calls') }
        if (-not $turns) { $turns = $at.Count }
        $turns = [Math]::Min([long]$turns, 100000L)
        $weights = [long[]]@($at | ForEach-Object { $_[1] })
        $long = 0L
        foreach ($w in $weights) { $long += $w }
        foreach ($model in $names) {
            $calls = if ($model -eq $names[0]) { [Math]::Max(1L, $turns - ($names.Count - 1)) } else { 1L }
            $n = Split-EvalCount $calls $weights
            $parts = @(0..4 | ForEach-Object { , (Split-EvalCount $use[$model][$_] $weights) })
            for ($i = 0; $i -lt $at.Count; $i++) {
                $k = [long[]]@(0..4 | ForEach-Object { $parts[$_][$i] })
                # The dollars are shared among the calls as the tokens are, by how long each ran.
                $usd = [double]$cost[$model] * $weights[$i] / $long
                if (-not $n[$i] -and -not ($k | Measure-Object -Sum).Sum -and -not $usd) { continue }
                $t = [long]$at[$i][0]; $bucket = $t - ($t % $script:BucketSeconds)
                $key = "$bucket|$role|$model"
                if (-not $rows.Contains($key)) { $rows[$key] = @{ bucket = $bucket; role = [string]$role; model = $model; effort = $effort; n = 0L; k = [long[]]::new(5); usd = 0.0 } }
                $rows[$key].n += $n[$i]; $rows[$key].usd += $usd
                for ($j = 0; $j -lt 5; $j++) { $rows[$key].k[$j] += $k[$j] }
                if ($null -eq $latest -or $t -gt $latest) { $latest = $t }
            }
        }
    }
    if ($rows.get_Count() -gt $script:EvalMaxRows) { return }
    @{ run = $id; session = $sid; location = $place; subject = $subject; target = $target; arm = $arm; latest = $latest; rows = @($rows.get_Values()) }
}

# ---------- the usage feed block ----------
# A summary may carry a top-level `usage_feed` block (docs/ports/usage-feed.md): the publisher's own statement of what
# the file stands for, in the port's neutral words. A file with a feed block is filed from the block and its own fields
# are not read; a file with none (or one that is no feed block) is read by ConvertFrom-EvalSummary as before
# (skills-evals#1265, section 4.3).
#   - ConvertFrom-UsageFeed: one file's text as what the block adds, in the shape ConvertFrom-EvalSummary returns
#     (plus how each row is priced, the publisher's check and the readings). $null unless the text has a feed block.
#   - Read-EvalFile: one file read once, by its block or else by its own fields.
#   - Add-FeedCount: the counters, in `$State.feed_shadow`, and the readings that wait for the meter (Test-FeedReadings).
#     The name is the shadow step's, which compared the two readers; its `compared` and `differing*` counts are kept
#     as the record of that and no longer grow.

$script:FeedBlockBytes = 16384
$script:FeedTagKey = '^[a-z][a-z0-9_]{0,23}\z'
$script:FeedTable = '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z'
$script:FeedTagLine = '[\u0000-\u001f\u007f-\u009f  ]'
$script:FeedKinds = 'input', 'output', 'cache_read', 'cache_write_5m', 'cache_write_1h', 'cache_write'
$script:FeedTimeFormats = [string[]]@("yyyy-MM-dd'T'HH:mm:ss'Z'", "yyyy-MM-dd'T'HH:mm:ss.f'Z'", "yyyy-MM-dd'T'HH:mm:ss.ff'Z'", "yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
# The wider the window, the more of a reading's neighbors are found, and the longer one waits for a neighbor still to come.
$script:FeedReadingWindow = 3600
$script:FeedMaxPending = 500
$script:FeedWeights = $null

# The weight table is read once per process: it is a file beside this module.
function Get-FeedWeights {
    if ($null -eq $script:FeedWeights) { $script:FeedWeights = Get-TimelineWeights }
    $script:FeedWeights
}

# A JSON element as plain data: objects as dictionaries that tell keys apart by case, arrays as lists, numbers as a long
# or a double. ConvertFrom-Json is not used, so a time stays the text it was written as and a key keeps its case.
function ConvertFrom-FeedElement($Element) {
    switch ($Element.ValueKind) {
        'Object' {
            $d = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
            foreach ($p in $Element.EnumerateObject()) { $d[$p.Name] = ConvertFrom-FeedElement $p.Value }
            return $d
        }
        'Array' {
            $l = [Collections.Generic.List[object]]::new()
            foreach ($i in $Element.EnumerateArray()) { $l.Add((ConvertFrom-FeedElement $i)) }
            return , $l
        }
        'String' { return $Element.GetString() }
        'Number' { $n = 0L; if ($Element.TryGetInt64([ref]$n)) { return $n }; return $Element.GetDouble() }
        'True' { return $true }
        'False' { return $false }
        default { return $null }
    }
}

# A scalar of a dictionary, $null when the key is absent (the dictionaries here tell keys apart by case and throw on a
# missing one). Not for a list: a function's output is unrolled.
function Get-FeedItem($Dictionary, [string]$Key) {
    $v = $null
    if ($Dictionary.TryGetValue($Key, [ref]$v)) { $v }
}

# A whole number from 0 to $Max as a long; $null for anything else (a string, a boolean, a fraction, a number beyond).
function Get-FeedWhole($Value, [double]$Max) {
    if ($Value -is [long]) { if ($Value -ge 0 -and $Value -le $Max) { return [long]$Value }; return $null }
    if ($Value -is [double]) { if (-not [double]::IsNaN($Value) -and $Value -ge 0 -and $Value -le $Max -and $Value -eq [Math]::Floor($Value)) { return [long]$Value } }
    $null
}

# A number from $Min to $Max as a double; $null for anything else.
function Get-FeedNumber($Value, [double]$Min, [double]$Max) {
    if ($Value -isnot [long] -and $Value -isnot [double]) { return $null }
    $d = [double]$Value
    if ([double]::IsNaN($d) -or $d -lt $Min -or $d -gt $Max) { return $null }
    $d
}

# A time as the port writes it, UTC with a Z, to the second or the millisecond and a real date: Unix milliseconds, or
# $null.
function ConvertTo-FeedMs($Value) {
    if ($Value -isnot [string]) { return $null }
    $t = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not [datetime]::TryParseExact($Value, $script:FeedTimeFormats, [cultureinfo]::InvariantCulture, $styles, [ref]$t)) { return $null }
    [datetimeoffset]::new([datetime]::SpecifyKind($t, [DateTimeKind]::Utc)).ToUnixTimeMilliseconds()
}

# Tags: at most 8, a key of the port's shape and a value of one line, 96 characters at most.
function Test-FeedTags($Tags) {
    if ($Tags -isnot [Collections.Generic.Dictionary[string, object]] -or $Tags.Count -gt 8) { return $false }
    foreach ($key in $Tags.Keys) {
        $v = $Tags[$key]
        if ($key -cnotmatch $script:FeedTagKey -or $v -isnot [string]) { return $false }
        # The schema counts characters, not UTF-16 units: a pair of surrogates is one.
        $chars = $v.Length
        foreach ($c in $v.ToCharArray()) { if ([char]::IsLowSurrogate($c)) { $chars-- } }
        if ($chars -gt 96 -or $v -cmatch $script:FeedTagLine) { return $false }
    }
    $true
}

# Whether a dictionary holds only these keys, and all of $Required.
function Test-FeedKeys($Dictionary, [string[]]$Allowed, [string[]]$Required = @()) {
    if ($Dictionary -isnot [Collections.Generic.Dictionary[string, object]]) { return $false }
    foreach ($key in $Dictionary.Keys) { if ($Allowed -cnotcontains $key) { return $false } }
    foreach ($key in $Required) { if (-not $Dictionary.ContainsKey($key)) { return $false } }
    $true
}

# The block is a feed block: its keys, types and caps (the port's schema), then the checks the schema cannot state
# (span order, a model or a record named twice, a time that is no real date). The size is checked by the caller.
function Test-FeedBlock($Block) {
    if (-not (Test-FeedKeys $Block @('v', 'group', 'session', 'billing', 'location', 'tags', 'publisher', 'records', 'readings') @('v', 'group', 'records'))) { return $false }
    if (($Block['v'] -isnot [long] -and $Block['v'] -isnot [double]) -or [double]$Block['v'] -ne 1) { return $false }
    if ($Block['group'] -isnot [string] -or $Block['group'] -cnotmatch $script:EvalRunId) { return $false }
    if ($Block.ContainsKey('session') -and ($Block['session'] -isnot [string] -or $Block['session'] -cnotmatch $script:EvalSession)) { return $false }
    if ($Block.ContainsKey('billing') -and ($Block['billing'] -isnot [string] -or $Block['billing'].Length -gt 32)) { return $false }
    if ($Block.ContainsKey('location') -and ($Block['location'] -isnot [string] -or $Block['location'] -cnotin 'cloud', 'local')) { return $false }
    if ($Block.ContainsKey('tags') -and -not (Test-FeedTags $Block['tags'])) { return $false }
    if ($Block.ContainsKey('publisher')) {
        $p = $Block['publisher']
        if (-not (Test-FeedKeys $p @('table', 'token_points') @('table', 'token_points'))) { return $false }
        if ($p['table'] -isnot [string] -or $p['table'] -cnotmatch $script:FeedTable -or $null -eq (Get-FeedNumber $p['token_points'] 0 1e9)) { return $false }
    }
    $records = $Block['records']
    if ($records -isnot [Collections.Generic.List[object]] -or $records.Count -gt 8) { return $false }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($r in $records) {
        if (-not (Test-FeedKeys $r @('id', 'calls', 'tags', 'spans', 'usage', 'cost_usd') @('id', 'calls', 'spans'))) { return $false }
        if ($r['id'] -isnot [string] -or $r['id'] -cnotmatch $script:EvalRole -or -not $ids.Add($r['id'])) { return $false }
        if ($null -eq (Get-FeedWhole $r['calls'] 100000)) { return $false }
        if ($r.ContainsKey('tags') -and -not (Test-FeedTags $r['tags'])) { return $false }
        if ($r.ContainsKey('cost_usd') -and $null -eq (Get-FeedNumber $r['cost_usd'] 0 $script:EvalMaxDollars)) { return $false }
        $spans = $r['spans']
        if ($spans -isnot [Collections.Generic.List[object]] -or $spans.Count -lt 1 -or $spans.Count -gt 64) { return $false }
        foreach ($s in $spans) {
            if ($s -isnot [Collections.Generic.List[object]] -or $s.Count -ne 2) { return $false }
            $a = ConvertTo-FeedMs $s[0]; $b = ConvertTo-FeedMs $s[1]
            if ($null -eq $a -or $null -eq $b -or $b -lt $a) { return $false }
        }
        if ($r.ContainsKey('usage')) {
            $usage = $r['usage']
            if ($usage -isnot [Collections.Generic.List[object]] -or $usage.Count -lt 1 -or $usage.Count -gt 8) { return $false }
            $named = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($u in $usage) {
                if (-not (Test-FeedKeys $u @('model', 'tokens', 'cost_usd') @('model', 'tokens'))) { return $false }
                if ($u['model'] -isnot [string] -or $u['model'] -cnotmatch $script:EvalModel -or -not $named.Add((Get-ModelName $u['model']))) { return $false }
                if ($u.ContainsKey('cost_usd') -and $null -eq (Get-FeedNumber $u['cost_usd'] 0 $script:EvalMaxDollars)) { return $false }
                if (-not (Test-FeedKeys $u['tokens'] $script:FeedKinds)) { return $false }
                foreach ($kind in $u['tokens'].Keys) { if ($null -eq (Get-FeedWhole $u['tokens'][$kind] 1e12)) { return $false } }
            }
        }
    }
    if ($Block.ContainsKey('readings')) {
        $readings = $Block['readings']
        if ($readings -isnot [Collections.Generic.List[object]]) { return $false }
        foreach ($x in $readings) {
            if (-not (Test-FeedKeys $x @('at', 'meter', 'reader', 'percent') @('at', 'meter', 'reader', 'percent'))) { return $false }
            if ($null -eq (ConvertTo-FeedMs $x['at']) -or $x['meter'] -isnot [string] -or $x['meter'] -cnotmatch $script:FeedTagKey) { return $false }
            if ($x['reader'] -isnot [string] -or $x['reader'] -cnotmatch $script:FeedTagKey -or $null -eq (Get-FeedNumber $x['percent'] 0 100)) { return $false }
        }
    }
    $true
}

# The entry fields and the effort a row carries, from the group's tags and then the record's (the record's wins), each
# only in the shape the collector takes today and empty otherwise (the port's R10).
function Get-FeedFields($Group, $Record) {
    $tags = @{}
    foreach ($source in $Group, $Record) { if ($null -ne $source) { foreach ($key in 'subject', 'target', 'arm', 'effort') { if ($source.ContainsKey($key)) { $tags[$key] = [string]$source[$key] } } } }
    $out = @{ subject = ''; target = ''; arm = ''; effort = '' }
    if ($tags['subject'] -cin 'skill', 'guidance' -and $tags['target'] -cmatch $script:EvalTarget) { $out.subject = $tags['subject']; $out.target = $tags['target'] }
    if ($tags['arm'] -cmatch $script:EvalArm) { $out.arm = $tags['arm'] }
    if ($tags['effort'] -cmatch '^[a-z]{1,12}\z' -and $tags['effort'] -cne 'advisor') { $out.effort = $tags['effort'] }
    $out
}

# Points on the all-models meter for five token counts (input, 5-minute write, 1-hour write, cache read, output) at the
# weights of a model a table's `models` holds.
function Get-FeedPoints($Models, [string]$Key, [long[]]$Tokens) {
    $row = $Models[$Key]; $total = 0.0
    $kinds = 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output'
    for ($i = 0; $i -lt 5; $i++) { $total += $Tokens[$i] / 1e6 * $row[$kinds[$i]].point }
    $total
}

# One file's text as what its feed block would add, shaped like ConvertFrom-EvalSummary's result: @{ run; session;
# location; place; subject; target; arm; latest; rows; counted; compare; reader_points; publisher_points; readings }.
# `run` is the block's group. A row is @{ bucket; role (the record's id); model; effort; subject; target; arm; n; k;
# usd; basis; points; assumed } with `k` as input, 5-minute write, 1-hour write, cache read, output; `usd` is the
# entry's dollars shared as the tokens are, kept whatever the row is priced from; `basis` is `tokens`, `dollars` or
# `none`, and `points` and `assumed` the price (null for none). $null when the text has no feed block (not JSON, no
# `usage_feed` of version 1, a block over a cap or breaking a check); a block whose billing is not `subscription` is a
# result that counts nothing (`counted` false, no rows), as the port's R2 says. The file's other keys are never read.
function ConvertFrom-UsageFeed {
    param([string]$Text, $Weights)
    $document = $null
    try {
        $document = [Text.Json.JsonDocument]::Parse($Text)
        $root = $document.RootElement
        $element = [Text.Json.JsonElement]::new()
        if ($root.ValueKind -ne [Text.Json.JsonValueKind]::Object -or -not $root.TryGetProperty('usage_feed', [ref]$element) -or $element.ValueKind -ne [Text.Json.JsonValueKind]::Object) { return }
        # The block as compact JSON in UTF-8, as the port measures it (16384 bytes at most).
        $buffer = [IO.MemoryStream]::new()
        $options = [Text.Json.JsonWriterOptions]::new()
        $options.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
        $writer = [Text.Json.Utf8JsonWriter]::new($buffer, $options)
        $element.WriteTo($writer); $writer.Flush()
        if ($buffer.Length -gt $script:FeedBlockBytes) { return }
        $block = ConvertFrom-FeedElement $element
    }
    catch { return }
    finally { if ($document) { $document.Dispose() } }
    if (-not (Test-FeedBlock $block)) { return }
    if (-not $Weights) { $Weights = Get-FeedWeights }
    $place = if ($block.ContainsKey('session') -or (Get-FeedItem $block 'location') -ceq 'cloud') { 'cloud' } else { '' }
    $groupTags = if ($block.ContainsKey('tags')) { $block['tags'] }
    $top = Get-FeedFields $groupTags $null
    $out = @{ run = [string]$block['group']; session = $(if ($block.ContainsKey('session')) { [string]$block['session'] } else { $null }); location = [string](Get-FeedItem $block 'location'); place = $place
        subject = $top.subject; target = $top.target; arm = $top.arm; latest = $null; rows = @(); counted = ((Get-FeedItem $block 'billing') -ceq 'subscription')
        compare = $null; reader_points = $null; publisher_points = $null; readings = @() }
    if (-not $out.counted) { return $out }
    $rows = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    # The reader's table for the publisher's figure is the one in force when the run began (its earliest span start).
    $began = $null
    foreach ($record in $block['records']) {
        foreach ($span in $record['spans']) { $a = ConvertTo-FeedMs $span[0]; if ($null -eq $began -or $a -lt $began) { $began = $a } }
    }
    $inForce = (Get-PricingTables $Weights).tables[(Get-TableIndex $Weights $(if ($null -ne $began) { [long][Math]::Floor($began / 1000.0) }))]
    $whole = 0.0; $unresolved = $false
    foreach ($record in $block['records']) {
        $fields = Get-FeedFields $groupTags $(if ($record.ContainsKey('tags')) { $record['tags'] })
        $ends = [long[]]::new($record['spans'].Count); $lengths = [long[]]::new($record['spans'].Count)
        for ($i = 0; $i -lt $ends.Count; $i++) {
            $a = ConvertTo-FeedMs $record['spans'][$i][0]; $b = ConvertTo-FeedMs $record['spans'][$i][1]
            $ends[$i] = $b; $lengths[$i] = [Math]::Max(1L, $b - $a)
        }
        $long = 0L
        foreach ($w in $lengths) { $long += $w }
        $parts = [Collections.Generic.List[object]]::new()
        if ($record.ContainsKey('usage')) {
            foreach ($u in $record['usage']) {
                # The five counts of a row; a write of no known kind is a 5-minute one, as the estimator prices it.
                $t = $u['tokens']; $k = [long[]]::new(5)
                $k[0] = [long](Get-FeedWhole (Get-FeedItem $t 'input') 1e12); $k[1] = [long](Get-FeedWhole (Get-FeedItem $t 'cache_write_5m') 1e12) + [long](Get-FeedWhole (Get-FeedItem $t 'cache_write') 1e12)
                $k[2] = [long](Get-FeedWhole (Get-FeedItem $t 'cache_write_1h') 1e12); $k[3] = [long](Get-FeedWhole (Get-FeedItem $t 'cache_read') 1e12); $k[4] = [long](Get-FeedWhole (Get-FeedItem $t 'output') 1e12)
                $size = 0L
                foreach ($c in $k) { $size += $c }
                $cost = if ($u.ContainsKey('cost_usd')) { [double]$u['cost_usd'] } else { 0.0 }
                $model = Get-ModelName $u['model']
                # The publisher's own sum is over every entry, whole and unshared, at that table's own rows only.
                $key = Resolve-ModelKey $inForce['models'] $model
                if ($key) { $whole += Get-FeedPoints $inForce['models'] $key $k } else { $unresolved = $true }
                if ($size -gt 0 -or $cost -gt 0) { $parts.Add(@{ model = $model; k = $k; size = $size; cost = $cost }) }
            }
        }
        elseif ($record.ContainsKey('cost_usd') -and [double]$record['cost_usd'] -gt 0 -and [long]$record['calls'] -gt 0) {
            $parts.Add(@{ model = ''; k = [long[]]::new(5); size = 0L; cost = [double]$record['cost_usd'] })
        }
        # Most tokens first, then the name in ordinal order (a stable insertion sort of at most 8).
        for ($i = 1; $i -lt $parts.Count; $i++) {
            $x = $parts[$i]; $j = $i - 1
            while ($j -ge 0 -and ($parts[$j].size -lt $x.size -or ($parts[$j].size -eq $x.size -and [string]::CompareOrdinal($parts[$j].model, $x.model) -gt 0))) { $parts[$j + 1] = $parts[$j]; $j-- }
            $parts[$j + 1] = $x
        }
        $turns = [long]$record['calls']
        if (-not $turns) { $turns = $ends.Count }
        for ($p = 0; $p -lt $parts.Count; $p++) {
            $part = $parts[$p]
            $calls = if ($p -eq 0) { [Math]::Max(1L, $turns - ($parts.Count - 1)) } else { 1L }
            $n = Split-EvalCount $calls $lengths
            $shares = @(0..4 | ForEach-Object { , (Split-EvalCount $part.k[$_] $lengths) })
            for ($i = 0; $i -lt $ends.Count; $i++) {
                $usd = $part.cost * $lengths[$i] / $long
                $got = [long[]]@(0..4 | ForEach-Object { $shares[$_][$i] })
                if (-not $n[$i] -and -not ($got | Measure-Object -Sum).Sum -and -not $usd) { continue }
                $seconds = [long][Math]::Floor($ends[$i] / 1000.0)
                $bucket = $seconds - ($seconds % $script:BucketSeconds)
                $at = "$bucket|$($record['id'])|$($part.model)"
                if (-not $rows.ContainsKey($at)) {
                    $rows[$at] = @{ bucket = $bucket; role = [string]$record['id']; model = $part.model; effort = $fields.effort; subject = $fields.subject; target = $fields.target; arm = $fields.arm
                        n = 0L; k = [long[]]::new(5); usd = 0.0; basis = 'none'; points = $null; assumed = $null; paid = ($part.cost -gt 0) }
                }
                $rows[$at].n += $n[$i]; $rows[$at].usd += $usd
                for ($j = 0; $j -lt 5; $j++) { $rows[$at].k[$j] += $got[$j] }
                if ($null -eq $out.latest -or $seconds -gt $out.latest) { $out.latest = $seconds }
            }
        }
    }
    # A row is priced at the time of its own bucket, and from tokens only where a table has the model's own row.
    foreach ($row in $rows.Values) {
        $found = Resolve-CallModel $Weights $row.model (Get-TableIndex $Weights $row.bucket)
        $row.key = if (-not $found.guessed) { $found.key }
        if ($row.key) { $row.basis = 'tokens'; $row.points = Get-FeedPoints (Get-PricingTables $Weights).tables[$found.index]['models'] $row.key $row.k }
        elseif ($row.paid) { $row.basis = 'dollars'; $row.points = [double]$row.usd / (Get-CallRate $Weights $row.bucket); $row.assumed = 1.0 }
    }
    $out.rows = @($rows.Values | Sort-Object { $_.bucket }, { $_.role }, { $_.model })
    # The publisher's own figure (R11): compared only with every entry's own weights in the table in force, at that table.
    if ($block.ContainsKey('publisher')) {
        $theirs = [double]$block['publisher']['token_points']
        $out.publisher_points = $theirs
        $out.compare = 'not_compared'
        if ($block['publisher']['table'] -ceq [string]$inForce['id'] -and -not $unresolved) {
            $out.reader_points = $whole
            $out.compare = if ([Math]::Abs($whole - $theirs) -gt 0.001 * [Math]::Max($whole, $theirs)) { 'mismatched' } else { 'match' }
        }
    }
    if ($block.ContainsKey('readings')) {
        $out.readings = @(foreach ($x in $block['readings']) { @{ at = [long][Math]::Floor((ConvertTo-FeedMs $x['at']) / 1000.0); meter = [string]$x['meter']; reader = [string]$x['reader']; percent = [double]$x['percent'] } })
    }
    $out
}

# The counters, kept in the state beside the rows they check (and gone with them when the rows are read again, but
# for the record of the shadow step and of the switch: Start-ContextRebuild).
function Get-FeedShadow($State) {
    $s = Get-Key $State 'feed_shadow'
    if ($s -isnot [Collections.IDictionary]) { $s = @{}; $State['feed_shadow'] = $s }
    foreach ($name in 'compared', 'differing', 'differing_identity', 'differing_entry', 'differing_rows', 'matched', 'mismatched', 'not_compared', 'no_block', 'invalid_block', 'readings_checked', 'readings_apart', 'readings_unchecked', 'errors') {
        if ($null -eq $s[$name]) { $s[$name] = 0 }
    }
    # Under strict mode a key that is not there cannot be asked for as a property.
    foreach ($name in 'since', 'last_differing', 'switched') { if (-not $s.Contains($name)) { $s[$name] = $null } }
    if ($s['pending'] -isnot [Collections.IList]) { $s['pending'] = @() }
    # By the source's name (an `evalRuns` entry's `name`): the counted files, and how many of them were mismatched or not compared.
    if ($s['by_name'] -isnot [Collections.IDictionary]) { $s['by_name'] = @{} }
    $s
}

# One counted file's result for the source that read it. `compare` is what ConvertFrom-UsageFeed says of the publisher's figure.
function Add-FeedByName($Shadow, [string]$FeedName, $Compare) {
    $by = $Shadow['by_name']
    if ($by -isnot [Collections.IDictionary]) { $by = @{}; $Shadow['by_name'] = $by }
    $c = $by[$FeedName]
    if ($c -isnot [Collections.IDictionary]) { $c = @{ files = 0; mismatched = 0; not_compared = 0 }; $by[$FeedName] = $c }
    $c.files++
    if ($Compare -ceq 'mismatched') { $c.mismatched++ } elseif ($Compare -cne 'match') { $c.not_compared++ }
}

# One file, read once: by its block where it has a feed block, else by the summary's own fields. `sum` is what the file
# adds ($null for nothing), `block` the block's result ($null when the file was not read by a block) and `invalid` says
# it names a block that is no feed block. A block that counts nothing (billing other than subscription), or one with
# more rows than a file may add, leaves `sum` empty: the file's own fields are not asked instead. A fault in the block
# reader is counted as `errors` and the file is read by its own fields, so that one fault neither stops a read nor
# loses a file.
function Read-EvalFile {
    param($State, [string]$Text)
    $invalid = $false; $fault = $false
    # A file that does not name a block anywhere is the cheap case: a summary from before the publisher wrote one.
    if ($Text.Contains('"usage_feed"')) {
        try {
            $block = ConvertFrom-UsageFeed -Text $Text
            if ($block) {
                $sum = if ($block.counted -and @($block.rows).Count -le $script:EvalMaxRows) { $block }
                return @{ sum = $sum; block = $block; invalid = $false; fault = $false }
            }
            $invalid = $true
        }
        catch { $fault = $true; $s = Get-FeedShadow $State; $s.errors = [int]$s.errors + 1 }
    }
    @{ sum = (ConvertFrom-EvalSummary $Text); block = $null; invalid = $invalid; fault = $fault }
}

# What one file read by Read-EvalFile counts. Never files a row, and never fails the read of a file: a fault is counted
# and nothing else is said of it. -ByNameOnly: only the count by source, for a file the whole counters have read already.
function Add-FeedCount {
    param($State, $Read, [long]$Now, [string]$FeedName, [switch]$ByNameOnly)
    try {
        $s = Get-FeedShadow $State
        $block = $Read.block
        if ($ByNameOnly) {
            if ($block -and $block.counted) { Add-FeedByName $s $FeedName $block.compare }
            return
        }
        if (-not $block) {
            if ($Read.invalid) { $s.invalid_block++ }
            if ($Read.sum -and -not $Read.fault) { $s.no_block++ }
            return
        }
        if (-not $block.counted) { return }
        if (-not $s.since) { $s.since = $Now }
        # No publisher figure is a file that was not compared (the port's R11), though the result says nothing then.
        $s[$(switch ($block.compare) { 'match' { 'matched' } 'mismatched' { 'mismatched' } default { 'not_compared' } })]++
        if ($FeedName) { Add-FeedByName $s $FeedName $block.compare }
        # Readings wait for the meter to be read after them (Test-FeedReadings); an old one waits for nothing.
        foreach ($r in $block.readings) {
            if ($r.reader -cne 'cli' -or $r.meter -cnotin 'seven_day', 'seven_day_fable') { continue }
            if (@($s.pending).Count -ge $script:FeedMaxPending) { break }
            $s.pending = @($s.pending) + @(, @([long]$r.at, $(if ($r.meter -ceq 'seven_day') { 0 } else { 1 }), [double]$r.percent))
        }
    }
    catch { $held = Get-Key $State 'feed_shadow'; if ($held -is [Collections.IDictionary]) { $held['errors'] = [int]$held['errors'] + 1 } }
}

# The readings of the CLI that a block carried, against the usage endpoint's readings on either side of them: the CLI
# truncates, so a reading of p says the meter was in [p, p+1); the endpoint rounds, so q says [q-0.5, q+0.5); the
# meter only rises between two resets, so at the time of a CLI reading it was between the endpoint's reading just
# before and the one just after. The two ranges must overlap. A reading with no endpoint reading on a side within the
# window, or with a fall between the two (a reset), is not checked; one still waiting for a reading after it is kept
# until the window is over. Run after the meter has been read (Invoke-AiUsageTimeline).
function Test-FeedReadings {
    param($State, [long]$Now)
    $s = Get-Key $State 'feed_shadow'
    if ($s -isnot [Collections.IDictionary] -or -not @($s.pending).Count) { return }
    $s = Get-FeedShadow $State
    $times = foreach ($i in 0, 1) {
        $idx = $i
        , [long[]]@($State.meter.Keys | Where-Object { $null -ne $State.meter[$_][$idx] } | ForEach-Object { [long]$_ } | Sort-Object)
    }
    $keep = [Collections.Generic.List[object]]::new()
    foreach ($r in @($s.pending)) {
        $at = [long]$r[0]; $idx = [int]$r[1]; $p = [double]$r[2]
        $list = $times[$idx]
        # The first time at or after $at; the one before it is the last time before $at, or $at itself.
        $after = [Array]::BinarySearch($list, $at)
        if ($after -lt 0) { $after = -bnot $after; $before = $after - 1 } else { $before = $after }
        $have = $before -ge 0 -and $after -lt $list.Count -and $at - $list[$before] -le $script:FeedReadingWindow -and $list[$after] - $at -le $script:FeedReadingWindow
        if ($have) {
            $lo = [double]$State.meter["$($list[$before])"][$idx]; $hi = [double]$State.meter["$($list[$after])"][$idx]
            if ($lo -le $hi) {
                $s.readings_checked++
                if (-not ($p -lt $hi + 0.5 -and $lo - 0.5 -lt $p + 1)) { $s.readings_apart++ }
            }
            else { $s.readings_unchecked++ }
        }
        elseif ($Now - $at -gt 2 * $script:FeedReadingWindow) { $s.readings_unchecked++ }
        else { $keep.Add($r) }
    }
    $s.pending = @($keep)
}

# The counters as the document says them: the numbers, when counting began and when a difference was last seen, and
# how many readings still wait for the meter. $null while no file with a block has been read.
function Get-FeedCheck($State) {
    $s = Get-Key $State 'feed_shadow'
    if ($s -isnot [Collections.IDictionary] -or -not $s['since']) { return $null }
    $out = [ordered]@{ since = [long]$s['since'] }
    foreach ($name in 'compared', 'differing', 'differing_identity', 'differing_entry', 'differing_rows', 'matched', 'mismatched', 'not_compared', 'no_block', 'invalid_block', 'readings_checked', 'readings_apart', 'readings_unchecked', 'errors') {
        $out[$name] = [int](Get-Key $s $name)
    }
    $out['readings_waiting'] = @(Get-Key $s 'pending').Count
    if ($s['last_differing']) { $out['last_differing'] = [long]$s['last_differing'] }
    $out
}

# Takes back from the rows what one summary added to them, from $From on. A row from before the daily files begin
# stays as it is: its week's file was made from it, and what leaves the state for the archive must match that file.
function Remove-EvalRows($State, $Record, [long]$From) {
    foreach ($key in @($Record.r.Keys)) {
        if ([long]([string]$key).Split('|')[0] -lt $From) { continue }
        $row = $State.rows[$key]
        if (-not $row) { continue }
        $c = $Record.r[$key]
        $row.n = [Math]::Max(0, [int]$row.n - [int]$c[0])
        $row.k = @(0..4 | ForEach-Object { [Math]::Max(0L, [long]$row.k[$_] - [long]$c[$_ + 1]) })
        if (@($c).Count -gt 6 -and (Get-Key $row 'usd')) {
            $row.usd = [double]$row.usd - [double]$c[6]
            # What is left of a sum of fractions after all of them are taken off again is nothing.
            if ($row.usd -lt 1e-9) { $row.Remove('usd') }
        }
        # A row that still holds what another summary's calls cost stays, though no call or token of this one is left in it.
        if (-not $row.n -and -not ($row.k | Measure-Object -Sum).Sum -and -not (Get-Key $row 'usd')) { $State.rows.Remove($key) }
    }
}

# Where a file is kept under: its root's key and its path there.
function Get-EvalPlace([string]$Source, [string]$RelPath) { (Get-ShortHash "$Source|$RelPath").ToLowerInvariant() }

# The place a file has among its run's files: the run, and the file's path below the folder the run is named by (its
# whole path where no folder is), which is the same under any root. One place holds one summary, in whatever version.
function Get-EvalSlot([string]$Run, [string]$RelPath) {
    $parts = $RelPath.Split('/')
    $at = [Array]::IndexOf($parts, $Run)
    $below = if ($at -ge 0 -and $at -lt $parts.Count - 1) { $parts[($at + 1)..($parts.Count - 1)] -join '/' } else { $RelPath }
    (Get-ShortHash "$Run|$below").ToLowerInvariant()
}

# The run a text says it is of, where it is a summary of any kind; nothing where that cannot be told (cut off, not
# JSON, no id a run has).
function Get-EvalRunId([string]$Text) {
    try { $s = $Text | ConvertFrom-Json -AsHashtable -Depth 64 } catch { return }
    $about = Get-Key $s 'run'
    if ($about -isnot [Collections.IDictionary]) { return }
    $id = $about['id']
    if ($id -is [string] -and $id -cmatch $script:EvalRunId) { $id }
}

# What one counted summary added is taken back, unless a file still stands for it.
function Remove-EvalRecord($State, [string]$V, [long]$From) {
    $evals = $State.evals
    foreach ($held in $evals.paths.get_Values()) { if ([string]$held.v -ceq $V) { return } }
    $known = $evals.runs[$V]
    if (-not $known) { return }
    Remove-EvalRows $State $known $From
    $evals.runs.Remove($V)
    foreach ($slot in @($evals.slots.get_Keys())) { if ([string]$evals.slots[$slot] -ceq $V) { $evals.slots.Remove($slot) } }
}

# A file no longer stands for the summary it stood for.
function Remove-EvalPlace($State, [string]$Where, [long]$From) {
    $was = Get-Key $State.evals.paths $Where
    if (-not $was) { return }
    $State.evals.paths.Remove($Where)
    Remove-EvalRecord $State ([string]$was.v) $From
}

# One summary's text into the state. $RelPath is its path under its root, with forward slashes; $Source is the root's
# key; $Place is where a folder root is (windows, wsl, linux), nothing for the clone; $FeedName is the root's `name`
# (Get-EvalRunRoots), nothing for a source with none. `evals.runs` holds what each
# counted summary added, by its run id and text; `evals.paths` what each file stood for when last read (`v` the
# summary, `s` its place among its run's files); `evals.slots` the summary each such place now holds.
function Add-EvalSummary {
    param($State, [string]$Text, [string]$RelPath, [string]$Source, [string]$Place, [string]$FeedName, [long]$From, [long]$Now)
    $evals = $State.evals
    $where = Get-EvalPlace $Source $RelPath
    # A byte-order mark is no part of the text: a folder's reader drops it, and git's bytes keep it.
    $Text = $Text.TrimStart([char]0xFEFF)
    $was = Get-Key $evals.paths $where
    $read = Read-EvalFile $State $Text
    $sum = $read.sum
    if (-not $sum) {
        Add-FeedCount -State $State -Read $read -Now $Now -FeedName $FeedName
        # No plan-billed trial as it now reads. Its own run's word takes back what the file stood for (billed
        # otherwise, an aggregate); another run's file here leaves the earlier run counted, and so does a text that
        # names no run (cut off half way, not JSON): nothing says the earlier run did not happen. A file that was not
        # counted at this path has nothing to take back, even where its run was counted from a path it has since left.
        if (-not $was) { return }
        # A file read by its block is named by the block's group: nothing else of it is read.
        $run = if ($read.block) { [string]$read.block.run } else { Get-EvalRunId $Text }
        if (-not $run) { return }
        if ((Get-EvalSlot $run $RelPath) -ceq [string]$was.s) { Remove-EvalPlace $State $where $From } else { $evals.paths.Remove($where) }
        return
    }
    $slot = Get-EvalSlot $sum.run $RelPath
    # Line ends are no part of the text either: a checkout on Windows may hold the same file with its own.
    $plain = $Text.Replace("`r`n", "`n")
    $v = (Get-ShortHash "$($sum.run)|$plain").ToLowerInvariant()
    # Filed in an earlier form (before a row said what its run tested): what it added is taken back and added anew
    # below, the same counts under the entries it has now. A row in a sealed week stays as it was, as ever.
    $filed = Get-Key $evals.runs $v
    if ($filed -and [int](Get-Key $filed 'f') -lt $script:EvalForm) { Remove-EvalRows $State $filed $From; $evals.runs.Remove($v) }
    if (-not $evals.runs.Contains($v)) {
        # A call from before the daily files begin belongs to a sealed week, and is not filed anywhere: a row there
        # would have a week's file made for it. Nothing left to add, or a time no run can have, counts as nothing.
        $rows = @($sum.rows | Where-Object { [long]$_.bucket -ge $From })
        if (-not $rows.Count -or $sum.latest -gt $Now + 86400) {
            if ($was) { if ([string]$was.s -ceq $slot) { Remove-EvalPlace $State $where $From } else { $evals.paths.Remove($where) } }
            return
        }
        # A summary filed in an earlier form is being filed again, not read for the first time.
        if (-not $filed) { Add-FeedCount -State $State -Read $read -Now $Now -FeedName $FeedName }
        # A summary filed before the counters kept the source's name was counted already, as a whole and not by source:
        # by source it is counted once, now that the source is known.
        elseif ($FeedName -and [int](Get-Key $filed 'f') -lt 3) { Add-FeedCount -State $State -Read $read -Now $Now -FeedName $FeedName -ByNameOnly }
        # When rows were first filed from a block: the legacy parser may go once no open week can hold a summary without one.
        if ($read.block) { $counts = Get-FeedShadow $State; if (-not $counts.switched) { $counts.switched = $Now } }
        $sid = $sum.session
        if ($sid) {
            # A session no log has named yet still needs a record to be named by; the session list fills it in
            # (Update-ServiceGaps, for a record marked `bare`).
            if (-not $State.sessions.Contains($sid)) { $s = Get-SessionRecord $State $sid; $s.root = 'cloud'; $s['bare'] = $true }
        }
        else {
            $sid = 'evalrun-' + (Get-ShortHash $sum.run).ToLowerInvariant()
            $s = Get-SessionRecord $State $sid
            Set-SessionTitle $s $sum.run 4
            $s.entrypoint = 'sdk-cli'; $s['experiment'] = $true
            if (-not $s.root) { $s.root = if ($Place) { $Place } elseif ($sum.location -ceq 'cloud') { 'cloud' } else { $null } }
        }
        $record = @{ t = [long]$sum.latest; r = @{}; f = $script:EvalForm }
        foreach ($row in $rows) {
            # A block says what was tested row by row (a record's tags win over the group's); a summary, once for all.
            $of = if ($row.Contains('subject')) { $row } else { $sum }
            # One entry for a run's role on one thing tested in one arm: a run tests several, and each row can then say which.
            $aid = (Get-ShortHash "harness|$sid|$($sum.run)|$($row.role)|$($of.subject)|$($of.target)|$($of.arm)").ToLowerInvariant()
            if (-not $State.agents.Contains($aid)) {
                $State.agents[$aid] = @{ type = $row.role; desc = "$($row.role) $($sum.run)"; harness = $true }
                if ($of.target) { $State.agents[$aid]['subject'] = $of.subject; $State.agents[$aid]['target'] = $of.target }
                if ($of.arm) { $State.agents[$aid]['arm'] = $of.arm }
            }
            # Which source filed it, for the account export: the first to, since a run counts once wherever it sits, named
            # or not (a source with no name leaves the run in no feed, and a second source does not take it). The source
            # is kept by its key, so a name given to it later counts its runs too (Get-UsageHourly looks the name up).
            # An entry marked in form 3 by a name alone belongs to the source that has the name; another source reading
            # it does not take it.
            $entry = $State.agents[$aid]
            if ($Source -and -not $entry['src'] -and (-not $entry['feed'] -or $entry['feed'] -ceq $FeedName)) { $entry['src'] = $Source }
            $key = "$($row.bucket)|$sid|$aid|$($row.model)|$($row.effort)|0"
            Add-RowTokens $State $key $row.k ([int]$row.n)
            $record.r[$key] = @([long]$row.n) + $row.k
            # The port leaves such a row unpriced where a transcript's would be guessed by family. Said on the record,
            # and only of a row of this kind, so the row and every other record are stored as before.
            if ($read.block -and $row.basis -ceq 'none') { if (-not $record.Contains('unpriced')) { $record['unpriced'] = @() }; $record.unpriced += $key }
            if ($row.usd -gt 0) {
                $State.rows[$key]['usd'] = [double](Get-Key $State.rows[$key] 'usd') + [double]$row.usd
                $record.r[$key] += [double]$row.usd
            }
        }
        $evals.runs[$v] = $record
    }
    # The file stands for this summary, at this place. A place that held another one now holds this: the same run
    # wrote its summary again. Every file that still stands there for the earlier version (under another root, say)
    # stands for nothing, and that version goes unless a file at another place holds the same text.
    $prev = [string](Get-Key $evals.slots $slot)
    $evals.paths[$where] = @{ v = $v; s = $slot }
    $evals.slots[$slot] = $v
    if ($prev -and $prev -cne $v) {
        foreach ($key in @($evals.paths.get_Keys())) {
            $held = $evals.paths[$key]
            if ([string]$held.s -ceq $slot -and [string]$held.v -cne $v) { $evals.paths.Remove($key) }
        }
        Remove-EvalRecord $State $prev $From
    }
}

# The results branch: fetched into the clone when it is time, then the summaries that changed since the commit read
# last (all of them the first time, or when that commit is no longer in the clone). Returns how many are still unread;
# -1 when the branch has not been read (its last fetch failed, or there is no clone) and it is not asked now; -2 when
# it is time to ask and the run has no time left to.
function Read-EvalRunRepo {
    param($State, $Root, [long]$Now, [long]$From, [Diagnostics.Stopwatch]$Watch, [double]$BudgetSeconds)
    $memo = $State.evals.roots[[string]$Root.key]
    if (-not $memo) { $memo = @{ at = 0; head = $null; left = 0 }; $State.evals.roots[[string]$Root.key] = $memo }
    $clone = [string]$Root.clone; $branch = "refs/heads/$($Root.branch)"
    # Named to git as the repository outright: a machine whose git will not use a bare repository it only happens to be
    # in (safe.bareRepository) still reads this one.
    $in = "--git-dir=$clone"
    $room = { $BudgetSeconds - $Watch.Elapsed.TotalSeconds }
    # Every git command ends with the time this read has, like the guidance reader's.
    $git = { param([string[]]$Arguments, [string]$Given) Invoke-GuidanceGit -Arguments $Arguments -Deadline ([datetime]::UtcNow.AddSeconds([Math]::Max(1, (& $room)))) -Given $Given }
    $make = { param([string]$Into) $null = & $git @('clone', '--quiet', '--bare', '--depth', '1', '--single-branch', '--branch', [string]$Root.branch, '--', [string]$Root.repo, $Into) }
    $fresh = "$clone.new"; $old = "$clone.old"
    # A making-again that was stopped between its two moves left no clone in place. The new one is moved only once it
    # is whole, so it goes there; with none, the old one goes back.
    if (-not (Test-Path -LiteralPath $clone) -and (Test-Path -LiteralPath $old)) {
        try { Move-Item -LiteralPath $(if (Test-Path -LiteralPath (Join-Path $fresh 'HEAD')) { $fresh } else { $old }) -Destination $clone } catch { $null = $_ }
    }
    $had = Test-Path -LiteralPath (Join-Path $clone 'HEAD')
    # `stale` says the last fetch failed; `fails` counts tries in a row that did not end in a read.
    $unread = [bool](Get-Key $memo 'stale') -or -not $had
    $due = $Now - [long]$memo.at -ge 60 * [int]$Root.every
    # Time to ask, and none to ask in: what the branch holds by now is not known, so the run must not say it is read.
    if ($due -and (& $room) -lt 5) {
        if ($unread) { return -1 }
        if ([int]$memo.left -gt 0) { return [int]$memo.left }
        return -2
    }
    if ($due) {
        # Stamped before asking: a source that fails is asked again when it is next due, not on every run.
        $memo.at = $Now
        try {
            # What a making-again that did not finish left beside the clone.
            foreach ($stray in $fresh, $old) { if (Test-Path -LiteralPath $stray) { Remove-Item -LiteralPath $stray -Recurse -Force -ErrorAction SilentlyContinue } }
            if ($had -and [int](Get-Key $memo 'fails') -ge 6 -and $Now - [long](Get-Key $memo 'remade') -ge 86400) {
                # Six tries in a row without a read: the clone itself may be what is wrong. A new one is made beside it
                # and takes its place only once it is whole, and at most once a day, so an outage leaves the old clone
                # as it was and a fault that a new clone does not cure costs one download a day.
                $memo['remade'] = $Now
                & $make $fresh
                Move-Item -LiteralPath $clone -Destination $old
                Move-Item -LiteralPath $fresh -Destination $clone
                Remove-Item -LiteralPath $old -Recurse -Force -ErrorAction SilentlyContinue
                $memo['fails'] = 0
            }
            elseif ($had) {
                # Nothing else uses this clone, so a lock that a git killed at its deadline left behind would be in the
                # way of every later one. A younger lock may be a git's that is still running.
                foreach ($lock in @(Get-ChildItem -LiteralPath $clone -Filter '*.lock' -File -Recurse -ErrorAction SilentlyContinue)) {
                    if ($lock.LastWriteTimeUtc -lt [datetime]::UtcNow.AddMinutes(-10)) { Remove-Item -LiteralPath $lock.FullName -Force -ErrorAction SilentlyContinue }
                }
                $null = & $git @($in, 'fetch', '--quiet', '--depth', '1', 'origin', "+${branch}:$branch")
            }
            else {
                if (Test-Path -LiteralPath $clone) { Remove-Item -LiteralPath $clone -Recurse -Force }
                & $make $clone
                $had = $true
            }
            $memo.Remove('stale')
        }
        catch {
            $memo['fails'] = [int](Get-Key $memo 'fails') + 1; $memo['stale'] = $true
            # A clone that never finished would be in the way of the next one.
            foreach ($half in @($fresh) + @(if (-not $had) { $clone })) {
                if (Test-Path -LiteralPath $half) { Remove-Item -LiteralPath $half -Recurse -Force -ErrorAction SilentlyContinue }
            }
            throw
        }
    }
    # Not asked this run. A branch that could not be fetched the last time, or was never cloned, has not been read.
    elseif ($unread) { return -1 }
    try {
        $head = [Text.Encoding]::ASCII.GetString((& $git @($in, 'rev-parse', '--verify', '--quiet', "$branch^{commit}"))).Trim()
        if ($head -cnotmatch '^[0-9a-f]{40,64}\z') { throw 'timeline: the eval results clone has no commit' }
        if ($memo.head -ceq $head) { $memo.left = 0; $memo.Remove('fails'); return 0 }
        # git's -z output: one field after another, each closed by a zero byte.
        $fields = { param([byte[]]$Bytes) [Text.Encoding]::UTF8.GetString($Bytes).Split([char]0, [StringSplitOptions]::RemoveEmptyEntries) }
        $todo = $null; $kind = 'changed'
        if ([string]$memo.head -cmatch '^[0-9a-f]{40,64}\z') {
            # A file the later commit no longer has is not in this list: its run still happened, and stays counted.
            # It goes on standing for its summary too. A trial whose file was dropped must not go when a copy of it
            # moves on to the next trial, and that cannot be told from a file that moved and was then written again.
            # Only an entry that is a file now (mode 100...) is one, here and where every file is listed below: a
            # submodule's has no content in this clone, and a link's content is where it points.
            try {
                $f = @(& $fields (& $git @($in, 'diff-tree', '-r', '-z', '--raw', '--no-abbrev', '--no-renames', [string]$memo.head, $head)))
                $todo = @(for ($i = 0; $i + 1 -lt $f.Count; $i += 2) { if ($f[$i] -cmatch '^:\d+ 100\d{3} [0-9a-f]+ ([0-9a-f]{40,64}) [AMT]\z') { @{ blob = $Matches[1]; path = $f[$i + 1] } } })
            }
            catch [TimeoutException] { throw }
            catch { $todo = $null }
        }
        if ($null -eq $todo) {
            $kind = 'all'
            $todo = @(foreach ($line in & $fields (& $git @($in, 'ls-tree', '-r', '-z', '--full-tree', $head))) { if ($line -cmatch '^100\d{3} blob ([0-9a-f]{40,64})\t(.+)\z') { @{ blob = $Matches[1]; path = $Matches[2] } } })
        }
        # Newest run folders first, where their names begin with their time.
        $todo = @($todo | Where-Object { $_.path -ceq 'summary.json' -or $_.path.EndsWith('/summary.json', [StringComparison]::Ordinal) } | Sort-Object { $_.path } -Descending)
        # Each one's size, asked for before any is read: one too large to be a summary is never loaded.
        $sizes = @{}
        if ($todo.Count) {
            $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($item in $todo) { $null = $ids.Add([string]$item.blob) }
            $asked = [string]::Join("`n", $ids) + "`n"
            foreach ($line in [Text.Encoding]::ASCII.GetString((& $git @($in, 'cat-file', '--batch-check') $asked)).Split("`n")) {
                if ($line -cmatch '^([0-9a-f]{40,64}) blob (\d{1,12})\z') { $sizes[$Matches[1]] = [long]$Matches[2] }
            }
            # A file the branch names and the clone does not hold: the clone is damaged, and nothing was read.
            foreach ($item in $todo) { if (-not $sizes.ContainsKey($item.blob)) { throw 'timeline: the eval results clone lacks a file its branch names' } }
            # One too large to be a summary is left out. What its file stood for before stays counted: nothing in a
            # file that is not read says that run did not happen.
            $todo = @($todo | Where-Object { $sizes[$_.blob] -le $script:EvalMaxBytes })
        }
        # A read the time cut short goes on where it stopped, while the same list is being read: the same two commits,
        # compared the same way.
        $part = "$($memo.head)>$head $kind"
        $i = if ((Get-Key $memo 'part') -ceq $part) { [int](Get-Key $memo 'done') } else { 0 }
        $memo['part'] = $part
        $bad = 0
        while ($i -lt $todo.Count) {
            if ((& $room) -le 0) { $memo['done'] = $i; $memo.left = $todo.Count - $i; return [int]$memo.left }
            # Up to 200 at a time and 8 MB, all from one process: "<id> blob <size>", the bytes, a newline.
            $chunk = [Collections.Generic.List[object]]::new(); $bytes = 0L
            while ($i + $chunk.Count -lt $todo.Count -and $chunk.Count -lt 200) {
                $next = $todo[$i + $chunk.Count]; $bytes += $sizes[$next.blob]
                if ($chunk.Count -and $bytes -gt 8MB) { break }
                $chunk.Add($next)
            }
            $all = & $git @($in, 'cat-file', '--batch') ((@($chunk | ForEach-Object { $_.blob }) -join "`n") + "`n")
            $pos = 0
            foreach ($item in $chunk) {
                $end = [Array]::IndexOf($all, [byte]10, $pos)
                $about = if ($end -ge 0) { [Text.Encoding]::ASCII.GetString($all, $pos, $end - $pos).Split(' ') } else { @() }
                $size = 0L
                if ($about.Count -ne 3 -or $about[1] -cne 'blob' -or -not [long]::TryParse($about[2], [ref]$size) -or $size -ne $sizes[$item.blob] -or $end + 1 + $size -gt $all.Length) {
                    throw 'timeline: git did not give the files it was asked for'
                }
                $pos = $end + 1
                # One summary that cannot be taken in is left out; the rest are still read.
                try { Add-EvalSummary -State $State -Text ([Text.Encoding]::UTF8.GetString($all, $pos, [int]$size)) -RelPath ([string]$item.path) -Source ([string]$Root.key) -FeedName ([string](Get-Key $Root 'feed_name')) -From $From -Now $Now }
                catch { $bad++ }
                $pos += [int]$size + 1
            }
            $i += $chunk.Count
            $memo['done'] = $i
        }
        if ($bad) { Write-Warning "timeline: $bad run summaries could not be taken in" }
        $memo.head = $head; $memo.left = 0
        $memo.Remove('part'); $memo.Remove('done'); $memo.Remove('fails')
        0
    }
    catch [TimeoutException] { throw }
    catch {
        # A clone that cannot be read counts like a fetch that failed, so it is made again in the end.
        $memo['fails'] = [int](Get-Key $memo 'fails') + 1
        throw
    }
}

# A folder of results: the summaries written since the open weeks began that were not read as they now are (by size
# and time written), newest first. Returns how many are still unread.
function Read-EvalRunFolder {
    param($State, $Root, [long]$Now, [long]$From, [Diagnostics.Stopwatch]$Watch, [double]$BudgetSeconds)
    $base = ([string]$Root.path).TrimEnd('\', '/')
    # From where the daily files begin: a summary written before then has no call that could still be counted.
    $cut = [datetimeoffset]::FromUnixTimeSeconds($From).UtcDateTime
    $todo = @(foreach ($file in Get-TranscriptFiles $Root $cut 'summary.json') {
            $at = [datetimeoffset]::new([datetime]::SpecifyKind($file.written, [DateTimeKind]::Utc)).ToUnixTimeSeconds()
            $f = $State.files[$file.path]
            if ($f -and [long]$f.off -eq $file.length -and [long]$f.at -eq $at) { continue }
            [pscustomobject]@{ path = $file.path; length = $file.length; at = $at }
        }) | Sort-Object at -Descending
    $todo = @($todo)
    $failed = 0; $bad = 0
    for ($i = 0; $i -lt $todo.Count; $i++) {
        if ($Watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { return $todo.Count - $i + $failed }
        $t = $todo[$i]
        $text = $null
        # A file that cannot be opened may be readable next time, so it stays unread. Its size is asked of the open
        # file, not of the listing, and no more than that is read: one too large to be a summary is never loaded, and
        # what its file stood for before stays counted.
        try {
            $stream = [IO.File]::OpenRead($t.path)
            try {
                if ($stream.Length -le $script:EvalMaxBytes) {
                    $bytes = [byte[]]::new([int]$stream.Length); $got = 0
                    while ($got -lt $bytes.Length) {
                        $n = $stream.Read($bytes, $got, $bytes.Length - $got)
                        if ($n -le 0) { break }
                        $got += $n
                    }
                    $text = [IO.StreamReader]::new([IO.MemoryStream]::new($bytes, 0, $got), [Text.Encoding]::UTF8, $true).ReadToEnd()
                }
            }
            finally { $stream.Dispose() }
        }
        catch { $failed++; Write-Warning "timeline: one run summary could not be read ($($_.Exception.GetType().Name))"; continue }
        if ($null -ne $text) {
            $rel = $t.path.Substring($base.Length).TrimStart('\', '/') -replace '\\', '/'
            # One whose content cannot be taken in will not read better later: it is left out, and not asked for again.
            try { Add-EvalSummary -State $State -Text $text -RelPath $rel -Source ([string]$Root.key) -Place ([string](Get-Key $Root 'place')) -FeedName ([string](Get-Key $Root 'feed_name')) -From $From -Now $Now }
            catch { $bad++ }
        }
        $f = Get-FileRecord $State $t.path
        $f.off = $t.length; $f.at = $t.at
    }
    if ($bad) { Write-Warning "timeline: $bad run summaries could not be taken in" }
    $failed
}

# Reads every source of eval runs within the time given. What is left unread is added to `files_pending`, so the page
# says so. Returns $true when everything was read. Calls are filed from where the open weeks begin; $From names another
# start, for the one caller that files what came before them (Update-SealedEvals, into a state of its own).
function Update-EvalRuns {
    param($State, [object[]]$Roots, [datetimeoffset]$Now, [int]$Days, [double]$BudgetSeconds = 20, [Nullable[long]]$From)
    if (-not @($Roots).Count) { return $true }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    if ((Get-Key $State 'evals') -isnot [Collections.IDictionary]) { $State['evals'] = @{ roots = @{}; runs = @{} } }
    foreach ($map in 'paths', 'slots', 'forms') { if ((Get-Key $State.evals $map) -isnot [Collections.IDictionary]) { $State.evals[$map] = @{} } }
    if ($null -eq $From) { $From = Get-PublishFrom $Now $Days }
    $complete = $true; $unread = 0
    foreach ($root in $Roots) {
        if (-not $root.ok) { $complete = $false; continue }
        # A source last read while rows were filed in an earlier form is read once more from its start, so that every
        # summary still there is filed again in this one (Add-EvalSummary swaps each as it is read: nothing is counted
        # twice, or left out meanwhile). A summary whose file is gone keeps the rows it has.
        if ([int](Get-Key $State.evals.forms ([string]$root.key)) -lt $script:EvalForm) {
            # Only where something is filed in an earlier form: a state with nothing to file again reads on as it was.
            $older = $false
            foreach ($filed in $State.evals.runs.get_Values()) { if ([int](Get-Key $filed 'f') -lt $script:EvalForm) { $older = $true; break } }
            if (-not $older) { }
            elseif ($root.kind -eq 'git') {
                $memo = Get-Key $State.evals.roots ([string]$root.key)
                if ($memo) { $memo.head = $null; $memo.Remove('part'); $memo.Remove('done') }
            }
            else {
                $base = ([string]$root.path).TrimEnd('\', '/')
                foreach ($path in @($State.files.get_Keys())) {
                    $p = [string]$path
                    if ($p.Length -gt $base.Length + 1 -and $p.StartsWith($base, [StringComparison]::OrdinalIgnoreCase) -and '\/'.Contains($p[$base.Length]) -and $p -match '[\\/]summary\.json\z') { $State.files[$path].off = -1 }
                }
            }
            $State.evals.forms[[string]$root.key] = $script:EvalForm
        }
        # -1: a source that was not read, as when it could not be reached. -2: time to ask it, and none to ask in.
        $left = -1
        try {
            $left = if ($root.kind -eq 'git') { Read-EvalRunRepo -State $State -Root $root -Now $Now.ToUnixTimeSeconds() -From $From -Watch $watch -BudgetSeconds $BudgetSeconds }
            else { Read-EvalRunFolder -State $State -Root $root -Now $Now.ToUnixTimeSeconds() -From $From -Watch $watch -BudgetSeconds $BudgetSeconds }
        }
        catch { Write-Warning "timeline: one source of eval runs could not be read ($($_.Exception.GetType().Name))" }
        if ($left -lt 0) {
            $complete = $false
            if ($left -eq -1) { $root.ok = $false }
            # What an earlier read of the branch left unread is unread still.
            if ($root.kind -eq 'git') { $unread += [Math]::Max(0, [int](Get-Key $State.evals.roots[[string]$root.key] 'left')) }
        }
        elseif ($left) { $unread += [int]$left; $complete = $false }
    }
    $State['files_pending'] = [int](Get-Key $State 'files_pending') + $unread
    $complete
}

# ---------- eval runs in sealed weeks ----------
# The reader files only calls in the weeks still open, and sealing never rewrites a week, so a week sealed before the
# reader existed holds its eval runs as inferred use. tools/fill-sealed-evals.ps1 adds them, on the owner's word
# (2026-12-08). docs/eval-runs.md ("Filling sealed weeks") gives each rule with its reason; in short:
#   - One reading. The summaries are read by Update-EvalRuns itself into a state of the fill's own, and each week's
#     rows are made by ConvertTo-TimelineDocument, so a run counts, is named and is weighted as in an open week.
#   - Once. The fill files only calls from before the open weeks begin (the reader files only the ones from then on),
#     and only into a week whose file holds no harness row. That file is the record: a week the reader filed while it
#     was open, or an earlier fill filled, is never touched again.
#   - Only added to. Rows, their agent entries, a session or name the week did not have: nothing there is changed, and
#     the file as it was is copied to before-eval-fill/ first.
#   - Nothing unless all of it was read. A source that cannot be read whole leaves every week as it was.

# The page takes at most this many rows, this many sessions or agents, and this many model and effort names in what it
# draws at once (`validate()` in week.html); and a week is published as one file of at most this many characters once
# it is packed (Send-TimelineArchive stops at more). The page checks what it draws, which is a week joined with its
# neighbors and the open days, while this checks each week's own file: measured 2026-12-08, the largest two filled
# weeks and the open days together came to 29,038 rows, 3,545 sessions and 6,792 entries.
$script:FillMaxRows = 60000
$script:FillMaxList = 20000
$script:FillMaxModels = 200
$script:FillMaxEfforts = 50
$script:FillMaxPacked = 3400000

# What went wrong, by its kind alone: a message of .NET's names the whole path, and a parser's can quote what it read.
function Get-ErrorKind($ErrorRecord) { ($ErrorRecord.Exception.InnerException ?? $ErrorRecord.Exception).GetType().Name }

# $From takes $To's place in one step: whoever opens $To finds the old file or the new one, never none. `Move-Item
# -Force` deletes the old file and then moves the new one; measured 2026-12-08 on Windows over 2,000 replacements, a
# reader found no file in 9,753 of 87,236 looks that way and in none of 28,709 this way, and `File.Replace` replaced
# nothing while a reader was at the file (2,000 of 2,000 failed). A file that is held at that moment is tried again
# (224 of the 2,000 were); when it cannot be done, $From is removed and the error names the file and not its folder.
function Move-FileOver([string]$From, [string]$To, [int]$Tries = 10, [int]$WaitMs = 300) {
    for ($try = 1; ; $try++) {
        try { [IO.File]::Move($From, $To, $true); return }
        catch {
            if ($try -lt $Tries) { Start-Sleep -Milliseconds $WaitMs; continue }
            Remove-Item -LiteralPath $From -Force -ErrorAction SilentlyContinue
            throw "timeline: $(Split-Path -Leaf $To) could not be replaced ($(Get-ErrorKind $_))"
        }
    }
}

# Each session's entry as the first of these sealed weeks' files to hold one has it, by the session's key, as JSON.
function Get-SealedSessionEntries([string[]]$Paths) {
    $held = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    foreach ($path in $Paths) {
        try {
            foreach ($s in [Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($path))['sessions'].AsArray()) {
                if ($null -eq $s) { continue }
                $k = $s['key']
                if ($null -eq $k -or $k.GetValueKind() -ne [Text.Json.JsonValueKind]::String) { continue }
                if (-not $held.ContainsKey($k.ToString())) { $held[$k.ToString()] = $s.ToJsonString() }
            }
        }
        catch { throw "timeline: $(Split-Path -Leaf $path) could not be read ($(Get-ErrorKind $_))" }
    }
    , $held
}

# One sealed week's file with the rows of $Mini (a document of that week's harness rows alone) added. Returns
# @{ status; rows; calls; points; unweighted; sessions_new; duet; dollar_rows; dollar_points } and writes the file only
# when status is `filled`.
function Add-SealedEvalRows {
    param([string]$Path, $Mini, [string]$KeepDir, [string[]]$Others = @())
    $none = @{ status = ''; rows = 0; calls = 0L; points = 0.0; unweighted = 0; sessions_new = 0; duet = 0; dollar_rows = 0; dollar_points = 0.0 }
    $leaf = Split-Path -Leaf $Path
    # The week as it is, read once: what is parsed, what is kept as the copy and what the file is compared with before
    # it is replaced are the same bytes.
    try {
        $raw = [IO.File]::ReadAllBytes($Path)
        $json = [IO.StreamReader]::new([IO.MemoryStream]::new($raw, $false), [Text.Encoding]::UTF8, $true).ReadToEnd()
        $doc = [Text.Json.Nodes.JsonNode]::Parse($json)
    }
    catch { throw "timeline: $leaf could not be read ($(Get-ErrorKind $_))" }
    $flag = { param($node, [string]$name) $v = $node[$name]; $null -ne $v -and $v.GetValueKind() -eq [Text.Json.JsonValueKind]::True }
    foreach ($a in $doc['agents'].AsArray()) { if ($null -ne $a -and (& $flag $a 'harness')) { $none.status = 'holds eval runs already'; return $none } }
    $sessions = $doc['sessions'].AsArray(); $agents = $doc['agents'].AsArray(); $rows = $doc['rows'].AsArray()
    $models = $doc['models'].AsArray(); $efforts = $doc['efforts'].AsArray()
    $had = @{ sessions = $sessions.Count; agents = $agents.Count; rows = $rows.Count; models = $models.Count; efforts = $efforts.Count }
    # A string as the week has it, or nothing where it has none there.
    $text = { param($node) if ($null -ne $node -and $node.GetValueKind() -eq [Text.Json.JsonValueKind]::String) { $node.ToString() } }
    $whole = { param($node) [long]::Parse($node.ToString(), [cultureinfo]::InvariantCulture) }
    $sessionAt = @{}; $agentAt = @{}; $modelAt = @{}; $effortAt = @{}
    for ($i = 0; $i -lt $sessions.Count; $i++) { if ($null -eq $sessions[$i]) { continue }; $k = & $text $sessions[$i]['key']; if ($k -and -not $sessionAt.ContainsKey($k)) { $sessionAt[$k] = $i } }
    for ($i = 0; $i -lt $agents.Count; $i++) { if ($null -eq $agents[$i]) { continue }; $k = & $text $agents[$i]['key']; if ($k -and -not $agentAt.ContainsKey($k)) { $agentAt[$k] = $i } }
    for ($i = 0; $i -lt $models.Count; $i++) { $modelAt[[string](& $text $models[$i])] = $i }
    for ($i = 0; $i -lt $efforts.Count; $i++) { $effortAt[[string](& $text $efforts[$i])] = $i }
    # As the collector writes a week: the same numbers in the same form. Returned as one thing (the comma): a list or
    # an object would otherwise come back as its items.
    $node = { param($value) , [Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $value -Depth 12 -Compress)) }
    # What Claude Duet's credit paid is marked on a Duet session's rows when its week is sealed, from all of the week's
    # Duet work in order. That cannot be worked out again for one row more, so such a row is left out and counted.
    # Every such row of a week that carries a credit, even one from before the credit began or after it was used up.
    $credit = $null -ne $doc['duet_credit']
    # A session the week lacks takes the entry another sealed week holds for it ($Others, in the order to ask them),
    # and only with none the bare entry an open week would give it. The page lets a later week's entry for a session
    # stand for an earlier week's, so a bare one here would take the session's name away wherever both weeks show.
    $held = $null
    $out = $none.Clone(); $added = [Collections.Generic.List[object]]::new(); $tokens = [long[]]::new(5)
    foreach ($r in $Mini.rows) {
        $s = $Mini.sessions[$r[1]]; $key = [string]$s.key
        if ($sessionAt.ContainsKey($key)) {
            if ($credit -and (& $text $sessions[$sessionAt[$key]]['surface']) -ceq 'duet') { $out.duet++; continue }
        }
        else {
            if ($null -eq $held) { $held = Get-SealedSessionEntries $Others }
            $sessionAt[$key] = $sessions.Count; $out.sessions_new++
            if ($held.ContainsKey($key)) { $sessions.Add([Text.Json.Nodes.JsonNode]::Parse($held[$key])) } else { $sessions.Add((& $node $s)) }
        }
        $a = $Mini.agents[$r[2]]; $akey = [string]$a.key
        if (-not $agentAt.ContainsKey($akey)) { $agentAt[$akey] = $agents.Count; $agents.Add((& $node $a)) }
        $model = [string]$Mini.models[$r[3]]; $effort = [string]$Mini.efforts[$r[4]]
        if (-not $modelAt.ContainsKey($model)) { $modelAt[$model] = $models.Count; $models.Add([Text.Json.Nodes.JsonValue]::Create($model)) }
        if (-not $effortAt.ContainsKey($effort)) { $effortAt[$effort] = $efforts.Count; $efforts.Add([Text.Json.Nodes.JsonValue]::Create($effort)) }
        $row = @($r)
        $row[1] = $sessionAt[$key]; $row[2] = $agentAt[$akey]; $row[3] = $modelAt[$model]; $row[4] = $effortAt[$effort]
        $added.Add($row)
        $out.rows++; $out.calls += [long]$r[5]
        for ($i = 0; $i -lt 5; $i++) { $tokens[$i] += [long]$r[6 + $i] }
        if ($null -eq $r[11]) { $out.unweighted++ } else { $out.points += [double]$r[11] }
        # Priced from the dollars its summary records, not from tokens (place 20; see ConvertTo-TimelineDocument).
        if (@($r).Count -gt 20 -and $null -ne $r[20]) { $out.dollar_rows++; $out.dollar_points += [double]$r[11] }
    }
    if (-not $out.rows) { $out.status = 'nothing to add'; return $out }
    # One parse for all the rows, each then moved to the week's own list.
    $list = (& $node $added.ToArray()).AsArray()
    while ($list.Count) { $first = $list[0]; $list.RemoveAt(0); $rows.Add($first) }
    if ($rows.Count -gt $script:FillMaxRows -or $sessions.Count -gt $script:FillMaxList -or $agents.Count -gt $script:FillMaxList -or
        $models.Count -gt $script:FillMaxModels -or $efforts.Count -gt $script:FillMaxEfforts) { $out.status = 'too large for the page'; return $out }
    $options = [Text.Json.JsonSerializerOptions]::new()
    $options.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $options.TypeInfoResolver = [Text.Json.Serialization.Metadata.DefaultJsonTypeInfoResolver]::new()
    $new = $doc.ToJsonString($options)
    $packed = [IO.MemoryStream]::new()
    $zip = [IO.Compression.GZipStream]::new($packed, [IO.Compression.CompressionLevel]::Optimal, $true)
    $bytes = [Text.Encoding]::UTF8.GetBytes($new); $zip.Write($bytes, 0, $bytes.Length); $zip.Dispose()
    if ($packed.Length * 4 / 3 + 200 -gt $script:FillMaxPacked) { $out.status = 'too large for the page'; return $out }
    # Read back and with what was added taken off again, it must be the week as it was; and what was added must be
    # the rows asked for, to the token.
    $check = [Text.Json.Nodes.JsonNode]::Parse($new)
    $sum = [long[]]::new(5)
    $all = $check['rows'].AsArray()
    for ($i = $had.rows; $i -lt $all.Count; $i++) {
        $r = $all[$i].AsArray()
        if (-not (& $flag $check['agents'].AsArray()[[int](& $whole $r[2])] 'harness')) { throw "timeline: $(Split-Path -Leaf $Path) would have gained a row that is no harness call" }
        for ($k = 0; $k -lt 5; $k++) { $sum[$k] += & $whole $r[6 + $k] }
    }
    if (($sum -join ',') -cne ($tokens -join ',')) { throw "timeline: $(Split-Path -Leaf $Path) would not hold the tokens it was given" }
    foreach ($name in 'sessions', 'agents', 'rows', 'models', 'efforts') { $part = $check[$name].AsArray(); while ($part.Count -gt $had[$name]) { $part.RemoveAt($part.Count - 1) } }
    if (-not [Text.Json.Nodes.JsonNode]::DeepEquals([Text.Json.Nodes.JsonNode]::Parse($json), $check)) { throw "timeline: $(Split-Path -Leaf $Path) would have changed in more than what was added" }
    $null = New-Item -ItemType Directory -Force -Path $KeepDir
    $copy = Join-Path $KeepDir $leaf
    $mark = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($raw))
    $same = { param([string]$File) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($File))) -ceq $mark }
    # A name of the fill's own: "<week>.tmp" is what the collector's writer and the guidance fill keep beside a file.
    $tmp = "$Path.eval-fill.tmp"; $kept = $false
    try {
        # The week as it was, kept before it is written: the bytes that were read, and read back to be sure of them.
        # A copy already there is an earlier run's and is never replaced. Where it is not the week as it is (that run
        # stopped before it wrote, and the week has changed since), the week is left alone: which of the two is the
        # week before the fill is the owner's to say.
        if (Test-Path -LiteralPath $copy) { if (-not (& $same $copy)) { $out.status = 'an earlier copy differs'; return $out } }
        else {
            $part = "$copy.part"
            [IO.File]::WriteAllBytes($part, $raw)
            Move-FileOver $part $copy
            $kept = $true
            if (-not (& $same $copy)) { throw "timeline: the copy kept of $leaf is not the week as it was" }
        }
        [IO.File]::WriteAllText($tmp, $new + [Environment]::NewLine)
        # Nothing else may have written the week meanwhile (another tool, say): then it is left for another run. The
        # collector may be reading it to publish it at this moment; it never writes a week that exists.
        if (& $same $Path) { Move-FileOver $tmp $Path; $out.status = 'filled' } else { $out.status = 'changed while it was read' }
    }
    catch {
        if ("$_" -clike 'timeline:*') { throw }
        throw "timeline: $leaf could not be written ($(Get-ErrorKind $_))"
    }
    finally {
        # A week that was not written leaves nothing behind: no half of a new file, and no copy this run made, which
        # would be of a week that may have changed by the next run.
        if ($out.status -cne 'filled') {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            if ($kept) { Remove-Item -LiteralPath $copy -Force -ErrorAction SilentlyContinue }
        }
    }
    $out
}

# All of it. Safe to run again: a week that holds a harness row is left as it is, so a second run changes nothing.
# $Roots are the sources (Get-EvalRunRoots, with the fill's own folder for a clone, so that nothing the collector keeps
# is written or fetched here). Counts only are returned, never an id, a name or a path.
function Update-SealedEvals {
    param([string]$ArchiveDir, [object[]]$Roots, [datetimeoffset]$Now, [int]$Days = 21, [double]$BudgetSeconds = 900, $Weights, [int]$Named = -1)
    $work = Join-Path $ArchiveDir 'eval-fill'
    $null = New-Item -ItemType Directory -Force -Path $work
    # One fill at a time.
    try { $lock = [IO.File]::Open((Join-Path $work 'lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { throw 'timeline: another fill of the sealed weeks is running' }
    try {
        if (-not $Weights) { $Weights = Get-TimelineWeights }
        $line = Get-PublishFrom $Now $Days
        # Every summary, from the first call on: the reader's own reading, into a state nothing else uses.
        $state = New-TimelineState
        # $Named is how many sources the config names. Get-EvalRunRoots leaves out a folder that is gone, an entry that
        # is not one and every entry past the eighth, which suits the collector; a week filled from the rest would be
        # marked as filled for good.
        if ($Named -ge 0 -and @($Roots).Count -ne $Named) {
            throw "timeline: the config names $Named sources of eval runs and $(@($Roots).Count) can be used (a folder that is gone, an entry that is not one, or more than 8), so nothing was filled"
        }
        if (-not @($Roots).Count) { throw 'timeline: no source of eval runs is named ("evalRuns" in config.json), so there is nothing to fill from' }
        $read = Update-EvalRuns -State $state -Roots @($Roots) -Now $Now -Days $Days -BudgetSeconds $BudgetSeconds -From 0
        if (-not $read) { throw 'timeline: not every source of eval runs could be read, so nothing was filled; run again' }
        $weeks = [Collections.Generic.SortedDictionary[long, int]]::new(); $open = 0
        foreach ($key in $state.rows.get_Keys()) {
            $t = [long]([string]$key).Split('|')[0]
            if ($t -ge $line) { $open++; continue }
            $week = Get-WeekStart $t
            $weeks[$week] = 1 + $(if ($weeks.ContainsKey($week)) { $weeks[$week] } else { 0 })
        }
        $done = [Collections.Generic.List[object]]::new(); $filled = 0
        $sealed = @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File | ForEach-Object Name | Where-Object { $_ -cmatch '^block-\d{4}-\d{2}-\d{2}\.json\z' } | Sort-Object)
        foreach ($week in @($weeks.get_Keys())) {
            $day = [datetimeoffset]::FromUnixTimeSeconds($week).UtcDateTime.ToString('yyyy-MM-dd')
            $path = Join-Path $ArchiveDir "block-$day.json"
            $r = @{ status = 'no sealed file'; rows = 0; calls = 0L; points = 0.0; unweighted = 0; sessions_new = 0; duet = 0; dollar_rows = 0; dollar_points = 0.0 }
            if (Test-Path -LiteralPath $path) {
                $mini = ConvertTo-TimelineDocument -State $state -Weights $Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $Now -Days $Days -From $week -To ($week + $script:WeekSeconds)
                # The other sealed weeks, asked for a session this one lacks: the nearest before it first, then the ones after.
                $before = @($sealed | Where-Object { [string]::CompareOrdinal($_, "block-$day.json") -lt 0 }); [Array]::Reverse($before)
                $others = @($before) + @($sealed | Where-Object { [string]::CompareOrdinal($_, "block-$day.json") -gt 0 })
                $r = Add-SealedEvalRows -Path $path -Mini $mini -KeepDir (Join-Path $ArchiveDir 'before-eval-fill') -Others @($others | ForEach-Object { Join-Path $ArchiveDir $_ })
            }
            # A week that was not filled got none of its rows.
            $got = if ($r.status -ceq 'filled') { $filled++; [int]$r.rows } else { 0 }
            $done.Add([ordered]@{ week = $day; status = $r.status; rows_added = $got; rows_not_added = [int]$weeks[$week] - $got; calls_added = $(if ($got) { $r.calls } else { 0 })
                    points_added = $(if ($got) { [Math]::Round($r.points, 2) } else { 0 }); rows_priced_from_dollars = $(if ($got) { $r.dollar_rows } else { 0 })
                    points_priced_from_dollars = $(if ($got) { [Math]::Round($r.dollar_points, 2) } else { 0 }); rows_without_weight = $(if ($got) { $r.unweighted } else { 0 })
                    sessions_added = $(if ($got) { $r.sessions_new } else { 0 }) })
        }
        [ordered]@{
            open_weeks_begin = [datetimeoffset]::FromUnixTimeSeconds($line).UtcDateTime.ToString('yyyy-MM-dd')
            summaries_counted = $state.evals.runs.get_Count(); weeks_filled = $filled; weeks = $done.ToArray()
            rows_left_to_the_collector = $open
        }
    }
    finally { $lock.Dispose() }
}

# ---------- fleet guidance ----------
# What a session's log says about the owner's fleet guidance: the session-start hook's `fleet-guidance:` verdict, what the
# instructions it loaded held, and the check value its first reply quoted. Only those marks are kept, never any text.
# A hook's own output and the loaded instructions are read; the same words in a prompt or a tool result count for nothing.

$script:GuidanceVerdict = '(?m)^fleet-guidance: (installed|current|skipped|DEGRADED)\b[^\r\n]*'
$script:GuidanceFull = '(?m)^## Working in these repos\r?$'
$script:GuidanceOurs = 'guidance-marker: fleet-full|Managed by \[`_agent-guidance`\]'
$script:GuidanceCheck = '(?m)^fleet-guidance check value: ([0-9a-f]{8})\r?$'
$script:GuidanceStub = 'guidance-marker: fleet-stub|Fleet guidance is delivered once per session'
$script:GuidanceEcho = '^[\s`*]*fleet-guidance check: [`*]*(?:fleet-guidance check value: )?([0-9a-f]{8}|none)\b'
$script:GuidanceRepoUrl = 'https://github.com/Adam-S-Daniel/_agent-guidance.git'

# Whether a transcript line can hold a mark, before it is worth parsing.
function Test-GuidanceLine([string]$Line) {
    ($Line.Contains('"type":"attachment"') -and ($Line.Contains('"type":"instructions"') -or $Line.Contains('"hookEvent":"SessionStart"'))) -or
        ($Line.Contains('"type":"assistant"') -and $Line.Contains('fleet-guidance check: '))
}

# The earliest mark of each kind wins, so logs read in any order, or twice, give the same answer.
function Set-GuidanceMark($Session, [string]$Kind, $At, [hashtable]$Mark) {
    if (-not (Get-Key $Session 'guide')) { $Session['guide'] = @{} }
    $Mark['at'] = if ($null -eq $At) { [long]::MaxValue } else { [long]$At }
    $had = Get-Key $Session.guide $Kind
    if (-not $had -or $Mark.at -lt [long]$had.at) { $Session.guide[$Kind] = $Mark }
}

function Add-GuidanceVerdict($Session, [string]$Kind, $At, [string]$Text, [switch]$First) {
    # A session-start hook's own output begins with the verdict: another hook that prints the words further down does not count.
    if ($First -and $Text.TrimStart() -notmatch '^fleet-guidance: ') { return }
    $m = [regex]::Match($Text, $script:GuidanceVerdict)
    if (-not $m.Success) { return }
    $v = [regex]::Match($m.Value, '\(v([0-9a-f]{8}),').Groups[1].Value
    # A newer block some other checkout delivered is the one that stays in memory.
    $kept = [regex]::Match($m.Value, 'kept newer v([0-9a-f]{8})').Groups[1].Value
    Set-GuidanceMark $Session $Kind $At @{ word = $m.Groups[1].Value; v = $(if ($kept) { $kept } elseif ($v) { $v } else { $null }) }
}

function Add-GuidanceInstructions($Session, $At, $Files) {
    $all = @(foreach ($f in @($Files)) { if ($null -ne $f) { @{ type = [string](Get-Key $f 'type'); text = [string](Get-Key $f 'content') } } })
    $user = (@($all | Where-Object { $_.type -eq 'User' } | ForEach-Object { $_.text }) -join "`n")
    $check = [regex]::Match($user, $script:GuidanceCheck).Groups[1].Value
    $full = @($all | Where-Object { $_.text -cmatch $script:GuidanceFull -and ($_.type -eq 'User' -or $_.text -cmatch $script:GuidanceOurs) })
    $kind = if ($full.Count) {
        # The check line ends the installed block: the marker without it means the block was cut short.
        if (-not $check -and $user.Contains('guidance-marker: fleet-full')) { 'partial' } else { 'full' }
    }
    elseif ($check -or $user -cmatch $script:GuidanceOurs) { 'partial' }
    elseif (@($all | Where-Object { $_.text -cmatch $script:GuidanceStub }).Count) { 'stub' }
    else { 'none' }
    Set-GuidanceMark $Session 'load' $At @{ kind = $kind; check = $(if ($check) { $check } else { $null }) }
}

# One log entry of a session's own loop (never a subagent's).
function Add-GuidanceEntry($Session, $Entry) {
    $at = ConvertTo-Epoch (Get-Key $Entry 'timestamp')
    switch ([string](Get-Key $Entry 'type')) {
        'attachment' {
            $a = Get-Key $Entry 'attachment'
            if ((Get-Key $a 'type') -eq 'instructions') { Add-GuidanceInstructions $Session $at (Get-Key $a 'files') }
            elseif ((Get-Key $a 'hookEvent') -eq 'SessionStart') {
                $texts = @((Get-Key $a 'stdout'), (@(Get-Key $a 'content') -join "`n"), (Get-Key (Get-Key (Get-Key $a 'response') 'hookSpecificOutput') 'additionalContext'))
                $out = [string](Get-Key $a 'stdout')
                if ($out.StartsWith('{')) {
                    try { $texts += Get-Key (Get-Key ($out | ConvertFrom-Json -AsHashtable) 'hookSpecificOutput') 'additionalContext' }
                    catch { Write-Verbose 'a hook output that is not JSON' }
                }
                foreach ($text in $texts) { if ($text) { Add-GuidanceVerdict $Session 'hook' $at ([string]$text) -First } }
            }
        }
        # A cloud history has no attachments: its hook answers and its environment's setup log are what there is.
        'system' {
            if ((Get-Key $Entry 'subtype') -eq 'hook_response' -and (Get-Key $Entry 'hook_event') -eq 'SessionStart') {
                Add-GuidanceVerdict $Session 'hook' $at ([string](Get-Key $Entry 'stdout')) -First
            }
        }
        # The setup script runs before the session, so its verdict counts only where no session-start hook's is seen.
        'env_manager_log' { Add-GuidanceVerdict $Session 'setup' $at ([string](Get-Key (Get-Key (Get-Key $Entry 'data') 'extra') 'output')) }
        'assistant' {
            foreach ($block in @(Get-Key (Get-Key $Entry 'message') 'content')) {
                # A reply is text, or, where a thread answers through a tool (Duet's do), that tool's message.
                $said = @(switch ([string](Get-Key $block 'type')) {
                        'text' { Get-Key $block 'text' }
                        'tool_use' { if ([string](Get-Key $block 'name') -match '__reply$') { $given = Get-Key $block 'input'; Get-Key $given 'text'; Get-Key $given 'message' } }
                    })
                foreach ($text in $said) {
                    $m = [regex]::Match([string]$text, $script:GuidanceEcho)
                    if ($m.Success) { Set-GuidanceMark $Session 'echo' $at @{ v = $m.Groups[1].Value } }
                }
            }
        }
    }
}

# The version table by check value: the first version that has it, and whether any that has it is the test's shorter file.
function Get-GuidanceChecks($Versions) {
    $out = @{}
    foreach ($v in @(if ($Versions) { $Versions.Keys })) {
        $check = [string]$Versions[$v].check
        if (-not $out.Contains($check)) { $out[$check] = @{ v = $v; trimmed = $false } }
        if (Get-Key $Versions[$v] 'trimmed') { $out[$check].trimmed = $true }
    }
    $out
}

# What a session's marks come to: @{ state; v; at }. state is installed, current or loaded (all of it loaded: the hook
# wrote it at this start, found it in place, or said nothing), trimmed (all of the guidance test's shorter file),
# unconfirmed (the hook or the setup script says it is in place, and nothing shows the session loading it), partial,
# stub, missing, skipped or nothing; v the version id loaded and at the time it was published, each only where known.
# $Versions maps a version id to @{ check; at; trimmed }.
# $Checks is what Get-GuidanceChecks makes of $Versions, for a caller that asks about many sessions.
function Get-GuidanceFacts($Session, $Versions, $Checks) {
    $g = Get-Key $Session 'guide'
    if (-not $g) { return @{ state = $null; v = $null; at = $null } }
    if ($null -eq $Checks) { $Checks = Get-GuidanceChecks $Versions }
    $hook = (Get-Key $g 'hook') ?? (Get-Key $g 'setup')
    $load = Get-Key $g 'load'
    $word = [string](Get-Key $hook 'word')
    $kind = [string](Get-Key $load 'kind')
    $echo = [string](Get-Key (Get-Key $g 'echo') 'v')
    # A value the model quotes counts only where it is a check value on record: the one it loaded, or a version's.
    $quoted = if ($echo -match '^[0-9a-f]{8}$' -and ($echo -eq [string](Get-Key $load 'check') -or $Checks.Contains($echo))) { $echo } else { '' }
    $told = if ($word -in 'installed', 'current') { $word } else { 'loaded' }
    # The test's shorter file lacks the heading the full one is known by, so its check value names it.
    $seen = [string](Get-Key $load 'check'); if (-not $seen) { $seen = $quoted }
    $trimmed = $seen -and $Checks.Contains($seen) -and $Checks[$seen].trimmed
    $state = if ($word -eq 'DEGRADED') { 'partial' }
    elseif ($trimmed) { 'trimmed' }
    elseif ($kind -eq 'full') { $told }
    elseif ($word -eq 'skipped') { 'skipped' }
    elseif ($quoted) { $told }
    elseif ($kind -eq 'partial') { 'partial' }
    elseif ($kind -eq 'stub') { 'stub' }
    elseif ($kind -eq 'none') { 'missing' }
    # The session's own answer that it saw no check value outweighs the hook's word.
    elseif ($echo -eq 'none') { 'missing' }
    elseif ($word) { 'unconfirmed' }
    else { $null }
    $v = $null; $published = $null
    if ($state -in 'installed', 'current', 'loaded', 'trimmed') {
        $check = [string](Get-Key $load 'check'); if (-not $check) { $check = $quoted }
        # The version of what the session saw; where its check value is not on record, the one the hook named.
        if ($check -and $Checks.Contains($check)) { $v = $Checks[$check].v }
        if (-not $v -and (-not $check -or $word -in 'installed', 'current')) { $v = Get-Key $hook 'v' }
        if ($v -and $Versions) { $published = Get-Key (Get-Key $Versions $v) 'at' }
    }
    @{ state = $state; v = $v; at = $published }
}

# One git command that cannot outlast the run: killed at $Deadline. $Given is written to its input. Returns its output's bytes.
function Invoke-GuidanceGit {
    param([string[]]$Arguments, [datetime]$Deadline, [string]$Given)
    $info = [Diagnostics.ProcessStartInfo]::new('git')
    # Never prompt, in a terminal or a credential window, and give up on a stalled transfer.
    foreach ($a in @('-c', 'credential.interactive=false', '-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=20') + $Arguments) { $info.ArgumentList.Add($a) }
    $info.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $info.RedirectStandardInput = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($info)
    try {
        $into = [IO.MemoryStream]::new()
        $out = $p.StandardOutput.BaseStream.CopyToAsync($into)
        $null = $p.StandardError.ReadToEndAsync()
        $left = { [int][Math]::Max(0, ($Deadline - [datetime]::UtcNow).TotalMilliseconds) }
        $late = { try { $p.Kill($true) } catch { $null = $_ }; throw [TimeoutException]::new('git ran out of time') }
        if ($Given) {
            # Handed over without waiting past the deadline: a git that stopped reading must not hold the run.
            $bytes = [Text.Encoding]::UTF8.GetBytes($Given)
            $fed = $true
            # A git that has already gone says why with its exit code, below.
            try { $fed = $p.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length).Wait((& $left)) } catch { $null = $_ }
            if (-not $fed) { & $late }
        }
        try { $p.StandardInput.Close() } catch { $null = $_ }
        if (-not $p.WaitForExit((& $left))) { & $late }
        $null = $out.GetAwaiter().GetResult()
        if ($p.ExitCode -ne 0) { throw "git failed ($($p.ExitCode))" }
        , $into.ToArray()
    }
    finally { $p.Dispose() }
}

# The version table: every text the guidance file has had, by the version id the hook gives it (the first 8 hex of its
# sha256; the check value is the last 8), with LF line ends and with CRLF, since a Windows checkout installs the latter.
# `at` is when main first held that text (its first-parent commit), null for one only a branch held. Read from a bare
# clone kept beside the table, which is fetched only when a session names an id the table lacks: at most hourly, and for
# an id no read has found (an uncommitted edit, say) at most daily. A free read of a public repository; no model is
# asked. All of its git commands together get $TimeoutSeconds. A failure leaves the table as it was. `files` in the
# table is the list of files it was read from: when that list changes, the ids no read had found are asked for again.
function Update-GuidanceVersions {
    param([string]$Dir, [string]$Repo = $script:GuidanceRepoUrl, [string[]]$Wanted = @(), [datetimeoffset]$Now, [int]$TimeoutSeconds = 25, [scriptblock]$BeforeGit)
    $path = Join-Path $Dir 'guidance-versions.json'
    $table = $null
    if (Test-Path -LiteralPath $path) {
        try { $table = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable }
        catch { Write-Warning 'timeline: the guidance version table is unreadable; read again' }
    }
    if ($table -isnot [Collections.IDictionary] -or (Get-Key $table 'versions') -isnot [Collections.IDictionary]) { $table = @{ tried = $null; versions = @{}; unfound = @{} } }
    $versions = $table.versions
    if ((Get-Key $table 'unfound') -isnot [Collections.IDictionary]) { $table['unfound'] = @{} }
    # The full guidance, where it lived before, and the guidance test's shorter file.
    $short = 'experiments/trimmed-guidance/base-trimmed.md'
    $files = 'agents-md/base.md', '.claude/hooks/fleet-guidance.md', $short
    if ((@(Get-Key $table 'files') -join ' ') -cne ($files -join ' ') -and $table.unfound.Count) {
        # Saved at once: the sealed weeks' fill reads the saved list to tell whether every id has been looked for.
        $table['unfound'] = @{}
        Write-JsonFile $table $path
    }
    $unfound = $table.unfound
    $checks = @($versions.Values | ForEach-Object { $_.check })
    $at = $Now.ToUnixTimeSeconds()
    $unknown = @($Wanted | Where-Object { $_ -and -not $versions.Contains($_) -and $checks -notcontains $_ -and (-not $unfound.Contains($_) -or $at - [long]$unfound[$_] -ge 86400) })
    $tried = ConvertTo-Epoch (Get-Key $table 'tried')
    if (-not $unknown.Count -or ($null -ne $tried -and $at - $tried -lt 3600)) { return $versions }
    # Saved before git starts, so a run that is stopped partway does not try again at once.
    $table['tried'] = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    Write-JsonFile $table $path
    # What the run has read is saved first: git may take a while.
    if ($BeforeGit) { & $BeforeGit }
    $clone = Join-Path $Dir 'agent-guidance.git'
    $had = Test-Path -LiteralPath (Join-Path $clone 'HEAD')
    try {
        $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
        $text = { param([string[]]$Arguments) [Text.Encoding]::UTF8.GetString((Invoke-GuidanceGit -Arguments $Arguments -Deadline $deadline)) -split "`n" }
        if ($had) { $null = & $text @('-C', $clone, 'fetch', '--quiet', 'origin', '+refs/heads/*:refs/heads/*') }
        else {
            if (Test-Path -LiteralPath $clone) { Remove-Item -LiteralPath $clone -Recurse -Force }
            $null = & $text @('clone', '--quiet', '--bare', '--', $Repo, $clone)
        }
        $main = @{}
        $shorts = [Collections.Generic.HashSet[string]]::new()
        $when = $null
        # Oldest first, so the first commit to hold a text names it.
        foreach ($line in & $text (@('-C', $clone, 'log', '--first-parent', '--diff-merges=first-parent', '--reverse', '--raw', '--no-abbrev', '--format=C %ct', 'HEAD', '--') + $files)) {
            if ($line -match '^C (\d+)$') { $when = [long]$Matches[1] }
            elseif ($line -match '^:\S+ \S+ \S+ ([0-9a-f]{40}) ' -and $Matches[1] -notmatch '^0+$' -and -not $main.Contains($Matches[1])) { $main[$Matches[1]] = $when }
        }
        $blobs = [Collections.Generic.HashSet[string]]::new()
        foreach ($line in & $text (@('-C', $clone, 'log', '--all', '--raw', '--no-abbrev', '--format=format:C', '--') + $files)) {
            if ($line -match '^:\S+ \S+ \S+ ([0-9a-f]{40}) ' -and $Matches[1] -notmatch '^0+$') {
                $null = $blobs.Add($Matches[1])
                if ($line.EndsWith("`t$short", [StringComparison]::Ordinal)) { $null = $shorts.Add($Matches[1]) }
            }
        }
        foreach ($blob in $main.Keys) { $null = $blobs.Add($blob) }
        # All of them from one process: "<id> blob <size>", the bytes, a newline.
        $all = Invoke-GuidanceGit -Arguments @('-C', $clone, 'cat-file', '--batch') -Deadline $deadline -Given ((@($blobs) -join "`n") + "`n")
        $latin = [Text.Encoding]::Latin1
        $found = @{}
        $pos = 0
        while ($pos -lt $all.Length) {
            $end = [Array]::IndexOf($all, [byte]10, $pos)
            if ($end -lt 0) { break }
            $head = $latin.GetString($all, $pos, $end - $pos).Split(' ')
            $pos = $end + 1
            if ($head.Count -ne 3) { continue }
            $size = [int]$head[2]
            $body = $latin.GetString($all, $pos, $size).Replace("`r`n", "`n")
            $pos += $size + 1
            foreach ($form in $body, $body.Replace("`n", "`r`n")) {
                $hex = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($latin.GetBytes($form))).ToLowerInvariant()
                $id = $hex.Substring(0, 8)
                $first = Get-Key $main $head[0]
                $was = Get-Key $found $id
                if (-not $was -or ($null -ne $first -and ($null -eq $was.at -or $first -lt $was.at))) {
                    $found[$id] = @{ check = $hex.Substring(56); at = $first }
                    if ($shorts.Contains($head[0])) { $found[$id]['trimmed'] = $true }
                }
            }
        }
        foreach ($id in $found.Keys) { $versions[$id] = $found[$id] }
        $table['files'] = $files
        $checks = @($versions.Values | ForEach-Object { $_.check })
        foreach ($id in $unknown) { if (-not $versions.Contains($id) -and $checks -notcontains $id) { $unfound[$id] = $at } else { $unfound.Remove($id) } }
    }
    catch {
        Write-Warning "timeline: the guidance versions could not be read ($($_.Exception.GetType().Name))"
        # A clone that never finished would be in the way of the next one.
        if (-not $had -and (Test-Path -LiteralPath $clone)) { Remove-Item -LiteralPath $clone -Recurse -Force -ErrorAction SilentlyContinue }
    }
    Write-JsonFile $table $path
    $versions
}

# The version ids and check values the sessions on record name.
function Get-GuidanceWanted($State) {
    @(foreach ($s in $State.sessions.Values) {
            $g = Get-Key $s 'guide'
            if (-not $g) { continue }
            foreach ($k in 'hook', 'setup') { Get-Key (Get-Key $g $k) 'v' }
            Get-Key (Get-Key $g 'load') 'check'
            $e = [string](Get-Key (Get-Key $g 'echo') 'v'); if ($e -ne 'none') { $e }
        }) | Where-Object { $_ } | Sort-Object -Unique
}

# Cloud sessions read before guidance marks were kept get them from the first page of their log, and, where that page
# holds none (a compacted log starts late), from the first page of their history. Newest first, with the time the run has
# left. cloud_unguided counts the ones still to ask, for the page to say so.
function Update-CloudGuidance {
    param($State, [scriptblock]$Fetch, [scriptblock]$FetchMany, [Diagnostics.Stopwatch]$Watch, [double]$BudgetSeconds, [int]$Batch = 16)
    $todo = @($State.cloud.Keys | Where-Object { $State.cloud[$_].at -and -not (Get-Key $State.cloud[$_] 'guided') -and $State.sessions.Contains($_) } |
            Sort-Object -Property @{ e = { [long]$State.cloud[$_].at }; Descending = $true }, @{ e = { $_ } })
    $State['cloud_unguided'] = $todo.Count
    $firstPath = { param($id) (Get-CloudLogPath $id $false $null) -replace 'limit=1000', 'limit=200' }
    $apply = {
        param($id, $r, [bool]$History)
        foreach ($row in @(Get-Key $r.body 'data')) {
            $e = if ($History) { ConvertFrom-CloudHistoryRow $row } else { Get-Key $row 'payload' }
            if ($e -isnot [Collections.IDictionary] -or (Get-Key $e 'agentId') -or (Get-Key $e 'isSidechain')) { continue }
            if (-not (Get-Key $e 'timestamp')) { $e['timestamp'] = Get-Key $row 'created_at' }
            Add-GuidanceEntry $State.sessions[$id] $e
        }
    }
    for ($i = 0; $i -lt $todo.Count; $i += $Batch) {
        if ($Watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { return }
        $ids = @($todo[$i..([Math]::Min($todo.Count, $i + $Batch) - 1)])
        $paths = @($ids | ForEach-Object { & $firstPath $_ })
        $got = @(if ($FetchMany -and $ids.Count -gt 1) { & $FetchMany $paths } else { $paths | ForEach-Object { & $Fetch $_ } })
        for ($j = 0; $j -lt $ids.Count; $j++) {
            $id = $ids[$j]; $r = $got[$j]
            if ($null -eq $r) { continue }
            if ($r.status -in 401, 429) { return }
            # A session that keeps failing is given up on, like a history, so it does not stay counted.
            $failed = { $State.cloud[$id]['guide_tries'] = 1 + [int](Get-Key $State.cloud[$id] 'guide_tries')
                if ($State.cloud[$id].guide_tries -ge $script:HistoryTries) { $State.cloud[$id]['guided'] = $true; $State['cloud_unguided']-- } }
            if ($r.status -notin 200, 400, 403, 404) { & $failed; continue }
            if ($r.status -eq 200) { & $apply $id $r $false }
            # Some logs are refused there (Duet's, often) or hold no mark: the history's first page is asked then.
            $g = Get-Key $State.sessions[$id] 'guide'
            if (-not (Get-Key $g 'hook') -and -not (Get-Key $g 'load') -and -not (Get-Key $g 'echo')) {
                if ($Watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { return }
                $h = & $Fetch (Get-CloudHistoryPath $id $null)
                if ($h.status -in 401, 429) { return }
                if ($h.status -eq 200) { & $apply $id $h $true } elseif ($h.status -notin 400, 403, 404) { & $failed; continue }
            }
            $State.cloud[$id]['guided'] = $true
            $State['cloud_unguided']--
        }
    }
}

# ---------- guidance in sealed weeks ----------
# Weeks sealed before the guidance marks were kept can still be given them, from the transcripts and cloud logs that
# are left (see tools/fill-sealed-guidance.ps1). Only `guide`, `guide_v` and `guide_at` are added to a sealed week's
# sessions that have no `guide`; everything else in it stays, the file as it was is copied to before-guidance/ first,
# and a session with no evidence stays "Not recorded".

# The sessions of the sealed weeks that have no `guide`, as id -> @{ key; root }. A sealed week names a session by a
# hash of its id; the id itself is in the raw files.
function Get-SealedSessions([string]$ArchiveDir) {
    $ids = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'raw-*.json' -File)) {
        # By type only: a parser's message can quote the path to a value, which would name a session.
        try { $raw = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 20 }
        catch { throw "timeline: $($file.Name) could not be read ($($_.Exception.GetType().Name))" }
        $sessions = Get-Key $raw 'sessions'
        if ($sessions) { foreach ($id in $sessions.Keys) { $ids[(Get-ShortHash $id)] = @{ id = $id; root = [string](Get-Key $sessions[$id] 'root') } } }
    }
    $wanted = @{}; $unmapped = 0
    foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File)) {
        $doc = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 20
        foreach ($s in @($doc.sessions)) {
            if (-not $s -or (Get-Key $s 'guide')) { continue }
            $known = $ids[[string]$s.key]
            if ($known) { $wanted[$known.id] = @{ key = [string]$s.key; root = $known.root } } else { $unmapped++ }
        }
    }
    @{ sessions = $wanted; unmapped = $unmapped }
}

# Reads the marks of the sessions in $Sessions (id -> session record) from the transcripts under $Roots. Subagents'
# files are left out, as everywhere else. Returns how many files or roots could not be read.
function Read-SealedTranscripts($Sessions, [object[]]$Roots) {
    $unread = 0
    foreach ($root in $Roots) {
        if (-not $root.ok) { $unread++; continue }
        try { $files = @(Get-TranscriptFiles $root ([datetime]::new(2000, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))) }
        catch { $unread++; Write-Warning "timeline: $($root.name) transcripts could not be listed ($($_.Exception.GetType().Name))"; continue }
        foreach ($file in $files) {
            if ($file.path -match '[\\/]subagents[\\/]') { continue }
            try {
                $reader = [IO.StreamReader]::new([IO.File]::Open($file.path, 'Open', 'Read', 'ReadWrite,Delete'))
                try {
                    while ($null -ne ($line = $reader.ReadLine())) {
                        if (-not (Test-GuidanceLine $line)) { continue }
                        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
                        catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
                        $sid = [string](Get-Key $e 'sessionId')
                        if ($sid -and $Sessions.Contains($sid) -and -not (Get-Key $e 'isSidechain')) { Add-GuidanceEntry $Sessions[$sid] $e }
                    }
                }
                finally { $reader.Dispose() }
            }
            catch { $unread++; Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
        }
    }
    $unread
}

# Asks the cloud for the marks of the sessions in $Ids that $CachePath has no answer for yet, with the same free
# read-only GETs as Update-CloudGuidance, saving as it goes. A refused login or a rate limit stops it; another run
# carries on. Returns @{ found = id -> marks or $null; left = ids still to ask }.
function Read-SealedCloud {
    param([string[]]$Ids, [string]$CachePath, [scriptblock]$Fetch, [scriptblock]$FetchMany, [int]$Chunk = 64, [scriptblock]$Report)
    $found = @{}
    if (Test-Path -LiteralPath $CachePath) { $found = Get-Content -Raw -LiteralPath $CachePath | ConvertFrom-Json -AsHashtable -Depth 20 }
    $todo = @($Ids | Where-Object { -not $found.Contains($_) } | Sort-Object)
    $left = $todo.Count
    $said = @{ stop = $false }
    $one = { param($path) $r = & $Fetch $path; if ($r -and $r.status -in 401, 429) { $said.stop = $true }; $r }.GetNewClosure()
    $many = if ($FetchMany) { { param($paths) foreach ($r in @(& $FetchMany $paths)) { if ($r -and $r.status -in 401, 429) { $said.stop = $true }; $r } }.GetNewClosure() }
    for ($i = 0; $Fetch -and $i -lt $todo.Count; $i += $Chunk) {
        $ids = @($todo[$i..([Math]::Min($todo.Count, $i + $Chunk) - 1)])
        $ask = @{ cloud = @{}; sessions = @{} }
        foreach ($id in $ids) { $ask.cloud[$id] = @{ at = 1 }; $ask.sessions[$id] = @{} }
        # A failed request is tried again within this run; one that keeps failing is not saved, so a later run asks.
        foreach ($try in 1..($script:HistoryTries)) {
            Update-CloudGuidance -State $ask -Fetch $one -FetchMany $many -Watch ([Diagnostics.Stopwatch]::StartNew()) -BudgetSeconds 600
            if ($said.stop -or -not $ask.cloud_unguided) { break }
        }
        $answered = @($ids | Where-Object { (Get-Key $ask.cloud[$_] 'guided') -and [int](Get-Key $ask.cloud[$_] 'guide_tries') -lt $script:HistoryTries })
        foreach ($id in $answered) { $found[$id] = Get-Key $ask.sessions[$id] 'guide' }
        $left -= $answered.Count
        Write-JsonFile $found $CachePath
        if ($Report) { & $Report ($todo.Count - $left) $todo.Count }
        if ($said.stop -or -not $answered.Count) { break }
    }
    @{ found = $found; left = $left }
}

# Adds what $Sessions (id -> @{ key; guide }) came to, to the sealed weeks' sessions that have no `guide`. A changed
# week is checked to differ from what it was by those fields alone before it replaces the file, and the collector's
# Send-TimelineArchive then sends it again.
function Add-SealedGuidance {
    param([string]$ArchiveDir, $Sessions, $Versions)
    $facts = @{}
    foreach ($s in $Sessions.Values) { $f = Get-GuidanceFacts $s $Versions; if ($f.state) { $facts[$s.key] = $f } }
    $options = [Text.Json.JsonSerializerOptions]::new()
    $options.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $options.TypeInfoResolver = [Text.Json.Serialization.Metadata.DefaultJsonTypeInfoResolver]::new()
    $states = @{}; $weeks = 0
    foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File | Sort-Object Name)) {
        if ($file.Name -notmatch '^block-\d{4}-\d{2}-\d{2}\.json$') { continue }
        $json = [IO.File]::ReadAllText($file.FullName)
        $doc = [Text.Json.Nodes.JsonNode]::Parse($json)
        $added = [Collections.Generic.List[object]]::new()
        foreach ($node in $doc['sessions'].AsArray()) {
            if ($node.ContainsKey('guide')) { continue }
            $f = $facts[[string]$node['key']]
            if (-not $f) { continue }
            $node.Add('guide', [Text.Json.Nodes.JsonValue]::Create([string]$f.state))
            if ($f.v) { $node.Add('guide_v', [Text.Json.Nodes.JsonValue]::Create([string]$f.v)) }
            if ($null -ne $f.at) { $node.Add('guide_at', [Text.Json.Nodes.JsonValue]::Create([long]$f.at)) }
            $added.Add($node)
            $states[$f.state] = 1 + [int]$states[$f.state]
        }
        if (-not $added.Count) { continue }
        $new = $doc.ToJsonString($options)
        # Taken out again, the two must be the same document.
        $check = [Text.Json.Nodes.JsonNode]::Parse($new)
        $had = [Text.Json.Nodes.JsonNode]::Parse($json)
        $before = $had['sessions'].AsArray()
        $after = $check['sessions'].AsArray()
        for ($i = 0; $i -lt $after.Count; $i++) {
            if ($before[$i].ContainsKey('guide')) { continue }
            foreach ($name in 'guide', 'guide_v', 'guide_at') { $null = $after[$i].Remove($name) }
        }
        if (-not [Text.Json.Nodes.JsonNode]::DeepEquals($had, $check)) { throw "timeline: $($file.Name) would have changed in more than the guidance fields" }
        $keep = Join-Path $ArchiveDir 'before-guidance'
        $null = New-Item -ItemType Directory -Force -Path $keep
        # The first copy is the original: a later run never replaces it.
        $copy = Join-Path $keep $file.Name
        if (-not (Test-Path -LiteralPath $copy)) { Copy-Item -LiteralPath $file.FullName -Destination $copy }
        $tmp = "$($file.FullName).tmp"
        [IO.File]::WriteAllText($tmp, $new + [Environment]::NewLine)
        Move-Item -LiteralPath $tmp -Destination $file.FullName -Force
        $weeks++
    }
    @{ weeks = $weeks; states = $states }
}

# All of it, once. Safe to run again: it only ever adds to sessions that still have no `guide`. Counts only are
# returned, never an id or a name.
function Update-SealedGuidance {
    param([string]$ArchiveDir, [object[]]$Roots, [datetimeoffset]$Now, [scriptblock]$Fetch,
        [scriptblock]$FetchMany, [string]$Repo = $script:GuidanceRepoUrl, [scriptblock]$Report)
    # Its own cloud answers and version table, so nothing the running collector writes is written here.
    $work = Join-Path $ArchiveDir 'guidance-fill'
    $null = New-Item -ItemType Directory -Force -Path $work
    $sealed = Get-SealedSessions $ArchiveDir
    $cloud = @($sealed.sessions.Keys | Where-Object { $sealed.sessions[$_].root -eq 'cloud' })
    $unread = Read-SealedTranscripts $sealed.sessions $Roots
    $asked = Read-SealedCloud -Ids $cloud -CachePath (Join-Path $work 'cloud.json') -Fetch $Fetch -FetchMany $FetchMany -Report $Report
    foreach ($id in $cloud) { if ($asked.found[$id]) { $sealed.sessions[$id]['guide'] = $asked.found[$id] } }
    $wanted = @(Get-GuidanceWanted @{ sessions = $sealed.sessions })
    $versions = Update-GuidanceVersions -Dir $work -Repo $Repo -Wanted $wanted -Now $Now -TimeoutSeconds 180
    # A filled session is never filled again, so nothing is written until every version named has been looked for.
    $table = Join-Path $work 'guidance-versions.json'
    $unfound = if (Test-Path -LiteralPath $table) { Get-Key (Get-Content -Raw -LiteralPath $table | ConvertFrom-Json -AsHashtable) 'unfound' }
    $checks = @($versions.Values | ForEach-Object { $_.check })
    if (@($wanted | Where-Object { -not $versions.Contains($_) -and $checks -notcontains $_ -and -not ($unfound -and $unfound.Contains($_)) }).Count) {
        throw 'timeline: the guidance versions could not be read, so nothing was filled; run again in an hour'
    }
    $done = Add-SealedGuidance -ArchiveDir $ArchiveDir -Sessions $sealed.sessions -Versions $versions
    $none = @{ local = 0; cloud = 0 }
    foreach ($id in $sealed.sessions.Keys) {
        if (-not (Get-GuidanceFacts $sealed.sessions[$id] $versions).state) { $none[$(if ($sealed.sessions[$id].root -eq 'cloud') { 'cloud' } else { 'local' })]++ }
    }
    [ordered]@{
        sessions = $sealed.sessions.Count; unmapped = $sealed.unmapped; weeks_changed = $done.weeks; filled = $done.states
        no_evidence_local = $none.local; no_evidence_cloud = $none.cloud; cloud_not_asked = $asked.left; unread_files = $unread
    }
}

# ---------- the recount of cloud tool calls ----------
# Up to 2026-12-30 every read of a cloud log added its tool calls to the rows again (see Add-AssistantEntry). Each cloud
# log is read once more from its start, into a state nothing else uses, and a row that log covers gets the counts it then
# has. Only tool counts change, and only downward. tools/recount-cloud-tools.ps1 runs it, once, on the owner's word.

# Reads the logs of $Ids, appending one line for each to $LogPath, so another run carries on where this one stopped: a
# session's id, whether its log could be read (`ok`), and its rows as [key, n, k, tools]. A session refused or gone gets
# a line without rows; one that failed gets none. A refused login or a rate limit stops the run. Returns how many are left.
# With $Requests (session id -> request id -> the key of the row on record that counted it), the tools are filed under
# those rows instead, and n is how many of a row's requests the log still has.
function Read-CloudRecount {
    param([string[]]$Ids, [string]$LogPath, [scriptblock]$Fetch, [scriptblock]$FetchMany, [int]$Batch = 8, [double]$BudgetSeconds = 3600, [scriptblock]$Report, $Requests)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $have = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (Test-Path -LiteralPath $LogPath) { foreach ($line in [IO.File]::ReadLines($LogPath)) { if ($line -match '^\{"id":"([^"]+)".*\}$') { $null = $have.Add($Matches[1]) } } }
    $todo = @($Ids | Where-Object { -not $have.Contains($_) } | Sort-Object)
    $left = $todo.Count
    for ($i = 0; $Fetch -and $i -lt $todo.Count; $i += $Batch) {
        if ($watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { break }
        $ids = @($todo[$i..([Math]::Min($todo.Count, $i + $Batch) - 1)])
        $ready = @{}
        if ($FetchMany) {
            $paths = @(foreach ($id in $ids) { Get-CloudLogPath $id $false ''; Get-CloudLogPath $id $true ''; Get-CloudHistoryPath $id '' })
            $got = @(& $FetchMany $paths)
            if ($got.Count -eq $paths.Count) { for ($j = 0; $j -lt $paths.Count; $j++) { if ($got[$j] -and $got[$j].status) { $ready[$paths[$j]] = $got[$j] } } }
        }
        foreach ($id in $ids) {
            $own = New-TimelineState
            $record = @{ id = '1'; first = $false; cursor = $null; sub_cursor = $null; at = 0 }
            if ($Requests) {
                $own['recount'] = $true
                foreach ($rid in $Requests[$id].get_Keys()) {
                    $key = $Requests[$id][$rid]
                    # No output count is below 0, so the first line of the request read raises `o`: that is how it is known to be there.
                    $own.seen[$rid] = @{ f = '1'; k = $key; o = -1L; t = '' }
                    $own.rows[$key] = @{ n = 0; k = @(0, 0, 0, 0, 0); tools = @{}; skills = @() }
                }
            }
            # A long log takes several rounds; one that keeps failing is left for another run.
            $status = 0
            foreach ($round in 1..20) {
                $status = Update-FromCloudSession -State $own -Session @{ id = $id; at = 1 } -Record $record -Fetch $Fetch -Ready $ready
                if ($status -ne 206) { break }
            }
            if ($status -in 401, 429) { return $left }
            if ($status -notin 200, 403, 404) { continue }
            # Update-FromCloudSession lets a history that is refused or gone pass as read. The rows it could not fill
            # hold fewer requests than the ones on record, and Get-RecountedTools leaves those alone.
            $rows = @(if ($status -eq 200) { foreach ($key in $own.rows.get_Keys()) { $x = $own.rows[$key]; , @($key, [int]$x.n, [long[]]@($x.k), $x.tools) } })
            if ($Requests) {
                $met = @{}
                foreach ($rid in $Requests[$id].get_Keys()) { if ($own.seen[$rid].o -ge 0) { $met[$own.seen[$rid].k] = 1 + [int]$met[$own.seen[$rid].k] } }
                $rows = @(foreach ($key in $met.get_Keys()) { , @($key, [int]$met[$key], @(), $own.rows[$key].tools) })
            }
            [IO.File]::AppendAllText($LogPath, ([ordered]@{ id = $id; ok = $status -eq 200; rows = $rows } | ConvertTo-Json -Depth 6 -Compress) + "`n")
            $left--
        }
        if ($Report) { & $Report ($todo.Count - $left) $todo.Count }
    }
    $left
}

# What Read-CloudRecount wrote, by the part of a row's key that every form of it shares (time|session|agent|model).
function Get-RecountIndex([string]$LogPath) {
    $by = @{}
    foreach ($line in [IO.File]::ReadLines($LogPath)) {
        # A line cut short by a stop is read again by the next run, and is not used here.
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 8 } catch { Write-Verbose 'skipped a line cut short'; continue }
        foreach ($row in @($e.rows)) {
            if ($null -eq $row) { continue }
            $p = ([string]$row[0]).Split('|')
            if ($p[4] -eq 'advisor') { continue }
            $group = $p[0..3] -join '|'
            if (-not $by.ContainsKey($group)) { $by[$group] = [Collections.Generic.List[object]]::new() }
            $by[$group].Add(@{ n = [int]$row[1]; k = ($row[2] -join ','); tools = $row[3] })
        }
    }
    $by
}

# The tools of a row on record as the log read again has them, or $null when the two cannot be matched. $Row is
# @{ n; k }, $Alone says no other row on record shares its time, session, agent and model. A row with the same tokens is
# the same row; else a row alone in its group is all of what the log has there, unless the log has fewer requests.
function Get-RecountedTools($Fresh, $Row, [bool]$Alone) {
    if (-not $Fresh) { return $null }
    $k = $Row.k -join ','
    $same = @($Fresh | Where-Object { $_.n -eq $Row.n -and $_.k -eq $k })
    if ($same.Count -eq 1) { return , $same[0].tools }
    if (-not $Alone -or [int]($Fresh | ForEach-Object { $_.n } | Measure-Object -Sum).Sum -lt $Row.n) { return $null }
    $sum = @{}
    foreach ($f in $Fresh) { foreach ($name in $f.tools.get_Keys()) { $sum[$name] = [int]$sum[$name] + [int]$f.tools[$name] } }
    , $sum
}

# The requests of the rows in $Keys, as Read-CloudRecount takes them: session id -> request id -> row key.
function Get-RecountRequests($State, [string[]]$Keys) {
    $want = [Collections.Generic.HashSet[string]]::new([string[]]@($Keys), [StringComparer]::Ordinal)
    $out = @{}
    foreach ($rid in $State.seen.get_Keys()) {
        $key = [string]$State.seen[$rid].k
        if (-not $want.Contains($key)) { continue }
        $id = $key.Split('|')[1]
        if (-not $out.ContainsKey($id)) { $out[$id] = @{} }
        $out[$id][$rid] = $key
    }
    $out
}

# What a read by request wrote: row key -> @{ n; tools }.
function Get-RequestIndex([string]$LogPath) {
    $by = @{}
    if (-not (Test-Path -LiteralPath $LogPath)) { return $by }
    foreach ($line in [IO.File]::ReadLines($LogPath)) {
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 8 } catch { Write-Verbose 'skipped a line cut short'; continue }
        foreach ($row in @($e.rows)) { if ($null -ne $row) { $by[[string]$row[0]] = @{ n = [int]$row[1]; tools = $row[3] } } }
    }
    $by
}

# The rows still in the working state that the recount changes, as key -> tools, for the collector to take up (see
# Use-ToolRecount): a running collector writes that file itself. Rows from $Until on are left out. A row that $Index
# cannot place is looked up in $ByRequest, which must hold all of its requests. `open` lists the rows neither has, and
# `right` holds every row that was placed, for the sealed weeks that show the same rows.
function Get-StateRecount($State, $Index, [long]$Until, $ByRequest = @{}) {
    $groups = @{}; $rows = [Collections.Generic.List[object]]::new()
    foreach ($key in $State.rows.get_Keys()) {
        $p = $key.Split('|')
        if (-not $p[1].StartsWith('cse_') -or $p[4] -eq 'advisor' -or [long]$p[0] -ge $Until) { continue }
        # A harness role's rows come from a run's summary, not from the session's log.
        if ($p[2] -and (Get-Key $State.agents[$p[2]] 'harness')) { continue }
        $group = $p[0..3] -join '|'
        $groups[$group] = 1 + [int]$groups[$group]
        if ($State.rows[$key].tools.Count) { $rows.Add(@($key, $group)) }
    }
    $out = @{ rows = @{}; checked = $rows.Count; unmatched = 0; before = 0L; after = 0L; open = [Collections.Generic.List[string]]::new(); right = @{} }
    foreach ($pair in $rows) {
        $r = $State.rows[$pair[0]]
        $was = [long]($r.tools.get_Values() | Measure-Object -Sum).Sum
        $out.before += $was
        $fresh = Get-RecountedTools $Index[$pair[1]] $r ($groups[$pair[1]] -eq 1)
        if ($null -eq $fresh) { $found = $ByRequest[$pair[0]]; if ($found -and $found.n -ge [int]$r.n) { $fresh = $found.tools } }
        if ($null -eq $fresh) { $out.unmatched++; $out.open.Add($pair[0]); $out.after += $was; continue }
        $new = Get-LowerTools $r.tools $fresh
        $now = [long]($new.get_Values() | Measure-Object -Sum).Sum
        $out.after += $now
        if (-not $out.right.ContainsKey($pair[1])) { $out.right[$pair[1]] = [Collections.Generic.List[object]]::new() }
        $out.right[$pair[1]].Add(@{ n = [int]$r.n; k = (@($r.k) -join ','); tools = $new })
        if ($now -ne $was) { $out.rows[$pair[0]] = $new }
    }
    $out
}

# Each tool of $Old at the lower of its two counts; one the other does not have goes.
function Get-LowerTools($Old, $New) {
    $out = @{}
    foreach ($name in $Old.get_Keys()) { $n = [Math]::Min([int]$Old[$name], [int](Get-Key $New $name)); if ($n -gt 0) { $out[$name] = $n } }
    $out
}

# Takes up a recount left in the config folder. Taken up twice it changes nothing more, so the file is removed only after
# the state is saved.
function Use-ToolRecount($State, [string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $given = Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable -Depth 6
    foreach ($key in $given.rows.get_Keys()) {
        if ($State.rows.Contains($key)) { $State.rows[$key].tools = Get-LowerTools $State.rows[$key].tools $given.rows[$key] }
    }
    $true
}

# The same for the sealed weeks. Without -Apply it only counts. A changed week is checked to differ from what it was in
# its rows' tools alone, and is kept as it was in before-tool-recount. $Right holds the rows the working state still has.
function Update-SealedTools {
    param([string]$ArchiveDir, $Index, $Names, [switch]$Apply, $Right = @{})
    $options = [Text.Json.JsonSerializerOptions]::new()
    $options.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $options.TypeInfoResolver = [Text.Json.Serialization.Metadata.DefaultJsonTypeInfoResolver]::new()
    # Agents are in a sealed week by the short hash of their id.
    $hashes = @{ '' = '' }
    $hashed = {
        param($Groups)
        $to = @{}
        foreach ($group in $Groups.get_Keys()) {
            $p = $group.Split('|')
            if (-not $hashes.ContainsKey($p[2])) { $hashes[$p[2]] = Get-ShortHash $p[2] }
            $to["$($p[0])|$($p[1])|$($hashes[$p[2]])|$($p[3])"] = $Groups[$group]
        }
        $to
    }
    $byHash = & $hashed $Index; $rightByHash = & $hashed $Right
    $weeks = [Collections.Generic.List[object]]::new()
    foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File | Sort-Object Name)) {
        if ($file.Name -notmatch '^block-(?<day>\d{4}-\d{2}-\d{2})\.json$') { continue }
        $day = $Matches.day
        $json = [IO.File]::ReadAllText($file.FullName)
        $doc = $json | ConvertFrom-Json -AsHashtable -Depth 20
        $groups = @{}; $rows = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt @($doc.rows).Count; $i++) {
            $x = $doc.rows[$i]
            $id = $Names[[string]$doc.sessions[$x[1]].key]
            $agent = if ($x[2] -ge 0) { $doc.agents[$x[2]] }
            if (-not $id -or ($agent -and (Get-Key $agent 'harness')) -or $doc.efforts[$x[4]] -eq 'advisor') { continue }
            $group = "$($x[0])|$id|$(if ($agent) { $agent.key })|$($doc.models[$x[3]])"
            $groups[$group] = 1 + [int]$groups[$group]
            if (@($x[13]).Count) { $rows.Add(@($i, $group)) }
        }
        $w = [ordered]@{ week = $day; checked = $rows.Count; unmatched = 0; changed = 0; before = 0L; after = 0L }
        $changes = @{}
        foreach ($pair in $rows) {
            $x = $doc.rows[$pair[0]]
            $old = @{}; foreach ($t in $x[13]) { $old[[string]$t[0]] = [int]$old[[string]$t[0]] + [int]$t[1] }
            $was = [long]($old.get_Values() | Measure-Object -Sum).Sum
            $w.before += $was
            $row = @{ n = [int]$x[5]; k = @($x[6..10]) }
            $fresh = Get-RecountedTools $rightByHash[$pair[1]] $row $false
            if ($null -eq $fresh) { $fresh = Get-RecountedTools $byHash[$pair[1]] $row ($groups[$pair[1]] -eq 1) }
            if ($null -eq $fresh) { $w.unmatched++; $w.after += $was; continue }
            # The five most used, as ConvertTo-TimelineDocument lists them. A name the week did not list can only be one
            # that was cut off by the five.
            $new = @($fresh.GetEnumerator() | Sort-Object -Property @{ e = { $_.Value }; Descending = $true }, @{ e = { $_.Key } } | Select-Object -First 5 | ForEach-Object {
                    $name = $_.Key -replace '^mcp__.*__', ''
                    if ($old.ContainsKey($name)) { , @($name, [Math]::Min($old[$name], [int]$_.Value)) } elseif (@($x[13]).Count -ge 5) { , @($name, [int]$_.Value) }
                })
            $now = 0L; foreach ($t in $new) { $now += $t[1] }
            # Never upward.
            if ($now -ge $was) { $w.after += $was; continue }
            $w.after += $now; $w.changed++
            $changes[$pair[0]] = $new
        }
        $weeks.Add($w)
        if (-not $Apply -or -not $changes.Count) { continue }
        $node = [Text.Json.Nodes.JsonNode]::Parse($json)
        foreach ($i in $changes.get_Keys()) {
            $list = [Text.Json.Nodes.JsonArray]::new()
            foreach ($t in $changes[$i]) {
                $one = [Text.Json.Nodes.JsonArray]::new()
                $one.Add([Text.Json.Nodes.JsonNode][Text.Json.Nodes.JsonValue]::Create([string]$t[0])); $one.Add([Text.Json.Nodes.JsonNode][Text.Json.Nodes.JsonValue]::Create([int]$t[1]))
                $list.Add([Text.Json.Nodes.JsonNode]$one)
            }
            $node['rows'][$i][13] = $list
        }
        $text = $node.ToJsonString($options)
        # With the old tools put back, the two must be the same document.
        $check = [Text.Json.Nodes.JsonNode]::Parse($text); $had = [Text.Json.Nodes.JsonNode]::Parse($json)
        foreach ($i in $changes.get_Keys()) { $check['rows'][$i][13] = $had['rows'][$i][13].DeepClone() }
        if (-not [Text.Json.Nodes.JsonNode]::DeepEquals($had, $check)) { throw "timeline: $($file.Name) would have changed in more than its tool counts" }
        $keep = Join-Path $ArchiveDir 'before-tool-recount'
        $null = New-Item -ItemType Directory -Force -Path $keep
        # The first copy is the original: a later run never replaces it.
        $copy = Join-Path $keep $file.Name
        if (-not (Test-Path -LiteralPath $copy)) { Copy-Item -LiteralPath $file.FullName -Destination $copy }
        $tmp = "$($file.FullName).tmp"
        [IO.File]::WriteAllText($tmp, $text + [Environment]::NewLine)
        Move-Item -LiteralPath $tmp -Destination $file.FullName -Force
    }
    , $weeks.ToArray()
}

# All of it. Without -Apply it reads the logs into archive/tool-recount and says what would change; nothing else is
# written. Returns counts only, never an id or a name.
function Update-CloudToolCounts {
    param([string]$ConfigDir, [string]$ArchiveDir, [datetimeoffset]$Now, [scriptblock]$Fetch, [scriptblock]$FetchMany, [double]$BudgetSeconds = 3600, [switch]$Apply, [scriptblock]$Report)
    $work = Join-Path $ArchiveDir 'tool-recount'
    $null = New-Item -ItemType Directory -Force -Path $work
    try { $lock = [IO.File]::Open((Join-Path $work 'lock'), 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] { throw 'timeline: another recount is running' }
    try {
        $log = Join-Path $work 'logs.jsonl'
        # Set once: the calls made before it are the ones counted too often, and every run must agree on it. An hour back,
        # since a session can be in the middle of a request.
        $mark = Join-Path $work 'until'
        if (-not (Test-Path -LiteralPath $mark)) { Set-Content -LiteralPath $mark -Value ($Now.ToUnixTimeSeconds() - 3600) }
        $until = [long](Get-Content -Raw -LiteralPath $mark)
        $path = Join-Path $ConfigDir 'timeline-state.json'
        $state = if (Test-Path -LiteralPath $path) { Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable -Depth 20 } else { throw 'timeline: there is no state to recount' }
        # The ids behind the sealed weeks' sessions, which those name by the short hash of the id.
        $names = @{}; $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $note = { param($Id) if ($Id.StartsWith('cse_')) { $names[(Get-ShortHash $Id)] = $Id } }
        foreach ($id in $state.sessions.get_Keys()) { & $note $id }
        foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'raw-*.json' -File)) {
            $sessions = Get-Key (Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 20) 'sessions'
            if ($sessions) { foreach ($id in $sessions.get_Keys()) { & $note $id } }
        }
        foreach ($key in $state.rows.get_Keys()) { $p = $key.Split('|'); if ($p[1].StartsWith('cse_') -and [long]$p[0] -lt $until -and $state.rows[$key].tools.Count) { $null = $ids.Add($p[1]) } }
        foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File)) {
            $doc = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 20
            foreach ($x in @($doc.rows)) { if ($x -and @($x[13]).Count) { $id = $names[[string]$doc.sessions[$x[1]].key]; if ($id) { $null = $ids.Add($id) } } }
        }
        $left = Read-CloudRecount -Ids @($ids) -LogPath $log -Fetch $Fetch -FetchMany $FetchMany -BudgetSeconds $BudgetSeconds -Report $Report
        $out = [ordered]@{ sessions = $ids.Count; left_to_read = $left; applied = $false }
        if (-not (Test-Path -LiteralPath $log)) { return $out }
        # A log not read yet leaves its rows as they are, for another run.
        $index = Get-RecountIndex $log
        $open = Get-StateRecount $state $index $until
        # The rows that could not be placed are asked for request by request: a session that has compacted since, or a row
        # filed in the older prompt bands, has the same requests in other rows.
        $second = Join-Path $work 'requests.jsonl'
        $wanted = Get-RecountRequests $state @($open.open)
        $out['left_to_read_by_request'] = Read-CloudRecount -Ids @($wanted.get_Keys()) -LogPath $second -Fetch $Fetch -FetchMany $FetchMany -BudgetSeconds $BudgetSeconds -Report $Report -Requests $wanted
        $open = Get-StateRecount $state $index $until (Get-RequestIndex $second)
        $out['open'] = [ordered]@{ checked = $open.checked; unmatched = $open.unmatched; changed = $open.rows.Count; before = $open.before; after = $open.after }
        $out['sealed'] = Update-SealedTools -ArchiveDir $ArchiveDir -Index $index -Names $names -Apply:$Apply -Right $open.right
        if ($Apply) {
            if ($open.rows.Count) { Write-JsonFile @{ v = 1; rows = $open.rows } (Join-Path $ConfigDir 'tool-recount.json') }
            $out.applied = $true
        }
        $out
    }
    finally { $lock.Dispose() }
}

# ---------- cloud sessions ----------
# Read-only GETs of the account's own session list and session logs, with the Claude Code login the collector already
# reads. No model is invoked and nothing is written to the service. $Fetch takes a path and returns @{status; body}.

$script:CloudKinds = @{ claude_code_cli = 'Claude Code'; desktop_app = 'Desktop'; ios = 'iPhone'; android = 'Android'; web_claude_ai = 'Web' }

function Get-CloudKind($Item) {
    $tags = @(Get-Key $Item 'tags')
    $origin = [string](Get-Key (Get-Key $Item 'config') 'origin')
    # Claude Duet's sessions carry its internal app label (aibo); a label naming Duet counts too.
    if (@($tags + $origin) -match 'duet|^config:aibo($|-routine)|^config:app:com\.anthropic\.aibo$') { return 'Claude Duet' }
    # A project's coordinator, which starts and steers its threads.
    if ($tags -contains 'hearth-overview' -or $tags -contains 'config:hearth-channel-session') { return 'Project coordinator' }
    if ($tags -contains 'hearth-thread') { return 'Project thread' }
    if ($tags -contains 'cowork-remote') { return 'Cowork' }
    if ($origin -eq 'claude-in-hearth') { return 'Project thread' }
    # Started by another session (its create_session tool): the service names that session as the parent.
    if ($origin -eq 'claude_code_mcp_seed') { return 'Started by a session' }
    if ($script:CloudKinds.Contains($origin)) { return $script:CloudKinds[$origin] }
    if ($origin -match 'trigger|routine|schedule') { return 'Routine' }
    if (Get-CloudParent $Item) { return 'Started by a session' }
    'Session'
}

# The session that started this one, as a cse_ id (the service writes session_ or cse_), or '' when none is named.
function Get-CloudParent($Item) {
    $p = [string](Get-Key $Item 'parent_session_id')
    if (-not $p) { $p = [string](Get-Key (Get-Key $Item 'config') 'parent_session_id') }
    if ($p -match '^(?:session|cse)_([A-Za-z0-9_-]{1,80})$') { 'cse_' + $Matches[1] } else { '' }
}

# What the session list says of a session's kind, origin, parent and auto-compact point, onto its record. The point is
# the service's own (external_metadata.autocompact_state.threshold, with the window it is out of), kept only while
# compaction is on; a session that names neither keeps whatever an earlier read found.
function Set-CloudListFacts($Session, $Item) {
    $Session['kind'] = Get-CloudKind $Item
    $Session['origin'] = ([string](Get-Key (Get-Key $Item 'config') 'origin')) -replace '[^A-Za-z_-]', ''
    $parent = Get-CloudParent $Item
    if ($parent) { $Session['parent'] = $parent }
    $external = Get-Key $Item 'external_metadata'
    $auto = Get-Key $external 'autocompact_state'
    $n = 0L; $w = 0L
    if ($auto -and (Get-Key $auto 'enabled') -ne $false -and [long]::TryParse([string](Get-Key $auto 'threshold'), [ref]$n) -and $n -ge 1000 -and $n -le 100000000) {
        $Session['compact_at'] = $n
        if ([long]::TryParse([string](Get-Key (Get-Key $external 'context_usage') 'max_tokens'), [ref]$w) -and $w -ge $n -and $w -le 100000000) { $Session['ctx_window'] = $w }
    }
    elseif ($auto -and (Get-Key $auto 'enabled') -eq $false) { $Session['compact_at'] = 0L }
}

# Sessions with activity since $Since, newest activity first, as @{ sessions; capped }. The queries go side by side, a
# page of each at a time, when $FetchMany is given: a page's cursor is known only once the page before it has come.
# `capped` says a query still had recent sessions when $MaxPages or $Seconds ran out, so older ones were not seen: the
# caller must not call such a list whole. (Up to 2026-12-29 the pages ran out in silence.)
function Get-CloudSessionList {
    param([scriptblock]$Fetch, [long]$Since, [int]$MaxPages = 100, [scriptblock]$FetchMany, [double]$Seconds = 60)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $found = @{}; $capped = $false
    $open = @(foreach ($query in 'limit=100', 'limit=100&tags=hearth-thread&tags=cowork-local&tags=cowork-remote', 'limit=100&tags=hearth-overview', 'limit=100&only_trigger_sessions=true') {
            @{ base = "v1/code/sessions?$query"; path = "v1/code/sessions?$query"; trigger = $query -like '*only_trigger_sessions*' }
        })
    for ($page = 0; $open.Count; $page++) {
        # The first page of each is always asked for.
        if ($page -ge $MaxPages -or ($page -and $watch.Elapsed.TotalSeconds -ge $Seconds)) { $capped = $true; break }
        $got = @(if ($FetchMany -and $open.Count -gt 1) { & $FetchMany @($open | ForEach-Object { $_.path }) })
        $next = [Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $open.Count; $i++) {
            $q = $open[$i]
            $r = if ($got.Count -eq $open.Count) { $got[$i] }
            # Not asked yet, or a request that got no answer: asked on its own.
            if ($null -eq $r -or $r.status -eq 0) { $r = & $Fetch $q.path }
            if ($r.status -ne 200) { throw "timeline: cloud session list failed (HTTP $($r.status))" }
            $recent = 0
            foreach ($item in @(Get-Key $r.body 'data')) {
                $id = [string](Get-Key $item 'id')
                if ($id -notmatch '^cse_[A-Za-z0-9_-]+$') { continue }
                $at = ConvertTo-Epoch ((Get-Key $item 'last_event_at') ?? (Get-Key $item 'updated_at'))
                if ($null -eq $at -or $at -lt $Since) { continue }
                $recent++
                # Started by a trigger: a schedule, an API call or a webhook.
                $found[$id] = @{ id = $id; at = $at; item = $item; routine = $q.trigger -or (Get-Key $found[$id] 'routine') }
            }
            $cursor = [string](Get-Key $r.body 'next_cursor')
            # The lists are newest first and run to many pages: a query stops at its first page that holds nothing recent.
            if ($cursor -and $recent) { $q.path = "$($q.base)&cursor=$([uri]::EscapeDataString($cursor))"; $next.Add($q) }
        }
        $open = @($next)
    }
    @{ sessions = @($found.Values | Sort-Object { $_.at } -Descending); capped = $capped }
}

# Which sessions this run looks at. Listing every session of the open weeks took some 50 requests (2026-12-29: 2,844
# sessions), so that is done every $script:ListAllSeconds, and the runs between ask only for what moved since the last
# list, less a margin. `cloud_list` in the state: `full` (when all were last listed), `at` (when any list was last
# made) and `ids` (what they named). All are listed again as soon as a run left a session unread, since what is unread
# is known only from a list. A session that moved but sits behind a page with nothing recent waits for the next full
# list, which comes before the next publish.
$script:ListAllSeconds = 25 * 60
$script:ListMarginSeconds = 600

function Test-ListAllDue($State, [long]$Now) {
    $last = Get-Key $State 'cloud_list'
    -not $last -or [int](Get-Key $State 'cloud_pending') -gt 0 -or $Now -lt [long]$last.at -or $Now - [long]$last.full -ge $script:ListAllSeconds
}

function Update-CloudSessionList {
    param($State, [scriptblock]$Fetch, [scriptblock]$FetchMany, [long]$Now, [long]$Since, [bool]$All, [double]$Seconds)
    $last = Get-Key $State 'cloud_list'
    # The short list cannot do what it needs a full one to have done first.
    if (-not $last -or [int](Get-Key $State 'cloud_pending') -gt 0) { $All = $true }
    $moved = if ($last) { [long]$last.at - $script:ListMarginSeconds } else { $Since }
    $list = Get-CloudSessionList -Fetch $Fetch -FetchMany $FetchMany -Since $(if ($All) { $Since } else { [Math]::Max($Since, $moved) }) -Seconds $Seconds
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (-not $All) { foreach ($id in @($last.ids)) { $null = $ids.Add([string]$id) } }
    foreach ($s in $list.sessions) { $null = $ids.Add($s.id) }
    # A list that was cut short is not on record as one: the next run lists all again.
    if (-not $list.capped) { $State['cloud_list'] = @{ full = $(if ($All) { $Now } else { [long]$last.full }); at = $Now; ids = @($ids) } }
    @{ sessions = $list.sessions; capped = $list.capped; known = $ids; all = $All }
}

# Reads what one session's log gained since last time. The log is two streams: the main loop, and (with
# subagents=true) its subagents. The cursor of each stream's last page is kept, so a later read starts there; requests
# already counted are skipped by their ids.
# The request for one page of a session's log: the main loop's stream, or its subagents'.
function Get-CloudLogPath([string]$Id, [bool]$Side, [string]$Cursor, [bool]$FromFirst = $true) {
    $path = "v1/code/sessions/$Id/teleport-events?limit=1000"
    if ($Side) { $path += '&subagents=true' }
    if ($Cursor) { $path += "&cursor=$([uri]::EscapeDataString($Cursor))" }
    elseif ($FromFirst) { $path += '&from_first_event=true' }
    $path
}

# teleport-events starts at a session's last context compaction, even with from_first_event=true; events holds the
# whole history, main loop and subagents in one stream, in the SDK's snake_case shape. A read that starts with no
# saved cursor counts the history from events too (see Update-FromCloudHistory).
function Get-CloudHistoryPath([string]$Id, [string]$Cursor) {
    $path = "v1/code/sessions/$Id/events?limit=1000"
    if ($Cursor) { $path += "&cursor=$([uri]::EscapeDataString($Cursor))" }
    $path
}

# One events row's payload under the names a teleport-events row uses, so the same readers take both.
function ConvertFrom-CloudHistoryRow($Row) {
    $e = Get-Key $Row 'payload'
    if ($e -isnot [Collections.IDictionary]) { return $null }
    if (-not (Get-Key $e 'timestamp')) { $e['timestamp'] = Get-Key $Row 'created_at' }
    $names = @{ request_id = 'requestId'; agent_id = 'agentId'; subagent_type = 'attributionAgent'; tool_use_result = 'toolUseResult'; session_id = 'sessionId' }
    foreach ($k in $names.Keys) { if ($null -ne (Get-Key $e $k) -and $null -eq (Get-Key $e $names[$k])) { $e[$names[$k]] = $e[$k] } }
    $e
}

# Counts what a session's whole history holds that its teleport-events read did not: the requests from before its last
# compaction, in the main loop and its subagents, and the project named in its first prompt. A request already counted
# is skipped whole, so its tools are not counted twice; one older than $Cut is skipped too, since its rows may already
# have been pruned (see Remove-OldTimelineData). Prompt marks are left to teleport-events: a person's prompt in events
# carries no origin to tell it by. The main loop's rows also name the log's sessionId, which a compaction can change, so
# traces from before it are joined too (see Add-CloudAlias). With -FactsOnly it reads only the first page, which holds
# the first prompt. A long history is read over several runs from the cursor kept in hist_cursor; the requests counted on
# the last page read are kept in hist_tail, so a request whose rows a page break splits is still counted once. A saved
# cursor the server no longer takes (400) is dropped and the history read again from its start, once. Returns 200 when
# read to the end, 206 with pages left, else the status (400 with no saved cursor: there is no history to read).
function Update-FromCloudHistory {
    param($State, [string]$Id, $Record, [scriptblock]$Fetch, [int]$MaxPages = 20, $Ready = @{}, [switch]$FactsOnly, [long]$Cut = 0)
    if ($FactsOnly) { $MaxPages = 1 }
    $cursor = if ($FactsOnly) { $null } else { [string](Get-Key $Record 'hist_cursor') }
    $mine = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($cursor) { foreach ($rid in @(Get-Key $Record 'hist_tail')) { if ($rid) { $null = $mine.Add([string]$rid) } } }
    $restarted = $false
    for ($page = 0; $page -lt $MaxPages; $page++) {
        $path = Get-CloudHistoryPath $Id $cursor
        $r = if ($Ready.Contains($path)) { $Ready[$path] } else { & $Fetch $path }
        $Ready.Remove($path)
        if ($r.status -eq 400 -and $cursor -and -not $restarted) {
            # From the start again: what this read counted so far is in seen, and is skipped like the rest.
            $restarted = $true; $cursor = $null; $mine.Clear(); $page--
            $Record['hist_cursor'] = $null; $Record['hist_tail'] = $null
            continue
        }
        if ($r.status -ne 200) { return $r.status }
        $tail = [Collections.Generic.List[string]]::new()
        foreach ($row in @(Get-Key $r.body 'data')) {
            $e = ConvertFrom-CloudHistoryRow $row
            if ($null -eq $e) { continue }
            $agent = ([string](Get-Key $e 'agentId')) -replace '[^A-Za-z0-9_-]', ''
            if (-not $agent) { Add-CloudAlias $Record $e }
            $type = [string](Get-Key $e 'type')
            if ($type -in 'system', 'env_manager_log', 'assistant' -and -not $agent -and $State.sessions.Contains($Id)) { Add-GuidanceEntry $State.sessions[$Id] $e }
            if ($type -eq 'user' -and -not $agent) {
                if ($State.sessions.Contains($Id)) { Add-ProjectRef $State $State.sessions[$Id] $e }
            }
            elseif ($type -eq 'assistant' -and -not $FactsOnly) {
                $at = ConvertTo-Epoch (Get-Key $e 'timestamp')
                if ($Cut -and $null -ne $at -and $at -lt $Cut) { continue }
                $msg = Get-Key $e 'message'
                $rid = [string]((Get-Key $e 'requestId') ?? (Get-Key $msg 'id') ?? (Get-Key $e 'uuid'))
                # A recount (Read-CloudRecount) starts with the requests on record, and counts their tools from whichever log has them.
                if (-not $rid -or ($State.seen.Contains($rid) -and -not $mine.Contains($rid) -and -not $State.Contains('recount'))) { continue }
                $null = $mine.Add($rid)
                if (-not $tail.Contains($rid)) { $tail.Add($rid) }
                Add-TranscriptEntry -State $State -Entry $e -Source $Record -SessionId $Id -AgentId $agent -Root 'cloud'
            }
        }
        $next = [string](Get-Key $r.body 'next_cursor')
        if (-not $next) {
            if (-not $FactsOnly) { $Record['hist_cursor'] = $null; $Record['hist_tail'] = $null }
            return 200
        }
        $cursor = $next
        if (-not $FactsOnly) { $Record['hist_cursor'] = $next; $Record['hist_tail'] = @($tail) }
    }
    if ($FactsOnly) { 200 } else { 206 }
}

# The history is read until it is had, refused for good, or has failed $script:HistoryTries runs in a row; a server that
# keeps failing must not leave the session waiting on it forever. Returns the status to report for the session's read:
# 200 when the history is settled, 206 with pages left, 401 or 429 to stop the run, else the failure.
$script:HistoryTries = 3
function Resolve-CloudHistory($Record, [int]$Status) {
    if ($Status -in 200, 400, 403, 404) { $Record['history'] = $false; $Record['hist_fail'] = $null; return 200 }
    if ($Status -eq 206) { $Record['hist_fail'] = $null; return 206 }
    if ($Status -in 401, 429) { return $Status }
    $tries = [int](Get-Key $Record 'hist_fail') + 1
    if ($tries -ge $script:HistoryTries) { $Record['history'] = $false; $Record['hist_fail'] = $null; $Record['hist_cursor'] = $null; $Record['hist_tail'] = $null; return 200 }
    $Record['hist_fail'] = $tries
    $Status
}

# $Ready holds pages fetched ahead of time, by their request path (see Update-TimelineCloud); each is used once.
function Update-FromCloudSession {
    param($State, $Session, $Record, [scriptblock]$Fetch, [int]$MaxPages = 20, $Ready = @{}, [long]$Cut = 0)
    $id = $Session.id
    $more = $false
    # No saved cursor: teleport-events will start at the last compaction, so the history is owed (it stays owed until read).
    if (-not (Get-Key $Record 'cursor')) { $Record['history'] = $true }
    foreach ($side in $false, $true) {
        $slot = if ($side) { 'sub_cursor' } else { 'cursor' }
        $cursor = Get-Key $Record $slot
        $first = $true
        for ($page = 0; $page -lt $MaxPages; $page++) {
            $path = Get-CloudLogPath $id $side $cursor $first
            $r = if ($Ready.Contains($path)) { $Ready[$path] } else { & $Fetch $path }
            $Ready.Remove($path)
            if ($r.status -eq 400 -and -not $cursor -and $first) { $first = $false; $page--; continue }
            if ($r.status -eq 400 -and $cursor) { $cursor = $null; $Record[$slot] = $null; if (-not $side) { $Record['history'] = $true }; continue }
            if ($r.status -ne 200) { return $r.status }
            foreach ($row in @(Get-Key $r.body 'data')) {
                $e = Get-Key $row 'payload'
                if ($null -eq $e) { continue }
                if (-not (Get-Key $e 'timestamp')) { $e['timestamp'] = Get-Key $row 'created_at' }
                $agent = if ($side) { [string]((Get-Key $e 'agentId') ?? (Get-Key $row 'session_agent_id')) } else { '' }
                $agent = $agent -replace '[^A-Za-z0-9_-]', ''
                if (-not $side) { Add-CloudAlias $Record $e }
                Add-TranscriptEntry -State $State -Entry $e -Source $Record -SessionId $id -AgentId $agent -Root 'cloud'
            }
            $next = [string](Get-Key $r.body 'next_cursor')
            if (-not $next) { break }
            $cursor = $next; $Record[$slot] = $next
            if ($page -eq $MaxPages - 1) { $more = $true }
        }
    }
    # Only once teleport-events is read to its end: a page of it read after the history would count its tools again.
    if ((Get-Key $Record 'history') -and -not $more) {
        $h = Update-FromCloudHistory -State $State -Id $id -Record $Record -Fetch $Fetch -MaxPages $MaxPages -Ready $Ready -Cut $Cut
        # No history to be had (refused or gone) is the same as none left; any other failure is asked again next run,
        # up to $script:HistoryTries runs (see Resolve-CloudHistory).
        $h = Resolve-CloudHistory $Record $h
        if ($h -eq 206) { $more = $true }
        elseif ($h -ne 200) { return $h }
    }
    if ($more) { 206 } else { 200 }
}

function Update-FromCloudFacts($State, [string]$Id, $Record, [scriptblock]$Fetch) {
    $cursor = $null
    for ($page = 0; $page -lt 20; $page++) {
        $path = "v1/code/sessions/$Id/teleport-events?limit=1000"
        $r = & $Fetch ($path + $(if ($cursor) { "&cursor=$([uri]::EscapeDataString($cursor))" } else { '&from_first_event=true' }))
        if ($r.status -eq 400 -and -not $cursor) { $r = & $Fetch $path }
        if ($r.status -ne 200 -or -not $State.sessions.Contains($Id)) { break }
        $s = $State.sessions[$Id]
        foreach ($row in @(Get-Key $r.body 'data')) {
            $e = Get-Key $row 'payload'
            if ($null -eq $e) { continue }
            if (-not (Get-Key $e 'timestamp')) { $e['timestamp'] = Get-Key $row 'created_at' }
            Add-PromptMark $s $e
            Add-ProjectRef $State $s $e
        }
        $cursor = [string](Get-Key $r.body 'next_cursor')
        if (-not $cursor) { break }
    }
    # The first prompt, which names the project, is only in the full history once the session has compacted.
    if ($r.status -eq 200 -and $State.sessions.Contains($Id)) {
        $h = Update-FromCloudHistory -State $State -Id $Id -Record $Record -Fetch $Fetch -FactsOnly
        if ($h -in 401, 429) { return $h }
    }
    if ($r.status -in 200, 403, 404) { $Record['facts'] = 3 }
    $r.status
}

# Scheduled (routine) sessions are not in the session list, though their logs can be read by id. The ids come from the
# routine fire ledger. A session can wake long after its run (to fix CI, say), so a recent one is asked about again,
# at most hourly; an older one only until it has been read once.
function Get-RoutineSessions {
    param($State, [scriptblock]$Fetch, [object[]]$Runs, [Collections.Generic.HashSet[string]]$Listed, [long]$Now, [int]$Max = 15)
    if (-not $State.Contains('asked')) { $State['asked'] = @{} }
    $asked = 0
    foreach ($run in @($Runs | Where-Object { $_.id -like 'cse_*' } | Sort-Object { $_.start } -Descending)) {
        if ($asked -ge $Max) { break }
        $id = [string]$run.id
        if ($Listed.Contains($id)) { continue }
        $record = $State.cloud[$id]
        if ($record -and $record.at -and $Now - $run.start -gt 3 * 86400) { continue }
        if ($Now - [long]($State.asked[$id]) -lt 3600) { continue }
        $r = & $Fetch "v1/code/sessions/$id"
        if ($r.status -in 401, 429) { break }
        $State.asked[$id] = $Now
        $asked++
        if ($r.status -ne 200) { continue }
        $item = (Get-Key $r.body 'response_shape') ?? $r.body
        $at = ConvertTo-Epoch ((Get-Key $item 'last_event_at') ?? (Get-Key $item 'updated_at'))
        if ($null -ne $at) { @{ id = $id; at = $at; item = $item; routine = $true } }
    }
}

# What the session list says about one session, onto its record.
function Set-CloudSessionFacts($Session, $Listed) {
    $item = $Listed.item
    Set-CloudListFacts $Session $item
    Set-RoutineFacts $Session $Listed
    Set-SessionTitle $Session (Get-Key $item 'title') 4
    foreach ($o in @(Get-Key (Get-Key $item 'config') 'outcomes')) {
        $repo = [string](Get-Key (Get-Key $o 'git_info') 'repo')
        if ($repo -and -not $Session.repo) { $Session.repo = ($repo -split '/')[-1] }
    }
}

# ---------- usage the service counted that a log does not show ----------
# The session list carries the service's own running total of each session's tokens (external_metadata.usage). Where
# that total is more than the session's log added up to, the difference is use by that one session that no log line
# shows: a log not read yet, a log that cannot be read, or calls the service makes beside the transcript. Measured
# 2026-12-03 on the live account: of 1,277 cloud sessions read to the end, 1,119 matched their log to the token, 152
# had more on the service's side, 5 less.
#
# The rule (the page's `infer` applies the other half): the difference belongs to that session and to no other, so its
# project, repository, kind and routine are certain. What is not known is when in the session it was used, so each
# growth of the difference is kept with the span it happened in (from the session's activity the last time it was
# looked at, or its start, to its activity now) and only a span of GapSpanSeconds or less is kept as a segment the page
# may use; a longer one is remembered (`base`) so it is never counted later, and stays inferred. When a log read later
# covers the difference, the segments shrink again, newest first. A session is left out altogether, and its use stays
# inferred, when its numbers cannot be trusted to add up: it started before the rows on record do, one of its requests
# was first counted from another log (`shared`), or it has advisor calls (counted beside the request's own usage).
$script:GapSpanSeconds = 6 * 3600

# input, cache write, cache read, output; $null unless all four are whole numbers.
function Get-ServiceUsage($Item) {
    $usage = Get-Key (Get-Key $Item 'external_metadata') 'usage'
    if ($null -eq $usage) { return $null }
    $out = [long[]]::new(4); $i = 0
    foreach ($name in 'input_tokens', 'cache_write_tokens', 'cache_read_tokens', 'output_tokens') {
        $n = 0L
        if (-not [long]::TryParse([string](Get-Key $usage $name), [Globalization.NumberStyles]::None, [cultureinfo]::InvariantCulture, [ref]$n)) { return $null }
        $out[$i++] = $n
    }
    , $out
}

function Update-ServiceGaps {
    param($State, [object[]]$Listed, [Collections.Generic.HashSet[string]]$Here, [long]$Now)
    # While rows are being rebuilt they do not add up to anything yet.
    if (Get-Key $State 'rows_prev') { return }
    if (-not $State.Contains('gaps')) { $State['gaps'] = @{} }
    # The latest time each session's log was seen to hold all the service counted for it: by then, all of its use is in
    # the log. Kept as the latest such time, so a later difference (kept in gaps, from the last look on) does not undo it.
    if (-not $State.Contains('checked')) { $State['checked'] = @{} }
    $logged = @{}
    $advised = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($key in $State.rows.Keys) {
        $p = $key.Split('|')
        if (-not $p[1].StartsWith('cse_')) { continue }
        # An eval harness's calls ran beside the session, not in it: the service's count for the session leaves them
        # out too (measured 2026-12-08: 482 sessions that ran such calls had logs the service's count matched exactly).
        # Asked first: nothing in such a row says anything of the session's own calls.
        if ($p[2] -and (Get-Key $State.agents[$p[2]] 'harness')) { continue }
        if ($p[4] -eq 'advisor') { $null = $advised.Add($p[1]); continue }
        $k = $State.rows[$key].k
        $l = $logged[$p[1]]
        if (-not $l) { $l = [long[]]::new(4); $logged[$p[1]] = $l }
        $l[0] += [long]$k[0]; $l[1] += [long]$k[1] + [long]$k[2]; $l[2] += [long]$k[3]; $l[3] += [long]$k[4]
    }
    # Rows older than KeepDays are dropped, so a session that began before then no longer adds up.
    $oldest = $Now - ($script:KeepDays - 1) * 86400
    foreach ($session in $Listed) {
        $id = $session.id; $item = $session.item
        # A record an eval run's summary made before any log named the session (see Add-EvalSummary) is named from the list.
        $named = $State.sessions[$id]
        if ($named -and (Get-Key $named 'bare')) { Set-CloudSessionFacts $named $session; $named.Remove('bare') }
        if ($Here.Contains($id) -or ([string](Get-Key $item 'environment_kind')) -match 'bridge') { continue }
        $service = Get-ServiceUsage $item
        $created = ConvertTo-Epoch (Get-Key $item 'created_at')
        if ($null -eq $service -or $null -eq $created) { continue }
        if ($created -lt $oldest -or $advised.Contains($id) -or (Get-Key $State.cloud[$id] 'shared')) { $State.gaps.Remove($id); $State.checked.Remove($id); continue }
        $g = $State.gaps[$id]
        if (-not $g) { $g = @{ at = $created; base = @(0, 0, 0, 0); segs = @() }; $State.gaps[$id] = $g }
        $l = $logged[$id] ?? [long[]]::new(4)
        $segs = [Collections.Generic.List[object]]::new()
        foreach ($seg in @($g.segs)) { $segs.Add($seg) }
        $up = [long[]]::new(4); $grew = $false
        for ($k = 0; $k -lt 4; $k++) {
            $have = [long]$g.base[$k]
            foreach ($seg in $segs) { $have += [long]$seg[$k + 2] }
            $change = [Math]::Max(0L, $service[$k] - $l[$k]) - $have
            if ($change -gt 0) { $up[$k] = $change; $grew = $true }
            # The log caught up: taken back from the newest segment first, then from what was never placed.
            for ($j = $segs.Count - 1; $j -ge 0 -and $change -lt 0; $j--) {
                $take = [Math]::Min(-$change, [long]$segs[$j][$k + 2])
                $segs[$j][$k + 2] = [long]$segs[$j][$k + 2] - $take; $change += $take
            }
            if ($change -lt 0) { $g.base[$k] = [Math]::Max(0L, [long]$g.base[$k] + $change) }
        }
        $to = [Math]::Max([long]$g.at, [long]$session.at)
        if ($grew) {
            if ($to - [long]$g.at -le $script:GapSpanSeconds) { $segs.Add(@([long]$g.at, $to, $up[0], $up[1], $up[2], $up[3])) }
            else { for ($k = 0; $k -lt 4; $k++) { $g.base[$k] = [long]$g.base[$k] + $up[$k] } }
        }
        $kept = [Collections.Generic.List[object]]::new()
        foreach ($seg in $segs) { if ([long]$seg[2] + [long]$seg[3] + [long]$seg[4] + [long]$seg[5] -gt 0) { $kept.Add($seg) } }
        $g.segs = $kept.ToArray()
        $g.at = $to
        if (-not $kept.Count -and -not ($g.base | Where-Object { [long]$_ -gt 0 })) { $State.checked[$id] = [Math]::Max([long]($State.checked[$id] ?? 0), $to) }
        $external = Get-Key $item 'external_metadata'
        $g['model'] = ([string]((Get-Key $external 'last_served_model') ?? (Get-Key (Get-Key $item 'config') 'model'))) -replace '[^A-Za-z0-9._\[\]-]', ''
        # A session whose log gave nothing still needs a record to be named by.
        if ($kept.Count -and -not $State.sessions.Contains($id)) {
            $s = Get-SessionRecord $State $id
            $s.root = 'cloud'
            Set-CloudSessionFacts $s $session
        }
    }
}

# Newest first, as many sessions as the time allows, saved along the way. Returns $true when every recent session has
# been read up to its latest activity. With $FetchMany (paths in, their responses out in the same order) the first
# page of both streams of $Batch sessions is asked for at once: the requests are what a read waits on (measured
# 2026-12-03: 0.39 s each one after another, 0.12 s each sixteen at a time), and everything after them is done in turn.
function Update-TimelineCloud {
    param($State, [scriptblock]$Fetch, [datetimeoffset]$Now, [int]$Days, [double]$BudgetSeconds = 30, [int]$MaxSessions = 600, [scriptblock]$Checkpoint, [object[]]$Runs = @(),
        [scriptblock]$FetchMany, [int]$Batch = 8, [bool]$ListAll = $true, [Collections.IDictionary]$Timing = @{})
    $watch = [Diagnostics.Stopwatch]::StartNew()
    if (-not $State.Contains('cloud')) { $State['cloud'] = @{} }
    $since = $Now.ToUnixTimeSeconds() - $Days * 86400
    $here = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($s in $State.sessions.Values) { $b = [string](Get-Key $s 'bridge'); if ($b) { $null = $here.Add(($b -replace '^session_', 'cse_')) } }
    $list = Update-CloudSessionList -State $State -Fetch $Fetch -FetchMany $FetchMany -Now $Now.ToUnixTimeSeconds() -Since $since -All $ListAll -Seconds ([Math]::Max(5, $BudgetSeconds * 0.7))
    $listed = @($list.sessions)
    if ($list.capped) { Write-Warning 'timeline: the cloud session list was cut short; older sessions were not checked' }
    $Timing['cloud_list'] = $watch.Elapsed.TotalSeconds
    $listed += @(Get-RoutineSessions -State $State -Fetch $Fetch -Runs $Runs -Listed $list.known -Now $Now.ToUnixTimeSeconds())
    # A session that runs here has its title in the list: far better than the opening words of its task.
    $local = @{}
    foreach ($sid in @($State.sessions.Keys)) { $b = [string](Get-Key $State.sessions[$sid] 'bridge'); if ($b) { $local[($b -replace '^session_', 'cse_')] = $sid } }
    foreach ($session in $listed) {
        if ($local.Contains($session.id)) { Set-SessionTitle $State.sessions[$local[$session.id]] (Get-Key $session.item 'title') 4 }
        # What the list says about a session already read is kept up to date without reading its log again.
        if ($State.sessions.Contains($session.id)) {
            Set-RoutineFacts $State.sessions[$session.id] $session
            Set-CloudListFacts $State.sessions[$session.id] $session.item
        }
    }
    $todo = foreach ($session in $listed) {
        # A session that runs on this machine (Remote Control) is already read from its transcript.
        if ($here.Contains($session.id) -or ([string](Get-Key $session.item 'environment_kind')) -match 'bridge') { continue }
        $record = $State.cloud[$session.id]
        if ($record -and $record.at -ge $session.at) { continue }
        $session
    }
    # Sessions read before projects were collected get theirs, a few dozen a run.
    $asked = 0
    foreach ($session in $listed) {
        $record = $State.cloud[$session.id]
        if (-not $record -or [int](Get-Key $record 'facts') -ge 3 -or -not $record.at) { continue }
        if ($asked -ge 60 -or $watch.Elapsed.TotalSeconds -ge $BudgetSeconds / 2) { break }
        if ((Update-FromCloudFacts $State $session.id $record $Fetch) -in 401, 429) { break }
        $asked++
    }
    # Sessions read before their events' names were kept get them from their log's first page, a few dozen a run.
    $named = 0
    foreach ($session in $listed) {
        $record = $State.cloud[$session.id]
        if (-not $record -or -not $record.at -or (Get-Key $record 'named')) { continue }
        if ($named -ge 60 -or $watch.Elapsed.TotalSeconds -ge $BudgetSeconds / 2) { break }
        $r = & $Fetch ((Get-CloudLogPath $session.id $false $null) -replace 'limit=1000', 'limit=20')
        if ($r.status -in 401, 429) { break }
        if ($r.status -eq 200) { foreach ($row in @(Get-Key $r.body 'data')) { $e = Get-Key $row 'payload'; if ($null -ne $e) { Add-CloudAlias $record $e } } }
        if ($r.status -in 200, 403, 404) { $record['named'] = $true }
        $named++
    }
    # Sessions read before their whole history was read get it now, a few a run: up-to-date sessions only, since one
    # still to be read gets its history when teleport-events is read to its end (see Update-FromCloudSession).
    $keepCut = $Now.ToUnixTimeSeconds() - $script:KeepDays * 86400
    $waiting = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($session in @($todo)) { $null = $waiting.Add($session.id) }
    $back = 0
    foreach ($session in $listed) {
        $record = $State.cloud[$session.id]
        if (-not $record -or -not $record.at -or $waiting.Contains($session.id)) { continue }
        if ($record.Contains('history') -and -not $record.history) { continue }
        if ($back -ge 20 -or $watch.Elapsed.TotalSeconds -ge $BudgetSeconds / 2) { break }
        $record['history'] = $true
        $h = Resolve-CloudHistory $record (Update-FromCloudHistory -State $State -Id $session.id -Record $record -Fetch $Fetch -MaxPages 5 -Cut $keepCut)
        if ($h -in 401, 429) { break }
        $back++
    }
    $done = 0
    $queue = @($todo)
    $State['cloud_pending'] = $queue.Count
    $ready = @{}
    for ($i = 0; $i -lt $queue.Count; $i++) {
        $session = $queue[$i]
        # Out of time: what the list says of the sessions still unread is noted all the same, so the page can say so.
        if ($done -ge $MaxSessions -or $watch.Elapsed.TotalSeconds -ge $BudgetSeconds) {
            Update-ServiceGaps -State $State -Listed $listed -Here $here -Now $Now.ToUnixTimeSeconds()
            # No time left to ask any: this only counts them.
            Update-CloudGuidance -State $State -Fetch $Fetch -Watch $watch -BudgetSeconds 0
            return $false
        }
        $record = $State.cloud[$session.id]
        if (-not $record) {
            $State.next_file++
            $record = @{ id = "$($State.next_file)"; first = $false; cursor = $null; sub_cursor = $null; at = 0 }
            $State.cloud[$session.id] = $record
        }
        if ($FetchMany -and $Batch -gt 1 -and $i % $Batch -eq 0) {
            $ready = @{}
            $paths = @(foreach ($ahead in $queue[$i..([Math]::Min($queue.Count, $i + $Batch) - 1)]) {
                    $known = $State.cloud[$ahead.id]
                    Get-CloudLogPath $ahead.id $false ([string](Get-Key $known 'cursor'))
                    Get-CloudLogPath $ahead.id $true ([string](Get-Key $known 'sub_cursor'))
                    # The history's next page too, when Update-FromCloudSession will ask for it.
                    if (-not (Get-Key $known 'cursor') -or (Get-Key $known 'history')) { Get-CloudHistoryPath $ahead.id ([string](Get-Key $known 'hist_cursor')) }
                })
            $got = @(& $FetchMany $paths)
            if ($got.Count -eq $paths.Count) { for ($j = 0; $j -lt $paths.Count; $j++) { if ($null -ne $got[$j]) { $ready[$paths[$j]] = $got[$j] } } }
        }
        $fresh = -not $record.at -and -not (Get-Key $record 'cursor')
        $status = Update-FromCloudSession -State $State -Session $session -Record $record -Fetch $Fetch -Ready $ready -Cut $keepCut
        # Signed out or told to slow down: nothing else will work this run.
        if ($status -in 401, 429) { throw "timeline: cloud session log failed (HTTP $status)" }
        # Read to the end, or refused for good (a session bound to another device, say): not asked for again until it
        # moves. A server error or a log with pages left is taken up again next run.
        if ($status -in 200, 403, 404) {
            # A first read has seen the log from its start.
            if ($fresh) { $record['guided'] = $true }
            $record.at = $session.at; $record['facts'] = 3; $record['named'] = $true
        }
        $done++
        if ($State.sessions.Contains($session.id)) { Set-CloudSessionFacts $State.sessions[$session.id] $session }
        if ($status -in 200, 403, 404) { $State['cloud_pending']-- }
        if ($Checkpoint -and $done % 20 -eq 0) { & $Checkpoint }
    }
    Update-ServiceGaps -State $State -Listed $listed -Here $here -Now $Now.ToUnixTimeSeconds()
    # Last, and on its own: a failure here leaves the main read as it was.
    try { Update-CloudGuidance -State $State -Fetch $Fetch -FetchMany $FetchMany -Watch $watch -BudgetSeconds $BudgetSeconds }
    catch { Write-Warning "timeline: older cloud sessions' guidance could not be read ($($_.Exception.GetType().Name))" }
    $State['cloud_pending'] -eq 0 -and -not $list.capped
}

# Files read before project names and schedules were collected: those two facts are picked up from them once, without
# counting anything again.
function Update-FromTranscriptFacts($State, [string]$Path) {
    $f = $State.files[$Path]
    $first = $false
    foreach ($line in [IO.File]::ReadLines($Path)) {
        $prompt = -not $first -and ($line.Contains('"type":"user"') -or $line.Contains('"type":"queue-operation"'))
        $snapshot = ($line.Contains('"prompt_snapshot"') -and $line.Contains('Project: ')) -or
            ($line.Contains('"type":"user"') -and ($line.Contains('Project: ') -or $line.Contains('<project id=')))
        $mark = $line.Contains('"type":"user"') -and ($line.Contains('"promptSource"') -or $line.Contains('"turnOrigin"') -or $line.Contains('"clientPlatform"'))
        $guide = ($line.Contains('"type":"attachment"') -and ($line.Contains('"type":"instructions"') -or $line.Contains('"hookEvent":"SessionStart"'))) -or
            ($line.Contains('"type":"assistant"') -and $line.Contains('fleet-guidance check: '))
        if (-not ($prompt -or $snapshot -or $mark -or $guide)) { continue }
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
        catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
        $sid = [string](Get-Key $e 'sessionId')
        if (-not $sid -or -not $State.sessions.Contains($sid)) { continue }
        $s = $State.sessions[$sid]
        if (-not (Get-Key $e 'isSidechain')) { Add-GuidanceEntry $s $e }
        Add-PromptMark $s $e
        if ($snapshot) { Add-ProjectRef $State $s $e }
        if (-not $first -and ((Get-Key $e 'content') ?? (Get-Key (Get-Key $e 'message') 'content')) -and -not (Get-Key $e 'isMeta')) {
            $first = $true
            if (Test-ScheduledPrompt $e) { $s['scheduled'] = $true; $task = Get-ScheduledTaskName $e; if ($task) { $s['routine'] = $task } }
        }
    }
    $f['facts'] = 4
}

# Transcripts changed since $Cut, as {path; length; written}. Walking a WSL tree over \\wsl.localhost takes tens of
# seconds, so a root with a `distro_path` is listed by `find` inside WSL instead; only changed files are then opened.
# $Name is the file name looked for: transcripts by default, `summary.json` for a folder of eval runs.
function Get-TranscriptFiles($Root, [datetime]$Cut, [string]$Name = '*.jsonl') {
    if (Get-Key $Root 'distro_path') {
        $since = ([datetimeoffset]$Cut).ToUnixTimeSeconds()
        $lines = wsl.exe -e find $Root.distro_path -name $Name -newermt "@$since" -printf '%s\t%T@\t%P\n' 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'timeline: listing WSL transcripts failed' }
        foreach ($line in @($lines)) {
            $c = ([string]$line).Split("`t", 3)
            if ($c.Count -ne 3) { continue }
            [pscustomobject]@{
                path = (Join-Path $Root.path $c[2]); length = [long]$c[0]
                written = [datetimeoffset]::FromUnixTimeSeconds([long][double]::Parse($c[1], [cultureinfo]::InvariantCulture)).UtcDateTime
            }
        }
        return
    }
    foreach ($file in [IO.DirectoryInfo]::new($Root.path).EnumerateFiles($Name, [IO.SearchOption]::AllDirectories)) {
        if ($file.LastWriteTimeUtc -ge $Cut -and (-not (Get-Key $Root 'only') -or $file.FullName -like $Root.only)) { [pscustomobject]@{ path = $file.FullName; length = $file.Length; written = $file.LastWriteTimeUtc } }
    }
}

# Newest first, so the current week fills in before older ones. Returns $true when everything was read; $false when the
# time budget ran out (the next run carries on) or a root could not be read.
function Update-TimelineTranscripts {
    param($State, [object[]]$Roots, [datetimeoffset]$Now, [int]$Days, [double]$BudgetSeconds = 45, [scriptblock]$Checkpoint, [double]$CheckpointSeconds = 15)
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $cut = $Now.UtcDateTime.AddDays(-$Days)
    $complete = $true
    $todo = foreach ($root in $Roots) {
        if (-not $root.ok) { $complete = $false; continue }
        try {
            foreach ($file in Get-TranscriptFiles $root $cut) {
                $f = $State.files[$file.path]
                if ($f -and $f.off -ge $file.length) { continue }
                [pscustomobject]@{ path = $file.path; root = $root.name; written = $file.written; experiment = (Get-Key $root 'experiment'); place = (Get-Key $root 'place') }
            }
        }
        catch { $root.ok = $false; $complete = $false }
    }
    $saved = 0.0
    # How many transcripts have lines not read yet, for the page to say so.
    $State['files_pending'] = @($todo).Count
    # Transcripts first, so a run that kept one is counted from it and its saved stream adds nothing.
    foreach ($t in @($todo | Sort-Object @{ e = { [bool]$_.experiment } }, @{ e = { $_.written }; Descending = $true })) {
        if ($watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { return $false }
        # The scheduled task is killed at its time limit: what has been read is saved along the way.
        if ($Checkpoint -and $watch.Elapsed.TotalSeconds - $saved -ge $CheckpointSeconds) { & $Checkpoint; $saved = $watch.Elapsed.TotalSeconds }
        try {
            if ($t.experiment) { Update-FromStream -State $State -Path $t.path -Name $t.experiment -Place $t.place }
            else { Update-FromTranscript -State $State -Path $t.path -Root $t.root }
            $State['files_pending']--
        }
        catch { $complete = $false; Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
    }
    $behind = @($State.files.Keys | Where-Object { [int](Get-Key $State.files[$_] 'facts') -lt 4 -and $_ -notmatch '[\\/]subagents[\\/]' })
    $left = $behind.Count
    foreach ($path in $behind) {
        if ($watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { $State['files_pending'] += $left; return $false }
        $left--
        # A stopped WSL distro leaves its files for a later run.
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try { Update-FromTranscriptFacts $State $path }
        catch { Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
    }
    $complete
}

# The Monday 00:00 UTC at or before a time. The archive is kept in these weeks. (1970-01-05 was a Monday.)
function Get-WeekStart([long]$Time) { $Time - (($Time - 345600) % $script:WeekSeconds) }

# Where the page's daily files begin: a Monday, so a week is never half in the daily files and half in the archive.
function Get-PublishFrom([datetimeoffset]$Now, [int]$Days) { Get-WeekStart ($Now.ToUnixTimeSeconds() - $Days * 86400) }

# config.json "timeline" "days": how far back the daily files reach, 21 unless it says otherwise, 28 at most. One place
# for it, since the collector and a fill of sealed weeks must draw the line between open and sealed weeks alike.
function Get-TimelineDays($Settings) {
    $n = 0
    if ([int]::TryParse([string](Get-Key $Settings 'days'), [ref]$n) -and $n -gt 0) { [Math]::Min($n, 28) } else { 21 }
}

function Write-JsonFile($Value, [string]$Path) {
    $tmp = "$Path.tmp"
    $Value | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# The raw record of what is about to leave the working state, one file a week. What a file already holds is kept as it
# is: a row read again later could be a partial copy.
function Save-TimelineRaw($State, [string]$Dir, [long]$Cut) {
    $weeks = @{}
    $weekOf = {
        param([long]$t)
        $name = 'raw-' + [datetimeoffset]::FromUnixTimeSeconds((Get-WeekStart $t)).UtcDateTime.ToString('yyyy-MM-dd') + '.json'
        if (-not $weeks.ContainsKey($name)) { $weeks[$name] = @{ rows = @{}; meter = @{}; sessions = @{}; agents = @{}; gaps = @{} } }
        $weeks[$name]
    }
    foreach ($rows in @($State.rows, (Get-Key $State 'rows_prev'))) {
        if (-not $rows) { continue }
        foreach ($k in @($rows.Keys)) {
            $p = $k.Split('|'); $t = [long]$p[0]
            if ($t -ge $Cut) { continue }
            $w = & $weekOf $t
            if (-not $w.rows.ContainsKey($k)) { $w.rows[$k] = $rows[$k] }
            if ($State.sessions.Contains($p[1])) { $w.sessions[$p[1]] = $State.sessions[$p[1]] }
            if ($p[2] -and $State.agents.Contains($p[2])) { $w.agents[$p[2]] = $State.agents[$p[2]] }
        }
    }
    foreach ($t in @($State.meter.Keys)) { if ([long]$t -lt $Cut) { (& $weekOf ([long]$t)).meter[$t] = $State.meter[$t] } }
    if (Get-Key $State 'gaps') { foreach ($id in @($State.gaps.Keys)) { if ([long]$State.gaps[$id].at -lt $Cut) { (& $weekOf ([long]$State.gaps[$id].at)).gaps[$id] = $State.gaps[$id] } } }
    if (-not $weeks.Count) { return }
    $null = New-Item -ItemType Directory -Force -Path $Dir
    foreach ($name in $weeks.Keys) {
        $path = Join-Path $Dir $name
        $new = $weeks[$name]
        if (Test-Path -LiteralPath $path) {
            # A file that cannot be read stops the run before anything is removed from the state.
            $old = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable -Depth 20
            foreach ($part in 'rows', 'meter', 'sessions', 'agents', 'gaps') {
                if (-not $old[$part]) { $old[$part] = @{} }
                foreach ($k in $new[$part].Keys) { if (-not $old[$part].ContainsKey($k)) { $old[$part][$k] = $new[$part][$k] } }
            }
            $new = $old
        }
        Write-JsonFile $new $path
    }
}

# Takes what is older than KeepDays out of the working state, after writing it to $ArchiveDir.
function Remove-OldTimelineData($State, [datetimeoffset]$Now, [Parameter(Mandatory)][string]$ArchiveDir) {
    $cut = $Now.ToUnixTimeSeconds() - $script:KeepDays * 86400
    Save-TimelineRaw $State $ArchiveDir $cut
    if (Get-Key $State 'rows_prev') { foreach ($k in @($State.rows_prev.Keys | Where-Object { [long]($_.Split('|')[0]) -lt $cut })) { $State.rows_prev.Remove($k) } }
    $old = @($State.rows.Keys | Where-Object { [long]($_.Split('|')[0]) -lt $cut })
    if ($old.Count) {
        foreach ($k in $old) { $State.rows.Remove($k) }
        foreach ($id in @($State.seen.Keys)) { if (-not $State.rows.Contains($State.seen[$id].k)) { $State.seen.Remove($id) } }
        $live = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $liveAgents = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($k in @($State.rows.Keys) + @(if (Get-Key $State 'rows_prev') { $State.rows_prev.Keys })) { $p = $k.Split('|'); [void]$live.Add($p[1]); [void]$liveAgents.Add($p[2]) }
        foreach ($id in @(if (Get-Key $State 'gaps') { $State.gaps.Keys })) { if ([long]$State.gaps[$id].at -ge $cut) { [void]$live.Add($id) } }
        foreach ($sid in @($State.sessions.Keys)) { if (-not $live.Contains($sid)) { $State.sessions.Remove($sid) } }
        foreach ($a in @($State.agents.Keys)) { if (-not $liveAgents.Contains($a)) { $State.agents.Remove($a) } }
    }
    # By age, not by whether the file exists: a stopped WSL distro must not make its files look new again.
    foreach ($p in @($State.files.Keys)) { if ([long]$State.files[$p].at -lt $cut) { $State.files.Remove($p) } }
    foreach ($t in @($State.meter.Keys)) { if ([long]$t -lt $cut) { $State.meter.Remove($t) } }
    if ($State.Contains('cloud')) { foreach ($id in @($State.cloud.Keys)) { if ([long]$State.cloud[$id].at -lt $cut) { $State.cloud.Remove($id) } } }
    # Whole sessions only: a session's segments are what its difference was added up from (see Update-ServiceGaps).
    if (Get-Key $State 'gaps') { foreach ($id in @($State.gaps.Keys)) { if ([long]$State.gaps[$id].at -lt $cut) { $State.gaps.Remove($id) } } }
    if (Get-Key $State 'checked') { foreach ($id in @($State.checked.Keys)) { if ([long]$State.checked[$id] -lt $cut) { $State.checked.Remove($id) } } }
    # What a run summary added is remembered only while its rows are here (see Add-EvalSummary).
    $runs = Get-Key (Get-Key $State 'evals') 'runs'
    if ($runs) { foreach ($id in @($runs.get_Keys())) { if ([long]$runs[$id].t -lt $cut) { $runs.Remove($id) } } }
    $paths = Get-Key (Get-Key $State 'evals') 'paths'
    if ($paths) { foreach ($k in @($paths.get_Keys())) { if (-not $runs -or -not $runs.Contains([string](Get-Key $paths[$k] 'v'))) { $paths.Remove($k) } } }
    $slots = Get-Key (Get-Key $State 'evals') 'slots'
    if ($slots) { foreach ($k in @($slots.get_Keys())) { if (-not $runs -or -not $runs.Contains([string]$slots[$k])) { $slots.Remove($k) } } }
}

# ---------- meter ----------

function Add-MeterReading($State, $At, [string]$Meter, $Percent, $Resets) {
    $t = ConvertTo-Epoch $At
    if ($null -eq $t -or $null -eq $Percent) { return }
    $i = switch ($Meter) { 'seven_day' { 0 } 'seven_day_fable' { 1 } default { -1 } }
    if ($i -lt 0) { return }
    $key = "$t"
    if (-not $State.meter.Contains($key)) { $State.meter[$key] = @($null, $null, $null) }
    $m = $State.meter[$key]
    $m[$i] = [double]$Percent
    if ($i -eq 0) { $m[2] = ConvertTo-Epoch $Resets }
}

function Update-TimelineMeter {
    param($State, $ClaudeSource, [string[]]$CsvPaths = @(), [datetimeoffset]$Now)
    $cut = $Now.AddDays(-$script:KeepDays)
    # Rows already taken are skipped; a day of overlap covers readings that arrive late.
    if ($State.meter.Count) {
        $latest = ($State.meter.Keys | ForEach-Object { [long]$_ } | Measure-Object -Maximum).Maximum
        $overlap = [datetimeoffset]::FromUnixTimeSeconds([long]$latest).AddDays(-1)
        if ($overlap -gt $cut) { $cut = $overlap }
    }
    foreach ($path in $CsvPaths) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        # CSV times are ISO, so an ordinal comparison skips old rows cheaply.
        $from = $cut.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
        foreach ($line in [IO.File]::ReadLines($path)) {
            if ([string]::CompareOrdinal($line, $from) -lt 0 -or -not $line.Contains(',seven_day')) { continue }
            $c = $line.Split(',')
            $pct = 0.0
            if ($c.Count -lt 4 -or -not [double]::TryParse($c[2], [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$pct)) { continue }
            Add-MeterReading $State $c[0] $c[1] $pct $c[3]
        }
    }
    if (Get-Key $ClaudeSource 'ok') {
        foreach ($w in @(Get-Key $ClaudeSource 'windows')) {
            Add-MeterReading $State (Get-Key $ClaudeSource 'fetched_at') ([string](Get-Key $w 'id')) (Get-Key $w 'used_pct') (Get-Key $w 'resets_at')
        }
    }
}

# ---------- cloud (only what other local jobs already wrote down) ----------

function Read-JsonLines([string]$Path) {
    foreach ($line in [IO.File]::ReadLines($Path)) {
        if (-not $line.Trim()) { continue }
        try { $line | ConvertFrom-Json -AsHashtable -Depth 20 }
        catch { Write-Verbose 'skipped an unreadable event line' }
    }
}

# Cloud sessions leave no transcript here. The usage-events clone holds two traces of them: guidance and skill events
# (a session was running at that time; no tokens) and the routine fire ledger (start, finish and dollar cost).
# A cloud session's events (written by its own hooks) name it by the first 16 hex of the sha256 of its log's sessionId,
# never by its cse_ id. Its log's entries carry that sessionId, so reading the log is what ties the two together.
function Get-SessionIdHash([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).Substring(0, 16).ToLowerInvariant()
}

function Add-CloudAlias($Record, $Entry) {
    $sid = [string](Get-Key $Entry 'sessionId')
    if (-not $sid) { return }
    $hash = Get-SessionIdHash $sid
    $list = @(@(Get-Key $Record 'aliases') | Where-Object { $_ })
    # A resumed or compacted log can start a new sessionId; a few are kept.
    if ($list -contains $hash -or $list.Count -ge 16) { return }
    $Record['aliases'] = @($list + $hash)
}

# Event name -> session id: cloud sessions by what their logs showed, and sessions read here by their own id.
function Get-CloudAliases($State) {
    $map = @{}
    if (Get-Key $State 'cloud') { foreach ($id in @($State.cloud.Keys)) { foreach ($h in @(Get-Key $State.cloud[$id] 'aliases')) { if ($h) { $map[[string]$h] = [string]$id } } } }
    if (Get-Key $State 'sessions') { foreach ($id in @($State.sessions.Keys)) { if ($id -match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { $map[(Get-SessionIdHash $id)] = [string]$id } } }
    $map
}

function Get-CloudActivity {
    param([string]$Clone, [datetimeoffset]$Since, [hashtable]$Aliases = @{}, [switch]$LedgerOnly)
    $sessions = @{}
    $routines = @{}
    $from = $Since.ToUnixTimeSeconds()
    if (-not $LedgerOnly -and $Clone -and (Test-Path -LiteralPath (Join-Path $Clone 'events'))) {
        $months = @($Since.UtcDateTime.ToString('yyyy-MM'), $Since.UtcDateTime.AddMonths(1).ToString('yyyy-MM'), $Since.UtcDateTime.AddMonths(2).ToString('yyyy-MM')) | Select-Object -Unique
        foreach ($month in $months) {
            $dir = Join-Path $Clone "events/$month"
            if (-not (Test-Path -LiteralPath $dir)) { continue }
            $files = @(Get-ChildItem -LiteralPath $dir -Filter 'cloud-*.jsonl' -File -Recurse) +
                @(Get-ChildItem -LiteralPath $dir -Directory -Filter 'cloud-*' | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -Filter '*.jsonl' -File })
            foreach ($file in @($files | Sort-Object FullName -Unique)) {
                foreach ($e in Read-JsonLines $file.FullName) {
                    $id = [string](Get-Key $e 'session'); $t = ConvertTo-Epoch (Get-Key $e 'ts')
                    if (-not $id -or $null -eq $t -or $t -lt $from) { continue }
                    # An event names its session by a hash of the log's sessionId (see Get-CloudAliases), or by an id of the
                    # form session_... where the session list says cse_...: one form, so that a trace is known by the same
                    # key as the session's record.
                    if ($Aliases.Contains($id)) { $id = $Aliases[$id] }
                    elseif ($id.StartsWith('session_')) { $id = 'cse_' + $id.Substring(8) }
                    # Only the moments a session left a trace: a session can sit idle for days between them.
                    if (-not $sessions.Contains($id)) {
                        $sessions[$id] = @{ id = Get-ShortHash $id; times = [Collections.Generic.SortedSet[long]]::new(); skills = [Collections.Generic.SortedSet[string]]::new(); repos = [Collections.Generic.SortedSet[string]]::new(); surface = 'cloud' }
                    }
                    $s = $sessions[$id]
                    $null = $s.times.Add([long]($t - ($t % $script:BucketSeconds)))
                    if ((Get-Key $e 'kind') -eq 'skill' -and (Get-Key $e 'name')) { $null = $s.skills.Add([string](Get-Key $e 'name')) }
                    # The repository a hook or guidance event ran in: its name alone, without the owner.
                    foreach ($repo in @(Get-Key $e 'repo')) {
                        $name = ([string]$repo -split '/')[-1]
                        if ($name -match '^[A-Za-z0-9._-]{1,100}$') { $null = $s.repos.Add($name) }
                    }
                    $surface = [string](Get-Key $e 'surface')
                    if ($surface -like 'remote*') { $s.surface = $surface }
                }
            }
        }
    }
    $ledger = if ($Clone) { Join-Path $Clone 'spend/routine-fires.jsonl' }
    if ($ledger -and (Test-Path -LiteralPath $ledger)) {
        foreach ($e in Read-JsonLines $ledger) {
            $start = ConvertTo-Epoch (Get-Key $e 'fired_at'); $end = ConvertTo-Epoch (Get-Key $e 'finished_at')
            if ($null -eq $start -or $start -lt $from) { continue }
            $usd = (Get-Key $e 'session_usage_cost_usd') ?? (Get-Key $e 'total_cost_usd')
            $id = [string]((Get-Key $e 'session_id') ?? "$(Get-Key $e 'trigger_id')@$start")
            $routines[$id] = @{
                id = $id; start = $start; end = $(if ($null -eq $end) { $start } else { $end }); name = [string](Get-Key $e 'name'); trigger = [string](Get-Key $e 'trigger_id')
                model = [string](Get-Key $e 'last_served_model'); usd = $(if ($null -eq $usd) { $null } else { [double]$usd })
            }
        }
    }
    @{ sessions = @($sessions.Values | Sort-Object { $_.times.Min }); routines = @($routines.Values | Sort-Object { $_.start }) }
}

# ---------- document ----------

function Get-TimelineWeights([string]$Path = (Join-Path $PSScriptRoot 'timeline-weights.json')) {
    Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable -Depth 10
}

# A table's own key for a model, or $null: the name with its suffixes taken off, then the same key without regard to
# case, then the longest key the name starts with (the estimator's resolve_model). A guess by family does not count.
function Resolve-ModelKey($Table, [string]$Model) {
    $name = Get-ModelName $Model
    if ($Table.Contains($name)) { return $name }  # nearly every call; a document prices tens of thousands of rows
    $keys = @($Table.get_Keys())
    $name = $name.ToLowerInvariant(); $best = $null
    foreach ($key in $keys) {
        $k = ([string]$key).ToLowerInvariant()
        if ($name -ceq $k) { return [string]$key }
        if ($name.StartsWith($k, [StringComparison]::Ordinal) -and ($null -eq $best -or $k.Length -gt $best.Length)) { $best = $k; $found = [string]$key }
    }
    if ($best) { $found }
}

# The key of the newest row of a model's family, by version number (5-10 is newer than 5-9), or $null. It is the guess
# for a model Resolve-ModelKey finds nothing for, and whatever is priced from it counts as assumed.
function Get-FamilyNewestKey($Table, [string]$Model) {
    if ((Get-ModelName $Model) -notmatch '^claude-(?<family>[a-z]+)-') { return }
    $prefix = "claude-$($Matches.family)-"
    $best = $null; $top = ''
    foreach ($key in @($Table.get_Keys() | Sort-Object)) {
        if (-not ([string]$key).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        # The version's numbers, each padded to one width, so that they compare in order as one string.
        $rank = -join @([regex]::Matches((Get-ModelName $key).Substring($prefix.Length), '\d+') | ForEach-Object { $_.Value.PadLeft(12, '0') })
        if ($null -eq $best -or [string]::CompareOrdinal($rank, $top) -gt 0) { $best = [string]$key; $top = $rank }
    }
    $best
}

# ---------- weight tables by time ----------
# The weights file lists every accepted table with the instant it prices from (claude-plan-usage-estimator's index).
# A call is priced at the table in force at its time; a model that table lacks takes the earliest later table that has
# the model's own row; only then a guess by family, on the table in force.

# An instant as UTC ticks. It must name its zone; -Zulu asks for the `Z` form, as an index's `effective` is written.
# (ConvertFrom-Json turns such a string into a DateTime: of kind Utc for `Z`, Local for an offset.)
function ConvertTo-InstantTicks($Value, [switch]$Zulu) {
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified -or ($Zulu -and $Value.Kind -ne [DateTimeKind]::Utc)) { throw [ArgumentException]::new('table index: not a UTC instant') }
        return $Value.ToUniversalTime().Ticks
    }
    $zone = if ($Zulu) { 'Z' } else { '(Z|[+-]\d{2}:\d{2})' }
    if ($Value -isnot [string] -or $Value -cnotmatch "^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d{1,7})?)?$zone\z") { throw [ArgumentException]::new('table index: not a UTC instant') }
    [datetimeoffset]::Parse($Value, [cultureinfo]::InvariantCulture).UtcTicks
}

# When each entry of an index starts, in UTC ticks. Throws unless ids are unique, every rate is above zero and the
# instants strictly increase.
function Get-TableStarts([object[]]$Entries) {
    if (-not $Entries.Count) { throw [ArgumentException]::new('table index: no tables') }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $starts = [long[]]::new($Entries.Count)
    for ($i = 0; $i -lt $Entries.Count; $i++) {
        $e = $Entries[$i]
        $id = $e['id']; $rate = $e['usd_per_point']
        if ($id -isnot [string] -or -not $id -or -not $seen.Add($id)) { throw [ArgumentException]::new('table index: ids must be unique strings') }
        if (-not ($rate -is [double] -or $rate -is [long] -or $rate -is [int] -or $rate -is [decimal]) -or -not ([double]$rate -gt 0) -or [double]::IsInfinity([double]$rate)) { throw [ArgumentException]::new('table index: usd_per_point must be above zero') }
        $starts[$i] = ConvertTo-InstantTicks $e['effective'] -Zulu
        if ($i -and $starts[$i] -le $starts[$i - 1]) { throw [ArgumentException]::new('table index: effective instants must strictly increase') }
    }
    , $starts
}

# The id of the table that prices $Instant by an index document (the estimator's table_for): the last entry whose
# `effective` is not after it. Throws for a bad index, an instant with no zone and one before the first entry.
function Get-TableFor($Index, $Instant) {
    if ($Index['schema'] -ne 1) { throw [ArgumentException]::new('table index: unsupported schema') }
    $entries = @($Index['tables'])
    foreach ($e in $entries) {
        if ($e -isnot [Collections.IDictionary] -or (@($e.get_Keys() | Sort-Object) -join ',') -cne 'effective,id,usd_per_point') { throw [ArgumentException]::new('table index: an entry has exactly id, effective and usd_per_point') }
    }
    $starts = Get-TableStarts $entries
    $ticks = ConvertTo-InstantTicks $Instant
    for ($i = $entries.Count - 1; $i -ge 0; $i--) { if ($starts[$i] -le $ticks) { return [string]$entries[$i]['id'] } }
    throw [ArgumentException]::new('table index: the instant is before the first table')
}

# The tables of a weights file, oldest first, with their starts and the resolutions made so far. Worked out once for a
# weights object and kept on it. Weights with no `tables` are one table for all time.
function Get-PricingTables($Weights) {
    $held = $Weights['by_time']
    if ($null -ne $held) { return $held }
    if ($Weights.Contains('tables')) { $tables = @($Weights['tables']); $starts = Get-TableStarts $tables }
    else { $tables = @(@{ id = $Weights['id']; usd_per_point = $Weights['usd_per_point']; models = $Weights['models'] }); $starts = [long[]]::new(1) }
    $held = @{ tables = $tables; starts = $starts; resolved = @{} }
    $Weights['by_time'] = $held
    $held
}

# The place of the table in force at $At (epoch seconds); with no time, the newest. Before the first, the first.
function Get-TableIndex($Weights, [Nullable[long]]$At) {
    $p = Get-PricingTables $Weights
    $i = $p.tables.Count - 1
    if ($null -ne $At -and $i) {
        $ticks = 621355968000000000L + [long]$At * 10000000L
        while ($i -gt 0 -and $p.starts[$i] -gt $ticks) { $i-- }
    }
    $i
}

# Which table and row price a model while the table at $InForce is in force: @{ index; key; guessed }, with a $null
# key when nothing does. Resolved once for each model and table, not for each row.
function Resolve-CallModel($Weights, [string]$Model, [int]$InForce) {
    $p = Get-PricingTables $Weights
    $at = "$InForce|$Model"
    $hit = $p.resolved[$at]
    if ($null -ne $hit) { return $hit }
    $hit = @{ index = $InForce; key = $null; guessed = $false }
    for ($i = $InForce; $i -lt $p.tables.Count; $i++) {
        $key = Resolve-ModelKey $p.tables[$i]['models'] $Model
        if ($key) { $hit.index = $i; $hit.key = $key; break }
    }
    if (-not $hit.key) {
        $hit.key = Get-FamilyNewestKey $p.tables[$InForce]['models'] $Model
        $hit.guessed = [bool]$hit.key
    }
    $p.resolved[$at] = $hit
    $hit
}

# The dollars one point is worth at the table in force at $At.
function Get-CallRate($Weights, [Nullable[long]]$At) { [double](Get-PricingTables $Weights).tables[(Get-TableIndex $Weights $At)]['usd_per_point'] }

# Points (% of the weekly allowance) for one row's tokens at the time of its call ($At, epoch seconds; with none, the
# newest table), and the share of them that rests on assumed weights. $null points when the model has no weights.
# `table` says the weights are the model's own, not its family's; `index` is the place of the table they came from.
function Get-CallPoints {
    param($Weights, [string]$Model, [long[]]$Tokens, [Nullable[long]]$At)
    # A document prices tens of thousands of rows: what is already worked out is read here, without a function call.
    $p = $Weights['by_time'] ?? (Get-PricingTables $Weights)
    $i = $p.tables.Count - 1
    if ($null -ne $At -and $i) {
        $ticks = 621355968000000000L + $At * 10000000L
        while ($i -gt 0 -and $p.starts[$i] -gt $ticks) { $i-- }
    }
    $found = $p.resolved["$i|$Model"] ?? (Resolve-CallModel $Weights $Model $i)
    $key = $found.key
    # A model no table has is priced like its family's, and all of it counts as assumed.
    $guessed = $found.guessed
    $row = if ($key) { $p.tables[$found.index]['models'][$key] }
    if (-not $row) { return @{ points = $null; assumed = $null; table = $false; index = $found.index } }
    $kinds = 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output'
    $total = 0.0; $assumed = 0.0
    for ($i = 0; $i -lt 5; $i++) {
        $p = $Tokens[$i] / 1e6 * $row[$kinds[$i]].point
        $total += $p
        if ($row[$kinds[$i]].basis -eq 'assumed') { $assumed += $p }
    }
    @{ points = $total; assumed = $(if ($guessed) { 1.0 } elseif ($total -gt 0) { $assumed / $total } else { 0.0 }); table = -not $guessed; index = $found.index }
}

function Get-SessionSurface($Session) {
    if (Get-Key $Session 'experiment') { return 'experiment' }
    if ($Session.root -eq 'cloud') { if ((Get-Key $Session 'kind') -eq 'Claude Duet') { return 'duet' } else { return 'cloud' } }
    if ($Session.root -eq 'cowork') { return 'cowork' }
    if ($Session.thread) { return 'thread' }
    switch -Wildcard ([string]$Session.entrypoint) {
        'claude-desktop*' { return 'desktop' }
        'cli' { return 'cli' }
        # Anything else is named by its own entrypoint label, which the page reads from `entry`: `sdk-cli` stays
        # `sdk-cli`, and a session with no label is shown as having none.
        default { return 'entrypoint' }
    }
}

# The log's entrypoint label as it is published: one line, 80 characters at most.
function Format-Entrypoint([string]$Label) {
    $l = ($Label -replace '\s+', ' ').Trim()
    if ($l.Length -gt 80) { $l.Substring(0, 80) } else { $l }
}

# ---------- Claude Duet's promotional credit ----------
# A weekly amount in dollars that pays for Duet work before the plan's limits do. No endpoint the collector reads
# reports it, so what it has paid for is estimated: Duet's tokens at list prices, in time order, until the week's
# amount is used up. What the credit paid for does not move the plan meter, so the page keeps it out of the
# percentages. config.json "timeline" "duetCredit": {} turns this on; each date and the amount can be set.
$script:DuetDefaults = [ordered]@{
    start     = '2026-11-24T00:00:00-05:00'   # from here Duet work can be paid by the credit
    reset     = '2026-11-30T12:00:00-05:00'   # any one of the weekly resets: credit weeks are 7 days each from it, both ways
    until     = '2027-01-09T00:00:00-08:00'   # the credit ends January 8, 2027 at 11:59 PM Pacific
    hideAfter = '2027-01-01T00:00:00-05:00'   # from here the live card and the current week's block are not shown
    weeklyUsd = 500
}
$script:DuetWeek = 7 * 86400

# $null when not configured, and (with a warning the collector logs) when a value is not usable.
function Get-DuetCredit($Settings) {
    $given = Get-Key $Settings 'duetCredit'
    if ($null -eq $given -or $given -is [bool] -and -not $given) { return $null }
    $out = [ordered]@{}
    foreach ($pair in @(@('start', 'start'), @('reset', 'reset'), @('until', 'until'), @('hideAfter', 'hide_after'))) {
        $v = (Get-Key $given $pair[0]) ?? $script:DuetDefaults[$pair[0]]
        # An offset is required: without one the machine's own zone would decide what the time means.
        $ok = if ($v -is [datetime]) { $v.Kind -ne 'Unspecified' } else { "$v" -match '(Z|[+-]\d{2}:\d{2})$' }
        $t = if ($ok) { ConvertTo-Epoch $v }
        if ($null -eq $t) { $out = $null; break }
        $out[$pair[1]] = [long]$t
    }
    $usd = 0.0
    $amount = [Convert]::ToString(((Get-Key $given 'weeklyUsd') ?? $script:DuetDefaults.weeklyUsd), [cultureinfo]::InvariantCulture)
    if (-not $out -or $out.start -ge $out.until -or -not [double]::TryParse($amount, [Globalization.NumberStyles]::Float, [cultureinfo]::InvariantCulture, [ref]$usd) -or $usd -le 0 -or $usd -gt 1000000) {
        Write-Warning 'timeline: duetCredit in config.json is invalid; see the README'
        return $null
    }
    $out['weekly_usd'] = $usd
    $out
}

# Dollars at list price for one row's tokens (input, 5-minute write, 1-hour write, read, output); $null for a model
# with no price. A model the table lacks is priced like its family's, as the weights are.
function Get-ListCost {
    param($Weights, [string]$Model, [long[]]$Tokens)
    $prices = $Weights.list_usd_per_million.models
    $key = (Resolve-ModelKey $prices $Model) ?? (Get-FamilyNewestKey $prices $Model)
    $row = if ($key) { $prices[$key] }
    if (-not $row) { return $null }
    $kinds = 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output'
    $total = 0.0
    for ($i = 0; $i -lt 5; $i++) { $total += $Tokens[$i] / 1e6 * $row[$kinds[$i]] }
    $total
}

# Readings of what Duet itself says a credit week has used: [[epoch, used dollars], ...], sorted, one per time,
# inside the credit period. Two kinds: those typed into config.json ("readings": [{"at": "<time with offset>",
# "leftUsd": 177.09} or "usedUsd"]) from the figure in Duet's settings, and those the collector saved from the usage
# endpoint (Save-DuetReading). A reading is what calibrates the estimate (Set-DuetCovered).
function Get-DuetReadings($Credit, $Given, [string]$Path) {
    $seen = @{}
    foreach ($r in @(Get-Key $Given 'readings')) {
        if ($null -eq $r) { continue }
        $at = Get-Key $r 'at'
        $ok = if ($at -is [datetime]) { $at.Kind -ne 'Unspecified' } else { "$at" -match '(Z|[+-]\d{2}:\d{2})$' }
        $t = if ($ok) { ConvertTo-Epoch $at }
        $left = Get-Key $r 'leftUsd'; $used = Get-Key $r 'usedUsd'
        $usd = if ($null -ne $used) { [double]$used } elseif ($null -ne $left) { $Credit.weekly_usd - [double]$left }
        if ($null -eq $t -or $null -eq $usd -or $usd -lt 0 -or $usd -gt $Credit.weekly_usd) {
            Write-Warning 'timeline: a duetCredit reading in config.json is invalid; see the README'
            continue
        }
        $seen[[long]$t] = $usd
    }
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        try { foreach ($r in @(Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)) { if ($r.Count -ge 2 -and -not $seen.Contains([long]$r[0])) { $seen[[long]$r[0]] = [double]$r[1] } } }
        catch { Write-Warning "timeline: $Path is unreadable and was ignored" }
    }
    @($seen.Keys | Where-Object { $_ -ge $Credit.start -and $_ -lt $Credit.until } | Sort-Object | ForEach-Object { , @([long]$_, [double]$seen[$_]) })
}

# Saves the usage endpoint's own figure for the credit, when it reports one, to $Path: the window the config names
# ("usageKey"), or else the one whose limit is the weekly amount and whose reset falls on a credit week's end. A
# reading is kept when it changed, and at least every half hour; 60 days are kept.
function Save-DuetReading($Credit, $ClaudeSource, [string]$Key, [string]$Path) {
    if (-not (Get-Key $ClaudeSource 'ok')) { return }
    $at = ConvertTo-Epoch (Get-Key $ClaudeSource 'fetched_at')
    if ($null -eq $at) { return }
    $hit = foreach ($o in @(Get-Key $ClaudeSource 'other')) {
        if ($null -eq $o) { continue }
        if ($Key) { if ((Get-Key $o 'id') -eq $Key) { $o }; continue }
        $limit = Get-Key $o 'limit_usd'; $reset = ConvertTo-Epoch (Get-Key $o 'resets_at')
        if ($null -eq $limit -or [Math]::Abs([double]$limit - $Credit.weekly_usd) -gt 0.005 -or $null -eq $reset) { continue }
        $off = (($reset - $Credit.reset) % $script:DuetWeek + $script:DuetWeek) % $script:DuetWeek
        if ([Math]::Min($off, $script:DuetWeek - $off) -le 3600) { $o }
    }
    $o = if ($hit) { @($hit)[0] }
    if ($null -eq $o) { return }
    $used = Get-Key $o 'used_usd'
    if ($null -eq $used -and $null -ne (Get-Key $o 'remaining_usd')) { $used = [double](Get-Key $o 'limit_usd') - [double](Get-Key $o 'remaining_usd') }
    if ($null -eq $used) { return }
    $list = [Collections.Generic.List[object]]::new()
    if (Test-Path -LiteralPath $Path) {
        try { foreach ($r in @(Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)) { if ($r.Count -ge 2 -and $r[0] -ge $at - 60 * 86400) { $list.Add(@([long]$r[0], [double]$r[1])) } } } catch { }
    }
    $last = if ($list.Count) { $list[$list.Count - 1] }
    if ($last -and ($at -le $last[0] -or ([Math]::Abs($last[1] - $used) -lt 0.005 -and $at - $last[0] -lt 1800))) { return }
    $list.Add(@([long]$at, [double]$used))
    Set-Content -LiteralPath $Path -Value (ConvertTo-Json -InputObject $list.ToArray() -Compress -Depth 3) -Encoding utf8
}

# Marks what the credit paid for by appending its dollars to the row (place 19) or the span (place 8). Each credit
# week is filled in time order; whatever starts after the week's amount is used up is left unmarked, so it counts
# against the plan like any other work. The one that crosses the line is covered whole. $Items: @{t; usd; list; i}; list and i say where it is published.
# The estimate misses what the logs do not show (Duet's own calls, tool fees), so a reading of Duet's own figure
# calibrates it: ratio = Duet's figure / the estimate up to the reading's time, from the week's latest reading that is
# at least an hour old (later logs can still arrive for a newer one), else its latest; a week with none takes the
# latest ratio before it, and one with no earlier reading 1. A week is then filled up to its amount / ratio. A ratio
# outside 0.5 to 3 is taken as a bad reading and ignored.
# Returns the readings with the estimate at their time ([t, used, estimate]) and the ratio of each week that has one
# ([week start, ratio, time of the reading it came from]).
function Set-DuetCovered($Credit, [object[]]$Items, [Nullable[long]]$Now) {
    $in = @($Items | Where-Object { $_.t -ge $Credit.start -and $_.t -lt $Credit.until -and $null -ne $_.usd } | Sort-Object { $_.t }, { $_.i })
    $weekOf = { param([long]$t) [long][Math]::Floor(($t - $Credit.reset) / $script:DuetWeek) }
    $readings = @(Get-Key $Credit 'readings')
    $out = [Collections.Generic.List[object]]::new()
    $byWeek = [ordered]@{}
    foreach ($r in $readings) {
        if ($null -eq $r) { continue }
        $w = & $weekOf $r[0]
        $est = 0.0
        foreach ($x in $in) { if ($x.t -ge $r[0]) { break }; if ((& $weekOf $x.t) -eq $w) { $est += $x.usd } }
        $out.Add(@([long]$r[0], [double]$r[1], $est))
        if ($est -le 0 -or $r[1] -le 0) { continue }
        $ratio = $r[1] / $est
        if ($ratio -lt 0.5 -or $ratio -gt 3) { continue }
        $settled = $null -eq $Now -or $Now - $r[0] -ge 3600
        $had = $byWeek[[string]$w]
        if (-not $had -or $settled -or -not $had.settled) { $byWeek[[string]$w] = @{ week = $w; ratio = $ratio; at = [long]$r[0]; settled = $settled } }
    }
    $ratios = @($byWeek.Values | Sort-Object { $_.week })
    $ratioOf = { param([long]$w) $f = 1.0; foreach ($q in $ratios) { if ($q.week -gt $w) { break }; $f = $q.ratio }; $f }
    $spent = @{}
    foreach ($x in $in) {
        $week = & $weekOf $x.t
        $before = [double]$spent[$week]
        if ($before -ge $Credit.weekly_usd / (& $ratioOf $week)) { continue }
        $spent[$week] = $before + $x.usd
        # No list: older than the document, so only counted.
        if ($null -ne $x.list) {
            # Place 19 of a row, or 8 of a span. A row priced from its run's dollars has a place 19 already, empty.
            $mark = @($x.list[$x.i])
            if ($mark.Count -gt 19) { $mark[19] = $x.usd } else { $mark += $x.usd }
            $x.list[$x.i] = $mark
        }
    }
    @{
        readings = @($out)
        ratios   = @($ratios | ForEach-Object { , @(($Credit.reset + $_.week * $script:DuetWeek), $_.ratio, $_.at) })
    }
}

# What the current credit week has used, for the main page's card; $null outside the credit period. spent_usd is the
# estimate at list prices; calibrated_usd is that times the week's ratio (Set-DuetCovered), so Duet's own figure when
# a reading exists. From six hours into the week, the week's pace so far gives where it would end at the reset and, when
# that is past the amount, when it would run out.
function Get-DuetCreditSummary($Doc, [datetimeoffset]$Now) {
    $credit = Get-Key $Doc 'duet_credit'
    if ($null -eq $credit) { return $null }
    $at = $Now.ToUnixTimeSeconds()
    if ($at -lt $credit.start -or $at -ge $credit.until) { return $null }
    $from = $credit.reset + [long][Math]::Floor(($at - $credit.reset) / $script:DuetWeek) * $script:DuetWeek
    $to = [Math]::Min($from + $script:DuetWeek, $credit.until)
    $spent = 0.0
    foreach ($r in $Doc.rows) { if ($r.Count -gt 19 -and $r[0] -ge $from -and $r[0] -lt $to) { $spent += $r[19] } }
    foreach ($g in $Doc.gaps) { if ($g.Count -gt 8 -and $g[0] -ge $from -and $g[0] -lt $to) { $spent += $g[8] } }
    $iso = { param([long]$t) [datetimeoffset]::FromUnixTimeSeconds($t).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $ratio = 1.0; $ratioAt = $null
    foreach ($q in @(Get-Key $credit 'ratios')) { if ($null -ne $q -and $q[0] -le $from) { $ratio = [double]$q[1]; $ratioAt = [long]$q[2] } }
    $official = $null
    foreach ($r in @(Get-Key $credit 'readings')) { if ($null -ne $r -and $r[0] -ge $from -and $r[0] -lt $to -and $r[0] -le $at) { $official = $r } }
    $calibrated = [Math]::Min($credit.weekly_usd, $spent * $ratio)
    $begun = [Math]::Max($from, $credit.start)
    $projected = $null; $runsOut = $null
    if ($at - $begun -ge 6 * 3600) {
        $projected = $calibrated * ($to - $begun) / ($at - $begun)
        if ($calibrated -gt 0 -and $projected -gt $credit.weekly_usd) { $runsOut = & $iso ([long]($begun + ($at - $begun) * $credit.weekly_usd / $calibrated)) }
    }
    [ordered]@{
        as_of = $Doc.generated_at; week_start = & $iso $from; week_end = & $iso $to; hide_after = & $iso $credit.hide_after
        spent_usd = $spent; weekly_usd = $credit.weekly_usd; complete = [bool]$Doc.complete
        ratio = $ratio; ratio_at = $(if ($null -ne $ratioAt) { & $iso $ratioAt }); calibrated_usd = $calibrated
        official_usd = $(if ($official) { [double]$official[1] }); official_at = $(if ($official) { & $iso $official[0] })
        projected_usd = $projected; runs_out_at = $runsOut
    }
}

# Each week that has left the daily files is sealed once, as one document of its own (block-<monday>.json in
# $ArchiveDir), and never made again: the page loads it when someone looks that far back.
function Save-TimelineBlocks {
    param($State, [string]$ArchiveDir, $Weights, [string]$Clone, [datetimeoffset]$Now, [int]$Days = 21, $ContextWindows = @{}, $RoutineAliases, $DuetCredit, $GuidanceVersions)
    $until = Get-PublishFrom $Now $Days
    $weeks = [Collections.Generic.SortedSet[long]]::new()
    foreach ($k in $State.rows.Keys) { $t = [long]($k.Split('|')[0]); if ($t -lt $until) { $null = $weeks.Add((Get-WeekStart $t)) } }
    foreach ($k in $State.meter.Keys) { if ([long]$k -lt $until) { $null = $weeks.Add((Get-WeekStart ([long]$k))) } }
    foreach ($week in $weeks) {
        $path = Join-Path $ArchiveDir ('block-' + [datetimeoffset]::FromUnixTimeSeconds($week).UtcDateTime.ToString('yyyy-MM-dd') + '.json')
        if (Test-Path -LiteralPath $path) { continue }
        $null = New-Item -ItemType Directory -Force -Path $ArchiveDir
        $cloud = Get-CloudActivity -Clone $Clone -Since ([datetimeoffset]::FromUnixTimeSeconds($week)) -Aliases (Get-CloudAliases $State)
        $doc = ConvertTo-TimelineDocument -State $State -Weights $Weights -Cloud $cloud -Roots @() -Complete $true -Now $Now -Days $Days -ContextWindows $ContextWindows -RoutineAliases $RoutineAliases -DuetCredit $DuetCredit -From $week -To ($week + $script:WeekSeconds) -GuidanceVersions $GuidanceVersions
        Write-JsonFile $doc $path
    }
}

# Rows keep their numbers unrounded; the page rounds for display.
function ConvertTo-TimelineDocument {
    param($State, $Weights, $Cloud, [object[]]$Roots, [bool]$Complete, [datetimeoffset]$Now, [int]$Days = 21, $ContextWindows = @{}, $RoutineAliases, $DuetCredit, [Nullable[long]]$From, [Nullable[long]]$To, $GuidanceVersions, [hashtable]$AgentFeeds)
    # [$from, $until): by default everything from the publish start on; a sealed week names its own.
    $from = if ($null -ne $From) { [long]$From } else { Get-PublishFrom $Now $Days }
    $until = if ($null -ne $To) { [long]$To } else { [long]::MaxValue }
    $sessions = [Collections.Generic.List[object]]::new(); $sessionIndex = @{}
    $agents = [Collections.Generic.List[object]]::new(); $agentIndex = @{}
    $models = [Collections.Generic.List[string]]::new()
    $efforts = [Collections.Generic.List[string]]::new()
    $rows = [Collections.Generic.List[object]]::new()
    $marks = @{}
    # Sessions whose own log is counted here (a row of their own, or a difference the service counted): a ledger run of
    # one of these would count it twice. Calls an eval harness made beside a session are not its log.
    $logged = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    # The document names the newest table that prices anything in it: the one in force at its time (a sealed week, at
    # its end), or a later one a row or span borrowed a model from.
    $newest = Get-TableIndex $Weights ([Math]::Min($Now.ToUnixTimeSeconds(), $until - 1))
    # Duet's rows and spans, to be marked once all are known.
    $duet = [Collections.Generic.List[object]]::new()
    $isDuet = { param([int]$i) $DuetCredit -and $sessions[$i].surface -eq 'duet' }
    $routineNames = Get-RoutineNames $State $Cloud $RoutineAliases
    $checks = Get-GuidanceChecks $GuidanceVersions
    # Places in the lists above: tens of thousands of rows look theirs up.
    $modelAt = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    $effortAt = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
    # A session run on this machine under Remote Control is known to the service by its bridge id.
    $bridged = @{}
    foreach ($sid in @($State.sessions.Keys)) { $b = [string](Get-Key $State.sessions[$sid] 'bridge'); if ($b) { $bridged[($b -replace '^session_', 'cse_')] = $sid } }
    $checkedAt = @{}
    if (Get-Key $State 'checked') { foreach ($id in $State.checked.Keys) { $checkedAt[(Get-ShortHash $id)] = [long]$State.checked[$id] } }
    # A session's place in the document's table, added the first time something names it.
    $place = {
        param([string]$sid)
        if (-not $sessionIndex.Contains($sid)) {
            $s = $State.sessions[$sid]
            $sessionIndex[$sid] = $sessions.Count
            # A task line kept by an earlier collector is cleaned on the way out, where its transcript cannot be read again.
            $title = if ($s.title -and $s.title_rank -eq 0) { Format-TaskLine $s.title } else { $s.title }
            $sessions.Add([ordered]@{
                    key = Get-ShortHash $sid; id = $sid.Substring([Math]::Max(0, $sid.Length - 8)); title = $title; from_task = [bool]($title -and $s.title_rank -eq 0)
                    surface = Get-SessionSurface $s; kind = (Get-Key $s 'kind')
                    project = (Get-ProjectOf $State $s); scheduled = [bool](Get-Key $s 'scheduled'); routine = $routineNames.sessions[$sid]
                    entry = (Format-Entrypoint ([string](Get-Key $s 'entrypoint'))); origin = (Get-Key $s 'origin')
                    repo = $s.repo; branch = (Get-Key $s 'branch'); root = $s.root; remote = [bool]$s.remote; prs = @($s.prs)
                    link = (Get-SessionLink $sid $s); channel = (Get-ChannelId $s)
                })
            # Only a run in a temporary folder says so; every other session, like every older document, leaves `temp` out.
            if (Get-Key $s 'temp') { $sessions[$sessions.Count - 1]['temp'] = $true }
            if ($began.Contains($sid)) { $sessions[$sessions.Count - 1]['began'] = $began[$sid] }
            # Left out where there is nothing to say, like every older document.
            $g = Get-GuidanceFacts $s $GuidanceVersions $checks
            $last = $sessions[$sessions.Count - 1]
            if ($g.state) { $last['guide'] = $g.state }
            if ($g.v) { $last['guide_v'] = $g.v }
            if ($null -ne $g.at) { $last['guide_at'] = [long]$g.at }
            # The session that started this one: keyed as that session's own `key`, so the page can tell its group, and
            # titled when its record is here. Left out where none is named, like every older document.
            $parent = [string](Get-Key $s 'parent')
            if ($parent) {
                $ps = if ($State.sessions.Contains($parent)) { $parent } else { $bridged[$parent] }
                $pt = if ($ps) { $State.sessions[$ps].title }
                if ($pt -and $State.sessions[$ps].title_rank -eq 0) { $pt = Format-TaskLine $pt }
                $last['from'] = [ordered]@{ key = Get-ShortHash $(if ($ps) { $ps } else { $parent }); id = $parent.Substring([Math]::Max(0, $parent.Length - 8)); title = $(if ($pt) { [string]$pt } else { $null }) }
            }
            # Where the service starts compacting the session's context (0: compaction off), and the window it is out of.
            $compact = Get-Key $s 'compact_at'
            if ($null -ne $compact) {
                $last['compact_at'] = [long]$compact
                $win = Get-Key $s 'ctx_window'
                if ($win) { $last['ctx_window'] = [long]$win }
            }
        }
        $sessionIndex[$sid]
    }
    # By key as before, except that one bucket's rows of one session, agent, model and effort follow when their latest
    # call came (`ct`) rather than their band: the page's last such row then holds the latest prompt, whatever band that
    # call fell in (a compaction can drop it to a lower band). Sessions, models and efforts keep their first-seen order.
    $rowOrder = @($State.rows.Keys | Sort-Object @{ e = { ($_.Split('|')[0..4]) -join '|' } }, @{ e = { [long](Get-Key $State.rows[$_] 'ct') } }, @{ e = { $_ } })
    $wakes = Get-SessionWakes $State $rowOrder
    # When each session that was at work before this document's rows first was: its first bucket on record.
    $began = @{}
    foreach ($key in $rowOrder) {
        $p = $key.Split('|')
        if ([long]$p[0] -ge $from) { break }
        if (-not $p[2] -and -not $began.Contains($p[1])) { $began[$p[1]] = [long]$p[0] }
    }
    # Rows a usage feed block filed with no dollars for a model the table had no weights for (Add-EvalSummary).
    $unpriced = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $summaries = Get-Key (Get-Key $State 'evals') 'runs'
    if ($summaries) { foreach ($run in $summaries.get_Values()) { if ($run.Contains('unpriced')) { foreach ($key in @($run['unpriced'])) { $null = $unpriced.Add([string]$key) } } } }
    foreach ($key in $rowOrder) {
        $p = $key.Split('|')
        $t = [long]$p[0]
        if ($t -ge $until) { continue }
        if ($t -lt $from) {
            # Too old to publish, but still part of what its credit week has used up.
            if ($DuetCredit -and (Get-SessionSurface $State.sessions[$p[1]]) -eq 'duet') { $duet.Add(@{ t = $t; usd = (Get-ListCost -Weights $Weights -Model $p[3] -Tokens ([long[]]@($State.rows[$key].k))); list = $null; i = $duet.Count }) }
            continue
        }
        $r = $State.rows[$key]
        $sid = $p[1]; $aid = $p[2]
        if (-not $sessionIndex.Contains($sid)) { $null = & $place $sid }
        $ai = -1
        if ($aid) {
            if (-not $agentIndex.Contains($aid)) {
                $a = $State.agents[$aid]
                $desc = [string](Get-Key $a 'desc')
                if ($desc.Length -gt 120) { $desc = $desc.Substring(0, 120) }
                $agentIndex[$aid] = $agents.Count
                $agents.Add([ordered]@{ key = Get-ShortHash $aid; id = $aid.Substring([Math]::Max(0, $aid.Length - 8)); type = [string](Get-Key $a 'type'); desc = $desc })
                # Only an eval harness's role says so (see Add-EvalSummary); a subagent, like every older document, leaves it out.
                if (Get-Key $a 'harness') {
                    $agents[$agents.Count - 1]['harness'] = $true
                    # The source (its key, and the name an earlier form kept) goes to the caller (the account export), never
                    # into the document.
                    if ($null -ne $AgentFeeds -and ((Get-Key $a 'src') -or (Get-Key $a 'feed'))) { $AgentFeeds[$agents.Count - 1] = @{ src = [string](Get-Key $a 'src'); feed = [string](Get-Key $a 'feed') } }
                    # What its run tested, and in which arm, where the summary said: names like any other, so in the
                    # encrypted document only.
                    foreach ($name in 'subject', 'target', 'arm') { if (Get-Key $a $name) { $agents[$agents.Count - 1][$name] = [string]$a[$name] } }
                }
            }
            $ai = $agentIndex[$aid]
        }
        $harness = $ai -ge 0 -and (Get-Key $agents[$ai] 'harness')
        if (-not $harness) { $null = $logged.Add($sid) }
        if (-not $modelAt.ContainsKey($p[3])) { $modelAt[$p[3]] = $models.Count; $models.Add($p[3]) }
        if (-not $effortAt.ContainsKey($p[4])) { $effortAt[$p[4]] = $efforts.Count; $efforts.Add($p[4]) }
        $tokens = [long[]]@($r.k)
        $points = Get-CallPoints -Weights $Weights -Model $p[3] -Tokens $tokens -At $t
        if ($null -ne $points.points -and $points.index -gt $newest) { $newest = $points.index }
        # An eval role's calls that the table cannot price from tokens (no token counts were kept, or the table has
        # no weights for the model) are priced from the dollars their summary records, at the table's dollars a
        # point: skills-evals' own rule (harness/allowance_points.py, `legacy_usd_per_point`), on the owner's word
        # (2026-12-08). The row says so by carrying those dollars in place 20, and all of it counts as assumed. Only a
        # harness row keeps dollars; a transcript's row for such a model is priced like its family's, as ever. A row
        # filed from a usage feed block with no dollars either is unpriced, never guessed by family (the port's R5).
        $priced = $null
        $usd = Get-Key $r 'usd'
        $rate = if ($usd -gt 0 -and -not $points.table) { Get-CallRate $Weights $t }
        if ($rate -gt 0) {
            $priced = [Math]::Round([double]$usd, 6)
            $points = @{ points = [double]$usd / $rate; assumed = 1.0 }
        }
        elseif ($unpriced.Contains($key) -and -not $points.table) { $points = @{ points = $null; assumed = $null } }
        # The five most used tools; MCP names keep only the server's tool part.
        # Most rows have none or one, which need no sorting.
        $tools = @()
        if ($r.tools.Count -eq 1) { foreach ($name in $r.tools.get_Keys()) { $tools = @(, @(($name -replace '^mcp__.*__', ''), [int]$r.tools[$name])) } }
        elseif ($r.tools.Count) {
            $tools = @($r.tools.GetEnumerator() | Sort-Object -Property @{ e = { $_.Value }; Descending = $true }, @{ e = { $_.Key } } |
                    Select-Object -First 5 | ForEach-Object { , @(($_.Key -replace '^mcp__.*__', ''), [int]$_.Value) })
        }
        if (-not $marks.Contains($sid)) {
            $m = Get-Key $State.sessions[$sid] 'marks'
            $marks[$sid] = @(if ($m) { $m.Keys | ForEach-Object { , @([long]$_, $m[$_][0], $m[$_][1]) } | Sort-Object { $_[0] } })
        }
        # The latest prompt before the bucket ends; the client is the latest person's.
        $client = ''; $trigger = ''
        foreach ($mk in $marks[$sid]) {
            if ($mk[0] -ge $t + 300) { break }
            if ($mk[1] -or $mk[2] -eq 'human') { $client = $mk[1] }
            $trigger = $mk[2]
        }
        if (& $isDuet $sessionIndex[$sid]) { $duet.Add(@{ t = $t; usd = (Get-ListCost -Weights $Weights -Model $p[3] -Tokens $tokens); list = $rows; i = $rows.Count }) }
        $row = @($t, $sessionIndex[$sid], $ai, $modelAt[$p[3]], $effortAt[$p[4]], [int]$r.n,
            $tokens[0], $tokens[1], $tokens[2], $tokens[3], $tokens[4], $points.points, $points.assumed, $tools, @(Get-Key $r 'skills' | Where-Object { $_ }), $client, $trigger,
            [long](Get-Key $r 'cx'), [long](Get-Key $r 'cl'))
        # Place 19 is what Claude Duet's credit paid (Set-DuetCovered), left empty here.
        if ($null -ne $priced) { $row += @($null, $priced) }
        # Place 21 is how often the session woke by this bucket since its bucket before, on the bucket's first row only.
        if (-not $aid -and $wakes.Contains("$t|$sid")) { $row += @($null, $null, $wakes["$t|$sid"]); $wakes.Remove("$t|$sid") }
        $rows.Add($row)
    }
    # Use the service counted for one session beyond its log (see Update-ServiceGaps): [from, to, session, points,
    # input, cache write, cache read, output]. The points are the most the page may put down to the session in that
    # span: the tokens at the weights of the model the list names for the session, cache writes at the 5-minute weight
    # (the service does not say which kind they were). Without a weight there is no such limit, so nothing is published.
    $gaps = [Collections.Generic.List[object]]::new()
    $known = Get-Key $State 'gaps'
    foreach ($sid in @(if ($known) { $known.Keys | Sort-Object })) {
        if (-not $State.sessions.Contains($sid)) { continue }
        $g = $known[$sid]
        foreach ($seg in @($g.segs)) {
            if ([long]$seg[0] -ge $until) { continue }
            if ([long]$seg[1] -lt $from) {
                if ($DuetCredit -and (Get-SessionSurface $State.sessions[$sid]) -eq 'duet') { $duet.Add(@{ t = [long]$seg[0]; usd = (Get-ListCost -Weights $Weights -Model ([string](Get-Key $g 'model')) -Tokens ([long[]]@([long]$seg[2], [long]$seg[3], 0, [long]$seg[4], [long]$seg[5]))); list = $null; i = $duet.Count }) }
                continue
            }
            $priced = Get-CallPoints -Weights $Weights -Model ([string](Get-Key $g 'model')) -Tokens ([long[]]@([long]$seg[2], [long]$seg[3], 0, [long]$seg[4], [long]$seg[5])) -At ([long]$seg[0])
            $points = $priced.points
            if ($null -eq $points -or $points -le 0) { continue }
            if ($priced.index -gt $newest) { $newest = $priced.index }
            $at = & $place $sid
            $null = $logged.Add($sid)
            if (& $isDuet $at) { $duet.Add(@{ t = [long]$seg[0]; usd = (Get-ListCost -Weights $Weights -Model ([string](Get-Key $g 'model')) -Tokens ([long[]]@([long]$seg[2], [long]$seg[3], 0, [long]$seg[4], [long]$seg[5]))); list = $gaps; i = $gaps.Count }) }
            $gaps.Add(@([long]$seg[0], [long]$seg[1], $at, $points, [long]$seg[2], [long]$seg[3], [long]$seg[4], [long]$seg[5]))
        }
    }
    $calibration = if ($DuetCredit) { Set-DuetCovered $DuetCredit @($duet) -Now $Now.ToUnixTimeSeconds() }
    # Meter: a reading is kept when it differs from a neighbor, and at least every half hour, so gaps stay visible.
    $times = @($State.meter.Keys | ForEach-Object { [long]$_ } | Where-Object { $_ -ge $from -and $_ -lt $until } | Sort-Object)
    $meter = [Collections.Generic.List[object]]::new()
    $kept = [long]0
    for ($i = 0; $i -lt $times.Count; $i++) {
        $m = $State.meter["$($times[$i])"]
        if ($null -eq $m[0]) { continue }
        $sig = "$($m[0])|$($m[1])"
        $prev = if ($i -gt 0) { $x = $State.meter["$($times[$i - 1])"]; "$($x[0])|$($x[1])" }
        $next = if ($i -lt $times.Count - 1) { $x = $State.meter["$($times[$i + 1])"]; "$($x[0])|$($x[1])" }
        if ($sig -ne $prev -or $sig -ne $next -or $times[$i] - $kept -ge 1800) {
            $meter.Add(@($times[$i], $m[0], $m[1], $m[2])); $kept = $times[$i]
        }
    }
    $named = (Get-PricingTables $Weights).tables[$newest]
    $doc = [ordered]@{
        schema = 1; generated_at = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); from = $from
        pending_cloud = [int](Get-Key $State 'cloud_pending') + [int](Get-Key $State 'cloud_unguided'); pending_files = [int](Get-Key $State 'files_pending')
        weights = $named['id']; usd_per_point = $named['usd_per_point']; complete = $Complete
        roots = @($Roots | ForEach-Object { [ordered]@{ name = $_.name; ok = [bool]$_.ok } })
        meter = @($meter); sessions = @($sessions); agents = @($agents); models = @($models); efforts = @($efforts); rows = @($rows)
        context_windows = $ContextWindows
        gaps = @($gaps)
        # Fifth: the repositories its events ran in. Sixth: the latest time the session's log was seen to hold all the service counted for it, or null.
        cloud = @($Cloud.sessions | Where-Object { @($_.times | Where-Object { $_ -ge $from -and $_ -lt $until }).Count } |
                ForEach-Object { , @($_.surface, @($_.times | Where-Object { $_ -ge $from -and $_ -lt $until }), @($_.skills | Select-Object -First 5), $_.id, @(@(Get-Key $_ 'repos') | Where-Object { $_ } | Select-Object -First 8), $checkedAt[$_.id]) })
        routines = @($Cloud.routines | Where-Object { $_.end -ge $from -and $_.start -lt $until -and -not ($_.id -and $logged.Contains([string]$_.id)) } | ForEach-Object { , @($_.start, $_.end, ($routineNames.triggers[[string](Get-Key $_ 'trigger')] ?? $(if ($RoutineAliases -and $RoutineAliases.ContainsKey([string]$_.name)) { $RoutineAliases[[string]$_.name] } else { $_.name })), $_.model, $_.usd) })
    }
    # What reading the usage feed blocks has counted (Add-FeedCount), with the shadow step's record: numbers and times,
    # kept for the page to show later. Nothing is said while no block has been read.
    $check = Get-FeedCheck $State
    if ($check) { $doc['feed_check'] = $check }
    if ($DuetCredit) {
        # The credit's dates and amount, Duet's own readings with the estimate at their time (the newest 400), and each
        # week's ratio.
        $c = [ordered]@{}
        foreach ($k in 'start', 'reset', 'until', 'hide_after', 'weekly_usd') { $c[$k] = $DuetCredit[$k] }
        $c['readings'] = @($calibration.readings | Select-Object -Last 400)
        $c['ratios'] = @($calibration.ratios)
        $doc['duet_credit'] = $c
    }
    $doc
}

# How often each session woke, by the row it woke on ("time|session" to a count). A wake is a turn after the session's
# first: every prompt mark (see Add-PromptMark) is one turn's start. It is filed on the first bucket of the session's own
# calls that ends after it, so a bucket's count never changes once later ones exist. A mark with no call within an hour
# started nothing that used the plan, and is left out. $RowOrder is the row keys, oldest first.
function Get-SessionWakes($State, [string[]]$RowOrder) {
    $wakes = @{}; $starts = @{}; $next = @{}; $done = @{}
    foreach ($key in $RowOrder) {
        $p = $key.Split('|')
        $sid = $p[1]
        if ($p[2] -or $done.Contains("$($p[0])|$sid")) { continue }
        $done["$($p[0])|$sid"] = $true
        if (-not $starts.Contains($sid)) {
            $m = Get-Key $State.sessions[$sid] 'marks'
            $starts[$sid] = [long[]]@(if ($m) { $m.Keys | ForEach-Object { [long]$_ } | Sort-Object })
            # The first turn is the start, not a wake, unless the session was at work before its first mark.
            $next[$sid] = if ($starts[$sid].Count -and $starts[$sid][0] -lt [long]$p[0] + $script:BucketSeconds) { 1 } else { 0 }
        }
        $t = [long]$p[0]; $list = $starts[$sid]; $n = 0
        while ($next[$sid] -lt $list.Count -and $list[$next[$sid]] -lt $t + $script:BucketSeconds) {
            if ($list[$next[$sid]] -ge $t - 3600) { $n++ }
            $next[$sid]++
        }
        if ($n) { $wakes["$t|$sid"] = $n }
    }
    $wakes
}

# gzip, then AES-256-GCM with the dashboard's key. Same envelope as usage.json plus "zip". The gist keeps every
# revision, so size matters.
function Protect-TimelineJson {
    param([string]$Json, [string]$Key)
    $kb = [Convert]::FromBase64String($Key.Replace('-', '+').Replace('_', '/').PadRight($Key.Length + (4 - $Key.Length % 4) % 4, '='))
    if ($kb.Length -ne 32) { throw 'The usage key must be 32 bytes, base64url.' }
    $buffer = [IO.MemoryStream]::new()
    $zip = [IO.Compression.GZipStream]::new($buffer, [IO.Compression.CompressionLevel]::Optimal, $true)
    $plain = [Text.Encoding]::UTF8.GetBytes($Json)
    $zip.Write($plain, 0, $plain.Length); $zip.Dispose()
    $data = $buffer.ToArray()
    $iv = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
    $ct = [byte[]]::new($data.Length); $tag = [byte[]]::new(16)
    $aes = [System.Security.Cryptography.AesGcm]::new($kb, 16)
    try { $aes.Encrypt($iv, $data, $ct, $tag) } finally { $aes.Dispose() }
    $b64 = { param([byte[]]$b) [Convert]::ToBase64String($b).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
    [ordered]@{ v = 1; enc = 'A256GCM'; zip = 'gzip'; iv = & $b64 $iv; ct = & $b64 ([byte[]]($ct + $tag)) } | ConvertTo-Json -Compress
}

# ---------- I/O ----------

function Get-TimelineRoots {
    $roots = @(@{ name = 'windows'; path = (Join-Path $HOME '.claude/projects'); ok = $true })
    if (-not $IsWindows) { $roots[0].name = 'linux' }
    if ($IsWindows) {
        # Cowork (desktop local-agent) sessions keep their own transcripts under the app's data folder.
        $app = @(@(Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Claude-Data/*') -Directory -ErrorAction SilentlyContinue) +
                @(Get-Item -LiteralPath (Join-Path $env:APPDATA 'Claude') -ErrorAction SilentlyContinue) |
                Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'local-agent-mode-sessions') } | ForEach-Object { $_.FullName } | Sort-Object -Unique)
        foreach ($dir in $app) { $roots += @{ name = 'cowork'; path = (Join-Path $dir 'local-agent-mode-sessions'); only = '*\.claude\projects\*'; ok = $true } }
    }
    if ($IsWindows -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        # As for the login: WSL is read only when it is already running, so this never boots it.
        $running = ((wsl.exe --list --running --quiet 2>$null) -join '') -replace "`0", ''
        $found = if ($running.Trim()) { @(wsl.exe -e sh -c 'cd ~/.claude/projects 2>/dev/null && pwd && wslpath -w .' 2>$null) } else { @() }
        $ok = $found.Count -eq 2
        $roots += @{ name = 'wsl'; path = $(if ($ok) { [string]$found[1] }); distro_path = $(if ($ok) { [string]$found[0] }); ok = $ok }
    }
    @($roots | Where-Object { -not $_.ok -or (Test-Path -LiteralPath $_.path) })
}

# Claude Code keeps a small file per running session that names its cloud (Remote Control) id. Noting it while the
# session runs is what later gives a local thread the title the session list has for it. The files are never cleaned up
# (905 on 2026-12-29, nearly all weeks old, and half a minute to read through the WSL share), so what each one says is
# kept in `bridge_files` in the state, and only a file that was written since is read.
function Add-LiveBridges($State, [object[]]$Roots) {
    $had = Get-Key $State 'bridge_files'
    $held = @{}
    foreach ($root in @($Roots | Where-Object { $_.ok -and $_.name -in 'windows', 'wsl', 'linux' })) {
        $dir = Join-Path (Split-Path $root.path) 'sessions'
        foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            $as = "$($file.LastWriteTimeUtc.Ticks)|$($file.Length)"
            $f = Get-Key $had $file.FullName
            if (-not $f -or $f[0] -cne $as) {
                try { $d = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -AsHashtable }
                catch { Write-Verbose 'skipped an unreadable session file'; continue }
                $f = @($as, [string](Get-Key $d 'sessionId'), [string](Get-Key $d 'bridgeSessionId'))
            }
            $held[$file.FullName] = $f
            if ($f[1] -and $f[2] -and $State.sessions.Contains($f[1])) { $State.sessions[$f[1]]['bridge'] = $f[2] }
        }
    }
    # A root that is away for now (WSL stopped) keeps what is known of its files.
    foreach ($path in @(if ($had) { $had.Keys })) {
        if (-not $held.Contains($path) -and @($Roots | Where-Object { -not $_.ok }).Count) { $held[$path] = $had[$path] }
    }
    $State['bridge_files'] = $held
}

# Titles from the desktop app, for sessions whose transcript carries none.
function Add-DesktopTitles($State) {
    if (-not $IsWindows) { return }
    $patterns = @(
        (Join-Path $env:LOCALAPPDATA 'Claude-Data/*/claude-code-sessions/*/*/local_*.json'),
        (Join-Path $env:APPDATA 'Claude/claude-code-sessions/*/*/local_*.json'))
    $wanted = @($State.sessions.Keys | Where-Object { $State.sessions[$_].title_rank -lt 1 })
    if (-not $wanted.Count) { return }
    foreach ($file in @(Get-ChildItem -Path $patterns -File -ErrorAction SilentlyContinue)) {
        try { $d = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json -AsHashtable -Depth 100 }
        catch { Write-Verbose 'skipped an unreadable desktop session file'; continue }
        $sid = [string](Get-Key $d 'cliSessionId')
        if ($sid -and $State.sessions.Contains($sid)) {
            Set-SessionTitle $State.sessions[$sid] (Get-Key $d 'title') 1
            $bridge = @(Get-Key $d 'bridgeSessionIds' | Where-Object { $_ })
            if ($bridge.Count) { $State.sessions[$sid]['bridge'] = [string]$bridge[-1] }
        }
    }
}

# Where a piece of work can be opened again, as ids only, published inside the encrypted document alone. A cloud
# session (the session list's cse_ id) and a local one with a Remote Control bridge share one id space, written here
# in the session_ form the service's own links use; a transcript's id on this machine is never published. The page
# decides which of these it links (AGENTS.md, "Links to the work").
function Get-SessionLink([string]$Id, $Session) {
    $cloud = if ($Session.root -eq 'cloud') { $Id } else { [string](Get-Key $Session 'bridge') }
    if ($cloud -match '^(?:cse|session)_(?<id>[A-Za-z0-9_-]{8,80})$') { 'session_' + $Matches.id }
}
function Get-ChannelId($Session) {
    $id = [string](Get-Key $Session 'channel')
    if ($id -match '^chan_[A-Za-z0-9]{8,80}$') { $id }
}

# A name that stays the same for one session or subagent in every daily file, without publishing its whole id.
function Get-ShortHash([string]$Text) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).Substring(0, 16)
}

# The gist keeps every revision and ciphertext does not delta, so the document is published as one file per UTC day,
# each complete in itself: a day that is over stops changing and is not sent again.
function Split-TimelineDocument($Doc) {
    $days = [Collections.Generic.SortedDictionary[string, object]]::new([StringComparer]::Ordinal)
    $dayNames = @{}
    $dayOf = { param([long]$t) $n = [long][Math]::Floor($t / 86400); if (-not $dayNames.Contains($n)) { $dayNames[$n] = & $nameOf $t }; $dayNames[$n] }
    $nameOf = { param([long]$t) 'timeline-' + [datetimeoffset]::FromUnixTimeSeconds($t).UtcDateTime.ToString('yyyy-MM-dd') + '.json' }
    $part = {
        param([long]$t)
        $name = & $dayOf $t
        if (-not $days.ContainsKey($name)) {
            $days[$name] = @{
                at = $t - ($t % 86400)
                meter = [Collections.Generic.List[object]]::new(); rows = [Collections.Generic.List[object]]::new()
                cloud = [Collections.Generic.List[object]]::new(); routines = [Collections.Generic.List[object]]::new(); gaps = [Collections.Generic.List[object]]::new()
                sessions = [Collections.Generic.List[object]]::new(); agents = [Collections.Generic.List[object]]::new()
                models = [Collections.Generic.List[string]]::new(); efforts = [Collections.Generic.List[string]]::new()
                sessionAt = @{}; agentAt = @{}
            }
        }
        $days[$name]
    }
    # The day's own table position of an entry from the whole document's table.
    $place = {
        param($Table, $Known, $Index, $Value)
        if (-not $Known.Contains($Index)) { $Known[$Index] = $Table.Count; $Table.Add($Value) }
        $Known[$Index]
    }
    foreach ($r in $Doc.rows) {
        $d = & $part $r[0]
        $row = @($r)
        $row[1] = & $place $d.sessions $d.sessionAt $r[1] $Doc.sessions[$r[1]]
        if ($r[2] -ge 0) { $row[2] = & $place $d.agents $d.agentAt $r[2] $Doc.agents[$r[2]] }
        $model = $Doc.models[$r[3]]; $effort = $Doc.efforts[$r[4]]
        if (-not $d.models.Contains($model)) { $d.models.Add($model) }
        if (-not $d.efforts.Contains($effort)) { $d.efforts.Add($effort) }
        $row[3] = $d.models.IndexOf($model); $row[4] = $d.efforts.IndexOf($effort)
        $d.rows.Add($row)
    }
    foreach ($m in $Doc.meter) { (& $part $m[0]).meter.Add($m) }
    foreach ($c in $Doc.cloud) {
        foreach ($group in @($c[1] | Group-Object { & $dayOf $_ })) {
            $times = @($group.Group)
            # Held to the day's own last trace, so a day that is over stops changing while the session goes on.
            $matched = if ($c.Count -gt 5 -and $null -ne $c[5] -and [long]$c[5] -ge [long]$times[0]) { [Math]::Min([long]$c[5], [long]$times[-1]) }
            (& $part $times[0]).cloud.Add(@($c[0], $times, @($c[2]), $(if ($c.Count -gt 3) { $c[3] }), @(if ($c.Count -gt 4) { $c[4] }), $matched))
        }
    }
    foreach ($x in $Doc.routines) { (& $part $x[0]).routines.Add($x) }
    # A span is filed under the day it began on.
    foreach ($x in @(Get-Key $Doc 'gaps')) {
        if ($null -eq $x) { continue }
        $d = & $part $x[0]
        $gap = @($x)
        $gap[2] = & $place $d.sessions $d.sessionAt $x[2] $Doc.sessions[$x[2]]
        $d.gaps.Add($gap)
    }
    $out = [ordered]@{}
    foreach ($name in $days.Keys) {
        $d = $days[$name]
        # Sorted as text, so the same content always makes the same file.
        $stable = { param($list) @($list | Sort-Object { ConvertTo-Json -InputObject $_ -Depth 6 -Compress }) }
        $out[$name] = [ordered]@{
            schema = 1; generated_at = [datetimeoffset]::FromUnixTimeSeconds($d.at).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
            usd_per_point = $Doc.usd_per_point; weights = $Doc.weights; roots = @()
            meter = @($d.meter); sessions = @($d.sessions); agents = @($d.agents); models = @($d.models); efforts = @($d.efforts); rows = @($d.rows)
            context_windows = (Get-Key $Doc 'context_windows')
            cloud = @(& $stable $d.cloud); routines = @(& $stable $d.routines); gaps = @(& $stable $d.gaps)
        }
    }
    $out
}

# Runs `gh` and returns its exit code, or $null when it was stopped for taking longer than $Seconds.
function Invoke-GhBounded([string[]]$Arguments, [double]$Seconds) {
    $info = [Diagnostics.ProcessStartInfo]::new('gh')
    foreach ($a in $Arguments) { $info.ArgumentList.Add($a) }
    # Never prompt: a scheduled task has no one to answer.
    $info.Environment['GH_PROMPT_DISABLED'] = '1'
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true; $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($info)
    try {
        $null = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit([int][Math]::Ceiling($Seconds * 1000))) {
            # Only the process started here, and its children.
            try { $p.Kill($true) } catch { $null = $_ }
            return $null
        }
        $p.ExitCode
    }
    finally { $p.Dispose() }
}

# $Files maps a gist file name to its new content, or to $null to delete it.
# `gh` is stopped after $Seconds: a send that stalls then fails, and the next run sends the same files again, where it used
# to hold the run until the task was stopped at 3 minutes (measured 2026-12-30: 2.6 s for a usual send, and one run whose
# publish stage took 103 s). A send stopped here that had arrived after all is only sent again.
function Publish-TimelineGist([string]$GistId, $Files, [double]$Seconds = 30) {
    $body = @{}
    foreach ($name in $Files.Keys) { $body[$name] = if ($null -eq $Files[$name]) { $null } else { @{ content = $Files[$name] } } }
    $tmp = New-TemporaryFile
    try {
        @{ files = $body } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding utf8
        $code = Invoke-GhBounded -Arguments @('api', '--method', 'PATCH', "gists/$GistId", '--input', $tmp.FullName, '--silent') -Seconds $Seconds
        if ($null -eq $code) { throw "timeline: gist update stopped after $([Math]::Round($Seconds)) seconds; the next run sends it again" }
        if ($code -ne 0) { throw "timeline: gist update failed (exit $code)" }
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

# Sends sealed weeks the archive gist does not hold yet, a few a run, and returns the list the index carries. The
# archive gist is never listed by the page (it asks for each file by name), so it can grow without slowing anything.
function Send-TimelineArchive {
    param($State, [string]$ArchiveDir, [string]$Key, $Archive, [scriptblock]$Publish, [int]$Max = 4)
    if (-not $Archive -or -not $Archive.gist -or -not $Archive.owner) { return $null }
    # A new archive gist or a new key holds none of the weeks yet.
    $mark = Get-ShortHash "$($Archive.gist)|$Key"
    if ((Get-Key $State 'archive_mark') -ne $mark) { $State['archive_mark'] = $mark; $State['archived'] = @{} }
    $files = [ordered]@{}; $added = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $ArchiveDir -Filter 'block-*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        if ($file.Name -notmatch '^block-(?<day>\d{4}-\d{2}-\d{2})\.json$') { continue }
        $day = $Matches.day
        if ($files.Count -ge $Max) { break }
        # A file not written since it was last looked at is not read: there is one for every week on record.
        $stamp = "$($file.Length)|$($file.LastWriteTimeUtc.Ticks)"
        if ($State.archived.Contains($day) -and (Get-Key $State.archived[$day] 'stamp') -eq $stamp) { continue }
        # The name carries the content, so a week that was filled in since it was sent goes again under a new one; the
        # index lists the old one until then, and nothing is removed from the gist.
        $json = Get-Content -Raw -LiteralPath $file.FullName
        $name = "block-$day-$((Get-ShortHash $json).ToLowerInvariant()).json"
        if ($State.archived.Contains($day) -and $State.archived[$day].name -eq $name) { $State.archived[$day]['stamp'] = $stamp; continue }
        $doc = $json | ConvertFrom-Json -AsHashtable -Depth 20
        $text = Protect-TimelineJson -Json $json -Key $Key
        if ($text.Length -gt 3500000) { throw 'timeline: one week has too much data for the page' }
        $files[$name] = $text
        $resets = @($doc.meter | Where-Object { $null -ne $_[3] } | ForEach-Object { [long]([Math]::Round($_[3] / 3600.0, [MidpointRounding]::AwayFromZero) * 3600) } | Sort-Object -Unique)
        $added[$day] = @{ from = [long]$doc.from; name = $name; resets = $resets; stamp = $stamp }
    }
    if ($files.Count) {
        & $Publish $Archive.gist $files
        foreach ($day in $added.Keys) { $State.archived[$day] = $added[$day] }
    }
    [ordered]@{
        owner = $Archive.owner; gist = $Archive.gist
        blocks = @($State.archived.Keys | Sort-Object | ForEach-Object { $b = $State.archived[$_]; [ordered]@{ from = [long]$b.from; name = $b.name; resets = @($b.resets) } })
    }
}

# Sends the daily files that changed and rewrites the small index that lists them. A daily file is removed only once
# the sealed week that holds its day is listed in the index, so nothing published ever disappears.
function Send-Timeline {
    param($State, $Doc, [string]$Key, [string]$GistId, [scriptblock]$Publish, [string]$ArchiveDir, $Archive)
    # A new gist (Install.ps1 -Rotate) holds none of the files yet.
    $sent = if ((Get-Key $State 'gist') -eq (Get-ShortHash $GistId) -and (Get-Key $State 'parts')) { $State.parts } else { @{} }
    $parts = Split-TimelineDocument $Doc
    $files = [ordered]@{}; $hashes = @{}
    foreach ($name in $parts.Keys) {
        $json = $parts[$name] | ConvertTo-Json -Depth 12 -Compress
        $hashes[$name] = Get-ShortHash $json
        if ($sent[$name] -ne $hashes[$name]) { $files[$name] = Protect-TimelineJson -Json $json -Key $Key }
    }
    $listed = if ($ArchiveDir) { Send-TimelineArchive -State $State -ArchiveDir $ArchiveDir -Key $Key -Archive $Archive -Publish $Publish }
    $days = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in $parts.Keys) { $null = $days.Add($name) }
    foreach ($name in @($sent.Keys)) {
        if ($hashes.Contains($name)) { continue }
        $t = ConvertTo-Epoch ($name -replace '^timeline-|\.json$', '')
        $week = [datetimeoffset]::FromUnixTimeSeconds((Get-WeekStart $t)).UtcDateTime.ToString('yyyy-MM-dd')
        if ($listed -and $State.archived.Contains($week)) { $files[$name] = $null; continue }
        # Not archived yet (or there is no archive gist): the file stays. Only with an archive on its way is it still
        # listed, as the week it belongs to will be within a few runs.
        $hashes[$name] = $sent[$name]
        if ($listed) { $null = $days.Add($name) }
    }
    $index = [ordered]@{
        schema = 1; index = $true; generated_at = $Doc.generated_at; from = $Doc.from; complete = $Doc.complete
        roots = @($Doc.roots); days = @($days); pending_cloud = $Doc.pending_cloud; pending_files = (Get-Key $Doc 'pending_files')
    }
    $duet = Get-Key $Doc 'duet_credit'
    if ($duet) { $index['duet_credit'] = $duet }
    # Counters only; they change on most runs, so they stay out of what decides whether the index is sent (`$core`).
    $feedCheck = Get-Key $Doc 'feed_check'
    if ($feedCheck) { $index['feed_check'] = $feedCheck }
    if ($listed) { $index['archive'] = $listed }
    # How much is unread is part of what the index says: the page's notice follows it.
    $core = Get-ShortHash ($index.complete, $index.roots, $index.days, [int]$index.pending_cloud, [int]$index.pending_files, $duet, $listed | ConvertTo-Json -Depth 6 -Compress)
    # The index also goes out hourly with nothing new, so the page can tell an idle machine from a stopped one.
    $quiet = -not $files.Count -and (Get-Key $State 'last_hash') -eq $core
    $sentAt = ConvertTo-Epoch (Get-Key $State 'last_publish')
    if ($quiet -and $null -ne $sentAt -and (ConvertTo-Epoch $Doc.generated_at) - $sentAt -lt 3600) { return $false }
    $files['timeline.json'] = Protect-TimelineJson -Json ($index | ConvertTo-Json -Depth 6 -Compress) -Key $Key
    # GitHub returns a gist file inline up to 1 MB, and the page refuses more than 4 MB.
    foreach ($text in $files.Values) { if ($text -and $text.Length -gt 3500000) { throw 'timeline: one day has too much data for the page' } }
    & $Publish $GistId $files
    $State['gist'] = Get-ShortHash $GistId; $State['parts'] = $hashes; $State['last_hash'] = $core
    $true
}

# config.json "timeline" "contextWindows": {"<model name>": <tokens>}, for a model whose window is not what the page infers
# (200k, or 1M once a session's call passes 200k). Entries that are not a plain model name and a size are dropped.
# ---------- the account export: usage-hourly.json ----------
# config.json "export": {"dir": "<absolute folder>"} (docs/ports/account-export.md), the folder meter-latest.json is
# written to. At each publish the collector writes, beside it, the points the logs hold per UTC hour for the weeks still
# open, numbers only: no session, title, routine or other identifier, and no name but the sources' own (an `evalRuns`
# entry's `name`). Hours, not weeks, so each reader buckets by its own calendar.

# How many weeks the sealed-week fill (tools/fill-sealed-evals.ps1) has filled: its own record is the copy it keeps of
# each week before it writes the week, in archive/before-eval-fill/. A copy of a week that was not written is removed.
function Get-SealedFillCount([string]$ArchiveDir) {
    $dir = Join-Path $ArchiveDir 'before-eval-fill'
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return 0 }
    @([IO.Directory]::GetFiles($dir) | Where-Object { [IO.Path]::GetFileName($_) -cmatch '^block-\d{4}-\d{2}-\d{2}\.json\z' }).Count
}

# The file as an ordered table. `logged` is what the Week page's own estimate holds, which `entries()` and `weekModel()`
# in week.html make of the document: its rows at their points (place 11, the weights, unscaled), without one a Claude
# Duet credit paid for (place 19, which `entries()` drops), and its cloud routine runs, each at its dollars over the
# table's dollars a point, spread evenly over the five-minute buckets it ran in (at most 288), as `entries()` does. What
# the page infers from the meter is no part of the document and is not here. A row the table does not price, and a
# routine run with no cost, add nothing. Routine runs are in no feed. $AgentFeeds maps an agent's place in the document
# to its source (ConvertTo-TimelineDocument): `@{ src = <the source's key>; feed = <the name an earlier form kept> }`, or
# the source's name alone. $SourceNames maps each source's key to the name it has now, and the name is looked up here, at
# the file's making, so a run counts for its source whenever the source was named (a source with no name has no entry).
# An entry that has only the older name counts under it; one with a source counts under that source's name now.
function Get-UsageHourly {
    param($State, $Doc, [hashtable]$AgentFeeds, [string[]]$FeedNames, [datetimeoffset]$Now, [int]$Days, $Weights, [int]$SealedWeeks, [hashtable]$SourceNames = @{})
    $logged = @{}
    $feeds = @{}
    foreach ($name in $FeedNames) { $feeds[$name] = @{} }
    $feedOf = {
        param($Mark)
        if ($Mark -is [string]) { return $Mark }
        $src = [string]$Mark['src']
        if ($src) { return $SourceNames[$src] }
        [string]$Mark['feed']
    }
    $from = Get-PublishFrom $Now $Days
    # The `tables` spans: the place of the table a reader must use from a time on. One starts at the file's start, one at
    # each later effective time it covers, and one at the first hour that holds a row borrowed from a later table (the
    # lender holds every row of the table in force unchanged: tools/build-weights.mjs checks it).
    $spans = @{ $from = (Get-TableIndex $Weights $from) }
    $mark = { param([long]$t, [int]$i) if (-not $spans.ContainsKey($t) -or $spans[$t] -lt $i) { $spans[$t] = $i } }
    $pricing = Get-PricingTables $Weights
    for ($i = 1; $i -lt $pricing.tables.Count; $i++) {
        $start = [long](($pricing.starts[$i] - 621355968000000000L) / 10000000L)
        if ($start -gt $from -and $start -le $Now.ToUnixTimeSeconds()) { & $mark $start $i }
    }
    $models = @(Get-Key $Doc 'models')
    $lent = @{}  # by table in force and model: the place of the table the row is priced at
    foreach ($r in $Doc.rows) {
        $points = $r[11]
        if ($null -eq $points) { continue }
        if ($r.Count -gt 19 -and $null -ne $r[19]) { continue }
        $hour = [long]$r[0] - [long]$r[0] % 3600
        if ($pricing.tables.Count -gt 1 -and [int]$r[3] -lt $models.Count) {
            $inForce = Get-TableIndex $Weights ([long]$r[0])
            $at = "$inForce|$($r[3])"
            if (-not $lent.ContainsKey($at)) {
                $found = Resolve-CallModel $Weights ([string]$models[[int]$r[3]]) $inForce
                $lent[$at] = $(if ($found.key) { [int]$found.index } else { $inForce })
            }
            if ($lent[$at] -gt $inForce) { & $mark $hour $lent[$at] }
        }
        $logged[$hour] = [double]$logged[$hour] + [double]$points
        $ai = [int]$r[2]
        if ($ai -ge 0 -and $AgentFeeds.ContainsKey($ai)) {
            $feed = & $feedOf $AgentFeeds[$ai]
            $by = if ($feed) { $feeds[$feed] }
            if ($null -ne $by) { $by[$hour] = [double]$by[$hour] + [double]$points }
        }
    }
    # Cloud routine runs: [start, end, name, model, usd], at the rate of the table in force when each began.
    foreach ($run in @(Get-Key $Doc 'routines')) {
        if ($null -eq $run -or $null -eq $run[4]) { continue }
        $rate = Get-CallRate $Weights ([long]$run[0])
        if (-not ($rate -gt 0)) { continue }
        $points = [double]$run[4] / $rate
        $first = [long]$run[0] - [long]$run[0] % 300
        $n = [int][Math]::Min(288, [Math]::Max(1, [Math]::Ceiling(([long]$run[1] - $first) / 300.0)))
        for ($k = 0; $k -lt $n; $k++) {
            $t = $first + 300L * $k
            $hour = $t - $t % 3600
            $logged[$hour] = [double]$logged[$hour] + $points / $n
        }
    }
    $iso = { param([long]$t) [datetimeoffset]::FromUnixTimeSeconds($t).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $hours = { param($Map) $o = [ordered]@{}; foreach ($h in @($Map.Keys | Sort-Object)) { $o[(& $iso $h)] = [double]$Map[$h] }; $o }
    $shadow = Get-Key $State 'feed_shadow'
    $byName = Get-Key $shadow 'by_name'
    $out = [ordered]@{}
    foreach ($name in @($FeedNames | Sort-Object -CaseSensitive)) {
        $c = Get-Key $byName $name
        $out[$name] = [ordered]@{ files = [int](Get-Key $c 'files'); mismatched = [int](Get-Key $c 'mismatched'); not_compared = [int](Get-Key $c 'not_compared')
            sealed_weeks = $SealedWeeks; by_hour = (& $hours $feeds[$name]) }
    }
    $current = -1
    $tables = @(foreach ($t in @($spans.Keys | Sort-Object)) {
            if ($spans[$t] -le $current) { continue }
            $current = $spans[$t]
            [ordered]@{ id = [string]$pricing.tables[$current]['id']; usd_per_point = [double]$pricing.tables[$current]['usd_per_point']; from = (& $iso $t) }
        })
    [ordered]@{
        schema = 1; generated_at = & $iso $Now.ToUnixTimeSeconds()
        tables = $tables
        from = & $iso $from; to = & $iso $Now.ToUnixTimeSeconds(); complete = [bool]$Doc.complete
        logged = (& $hours $logged); feeds = $out
        readings = [ordered]@{ compared = [int](Get-Key $shadow 'readings_checked'); disagree = [int](Get-Key $shadow 'readings_apart') }
    }
}

# Written to a temporary file in the folder and renamed over the old one, so a reader sees the old file or the new one
# and never a part of either. It never fails a run: a fault is one warning that names its kind and nothing it read.
function Export-UsageHourly {
    param($Config, $State, $Doc, [hashtable]$AgentFeeds, [object[]]$Roots, [datetimeoffset]$Now, [int]$Days, $Weights, [string]$ArchiveDir)
    $dir = Get-Key (Get-Key $Config 'export') 'dir'
    # An invalid folder is said once a run by the meter export (Export-MeterLatest); this one only has nothing to write to.
    if ($dir -isnot [string] -or -not $dir -or -not [IO.Path]::IsPathRooted($dir)) { return }
    try {
        $names = @($Roots | Where-Object { Get-Key $_ 'feed_name' } | ForEach-Object { [string]$_.feed_name })
        # Each source's name as the settings give it now, by the source's key: what a run was filed under then does not matter.
        $sourceNames = @{}
        foreach ($root in @($Roots | Where-Object { (Get-Key $_ 'feed_name') -and (Get-Key $_ 'key') })) { $sourceNames[[string]$root.key] = [string]$root.feed_name }
        $table = Get-UsageHourly -State $State -Doc $Doc -AgentFeeds $AgentFeeds -FeedNames $names -Now $Now -Days $Days -Weights $Weights -SealedWeeks (Get-SealedFillCount $ArchiveDir) -SourceNames $sourceNames
        $json = $table | ConvertTo-Json -Depth 6 -Compress
        $null = [IO.Directory]::CreateDirectory($dir)
        $path = Join-Path $dir 'usage-hourly.json'
        $tmp = "$path.tmp"
        try {
            [IO.File]::WriteAllText($tmp, "$json`n", [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($tmp, $path, $true)
        }
        finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
    }
    catch { Write-Warning "timeline: usage export ($(Get-ErrorKind $_))" }
}

function Get-ContextWindows($Settings) {
    $out = [ordered]@{}
    $given = Get-Key $Settings 'contextWindows'
    if ($given -isnot [System.Collections.IDictionary] -and $given -isnot [pscustomobject]) { return $out }
    $pairs = if ($given -is [System.Collections.IDictionary]) { $given.GetEnumerator() | ForEach-Object { @{ k = $_.Key; v = $_.Value } } } else { $given.PSObject.Properties | ForEach-Object { @{ k = $_.Name; v = $_.Value } } }
    foreach ($p in @($pairs | Sort-Object { $_.k } | Select-Object -First 20)) {
        $n = 0L
        if ([string]$p.k -match '^[A-Za-z0-9._-]{1,80}$' -and [long]::TryParse([string]$p.v, [ref]$n) -and $n -ge 1000 -and $n -le 100000000) { $out[[string]$p.k] = $n }
    }
    $out
}

# config.json "timeline": {"publishEveryMinutes": 30, "days": 21, "budgetSeconds": 45, "cloud": true}. Absent: nothing happens.
function Invoke-AiUsageTimeline {
    [CmdletBinding()]
    param([string]$ConfigDir, $Config, $ClaudeSource, [datetimeoffset]$Now, [switch]$NoPublish,
        [object[]]$Roots, [double]$MaxSeconds = 150, [scriptblock]$CloudFetch, [scriptblock]$CloudFetchMany, [Collections.IDictionary]$Timing = [ordered]@{},
        # $MaxSeconds ends 40 s before the task is stopped; a send may use 15 s of those, and never more than 30 s in all.
        [scriptblock]$Publish = { param($Id, $Files) Publish-TimelineGist -GistId $Id -Files $Files -Seconds ([Math]::Max(5, [Math]::Min(30, $MaxSeconds + 15 - $spent.Elapsed.TotalSeconds))) })
    $settings = Get-Key $Config 'timeline'
    if ($null -eq $settings) { return }
    $spent = [Diagnostics.Stopwatch]::StartNew()
    # What each stage took, for run-times.jsonl: the time since the mark before, added to the stage named.
    $stage = @{ at = 0.0 }
    $mark = { param([string]$Name) $t = $spent.Elapsed.TotalSeconds; $Timing[$Name] = [double]$Timing[$Name] + $t - $stage.at; $stage.at = $t }
    $int = { param($name, $default, $max) $n = 0; if ([int]::TryParse([string](Get-Key $settings $name), [ref]$n) -and $n -gt 0) { [Math]::Min($n, $max) } else { $default } }
    $days = Get-TimelineDays $settings
    $every = & $int 'publishEveryMinutes' 30 1440
    $budget = [Math]::Max(5, [Math]::Min((& $int 'budgetSeconds' 45 150), $MaxSeconds))
    $statePath = Join-Path $ConfigDir 'timeline-state.json'
    $state = Read-TimelineState $statePath
    Start-ContextRebuild $state
    # A recount of tool calls left by tools/recount-cloud-tools.ps1. One that cannot be read never stops a run.
    $recount = Join-Path $ConfigDir 'tool-recount.json'
    $recounted = try { Use-ToolRecount $state $recount } catch { Write-Warning "timeline: the tool recount could not be read ($($_.Exception.GetType().Name))"; $false }
    & $mark 'state_read'
    # Listing every cloud session and making and sending the document are the two long stages, so one run does not do
    # both: the list comes in a run that publishes nothing, or, when both are overdue (the machine slept), the
    # document waits one run, which `publish_held` remembers so that it never waits two.
    $at = $Now.ToUnixTimeSeconds()
    $last = ConvertTo-Epoch $state.last_publish
    $publishDue = $null -eq $last -or $at - $last -ge $every * 60 - 30
    $listAll = Test-ListAllDue $state $at
    if ($listAll -and $publishDue -and $null -ne $last -and -not $NoPublish -and $CloudFetch) {
        $full = Get-Key (Get-Key $state 'cloud_list') 'full'
        if ($full -and $at - [long]$full -lt 2 * $script:ListAllSeconds -and -not [int](Get-Key $state 'cloud_pending')) { $listAll = $false }
        elseif (-not (Get-Key $state 'publish_held')) { $publishDue = $false; $state['publish_held'] = $true }
    }
    if ($publishDue) { $state.Remove('publish_held') }
    # The document is made only by a run that will offer it to the page (and by one told not to publish, which is run
    # for the file). It is half a minute's work, and what it is made from is all in the state.
    $makeDoc = $publishDue -or $NoPublish
    # What the stages after the cloud logs need, in seconds: making and sending the document took about 60 (measured
    # 2026-12-29 on the laptop's battery, before it was made a little faster).
    $after = if ($makeDoc) { 70 } else { 30 }
    $rejected = [int](Get-Key $state 'usage_rejected')
    # A caller that names its own roots (a test) gets nothing else from this machine.
    $own = $PSBoundParameters.ContainsKey('Roots')
    if (-not $own) { $Roots = @(Get-TimelineRoots) + @(Get-ExperimentRoots $settings) }
    $complete = Update-TimelineTranscripts -State $state -Roots $Roots -Now $Now -Days $days -BudgetSeconds $budget -Checkpoint { Save-TimelineState $state $statePath }
    Update-RoutinePrompts $state @(Get-RoutinePromptRules $settings)
    & $mark 'transcripts'
    Add-LiveBridges $state $Roots
    & $mark 'bridges'
    $clone = [string](Get-Key (Get-Key $Config 'meterHistory') 'clone')
    # Only the document uses the sessions' traces; the routine runs are wanted either way.
    $cloud = Get-CloudActivity -Clone $clone -Since ([datetimeoffset]::FromUnixTimeSeconds((Get-PublishFrom $Now $days))) -Aliases (Get-CloudAliases $state) -LedgerOnly:(-not $makeDoc)
    & $mark 'cloud_events'
    # Cloud sessions: on unless config.json "timeline" has "cloud": false, and only when the caller can sign requests.
    if ($CloudFetch -and (Get-Key $settings 'cloud') -ne $false) {
        $cloudRoot = @{ name = 'cloud sessions'; ok = $true }
        $listing = @{}
        try {
            # The cloud logs get the time the transcripts did not use, less what comes after them (`$after`), and never
            # more than 90 s: the task is stopped at 3 minutes, so a run
            # ends well before the next one starts, and Task Scheduler starts no second one beside it (IgnoreNew).
            $left = [Math]::Max(5, [Math]::Min(90, $MaxSeconds - $spent.Elapsed.TotalSeconds - $after))
            if (-not (Update-TimelineCloud -State $state -Fetch $CloudFetch -FetchMany $CloudFetchMany -Now $Now -Days $days -BudgetSeconds $left -Runs $cloud.routines -ListAll $listAll -Timing $listing -Checkpoint { Save-TimelineState $state $statePath })) { $complete = $false }
        }
        catch {
            $cloudRoot.ok = $false
            # Whatever was not read is still unread: the run is not complete (a rebuild must not swap in rows missing it).
            $complete = $false
            $what = if ($_.Exception.Message -like 'timeline: *') { $_.Exception.Message } else { "timeline: cloud sessions ($($_.Exception.GetType().Name))" }
            Write-Warning $what
        }
        $Roots = @($Roots) + $cloudRoot
        & $mark 'cloud_logs'
        # The list was made within that stage.
        if ($listing.Contains('cloud_list')) { $Timing['cloud_list'] = $listing.cloud_list; $Timing['cloud_logs'] -= $listing.cloud_list }
    }
    # Eval runs, from each run's summary (config.json "timeline" "evalRuns"), after the cloud sessions so that a session
    # a run names is usually on record by now. A few seconds at most once the first read is done; on the first read
    # what does not fit is counted as unread and taken up by the next run.
    $evalRoots = @(Get-EvalRunRoots -Settings $settings -ConfigDir $ConfigDir)
    if ($evalRoots.Count) {
        $left = [Math]::Min(20, $MaxSeconds - $spent.Elapsed.TotalSeconds - $after + 10)
        if (-not (Update-EvalRuns -State $state -Roots $evalRoots -Now $Now -Days $days -BudgetSeconds $left)) { $complete = $false }
        # One line for all of them among what was read.
        $Roots = @($Roots) + @{ name = 'eval runs'; ok = -not @($evalRoots | Where-Object { -not $_.ok }).Count }
    }
    & $mark 'evals'
    $csv = @()
    if ($clone) {
        $rel = [string](Get-Key (Get-Key $Config 'meterHistory') 'path')
        if ($rel) { $csv += Join-Path $clone $rel }
        $csv += Join-Path $ConfigDir 'meter-pending.csv'
    }
    $rejected = [int](Get-Key $state 'usage_rejected') - $rejected
    if ($rejected -gt 0) { Write-Warning "timeline: $rejected usage records with a bad token count were left out" }
    Update-TimelineMeter -State $state -ClaudeSource $ClaudeSource -CsvPaths $csv -Now $Now
    # The CLI readings the run summaries carry, against the meter just read; a fault here never stops the run.
    try { Test-FeedReadings -State $state -Now $Now.ToUnixTimeSeconds() } catch { Write-Warning "timeline: feed readings ($(Get-ErrorKind $_))" }
    if (-not $own) { Add-DesktopTitles $state }
    Update-TaskLines $state
    if ($complete -and (Get-Key $state 'rows_prev')) { $state.Remove('rows_prev') }
    & $mark 'titles'
    $weights = Get-TimelineWeights
    $archiveDir = Join-Path $ConfigDir 'archive'
    # The credit, with Duet's own readings: the usage endpoint's figure is saved first, when it reports one.
    $credit = Get-DuetCredit $settings
    if ($credit) {
        $given = Get-Key $settings 'duetCredit'
        $readPath = Join-Path $ConfigDir 'duet-readings.json'
        Save-DuetReading $credit $ClaudeSource ([string](Get-Key $given 'usageKey')) $readPath
        $credit['readings'] = @(Get-DuetReadings $credit $given $readPath)
    }
    # The versions the sessions name, with when each was published. config.json "timeline" "guidanceRepo": another
    # address, or false to read none. A caller that names its own roots (a test) reads only an address it names.
    $guideRepo = Get-Key $settings 'guidanceRepo'
    if ($null -eq $guideRepo -and -not $own) { $guideRepo = $script:GuidanceRepoUrl }
    $guidance = if ($guideRepo) { Update-GuidanceVersions -Dir $ConfigDir -Repo ([string]$guideRepo) -Wanted (Get-GuidanceWanted $state) -Now $Now -BeforeGit { Save-TimelineState $state $statePath } } else { @{} }
    # Weeks are sealed while the working state still holds them, and only then may rows leave it. Not while a rebuild
    # is partway: the old rows it shows are not the ones kept.
    # Nor while sessions are still to be asked about the guidance, since a sealed week is never made again.
    if (-not (Get-Key $state 'rows_prev') -and -not [int](Get-Key $state 'cloud_unguided')) {
        Save-TimelineBlocks -State $state -ArchiveDir $archiveDir -Weights $weights -Clone $clone -Now $Now -Days $days -ContextWindows (Get-ContextWindows $settings) -RoutineAliases (Get-RoutineAliases $settings) -DuetCredit $credit -GuidanceVersions $guidance
        # Something ages out in every run, and taking it out reads the week's raw file and goes over the whole state (ten
        # seconds), so that is done hourly, and not beside the document unless it has waited another hour.
        $trimmed = $at - [long](Get-Key $state 'trimmed')
        if ($trimmed -ge $(if ($makeDoc) { 7200 } else { 3600 }) -or $trimmed -lt 0) {
            Remove-OldTimelineData $state $Now -ArchiveDir $archiveDir
            $state['trimmed'] = $at
        }
    }
    & $mark 'sealing'
    # Saved before publishing, so a failed publish never loses what was read.
    Save-TimelineState $state $statePath
    if ($recounted) { Remove-Item -LiteralPath $recount -ErrorAction SilentlyContinue }
    & $mark 'state_save'
    if (-not $makeDoc) { return }
    $agentFeeds = @{}
    $doc = ConvertTo-TimelineDocument -AgentFeeds $agentFeeds -State (Get-TimelineView $state) -Weights $weights -Cloud $cloud -Roots $Roots -Complete $complete -Now $Now -Days $days -ContextWindows (Get-ContextWindows $settings) -RoutineAliases (Get-RoutineAliases $settings) -DuetCredit $credit -GuidanceVersions $guidance
    # For the main page's card, which the next collector run publishes.
    $duetPath = Join-Path $ConfigDir 'duet-credit.json'
    $summary = Get-DuetCreditSummary $doc $Now
    if ($summary) { Set-Content -LiteralPath $duetPath -Value ($summary | ConvertTo-Json -Compress) -Encoding utf8 }
    else { Remove-Item -LiteralPath $duetPath -ErrorAction SilentlyContinue }
    $json = $doc | ConvertTo-Json -Depth 12 -Compress
    Set-Content -LiteralPath (Join-Path $ConfigDir 'timeline.json') -Value $json -Encoding utf8
    & $mark 'document'
    if ($NoPublish) { return }
    $key = [string](Get-Key $Config 'key')
    if (-not $key) { throw 'timeline: not published without an encryption key; run Install.ps1' }
    # Optional (config.json "export"), at each publish and before it, so a gist that cannot be reached leaves it written.
    Export-UsageHourly -Config $Config -State $state -Doc $doc -AgentFeeds $agentFeeds -Roots $evalRoots -Now $Now -Days $days -Weights $weights -ArchiveDir $archiveDir
    $archive = @{ gist = [string](Get-Key $Config 'archiveGistId'); owner = [string](Get-Key $Config 'archiveOwner') }
    # The sending alone is timed apart (`publish_send`), so a slow connection and slow work here can be told apart.
    # Not named $Publish or $mark: the functions called below have their own, which this block would find instead.
    $offer = $Publish
    $sending = [Diagnostics.Stopwatch]::new()
    $timedSend = { param($Id, $Files) $sending.Start(); try { & $offer $Id $Files } finally { $sending.Stop() } }
    try {
        if (Send-Timeline -State $state -Doc $doc -Key $key -GistId ([string](Get-Key $Config 'gistId')) -Publish $timedSend -ArchiveDir $archiveDir -Archive $archive) {
            $state.last_publish = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        }
        Save-TimelineState $state $statePath
    }
    finally {
        & $mark 'publish'
        $Timing['publish_send'] = $sending.Elapsed.TotalSeconds
        $Timing['publish'] -= $Timing['publish_send']
    }
}

Export-ModuleMember -Function Invoke-AiUsageTimeline, Update-CloudToolCounts, Update-FromStream, Get-ExperimentRoots, Update-EvalRuns, Get-EvalRunRoots, ConvertFrom-EvalSummary, ConvertFrom-UsageFeed, Test-FeedReadings, New-TimelineState, Read-TimelineState, Save-TimelineState, Update-FromTranscript,
    Update-TimelineTranscripts, Remove-OldTimelineData, Update-ServiceGaps, Get-ServiceUsage, Send-Timeline, Update-TimelineMeter, Get-CloudActivity, Get-CloudAliases, Get-CallPoints, Get-TimelineWeights,
    ConvertTo-TimelineDocument, Get-RoutinePromptRules, Get-RoutineAliases, Update-RoutinePrompts, Split-TimelineDocument, Protect-TimelineJson, Get-TaskLine, Format-TaskLine, Update-TaskLines, Update-TimelineCloud, Get-RepoName, Test-ThreadPrompt, ConvertTo-Epoch, Get-SessionSurface, Get-TimelineRoots, Get-ContextWindows, Save-TimelineBlocks, Get-WeekStart, Get-PublishFrom, Send-TimelineArchive, Start-ContextRebuild, Get-TimelineView, Get-DuetCredit, Get-ListCost, Get-DuetCreditSummary, Get-DuetReadings, Save-DuetReading, Get-GuidanceFacts, Add-GuidanceEntry, Update-GuidanceVersions, Update-CloudGuidance, Update-SealedGuidance, Update-SealedEvals, Get-TimelineDays, Get-UsageHourly, Export-UsageHourly, Get-SealedFillCount
