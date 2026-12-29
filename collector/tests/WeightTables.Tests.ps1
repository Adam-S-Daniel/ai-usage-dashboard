# Weight tables chosen by the time of a call (skills-evals#1274): collector/timeline-weights.json holds every accepted
# table with the instant it prices from. No network and no clock: every time is written here.
BeforeAll {
    Import-Module "$PSScriptRoot/../Timeline.psm1" -Force

    # The pinned index's second table prices from here.
    $script:Turn = [datetimeoffset]'2027-01-11T17:00:00Z'
    $script:Before = [long]([datetimeoffset]'2026-12-29T12:00:00Z').ToUnixTimeSeconds()
    $script:After = [long]([datetimeoffset]'2027-01-20T12:00:00Z').ToUnixTimeSeconds()
    $script:Times = @($script:Before, ($script:Turn.ToUnixTimeSeconds() - 1), $script:Turn.ToUnixTimeSeconds(), $script:After)
    $script:Tokens = [long[]]@(1000000, 2000000, 3000000, 4000000, 5000000)

    function script:New-State([object[]]$Calls) {
        $st = New-TimelineState
        $st.sessions['s'] = @{ title = 't'; title_rank = 0; entrypoint = 'cli'; thread = $false; remote = $false; repo = $null; branch = $null; root = 'windows'; prs = @(); project = $null; scheduled = $false }
        foreach ($c in $Calls) { $st.rows["$(([datetimeoffset]$c[0]).ToUnixTimeSeconds())|s||$($c[1])||0"] = @{ n = 1; k = @(10, 20, 30, 4000, 500); tools = @{}; skills = @() } }
        $st
    }
    function script:Get-Doc($State, $Weights, [datetimeoffset]$Now) {
        ConvertTo-TimelineDocument -State $State -Weights $Weights -Cloud @{ sessions = @(); routines = @() } -Roots @() -Complete $true -Now $Now
    }
    function script:Get-Hourly($Doc, $Weights, [datetimeoffset]$Now) {
        Get-UsageHourly -State (New-TimelineState) -Doc $Doc -AgentFeeds @{} -FeedNames @() -Now $Now -Days 21 -Weights $Weights -SealedWeeks 0
    }
    function script:Format-Spans($Export) { (@($Export.tables) | ForEach-Object { "$($_.id) $($_.usd_per_point) $($_.from)" }) -join '; ' }
    # The weights as they were before tables were chosen by time: the newest table alone, for all of time.
    function script:Get-NewestOnly {
        $w = Get-TimelineWeights
        $w.Remove('tables')
        $w
    }
    # A third table: the newest one with every weight doubled, at another rate, from a later weekly reset.
    function script:Get-ThreeTables {
        $w = Get-TimelineWeights
        $third = (Get-TimelineWeights).tables[-1]
        foreach ($row in $third.models.Values) { foreach ($kind in $row.Values) { $kind.point = 2 * $kind.point } }
        $third.id = 'test-third'; $third.effective = '2027-02-01T17:00:00Z'; $third.usd_per_point = 10.0
        $w.tables = @($w.tables) + @($third)
        $w
    }
}

Describe 'the weights file' {
    It 'lists the accepted tables oldest first, and its top level is the newest' {
        $w = Get-TimelineWeights
        (@($w.tables | ForEach-Object { $_.id }) -join ' ') | Should -Be '2026-11-20 2026-12-27'
        $w.id | Should -Be $w.tables[-1].id
        ($w.models | ConvertTo-Json -Depth 5) | Should -Be ($w.tables[-1].models | ConvertTo-Json -Depth 5)
    }
}

Describe 'a call priced by its time' {
    It 'keeps every figure of a model that any table holds, before and after 2027-01-11' {
        $w = Get-TimelineWeights
        $was = Get-NewestOnly
        $names = @($w.tables | ForEach-Object { $_.models.Keys } | Sort-Object -Unique)
        $names.Count | Should -Be 6
        foreach ($name in $names) {
            foreach ($model in $name, "$name[1m]", "$name-20261101") {
                $want = Get-CallPoints -Weights $was -Model $model -Tokens $script:Tokens
                foreach ($at in $script:Times) {
                    $got = Get-CallPoints -Weights $w -Model $model -Tokens $script:Tokens -At $at
                    "$model $at $($got.points) $($got.assumed) $($got.table)" | Should -Be "$model $at $($want.points) $($want.assumed) True"
                }
            }
        }
    }
    It 'takes a model the table in force lacks from the later table that has its own row' {
        $w = Get-TimelineWeights
        (Get-CallPoints -Weights $w -Model 'claude-opus-5-6' -Tokens $script:Tokens -At $script:Before).index | Should -Be 1
        (Get-CallPoints -Weights $w -Model 'claude-opus-5-5' -Tokens $script:Tokens -At $script:Before).index | Should -Be 0
        (Get-CallPoints -Weights $w -Model 'claude-opus-5-5' -Tokens $script:Tokens -At $script:After).index | Should -Be 1
    }
    It 'guesses a model no table has by family on the table in force, so it moves at the new table''s effective time' {
        $w = Get-TimelineWeights
        foreach ($case in @(@('claude-opus-4-8', 'opus'), @('claude-opus-6-0', 'opus'), @('claude-sonnet-5', 'sonnet'))) {
            $family = $case[1]
            $early = Get-CallPoints -Weights $w -Model $case[0] -Tokens $script:Tokens -At $script:Before
            $late = Get-CallPoints -Weights $w -Model $case[0] -Tokens $script:Tokens -At $script:After
            $early.points | Should -Be (Get-CallPoints -Weights $w -Model "claude-$family-5-5" -Tokens $script:Tokens -At $script:Before).points
            $late.points | Should -Be (Get-CallPoints -Weights $w -Model "claude-$family-5-6" -Tokens $script:Tokens -At $script:After).points
            "$($early.assumed) $($early.table) $($late.assumed) $($late.table)" | Should -Be '1 False 1 False'
        }
    }
    It 'keeps every figure of an earlier call when a third table is added, and prices later calls at it' {
        $two = Get-TimelineWeights
        $three = Get-ThreeTables
        $turn = ([datetimeoffset]'2027-02-01T17:00:00Z').ToUnixTimeSeconds()
        foreach ($name in @($two.tables | ForEach-Object { $_.models.Keys } | Sort-Object -Unique)) {
            foreach ($at in @($script:Times) + @($turn - 1)) {
                (Get-CallPoints -Weights $three -Model $name -Tokens $script:Tokens -At $at).points | Should -Be (Get-CallPoints -Weights $two -Model $name -Tokens $script:Tokens -At $at).points
            }
            $later = (Get-CallPoints -Weights $three -Model $name -Tokens $script:Tokens -At $turn).points
            [Math]::Abs($later - 2 * (Get-CallPoints -Weights $two -Model $name -Tokens $script:Tokens -At $turn).points) | Should -BeLessThan 1e-9
        }
    }
    It 'refuses weights whose tables are not a sound index' {
        $w = Get-TimelineWeights
        $w.tables[1].effective = $w.tables[0].effective
        { Get-CallPoints -Weights $w -Model 'claude-opus-5-5' -Tokens $script:Tokens -At $script:Before } | Should -Throw '*strictly increase*'
    }
}

Describe 'the timeline document by time' {
    It 'is what it was, row for row, today and after the new table''s effective time' {
        $calls = @(@('2026-12-28T10:00:00Z', 'claude-opus-5-5'), @('2026-12-29T11:00:00Z', 'claude-opus-5-6'), @('2026-12-29T11:05:00Z', 'claude-haiku-5-5'),
            @('2027-01-12T10:00:00Z', 'claude-sonnet-5-6'), @('2027-01-12T10:05:00Z', 'claude-sonnet-5-5'))
        $now = [datetimeoffset]'2027-01-13T00:00:00Z'
        $new = Get-Doc (New-State $calls) (Get-TimelineWeights) $now
        $old = Get-Doc (New-State $calls) (Get-NewestOnly) $now
        ($new | ConvertTo-Json -Depth 12 -Compress) | Should -Be ($old | ConvertTo-Json -Depth 12 -Compress)
        $new.rows.Count | Should -Be 5
    }
    It 'names the newest table in force or borrowed from, with its rate' {
        $w = Get-ThreeTables
        $now = [datetimeoffset]'2026-12-29T12:00:00Z'
        (Get-Doc (New-State @(, @('2026-12-29T11:00:00Z', 'claude-opus-5-5'))) $w $now).weights | Should -Be '2026-11-20'
        (Get-Doc (New-State @(, @('2026-12-29T11:00:00Z', 'claude-opus-5-6'))) $w $now).weights | Should -Be '2026-12-27'
        (Get-Doc (New-State @()) $w ([datetimeoffset]'2027-01-12T00:00:00Z')).weights | Should -Be '2026-12-27'
        $third = Get-Doc (New-State @()) $w ([datetimeoffset]'2027-02-02T00:00:00Z')
        "$($third.weights) $($third.usd_per_point)" | Should -Be 'test-third 10'
    }
    It 'prices an eval call without weights from its dollars at the rate in force at its time' {
        $w = Get-ThreeTables
        $st = New-State @(@('2027-01-29T10:00:00Z', 'model-without-weights'), @('2027-02-02T10:00:00Z', 'model-without-weights'))
        $st.agents['a'] = @{ type = 'judge'; desc = $null; harness = $true }
        foreach ($key in @($st.rows.Keys)) { $row = $st.rows[$key]; $row.usd = 123.5; $st.rows.Remove($key); $st.rows[$key.Replace('|s||', '|s|a|')] = $row }
        $doc = Get-Doc $st $w ([datetimeoffset]'2027-02-03T00:00:00Z')
        [Math]::Round($doc.rows[0][11], 9) | Should -Be 10
        [Math]::Round($doc.rows[1][11], 9) | Should -Be 12.35
    }
}

Describe 'usage-hourly.json tables by time' {
    It 'names one table while nothing is borrowed' {
        $now = [datetimeoffset]'2026-12-29T12:00:00Z'
        $w = Get-TimelineWeights
        $x = Get-Hourly (Get-Doc (New-State @(, @('2026-12-28T10:00:00Z', 'claude-opus-5-5'))) $w $now) $w $now
        Format-Spans $x | Should -Be '2026-11-20 12.35 2026-12-07T00:00:00Z'
    }
    It 'starts the lender''s span at the first hour that holds a borrowed row, and gives every hour a table that prices it' {
        $now = [datetimeoffset]'2026-12-29T12:00:00Z'
        $w = Get-TimelineWeights
        $calls = @(@('2026-12-28T10:00:00Z', 'claude-opus-5-5'), @('2026-12-28T12:20:00Z', 'claude-opus-5-6'), @('2026-12-28T14:00:00Z', 'claude-sonnet-5-5'), @('2026-12-28T15:00:00Z', 'claude-sonnet-5-6'))
        $doc = Get-Doc (New-State $calls) $w $now
        $x = Get-Hourly $doc $w $now
        Format-Spans $x | Should -Be '2026-11-20 12.35 2026-12-07T00:00:00Z; 2026-12-27 12.35 2026-12-28T12:00:00Z'
        # A reader takes the last span at or before an hour, and prices the hour's models by that table's own rows.
        foreach ($r in $doc.rows) {
            $hour = [long]$r[0] - [long]$r[0] % 3600
            $id = @($x.tables | Where-Object { ([datetimeoffset]$_.from).ToUnixTimeSeconds() -le $hour })[-1].id
            $row = @($w.tables | Where-Object { $_.id -eq $id })[0].models[$doc.models[$r[3]]]
            $row | Should -Not -BeNullOrEmpty
            $want = ($r[6] * $row.input.point + $r[7] * $row.cache_write_5m.point + $r[8] * $row.cache_write_1h.point + $r[9] * $row.cache_read.point + $r[10] * $row.output.point) / 1e6
            $r[11] | Should -Be $want
        }
    }
    It 'starts a span at each later effective time the file covers' {
        $w = Get-ThreeTables
        $now = [datetimeoffset]'2027-02-03T00:00:00Z'
        $x = Get-Hourly (Get-Doc (New-State @(, @('2027-01-12T10:00:00Z', 'claude-opus-5-5'))) $w $now) $w $now
        Format-Spans $x | Should -Be '2026-11-20 12.35 2027-01-11T00:00:00Z; 2026-12-27 12.35 2027-01-11T17:00:00Z; test-third 10 2027-02-01T17:00:00Z'
        $x = Get-Hourly (Get-Doc (New-State @()) $w ([datetimeoffset]'2027-01-13T00:00:00Z')) $w ([datetimeoffset]'2027-01-13T00:00:00Z')
        Format-Spans $x | Should -Be '2026-11-20 12.35 2026-12-21T00:00:00Z; 2026-12-27 12.35 2027-01-11T17:00:00Z'
    }
}

Describe 'the usage feed by time' {
    BeforeAll {
        # One record of one entry, at the publisher's own figure for the named table.
        function script:Read-Feed([string]$Model, [string]$Table, [string]$Day) {
            $w = Get-TimelineWeights
            $own = @($w.tables | Where-Object { $_.models.Contains($Model) })[0].models[$Model]
            $points = (10 * $own.input.point + 20 * $own.cache_write_5m.point + 40 * $own.cache_read.point + 50 * $own.output.point) / 1e6
            $feed = [ordered]@{ v = 1; group = 'r-1'; billing = 'subscription'
                records = @([ordered]@{ id = 'agent'; calls = 1; spans = @(, @("${Day}T10:01:00Z", "${Day}T10:02:00Z"))
                        usage = @([ordered]@{ model = $Model; tokens = [ordered]@{ input = 10; output = 50; cache_read = 40; cache_write_5m = 20 } }) })
                publisher = [ordered]@{ table = $Table; token_points = $points } }
            ConvertFrom-UsageFeed -Text (@{ usage_feed = $feed } | ConvertTo-Json -Depth 8) -Weights $w
        }
    }
    It 'compares at the table in force when the run began, with that table''s own rows' {
        foreach ($case in @(
                @('claude-sonnet-5-5', '2026-11-20', '2026-12-29', 'match'),
                @('claude-sonnet-5-5', '2026-12-27', '2026-12-29', 'not_compared'),
                # Borrowed from a later table: priced, but not the table in force's own row.
                @('claude-sonnet-5-6', '2026-11-20', '2026-12-29', 'not_compared'),
                @('claude-sonnet-5-6', '2026-12-27', '2026-12-29', 'not_compared'),
                @('claude-sonnet-5-6', '2026-12-27', '2027-01-12', 'match'),
                @('claude-sonnet-5-5', '2026-11-20', '2027-01-12', 'not_compared'))) {
            $got = Read-Feed $case[0] $case[1] $case[2]
            "$($case[0]) $($case[1]) $($case[2]) $($got.compare)" | Should -Be "$($case[0]) $($case[1]) $($case[2]) $($case[3])"
            $got.rows[0].basis | Should -Be 'tokens'
        }
    }
}
