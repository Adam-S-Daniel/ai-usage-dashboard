BeforeAll {
    Import-Module "$PSScriptRoot/../Timeline.psm1" -Force
    $script:Now = [datetimeoffset]'2026-10-04T12:00:00Z'
    # The module's own short hash, which it does not export.
    function Get-TestHash([string]$Text) { & (Get-Module Timeline) { param($t) Get-ShortHash $t } $Text }

    function New-Dir {
        $d = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $d
        $d
    }
    function ConvertTo-Line($Object) { ($Object | ConvertTo-Json -Depth 12 -Compress) }
    function New-Call {
        param($Request = 'req_1', $Session = 'session-aaaa', $Time = '2026-10-04T10:01:00Z', $Output = 100, $Tool,
            $Model = 'claude-opus-5-5', $Entrypoint = 'claude-desktop', $Uuid = [guid]::NewGuid().ToString(), $Read = 1000)
        $content = if ($Tool) { @(@{ type = 'tool_use'; name = $Tool; input = @{ command = 'SECRET-COMMAND' } }) } else { @(@{ type = 'text'; text = 'SECRET-REPLY' }) }
        ConvertTo-Line ([ordered]@{
                type = 'assistant'; sessionId = $Session; timestamp = $Time; requestId = $Request; uuid = $Uuid
                entrypoint = $Entrypoint; effort = 'high'; cwd = 'C:\src\example\sample-repo\.claude\worktrees\one'
                message = [ordered]@{ model = $Model; content = $content; usage = [ordered]@{
                        input_tokens = 10; cache_read_input_tokens = $Read; output_tokens = $Output
                        cache_creation = @{ ephemeral_5m_input_tokens = 20; ephemeral_1h_input_tokens = 30 } } }
            })
    }
    function Write-Lines([string]$Path, [string[]]$Lines) {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $Path)
        [IO.File]::AppendAllText($Path, (($Lines -join "`n") + "`n"))
        # A fixed file time: transcripts are chosen by age against the tests' own "now".
        [IO.File]::SetLastWriteTimeUtc($Path, [datetime]::new(2026, 10, 4, 11, 0, 0, [DateTimeKind]::Utc))
    }
    function Get-OnlyRow($State) { $State.rows[@($State.rows.Keys)[0]] }
}

Describe 'Update-FromTranscript' {
    It 'counts one request once across its content-block lines, adding only the output growth' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Output 40), (New-Call -Output 100 -Tool 'Bash')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.rows.Count | Should -Be 1
        $r = Get-OnlyRow $st
        $r.n | Should -Be 1
        ($r.k -join ',') | Should -Be '10,20,30,1000,100'
        $r.tools['Bash'] | Should -Be 1
        $s = $st.sessions['session-aaaa']
        $s.repo | Should -Be 'sample-repo'
        Get-SessionSurface $s | Should -Be 'desktop'
    }
    It 'reads only what was appended, and leaves a half-written line for next time' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $second = New-Call -Request 'req_2' -Time '2026-10-04T10:07:00Z'
        Write-Lines $file (New-Call)
        [IO.File]::AppendAllText($file, $second.Substring(0, 30))
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.rows.Count | Should -Be 1
        [IO.File]::AppendAllText($file, $second.Substring(30) + "`n")
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.rows.Count | Should -Be 2
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        (@($st.rows.Values | ForEach-Object { $_.n }) | Measure-Object -Sum).Sum | Should -Be 2
    }
    It 'does not count a request again when a forked session copies it, even after the state is reloaded' {
        $dir = New-Dir; $a = Join-Path $dir 'a.jsonl'; $b = Join-Path $dir 'b.jsonl'
        Write-Lines $a (New-Call)
        Write-Lines $b (New-Call -Session 'session-bbbb')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $a -Root 'windows'
        $path = Join-Path $dir 'state.json'
        Save-TimelineState $st $path
        $st = Read-TimelineState $path
        Update-FromTranscript -State $st -Path $b -Root 'windows'
        $st.rows.Count | Should -Be 1
    }
    It 'takes a subagent row with its type and description from the meta file' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa/subagents/agent-abc123.jsonl'
        Write-Lines $file (New-Call)
        '{"agentType":"Explore","description":"Look for the thing"}' | Set-Content (Join-Path $dir 'session-aaaa/subagents/agent-abc123.meta.json')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'wsl'
        @($st.rows.Keys)[0].Split('|')[2] | Should -Be 'abc123'
        $st.agents['abc123'].type | Should -Be 'Explore'
        $st.agents['abc123'].desc | Should -Be 'Look for the thing'
    }
    It 'knows a project thread from its first prompt, titles it from the task, and prefers its own title' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $prompt = "<relay from=`"coordinator`">`n  <note>`n      Fix the sample widget. SECRET-DETAIL`n  </note>"
        $first = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; message = @{ content = $prompt } }
        Write-Lines $file $first, (New-Call -Entrypoint 'sdk-cli')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'wsl'
        $s = $st.sessions['session-aaaa']
        Get-SessionSurface $s | Should -Be 'thread'
        $s.title | Should -Be 'Fix the sample widget. SECRET-DETAIL'
        $rename = ConvertTo-Line @{ type = 'assistant'; sessionId = 'session-aaaa'; timestamp = '2026-10-04T10:02:00Z'; requestId = 'req_9'
            message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 1 }; content = @(@{ type = 'tool_use'; name = 'mcp__hearthbot__rename_thread'; input = @{ title = 'Fix sample widget' } }) } }
        Write-Lines $file $rename
        Update-FromTranscript -State $st -Path $file -Root 'wsl'
        $st.sessions['session-aaaa'].title | Should -Be 'Fix sample widget'
    }
    It 'does not take a later quotation of a wake for a thread' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $one = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; message = @{ content = 'hello' } }
        $two = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; message = @{ content = '<wake reason="mention">' } }
        Write-Lines $file $one, $two, (New-Call -Entrypoint 'cli')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        Get-SessionSurface $st.sessions['session-aaaa'] | Should -Be 'cli'
    }
}

Describe 'A count that is not a whole non-negative number' {
    BeforeAll {
        # The line New-Call makes, with one count of its usage replaced.
        function New-BadCall($Value, $Request = 'req_1', $Output = 100, $Tool) {
            $e = (New-Call -Request $Request -Output $Output -Tool $Tool) | ConvertFrom-Json -AsHashtable -Depth 20
            $e.message.usage.input_tokens = $Value
            ConvertTo-Line $e
        }
    }
    It 'leaves out that one call and goes on with the file, counting it' {
        foreach ($bad in $true, -1, '5') {
            $file = Join-Path (New-Dir) 'session-aaaa.jsonl'
            Write-Lines $file (New-BadCall $bad), (New-Call -Request 'req_2')
            $st = New-TimelineState
            Update-FromTranscript -State $st -Path $file -Root 'windows'
            (Get-OnlyRow $st).n | Should -Be 1
            $st.seen.Contains('req_1') | Should -Be $false
            $st.usage_rejected | Should -Be 1
        }
    }
    It 'counts a request in full from a later good line of it' {
        $file = Join-Path (New-Dir) 'session-aaaa.jsonl'
        Write-Lines $file (New-BadCall -1 -Output 40), (New-Call -Output 100)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        (Get-OnlyRow $st).n | Should -Be 1
        ((Get-OnlyRow $st).k -join ',') | Should -Be '10,20,30,1000,100'
    }
    It 'keeps what it has when a later line of a counted request is bad' {
        $file = Join-Path (New-Dir) 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Output 40), (New-BadCall -1 -Output 100 -Tool 'Bash')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        ((Get-OnlyRow $st).k -join ',') | Should -Be '10,20,30,1000,40'
        (Get-OnlyRow $st).tools['Bash'] | Should -Be 1
        $st.usage_rejected | Should -Be 1
    }
    It 'counts an advisor call once, from the first line that has it right' {
        $line = { param($Value) $e = (New-Call) | ConvertFrom-Json -AsHashtable -Depth 20
            $e.message.usage.iterations = @(@{ type = 'advisor_message'; model = 'claude-fable-5-2'; input_tokens = $Value; output_tokens = 6 })
            ConvertTo-Line $e }
        $file = Join-Path (New-Dir) 'session-aaaa.jsonl'
        Write-Lines $file (& $line -5), (& $line 5), (& $line 5)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.rows.Count | Should -Be 2
        $advisor = @($st.rows.Keys | Where-Object { $_.EndsWith('|advisor') })
        $advisor.Count | Should -Be 1
        $st.rows[$advisor[0]].n | Should -Be 1
        ($st.rows[$advisor[0]].k -join ',') | Should -Be '5,0,0,0,6'
        $st.usage_rejected | Should -Be 1
    }
    It 'warns once in a run, with the number alone' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'
        Write-Lines (Join-Path $projects 'p/session-aaaa.jsonl') (New-BadCall -1), (New-BadCall -1 -Request 'req_2'), (New-Call -Request 'req_3')
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots -Publish { } -WarningVariable said -WarningAction SilentlyContinue
        @($said | ForEach-Object { "$_" }) | Should -Be 'timeline: 2 usage records with a bad token count were left out'
    }
}

Describe 'Context size' {
    It 'keeps the largest and the latest prompt size per row, by time and not by reading order' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        # Prompt size is input + both cache writes + cache reads: 10 + 20 + 30 + read.
        Write-Lines $file (New-Call -Request 'r1' -Time '2026-10-04T10:01:00Z' -Read 1000), (New-Call -Request 'r3' -Time '2026-10-04T10:03:00Z' -Read 500), (New-Call -Request 'r2' -Time '2026-10-04T10:02:00Z' -Read 9000)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $r = Get-OnlyRow $st
        $r.n | Should -Be 3
        $r.cx | Should -Be 9060
        $r.cl | Should -Be 560
    }
    It 'does not change when the same request grows its output or is copied by a fork' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Output 40 -Read 2000), (New-Call -Output 90 -Read 2000 -Tool 'Bash')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $other = Join-Path $dir 'session-bbbb.jsonl'
        Write-Lines $other (New-Call -Output 90 -Read 2000 -Session 'session-bbbb')
        Update-FromTranscript -State $st -Path $other -Root 'windows'
        $st.rows.Count | Should -Be 1
        $r = Get-OnlyRow $st
        ($r.cx, $r.cl) -join ',' | Should -Be '2060,2060'
        $r.k[4] | Should -Be 90
    }
    It 'keeps a different pair for each five-minute bucket, and adds a call to a row saved without them' {
        $st = New-TimelineState
        $st.rows['1|s||m|e'] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Request 'a' -Time '2026-10-04T10:01:00Z' -Read 100), (New-Call -Request 'b' -Time '2026-10-04T10:07:00Z' -Read 300)
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $new = @($st.rows.Keys | Where-Object { $_ -ne '1|s||m|e' } | Sort-Object)
        $new.Count | Should -Be 2
        $st.rows[$new[0]].cx | Should -Be 160
        $st.rows[$new[1]].cx | Should -Be 360
        $st.rows['1|s||m|e'].Contains('cx') | Should -Be $false
        InModuleScope Timeline -Parameters @{ st = $st } { param($st) Add-RowTokens $st '1|s||m|e' ([long[]]@(0, 0, 0, 0, 0)) 1 500 99 }
        $st.rows['1|s||m|e'].cl | Should -Be 500
    }
    It 'puts both numbers last in each document row, zero for a row without them, and survives the state file' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Request 'a' -Time '2026-10-04T10:01:00Z' -Read 100), (New-Call -Request 'b' -Time '2026-10-04T10:02:00Z' -Read 300)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $path = Join-Path $dir 'state.json'
        Save-TimelineState $st $path
        $st = Read-TimelineState $path
        $st.rows['1791104400|session-aaaa||claude-opus-5-5|high'] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 400 -ContextWindows ([ordered]@{ 'claude-opus-5-5' = 1000000 })
        $rows = @($doc.rows | Sort-Object { $_[0] })
        $rows.Count | Should -Be 2
        ($rows[0][17], $rows[0][18]) -join ',' | Should -Be '0,0'
        ($rows[1][17], $rows[1][18]) -join ',' | Should -Be '360,360'
        $parts = Split-TimelineDocument $doc
        $parts['timeline-2026-10-04.json'].context_windows['claude-opus-5-5'] | Should -Be 1000000
        $parts['timeline-2026-10-04.json'].rows[0].Count | Should -Be 19
    }
    It 'reads contextWindows from the config, dropping what is not a model name and a size' {
        $w = Get-ContextWindows ([pscustomobject]@{ contextWindows = [pscustomobject]@{ 'claude-sonnet-5-5' = 1000000; 'bad name' = 5000; 'claude-x' = 'big'; 'claude-y' = 5 } })
        ($w.Keys -join ',') | Should -Be 'claude-sonnet-5-5'
        $w['claude-sonnet-5-5'] | Should -Be 1000000
        (Get-ContextWindows ([pscustomobject]@{})).Count | Should -Be 0
        (Get-ContextWindows $null).Count | Should -Be 0
    }
}

Describe 'Prompt-size bands' {
    It 'files each call of one bucket under its own 50k band, tokens and sizes apart' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Request 'a' -Read 1000), (New-Call -Request 'b' -Read 150000), (New-Call -Request 'c' -Read 180000), (New-Call -Request 'd' -Read 250000)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $keys = @($st.rows.Keys | Sort-Object { [long]$_.Split('|')[5] })
        ($keys | ForEach-Object { $_.Split('|')[5] }) -join ',' | Should -Be '0,3,5'
        $st.rows[$keys[1]].n | Should -Be 2
        $st.rows[$keys[1]].cx | Should -Be 180060
        ($st.rows[$keys[2]].k -join ',') | Should -Be '10,20,30,250000,100'
    }
    It 'publishes the rows of one session and bucket in the order of their latest calls, so the last holds the latest prompt' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        # A big prompt, then a compacted small one, in one five-minute bucket: band 14 sorts after band 0 as text.
        Write-Lines $file (New-Call -Request 'a' -Read 700000 -Time '2026-10-04T10:01:00Z'), (New-Call -Request 'b' -Read 40000 -Time '2026-10-04T10:03:00Z')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 400
        @($doc.rows).Count | Should -Be 2
        $doc.rows[-1][18] | Should -BeLessThan 100000
        $doc.rows[0][18] | Should -BeGreaterThan 600000
    }
    It 'adds output growth to the band row the request was filed under' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Output 40 -Read 150000), (New-Call -Output 90 -Read 150000)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.rows.Count | Should -Be 1
        (Get-OnlyRow $st).k[4] | Should -Be 90
    }
    It 'still reads rows saved without a band, and drops old ones by their time' {
        $st = New-TimelineState
        $st.rows['100|s||m|e'] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        $st.rows['100|s||m|e|3'] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        Remove-OldTimelineData $st $script:Now -ArchiveDir (New-Dir)
        $st.rows.Count | Should -Be 0
    }
}

Describe 'Rebuilding rows with prompt sizes' {
    BeforeAll {
        function New-OldState($Path) {
            # What an earlier collector saved: rows without sizes or bands, a file read to its end, a cloud log read
            # to its cursor, and no marker.
            Write-Lines $Path (New-Call -Request 'req_1' -Time '2026-10-04T10:01:00Z' -Read 1000)
            $st = New-TimelineState
            Update-FromTranscript -State $st -Path $Path -Root 'wsl'
            foreach ($k in @($st.rows.Keys)) {
                $r = $st.rows[$k]; $r.Remove('cx'); $r.Remove('cl'); $r.Remove('ct')
                $st.rows.Remove($k); $st.rows[($k.Split('|')[0..4] -join '|')] = $r
            }
            $st.Remove('ctx_rebuild')
            $st.cloud['cse_x'] = @{ id = '2'; first = $true; cursor = 'c1'; sub_cursor = 'c2'; at = 1790000000; facts = 3 }
            $st
        }
    }
    It 'sets the old rows aside and starts every source over, once' {
        $path = Join-Path (New-Dir) 'session-aaaa.jsonl'
        $st = New-OldState $path
        $st.files[$path].off | Should -BeGreaterThan 0
        Start-ContextRebuild $st
        $st.rows.Count | Should -Be 0
        $st.seen.Count | Should -Be 0
        $st.rows_prev.Count | Should -Be 1
        $st.files[$path].off | Should -Be 0
        $st.files[$path].first | Should -Be $false
        $st.files[$path].facts | Should -Be 4
        $st.cloud['cse_x'].cursor | Should -Be $null
        $st.cloud['cse_x'].at | Should -Be 0
        $st.ctx_rebuild | Should -Be 'done'
        $st.sessions.Contains('session-aaaa') | Should -Be $true
        # A second start changes nothing, and a fresh state is never rebuilt.
        $st.rows['x|s||m|e|0'] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        Start-ContextRebuild $st
        $st.rows.Count | Should -Be 1
        $fresh = New-TimelineState
        Start-ContextRebuild $fresh
        $fresh.Contains('rows_prev') | Should -Be $false
    }
    It 'shows the old rows until the new read is complete, then only the new ones, with sizes' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'; $file = Join-Path $projects 'p/session-aaaa.jsonl'
        $old = New-OldState $file
        Remove-Item $file
        Write-Lines $file (New-Call -Time '2026-10-04T10:01:00Z' -Read 150000)
        foreach ($k in @($old.rows.Keys)) { $old.rows.Remove($k) }
        $oldKey = "$($script:Now.ToUnixTimeSeconds() - 7200)|session-aaaa||claude-opus-5-5|high"
        $old.rows[$oldKey] = @{ n = 7; k = @(1, 2, 3, 4, 5); tools = @{}; skills = @() }
        Save-TimelineState $old (Join-Path $dir 'timeline-state.json')
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{ cloud = $false } }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        # A root that is not readable keeps the rebuild incomplete: the document is still the old rows.
        $bad = @(@{ name = 'wsl'; path = (Join-Path $dir 'none'); ok = $false })
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots ($roots + $bad) -NoPublish
        $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json
        $doc.rows.Count | Should -Be 1
        $doc.rows[0][5] | Should -Be 7
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).Contains('rows_prev') | Should -Be $true
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots -NoPublish
        $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json
        $doc.rows.Count | Should -Be 1
        $doc.rows[0][5] | Should -Be 1
        $doc.rows[0][17] | Should -Be 150060
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).Contains('rows_prev') | Should -Be $false
    }
    It 'keeps the old rows when the cloud refuses the login partway, and swaps once it answers' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'; $file = Join-Path $projects 'p/session-aaaa.jsonl'
        $old = New-OldState $file
        $oldKey = "$($script:Now.ToUnixTimeSeconds() - 7200)|session-aaaa||claude-opus-5-5|high"
        foreach ($k in @($old.rows.Keys)) { $old.rows.Remove($k) }
        $old.rows[$oldKey] = @{ n = 7; k = @(1, 2, 3, 4, 5); tools = @{}; skills = @() }
        Save-TimelineState $old (Join-Path $dir 'timeline-state.json')
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{} }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        $refused = { param($path) @{ status = 401; body = $null } }
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots -NoPublish -CloudFetch $refused 3>$null
        $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json
        $doc.complete | Should -Be $false
        $doc.rows[0][5] | Should -Be 7
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).Contains('rows_prev') | Should -Be $true
        $empty = { param($path) @{ status = 200; body = @{ data = @(); next_cursor = $null } } }
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots -NoPublish -CloudFetch $empty
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).Contains('rows_prev') | Should -Be $false
    }
    It 'keeps the sessions the old rows still use while the rebuild is partway' {
        $st = New-OldState (Join-Path (New-Dir) 'session-aaaa.jsonl')
        foreach ($k in @($st.rows.Keys)) { $st.rows.Remove($k) }
        $key = "$($script:Now.ToUnixTimeSeconds() - 3600)|session-aaaa||claude-opus-5-5|high"
        $st.rows[$key] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        $st.rows["$($script:Now.ToUnixTimeSeconds() - 99 * 86400)|session-bbbb||claude-opus-5-5|high"] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        Start-ContextRebuild $st
        Remove-OldTimelineData $st $script:Now -ArchiveDir (New-Dir)
        $st.rows_prev.Count | Should -Be 1
        $st.sessions.Contains('session-aaaa') | Should -Be $true
    }
}

Describe 'Get-CallPoints' {
    It 'prices each token type and reports the share resting on assumed weights' {
        $w = @{ models = @{ 'claude-x' = @{
                    input = @{ point = 1; basis = 'assumed' }; cache_write_5m = @{ point = 0; basis = 'measured' }; cache_write_1h = @{ point = 0; basis = 'measured' }
                    cache_read = @{ point = 0; basis = 'measured' }; output = @{ point = 3; basis = 'measured' } } } }
        $r = Get-CallPoints -Weights $w -Model 'claude-x[1m]' -Tokens ([long[]]@(1000000, 0, 0, 0, 1000000))
        $r.points | Should -Be 4
        $r.assumed | Should -Be 0.25
        # A longer name is the row it starts with, its own weights; one that starts with no row and has no family row is unpriced.
        $near = Get-CallPoints -Weights $w -Model 'claude-x-9' -Tokens ([long[]]@(0, 0, 0, 0, 1000000))
        $near.points | Should -Be 3
        $near.table | Should -Be $true
        (Get-CallPoints -Weights $w -Model 'claude-y-9' -Tokens ([long[]]@(0, 0, 0, 0, 1000000))).points | Should -Be $null
        (Get-CallPoints -Weights @{ models = @{ 'claude-x-1' = $w.models['claude-x'] } } -Model 'claude-x-9' -Tokens ([long[]]@(0, 0, 0, 0, 1000000))).assumed | Should -Be 1
        (Get-CallPoints -Weights $w -Model 'other' -Tokens ([long[]]@(1, 0, 0, 0, 0))).points | Should -Be $null
    }
    It 'prices what a transcript logged on Claude 5.6 at the table''s own 5.6 weights' {
        $st = New-TimelineState
        $st.sessions['s'] = @{ title = 't'; title_rank = 0; entrypoint = 'cli'; thread = $false; remote = $false; repo = $null; branch = $null; root = 'windows'; prs = @(); project = $null; scheduled = $false }
        $now = [datetimeoffset]'2026-12-29T12:00:00Z'
        $t = $now.ToUnixTimeSeconds() - 3600
        $st.rows["$t|s||claude-opus-5-6||0"] = @{ n = 1; k = @(10, 20, 30, 40, 50); tools = @{}; skills = @() }
        $w = Get-TimelineWeights
        $doc = ConvertTo-TimelineDocument -State $st -Weights $w -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $now
        $own = $w.models['claude-opus-5-6']
        $want = (10 * $own.input.point + 20 * $own.cache_write_5m.point + 30 * $own.cache_write_1h.point + 40 * $own.cache_read.point + 50 * $own.output.point) / 1e6
        [math]::Abs($doc.rows[0][11] - $want) | Should -BeLessThan 1e-12
    }
    It 'resolves a name without regard to case and by its longest table key before it guesses by family' {
        $row = { param($x) $r = @{}; foreach ($k in 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output') { $r[$k] = @{ point = $x; basis = 'measured' } }; $r }
        $w = @{ models = @{ 'claude-opus-5' = (& $row 1); 'claude-opus-5-5' = (& $row 2); 'claude-opus-5-10' = (& $row 3); 'claude-opus-5-9' = (& $row 4) } }
        $one = [long[]]@(1000000, 0, 0, 0, 0)
        foreach ($case in @(@('CLAUDE-OPUS-5-5', 2, $true), @('claude-opus-5-5-preview', 2, $true), @('claude-opus-6-1[1m]', 3, $false))) {
            $got = Get-CallPoints -Weights $w -Model $case[0] -Tokens $one
            $got.points | Should -Be $case[1]
            $got.table | Should -Be $case[2]
        }
    }
    It 'gives 5.6 the list price of 5.5, which the price table still lacks' {
        $w = Get-TimelineWeights
        $tokens = [long[]]@(10, 20, 30, 40, 50)
        foreach ($family in 'opus', 'sonnet') {
            Get-ListCost -Weights $w -Model "claude-$family-5-6" -Tokens $tokens | Should -Be (Get-ListCost -Weights $w -Model "claude-$family-5-5" -Tokens $tokens)
        }
    }
    It 'keeps the points of an eval harness''s row on a model the table holds' {
        $st = New-TimelineState
        $st.sessions['s'] = @{ title = 't'; title_rank = 0; entrypoint = 'cli'; thread = $false; remote = $false; repo = $null; branch = $null; root = 'windows'; prs = @(); project = $null; scheduled = $false }
        $st.agents['a'] = @{ type = 'judge'; desc = $null; harness = $true }
        $now = [datetimeoffset]'2026-12-29T12:00:00Z'
        $t = $now.ToUnixTimeSeconds() - 3600
        $st.rows["$t|s|a|claude-sonnet-5-5||0"] = @{ n = 1; k = @(1000000, 1000000, 1000000, 1000000, 1000000); tools = @{}; skills = @() }
        $w = Get-TimelineWeights
        $doc = ConvertTo-TimelineDocument -State $st -Weights $w -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $now
        $own = $w.models['claude-sonnet-5-5']
        [math]::Abs($doc.rows[0][11] - ($own.input.point + $own.cache_write_5m.point + $own.cache_write_1h.point + $own.cache_read.point + $own.output.point)) | Should -BeLessThan 1e-12
        $doc.rows[0].Count | Should -Be 19
    }
    It 'ships weights for the current models' {
        $w = Get-TimelineWeights
        foreach ($m in 'claude-opus-5-6', 'claude-sonnet-5-6', 'claude-opus-5-5', 'claude-sonnet-5-5', 'claude-haiku-5-5', 'claude-fable-5-2') { $w.models.Contains($m) | Should -Be $true }
        $w.usd_per_point | Should -Be 12.35
    }
}

Describe 'Update-TimelineMeter' {
    It 'merges the CSV history and the fresh reading, ignoring other meters and old rows' {
        $dir = New-Dir; $csv = Join-Path $dir 'meter.csv'
        Write-Lines $csv 'ts_utc,meter_name,percent,resets_at',
        '2026-08-01T00:00:00Z,seven_day,5,2026-08-03T17:00:00Z',
        '2026-10-04T10:00:00Z,seven_day,12,2026-10-05T17:00:00Z',
        '2026-10-04T10:00:00Z,seven_day_fable,3,2026-10-05T17:00:00Z',
        '2026-10-04T10:00:00Z,iguana_necktie,100,2026-10-05T17:00:00Z'
        $st = New-TimelineState
        $source = @{ ok = $true; fetched_at = '2026-10-04T11:00:00Z'; windows = @(@{ id = 'seven_day'; used_pct = 14; resets_at = '2026-10-05T17:00:00Z' }) }
        Update-TimelineMeter -State $st -ClaudeSource $source -CsvPaths $csv -Now $script:Now
        $st.meter.Count | Should -Be 2
        $m = $st.meter["$(ConvertTo-Epoch '2026-10-04T10:00:00Z')"]
        $m[0] | Should -Be 12
        $m[1] | Should -Be 3
    }
}

Describe 'Get-CloudActivity' {
    It 'reads cloud session traces and routine runs from the events clone' {
        $dir = New-Dir
        Write-Lines (Join-Path $dir 'events/2026-10/cloud-guidance.jsonl') '{"ts":"2026-10-03T10:00:00Z","session":"s1","surface":"remote_projects"}', 'not json'
        Write-Lines (Join-Path $dir 'events/2026-10/cloud-skills/s1.jsonl') '{"ts":"2026-10-03T10:30:00Z","session":"s1","surface":"cloud"}'
        Write-Lines (Join-Path $dir 'spend/routine-fires.jsonl') '{"fired_at":"2026-10-03T02:00:00Z","finished_at":"2026-10-03T02:05:00Z","name":"Sample routine","session_id":"x","session_usage_cost_usd":1.5,"last_served_model":"claude-sonnet-5-5"}'
        $c = Get-CloudActivity -Clone $dir -Since ([datetimeoffset]'2026-09-30T00:00:00Z')
        $c.sessions.Count | Should -Be 1
        $c.sessions[0].surface | Should -Be 'remote_projects'
        $c.sessions[0].times.Count | Should -Be 2
        ($c.sessions[0].times.Max - $c.sessions[0].times.Min) | Should -Be 1800
        $c.routines.Count | Should -Be 1
        $c.routines[0].usd | Should -Be 1.5
    }
    It 'knows a session by one id whichever form an event names it by' {
        $dir = New-Dir
        Write-Lines (Join-Path $dir 'events/2026-10/cloud-guidance.jsonl') '{"ts":"2026-10-03T10:00:00Z","session":"session_01abc","surface":"remote_projects"}', '{"ts":"2026-10-03T10:30:00Z","session":"cse_01abc","surface":"remote_projects"}'
        $c = Get-CloudActivity -Clone $dir -Since ([datetimeoffset]'2026-09-30T00:00:00Z')
        $c.sessions.Count | Should -Be 1
        $c.sessions[0].id | Should -Be (Get-TestHash 'cse_01abc')
        $c.sessions[0].times.Count | Should -Be 2
    }
    It 'knows a cloud session by the hash its own events name it by' {
        $dir = New-Dir
        $hex = (Get-TestHash 'log-id').ToLowerInvariant()
        Write-Lines (Join-Path $dir "events/2026-10/cloud-skills/$hex.jsonl") ('{"ts":"2026-10-03T10:00:00Z","session":"' + $hex + '","surface":"cloud"}')
        $c = Get-CloudActivity -Clone $dir -Since ([datetimeoffset]'2026-09-30T00:00:00Z') -Aliases @{ $hex = 'cse_01abc' }
        $c.sessions.Count | Should -Be 1
        $c.sessions[0].id | Should -Be (Get-TestHash 'cse_01abc')
    }
    It 'names the repositories a cloud trace ran in, without their owner, and carries them into the daily files' {
        $dir = New-Dir
        Write-Lines (Join-Path $dir 'events/2026-10/cloud-guidance.jsonl') '{"ts":"2026-10-03T10:00:00Z","session":"s1","surface":"cloud","repo":"example/sample-repo"}', '{"ts":"2026-10-03T10:05:00Z","session":"s1","repo":"bad name"}'
        $c = Get-CloudActivity -Clone $dir -Since ([datetimeoffset]'2026-09-30T00:00:00Z')
        (@($c.sessions[0].repos) -join ',') | Should -Be 'sample-repo'
        $doc = ConvertTo-TimelineDocument -State (New-TimelineState) -Weights (Get-TimelineWeights) -Cloud $c -Roots @() -Complete $true -Now ([datetimeoffset]'2026-10-04T12:00:00Z') -Days 21
        (@($doc.cloud[0][4]) -join ',') | Should -Be 'sample-repo'
        $part = (Split-TimelineDocument $doc)['timeline-2026-10-03.json']
        (@($part.cloud[0][4]) -join ',') | Should -Be 'sample-repo'
    }
}

Describe 'Project and schedule' {
    BeforeAll {
        $script:Snapshot = ConvertTo-Line @{ type = 'attachment'; sessionId = 'session-aaaa'; attachment = @{ type = 'prompt_snapshot'; systemPrompt = @("## Where you are`n`nProject: `"Sample project`" (id: ``chan_abc``)`nSECRET-PROMPT") } }
    }
    It 'takes the project from the system prompt and the schedule from the first prompt, and keeps nothing else' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $first = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; message = @{ content = '<scheduled-task name="x">SECRET-TASK</scheduled-task>' } }
        Write-Lines $file $first, $script:Snapshot, (New-Call -Entrypoint 'cli')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.sessions['session-aaaa'].project | Should -Be 'Sample project'
        $st.sessions['session-aaaa'].scheduled | Should -Be $true
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
    }
    It 'picks both up once from a file read before they were collected, without counting again' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call), $script:Snapshot
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.sessions['session-aaaa'].project = $null
        $st.files[$file].Remove('facts')
        $null = Update-TimelineTranscripts -State $st -Roots @(@{ name = 'windows'; path = $dir; ok = $true }) -Now $script:Now -Days 7
        $st.sessions['session-aaaa'].project | Should -Be 'Sample project'
        $st.files[$file].facts | Should -Be 4
        (@($st.rows.Values | ForEach-Object { $_.n }) | Measure-Object -Sum).Sum | Should -Be 1
    }
}

Describe 'Cloud project names' {
    It 'takes a name from a prompt and gives it to a session that shows only the project id' {
        $dir = New-Dir; $a = Join-Path $dir 'a.jsonl'; $b = Join-Path $dir 'b.jsonl'
        $named = ConvertTo-Line @{ type = 'user'; sessionId = 's-named'; message = @{ content = "context`nProject: `"Sample project`" (id: ``chan_abc1``)`nSECRET" } }
        $wake = ConvertTo-Line @{ type = 'user'; sessionId = 's-wake'; message = @{ content = "<wake reason=`"mention`">`n  <project id=`"chan_abc1`" type=`"project`">SECRET" } }
        Write-Lines $a $named, (New-Call -Session 's-named' -Request 'a')
        Write-Lines $b $wake, (New-Call -Session 's-wake' -Request 'b')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $b -Root 'wsl'
        Update-FromTranscript -State $st -Path $a -Root 'wsl'
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        (@($doc.sessions | ForEach-Object { $_.project }) -join ',') | Should -Be 'Sample project,Sample project'
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
    }
}

Describe 'Links to the work' {
    It 'publishes the cloud id of a cloud or bridged session and its channel id, and never a local transcript id' {
        $dir = New-Dir
        $bridged = Join-Path $dir 'local-bridged.jsonl'; $plain = Join-Path $dir 'local-plain.jsonl'; $cloud = Join-Path $dir 'cse_01CloudSessionAbcdefgh.jsonl'
        $project = ConvertTo-Line @{ type = 'user'; sessionId = 'local-bridged'; message = @{ content = "context`nProject: `"Sample project`" (id: ``chan_01SampleChannelAbcd``)`nSECRET" } }
        $bridge = ConvertTo-Line @{ type = 'bridge-session'; sessionId = 'local-bridged'; bridgeSessionId = 'session_01BridgedSessionAbcd' }
        Write-Lines $bridged $project, $bridge, (New-Call -Session 'local-bridged' -Request 'a')
        Write-Lines $plain (New-Call -Session 'local-plain' -Request 'b')
        Write-Lines $cloud (New-Call -Session 'cse_01CloudSessionAbcdefgh' -Request 'c')
        $st = New-TimelineState
        foreach ($f in $bridged, $plain, $cloud) { Update-FromTranscript -State $st -Path $f -Root 'wsl' }
        $st.sessions['cse_01CloudSessionAbcdefgh'].root = 'cloud'
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        $by = @{}; foreach ($s in $doc.sessions) { $by[$s.key] = $s }
        $by[(Get-TestHash 'local-bridged')].link | Should -Be 'session_01BridgedSessionAbcd'
        $by[(Get-TestHash 'local-bridged')].channel | Should -Be 'chan_01SampleChannelAbcd'
        $by[(Get-TestHash 'cse_01CloudSessionAbcdefgh')].link | Should -Be 'session_01CloudSessionAbcdefgh'
        $by[(Get-TestHash 'local-plain')].link | Should -Be $null
        $by[(Get-TestHash 'local-plain')].channel | Should -Be $null
        $json = $doc | ConvertTo-Json -Depth 10
        $json.Contains('local-plain') | Should -Be $false
        $json.Contains('SECRET') | Should -Be $false
    }
    It 'publishes no link from an id of another shape' {
        & (Get-Module Timeline) { Get-SessionLink 'cse_x' @{ root = 'cloud' } } | Should -Be $null
        & (Get-Module Timeline) { Get-SessionLink 'local' @{ root = 'wsl'; bridge = 'https://example.com/session_01Abcdefghij' } } | Should -Be $null
        & (Get-Module Timeline) { Get-ChannelId @{ channel = 'chan_01Abc"defgh' } } | Should -Be $null
    }
}

Describe 'Prompt marks' {
    It 'gives each call the client of the latest person prompt and the trigger of the latest turn' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $prompt = { param($time, $turn, $platform)
            $e = @{ type = 'user'; sessionId = 'session-aaaa'; timestamp = $time; entrypoint = 'cli'; promptSource = 'typed'; turnOrigin = $turn; message = @{ content = 'SECRET-PROMPT' } }
            if ($platform) { $e.clientPlatform = $platform }
            ConvertTo-Line $e }
        Write-Lines $file (& $prompt '2026-10-04T09:00:00Z' 'human' 'ios'), (New-Call -Time '2026-10-04T09:01:00Z' -Request 'a'),
            (& $prompt '2026-10-04T09:30:00Z' 'scheduled' $null), (New-Call -Time '2026-10-04T09:31:00Z' -Request 'b'),
            (& $prompt '2026-10-04T10:00:00Z' 'human' $null), (New-Call -Time '2026-10-04T10:01:00Z' -Request 'c')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        (@($doc.rows | ForEach-Object { "$($_[15])/$($_[16])" }) -join ' ') | Should -Be 'ios/human ios/scheduled terminal/human'
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
    }
    It 'files each turn after the first as a wake on one row of the session''s own' {
        $at = { param($Time) ([datetimeoffset]"2026-10-04T$($Time)Z").ToUnixTimeSeconds() }
        $st = New-TimelineState
        $s = & (Get-Module Timeline) { Get-SessionRecord $args[0] 'sess' } $st
        # The start, a turn with no call within the hour, two turns in one bucket, and one whose call came in the next bucket.
        $s['marks'] = @{}
        foreach ($m in '09:01:00', '09:40:00', '11:01:00', '11:02:00', '11:59:00') { $s.marks["$(& $at $m)"] = @('', 'task_notification') }
        $row = { param($Time, $Agent, $Band) $st.rows["$(& $at $Time)|sess|$Agent|claude-opus-5-5|high|$Band"] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() } }
        & $row '09:00:00' '' 0; & $row '11:00:00' '' 0; & $row '11:00:00' '' 1; & $row '11:00:00' 'sub' 0; & $row '12:00:00' '' 0
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        (@($doc.rows | ForEach-Object { if ($_.Count -gt 21) { $_[21] } else { '-' } }) -join ' ') | Should -Be '- 2 - - 1'
        $doc.sessions[0].Contains('began') | Should -Be $false
        # A document that opens after the session began says when that was.
        $late = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -From (& $at '10:00:00')
        $late.sessions[0].began | Should -Be (& $at '09:00:00')
        # A session at work before its first mark had started already, so that mark is a wake.
        $s['marks'] = @{ "$(& $at '11:01:00')" = @('', 'task_notification') }
        $wakes = & (Get-Module Timeline) { Get-SessionWakes $args[0] $args[1] } $st @($st.rows.Keys | Sort-Object)
        @($wakes.Values) | Should -Be 1
    }
}

Describe 'Update-TimelineCloud' {
    BeforeAll {
        function New-CloudFetch($Asked) {
            $item = { param($id, $kind, $tags) @{ id = $id; last_event_at = '2026-10-04T11:00:00Z'; title = "Title of $id"; environment_kind = $kind; tags = $tags
                    config = @{ outcomes = @(@{ git_info = @{ repo = 'example/sample-repo' } }) } } }
            $list = @((& $item 'cse_cloud1' 'anthropic_cloud' @('hearth-thread')), (& $item 'cse_here' 'anthropic_cloud' @()), (& $item 'cse_bridge' 'bridge' @()))
            $call = ConvertTo-Line @{ type = 'assistant'; requestId = 'req_cloud'; effort = 'high'
                message = @{ model = 'claude-opus-5-5'; content = @(@{ type = 'text'; text = 'SECRET' }); usage = @{ input_tokens = 5; output_tokens = 50 } } }
            {
                param($Path)
                $Asked.Add($Path)
                if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = $list } } }
                # The main loop and the subagents are separate streams; the main one has two pages here.
                $row = { param($request, $agent) $e = $call.Replace('req_cloud', $request) | ConvertFrom-Json -AsHashtable
                    if ($agent) { $e.agentId = $agent; $e.isSidechain = $true }
                    @{ created_at = '2026-10-04T10:30:00Z'; payload = $e } }
                if ($Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @(& $row 'req_sub' 'agent9') } } }
                if ($Path -like '*cursor=two*') { return @{ status = 200; body = @{ data = @() } } }
                @{ status = 200; body = @{ data = @(& $row 'req_main' $null); next_cursor = 'two' } }
            }.GetNewClosure()
        }
    }
    It 'records a cloud session from its log, skipping sessions that run here' {
        $asked = [Collections.Generic.List[string]]::new()
        $st = New-TimelineState
        $st.sessions['local'] = @{ bridge = 'cse_here' }
        $done = Update-TimelineCloud -State $st -Fetch (New-CloudFetch $asked) -Now $script:Now -Days 7
        $done | Should -Be $true
        @($asked | Where-Object { $_ -like '*cse_here/*' -or $_ -like '*cse_bridge/*' }).Count | Should -Be 0
        $st.rows.Count | Should -Be 2
        (@($st.rows.Keys | ForEach-Object { $_.Split('|')[2] } | Sort-Object) -join ',') | Should -Be ',agent9'
        $s = $st.sessions['cse_cloud1']
        Get-SessionSurface $s | Should -Be 'cloud'
        $s.kind | Should -Be 'Project thread'
        $s.title | Should -Be 'Title of cse_cloud1'
        $s.repo | Should -Be 'sample-repo'
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
        # Nothing new: the list is read, no log is asked for again.
        $before = $asked.Count
        $null = Update-TimelineCloud -State $st -Fetch (New-CloudFetch $asked) -Now $script:Now -Days 7
        @($asked | Select-Object -Skip $before | Where-Object { $_ -like '*teleport*' }).Count | Should -Be 0
    }
    It 'learns from a cloud session''s log the name its events give it, and asks an older session''s first page once' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_new'; last_event_at = '2026-10-04T11:00:00Z' }, @{ id = 'cse_old'; last_event_at = '2026-10-04T11:00:00Z' }) } } }
            if ($Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
            $sid = if ($Path -like '*cse_new/*') { 'log-new' } else { 'log-old' }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:30:00Z'; payload = @{ type = 'system'; sessionId = $sid } }) } }
        }.GetNewClosure()
        $st = New-TimelineState
        # Read before names were kept: up to date, so its log is not read again in full.
        $st['cloud'] = @{ cse_old = @{ id = '1'; first = $false; cursor = $null; sub_cursor = $null; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); facts = 3 } }
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $map = Get-CloudAliases $st
        $map[(Get-TestHash 'log-new').ToLowerInvariant()] | Should -Be 'cse_new'
        $map[(Get-TestHash 'log-old').ToLowerInvariant()] | Should -Be 'cse_old'
        @($asked | Where-Object { $_ -like '*cse_old/*limit=20*' }).Count | Should -Be 1
        $before = $asked.Count
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        @($asked | Select-Object -Skip $before | Where-Object { $_ -like '*teleport*' }).Count | Should -Be 0
    }
    It 'shows a session labeled as Claude Duet as its own surface' {
        $st = New-TimelineState
        $fetch = {
            param($Path)
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_d1'; last_event_at = '2026-10-04T11:00:00Z'; tags = @('claude-duet') }) } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = 'r1'; message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        Get-SessionSurface $st.sessions['cse_d1'] | Should -Be 'duet'
    }
    It 'pages the tagged list too, where project threads are' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -notlike '*tags=*') { return @{ status = 200; body = @{ data = @() } } }
            if ($Path -like '*cursor=*') { return @{ status = 200; body = @{ data = @() } } }
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_t1'; last_event_at = '2026-10-04T11:00:00Z' }); next_cursor = 'p2' } } }
            @{ status = 200; body = @{ data = @() } }
        }.GetNewClosure()
        $null = Update-TimelineCloud -State (New-TimelineState) -Fetch $fetch -Now $script:Now -Days 7
        @($asked | Where-Object { $_ -like '*tags=hearth-thread*cursor=p2' }).Count | Should -Be 1
    }
    It 'takes up a session again after a server error, and counts what is left' {
        $fail = { param($Path) if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_x'; last_event_at = '2026-10-04T11:00:00Z' }) } } }; @{ status = 500 } }
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch $fail -Now $script:Now -Days 7 | Should -Be $false
        $st.cloud['cse_x'].at | Should -Be 0
        $st.cloud_pending | Should -Be 1
    }
    It 'titles a session that runs here from the session list' {
        $st = New-TimelineState
        $st.sessions['local'] = @{ bridge = 'cse_l'; title = 'first words of a task'; title_rank = 0; prs = @() }
        $fetch = { param($Path) if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_l'; last_event_at = '2026-10-04T11:00:00Z'; title = 'Fix the sample widget' }) } } }; @{ status = 200; body = @{ data = @() } } }
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.sessions['local'].title | Should -Be 'Fix the sample widget'
    }
    It 'knows a Duet session by its app label, whatever else it is tagged' {
        $fetch = {
            param($Path)
            if ($Path -like '*tags=hearth-overview*') { return @{ status = 200; body = @{ data = @(
                            @{ id = 'cse_d2'; last_event_at = '2026-10-04T11:00:00Z'; tags = @('hearth-overview', 'config:hearth-channel-session', 'config:app:com.anthropic.aibo') },
                            @{ id = 'cse_p2'; last_event_at = '2026-10-04T11:00:00Z'; tags = @('hearth-overview', 'config:hearth-channel-session') }) } } }
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = [guid]::NewGuid().ToString(); message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.sessions['cse_d2'].kind | Should -Be 'Claude Duet'
        Get-SessionSurface $st.sessions['cse_d2'] | Should -Be 'duet'
        $st.sessions['cse_p2'].kind | Should -Be 'Project coordinator'
    }
    It 'asks for coordinators by their tag and labels them as their own kind' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -like '*tags=hearth-overview*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_coord'; last_event_at = '2026-10-04T11:00:00Z'; tags = @('hearth-overview', 'config:hearth-channel-session') }) } } }
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = "r$($asked.Count)"; message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }.GetNewClosure()
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.sessions['cse_coord'].kind | Should -Be 'Project coordinator'
    }
    It 'reads a routine session the list leaves out, by its ledger id, and asks about it at most hourly' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            if ($Path -eq 'v1/code/sessions/cse_r1') { return @{ status = 200; body = @{ response_shape = @{ last_event_at = '2026-10-04T11:00:00Z'; title = 'Sample routine'; config = @{ origin = 'fire_routine' } } } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = "r$($asked.Count)"; message = @{ model = 'claude-sonnet-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }.GetNewClosure()
        $st = New-TimelineState
        $runs = @(@{ id = 'cse_r1'; start = $script:Now.ToUnixTimeSeconds() - 7200 })
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7 -Runs $runs
        $s = $st.sessions['cse_r1']
        $s.kind | Should -Be 'Routine'
        $s.scheduled | Should -Be $true
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now.AddMinutes(10) -Days 7 -Runs $runs
        @($asked | Where-Object { $_ -eq 'v1/code/sessions/cse_r1' }).Count | Should -Be 1
    }
    It 'reads the list of trigger-started sessions and marks them scheduled' {
        $fetch = {
            param($Path)
            if ($Path -like '*only_trigger_sessions=true*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_fired'; last_event_at = '2026-10-04T11:00:00Z'; config = @{ origin = 'fire_routine' } }) } } }
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = [guid]::NewGuid().ToString(); message = @{ model = 'claude-sonnet-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.sessions['cse_fired'].kind | Should -Be 'Routine'
        $st.sessions['cse_fired'].scheduled | Should -Be $true
    }
    It 'names a session another session started, its parent and its auto-compact point' {
        $fetch = {
            param($Path)
            if ($Path -like 'v1/code/sessions[?]limit=100' -or $Path -like 'v1/code/sessions[?]limit=100&cursor*') { return @{ status = 200; body = @{ data = @(
                            @{ id = 'cse_parent'; last_event_at = '2026-10-04T11:00:00Z'; title = 'Sample parent work'; config = @{ origin = 'claude_code_cli' } },
                            @{ id = 'cse_child'; last_event_at = '2026-10-04T11:00:00Z'; title = 'Sample child'; parent_session_id = 'session_parent'; config = @{ origin = 'claude_code_mcp_seed' }
                                external_metadata = @{ autocompact_state = @{ enabled = $true; threshold = 784000 }; context_usage = @{ max_tokens = 1000000 } } },
                            @{ id = 'cse_orphan'; last_event_at = '2026-10-04T11:00:00Z'; parent_session_id = ''; config = @{ origin = 'some_new_origin'; parent_session_id = 'session_g' }
                                external_metadata = @{ autocompact_state = @{ enabled = $false; threshold = 784000 } } }) } } }
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = [guid]::NewGuid().ToString(); message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 1 } } } }) } }
        }
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.sessions['cse_child'].kind | Should -Be 'Started by a session'
        $st.sessions['cse_child'].parent | Should -Be 'cse_parent'
        $st.sessions['cse_child'].compact_at | Should -Be 784000
        $st.sessions['cse_child'].ctx_window | Should -Be 1000000
        $st.sessions['cse_parent'].kind | Should -Be 'Claude Code'
        $st.sessions['cse_parent'].Contains('parent') | Should -Be $false
        $st.sessions['cse_orphan'].kind | Should -Be 'Started by a session'
        $st.sessions['cse_orphan'].compact_at | Should -Be 0
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 400
        $by = @{}; foreach ($s in $doc.sessions) { $by[$s.title ?? $s.id] = $s }
        $child = $by['Sample child']
        $child.from.title | Should -Be 'Sample parent work'
        $child.from.key | Should -Be $by['Sample parent work'].key
        $child.compact_at | Should -Be 784000
        $child.ctx_window | Should -Be 1000000
        $orphan = @($doc.sessions | Where-Object { $_.from -and -not $_.from.title })[0]
        $orphan.from.id | Should -Be 'cse_g' -Because 'an id shorter than 8 characters is kept whole'
        $by['Sample parent work'].Contains('from') | Should -Be $false
    }
    It 'stops with a fixed phrase when the login is refused' {
        $message = try { Update-TimelineCloud -State (New-TimelineState) -Fetch { param($Path) $null = $Path; @{ status = 401 } } -Now $script:Now -Days 7 } catch { $_.Exception.Message }
        $message | Should -Be 'timeline: cloud session list failed (HTTP 401)'
    }
}

Describe 'Routine names' {
    BeforeAll {
        # A session list: $Fired holds the sessions a trigger started, $Plain the others. Every session's log has one call.
        function New-RoutineFetch($Fired, $Plain = @()) {
            {
                param($Path)
                if ($Path -like '*only_trigger_sessions=true*') { return @{ status = 200; body = @{ data = @($Fired) } } }
                if ($Path -like 'v1/code/sessions[?]limit=100') { return @{ status = 200; body = @{ data = @($Plain) } } }
                if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
                if ($Path -notlike '*teleport-events*') { return @{ status = 404 } }
                @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = [guid]::NewGuid().ToString(); message = @{ model = 'claude-sonnet-5-5'; usage = @{ output_tokens = 1 } } } }) } }
            }.GetNewClosure()
        }
        function New-Fired($Id, $Trigger, $Title, $At = '2026-10-04T11:00:00Z') { @{ id = $Id; trigger_id = $Trigger; title = $Title; last_event_at = $At; config = @{ origin = 'fire_routine' } } }
        function Get-Routines($State, $Runs = @()) {
            $doc = ConvertTo-TimelineDocument -State $State -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @($Runs) } -Roots @() -Complete $true -Now $script:Now
            $by = @{}
            foreach ($s in $doc.sessions) { $by[$s.id] = $s.routine }
            @{ doc = $doc; by = $by }
        }
        $script:Bolt = [string][char]0x26A1
    }
    It 'gives every run of a trigger the name its latest run is titled with' {
        $fired = @(
            (New-Fired 'cse_a' 'trig_1' "$script:Bolt Old name" '2026-10-04T09:00:00Z'), (New-Fired 'cse_b' 'trig_1' "$script:Bolt Sample digest" '2026-10-04T11:00:00Z'),
            (New-Fired 'cse_c' 'trig_1' 'Renamed by hand' '2026-10-04T10:00:00Z'), (New-Fired 'cse_d' 'trig_2' "$script:Bolt  Other    routine " '2026-10-04T08:00:00Z'))
        # A lightning mark alone does not make a routine: the session list has to say a trigger started it.
        $plain = @(@{ id = 'cse_e'; title = "$script:Bolt Looks like one"; last_event_at = '2026-10-04T11:00:00Z' })
        $st = New-TimelineState
        $out = & { Update-TimelineCloud -State $st -Fetch (New-RoutineFetch $fired $plain) -Now $script:Now -Days 7 } *>&1
        $st.sessions['cse_a'].trigger | Should -Be 'trig_1'
        $st.sessions['cse_a'].scheduled | Should -Be $true
        $r = Get-Routines $st
        "$($r.by['cse_a'])|$($r.by['cse_b'])|$($r.by['cse_c'])|$($r.by['cse_d'])" | Should -Be 'Sample digest|Sample digest|Sample digest|Other routine'
        $r.by['cse_e'] | Should -Be $null
        # Names go into the document and nowhere else: nothing is written to any stream.
        (($out | Out-String) -match 'digest|routine|name') | Should -Be $false
        # A session read before triggers were kept still has the name in its own title.
        $st.sessions['cse_d'].Remove('trigger')
        (Get-Routines $st).by['cse_d'] | Should -Be 'Other routine'
    }
    It 'keeps only a trigger id and a name of the expected shape' {
        $long = 'n' * 200
        $fired = @((New-Fired 'cse_a' 'trig_../../x' "$script:Bolt $long"), (New-Fired 'cse_b' 'trig_2' "$script:Bolt"), (New-Fired 'cse_c' $null "$script:Bolt`u{FE0F}Marked the other way"), (New-Fired 'cse_d' 'trig_4' $null))
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch (New-RoutineFetch $fired) -Now $script:Now -Days 7
        $st.sessions['cse_a'].Contains('trigger') | Should -Be $false
        $st.sessions['cse_b'].trigger | Should -Be 'trig_2'
        $r = Get-Routines $st
        # A title is kept to 120 characters with its mark, and a name to 80.
        $r.by['cse_a'] | Should -Be ('n' * 80)
        $r.by['cse_b'] | Should -Be $null
        $r.by['cse_c'] | Should -Be 'Marked the other way'
        $r.by['cse_d'] | Should -Be $null
        ($r.doc | ConvertTo-Json -Depth 12 -Compress).Contains('"routine":null') | Should -Be $true
    }
    It 'names a session by the fire ledger when its title names nothing, and a run only the ledger has by its trigger' {
        $start = $script:Now.ToUnixTimeSeconds() - 7200
        $runs = @(
            @{ id = 'cse_gone'; start = $start - 3600; end = $start - 3000; name = 'Older ledger name'; trigger = 'trig_7'; model = 'claude-sonnet-5-5'; usd = 1.0 },
            @{ id = 'cse_l1'; start = $start; end = $start + 600; name = " Ledger   routine "; trigger = 'trig_7'; model = 'claude-sonnet-5-5'; usd = 2.0 },
            @{ id = 'cse_bare'; start = $start; end = $start + 600; name = ''; trigger = ''; model = ''; usd = $null })
        $plain = @(@{ id = 'cse_l1'; title = 'A title someone typed'; last_event_at = '2026-10-04T11:00:00Z' })
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch (New-RoutineFetch @() $plain) -Now $script:Now -Days 7 -Runs $runs
        $r = Get-Routines $st $runs
        $r.by['cse_l1'] | Should -Be 'Ledger routine'
        # The run read as a session is not listed twice; the other two stay as ledger runs.
        (@($r.doc.routines | ForEach-Object { "$($_[2])" }) -join '|') | Should -Be 'Ledger routine|'
        # Once a run of that trigger is titled by the service, that is the name for all of them.
        $fired = @(New-Fired 'cse_new' 'trig_7' "$script:Bolt Service name")
        $null = Update-TimelineCloud -State $st -Fetch (New-RoutineFetch $fired $plain) -Now $script:Now -Days 7 -Runs $runs
        $r = Get-Routines $st $runs
        "$($r.by['cse_l1'])|$($r.by['cse_new'])|$($r.doc.routines[0][2])" | Should -Be 'Service name|Service name|Service name'
    }
    It 'reads the trigger of each ledger run from the events clone' {
        $dir = New-Dir
        Write-Lines (Join-Path $dir 'spend/routine-fires.jsonl') '{"fired_at":"2026-10-03T02:00:00Z","finished_at":"2026-10-03T02:05:00Z","name":"Sample routine","trigger_id":"trig_s1","session_id":"cse_x"}', '{"fired_at":"2026-10-03T03:00:00Z","name":"No trigger","session_id":"cse_y"}'
        $c = Get-CloudActivity -Clone $dir -Since ([datetimeoffset]'2026-09-30T00:00:00Z')
        (@($c.routines | ForEach-Object { "$($_.id)=$($_.trigger)" }) -join ',') | Should -Be 'cse_x=trig_s1,cse_y='
    }
    It 'takes a scheduled task''s name on this machine from the tag that opens its first prompt, and nothing else' {
        $dir = New-Dir
        $task = { param($sid, $tag) ConvertTo-Line @{ type = 'user'; sessionId = $sid; message = @{ content = @(@{ type = 'text'; text = "$tag`nSECRET-TASK</scheduled-task>" }) } } }
        Write-Lines (Join-Path $dir 'a.jsonl') (& $task 's-named' '<scheduled-task name="sample-nightly-check" file="C:\SECRET-PATH\task.md">'), (New-Call -Session 's-named' -Request 'a')
        Write-Lines (Join-Path $dir 'b.jsonl') (& $task 's-bare' '<scheduled-task>'), (New-Call -Session 's-bare' -Request 'b')
        Write-Lines (Join-Path $dir 'c.jsonl') (& $task 's-long' "<scheduled-task file=`"x`" name=`"  spaced   out $('z' * 100)`">"), (New-Call -Session 's-long' -Request 'c')
        # A prompt that only quotes the tag further down is not a scheduled run.
        Write-Lines (Join-Path $dir 'd.jsonl') (ConvertTo-Line @{ type = 'user'; sessionId = 's-quote'; message = @{ content = 'Look at <scheduled-task name="quoted">' } }), (New-Call -Session 's-quote' -Request 'd')
        $st = New-TimelineState
        foreach ($f in 'a', 'b', 'c', 'd') { Update-FromTranscript -State $st -Path (Join-Path $dir "$f.jsonl") -Root 'windows' }
        $st.sessions['s-named'].routine | Should -Be 'sample-nightly-check'
        $st.sessions['s-bare'].scheduled | Should -Be $true
        $st.sessions['s-bare'].Contains('routine') | Should -Be $false
        $st.sessions['s-long'].routine | Should -Be ("spaced out $('z' * 69)")
        $st.sessions['s-quote'].scheduled | Should -Be $false
        $r = Get-Routines $st
        "$($r.by['s-named'])|$($r.by['s-bare'])|$($r.by['s-quote'])" | Should -Be 'sample-nightly-check||'
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
        # A file read before names were kept gives its name the next time its facts are read.
        $st.sessions['s-named'].Remove('routine')
        $st.files[(Join-Path $dir 'a.jsonl')].Remove('facts')
        $null = Update-TimelineTranscripts -State $st -Roots @(@{ name = 'windows'; path = $dir; ok = $true }) -Now $script:Now -Days 7
        $st.sessions['s-named'].routine | Should -Be 'sample-nightly-check'
    }
    It 'names a script-run session by the fixed opening a rule gives, and leaves every other one alone' {
        $dir = New-Dir
        $opening = 'Sample script prompt: read and follow the sample document in this directory'
        $rules = @(Get-RoutinePromptRules ([pscustomobject]@{ routinePrompts = @(
                        [pscustomobject]@{ name = 'Sample curation'; startsWith = $opening },
                        [pscustomobject]@{ name = 'Too broad'; startsWith = 'Sample' }) }))
        $rules.Count | Should -Be 1
        $write = {
            param($sid, $entrypoint, $text)
            $call = ConvertFrom-Json (New-Call -Session $sid -Request $sid) -AsHashtable -Depth 20
            $call.entrypoint = $entrypoint
            Write-Lines (Join-Path $dir "$sid.jsonl") (ConvertTo-Line @{ type = 'queue-operation'; sessionId = $sid; content = $text }), (ConvertTo-Line $call)
        }
        & $write 's-run' 'sdk-cli' "$opening for SECRET-PATH."
        & $write 's-typed' 'cli' "$opening for me."
        & $write 's-quoted' 'sdk-cli' "Explain this: $opening"
        $st = New-TimelineState
        foreach ($f in 's-run', 's-typed', 's-quoted') { Update-FromTranscript -State $st -Path (Join-Path $dir "$f.jsonl") -Root 'windows' }
        # Read once with no rule: a rule added later is still applied.
        Update-RoutinePrompts $st @()
        $st.sessions['s-run'].Contains('routine') | Should -Be $false
        $out = & { Update-RoutinePrompts $st $rules } *>&1
        (($out | Out-String) -match 'curation|SECRET') | Should -Be $false
        $st.sessions['s-run'].routine | Should -Be 'Sample curation'
        $st.sessions['s-run'].scheduled | Should -Be $true
        $st.sessions['s-typed'].Contains('routine') | Should -Be $false
        $st.sessions['s-quoted'].Contains('routine') | Should -Be $false
        ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
    }
    It 'names a local scheduled task whose file was read before names were kept' {
        $dir = New-Dir
        Write-Lines (Join-Path $dir 's-old.jsonl') (ConvertTo-Line @{ type = 'user'; sessionId = 's-old'; message = @{ content = '<scheduled-task name="sample-old-task">go</scheduled-task>' } }), (New-Call -Session 's-old' -Request 'o')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path (Join-Path $dir 's-old.jsonl') -Root 'windows'
        $st.sessions['s-old'].Remove('routine')
        Update-RoutinePrompts $st @()
        $st.sessions['s-old'].routine | Should -Be 'sample-old-task'
    }
    It 'turns an older name into the current one, comparing case too' {
        $fired = @((New-Fired 'cse_a' 'trig_1' "$script:Bolt Sample old name"), (New-Fired 'cse_b' 'trig_2' "$script:Bolt Sample new name"), (New-Fired 'cse_c' 'trig_3' "$script:Bolt SAMPLE OLD NAME"))
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch (New-RoutineFetch $fired) -Now $script:Now -Days 7
        $aliases = Get-RoutineAliases ([pscustomobject]@{ routineAliases = [pscustomobject]@{ 'Sample old name' = 'Sample new name'; 'Sample ledger name' = 'Sample new name' } })
        $run = @{ id = 'x1'; start = $script:Now.ToUnixTimeSeconds() - 600; end = $script:Now.ToUnixTimeSeconds() - 300; name = 'Sample ledger name'; trigger = ''; model = 'claude-sonnet-5-5'; usd = 1.0 }
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @($run) } -Roots @() -Complete $true -Now $script:Now -RoutineAliases $aliases
        $by = @{}; foreach ($s in $doc.sessions) { $by[$s.id] = $s.routine }
        "$($by['cse_a'])|$($by['cse_b'])|$($by['cse_c'])|$($doc.routines[0][2])" | Should -Be 'Sample new name|Sample new name|SAMPLE OLD NAME|Sample new name'
        (Get-RoutineAliases ([pscustomobject]@{})).Count | Should -Be 0
    }
}

Describe 'Update-TimelineTranscripts' {
    It 'saves along the way, so a run that is killed keeps what it read' {
        $dir = New-Dir; Write-Lines (Join-Path $dir 'a.jsonl') (New-Call); Write-Lines (Join-Path $dir 'b.jsonl') (New-Call -Request 'req_2')
        $saves = [Collections.Generic.List[int]]::new()
        $st = New-TimelineState
        $done = Update-TimelineTranscripts -State $st -Roots @(@{ name = 'windows'; path = $dir; ok = $true }) -Now $script:Now -Days 7 `
            -Checkpoint ({ $saves.Add(1) }.GetNewClosure()) -CheckpointSeconds 0
        $done | Should -Be $true
        $saves.Count | Should -Be 2
    }
}

Describe 'Get-TaskLine' {
    It 'passes over a line that only introduces the task' {
        $e = @{ content = "<relay from=`"coordinator`">`n  <note>`n  The note below was written by someone.`n  Background:`n  You are working for a sample person.`n  &lt;!-- a comment --&gt;`n  BACKGROUND. Fix https://github.com/example/widget now.`n  </note>" }
        Get-TaskLine $e | Should -Be 'Fix widget now.'
    }
    It 'passes over the attribution a pull request body is told to open with, and banners' {
        $e = @{ content = "<note>`nStart every PR body with these two lines exactly:`n&lt;!-- sample-attribution --&gt;`n_Requested by **Sample** · [project thread](https://claude.ai/code/project/chan_1?thread=cmsg_2)_`nthen ``## TLDR``, and end it with a marker.`n## TLDR`n=== SPEC ===`n# Third pass on **sample-kit**: [the spec](https://example.com/spec) for ``update_kit```n</note>" }
        Get-TaskLine $e | Should -Be 'Third pass on sample-kit: the spec for update_kit'
    }
    It 'keeps nothing of a line an earlier cut left inside a link' {
        Format-TaskLine '_Requested by **Sample** · [project thread](https://claude.ai/code/project/chan_017V' | Should -Be $null
        Format-TaskLine 'Fix the [widget](https://example.com/a/very/long' | Should -Be 'Fix the widget'
    }
    It 'cuts a long line between words, after its links are gone' {
        $line = Format-TaskLine (('word ' * 17) + '[a link](https://example.com/x) and more words after it')
        $line | Should -Be ((('word ' * 17) + 'a…'))
        $line.Length | Should -BeLessOrEqual 90
    }
}

Describe 'Update-TaskLines' {
    It 'takes an old task line from the opening prompt again, once' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        $first = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; message = @{ content = "<relay from=`"coordinator`">`n<note>`n_Requested by **Sample**_`nFix the widget.`n</note>" } }
        Write-Lines $file $first, (New-Call)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.sessions['session-aaaa'].title = '_Requested by **Sample** · [project thread](https://example.com/x'
        Update-TaskLines $st
        $st.sessions['session-aaaa'].title | Should -Be 'Fix the widget.'
        $st.sessions['session-aaaa'].task_v | Should -Be 2
    }
}

Describe 'Invoke-AiUsageTimeline' {
    It 'does nothing without the timeline setting' {
        $dir = New-Dir
        Invoke-AiUsageTimeline -ConfigDir $dir -Config ([pscustomobject]@{}) -Now $script:Now -Roots @()
        (Test-Path (Join-Path $dir 'timeline-state.json')) | Should -Be $false
    }
    It 'publishes an encrypted document without prompt or reply text, then waits before publishing again' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'
        Write-Lines (Join-Path $projects 'p/session-aaaa.jsonl') (New-Call -Tool 'mcp__server__send'), (New-Call -Request 'req_2')
        $key = 'A' * 43
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = $key; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        $now = $script:Now
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $now -Roots $roots -Publish $publish
        $sent.Count | Should -Be 1
        $json = Get-Content -Raw (Join-Path $dir 'timeline.json')
        $json.Contains('SECRET') | Should -Be $false
        (Get-Content -Raw (Join-Path $dir 'timeline-state.json')).Contains('SECRET') | Should -Be $false
        (@($sent[0].Keys) -join ',') | Should -Be 'timeline-2026-10-04.json,timeline.json'
        (@($sent[0].Values) -join '').Contains('sample-repo') | Should -Be $false
        $doc = $json | ConvertFrom-Json
        $doc.rows.Count | Should -Be 1
        $doc.rows[0][5] | Should -Be 2
        $doc.rows[0][13][0][0] | Should -Be 'send'
        $doc.sessions[0].repo | Should -Be 'sample-repo'
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $now.AddMinutes(5) -Roots $roots -Publish $publish
        $sent.Count | Should -Be 1
        # Past the interval but with nothing new, the gist is left alone.
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $now.AddMinutes(20) -Roots $roots -Publish $publish
        $sent.Count | Should -Be 1
    }
    It 'makes the document only in a run that may publish it, and times every stage' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'; $file = Join-Path $projects 'p/session-aaaa.jsonl'
        Write-Lines $file (New-Call)
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        $made = Join-Path $dir 'timeline.json'
        $run = { param($Minutes) $t = [ordered]@{}; Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now.AddMinutes($Minutes) -Roots $roots -Publish $publish -Timing $t; @($t.Keys) -join ' ' }
        (& $run 0) | Should -Be 'state_read transcripts bridges cloud_events evals titles sealing state_save document publish publish_send'
        Remove-Item -LiteralPath $made
        Write-Lines $file (New-Call -Request 'b')
        # Between publishes a run reads and saves, and makes no document.
        (& $run 5) | Should -Be 'state_read transcripts bridges cloud_events evals titles sealing state_save'
        Test-Path -LiteralPath $made | Should -Be $false
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).rows.Values | ForEach-Object { $_.n } | Should -Be 2
        # The document of the run that does publish holds what the one before it read.
        $null = & $run 30
        $sent.Count | Should -Be 2
        (Get-Content -Raw $made | ConvertFrom-Json).rows[0][5] | Should -Be 2
        # One told not to publish is run for the file.
        Remove-Item -LiteralPath $made
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now.AddMinutes(35) -Roots $roots -NoPublish
        Test-Path -LiteralPath $made | Should -Be $true
    }
    It 'times the sending apart from the work before it, also when the send fails' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'
        Write-Lines (Join-Path $projects 'p/session-aaaa.jsonl') (New-Call)
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        $t = [ordered]@{}
        { Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots -Timing $t -Publish { Start-Sleep -Milliseconds 700; throw 'timeline: no' } } | Should -Throw 'timeline: no'
        $t['publish_send'] | Should -BeGreaterThan 0.6
        $t['publish'] | Should -BeGreaterOrEqual 0
        # Not on record as sent, so the next run sends it.
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now.AddMinutes(5) -Roots $roots -Publish $publish
        $sent.Count | Should -Be 1
    }
    It 'gives the default send what is left of the run, at least 5 and at most 30 seconds' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'
        Write-Lines (Join-Path $projects 'p/session-aaaa.jsonl') (New-Call)
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        Mock Publish-TimelineGist -ModuleName Timeline { }
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots $roots
        Should -Invoke Publish-TimelineGist -ModuleName Timeline -Times 1 -Exactly -ParameterFilter { $Seconds -eq 30 -and $GistId -eq 'abc' }
        Invoke-AiUsageTimeline -ConfigDir (New-Dir) -Config $config -Now $script:Now -Roots $roots -MaxSeconds -60
        Should -Invoke Publish-TimelineGist -ModuleName Timeline -Times 1 -Exactly -ParameterFilter { $Seconds -eq 5 }
    }
    Context 'a gh that stalls, fails or works' {
        BeforeAll {
            $script:OldPath = $env:PATH
            $script:FakeGh = New-Dir
            $gh = Join-Path $script:FakeGh 'gh'
            Set-Content -LiteralPath $gh -Value "#!/bin/sh`ncase `"`$FAKE_GH`" in stall) sleep 30;; fail) echo secret >&2; exit 4;; *) printf '%s\n' `"`$@`" > `"`$FAKE_GH_LOG`";; esac"
            chmod +x $gh
            $env:PATH = $script:FakeGh + [IO.Path]::PathSeparator + $env:PATH
            $env:FAKE_GH_LOG = Join-Path $script:FakeGh 'log'
            $script:Send = { param([double]$Seconds) InModuleScope Timeline -Parameters @{ s = $Seconds } { param($s) Publish-TimelineGist -GistId 'abc' -Files @{ 'a.json' = 'x' } -Seconds $s } }
        }
        AfterAll { $env:PATH = $script:OldPath; $env:FAKE_GH = $null; $env:FAKE_GH_LOG = $null }
        It 'stops one that stalls, and says so in a fixed phrase' {
            $env:FAKE_GH = 'stall'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            { & $script:Send 1 } | Should -Throw 'timeline: gist update stopped after 1 seconds*'
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 10
        }
        It 'reports a failure by its exit code alone' {
            $env:FAKE_GH = 'fail'
            { & $script:Send 20 } | Should -Throw 'timeline: gist update failed (exit 4)'
        }
        It 'passes the gist and the file' {
            $env:FAKE_GH = 'work'
            & $script:Send 20
            $said = @(Get-Content -LiteralPath $env:FAKE_GH_LOG)
            ($said[0..4] -join ' ') | Should -Be 'api --method PATCH gists/abc --input'
            $said[-1] | Should -Be '--silent'
        }
    }
    It 'reads a session file for its cloud id once, and again only when it was written since' {
        $dir = New-Dir; $sessions = Join-Path $dir 'sessions'
        $file = Join-Path $sessions '101.json'
        Write-Lines $file '{"sessionId":"sess-a","bridgeSessionId":"session_01First"}'
        $was = [datetime]::new(2026, 10, 4, 9, 0, 0, [DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($file, $was)
        $roots = @(@{ name = 'wsl'; path = (Join-Path $dir 'projects'); ok = $true })
        $st = New-TimelineState
        $note = { param($Roots) & (Get-Module Timeline) { Add-LiveBridges $args[0] $args[1] } $st $Roots }
        # The session's transcript comes later than its file: what the file said is still put on it.
        & $note $roots
        $st = $st | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
        $s = & (Get-Module Timeline) { Get-SessionRecord $args[0] 'sess-a' } $st
        # Same length and time, other words: not read again.
        [IO.File]::WriteAllText($file, '{"sessionId":"sess-a","bridgeSessionId":"session_01Other"}' + "`n")
        [IO.File]::SetLastWriteTimeUtc($file, $was)
        & $note $roots
        $s.bridge | Should -Be 'session_01First'
        # Written since: read.
        [IO.File]::SetLastWriteTimeUtc($file, $was.AddMinutes(1))
        & $note $roots
        $s.bridge | Should -Be 'session_01Other'
        # A root that is away keeps what is known; a file that is gone is forgotten.
        & $note @(@{ name = 'wsl'; path = $null; ok = $false })
        $st.bridge_files.Count | Should -Be 1
        Remove-Item -LiteralPath $file
        & $note $roots
        $st.bridge_files.Count | Should -Be 0
    }
    It 'takes old rows out of the state hourly, not in every run' {
        $dir = New-Dir
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $path = Join-Path $dir 'timeline-state.json'
        $run = { param($Minutes) Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now.AddMinutes($Minutes) -Roots @() -Publish { }
            (Read-TimelineState $path).trimmed - $script:Now.ToUnixTimeSeconds() }
        (& $run 0) | Should -Be 0
        (& $run 55) | Should -Be 0
        # Due, but this run makes the document: it waits for one that does not.
        (& $run 90) | Should -Be 0
        (& $run 95) | Should -Be 5700
    }
    It 'does not list every session and publish in one run, and holds a publish back once at most' {
        $dir = New-Dir
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        $code = @{ status = 200 }
        $fetch = { param($Path) $null = $Path; @{ status = $code.status; body = @{ data = @() } } }.GetNewClosure()
        $run = { param($Minutes)
            Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now.AddMinutes($Minutes) -Roots @() -Publish $publish -CloudFetch $fetch -WarningAction SilentlyContinue
            $st = Read-TimelineState (Join-Path $dir 'timeline-state.json')
            "$(([long]$st.cloud_list.full - $script:Now.ToUnixTimeSeconds()) / 60) $($sent.Count)" }
        # The first run has everything to do.
        (& $run 0) | Should -Be '0 1'
        (& $run 20) | Should -Be '0 1'
        # The list falls due before the publish does, so it has a run to itself.
        (& $run 25) | Should -Be '25 1'
        # After a long pause both are due: the list first, the document the run after.
        (& $run 300) | Should -Be '300 1'
        (& $run 305) | Should -Be '300 2'
        # A list that fails over and over does not hold the document back.
        $code.status = 503
        (& $run 600) | Should -Be '300 2'
        (& $run 605) | Should -Be '300 3'
    }
    It 'sends only the days that changed, keeps a day it cannot archive, and resends all to a new gist' {
        $dir = New-Dir; $projects = Join-Path $dir 'projects'; $file = Join-Path $projects 'p/session-aaaa.jsonl'
        Write-Lines $file (New-Call -Time '2026-10-02T10:00:00Z' -Request 'a'), (New-Call -Time '2026-10-04T10:00:00Z' -Request 'b')
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{ days = 7 }; key = 'A' * 43; gistId = 'abc' }
        $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        $run = { param($at) Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $at -Roots $roots -Publish $publish }
        & $run $script:Now
        (@($sent[0].Keys) -join ',') | Should -Be 'timeline-2026-10-02.json,timeline-2026-10-04.json,timeline.json'
        Write-Lines $file (New-Call -Time '2026-10-04T11:00:00Z' -Request 'c')
        & $run $script:Now.AddHours(1)
        (@($sent[1].Keys) -join ',') | Should -Be 'timeline-2026-10-04.json,timeline.json'
        $config.gistId = 'def'
        & $run $script:Now.AddHours(2)
        $sent[2].Contains('timeline-2026-10-04.json') | Should -Be $true
        # Both days have left the window, and with no archive gist their files are not removed.
        & $run $script:Now.AddDays(8)
        (@($sent[3].Keys) -join ',') | Should -Be 'timeline.json'
        (Read-TimelineState (Join-Path $dir 'timeline-state.json')).parts.Contains('timeline-2026-10-04.json') | Should -Be $true
    }
    It 'can be called the way the collector calls it, collecting its warnings' {
        $dir = New-Dir
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; key = 'A' * 43; gistId = 'abc' }
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots @() -NoPublish -WarningVariable notes -WarningAction SilentlyContinue `
            -CloudFetch { param($Path) $null = $Path; @{ status = 401 } }
        @($notes | ForEach-Object { "$_" }) -join ';' | Should -Be 'timeline: cloud session list failed (HTTP 401)'
    }
    It 'refuses to publish without a key' {
        $dir = New-Dir
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{}; gistId = 'abc' }
        $sent = [Collections.Generic.List[object]]::new()
        $message = try {
            Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots @() -Publish ({ param($Id, $Files) $sent.Add($Files) }.GetNewClosure())
        }
        catch { $_.Exception.Message }
        $message | Should -Be 'timeline: not published without an encryption key; run Install.ps1'
        $sent.Count | Should -Be 0
    }
}

Describe 'Entrypoint labels' {
    It 'names a session that is no known surface by its own entrypoint label, and says when there is none' {
        Get-SessionSurface @{ root = 'wsl'; thread = $false; entrypoint = 'sdk-cli' } | Should -Be 'entrypoint'
        Get-SessionSurface @{ root = 'wsl'; thread = $false; entrypoint = 'sdk-ts' } | Should -Be 'entrypoint'
        Get-SessionSurface @{ root = 'wsl'; thread = $false; entrypoint = 'something-new' } | Should -Be 'entrypoint'
        Get-SessionSurface @{ root = 'wsl'; thread = $false; entrypoint = $null } | Should -Be 'entrypoint'
        Get-SessionSurface @{ root = 'wsl'; thread = $false; entrypoint = 'cli' } | Should -Be 'cli'
        Get-SessionSurface @{ root = 'windows'; thread = $false; entrypoint = 'claude-desktop' } | Should -Be 'desktop'
        Get-SessionSurface @{ root = 'wsl'; thread = $true; entrypoint = 'sdk-cli' } | Should -Be 'thread'
    }
    It 'publishes the label as the log wrote it, one line of 80 characters at most' {
        $dir = New-Dir
        $long = 'sdk-' + ('x' * 200)
        Write-Lines (Join-Path $dir 'a.jsonl') (New-Call -Session 's-sdk' -Request 'a' -Entrypoint 'sdk-cli')
        Write-Lines (Join-Path $dir 'b.jsonl') (New-Call -Session 's-none' -Request 'b' -Entrypoint $null)
        Write-Lines (Join-Path $dir 'c.jsonl') (New-Call -Session 's-long' -Request 'c' -Entrypoint $long)
        Write-Lines (Join-Path $dir 'd.jsonl') (New-Call -Session 's-odd' -Request 'd' -Entrypoint '<b>new</b>')
        $st = New-TimelineState
        foreach ($name in 'a', 'b', 'c', 'd') { Update-FromTranscript -State $st -Path (Join-Path $dir "$name.jsonl") -Root 'wsl' }
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        $by = @{}; foreach ($s in $doc.sessions) { $by[$s.id] = $s }
        $by['s-sdk'].surface | Should -Be 'entrypoint'
        $by['s-sdk'].entry | Should -Be 'sdk-cli'
        $by['s-none'].surface | Should -Be 'entrypoint'
        [string]$by['s-none'].entry | Should -Be ''
        $by['s-long'].entry | Should -Be $long.Substring(0, 80)
        # Not rewritten here: the page escapes it where it is drawn.
        $by['s-odd'].entry | Should -Be '<b>new</b>'
    }
}

Describe 'Use the service counted beyond a log' {
    BeforeAll {
        # One listed session: started $Start, last active $At, with the service's own token totals.
        function New-Listed {
            param([string]$Id = 'cse_g1', [string]$Start = '2026-10-04T09:00:00Z', [string]$At = '2026-10-04T11:00:00Z', $Usage = @(100, 200, 3000, 40), [string]$Kind = 'anthropic_cloud', [string]$Model = 'claude-opus-5-5')
            $item = @{ id = $Id; created_at = $Start; last_event_at = $At; title = "Title of $Id"; environment_kind = $Kind; tags = @('hearth-thread')
                config = @{ origin = 'claude-in-hearth'; outcomes = @(@{ git_info = @{ repo = 'example/sample-repo' } }) }; external_metadata = @{ last_served_model = $Model } }
            if ($null -ne $Usage) { $item.external_metadata.usage = @{ input_tokens = $Usage[0]; cache_write_tokens = $Usage[1]; cache_read_tokens = $Usage[2]; output_tokens = $Usage[3]; cost_usd = 1.5 } }
            @{ id = $Id; at = (ConvertTo-Epoch $At); item = $item; routine = $false }
        }
        # Rows that add up to input, cache write (both kinds together), cache read, output for one session.
        function Add-Logged($State, [string]$Id, [long[]]$Tokens, [string]$Effort = 'high') {
            $State.rows["$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$Id||claude-opus-5-5|$Effort|0"] = @{ n = 1; k = @($Tokens[0], $Tokens[1], 0, $Tokens[2], $Tokens[3]); tools = @{}; skills = @() }
        }
        function Update-Gaps($State, $Listed, [string[]]$Here = @()) {
            $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
            foreach ($id in $Here) { $null = $set.Add($id) }
            Update-ServiceGaps -State $State -Listed @($Listed) -Here $set -Now $script:Now.ToUnixTimeSeconds()
        }
        function Get-Segments($State, [string]$Id = 'cse_g1') { , @($State.gaps[$Id].segs | ForEach-Object { , $_ }) }
        $script:Start = ConvertTo-Epoch '2026-10-04T09:00:00Z'
        $script:End = ConvertTo-Epoch '2026-10-04T11:00:00Z'
    }
    It 'reads the four totals, and nothing from a count that is not a whole number' {
        (Get-ServiceUsage (New-Listed).item) -join ',' | Should -Be '100,200,3000,40'
        Get-ServiceUsage (New-Listed -Usage $null).item | Should -Be $null
        foreach ($bad in -1, 'many', 1.5, $null) { Get-ServiceUsage (New-Listed -Usage @(100, $bad, 3000, 40)).item | Should -Be $null }
    }
    It 'keeps nothing when the log adds up to what the service counted' {
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 100, 200, 3000, 40
        Update-Gaps $st (New-Listed)
        (Get-Segments $st).Count | Should -Be 0
    }
    It 'keeps the difference with the span it arose in, once, and takes it back when the log catches up' {
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 60, 200, 1000, 40
        Update-Gaps $st (New-Listed)
        $segs = Get-Segments $st
        $segs.Count | Should -Be 1
        ($segs[0] -join ',') | Should -Be "$script:Start,$script:End,40,0,2000,0"
        $st.gaps['cse_g1'].model | Should -Be 'claude-opus-5-5'
        # Looked at again with nothing new: the same segment, not a second one.
        Update-Gaps $st (New-Listed)
        (Get-Segments $st).Count | Should -Be 1
        # It survives the state file.
        $path = Join-Path (New-Dir) 'state.json'
        Save-TimelineState $st $path
        $st = Read-TimelineState $path
        Update-Gaps $st (New-Listed)
        ((Get-Segments $st)[0] -join ',') | Should -Be "$script:Start,$script:End,40,0,2000,0"
        # More use, of which the log shows part: only the growth is added, in the span since the last look.
        $later = New-Listed -At '2026-10-04T11:30:00Z' -Usage @(100, 200, 3500, 90)
        Update-Gaps $st $later
        $segs = Get-Segments $st
        ($segs[1] -join ',') | Should -Be "$script:End,$($script:End + 1800),0,0,500,50"
        # A log read later covers all of the cache reads and the output: the newest segment is taken back first.
        Add-Logged $st 'cse_g1' 60, 200, 3500, 90
        Update-Gaps $st $later
        $segs = Get-Segments $st
        $segs.Count | Should -Be 1
        ($segs[0] -join ',') | Should -Be "$script:Start,$script:End,40,0,0,0"
        Add-Logged $st 'cse_g1' 100, 200, 3500, 90
        Update-Gaps $st $later
        (Get-Segments $st).Count | Should -Be 0
    }
    It 'never places a difference whose time is not known to within six hours, and still counts growth after it' {
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 60, 200, 1000, 40
        Update-Gaps $st (New-Listed -Start '2026-10-03T09:00:00Z')
        (Get-Segments $st).Count | Should -Be 0
        ($st.gaps['cse_g1'].base -join ',') | Should -Be '40,0,2000,0'
        Update-Gaps $st (New-Listed -Start '2026-10-03T09:00:00Z' -At '2026-10-04T11:05:00Z' -Usage @(100, 200, 3000, 45))
        $segs = Get-Segments $st
        $segs.Count | Should -Be 1
        ($segs[0] -join ',') | Should -Be "$script:End,$($script:End + 300),0,0,0,5"
        # Exactly six hours is still placed.
        $edge = New-TimelineState
        Update-Gaps $edge (New-Listed -Start '2026-10-04T05:00:00Z')
        (Get-Segments $edge).Count | Should -Be 1
    }
    It 'counts a session whose log is unread or unreadable, and gives it a record to be named by' {
        $st = New-TimelineState
        Update-Gaps $st (New-Listed)
        ((Get-Segments $st)[0] -join ',') | Should -Be "$script:Start,$script:End,100,200,3000,40"
        $s = $st.sessions['cse_g1']
        $s.root | Should -Be 'cloud'
        $s.kind | Should -Be 'Project thread'
        $s.title | Should -Be 'Title of cse_g1'
        $s.repo | Should -Be 'sample-repo'
        Get-SessionSurface $s | Should -Be 'cloud'
    }
    It 'leaves out a session whose numbers cannot be trusted to add up' {
        # Runs on this machine, by its id or by its kind: read from the transcript here.
        $st = New-TimelineState
        Update-Gaps $st (New-Listed) -Here 'cse_g1'
        $st.gaps.Count | Should -Be 0
        Update-Gaps $st (New-Listed -Kind 'bridge')
        $st.gaps.Count | Should -Be 0
        # No totals on the list.
        Update-Gaps $st (New-Listed -Usage $null)
        $st.gaps.Count | Should -Be 0
        # Started before the rows in the working state do (they are held 42 days).
        Update-Gaps $st (New-Listed -Start '2026-08-20T09:00:00Z' -At '2026-08-20T10:00:00Z')
        $st.gaps.Count | Should -Be 0
        # One of its requests was first counted from another log.
        $st.cloud['cse_g1'] = @{ id = '7'; at = 0; shared = $true }
        Update-Gaps $st (New-Listed)
        $st.gaps.Count | Should -Be 0
        # Advisor calls ride beside the request's own usage.
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 60, 200, 1000, 40
        Add-Logged $st 'cse_g1' 1, 1, 1, 1 'advisor'
        Update-Gaps $st (New-Listed)
        $st.gaps.Count | Should -Be 0
        # While rows are being rebuilt nothing adds up yet.
        $st = New-TimelineState
        $st['rows_prev'] = @{ x = 1 }
        Update-Gaps $st (New-Listed)
        $st.Contains('gaps') | Should -Be $false
    }
    It 'marks a log that repeats a request another log had first' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Call -Request 'req_same')
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $fetch = {
            param($Path)
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_copy'; created_at = '2026-10-04T09:00:00Z'; last_event_at = '2026-10-04T11:00:00Z'
                                external_metadata = @{ usage = @{ input_tokens = 10; cache_write_tokens = 50; cache_read_tokens = 1000; output_tokens = 100 } } }) } } }
            if ($Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = 'req_same'; message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 100 } } } }) } }
        }
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7
        $st.cloud['cse_copy'].shared | Should -Be $true
        $st.gaps.Contains('cse_copy') | Should -Be $false
    }
    It 'publishes each segment with its session and the most it can come to, filed under the day it began' {
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 60, 200, 1000, 40
        Update-Gaps $st (New-Listed), (New-Listed -Id 'cse_g2' -Start '2026-10-03T22:00:00Z' -At '2026-10-04T01:00:00Z' -Usage @(0, 0, 1000000, 0)), (New-Listed -Id 'cse_g3' -Model 'model-without-weights')
        $weights = Get-TimelineWeights
        $doc = ConvertTo-TimelineDocument -State $st -Weights $weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        # No weight for the third session's model: no limit can be given, so it is not published.
        $doc.gaps.Count | Should -Be 2
        $first = $doc.gaps | Where-Object { $doc.sessions[$_[2]].id -eq 'cse_g1' }
        ($first[0, 1] -join ',') | Should -Be "$script:Start,$script:End"
        $want = (Get-CallPoints -Weights $weights -Model 'claude-opus-5-5' -Tokens ([long[]]@(40, 0, 0, 2000, 0))).points
        $first[3] | Should -Be $want
        ($first[4..7] -join ',') | Should -Be '40,0,2000,0'
        $second = $doc.gaps | Where-Object { $doc.sessions[$_[2]].id -eq 'cse_g2' }
        $second[3] | Should -Be ($weights.models['claude-opus-5-5'].cache_read.point)
        $doc.sessions[$second[2]].kind | Should -Be 'Project thread'
        $parts = Split-TimelineDocument $doc
        (@($parts.Keys) -join ',') | Should -Be 'timeline-2026-10-03.json,timeline-2026-10-04.json'
        $day = $parts['timeline-2026-10-03.json']
        $day.gaps.Count | Should -Be 1
        $day.sessions[$day.gaps[0][2]].id | Should -Be 'cse_g2'
        $day = $parts['timeline-2026-10-04.json']
        $day.gaps.Count | Should -Be 1
        $day.sessions[$day.gaps[0][2]].id | Should -Be 'cse_g1'
        # A document made before gaps were collected still splits.
        $doc.Remove('gaps')
        (@((Split-TimelineDocument $doc).Keys) -join ',') | Should -Be 'timeline-2026-10-04.json'
    }
    It 'remembers when a session''s log last held all the service counted, and publishes it on that session''s traces' {
        $st = New-TimelineState
        Add-Logged $st 'cse_g1' 100, 200, 3000, 40
        Update-Gaps $st (New-Listed)
        $st.checked['cse_g1'] | Should -Be $script:End
        # A difference after that is kept from then on, and leaves the time where it was; the log catching up moves it on.
        $later = New-Listed -At '2026-10-04T11:30:00Z' -Usage @(100, 200, 3500, 40)
        Update-Gaps $st $later
        $st.checked['cse_g1'] | Should -Be $script:End
        Add-Logged $st 'cse_g1' 100, 200, 3500, 40
        Update-Gaps $st $later
        $st.checked['cse_g1'] | Should -Be ($script:End + 1800)
        # It survives the state file.
        $path = Join-Path (New-Dir) 'state.json'
        Save-TimelineState $st $path
        $st = Read-TimelineState $path
        [long]$st.checked['cse_g1'] | Should -Be ($script:End + 1800)
        # A session whose log is short of the count, or whose numbers cannot be trusted, has none.
        $short = New-TimelineState
        Add-Logged $short 'cse_g1' 60, 200, 1000, 40
        Update-Gaps $short (New-Listed)
        $short.checked.Contains('cse_g1') | Should -Be $false
        $here = New-TimelineState
        Add-Logged $here 'cse_g1' 100, 200, 3000, 40
        Update-Gaps $here (New-Listed) -Here 'cse_g1'
        $here.checked.Contains('cse_g1') | Should -Be $false
        # On the traces: the whole document has the time; each day has it only up to its own last trace, so a day that is
        # over stops changing.
        $times = [Collections.Generic.SortedSet[long]]::new()
        foreach ($t in ($script:Start - 86400), $script:Start, ($script:End + 3600)) { $null = $times.Add($t) }
        $cloud = @{ sessions = @(@{ id = Get-TestHash 'cse_g1'; times = $times; skills = [Collections.Generic.SortedSet[string]]::new(); surface = 'remote_projects' },
                @{ id = Get-TestHash 'cse_other'; times = $times; skills = [Collections.Generic.SortedSet[string]]::new(); surface = 'remote_projects' }); routines = @() }
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud $cloud -Roots @() -Complete $true -Now $script:Now
        $mine = $doc.cloud | Where-Object { $_[3] -eq (Get-TestHash 'cse_g1') }
        $mine[5] | Should -Be ($script:End + 1800)
        ($doc.cloud | Where-Object { $_[3] -eq (Get-TestHash 'cse_other') })[5] | Should -Be $null
        $parts = Split-TimelineDocument $doc
        ($parts['timeline-2026-10-03.json'].cloud | Where-Object { $_[3] -eq (Get-TestHash 'cse_g1') })[5] | Should -Be ($script:Start - 86400)
        ($parts['timeline-2026-10-04.json'].cloud | Where-Object { $_[3] -eq (Get-TestHash 'cse_g1') })[5] | Should -Be ($script:End + 1800)
    }
    It 'keeps a session only a segment names when old rows leave, and drops it with its segments by age' {
        $st = New-TimelineState
        $st.rows["$((ConvertTo-Epoch '2026-08-01T10:00:00Z'))|old||claude-opus-5-5|high|0"] = @{ n = 1; k = @(1, 1, 1, 1, 1); tools = @{}; skills = @() }
        $st.sessions['old'] = @{ title = 'Old'; prs = @() }
        Update-Gaps $st (New-Listed)
        Remove-OldTimelineData $st $script:Now -ArchiveDir (New-Dir)
        $st.sessions.Contains('old') | Should -Be $false
        $st.sessions.Contains('cse_g1') | Should -Be $true
        Remove-OldTimelineData $st $script:Now.AddDays(50) -ArchiveDir (New-Dir)
        $st.gaps.Count | Should -Be 0
    }
    It 'updates the differences on a run that ends early too' {
        $fetch = {
            param($Path)
            if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_g1'; created_at = '2026-10-04T09:00:00Z'; last_event_at = '2026-10-04T11:00:00Z'
                                external_metadata = @{ last_served_model = 'claude-opus-5-5'; usage = @{ input_tokens = 1; cache_write_tokens = 2; cache_read_tokens = 3; output_tokens = 4 } } }) } } }
            @{ status = 200; body = @{ data = @() } }
        }
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7 -BudgetSeconds 0 | Should -Be $false
        $st.cloud_pending | Should -Be 1
        ($st.gaps['cse_g1'].segs[0][2..5] -join ',') | Should -Be '1,2,3,4'
    }
}

Describe 'A session that has compacted' {
    BeforeAll {
        # teleport-events holds only what came after the compaction; events holds it all, in the SDK's snake_case shape.
        function New-CompactedFetch($Asked, [int]$TeleportPages = 1) {
            $tele = { param($request) @{ created_at = '2026-10-04T10:30:00Z'; payload = @{ type = 'assistant'; requestId = $request; effort = 'high'; timestamp = '2026-10-04T10:30:00Z'
                        message = @{ id = "msg_$request"; model = 'claude-opus-5-5'; usage = @{ input_tokens = 5; output_tokens = 40; cache_read_input_tokens = 100 }; content = @(@{ type = 'tool_use'; name = 'Bash' }) } } } }
            $hist = { param($request, $agent, $at) $p = @{ type = 'assistant'; request_id = $request; timestamp = $at; uuid = [guid]::NewGuid().ToString()
                    message = @{ id = "msg_$request"; model = 'claude-opus-5-5'; usage = @{ input_tokens = 5; output_tokens = 40; cache_read_input_tokens = 100 }; content = @(@{ type = 'tool_use'; name = 'Bash' }) } }
                if ($agent) { $p.agent_id = $agent; $p.subagent_type = 'Explore'; $p.parent_tool_use_id = 'toolu_1' }
                @{ created_at = $at; event_type = 'assistant'; payload = $p } }
            $prompt = @{ created_at = '2026-10-04T08:00:00Z'; payload = @{ type = 'user'; timestamp = '2026-10-04T08:00:00Z'
                    message = @{ role = 'user'; content = "Project: `"Sample project`" (id: chan_0123abc)`nDo the sample task." } } }
            {
                param($Path)
                $Asked.Add($Path)
                if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @(@{ id = 'cse_long'; last_event_at = '2026-10-04T11:00:00Z' }) } } }
                if ($Path -like '*/events?*') {
                    if ($Path -like '*cursor=h2*') { return @{ status = 200; body = @{ data = @((& $hist 'req_after' $null '2026-10-04T10:30:00Z')) }; resume_cursor = 'x' } }
                    return @{ status = 200; body = @{ data = @($prompt, (& $hist 'req_before' $null '2026-10-04T09:00:00Z'), (& $hist 'req_sub_before' 'a1b2c3' '2026-10-04T09:10:00Z')); next_cursor = 'h2' } }
                }
                if ($Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
                if ($Path -like '*cursor=new*') { return @{ status = 200; body = @{ data = @((& $tele 'req_new')) } } }
                if ($Path -like '*cursor=t*') {
                    $n = [int]($Path -replace '.*cursor=t', '')
                    $body = @{ data = @((& $tele "req_after$n")) }
                    if ($n -lt $TeleportPages) { $body.next_cursor = "t$($n + 1)" }
                    return @{ status = 200; body = $body }
                }
                $body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; is_compaction = $true; payload = @{ type = 'system'; subtype = 'compact_boundary' } }, (& $tele 'req_after')) }
                if ($TeleportPages -gt 1) { $body.next_cursor = 't2' }
                @{ status = 200; body = $body }
            }.GetNewClosure()
        }
        function Read-CloudSession($State, $Record, $Fetch, [int]$MaxPages = 20) {
            InModuleScope Timeline -Parameters @{ st = $State; rec = $Record; f = $Fetch; m = $MaxPages } {
                param($st, $rec, $f, $m) Update-FromCloudSession -State $st -Session @{ id = 'cse_long'; at = 1 } -Record $rec -Fetch $f -MaxPages $m }
        }
    }
    It 'counts the turns from before the compaction on a first read, each once' {
        $asked = [Collections.Generic.List[string]]::new()
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch (New-CompactedFetch $asked) -Now $script:Now -Days 7 | Should -Be $true
        (@($st.seen.Keys | Sort-Object) -join ',') | Should -Be 'req_after,req_before,req_sub_before'
        $st.rows.Count | Should -Be 3
        # The request teleport-events had keeps its effort and is not counted again from the history.
        $after = $st.rows[$st.seen['req_after'].k]
        $after.n | Should -Be 1
        $after.tools['Bash'] | Should -Be 1
        $st.seen['req_after'].k.Split('|')[4] | Should -Be 'high'
        # A subagent's request is filed under its agent, typed from the history.
        $st.seen['req_sub_before'].k.Split('|')[2] | Should -Be 'a1b2c3'
        $st.agents['a1b2c3'].type | Should -Be 'Explore'
        # The first prompt names the project.
        $st.sessions['cse_long'].project | Should -Be 'Sample project'
        @($asked | Where-Object { $_ -like '*/events?*' }).Count | Should -Be 2
        $st.cloud['cse_long'].history | Should -Be $false
    }
    It 'reads on from the saved cursor with teleport-events only, counting nothing twice' {
        $asked = [Collections.Generic.List[string]]::new()
        $st = New-TimelineState
        $null = Update-TimelineCloud -State $st -Fetch (New-CompactedFetch $asked) -Now $script:Now -Days 7
        $record = $st.cloud['cse_long']
        $record.cursor = 'new'
        $before = $asked.Count
        $tokens = ($st.rows.Values | ForEach-Object { $_.k[4] } | Measure-Object -Sum).Sum
        foreach ($n in 1..2) { Read-CloudSession $st $record (New-CompactedFetch $asked) | Should -Be 200 }
        $later = @($asked | Select-Object -Skip $before)
        @($later | Where-Object { $_ -like '*/events?*' }).Count | Should -Be 0
        @($later | Where-Object { $_ -like '*teleport-events*cursor=new*' }).Count | Should -Be 2
        $st.seen.Contains('req_new') | Should -Be $true
        # One call more, and its tokens once, though its page was read twice.
        ($st.rows.Values | ForEach-Object { $_.n } | Measure-Object -Sum).Sum | Should -Be 4
        ($st.rows.Values | ForEach-Object { $_.k[4] } | Measure-Object -Sum).Sum | Should -Be ($tokens + 40)
    }
    It 'reads the history again after a 400 drops the cursor' {
        $asked = [Collections.Generic.List[string]]::new()
        $inner = New-CompactedFetch $asked
        $fetch = { param($Path) if ($Path -like '*cursor=stale*') { $asked.Add($Path); return @{ status = 400 } }; & $inner $Path }.GetNewClosure()
        $st = New-TimelineState
        $record = @{ id = '1'; first = $false; cursor = 'stale'; sub_cursor = $null; at = 0 }
        Read-CloudSession $st $record $fetch | Should -Be 200
        $st.seen.Contains('req_before') | Should -Be $true
        $record.history | Should -Be $false
    }
    It 'waits to read the history until teleport-events is read to its end' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = New-CompactedFetch $asked 3
        $st = New-TimelineState
        $record = @{ id = '1'; first = $false; cursor = $null; sub_cursor = $null; at = 0 }
        Read-CloudSession $st $record $fetch 2 | Should -Be 206
        @($asked | Where-Object { $_ -like '*/events?*' }).Count | Should -Be 0
        $record.history | Should -Be $true
        Read-CloudSession $st $record $fetch 2 | Should -Be 200
        (@($st.seen.Keys | Sort-Object) -join ',') | Should -Be 'req_after,req_after2,req_after3,req_before,req_sub_before'
        $record.history | Should -Be $false
    }
    It 'is owed again after a context rebuild' {
        $st = New-TimelineState
        $st.Remove('ctx_rebuild')
        $st.rows['x'] = @{ n = 1; k = @(0, 0, 0, 0, 1) }
        $st.cloud = @{ cse_long = @{ id = '1'; cursor = 'c'; sub_cursor = 'd'; at = 5; first = $true; history = $false; hist_cursor = 'h' } }
        Start-ContextRebuild $st
        $st.cloud['cse_long'].Contains('hist_cursor') | Should -Be $false
        $st.cloud['cse_long'].cursor | Should -BeNullOrEmpty
    }
    It 'starts the history over when its saved cursor is refused, and counts nothing twice' {
        $asked = [Collections.Generic.List[string]]::new()
        $inner = New-CompactedFetch $asked
        $fetch = { param($Path) if ($Path -like '*/events?*cursor=hstale*') { $asked.Add($Path); return @{ status = 400 } }; & $inner $Path }.GetNewClosure()
        $st = New-TimelineState
        $st.seen['req_before'] = @{ k = 'x' }
        $record = @{ id = '1'; first = $true; cursor = 'new'; sub_cursor = $null; at = 0; history = $true; hist_cursor = 'hstale' }
        Read-CloudSession $st $record $fetch | Should -Be 200
        # The stale cursor once, then the history from its start: the request already counted is not counted again.
        @($asked | Where-Object { $_ -like '*/events?*cursor=hstale*' }).Count | Should -Be 1
        @($asked | Where-Object { $_ -like '*/events?limit=1000' }).Count | Should -Be 1
        $st.seen['req_before'].k | Should -Be 'x'
        $st.seen.Contains('req_sub_before') | Should -Be $true
        $record.history | Should -Be $false
        $record.hist_cursor | Should -BeNullOrEmpty
    }
    It 'stops waiting on a history that keeps failing, so the session is not left pending' {
        $asked = [Collections.Generic.List[string]]::new()
        $inner = New-CompactedFetch $asked
        $fetch = { param($Path) if ($Path -like '*/events?*') { $asked.Add($Path); return @{ status = 503 } }; & $inner $Path }.GetNewClosure()
        $st = New-TimelineState
        $record = @{ id = '1'; first = $true; cursor = 'new'; sub_cursor = $null; at = 0; history = $true }
        Read-CloudSession $st $record $fetch | Should -Be 503
        Read-CloudSession $st $record $fetch | Should -Be 503
        Read-CloudSession $st $record $fetch | Should -Be 200
        $record.history | Should -Be $false
        @($asked | Where-Object { $_ -like '*/events?*' }).Count | Should -Be 3
    }
    It 'counts a request whose rows a page break splits once, across runs' {
        $row = { param($request, $tool) @{ created_at = '2026-10-04T09:00:00Z'; payload = @{ type = 'assistant'; request_id = $request; timestamp = '2026-10-04T09:00:00Z'; uuid = [guid]::NewGuid().ToString()
                    message = @{ id = "msg_$request"; model = 'claude-opus-5-5'; usage = @{ input_tokens = 5; output_tokens = 40; cache_read_input_tokens = 100 }; content = @(@{ type = 'tool_use'; name = $tool }) } } } }
        $fetch = {
            param($Path)
            if ($Path -like '*cursor=p2*') { return @{ status = 200; body = @{ data = @((& $row 'req_split' 'Read')) } } }
            @{ status = 200; body = @{ data = @((& $row 'req_one' 'Grep'), (& $row 'req_split' 'Bash')); next_cursor = 'p2' } }
        }.GetNewClosure()
        $st = New-TimelineState
        $record = @{ id = '1'; first = $true; cursor = 'c'; sub_cursor = $null; at = 0; history = $true }
        $read = { param($s, $r, $f) InModuleScope Timeline -Parameters @{ st = $s; rec = $r; f = $f } { param($st, $rec, $f) Update-FromCloudHistory -State $st -Id 'cse_long' -Record $rec -Fetch $f -MaxPages 1 } }
        & $read $st $record $fetch | Should -Be 206
        $record.hist_cursor | Should -Be 'p2'
        & $read $st $record $fetch | Should -Be 200
        $split = $st.rows[$st.seen['req_split'].k]
        $split.tools['Bash'] | Should -Be 1
        $split.tools['Read'] | Should -Be 1
        $record.hist_tail | Should -BeNullOrEmpty
    }
    It 'counts each tool call once however often a log is read, and a new one in a request already read' {
        $calls = [Collections.Generic.List[object]]::new()
        $calls.Add(@{ type = 'tool_use'; id = 'toolu_01AAAAAAAAAAAAAAAAAAAAb1'; name = 'Bash' })
        $calls.Add(@{ type = 'tool_use'; id = 'toolu_01AAAAAAAAAAAAAAAAAAAAB1'; name = 'Bash' })
        $fetch = {
            param($Path)
            if ($Path -like '*/events?*' -or $Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
            # One page and no next_cursor, so no cursor is saved and the next read starts over.
            @{ status = 200; body = @{ data = @(foreach ($c in $calls) { @{ created_at = '2026-10-04T10:30:00Z'; payload = @{ type = 'assistant'; requestId = 'req_1'; timestamp = '2026-10-04T10:30:00Z'
                                message = @{ id = 'msg_1'; model = 'claude-opus-5-5'; usage = @{ input_tokens = 5; output_tokens = 40 }; content = @($c) } } } }) } }
        }.GetNewClosure()
        $st = New-TimelineState
        $record = @{ id = '1'; first = $true; cursor = $null; sub_cursor = $null; at = 0 }
        Read-CloudSession $st $record $fetch | Should -Be 200
        # Kept through the state file.
        $path = Join-Path (New-Dir) 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
        $calls.Add(@{ type = 'tool_use'; id = 'toolu_01AAAAAAAAAAAAAAAAAAAAc2'; name = 'Read' })
        1..3 | ForEach-Object { Read-CloudSession $st $record $fetch | Should -Be 200 }
        $tools = $st.rows[$st.seen['req_1'].k].tools
        $tools['Bash'] | Should -Be 2
        $tools['Read'] | Should -Be 1
        # One on record from before ids were kept is left as it is.
        $st.seen['req_1'].Remove('t')
        Read-CloudSession $st $record $fetch | Should -Be 200
        $st.rows[$st.seen['req_1'].k].tools['Bash'] | Should -Be 2
    }
    It 'skips history older than what the state keeps, and learns the names the log had before its compaction' {
        $fetch = {
            param($Path)
            $old = @{ created_at = '2026-08-01T09:00:00Z'; payload = @{ type = 'assistant'; request_id = 'req_old'; timestamp = '2026-08-01T09:00:00Z'; session_id = 'log-before'
                    message = @{ id = 'msg_old'; model = 'claude-opus-5-5'; usage = @{ output_tokens = 40 }; content = @() } } }
            $new = @{ created_at = '2026-10-04T09:00:00Z'; payload = @{ type = 'assistant'; request_id = 'req_kept'; timestamp = '2026-10-04T09:00:00Z'; session_id = 'log-after'
                    message = @{ id = 'msg_kept'; model = 'claude-opus-5-5'; usage = @{ output_tokens = 40 }; content = @() } } }
            @{ status = 200; body = @{ data = @($old, $new) } }
        }
        $st = New-TimelineState
        $st.cloud = @{ cse_long = @{ id = '1'; first = $true; cursor = 'c'; sub_cursor = $null; at = 5; history = $true } }
        $cut = (ConvertTo-Epoch '2026-09-01T00:00:00Z')
        InModuleScope Timeline -Parameters @{ st = $st; f = $fetch; c = $cut } { param($st, $f, $c) Update-FromCloudHistory -State $st -Id 'cse_long' -Record $st.cloud['cse_long'] -Fetch $f -Cut $c } | Should -Be 200
        $st.seen.Contains('req_old') | Should -Be $false
        $st.seen.Contains('req_kept') | Should -Be $true
        $map = Get-CloudAliases $st
        $map[(Get-TestHash 'log-before').ToLowerInvariant()] | Should -Be 'cse_long'
        $map[(Get-TestHash 'log-after').ToLowerInvariant()] | Should -Be 'cse_long'
    }
    It 'reads the history of a session read before histories were, once, without reading its log again' {
        $asked = [Collections.Generic.List[string]]::new()
        $st = New-TimelineState
        $st['cloud'] = @{ cse_long = @{ id = '1'; first = $true; cursor = 'new'; sub_cursor = $null; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); facts = 3; named = $true; guided = $true } }
        $st.seen['req_after'] = @{ k = 'x' }
        $null = Update-TimelineCloud -State $st -Fetch (New-CompactedFetch $asked) -Now $script:Now -Days 7
        (@($st.seen.Keys | Sort-Object) -join ',') | Should -Be 'req_after,req_before,req_sub_before'
        $st.seen['req_after'].k | Should -Be 'x'
        $st.cloud['cse_long'].history | Should -Be $false
        @($asked | Where-Object { $_ -like '*teleport*' }).Count | Should -Be 0
        $before = $asked.Count
        $null = Update-TimelineCloud -State $st -Fetch (New-CompactedFetch $asked) -Now $script:Now -Days 7
        @($asked | Select-Object -Skip $before | Where-Object { $_ -like '*/events?*' }).Count | Should -Be 0
    }
}

Describe 'Keeping up' {
    BeforeAll {
        # Twenty sessions, each with one call in its main stream and none in its subagents'.
        function New-ManyFetch($Asked, [int]$Count = 20) {
            $list = @(1..$Count | ForEach-Object { @{ id = "cse_m$_"; last_event_at = '2026-10-04T11:00:00Z' } })
            {
                param($Path)
                $Asked.Add($Path)
                if ($Path -like 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = $list } } }
                if ($Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
                $id = ($Path -split '/')[3]
                @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'assistant'; requestId = "req_$id"; message = @{ model = 'claude-opus-5-5'; usage = @{ output_tokens = 7 } } } }) } }
            }.GetNewClosure()
        }
    }
    It 'asks for several sessions'' first pages at once and reads the same as one at a time' {
        $one = [Collections.Generic.List[string]]::new(); $plain = New-TimelineState
        Update-TimelineCloud -State $plain -Fetch (New-ManyFetch $one) -Now $script:Now -Days 7 | Should -Be $true
        $asked = [Collections.Generic.List[string]]::new(); $batches = [Collections.Generic.List[int]]::new()
        $fetch = New-ManyFetch $asked
        $many = { param([string[]]$Paths) $batches.Add($Paths.Count); foreach ($p in $Paths) { & $fetch $p } }.GetNewClosure()
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch $fetch -FetchMany $many -Now $script:Now -Days 7 -Batch 8 | Should -Be $true
        # The four session lists side by side, then twenty sessions, two streams and the first page of the history
        # each, eight sessions at a time.
        ($batches -join ',') | Should -Be '4,24,24,12'
        # Every page was asked for once, and none of them one by one.
        @($asked | Where-Object { $_ -like '*teleport-events*' }).Count | Should -Be 40
        @($asked | Where-Object { $_ -like '*teleport-events*' } | Group-Object | Where-Object Count -GT 1).Count | Should -Be 0
        $st.rows.Count | Should -Be 20
        (@($st.rows.Keys | Sort-Object) -join ' ') | Should -Be (@($plain.rows.Keys | Sort-Object) -join ' ')
        $st.cloud_pending | Should -Be 0
    }
    It 'leaves a session whose request failed for a later run, and says how many are unread' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = New-ManyFetch $asked 3
        $many = { param([string[]]$Paths) foreach ($p in $Paths) { if ($p -like '*cse_m2/*') { @{ status = 0; body = $null } } else { & $fetch $p } } }.GetNewClosure()
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch $fetch -FetchMany $many -Now $script:Now -Days 7 | Should -Be $false
        $st.cloud_pending | Should -Be 1
        $st.cloud['cse_m2'].at | Should -Be 0
        $st.rows.Count | Should -Be 2
        # The next run reads it.
        Update-TimelineCloud -State $st -Fetch $fetch -FetchMany ({ param([string[]]$Paths) foreach ($p in $Paths) { & $fetch $p } }.GetNewClosure()) -Now $script:Now -Days 7 | Should -Be $true
        $st.rows.Count | Should -Be 3
        $st.cloud_pending | Should -Be 0
    }
    It 'falls back to one request at a time when the answers do not match the questions' {
        $asked = [Collections.Generic.List[string]]::new()
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch (New-ManyFetch $asked 3) -FetchMany { param([string[]]$Paths) $null = $Paths; @{ status = 200; body = @{ data = @() } } } -Now $script:Now -Days 7 | Should -Be $true
        $st.rows.Count | Should -Be 3
    }
    # A list of one query kept in pages of two, newest activity first; each entry is an id and how many minutes before
    # $script:Now it was last active. A page's cursor is where the next one starts.
    It 'lists every session now and then, and in between asks only for what moved since' {
        $asked = [Collections.Generic.List[string]]::new()
        $live = [Collections.Generic.List[object]]::new()
        foreach ($i in 1..9) { $live.Add(@{ id = "cse_s$i"; last_event_at = $script:Now.AddHours(-$i).ToString('o') }) }
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -notlike 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            if ($Path -like '*tags=*' -or $Path -like '*only_trigger*') { return @{ status = 200; body = @{ data = @() } } }
            $from = if ($Path -match 'cursor=(\d+)') { [int]$Matches[1] } else { 0 }
            $all = @($live | Sort-Object { [datetimeoffset]$_.last_event_at } -Descending)
            $body = @{ data = @($all | Select-Object -Skip $from -First 2) }
            if ($from + 2 -lt $all.Count) { $body.next_cursor = "$($from + 2)" }
            @{ status = 200; body = $body }
        }.GetNewClosure()
        $lists = { @($asked | Where-Object { $_ -like 'v1/code/sessions[?]*' }).Count }
        $st = New-TimelineState
        Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7 | Should -Be $true
        # Five pages of the plain query, and one of each of the three others.
        (& $lists) | Should -Be 8
        $st.cloud_list.ids.Count | Should -Be 9
        # One old session moved and one is new: both are on the first page, and the second page holds nothing recent.
        $asked.Clear()
        $live[8].last_event_at = $script:Now.AddMinutes(3).ToString('o')
        $live.Add(@{ id = 'cse_new'; last_event_at = $script:Now.AddMinutes(4).ToString('o') })
        Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now.AddMinutes(5) -Days 7 -ListAll $false | Should -Be $true
        (& $lists) | Should -Be 5
        (@($asked | Where-Object { $_ -match '/(cse_\w+)/teleport' } | ForEach-Object { ($_ -split '/')[3] } | Sort-Object -Unique) -join ',') | Should -Be 'cse_new,cse_s9'
        # A ledger run the last full list named is still known as listed, so it is not asked about by itself.
        $asked.Clear()
        $runs = @(@{ id = 'cse_s5'; start = $script:Now.ToUnixTimeSeconds() }, @{ id = 'cse_other'; start = $script:Now.ToUnixTimeSeconds() })
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now.AddMinutes(10) -Days 7 -ListAll $false -Runs $runs
        $asked.Contains('v1/code/sessions/cse_s5') | Should -Be $false
        $asked.Contains('v1/code/sessions/cse_other') | Should -Be $true
        # A run that left something unread lists everything the next time, whatever it was told.
        $st.cloud_pending = 1; $asked.Clear()
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now.AddMinutes(15) -Days 7 -ListAll $false
        (& $lists) | Should -Be 8
    }
    It 'reaches as far back after a pause as the last list, and leaves a failed list off the record' {
        $st = New-TimelineState
        $st['cloud_list'] = @{ full = $script:Now.AddHours(-5).ToUnixTimeSeconds(); at = $script:Now.AddHours(-3).ToUnixTimeSeconds(); ids = @() }
        $items = @(@{ id = 'cse_a'; last_event_at = $script:Now.AddMinutes(-170).ToString('o') }, @{ id = 'cse_b'; last_event_at = $script:Now.AddHours(-4).ToString('o') })
        $fetch = { param($Path) if ($Path -like 'v1/code/sessions[?]*') { @{ status = 200; body = @{ data = $items } } } else { @{ status = 200; body = @{ data = @() } } } }.GetNewClosure()
        $null = Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7 -ListAll $false
        (@($st.cloud.Keys) -join ',') | Should -Be 'cse_a'
        $st.cloud_list.at | Should -Be $script:Now.ToUnixTimeSeconds()
        { Update-TimelineCloud -State $st -Fetch { param($Path) $null = $Path; @{ status = 503 } } -Now $script:Now.AddMinutes(5) -Days 7 -ListAll $false } | Should -Throw 'timeline: cloud session list failed (HTTP 503)'
        $st.cloud_list.at | Should -Be $script:Now.ToUnixTimeSeconds()
    }
    It 'says so when the session list is cut short, and does not call the run complete' {
        # Every page holds a session active just now and names another page: the list never ends (100 pages are read).
        $page = @{ n = 0 }
        $fetch = {
            param($Path)
            if ($Path -notlike 'v1/code/sessions[?]*') { return @{ status = 200; body = @{ data = @() } } }
            $page.n++
            @{ status = 200; body = @{ data = @(@{ id = "cse_p$($page.n)"; last_event_at = '2026-10-04T11:00:00Z' }); next_cursor = "c$($page.n)" } }
        }.GetNewClosure()
        $list = & (Get-Module Timeline) { Get-CloudSessionList -Fetch $args[0] -Since $args[1] -MaxPages 3 } $fetch $script:Now.AddDays(-7).ToUnixTimeSeconds()
        $list.capped | Should -Be $true
        $list.sessions.Count | Should -Be 12
        $st = New-TimelineState
        $out = @(Update-TimelineCloud -State $st -Fetch $fetch -Now $script:Now -Days 7 3>&1)
        $out[-1] | Should -Be $false
        $st.cloud_pending | Should -Be 0
        (@($out | Where-Object { $_ -is [Management.Automation.WarningRecord] } | ForEach-Object { "$_" }) -join ';') | Should -Be 'timeline: the cloud session list was cut short; older sessions were not checked'
        # Not on record as a list, so the next run lists all again.
        $st.Contains('cloud_list') | Should -Be $false
    }
    It 'counts the transcripts still unread when the time runs out, and none when all are read' {
        $dir = New-Dir; Write-Lines (Join-Path $dir 'a.jsonl') (New-Call); Write-Lines (Join-Path $dir 'b.jsonl') (New-Call -Request 'req_2')
        $roots = @(@{ name = 'windows'; path = $dir; ok = $true })
        $st = New-TimelineState
        Update-TimelineTranscripts -State $st -Roots $roots -Now $script:Now -Days 7 -BudgetSeconds 0 | Should -Be $false
        $st.files_pending | Should -Be 2
        Update-TimelineTranscripts -State $st -Roots $roots -Now $script:Now -Days 7 | Should -Be $true
        $st.files_pending | Should -Be 0
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        $doc.pending_files | Should -Be 0
        $doc.pending_cloud | Should -Be 0
    }
    It 'puts both counts in the index, and sends the index again when they change' {
        $st = New-TimelineState
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
        $doc = [ordered]@{ generated_at = '2026-10-04T12:00:00Z'; from = 0; complete = $false; roots = @(); pending_cloud = 3; pending_files = 2; rows = @(); meter = @(); cloud = @(); routines = @(); gaps = @(); sessions = @(); agents = @(); models = @(); efforts = @() }
        Send-Timeline -State $st -Doc $doc -Key ('A' * 43) -GistId 'abc' -Publish $publish | Should -Be $true
        $st.last_publish = '2026-10-04T12:00:00Z'
        # Nothing changed within the hour: not sent.
        $doc.generated_at = '2026-10-04T12:05:00Z'
        Send-Timeline -State $st -Doc $doc -Key ('A' * 43) -GistId 'abc' -Publish $publish | Should -Be $false
        # One fewer unread: sent, though no day changed.
        $doc.pending_cloud = 2
        Send-Timeline -State $st -Doc $doc -Key ('A' * 43) -GistId 'abc' -Publish $publish | Should -Be $true
        $sent.Count | Should -Be 2
        (@($sent[1].Keys) -join ',') | Should -Be 'timeline.json'
    }
}

Describe 'Claude Duet credit' {
    BeforeAll {
        # One Duet session with a $100 call (25M tokens of Opus output is $500; 5M is $100) at each given time.
        function New-DuetState([string[]]$Times, [long]$Output = 5000000) {
            $st = New-TimelineState
            $st.sessions['cse_d'] = @{ title = 'Sample Duet work'; title_rank = 4; root = 'cloud'; kind = 'Claude Duet'; prs = @(); repo = $null; remote = $false }
            foreach ($time in $Times) {
                $t = ([datetimeoffset]$time).ToUnixTimeSeconds()
                $st.rows["$t|cse_d||claude-opus-5-5|high"] = @{ n = 1; k = @(0, 0, 0, 0, $Output); tools = @{}; skills = @() }
            }
            $st
        }
        function Get-DuetDoc($State, $Credit, [string]$Now) {
            ConvertTo-TimelineDocument -State $State -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now ([datetimeoffset]$Now) -Days 60 -DuetCredit $Credit
        }
        function Get-Marks($Doc) { (@($Doc.rows | Sort-Object { $_[0] } | ForEach-Object { if ($_.Count -gt 19) { [Math]::Round($_[19], 2) } else { '-' } }) -join ',') }
        $script:Credit = Get-DuetCredit ([pscustomobject]@{ duetCredit = [pscustomobject]@{} })
    }
    It 'is off unless configured, and takes its dates and amount from the config' {
        (Get-DuetCredit ([pscustomobject]@{})) | Should -Be $null
        $script:Credit.start | Should -Be ([datetimeoffset]'2026-11-24T05:00:00Z').ToUnixTimeSeconds()
        $script:Credit.reset | Should -Be ([datetimeoffset]'2026-11-30T17:00:00Z').ToUnixTimeSeconds()
        $script:Credit.until | Should -Be ([datetimeoffset]'2027-01-09T08:00:00Z').ToUnixTimeSeconds()
        $script:Credit.hide_after | Should -Be ([datetimeoffset]'2027-01-01T05:00:00Z').ToUnixTimeSeconds()
        $script:Credit.weekly_usd | Should -Be 500
        $set = Get-DuetCredit ('{"duetCredit":{"start":"2026-11-23T12:00:00-05:00","weeklyUsd":250}}' | ConvertFrom-Json)
        $set.start | Should -Be ([datetimeoffset]'2026-11-23T17:00:00Z').ToUnixTimeSeconds()
        $set.weekly_usd | Should -Be 250
        (Get-DuetCredit ('{"duetCredit":{"start":"2026-11-30T12:00:00"}}' | ConvertFrom-Json) -WarningAction SilentlyContinue) | Should -Be $null
        (Get-DuetCredit ('{"duetCredit":{"weeklyUsd":0}}' | ConvertFrom-Json) -WarningAction SilentlyContinue) | Should -Be $null
    }
    It 'prices tokens at list prices, a model the table lacks like its family' {
        $w = Get-TimelineWeights
        (Get-ListCost -Weights $w -Model 'claude-opus-5-5' -Tokens @(1000000, 1000000, 1000000, 1000000, 1000000)) | Should -Be 37.2
        (Get-ListCost -Weights $w -Model 'claude-opus-9[1m]' -Tokens @(0, 0, 0, 0, 1000000)) | Should -Be 20
        (Get-ListCost -Weights $w -Model 'other-model' -Tokens @(1, 1, 1, 1, 1)) | Should -Be $null
    }
    It 'marks nothing before the start or from the end, and each week up to its amount' {
        $st = New-DuetState '2026-11-24T04:55:00Z', '2026-11-24T05:00:00Z', '2027-01-09T07:55:00Z', '2027-01-09T08:00:00Z'
        Get-Marks (Get-DuetDoc $st $script:Credit '2027-01-10T00:00:00Z') | Should -Be '-,100,100,-'
        $st = New-DuetState '2026-12-01T10:00:00Z', '2026-12-01T11:00:00Z', '2026-12-02T10:00:00Z', '2026-12-07T17:00:00Z' -Output 15000000
        Get-Marks (Get-DuetDoc $st $script:Credit '2026-12-08T00:00:00Z') | Should -Be '300,300,-,300'
    }
    It 'fills the partial first week from the start, and starts afresh at the Monday noon reset' {
        $st = New-DuetState '2026-11-23T18:00:00Z', '2026-11-25T10:00:00Z', '2026-11-30T16:55:00Z', '2026-11-30T17:00:00Z' -Output 25000000
        Get-Marks (Get-DuetDoc $st $script:Credit '2026-12-02T00:00:00Z') | Should -Be '-,500,-,500'
        $sum = Get-DuetCreditSummary (Get-DuetDoc $st $script:Credit '2026-11-26T00:00:00Z') ([datetimeoffset]'2026-11-26T00:00:00Z')
        $sum.week_start | Should -Be '2026-11-23T17:00:00Z'
        $sum.week_end | Should -Be '2026-11-30T17:00:00Z'
    }
    It 'keeps marking past weeks after the hide date, and leaves the document alone when off' {
        $st = New-DuetState '2026-12-01T10:00:00Z'
        $doc = Get-DuetDoc $st $script:Credit '2027-01-05T00:00:00Z'
        Get-Marks $doc | Should -Be '100'
        $doc.duet_credit.weekly_usd | Should -Be 500
        $part = (Split-TimelineDocument $doc)['timeline-2026-12-01.json']
        $part.rows[0][19] | Should -Be 100
        $off = Get-DuetDoc $st $null '2026-12-02T00:00:00Z'
        $off.rows[0].Count | Should -Be 19
        $off.Contains('duet_credit') | Should -Be $false
    }
    It 'counts what has left the window toward its week, so a mark does not move as days drop off' {
        $st = New-DuetState '2026-12-04T18:00:00Z', '2026-12-07T10:00:00Z' -Output 25000000
        Get-Marks (Get-DuetDoc $st $script:Credit '2026-12-08T00:00:00Z') | Should -Be '500,-'
        $late = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now ([datetimeoffset]'2026-12-28T00:00:00Z') -Days 21 -DuetCredit $script:Credit
        $late.rows.Count | Should -Be 1
        Get-Marks $late | Should -Be '-'
    }
    It 'sends the credit in the index of the published files' {
        $doc = Get-DuetDoc (New-DuetState '2026-12-01T10:00:00Z') $script:Credit '2026-12-02T00:00:00Z'
        $sent = @{}
        $key = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
        $null = Send-Timeline -State (New-TimelineState) -Doc $doc -Key $key -GistId 'sample' -Publish { param($id, $files) foreach ($n in $files.Keys) { $sent[$n] = $files[$n] } }
        $env = $sent['timeline.json'] | ConvertFrom-Json
        $b64 = { param([string]$s) [Convert]::FromBase64String($s.Replace('-', '+').Replace('_', '/').PadRight($s.Length + (4 - $s.Length % 4) % 4, '=')) }
        $ct = & $b64 $env.ct; $plain = [byte[]]::new($ct.Length - 16)
        $aes = [Security.Cryptography.AesGcm]::new((& $b64 $key), 16)
        $aes.Decrypt((& $b64 $env.iv), [byte[]]$ct[0..($ct.Length - 17)], [byte[]]$ct[($ct.Length - 16)..($ct.Length - 1)], $plain)
        $zip = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new($plain), [IO.Compression.CompressionMode]::Decompress)
        $index = [IO.StreamReader]::new($zip).ReadToEnd() | ConvertFrom-Json
        $index.duet_credit.weekly_usd | Should -Be 500
    }
    It 'marks and totals what the service counted beyond the log' {
        $st = New-DuetState '2026-12-01T10:00:00Z'
        $t = ([datetimeoffset]'2026-12-01T11:00:00Z').ToUnixTimeSeconds()
        $st['gaps'] = @{ cse_d = @{ at = $t; model = 'claude-opus-5-5'; segs = @(, @(($t - 60), $t, 0, 0, 0, 1000000)) } }
        $doc = Get-DuetDoc $st $script:Credit '2026-12-02T00:00:00Z'
        $doc.gaps[0][8] | Should -Be 20
        $sum = Get-DuetCreditSummary $doc ([datetimeoffset]'2026-12-02T00:00:00Z')
        $sum.spent_usd | Should -Be 120
        $sum.week_start | Should -Be '2026-11-30T17:00:00Z'
        $sum.week_end | Should -Be '2026-12-07T17:00:00Z'
        (Get-DuetCreditSummary $doc ([datetimeoffset]'2027-01-09T08:00:00Z')) | Should -Be $null
    }
    It 'reads Duet''s own figure from the config and the saved file, inside the credit period only' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        $path = Join-Path $dir 'duet-readings.json'
        '[[1796486400,10.5],[1700000000,1]]' | Set-Content $path
        $given = '{"readings":[{"at":"2026-12-05T11:00:00-05:00","leftUsd":177.09},{"at":"2026-12-05T10:00:00-05:00","usedUsd":300},{"at":"2026-12-05T12:00:00","usedUsd":1},{"at":"2026-12-05T12:00:00Z","usedUsd":600}]}' | ConvertFrom-Json
        $r = @(Get-DuetReadings $script:Credit $given $path 3>$null)
        (@($r | ForEach-Object { "$($_[0])=$([Math]::Round($_[1], 2))" }) -join ',') | Should -Be '1796482800=300,1796486400=322.91'
        @(Get-DuetReadings $script:Credit $null (Join-Path $dir 'none.json')).Count | Should -Be 0
    }
    It 'calibrates each week by Duet''s own figure and fills it up to its amount over the ratio' {
        # $100 each; at 11:30 Duet says $250 used where the estimate has $200, so a ratio of 1.25 and $400 at list prices.
        $st = New-DuetState '2026-12-01T10:00:00Z', '2026-12-01T11:00:00Z', '2026-12-01T12:00:00Z', '2026-12-01T13:00:00Z', '2026-12-01T14:00:00Z'
        foreach ($time in '2026-12-08T10:00:00Z', '2026-12-08T11:00:00Z', '2026-12-08T12:00:00Z') { $st.rows["$(([datetimeoffset]$time).ToUnixTimeSeconds())|cse_d||claude-opus-5-5|high"] = @{ n = 1; k = @(0, 0, 0, 0, 10000000); tools = @{}; skills = @() } }
        $c = [ordered]@{} + $script:Credit
        $at = ([datetimeoffset]'2026-12-01T11:30:00Z').ToUnixTimeSeconds()
        $c['readings'] = @(, @($at, 250.0))
        $doc = Get-DuetDoc $st $c '2026-12-09T00:00:00Z'
        # The next week has no reading of its own and takes the same ratio.
        Get-Marks $doc | Should -Be '100,100,100,100,-,200,200,-'
        $doc.duet_credit.readings[0][2] | Should -Be 200
        $doc.duet_credit.ratios[0][1] | Should -Be 1.25
        $doc.duet_credit.ratios[0][2] | Should -Be $at
        Get-Marks (Get-DuetDoc $st $script:Credit '2026-12-09T00:00:00Z') | Should -Be '100,100,100,100,100,200,200,200'
    }
    It 'prefers a reading at least an hour old, and ignores one that is far off' {
        $st = New-DuetState '2026-12-01T10:00:00Z', '2026-12-01T11:00:00Z', '2026-12-01T12:00:00Z', '2026-12-01T13:00:00Z'
        $c = [ordered]@{} + $script:Credit
        $c['readings'] = @(@(([datetimeoffset]'2026-12-01T11:30:00Z').ToUnixTimeSeconds(), 250.0), @(([datetimeoffset]'2026-12-01T13:30:00Z').ToUnixTimeSeconds(), 480.0))
        (Get-DuetDoc $st $c '2026-12-01T14:00:00Z').duet_credit.ratios[0][1] | Should -Be 1.25
        (Get-DuetDoc $st $c '2026-12-01T15:00:00Z').duet_credit.ratios[0][1] | Should -Be 1.2
        $c['readings'] = @(, @(([datetimeoffset]'2026-12-01T11:30:00Z').ToUnixTimeSeconds(), 4.0))
        $far = Get-DuetDoc $st $c '2026-12-02T00:00:00Z'
        @($far.duet_credit.ratios).Count | Should -Be 0
        $far.duet_credit.readings[0][2] | Should -Be 200
    }
    It 'gives the main page the calibrated figure, Duet''s latest reading, and when the week runs out at its pace' {
        $st = New-DuetState '2026-12-01T10:00:00Z', '2026-12-01T11:00:00Z'
        $c = [ordered]@{} + $script:Credit
        $c['readings'] = @(, @(([datetimeoffset]'2026-12-01T11:30:00Z').ToUnixTimeSeconds(), 250.0))
        $sum = Get-DuetCreditSummary (Get-DuetDoc $st $c '2026-12-01T17:00:00Z') ([datetimeoffset]'2026-12-01T17:00:00Z')
        $sum.spent_usd | Should -Be 200
        $sum.ratio | Should -Be 1.25
        $sum.calibrated_usd | Should -Be 250
        $sum.official_usd | Should -Be 250
        $sum.official_at | Should -Be '2026-12-01T11:30:00Z'
        $sum.projected_usd | Should -Be 1750
        $sum.runs_out_at | Should -Be '2026-12-02T17:00:00Z'
        # Too early in the week for a pace, and no reading: the estimate as it is.
        $early = Get-DuetCreditSummary (Get-DuetDoc $st $script:Credit '2026-11-30T20:00:00Z') ([datetimeoffset]'2026-11-30T20:00:00Z')
        $early.ratio | Should -Be 1
        $early.projected_usd | Should -Be $null
        $early.official_usd | Should -Be $null
    }
    It 'saves the usage endpoint''s figure for the credit when it reports one, when it changes and half-hourly' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory $dir
        $path = Join-Path $dir 'duet-readings.json'
        $src = { param([string]$at, $used, $limit = 500, [string]$reset = '2026-12-07T17:00:00Z', [string]$id = 'sample_name')
            [ordered]@{ ok = $true; fetched_at = $at; other = @([ordered]@{ id = $id; limit_usd = $limit; used_usd = $used; remaining_usd = $null; resets_at = $reset }) } }
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:00:00Z' 100) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:05:00Z' 100) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:10:00Z' 101.5) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:40:00Z' 101.5) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:45:00Z' 200 250) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T10:50:00Z' 200 500 '2026-12-04T17:00:00Z') '' $path
        Save-DuetReading $script:Credit ([ordered]@{ ok = $false; fetched_at = '2026-12-01T10:55:00Z'; other = @() }) '' $path
        Save-DuetReading $script:Credit (& $src '2026-12-01T11:00:00Z' 120 250 '2026-12-04T17:00:00Z' 'named') 'named' $path
        $saved = Get-Content $path -Raw | ConvertFrom-Json
        (@($saved | ForEach-Object { "$([datetimeoffset]::FromUnixTimeSeconds($_[0]).ToString('HH:mm'))=$($_[1])" }) -join ',') | Should -Be '10:00=100,10:10=101.5,10:40=101.5,11:00=120'
    }
}

Describe 'History is never deleted' {
    BeforeAll {
        function Add-Row($State, [string]$Time, [string]$Session = 's', [int]$Calls = 1) {
            $State.rows["$(ConvertTo-Epoch $Time)|$Session||claude-opus-5-5|high|0"] = @{ n = $Calls; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
            if (-not $State.sessions.Contains($Session)) { $State.sessions[$Session] = @{ title = 'Old work'; title_rank = 4; entrypoint = 'cli'; thread = $false; repo = 'sample-repo'; branch = $null; root = 'windows'; remote = $false; prs = @(); project = $null; scheduled = $false } }
        }
        function Read-Json($Path) { Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable -Depth 20 }
    }
    It 'starts every week on a Monday' {
        Get-WeekStart (ConvertTo-Epoch '2026-10-04T23:59:59Z') | Should -Be (ConvertTo-Epoch '2026-09-28T00:00:00Z')
        Get-WeekStart (ConvertTo-Epoch '2026-09-28T00:00:00Z') | Should -Be (ConvertTo-Epoch '2026-09-28T00:00:00Z')
        Get-PublishFrom $script:Now 21 | Should -Be (ConvertTo-Epoch '2026-09-07T00:00:00Z')
    }
    It 'writes a row to the raw record before it leaves the state, and never overwrites what is there' {
        $dir = New-Dir; $st = New-TimelineState
        Add-Row $st '2026-08-05T10:00:00Z' 's' 7
        Remove-OldTimelineData $st $script:Now -ArchiveDir $dir
        $st.rows.Count | Should -Be 0
        Add-Row $st '2026-08-05T10:00:00Z' 's' 1
        Add-Row $st '2026-08-06T10:00:00Z' 's' 2
        Remove-OldTimelineData $st $script:Now -ArchiveDir $dir
        $raw = Read-Json (Join-Path $dir 'raw-2026-08-03.json')
        (@($raw.rows.Keys | Sort-Object | ForEach-Object { $raw.rows[$_].n }) -join ',') | Should -Be '7,2'
        $raw.sessions['s'].title | Should -Be 'Old work'
    }
    It 'removes nothing when the raw record cannot be read' {
        $dir = New-Dir; $st = New-TimelineState
        Add-Row $st '2026-08-05T10:00:00Z'
        Set-Content (Join-Path $dir 'raw-2026-08-03.json') 'not json'
        $failed = try { Remove-OldTimelineData $st $script:Now -ArchiveDir $dir; $false } catch { $true }
        $failed | Should -Be $true
        $st.rows.Count | Should -Be 1
    }
    It 'seals each week that has left the daily files once, with only its own rows' {
        $dir = New-Dir; $st = New-TimelineState
        Add-Row $st '2026-08-26T10:00:00Z' 'old'
        Add-Row $st '2026-09-01T10:00:00Z' 'next'
        Add-Row $st '2026-10-01T10:00:00Z' 'recent'
        $st.meter["$(ConvertTo-Epoch '2026-08-26T11:00:00Z')"] = @(5.0, $null, (ConvertTo-Epoch '2026-08-31T17:00:00Z'))
        Save-TimelineBlocks -State $st -ArchiveDir $dir -Weights (Get-TimelineWeights) -Clone '' -Now $script:Now
        (@(Get-ChildItem $dir | Sort-Object Name | ForEach-Object Name) -join ',') | Should -Be 'block-2026-08-24.json,block-2026-08-31.json'
        $block = Read-Json (Join-Path $dir 'block-2026-08-24.json')
        $block.rows.Count | Should -Be 1
        $block.sessions[0].title | Should -Be 'Old work'
        $block.meter.Count | Should -Be 1
        Add-Row $st '2026-08-27T10:00:00Z' 'old'
        Save-TimelineBlocks -State $st -ArchiveDir $dir -Weights (Get-TimelineWeights) -Clone '' -Now $script:Now
        (Read-Json (Join-Path $dir 'block-2026-08-24.json')).rows.Count | Should -Be 1
    }
    It 'removes a daily file only once the index lists the sealed week that holds it' {
        $dir = New-Dir; $archive = Join-Path $dir 'archive'; $st = New-TimelineState
        Add-Row $st '2026-09-01T10:00:00Z' 'old'
        $weights = Get-TimelineWeights
        $key = 'A' * 43
        $sent = [Collections.Generic.List[object]]::new()
        $publish = { param($Id, $Files) $sent.Add(@{ id = $Id; files = $Files }) }.GetNewClosure()
        $send = {
            param($at, $target)
            $doc = ConvertTo-TimelineDocument -State $st -Weights $weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $at
            $null = Send-Timeline -State $st -Doc $doc -Key $key -GistId 'abc' -Publish $publish -ArchiveDir $archive -Archive $target
        }
        # While the week is still recent it is a daily file.
        & $send ([datetimeoffset]'2026-09-10T12:00:00Z') @{ gist = 'def'; owner = 'example' }
        $sent[-1].files.Contains('timeline-2026-09-01.json') | Should -Be $true
        # Out of the daily files, but with nowhere to put the week: the file stays.
        Save-TimelineBlocks -State $st -ArchiveDir $archive -Weights $weights -Clone '' -Now $script:Now
        & $send $script:Now $null
        $sent[-1].files.Contains('timeline-2026-09-01.json') | Should -Be $false
        $st.parts.Contains('timeline-2026-09-01.json') | Should -Be $true
        # With the archive gist: the week goes there first, then the daily file leaves the first gist.
        $before = $sent.Count
        & $send $script:Now.AddHours(2) @{ gist = 'def'; owner = 'example' }
        ($sent.Count - $before) | Should -Be 2
        $sent[$before].id | Should -Be 'def'
        @($sent[$before].files.Keys)[0] -match '^block-2026-08-31-[0-9a-f]{16}\.json$' | Should -Be $true
        $sent[-1].id | Should -Be 'abc'
        $sent[-1].files['timeline-2026-09-01.json'] | Should -Be $null
        $sent[-1].files.Contains('timeline-2026-09-01.json') | Should -Be $true
        # Nothing new: neither gist is written again.
        $st['last_publish'] = '2026-10-04T14:00:00Z'
        $before = $sent.Count
        & $send $script:Now.AddHours(2) @{ gist = 'def'; owner = 'example' }
        $sent.Count | Should -Be $before
    }
}

Describe 'Fleet guidance' {
    BeforeAll {
        $script:Full = "guidance-marker: fleet-full`n## Working in these repos`nSECRET-GUIDANCE`nfleet-guidance check value: 0000beef`n"
        function New-Hook($Text, $Time = '2026-10-04T10:00:00Z', $Session = 'session-aaaa') {
            ConvertTo-Line @{ type = 'attachment'; sessionId = $Session; timestamp = $Time; attachment = @{ type = 'hook_success'; hookEvent = 'SessionStart'; stdout = "$Text`n"; content = $Text } }
        }
        function New-Loaded($User, $Project, $Time = '2026-10-04T10:00:05Z', $Session = 'session-aaaa') {
            $files = @(if ($User) { @{ type = 'User'; content = $User } }; if ($Project) { @{ type = 'Project'; content = $Project } })
            ConvertTo-Line @{ type = 'attachment'; sessionId = $Session; timestamp = $Time; attachment = @{ type = 'instructions'; files = $files } }
        }
        function Get-FactsOf([string[]]$Lines) {
            $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
            Write-Lines $file (@($Lines) + (New-Call))
            $st = New-TimelineState
            Update-FromTranscript -State $st -Path $file -Root 'windows'
            ($st | ConvertTo-Json -Depth 10).Contains('SECRET') | Should -Be $false
            $f = Get-GuidanceFacts $st.sessions['session-aaaa'] @{ 'aaaa1111' = @{ check = '0000beef'; at = 1790000000 }; 'cccc3333' = @{ check = '0000f00d'; at = 1791000000; trimmed = $true } }
            "$($f.state)|$($f.v)|$($f.at)"
        }
    }
    It 'says whether the guidance was current or installed, which version was loaded and when it was published' {
        Get-FactsOf (New-Hook 'fleet-guidance: current (vaaaa1111, 100 bytes)'), (New-Loaded $script:Full) | Should -Be 'current|aaaa1111|1790000000'
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes) -> ~/.claude/CLAUDE.md'), (New-Loaded $script:Full) | Should -Be 'installed|aaaa1111|1790000000'
        Get-FactsOf (New-Loaded $script:Full) | Should -Be 'loaded|aaaa1111|1790000000'
        # The first start counts, not a later resume.
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes)'), (New-Hook 'fleet-guidance: current (vaaaa1111, 100 bytes)' '2026-10-04T11:00:00Z'), (New-Loaded $script:Full) | Should -Be 'installed|aaaa1111|1790000000'
        # A newer block another checkout delivered is the one in memory.
        Get-FactsOf (New-Hook 'fleet-guidance: current (vbbbb2222, 100 bytes); kept newer vaaaa1111 at ~/.claude/CLAUDE.md'), (New-Loaded $script:Full) | Should -Be 'current|aaaa1111|1790000000'
    }
    It 'takes the hook''s word alone as unconfirmed, and what the session loaded over the hook''s word' {
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes)') | Should -Be 'unconfirmed||'
        Get-FactsOf (New-Hook 'fleet-guidance: current (vaaaa1111, 100 bytes)') | Should -Be 'unconfirmed||'
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes)'), (New-Loaded $null 'guidance-marker: fleet-stub') | Should -Be 'stub||'
    }
    It 'names the guidance test''s shorter file by its check value, whole and not partial' {
        $short = "guidance-marker: fleet-full`n## Security`nfleet-guidance check value: 0000f00d`n"
        Get-FactsOf (New-Loaded $short) | Should -Be 'trimmed|cccc3333|1791000000'
        # The setup script put the full file in; the session loaded the shorter one.
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes)'), (New-Loaded $short) | Should -Be 'trimmed|cccc3333|1791000000'
        # A value on no record is still a file without the full one's heading.
        Get-FactsOf (New-Loaded $short.Replace('0000f00d', '0000abcd')) | Should -Be 'partial||'
    }
    It 'tells partial, stub only, missing and skipped apart, and records nothing where the log says nothing' {
        Get-FactsOf (New-Hook 'fleet-guidance: DEGRADED — sample'), (New-Loaded $script:Full) | Should -Be 'partial||'
        Get-FactsOf (New-Loaded "guidance-marker: fleet-full`n## Working in these repos`ncut") | Should -Be 'partial||'
        Get-FactsOf (New-Loaded $null 'guidance-marker: fleet-stub') | Should -Be 'stub||'
        Get-FactsOf (New-Hook 'fleet-guidance: current (vaaaa1111, 100 bytes)'), (New-Loaded 'my own notes') | Should -Be 'missing||'
        Get-FactsOf (New-Hook 'fleet-guidance: skipped (FLEET_GUIDANCE_SKIP set)'), (New-Loaded $null 'guidance-marker: fleet-stub') | Should -Be 'skipped||'
        Get-FactsOf @() | Should -Be '||'
    }
    It 'reads the check a first reply quotes, and takes nothing from a prompt that only mentions the words' {
        $reply = { param($text) ConvertTo-Line @{ type = 'assistant'; sessionId = 'session-aaaa'; timestamp = '2026-10-04T10:00:30Z'; message = @{ content = @(@{ type = 'text'; text = $text }) } } }
        Get-FactsOf (& $reply 'fleet-guidance check: 0000beef') | Should -Be 'loaded|aaaa1111|1790000000'
        Get-FactsOf (& $reply 'fleet-guidance check: none') | Should -Be 'missing||'
        Get-FactsOf (New-Hook 'fleet-guidance: installed (vaaaa1111, 100 bytes)'), (& $reply 'fleet-guidance check: none') | Should -Be 'missing||'
        Get-FactsOf (& $reply 'The line reads fleet-guidance check: 0000beef') | Should -Be '||'
        # A value on no record proves nothing, and neither does another hook that prints the words further down.
        Get-FactsOf (New-Loaded $null 'guidance-marker: fleet-stub'), (& $reply 'fleet-guidance check: 12345678') | Should -Be 'stub||'
        Get-FactsOf (New-Hook "sample hook`nfleet-guidance: current (vaaaa1111, 100 bytes)") | Should -Be '||'
        $tool = ConvertTo-Line @{ type = 'assistant'; sessionId = 'session-aaaa'; timestamp = '2026-10-04T10:00:30Z'; message = @{ content = @(@{ type = 'tool_use'; name = 'mcp__sample__reply'; input = @{ text = 'fleet-guidance check: none. SECRET' } }) } }
        Get-FactsOf $tool | Should -Be 'missing||'
        $said = ConvertTo-Line @{ type = 'user'; sessionId = 'session-aaaa'; timestamp = '2026-10-04T10:00:00Z'; message = @{ content = 'fleet-guidance: current (vaaaa1111, 100 bytes)' } }
        Get-FactsOf $said | Should -Be '||'
    }
    It 'puts the three facts on the session in the document, and reads them once from a file read before' {
        $dir = New-Dir; $file = Join-Path $dir 'session-aaaa.jsonl'
        Write-Lines $file (New-Hook 'fleet-guidance: current (vaaaa1111, 100 bytes)'), (New-Loaded $script:Full), (New-Call)
        $st = New-TimelineState
        Update-FromTranscript -State $st -Path $file -Root 'windows'
        $st.sessions['session-aaaa'].Remove('guide')
        $st.files[$file].facts = 3
        $null = Update-TimelineTranscripts -State $st -Roots @(@{ name = 'windows'; path = $dir; ok = $true }) -Now $script:Now -Days 7
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 7 -GuidanceVersions @{ 'aaaa1111' = @{ check = '0000beef'; at = 1790000000 } }
        $s = $doc.sessions[0]
        "$($s.guide)|$($s.guide_v)|$($s.guide_at)" | Should -Be 'current|aaaa1111|1790000000'
        $st.files[$file].facts | Should -Be 4
    }
    It 'asks a cloud session read before for the first page of its log once, and its history where that holds none' {
        $asked = [Collections.Generic.List[string]]::new()
        $fetch = {
            param($Path)
            $asked.Add($Path)
            if ($Path -like '*cse_a/teleport*') { return @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'attachment'; attachment = @{ type = 'hook_success'; hookEvent = 'SessionStart'; stdout = 'fleet-guidance: current (vaaaa1111, 100 bytes)' } } }) } } }
            if ($Path -like '*cse_b/events*') { return @{ status = 200; body = @{ data = @(@{ created_at = '2026-10-04T10:00:00Z'; payload = @{ type = 'env_manager_log'; data = @{ extra = @{ output = "setup`nfleet-guidance: installed (vaaaa1111, 100 bytes) -> x`n" } } } }) } } }
            @{ status = 200; body = @{ data = @() } }
        }.GetNewClosure()
        $st = New-TimelineState
        $st['cloud'] = @{ cse_a = @{ at = 2 }; cse_b = @{ at = 1 } }
        $st.sessions['cse_a'] = @{}; $st.sessions['cse_b'] = @{}
        Update-CloudGuidance -State $st -Fetch $fetch -Watch ([Diagnostics.Stopwatch]::StartNew()) -BudgetSeconds 60 -Batch 1
        (Get-GuidanceFacts $st.sessions['cse_a'] @{}).state | Should -Be 'unconfirmed'
        (Get-GuidanceFacts $st.sessions['cse_b'] @{}).state | Should -Be 'unconfirmed'
        $st.cloud_unguided | Should -Be 0
        $before = $asked.Count
        Update-CloudGuidance -State $st -Fetch $fetch -Watch ([Diagnostics.Stopwatch]::StartNew()) -BudgetSeconds 60
        $asked.Count | Should -Be $before
        # Out of time: still counted as unread.
        $st.cloud['cse_a'].guided = $false
        Update-CloudGuidance -State $st -Fetch $fetch -Watch ([Diagnostics.Stopwatch]::StartNew()) -BudgetSeconds 0
        $st.cloud_unguided | Should -Be 1
    }
    It 'gives up on a version read that fails, leaving no half clone and waiting an hour' {
        $dir = New-Dir
        (Update-GuidanceVersions -Dir $dir -Repo (Join-Path $dir 'no-such-repo') -Wanted @('ffffffff') -Now $script:Now -WarningAction SilentlyContinue).Count | Should -Be 0
        Test-Path (Join-Path $dir 'agent-guidance.git') | Should -Be $false
        [bool](Get-Content -Raw (Join-Path $dir 'guidance-versions.json') | ConvertFrom-Json).tried | Should -Be $true
    }
    It 'dates each version by when main first held it, for either line ending' {
        $repo = New-Dir; $dir = New-Dir
        $git = { git -C $repo -c user.name=sample -c user.email=sample@example.com -c core.autocrlf=false @args 2>&1 | Out-Null }
        & $git init --quiet --initial-branch=main
        $null = New-Item -ItemType Directory -Path (Join-Path $repo 'agents-md')
        $base = Join-Path $repo 'agents-md/base.md'
        [IO.File]::WriteAllText($base, "one`ntwo`n")
        & $git add -A
        $env:GIT_COMMITTER_DATE = '2026-10-01T00:00:00Z'
        & $git commit --quiet -m first
        $env:GIT_COMMITTER_DATE = $null
        $id = { param($text) $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant(); @($h.Substring(0, 8), $h.Substring(56)) }
        $lf = & $id "one`ntwo`n"; $crlf = & $id "one`r`ntwo`r`n"
        $v = Update-GuidanceVersions -Dir $dir -Repo $repo -Wanted @($lf[0]) -Now $script:Now
        $v[$lf[0]].check | Should -Be $lf[1]
        $v[$crlf[0]].check | Should -Be $crlf[1]
        $v[$lf[0]].at | Should -Be ([datetimeoffset]'2026-10-01T00:00:00Z').ToUnixTimeSeconds()
        # Asked again with nothing unknown, or within the hour, it reads nothing more.
        (Update-GuidanceVersions -Dir $dir -Repo 'no-such-repo' -Wanted @($lf[0], 'ffffffff') -Now $script:Now).Contains($lf[0]) | Should -Be $true
        # An id no read finds is noted, and asked about again only a day later.
        $null = Update-GuidanceVersions -Dir $dir -Repo $repo -Wanted @('ffffffff') -Now $script:Now.AddHours(2)
        $null = Update-GuidanceVersions -Dir $dir -Repo $repo -Wanted @('ffffffff') -Now $script:Now.AddHours(4)
        $t = Get-Content -Raw (Join-Path $dir 'guidance-versions.json') | ConvertFrom-Json -AsHashtable
        $t.unfound.ffffffff | Should -Be $script:Now.AddHours(2).ToUnixTimeSeconds()
    }
    It 'finds the guidance test''s shorter file, at once in a table read before it was looked for' {
        $repo = New-Dir; $dir = New-Dir
        $git = { git -C $repo -c user.name=sample -c user.email=sample@example.com -c core.autocrlf=false -c commit.gpgsign=false @args 2>&1 | Out-Null }
        & $git init --quiet --initial-branch=main
        foreach ($d in 'agents-md', 'experiments/trimmed-guidance') { $null = New-Item -ItemType Directory -Path (Join-Path $repo $d) }
        [IO.File]::WriteAllText((Join-Path $repo 'agents-md/base.md'), "one`ntwo`n")
        [IO.File]::WriteAllText((Join-Path $repo 'experiments/trimmed-guidance/base-trimmed.md'), "one`n")
        & $git add -A
        & $git commit --quiet -m first
        $id = { param($text) $h = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant(); @($h.Substring(0, 8), $h.Substring(56)) }
        $full = & $id "one`ntwo`n"; $short = & $id "one`n"
        # A table from before: the shorter file's check value was looked for, and not found, an hour ago.
        @{ tried = $script:Now.AddHours(-2).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'); versions = @{ $full[0] = @{ check = $full[1]; at = 1 } }; unfound = @{ $short[1] = $script:Now.AddHours(-1).ToUnixTimeSeconds() } } |
            ConvertTo-Json -Depth 5 | Set-Content (Join-Path $dir 'guidance-versions.json')
        # Within the hour nothing is read, and the id no longer counts as looked for.
        $null = Update-GuidanceVersions -Dir $dir -Repo $repo -Wanted @($short[1]) -Now $script:Now.AddMinutes(-90)
        (Get-Content -Raw (Join-Path $dir 'guidance-versions.json') | ConvertFrom-Json -AsHashtable).unfound.Count | Should -Be 0
        $v = Update-GuidanceVersions -Dir $dir -Repo $repo -Wanted @($short[1]) -Now $script:Now
        $v[$short[0]].check | Should -Be $short[1]
        $v[$short[0]].trimmed | Should -Be $true
        [bool]$v[$full[0]]['trimmed'] | Should -Be $false
    }
}

Describe 'Guidance in sealed weeks' {
    BeforeAll {
        function New-SealedArchive {
            $dir = New-Dir
            $archive = Join-Path $dir 'archive'; $null = New-Item -ItemType Directory -Path $archive
            $ids = 'session-local', 'cse_example', 'session-silent', 'session-already'
            $raw = @{ sessions = @{} }
            foreach ($id in $ids) { $raw.sessions[$id] = @{ root = $(if ($id -like 'cse_*') { 'cloud' } else { 'windows' }) } }
            $raw | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $archive 'raw-2026-01-19.json')
            $sessions = @($ids | ForEach-Object { [ordered]@{ key = Get-TestHash $_; id = $_; title = 'Sample é <title>' } })
            $sessions[3]['guide'] = 'stub'
            $sessions += [ordered]@{ key = '0000000000000000'; id = 'unknown'; title = $null }
            # Numbers and a date written as the collector writes them: none of them may change.
            $json = '{"schema":1,"generated_at":"2026-02-01T00:00:00Z","usd_per_point":0.1234567890123456789,"from":1768780800,"meter":[],"sessions":' +
                (ConvertTo-Json -InputObject $sessions -Depth 5 -Compress) + ',"rows":[[1768780800,0,1.10]]}'
            $block = Join-Path $archive 'block-2026-01-19.json'
            Set-Content -LiteralPath $block -Value $json -Encoding utf8
            @{ guidance = @{ tried = $null; versions = @{ aaaa1111 = @{ check = '0000beef'; at = 1760000000 } }; unfound = @{} } }.guidance |
                ConvertTo-Json -Depth 5 | Set-Content (Join-Path (New-Item -ItemType Directory -Path (Join-Path $archive 'guidance-fill')) 'guidance-versions.json')
            $logs = New-Dir
            Write-Lines (Join-Path $logs 'session-local.jsonl') @(
                (ConvertTo-Line @{ type = 'attachment'; sessionId = 'session-local'; timestamp = '2026-01-19T10:00:00Z'; attachment = @{ type = 'hook_success'; hookEvent = 'SessionStart'; stdout = 'fleet-guidance: current (vaaaa1111, 100 bytes)'; content = 'SECRET-HOOK' } }),
                (ConvertTo-Line @{ type = 'attachment'; sessionId = 'session-local'; timestamp = '2026-01-19T10:00:05Z'; attachment = @{ type = 'instructions'; files = @(@{ type = 'User'; content = "guidance-marker: fleet-full`n## Working in these repos`nSECRET`nfleet-guidance check value: 0000beef`n" }) } }),
                (ConvertTo-Line @{ type = 'attachment'; isSidechain = $true; sessionId = 'session-silent'; timestamp = '2026-01-19T10:00:00Z'; attachment = @{ type = 'hook_success'; hookEvent = 'SessionStart'; stdout = 'fleet-guidance: current (vaaaa1111, 100 bytes)' } }),
                (ConvertTo-Line @{ type = 'user'; sessionId = 'session-silent'; timestamp = '2026-01-19T10:00:00Z'; message = @{ content = 'fleet-guidance: current (vaaaa1111, 100 bytes)' } }))
            @{ dir = $dir; archive = $archive; block = $block; roots = @(@{ name = 'windows'; path = $logs; ok = $true }) }
        }
        $script:Answer = {
            param($path)
            if ($path -notlike '*cse_example/teleport-events*') { return @{ status = 404; body = $null } }
            @{ status = 200; body = @{ data = @(@{ created_at = '2026-01-19T10:00:00Z'; payload = @{ type = 'attachment'; attachment = @{ type = 'hook_success'; hookEvent = 'SessionStart'; stdout = 'fleet-guidance: installed (vaaaa1111, 100 bytes)' } } },
                        @{ created_at = '2026-01-19T10:00:05Z'; payload = @{ type = 'attachment'; attachment = @{ type = 'instructions'; files = @(@{ type = 'User'; content = "guidance-marker: fleet-full`n## Working in these repos`nSECRET`nfleet-guidance check value: 0000beef`n" }) } } }) } }
        }
        function Invoke-Fill($A, $Fetch = $script:Answer) {
            Update-SealedGuidance -ArchiveDir $A.archive -Roots $A.roots -Now $script:Now -Fetch $Fetch
        }
    }
    It 'adds the three fields where there is evidence, changes nothing else and keeps the file as it was' {
        $a = New-SealedArchive
        $original = Get-Content -Raw -LiteralPath $a.block
        $r = Invoke-Fill $a
        $r.weeks_changed | Should -Be 1
        $r.filled.current | Should -Be 1
        $r.filled.installed | Should -Be 1
        $r.no_evidence_local | Should -Be 1
        $r.unmapped | Should -Be 1
        $r.cloud_not_asked | Should -Be 0
        $new = Get-Content -Raw -LiteralPath $a.block
        $expected = $original
        foreach ($pair in @(@('session-local', 'current'), @('cse_example', 'installed'))) {
            $s = @(($new | ConvertFrom-Json).sessions | Where-Object { $_.id -eq $pair[0] })[0]
            "$($s.guide)|$($s.guide_v)|$($s.guide_at)" | Should -Be "$($pair[1])|aaaa1111|1760000000"
        }
        $stripped = $new -replace ',"guide":"(current|installed)","guide_v":"aaaa1111","guide_at":1760000000', ''
        [Text.Json.Nodes.JsonNode]::DeepEquals([Text.Json.Nodes.JsonNode]::Parse($stripped), [Text.Json.Nodes.JsonNode]::Parse($expected)) | Should -Be $true
        $new | Should -BeLike '*0.1234567890123456789*'
        $new | Should -BeLike '*"2026-02-01T00:00:00Z"*'
        $new | Should -Not -BeLike '*SECRET*'
        Get-Content -Raw -LiteralPath (Join-Path $a.archive 'before-guidance/block-2026-01-19.json') | Should -Be $original
    }
    It 'adds nothing the second time and asks the cloud only once' {
        $a = New-SealedArchive
        $null = Invoke-Fill $a
        $after = Get-Content -Raw -LiteralPath $a.block
        $r = Invoke-Fill $a { throw 'asked again' }
        $r.weeks_changed | Should -Be 0
        Get-Content -Raw -LiteralPath $a.block | Should -Be $after
    }
    It 'stops at a rate limit, says what is left and finishes on a later run' {
        $a = New-SealedArchive
        $r = Invoke-Fill $a { @{ status = 429; body = $null } }
        $r.cloud_not_asked | Should -Be 1
        $r.filled.current | Should -Be 1
        $r = Invoke-Fill $a
        $r.cloud_not_asked | Should -Be 0
        $r.filled.installed | Should -Be 1
    }
    It 'keeps no answer from a failing request, so a later run asks again' {
        $a = New-SealedArchive
        (Invoke-Fill $a { @{ status = 500; body = $null } }).cloud_not_asked | Should -Be 1
        (Invoke-Fill $a).filled.installed | Should -Be 1
    }
    It 'writes nothing while a named version cannot be looked up' {
        $a = New-SealedArchive
        Remove-Item (Join-Path $a.archive 'guidance-fill/guidance-versions.json')
        $original = Get-Content -Raw -LiteralPath $a.block
        { Update-SealedGuidance -ArchiveDir $a.archive -Roots $a.roots -Now $script:Now -Fetch $script:Answer -Repo (Join-Path $a.dir 'no-such-repo') } |
            Should -Throw '*nothing was filled*'
        Get-Content -Raw -LiteralPath $a.block | Should -Be $original
    }
    It 'sends a filled week again under a new name, and an unchanged one not at all' {
        $a = New-SealedArchive
        $st = New-TimelineState
        $key = [Convert]::ToBase64String([byte[]]::new(32)).TrimEnd('=')
        $sent = [Collections.Generic.List[string]]::new()
        $publish = { param($id, $files) $sent.AddRange([string[]]@($files.Keys)) }.GetNewClosure()
        $to = @{ gist = 'example-gist'; owner = 'example' }
        $first = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
        $null = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
        $sent.Count | Should -Be 1
        # What was sent and not written since is not even read: read, it would not match this name and would go again.
        $st.archived['2026-01-19'].name = 'not compared'
        $null = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
        $sent.Count | Should -Be 1
        $st.archived['2026-01-19'].name = $sent[0]
        $null = Invoke-Fill $a
        # A failed publish leaves the old week listed.
        { Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish { throw 'no' } } | Should -Throw
        $st.archived['2026-01-19'].name | Should -Be $sent[0]
        $second = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
        $sent.Count | Should -Be 2
        $sent[1] | Should -Not -Be $sent[0]
        $second.blocks[0].name | Should -Be $sent[1]
        @($second.blocks).Count | Should -Be @($first.blocks).Count
    }
}

Describe 'The recount of cloud tool calls' {
    BeforeAll {
        $script:Tick = ConvertTo-Epoch '2026-10-04T10:30:00Z'
        # One log: two requests in one stretch, with three tool calls, and one request later with none.
        $script:RecountLog = {
            param($Path)
            if ($Path -notlike 'v1/code/sessions/cse_seen/*') { return @{ status = 404; body = $null } }
            if ($Path -like '*/events?*' -or $Path -like '*subagents=true*') { return @{ status = 200; body = @{ data = @() } } }
            $row = { param($Request, $Time, $Tools) @{ created_at = $Time; payload = @{ type = 'assistant'; requestId = $Request; effort = 'high'; timestamp = $Time
                        message = @{ id = $Request; model = 'claude-opus-5-5'; usage = @{ input_tokens = 5; output_tokens = 40 }; content = @($Tools) } } } }
            @{ status = 200; body = @{ data = @(
                        (& $row 'r1' '2026-10-04T10:30:00Z' @(@{ type = 'tool_use'; id = 'toolu_aaaaaa1'; name = 'Bash' }, @{ type = 'tool_use'; id = 'toolu_aaaaaa2'; name = 'mcp__x__send' })),
                        (& $row 'r2' '2026-10-04T10:31:00Z' @(@{ type = 'tool_use'; id = 'toolu_aaaaaa3'; name = 'Bash' })),
                        (& $row 'r3' '2026-10-04T10:40:00Z' @())) } }
        }
        function New-Recount {
            $dir = New-Dir; $archive = Join-Path $dir 'archive'; $null = New-Item -ItemType Directory -Path $archive
            $t = $script:Tick
            $st = New-TimelineState
            foreach ($id in 'cse_seen', 'cse_gone', 'local') { $st.sessions[$id] = InModuleScope Timeline -Parameters @{ i = $id } { param($i) Get-SessionRecord (New-TimelineState) $i } }
            $row = { param($N, $K, $Tools) @{ n = $N; k = $K; tools = $Tools; skills = @() } }
            # The same tokens as the log; the log's key of another form, alone in its stretch; one the log has more tools for.
            $st.rows["$t|cse_seen||claude-opus-5-5|high|0"] = & $row 2 @(10, 0, 0, 0, 80) @{ Bash = 14; 'mcp__x__send' = 7; Ghost = 3 }
            $st.rows["$($t + 600)|cse_seen||claude-opus-5-5||0"] = & $row 1 @(5, 0, 0, 0, 30) @{ Read = 4 }
            # Its log is gone, a local session, and one after the fix: none of them may change.
            $st.rows["$t|cse_gone||claude-opus-5-5|high|0"] = & $row 1 @(1, 0, 0, 0, 1) @{ Bash = 9 }
            $st.rows["$t|local||claude-opus-5-5|high|0"] = & $row 1 @(1, 0, 0, 0, 1) @{ Bash = 9 }
            $st.rows["$($script:Now.ToUnixTimeSeconds())|cse_seen||claude-opus-5-5|high|0"] = & $row 1 @(1, 0, 0, 0, 1) @{ Bash = 9 }
            Save-TimelineState $st (Join-Path $dir 'timeline-state.json')
            $block = Join-Path $archive 'block-2026-09-28.json'
            $keys = @('cse_seen', 'local' | ForEach-Object { '{"key":"' + (Get-TestHash $_) + '","title":"é"}' }) -join ','
            Set-Content -LiteralPath $block -Encoding utf8 -Value ('{"schema":1,"usd_per_point":0.1234567890123456789,"sessions":[' + $keys + '],"agents":[],"models":["claude-opus-5-5"],"efforts":["high"],"rows":[' +
                "[$t,0,-1,0,0,2,10,0,0,0,80,1.10,null,[[`"Bash`",14],[`"send`",7]],[],`"`",`"`",0,0],[$t,1,-1,0,0,1,1,0,0,0,1,1.10,null,[[`"Bash`",9]],[],`"`",`"`",0,0]]}")
            @{ dir = $dir; archive = $archive; block = $block }
        }
        function Invoke-Recount($A, [switch]$Apply, $Fetch = $script:RecountLog) {
            Update-CloudToolCounts -ConfigDir $A.dir -ArchiveDir $A.archive -Now $script:Now -Fetch $Fetch -Apply:$Apply
        }
    }
    It 'says what would change and changes nothing until told to' {
        $a = New-Recount
        $state = Get-FileHash (Join-Path $a.dir 'timeline-state.json'); $block = Get-FileHash $a.block
        $r = Invoke-Recount $a
        $r.left_to_read | Should -Be 0
        $r.applied | Should -Be $false
        ($r.open.checked, $r.open.unmatched, $r.open.changed, $r.open.before, $r.open.after -join ',') | Should -Be '3,1,2,37,12'
        ($r.sealed[0].checked, $r.sealed[0].changed, $r.sealed[0].before, $r.sealed[0].after -join ',') | Should -Be '1,1,21,3'
        (Get-FileHash (Join-Path $a.dir 'timeline-state.json')).Hash | Should -Be $state.Hash
        (Get-FileHash $a.block).Hash | Should -Be $block.Hash
        Test-Path (Join-Path $a.dir 'tool-recount.json') | Should -Be $false
    }
    It 'changes the tool counts alone, and the collector takes up the open rows and removes the file' {
        $a = New-Recount
        $original = Get-Content -Raw $a.block
        (Invoke-Recount $a -Apply).applied | Should -Be $true
        $text = Get-Content -Raw $a.block
        $text.Trim() | Should -Be ($original.Trim().Replace('[["Bash",14],["send",7]]', '[["Bash",2],["send",1]]'))
        Get-Content -Raw (Join-Path $a.archive 'before-tool-recount/block-2026-09-28.json') | Should -Be $original
        # A second run finds nothing left to do there.
        (Invoke-Recount $a -Apply).sealed[0].changed | Should -Be 0
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{} }
        Invoke-AiUsageTimeline -ConfigDir $a.dir -Config $config -Now $script:Now -Roots @() -NoPublish
        $st = Read-TimelineState (Join-Path $a.dir 'timeline-state.json')
        $first = $st.rows["$script:Tick|cse_seen||claude-opus-5-5|high|0"].tools
        $first['Bash'] | Should -Be 2
        $first['mcp__x__send'] | Should -Be 1
        $first.Contains('Ghost') | Should -Be $false
        $st.rows["$($script:Tick + 600)|cse_seen||claude-opus-5-5||0"].tools.Count | Should -Be 0
        foreach ($key in "$script:Tick|cse_gone||claude-opus-5-5|high|0", "$script:Tick|local||claude-opus-5-5|high|0", "$($script:Now.ToUnixTimeSeconds())|cse_seen||claude-opus-5-5|high|0") { $st.rows[$key].tools['Bash'] | Should -Be 9 }
        Test-Path (Join-Path $a.dir 'tool-recount.json') | Should -Be $false
    }
    It 'stops at a rate limit and carries on in a later run without reading a log twice' {
        $a = New-Recount
        (Invoke-Recount $a -Fetch { @{ status = 429; body = $null } }).left_to_read | Should -Be 2
        (Invoke-Recount $a).left_to_read | Should -Be 0
        (Invoke-Recount $a -Fetch { throw 'asked again' }).left_to_read | Should -Be 0
    }
    It 'places rows the log now files another way by their requests, wherever the log has them' {
        $a = New-Recount
        $path = Join-Path $a.dir 'timeline-state.json'
        $st = Read-TimelineState $path
        $t = $script:Tick
        # The same two requests as the log's one row, filed in two; a third row has a request the log no longer has.
        $st.rows.Remove("$t|cse_seen||claude-opus-5-5|high|0")
        $keys = @('high', '', 'low' | ForEach-Object { "$t|cse_seen||claude-opus-5-5|$_|0" })
        foreach ($i in 0..2) {
            $st.rows[$keys[$i]] = @{ n = 1; k = @(5, 0, 0, 0, (40 + $i)); tools = @{ Bash = 8; 'mcp__x__send' = 4 }; skills = @() }
            $st.seen[@('r1', 'r2', 'lost')[$i]] = @{ f = '9'; k = $keys[$i]; o = 40 }
        }
        Save-TimelineState $st $path
        # The first request is in the history alone, as after a compaction.
        $inner = $script:RecountLog
        $log = {
            param($Path)
            $all = & $inner $Path
            if ($Path -notlike 'v1/code/sessions/cse_seen/*' -or $Path -like '*subagents=true*') { return $all }
            $rows = @((& $inner 'v1/code/sessions/cse_seen/teleport-events').body.data)
            if ($Path -like '*/events?*') { $rows[0].payload.Remove('effort'); return @{ status = 200; body = @{ data = @($rows[0]) } } }
            @{ status = 200; body = @{ data = @($rows[1..2]) } }
        }.GetNewClosure()
        # A sealed week that shows one of those rows is put right from the same answer.
        $text = (Get-Content -Raw $a.block).Replace("[$t,0,-1,0,0,2,10,0,0,0,80", "[$t,0,-1,0,0,1,5,0,0,0,40")
        Set-Content -LiteralPath $a.block -Value $text
        $r = Invoke-Recount $a -Apply -Fetch $log
        $r.left_to_read_by_request | Should -Be 0
        $r.open.unmatched | Should -Be 2
        Get-Content -Raw $a.block | Should -BeLike '*[[][[]"Bash",1],[[]"send",1]]*'
        $given = (Get-Content -Raw (Join-Path $a.dir 'tool-recount.json') | ConvertFrom-Json -AsHashtable).rows
        ($given[$keys[0]].Keys | Sort-Object | ForEach-Object { "$_=$($given[$keys[0]][$_])" }) -join ',' | Should -Be 'Bash=1,mcp__x__send=1'
        ($given[$keys[1]].Keys | ForEach-Object { "$_=$($given[$keys[1]][$_])" }) -join ',' | Should -Be 'Bash=1'
        $given.Contains($keys[2]) | Should -Be $false
    }
    It 'reads by request only the requests it was given, though another would be filed under the same key' {
        $path = Join-Path (New-Dir) 'requests.jsonl'
        $key = "$script:Tick|cse_seen||claude-opus-5-5|high|0"
        InModuleScope Timeline -Parameters @{ p = $path; k = $key; f = $script:RecountLog } {
            param($p, $k, $f)
            Read-CloudRecount -Ids 'cse_seen' -LogPath $p -Fetch $f -Requests @{ cse_seen = @{ r2 = $k } } | Should -Be 0
            $found = (Get-RequestIndex $p)[$k]
            $found.n | Should -Be 1
            ($found.tools.Keys | ForEach-Object { "$_=$($found.tools[$_])" }) -join ',' | Should -Be 'Bash=1'
        }
    }
    It 'leaves a row alone when the log has fewer requests than it, or rows that cannot be told apart' {
        InModuleScope Timeline {
            $fresh = @(@{ n = 1; k = '1,0,0,0,1'; tools = @{ Bash = 1 } })
            Get-RecountedTools $fresh @{ n = 2; k = @(2, 0, 0, 0, 2) } $true | Should -BeNullOrEmpty
            Get-RecountedTools $fresh @{ n = 1; k = @(2, 0, 0, 0, 2) } $false | Should -BeNullOrEmpty
            (Get-RecountedTools $fresh @{ n = 1; k = @(2, 0, 0, 0, 2) } $true)['Bash'] | Should -Be 1
        }
    }
}

Describe 'Experiments: runs known only from their saved stream' {
    BeforeAll {
        function New-Init($Source = 'none') { ConvertTo-Line ([ordered]@{ type = 'system'; subtype = 'init'; session_id = 'run-1'; apiKeySource = $Source }) }
        function New-StreamCall {
            param($Request = 'req_s1', $Model = 'claude-opus-5-5', $Tool)
            $content = if ($Tool) { @(@{ type = 'tool_use'; name = $Tool; input = @{ command = 'SECRET-COMMAND' } }) } else { @(@{ type = 'text'; text = 'SECRET-REPLY' }) }
            ConvertTo-Line ([ordered]@{ type = 'assistant'; session_id = 'run-1'; request_id = $Request; timestamp = '2026-10-04T10:01:00Z'
                    message = [ordered]@{ id = "msg_$Request"; model = $Model; content = $content; usage = [ordered]@{ input_tokens = 2; output_tokens = 8
                            cache_read_input_tokens = 100; cache_creation_input_tokens = 50; cache_creation = @{ ephemeral_5m_input_tokens = 0; ephemeral_1h_input_tokens = 50 } } } })
        }
        function New-Result {
            param($Uuid = 'result-1', $Models = @{ 'claude-opus-5-5[1m]' = @{ inputTokens = 2; outputTokens = 400; cacheReadInputTokens = 100; cacheCreationInputTokens = 50; cacheCreationEphemeral1hInputTokens = 50 } })
            ConvertTo-Line ([ordered]@{ type = 'result'; subtype = 'success'; session_id = 'run-1'; uuid = $Uuid; written_at = '2026-10-04T10:02:00Z'
                    model_usage_since_last_result = $Models; modelUsage = @{ 'claude-opus-5-5' = @{ outputTokens = 999999 } } })
        }
        function Read-Stream($State, [string[]]$Lines, $Path = (Join-Path (New-Dir) 'a.jsonl')) {
            Write-Lines $Path $Lines
            Update-FromStream -State $State -Path $Path -Name 'Sample experiment' -Place 'wsl'
        }
        function Get-Totals($State) { (@(0..4 | ForEach-Object { $i = $_; (@($State.rows.Values | ForEach-Object { $_.k[$i] }) | Measure-Object -Sum).Sum }) -join ',') }
    }
    It 'counts a call once and adds the output tokens from the result' {
        $s = New-TimelineState
        Read-Stream $s (New-Init), (New-StreamCall), (New-StreamCall -Tool 'Bash'), (New-Result)
        Get-Totals $s | Should -Be '2,0,50,100,400'
        $s.rows.Count | Should -Be 1
        (Get-OnlyRow $s).n | Should -Be 1
        (Get-OnlyRow $s).tools['Bash'] | Should -Be 1
        $session = @($s.sessions.Values)[0]
        Get-SessionSurface $session | Should -Be 'experiment'
        $session.title | Should -Be 'Sample experiment'
        $session.root | Should -Be 'wsl'
    }
    It 'gives a model with no listed call its own row' {
        $s = New-TimelineState
        Read-Stream $s (New-Init), (New-StreamCall), (New-Result -Models @{ 'claude-haiku-4-5-20251001' = @{ inputTokens = 7; outputTokens = 3 } })
        $s.rows.Count | Should -Be 2
        Get-Totals $s | Should -Be '9,0,50,100,11'
    }
    It 'does not count an advisor call again from the result' {
        $s = New-TimelineState
        $call = (New-StreamCall) | ConvertFrom-Json -AsHashtable
        $call.message.usage.iterations = @(@{ type = 'advisor_message'; model = 'claude-fable-5-2'; input_tokens = 5; output_tokens = 6 })
        # A later call must still be filed under the experiment's own name.
        Read-Stream $s (New-Init), (ConvertTo-Line $call), (New-StreamCall -Request 'req_s2'), (New-Result -Models @{ 'claude-fable-5-2' = @{ inputTokens = 5; outputTokens = 6 } })
        Get-Totals $s | Should -Be '9,0,100,200,22'
        @($s.sessions.Values)[0].title | Should -Be 'Sample experiment'
    }
    It 'leaves out a stream line with a bad count, and takes what the run totals say' {
        $s = New-TimelineState
        Read-Stream $s (New-Init), (New-StreamCall).Replace('"input_tokens":2', '"input_tokens":-2'), (New-StreamCall -Request 'req_s2'), (New-Result -Models @{ 'claude-opus-5-5' = @{ inputTokens = 4; outputTokens = 16; cacheReadInputTokens = 200; cacheCreationInputTokens = 100; cacheCreationEphemeral1hInputTokens = 100 } })
        Get-Totals $s | Should -Be '4,0,100,200,16'
        $s.usage_rejected | Should -Be 1
    }
    It 'counts a call line that is stamped only with written_at' {
        $s = New-TimelineState
        Read-Stream $s (New-Init), (New-StreamCall).Replace('"timestamp"', '"written_at"')
        (Get-OnlyRow $s).n | Should -Be 1
    }
    It 'adds the rest when the result arrives in a later read' {
        $s = New-TimelineState; $path = Join-Path (New-Dir) 'a.jsonl'
        Read-Stream $s @((New-Init), (New-StreamCall)) $path
        Get-Totals $s | Should -Be '2,0,50,100,8'
        Read-Stream $s @(New-Result) $path
        Get-Totals $s | Should -Be '2,0,50,100,400'
    }
    It 'does not count a copied file twice' {
        $s = New-TimelineState
        $lines = (New-Init), (New-StreamCall), (New-Result)
        Read-Stream $s $lines
        Read-Stream $s $lines
        Get-Totals $s | Should -Be '2,0,50,100,400'
    }
    It 'leaves a run a transcript already holds to the transcript' {
        $s = New-TimelineState; $path = Join-Path (New-Dir) 'p/session-aaaa.jsonl'
        Write-Lines $path (New-Call -Request 'req_s1')
        Update-FromTranscript -State $s -Path $path -Root 'wsl'
        $before = Get-Totals $s
        Read-Stream $s (New-Init), (New-StreamCall), (New-Result)
        Get-Totals $s | Should -Be $before
        $s.sessions.Count | Should -Be 1
    }
    It 'ignores a run on an API key, and a file that never says how it signed in' {
        $s = New-TimelineState
        Read-Stream $s (New-Init 'ANTHROPIC_API_KEY'), (New-StreamCall), (New-Result)
        Read-Stream $s (New-StreamCall), (New-Result)
        $s.rows.Count | Should -Be 0
        $s.sessions.Count | Should -Be 0
    }
    It 'publishes the runs as their own surface, with no prompt or reply text' {
        $dir = New-Dir; $folder = Join-Path $dir 'streams'
        Write-Lines (Join-Path $folder 'deep/a.jsonl') (New-Init), (New-StreamCall), (New-Result)
        $roots = @(Get-ExperimentRoots ([pscustomobject]@{ experiments = @([pscustomobject]@{ name = 'Sample experiment'; path = $folder }) }))
        Invoke-AiUsageTimeline -ConfigDir $dir -Config ([pscustomobject]@{ timeline = [pscustomobject]@{} }) -Now $script:Now -Roots $roots -NoPublish
        $json = Get-Content -Raw (Join-Path $dir 'timeline.json')
        $json.Contains('SECRET') | Should -Be $false
        (Get-Content -Raw (Join-Path $dir 'timeline-state.json')).Contains('SECRET') | Should -Be $false
        $doc = $json | ConvertFrom-Json
        $doc.sessions[0].surface | Should -Be 'experiment'
        $doc.rows[0][10] | Should -Be 400
    }
    It 'reads only entries with a name and one folder, and waits for a stopped WSL' {
        $folder = New-Dir
        $settings = [pscustomobject]@{ experiments = @(
                [pscustomobject]@{ path = $folder }, [pscustomobject]@{ name = 'both'; path = $folder; wsl = '/x' },
                [pscustomobject]@{ name = 'gone'; path = (Join-Path $folder 'none') }, [pscustomobject]@{ name = 'stopped'; wsl = '~/x' }) }
        $roots = @(Get-ExperimentRoots $settings -ResolveWsl { param($Dir) @{ running = $false; found = @() } } -WarningAction SilentlyContinue)
        $roots.Count | Should -Be 1
        $roots[0].experiment | Should -Be 'stopped'
        $roots[0].ok | Should -Be $false
        @(Get-ExperimentRoots ([pscustomobject]@{})).Count | Should -Be 0
    }
}

Describe 'Harness runs' {
    It 'tells a temporary folder from a working one' {
        $t = { param($c) & (Get-Module Timeline) { param($x) Test-TempCwd $x } $c }
        foreach ($c in '/tmp', '/tmp/tmp.AbCdEf', 'C:\Users\sample\AppData\Local\Temp\run1', 'C:\Temp\x', '/private/var/folders/ab/cd/T/x') { & $t $c | Should -Be $true -Because $c }
        foreach ($c in '', '/home/sample/repos/sample-repo', 'C:\src\example\sample-repo', '/home/sample/tmp-notes', '/srv/tmp') { & $t $c | Should -Be $false -Because $c }
    }
    It 'marks a session run in a temporary folder, and publishes the mark only there' {
        $dir = New-Dir; $a = Join-Path $dir 'harness.jsonl'; $b = Join-Path $dir 'work.jsonl'
        Write-Lines $a ((New-Call -Session 's-harness' -Request 'a') -replace 'C:\\\\src\\\\example\\\\sample-repo\\\\.claude\\\\worktrees\\\\one', '/tmp/tmp.Sample01')
        Write-Lines $b (New-Call -Session 's-work' -Request 'b')
        $st = New-TimelineState
        foreach ($f in $a, $b) { Update-FromTranscript -State $st -Path $f -Root 'wsl' }
        $st.sessions['s-harness'].temp | Should -Be $true
        $st.sessions['s-work'].temp | Should -Be $false
        $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
        $h = @($doc.sessions | Where-Object { $_.repo -eq 'tmp.Sample01' })
        $h.Count | Should -Be 1
        $h[0].temp | Should -Be $true
        @($doc.sessions | Where-Object { $_.repo -eq 'sample-repo' })[0].Contains('temp') | Should -Be $false
    }
}

Describe 'Eval runs: harness calls known only from each run''s summary' {
    BeforeAll {
        # One trial's summary as the harness writes it, with invented figures. A model's tokens are input, cache writes,
        # cache reads, output; a role's cache writes are split by kind for the role as a whole.
        function New-Summary {
            param([string]$Billing = 'subscription', [string]$Scope = 'trial', [string]$Run = '20261004T100000Z-aaaaaa', [string]$Session = 'cse_SAMPLE0000000001',
                $Agent = @{ 'claude-sonnet-5-5' = @(10, 20, 1000, 100) }, $Split = @(0, 20), [int]$Turns = 4, [string]$AgentEnd = '2026-10-04T10:01:30Z',
                $Judge = @{ 'claude-haiku-5-5' = @(5, 0, 0, 7) }, [string]$JudgeEnd = '2026-10-04T10:07:10Z', $Calls)
            $block = {
                param($Models, $SplitOf, $TurnsOf)
                $m = [ordered]@{}
                foreach ($name in $Models.get_Keys()) { $t = $Models[$name]; $m[$name] = [ordered]@{ input_tokens = $t[0]; cache_creation_input_tokens = $t[1]; cache_read_input_tokens = $t[2]; output_tokens = $t[3]; cost_usd = 0.01 } }
                [ordered]@{ calls = 1; duration_ms = 1000; num_turns = $TurnsOf; cost_usd = 0.01; models = $m; cache_creation = [ordered]@{ ephemeral_5m_input_tokens = $SplitOf[0]; ephemeral_1h_input_tokens = $SplitOf[1] } }
            }
            $measured = [ordered]@{ scope = $Scope; started_at = '2026-10-04T10:01:00Z'; ended_at = $JudgeEnd; meter = @{ snapshots = @() } }
            $list = [Collections.Generic.List[object]]::new()
            if ($Agent) { $measured.agent = & $block $Agent $Split $Turns; $list.Add([ordered]@{ role = 'agent'; index = 0; started_at = '2026-10-04T10:01:00Z'; ended_at = $AgentEnd; duration_ms = 30000; outcome = 'ok' }) }
            if ($Judge) { $measured.judge = & $block $Judge @(0, 0) 1; $list.Add([ordered]@{ role = 'judge'; index = 0; started_at = '2026-10-04T10:07:00Z'; ended_at = $JudgeEnd; duration_ms = 10000; outcome = 'ok' }) }
            # A list, as the harness writes it, with one call as with several.
            if ($PSBoundParameters.ContainsKey('Calls')) { $measured.calls = $Calls } else { $measured.calls = $list.ToArray() }
            $about = [ordered]@{ schema_version = 1; runner = 'routine'; location = 'cloud'; id = $Run }
            if ($Billing) { $about.billing = $Billing }
            if ($Session) { $about.session_id = $Session }
            [ordered]@{ arm = 'with'; skill = 'sample-skill'; agent = @{ note = 'SECRET-REPLY' }; harness = @{ name = 'claude-code'; effort = $null }; run = $about
                usage = [ordered]@{ schema_version = 1; started_at = '2026-10-04T10:00:30Z'; ended_at = $JudgeEnd; measured = $measured } } | ConvertTo-Json -Depth 12
        }
        # A summary file in a results folder, written an hour before the tests' "now".
        function Write-Summary([string]$Folder, [string]$Rel, [string]$Json) {
            $path = Join-Path $Folder $Rel
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
            [IO.File]::WriteAllText($path, $Json)
            [IO.File]::SetLastWriteTimeUtc($path, [datetime]::new(2026, 10, 4, 11, 0, 0, [DateTimeKind]::Utc))
        }
        function New-FolderRoot([string]$Folder) { @{ name = 'eval runs'; kind = 'folder'; key = 'k1'; place = 'windows'; path = $Folder; ok = $true } }
        function Read-Runs($State, $Roots, $Now = $script:Now, [double]$Budget = 20) { Update-EvalRuns -State $State -Roots @($Roots) -Now $Now -Days 7 -BudgetSeconds $Budget }
        function Get-Sum($State) { (@(0..4 | ForEach-Object { $i = $_; [long](@($State.rows.Values | ForEach-Object { $_.k[$i] }) | Measure-Object -Sum).Sum }) -join ',') }
        $script:Rel = 'routine-results/20261004T100000Z-aaaaaa/sample-skill/case/with/summary.json'
        $script:Sid = 'cse_SAMPLE0000000001'
        # git for a fixture repository, apart from this machine's own git settings (signing, hooks, line ends), and
        # stopping the test where a command fails rather than leaving a commit out unseen.
        $script:NoGitConfig = Join-Path (New-Dir) 'gitconfig'
        [IO.File]::WriteAllText($script:NoGitConfig, '')
        # The reader's own git is kept apart from them too, for as long as these tests run.
        $script:GitEnvWas = $env:GIT_CONFIG_GLOBAL, $env:GIT_CONFIG_NOSYSTEM
        $env:GIT_CONFIG_GLOBAL = $script:NoGitConfig; $env:GIT_CONFIG_NOSYSTEM = '1'
        function Invoke-FixtureGit {
            $repo = $args[0]; $rest = @($args | Select-Object -Skip 1)
            $was = $env:GIT_CONFIG_GLOBAL, $env:GIT_CONFIG_NOSYSTEM
            $env:GIT_CONFIG_GLOBAL = $script:NoGitConfig; $env:GIT_CONFIG_NOSYSTEM = '1'
            try {
                git -C $repo -c user.name=sample -c user.email=sample@example.com -c core.autocrlf=false -c commit.gpgsign=false @rest 2>&1 | Out-Null
                if ($LASTEXITCODE) { throw "the fixture's git $($rest[0]) failed" }
            }
            finally { $env:GIT_CONFIG_GLOBAL = $was[0]; $env:GIT_CONFIG_NOSYSTEM = $was[1] }
        }
        # A results repository on the branch `results`, and one more commit in it: files written (path to text) or removed.
        function New-ResultsRepo { $repo = New-Dir; Invoke-FixtureGit $repo init --quiet --initial-branch=results; $repo }
        function Add-Commit([string]$Repo, [hashtable]$Files = @{}, [string[]]$Remove = @()) {
            foreach ($rel in $Files.Keys) { Write-Summary $Repo $rel $Files[$rel] }
            foreach ($rel in $Remove) { Remove-Item -LiteralPath (Join-Path $Repo $rel) }
            Invoke-FixtureGit $Repo add -A
            Invoke-FixtureGit $Repo commit --quiet -m sample
        }
        function New-GitRoot([string]$Repo, [string]$Dir) { @{ name = 'eval runs'; kind = 'git'; key = 'k1'; repo = $Repo; branch = 'results'; clone = (Join-Path $Dir 'eval-runs-k1.git'); every = 15; ok = $true } }
        $script:One = '15,0,20,1000,107'
        function Set-WrittenAt([string]$Path, [int]$Minute) { [IO.File]::SetLastWriteTimeUtc($Path, [datetime]::new(2026, 10, 4, 11, $Minute, 0, [DateTimeKind]::Utc)) }
    }
    AfterAll { $env:GIT_CONFIG_GLOBAL = $script:GitEnvWas[0]; $env:GIT_CONFIG_NOSYSTEM = $script:GitEnvWas[1] }
    It 'counts each role''s tokens at its own call''s time, with the session the run names, marked as harness calls' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        $st.rows.Count | Should -Be 2
        $agent = @($st.rows.Keys | Where-Object { $_ -like "$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$script:Sid|*|claude-sonnet-5-5||0" })
        $judge = @($st.rows.Keys | Where-Object { $_ -like "$((ConvertTo-Epoch '2026-10-04T10:05:00Z'))|$script:Sid|*|claude-haiku-5-5||0" })
        $agent.Count | Should -Be 1
        $judge.Count | Should -Be 1
        # The role's cache writes were all of the one-hour kind; the turns are the calls.
        ($st.rows[$agent[0]].k -join ',') | Should -Be '10,0,20,1000,100'
        $st.rows[$agent[0]].n | Should -Be 4
        ($st.rows[$judge[0]].k -join ',') | Should -Be '5,0,0,0,7'
        $a = $st.agents[$agent[0].Split('|')[2]]
        $a.harness | Should -Be $true
        $a.type | Should -Be 'agent'
        $a.desc | Should -Be 'agent 20261004T100000Z-aaaaaa'
        $st.agents[$judge[0].Split('|')[2]].type | Should -Be 'judge'
        # The session had no record: it gets one to be named by, as a cloud session.
        $st.sessions[$script:Sid].root | Should -Be 'cloud'
        Get-SessionSurface $st.sessions[$script:Sid] | Should -Be 'cloud'
        # Nothing of the summary but its counts is kept.
        ($st | ConvertTo-Json -Depth 12).Contains('SECRET') | Should -Be $false
        # Read again, and after the state was saved, it adds nothing.
        $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $script:Rel), [datetime]::new(2026, 10, 4, 11, 30, 0, [DateTimeKind]::Utc))
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        Get-Sum $st | Should -Be '15,0,20,1000,107'
    }
    It 'keeps a session''s own record as it is' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $st.sessions[$script:Sid] = @{ title = 'Sample routine run'; title_rank = 4; entrypoint = $null; thread = $false; remote = $false; repo = 'sample-repo'; branch = $null; root = 'cloud'; prs = @(); project = $null; scheduled = $true; kind = 'Routine' }
        $null = Read-Runs $st (New-FolderRoot $dir)
        $st.sessions.Count | Should -Be 1
        $st.sessions[$script:Sid].title | Should -Be 'Sample routine run'
        $st.sessions[$script:Sid].kind | Should -Be 'Routine'
    }
    It 'counts nothing for a run billed to an API key, one that does not say, or an arm''s aggregate of its trials' {
        $dir = New-Dir
        Write-Summary $dir 'results/r1/a/summary.json' (New-Summary -Billing 'api' -Run 'r1')
        Write-Summary $dir 'results/r2/a/summary.json' (New-Summary -Billing '' -Run 'r2')
        Write-Summary $dir 'results/r3/a/summary.json' (New-Summary -Scope 'arm' -Run 'r3')
        Write-Summary $dir 'results/r4/a/summary.json' '{ "run": { "billing": "subscription" }, not json'
        Write-Summary $dir 'results/r5/a/summary.json' ((New-Summary -Run 'r5') -replace '"id":\s*"r5"', '"id": "r5|x"')
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        $st.rows.Count | Should -Be 0
        $st.sessions.Count | Should -Be 0
    }
    It 'counts a trial once when its arm also wrote an aggregate, and once when a second folder holds a copy' {
        $dir = New-Dir; $other = New-Dir
        Write-Summary $dir 'routine-results/r1/s/with/trial-1/summary.json' (New-Summary -Run 'r1')
        Write-Summary $dir 'routine-results/r1/s/with/trial-2/summary.json' (New-Summary -Run 'r1' -AgentEnd '2026-10-04T10:21:00Z')
        Write-Summary $dir 'routine-results/r1/s/with/summary.json' (New-Summary -Run 'r1' -Scope 'arm' -Calls $null)
        Write-Summary $other 'r1/s/with/trial-1/summary.json' (New-Summary -Run 'r1')
        $st = New-TimelineState
        $second = New-FolderRoot $other; $second.key = 'k2'
        Read-Runs $st (New-FolderRoot $dir), $second | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
    }
    It 'replaces what it counted when a summary is written again, as when a held-back judge call is added' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary -Judge $null)
        $st = New-TimelineState; $root = New-FolderRoot $dir
        $null = Read-Runs $st $root
        Get-Sum $st | Should -Be '10,0,20,1000,100'
        Write-Summary $dir $script:Rel (New-Summary -Agent @{ 'claude-sonnet-5-5' = @(10, 20, 1000, 90) })
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $script:Rel), [datetime]::new(2026, 10, 4, 11, 30, 0, [DateTimeKind]::Utc))
        $null = Read-Runs $st $root
        Get-Sum $st | Should -Be '15,0,20,1000,97'
        $st.rows.Count | Should -Be 2
        # A role whose tokens the new summary no longer gives leaves no row behind.
        Write-Summary $dir $script:Rel (New-Summary -Agent $null)
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $script:Rel), [datetime]::new(2026, 10, 4, 11, 40, 0, [DateTimeKind]::Utc))
        $null = Read-Runs $st $root
        Get-Sum $st | Should -Be '5,0,0,0,7'
        $st.rows.Count | Should -Be 1
    }
    It 'gives a role''s cache writes the kind the summary says, and a second model''s the five-minute kind when it says nothing of them' {
        $read = { param($Json) $s = ConvertFrom-EvalSummary $Json; (@($s.rows | Sort-Object { $_.model } | ForEach-Object { "$($_.model)=$($_.k -join ',')/$($_.n)" }) -join ' ') }
        & $read (New-Summary -Judge $null -Split @(20, 0)) | Should -Be 'claude-sonnet-5-5=10,20,0,1000,100/4'
        # The split is one model's writes: the other's are not in it.
        & $read (New-Summary -Judge $null -Agent ([ordered]@{ 'claude-sonnet-5-5' = @(10, 20, 1000, 100); 'claude-haiku-5-5-20261001' = @(1, 300, 0, 2) }) -Split @(0, 20)) | Should -Be 'claude-haiku-5-5=1,300,0,0,2/1 claude-sonnet-5-5=10,0,20,1000,100/3'
        # The split is all of the role's writes.
        & $read (New-Summary -Judge $null -Agent ([ordered]@{ 'claude-sonnet-5-5' = @(10, 20, 1000, 100); 'claude-haiku-5-5' = @(1, 300, 0, 2) }) -Split @(0, 320)) | Should -Be 'claude-haiku-5-5=1,0,300,0,2/1 claude-sonnet-5-5=10,0,20,1000,100/3'
        # A figure that is not a count, or a name no model has: no tokens are taken from that role, and its calls stand
        # under no model, known only by what they cost (see "Calls priced from what they cost"). The other role counts
        # as ever.
        & $read (New-Summary -Agent @{ 'claude-sonnet-5-5' = @(10, -20, 1000, 100) }) | Should -Be '=0,0,0,0,0/4 claude-haiku-5-5=5,0,0,0,7/1'
        & $read (New-Summary -Agent @{ 'claude sonnet|5' = @(10, 20, 1000, 100) }) | Should -Be '=0,0,0,0,0/4 claude-haiku-5-5=5,0,0,0,7/1'
    }
    It 'shares a role''s tokens among its calls by how long each ran, in whole numbers that add up' {
        $calls = @(
            [ordered]@{ role = 'agent'; index = 0; started_at = '2026-10-04T10:01:00Z'; ended_at = '2026-10-04T10:02:00Z'; duration_ms = 60000 },
            [ordered]@{ role = 'agent'; index = 1; started_at = '2026-10-04T10:11:00Z'; ended_at = '2026-10-04T10:13:00Z'; duration_ms = 120000 })
        $s = ConvertFrom-EvalSummary (New-Summary -Judge $null -Agent @{ 'claude-sonnet-5-5' = @(10, 20, 1000, 100) } -Calls $calls)
        $rows = @($s.rows | Sort-Object { $_.bucket })
        ($rows | ForEach-Object { "$($_.bucket - (ConvertTo-Epoch '2026-10-04T10:00:00Z')):$($_.k -join ',')/$($_.n)" }) -join ' ' | Should -Be '0:3,0,6,333,33/1 600:7,0,14,667,67/3'
        $s.latest | Should -Be (ConvertTo-Epoch '2026-10-04T10:13:00Z')
        # With no list of calls, the trial's own end is the time.
        $s = ConvertFrom-EvalSummary (New-Summary -Judge $null -Calls $null)
        ($s.rows | ForEach-Object { $_.bucket }) | Should -Be (ConvertTo-Epoch '2026-10-04T10:05:00Z')
    }
    It 'makes a run that names no session its own piece of work, named by the run, as an experiment' {
        $dir = New-Dir
        Write-Summary $dir 't1/sample-skill/20261004T100000Z/with/summary.json' (New-Summary -Session '' -Run 'local-20261004-a')
        Write-Summary $dir 't1/sample-skill/20261004T100000Z/without/summary.json' (New-Summary -Session 'not a session' -Run 'local-20261004-a' -AgentEnd '2026-10-04T10:02:30Z')
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        $st.sessions.Count | Should -Be 1
        $key = @($st.sessions.Keys)[0]
        $key | Should -BeLike 'evalrun-*'
        $s = $st.sessions[$key]
        $s.title | Should -Be 'local-20261004-a'
        $s.root | Should -Be 'windows'
        Get-SessionSurface $s | Should -Be 'experiment'
        Get-Sum $st | Should -Be '30,0,40,2000,214'
    }
    It 'does not start counting a run from a week that has left the daily files, or one dated after today' {
        $dir = New-Dir
        Write-Summary $dir 'routine-results/r1/a/summary.json' (New-Summary -Run 'r1')
        Write-Summary $dir 'routine-results/r2/a/summary.json' ((New-Summary -Run 'r2') -replace '2026-10-04T', '2026-12-25T')
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $dir) ([datetimeoffset]'2026-10-04T12:00:00Z').AddDays(2) | Should -Be $true
        Get-Sum $st | Should -Be '15,0,20,1000,107'
        # Weeks on, the fourth of October is in a sealed week.
        $late = New-TimelineState
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir 'routine-results/r1/a/summary.json'), [datetime]::new(2026, 10, 30, 11, 0, 0, [DateTimeKind]::Utc))
        Read-Runs $late (New-FolderRoot $dir) ([datetimeoffset]'2026-10-30T12:00:00Z') | Should -Be $true
        $late.rows.Count | Should -Be 0
    }
    It 'counts the summaries still unread when the time runs out, and reads them on the next run' {
        $dir = New-Dir
        Write-Summary $dir 'routine-results/r1/a/summary.json' (New-Summary -Run 'r1')
        Write-Summary $dir 'routine-results/r2/a/summary.json' (New-Summary -Run 'r2')
        $st = New-TimelineState; $st['files_pending'] = 1
        Read-Runs $st (New-FolderRoot $dir) -Budget 0 | Should -Be $false
        $st.files_pending | Should -Be 3
        $st.rows.Count | Should -Be 0
        $st['files_pending'] = 0
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        $st.files_pending | Should -Be 0
        Get-Sum $st | Should -Be '30,0,40,2000,214'
        # A folder that cannot be read says so.
        $gone = New-FolderRoot (Join-Path $dir 'none')
        Read-Runs $st $gone 3>$null | Should -Be $false
        $gone.ok | Should -Be $false
    }
    It 'reads the results branch from a clone it keeps, and afterward only what a later commit changed' {
        $repo = New-ResultsRepo; $dir = New-Dir
        # Only a file named summary.json is one: these two hold a whole summary under another name.
        [IO.File]::WriteAllText((Join-Path $repo 'notes.json'), (New-Summary -Run 'r7' -Judge $null))
        Add-Commit $repo @{
            'routine-results/r0/a/summary.json'    = (New-Summary -Run 'r0' -Judge $null)
            'routine-results/r1/a/summary.json'    = (New-Summary -Run 'r1' -Judge $null)
            'routine-results/r8/a/notsummary.json' = (New-Summary -Run 'r8' -Judge $null)
            'results/r9/a/summary.json'            = (New-Summary -Run 'r9' -Billing 'api')
        }
        $root = New-GitRoot $repo $dir
        $st = New-TimelineState
        Read-Runs $st $root | Should -Be $true
        $root.ok | Should -Be $true
        Get-Sum $st | Should -Be '20,0,40,2000,200'
        Test-Path (Join-Path $root.clone 'HEAD') | Should -Be $true
        # A later commit adds one run and writes the second again with its judge call; the first it leaves alone.
        Add-Commit $repo @{
            'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1')
            'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2' -Session 'cse_SAMPLE0000000002')
        }
        # Not asked again before its time.
        Read-Runs $st $root $script:Now.AddMinutes(5) | Should -Be $true
        Get-Sum $st | Should -Be '20,0,40,2000,200'
        $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
        # With everything counted so far forgotten, a file the commit did not touch is not opened again: only the two it did.
        $st.rows.Clear(); $st.evals.runs.Clear(); $st.evals.paths.Clear(); $st.evals.slots.Clear()
        Read-Runs $st $root $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
        $st.sessions.Count | Should -Be 2
        # Read once more from the start (the state lost its place): the untouched one is back, and nothing is counted twice.
        $st.evals.roots['k1'].head = $null
        Read-Runs $st $root $script:Now.AddMinutes(40) | Should -Be $true
        Get-Sum $st | Should -Be '40,0,60,3000,314'
    }
    It 'says so when the results branch cannot be fetched, and leaves no half clone' {
        $dir = New-Dir
        $root = @{ name = 'eval runs'; kind = 'git'; key = 'k1'; repo = (Join-Path $dir 'no-such-repo'); branch = 'results'; clone = (Join-Path $dir 'eval-runs-k1.git'); every = 15; ok = $true }
        $st = New-TimelineState
        Read-Runs $st $root 3>$null | Should -Be $false
        $root.ok | Should -Be $false
        Test-Path $root.clone | Should -Be $false
        # Tried again only when it is next due, and unread in between.
        $st.evals.roots['k1'].fails | Should -Be 1
        $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(5) | Should -Be $false
        $root.ok | Should -Be $false
        $st.evals.roots['k1'].fails | Should -Be 1
    }
    It 'goes on saying a branch is unread while its last fetch failed, and reads it once it can be fetched' {
        $repo = New-ResultsRepo; $dir = New-Dir; $away = "$repo-away"
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        Rename-Item -LiteralPath $repo -NewName (Split-Path $away -Leaf)
        $root = New-GitRoot $repo $dir
        Read-Runs $st $root $script:Now.AddMinutes(20) 3>$null | Should -Be $false
        $root.ok | Should -Be $false
        # Not asked again before its time, and still not read: the page must not say it is caught up.
        $root = New-GitRoot $repo $dir
        Read-Runs $st $root $script:Now.AddMinutes(25) | Should -Be $false
        $root.ok | Should -Be $false
        Get-Sum $st | Should -Be $script:One
        # Nor when it is time to ask again and the run has no time to.
        $root = New-GitRoot $repo $dir
        Read-Runs $st $root $script:Now.AddMinutes(36) -Budget 0 | Should -Be $false
        $root.ok | Should -Be $false
        Rename-Item -LiteralPath $away -NewName (Split-Path $repo -Leaf)
        $root = New-GitRoot $repo $dir
        Read-Runs $st $root $script:Now.AddMinutes(40) | Should -Be $true
        $root.ok | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
        $st.evals.roots['k1'].Contains('fails') | Should -Be $false
        # Read now, on the runs between fetches too.
        $root = New-GitRoot $repo $dir
        Read-Runs $st $root $script:Now.AddMinutes(45) | Should -Be $true
        $root.ok | Should -Be $true
        # A fetch that fails, then one that brings nothing new: the count of failures starts over.
        Rename-Item -LiteralPath $repo -NewName (Split-Path $away -Leaf)
        Read-Runs $st (New-GitRoot $repo $dir) $script:Now.AddMinutes(60) 3>$null | Should -Be $false
        $st.evals.roots['k1'].fails | Should -Be 1
        Rename-Item -LiteralPath $away -NewName (Split-Path $repo -Leaf)
        Read-Runs $st (New-GitRoot $repo $dir) $script:Now.AddMinutes(80) | Should -Be $true
        $st.evals.roots['k1'].Contains('fails') | Should -Be $false
    }
    It 'clears a lock a killed git left in its clone, and leaves one that a git may still hold' {
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root | Should -Be $true
        $lock = Join-Path $root.clone 'refs/heads/results.lock'
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $lock)
        # Written just now, it may be a running git's: the fetch cannot take the branch, and the lock stays.
        [IO.File]::WriteAllText($lock, '')
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        Read-Runs $st $root $script:Now.AddMinutes(20) 3>$null | Should -Be $false
        Test-Path -LiteralPath $lock | Should -Be $true
        $st.evals.roots['k1'].fails | Should -Be 1
        # An hour old, it is what a git killed at its deadline left behind.
        [IO.File]::SetLastWriteTimeUtc($lock, [datetime]::UtcNow.AddHours(-1))
        $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(40) | Should -Be $true
        Test-Path -LiteralPath $lock | Should -Be $false
        Get-Sum $st | Should -Be '30,0,40,2000,214'
    }
    It 'makes a clone that keeps failing again beside the old one, once a day at most, and keeps the old one through an outage' {
        $repo = New-ResultsRepo; $dir = New-Dir; $away = "$repo-away"
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root | Should -Be $true
        $memo = $st.evals.roots['k1']
        # A file of no meaning to git, to tell this clone from one made later.
        $mark = Join-Path $root.clone 'sample-mark'
        [IO.File]::WriteAllText($mark, '')
        $read = { param([int]$Minute) $root.ok = $true; Read-Runs $st $root $script:Now.AddMinutes($Minute) 3>$null }
        # The source is away for seven fetches. At the seventh a new clone is tried beside the old one, which stays.
        Rename-Item -LiteralPath $repo -NewName (Split-Path $away -Leaf)
        foreach ($n in 1..7) { & $read (20 * $n) | Should -Be $false }
        $memo.fails | Should -Be 7
        $memo.remade | Should -Be $script:Now.AddMinutes(140).ToUnixTimeSeconds()
        Test-Path -LiteralPath $mark | Should -Be $true
        Test-Path -LiteralPath "$($root.clone).new" | Should -Be $false
        # Back again: the old clone is fetched into, and none is made.
        Rename-Item -LiteralPath $away -NewName (Split-Path $repo -Leaf)
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        & $read 160 | Should -Be $true
        Test-Path -LiteralPath $mark | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
        $memo.Contains('fails') | Should -Be $false
        # A clone nothing can be fetched into. Five failures leave it; after the sixth the next fetch makes it again.
        Remove-Item -LiteralPath (Join-Path $root.clone 'objects') -Recurse -Force
        Add-Commit $repo @{ 'routine-results/r3/a/summary.json' = (New-Summary -Run 'r3') }
        $memo.Remove('remade')
        & $read 180 | Should -Be $false
        $memo.fails | Should -Be 1
        $memo.fails = 5
        & $read 200 | Should -Be $false
        $memo.fails | Should -Be 6
        Test-Path -LiteralPath $mark | Should -Be $true
        & $read 220 | Should -Be $true
        Test-Path -LiteralPath $mark | Should -Be $false
        Test-Path -LiteralPath "$($root.clone).old" | Should -Be $false
        Get-Sum $st | Should -Be '45,0,60,3000,321'
        $memo.Contains('fails') | Should -Be $false
        # Broken again the same day: it is fetched into as it is, and made again only when a day has gone by.
        [IO.File]::WriteAllText($mark, '')
        Remove-Item -LiteralPath (Join-Path $root.clone 'objects') -Recurse -Force
        Add-Commit $repo @{ 'routine-results/r4/a/summary.json' = (New-Summary -Run 'r4') }
        $memo.fails = 6
        & $read 240 | Should -Be $false
        Test-Path -LiteralPath $mark | Should -Be $true
        & $read (220 + 1440) | Should -Be $true
        Test-Path -LiteralPath $mark | Should -Be $false
        Get-Sum $st | Should -Be '60,0,80,4000,428'
    }
    It 'does not take a branch as read while its clone lacks a file the branch names' {
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root | Should -Be $true
        $first = $st.evals.roots['k1'].head
        # The next commit is fetched, and then the object of its new summary is lost from the clone.
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        Invoke-FixtureGit $root.clone fetch --quiet --depth 1 origin '+refs/heads/results:refs/heads/results'
        $blob = ([string](git "--git-dir=$($root.clone)" rev-parse 'refs/heads/results:routine-results/r2/a/summary.json' 2>$null)).Trim()
        $loose = Join-Path $root.clone "objects/$($blob.Substring(0, 2))/$($blob.Substring(2))"
        Test-Path -LiteralPath $loose | Should -Be $true
        Remove-Item -LiteralPath $loose -Force
        Read-Runs $st $root $script:Now.AddMinutes(5) 3>$null | Should -Be $false
        $root.ok | Should -Be $false
        $st.evals.roots['k1'].head | Should -Be $first
        $st.evals.roots['k1'].fails | Should -Be 1
        Get-Sum $st | Should -Be $script:One
    }
    It 'reads its clone on a machine whose git will not use a bare repository it only happens to be in' {
        $strict = Join-Path (New-Dir) 'gitconfig'
        [IO.File]::WriteAllText($strict, "[safe]`n`tbareRepository = explicit`n")
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $was = $env:GIT_CONFIG_GLOBAL; $env:GIT_CONFIG_GLOBAL = $strict
        try {
            $st = New-TimelineState
            Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
            Read-Runs $st (New-GitRoot $repo $dir) $script:Now.AddMinutes(20) | Should -Be $true
            Get-Sum $st | Should -Be '30,0,40,2000,214'
        }
        finally { $env:GIT_CONFIG_GLOBAL = $was }
    }
    It 'reads a branch of many summaries a batch at a time, by count and by size' {
        # One mock for every git call, which hands each to the real one: only to count the batches asked for.
        $script:RealGit = InModuleScope Timeline { Get-Command Invoke-GuidanceGit -CommandType Function }
        Mock -ModuleName Timeline Invoke-GuidanceGit { , (& $script:RealGit -Arguments $Arguments -Deadline $Deadline -Given $Given) }
        # 34 of a quarter megabyte each, more than one batch of 8 MB holds, and 203 small ones, more than 200.
        $files = @{}; $pad = 'x' * 250KB
        foreach ($n in 1..34) { $id = 'zbig-{0:d2}' -f $n; $files["routine-results/$id/a/summary.json"] = (New-Summary -Run $id) -replace '"skill":\s*"sample-skill"', ('"skill": "' + $pad + '"') }
        foreach ($n in 1..203) { $id = 'r-{0:d3}' -f $n; $files["routine-results/$id/a/summary.json"] = New-Summary -Run $id }
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo $files
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $dir) $script:Now -Budget 120 | Should -Be $true
        $st.evals.runs.Count | Should -Be 237
        Get-Sum $st | Should -Be '3555,0,4740,237000,25359'
        # The first 32 large ones; the other two with 198 small ones; the last five.
        Should -Invoke -ModuleName Timeline Invoke-GuidanceGit -Times 3 -Exactly -ParameterFilter { $Arguments -contains '--batch' }
    }
    It 'goes on where a read of the branch that ran out of time stopped, and does not say a branch it had no time to ask for is read' {
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r0/a/summary.json' = (New-Summary -Run 'r0') }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
        $first = $st.evals.roots['k1'].head
        $five = @{}
        foreach ($n in 1..5) { $five["routine-results/r$n/a/summary.json"] = New-Summary -Run "r$n" -Session "cse_SAMPLE000000000$n" }
        Add-Commit $repo $five
        Read-Runs $st (New-GitRoot $repo $dir) $script:Now.AddMinutes(20) | Should -Be $true
        $second = $st.evals.roots['k1'].head
        # A state that has read the first commit and fetched the second, with no time left: all five are counted unread.
        $cut = New-TimelineState
        $cut['evals'] = @{ roots = @{ k1 = @{ at = $script:Now.AddMinutes(20).ToUnixTimeSeconds(); head = $first; left = 0 } }; runs = @{}; paths = @{} }
        Read-Runs $cut (New-GitRoot $repo $dir) $script:Now.AddMinutes(21) -Budget 0 | Should -Be $false
        $cut.files_pending | Should -Be 5
        $cut.rows.Count | Should -Be 0
        $cut.evals.roots['k1'].part | Should -Be "$first>$second changed"
        # As if two had been read when the time ran out: the next run reads the other three, and the read is done.
        $cut.evals.roots['k1'].done = 2; $cut['files_pending'] = 0
        $path = Join-Path $dir 'cut.json'; Save-TimelineState $cut $path; $cut = Read-TimelineState $path
        Read-Runs $cut (New-GitRoot $repo $dir) $script:Now.AddMinutes(22) | Should -Be $true
        $cut.files_pending | Should -Be 0
        $cut.evals.runs.Count | Should -Be 3
        (@($cut.sessions.Keys | Sort-Object) -join ' ') | Should -Be 'cse_SAMPLE0000000001 cse_SAMPLE0000000002 cse_SAMPLE0000000003'
        $cut.evals.roots['k1'].head | Should -Be $second
        $cut.evals.roots['k1'].Contains('done') | Should -Be $false
        # Time to ask the branch again, and none to ask in: nothing is known to be unread, and nothing to be read.
        $root = New-GitRoot $repo $dir
        Read-Runs $cut $root $script:Now.AddMinutes(60) -Budget 0 | Should -Be $false
        $root.ok | Should -Be $true
        $cut.files_pending | Should -Be 0
        # What a cut-short read left unread is unread still while the branch cannot be reached.
        $none = New-Dir
        $lost = New-TimelineState
        $lost['evals'] = @{ roots = @{ k1 = @{ at = 0; head = $first; left = 5 } }; runs = @{}; paths = @{} }
        $gone = New-GitRoot (Join-Path $none 'no-such-repo') $none
        Read-Runs $lost $gone 3>$null | Should -Be $false
        $gone.ok | Should -Be $false
        $lost.files_pending | Should -Be 5
    }
    It 'takes in the rest when one summary cannot be taken in, and does not ask for that one again' {
        # One mock for every call, which hands all but the marked summary to the real reader: what a mock does with a
        # call none of its filters match differs between versions of the test runner.
        $script:RealReader = Get-Command ConvertFrom-EvalSummary -CommandType Function
        Mock -ModuleName Timeline ConvertFrom-EvalSummary { if ($Text -like '*BOOM-RUN*') { throw 'sample failure' }; & $script:RealReader $Text }
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/BOOM-RUN/a/summary.json' = (New-Summary -Run 'BOOM-RUN'); 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root 3>$null | Should -Be $true
        $root.ok | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $st.evals.roots['k1'].head | Should -Match '^[0-9a-f]{40}'
        # In a folder too: what is wrong with a file's content will not be better next time, so it is not left unread.
        $folder = New-Dir
        Write-Summary $folder 'routine-results/BOOM-RUN/a/summary.json' (New-Summary -Run 'BOOM-RUN')
        Write-Summary $folder 'routine-results/r3/a/summary.json' (New-Summary -Run 'r3')
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $folder) 3>$null | Should -Be $true
        $st.files_pending | Should -Be 0
        Get-Sum $st | Should -Be $script:One
        Should -Invoke -ModuleName Timeline ConvertFrom-EvalSummary -Times 2 -Exactly -ParameterFilter { $Text -like '*BOOM-RUN*' }
        Read-Runs $st (New-FolderRoot $folder) 3>$null | Should -Be $true
        Should -Invoke -ModuleName Timeline ConvertFrom-EvalSummary -Times 2 -Exactly -ParameterFilter { $Text -like '*BOOM-RUN*' }
    }
    It 'never takes in a file too large to be a summary, and leaves what its file stood for as it was' {
        $big = (New-Summary -Run 'big1') -replace '"skill":\s*"sample-skill"', ('"skill": "' + ('x' * 300KB) + '"')
        $big.Length | Should -BeGreaterThan 256KB
        (ConvertFrom-EvalSummary $big).run | Should -Be 'big1'
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/big1/a/summary.json' = $big; 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        # One that was counted and is written again too large is not read: nothing says its run did not happen.
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = ($big -replace 'big1', 'r1') }
        Read-Runs $st (New-GitRoot $repo $dir) $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $folder = New-Dir
        Write-Summary $folder 'routine-results/big1/a/summary.json' $big
        Write-Summary $folder 'routine-results/r1/a/summary.json' (New-Summary -Run 'r1')
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $folder) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        Write-Summary $folder 'routine-results/r1/a/summary.json' ($big -replace 'big1', 'r1')
        Set-WrittenAt (Join-Path $folder 'routine-results/r1/a/summary.json') 30
        Read-Runs $st (New-FolderRoot $folder) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
    }
    It 'asks a folder''s file its own size, whatever its listing said, and reads no more of it than that' {
        $folder = New-Dir; $rel = 'routine-results/big1/a/summary.json'
        Write-Summary $folder $rel ((New-Summary -Run 'big1') -replace '"skill":\s*"sample-skill"', ('"skill": "' + ('x' * 300KB) + '"'))
        # A listing that says ten bytes, as one made before the file grew would.
        $script:Listed = [pscustomobject]@{ path = (Join-Path $folder $rel); length = 10L; written = [datetime]::new(2026, 10, 4, 11, 0, 0, [DateTimeKind]::Utc) }
        Mock -ModuleName Timeline Get-TranscriptFiles { $script:Listed }
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $folder) | Should -Be $true
        $st.rows.Count | Should -Be 0
        # A small one whose listing is as wrong is read whole.
        [IO.File]::WriteAllText($script:Listed.path, (New-Summary -Run 'big1'))
        $script:Listed.written = [datetime]::new(2026, 10, 4, 11, 30, 0, [DateTimeKind]::Utc)
        Read-Runs $st (New-FolderRoot $folder) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
    }
    It 'takes back what a summary added on its own run''s word and on nothing else, and keeps what a deleted one added' {
        $dir = New-Dir; $st = New-TimelineState; $root = New-FolderRoot $dir; $minute = 0
        $write = {
            param($Json)
            Write-Summary $dir $script:Rel $Json
            [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $script:Rel), [datetime]::new(2026, 10, 4, 11, ++$minute, 0, [DateTimeKind]::Utc))
            $null = Read-Runs $st $root
        }
        . $write (New-Summary)
        Get-Sum $st | Should -Be $script:One
        # Its run says it was billed to an API key after all, then that it is an arm's aggregate: nothing of it is left.
        foreach ($json in (New-Summary -Billing 'api'), (New-Summary -Scope 'arm')) {
            . $write $json
            $st.rows.Count | Should -Be 0
            $st.evals.runs.Count | Should -Be 0
            "$($st.evals.paths.Count) $($st.evals.slots.Count)" | Should -Be '0 0'
            . $write (New-Summary)
            Get-Sum $st | Should -Be $script:One
        }
        # Half a file, no JSON, an empty file: none names a run, so none says the run did not happen. The whole file,
        # there again, adds nothing.
        foreach ($json in (New-Summary).Substring(0, 400), 'not a summary', '') {
            . $write $json
            Get-Sum $st | Should -Be $script:One
        }
        . $write (New-Summary)
        Get-Sum $st | Should -Be $script:One
        $st.evals.runs.Count | Should -Be 1
        # Another run writes over the file, billed to an API key: the first run still happened.
        . $write (New-Summary -Run 'other-run' -Billing 'api')
        Get-Sum $st | Should -Be $script:One
        # A third, billed to the plan: both count.
        $third = New-Summary -Run 'third-run' -Judge $null
        . $write $third
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        # The third run's summary with nothing left to count (dated as no run can be): its own count goes.
        . $write ($third -replace '2026-10-04T', '2026-12-25T')
        Get-Sum $st | Should -Be $script:One
        . $write $third
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        # A fourth run's, as uncountable, takes nothing from the third.
        . $write ((New-Summary -Run 'fourth-run') -replace '2026-10-04T', '2026-12-25T')
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        # On the branch: one summary now billed to an API key, the other deleted. The deleted run still happened.
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1'); 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2' -Judge $null) }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1' -Billing 'api') } -Remove 'routine-results/r2/a/summary.json'
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be '10,0,20,1000,100'
    }
    It 'reads a name that is also a dictionary member as a name, and leaves out a file with more than a harness writes' {
        $sum = { param($Json) $s = ConvertFrom-EvalSummary $Json; if ($s) { (@(0..4 | ForEach-Object { $i = $_; [long]($s.rows | ForEach-Object { $_.k[$i] } | Measure-Object -Sum).Sum }) -join ',') } else { 'none' } }
        & $sum (New-Summary -Judge $null -Agent ([ordered]@{ 'Count' = @(1, 0, 0, 1); 'Keys' = @(2, 0, 0, 2); 'claude-sonnet-5-5' = @(10, 20, 1000, 100) })) | Should -Be '13,0,20,1000,103'
        # A role may be named so too.
        $more = { param([string[]]$Roles) $o = New-Summary -Judge $null | ConvertFrom-Json -AsHashtable -Depth 12; foreach ($r in $Roles) { $o['usage']['measured'][$r] = $o['usage']['measured']['agent'] }; $o | ConvertTo-Json -Depth 12 }
        & $sum (& $more 'keys', 'count') | Should -Be '30,0,60,3000,300'
        # "Keys" and "Count" are no role's name, which is lower case, and do not stand in for the list of roles.
        & $sum (& $more 'Keys', 'Count') | Should -Be '10,0,20,1000,100'
        # Nine roles, nine models in a role, or 65 calls: not a harness's summary.
        & $sum (& $more (1..7 | ForEach-Object { "role$_" })) | Should -Be '80,0,160,8000,800'
        & $sum (& $more (1..8 | ForEach-Object { "role$_" })) | Should -Be 'none'
        $nine = [ordered]@{}
        foreach ($n in 1..9) { $nine["claude-sample-$n"] = @(1, 0, 0, 1) }
        & $sum (New-Summary -Judge $null -Agent $nine -Split @(0, 0)) | Should -Be 'none'
        $calls = @(1..65 | ForEach-Object { [ordered]@{ role = 'agent'; index = $_; started_at = '2026-10-04T10:01:00Z'; ended_at = '2026-10-04T10:02:00Z'; duration_ms = 1000 } })
        & $sum (New-Summary -Judge $null -Calls $calls) | Should -Be 'none'
        & $sum (New-Summary -Judge $null -Calls $calls[0..63]) | Should -Be '10,0,20,1000,100'
        # More rows than a harness's summary makes: 32 calls in as many five minutes, by six models and then by eight.
        $start = [datetime]::new(2026, 10, 4, 10, 0, 0, [DateTimeKind]::Utc)
        $spread = @(1..32 | ForEach-Object { [ordered]@{ role = 'agent'; index = $_; started_at = $start.AddMinutes(5 * $_ - 1).ToString('s') + 'Z'; ended_at = $start.AddMinutes(5 * $_).ToString('s') + 'Z'; duration_ms = 1000 } })
        $models = { param([int]$Count) $o = [ordered]@{}; foreach ($n in 1..$Count) { $o["claude-sample-$n"] = @(32, 0, 0, 32) }; $o }
        & $sum (New-Summary -Judge $null -Agent (& $models 6) -Split @(0, 0) -Calls $spread) | Should -Be '192,0,0,0,192'
        & $sum (New-Summary -Judge $null -Agent (& $models 8) -Split @(0, 0) -Calls $spread) | Should -Be 'none'
    }
    It 'takes a run id as long as the harness allows, and no name that ends in a newline' {
        (ConvertFrom-EvalSummary (New-Summary -Run ('r' * 128))).run.Length | Should -Be 128
        ConvertFrom-EvalSummary (New-Summary -Run ('r' * 129)) | Should -BeNullOrEmpty
        ConvertFrom-EvalSummary (New-Summary -Run "r1`n") | Should -BeNullOrEmpty
        (ConvertFrom-EvalSummary (New-Summary -Session "cse_SAMPLE0000000001`n")).session | Should -BeNullOrEmpty
        $s = ConvertFrom-EvalSummary (New-Summary -Agent @{ "claude-sonnet-5-5`n" = @(10, 20, 1000, 100) })
        # No model of that name: the role's calls stand under none.
        (@($s.rows | ForEach-Object { $_.model } | Sort-Object) -join ',') | Should -Be ',claude-haiku-5-5'
        # A role or an effort that ends in one is not a role or an effort.
        $odd = New-Summary | ConvertFrom-Json -AsHashtable -Depth 12
        $odd['usage']['measured']["extra`n"] = $odd['usage']['measured']['judge']
        $odd['harness']['effort'] = "high`n"
        $s = ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12)
        (@($s.rows | ForEach-Object { $_.role } | Sort-Object) -join ' ') | Should -Be 'agent judge'
        (@($s.rows | ForEach-Object { $_.effort } | Select-Object -Unique) -join '|') | Should -Be ''
        $odd['harness']['effort'] = 'high'
        (ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12)).rows[0].effort | Should -Be 'high'
        $settings = [pscustomobject]@{ evalRuns = @(
                [pscustomobject]@{ repo = "https://example.com/sample/results.git`n"; branch = 'results' },
                [pscustomobject]@{ repo = 'https://example.com/sample/results.git'; branch = "results`n" }) }
        @(Get-EvalRunRoots -Settings $settings -ConfigDir (New-Dir) 3>$null).Count | Should -Be 0
    }
    It 'takes a name only from a string, and a time that names no zone as UTC' {
        foreach ($odd in '5', 'true', '[ "r1" ]', '{ "a": "r1" }') {
            ConvertFrom-EvalSummary ((New-Summary -Run 'r1') -replace '"id":\s*"r1"', "`"id`": $odd") | Should -BeNullOrEmpty
        }
        (ConvertFrom-EvalSummary ((New-Summary) -replace '"session_id":\s*"[^"]+"', '"session_id": [ "cse_SAMPLE0000000001" ]')).session | Should -BeNullOrEmpty
        # How the run was billed and what the summary covers, each as a list of one word. The word itself stands
        # elsewhere in the file as a string, so the list is what decides.
        $odd = New-Summary -Run 'r1' | ConvertFrom-Json -AsHashtable -Depth 12
        $odd['agent']['billing'] = 'subscription'
        ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12) | Should -Not -BeNullOrEmpty
        $odd['run']['billing'] = @('subscription')
        ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12) | Should -BeNullOrEmpty
        $odd['run']['billing'] = 'subscription'; $odd['usage']['measured']['scope'] = @('trial')
        ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12) | Should -BeNullOrEmpty
        # Whatever zone this machine is in. Linux takes one for the length of the check, so that a machine on UTC, as
        # the one that runs these on every change is, would notice; Windows has no such setting and is tested as it is.
        $zone = $env:TZ
        try {
            if (-not $IsWindows) { $env:TZ = 'Asia/Tokyo'; [TimeZoneInfo]::ClearCachedData() }
            $plain = ConvertFrom-EvalSummary ((New-Summary) -replace '(T\d\d:\d\d:\d\d)Z"', '$1"')
            (@($plain.rows | ForEach-Object { $_.bucket } | Sort-Object) -join ' ') | Should -Be "$(ConvertTo-Epoch '2026-10-04T10:00:00Z') $(ConvertTo-Epoch '2026-10-04T10:05:00Z')"
        }
        finally { if (-not $IsWindows) { $env:TZ = $zone; [TimeZoneInfo]::ClearCachedData() } }
    }
    It 'takes a summary that begins with a byte-order mark, from the branch as from a folder' {
        $marked = "$([char]0xFEFF)" + (New-Summary -Run 'r1')
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = $marked }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $folder = New-Dir; Write-Summary $folder 'routine-results/r1/a/summary.json' $marked
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $folder) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
    }
    It 'keeps a summary counted while any file still holds it, and counts once one that moved or is kept in two places' {
        # Two folders hold the same summary. In one its run now says it was billed to an API key: the other holds it still.
        $dir = New-Dir; $other = New-Dir; $rel = 'routine-results/r1/a/summary.json'
        Write-Summary $dir $rel (New-Summary -Run 'r1'); Write-Summary $other $rel (New-Summary -Run 'r1')
        $st = New-TimelineState; $first = New-FolderRoot $dir; $second = New-FolderRoot $other; $second.key = 'k2'
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        Write-Summary $dir $rel (New-Summary -Run 'r1' -Billing 'api'); Set-WrittenAt (Join-Path $dir $rel) 10
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        Write-Summary $other $rel (New-Summary -Run 'r1' -Billing 'api'); Set-WrittenAt (Join-Path $other $rel) 20
        Read-Runs $st $first, $second | Should -Be $true
        $st.rows.Count | Should -Be 0
        $st.evals.runs.Count | Should -Be 0
        # No folder on its path is named by its run, as with a run of the harness on this machine. On the branch its
        # top folder is renamed: the same file in a new place.
        $local = 'sample-skill/20261004T100000Z/with/summary.json'
        $json = New-Summary -Run 'local-a' -Session ''
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ "results/$local" = $json }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        Add-Commit $repo @{ "archive/$local" = $json } -Remove "results/$local"
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $st.evals.runs.Count | Should -Be 1
        # Kept under two folders, below the run's own folder in both, then written again in one: the two files stand
        # at one place among the run's files, which holds one summary, as it was last read.
        $a = New-Dir; $b = New-Dir; $in = 'r1/a/summary.json'
        Write-Summary $a "deep/results/$in" (New-Summary -Run 'r1'); Write-Summary $b "results/$in" (New-Summary -Run 'r1')
        $st = New-TimelineState; $first = New-FolderRoot $a; $second = New-FolderRoot $b; $second.key = 'k2'
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        Write-Summary $b "results/$in" (New-Summary -Run 'r1' -Judge $null); Set-WrittenAt (Join-Path $b "results/$in") 30
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be '10,0,20,1000,100'
        $st.evals.runs.Count | Should -Be 1
        Set-WrittenAt (Join-Path $a "deep/results/$in") 40
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $st.evals.runs.Count | Should -Be 1
        # With no folder named by the run, files at different depths are two places. Written again in one, the summary
        # counts as that file now reads and as the other still reads, until the other is written again too.
        $a = New-Dir; $b = New-Dir
        Write-Summary $a "t1/$local" $json; Write-Summary $b $local $json
        $st = New-TimelineState; $first = New-FolderRoot $a; $second = New-FolderRoot $b; $second.key = 'k2'
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $later = New-Summary -Run 'local-a' -Session '' -Judge $null
        Write-Summary $b $local $later; Set-WrittenAt (Join-Path $b $local) 30
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        Write-Summary $a "t1/$local" $later; Set-WrittenAt (Join-Path $a "t1/$local") 40
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be '10,0,20,1000,100'
        $st.evals.runs.Count | Should -Be 1
    }
    It 'lets a file that another run has written over hold the first run''s summary no longer' {
        # Two folders hold one summary. Another run writes over the file in the first, billed to an API key (the second
        # time round, with nothing that can be counted): the first run still happened. Then that run says, in the
        # second folder, that it was billed to an API key: no file holds its summary any longer, so its count goes.
        foreach ($over in (New-Summary -Run 'other-run' -Billing 'api'), ((New-Summary -Run 'other-run') -replace '2026-10-04T', '2026-12-25T')) {
            $dir = New-Dir; $other = New-Dir; $rel = 'routine-results/r1/a/summary.json'
            Write-Summary $dir $rel (New-Summary -Run 'r1'); Write-Summary $other $rel (New-Summary -Run 'r1')
            $st = New-TimelineState; $first = New-FolderRoot $dir; $second = New-FolderRoot $other; $second.key = 'k2'
            Read-Runs $st $first, $second | Should -Be $true
            Write-Summary $dir $rel $over; Set-WrittenAt (Join-Path $dir $rel) 10
            Read-Runs $st $first, $second | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            Write-Summary $other $rel (New-Summary -Run 'r1' -Billing 'api'); Set-WrittenAt (Join-Path $other $rel) 20
            Read-Runs $st $first, $second | Should -Be $true
            $st.rows.Count | Should -Be 0
            "$($st.evals.runs.Count) $($st.evals.paths.Count) $($st.evals.slots.Count)" | Should -Be '0 0 0'
        }
    }
    It 'counts both of two files that changed places, and every trial when a copy of the newest moves on' {
        $one = New-Summary -Run 'r1'; $two = New-Summary -Run 'r1' -Agent @{ 'claude-sonnet-5-5' = @(700, 20, 1000, 100) } -Judge $null
        $p1 = 'routine-results/r1/s/with/trial-1/summary.json'; $p2 = 'routine-results/r1/s/with/trial-2/summary.json'
        # Two trials of one run change places, in a folder.
        $dir = New-Dir; Write-Summary $dir $p1 $one; Write-Summary $dir $p2 $two
        $st = New-TimelineState; $root = New-FolderRoot $dir
        Read-Runs $st $root | Should -Be $true
        Get-Sum $st | Should -Be '715,0,40,2000,207'
        Write-Summary $dir $p1 $two; Write-Summary $dir $p2 $one; Set-WrittenAt (Join-Path $dir $p1) 10; Set-WrittenAt (Join-Path $dir $p2) 20
        Read-Runs $st $root | Should -Be $true
        Get-Sum $st | Should -Be '715,0,40,2000,207'
        $st.evals.runs.Count | Should -Be 2
        # And on the branch.
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ $p1 = $one; $p2 = $two }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        Add-Commit $repo @{ $p1 = $two; $p2 = $one }
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be '715,0,40,2000,207'
        # A branch keeps each trial and, beside them, a copy of the newest: read before the trial, or after it.
        foreach ($name in 'a-latest', 'z-latest') {
            $copy = "routine-results/r1/s/with/$name/summary.json"
            $repo = New-ResultsRepo; $clone = New-Dir
            Add-Commit $repo @{ $p1 = $one; $copy = $one }
            $st = New-TimelineState
            Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            Add-Commit $repo @{ $p2 = $two; $copy = $two }
            Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
            Get-Sum $st | Should -Be '715,0,40,2000,207'
        }
    }
    It 'keeps a trial whose file is gone when a copy of it moves on, and so counts a moved file twice once its run writes it again' {
        # A branch keeps each trial and, beside them, a copy of the newest. The first trial's file is dropped, and then
        # the copy moves on to the second trial: the first trial still happened, and stays counted.
        $one = New-Summary -Run 'r1'; $two = New-Summary -Run 'r1' -Agent @{ 'claude-sonnet-5-5' = @(700, 20, 1000, 100) } -Judge $null
        $p1 = 'routine-results/r1/s/with/trial-1/summary.json'; $p2 = 'routine-results/r1/s/with/trial-2/summary.json'; $copy = 'routine-results/r1/s/with/latest/summary.json'
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ $p1 = $one; $copy = $one }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        Add-Commit $repo -Remove $p1
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
        Add-Commit $repo @{ $p2 = $two; $copy = $two }
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(40) | Should -Be $true
        Get-Sum $st | Should -Be '715,0,40,2000,207'
        # The same steps are a file that moved to another place among its run's files and was then written again by
        # its run. The reader cannot tell the two apart, and counts both versions (docs/eval-runs.md, "What it does not
        # cover"): a rule that let the file that is gone stand for nothing would lose the trial above.
        $was = 'routine-results/r1/s/with/summary.json'; $now = 'routine-results/r1/s/moved/summary.json'
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ $was = $one }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        Add-Commit $repo @{ $now = $one } -Remove $was
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        Add-Commit $repo @{ $now = (New-Summary -Run 'r1' -Judge $null) }
        Read-Runs $st (New-GitRoot $repo $clone) $script:Now.AddMinutes(40) | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
    }
    It 'takes a summary with other line ends for the same summary' {
        $local = 'sample-skill/20261004T100000Z/with/summary.json'
        $json = (New-Summary -Run 'local-a' -Session '') -replace "`r`n", "`n"
        $json.Contains("`n") | Should -Be $true
        $a = New-Dir; $b = New-Dir
        Write-Summary $a "results/$local" $json; Write-Summary $b $local ($json -replace "`n", "`r`n")
        $st = New-TimelineState; $first = New-FolderRoot $a; $second = New-FolderRoot $b; $second.key = 'k2'
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be $script:One
        $st.evals.runs.Count | Should -Be 1
    }
    It 'counts every summary once through any order of copies, moves, files changing places and other runs writing over them' {
        # No run writes its own summary again here, so nothing takes a count back: every summary ever written stays
        # counted, once. Each has its own power of two as input tokens, so the sum says exactly which are counted.
        $stamp = [datetime]::new(2026, 10, 4, 11, 0, 0, [DateTimeKind]::Utc)
        foreach ($seed in 1..6) {
            $rng = [Random]::new($seed)
            $dirs = @((New-Dir), (New-Dir)); $roots = @((New-FolderRoot $dirs[0]), (New-FolderRoot $dirs[1])); $roots[1].key = 'k2'
            $st = New-TimelineState
            $files = [Collections.Generic.List[object]]::new(); $ever = [Collections.Generic.HashSet[long]]::new(); $c = @{ tick = 0; made = 0 }
            $write = {
                param($File)
                $json = if ($File.n) { New-Summary -Run $File.run -Judge $null -Agent @{ 'claude-sonnet-5-5' = @($File.n, 20, 1000, 100) } } else { 'not a summary' }
                Write-Summary $dirs[$File.root] $File.rel $json
                [IO.File]::SetLastWriteTimeUtc((Join-Path $dirs[$File.root] $File.rel), $stamp.AddSeconds(++$c.tick))
                if ($File.n) { $null = $ever.Add([long]$File.n) }
            }
            foreach ($step in 1..14) {
                $live = @($files | Where-Object { $_.n })
                $op = if ($files.Count -lt 2) { 0 } else { $rng.Next(7) }
                $id = ++$c.made
                switch ($op) {
                    { $_ -in 0, 6 } {
                        # A new trial: below its run's folder, or with no folder named by the run.
                        $run = 'r' + $rng.Next(3)
                        $rel = if ($rng.Next(2)) { "results/$run/t$id/summary.json" } else { "local/t$id/with/summary.json" }
                        $f = @{ root = $rng.Next(2); rel = $rel; run = $run; n = [long][Math]::Pow(2, $id) }
                        $files.Add($f); & $write $f
                    }
                    1 {
                        # A copy, at another place under the other folder.
                        if (-not $live.Count) { break }
                        $from = $live[$rng.Next($live.Count)]
                        $f = @{ root = 1 - $from.root; rel = "copies/c$id/summary.json"; run = $from.run; n = $from.n }
                        $files.Add($f); & $write $f
                    }
                    2 {
                        # Moved: gone from where it was, the same text somewhere new.
                        if (-not $live.Count) { break }
                        $f = $live[$rng.Next($live.Count)]
                        Remove-Item -LiteralPath (Join-Path $dirs[$f.root] $f.rel)
                        $f.rel = if ($rng.Next(2)) { "results/$($f.run)/m$id/summary.json" } else { "moved/m$id/summary.json" }
                        & $write $f
                    }
                    3 {
                        # Two files of one run change places.
                        if (-not $live.Count) { break }
                        $a = $live[$rng.Next($live.Count)]
                        $b = @($live | Where-Object { $_.run -ceq $a.run -and $_.n -ne $a.n }) | Select-Object -First 1
                        if (-not $b) { break }
                        $n = $a.n; $a.n = $b.n; $b.n = $n
                        & $write $a; & $write $b
                    }
                    4 {
                        # No longer anything that can be read.
                        $f = $files[$rng.Next($files.Count)]; $f.n = 0L
                        & $write $f
                    }
                    5 {
                        # Another run writes its own summary over the file.
                        $f = $files[$rng.Next($files.Count)]; $f.run = "x$id"; $f.n = [long][Math]::Pow(2, $id)
                        & $write $f
                    }
                }
                Read-Runs $st $roots | Should -Be $true
                $sum = 0L; foreach ($n in $ever) { $sum += $n }
                Get-Sum $st | Should -Be "$sum,0,$(20 * $ever.Count),$(1000 * $ever.Count),$(100 * $ever.Count)" -Because "seed $seed, step $step, change $op"
                $st.evals.runs.Count | Should -Be $ever.Count
            }
        }
    }
    It 'counts each file as its run last had it, through rewrites, a change of billing and files that cannot be read' {
        # One folder and no copies: what counts is what each file's run last wrote there as a plan-billed trial, and
        # what an earlier run had written there before another run took the file over.
        $stamp = [datetime]::new(2026, 10, 4, 11, 0, 0, [DateTimeKind]::Utc)
        foreach ($seed in 1..6) {
            $rng = [Random]::new($seed)
            $dir = New-Dir; $root = New-FolderRoot $dir
            $st = New-TimelineState
            $files = [Collections.Generic.List[object]]::new(); $counted = [Collections.Generic.HashSet[long]]::new(); $c = @{ tick = 0; made = 0 }
            $write = {
                param($File, [string]$Json)
                Write-Summary $dir $File.rel $Json
                [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $File.rel), $stamp.AddSeconds(++$c.tick))
            }
            $whole = { param($File) New-Summary -Run $File.run -Judge $null -Agent @{ 'claude-sonnet-5-5' = @($File.n, 20, 1000, 100) } }
            foreach ($step in 1..14) {
                $op = if (-not $files.Count) { 0 } else { $rng.Next(6) }
                $id = ++$c.made
                $f = if ($files.Count) { $files[$rng.Next($files.Count)] }
                switch ($op) {
                    { $_ -in 0, 5 } {
                        $run = 'r' + $rng.Next(3)
                        $rel = if ($rng.Next(2)) { "results/$run/t$id/summary.json" } else { "local/t$id/with/summary.json" }
                        $f = @{ rel = $rel; run = $run; n = [long][Math]::Pow(2, $id) }
                        $files.Add($f); $null = $counted.Add($f.n); & $write $f (& $whole $f)
                    }
                    1 {
                        # Its run writes it again: the new one in place of the old.
                        $null = $counted.Remove($f.n); $f.n = [long][Math]::Pow(2, $id); $null = $counted.Add($f.n)
                        & $write $f (& $whole $f)
                    }
                    2 {
                        # Its run says it was billed to an API key.
                        $null = $counted.Remove($f.n); $f.n = 0L
                        & $write $f (New-Summary -Run $f.run -Billing 'api')
                    }
                    3 {
                        # Cut off half way: nothing is known, and nothing changes.
                        & $write $f (New-Summary -Run $f.run).Substring(0, 400)
                    }
                    4 {
                        # Another run takes the file over: what the earlier run had there stays counted for good.
                        $f.run = "x$id"; $f.n = [long][Math]::Pow(2, $id); $null = $counted.Add($f.n)
                        & $write $f (& $whole $f)
                    }
                }
                Read-Runs $st $root | Should -Be $true
                $sum = 0L; foreach ($n in $counted) { $sum += $n }
                Get-Sum $st | Should -Be "$sum,0,$(20 * $counted.Count),$(1000 * $counted.Count),$(100 * $counted.Count)" -Because "seed $seed, step $step, change $op"
                $st.evals.runs.Count | Should -Be $counted.Count
            }
        }
    }
    It 'reads on when the branch names something that is no file where a summary would be' {
        $repo = New-ResultsRepo; $clone = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo $clone) | Should -Be $true
        # A submodule's entry, naming a commit no clone of this branch holds, beside one new summary.
        Write-Summary $repo 'routine-results/r2/a/summary.json' (New-Summary -Run 'r2' -Judge $null)
        Invoke-FixtureGit $repo add -A
        Invoke-FixtureGit $repo update-index --add --cacheinfo '160000,1111111111111111111111111111111111111111,vendor/thing/summary.json'
        # And a link's entry, whose content (where it points) is the text of a third run's summary.
        $text = Join-Path (New-Dir) 'text'; [IO.File]::WriteAllText($text, (New-Summary -Run 'r3'))
        $blob = [string](git -C $repo hash-object -w -- $text)
        $blob | Should -Match '^[0-9a-f]{40,64}$'
        Invoke-FixtureGit $repo update-index --add --cacheinfo "120000,$blob,links/r3/a/summary.json"
        Invoke-FixtureGit $repo commit --quiet -m sample
        $root = New-GitRoot $repo $clone
        Read-Runs $st $root $script:Now.AddMinutes(20) | Should -Be $true
        $root.ok | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        $st.evals.roots['k1'].Contains('fails') | Should -Be $false
        # A first read, which lists every file, leaves both out as well.
        $st = New-TimelineState
        Read-Runs $st (New-GitRoot $repo (New-Dir)) | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
    }
    It 'reads a clone that holds only the branch''s latest commit, as one fetched over the network does' {
        # A file:// address has --depth kept, as https does; a plain path is copied whole.
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r0/a/summary.json' = (New-Summary -Run 'r0') }
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $root = New-GitRoot $repo $dir; $root.repo = 'file:///' + ($repo -replace '\\', '/').TrimStart('/')
        $st = New-TimelineState
        Read-Runs $st $root | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
        Test-Path -LiteralPath (Join-Path $root.clone 'shallow') | Should -Be $true
        # Two commits on: the one read last is still in the clone to compare with, and only what changed is read.
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        Add-Commit $repo @{ 'routine-results/r3/a/summary.json' = (New-Summary -Run 'r3'); 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1' -Judge $null) }
        $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(20) | Should -Be $true
        Get-Sum $st | Should -Be '55,0,80,4000,421'
        $st.evals.runs.Count | Should -Be 4
    }
    It 'takes a harness call for none of the session''s own, whatever its effort says' {
        # `advisor` in a row's effort field is the collector's own mark: a summary cannot set it.
        $odd = New-Summary | ConvertFrom-Json -AsHashtable -Depth 12
        $odd['harness']['effort'] = 'advisor'
        (@((ConvertFrom-EvalSummary ($odd | ConvertTo-Json -Depth 12)).rows | ForEach-Object { $_.effort } | Select-Object -Unique) -join '|') | Should -Be ''
        # And a harness row that had it all the same is still no advisor's call of the session.
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        foreach ($key in @($st.rows.Keys)) { $p = $key.Split('|'); $p[4] = 'advisor'; $row = $st.rows[$key]; $st.rows.Remove($key); $st.rows[($p -join '|')] = $row }
        $st.rows["$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$script:Sid||claude-opus-5-5|high|0"] = @{ n = 1; k = @(60, 200, 0, 2000, 40); tools = @{}; skills = @() }
        $item = @{ id = $script:Sid; created_at = '2026-10-04T09:00:00Z'; last_event_at = '2026-10-04T11:00:00Z'; environment_kind = 'anthropic_cloud'
            external_metadata = @{ last_served_model = 'claude-opus-5-5'; usage = @{ input_tokens = 100; cache_write_tokens = 200; cache_read_tokens = 3000; output_tokens = 40 } } }
        $none = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        Update-ServiceGaps -State $st -Listed @(@{ id = $script:Sid; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); item = $item; routine = $true }) -Here $none -Now $script:Now.ToUnixTimeSeconds()
        # Asked of the table itself: a list made of nothing still counts one.
        $st.gaps.Contains($script:Sid) | Should -Be $true
        ($st.gaps[$script:Sid].segs[0][2..5] -join ',') | Should -Be '40,0,1000,0'
    }
    It 'puts a clone back in its place when the making of a new one stopped between its two moves' {
        $repo = New-ResultsRepo; $dir = New-Dir; $away = "$repo-away"
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root | Should -Be $true
        # Stopped after the first move, with the new clone whole beside the old: the new one takes the place, on a
        # run that asks the source nothing.
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2' -Judge $null) }
        Invoke-FixtureGit $repo clone --quiet --bare --branch results . "$($root.clone).new"
        Move-Item -LiteralPath $root.clone -Destination "$($root.clone).old"
        Read-Runs $st $root $script:Now.AddMinutes(5) | Should -Be $true
        Test-Path -LiteralPath (Join-Path $root.clone 'HEAD') | Should -Be $true
        Test-Path -LiteralPath "$($root.clone).new" | Should -Be $false
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        # What is left of the old one goes when the source is next asked.
        Read-Runs $st $root $script:Now.AddMinutes(20) | Should -Be $true
        Test-Path -LiteralPath "$($root.clone).old" | Should -Be $false
        # Stopped with no new clone beside it, and the source out of reach when it is next asked: the old one is back.
        Move-Item -LiteralPath $root.clone -Destination "$($root.clone).old"
        Rename-Item -LiteralPath $repo -NewName (Split-Path $away -Leaf)
        $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(40) 3>$null | Should -Be $false
        Test-Path -LiteralPath (Join-Path $root.clone 'HEAD') | Should -Be $true
        Test-Path -LiteralPath "$($root.clone).old" | Should -Be $false
        Get-Sum $st | Should -Be '25,0,40,2000,207'
    }
    It 'does not hold a read that ran out of time against the clone, or read every file when listing the changes did' {
        # One mock for every git call, which hands each to the real one unless it is the one made slow.
        $script:RealGit = InModuleScope Timeline { Get-Command Invoke-GuidanceGit -CommandType Function }
        $script:Slow = ''; $script:Trees = 0
        Mock -ModuleName Timeline Invoke-GuidanceGit {
            if ($Arguments -contains 'ls-tree') { $script:Trees++ }
            if (($script:Slow -eq 'files' -and $Arguments -contains '--batch') -or ($script:Slow -eq 'changes' -and $Arguments -contains 'diff-tree')) { throw [TimeoutException]::new('git ran out of time') }
            , (& $script:RealGit -Arguments $Arguments -Deadline $Deadline -Given $Given)
        }
        $repo = New-ResultsRepo; $dir = New-Dir
        Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1') }
        $st = New-TimelineState; $root = New-GitRoot $repo $dir
        Read-Runs $st $root | Should -Be $true
        Add-Commit $repo @{ 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2') }
        # Reading the files runs out of time: the branch is not read, and that is not the clone's fault.
        $script:Slow = 'files'
        Read-Runs $st $root $script:Now.AddMinutes(20) 3>$null | Should -Be $false
        $st.evals.roots['k1'].Contains('fails') | Should -Be $false
        Get-Sum $st | Should -Be $script:One
        # Listing what changed runs out of time: every file of the branch is not asked for in its stead.
        $script:Slow = 'changes'; $script:Trees = 0; $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(25) 3>$null | Should -Be $false
        $script:Trees | Should -Be 0
        $st.evals.roots['k1'].Contains('fails') | Should -Be $false
        # With time again, it is read.
        $script:Slow = ''; $root.ok = $true
        Read-Runs $st $root $script:Now.AddMinutes(30) | Should -Be $true
        Get-Sum $st | Should -Be '30,0,40,2000,214'
    }
    It 'tells two folders'' files apart by folder as well as by path, in a state that kept no such record yet' {
        $a = New-Dir; $b = New-Dir; $rel = 'results/shared/a/summary.json'
        Write-Summary $a $rel (New-Summary -Run 'ra'); Write-Summary $b $rel (New-Summary -Run 'rb' -Judge $null)
        $st = New-TimelineState; $st['evals'] = @{ roots = @{}; runs = @{} }
        $first = New-FolderRoot $a; $second = New-FolderRoot $b; $second.key = 'k2'
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be '25,0,40,2000,207'
        $st.evals.paths.Count | Should -Be 2
        Write-Summary $a $rel (New-Summary -Run 'ra' -Billing 'api'); Set-WrittenAt (Join-Path $a $rel) 30
        Read-Runs $st $first, $second | Should -Be $true
        Get-Sum $st | Should -Be '10,0,20,1000,100'
    }
    It 'files no call in a week that is sealed, and leaves a row of one as it was' {
        # The daily files begin on Monday the 21st of September. One call ended the evening before, the other today.
        $calls = @(
            [ordered]@{ role = 'agent'; index = 0; started_at = '2026-09-20T23:40:00Z'; ended_at = '2026-09-20T23:50:00Z'; duration_ms = 60000 },
            [ordered]@{ role = 'agent'; index = 1; started_at = '2026-10-04T10:01:00Z'; ended_at = '2026-10-04T10:02:00Z'; duration_ms = 60000 })
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary -Judge $null -Calls $calls)
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        Get-Sum $st | Should -Be '5,0,10,500,50'
        $from = ConvertTo-Epoch '2026-09-21T00:00:00Z'
        @($st.rows.Keys | Where-Object { [long]$_.Split('|')[0] -lt $from }).Count | Should -Be 0
        # Counted a week earlier, when both of its calls were in the open weeks: the evening of the 20th, and the 22nd.
        $calls[1].started_at = '2026-09-22T10:01:00Z'; $calls[1].ended_at = '2026-09-22T10:02:00Z'
        $dir = New-Dir; $path = Join-Path $dir $script:Rel; $root = New-FolderRoot $dir
        Write-Summary $dir $script:Rel (New-Summary -Judge $null -Calls $calls)
        $st = New-TimelineState
        Read-Runs $st $root ([datetimeoffset]'2026-09-27T12:00:00Z') | Should -Be $true
        Get-Sum $st | Should -Be '10,0,20,1000,100'
        # Written again once the 20th is in a sealed week: that call's row stays as it was, and the other is replaced.
        Write-Summary $dir $script:Rel (New-Summary -Judge $null -Calls $calls -Agent @{ 'claude-sonnet-5-5' = @(30, 20, 1000, 100) }); Set-WrittenAt $path 30
        Read-Runs $st $root | Should -Be $true
        Get-Sum $st | Should -Be '20,0,20,1000,100'
        # No longer counting at all: the open week's row goes, the sealed week's stays.
        Write-Summary $dir $script:Rel (New-Summary -Billing 'api'); Set-WrittenAt $path 40
        Read-Runs $st $root | Should -Be $true
        Get-Sum $st | Should -Be '5,0,10,500,50'
    }
    It 'lists a folder from where the open weeks begin, not only the last days' {
        # Seven days back from the tests' "now" is a Sunday; the daily files begin the Monday before it, the 21st.
        $dir = New-Dir; $rel = 'routine-results/r1/a/summary.json'
        Write-Summary $dir $rel ((New-Summary -Run 'r1') -replace '2026-10-04T', '2026-09-22T')
        [IO.File]::SetLastWriteTimeUtc((Join-Path $dir $rel), [datetime]::new(2026, 9, 22, 11, 0, 0, [DateTimeKind]::Utc))
        $st = New-TimelineState
        Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
        Get-Sum $st | Should -Be $script:One
    }
    It 'names a session that a summary put on record from the session list' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        $st.sessions[$script:Sid].bare | Should -Be $true
        $item = @{ id = $script:Sid; title = 'Sample eval session'; created_at = '2026-10-04T09:00:00Z'; environment_kind = 'anthropic_cloud'; trigger_id = 'trig_SAMPLE01'; config = @{ origin = 'sample-trigger' } }
        $none = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        Update-ServiceGaps -State $st -Listed @(@{ id = $script:Sid; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); item = $item; routine = $true }) -Here $none -Now $script:Now.ToUnixTimeSeconds()
        $s = $st.sessions[$script:Sid]
        $s.title | Should -Be 'Sample eval session'
        $s.kind | Should -Be 'Routine'
        $s.scheduled | Should -Be $true
        $s.Contains('bare') | Should -Be $false
        # A session with a record of its own is left as it is.
        $st.sessions[$script:Sid].title = 'Sample title of its own'
        Update-ServiceGaps -State $st -Listed @(@{ id = $script:Sid; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); item = $item; routine = $true }) -Here $none -Now $script:Now.ToUnixTimeSeconds()
        $st.sessions[$script:Sid].title | Should -Be 'Sample title of its own'
    }
    It 'reads its sources from the config: a repository over https with a branch, or one folder' {
        $folder = New-Dir; $config = New-Dir
        $settings = [pscustomobject]@{ evalRuns = @(
                [pscustomobject]@{ repo = 'https://example.com/sample/results.git'; branch = 'persistent/sample-results' },
                [pscustomobject]@{ path = $folder }, [pscustomobject]@{ wsl = '~/sample-results' },
                [pscustomobject]@{ repo = 'ext::sh -c sample'; branch = 'main' }, [pscustomobject]@{ repo = 'https://example.com/sample/results.git'; branch = '--upload-pack=sample' },
                [pscustomobject]@{ repo = 'https://example.com/sample/results.git' }, [pscustomobject]@{ path = $folder; wsl = '/x' }, [pscustomobject]@{ path = (Join-Path $folder 'none') }) }
        $roots = @(Get-EvalRunRoots -Settings $settings -ConfigDir $config -ResolveWsl { param($Dir) @{ running = $false; found = @() } } 3>$null)
        ($roots | ForEach-Object { "$($_.kind):$($_.ok)" }) -join ' ' | Should -Be 'git:True folder:True folder:False'
        $roots[0].clone | Should -BeLike (Join-Path $config 'eval-runs-*.git')
        $roots[0].every | Should -Be 15
        $roots[1].path | Should -Be (Resolve-Path -LiteralPath $folder).ProviderPath
        @(Get-EvalRunRoots -Settings ([pscustomobject]@{}) -ConfigDir $config).Count | Should -Be 0
    }
    It 'takes no branch that climbs out of its name, eight sources at most, and a day at most between fetches' {
        $config = New-Dir
        $entry = { param($Branch, $Every) [pscustomobject]@{ repo = 'https://example.com/sample/results.git'; branch = $Branch; everyMinutes = $Every } }
        @(Get-EvalRunRoots -Settings ([pscustomobject]@{ evalRuns = @((& $entry 'a/../b' 15), (& $entry 'results..old' 15)) }) -ConfigDir $config 3>$null).Count | Should -Be 0
        $roots = @(Get-EvalRunRoots -Settings ([pscustomobject]@{ evalRuns = @((& $entry 'results' 100000), (& $entry 'results' 0), (& $entry 'results' 'soon')) }) -ConfigDir $config)
        ($roots | ForEach-Object { $_.every }) -join ' ' | Should -Be '1440 15 15'
        $many = @(1..9 | ForEach-Object { & $entry "results$_" 15 })
        @(Get-EvalRunRoots -Settings ([pscustomobject]@{ evalRuns = $many }) -ConfigDir $config 3>$null).Count | Should -Be 8
    }
    It 'leaves harness calls out of what a session''s own log adds up to' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        # The session's own log is short of what the service counted for it; the harness calls are no part of either.
        $st.rows["$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$script:Sid||claude-opus-5-5|high|0"] = @{ n = 1; k = @(60, 200, 0, 2000, 40); tools = @{}; skills = @() }
        $item = @{ id = $script:Sid; created_at = '2026-10-04T09:00:00Z'; last_event_at = '2026-10-04T11:00:00Z'; environment_kind = 'anthropic_cloud'
            external_metadata = @{ last_served_model = 'claude-opus-5-5'; usage = @{ input_tokens = 100; cache_write_tokens = 200; cache_read_tokens = 3000; output_tokens = 40 } } }
        $none = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        Update-ServiceGaps -State $st -Listed @(@{ id = $script:Sid; at = (ConvertTo-Epoch '2026-10-04T11:00:00Z'); item = $item; routine = $true }) -Here $none -Now $script:Now.ToUnixTimeSeconds()
        @($st.gaps[$script:Sid].segs).Count | Should -Be 1
        ($st.gaps[$script:Sid].segs[0][2..5] -join ',') | Should -Be '40,0,1000,0'
    }
    It 'publishes the mark on the role, and keeps a ledger run whose session has only harness calls on record' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        $ledger = @{ start = (ConvertTo-Epoch '2026-10-04T10:00:00Z'); end = (ConvertTo-Epoch '2026-10-04T10:10:00Z'); name = 'Sample routine'; model = 'claude-opus-5-5'; usd = 0.25; id = $script:Sid }
        $make = { ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @($ledger) } -Roots @() -Complete $true -Now $script:Now }
        $doc = & $make
        $doc.rows.Count | Should -Be 2
        ($doc.agents | ForEach-Object { "$($_.type):$($_.harness)" } | Sort-Object) -join ' ' | Should -Be 'agent:True judge:True'
        $doc.rows[0][11] | Should -Be (Get-CallPoints -Weights (Get-TimelineWeights) -Model 'claude-sonnet-5-5' -Tokens ([long[]]@(10, 0, 20, 1000, 100))).points
        $doc.routines.Count | Should -Be 1
        # Once the session's own log is counted, the ledger's price for it would count it twice.
        $st.rows["$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$script:Sid||claude-opus-5-5|high|0"] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        (& $make).routines.Count | Should -Be 0
        # A subagent carries no such mark.
        $st.agents['abc123'] = @{ type = 'Explore'; desc = 'Sample' }
        $st.rows["$((ConvertTo-Epoch '2026-10-04T10:00:00Z'))|$script:Sid|abc123|claude-opus-5-5|high|0"] = @{ n = 1; k = @(1, 0, 0, 0, 1); tools = @{}; skills = @() }
        @((& $make).agents | Where-Object { $_.type -eq 'Explore' })[0].Contains('harness') | Should -Be $false
    }
    It 'forgets a run with its rows, by age, and reads everything again after a rebuild' {
        $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary)
        $st = New-TimelineState
        $null = Read-Runs $st (New-FolderRoot $dir)
        $st.evals.runs.Count | Should -Be 1
        Remove-OldTimelineData $st $script:Now -ArchiveDir (Join-Path $dir 'archive')
        $st.evals.runs.Count | Should -Be 1
        "$($st.evals.paths.Count) $($st.evals.slots.Count)" | Should -Be '1 1'
        Remove-OldTimelineData $st $script:Now.AddDays(60) -ArchiveDir (Join-Path $dir 'archive')
        $st.evals.runs.Count | Should -Be 0
        "$($st.evals.paths.Count) $($st.evals.slots.Count)" | Should -Be '0 0'
        $st.rows.Count | Should -Be 0
        $again = New-TimelineState
        $null = Read-Runs $again (New-FolderRoot $dir)
        $again.ctx_rebuild = $null
        Start-ContextRebuild $again
        $again.rows.Count | Should -Be 0
        $null = Read-Runs $again (New-FolderRoot $dir)
        Get-Sum $again | Should -Be '15,0,20,1000,107'
        # Of two runs, one from before what the state keeps: only it goes, with the file and the place that stood for it.
        Write-Summary $dir 'routine-results/r2/a/summary.json' (New-Summary -Run 'r2' -Judge $null)
        $two = New-TimelineState
        $null = Read-Runs $two (New-FolderRoot $dir)
        $two.evals.runs.Count | Should -Be 2
        $old = @($two.evals.runs.Keys)[0]; $two.evals.runs[$old].t = 0
        Remove-OldTimelineData $two $script:Now -ArchiveDir (Join-Path $dir 'archive')
        "$($two.evals.runs.Count) $($two.evals.paths.Count) $($two.evals.slots.Count)" | Should -Be '1 1 1'
        $two.evals.runs.Contains($old) | Should -Be $false
        (@($two.evals.paths.Values | ForEach-Object { $_.v }) + @($two.evals.slots.Values)) | Should -Not -Contain $old
    }
    It 'reads the folders the config names on a collector run, and names the source among what was read' {
        $dir = New-Dir; $folder = Join-Path $dir 'results'
        Write-Summary $folder $script:Rel (New-Summary)
        $config = [pscustomobject]@{ timeline = [pscustomobject]@{ days = 7; evalRuns = @([pscustomobject]@{ path = $folder }) } }
        Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $script:Now -Roots @() -NoPublish
        $json = Get-Content -Raw (Join-Path $dir 'timeline.json')
        $json.Contains('SECRET') | Should -Be $false
        (Get-Content -Raw (Join-Path $dir 'timeline-state.json')).Contains('SECRET') | Should -Be $false
        $doc = $json | ConvertFrom-Json
        $doc.rows.Count | Should -Be 2
        $doc.sessions[0].surface | Should -Be 'cloud'
        ($doc.roots | ForEach-Object { "$($_.name):$($_.ok)" }) -join ' ' | Should -Be 'eval runs:True'
        $doc.pending_files | Should -Be 0
        $doc.complete | Should -Be $true
    }

    Context 'What a run tested, and in which arm' {
        BeforeAll {
            # A summary with top-level fields set, or taken out ($null).
            function Edit-Summary([string]$Json, [hashtable]$Set) {
                $o = $Json | ConvertFrom-Json -AsHashtable -Depth 12
                foreach ($k in $Set.Keys) { if ($null -eq $Set[$k]) { $o.Remove($k) } else { $o[$k] = $Set[$k] } }
                $o | ConvertTo-Json -Depth 12
            }
            function Get-Tested($Agents) { (@($Agents | ForEach-Object { "$($_['type']):$($_['subject'])/$($_['target'])/$($_['arm'])" } | Sort-Object) -join ' ') }
            # The state as the form before this one left it: an entry per run and role that says nothing more, a
            # record that names no form, and no word of the form a source was read in.
            function ConvertTo-EarlierForm($State) {
                foreach ($aid in @($State.agents.Keys)) {
                    $a = $State.agents[$aid]
                    $sid = (@($State.rows.Keys | Where-Object { $_.Split('|')[2] -eq $aid })[0]).Split('|')[1]
                    $run = $a.desc.Substring($a.desc.IndexOf(' ') + 1)
                    $old = (Get-TestHash "harness|$sid|$run|$($a.type)").ToLowerInvariant()
                    $State.agents.Remove($aid)
                    $State.agents[$old] = @{ type = $a.type; desc = $a.desc; harness = $true }
                    foreach ($map in @($State.rows) + @($State.evals.runs.Values | ForEach-Object { $_.r })) {
                        foreach ($key in @($map.Keys | Where-Object { $_.Split('|')[2] -eq $aid })) {
                            $p = $key.Split('|'); $p[2] = $old
                            $map[($p -join '|')] = $map[$key]; $map.Remove($key)
                        }
                    }
                }
                foreach ($record in $State.evals.runs.Values) { $record.Remove('f') }
                $State.evals.Remove('forms')
            }
        }
        It 'says a skill''s name or a guidance section''s id, with the arm, on each harness entry' {
            $dir = New-Dir
            Write-Summary $dir $script:Rel (New-Summary)
            Write-Summary $dir 'routine-results/r2/guidance/a/summary.json' (Edit-Summary (New-Summary -Run 'r2' -Judge $null) @{ skill = $null; subject = 'guidance'; section = 'sample-section'; arm = 'with_guidance_full' })
            $st = New-TimelineState
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Get-Tested $st.agents.Values | Should -Be 'agent:guidance/sample-section/with_guidance_full agent:skill/sample-skill/with judge:skill/sample-skill/with'
            $doc = ConvertTo-TimelineDocument -State $st -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 7
            Get-Tested $doc.agents | Should -Be 'agent:guidance/sample-section/with_guidance_full agent:skill/sample-skill/with judge:skill/sample-skill/with'
            (@($doc.agents | ForEach-Object { $_['harness'] }) -join ' ') | Should -Be 'True True True'
        }
        It 'takes no name that is not one, and counts the calls all the same' {
            $read = { param($Set) $s = ConvertFrom-EvalSummary (Edit-Summary (New-Summary) $Set); "$($s.subject)/$($s.target)/$($s.arm) $(@($s.rows).Count)" }
            & $read @{} | Should -Be 'skill/sample-skill/with 2'
            & $read @{ skill = 'sample-bundle:sample-skill' } | Should -Be 'skill/sample-bundle:sample-skill/with 2'
            & $read @{ skill = ('s' * 80) } | Should -Be "skill/$('s' * 80)/with 2"
            & $read @{ skill = ('s' * 81) } | Should -Be '//with 2'
            & $read @{ skill = "sample-skill`n" } | Should -Be '//with 2'
            & $read @{ skill = 'sample skill' } | Should -Be '//with 2'
            & $read @{ skill = 7 } | Should -Be '//with 2'
            & $read @{ skill = @('sample-skill') } | Should -Be '//with 2'
            & $read @{ skill = $null } | Should -Be '//with 2'
            & $read @{ arm = ('a' * 48) } | Should -Be "skill/sample-skill/$('a' * 48) 2"
            & $read @{ arm = ('a' * 49) } | Should -Be 'skill/sample-skill/ 2'
            & $read @{ arm = "with`n" } | Should -Be 'skill/sample-skill/ 2'
            & $read @{ arm = $null } | Should -Be 'skill/sample-skill/ 2'
            # The guidance is the subject only where the summary says so in that word, and a section is then the one
            # name: the skill named beside it is not what was tested.
            & $read @{ subject = 'guidance'; section = 'sample-section' } | Should -Be 'guidance/sample-section/with 2'
            & $read @{ subject = 'guidance' } | Should -Be '//with 2'
            & $read @{ subject = 'guidance'; section = @('sample-section') } | Should -Be '//with 2'
            & $read @{ subject = 'Guidance'; section = 'sample-section' } | Should -Be 'skill/sample-skill/with 2'
        }
        It 'keeps one run''s arms apart, each role''s calls under the arm they were made for' {
            $dir = New-Dir
            Write-Summary $dir 'routine-results/r1/sample-skill/case/with/summary.json' (Edit-Summary (New-Summary -Run 'r1' -Judge $null) @{ arm = 'with_skill' })
            Write-Summary $dir 'routine-results/r1/sample-skill/case/without/summary.json' (Edit-Summary (New-Summary -Run 'r1' -Judge $null -Agent @{ 'claude-sonnet-5-5' = @(1, 0, 0, 1) } -Split @(0, 0)) @{ arm = 'without_skill' })
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            Get-Tested $st.agents.Values | Should -Be 'agent:skill/sample-skill/with_skill agent:skill/sample-skill/without_skill'
            $st.rows.Count | Should -Be 2
            Get-Sum $st | Should -Be '11,0,20,1000,101'
        }
        It 'files a folder''s summaries once more where they were filed before a row said what was tested, and counts nothing twice' {
            $dir = New-Dir
            Write-Summary $dir $script:Rel (New-Summary)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            ConvertTo-EarlierForm $st
            Get-Tested $st.agents.Values | Should -Be 'agent:// judge://'
            $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            $st.rows.Count | Should -Be 2
            $used = @($st.rows.Keys | ForEach-Object { $st.agents[$_.Split('|')[2]] })
            Get-Tested $used | Should -Be 'agent:skill/sample-skill/with judge:skill/sample-skill/with'
            (@($st.evals.runs.Values | ForEach-Object { $_.f }) -join ' ') | Should -Be '4'
            $st.evals.forms['k1'] | Should -Be 4
            # And not again: the file is as it was read.
            Mock -ModuleName Timeline Add-EvalSummary { }
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Should -Invoke -ModuleName Timeline Add-EvalSummary -Times 0 -Exactly
            Get-Sum $st | Should -Be $script:One
        }
        It 'reads a branch from its start once more for the same, and a state with nothing filed in an earlier form not at all' {
            $repo = New-ResultsRepo; $dir = New-Dir
            Add-Commit $repo @{ 'routine-results/r1/a/summary.json' = (New-Summary -Run 'r1'); 'routine-results/r2/a/summary.json' = (New-Summary -Run 'r2' -Session 'cse_SAMPLE0000000002') }
            $st = New-TimelineState
            Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
            $head = $st.evals.roots['k1'].head
            ConvertTo-EarlierForm $st
            Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
            Get-Sum $st | Should -Be '30,0,40,2000,214'
            $st.rows.Count | Should -Be 4
            $used = @($st.rows.Keys | ForEach-Object { $st.agents[$_.Split('|')[2]] })
            Get-Tested $used | Should -Be 'agent:skill/sample-skill/with agent:skill/sample-skill/with judge:skill/sample-skill/with judge:skill/sample-skill/with'
            $st.evals.roots['k1'].head | Should -Be $head
            # Nothing in an earlier form: the branch is not read again, whatever the state says of forms.
            $st.evals.Remove('forms')
            Mock -ModuleName Timeline Add-EvalSummary { }
            Read-Runs $st (New-GitRoot $repo $dir) | Should -Be $true
            Should -Invoke -ModuleName Timeline Add-EvalSummary -Times 0 -Exactly
            $st.evals.forms['k1'] | Should -Be 4
        }
        It 'goes on with a filing-again that a run''s time cut short, and counts nothing twice meanwhile' {
            $dir = New-Dir
            Write-Summary $dir 'routine-results/r1/a/summary.json' (New-Summary -Run 'r1')
            Write-Summary $dir 'routine-results/r2/a/summary.json' (New-Summary -Run 'r2' -Session 'cse_SAMPLE0000000002')
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            ConvertTo-EarlierForm $st
            $tested = { @($st.rows.Keys | ForEach-Object { $st.agents[$_.Split('|')[2]] }) }
            # No time at all: both files are left for a later run, and the run says so.
            Read-Runs $st (New-FolderRoot $dir) $script:Now 0 | Should -Be $false
            $st.files_pending | Should -Be 2
            Get-Sum $st | Should -Be '30,0,40,2000,214'
            Get-Tested (& $tested) | Should -Be 'agent:// agent:// judge:// judge://'
            # Then one of the two: a listing that names only the first, as a run that ended after it would have read.
            $real = InModuleScope Timeline { Get-Command Get-TranscriptFiles -CommandType Function }
            $all = @(& $real (New-FolderRoot $dir) ([datetime]::new(2026, 9, 1, 0, 0, 0, [DateTimeKind]::Utc)) 'summary.json')
            $all.Count | Should -Be 2
            $script:Listed = @($all | Where-Object { $_.path -match 'r1' })
            Mock -ModuleName Timeline Get-TranscriptFiles { $script:Listed }
            $null = Read-Runs $st (New-FolderRoot $dir)
            Get-Sum $st | Should -Be '30,0,40,2000,214'
            Get-Tested (& $tested) | Should -Be 'agent:// agent:skill/sample-skill/with judge:// judge:skill/sample-skill/with'
            # And the rest in the run after, though the source is already marked as read in this form.
            $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
            $script:Listed = $all
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Get-Sum $st | Should -Be '30,0,40,2000,214'
            $st.rows.Count | Should -Be 4
            Get-Tested (& $tested) | Should -Be 'agent:skill/sample-skill/with agent:skill/sample-skill/with judge:skill/sample-skill/with judge:skill/sample-skill/with'
        }
        It 'files again only the calls of the weeks still open, and leaves a call a sealed week holds as it was filed' {
            $dir = New-Dir
            # One trial across a Monday: the agent's call before it, the judge's after.
            Write-Summary $dir $script:Rel (New-Summary -AgentEnd '2026-09-20T23:58:00Z' -JudgeEnd '2026-09-21T00:03:00Z')
            $st = New-TimelineState
            # Read while both weeks were open.
            $null = Read-Runs $st (New-FolderRoot $dir) ([datetimeoffset]'2026-09-22T12:00:00Z')
            $st.rows.Count | Should -Be 2
            ConvertTo-EarlierForm $st
            # Read again once the first of them is sealed.
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            $st.rows.Count | Should -Be 2
            $by = @{}
            foreach ($key in $st.rows.Keys) { $by[$key.Split('|')[3]] = $st.agents[$key.Split('|')[2]] }
            Get-Tested @($by['claude-sonnet-5-5']) | Should -Be 'agent://'
            Get-Tested @($by['claude-haiku-5-5']) | Should -Be 'judge:skill/sample-skill/with'
        }
        It 'keeps a summary whose file is gone as it was filed' {
            $dir = New-Dir
            Write-Summary $dir $script:Rel (New-Summary)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            ConvertTo-EarlierForm $st
            Remove-Item -LiteralPath (Join-Path $dir $script:Rel)
            Read-Runs $st (New-FolderRoot $dir) | Should -Be $true
            Get-Sum $st | Should -Be $script:One
            Get-Tested $st.agents.Values | Should -Be 'agent:// judge://'
            # The source is marked as read in this form all the same, so it is not read from its start on every run.
            $st.evals.forms['k1'] | Should -Be 4
        }
    }

    Context 'Calls priced from what they cost' {
        BeforeAll {
            # The judge's block as a result that reports no tokens leaves it: its calls, and perhaps what they cost.
            function New-CostOnly($Cost, $Made = 1) {
                $o = New-Summary | ConvertFrom-Json -AsHashtable -Depth 12
                $o['usage']['measured']['judge'] = [ordered]@{ calls = $Made; duration_ms = 1000; num_turns = $null; cost_usd = $Cost; models = $null; cache_creation = $null }
                $o | ConvertTo-Json -Depth 12
            }
            function Get-Document($State) { ConvertTo-TimelineDocument -State $State -Weights (Get-TimelineWeights) -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 7 }
            # The document's rows for one model, as "places|calls|tokens|dollars it was priced from".
            function Get-RowsOf($Doc, [string]$Model) {
                $out = foreach ($r in $Doc.rows) { if ($Doc.models[$r[3]] -ceq $Model) { "$($r.Count)|$($r[5])|$($r[6..10] -join ',')|$(if ($r.Count -gt 20) { $r[20] })" } }
                @($out) -join ' '
            }
            function Get-PointsOf($Doc, [string]$Model) { foreach ($r in $Doc.rows) { if ($Doc.models[$r[3]] -ceq $Model) { return , @($r[11], $r[12], $(if ($r.Count -gt 19) { $r[19] } else { 'none' })) } } }
        }
        It 'counts a role that says what its calls cost and no tokens: under no model, at the table''s dollars a point' {
            $s = ConvertFrom-EvalSummary (New-CostOnly 0.5)
            $judge = @($s.rows | Where-Object { $_.role -eq 'judge' })
            $judge.Count | Should -Be 1
            "$($judge[0].model)|$($judge[0].n)|$($judge[0].k -join ',')|$($judge[0].usd)" | Should -Be '|1|0,0,0,0,0|0.5'
            $dir = New-Dir; Write-Summary $dir $script:Rel (New-CostOnly 0.5)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $doc = Get-Document $st
            Get-RowsOf $doc '' | Should -Be '21|1|0,0,0,0,0|0.5'
            $p = Get-PointsOf $doc ''
            $rate = [double](Get-TimelineWeights).usd_per_point
            $rate | Should -BeGreaterThan 0
            [Math]::Round($p[0], 9) | Should -Be ([Math]::Round(0.5 / $rate, 9))
            # All of it rests on an assumption, and Claude Duet's place in the row is empty.
            $p[1] | Should -Be 1
            $p[2] | Should -BeNullOrEmpty
            # The other role is priced from its tokens as ever, and says nothing of dollars.
            Get-RowsOf $doc 'claude-sonnet-5-5' | Should -Be '19|4|10,0,20,1000,100|'
            # It is a line of its own under the run's session and what the run tested.
            $at = -1
            foreach ($r in $doc.rows) { if ($doc.models[$r[3]] -ceq '') { $at = $r[2] } }
            $entry = $doc.agents[$at]
            "$($entry.type):$($entry.harness):$($entry.target)" | Should -Be 'judge:True:sample-skill'
        }
        It 'prices an eval call on Claude 5.6 from its tokens, not from its dollars' {
            $dir = New-Dir; Write-Summary $dir $script:Rel (New-Summary -Agent @{ 'claude-opus-5-6' = @(10, 20, 1000, 100) })
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $doc = Get-Document $st
            $w = Get-TimelineWeights
            $want = (Get-CallPoints -Weights $w -Model 'claude-opus-5-6' -Tokens ([long[]]@(10, 0, 20, 1000, 100))).points
            Get-RowsOf $doc 'claude-opus-5-6' | Should -Be '19|4|10,0,20,1000,100|'
            $p = Get-PointsOf $doc 'claude-opus-5-6'
            [Math]::Round($p[0], 9) | Should -Be ([Math]::Round($want, 9))
            $p[1] | Should -BeLessThan 1
        }
        It 'leaves out a role with neither tokens nor a cost, and one whose cost is no cost' {
            $count = { param($Cost, $Made = 1) @((ConvertFrom-EvalSummary (New-CostOnly $Cost $Made)).rows | Where-Object { $_.role -eq 'judge' }).Count }
            & $count 0.5 | Should -Be 1
            & $count $null | Should -Be 0
            & $count 0 | Should -Be 0
            & $count -1 | Should -Be 0
            & $count 'much' | Should -Be 0
            & $count $true | Should -Be 0
            & $count 1e9 | Should -Be 0
            # No call was made: a cost beside it is not a call's.
            & $count 0.5 0 | Should -Be 0
            & $count 0.5 $null | Should -Be 0
            # The agent's calls count all the same.
            @((ConvertFrom-EvalSummary (New-CostOnly $null)).rows).Count | Should -Be 1
        }
        It 'prices a model the table has no weights for from what its calls cost, keeps its tokens, and prices one with no cost like its family' {
            $json = New-Summary -Judge ([ordered]@{ 'claude-haiku-5-5' = @(5, 0, 0, 7); 'claude-haiku-4-9' = @(3, 0, 0, 4) })
            $dir = New-Dir; Write-Summary $dir $script:Rel $json
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $doc = Get-Document $st
            Get-RowsOf $doc 'claude-haiku-5-5' | Should -Be '19|1|5,0,0,0,7|'
            Get-RowsOf $doc 'claude-haiku-4-9' | Should -Be '21|1|3,0,0,0,4|0.01'
            $p = Get-PointsOf $doc 'claude-haiku-4-9'
            [Math]::Round($p[0], 9) | Should -Be ([Math]::Round(0.01 / [double](Get-TimelineWeights).usd_per_point, 9))
            $p[1] | Should -Be 1
            # The same calls with no word of what they cost: priced like the family's model, all of it assumed.
            $o = $json | ConvertFrom-Json -AsHashtable -Depth 12
            $o['usage']['measured']['judge']['models']['claude-haiku-4-9'].Remove('cost_usd')
            $dir = New-Dir; Write-Summary $dir $script:Rel ($o | ConvertTo-Json -Depth 12)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $doc = Get-Document $st
            Get-RowsOf $doc 'claude-haiku-4-9' | Should -Be '19|1|3,0,0,0,4|'
            $family = Get-CallPoints -Weights (Get-TimelineWeights) -Model 'claude-haiku-5-5' -Tokens ([long[]]@(3, 0, 0, 0, 4))
            $p = Get-PointsOf $doc 'claude-haiku-4-9'
            [Math]::Round($p[0], 12) | Should -Be ([Math]::Round($family.points, 12))
            $p[1] | Should -Be 1
            $p[2] | Should -Be 'none'
        }
        It 'takes the dollars back with the calls when the run writes its summary again' {
            $dir = New-Dir; $file = Join-Path $dir $script:Rel
            Write-Summary $dir $script:Rel (New-CostOnly 0.5)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $usd = { param($State) [Math]::Round([double](@($State.rows.Values | ForEach-Object { [double]$_['usd'] }) | Measure-Object -Sum).Sum, 6) }
            & $usd $st | Should -Be 0.51
            # As the state is kept between runs.
            $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
            Write-Summary $dir $script:Rel (New-CostOnly 0.2); Set-WrittenAt $file 30
            $null = Read-Runs $st (New-FolderRoot $dir)
            & $usd $st | Should -Be 0.21
            $st.rows.Count | Should -Be 2
            Save-TimelineState $st $path; $st = Read-TimelineState $path
            Write-Summary $dir $script:Rel (New-CostOnly $null); Set-WrittenAt $file 40
            $null = Read-Runs $st (New-FolderRoot $dir)
            & $usd $st | Should -Be 0.01
            $st.rows.Count | Should -Be 1
        }
        It 'takes a cost only from a number: a list that holds one is no cost' {
            $count = { param($Cost) @((ConvertFrom-EvalSummary (New-CostOnly $Cost)).rows | Where-Object { $_.role -eq 'judge' }).Count }
            & $count 0.5 | Should -Be 1
            & $count (, 0.5) | Should -Be 0
            & $count @{ usd = 0.5 } | Should -Be 0
            # The same for one model's cost: with none that can be read, its calls are priced like its family's.
            $o = New-Summary -Judge ([ordered]@{ 'claude-haiku-4-9' = @(3, 0, 0, 4) }) | ConvertFrom-Json -AsHashtable -Depth 12
            $o['usage']['measured']['judge']['models']['claude-haiku-4-9']['cost_usd'] = @(2.5)
            $judge = @((ConvertFrom-EvalSummary ($o | ConvertTo-Json -Depth 12)).rows | Where-Object { $_.role -eq 'judge' })
            "$($judge[0].n)|$($judge[0].k -join ',')|$($judge[0].usd)" | Should -Be '1|3,0,0,0,4|0'
        }
        It 'gives a model that cost something and used no tokens a row and one of its role''s calls' {
            # Beside a model that did use tokens. None was on record on 2026-12-08 (0 of 11,117 roles): the model did
            # run, and where the table has weights for it its calls add no points, as in skills-evals' own estimate.
            $o = New-Summary -Turns 3 -Judge $null -Agent ([ordered]@{ 'claude-sonnet-5-5' = @(10, 20, 1000, 100); 'claude-haiku-4-9' = @(0, 0, 0, 0); 'claude-haiku-5-5' = @(0, 0, 0, 0) }) | ConvertFrom-Json -AsHashtable -Depth 12
            $o['usage']['measured']['agent']['models']['claude-haiku-4-9']['cost_usd'] = 2.5
            $dir = New-Dir; Write-Summary $dir $script:Rel ($o | ConvertTo-Json -Depth 12)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $doc = Get-Document $st
            Get-RowsOf $doc 'claude-sonnet-5-5' | Should -Be '19|1|10,0,20,1000,100|'
            Get-RowsOf $doc 'claude-haiku-4-9' | Should -Be '21|1|0,0,0,0,0|2.5'
            Get-RowsOf $doc 'claude-haiku-5-5' | Should -Be '19|1|0,0,0,0,0|'
            (Get-PointsOf $doc 'claude-haiku-5-5')[0] | Should -Be 0
        }
        It 'keeps what another trial''s calls cost in a row when the trial that shared it is taken back' {
            $dir = New-Dir
            $one = 'routine-results/r1/sample-skill/case/with/trial-1/summary.json'; $two = 'routine-results/r1/sample-skill/case/with/trial-2/summary.json'
            # A trial whose judge kept what it cost and no tokens: one call, over one stretch or two.
            $trial = {
                param($Cost, [switch]$Twice)
                $o = New-Summary -Run 'r1' | ConvertFrom-Json -AsHashtable -Depth 12
                $m = $o['usage']['measured']
                $m['judge'] = [ordered]@{ calls = 1; duration_ms = 1000; num_turns = $null; cost_usd = $Cost; models = $null; cache_creation = $null }
                if ($Twice) { $m['calls'] = @($m['calls']) + @([ordered]@{ role = 'judge'; index = 1; started_at = '2026-10-04T10:12:00Z'; ended_at = '2026-10-04T10:12:10Z'; duration_ms = 90000; outcome = 'ok' }) }
                $o | ConvertTo-Json -Depth 12
            }
            Write-Summary $dir $one (& $trial 0.5)
            # The second trial's first stretch is in the first trial's five minutes: a tenth of its cost, and no call.
            Write-Summary $dir $two (& $trial 0.3 -Twice)
            $st = New-TimelineState
            $null = Read-Runs $st (New-FolderRoot $dir)
            $usd = { param($State) [Math]::Round([double](@($State.rows.Values | ForEach-Object { [double]$_['usd'] }) | Measure-Object -Sum).Sum, 6) }
            & $usd $st | Should -Be 0.82
            $path = Join-Path $dir 'state.json'; Save-TimelineState $st $path; $st = Read-TimelineState $path
            # The first trial written again with no judge's cost: its call and its dollars go, the other trial's stay.
            Write-Summary $dir $one (& $trial $null); Set-WrittenAt (Join-Path $dir $one) 30
            $null = Read-Runs $st (New-FolderRoot $dir)
            & $usd $st | Should -Be 0.32
        }
        It 'marks what Claude Duet''s credit paid in its own place of a row that carries dollars already' {
            $rows = [Collections.Generic.List[object]]::new()
            $rows.Add(@(1..19)); $rows.Add(@(1..19) + @($null, 0.5))
            $spans = [Collections.Generic.List[object]]::new()
            $spans.Add(@(1..8))
            $credit = @{ start = 0; until = 1000000; reset = 0; weekly_usd = 100 }
            $items = @(@{ t = 10; usd = 1.5; list = $rows; i = 0 }, @{ t = 20; usd = 2.5; list = $rows; i = 1 }, @{ t = 30; usd = 3.5; list = $spans; i = 0 })
            $null = & (Get-Module Timeline) { param($c, $x) Set-DuetCovered $c $x $null } $credit $items
            "$($rows[0].Count) $($rows[0][19])" | Should -Be '20 1.5'
            "$($rows[1].Count) $($rows[1][19]) $($rows[1][20])" | Should -Be '21 2.5 0.5'
            "$($spans[0].Count) $($spans[0][8])" | Should -Be '9 3.5'
        }
    }

    Context 'In weeks sealed before the reader read them' {
        BeforeAll {
            # An archive with one sealed week (Monday 2026-09-14) as the collector writes it: one session's logged call,
            # and no harness row. The open weeks begin on 2026-09-21 for these tests' "now" and seven days.
            function New-EvalArchive {
                $dir = New-Dir; $archive = Join-Path $dir 'archive'
                $logs = New-Dir; $log = Join-Path $logs "$script:Sid.jsonl"
                Write-Lines $log (New-Call -Session $script:Sid -Time '2026-09-15T10:01:00Z')
                $st = New-TimelineState
                Update-FromTranscript -State $st -Path $log -Root 'windows'
                Save-TimelineBlocks -State $st -ArchiveDir $archive -Weights (Get-TimelineWeights) -Clone '' -Now $script:Now -Days 7
                $results = Join-Path $dir 'results'; $null = New-Item -ItemType Directory -Path $results
                @{ dir = $dir; archive = $archive; block = (Join-Path $archive 'block-2026-09-14.json'); results = $results }
            }
            # A summary of a run in that week.
            function ConvertTo-Sealed([string]$Json, [string]$Day = '2026-09-15') { $Json.Replace('2026-10-04T', "${Day}T") }
            function Invoke-EvalFill($A, $Roots) {
                if (-not $PSBoundParameters.ContainsKey('Roots')) { $Roots = @(New-FolderRoot $A.results) }
                Update-SealedEvals -ArchiveDir $A.archive -Roots $Roots -Now $script:Now -Days 7
            }
            function Get-Line($Week) { "$($Week.week) $($Week.status) added $($Week.rows_added) left $($Week.rows_not_added) calls $($Week.calls_added) sessions $($Week.sessions_added)" }
        }
        It 'adds a week''s harness rows and nothing else, keeps the week as it was, and says counts only' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            $was = $original | ConvertFrom-Json
            $was.rows.Count | Should -Be 1
            $r = Invoke-EvalFill $a
            $r.open_weeks_begin | Should -Be '2026-09-21'
            $r.summaries_counted | Should -Be 1
            $r.weeks_filled | Should -Be 1
            $r.rows_left_to_the_collector | Should -Be 0
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 filled added 2 left 0 calls 5 sessions 0'
            $new = Get-Content -Raw -LiteralPath $a.block
            $doc = $new | ConvertFrom-Json
            $doc.rows.Count | Should -Be 3
            # Each added row with its points, at the weights an open week's row gets.
            $want = Get-CallPoints -Weights (Get-TimelineWeights) -Model 'claude-sonnet-5-5' -Tokens ([long[]]@(10, 0, 20, 1000, 100))
            (@($doc.rows | Select-Object -Skip 1 | ForEach-Object { [Math]::Round($_[11], 12) }) -contains [Math]::Round($want.points, 12)) | Should -Be $true
            # Under the session the week already had, as entries that say what was tested.
            (@($doc.rows | ForEach-Object { $_[1] }) -join ',') | Should -Be '0,0,0'
            (@($doc.agents | Where-Object { $_.PSObject.Properties['harness'] } | ForEach-Object { "$($_.type):$($_.subject)/$($_.target)/$($_.arm)" } | Sort-Object) -join ' ') | Should -Be 'agent:skill/sample-skill/with judge:skill/sample-skill/with'
            (@($doc.rows | Select-Object -Skip 1 | ForEach-Object { "$($doc.models[$_[3]])=$($_[6..10] -join ',')" } | Sort-Object) -join ' ') | Should -Be 'claude-haiku-5-5=5,0,0,0,7 claude-sonnet-5-5=10,0,20,1000,100'
            # With what was added taken off again, it is the week as it was, to the last figure.
            $check = [Text.Json.Nodes.JsonNode]::Parse($new)
            foreach ($name in 'sessions', 'agents', 'rows', 'models', 'efforts') { $part = $check[$name].AsArray(); while ($part.Count -gt @($was.$name).Count) { $part.RemoveAt($part.Count - 1) } }
            [Text.Json.Nodes.JsonNode]::DeepEquals([Text.Json.Nodes.JsonNode]::Parse($original), $check) | Should -Be $true
            Get-Content -Raw -LiteralPath (Join-Path $a.archive 'before-eval-fill/block-2026-09-14.json') | Should -Be $original
            # Counts only: no session, run, skill or model is named in what the fill says.
            $said = $r | ConvertTo-Json -Depth 6
            foreach ($word in 'cse_', 'SAMPLE', 'sample-skill', '20261004', 'claude-', 'routine-results') { $said.Contains($word) | Should -Be $false }
            $new.Contains('SECRET') | Should -Be $false
        }
        It 'changes nothing the second time, and never a week that holds harness rows' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $null = Invoke-EvalFill $a
            $after = Get-Content -Raw -LiteralPath $a.block
            $kept = Get-Content -Raw -LiteralPath (Join-Path $a.archive 'before-eval-fill/block-2026-09-14.json')
            # A summary that came late for a week already filled stays out of it: the week's own file is the record.
            Write-Summary $a.results 'routine-results/r2/a/summary.json' (ConvertTo-Sealed (New-Summary -Run 'r2'))
            $r = Invoke-EvalFill $a
            $r.weeks_filled | Should -Be 0
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 holds eval runs already added 0 left 4 calls 0 sessions 0'
            Get-Content -Raw -LiteralPath $a.block | Should -Be $after
            Get-Content -Raw -LiteralPath (Join-Path $a.archive 'before-eval-fill/block-2026-09-14.json') | Should -Be $kept
        }
        It 'files a run that spans the line once: the calls before it here, the calls from it on by the reader' {
            $a = New-EvalArchive
            $json = New-Summary -AgentEnd '2026-09-20T23:58:00Z' -JudgeEnd '2026-09-21T00:03:00Z'
            Write-Summary $a.results $script:Rel $json
            $r = Invoke-EvalFill $a
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 filled added 1 left 0 calls 4 sessions 0'
            $r.rows_left_to_the_collector | Should -Be 1
            $doc = Get-Content -Raw -LiteralPath $a.block | ConvertFrom-Json
            (@($doc.rows | Select-Object -Skip 1 | ForEach-Object { "$($doc.models[$_[3]])=$($_[6..10] -join ',')" }) -join ' ') | Should -Be 'claude-sonnet-5-5=10,0,20,1000,100'
            # The collector's own reading of the same file, with the same line.
            $st = New-TimelineState
            Read-Runs $st (New-FolderRoot $a.results) | Should -Be $true
            Get-Sum $st | Should -Be '5,0,0,0,7'
        }
        It 'writes nothing unless every source was read whole' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            $gone = New-FolderRoot $a.results; $gone.ok = $false
            { Invoke-EvalFill $a @((New-FolderRoot $a.results), $gone) } | Should -Throw '*nothing was filled*'
            { Invoke-EvalFill $a @() } | Should -Throw '*nothing to fill from*'
            # A branch that cannot be fetched.
            $none = @{ name = 'eval runs'; kind = 'git'; key = 'k2'; repo = (Join-Path $a.dir 'no-such-repo'); branch = 'results'; clone = (Join-Path $a.dir 'eval-runs-k2.git'); every = 15; ok = $true }
            { Invoke-EvalFill $a @((New-FolderRoot $a.results), $none) 3>$null } | Should -Throw '*nothing was filled*'
            Get-Content -Raw -LiteralPath $a.block | Should -Be $original
            Test-Path -LiteralPath (Join-Path $a.archive 'before-eval-fill') | Should -Be $false
        }
        It 'makes no file for a week that has none, and says so' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary) '2026-09-08')
            $r = Invoke-EvalFill $a
            $r.weeks_filled | Should -Be 0
            Get-Line $r.weeks[0] | Should -Be '2026-09-07 no sealed file added 0 left 2 calls 0 sessions 0'
            Test-Path -LiteralPath (Join-Path $a.archive 'block-2026-09-07.json') | Should -Be $false
            (Get-ChildItem -LiteralPath $a.archive -Filter 'block-*').Count | Should -Be 1
        }
        It 'gives a session the week did not have the entry an unnamed cloud session gets, and leaves out what Claude Duet''s credit may have paid' {
            $a = New-EvalArchive
            # The week's one session as a Claude Duet session of a week the credit ran in.
            $o = Get-Content -Raw -LiteralPath $a.block | ConvertFrom-Json -AsHashtable -Depth 20
            $o['sessions'][0]['surface'] = 'duet'
            $o['duet_credit'] = [ordered]@{ start = 1; reset = 1; until = 2; hide_after = 2; weekly_usd = 500 }
            $o | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $a.block -Encoding utf8
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            Write-Summary $a.results 'routine-results/r2/a/summary.json' (ConvertTo-Sealed (New-Summary -Run 'r2' -Session 'cse_SAMPLE0000000002'))
            $r = Invoke-EvalFill $a
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 filled added 2 left 2 calls 5 sessions 1'
            $doc = Get-Content -Raw -LiteralPath $a.block | ConvertFrom-Json
            $doc.sessions.Count | Should -Be 2
            "$($doc.sessions[1].surface)|$($doc.sessions[1].title)|$($doc.sessions[1].key)" | Should -Be "cloud||$(Get-TestHash 'cse_SAMPLE0000000002')"
            (@($doc.rows | ForEach-Object { $_[1] }) -join ',') | Should -Be '0,1,1'
        }
        It 'runs one fill at a time' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $work = Join-Path $a.archive 'eval-fill'; $null = New-Item -ItemType Directory -Path $work
            $held = [IO.File]::Open((Join-Path $work 'lock'), 'OpenOrCreate', 'ReadWrite', 'None')
            try { { Invoke-EvalFill $a } | Should -Throw '*another fill*' } finally { $held.Dispose() }
            (Invoke-EvalFill $a).weeks_filled | Should -Be 1
        }
        It 'leaves a week that would grow past what the page takes as it was' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            & (Get-Module Timeline) { $script:FillMaxRows = 2 }
            try { $r = Invoke-EvalFill $a } finally { & (Get-Module Timeline) { $script:FillMaxRows = 60000 } }
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 too large for the page added 0 left 2 calls 0 sessions 0'
            Get-Content -Raw -LiteralPath $a.block | Should -Be $original
        }
        It 'says how much of a week was priced from dollars' {
            $a = New-EvalArchive
            # A judge on a model the table has no weights for, whose calls cost 2.5 dollars.
            $json = (New-Summary -Judge ([ordered]@{ 'claude-haiku-4-9' = @(3, 0, 0, 4) })).Replace('"cost_usd": 0.01', '"cost_usd": 2.5')
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed $json)
            $r = Invoke-EvalFill $a
            $w = $r.weeks[0]
            "$($w.rows_added) $($w.rows_priced_from_dollars) $($w.rows_without_weight)" | Should -Be '2 1 0'
            $w.points_priced_from_dollars | Should -Be ([Math]::Round(2.5 / [double](Get-TimelineWeights).usd_per_point, 2))
            $w.points_added | Should -Not -BeLessThan $w.points_priced_from_dollars
            $doc = Get-Content -Raw -LiteralPath $a.block | ConvertFrom-Json
            (@($doc.rows | ForEach-Object { $_.Count } | Sort-Object) -join ',') | Should -Be '19,19,21'
        }
        It 'leaves a week that would hold more models or efforts than the page takes as it was' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            foreach ($limit in 'FillMaxModels', 'FillMaxEfforts') {
                $was = & (Get-Module Timeline) { param($n) Get-Variable -Scope Script -Name $n -ValueOnly } $limit
                $was | Should -BeGreaterThan 1
                & (Get-Module Timeline) { param($n) Set-Variable -Scope Script -Name $n -Value 1 } $limit
                try { $r = Invoke-EvalFill $a } finally { & (Get-Module Timeline) { param($n, $v) Set-Variable -Scope Script -Name $n -Value $v } $limit $was }
                Get-Line $r.weeks[0] | Should -Be '2026-09-14 too large for the page added 0 left 2 calls 0 sessions 0'
                Get-Content -Raw -LiteralPath $a.block | Should -Be $original
            }
        }
        It 'leaves a file the collector was writing beside the week as it is' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            # What the collector's own writer, and the guidance fill, keep beside a file until it is whole.
            [IO.File]::WriteAllText("$($a.block).tmp", 'half')
            (Invoke-EvalFill $a).weeks_filled | Should -Be 1
            [IO.File]::ReadAllText("$($a.block).tmp") | Should -Be 'half'
            (@(Get-ChildItem -LiteralPath $a.archive -File | ForEach-Object Name | Sort-Object) -join ' ') | Should -Be 'block-2026-09-14.json block-2026-09-14.json.tmp'
        }
        It 'puts a new file in the old one''s place in one step, and names only the file when it cannot' {
            $dir = New-Dir; $old = Join-Path $dir 'block-2026-09-14.json'; $new = "$old.eval-fill.tmp"
            [IO.File]::WriteAllText($old, 'old'); [IO.File]::WriteAllText($new, 'new')
            InModuleScope Timeline -Parameters @{ from = $new; to = $old } { param($from, $to) Move-FileOver $from $to }
            [IO.File]::ReadAllText($old) | Should -Be 'new'
            Test-Path -LiteralPath $new | Should -Be $false
            # A place that cannot take it (here a folder of that name): tried again, then given up, and nothing is left behind.
            $held = Join-Path $dir 'block-2026-09-21.json'; $null = New-Item -ItemType Directory -Path $held
            [IO.File]::WriteAllText((Join-Path $held 'inside'), '')
            [IO.File]::WriteAllText($new, 'new')
            $said = ''
            try { InModuleScope Timeline -Parameters @{ from = $new; to = $held } { param($from, $to) Move-FileOver $from $to -Tries 2 -WaitMs 1 } } catch { $said = "$_" }
            $said | Should -BeLike 'timeline: block-2026-09-21.json could not be replaced (*Exception)'
            $said.Contains($dir) | Should -Be $false
            Test-Path -LiteralPath $new | Should -Be $false
        }
        It 'never leaves a week without its file while it is replaced' -Skip:(-not $IsWindows) {
            # Windows only: there `Move-Item -Force` deletes the old file and then moves the new one. Measured 2026-12-08
            # over 2,000 replacements, a reader found no file in 9,753 of 87,236 looks that way, and in none of 28,709 this way.
            $dir = New-Dir; $file = Join-Path $dir 'block-2026-09-14.json'; $stop = Join-Path $dir 'stop'
            [IO.File]::WriteAllText($file, 'old')
            $look = Start-ThreadJob { param($f, $s) $missing = 0; while (-not [IO.File]::Exists($s)) { if (-not [IO.File]::Exists($f)) { $missing++ } }; $missing } -ArgumentList $file, $stop
            try {
                while ($look.State -eq 'NotStarted') { Start-Sleep -Milliseconds 10 }
                Start-Sleep -Milliseconds 100
                InModuleScope Timeline -Parameters @{ file = $file } {
                    param($file)
                    for ($i = 0; $i -lt 300; $i++) { $tmp = "$file.eval-fill.tmp"; [IO.File]::WriteAllText($tmp, "new $i"); Move-FileOver $tmp $file -WaitMs 5 }
                }
            }
            finally { [IO.File]::WriteAllText($stop, ''); $missing = Receive-Job $look -Wait -AutoRemoveJob }
            $missing | Should -Be 0
            [IO.File]::ReadAllText($file) | Should -Be 'new 299'
        }
        It 'fills nothing while the config names a source that cannot be used' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            # A week filled from some of its sources would be marked as filled for good.
            { Update-SealedEvals -ArchiveDir $a.archive -Roots @(New-FolderRoot $a.results) -Named 2 -Now $script:Now -Days 7 } | Should -Throw '*names 2 sources of eval runs and 1 can be used*'
            Get-Content -Raw -LiteralPath $a.block | Should -Be $original
            # As the tool: a folder that is gone, which the collector's own reading leaves out without a word.
            [ordered]@{ timeline = [ordered]@{ days = 7; evalRuns = @(@{ path = $a.results }, @{ path = (Join-Path $a.dir 'gone') }) } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $a.dir 'config.json')
            $tool = Join-Path $PSScriptRoot '../../tools/fill-sealed-evals.ps1'
            $out = (& pwsh -NoProfile -File $tool -ConfigDir $a.dir -ArchiveDir $a.archive 2>&1 | Out-String)
            $LASTEXITCODE | Should -Not -Be 0
            $out | Should -Match 'names 2 sources of eval runs and 1 can be used'
            $out.Contains($a.dir) | Should -Be $false
            Get-Content -Raw -LiteralPath $a.block | Should -Be $original
            Test-Path -LiteralPath (Join-Path $a.archive 'before-eval-fill') | Should -Be $false
        }
        It 'gives a session the week did not have the entry another sealed week holds for it' {
            # The page lets a later week's entry for a session stand for an earlier week's: a bare one would take the
            # session's name away wherever the two weeks are shown together.
            $dir = New-Dir; $archive = Join-Path $dir 'archive'; $logs = New-Dir; $other = 'cse_SAMPLE0000000002'
            Write-Lines (Join-Path $logs "$other.jsonl") (New-Call -Session $other -Time '2026-09-08T10:01:00Z')
            Write-Lines (Join-Path $logs "$script:Sid.jsonl") (New-Call -Session $script:Sid -Time '2026-09-15T10:01:00Z' -Request 'req_2')
            $st = New-TimelineState
            foreach ($log in Get-ChildItem -LiteralPath $logs -Filter '*.jsonl') { Update-FromTranscript -State $st -Path $log.FullName -Root 'windows' }
            Save-TimelineBlocks -State $st -ArchiveDir $archive -Weights (Get-TimelineWeights) -Clone '' -Now $script:Now -Days 7
            $earlier = Join-Path $archive 'block-2026-09-07.json'; $block = Join-Path $archive 'block-2026-09-14.json'
            $o = Get-Content -Raw -LiteralPath $earlier | ConvertFrom-Json -AsHashtable -Depth 20
            $o['sessions'].Count | Should -Be 1
            $o['sessions'][0]['title'] = 'Sample earlier work'
            $o | ConvertTo-Json -Depth 20 -Compress | Set-Content -LiteralPath $earlier -Encoding utf8
            $kept = Get-Content -Raw -LiteralPath $earlier
            $results = Join-Path $dir 'results'
            Write-Summary $results $script:Rel (ConvertTo-Sealed (New-Summary -Session $other))
            $r = Update-SealedEvals -ArchiveDir $archive -Roots @(New-FolderRoot $results) -Now $script:Now -Days 7
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 filled added 2 left 0 calls 5 sessions 1'
            $doc = Get-Content -Raw -LiteralPath $block | ConvertFrom-Json
            $doc.sessions.Count | Should -Be 2
            $doc.sessions[1].title | Should -Be 'Sample earlier work'
            ($doc.sessions[1] | ConvertTo-Json -Depth 5 -Compress) | Should -Be (($kept | ConvertFrom-Json).sessions[0] | ConvertTo-Json -Depth 5 -Compress)
            (@($doc.rows | ForEach-Object { $_[1] }) -join ',') | Should -Be '0,1,1'
            # The week it was taken from is as it was.
            Get-Content -Raw -LiteralPath $earlier | Should -Be $kept
        }
        It 'leaves a week alone while a copy an earlier run kept is not the week as it is, and keeps the copy byte for byte' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = [Convert]::ToHexString([IO.File]::ReadAllBytes($a.block))
            $keep = Join-Path $a.archive 'before-eval-fill'; $null = New-Item -ItemType Directory -Path $keep
            $copy = Join-Path $keep 'block-2026-09-14.json'
            [IO.File]::WriteAllText($copy, 'another week')
            $r = Invoke-EvalFill $a
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 an earlier copy differs added 0 left 2 calls 0 sessions 0'
            [Convert]::ToHexString([IO.File]::ReadAllBytes($a.block)) | Should -Be $original
            [IO.File]::ReadAllText($copy) | Should -Be 'another week'
            # With that copy out of the way the week is filled, and the copy is the week as it was.
            Remove-Item -LiteralPath $copy
            (Invoke-EvalFill $a).weeks_filled | Should -Be 1
            [Convert]::ToHexString([IO.File]::ReadAllBytes($copy)) | Should -Be $original
            (@(Get-ChildItem -LiteralPath $keep -File | ForEach-Object Name) -join ' ') | Should -Be 'block-2026-09-14.json'
            # A copy that is the week as it is (the fill undone by copying it back) is in nobody's way.
            Copy-Item -LiteralPath $copy -Destination $a.block -Force
            (Invoke-EvalFill $a).weeks_filled | Should -Be 1
            [Convert]::ToHexString([IO.File]::ReadAllBytes($copy)) | Should -Be $original
        }
        It 'leaves a week that changed while it was read for another run, and keeps no copy of it' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $original = Get-Content -Raw -LiteralPath $a.block
            # Something else writes the week between the fill's reading of it and its writing: here, as the copy's folder is made.
            $script:Block = $a.block
            Mock -ModuleName Timeline New-Item { if ("$Path" -like '*before-eval-fill') { [IO.File]::AppendAllText($script:Block, ' ') }; Microsoft.PowerShell.Management\New-Item @PesterBoundParameters }
            $r = Invoke-EvalFill $a
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 changed while it was read added 0 left 2 calls 0 sessions 0'
            Get-Content -Raw -LiteralPath $a.block | Should -Be ($original + ' ')
            # The copy would be of a week that is no longer the one on disk, and in the way of the next run.
            Test-Path -LiteralPath (Join-Path $a.archive 'before-eval-fill/block-2026-09-14.json') | Should -Be $false
        }
        It 'has a filled week sent again under a new name' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            $st = New-TimelineState
            $key = [Convert]::ToBase64String([byte[]]::new(32)).TrimEnd('=')
            $sent = [Collections.Generic.List[string]]::new()
            $publish = { param($id, $files) $sent.AddRange([string[]]@($files.Keys)) }.GetNewClosure()
            $to = @{ gist = 'example-gist'; owner = 'example' }
            $null = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
            $null = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
            $sent.Count | Should -Be 1
            $null = Invoke-EvalFill $a
            $second = Send-TimelineArchive -State $st -ArchiveDir $a.archive -Key $key -Archive $to -Publish $publish
            $sent.Count | Should -Be 2
            $sent[1] | Should -Not -Be $sent[0]
            $second.blocks[0].name | Should -Be $sent[1]
            # What the fill keeps beside the weeks is no week.
            @($second.blocks).Count | Should -Be 1
        }
        It 'draws the line where the collector does, from the same setting' {
            Get-TimelineDays $null | Should -Be 21
            Get-TimelineDays ([pscustomobject]@{ days = 7 }) | Should -Be 7
            Get-TimelineDays @{ days = '14' } | Should -Be 14
            Get-TimelineDays @{ days = 400 } | Should -Be 28
            Get-TimelineDays @{ days = 0 } | Should -Be 21
            Get-TimelineDays @{ days = 'many' } | Should -Be 21
        }
        It 'runs as the tool, from the sources the config names, on the archive it is given' {
            $a = New-EvalArchive
            Write-Summary $a.results $script:Rel (ConvertTo-Sealed (New-Summary))
            [ordered]@{ timeline = [ordered]@{ days = 7; evalRuns = @(@{ path = $a.results }) } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $a.dir 'config.json')
            $tool = Join-Path $PSScriptRoot '../../tools/fill-sealed-evals.ps1'
            $out = & pwsh -NoProfile -File $tool -ConfigDir $a.dir -ArchiveDir $a.archive
            $LASTEXITCODE | Should -Be 0
            $r = ($out -join "`n") | ConvertFrom-Json
            $r.weeks_filled | Should -Be 1
            Get-Line $r.weeks[0] | Should -Be '2026-09-14 filled added 2 left 0 calls 5 sessions 0'
            (($out -join "`n") -match 'cse_|SAMPLE|sample-skill') | Should -Be $false
        }
    }
}

Describe 'Eval runs: the usage feed block' {
    BeforeAll {
        $script:FeedDir = Join-Path $PSScriptRoot '../../tests/fixtures/ports/usage-feed'
        $script:Sid = 'cse_SAMPLE0000000001'
        # The port's fixtures, which skills-evals pins too, were written at table 2026-11-20. The shipped table prices
        # their models the same (UsageCore.Tests.ps1 holds it to the pinned table), so only its id is held here.
        $script:PortWeights = Get-TimelineWeights
        $script:PortWeights['id'] = '2026-11-20'
        Mock Get-TimelineWeights { $script:PortWeights }
        $held = $script:PortWeights
        Mock Get-TimelineWeights -ModuleName Timeline { $held }.GetNewClosure()
        & (Get-Module Timeline) { $script:FeedWeights = $null }
        $script:Weights = $script:PortWeights
        $script:Close = { param($A, $B) [Math]::Abs([double]$A - [double]$B) -le 1e-9 * [Math]::Max(1.0, [Math]::Max([Math]::Abs([double]$A), [Math]::Abs([double]$B))) }
        # What the port's fixtures expect, row by row, and the hour's points: the list of what differs, empty when it
        # is all the same. A row's counts are input, 5-minute write, 1-hour write, cache read, output.
        function Test-FixtureRows([string]$Name) {
            $got = ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir "$Name.summary.json"))
            $want = Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir "$Name.expected.json") | ConvertFrom-Json -AsHashtable
            $bad = [Collections.Generic.List[string]]::new()
            if (-not $got) { return @('no result') }
            if ($got.counted -ne $want.counted) { $bad.Add('counted') }
            if ($got.run -cne $want.group -or [string]$got.session -cne [string]$want.session) { $bad.Add('identity') }
            if ($got.place -cne [string]$want.place) { $bad.Add("place $($got.place) for $($want.place)") }
            if (@($got.rows).Count -ne @($want.rows).Count) { $bad.Add("rows $(@($got.rows).Count) for $(@($want.rows).Count)"); return $bad }
            $byKey = @{}
            foreach ($r in $got.rows) { $byKey["$($r.bucket)|$($r.role)|$($r.model)"] = $r }
            foreach ($e in $want.rows) {
                $r = $byKey["$(ConvertTo-Epoch $e.bucket)|$($e.record)|$($e.model)"]
                if (-not $r) { $bad.Add("row $($e.record) $($e.bucket) $($e.model) missing"); continue }
                $t = $e.tokens
                $counts = @($t.input, $t.cache_write_5m, $t.cache_write_1h, $t.cache_read, $t.output)
                for ($i = 0; $i -lt 5; $i++) { if ([long]$r.k[$i] -ne [long]$counts[$i]) { $bad.Add("count $i of $($e.record) $($e.bucket)") } }
                foreach ($f in 'subject', 'target', 'arm', 'effort') { if ($r[$f] -cne [string]$e[$f]) { $bad.Add("$f of $($e.record) $($e.bucket)") } }
                if ([long]$r.n -ne [long]$e.calls) { $bad.Add("calls of $($e.record) $($e.bucket)") }
                if ($r.basis -cne $e.basis) { $bad.Add("basis of $($e.record) $($e.bucket): $($r.basis) for $($e.basis)"); continue }
                if ($e.basis -eq 'dollars') {
                    if (-not (& $script:Close $r.usd $e.usd) -or $r.assumed -ne 1) { $bad.Add("dollars of $($e.record) $($e.bucket)") }
                }
                if ($e.basis -eq 'none') { if ($null -ne $r.points) { $bad.Add('points of an unpriced row') } }
                elseif (-not (& $script:Close $r.points $e.points)) { $bad.Add("points of $($e.record) $($e.bucket): $($r.points) for $($e.points)") }
            }
            # The hour's points, from tokens and from dollars apart, and the calls no price covers.
            $hours = @{}
            foreach ($r in $got.rows) {
                $h = $r.bucket - $r.bucket % 3600
                if (-not $hours.ContainsKey($h)) { $hours[$h] = @{ t = 0.0; d = 0.0; u = 0L } }
                switch ($r.basis) { 'tokens' { $hours[$h].t += $r.points } 'dollars' { $hours[$h].d += $r.points } default { $hours[$h].u += $r.n } }
            }
            if ($hours.Count -ne @($want.hourly).Count) { $bad.Add('hours') }
            foreach ($h in $want.hourly) {
                $x = $hours[[long](ConvertTo-Epoch $h.hour)]
                if (-not $x -or -not (& $script:Close $x.t $h.points_tokens) -or -not (& $script:Close $x.d $h.points_dollars) -or $x.u -ne $h.unpriced_calls) { $bad.Add("hour $($h.hour)") }
            }
            # The publisher's own figure.
            if ($null -eq $want.compare) { if ($null -ne $got.compare) { $bad.Add('compare of none') } }
            else {
                if ($got.compare -ne $want.compare.result) { $bad.Add("compare $($got.compare) for $($want.compare.result)") }
                elseif ($want.compare.result -ne 'not_compared' -and -not (& $script:Close $got.reader_points $want.compare.reader_token_points)) { $bad.Add('reader points') }
            }
            $bad
        }

        # One trial's summary as the harness writes it, with the block its publisher would write from the same figures:
        # an agent of four turns on one model (one call, 30 seconds) and a judge on another (one call, 10 seconds).
        function New-ShadowSummary {
            param([string]$Run = 'r-shadow-1', [string]$Arm = 'with', [string]$Scope = 'trial', [switch]$NoBlock, [scriptblock]$Mutate,
                [double]$PointsScale = 1.0, [string]$Table = '2026-11-20', [switch]$NoPublisher, $Readings = @())
            $model = {
                param($In, $Write, $Read, $Out, $Cost)
                [ordered]@{ calls = 1; duration_ms = 30000; num_turns = 4; cost_usd = $Cost; cache_creation = [ordered]@{ ephemeral_5m_input_tokens = $Write; ephemeral_1h_input_tokens = 0 }
                    models = [ordered]@{ 'M' = [ordered]@{ input_tokens = $In; cache_creation_input_tokens = $Write; cache_read_input_tokens = $Read; output_tokens = $Out; cost_usd = $Cost } } }
            }
            $agent = & $model 10 20 1000 100 0.5; $agent.models = [ordered]@{ 'claude-sonnet-5-5' = $agent.models['M'] }
            $judge = & $model 5 0 0 7 0.01; $judge.models = [ordered]@{ 'claude-haiku-5-5' = $judge.models['M'] }; $judge.num_turns = 1; $judge.duration_ms = 10000
            $s = [ordered]@{
                arm = $Arm; skill = 'sample-skill'; harness = @{ effort = 'high' }
                run = [ordered]@{ id = $Run; session_id = $script:Sid; billing = 'subscription'; location = 'cloud' }
                usage = [ordered]@{ measured = [ordered]@{ scope = $Scope; ended_at = '2026-10-04T10:07:10Z'; agent = $agent; judge = $judge
                        calls = @([ordered]@{ role = 'agent'; started_at = '2026-10-04T10:01:00Z'; ended_at = '2026-10-04T10:01:30Z'; duration_ms = 30000 }, [ordered]@{ role = 'judge'; started_at = '2026-10-04T10:07:00Z'; ended_at = '2026-10-04T10:07:10Z'; duration_ms = 10000 }) } }
            }
            if (-not $NoBlock) {
                $points = (Get-CallPoints -Weights $script:Weights -Model 'claude-sonnet-5-5' -Tokens ([long[]]@(10, 20, 0, 1000, 100))).points + (Get-CallPoints -Weights $script:Weights -Model 'claude-haiku-5-5' -Tokens ([long[]]@(5, 0, 0, 0, 7))).points
                $feed = [ordered]@{ v = 1; group = $Run; session = $script:Sid; billing = 'subscription'
                    tags = [ordered]@{ subject = 'skill'; target = 'sample-skill'; arm = $Arm; effort = 'high' }
                    records = @([ordered]@{ id = 'agent'; calls = 4; spans = @(, @('2026-10-04T10:01:00.000Z', '2026-10-04T10:01:30.000Z')); cost_usd = 0.5
                            usage = @([ordered]@{ model = 'claude-sonnet-5-5'; cost_usd = 0.5; tokens = [ordered]@{ input = 10; output = 100; cache_read = 1000; cache_write_5m = 20; cache_write_1h = 0 } }) },
                        [ordered]@{ id = 'judge'; calls = 1; spans = @(, @('2026-10-04T10:07:00Z', '2026-10-04T10:07:10Z')); cost_usd = 0.01
                            usage = @([ordered]@{ model = 'claude-haiku-5-5'; cost_usd = 0.01; tokens = [ordered]@{ input = 5; output = 7 } }) }) }
                if (-not $NoPublisher) { $feed.publisher = [ordered]@{ table = $Table; token_points = $points * $PointsScale } }
                if (@($Readings).Count) { $feed.readings = @($Readings) }
                $s.usage_feed = $feed
            }
            if ($Mutate) { & $Mutate $s }
            $s | ConvertTo-Json -Depth 12
        }
        function Write-ShadowFile([string]$Folder, [string]$Rel, [string]$Json, [int]$Minute = 0) {
            $path = Join-Path $Folder $Rel
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $path)
            [IO.File]::WriteAllText($path, $Json)
            [IO.File]::SetLastWriteTimeUtc($path, [datetime]::new(2026, 10, 4, 11, $Minute, 0, [DateTimeKind]::Utc))
        }
        # One summary at a new place, read into a new state; the state says what the shadow counted.
        function Read-One([string]$Json, $State = (New-TimelineState), [string]$Folder = (New-Dir), [string]$Rel = 'results/r1/a/summary.json', [int]$Minute = 0, [string]$Key = 'k1') {
            Write-ShadowFile $Folder $Rel $Json $Minute
            $root = @{ name = 'eval runs'; kind = 'folder'; key = $Key; place = 'windows'; path = $Folder; ok = $true }
            Update-EvalRuns -State $State -Roots @($root) -Now $script:Now -Days 7 -BudgetSeconds 20 | Should -Be $true
            $State
        }
        function Get-Counts($State) { $s = $State.feed_shadow; "compared $($s.compared) differing $($s.differing) matched $($s.matched) mismatched $($s.mismatched) not_compared $($s.not_compared) no_block $($s.no_block) invalid $($s.invalid_block)" }
        function Get-Sum($State) { (@(0..4 | ForEach-Object { $i = $_; [long](@($State.rows.Values | ForEach-Object { $_.k[$i] }) | Measure-Object -Sum).Sum }) -join ',') }
    }

    AfterAll { & (Get-Module Timeline) { $script:FeedWeights = $null } }

    Context 'The port''s fixtures' {
        It 'reads every valid fixture into the rows, calls, prices, hourly points and publisher check it expects' {
            $names = @(Get-ChildItem -LiteralPath $script:FeedDir -Filter 'valid-*.summary.json' | ForEach-Object { $_.Name -replace '\.summary\.json$', '' })
            $names.Count | Should -Be 17
            foreach ($name in $names) { @(Test-FixtureRows $name) -join '; ' | Should -Be '' -Because $name }
        }
        It 'reads no feed from an invalid fixture, or one over a check the schema cannot state' {
            $names = @(Get-ChildItem -LiteralPath $script:FeedDir | Where-Object { $_.Name -match '^(invalid|limit)-.*\.summary\.json$' } | ForEach-Object { $_.Name -replace '\.summary\.json$', '' })
            $names.Count | Should -Be 19
            foreach ($name in $names) { ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir "$name.summary.json")) | Should -BeNullOrEmpty -Because $name }
        }
        It 'files the same rows for a block with ignored tags, and reads a block at the size cap but not a byte over it' {
            $one = ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'valid-single-record.summary.json'))
            $ignored = ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'valid-ignored-tag.summary.json'))
            ($ignored.rows | ConvertTo-Json -Depth 6) | Should -Be ($one.rows | ConvertTo-Json -Depth 6)
            ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'valid-at-size-cap.summary.json')) | Should -Not -BeNullOrEmpty
            ConvertFrom-UsageFeed (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'limit-over-size-cap.summary.json')) | Should -BeNullOrEmpty
        }
        It 'reads only the block of a file, never another top-level key' {
            $text = (Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'valid-billing-api.summary.json'))
            (ConvertFrom-UsageFeed $text).counted | Should -Be $false
            ConvertFrom-UsageFeed '[1, 2]' | Should -BeNullOrEmpty
            ConvertFrom-UsageFeed 'not json' | Should -BeNullOrEmpty
            ConvertFrom-UsageFeed '{ "usage_feed": 3 }' | Should -BeNullOrEmpty
        }
        It 'tells keys apart by case, and counts a whole number written with a fraction as one' {
            $text = Get-Content -Raw -LiteralPath (Join-Path $script:FeedDir 'valid-single-record.summary.json')
            ConvertFrom-UsageFeed ($text -replace '"records"', '"Records"') | Should -BeNullOrEmpty
            ConvertFrom-UsageFeed ($text -replace '"input": 1200', '"input": 1200.0') | Should -Not -BeNullOrEmpty
            ConvertFrom-UsageFeed ($text -replace '"input": 1200', '"input": 1200.5') | Should -BeNullOrEmpty
            ConvertFrom-UsageFeed ($text -replace '"input": 1200', '"input": true') | Should -BeNullOrEmpty
            ConvertFrom-UsageFeed ($text -replace '2026-12-08T12:03:10Z', '2026-02-30T12:03:10Z') | Should -BeNullOrEmpty
        }
    }

    Context 'Filing from the block' {
        It 'files a summary with a block from the block, counts the publisher''s figure and dates the switch' {
            $st = Read-One (New-ShadowSummary)
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 1 mismatched 0 not_compared 0 no_block 0 invalid 0'
            Get-Sum $st | Should -Be '15,20,0,1000,107'
            $st.rows.Count | Should -Be 2
            $st.feed_shadow.since | Should -Be $script:Now.ToUnixTimeSeconds()
            $st.feed_shadow.switched | Should -Be $script:Now.ToUnixTimeSeconds()
        }
        It 'files what the block says where the summary''s own fields say otherwise' {
            $st = Read-One (New-ShadowSummary -Mutate {
                    param($s)
                    $s.usage_feed.records[0].usage[0].tokens.input = 11
                    $s.usage_feed.tags.arm = 'without'
                    $s.usage_feed.records[1].tags = [ordered]@{ arm = 'other' }
                })
            Get-Sum $st | Should -Be '16,20,0,1000,107'
            (@($st.agents.Values | ForEach-Object { "$($_.type):$($_.arm)" } | Sort-Object) -join ' ') | Should -Be 'agent:without judge:other'
        }
        It 'counts nothing for a block billed otherwise than to the plan, whatever the summary''s own fields say' {
            $st = Read-One (New-ShadowSummary -Mutate { param($s) $s.usage_feed.billing = 'api' })
            $st.rows.Count | Should -Be 0
            $st.evals.runs.Count | Should -Be 0
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 0 mismatched 0 not_compared 0 no_block 0 invalid 0'
            $st.feed_shadow.switched | Should -BeNullOrEmpty
        }
        It 'reads a summary with no block, or with one that is no feed block, by its own fields and counts it' {
            $st = Read-One (New-ShadowSummary -NoBlock)
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 0 mismatched 0 not_compared 0 no_block 1 invalid 0'
            Get-Sum $st | Should -Be '15,20,0,1000,107'
            $st.feed_shadow.switched | Should -BeNullOrEmpty
            $bad = Read-One (New-ShadowSummary -Mutate { param($s) $s.usage_feed.v = 2; $s.usage_feed.records[0].usage[0].tokens.input = 99 })
            Get-Counts $bad | Should -Be 'compared 0 differing 0 matched 0 mismatched 0 not_compared 0 no_block 1 invalid 1'
            Get-Sum $bad | Should -Be '15,20,0,1000,107'
            $big = Read-One (New-ShadowSummary -Mutate { param($s) $s.usage_feed.tags.arm = 'x' * 97 })
            $big.feed_shadow.invalid_block | Should -Be 1
        }
        It 'counts a publisher''s figure that is more than 0.1% off as mismatched, and one at another table or none as not compared' {
            $c = 'compared 0 differing 0'; $rest = 'no_block 0 invalid 0'
            Get-Counts (Read-One (New-ShadowSummary -PointsScale 1.01)) | Should -Be "$c matched 0 mismatched 1 not_compared 0 $rest"
            Get-Counts (Read-One (New-ShadowSummary -PointsScale 0.9985)) | Should -Be "$c matched 0 mismatched 1 not_compared 0 $rest"
            Get-Counts (Read-One (New-ShadowSummary -PointsScale 1.0005)) | Should -Be "$c matched 1 mismatched 0 not_compared 0 $rest"
            Get-Counts (Read-One (New-ShadowSummary -Table '2026-10-01')) | Should -Be "$c matched 0 mismatched 0 not_compared 1 $rest"
            Get-Counts (Read-One (New-ShadowSummary -NoPublisher)) | Should -Be "$c matched 0 mismatched 0 not_compared 1 $rest"
            # A model the table lacks leaves the figure with nothing to be compared to.
            $unknown = Read-One (New-ShadowSummary -Mutate { param($s) $s.usage_feed.records[1].usage[0].model = 'claude-mystery-9'; $s.usage_feed.records[1].usage[0].cost_usd = 0.01 })
            $unknown.feed_shadow.not_compared | Should -Be 1
        }
        It 'counts a file once however often it is read, and again when it is written again' {
            $dir = New-Dir; $other = New-Dir
            $st = Read-One (New-ShadowSummary) -Folder $dir
            $null = Read-One (New-ShadowSummary) $st -Folder $other -Key 'k2'
            $null = Read-One (New-ShadowSummary) $st -Folder $dir -Minute 30
            $st.feed_shadow.matched | Should -Be 1
            $null = Read-One (New-ShadowSummary -Mutate { param($s) $s.usage_feed.records[0].usage[0].tokens.input = 11 }) $st -Folder $dir -Minute 40
            $st.feed_shadow.matched + $st.feed_shadow.mismatched | Should -Be 2
            Get-Sum $st | Should -Be '16,20,0,1000,107'
        }
        It 'keeps the counters when the state is saved, and makes them part of the document and the index only once a block was read' {
            $none = Read-One (New-ShadowSummary -NoBlock)
            (ConvertTo-TimelineDocument -State $none -Weights $script:Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now).Contains('feed_check') | Should -Be $false
            $st = Read-One (New-ShadowSummary)
            # The shadow step's record, as a state from before the switch holds it.
            $st.feed_shadow.compared = 40; $st.feed_shadow.differing = 1; $st.feed_shadow.differing_rows = 1
            $path = Join-Path (New-Dir) 'state.json'
            Save-TimelineState $st $path
            $back = Read-TimelineState $path
            $doc = ConvertTo-TimelineDocument -State $back -Weights $script:Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now
            "$($doc.feed_check.compared) $($doc.feed_check.differing) $($doc.feed_check.differing_rows) $($doc.feed_check.matched)" | Should -Be '40 1 1 1'
            $doc.feed_check.since | Should -Be $script:Now.ToUnixTimeSeconds()
            $doc.feed_check.Contains('switched') | Should -Be $false
            ($doc.feed_check | ConvertTo-Json -Depth 4).Contains('r-shadow-1') | Should -Be $false
            # Read again from the start, the counts of files start again with the rows; the record and the switch's time stay.
            $back['ctx_rebuild'] = 'old'
            Start-ContextRebuild $back
            (@($back.feed_shadow.Keys | Sort-Object) -join ' ') | Should -Be 'compared differing differing_entry differing_identity differing_rows last_differing since switched'
            $back.feed_shadow.compared | Should -Be 40
            $back.feed_shadow.switched | Should -Be $script:Now.ToUnixTimeSeconds()
        }
        It 'reads a file by its own fields when the block reader fails, and counts the fault' {
            Mock -ModuleName Timeline ConvertFrom-UsageFeed { throw 'sample failure' }
            $st = Read-One (New-ShadowSummary)
            Get-Sum $st | Should -Be '15,20,0,1000,107'
            "$($st.feed_shadow.errors) $($st.feed_shadow.no_block) $($st.feed_shadow.invalid_block)" | Should -Be '1 0 0'
            $st.feed_shadow.switched | Should -BeNullOrEmpty
        }
        It 'never asks the summary''s own reader about a file with a block, also when the run takes its count back' {
            Mock -ModuleName Timeline ConvertFrom-EvalSummary { }
            Mock -ModuleName Timeline Get-EvalRunId { }
            $dir = New-Dir
            $st = Read-One (New-ShadowSummary) -Folder $dir
            $st.rows.Count | Should -Be 2
            $null = Read-One (New-ShadowSummary -Mutate { param($s) $s.run.billing = 'api'; $s.usage_feed.billing = 'api' }) $st -Folder $dir -Minute 30
            $st.rows.Count | Should -Be 0
            Should -Invoke -ModuleName Timeline ConvertFrom-EvalSummary -Times 0 -Exactly
            Should -Invoke -ModuleName Timeline Get-EvalRunId -Times 0 -Exactly
        }
        It 'adds nothing for a block with more rows than a file may add, and does not fall back to the summary''s fields' {
            $st = Read-One (New-ShadowSummary -Mutate {
                    param($s)
                    $spans = @(0..63 | ForEach-Object { $t = [datetime]::new(2026, 10, 3, 0, 0, 0, [DateTimeKind]::Utc).AddMinutes(5 * $_).ToString('yyyy-MM-ddTHH:mm:ssZ'); , @($t, $t) })
                    $s.usage_feed.records = @('a', 'b', 'c', 'd' | ForEach-Object { [ordered]@{ id = $_; calls = 64; spans = $spans; usage = @([ordered]@{ model = 'claude-haiku-5-5'; tokens = [ordered]@{ input = 6400 } }) } })
                })
            $st.rows.Count | Should -Be 0
            $st.feed_shadow.invalid_block | Should -Be 0
        }
    }

    Context 'The switch changes nothing on file' {
        BeforeAll {
            # The reader as it was before the switch: no file has a block to file from.
            $script:RealFeed = Get-Command ConvertFrom-UsageFeed -CommandType Function
            function Get-Canon($Value) {
                if ($Value -is [Collections.IDictionary]) { '{' + ((@($Value.Keys | Sort-Object { [string]$_ }) | ForEach-Object { "$_`:" + (Get-Canon $Value[$_]) }) -join ',') + '}' }
                elseif ($Value -is [Collections.IList]) { '[' + ((@($Value) | ForEach-Object { Get-Canon $_ }) -join ',') + ']' }
                else { ConvertTo-Json $Value -Compress }
            }
            function Get-Filed($State) { Get-Canon @{ rows = $State.rows; agents = $State.agents; sessions = $State.sessions; runs = $State.evals.runs; slots = $State.evals.slots } }
            # The shadow tests' summary in the shapes the publisher writes, each run its own.
            function Write-Corpus([string]$Folder, [int]$Minute = 0) {
                $all = [ordered]@{
                    'r-plain'    = New-ShadowSummary -Run 'r-plain'
                    'r-local'    = New-ShadowSummary -Run 'r-local' -Mutate { param($s) $s.run.Remove('session_id'); $s.usage_feed.Remove('session'); $s.usage_feed.location = 'cloud' }
                    'r-guidance' = New-ShadowSummary -Run 'r-guidance' -Mutate { param($s) $s.subject = 'guidance'; $s.section = 'sample-section'; $s.usage_feed.tags.subject = 'guidance'; $s.usage_feed.tags.target = 'sample-section' }
                    'r-dollars'  = New-ShadowSummary -Run 'r-dollars' -Mutate {
                        param($s) $m = $s.usage.measured.judge.models; $m['claude-mystery-9'] = $m['claude-haiku-5-5']; $m.Remove('claude-haiku-5-5')
                        $s.usage_feed.records[1].usage[0].model = 'claude-mystery-9' 
                    }
                    'r-costonly' = New-ShadowSummary -Run 'r-costonly' -Mutate { param($s) $s.usage.measured.judge.Remove('models'); $s.usage_feed.records[1].Remove('usage') }
                    'r-spans'    = New-ShadowSummary -Run 'r-spans' -Mutate {
                        param($s) $s.usage.measured.calls += [ordered]@{ role = 'agent'; started_at = '2026-10-04T10:14:00Z'; ended_at = '2026-10-04T10:15:00Z'; duration_ms = 60000 }
                        $s.usage_feed.records[0].spans = @(@('2026-10-04T10:01:00.000Z', '2026-10-04T10:01:30.000Z'), @('2026-10-04T10:14:00.000Z', '2026-10-04T10:15:00.000Z'))
                    }
                    'r-noblock'  = New-ShadowSummary -Run 'r-noblock' -NoBlock
                    'r-invalid'  = New-ShadowSummary -Run 'r-invalid' -Mutate { param($s) $s.usage_feed.v = 2 }
                }
                foreach ($run in $all.Keys) { Write-ShadowFile $Folder "results/$run/a/summary.json" $all[$run] $Minute }
            }
            function Read-Corpus($State, [string]$Folder, [string]$Key = 'k1') {
                $root = @{ name = 'eval runs'; kind = 'folder'; key = $Key; place = 'windows'; path = $Folder; ok = $true }
                Update-EvalRuns -State $State -Roots @($root) -Now $script:Now -Days 7 -BudgetSeconds 60 | Should -Be $true
            }
        }
        BeforeEach {
            $script:OldPath = $false
            Mock -ModuleName Timeline ConvertFrom-UsageFeed { if (-not $script:OldPath) { & $script:RealFeed @PesterBoundParameters } }
        }
        It 'leaves every row and entry filed before as it was, and files none of them again' {
            $dir = New-Dir; Write-Corpus $dir
            $st = New-TimelineState
            $script:OldPath = $true; Read-Corpus $st $dir
            $st.feed_shadow.switched | Should -BeNullOrEmpty
            $before = Get-Filed $st
            $st.evals.runs.Count | Should -Be 8
            $script:OldPath = $false
            # The same files, written again as they were, and then the same files under another source.
            Write-Corpus $dir -Minute 30; Read-Corpus $st $dir
            Get-Filed $st | Should -BeExactly $before
            $other = New-Dir; Write-Corpus $other; Read-Corpus $st $other 'k2'
            Get-Filed $st | Should -BeExactly $before
            # Nothing was filed from a block, so the switch has no date yet.
            $st.feed_shadow.switched | Should -BeNullOrEmpty
        }
        It 'makes the same state and the same document from fresh files as the old reader did' {
            $dir = New-Dir; Write-Corpus $dir
            $old = New-TimelineState; $new = New-TimelineState
            $script:OldPath = $true; Read-Corpus $old $dir
            $script:OldPath = $false; Read-Corpus $new $dir
            $new.feed_shadow.switched | Should -Be $script:Now.ToUnixTimeSeconds()
            Get-Filed $new | Should -BeExactly (Get-Filed $old)
            $document = {
                param($State)
                $doc = ConvertTo-TimelineDocument -State $State -Weights $script:Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 7
                # The counts of how the files were read are the one thing that differs.
                $doc.Remove('feed_check')
                $doc | ConvertTo-Json -Depth 20 -Compress
            }
            (& $document $new) | Should -BeExactly (& $document $old)
        }
        It 'leaves a feed row with tokens and no dollars on a model the table lacks unpriced, and a summary''s own row priced like its family' {
            $mystery = {
                param($s) $m = $s.usage.measured.judge.models; $m['claude-haiku-4-9'] = $m['claude-haiku-5-5']; $m.Remove('claude-haiku-5-5'); $m['claude-haiku-4-9'].Remove('cost_usd')
                $s.usage_feed.records[1].usage[0].model = 'claude-haiku-4-9'; $s.usage_feed.records[1].usage[0].Remove('cost_usd')
            }
            $points = {
                param($State)
                $path = Join-Path (New-Dir) 'state.json'; Save-TimelineState $State $path
                $doc = ConvertTo-TimelineDocument -State (Read-TimelineState $path) -Weights $script:Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $script:Now -Days 7
                @($doc.rows | Where-Object { $doc.models[$_[3]] -ceq 'claude-haiku-4-9' })[0][11]
            }
            $new = Read-One (New-ShadowSummary -Mutate $mystery)
            (& $points $new) | Should -BeNullOrEmpty
            @($new.evals.runs.Values)[0].unpriced.Count | Should -Be 1
            $script:OldPath = $true
            $old = Read-One (New-ShadowSummary -Mutate $mystery)
            (& $points $old) | Should -BeGreaterThan 0
            @($old.evals.runs.Values)[0].Contains('unpriced') | Should -Be $false
        }
        It 'fills a sealed week from a block file' {
            $dir = New-Dir; $archive = Join-Path $dir 'archive'; $results = Join-Path $dir 'results'
            $log = Join-Path (New-Dir) "$script:Sid.jsonl"
            Write-Lines $log (New-Call -Session $script:Sid -Time '2026-09-15T10:01:00Z')
            $st = New-TimelineState
            Update-FromTranscript -State $st -Path $log -Root 'windows'
            Save-TimelineBlocks -State $st -ArchiveDir $archive -Weights $script:Weights -Clone '' -Now $script:Now -Days 7
            Write-ShadowFile $results 'r-shadow-1/a/summary.json' ((New-ShadowSummary -Table 'none').Replace('2026-10-04T', '2026-09-15T'))
            Mock -ModuleName Timeline ConvertFrom-EvalSummary { }
            $root = @{ name = 'eval runs'; kind = 'folder'; key = 'k1'; place = 'windows'; path = $results; ok = $true }
            $r = Update-SealedEvals -ArchiveDir $archive -Roots @($root) -Now $script:Now -Days 7 -Weights $script:Weights
            "$($r.weeks[0].status) $($r.weeks[0].rows_added)" | Should -Be 'filled 2'
            Should -Invoke -ModuleName Timeline ConvertFrom-EvalSummary -Times 0 -Exactly
        }
    }

    Context 'The readings of the CLI against the endpoint''s' {
        BeforeAll {
            function Read-Reading([double]$Percent, [string]$Run = 'r-reading') {
                $r = @([ordered]@{ at = '2026-10-04T10:07:11Z'; meter = 'seven_day'; reader = 'cli'; percent = $Percent })
                Read-One (New-ShadowSummary -Run $Run -Readings $r)
            }
            # The endpoint's readings a quarter hour before and after the CLI's (10:07:11).
            function Set-Meter($State, [double]$Before, [double]$After) {
                $State.meter[[string](ConvertTo-Epoch '2026-10-04T10:00:00Z')] = @($Before, $null, $null)
                $State.meter[[string](ConvertTo-Epoch '2026-10-04T10:15:00Z')] = @($After, $null, $null)
            }
            function Get-Readings($State) { "checked $($State.feed_shadow.readings_checked) apart $($State.feed_shadow.readings_apart) unchecked $($State.feed_shadow.readings_unchecked) waiting $(@($State.feed_shadow.pending).Count)" }
        }
        It 'checks that [p, p+1) and [q-0.5, q+0.5) overlap, for the readings on both sides of it' {
            # The CLI's 63 says [63, 64); the endpoint's 63 says [62.5, 63.5): they overlap. Its 62 and 64 do too or not
            # by the half: [62, 63) meets [62.5, 63.5), and [64, 65) does not.
            foreach ($case in @(@(63, 63, 63, 0), @(62, 63, 63, 0), @(64, 63, 63, 1), @(61, 63, 63, 1), @(63, 62, 64, 0), @(66, 62, 64, 1), @(60, 62, 64, 1), @(64, 62, 64, 0))) {
                $st = Read-Reading $case[0]
                Set-Meter $st $case[1] $case[2]
                Test-FeedReadings -State $st -Now ($script:Now.ToUnixTimeSeconds())
                Get-Readings $st | Should -Be "checked 1 apart $($case[3]) unchecked 0 waiting 0" -Because ($case -join ' ')
            }
        }
        It 'waits for the endpoint''s reading after it, and gives up on one when the window is over' {
            $st = Read-Reading 63
            Get-Readings $st | Should -Be 'checked 0 apart 0 unchecked 0 waiting 1'
            $st.meter[[string](ConvertTo-Epoch '2026-10-04T10:00:00Z')] = @(63.0, $null, $null)
            $at = ConvertTo-Epoch '2026-10-04T10:07:11Z'
            Test-FeedReadings -State $st -Now ($at + 600)
            Get-Readings $st | Should -Be 'checked 0 apart 0 unchecked 0 waiting 1'
            Test-FeedReadings -State $st -Now ($at + 7201)
            Get-Readings $st | Should -Be 'checked 0 apart 0 unchecked 1 waiting 0'
        }
        It 'leaves a reading unchecked across a fall of the meter (a reset), or with neighbors more than the window away' {
            $st = Read-Reading 63
            Set-Meter $st 90 2
            Test-FeedReadings -State $st -Now ($script:Now.ToUnixTimeSeconds())
            Get-Readings $st | Should -Be 'checked 0 apart 0 unchecked 1 waiting 0'
            $far = Read-Reading 63
            $far.meter[[string](ConvertTo-Epoch '2026-10-04T08:00:00Z')] = @(63.0, $null, $null)
            $far.meter[[string](ConvertTo-Epoch '2026-10-04T12:00:00Z')] = @(63.0, $null, $null)
            Test-FeedReadings -State $far -Now ($script:Now.ToUnixTimeSeconds() + 7200)
            Get-Readings $far | Should -Be 'checked 0 apart 0 unchecked 1 waiting 0'
        }
        It 'takes only the CLI''s readings of the weekly meters, never into the series the page draws' {
            $mixed = @([ordered]@{ at = '2026-10-04T10:07:11Z'; meter = 'seven_day'; reader = 'usage_endpoint'; percent = 63 }, [ordered]@{ at = '2026-10-04T10:07:11Z'; meter = 'five_hour'; reader = 'cli'; percent = 63 })
            $st = Read-One (New-ShadowSummary -Readings $mixed)
            Get-Readings $st | Should -Be 'checked 0 apart 0 unchecked 0 waiting 0'
            $st.meter.Count | Should -Be 0
        }
    }

    Context 'A source''s name' {
        It 'is read as a slug of at most 32 characters that no other source has, and left out otherwise' {
            $dirs = @(1..7 | ForEach-Object { New-Dir })
            $entry = { param($i, $name) $e = [ordered]@{ path = $dirs[$i] }; if ($null -ne $name) { $e.name = $name }; [pscustomobject]$e }
            $settings = [pscustomobject]@{ evalRuns = @((& $entry 0 'public-results'), (& $entry 1 'Bad Name'), (& $entry 2 'public-results'), (& $entry 3 $null), (& $entry 4 ('a' * 32)), (& $entry 5 ('a' * 33)), (& $entry 6 7)) }
            $roots = @(Get-EvalRunRoots -Settings $settings -ConfigDir (New-Dir) 3>$null)
            $roots.Count | Should -Be 7
            ($roots | ForEach-Object { if ($_.ContainsKey('feed_name')) { $_.feed_name } else { '-' } }) -join ' ' | Should -Be "public-results - - - $('a' * 32) - -"
            $warnings = @(Get-EvalRunRoots -Settings $settings -ConfigDir (New-Dir) 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
            $warnings.Count | Should -Be 4
        }
        It 'does not change how a source is read' {
            $dir = New-Dir
            $with = @(Get-EvalRunRoots -Settings ([pscustomobject]@{ evalRuns = @([pscustomobject]@{ path = $dir; name = 'sample' }) }) -ConfigDir (New-Dir))[0]
            $without = @(Get-EvalRunRoots -Settings ([pscustomobject]@{ evalRuns = @([pscustomobject]@{ path = $dir }) }) -ConfigDir (New-Dir))[0]
            $with.Remove('feed_name')
            ($with | ConvertTo-Json -Compress) | Should -Be ($without | ConvertTo-Json -Compress)
        }
    }

    Context 'The counts by a source''s name' {
        BeforeAll {
            # One summary read from a named (or unnamed) source into a state.
            function Read-Named([string]$Json, $State, [string]$Name, [string]$Folder = (New-Dir), [string]$Key = 'k1', [string]$Rel = 'results/r1/a/summary.json', [int]$Minute = 0) {
                Write-ShadowFile $Folder $Rel $Json $Minute
                $root = @{ name = 'eval runs'; kind = 'folder'; key = $Key; place = 'windows'; path = $Folder; ok = $true }
                if ($Name) { $root['feed_name'] = $Name }
                Update-EvalRuns -State $State -Roots @($root) -Now $script:Now -Days 7 -BudgetSeconds 20 | Should -Be $true
            }
            function Get-ByName($State, [string]$Name) { $c = $State.feed_shadow.by_name[$Name]; if ($c) { "$($c.files) $($c.mismatched) $($c.not_compared)" } else { 'none' } }
        }
        It 'counts the files a named source read, and how many were mismatched or not compared, apart from every other source' {
            $st = New-TimelineState
            Read-Named (New-ShadowSummary -Run 'r1') $st 'public-results' -Key 'k1' -Rel 'results/r1/a/summary.json'
            Read-Named (New-ShadowSummary -Run 'r2' -PointsScale 1.01) $st 'public-results' -Key 'k1' -Rel 'results/r2/a/summary.json'
            Read-Named (New-ShadowSummary -Run 'r3' -NoPublisher) $st 'public-results' -Key 'k1' -Rel 'results/r3/a/summary.json'
            Read-Named (New-ShadowSummary -Run 'r4') $st 'private-results' -Key 'k2' -Rel 'results/r4/a/summary.json'
            Get-ByName $st 'public-results' | Should -Be '3 1 1'
            Get-ByName $st 'private-results' | Should -Be '1 0 0'
            # The counters as a whole still say what they said: the by-name counts are a split of them.
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 2 mismatched 1 not_compared 1 no_block 0 invalid 0'
        }
        It 'counts nothing by name for a source with none, a summary with no block or one that counts for neither side' {
            $st = New-TimelineState
            Read-Named (New-ShadowSummary -Run 'r1') $st '' -Key 'k1' -Rel 'results/r1/a/summary.json'
            Read-Named (New-ShadowSummary -Run 'r2' -NoBlock) $st 'public-results' -Key 'k2' -Rel 'results/r2/a/summary.json'
            Read-Named (New-ShadowSummary -Run 'r3' -Mutate { param($s) $s.run.billing = 'api'; $s.usage_feed.billing = 'api' }) $st 'public-results' -Key 'k2' -Rel 'results/r3/a/summary.json'
            Get-ByName $st 'public-results' | Should -Be 'none'
            @($st.feed_shadow.by_name.Keys).Count | Should -Be 0
        }
        It 'counts a file once, for the source that read it first, however often or wherever it is read again' {
            $st = New-TimelineState; $one = New-Dir; $two = New-Dir
            Read-Named (New-ShadowSummary) $st 'first' -Folder $one -Key 'k1'
            Read-Named (New-ShadowSummary) $st 'second' -Folder $two -Key 'k2'
            Read-Named (New-ShadowSummary) $st 'first' -Folder $one -Key 'k1' -Minute 30
            Get-ByName $st 'first' | Should -Be '1 0 0'
            Get-ByName $st 'second' | Should -Be 'none'
            # And its agents say which source filed them, by the source's key.
            @($st.agents.Values | ForEach-Object { $_['src'] } | Select-Object -Unique) -join ' ' | Should -Be 'k1'
        }
        It 'leaves a run''s entries unnamed under a source with no name, and names none of them for a second source that reads the same run' {
            $st = New-TimelineState; $one = New-Dir; $two = New-Dir
            Read-Named (New-ShadowSummary) $st '' -Folder $one -Key 'k1'
            Read-Named (New-ShadowSummary) $st 'second' -Folder $two -Key 'k2'
            # The first source to read the run keeps it, named or not.
            @($st.agents.Values | ForEach-Object { $_['src'] } | Select-Object -Unique) -join ' ' | Should -Be 'k1'
            $st.evals.runs.Count | Should -Be 1
        }
        It 'files what was filed before the counters knew a name once more, counts it by name once, and leaves the counters as a whole alone' {
            $dir = New-Dir
            $st = New-TimelineState
            Read-Named (New-ShadowSummary) $st '' -Folder $dir
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 1 mismatched 0 not_compared 0 no_block 0 invalid 0'
            # The state as form 2 left it: no source on an entry, a record that says form 2, the source read in form 2.
            foreach ($a in $st.agents.Values) { $a.Remove('src') }
            foreach ($r in $st.evals.runs.Values) { $r.f = 2 }
            $st.evals.forms['k1'] = 2
            Read-Named (New-ShadowSummary) $st 'public-results' -Folder $dir
            Get-ByName $st 'public-results' | Should -Be '1 0 0'
            Get-Counts $st | Should -Be 'compared 0 differing 0 matched 1 mismatched 0 not_compared 0 no_block 0 invalid 0'
            @($st.agents.Values | ForEach-Object { $_['src'] } | Select-Object -Unique) -join ' ' | Should -Be 'k1'
            Get-Sum $st | Should -Be '15,20,0,1000,107'
            # Read once more in this form, nothing is counted again.
            $path = Join-Path $dir 'results/r1/a/summary.json'
            [IO.File]::SetLastWriteTimeUtc($path, [datetime]::new(2026, 10, 4, 11, 20, 0, [DateTimeKind]::Utc))
            Read-Named (New-ShadowSummary) $st 'public-results' -Folder $dir -Minute 20
            Get-ByName $st 'public-results' | Should -Be '1 0 0'
        }
        It 'keeps the counts by name when the state is saved' {
            $st = New-TimelineState
            Read-Named (New-ShadowSummary -PointsScale 1.01) $st 'public-results'
            $path = Join-Path (New-Dir) 'state.json'
            Save-TimelineState $st $path
            Get-ByName (Read-TimelineState $path) 'public-results' | Should -Be '1 1 0'
        }
    }

    Context 'usage-hourly.json' {
        BeforeAll {
            $script:PortDir = Join-Path $PSScriptRoot '../../tests/fixtures/ports/account-export'
            $script:HourNow = [datetimeoffset]'2026-10-04T12:00:00Z'
            # ConvertFrom-Json reads a time as a time: back to the text the file holds.
            function Get-Iso($Value) { if ($Value -is [datetime]) { $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $Value } }
            function ConvertTo-Hour([string]$At) { $t = ConvertTo-Epoch $At; [datetimeoffset]::FromUnixTimeSeconds($t - $t % 3600).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
            # A summary like New-ShadowSummary's, moved to another day and hour (its agent call ends at :01:30, its judge's at :07:10). With
            # -DollarJudge the judge kept only what its call cost: priced from dollars, in the block and in the summary alike.
            # -Scale multiplies the agent's token counts, so that a run holds points worth reading.
            function New-AtSummary([string]$Run, [string]$Day, [string]$Hour, [long]$Scale = 10000, [switch]$DollarJudge) {
                $json = (New-ShadowSummary -Run $Run -Mutate {
                        param($s)
                        $m = $s.usage.measured.agent.models['claude-sonnet-5-5']
                        foreach ($k in 'input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens', 'output_tokens') { $m[$k] = [long]$m[$k] * $Scale }
                        $s.usage.measured.agent.cache_creation.ephemeral_5m_input_tokens = [long]$s.usage.measured.agent.cache_creation.ephemeral_5m_input_tokens * $Scale
                        $t = $s.usage_feed.records[0].usage[0].tokens
                        foreach ($k in 'input', 'output', 'cache_read', 'cache_write_5m') { $t[$k] = [long]$t[$k] * $Scale }
                        $points = (Get-CallPoints -Weights (Get-TimelineWeights) -Model 'claude-sonnet-5-5' -Tokens ([long[]]@($t.input, $t.cache_write_5m, 0, $t.cache_read, $t.output))).points
                        if ($DollarJudge) {
                            $s.usage.measured.judge = [ordered]@{ calls = 1; duration_ms = 10000; num_turns = 1; cost_usd = 0.37; models = $null; cache_creation = $null }
                            $s.usage_feed.records[1] = [ordered]@{ id = 'judge'; calls = 1; spans = @(, @('2026-10-04T10:07:00Z', '2026-10-04T10:07:10Z')); cost_usd = 0.37 }
                        }
                        else { $points += (Get-CallPoints -Weights (Get-TimelineWeights) -Model 'claude-haiku-5-5' -Tokens ([long[]]@(5, 0, 0, 0, 7))).points }
                        $s.usage_feed.publisher.token_points = $points
                    }.GetNewClosure())
                $json -replace '2026-10-04T10:', "${Day}T${Hour}:"
            }
            # The scenario: two named sources and one without a name; transcripts of the machine's own; a meter that says where
            # the weeks of the page begin (resets on Monday the 28th and Monday the 5th, 17:00 UTC).
            function Invoke-HourScenario([string]$Dir, [switch]$NoExport) {
                $public = Join-Path $Dir 'public'; $other = Join-Path $Dir 'other'; $plain = Join-Path $Dir 'plain'
                $files = @(
                    @($public, 'results/r-a/x/a/summary.json', (New-AtSummary 'r-a' '2026-09-24' '14' -Scale 8000)),
                    @($public, 'results/r-b/x/a/summary.json', (New-AtSummary 'r-b' '2026-09-30' '09' -Scale 12000)),
                    @($public, 'results/r-c/x/a/summary.json', (New-AtSummary 'r-c' '2026-10-02' '20' -Scale 9000 -DollarJudge)),
                    @($public, 'results/r-d/x/a/summary.json', (New-AtSummary 'r-d' '2026-10-03' '22' -Scale 15000)),
                    @($other, 'results/r-g/x/a/summary.json', (New-AtSummary 'r-g' '2026-10-01' '12' -Scale 7000)),
                    @($plain, 'results/r-e/x/a/summary.json', (New-AtSummary 'r-e' '2026-10-01' '03' -Scale 5000)),
                    # The same run as r-b, found by the source with no name too: counted once, for the first source to read it.
                    @($plain, 'results/r-b/x/a/summary.json', (New-AtSummary 'r-b' '2026-09-30' '09' -Scale 12000)))
                foreach ($f in $files) { Write-ShadowFile $f[0] $f[1] $f[2] }
                $projects = Join-Path $Dir 'projects'
                Write-Lines (Join-Path $projects 'p/session-aaaa.jsonl') (New-Call -Request 'q1' -Time '2026-09-24T15:01:00Z' -Read 3000000), (New-Call -Request 'q2' -Time '2026-09-30T10:01:00Z' -Read 2000000), (New-Call -Request 'q3' -Time '2026-10-03T22:30:00Z' -Output 70000 -Read 4000000)
                $state = New-TimelineState
                $state.meter[[string](ConvertTo-Epoch '2026-09-25T10:00:00Z')] = @(20.0, $null, (ConvertTo-Epoch '2026-09-28T17:00:00Z'))
                $state.meter[[string](ConvertTo-Epoch '2026-10-03T10:00:00Z')] = @(50.0, $null, (ConvertTo-Epoch '2026-10-05T17:00:00Z'))
                Save-TimelineState $state (Join-Path $Dir 'timeline-state.json')
                # The account's ledger of routine runs, in the clone the meter history keeps: one at a cost that spans two hours (05:40
                # to 06:40) and one with no cost recorded.
                $clone = Join-Path $Dir 'clone'; $null = New-Item -ItemType Directory -Force -Path (Join-Path $clone 'spend')
                [IO.File]::WriteAllText((Join-Path $clone 'spend/routine-fires.jsonl'), (@(
                            '{"fired_at":"2026-10-02T05:40:00Z","finished_at":"2026-10-02T06:40:00Z","session_usage_cost_usd":1.85,"name":"Example routine","trigger_id":"trig_example","session_id":"cse_EXAMPLEROUTINE001","last_served_model":"claude-opus-5-5"}',
                            '{"fired_at":"2026-10-03T08:00:00Z","finished_at":"2026-10-03T08:20:00Z","name":"Example routine","trigger_id":"trig_example","session_id":"cse_EXAMPLEROUTINE002","last_served_model":"claude-opus-5-5"}') -join "`n") + "`n")
                $export = Join-Path $Dir 'export'
                $config = [pscustomobject]@{ key = 'A' * 43; gistId = 'abc'; meterHistory = [pscustomobject]@{ clone = $clone; path = 'spend/meter-history.csv' }; timeline = [pscustomobject]@{ days = 7; evalRuns = @(
                            [pscustomobject]@{ path = $public; name = 'public-results' }, [pscustomobject]@{ path = $other; name = 'other-results' }, [pscustomobject]@{ path = $plain }) } }
                if (-not $NoExport) { $config | Add-Member export ([pscustomobject]@{ dir = $export }) }
                $roots = @(@{ name = 'windows'; path = $projects; ok = $true })
                $sent = [Collections.Generic.List[object]]::new()
                $publish = { param($Id, $Files) $sent.Add($Files) }.GetNewClosure()
                Invoke-AiUsageTimeline -ConfigDir $Dir -Config $config -Now $script:HourNow -Roots $roots -Publish $publish
                @{ export = $export; sent = $sent.Count; config = $config; roots = $roots; publish = $publish }
            }
            function Get-DocRows($Doc) { @($Doc.rows | Where-Object { $null -ne $_[11] -and -not ($_.Count -gt 19 -and $null -ne $_[19]) }) }
            $script:Close = { param($A, $B) [Math]::Abs([double]$A - [double]$B) -le 1e-9 * [Math]::Max(1.0, [Math]::Max([Math]::Abs([double]$A), [Math]::Abs([double]$B))) }
        }

        It 'writes, at a publish, the points of the open weeks by UTC hour, for the logs and for each named source' {
            $dir = New-Dir
            $run = Invoke-HourScenario $dir
            $run.sent | Should -Be 1
            $file = Join-Path $run.export 'usage-hourly.json'
            @(Get-ChildItem -LiteralPath $run.export -Force).Name -join ',' | Should -Be 'usage-hourly.json'
            $text = [IO.File]::ReadAllText($file)
            $text.EndsWith("`n") | Should -Be $true
            $x = $text | ConvertFrom-Json -AsHashtable
            $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json -AsHashtable -Depth 20
            ($x.Keys | Sort-Object) -join ' ' | Should -Be 'complete feeds from generated_at logged readings schema tables to'
            $x.schema | Should -Be 1
            (Get-Iso $x.generated_at) | Should -Be '2026-10-04T12:00:00Z'
            (Get-Iso $x.from) | Should -Be '2026-09-21T00:00:00Z'
            (Get-Iso $x.to) | Should -Be '2026-10-04T12:00:00Z'
            $x.complete | Should -Be $true
            $x.tables.Count | Should -Be 1
            "$($x.tables[0].id) $($x.tables[0].usd_per_point) $(Get-Iso $x.tables[0].from)" | Should -Be '2026-11-20 12.35 2026-09-21T00:00:00Z'
            ($x.feeds.Keys | Sort-Object) -join ' ' | Should -Be 'other-results public-results'
            # Every hour is a whole UTC hour, in order, with points.
            foreach ($h in @($x.logged.Keys) + @($x.feeds.Values | ForEach-Object { $_.by_hour.Keys })) { $h | Should -Match '^2026-\d\d-\d\dT\d\d:00:00Z$' }
            @($x.logged.Keys) -join ',' | Should -Be ((@($x.logged.Keys) | Sort-Object) -join ',')
            # The logs' hours add up to the document's own unscaled points, for the whole span.
            # The rows, and the routine runs the page's estimate adds: a run's dollars over the table's dollars a point, spread over
            # the five-minute buckets it lasted (week.html, entries()).
            $rows = Get-DocRows $doc
            $rows.Count | Should -BeGreaterThan 10
            $doc.routines.Count | Should -Be 2
            $byHour = @{}
            foreach ($r in $rows) { $h = ConvertTo-Hour ([datetimeoffset]::FromUnixTimeSeconds([long]$r[0]).ToString('o')); $byHour[$h] = [double]$byHour[$h] + [double]$r[11] }
            foreach ($run in $doc.routines) {
                if ($null -eq $run[4]) { continue }
                $first = [long]$run[0] - [long]$run[0] % 300
                $n = [Math]::Min(288, [Math]::Max(1, [Math]::Ceiling(([long]$run[1] - $first) / 300.0)))
                for ($k = 0; $k -lt $n; $k++) { $h = ConvertTo-Hour ([datetimeoffset]::FromUnixTimeSeconds($first + 300 * $k).ToString('o')); $byHour[$h] = [double]$byHour[$h] + $run[4] / $doc.usd_per_point / $n }
            }
            # The routine run of an hour (05:40 to 06:40) is in both of the hours it lasted in: 4 buckets of its 12 in the first.
            $x.logged['2026-10-02T05:00:00Z'] | Should -BeGreaterThan 0.04
            $x.logged['2026-10-02T05:00:00Z'] | Should -BeLessThan 0.06
            $x.logged['2026-10-02T06:00:00Z'] | Should -BeGreaterThan 0.09
            # The hours add up to the document's own unscaled points, for the whole span, and hour by hour.
            $want = ($byHour.Values | Measure-Object -Sum).Sum
            $got = ($x.logged.Values | Measure-Object -Sum).Sum
            (& $script:Close $got $want) | Should -Be $true -Because "$got for $want"
            $byHour.Count | Should -Be $x.logged.Count
            foreach ($h in $byHour.Keys) { (& $script:Close $x.logged[$h] $byHour[$h]) | Should -Be $true -Because $h }
            # A named source holds its own runs' hours only: one at the hour its calls ended, with the transcripts' own use
            # in the same hour left to the logs.
            $x.feeds['public-results'].by_hour.Count | Should -Be 4
            $x.feeds['other-results'].by_hour.Count | Should -Be 1
            $x.feeds['public-results'].by_hour.Contains('2026-10-03T22:00:00Z') | Should -Be $true
            ($x.logged['2026-10-03T22:00:00Z'] -gt $x.feeds['public-results'].by_hour['2026-10-03T22:00:00Z']) | Should -Be $true
            # The unnamed source's run r-e is in the logs and in no feed; r-b is the named source's, though both read it.
            $x.logged.Contains('2026-10-01T03:00:00Z') | Should -Be $true
            $x.feeds['public-results'].by_hour.Contains('2026-10-01T03:00:00Z') | Should -Be $false
            $x.feeds['public-results'].by_hour.Contains('2026-09-30T09:00:00Z') | Should -Be $true
            $x.feeds['public-results'].files | Should -Be 4
            "$($x.feeds['other-results'].files) $($x.feeds['other-results'].mismatched) $($x.feeds['other-results'].not_compared)" | Should -Be '1 0 0'
            "$($x.feeds['public-results'].mismatched) $($x.feeds['public-results'].not_compared) $($x.feeds['public-results'].sealed_weeks)" | Should -Be '0 0 0'
            "$($x.readings.compared) $($x.readings.disagree)" | Should -Be '0 0'
        }
        It 'holds, for a week of a source, the points of that week''s eval runs, and nothing but numbers, times and the source''s own name' {
            $dir = New-Dir
            $run = Invoke-HourScenario $dir
            $text = [IO.File]::ReadAllText((Join-Path $run.export 'usage-hourly.json'))
            $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json -AsHashtable -Depth 20
            $x = $text | ConvertFrom-Json -AsHashtable
            # The runs of the named sources, as the harness entries of the document hold them.
            $harness = @($doc.rows | Where-Object { $_[2] -ge 0 -and $doc.agents[$_[2]].harness -and $null -ne $_[11] })
            $named = ($x.feeds.Values | ForEach-Object { $_.by_hour.Values } | Measure-Object -Sum).Sum
            $unnamed = @($harness | Where-Object { $doc.agents[$_[2]].desc -like '* r-e' }) | ForEach-Object { [double]$_[11] } | Measure-Object -Sum
            (& $script:Close (($harness | ForEach-Object { [double]$_[11] } | Measure-Object -Sum).Sum) ($named + $unnamed.Sum)) | Should -Be $true
            # Nothing that names anything: no session, run, skill, title, project or path.
            foreach ($word in 'cse_', 'SAMPLE', 'r-a', 'r-e', 'sample-skill', 'sample-repo', 'session-aaaa', 'SECRET', 'EXAMPLEROUTINE', 'Example routine', 'trig_', $dir, 'agent', 'judge') { $text.Contains($word) | Should -Be $false -Because $word }
        }
        It 'leaves out what Claude Duet''s credit paid for, a row with no price and what the page infers; adds what the table prices from dollars' {
            $weights = Get-TimelineWeights
            $at = [long](ConvertTo-Epoch '2026-10-03T22:10:00Z')
            $row = { param($t, $agent, $points, $paid) $r = @($t, 0, $agent, 0, 0, 1, 1, 0, 0, 0, 1, $points, 0.0, @(), @(), '', '', 0, 0); if ($null -ne $paid) { $r += @($paid) }; , $r }
            $doc = @{ complete = $true; rows = @(
                    (& $row $at -1 1.5 $null), (& $row ($at + 300) -1 2.0 0.4), (& $row ($at + 600) -1 $null $null), (& $row ($at + 4000) 0 0.25 $null), (& $row ($at + 4300) 1 0.125 $null)) }
            $doc.rows[4] += @($null, 0.5)
            $x = Get-UsageHourly -State (New-TimelineState) -Doc $doc -AgentFeeds @{ 0 = 'public-results' } -FeedNames @('public-results', 'quiet') -Now $script:HourNow -Days 7 -Weights $weights -SealedWeeks 3
            ($x.logged.Keys -join ' ') | Should -Be '2026-10-03T22:00:00Z 2026-10-03T23:00:00Z'
            $x.logged['2026-10-03T22:00:00Z'] | Should -Be 1.5
            $x.logged['2026-10-03T23:00:00Z'] | Should -Be 0.375
            ($x.feeds.Keys -join ' ') | Should -Be 'public-results quiet'
            ($x.feeds['public-results'].by_hour.Keys -join ' ') | Should -Be '2026-10-03T23:00:00Z'
            $x.feeds['public-results'].by_hour['2026-10-03T23:00:00Z'] | Should -Be 0.25
            $x.feeds['public-results'].sealed_weeks | Should -Be 3
            $x.feeds['quiet'].by_hour.Count | Should -Be 0
            "$($x.feeds['quiet'].files) $($x.feeds['quiet'].mismatched) $($x.feeds['quiet'].not_compared)" | Should -Be '0 0 0'
        }
        It 'adds the cloud routine runs as the page''s estimate does: dollars over the table''s rate, spread over the buckets they lasted, none for a run with no cost, none to a feed' {
            $weights = Get-TimelineWeights
            $t = [long](ConvertTo-Epoch '2026-10-03T10:50:00Z')
            $routines = [Collections.Generic.List[object]]::new()
            # Three buckets (10:50, 10:55, 11:00); a start inside a bucket begins at the bucket's start.
            $routines.Add(@(($t + 100), ($t + 700), 'x', 'm', 12.35))
            $routines.Add(@($t, ($t + 60), 'y', 'm', $null))
            # A run that ends before it starts is one bucket; one longer than a day is 288.
            $routines.Add(@($t, ($t - 500), 'z', 'm', 12.35))
            $routines.Add(@($t, ($t + 10 * 86400), 'w', 'm', (12.35 * 288)))
            $doc = @{ complete = $true; rows = @(); routines = $routines.ToArray() }
            $x = Get-UsageHourly -State (New-TimelineState) -Doc $doc -AgentFeeds @{} -FeedNames @('public-results') -Now $script:HourNow -Days 7 -Weights $weights -SealedWeeks 0
            (& $script:Close $x.logged['2026-10-03T10:00:00Z'] (2 / 3 + 1 + 2)) | Should -Be $true
            (& $script:Close $x.logged['2026-10-03T11:00:00Z'] (1 / 3 + 12)) | Should -Be $true
            (& $script:Close (($x.logged.Values | Measure-Object -Sum).Sum) (1 + 1 + 288)) | Should -Be $true
            $x.feeds['public-results'].by_hour.Count | Should -Be 0
        }
        It 'files the runs again for their source''s name in the open weeks only: every sealed week stays byte for byte, and the open rows stay as they were but for the new mark' {
            # A form-2 state: three weeks of runs, one week sealed already (09-14), one to be sealed by the run that files again (09-21).
            $dir = New-Dir; $folder = Join-Path $dir 'public'
            $canon = {
                param($v)
                if ($v -is [Collections.IDictionary]) { '{' + ((@($v.Keys | Sort-Object { [string]$_ }) | ForEach-Object { "$_`:" + (& $canon $v[$_]) }) -join ',') + '}' }
                elseif ($v -is [Collections.IList]) { '[' + ((@($v) | ForEach-Object { & $canon $_ }) -join ',') + ']' }
                else { ConvertTo-Json $v -Compress }
            }
            $rowsOf = { param($st) (@($st.rows.Keys | Sort-Object) | ForEach-Object { "$_=$(& $canon $st.rows[$_])" }) -join "`n" }
            $config = [pscustomobject]@{ key = 'A' * 43; gistId = 'abc'; timeline = [pscustomobject]@{ days = 7; evalRuns = @([pscustomobject]@{ path = $folder; name = 'public-results' }) } }
            $publish = { param($Id, $Files) }
            $run = { param($at) Invoke-AiUsageTimeline -ConfigDir $dir -Config $config -Now $at -Roots @() -Publish $publish }
            Write-ShadowFile $folder 'results/r-0/x/a/summary.json' (New-AtSummary 'r-0' '2026-09-16' '10' -Scale 6000)
            & $run ([datetimeoffset]'2026-09-24T12:00:00Z')
            Write-ShadowFile $folder 'results/r-a/x/a/summary.json' (New-AtSummary 'r-a' '2026-09-24' '14' -Scale 8000)
            Write-ShadowFile $folder 'results/r-b/x/a/summary.json' (New-AtSummary 'r-b' '2026-09-30' '09' -Scale 12000)
            Write-ShadowFile $folder 'results/r-c/x/a/summary.json' (New-AtSummary 'r-c' '2026-10-03' '22' -Scale 9000 -DollarJudge)
            & $run ([datetimeoffset]'2026-10-04T12:00:00Z')
            $archive = Join-Path $dir 'archive'
            @(Get-ChildItem -LiteralPath $archive -Filter 'block-*.json').Name -join ' ' | Should -Be 'block-2026-09-14.json'
            $sealed = [IO.File]::ReadAllBytes((Join-Path $archive 'block-2026-09-14.json'))
            # The state as form 2 left it, kept to be put back.
            $keep = New-Dir; Copy-Item -LiteralPath $dir -Destination $keep -Recurse
            $kept = Join-Path $keep (Split-Path -Leaf $dir)
            $statePath = Join-Path $dir 'timeline-state.json'
            $st = Read-TimelineState $statePath
            foreach ($a in $st.agents.Values) { $a.Remove('src') }
            $st.feed_shadow.Remove('by_name')
            foreach ($r in $st.evals.runs.Values) { $r.f = 2 }
            foreach ($k in @($st.evals.forms.Keys)) { $st.evals.forms[$k] = 2 }
            Save-TimelineState $st $statePath
            $before = Read-TimelineState $statePath
            $beforeRows = & $rowsOf $before
            @($before.agents.Values | Where-Object { $_.ContainsKey('src') }).Count | Should -Be 0
            # The run that files them again, a week later in the plan's weeks: it seals the week of the 21st as well.
            $later = [datetimeoffset]'2026-10-06T12:00:00Z'
            & $run $later
            $after = Read-TimelineState $statePath
            # Counted by name once, for the two runs filed again (the two in the open weeks), and not again in the whole counters.
            $after.feed_shadow.by_name['public-results'].files | Should -Be 2
            $after.feed_shadow.compared | Should -Be $before.feed_shadow.compared
            # What was read in form 2 is read in the latest form now, and nothing is left to read.
            (@($after.evals.runs.Values | ForEach-Object { $_.f } | Select-Object -Unique) -join ' ') | Should -Be '4'
            $after.files_pending | Should -BeLessOrEqual 0
            # 1. Sealed weeks: the week sealed before is untouched, and the weeks sealed by this run are what they are when no run files anything again.
            [IO.File]::ReadAllBytes((Join-Path $archive 'block-2026-09-14.json')) -join ',' | Should -Be ($sealed -join ',')
            @(Get-ChildItem -LiteralPath $archive -Filter 'block-*.json').Name -join ' ' | Should -Be 'block-2026-09-14.json block-2026-09-21.json'
            $refiled = @{}
            foreach ($f in Get-ChildItem -LiteralPath $archive -Filter 'block-*.json') { $refiled[$f.Name] = [IO.File]::ReadAllBytes($f.FullName) -join ',' }
            $refiledDoc = [IO.File]::ReadAllText((Join-Path $dir 'timeline.json'))
            $refiledRows = & $rowsOf $after
            $refiledAgents = $after.agents
            # The control: the same state, in the latest form, and the same run.
            Remove-Item -LiteralPath $dir -Recurse -Force
            Copy-Item -LiteralPath $kept -Destination (Split-Path -Parent $dir) -Recurse
            & $run $later
            foreach ($f in Get-ChildItem -LiteralPath $archive -Filter 'block-*.json') { ([IO.File]::ReadAllBytes($f.FullName) -join ',') | Should -Be $refiled[$f.Name] -Because $f.Name }
            # 2. The open weeks: the document is the same, and so is every row of the state, which is what the rows were before.
            [IO.File]::ReadAllText((Join-Path $dir 'timeline.json')) | Should -Be $refiledDoc
            $control = Read-TimelineState $statePath
            $refiledRows | Should -Be (& $rowsOf $control)
            $refiledRows | Should -Be $beforeRows
            # 3. The one new thing is the source's mark on the entries of the runs filed again, which are those with a row in the open weeks
            # (from the 28th); an entry that only sealed weeks use is as it was. Every other field of an entry is as it was.
            $from = [long](ConvertTo-Epoch '2026-09-28T00:00:00Z')
            $openAgents = @($refiledRows.Split("`n") | Where-Object { [long]$_.Split('|')[0] -ge $from } | ForEach-Object { $_.Split('|')[2] } | Select-Object -Unique)
            $openAgents.Count | Should -Be 4
            $before.agents.Count | Should -Be $refiledAgents.Count
            foreach ($aid in $before.agents.Keys) {
                $now = $refiledAgents[$aid]
                if ($openAgents -contains $aid) { $now['src'] | Should -Not -BeNullOrEmpty } else { $now.ContainsKey('src') | Should -Be $false }
                $copy = @{}; foreach ($k in $now.Keys) { if ($k -ne 'src') { $copy[$k] = $now[$k] } }
                (& $canon $copy) | Should -Be (& $canon $before.agents[$aid])
            }
        }
        It 'counts a run for its source once the source has a name, however long after the run was read the name was given' {
            # The incident: the open weeks' runs were read while their source had no name, and the name was added later, to a
            # source whose files are not read again. The run's source is the one thing that never changes, so it is kept by key.
            $dir = New-Dir; $folder = Join-Path $dir 'public'; $export = Join-Path $dir 'export'
            Write-ShadowFile $folder 'results/r-a/x/a/summary.json' (New-AtSummary 'r-a' '2026-09-30' '09' -Scale 12000)
            $entry = { param($Name) $e = [pscustomobject]@{ path = $folder }; if ($Name) { $e | Add-Member name $Name }; $e }
            $configOf = { param($Name) [pscustomobject]@{ key = 'A' * 43; gistId = 'abc'; export = [pscustomobject]@{ dir = $export }; timeline = [pscustomobject]@{ days = 7; evalRuns = @(& $entry $Name) } } }
            $publish = { param($Id, $Files) }
            $read = { Get-Content -Raw -LiteralPath (Join-Path $export 'usage-hourly.json') | ConvertFrom-Json -AsHashtable }
            Invoke-AiUsageTimeline -ConfigDir $dir -Config (& $configOf $null) -Now $script:HourNow -Roots @() -Publish $publish
            $x = & $read
            $x.feeds.Count | Should -Be 0
            $x.logged['2026-09-30T09:00:00Z'] | Should -BeGreaterThan 0
            # The name is given; the file stays as it was, and is not read again.
            Invoke-AiUsageTimeline -ConfigDir $dir -Config (& $configOf 'public-results') -Now $script:HourNow.AddMinutes(31) -Roots @() -Publish $publish
            $y = & $read
            ($y.feeds.Keys -join ' ') | Should -Be 'public-results'
            ($y.feeds['public-results'].by_hour.Keys -join ' ') | Should -Be '2026-09-30T09:00:00Z'
            (& $script:Close $y.feeds['public-results'].by_hour['2026-09-30T09:00:00Z'] $x.logged['2026-09-30T09:00:00Z']) | Should -Be $true
            # What the logs hold is as it was; the name changes nothing about the points.
            (($y.logged.Keys | ForEach-Object { "$_=$($y.logged[$_])" }) -join ' ') | Should -Be (($x.logged.Keys | ForEach-Object { "$_=$($x.logged[$_])" }) -join ' ')
            # A name changed later moves the run to the new name, and no name takes it out of every feed again.
            Invoke-AiUsageTimeline -ConfigDir $dir -Config (& $configOf 'renamed') -Now $script:HourNow.AddMinutes(62) -Roots @() -Publish $publish
            $z = & $read
            ($z.feeds.Keys -join ' ') | Should -Be 'renamed'
            $z.feeds['renamed'].by_hour.Count | Should -Be 1
        }
        It 'files a run read in the form that kept only a name again, for its source, and keeps a run another source filed first' {
            $dir = New-Dir; $folder = Join-Path $dir 'public'; $export = Join-Path $dir 'export'
            Write-ShadowFile $folder 'results/r-a/x/a/summary.json' (New-AtSummary 'r-a' '2026-09-30' '09' -Scale 12000)
            $configOf = { param($Name) $e = [pscustomobject]@{ path = $folder }; if ($Name) { $e | Add-Member name $Name }; [pscustomobject]@{ key = 'A' * 43; gistId = 'abc'; export = [pscustomobject]@{ dir = $export }; timeline = [pscustomobject]@{ days = 7; evalRuns = @($e) } } }
            $publish = { param($Id, $Files) }
            Invoke-AiUsageTimeline -ConfigDir $dir -Config (& $configOf $null) -Now $script:HourNow -Roots @() -Publish $publish
            # The state as form 3 left it (the source had no name then): no source on an entry, every record and source in form 3.
            $statePath = Join-Path $dir 'timeline-state.json'
            $st = Read-TimelineState $statePath
            foreach ($a in $st.agents.Values) { $a.Remove('src'); $a.Remove('feed') }
            foreach ($r in $st.evals.runs.Values) { $r.f = 3 }
            foreach ($k in @($st.evals.forms.Keys)) { $st.evals.forms[$k] = 3 }
            Save-TimelineState $st $statePath
            Invoke-AiUsageTimeline -ConfigDir $dir -Config (& $configOf 'public-results') -Now $script:HourNow.AddMinutes(31) -Roots @() -Publish $publish
            $x = Get-Content -Raw -LiteralPath (Join-Path $export 'usage-hourly.json') | ConvertFrom-Json -AsHashtable
            ($x.feeds['public-results'].by_hour.Keys -join ' ') | Should -Be '2026-09-30T09:00:00Z'
            (& $script:Close $x.feeds['public-results'].by_hour['2026-09-30T09:00:00Z'] $x.logged['2026-09-30T09:00:00Z']) | Should -Be $true
            $after = Read-TimelineState $statePath
            (@($after.evals.runs.Values | ForEach-Object { $_.f } | Select-Object -Unique) -join ' ') | Should -Be '4'
            # Counted once, in the rows and in the points: the run was filed again, not added.
            (@($after.rows.Values).Count) | Should -Be (@($st.rows.Values).Count)
        }
        It 'says which feed an entry counts for by its source first, by the name an earlier form kept where it has no source, and for no feed otherwise' {
            $weights = Get-TimelineWeights
            $at = [long](ConvertTo-Epoch '2026-10-03T22:10:00Z')
            $row = { param($t, $agent, $points) , @($t, 0, $agent, 0, 0, 1, 1, 0, 0, 0, 1, $points, 0.0, @(), @(), '', '', 0, 0) }
            $doc = @{ complete = $true; rows = @((& $row $at 0 1.0), (& $row $at 1 2.0), (& $row $at 2 4.0), (& $row $at 3 8.0), (& $row $at 4 16.0), (& $row $at 5 32.0)) }
            $feeds = @{
                0 = @{ src = 'k1'; feed = '' }              # a source that has a name now
                1 = @{ src = 'k2'; feed = '' }              # a source that has none
                2 = @{ src = ''; feed = 'older-name' }      # filed in form 3: the name it had then
                3 = @{ src = 'k1'; feed = 'older-name' }    # a source wins over the name an earlier form kept
                4 = 'plain-name'                            # a name alone, as the call was made before the sources were kept
                5 = @{ src = 'gone'; feed = '' } }          # a source the settings no longer have
            $x = Get-UsageHourly -State (New-TimelineState) -Doc $doc -AgentFeeds $feeds -FeedNames @('public-results', 'older-name', 'plain-name') -Now $script:HourNow -Days 7 -Weights $weights -SealedWeeks 0 -SourceNames @{ k1 = 'public-results' }
            $x.logged['2026-10-03T22:00:00Z'] | Should -Be 63
            $x.feeds['public-results'].by_hour['2026-10-03T22:00:00Z'] | Should -Be 9
            $x.feeds['older-name'].by_hour['2026-10-03T22:00:00Z'] | Should -Be 4
            $x.feeds['plain-name'].by_hour['2026-10-03T22:00:00Z'] | Should -Be 16
        }
        It 'counts the weeks the sealed-week fill filled from the copies it keeps, and only those' {
            $archive = Join-Path (New-Dir) 'archive'
            Get-SealedFillCount $archive | Should -Be 0
            $keep = Join-Path $archive 'before-eval-fill'; $null = New-Item -ItemType Directory -Force -Path $keep
            Get-SealedFillCount $archive | Should -Be 0
            foreach ($n in 'block-2026-09-14.json', 'block-2026-09-21.json', 'block-2026-09-28.json.part', 'block-bad.json', 'notes.txt') { [IO.File]::WriteAllText((Join-Path $keep $n), '{}') }
            Get-SealedFillCount $archive | Should -Be 2
        }
        It 'is written by a publish only, not by a run that did not publish, and never beside no "export" setting' {
            $dir = New-Dir
            $first = Invoke-HourScenario $dir
            $file = Join-Path $first.export 'usage-hourly.json'
            (Test-Path -LiteralPath $file) | Should -Be $true
            Remove-Item -LiteralPath $file
            # Five minutes later nothing is published, so nothing is written.
            Invoke-AiUsageTimeline -ConfigDir $dir -Config $first.config -Now $script:HourNow.AddMinutes(5) -Roots $first.roots -Publish $first.publish
            (Test-Path -LiteralPath $file) | Should -Be $false
            Invoke-AiUsageTimeline -ConfigDir $dir -Config $first.config -Now $script:HourNow.AddMinutes(31) -Roots $first.roots -Publish $first.publish
            (Test-Path -LiteralPath $file) | Should -Be $true
            (Get-Iso ([IO.File]::ReadAllText($file) | ConvertFrom-Json).generated_at) | Should -Be '2026-10-04T12:31:00Z'
            Remove-Item -LiteralPath $file
            Invoke-AiUsageTimeline -ConfigDir $dir -Config $first.config -Now $script:HourNow.AddMinutes(90) -Roots $first.roots -NoPublish
            (Test-Path -LiteralPath $file) | Should -Be $false
            $none = New-Dir
            $without = Invoke-HourScenario $none -NoExport
            (Test-Path -LiteralPath $without.export) | Should -Be $false
        }
        It 'leaves the old file as it was where it cannot write, says so by the kind of fault alone, and never stops the run' {
            $dir = New-Dir
            $first = Invoke-HourScenario $dir
            $file = Join-Path $first.export 'usage-hourly.json'
            $before = [IO.File]::ReadAllText($file)
            Remove-Item -LiteralPath $file; New-Item -ItemType Directory -Path $file | Out-Null
            $notes = @(Invoke-AiUsageTimeline -ConfigDir $dir -Config $first.config -Now $script:HourNow.AddMinutes(31) -Roots $first.roots -Publish $first.publish 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] })
            $notes.Count | Should -Be 1
            "$($notes[0])" | Should -Match '^timeline: usage export \(\w+\)$'
            "$($notes[0])".Contains($dir) | Should -Be $false
            @(Get-ChildItem -LiteralPath $first.export -Force).Name -join ',' | Should -Be 'usage-hourly.json'
            Remove-Item -LiteralPath $file -Recurse
            $before.Length | Should -BeGreaterThan 100
        }
        It 'reports the sealed-week fill''s weeks and the readings the shadow checked' {
            $dir = New-Dir
            $keep = Join-Path $dir 'archive/before-eval-fill'; $null = New-Item -ItemType Directory -Force -Path $keep
            foreach ($n in 'block-2026-09-14.json', 'block-2026-09-21.json') { [IO.File]::WriteAllText((Join-Path $keep $n), '{}') }
            $run = Invoke-HourScenario $dir
            $x = [IO.File]::ReadAllText((Join-Path $run.export 'usage-hourly.json')) | ConvertFrom-Json -AsHashtable
            "$($x.feeds['public-results'].sealed_weeks) $($x.feeds['other-results'].sealed_weeks)" | Should -Be '2 2'
            $state = Read-TimelineState (Join-Path $dir 'timeline-state.json')
            $state.feed_shadow.readings_checked = 4; $state.feed_shadow.readings_apart = 1
            $doc = Get-Content -Raw (Join-Path $dir 'timeline.json') | ConvertFrom-Json -AsHashtable -Depth 20
            $y = Get-UsageHourly -State $state -Doc $doc -AgentFeeds @{} -FeedNames @() -Now $script:HourNow -Days 7 -Weights (Get-TimelineWeights) -SealedWeeks 0
            "$($y.readings.compared) $($y.readings.disagree)" | Should -Be '4 1'
        }
        It 'is the pair of files the port keeps beside its schema, from the same run' {
            $dir = New-Dir
            $run = Invoke-HourScenario $dir
            $timeline = [IO.File]::ReadAllText((Join-Path $dir 'timeline.json'))
            $usage = [IO.File]::ReadAllText((Join-Path $run.export 'usage-hourly.json'))
            if ($env:AIU_WRITE_PORT_FIXTURES) {
                $null = New-Item -ItemType Directory -Force -Path $script:PortDir
                [IO.File]::WriteAllText((Join-Path $script:PortDir 'open-weeks.timeline.json'), $timeline, [Text.UTF8Encoding]::new($false))
                [IO.File]::WriteAllText((Join-Path $script:PortDir 'open-weeks.usage-hourly.json'), $usage, [Text.UTF8Encoding]::new($false))
            }
            # One compact line each; the line end after it is the writer's own (a checkout may change it).
            [IO.File]::ReadAllText((Join-Path $script:PortDir 'open-weeks.usage-hourly.json')).TrimEnd() | Should -Be $usage.TrimEnd()
            [IO.File]::ReadAllText((Join-Path $script:PortDir 'open-weeks.timeline.json')).TrimEnd() | Should -Be $timeline.TrimEnd()
        }
    }
}
