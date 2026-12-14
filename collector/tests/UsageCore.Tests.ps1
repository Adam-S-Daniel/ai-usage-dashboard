# Runs claude-plan-usage-estimator's language-neutral test vectors (vendored under tests/fixtures/usage-core/, pinned by
# its lock) through the collector's own functions: Get-UsageTokens (the token split), Get-ModelName and Get-CallPoints
# (model resolution and the all-models points). A vector the collector fails today is listed in $KnownFailures with its
# reason, and the test fails when a listed one starts passing or an unlisted one fails. The collector's pricing is not
# changed by this file.
BeforeAll {
    Import-Module "$PSScriptRoot/../Timeline.psm1" -Force
    $script:CoreDir = Join-Path $PSScriptRoot '../../tests/fixtures/usage-core'

    # What the vectors expect and the collector does not do yet. The fixes change what a transcript row is priced at, so
    # they wait until after Dec 29, 2026 (skills-evals#1265, rule 5); that one pull request empties this list.
    $script:KnownFailures = [ordered]@{
        'tokens_from_usage.residual-cache-write'        = 'the collector drops cache_creation_input_tokens beyond the 5-minute and 1-hour split instead of keeping it as a residual write'
        'tokens_from_usage.unsplit-cache-write'         = 'the collector files a write with no split as a 5-minute write; the vector keeps it apart as cache_write (the points are the same, see estimate.unsplit-write)'
        'tokens_from_usage.boolean-rejected'            = 'the collector casts a boolean to 1 instead of rejecting it'
        'tokens_from_usage.negative-rejected'           = 'the collector keeps a negative count instead of rejecting it'
        'tokens_from_usage.string-rejected'             = 'the collector casts a numeric string to a count instead of rejecting it'
        'tokens_from_usage.negative-in-split-rejected'  = 'the collector keeps a negative count in the cache split instead of rejecting it'
        'tokens_from_usage.boolean-in-split-rejected'   = 'the collector casts a boolean in the cache split to a count instead of rejecting it'
        'resolve_model.case-insensitive'                = 'the collector looks a model up case-sensitively, so a differently cased name falls to the family fallback (the same row, flagged as assumed)'
        'resolve_model.longest-prefix'                  = 'the collector resolves only an exact name (after its date and bracket suffixes), so a longer name falls to the family fallback (the same row, flagged as assumed)'
        'estimate.residual-write'                       = 'the collector drops the residual cache write, as tokens_from_usage.residual-cache-write'
        'estimate.boolean-token-rejected'               = 'the collector casts a boolean count to 1 instead of rejecting it'
        'estimate.negative-token-rejected'              = 'the collector keeps a negative count instead of rejecting it'
        # Not estimator vectors: the collector's fallback for a model no table knows takes the family's newest row. It
        # sorts the names as text, so claude-opus-5-9 outranks claude-opus-5-10; by version number it is the reverse.
        'fallback.points-newest-by-version'             = 'fix after Dec 29: Get-CallPoints sorts a family''s rows as text, which changes what a row is priced at'
        'fallback.list-cost-newest-by-version'          = 'fix after Dec 29: Get-ListCost sorts a family''s rows as text, which changes the Duet credit''s dollars'
    }
    # Where this file runs no vector, and why (a reason per vector function or per case).
    function Get-SkipReason($Case) {
        switch ($Case.fn) {
            'reading_bounds' { return 'the collector has no reading-bounds function; the meter ranges are not computed here' }
            'delta_bounds' { return 'the collector has no delta-bounds function; the meter ranges are not computed here' }
            'api_usd' { return 'no adapter yet: the collector prices list dollars with Get-ListCost, which these vectors are not run through' }
            'estimate' {
                if ($Case.input.ContainsKey('meter')) { return 'the collector prices the all-models meter only, with no meter argument and no fable meter' }
            }
        }
        $null
    }

    function script:Get-UsageTokensIn($Usage) { & (Get-Module Timeline) { param($u) Get-UsageTokens $u } $Usage }
    function script:Get-ModelNameIn([string]$Model) { & (Get-Module Timeline) { param($m) Get-ModelName $m } $Model }

    function Test-Same($A, $B) {
        if ($null -eq $A -or $null -eq $B) { return ($null -eq $A -and $null -eq $B) }
        if ($A -is [bool] -or $B -is [bool]) { return ($A -is [bool] -and $B -is [bool] -and $A -eq $B) }
        if ($A -is [ValueType] -and $B -is [ValueType] -and $A -isnot [char] -and $B -isnot [char]) {
            $x = [double]$A; $y = [double]$B
            return ([math]::Abs($x - $y) -le [math]::Max(1e-12, 1e-9 * [math]::Max([math]::Abs($x), [math]::Abs($y))))
        }
        if ($A -is [System.Collections.IDictionary] -and $B -is [System.Collections.IDictionary]) {
            if ($A.Count -ne $B.Count) { return $false }
            foreach ($k in $A.Keys) { if (-not $B.Contains($k) -or -not (Test-Same $A[$k] $B[$k])) { return $false } }
            return $true
        }
        if ($A -is [System.Collections.IList] -and $B -is [System.Collections.IList]) {
            if ($A.Count -ne $B.Count) { return $false }
            for ($i = 0; $i -lt $A.Count; $i++) { if (-not (Test-Same $A[$i] $B[$i])) { return $false } }
            return $true
        }
        $A -ceq $B
    }

    $script:Kinds = 'input', 'cache_write_5m', 'cache_write_1h', 'cache_read', 'output'
    function ConvertTo-Usage($Tokens) {
        $u = @{}
        foreach ($pair in @(@('input', 'input_tokens'), @('output', 'output_tokens'), @('cache_read', 'cache_read_input_tokens'))) {
            if ($Tokens.ContainsKey($pair[0])) { $u[$pair[1]] = $Tokens[$pair[0]] }
        }
        if ($Tokens.ContainsKey('cache_write_5m') -or $Tokens.ContainsKey('cache_write_1h')) {
            $u['cache_creation'] = @{ ephemeral_5m_input_tokens = $Tokens['cache_write_5m']; ephemeral_1h_input_tokens = $Tokens['cache_write_1h'] }
        }
        $u
    }
    function ConvertTo-NamedTokens([long[]]$Tokens) {
        $n = [ordered]@{}
        for ($i = 0; $i -lt 5; $i++) { $n[$script:Kinds[$i]] = $Tokens[$i] }
        $n
    }

    # One case through the collector: @{ error = <name> } when it throws, else the result in the vector's shape.
    function Invoke-Case($Case) {
        $i = $Case.input
        try {
            switch ($Case.fn) {
                'tokens_from_usage' {
                    $n = ConvertTo-NamedTokens (Get-UsageTokensIn $i.usage)
                    # The collector keeps no remainder field, so where the vector names one it reads 0.
                    if ($Case.expect.ContainsKey('cache_write')) { $n['cache_write'] = 0 }
                    return $n
                }
                'resolve_model' {
                    $names = @($i.models)
                    $rows = [ordered]@{}
                    for ($k = 0; $k -lt $names.Count; $k++) {
                        $row = [ordered]@{}
                        foreach ($kind in $script:Kinds) { $row[$kind] = [ordered]@{ point = $k + 1; basis = 'measured' } }
                        $rows[$names[$k]] = $row
                    }
                    # Through JSON as the collector reads its own table, so key case rules are the collector's.
                    $w = ([ordered]@{ models = $rows } | ConvertTo-Json -Depth 8) | ConvertFrom-Json -AsHashtable -Depth 8
                    $r = Get-CallPoints -Weights $w -Model $i.model -Tokens ([long[]]@(1000000, 1000000, 1000000, 1000000, 1000000))
                    # A family's newest row standing in for an unknown model (`table` false) is the collector's fallback, not a resolution.
                    if (-not $r.table -or $null -eq $r.points) { return $null }
                    return $names[[int][math]::Round($r.points / 5) - 1]
                }
                'estimate' {
                    $w = Get-TimelineWeights
                    $skip = (($i.on_unknown ?? 'error') -eq 'skip')
                    $total = 0.0; $by = [ordered]@{}; $skipped = [ordered]@{}
                    foreach ($rec in $i.records) {
                        $usage = if ($rec.ContainsKey('usage')) { $rec.usage } elseif ($rec.ContainsKey('tokens')) { ConvertTo-Usage $rec.tokens } else { ConvertTo-Usage $rec }
                        $tokens = Get-UsageTokensIn $usage
                        $p = Get-CallPoints -Weights $w -Model $rec.model -Tokens $tokens
                        if ($null -eq $p.points) {
                            if (-not $skip) { throw [System.ArgumentException]::new("no weights for $($rec.model)") }
                            $skipped[$rec.model] = 1 + [int]($skipped[$rec.model] ?? 0)
                            continue
                        }
                        $total += $p.points
                        $name = Get-ModelNameIn $rec.model
                        $by[$name] = @{ points = $p.points + [double]($by[$name]?.points ?? 0) }
                    }
                    # Ranges (low and high) are not computed by the collector, so only points are compared.
                    return [ordered]@{ meter = 'all_models'; points = $total; by_model = $by; skipped = $skipped }
                }
            }
        } catch {
            return @{ error = 'ValueError' }
        }
        throw "no adapter for $($Case.fn)"
    }

    # Only the fields the collector computes are compared.
    function Select-Computed($Case, $Expect) {
        if ($Case.fn -ne 'estimate' -or $Expect -isnot [System.Collections.IDictionary] -or $Expect.Contains('error')) { return $Expect }
        $by = [ordered]@{}
        foreach ($k in $Expect.by_model.Keys) { $by[$k] = @{ points = $Expect.by_model[$k].points } }
        [ordered]@{ meter = $Expect.meter; points = $Expect.points; by_model = $by; skipped = $Expect.skipped }
    }

    # The family's newest row by version number: with 5-9 and 5-10 in the table, a model it lacks takes the 5-10 row.
    function Test-FallbackByVersion([string]$Which) {
        $row = { param($x) [ordered]@{ input = $x; cache_write_5m = $x; cache_write_1h = $x; cache_read = $x; output = $x } }
        $point = { param($x) $r = & $row $x; foreach ($k in @($r.Keys)) { $r[$k] = [ordered]@{ point = $x; basis = 'measured' } }; $r }
        $one = [long[]]@(1000000, 0, 0, 0, 0)
        if ($Which -eq 'points') {
            $w = ([ordered]@{ models = [ordered]@{ 'claude-opus-5-9' = (& $point 1); 'claude-opus-5-10' = (& $point 2) } } | ConvertTo-Json -Depth 8) | ConvertFrom-Json -AsHashtable -Depth 8
            return ((Get-CallPoints -Weights $w -Model 'claude-opus-6-0' -Tokens $one).points -eq 2)
        }
        $w = ([ordered]@{ list_usd_per_million = @{ models = [ordered]@{ 'claude-opus-5-9' = (& $row 1); 'claude-opus-5-10' = (& $row 2) } } } | ConvertTo-Json -Depth 8) | ConvertFrom-Json -AsHashtable -Depth 8
        (Get-ListCost -Weights $w -Model 'claude-opus-6-0' -Tokens $one) -eq 2
    }

    $doc = Get-Content -Raw -LiteralPath (Join-Path $script:CoreDir 'usage_weights/data/vectors/v1.json') | ConvertFrom-Json -AsHashtable -Depth 30
    $script:Cases = @($doc.cases)
    $script:Passed = [System.Collections.Generic.List[string]]::new()
    $script:Failed = [System.Collections.Generic.List[string]]::new()
    $script:Skipped = [ordered]@{}
    foreach ($c in $script:Cases) {
        $why = Get-SkipReason $c
        if ($why) { $script:Skipped[$c.id] = $why; continue }
        $got = Invoke-Case $c
        $want = Select-Computed $c $c.expect
        if (Test-Same $got $want) { $script:Passed.Add($c.id) } else { $script:Failed.Add($c.id) }
    }
    $script:Fallbacks = [ordered]@{
        'fallback.points-newest-by-version'    = (Test-FallbackByVersion 'points')
        'fallback.list-cost-newest-by-version' = (Test-FallbackByVersion 'list-cost')
    }
    foreach ($id in $script:Fallbacks.Keys) { if ($script:Fallbacks[$id]) { $script:Passed.Add($id) } else { $script:Failed.Add($id) } }
}

Describe 'the estimator vectors through the collector' {
    It 'runs the vendored vectors' {
        $script:Cases.Count | Should -Be 45
    }
    It 'accounts for every vector as passed, failed on a listed reason, or skipped on a listed reason' {
        $seen = @($script:Passed) + @($script:Failed) + @($script:Skipped.Keys)
        ($script:Cases | Where-Object { $seen -notcontains $_.id } | ForEach-Object { $_.id }) -join ', ' | Should -Be ''
        $script:Passed.Count + $script:Failed.Count + $script:Skipped.Count | Should -Be ($script:Cases.Count + $script:Fallbacks.Count)
    }
    It 'fails on no vector that is not a known failure' {
        ($script:Failed | Where-Object { -not $script:KnownFailures.Contains($_) }) -join ', ' | Should -Be ''
    }
    It 'passes no vector that is a known failure' {
        ($script:Passed | Where-Object { $script:KnownFailures.Contains($_) }) -join ', ' | Should -Be ''
    }
    It 'lists only vectors that exist and that it runs, each with a reason' {
        $ids = @($script:Cases | ForEach-Object { $_.id }) + @($script:Fallbacks.Keys)
        ($script:KnownFailures.Keys | Where-Object { $ids -notcontains $_ -or $script:Skipped.Contains($_) }) -join ', ' | Should -Be ''
        ($script:KnownFailures.Keys | Where-Object { -not $script:KnownFailures[$_] }) -join ', ' | Should -Be ''
    }
    It 'falls back to the family''s newest row by version number, not by text order (known failure until after Dec 29)' {
        # Fails when the fallback has been fixed and its id is still listed, and when it breaks while not listed.
        ($script:Fallbacks.Keys | Where-Object { $script:Fallbacks[$_] -eq $script:KnownFailures.Contains($_) }) -join ', ' | Should -Be ''
    }
    It 'strips a date suffix and a bracket suffix from a model name' {
        Get-ModelNameIn 'claude-sonnet-5-5-20261101' | Should -Be 'claude-sonnet-5-5'
        Get-ModelNameIn 'claude-opus-5-5[1m]' | Should -Be 'claude-opus-5-5'
        Get-ModelNameIn 'claude-opus-5-5' | Should -Be 'claude-opus-5-5'
    }
    It 'reads the all-models points of the pinned table as its weights' {
        $w = Get-TimelineWeights
        $table = Get-Content -Raw -LiteralPath (Join-Path $script:CoreDir 'usage_weights/data/weights/2026-11-20.json') | ConvertFrom-Json -AsHashtable -Depth 30
        foreach ($m in $table.meters.all_models.models.Keys) {
            foreach ($kind in $table.meters.all_models.models[$m].Keys) {
                $w.models[$m][$kind].point | Should -Be $table.meters.all_models.models[$m][$kind].point
            }
        }
    }
}

# The runner is what the required `pester` check runs, so what it exits with is tested here: a file Pester cannot load,
# or one that is not there, must not come out green. Each case runs the runner in its own process, on a file made for it,
# and checks the reason it printed, so a child that fails for some other reason does not pass for this one.
Describe 'Test runner' {
    BeforeAll {
        $script:Runner = Join-Path $PSScriptRoot 'Run-Tests.ps1'
        $script:RunnerPwsh = (Get-Process -Id $PID).Path
        $script:RunnerTmp = Join-Path ([IO.Path]::GetTempPath()) ("run-tests-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $script:RunnerTmp | Out-Null
        # No closing brace: the file does not parse, so Pester counts a failed container and no failed test.
        Set-Content -LiteralPath (Join-Path $script:RunnerTmp 'Broken.Tests.ps1') -Value "Describe 'broken' { It 'never runs' { 1 | Should -Be 1 }"
        Set-Content -LiteralPath (Join-Path $script:RunnerTmp 'Good.Tests.ps1') -Value "Describe 'good' { It 'good one passes' { 1 | Should -Be 1 }; It 'good two is skipped' -Skip { } }"
        Set-Content -LiteralPath (Join-Path $script:RunnerTmp 'Fine.Tests.ps1') -Value "Describe 'fine' { It 'fine one passes' { 2 | Should -Be 2 } }"
        Set-Content -LiteralPath (Join-Path $script:RunnerTmp 'Failing.Tests.ps1') -Value "Describe 'failing' { It 'failing one fails' { 1 | Should -Be 2 } }"
        Set-Content -LiteralPath (Join-Path $script:RunnerTmp 'Slow.Tests.ps1') -Value "Describe 'slow' { It 'slow one never ends' { Start-Sleep -Seconds 120 } }"
        function Invoke-Runner([string[]]$File, [string]$TimeoutSeconds) {
            $saved = $env:RUN_TESTS_NESTED, $env:RUN_TESTS_TIMEOUT_SECONDS
            $env:RUN_TESTS_NESTED = '1'
            $env:RUN_TESTS_TIMEOUT_SECONDS = $TimeoutSeconds
            try {
                $runnerArgs = @('-NoProfile', '-File', $script:Runner)
                if ($File) { $runnerArgs += @('-Path', ((@($File) | ForEach-Object { Join-Path $script:RunnerTmp $_ }) -join ',')) }
                $out = & $script:RunnerPwsh @runnerArgs 2>&1 | Out-String
                [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
            } finally { $env:RUN_TESTS_NESTED, $env:RUN_TESTS_TIMEOUT_SECONDS = $saved }
        }
    }
    AfterAll { Remove-Item -LiteralPath $script:RunnerTmp -Recurse -Force -ErrorAction SilentlyContinue }
    It 'exits 1 when a test file does not load' {
        $r = Invoke-Runner 'Broken.Tests.ps1'
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Run-Tests: FAILED \(.*, 0 failed tests, 1 files that did not load,'
    }
    It 'exits 1 when a test file is not there' {
        $r = Invoke-Runner 'Missing.Tests.ps1'
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Run-Tests: no test files, or missing: .*Missing\.Tests\.ps1'
    }
    It 'refuses a nested run that names no file, so it cannot start itself again' {
        $r = Invoke-Runner ''
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Run-Tests: a nested run needs -Path'
    }
    It 'runs several files in parallel, sums their counts and keeps each file''s output together' {
        $r = Invoke-Runner 'Good.Tests.ps1', 'Fine.Tests.ps1'
        $r.Code | Should -Be 0
        $r.Out | Should -Match 'Run-Tests: 3 tests in 2 files: 2 passed, 0 failed, 1 skipped, 0 not run, 0 files that did not load'
        # Each file's own lines come after its header and before the next one.
        $r.Out | Should -Match '(?s)===== Good\.Tests\.ps1 =====(?:(?!=====).)*\[\+\] [^\n]*Good\.Tests\.ps1(?:(?!=====).)*Skipped: 1,(?:(?!=====).)*===== Fine\.Tests\.ps1 =====(?:(?!=====).)*\[\+\] [^\n]*Fine\.Tests\.ps1(?:(?!=====).)*Skipped: 0,'
    }
    It 'fails a parallel run on a failing test and on a file that does not load' {
        $r = Invoke-Runner 'Good.Tests.ps1', 'Failing.Tests.ps1', 'Broken.Tests.ps1'
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Run-Tests: FAILED \(Failing\.Tests\.ps1 exited 1; Broken\.Tests\.ps1 exited 1\)'
        $r.Out | Should -Match 'Run-Tests: 3 tests in 3 files: 1 passed, 1 failed, 1 skipped, 0 not run, 1 files that did not load'
        $r.Out | Should -Match 'failing one fails'
    }
    It 'stops a file that does not finish in time and fails the run' {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-Runner 'Good.Tests.ps1', 'Slow.Tests.ps1' -TimeoutSeconds 8
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 60
        $r.Code | Should -Be 1
        $r.Out | Should -Match 'Run-Tests: FAILED \(Slow\.Tests\.ps1 did not finish within 8 s\)'
    }
}
