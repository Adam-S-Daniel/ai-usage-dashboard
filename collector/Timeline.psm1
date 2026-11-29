Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

# Weekly timeline: what Claude work happened in each 5-minute bucket, read from files already on this machine.
# Nothing here calls a model or any Claude API. Inputs:
#   - Claude Code transcripts (~/.claude/projects, plus the running WSL distro's), read incrementally
#   - the weekly meter readings the collector already takes (and its meter-history CSV, when configured)
#   - the Claude desktop app's session files, for titles
#   - the usage-events clone used by meterHistory, for cloud session starts and routine runs
# Only metadata is kept: times, token counts, model, effort, tool names, session titles, repository folder names.
# Reply text is never kept; the one piece of prompt text is Get-TaskLine's title for an untitled project thread.

$script:BucketSeconds = 300
$script:KeepDays = 35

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
        meter = @{}; last_publish = $null; last_hash = $null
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

function Save-TimelineState($State, [string]$Path) {
    $tmp = "$Path.tmp"
    $State | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# ---------- transcripts ----------

function Get-SessionRecord($State, [string]$Id) {
    if (-not $State.sessions.Contains($Id)) {
        $State.sessions[$Id] = @{ title = $null; title_rank = 0; entrypoint = $null; thread = $false; remote = $false; repo = $null; branch = $null; root = $null; prs = @() }
    }
    $State.sessions[$Id]
}

# A higher rank wins: a title the person typed, then the generated one, then the agent name, then the desktop app's.
function Set-SessionTitle($Session, [string]$Title, [int]$Rank) {
    if (-not $Title -or $Rank -lt $Session.title_rank) { return }
    $t = ($Title -replace '\s+', ' ').Trim()
    if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
    $Session.title = $t; $Session.title_rank = $Rank
}

# The repository folder, never the whole path: the last folder of the working directory, with a worktree folded
# into the repository it belongs to.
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

# For a project thread with no title of its own: the first line of the task it was given. This is the one place any
# prompt text is kept, 90 characters at most, and the page marks it as taken from the task.
function Get-TaskLine($Entry) {
    $content = Get-Key $Entry 'content'
    if ($null -eq $content) { $content = Get-Key (Get-Key $Entry 'message') 'content' }
    $texts = if ($content -is [string]) { @($content) } else { @(@($content) | ForEach-Object { Get-Key $_ 'text' }) }
    foreach ($t in $texts) {
        if ($t -and $t -match '(?s)<(?:note|cited[^>]*|message[^>]*)>(?<body>[^<]+)') {
            foreach ($raw in $Matches.body -split '\r?\n') {
                # Without markup, a shouted heading in front, or the long part of a GitHub address.
                $line = ($raw -replace '\s+', ' ' -creplace '^\s*(#+|[A-Z][A-Z ]{3,}[.:])\s*', '' -replace 'https://github\.com/[^/\s]+/', '').Trim()
                if ($line -match '^(&lt;|<)') { continue }
                # A line that only introduces the task says nothing about it.
                if (-not $line -or $line -match '^(The note below|This is a |Hi\b|Hello\b|You (are|continue|will)\b)|:$') { continue }
                if ($line.Length -gt 90) { $line = $line.Substring(0, 90) }
                return $line
            }
        }
    }
    $null
}

function Add-RowTokens($State, [string]$RowKey, [long[]]$Tokens, [int]$Calls) {
    if (-not $State.rows.Contains($RowKey)) { $State.rows[$RowKey] = @{ n = 0; k = @(0, 0, 0, 0, 0); tools = @{}; skills = @() } }
    $r = $State.rows[$RowKey]
    $r.n += $Calls
    $r.k = @(0..4 | ForEach-Object { [long]$r.k[$_] + $Tokens[$_] })
}

# input, 5-minute cache write, 1-hour cache write, cache read, output
function Get-UsageTokens($Usage) {
    $cc = Get-Key $Usage 'cache_creation'
    $w5 = [long](Get-Key $cc 'ephemeral_5m_input_tokens')
    $w1 = [long](Get-Key $cc 'ephemeral_1h_input_tokens')
    if ($null -eq $cc) { $w5 = [long](Get-Key $Usage 'cache_creation_input_tokens') }
    , [long[]]@([long](Get-Key $Usage 'input_tokens'), $w5, $w1, [long](Get-Key $Usage 'cache_read_input_tokens'), [long](Get-Key $Usage 'output_tokens'))
}

function Add-AssistantEntry($State, $Entry, [string]$FileId, [string]$SessionId, [string]$AgentId) {
    $msg = Get-Key $Entry 'message'
    $usage = Get-Key $msg 'usage'
    $model = [string](Get-Key $msg 'model')
    if ($null -eq $usage -or -not $model -or $model -eq '<synthetic>') { return }
    $at = ConvertTo-Epoch (Get-Key $Entry 'timestamp')
    if ($null -eq $at) { return }
    $id = [string]((Get-Key $Entry 'requestId') ?? (Get-Key $msg 'id') ?? (Get-Key $Entry 'uuid'))
    if (-not $id) { return }
    $tokens = Get-UsageTokens $usage
    # One request is written as one line per content block, each repeating the usage (output grows while it streams),
    # and a forked or resumed session copies lines into a second file. So: counted once, by the file that had it first,
    # and only the growth in output tokens is added afterward.
    $seen = $State.seen[$id]
    if ($seen -and $seen.f -ne $FileId) { return }
    if (-not $seen) {
        $bucket = $at - ($at % $script:BucketSeconds)
        $effort = [string](Get-Key $Entry 'effort')
        $rowKey = "$bucket|$SessionId|$AgentId|$model|$effort"
        Add-RowTokens $State $rowKey $tokens 1
        $seen = @{ f = $FileId; k = $rowKey; o = $tokens[4] }
        $State.seen[$id] = $seen
        # Advisor calls ride inside the request's usage with their own model.
        foreach ($it in @(Get-Key $usage 'iterations')) {
            if ($null -eq $it -or (Get-Key $it 'type') -ne 'advisor_message') { continue }
            $am = [string](Get-Key $it 'model')
            if ($am) { Add-RowTokens $State "$bucket|$SessionId|$AgentId|$am|advisor" (Get-UsageTokens $it) 1 }
        }
    }
    elseif ($tokens[4] -gt $seen.o -and $State.rows.Contains($seen.k)) {
        Add-RowTokens $State $seen.k ([long[]]@(0, 0, 0, 0, ($tokens[4] - $seen.o))) 0
        $seen.o = $tokens[4]
    }
    if ($State.rows.Contains($seen.k)) {
        $row = $State.rows[$seen.k]
        $skill = [string](Get-Key $Entry 'attributionSkill')
        if ($skill -and @($row.skills) -notcontains $skill -and @($row.skills).Count -lt 5) { $row.skills = @($row.skills) + $skill }
        $tools = $row.tools
        foreach ($block in @(Get-Key $msg 'content')) {
            if ((Get-Key $block 'type') -ne 'tool_use') { continue }
            $name = [string](Get-Key $block 'name')
            if ($name) { $tools[$name] = 1 + [int]$tools[$name] }
        }
    }
}

# Reads what was appended to one transcript since last time (whole lines only) into the state.
function Update-FromTranscript {
    param($State, [string]$Path, [string]$Root)
    $f = $State.files[$Path]
    if (-not $f) {
        $State.next_file++
        $f = @{ id = "$($State.next_file)"; off = 0; first = $false; at = 0 }
        $State.files[$Path] = $f
    }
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
    $f.off += $end + 1

    $agentId = ''
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    if ($name -like 'agent-*' -and $Path -match '[\\/]subagents[\\/]') { $agentId = $name.Substring(6) }

    foreach ($line in $text.Split("`n", [StringSplitOptions]::RemoveEmptyEntries)) {
        # Cheap substring tests first: most bytes are tool results that never need parsing.
        $assistant = $line.Contains('"type":"assistant"') -and $line.Contains('"usage"')
        $meta = $line.Contains('"type":"custom-title"') -or $line.Contains('"type":"ai-title"') -or
            $line.Contains('"type":"agent-name"') -or $line.Contains('"type":"pr-link"') -or $line.Contains('"type":"bridge-session"')
        $prompt = -not $f.first -and ($line.Contains('"type":"user"') -or $line.Contains('"type":"queue-operation"'))
        if (-not ($assistant -or $meta -or $prompt)) { continue }
        try { $e = $line | ConvertFrom-Json -AsHashtable -Depth 100 }
        catch { Write-Verbose 'skipped an unreadable transcript line'; continue }
        $sid = [string](Get-Key $e 'sessionId')
        if (-not $sid) { continue }
        $s = Get-SessionRecord $State $sid
        switch ([string](Get-Key $e 'type')) {
            'custom-title' { Set-SessionTitle $s (Get-Key $e 'customTitle') 4 }
            'ai-title' { Set-SessionTitle $s (Get-Key $e 'aiTitle') 3 }
            'agent-name' { if (-not $agentId) { Set-SessionTitle $s (Get-Key $e 'agentName') 2 } }
            'bridge-session' { $s.remote = $true }
            'pr-link' {
                $pr = "$(Get-Key $e 'prRepository')#$(Get-Key $e 'prNumber')"
                if ($s.prs -notcontains $pr -and @($s.prs).Count -lt 12) { $s.prs = @($s.prs) + $pr }
            }
            { $_ -in 'user', 'queue-operation' } {
                $has = (Get-Key $e 'content') ?? (Get-Key (Get-Key $e 'message') 'content')
                if (-not $f.first -and -not $agentId -and $has -and -not (Get-Key $e 'isMeta')) {
                    $f.first = $true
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
                $branch = [string](Get-Key $e 'gitBranch')
                if ($branch -and $branch -ne 'HEAD') { $s.branch = $branch }
                $s.root = $Root
                if ($agentId -and -not $State.agents.Contains($agentId)) {
                    $a = @{ type = [string](Get-Key $e 'attributionAgent'); desc = $null }
                    $metaPath = [IO.Path]::ChangeExtension($Path, '.meta.json')
                    if (Test-Path -LiteralPath $metaPath) {
                        try {
                            $m = Get-Content -Raw -LiteralPath $metaPath | ConvertFrom-Json -AsHashtable
                            if ($m.agentType) { $a.type = [string]$m.agentType }
                            $a.desc = [string](Get-Key $m 'description')
                        }
                        catch { Write-Verbose 'skipped an unreadable agent meta file' }
                    }
                    $State.agents[$agentId] = $a
                }
                # A thread that names itself says best what it is doing.
                foreach ($block in @(Get-Key (Get-Key $e 'message') 'content')) {
                    if (([string](Get-Key $block 'name')) -like 'mcp__*__rename_thread') {
                        Set-SessionTitle $s (Get-Key (Get-Key $block 'input') 'title') 5
                    }
                }
                Add-AssistantEntry $State $e $f.id $sid $agentId
            }
        }
    }
}

# Transcripts changed since $Cut, as {path; length; written}. Walking a WSL tree over \\wsl.localhost takes tens of
# seconds, so a root with a `distro_path` is listed by `find` inside WSL instead; only changed files are then opened.
function Get-TranscriptFiles($Root, [datetime]$Cut) {
    if (Get-Key $Root 'distro_path') {
        $since = ([datetimeoffset]$Cut).ToUnixTimeSeconds()
        $lines = wsl.exe -e find $Root.distro_path -name '*.jsonl' -newermt "@$since" -printf '%s\t%T@\t%P\n' 2>$null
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
    foreach ($file in [IO.DirectoryInfo]::new($Root.path).EnumerateFiles('*.jsonl', [IO.SearchOption]::AllDirectories)) {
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
                [pscustomobject]@{ path = $file.path; root = $root.name; written = $file.written }
            }
        }
        catch { $root.ok = $false; $complete = $false }
    }
    $saved = 0.0
    foreach ($t in @($todo | Sort-Object written -Descending)) {
        if ($watch.Elapsed.TotalSeconds -ge $BudgetSeconds) { return $false }
        # The scheduled task is killed at its time limit: what has been read is saved along the way.
        if ($Checkpoint -and $watch.Elapsed.TotalSeconds - $saved -ge $CheckpointSeconds) { & $Checkpoint; $saved = $watch.Elapsed.TotalSeconds }
        try { Update-FromTranscript -State $State -Path $t.path -Root $t.root }
        catch { $complete = $false; Write-Warning "timeline: one transcript could not be read ($($_.Exception.GetType().Name))" }
    }
    $complete
}

function Remove-OldTimelineData($State, [datetimeoffset]$Now) {
    $cut = $Now.ToUnixTimeSeconds() - $script:KeepDays * 86400
    $old = @($State.rows.Keys | Where-Object { [long]($_.Split('|')[0]) -lt $cut })
    if ($old.Count) {
        foreach ($k in $old) { $State.rows.Remove($k) }
        foreach ($id in @($State.seen.Keys)) { if (-not $State.rows.Contains($State.seen[$id].k)) { $State.seen.Remove($id) } }
        $live = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $liveAgents = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($k in $State.rows.Keys) { $p = $k.Split('|'); [void]$live.Add($p[1]); [void]$liveAgents.Add($p[2]) }
        foreach ($sid in @($State.sessions.Keys)) { if (-not $live.Contains($sid)) { $State.sessions.Remove($sid) } }
        foreach ($a in @($State.agents.Keys)) { if (-not $liveAgents.Contains($a)) { $State.agents.Remove($a) } }
    }
    # By age, not by whether the file exists: a stopped WSL distro must not make its files look new again.
    foreach ($p in @($State.files.Keys)) { if ([long]$State.files[$p].at -lt $cut) { $State.files.Remove($p) } }
    foreach ($t in @($State.meter.Keys)) { if ([long]$t -lt $cut) { $State.meter.Remove($t) } }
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
function Get-CloudActivity {
    param([string]$Clone, [datetimeoffset]$Since)
    $sessions = @{}
    $routines = @{}
    $from = $Since.ToUnixTimeSeconds()
    if ($Clone -and (Test-Path -LiteralPath (Join-Path $Clone 'events'))) {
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
                    # Only the moments a session left a trace: a session can sit idle for days between them.
                    if (-not $sessions.Contains($id)) {
                        $sessions[$id] = @{ times = [Collections.Generic.SortedSet[long]]::new(); skills = [Collections.Generic.SortedSet[string]]::new(); surface = 'cloud' }
                    }
                    $s = $sessions[$id]
                    $null = $s.times.Add([long]($t - ($t % $script:BucketSeconds)))
                    if ((Get-Key $e 'kind') -eq 'skill' -and (Get-Key $e 'name')) { $null = $s.skills.Add([string](Get-Key $e 'name')) }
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
                start = $start; end = $(if ($null -eq $end) { $start } else { $end }); name = [string](Get-Key $e 'name')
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

# Points (% of the weekly allowance) for one row's tokens, and the share of them that rests on assumed weights.
# $null points when the model has no weights.
function Get-CallPoints {
    param($Weights, [string]$Model, [long[]]$Tokens)
    $name = $Model -replace '\[.*\]$', '' -replace '-\d{8}$', ''
    $row = $Weights.models[$name]
    $guessed = $false
    if (-not $row -and $name -match '^claude-(?<family>[a-z]+)-') {
        # A model the table lacks is priced like its family's, and all of it counts as assumed.
        $near = @($Weights.models.Keys | Where-Object { $_ -like "claude-$($Matches.family)-*" } | Sort-Object)
        if ($near.Count) { $row = $Weights.models[$near[-1]]; $guessed = $true }
    }
    if (-not $row) { return @{ points = $null; assumed = $null } }
    $kinds = 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output'
    $total = 0.0; $assumed = 0.0
    for ($i = 0; $i -lt 5; $i++) {
        $p = $Tokens[$i] / 1e6 * $row[$kinds[$i]].point
        $total += $p
        if ($row[$kinds[$i]].basis -eq 'assumed') { $assumed += $p }
    }
    @{ points = $total; assumed = $(if ($guessed) { 1.0 } elseif ($total -gt 0) { $assumed / $total } else { 0.0 }) }
}

function Get-SessionSurface($Session) {
    if ($Session.root -eq 'cowork') { return 'cowork' }
    if ($Session.thread) { return 'thread' }
    switch -Wildcard ([string]$Session.entrypoint) {
        'claude-desktop*' { return 'desktop' }
        'cli' { return 'cli' }
        'sdk*' { return 'headless' }
        default { return 'other' }
    }
}

# Rows keep their numbers unrounded; the page rounds for display.
function ConvertTo-TimelineDocument {
    param($State, $Weights, $Cloud, [object[]]$Roots, [bool]$Complete, [datetimeoffset]$Now, [int]$Days = 21)
    $from = $Now.ToUnixTimeSeconds() - $Days * 86400
    $sessions = [Collections.Generic.List[object]]::new(); $sessionIndex = @{}
    $agents = [Collections.Generic.List[object]]::new(); $agentIndex = @{}
    $models = [Collections.Generic.List[string]]::new()
    $efforts = [Collections.Generic.List[string]]::new()
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($key in @($State.rows.Keys | Sort-Object)) {
        $p = $key.Split('|')
        $t = [long]$p[0]
        if ($t -lt $from) { continue }
        $r = $State.rows[$key]
        $sid = $p[1]; $aid = $p[2]
        if (-not $sessionIndex.Contains($sid)) {
            $s = $State.sessions[$sid]
            $sessionIndex[$sid] = $sessions.Count
            $sessions.Add([ordered]@{
                    id = $sid.Substring(0, [Math]::Min(8, $sid.Length)); title = $s.title; from_task = [bool]($s.title -and $s.title_rank -eq 0)
                    surface = Get-SessionSurface $s
                    repo = $s.repo; branch = (Get-Key $s 'branch'); root = $s.root; remote = [bool]$s.remote; prs = @($s.prs)
                })
        }
        $ai = -1
        if ($aid) {
            if (-not $agentIndex.Contains($aid)) {
                $a = $State.agents[$aid]
                $desc = [string](Get-Key $a 'desc')
                if ($desc.Length -gt 120) { $desc = $desc.Substring(0, 120) }
                $agentIndex[$aid] = $agents.Count
                $agents.Add([ordered]@{ id = $aid.Substring(0, [Math]::Min(8, $aid.Length)); type = [string](Get-Key $a 'type'); desc = $desc })
            }
            $ai = $agentIndex[$aid]
        }
        if (-not $models.Contains($p[3])) { $models.Add($p[3]) }
        if (-not $efforts.Contains($p[4])) { $efforts.Add($p[4]) }
        $tokens = [long[]]@($r.k)
        $points = Get-CallPoints -Weights $Weights -Model $p[3] -Tokens $tokens
        # The five most used tools; MCP names keep only the server's tool part.
        $tools = @($r.tools.GetEnumerator() | Sort-Object -Property @{ e = { $_.Value }; Descending = $true }, @{ e = { $_.Key } } |
                Select-Object -First 5 | ForEach-Object { , @(($_.Key -replace '^mcp__.*__', ''), [int]$_.Value) })
        $rows.Add(@($t, $sessionIndex[$sid], $ai, $models.IndexOf($p[3]), $efforts.IndexOf($p[4]), [int]$r.n,
                $tokens[0], $tokens[1], $tokens[2], $tokens[3], $tokens[4], $points.points, $points.assumed, $tools, @(Get-Key $r 'skills' | Where-Object { $_ })))
    }
    # Meter: a reading is kept when it differs from a neighbor, and at least every half hour, so gaps stay visible.
    $times = @($State.meter.Keys | ForEach-Object { [long]$_ } | Where-Object { $_ -ge $from } | Sort-Object)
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
    [ordered]@{
        schema = 1; generated_at = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); from = $from
        weights = $Weights.id; usd_per_point = $Weights.usd_per_point; complete = $Complete
        roots = @($Roots | ForEach-Object { [ordered]@{ name = $_.name; ok = [bool]$_.ok } })
        meter = @($meter); sessions = @($sessions); agents = @($agents); models = @($models); efforts = @($efforts); rows = @($rows)
        cloud = @($Cloud.sessions | Where-Object { $_.times.Max -ge $from } |
                ForEach-Object { , @($_.surface, @($_.times | Where-Object { $_ -ge $from }), @($_.skills | Select-Object -First 5)) })
        routines = @($Cloud.routines | Where-Object { $_.end -ge $from } | ForEach-Object { , @($_.start, $_.end, $_.name, $_.model, $_.usd) })
    }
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
        if ($sid -and $State.sessions.Contains($sid)) { Set-SessionTitle $State.sessions[$sid] (Get-Key $d 'title') 1 }
    }
}

function Publish-TimelineGist([string]$GistId, [string]$Text) {
    $tmp = New-TemporaryFile
    try {
        @{ files = @{ 'timeline.json' = @{ content = $Text } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding utf8
        $null = gh api --method PATCH "gists/$GistId" --input $tmp.FullName --silent 2>&1
        if ($LASTEXITCODE -ne 0) { throw "timeline: gist update failed (exit $LASTEXITCODE)" }
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

# config.json "timeline": {"publishEveryMinutes": 30, "days": 21, "budgetSeconds": 45}. Absent: nothing happens.
function Invoke-AiUsageTimeline {
    param([string]$ConfigDir, $Config, $ClaudeSource, [datetimeoffset]$Now, [switch]$NoPublish,
        [object[]]$Roots, [double]$MaxSeconds = 150, [scriptblock]$Publish = { param($Id, $Text) Publish-TimelineGist -GistId $Id -Text $Text })
    $settings = Get-Key $Config 'timeline'
    if ($null -eq $settings) { return }
    $int = { param($name, $default, $max) $n = 0; if ([int]::TryParse([string](Get-Key $settings $name), [ref]$n) -and $n -gt 0) { [Math]::Min($n, $max) } else { $default } }
    $days = & $int 'days' 21 28
    $every = & $int 'publishEveryMinutes' 30 1440
    $budget = [Math]::Max(5, [Math]::Min((& $int 'budgetSeconds' 45 150), $MaxSeconds))
    $statePath = Join-Path $ConfigDir 'timeline-state.json'
    $state = Read-TimelineState $statePath
    # A caller that names its own roots (a test) gets nothing else from this machine.
    $own = $PSBoundParameters.ContainsKey('Roots')
    if (-not $own) { $Roots = Get-TimelineRoots }
    $complete = Update-TimelineTranscripts -State $state -Roots $Roots -Now $Now -Days $days -BudgetSeconds $budget -Checkpoint { Save-TimelineState $state $statePath }
    $clone = [string](Get-Key (Get-Key $Config 'meterHistory') 'clone')
    $csv = @()
    if ($clone) {
        $rel = [string](Get-Key (Get-Key $Config 'meterHistory') 'path')
        if ($rel) { $csv += Join-Path $clone $rel }
        $csv += Join-Path $ConfigDir 'meter-pending.csv'
    }
    Update-TimelineMeter -State $state -ClaudeSource $ClaudeSource -CsvPaths $csv -Now $Now
    if (-not $own) { Add-DesktopTitles $state }
    Remove-OldTimelineData $state $Now
    # Saved before publishing, so a failed publish never loses what was read.
    Save-TimelineState $state $statePath
    $cloud = Get-CloudActivity -Clone $clone -Since $Now.AddDays(-$days)
    $doc = ConvertTo-TimelineDocument -State $state -Weights (Get-TimelineWeights) -Cloud $cloud -Roots $Roots -Complete $complete -Now $Now -Days $days
    $json = $doc | ConvertTo-Json -Depth 12 -Compress
    Set-Content -LiteralPath (Join-Path $ConfigDir 'timeline.json') -Value $json -Encoding utf8
    if ($NoPublish) { return }
    $key = [string](Get-Key $Config 'key')
    if (-not $key) { throw 'timeline: not published without an encryption key; run Install.ps1' }
    $last = ConvertTo-Epoch $state.last_publish
    if ($null -ne $last -and $Now.ToUnixTimeSeconds() - $last -lt $every * 60 - 30) { return }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes(
                ($doc.rows, $doc.meter, $doc.cloud, $doc.routines, $doc.sessions, $doc.complete | ConvertTo-Json -Depth 12 -Compress))))
    if ($hash -eq $state.last_hash) { return }
    $text = Protect-TimelineJson -Json $json -Key $key
    # GitHub returns a gist file inline up to 1 MB; the page refuses more than 4 MB.
    if ($text.Length -gt 3500000) { throw 'timeline: too much data for the page; lower timeline.days in config.json' }
    & $Publish ([string](Get-Key $Config 'gistId')) $text
    $state.last_publish = $Now.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); $state.last_hash = $hash
    Save-TimelineState $state $statePath
}

Export-ModuleMember -Function Invoke-AiUsageTimeline, New-TimelineState, Read-TimelineState, Save-TimelineState, Update-FromTranscript,
    Update-TimelineTranscripts, Remove-OldTimelineData, Update-TimelineMeter, Get-CloudActivity, Get-CallPoints, Get-TimelineWeights,
    ConvertTo-TimelineDocument, Protect-TimelineJson, Get-TaskLine, Get-RepoName, Test-ThreadPrompt, ConvertTo-Epoch, Get-SessionSurface, Get-TimelineRoots
