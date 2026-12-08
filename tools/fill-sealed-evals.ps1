# Gives the weeks sealed before the collector read eval runs their harness calls, from the same summaries and with the
# same reading as the open weeks get (docs/eval-runs.md, "Filling sealed weeks"). Nothing here invokes a model or
# spends usage: a read-only `git fetch` of each results branch into a clone of the fill's own, and files on this
# machine. Safe to run again (a week that holds eval runs is left as it is), and beside the collector, whose next
# publishes send the changed weeks, a few a run. It writes nothing unless every source the config names can be read
# whole, and prints counts only.
#
#   pwsh -NoProfile -File tools/fill-sealed-evals.ps1
#
# -ArchiveDir: fill a copy of the archive instead, to see what a run would do.
# To undo: copy the files in archive/before-eval-fill/ back over the ones in archive/; the collector publishes them again.
param([string]$ConfigDir = (Join-Path $HOME '.config/ai-usage'), [string]$ArchiveDir = (Join-Path $ConfigDir 'archive'))
Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../collector/Timeline.psm1" -Force
# By type only: a parser's message can quote what it could not read.
try { $config = Get-Content -Raw -LiteralPath (Join-Path $ConfigDir 'config.json') | ConvertFrom-Json }
catch { throw "config.json could not be read ($($_.Exception.GetType().Name))" }
$settings = $config.PSObject.Properties['timeline']?.Value
# The fill's own clone and lock, so nothing the running collector keeps is written or fetched here.
$work = Join-Path $ArchiveDir 'eval-fill'
$null = New-Item -ItemType Directory -Force -Path $work
$roots = @(Get-EvalRunRoots -Settings $settings -ConfigDir $work)
foreach ($r in $roots) { if (-not $r.ok) { Write-Warning 'a folder of eval runs cannot be read now (is WSL running?)' } }
# How many sources the config names, usable or not: the fill writes nothing unless it can read every one of them.
$listed = if ($settings) { $settings.PSObject.Properties['evalRuns']?.Value }
$named = @(@($listed) | Where-Object { $null -ne $_ }).Count
Update-SealedEvals -ArchiveDir $ArchiveDir -Roots $roots -Named $named -Now ([datetimeoffset]::UtcNow) -Days (Get-TimelineDays $settings) | ConvertTo-Json -Depth 5
