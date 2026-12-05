# Gives the weeks sealed before the fleet guidance marks were kept their `guide`, `guide_v` and `guide_at`, from the
# transcripts and cloud logs still there. Nothing here invokes a model or spends usage: the cloud requests are the
# collector's own read-only GETs. Safe to run again, and beside the collector, whose next publishes send the changed
# weeks (a few a run). It prints counts only. See "Whether the fleet guidance loaded" in AGENTS.md.
#
#   pwsh -NoProfile -File tools/fill-sealed-guidance.ps1
#
# -ArchiveDir: fill a copy of the archive instead, to see what a run would do.
param([string]$ConfigDir = (Join-Path $HOME '.config/ai-usage'), [string]$ArchiveDir = (Join-Path $ConfigDir 'archive'))
Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../collector/AiUsage.psm1" -Force
Import-Module "$PSScriptRoot/../collector/Timeline.psm1" -Force
$now = [datetimeoffset]::UtcNow
$fetch, $fetchMany = & (Get-Module AiUsage) { param($t) (Get-ClaudeSessionFetch $t), (Get-ClaudeSessionFetchMany $t) } $now
if (-not $fetch) { Write-Warning 'no usable Claude login: cloud sessions are left for another run' }
$roots = @(Get-TimelineRoots)
foreach ($r in $roots) { if (-not $r.ok) { Write-Warning "$($r.name) transcripts cannot be read now (is WSL running?)" } }
$result = Update-SealedGuidance -ArchiveDir $ArchiveDir -Roots $roots -Now $now -Fetch $fetch -FetchMany $fetchMany `
    -Report { param($done, $all) Write-Host "cloud sessions asked: $done of $all" }
$result | ConvertTo-Json
