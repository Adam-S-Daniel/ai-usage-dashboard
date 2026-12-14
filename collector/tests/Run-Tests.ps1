# Runs the tests with Pester 5 when installed; otherwise with a minimal built-in shim
# that supports BeforeAll / Describe / It / Should -Be.
# Exits 0 only when every test file was found, loaded and passed; 1 otherwise. (An exit code is taken modulo 256, and
# Pester counts a file that fails to parse in FailedContainersCount, not FailedCount, so neither count is the exit code.)
# With Pester and more than one file, each file runs in its own process at the same time (-Serial runs them in this one),
# and each file's output is printed whole, in file order, once all are done. A file that has not finished within
# RUN_TESTS_TIMEOUT_SECONDS (600 unless set) is stopped and fails the run, so a hung file cannot hold the job.
param([string[]]$Path, [switch]$Serial, [string]$ResultFile)
# A nested run (the runner's own tests start it as a child, and so does a parallel run) must name its files: if -Path
# ever stopped binding, the child would find this suite, run the runner's tests and start itself again without end.
if ($env:RUN_TESTS_NESTED -and -not $Path) { Write-Host 'Run-Tests: a nested run needs -Path'; exit 1 }
# `pwsh -File` cannot pass an array, so one -Path value may list files separated by commas.
$testFiles = if ($Path) { @($Path | ForEach-Object { $_ -split ',' } | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_) }) } else { @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File | Sort-Object Name | ForEach-Object FullName) }
$missing = @($testFiles | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) })
if ($testFiles.Count -eq 0 -or $missing.Count -gt 0) { Write-Host "Run-Tests: no test files, or missing: $($missing -join ', ')"; exit 1 }
$pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -ge 5 } | Sort-Object @{ Expression = { $_.Version.Major -ne 5 } }, @{ Expression = 'Version'; Descending = $true } | Select-Object -First 1
if ($pester) {
    Write-Host "Pester $($pester.Version)"
    if ($testFiles.Count -gt 1 -and -not $Serial) {
        $limit = 600
        if ($env:RUN_TESTS_TIMEOUT_SECONDS -match '^[0-9]{1,5}$' -and [int]$env:RUN_TESTS_TIMEOUT_SECONDS -gt 0) { $limit = [int]$env:RUN_TESTS_TIMEOUT_SECONDS }
        $pwsh = (Get-Process -Id $PID).Path
        $work = Join-Path ([IO.Path]::GetTempPath()) ('run-tests-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $work | Out-Null
        $runs = [Collections.Generic.List[object]]::new()
        $savedNested = $env:RUN_TESTS_NESTED
        $env:RUN_TESTS_NESTED = '1'
        try {
            for ($i = 0; $i -lt $testFiles.Count; $i++) {
                $psi = [Diagnostics.ProcessStartInfo]::new($pwsh)
                foreach ($a in @('-NoProfile', '-File', $PSCommandPath, '-Path', $testFiles[$i], '-ResultFile', (Join-Path $work "$i.json"))) { $psi.ArgumentList.Add($a) }
                $psi.UseShellExecute = $false
                $psi.RedirectStandardInput = $true
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $p = [Diagnostics.Process]::Start($psi)
                $p.StandardInput.Close()
                $runs.Add([pscustomobject]@{ File = $testFiles[$i]; Result = (Join-Path $work "$i.json"); Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync(); TimedOut = $false })
            }
        } finally { $env:RUN_TESTS_NESTED = $savedNested }
        Write-Host "Running $($testFiles.Count) files in parallel processes (each stopped after $limit s)"
        $clock = [Diagnostics.Stopwatch]::StartNew()
        foreach ($run in $runs) {
            $left = [Math]::Max(0, $limit * 1000 - $clock.ElapsedMilliseconds)
            if (-not $run.Process.WaitForExit([int]$left)) {
                $run.TimedOut = $true
                # Only a process this run started, by its own handle: never a pid that is not a real child.
                if ($run.Process.Id -is [int] -and $run.Process.Id -gt 1) {
                    try { $run.Process.Kill($true) } catch { Write-Host "Run-Tests: could not stop $([IO.Path]::GetFileName($run.File)) ($($_.Exception.GetType().Name))" }
                }
            }
            $run.Process.WaitForExit()
        }
        $totals = @{ total = 0; passed = 0; failed = 0; skipped = 0; notRun = 0; notLoaded = 0 }
        $bad = [Collections.Generic.List[string]]::new()
        foreach ($run in $runs) {
            Write-Host "`n===== $([IO.Path]::GetFileName($run.File)) ====="
            Write-Host $run.Out.Result.TrimEnd()
            if ($run.Err.Result.Trim()) { Write-Host $run.Err.Result.TrimEnd() }
            $name = [IO.Path]::GetFileName($run.File)
            if ($run.TimedOut) { $bad.Add("$name did not finish within $limit s"); continue }
            if ($run.Process.ExitCode -ne 0) { $bad.Add("$name exited $($run.Process.ExitCode)") }
            try { $counts = Get-Content -LiteralPath $run.Result -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
            catch { if ($run.Process.ExitCode -eq 0) { $bad.Add("$name left no result ($($_.Exception.GetType().Name))") }; continue }
            foreach ($k in @($totals.Keys)) { $totals[$k] += [int]$counts[$k] }
        }
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "`nRun-Tests: $($totals.total) tests in $($testFiles.Count) files: $($totals.passed) passed, $($totals.failed) failed, $($totals.skipped) skipped, $($totals.notRun) not run, $($totals.notLoaded) files that did not load ($([int]$clock.Elapsed.TotalSeconds) s)"
        if ($bad.Count -gt 0 -or $totals.total -lt 1) {
            Write-Host "Run-Tests: FAILED ($(if ($bad.Count) { $bad -join '; ' } else { 'no tests ran' }))"
            exit 1
        }
        exit 0
    }
    Import-Module Pester -RequiredVersion $pester.Version -ErrorAction Stop
    $r = Invoke-Pester -Path $testFiles -PassThru
    if ($ResultFile -and $null -ne $r) {
        @{ total = $r.TotalCount; passed = $r.PassedCount; failed = $r.FailedCount; skipped = $r.SkippedCount; notRun = $r.NotRunCount; notLoaded = $r.FailedContainersCount } | ConvertTo-Json -Compress | Set-Content -LiteralPath $ResultFile -ErrorAction Stop
    }
    if ($null -eq $r -or $r.Result -ne 'Passed' -or $r.TotalCount -lt 1 -or $r.FailedCount -gt 0 -or $r.FailedContainersCount -gt 0 -or @($r.Containers).Count -ne $testFiles.Count) {
        Write-Host "Run-Tests: FAILED (result '$($r.Result)', $($r.FailedCount) failed tests, $($r.FailedContainersCount) files that did not load, $(@($r.Containers).Count) of $($testFiles.Count) files run)"
        exit 1
    }
    exit 0
}
if ($env:GITHUB_ACTIONS -or $env:CI) { Write-Host 'Run-Tests: Pester 5 or later is required in CI; the built-in shim is for machines without it.'; exit 1 }
$script:Fail = 0; $script:Pass = 0
function BeforeAll([scriptblock]$Block) { . $Block }
function Describe([string]$Name, [scriptblock]$Block) { Write-Host $Name; . $Block }
function It([string]$Name, [scriptblock]$Block) {
    try { . $Block; $script:Pass++; Write-Host "  [+] $Name" }
    catch { $script:Fail++; Write-Host "  [-] $Name`n      $($_.Exception.Message)" }
}
function Should {
    param([Parameter(ValueFromPipeline)]$Actual, [switch]$Be, [Parameter(Position = 0)]$Expected)
    begin { $items = [System.Collections.Generic.List[object]]::new() }
    process { $items.Add($Actual) }
    end {
        $a = if ($items.Count -eq 1) { $items[0] } elseif ($items.Count -eq 0) { $null } else { $items }
        if (-not ($a -eq $Expected) -and -not ($null -eq $a -and $null -eq $Expected)) {
            throw "Expected '$Expected' but got '$a'"
        }
    }
}
foreach ($testFile in $testFiles) { . $testFile }
Write-Host "`nPassed: $script:Pass  Failed: $script:Fail"
if ($script:Fail -gt 0 -or ($script:Pass + $script:Fail) -eq 0) { exit 1 }
exit 0
