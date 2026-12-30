# Puts right the tool counts of cloud sessions filed before 2026-12-30, when every read of a cloud log counted its tool
# calls again. Each log is read once more (the collector's own free read-only GETs; no model is asked), and rows get the
# counts it holds. Only tool counts change, and only downward. It prints counts only.
#
#   pwsh -NoProfile -File tools/recount-cloud-tools.ps1          # reads the logs and says what would change
#   pwsh -NoProfile -File tools/recount-cloud-tools.ps1 -Apply   # changes it
#
# Run it an hour or more after the fix reached the collector. Safe to run again: it carries on where it stopped, and
# beside the collector, which takes up the open weeks' counts from tool-recount.json in its next run and sends the changed
# sealed weeks a few at a time. Each changed week is kept as it was in archive/before-tool-recount/.
# -BudgetSeconds: how long one run may read logs.
param([string]$ConfigDir = (Join-Path $HOME '.config/ai-usage'), [string]$ArchiveDir = (Join-Path $ConfigDir 'archive'), [double]$BudgetSeconds = 3600, [switch]$Apply)
Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/../collector/AiUsage.psm1" -Force
Import-Module "$PSScriptRoot/../collector/Timeline.psm1" -Force
$now = [datetimeoffset]::UtcNow
$fetch, $fetchMany = & (Get-Module AiUsage) { param($t) (Get-ClaudeSessionFetch $t), (Get-ClaudeSessionFetchMany $t) } $now
if (-not $fetch) { Write-Warning 'no usable Claude login: logs not read yet are left for another run' }
Update-CloudToolCounts -ConfigDir $ConfigDir -ArchiveDir $ArchiveDir -Now $now -Fetch $fetch -FetchMany $fetchMany -BudgetSeconds $BudgetSeconds -Apply:$Apply `
    -Report { param($done, $all) if ($done % 80 -lt 8) { Write-Host "cloud logs read: $done of $all" } } | ConvertTo-Json -Depth 5
