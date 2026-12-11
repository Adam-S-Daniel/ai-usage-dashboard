Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

# ---------- pure helpers (covered by tests) ----------

function ConvertTo-IsoUtc($Value) {
    if ($null -eq $Value -or $Value -eq '') { return $null }
    $d = if ($Value -is [datetimeoffset]) { $Value }
    elseif ($Value -is [datetime]) { [datetimeoffset]$Value.ToUniversalTime() }
    elseif ($Value -is [string]) { [datetimeoffset]::Parse($Value, [cultureinfo]::InvariantCulture) }
    else { [datetimeoffset]::FromUnixTimeSeconds([long]$Value) }
    $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Get-Prop($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return $Object[$Name] } else { return $null } }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { $p.Value } else { $null }
}

function ConvertTo-ClaudeSource {
    param($Response, [string]$Plan, [datetimeoffset]$Now)
    $defs = @(
        @{ id = 'five_hour'; label = 'Session (5 h)'; period = 18000 }
        @{ id = 'seven_day'; label = 'Week, all models'; period = 604800 }
    )
    $windows = foreach ($d in $defs) {
        $w = Get-Prop $Response $d.id
        if ($null -eq $w) { continue }
        $u = Get-Prop $w 'utilization'
        if ($null -eq $u) { continue }
        [ordered]@{
            id = $d.id; label = $d.label; used_pct = [double]$u
            resets_at = ConvertTo-IsoUtc (Get-Prop $w 'resets_at'); period_seconds = $d.period
        }
    }
    # The model-specific weekly limit (Fable) is not a top-level key; it only appears in `limits`.
    # session and weekly_all entries repeat five_hour and seven_day, so only weekly_scoped adds a window.
    $scoped = foreach ($l in @(Get-Prop $Response 'limits')) {
        if ((Get-Prop $l 'kind') -ne 'weekly_scoped') { continue }
        $name = [string](Get-Prop (Get-Prop (Get-Prop $l 'scope') 'model') 'display_name')
        $pct = Get-Prop $l 'percent'
        if (-not $name -or $null -eq $pct) { continue }
        [ordered]@{
            id = 'seven_day_' + ($name.ToLowerInvariant() -replace '[^a-z0-9]', '_'); label = "Week, $name"; used_pct = [double]$pct
            resets_at = ConvertTo-IsoUtc (Get-Prop $l 'resets_at'); period_seconds = 604800
        }
    }
    # Any other top-level object shaped like a window (utilization plus resets_at) is shown by its raw key, for information
    # only: it has no known period, so it stays out of `windows`. Null ones are unused; extra_usage has no resets_at.
    $other = foreach ($p in $Response.PSObject.Properties) {
        $v = $p.Value
        if ($v -isnot [pscustomobject] -or $defs.id -contains $p.Name) { continue }
        if (-not $v.PSObject.Properties['utilization'] -or -not $v.PSObject.Properties['resets_at']) { continue }
        $u = Get-Prop $v 'utilization'
        if ($null -eq $u) { continue }
        $usd = { param($n) $x = Get-Prop $v $n; if ($null -eq $x) { $null } else { [double]$x } }
        $lock = Get-Prop $v 'locked_reason'
        [ordered]@{
            id = $p.Name; label = $p.Name; used_pct = [double]$u
            resets_at = ConvertTo-IsoUtc (Get-Prop $v 'resets_at')
            limit_usd = & $usd 'limit_dollars'; used_usd = & $usd 'used_dollars'; remaining_usd = & $usd 'remaining_dollars'
            locked_reason = $(if ($null -eq $lock) { $null } else { [string]$lock })
        }
    }
    [ordered]@{ ok = $true; fetched_at = ConvertTo-IsoUtc $Now; plan = $Plan; windows = @($windows) + @($scoped); other = @($other) }
}

# config.json "claudePaceFrom": {"start": "<ISO time>", "until": "<ISO time>"}, for a manual weekly-limit reset.
# Pressing it zeroes the meter but the API keeps reporting the usual weekly reset time, so a 7-day pace would
# count days from before the reset. While now is between start and until, each Claude weekly window that resets
# after start and no later than until is paced over start..reset instead. From until on the setting does nothing,
# so pacing goes back to the full week by itself; delete the setting at leisure.
# Returns $null when unset, not yet started or expired; throws when it is set but malformed.
function Get-ClaudePaceFrom($Config, [datetimeoffset]$Now) {
    $p = Get-Prop $Config 'claudePaceFrom'
    if ($null -eq $p) { return $null }
    $bad = 'config.json claudePaceFrom needs "start" and "until" as ISO 8601 times with an offset, start before until'
    $start = $null; $until = $null
    $styles = [Globalization.DateTimeStyles]::None
    foreach ($n in 'start', 'until') {
        $v = Get-Prop $p $n
        $t = [datetimeoffset]::MinValue
        # ConvertFrom-Json turns ISO strings into [datetime]; one with no offset comes back Unspecified.
        if ($v -is [datetime]) { if ($v.Kind -eq 'Unspecified') { throw $bad }; $t = [datetimeoffset]$v.ToUniversalTime() }
        elseif ($v -isnot [string] -or $v -notmatch '(Z|[+-]\d{2}:\d{2})$' -or -not [datetimeoffset]::TryParse($v, [cultureinfo]::InvariantCulture, $styles, [ref]$t)) { throw $bad }
        if ($n -eq 'start') { $start = $t } else { $until = $t }
    }
    if ($start -ge $until) { throw $bad }
    if ($Now -lt $start -or $Now -ge $until) { return $null }
    @{ start = $start; until = $until }
}

# Applies Get-ClaudePaceFrom's result to a Claude source: shortens period_seconds of the matching weekly windows
# and records paced_from, which the page shows. Windows outside the range are left alone.
function Set-ClaudePace($Source, $Pace) {
    if ($null -eq $Pace -or -not $Source.ok) { return $Source }
    foreach ($w in @($Source.windows)) {
        if ($w.period_seconds -ne 604800 -or -not $w.resets_at) { continue }
        $r = [datetimeoffset]::Parse($w.resets_at, [cultureinfo]::InvariantCulture)
        if ($r -le $Pace.start -or $r -gt $Pace.until) { continue }
        $w.period_seconds = [long][Math]::Round(($r - $Pace.start).TotalSeconds)
        $w.paced_from = ConvertTo-IsoUtc $Pace.start
    }
    $Source
}

function Get-WindowLabel([long]$Seconds) {
    if ($Seconds -eq 18000) { return 'Session (5 h)' }
    if ($Seconds -eq 604800) { return 'Week' }
    if ($Seconds % 86400 -eq 0) { return "$($Seconds / 86400)-day window" }
    # Hours to one decimal (2.5, not banker's-rounded 2); a whole number of hours prints without ".0".
    $h = [math]::Round($Seconds / 3600, 1, [MidpointRounding]::AwayFromZero)
    "$($h.ToString([cultureinfo]::InvariantCulture))-hour window"
}

function ConvertTo-CodexSource {
    param($Response, [datetimeoffset]$Now)
    $rl = Get-Prop $Response 'rate_limit'
    $defs = @(
        @{ id = 'primary_window'; period = 18000 }
        @{ id = 'secondary_window'; period = 604800 }
    )
    $windows = foreach ($d in $defs) {
        $w = Get-Prop $rl $d.id
        if ($null -eq $w) { continue }
        $u = Get-Prop $w 'used_percent'
        if ($null -eq $u) { continue }
        # The plan decides how long each window is (some plans only have a weekly one),
        # so the label comes from the reported length, not from primary/secondary.
        $period = Get-Prop $w 'limit_window_seconds'
        $period = if ($period) { [int]$period } else { $d.period }
        [ordered]@{
            id = $d.id; label = Get-WindowLabel $period; used_pct = [double]$u
            resets_at = ConvertTo-IsoUtc (Get-Prop $w 'reset_at'); period_seconds = $period
        }
    }
    [ordered]@{ ok = $true; fetched_at = ConvertTo-IsoUtc $Now; plan = (Get-Prop $Response 'plan_type'); windows = @($windows) }
}

function Expand-ReportRows($Pages) {
    # Yields @{date; row} for both bucketed ({starting_at, results[]}) and flat ({date, ...}) shapes.
    foreach ($page in $Pages) {
        foreach ($item in @(Get-Prop $page 'data')) {
            if ($null -eq $item) { continue }
            if ($item.PSObject.Properties['results']) {
                $date = (ConvertTo-IsoUtc $item.starting_at).Substring(0, 10)
                foreach ($r in @($item.results)) { if ($r) { @{ date = $date; row = $r } } }
            }
            else { @{ date = [string](Get-Prop $item 'date'); row = $item } }
        }
    }
}

# The page draws only per-model totals and per-day, per-model costs, so rows are summed to one per (date, model)
# in each list. The page enforces limits (10000 rows per list, 300 distinct models, 200-character strings,
# usd >= 0) and this function applies the same ones, reporting an error instead of publishing a document the
# page would reject. 300 days (the config maximum) fits with up to 33 models a day.
$script:MaxPlatformRows = 10000
$script:MaxPlatformModels = 300
$script:MaxModelChars = 200

# Model names are case-sensitive keys ([ordered]@{} would merge "Model" and "model").
function New-RowIndex { [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) }

function ConvertTo-PlatformSource {
    param($UsagePages, $CostPages, [datetimeoffset]$Now)
    $usage = New-RowIndex
    foreach ($e in Expand-ReportRows $UsagePages) {
        $r = $e.row
        $in = Get-Prop $r 'uncached_input_tokens'; if ($null -eq $in) { $in = Get-Prop $r 'input_tokens' }
        $cc = Get-Prop $r 'cache_creation'
        $cw = if ($cc) { [long](Get-Prop $cc 'ephemeral_1h_input_tokens') + [long](Get-Prop $cc 'ephemeral_5m_input_tokens') }
        else { [long](Get-Prop $r 'cache_creation_input_tokens') }
        $row = [ordered]@{
            date = $e.date; model = [string](Get-Prop $r 'model'); input = [long]$in; cache_write = $cw
            cache_read = [long](Get-Prop $r 'cache_read_input_tokens'); output = [long](Get-Prop $r 'output_tokens')
        }
        $k = "$($row.date)|$($row.model)"
        if ($usage.Contains($k)) { foreach ($f in 'input', 'cache_write', 'cache_read', 'output') { $usage[$k][$f] += $row[$f] } }
        else { $usage[$k] = $row }
    }
    $cents = New-RowIndex
    foreach ($e in Expand-ReportRows $CostPages) {
        $r = $e.row
        $model = Get-Prop $r 'model'; if (-not $model) { $model = Get-Prop $r 'description' }
        # amount is a decimal string in cents; summed as decimals so the total carries no floating-point noise
        $c = [decimal]::Parse([string]$r.amount, [cultureinfo]::InvariantCulture)
        $k = "$($e.date)|$([string]$model)"
        if ($cents.Contains($k)) { $cents[$k].cents += $c } else { $cents[$k] = @{ date = $e.date; model = [string]$model; cents = $c } }
    }
    # The page rejects a negative cost, so a (date, model) total below zero (a net credit) is shown as 0 and counted.
    $floored = 0
    $costs = foreach ($v in $cents.Values) {
        if ($v.cents -lt 0) { $floored++; $v.cents = [decimal]0 }
        [ordered]@{ date = $v.date; model = $v.model; usd = [double]($v.cents / 100) }
    }
    $models = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in @($usage.Values | % { $_.model }) + @($cents.Values | % { $_.model })) { [void]$models.Add($m) }
    if ($usage.Count -gt $script:MaxPlatformRows -or $cents.Count -gt $script:MaxPlatformRows) {
        return @{ ok = $false; error = "Too many usage rows for the page ($($usage.Count) usage, $($cents.Count) cost; the limit is $script:MaxPlatformRows). Lower days in config.json." }
    }
    if ($models.Count -gt $script:MaxPlatformModels) {
        return @{ ok = $false; error = "Too many models for the page ($($models.Count); the limit is $script:MaxPlatformModels)." }
    }
    if (@($models | ? { $_.Length -gt $script:MaxModelChars }).Count) {
        return @{ ok = $false; error = "A model name is longer than the page accepts ($script:MaxModelChars characters)." }
    }
    $out = [ordered]@{ ok = $true; fetched_at = ConvertTo-IsoUtc $Now; usage = @($usage.Values); costs = @($costs) }
    if ($floored) { $out.floored_credits = $floored }
    $out
}

# A short, fixed vocabulary, never the raw exception text: that text can echo URLs, headers or response bodies
# on some platforms, and the page has no use for free-form detail. Input is the exception and the source name.
function Get-ErrorText {
    param($Exception, [string]$Source)
    $m = [string]$Exception.Message
    $code = try { [int]$Exception.Response.StatusCode } catch { 0 }
    if (-not $code -and $m -match 'status code does not indicate success: (\d{3})') { $code = [int]$Matches[1] }
    $what = if ($m -like 'Federation was refused (401)*') { 'federation refused (HTTP 401); check the rule and issuer in the Console' }
    elseif ($m -like 'No Claude Code login found*') { 'no Claude Code login; run claude and log in' }
    elseif ($m -like 'Claude Code token expired*') { 'Claude Code login expired; open Claude Code to renew it' }
    elseif ($m -like 'config.json claudePaceFrom*') { 'claudePaceFrom in config.json is invalid; see the README' }
    elseif ($m -like 'No Codex ChatGPT login found*') { 'no Codex login; run codex login' }
    elseif ($m -like 'Claude usage rate-limited until *') { "rate-limited (HTTP 429); next try after $($m.Substring(32))" }
    elseif ($m -like 'loop: *') { $m.Substring(6) }   # Get-LoopSource throws only fixed phrases
    elseif ($m -like 'Claude platform access is not set up*') { 'platform access is not set up; run Install.ps1 -SetupWif' }
    elseif ($m -like 'Token exchange failed*') { if ($code) { "token exchange failed (HTTP $code)" } else { 'token exchange failed' } }
    elseif ($m -like 'Could not create a key in the TPM*' -or $m -like 'Signing key *' -or $m -like 'The TPM-backed*') { 'signing key unavailable' }
    elseif ($code) { "HTTP $code" }
    elseif ($m -match '(?i)timeout|timed out') { 'timeout' }
    elseif ($m -match '(?i)name or service not known|no such host|nodename nor servname|temporary failure in name resolution') { 'DNS failure' }
    elseif ($m -match '(?i)refused') { 'connection refused' }
    else { 'request failed' }
    "${Source}: $what"
}

function Merge-Source {
    param($Previous, $Result)
    if ($Result.ok) { return $Result }
    $out = [ordered]@{}
    if ($Previous -is [System.Collections.IDictionary]) { foreach ($k in $Previous.Keys) { $out[$k] = $Previous[$k] } }
    elseif ($Previous) { foreach ($p in $Previous.PSObject.Properties) { $out[$p.Name] = $p.Value } }
    $out.ok = $false
    $out.error = $Result.error
    $out
}

function Select-ClaudeCredential {
    param([string[]]$JsonCandidates)
    $best = $null
    foreach ($j in $JsonCandidates) {
        if ([string]::IsNullOrWhiteSpace($j)) { continue }
        try { $o = (ConvertFrom-Json $j).claudeAiOauth } catch { continue }
        if (-not (Get-Prop $o 'accessToken')) { continue }
        if ($null -eq $best -or [long]$o.expiresAt -gt [long]$best.expiresAt) { $best = $o }
    }
    $best
}

function Get-CodexCredential {
    param([string]$Json)
    try { $t = Get-Prop (ConvertFrom-Json $Json) 'tokens' } catch { return $null }
    $tok = Get-Prop $t 'access_token'
    if (-not $tok) { return $null }
    @{ accessToken = $tok; accountId = (Get-Prop $t 'account_id') }
}

# ---------- workload identity federation (pure parts) ----------
# The laptop acts as its own OIDC issuer: it signs a short-lived JWT with a private key that
# never leaves the TPM, and trades it for a short-lived Claude platform token.

function ConvertTo-Base64Url([byte[]]$Bytes) {
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-Base64Url([string]$Text) {
    $b = $Text.Replace('-', '+').Replace('_', '/')
    [Convert]::FromBase64String($b.PadRight($b.Length + (4 - $b.Length % 4) % 4, '='))
}

function ConvertTo-Jwk {
    param([System.Security.Cryptography.RSA]$Rsa)
    $p = $Rsa.ExportParameters($false)   # public half only
    $n = ConvertTo-Base64Url $p.Modulus
    $e = ConvertTo-Base64Url $p.Exponent
    # kid = RFC 7638 thumbprint (members in lexical order, no whitespace)
    $canon = '{"e":"' + $e + '","kty":"RSA","n":"' + $n + '"}'
    $kid = ConvertTo-Base64Url ([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canon)))
    [ordered]@{ kty = 'RSA'; n = $n; e = $e; alg = 'RS256'; use = 'sig'; kid = $kid }
}

function New-WifAssertion {
    param($Wif, [System.Security.Cryptography.RSA]$Rsa, [datetimeoffset]$Now, [int]$LifetimeSeconds = 120)
    $t = $Now.ToUnixTimeSeconds()
    $header = [ordered]@{ alg = 'RS256'; typ = 'JWT'; kid = (ConvertTo-Jwk -Rsa $Rsa).kid }
    $claims = [ordered]@{
        iss = Get-Prop $Wif 'issuer'; sub = Get-Prop $Wif 'subject'; aud = Get-Prop $Wif 'audience'
        iat = $t - 10; exp = $t + $LifetimeSeconds; jti = [guid]::NewGuid().ToString('N')   # jti makes each assertion single-use
    }
    $enc = { param($o) ConvertTo-Base64Url ([Text.Encoding]::UTF8.GetBytes(($o | ConvertTo-Json -Compress))) }
    $signing = (& $enc $header) + '.' + (& $enc $claims)
    $sig = $Rsa.SignData([Text.Encoding]::ASCII.GetBytes($signing), [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $signing + '.' + (ConvertTo-Base64Url $sig)
}

function New-WifTokenRequest {
    param($Wif, [string]$Assertion)
    $body = [ordered]@{
        grant_type         = 'urn:ietf:params:oauth:grant-type:jwt-bearer'
        assertion          = $Assertion
        federation_rule_id = Get-Prop $Wif 'ruleId'
        organization_id    = Get-Prop $Wif 'organizationId'
        service_account_id = Get-Prop $Wif 'serviceAccountId'
    }
    if (Get-Prop $Wif 'workspaceId') { $body.workspace_id = Get-Prop $Wif 'workspaceId' }
    $body
}

function Select-PlatformAuth {
    # 'wif' when federation is fully configured, else 'key' when an API key is stored, else nothing.
    param($Config, [string]$AdminKey)
    $wif = Get-Prop $Config 'wif'
    if ((Get-Prop $wif 'ruleId') -and (Get-Prop $wif 'organizationId') -and (Get-Prop $wif 'serviceAccountId')) { return 'wif' }
    if ($AdminKey) { return 'key' }
    $null
}

# ---------- gist encryption (pure) ----------
# The gist is readable by anyone with its id, and every revision stays public, so the document is
# AES-256-GCM encrypted. The key travels only in the dashboard link's #fragment, which no server sees.

function New-UsageKey { ConvertTo-Base64Url ([System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)) }

function Get-UsageKeyBytes([string]$Key) {
    $k = try { ConvertFrom-Base64Url $Key } catch { $null }
    if ($null -eq $k -or $k.Length -ne 32) { throw 'The usage key must be 32 bytes, base64url.' }
    , $k
}

function Protect-UsageJson {
    param([string]$Json, [string]$Key)
    $kb = Get-UsageKeyBytes $Key
    $iv = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(12)   # fresh per publish
    $plain = [Text.Encoding]::UTF8.GetBytes($Json)
    $ct = [byte[]]::new($plain.Length); $tag = [byte[]]::new(16)
    $aes = [System.Security.Cryptography.AesGcm]::new($kb, 16)
    try { $aes.Encrypt($iv, $plain, $ct, $tag) } finally { $aes.Dispose() }
    [ordered]@{ v = 1; enc = 'A256GCM'; iv = ConvertTo-Base64Url $iv; ct = ConvertTo-Base64Url ([byte[]]($ct + $tag)) } | ConvertTo-Json -Compress
}

function Unprotect-UsageJson {
    # Throws on a wrong key or any tampering (bad tag).
    param([string]$Envelope, [string]$Key)
    $kb = Get-UsageKeyBytes $Key
    $e = ConvertFrom-Json $Envelope
    if ((Get-Prop $e 'v') -ne 1 -or (Get-Prop $e 'enc') -ne 'A256GCM') { throw 'Not a usage envelope.' }
    $iv = ConvertFrom-Base64Url $e.iv
    $all = ConvertFrom-Base64Url $e.ct
    if ($iv.Length -ne 12 -or $all.Length -lt 16) { throw 'Malformed usage envelope.' }
    $n = $all.Length - 16
    $ct = [byte[]]$all[0..($n - 1)]; $tag = [byte[]]$all[$n..($all.Length - 1)]
    if ($n -eq 0) { $ct = [byte[]]::new(0) }
    $plain = [byte[]]::new($n)
    $aes = [System.Security.Cryptography.AesGcm]::new($kb, 16)
    try { $aes.Decrypt($iv, $ct, $tag, $plain) } finally { $aes.Dispose() }
    [Text.Encoding]::UTF8.GetString($plain)
}

# ---------- I/O (thin wrappers) ----------

function Get-WifKey {
    # Opens (or with -Create, makes) a 2048-bit RSA signing key held by the TPM. The private key
    # cannot be exported, by this user or anyone else; only this Windows user can ask it to sign.
    param([string]$Name = 'ai-usage-wif', [switch]$Create)
    if (-not $IsWindows) { throw 'The TPM-backed signing key is only supported on Windows.' }
    $provider = [System.Security.Cryptography.CngProvider]::new('Microsoft Platform Crypto Provider')
    if ([System.Security.Cryptography.CngKey]::Exists($Name, $provider)) {
        $key = [System.Security.Cryptography.CngKey]::Open($Name, $provider)
    }
    elseif ($Create) {
        $p = [System.Security.Cryptography.CngKeyCreationParameters]::new()
        $p.Provider = $provider
        $p.KeyUsage = [System.Security.Cryptography.CngKeyUsages]::Signing
        $p.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::None
        $p.Parameters.Add([System.Security.Cryptography.CngProperty]::new('Length', [BitConverter]::GetBytes(2048),
                [System.Security.Cryptography.CngPropertyOptions]::None))
        try { $key = [System.Security.Cryptography.CngKey]::Create([System.Security.Cryptography.CngAlgorithm]::Rsa, $Name, $p) }
        catch { throw "Could not create a key in the TPM (is the TPM present and enabled?): $($_.Exception.Message)" }
    }
    else { throw "Signing key '$Name' not found. Run Install.ps1 -SetupWif." }
    [System.Security.Cryptography.RSACng]::new($key)
}

function Get-WifToken($Wif, [datetimeoffset]$Now) {
    $name = Get-Prop $Wif 'keyName'
    $rsa = if ($name) { Get-WifKey -Name $name } else { Get-WifKey }
    try { $assertion = New-WifAssertion -Wif $Wif -Rsa $rsa -Now $Now } finally { $rsa.Dispose() }
    $body = New-WifTokenRequest -Wif $Wif -Assertion $assertion | ConvertTo-Json -Compress
    try {
        # Same request the official SDK sends for a jwt-bearer exchange.
        $r = Invoke-RestMethod -Method Post -Uri 'https://api.anthropic.com/v1/oauth/token' -ContentType 'application/json' `
            -Body $body -TimeoutSec 30 -Headers @{ 'anthropic-beta' = 'oauth-2025-04-20,oidc-federation-2026-04-01' }
    }
    catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        if ($code -eq 401) { throw 'Federation was refused (401). Check the rule (issuer, subject, audience, service account) and the events on the Console Workload identity page.' }
        throw "Token exchange failed: $($_.Exception.Message)"
    }
    $r.access_token
}

function Get-PlatformHeaders($Config, [string]$ConfigDir, [datetimeoffset]$Now) {
    $key = Read-AdminKey -ConfigDir $ConfigDir
    switch (Select-PlatformAuth -Config $Config -AdminKey $key) {
        'wif' { @{ Authorization = "Bearer $(Get-WifToken (Get-Prop $Config 'wif') $Now)"; 'anthropic-beta' = 'oauth-2025-04-20'; 'anthropic-version' = '2023-06-01' } }
        'key' { @{ 'x-api-key' = $key; 'anthropic-version' = '2023-06-01' } }
        default { throw 'Claude platform access is not set up. Run Install.ps1 -SetupWif (or -SetAdminKey).' }
    }
}

# The admin key is kept as a SecureString exported with Export-Clixml. On Windows that is
# DPAPI encryption bound to the current Windows user on this machine.
function Save-AdminKey {
    param([string]$ConfigDir, [securestring]$Key)
    $Key | Export-Clixml -LiteralPath (Join-Path $ConfigDir 'adminkey.xml') -Force
}

function Read-AdminKey {
    param([string]$ConfigDir)
    $path = Join-Path $ConfigDir 'adminkey.xml'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    [System.Net.NetworkCredential]::new('', (Import-Clixml -LiteralPath $path)).Password
}

function Read-TextIfExists([string]$Path) { if (Test-Path -LiteralPath $Path) { Get-Content -Raw -LiteralPath $Path } }

function Get-WslClaudeCredential {
    if ($IsWindows -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        # Only read from WSL when it is already running, so this never boots it.
        $running = ((wsl.exe --list --running --quiet 2>$null) -join '') -replace "`0", ''
        if ($running.Trim()) { (wsl.exe -e sh -c 'cat ~/.claude/.credentials.json 2>/dev/null') -join "`n" }
    }
}

function Get-ClaudeCredentialCandidates {
    @(Read-TextIfExists (Join-Path $HOME '.claude/.credentials.json'))
    Get-WslClaudeCredential
}

# Claude Code renews its own login on the first request after the token expires. With config.json "claudeRenew": true,
# one small request through Claude Code in WSL does that, so the page does not wait for someone to open it. The
# collector itself still never uses the refresh token or writes the login file.
$script:ClaudeRenewCommand = 'cd ~ && timeout 45 claude -p "reply ok" --model haiku --max-turns 1 --tools "" --strict-mcp-config --no-session-persistence < /dev/null'

function Update-ClaudeLogin {
    param([string]$ConfigDir, $Config, [datetimeoffset]$Now,
        [scriptblock]$ReadWsl = { Get-WslClaudeCredential },
        [scriptblock]$ReadAll = { Get-ClaudeCredentialCandidates },
        [scriptblock]$Renew = { wsl.exe -e bash -lc $script:ClaudeRenewCommand *> $null; $LASTEXITCODE })
    if ((Get-Prop $Config 'claudeRenew') -ne $true) { return }
    # Only the WSL login can be renewed here, and only while WSL is already running.
    if (-not (Select-ClaudeCredential -JsonCandidates @(& $ReadWsl))) { return }
    $best = Select-ClaudeCredential -JsonCandidates @(& $ReadAll)
    if (-not $best -or [long]$best.expiresAt -ge $Now.ToUnixTimeMilliseconds()) { return }
    # At most one try an hour, so a revoked login is not retried on every run.
    $stamp = Join-Path $ConfigDir 'claude-renew.txt'
    $last = [long]0
    if (Test-Path -LiteralPath $stamp) { $null = [long]::TryParse(([string](Get-Content -Raw -LiteralPath $stamp)).Trim(), [ref]$last) }
    $seconds = $Now.ToUnixTimeSeconds()
    if ($seconds - $last -lt 3600) { return }
    Set-Content -LiteralPath $stamp -Value $seconds
    $code = & $Renew
    # The output is discarded: only the exit code is logged.
    if ($code -ne 0) { "$(ConvertTo-IsoUtc $Now) claude login renewal failed (exit $code)" | Add-Content (Join-Path $ConfigDir 'error.log') }
}

# The headers of a read-only GET with the login, for the timeline's cloud sessions. $null when there is no usable
# login: like the usage reading, this never refreshes one.
function Get-ClaudeSessionHeaders([datetimeoffset]$Now) {
    $cred = Select-ClaudeCredential -JsonCandidates (Get-ClaudeCredentialCandidates)
    if (-not $cred -or [long]$cred.expiresAt -lt $Now.ToUnixTimeMilliseconds()) { return $null }
    $org = $null
    $profiles = @(Read-TextIfExists (Join-Path $HOME '.claude.json'))
    if ($IsWindows -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        $running = ((wsl.exe --list --running --quiet 2>$null) -join '') -replace "`0", ''
        if ($running.Trim()) { $profiles += ((wsl.exe -e sh -c 'cat ~/.claude.json 2>/dev/null') -join "`n") }
    }
    foreach ($text in $profiles) {
        if (-not $text) { continue }
        $found = try { [string](Get-Prop (Get-Prop (ConvertFrom-Json $text -AsHashtable) 'oauthAccount') 'organizationUuid') } catch { '' }
        if ($found -match '^[0-9a-f-]{36}$') { $org = $found; break }
    }
    if (-not $org) { return $null }
    @{ Authorization = "Bearer $($cred.accessToken)"; 'anthropic-version' = '2023-06-01'; 'x-organization-uuid' = $org; 'User-Agent' = 'ai-usage-collector/1' }
}

# One read-only GET. Returns $null when there is no usable login.
function Get-ClaudeSessionFetch([datetimeoffset]$Now, $Headers = (Get-ClaudeSessionHeaders $Now)) {
    $headers = $Headers
    if (-not $headers) { return $null }
    {
        param([string]$Path)
        # The host is fixed here; a redirect is not followed, so the login goes nowhere else.
        $r = Invoke-WebRequest -Method Get -Uri "https://api.anthropic.com/$Path" -Headers $headers -TimeoutSec 20 -SkipHttpErrorCheck -MaximumRedirection 0
        $body = if ($r.StatusCode -eq 200) { $r.Content | ConvertFrom-Json -AsHashtable -Depth 100 }
        @{ status = [int]$r.StatusCode; body = $body }
    }.GetNewClosure()
}

# Several of those GETs at once: paths in, their answers out in the same order. The requests are sent together and
# only waited for here, so nothing else runs beside the collector's one thread. A request that fails or times out
# answers with status 0 and is asked again on a later run. At most $Limit are in flight at a time.
function Get-ClaudeSessionFetchMany([datetimeoffset]$Now, $Headers = (Get-ClaudeSessionHeaders $Now), [int]$Limit = 16) {
    $headers = $Headers
    if (-not $headers) { return $null }
    {
        param([string[]]$Paths)
        # The host is fixed here; a redirect is not followed, so the login goes nowhere else.
        $handler = [Net.Http.SocketsHttpHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler, $true)
        try {
            $client.Timeout = [timespan]::FromSeconds(20)
            foreach ($name in $headers.Keys) { $null = $client.DefaultRequestHeaders.TryAddWithoutValidation($name, [string]$headers[$name]) }
            $answers = [object[]]::new($Paths.Count)
            for ($from = 0; $from -lt $Paths.Count; $from += $Limit) {
                $last = [Math]::Min($Paths.Count, $from + $Limit) - 1
                $tasks = @(foreach ($i in $from..$last) { $client.GetAsync("https://api.anthropic.com/$($Paths[$i])") })
                foreach ($i in $from..$last) {
                    $answers[$i] = @{ status = 0; body = $null }
                    try {
                        $r = $tasks[$i - $from].GetAwaiter().GetResult()
                        $answers[$i].status = [int]$r.StatusCode
                        if ($answers[$i].status -eq 200) { $answers[$i].body = $r.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json -AsHashtable -Depth 100 }
                        $r.Dispose()
                    }
                    # Named by type only: the message could quote the address or a response.
                    catch { $answers[$i] = @{ status = 0; body = $null }; Write-Verbose "one cloud request failed ($($_.Exception.GetType().Name))" }
                }
            }
            $answers
        }
        finally { $client.Dispose() }
    }.GetNewClosure()
}

# The time before which the usage endpoint asked not to be called again, from a 429's Retry-After: $null when none,
# or when the saved time is unreadable or has passed. A missing header waits 10 minutes; a long one is held to an hour.
function Get-ClaudeRetryAfter([string]$Path, [datetimeoffset]$Now) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    $t = [datetimeoffset]::MinValue
    $ok = [datetimeoffset]::TryParse((Get-Content -LiteralPath $Path -Raw).Trim(), [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$t)
    if ($ok -and $t -gt $Now) { $t } else { $null }
}

function Get-RetryAfterSeconds($Response) {
    $ra = try { $Response.Headers.RetryAfter } catch { $null }
    $s = if ($ra -and $null -ne $ra.Delta) { $ra.Delta.TotalSeconds } elseif ($ra -and $null -ne $ra.Date) { ($ra.Date - [datetimeoffset]::UtcNow).TotalSeconds } else { 600 }
    [Math]::Min(3600, [Math]::Max(60, $s))
}

function Get-ClaudeSource([datetimeoffset]$Now, [string]$ConfigDir) {
    # While the endpoint is rate-limiting, calling it every run only keeps the limit going: wait until it says.
    $hold = if ($ConfigDir) { Join-Path $ConfigDir 'claude-retry-after.txt' }
    $until = Get-ClaudeRetryAfter $hold $Now
    if ($until) { throw "Claude usage rate-limited until $(ConvertTo-IsoUtc $until)" }
    $cred = Select-ClaudeCredential -JsonCandidates (Get-ClaudeCredentialCandidates)
    if (-not $cred) { throw 'No Claude Code login found. Run `claude` and log in.' }
    if ([long]$cred.expiresAt -lt $Now.ToUnixTimeMilliseconds()) { throw 'Claude Code token expired. Open Claude Code to renew it.' }
    try {
        $resp = Invoke-RestMethod -Uri 'https://api.anthropic.com/api/oauth/usage' -TimeoutSec 30 -Headers @{
            Authorization = "Bearer $($cred.accessToken)"; 'anthropic-beta' = 'oauth-2025-04-20'; 'User-Agent' = 'claude-code/2.0.0'
        }
    }
    catch {
        $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
        if ($code -eq 429 -and $hold) { Set-Content -LiteralPath $hold -Value (ConvertTo-IsoUtc ($Now.AddSeconds((Get-RetryAfterSeconds $_.Exception.Response)))) -Encoding utf8 }
        throw
    }
    if ($hold) { Remove-Item -LiteralPath $hold -ErrorAction SilentlyContinue }
    ConvertTo-ClaudeSource -Response $resp -Plan (Get-Prop $cred 'subscriptionType') -Now $Now
}

function Get-CodexSource([datetimeoffset]$Now) {
    $json = Read-TextIfExists (Join-Path $HOME '.codex/auth.json')
    $cred = if ($json) { Get-CodexCredential -Json $json }
    if (-not $cred) { throw 'No Codex ChatGPT login found. Run `codex login`.' }
    $headers = @{ Authorization = "Bearer $($cred.accessToken)"; 'User-Agent' = 'codex-cli' }
    if ($cred.accountId) { $headers['ChatGPT-Account-Id'] = $cred.accountId }
    $resp = Invoke-RestMethod -Uri 'https://chatgpt.com/backend-api/wham/usage' -TimeoutSec 30 -Headers $headers
    ConvertTo-CodexSource -Response $resp -Now $Now
}

function Get-ReportPages([string]$Url, $Headers) {
    $page = $null
    for ($i = 0; $i -lt 10; $i++) {
        $u = if ($page) { "$Url&page=$page" } else { $Url }
        $r = Invoke-RestMethod -Uri $u -TimeoutSec 30 -Headers $Headers
        $r
        if (-not (Get-Prop $r 'has_more')) { break }
        $page = $r.next_page
    }
}

# How many days of platform history to fetch (config.json "days"). Default 30, maximum 300: Get-ReportPages
# reads at most 10 pages of 31 daily buckets (310), and the page rejects rows older than 398 days.
function Get-CollectDays($Config) {
    $n = 0
    if (-not [int]::TryParse([string](Get-Prop $Config 'days'), [ref]$n) -or $n -le 0) { return 30 }
    [Math]::Min(300, $n)
}

# The API is asked for the last `days` days only, so every day it ever gave is kept in platform-history.json and
# published with them: history is never deleted. A day the new answer covers is replaced by it. Returns the source to
# publish, with the newest rows the page can take if there are ever more.
function Add-PlatformHistory {
    param([string]$ConfigDir, $Source)
    if (-not (Get-Prop $Source 'ok')) { return $Source }
    $path = Join-Path $ConfigDir 'platform-history.json'
    # An unreadable file stops here (the source is published as fetched), so it is never overwritten with less.
    $held = if (Test-Path -LiteralPath $path) {
        try { Get-Content -Raw -LiteralPath $path | ConvertFrom-Json }
        catch { Write-Warning 'platform history is unreadable; left as it is'; return $Source }
    }
    $out = [ordered]@{}
    foreach ($k in $Source.Keys) { $out[$k] = $Source[$k] }
    $all = @{}
    foreach ($list in 'usage', 'costs') {
        $new = @($Source[$list])
        $dates = [Collections.Generic.HashSet[string]]::new([string[]]@($new | ForEach-Object { [string]$_.date }), [StringComparer]::Ordinal)
        $old = @(Get-Prop $held $list | Where-Object { $null -ne $_ -and -not $dates.Contains([string]$_.date) })
        $all[$list] = @($old + $new | Sort-Object { [string]$_.date }, { [string]$_.model })
        $out[$list] = @($all[$list] | Select-Object -Last $script:MaxPlatformRows)
    }
    $tmp = "$path.tmp"
    $all | ConvertTo-Json -Depth 4 -Compress | Set-Content -LiteralPath $tmp -Encoding utf8
    Move-Item -LiteralPath $tmp -Destination $path -Force
    $out
}

function Get-PlatformSource([datetimeoffset]$Now, $Headers, [int]$Days) {
    $end = $Now.UtcDateTime.Date.AddDays(1).ToString('yyyy-MM-ddT00:00:00Z')
    $start = $Now.UtcDateTime.Date.AddDays(1 - $Days).ToString('yyyy-MM-ddT00:00:00Z')
    $base = 'https://api.anthropic.com/v1/organizations'
    $q = "starting_at=$start&ending_at=$end&bucket_width=1d&limit=31"
    $usage = @(Get-ReportPages "$base/usage_report/messages?$q&group_by[]=model" $Headers)
    $cost = @(Get-ReportPages "$base/cost_report?$q&group_by[]=description" $Headers)
    ConvertTo-PlatformSource -UsagePages $usage -CostPages $cost -Now $Now
}

# config.json "loopStatus": {"command": ["<exe>", "<arg>", ...], "timeoutSeconds": 120} or
# {"file": "<absolute path>", "maxAgeMinutes": 20}; with both, the file wins and the command is not run. The command
# prints one schema-1 JSON document on stdout (skills-evals scripts/loop_status.py collect); the file holds the same
# document (docs/ports/loop-status-file.md). When the fresh Claude source has an ok seven_day window, its reading is
# appended to the command as --week-used/--week-at/--week-resets. Only stdout is read; stderr is discarded because it
# can carry anything, and every error here is a fixed phrase.
$script:MaxLoopBytes = 262144
$script:LoopFileFutureMinutes = 10

function Invoke-LoopProcess {
    param([string[]]$Command, [int]$TimeoutSeconds)
    $psi = [Diagnostics.ProcessStartInfo]::new($Command[0])
    # Not $Command[1..($Command.Count - 1)]: on a one-element command that range is 1,0 and re-adds the program.
    foreach ($a in @($Command | Select-Object -Skip 1)) { if ($null -ne $a) { $psi.ArgumentList.Add($a) } }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $proc = [Diagnostics.Process]::Start($psi)
    try {
        $out = $proc.StandardOutput.ReadToEndAsync()
        $null = $proc.StandardError.ReadToEndAsync()   # drained and dropped so a full pipe cannot stall the command
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill($true) } catch { $null = $_ }
            throw 'loop: status command timed out'
        }
        $proc.WaitForExit()
        @{ ExitCode = $proc.ExitCode; Output = $out.GetAwaiter().GetResult() }
    }
    finally { $proc.Dispose() }
}

# At most $MaxLoopBytes of the file, or $null when there are more. Shares the file with its writer in every way, so the
# writer's rename is never blocked by a read.
function Read-LoopFileBytes([string]$Path) {
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        $buffer = [byte[]]::new($script:MaxLoopBytes + 1)
        $n = 0
        while ($n -lt $buffer.Length) {
            $got = $stream.Read($buffer, $n, $buffer.Length - $n)
            if ($got -le 0) { break }
            $n += $got
        }
        if ($n -gt $script:MaxLoopBytes) { return $null }
        $out = [byte[]]::new($n)
        [Array]::Copy($buffer, $out, $n)
        , $out
    }
    finally { $stream.Dispose() }
}

# The status document from loopStatus.file. Every failure is a fixed phrase, so the page keeps the last good status.
function Read-LoopStatusFile {
    param([string]$Path, $MaxAgeMinutes, [datetimeoffset]$Now)
    if (-not [IO.Path]::IsPathRooted($Path)) { throw 'loop: loopStatus.file in config.json is invalid; see the README' }
    $max = 0.0
    if (-not [double]::TryParse([string]$MaxAgeMinutes, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$max) -or $max -le 0 -or [double]::IsInfinity($max)) { $max = 20.0 }
    $bytes = try { Read-LoopFileBytes $Path }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { throw 'loop: status file is missing' }
    catch { throw 'loop: status file could not be read' }
    if ($null -eq $bytes) { throw 'loop: status file is too large' }
    $status = try { ([Text.UTF8Encoding]::new($false, $true).GetString($bytes)).TrimStart([char]0xFEFF) | ConvertFrom-Json } catch { $null }
    # The version is the number 1: not the text "1" and not true, which PowerShell would also call equal to 1.
    $version = Get-Prop $status 'schema'
    if (($version -isnot [int] -and $version -isnot [long] -and $version -isnot [double]) -or $version -ne 1) { throw 'loop: status file is not a schema 1 document' }
    # The document's own time, not the file's modified time: a copy or a restore of an old file must not look fresh.
    $raw = Get-Prop $status 'computed_at'
    $atText = try { if ($raw -is [datetime] -or $raw -is [string]) { ConvertTo-IsoUtc $raw } } catch { $null }
    if (-not $atText) { throw 'loop: status file is not a schema 1 document' }
    $age = ($Now - [datetimeoffset]::Parse($atText, [Globalization.CultureInfo]::InvariantCulture)).TotalMinutes
    if ($age -lt -$script:LoopFileFutureMinutes) { throw 'loop: status file is not a schema 1 document' }
    if ($age -gt $max) { throw "loop: status file is older than $($max.ToString('R', [Globalization.CultureInfo]::InvariantCulture)) minutes" }
    $status
}

function Get-LoopSource {
    param([datetimeoffset]$Now, $Settings, $ClaudeSource, [scriptblock]$Invoke = { param($Command, $TimeoutSeconds) Invoke-LoopProcess -Command $Command -TimeoutSeconds $TimeoutSeconds })
    $file = Get-Prop $Settings 'file'
    if ($null -ne $file) {
        # The file wins, and the command is not run.
        $status = Read-LoopStatusFile -Path ([string]$file) -MaxAgeMinutes (Get-Prop $Settings 'maxAgeMinutes') -Now $Now
        return [ordered]@{ ok = $true; fetched_at = ConvertTo-IsoUtc $Now; status = $status }
    }
    $command = @(Get-Prop $Settings 'command' | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    if (-not $command.Count -or -not $command[0]) { throw 'loop: loopStatus.command in config.json is invalid; see the README' }
    $timeout = 0
    if (-not [int]::TryParse([string](Get-Prop $Settings 'timeoutSeconds'), [ref]$timeout) -or $timeout -le 0) { $timeout = 120 }
    if (Get-Prop $ClaudeSource 'ok') {
        $week = @(Get-Prop $ClaudeSource 'windows') | Where-Object { (Get-Prop $_ 'id') -eq 'seven_day' } | Select-Object -First 1
        $at = Get-Prop $ClaudeSource 'fetched_at'; $resets = Get-Prop $week 'resets_at'
        if ($week -and $at -and $resets -and $null -ne (Get-Prop $week 'used_pct')) {
            $command += @('--week-used', ([double](Get-Prop $week 'used_pct')).ToString('R', [Globalization.CultureInfo]::InvariantCulture),
                '--week-at', [string]$at, '--week-resets', [string]$resets)
        }
    }
    $r = & $Invoke $command $timeout
    if ($r.ExitCode -ne 0) { throw "loop: status command failed (exit $($r.ExitCode))" }
    $text = [string]$r.Output
    if ([Text.Encoding]::UTF8.GetByteCount($text) -gt $script:MaxLoopBytes) { throw 'loop: status output is too large' }
    $status = try { $text | ConvertFrom-Json } catch { $null }
    if ($null -eq $status -or (Get-Prop $status 'schema') -ne 1) { throw 'loop: status output is not a schema 1 document' }
    [ordered]@{ ok = $true; fetched_at = ConvertTo-IsoUtc $Now; status = $status }
}

# config.json "export": {"dir": "<absolute folder>"} is the folder two small port files go to (docs/ports/meter-latest.md,
# docs/ports/collector-run.md). Each is written to a temp file in the same folder and renamed over the old one, so a
# reader never sees half a file. Numbers and times only.
function Get-ExportDir {
    param($Settings)
    $dir = Get-Prop $Settings 'dir'
    if ($dir -isnot [string] -or -not $dir -or -not [IO.Path]::IsPathRooted($dir)) { throw 'export: export.dir in config.json is invalid; see the README' }
    $dir
}

function Write-ExportFile {
    param([string]$Dir, [string]$Name, [string]$Json)
    $null = [IO.Directory]::CreateDirectory($Dir)
    $path = Join-Path $Dir $Name
    $tmp = "$path.tmp"
    try {
        [IO.File]::WriteAllText($tmp, "$Json`n", [Text.UTF8Encoding]::new($false))
        [IO.File]::Move($tmp, $path, $true)
    }
    finally { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } }
    $path
}

# collector-run.json: {schema, ran_at}, written by EVERY run, with or without a reading. The meter file below is
# written only when the Claude reading succeeded, so while the usage endpoint holds the collector off (a Retry-After of
# hours) it stands still although the collector runs every five minutes; a reader that asks "is the collector
# running?" of that file's age gets the wrong answer. This file is that answer. ran_at is when the run began.
function Export-CollectorRun {
    param($Settings, [datetimeoffset]$Now)
    Write-ExportFile -Dir (Get-ExportDir $Settings) -Name 'collector-run.json' -Json ([ordered]@{ schema = 1; ran_at = ConvertTo-IsoUtc $Now } | ConvertTo-Json -Compress)
}

# meter-latest.json: every run with a fresh Claude reading writes {schema, fetched_at, windows: [{id, used_pct,
# resets_at}]}, the windows of that reading and its own time. A failed reading writes nothing, so the file ages and a
# reader sees it is stale.
function Export-MeterLatest {
    param($Settings, $ClaudeSource)
    $dir = Get-ExportDir $Settings
    if (-not (Get-Prop $ClaudeSource 'ok')) { return $null }
    $at = ConvertTo-IsoUtc (Get-Prop $ClaudeSource 'fetched_at')
    if (-not $at) { return $null }
    $windows = foreach ($w in @(Get-Prop $ClaudeSource 'windows')) {
        $id = Get-Prop $w 'id'; $used = Get-Prop $w 'used_pct'
        if (-not $id -or $null -eq $used -or [string]$id -notmatch '^[a-z][a-z0-9_]{0,63}$') { continue }   # the port's id shape
        [ordered]@{ id = [string]$id; used_pct = [double]$used; resets_at = ConvertTo-IsoUtc (Get-Prop $w 'resets_at') }
    }
    $json = [ordered]@{ schema = 1; fetched_at = $at; windows = @($windows) } | ConvertTo-Json -Depth 4 -Compress
    Write-ExportFile -Dir $dir -Name 'meter-latest.json' -Json $json
}

# The export never fails a run: a problem is one line in error.log, a fixed phrase or the exception's type. The run
# record goes first, so a folder that cannot be written is said once, for the file that came first.
function Invoke-MeterExport {
    param([string]$ConfigDir, $Config, $ClaudeSource, [datetimeoffset]$Now)
    $settings = Get-Prop $Config 'export'
    if ($null -eq $settings) { return }
    $file = 'collector-run.json'
    try {
        $null = Export-CollectorRun -Settings $settings -Now $Now
        $file = 'meter-latest.json'
        $null = Export-MeterLatest -Settings $settings -ClaudeSource $ClaudeSource
    }
    catch {
        $what = if ($_.Exception.Message -like 'export: *') { $_.Exception.Message } else { "export: could not write $file ($($_.Exception.GetType().Name))" }
        try { "$(ConvertTo-IsoUtc $Now) $what" | Add-Content (Join-Path $ConfigDir 'error.log') } catch { $null = $_ }
    }
}

function Publish-Gist([string]$GistId, [string]$Json) {
    $tmp = New-TemporaryFile
    try {
        @{ files = @{ 'usage.json' = @{ content = $Json } } } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $tmp -Encoding utf8
        $out = gh api --method PATCH "gists/$GistId" --input $tmp.FullName --silent 2>&1
        if ($LASTEXITCODE -ne 0) { throw "gh failed: $out" }
    }
    finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
}

# ConvertTo-Json silently turns anything nested deeper than -Depth into a string, which the page then rejects as
# malformed (2026-11-26: the loop forecast's per-window calculations sat two levels below the old limit of 8).
$script:PublishJsonDepth = 32

# What gets published, after encryption: compact JSON, at most 3.5 MB (the page refuses 4 MB; encryption adds a third).
# If it is too big, keep the previous platform rows with an error when they fit; otherwise publish only the error.
$script:MaxPublishBytes = 3500000

function New-PublishPayload {
    param($Sources, [datetimeoffset]$Now, [string]$Key, [int]$MaxBytes = $script:MaxPublishBytes, $PreviousPlatform)
    $build = {
        $j = [ordered]@{ schema = 1; generated_at = ConvertTo-IsoUtc $Now; host = [Environment]::MachineName; sources = $Sources } | ConvertTo-Json -Depth $script:PublishJsonDepth -Compress
        @{ json = $j; text = $(if ($Key) { Protect-UsageJson -Json $j -Key $Key } else { $j }) }
    }
    $r = & $build
    if ([Text.Encoding]::UTF8.GetByteCount($r.text) -gt $MaxBytes) {
        $errorSource = [ordered]@{ ok = $false; error = 'platform: too much data for the page; lower days in config.json' }
        $Sources['platform'] = Merge-Source -Previous $PreviousPlatform -Result $errorSource
        $r = & $build
        if ([Text.Encoding]::UTF8.GetByteCount($r.text) -gt $MaxBytes) {
            $Sources['platform'] = $errorSource
            $r = & $build
        }
        if ([Text.Encoding]::UTF8.GetByteCount($r.text) -gt $MaxBytes) { throw 'The usage document is too large for the page.' }
    }
    $r
}

# The Claude Duet credit's week, as the timeline left it on the run before (duet-credit.json). $null when it is not
# turned on, from the date the live card is hidden, and when what is on file is of a week that is over.
function Get-DuetSource([string]$ConfigDir, $Config, [datetimeoffset]$Now) {
    if (-not (Get-Prop (Get-Prop $Config 'timeline') 'duetCredit')) { return $null }
    $path = Join-Path $ConfigDir 'duet-credit.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { $d = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json }
    catch { return @{ ok = $false; error = 'duet: could not read the credit estimate' } }
    $end = ConvertTo-IsoUtc (Get-Prop $d 'week_end'); $hide = ConvertTo-IsoUtc (Get-Prop $d 'hide_after')
    if (-not $end -or -not $hide -or $Now -ge [datetimeoffset]$end -or $Now -ge [datetimeoffset]$hide) { return $null }
    $num = { param($n) $x = Get-Prop $d $n; if ($null -eq $x) { $null } else { [double]$x } }
    [ordered]@{
        ok = $true; fetched_at = ConvertTo-IsoUtc (Get-Prop $d 'as_of'); week_end = $end; hide_after = $hide
        spent_usd = [double](Get-Prop $d 'spent_usd'); weekly_usd = [double](Get-Prop $d 'weekly_usd'); complete = [bool](Get-Prop $d 'complete')
        # Calibration by Duet's own readings (see Set-DuetCovered in Timeline.psm1); absent from an older file.
        ratio = & $num 'ratio'; ratio_at = ConvertTo-IsoUtc (Get-Prop $d 'ratio_at'); calibrated_usd = & $num 'calibrated_usd'
        official_usd = & $num 'official_usd'; official_at = ConvertTo-IsoUtc (Get-Prop $d 'official_at')
        projected_usd = & $num 'projected_usd'; runs_out_at = ConvertTo-IsoUtc (Get-Prop $d 'runs_out_at')
    }
}

# RUN TIMES: one JSON line {ts, seconds, timeline_seconds} per run in run-times.jsonl in the config folder, so a later
# change can be measured against how long a run took. Capped at the last $MaxLines lines. A failure to write it never
# fails the run. A run that tried the self-update (below) adds `self_update`, one fixed phrase saying what came of it.
function Add-RunTiming {
    param([string]$ConfigDir, [datetimeoffset]$Now, [double]$Seconds, [double]$TimelineSeconds, [int]$MaxLines = 20000, [string]$SelfUpdate)
    try {
        $path = Join-Path $ConfigDir 'run-times.jsonl'
        $entry = [ordered]@{ ts = ConvertTo-IsoUtc $Now; seconds = [math]::Round($Seconds, 1); timeline_seconds = [math]::Round($TimelineSeconds, 1) }
        if ($SelfUpdate) { $entry.self_update = $SelfUpdate }
        $line = $entry | ConvertTo-Json -Compress
        Add-Content -LiteralPath $path -Value $line -Encoding utf8
        $lines = [IO.File]::ReadAllLines($path)
        if ($lines.Count -gt $MaxLines) {
            $tmp = "$path.tmp"
            [IO.File]::WriteAllLines($tmp, [string[]]$lines[($lines.Count - $MaxLines)..($lines.Count - 1)])
            Move-Item -LiteralPath $tmp -Destination $path -Force
        }
    }
    catch { "$(ConvertTo-IsoUtc $Now) run times: $($_.Exception.GetType().Name)" | Add-Content (Join-Path $ConfigDir 'error.log') -ErrorAction SilentlyContinue }
}

# SELF UPDATE (optional, config.json "selfUpdate": true; absent or false does nothing): the last thing a run does, at most
# every $EveryMinutes minutes, is fast-forward this checkout to origin/main, so a merged change reaches the collector
# without anyone pulling. Only on branch main with no changes to tracked files, and within $TimeoutSeconds in all
# (fetch and merge). In every other state the checkout is left alone. The time of the last try is kept in
# self-update.json in the config folder. It returns one fixed phrase for run-times.jsonl, or $null when it did not try
# (off, or tried too recently), and it never throws: the run succeeds whatever came of it.
function Invoke-GitBounded {
    param([string]$Repo, [string[]]$GitArgs, [Diagnostics.Stopwatch]$Clock, [double]$Seconds)
    $left = $Seconds - $Clock.Elapsed.TotalSeconds
    if ($left -le 0) { return @{ TimedOut = $true; ExitCode = -1; Output = '' } }
    $psi = [Diagnostics.ProcessStartInfo]::new('git')
    # Never prompt (a scheduled task has no one to answer) and give up on a stalled transfer. Line endings are left to the
    # checkout's own settings: forcing them here would make a Windows checkout look edited afterward.
    foreach ($a in @('-C', $Repo, '-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=15') + $GitArgs) { $psi.ArgumentList.Add($a) }
    $psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit([int][math]::Ceiling($left * 1000))) {
            # Only the process this function started, and with its children (git fetch runs a transport helper).
            if ($p.Id -gt 1) { try { $p.Kill($true) } catch { $null = $_ } }
            return @{ TimedOut = $true; ExitCode = -1; Output = '' }
        }
        $p.WaitForExit()
        @{ TimedOut = $false; ExitCode = $p.ExitCode; Output = $out.Result.Trim() }
    }
    finally { $p.Dispose() }
}

function Invoke-CollectorSelfUpdate {
    param([string]$ConfigDir, $Config, [datetimeoffset]$Now, [string]$RepoDir = (Split-Path $PSScriptRoot -Parent), [double]$TimeoutSeconds = 20, [int]$EveryMinutes = 15)
    try {
        $on = Get-Prop $Config 'selfUpdate'
        if ($on -isnot [bool] -or -not $on) { return $null }
        $statePath = Join-Path $ConfigDir 'self-update.json'
        $state = try { Get-Content -Raw -LiteralPath $statePath -ErrorAction Stop | ConvertFrom-Json } catch { $null }
        $last = ConvertTo-IsoUtc (Get-Prop $state 'last_attempt')
        # A last try in the future (the clock moved back) does not hold the next one off.
        if ($last -and $Now -ge [datetimeoffset]$last -and ($Now - [datetimeoffset]$last).TotalMinutes -lt $EveryMinutes) { return $null }
        # Recorded before the try, so a run that is killed in the middle of it is not retried by the next one.
        try { [ordered]@{ last_attempt = ConvertTo-IsoUtc $Now } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8 }
        catch { return 'left alone: time of last try not writable' }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $git = { param([string[]]$GitArgs) Invoke-GitBounded -Repo $RepoDir -GitArgs $GitArgs -Clock $clock -Seconds $TimeoutSeconds }
        $timedOut = "left alone: timed out after $TimeoutSeconds seconds"
        $r = & $git 'symbolic-ref', '--short', '-q', 'HEAD'
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -gt 1) { return 'left alone: not a git checkout' }
        if ($r.ExitCode -ne 0 -or $r.Output -ne 'main') { return 'left alone: not on branch main' }
        # Edits to tracked files. An untracked file is no edit; a merge that would overwrite one is refused by git below.
        $r = & $git 'status', '--porcelain', '--untracked-files=no'
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -ne 0) { return 'left alone: git status failed' }
        if ($r.Output) { return 'left alone: local changes' }
        $r = & $git 'fetch', '--quiet', '--no-recurse-submodules', 'origin', '+refs/heads/main:refs/remotes/origin/main'
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -ne 0) { return 'left alone: fetch failed (offline or remote unreachable)' }
        $r = & $git 'rev-parse', '--verify', '-q', 'HEAD'
        if ($r.TimedOut) { return $timedOut }
        $head = $r.Output
        $r = & $git 'rev-parse', '--verify', '-q', 'refs/remotes/origin/main'
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -ne 0 -or -not $head) { return 'left alone: git rev-parse failed' }
        $remoteHead = $r.Output
        if ($head -eq $remoteHead) { return 'up to date' }
        $r = & $git 'merge-base', '--is-ancestor', $remoteHead, $head
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -eq 0) { return 'left alone: local commits not on origin/main' }
        $r = & $git 'merge-base', '--is-ancestor', $head, $remoteHead
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -ne 1 -and $r.ExitCode -ne 0) { return 'left alone: git merge-base failed' }
        if ($r.ExitCode -eq 1) { return 'left alone: diverged from origin/main' }
        $r = & $git 'merge', '--ff-only', '--quiet', $remoteHead
        if ($r.TimedOut) { return $timedOut }
        if ($r.ExitCode -ne 0) { return 'left alone: fast-forward refused' }
        "updated $($head.Substring(0, 7))..$($remoteHead.Substring(0, 7))"
    }
    catch { "left alone: error ($($_.Exception.GetType().Name))" }
}

function Invoke-AiUsageCollect {
    param([string]$ConfigDir = (Join-Path $HOME '.config/ai-usage'), [switch]$NoPublish, [string]$RepoDir = (Split-Path $PSScriptRoot -Parent))
    $runTimer = [Diagnostics.Stopwatch]::StartNew()
    $timelineSeconds = 0.0
    $config = Get-Content -Raw (Join-Path $ConfigDir 'config.json') | ConvertFrom-Json
    $statePath = Join-Path $ConfigDir 'usage.json'
    $prev = if (Test-Path $statePath) { try { (Get-Content -Raw $statePath | ConvertFrom-Json).sources } catch { $null } }
    $now = [datetimeoffset]::UtcNow
    $days = Get-CollectDays $config
    # Optional (config.json "claudeRenew"), before the Claude reading so this run already has the new login.
    try { Update-ClaudeLogin -ConfigDir $ConfigDir -Config $config -Now $now }
    catch { "$(ConvertTo-IsoUtc $now) claude login renewal failed ($($_.Exception.GetType().Name))" | Add-Content (Join-Path $ConfigDir 'error.log') }
    $fetchers = [ordered]@{
        claude   = { Set-ClaudePace (Get-ClaudeSource $now $ConfigDir) (Get-ClaudePaceFrom $config $now) }
        codex    = { Get-CodexSource $now }
        platform = { Add-PlatformHistory -ConfigDir $ConfigDir -Source (Get-PlatformSource $now (Get-PlatformHeaders $config $ConfigDir $now) $days) }
    }
    $sources = [ordered]@{}
    foreach ($name in $fetchers.Keys) {
        $result = try { & $fetchers[$name] } catch { @{ ok = $false; error = Get-ErrorText $_.Exception $name } }
        $sources[$name] = Merge-Source -Previous (Get-Prop $prev $name) -Result $result
    }
    # Optional (config.json "export"): a local file of the fresh Claude reading, written even with -NoPublish.
    Invoke-MeterExport -ConfigDir $ConfigDir -Config $config -ClaudeSource $sources['claude'] -Now $now
    # Optional, and after the others because it takes Claude's fresh weekly reading.
    $loopSettings = Get-Prop $config 'loopStatus'
    if ($null -ne $loopSettings) {
        $result = try { Get-LoopSource -Now $now -Settings $loopSettings -ClaudeSource $sources['claude'] } catch { @{ ok = $false; error = Get-ErrorText $_.Exception 'loop' } }
        $sources['loop'] = Merge-Source -Previous (Get-Prop $prev 'loop') -Result $result
    }
    $duet = Get-DuetSource $ConfigDir $config $now
    if ($duet) { $sources['duet'] = $duet }
    # Encrypted when the install has a key; an older install keeps publishing plaintext until Install.ps1 reruns.
    $payload = New-PublishPayload -Sources $sources -Now $now -Key (Get-Prop $config 'key') -PreviousPlatform (Get-Prop $prev 'platform')
    Set-Content -LiteralPath $statePath -Value $payload.json -Encoding utf8
    if (-not $NoPublish) {
        Publish-Gist -GistId $config.gistId -Json $payload.text
        # METER HISTORY: a failure here is logged and never stops the collector.
        try { Invoke-MeterHistory -ConfigDir $ConfigDir -Config $config -ClaudeSource $sources['claude'] -Now $now }
        catch { "$(ConvertTo-IsoUtc $now) meter history: $($_.Exception.Message)" | Add-Content (Join-Path $ConfigDir 'error.log') }
    }
    # WEEKLY TIMELINE (optional, config.json "timeline"): last, so a slow first read cannot delay the numbers above.
    # See Timeline.psm1. A failure is logged and never stops the collector.
    if ($null -ne (Get-Prop $config 'timeline')) {
        $timelineTimer = [Diagnostics.Stopwatch]::StartNew()
        try {
            Import-Module (Join-Path $PSScriptRoot 'Timeline.psm1')
            # The task is killed at 3 minutes; what the sources above took comes out of the timeline's time.
            $left = 140 - ([datetimeoffset]::UtcNow - $now).TotalSeconds
            $headers = Get-ClaudeSessionHeaders $now
            $fetch = Get-ClaudeSessionFetch $now $headers
            $fetchMany = Get-ClaudeSessionFetchMany $now $headers
            Invoke-AiUsageTimeline -ConfigDir $ConfigDir -Config $config -ClaudeSource $sources['claude'] -Now $now -NoPublish:$NoPublish -MaxSeconds $left -CloudFetch $fetch -CloudFetchMany $fetchMany -WarningVariable notes
            foreach ($note in $notes) { if ("$note" -like 'timeline: *') { "$(ConvertTo-IsoUtc $now) $note" | Add-Content (Join-Path $ConfigDir 'error.log') } }
        }
        catch {
            # Timeline.psm1's own messages are fixed phrases; anything else is named by type only, as it could quote a transcript.
            $what = if ($_.Exception.Message -like 'timeline: *') { $_.Exception.Message } else { "timeline: $($_.Exception.GetType().Name) at line $($_.InvocationInfo.ScriptLineNumber)" }
            "$(ConvertTo-IsoUtc $now) $what" | Add-Content (Join-Path $ConfigDir 'error.log')
        }
        $timelineSeconds = $timelineTimer.Elapsed.TotalSeconds
    }
    # Last, and timed apart, so run-times.jsonl keeps measuring the collector's own work.
    $runSeconds = $runTimer.Elapsed.TotalSeconds
    $selfUpdate = Invoke-CollectorSelfUpdate -ConfigDir $ConfigDir -Config $config -Now $now -RepoDir $RepoDir
    Add-RunTiming -ConfigDir $ConfigDir -Now $now -Seconds $runSeconds -TimelineSeconds $timelineSeconds -SelfUpdate $selfUpdate
    $payload.json
}

# METER HISTORY (optional): config.json "meterHistory": {"clone": "<path to a clone used only for this>",
# "branch": "<branch>", "path": "<csv path in the repo>", "pushEveryMinutes": 60}. Each run appends the Claude meter
# readings it has not recorded yet to meter-pending.csv in the config folder; at most every pushEveryMinutes, the
# pending rows are appended to the CSV on the branch and pushed, re-fetching and retrying when the push races.
# The repository is named only in config.json, never here: this repository is public.
$script:MeterHeader = 'ts_utc,meter_name,percent,resets_at'

function ConvertTo-MeterRows {
    param($ClaudeSource, [string]$After)
    # One CSV row per weekly or extra meter of a fresh reading: none for a failed or carried-forward one.
    if (-not (Get-Prop $ClaudeSource 'ok')) { return @() }
    $ts = [string](Get-Prop $ClaudeSource 'fetched_at')
    if (-not $ts -or ($After -and [string]::CompareOrdinal($ts, $After) -le 0)) { return @() }
    $meters = @(@(Get-Prop $ClaudeSource 'windows') | Where-Object { (Get-Prop $_ 'id') -like 'seven_day*' }) +
        @(Get-Prop $ClaudeSource 'other')
    foreach ($m in $meters) {
        if ($null -eq $m) { continue }
        $id = [string](Get-Prop $m 'id')
        if ($id -notmatch '^[A-Za-z0-9_]+$') { continue }   # a CSV field needs no quoting
        $pct = [double](Get-Prop $m 'used_pct')
        "$ts,$id,$($pct.ToString([Globalization.CultureInfo]::InvariantCulture)),$([string](Get-Prop $m 'resets_at'))"
    }
}

function Invoke-Git {
    param([string]$Repo, [Parameter(ValueFromRemainingArguments)][string[]]$GitArgs)
    # Never prompt (a scheduled task has no one to answer), give up on a stalled transfer, and leave line endings alone.
    $env:GIT_TERMINAL_PROMPT = '0'
    $out = git -C $Repo -c core.autocrlf=false -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=20 @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs[0]) failed ($LASTEXITCODE)" }
    $out
}

function Push-MeterRows {
    param([string]$Clone, [string]$Branch, [string]$Path, [string[]]$Rows, [int]$Tries = 4, [scriptblock]$Wait = { param($n) Start-Sleep -Seconds (2 * $n) })
    # Append `Rows` to `Path` on `Branch` and push: each try starts clean from the branch as fetched, so a push that
    # lost a race is redone on top of the winner, and rows the branch already holds (a push that landed although the
    # client saw an error) are not added again. Returns $true once the remote branch holds them all.
    for ($n = 1; $n -le $Tries; $n++) {
        try {
            Invoke-Git $Clone fetch -q origin $Branch | Out-Null
            # A checkout made under core.autocrlf=true holds CRLF, and git leaves a file it takes for unchanged as it is.
            # Remove it, so the reset writes the committed bytes and the commit below cannot rewrite every line ending.
            $file = Join-Path $Clone $Path
            if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file -Force }
            Invoke-Git $Clone reset -q --hard | Out-Null
            Invoke-Git $Clone clean -fdq | Out-Null
            Invoke-Git $Clone checkout -q -B $Branch "origin/$Branch" | Out-Null
            $have = if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllText($file) } else { "$script:MeterHeader`n" }
            $held = [Collections.Generic.HashSet[string]]::new([string[]]($have -split "`r?`n"), [StringComparer]::Ordinal)
            $new = @($Rows | Where-Object { -not $held.Contains($_) })
            if (-not $new.Count) { return $true }
            New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
            $body = $(if ($have.EndsWith("`n")) { $have } else { "$have`n" }) + ($new -join "`n") + "`n"
            [IO.File]::WriteAllText($file, $body)
            Invoke-Git $Clone add -- $Path | Out-Null
            Invoke-Git $Clone commit -q -m "spend: append $($new.Count) meter reading(s)" | Out-Null
            Invoke-Git $Clone push -q origin "HEAD:$Branch" | Out-Null
            return $true
        }
        catch { if ($n -lt $Tries) { & $Wait $n } }
    }
    $false
}

function Invoke-MeterHistory {
    param([string]$ConfigDir, $Config, $ClaudeSource, [datetimeoffset]$Now, [scriptblock]$Wait)
    # The scheduled task never overlaps itself (MultipleInstances IgnoreNew), so one run owns these files.
    $settings = Get-Prop $Config 'meterHistory'
    if ($null -eq $settings) { return }
    $statePath = Join-Path $ConfigDir 'meter-state.json'
    $pendingPath = Join-Path $ConfigDir 'meter-pending.csv'
    $state = try { Get-Content -Raw -LiteralPath $statePath -ErrorAction Stop | ConvertFrom-Json } catch { $null }
    # ConvertFrom-Json reads an ISO time as a DateTime: back to the ISO text the rows carry.
    $last = ConvertTo-IsoUtc (Get-Prop $state 'last_reading'); $pushed = ConvertTo-IsoUtc (Get-Prop $state 'last_push')
    $save = { [ordered]@{ last_reading = $last; last_push = $pushed } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8 }
    $rows = @(ConvertTo-MeterRows -ClaudeSource $ClaudeSource -After $last)
    if ($rows.Count) {
        Add-Content -LiteralPath $pendingPath -Value $rows -Encoding utf8NoBOM
        $last = [string](Get-Prop $ClaudeSource 'fetched_at')
        & $save   # before any push, so a later failure cannot record the reading twice
    }
    $every = Get-Prop $settings 'pushEveryMinutes'; if ($null -eq $every) { $every = 60 }
    $pending = @(if (Test-Path -LiteralPath $pendingPath) { Get-Content -LiteralPath $pendingPath | Where-Object { $_ } })
    $due = -not $pushed -or ($Now - [datetimeoffset]$pushed).TotalMinutes -ge $every
    if (-not ($pending.Count -and $due)) { return }
    $push = @{ Clone = $settings.clone; Branch = $settings.branch; Path = $settings.path; Rows = $pending }
    if ($Wait) { $push.Wait = $Wait }
    if (Push-MeterRows @push) {
        $pushed = ConvertTo-IsoUtc $Now
        & $save
        # A pending file left behind is harmless: the branch's rows are not appended twice.
        Remove-Item -LiteralPath $pendingPath -ErrorAction SilentlyContinue
    }
    else { "$(ConvertTo-IsoUtc $Now) meter history: push failed; $($pending.Count) row(s) kept for the next try" | Add-Content (Join-Path $ConfigDir 'error.log') }
}

Export-ModuleMember -Function ConvertTo-*, ConvertFrom-Base64Url, New-UsageKey, Protect-UsageJson, Unprotect-UsageJson, Get-WindowLabel, New-Wif*, Select-PlatformAuth, Get-WifKey, Merge-Source, Get-ErrorText, New-PublishPayload, Get-CollectDays, Get-ClaudePaceFrom, Set-ClaudePace, Select-ClaudeCredential, Get-CodexCredential, Save-AdminKey, Read-AdminKey, Invoke-AiUsageCollect, Get-LoopSource, Get-DuetSource, Get-ClaudeRetryAfter, Add-PlatformHistory, Push-MeterRows, Invoke-MeterHistory, Invoke-MeterExport, Update-ClaudeLogin, Add-RunTiming, Invoke-CollectorSelfUpdate
