# Runs the tests with Pester 5 when installed; otherwise with a minimal built-in shim
# that supports BeforeAll / Describe / It / Should -Be.
# Exits 0 only when every test file was found, loaded and passed; 1 otherwise. (An exit code is taken modulo 256, and
# Pester counts a file that fails to parse in FailedContainersCount, not FailedCount, so neither count is the exit code.)
param([string[]]$Path)
# A nested run (the runner's own tests start it as a child) must name its files: if -Path ever stopped binding, the child
# would find this suite, run the runner's tests and start itself again without end.
if ($env:RUN_TESTS_NESTED -and -not $Path) { Write-Host 'Run-Tests: a nested run needs -Path'; exit 1 }
$testFiles = if ($Path) { @($Path) } else { @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File | Sort-Object Name | ForEach-Object FullName) }
$missing = @($testFiles | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) })
if ($testFiles.Count -eq 0 -or $missing.Count -gt 0) { Write-Host "Run-Tests: no test files, or missing: $($missing -join ', ')"; exit 1 }
# Pester 5 only, the newest 5.x installed: Pester 6 changes behavior the suite relies on. CI installs 5.x when the image
# lacks it (ci.yml, "Install Pester 5 if missing"); without it the run fails rather than run on another major version.
$pester = Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -eq 5 } | Sort-Object Version -Descending | Select-Object -First 1
if ($pester) {
    Import-Module Pester -RequiredVersion $pester.Version -ErrorAction Stop
    Write-Host "Pester $($pester.Version)"
    $r = Invoke-Pester -Path $testFiles -PassThru
    if ($null -eq $r -or $r.Result -ne 'Passed' -or $r.TotalCount -lt 1 -or $r.FailedCount -gt 0 -or $r.FailedContainersCount -gt 0 -or @($r.Containers).Count -ne $testFiles.Count) {
        Write-Host "Run-Tests: FAILED (result '$($r.Result)', $($r.FailedCount) failed tests, $($r.FailedContainersCount) files that did not load, $(@($r.Containers).Count) of $($testFiles.Count) files run)"
        exit 1
    }
    exit 0
}
if ($env:GITHUB_ACTIONS -or $env:CI) { Write-Host 'Run-Tests: Pester 5 is required in CI; the built-in shim is for machines without it.'; exit 1 }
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
