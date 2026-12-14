BeforeAll {
    Import-Module "$PSScriptRoot/../AiUsage.psm1" -Force
    $script:Now = [datetimeoffset]'2026-10-02T12:00:00Z'
}

Describe 'ConvertTo-ClaudeSource' {
    It 'maps session and weekly windows and skips null ones' {
        $resp = '{"five_hour":{"utilization":42.5,"resets_at":"2026-10-02T15:00:00+00:00"},"seven_day":{"utilization":10,"resets_at":"2026-10-06T00:00:00Z"},"seven_day_opus":null,"seven_day_sonnet":null}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'max' -Now $script:Now
        $s.ok | Should -Be $true
        $s.plan | Should -Be 'max'
        $s.fetched_at | Should -Be '2026-10-02T12:00:00Z'
        $s.windows.Count | Should -Be 2
        $s.windows[0].id | Should -Be 'five_hour'
        $s.windows[0].used_pct | Should -Be 42.5
        $s.windows[0].resets_at | Should -Be '2026-10-02T15:00:00Z'
        $s.windows[0].period_seconds | Should -Be 18000
        $s.windows[1].period_seconds | Should -Be 604800
    }
    It 'adds the model-specific weekly window from limits and ignores session and weekly_all entries' {
        $resp = '{"five_hour":{"utilization":3,"resets_at":"2026-10-08T19:10:00Z"},"seven_day":{"utilization":64,"resets_at":"2026-10-12T17:00:00Z"},"limits":[{"kind":"session","group":"session","percent":3,"resets_at":"2026-10-08T19:10:00.232181+00:00","scope":null},{"kind":"weekly_all","group":"weekly","percent":64,"resets_at":"2026-10-12T17:00:00.232216+00:00","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":1,"resets_at":"2026-10-12T17:00:00.232506+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'max' -Now $script:Now
        $s.windows.Count | Should -Be 3
        $s.windows[0].id | Should -Be 'five_hour'
        $s.windows[1].id | Should -Be 'seven_day'
        $s.windows[2].id | Should -Be 'seven_day_fable'
        $s.windows[2].label | Should -Be 'Week, Fable'
        $s.windows[2].used_pct | Should -Be 1
        $s.windows[2].resets_at | Should -Be '2026-10-12T17:00:00Z'
        $s.windows[2].period_seconds | Should -Be 604800
    }
    It 'skips a weekly_scoped entry with no model name or percent' {
        $resp = '{"limits":[{"kind":"weekly_scoped","percent":5,"scope":null},{"kind":"weekly_scoped","percent":5,"scope":{"model":{"display_name":null}}},{"kind":"weekly_scoped","percent":null,"scope":{"model":{"display_name":"Fable"}}}]}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'max' -Now $script:Now
        $s.windows.Count | Should -Be 0
    }
    It 'keeps a window with no reset time (no active session)' {
        $resp = '{"five_hour":{"utilization":0,"resets_at":null}}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'pro' -Now $script:Now
        $s.windows.Count | Should -Be 1
        $s.windows[0].resets_at | Should -Be $null
    }
    It 'lists window-shaped codename limits with data in other, by raw key, and keeps them out of windows' {
        $resp = '{"five_hour":{"utilization":3,"resets_at":"2026-10-08T19:10:00Z","limit_dollars":null,"used_dollars":null,"remaining_dollars":null,"locked_reason":null},"seven_day":{"utilization":64,"resets_at":"2026-10-12T17:00:00Z","limit_dollars":null,"used_dollars":null,"remaining_dollars":null,"locked_reason":null},"seven_day_oauth_apps":null,"seven_day_opus":null,"seven_day_sonnet":null,"seven_day_cowork":null,"tangelo":null,"iguana_necktie":{"utilization":100.0,"resets_at":"2026-11-05T07:59:00+00:00","limit_dollars":250,"used_dollars":250.287303,"remaining_dollars":0.0,"locked_reason":null},"amber_gauge":null,"extra_usage":{"is_enabled":true,"utilization":5.5},"spend":{"used":1},"limits":[{"kind":"weekly_scoped","group":"weekly","percent":1,"resets_at":"2026-10-12T17:00:00.232506+00:00","scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}],"seven_day_breakdown":{"a":1},"member_dashboard_available":true}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'max' -Now $script:Now
        $s.windows.Count | Should -Be 3
        $s.windows[0].id | Should -Be 'five_hour'
        $s.windows[1].id | Should -Be 'seven_day'
        $s.windows[2].id | Should -Be 'seven_day_fable'
        $s.other.Count | Should -Be 1
        $s.other[0].id | Should -Be 'iguana_necktie'
        $s.other[0].label | Should -Be 'iguana_necktie'
        $s.other[0].used_pct | Should -Be 100
        $s.other[0].resets_at | Should -Be '2026-11-05T07:59:00Z'
        $s.other[0].limit_usd | Should -Be 250
        $s.other[0].used_usd | Should -Be 250.287303
        $s.other[0].remaining_usd | Should -Be 0
        $s.other[0].locked_reason | Should -Be $null
    }
    It 'returns an empty other list when the response has no extra limits' {
        $resp = '{"five_hour":{"utilization":3,"resets_at":"2026-10-08T19:10:00Z"},"seven_day":{"utilization":64,"resets_at":"2026-10-12T17:00:00Z"},"tangelo":null,"extra_usage":{"utilization":5.5}}' | ConvertFrom-Json
        $s = ConvertTo-ClaudeSource -Response $resp -Plan 'max' -Now $script:Now
        $s.other.Count | Should -Be 0
    }
}

Describe 'ConvertTo-CodexSource' {
    It 'maps primary and secondary windows with unix reset times' {
        $resp = '{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":7,"reset_at":1790949600,"limit_window_seconds":18000},"secondary_window":{"used_percent":55,"reset_at":1791331200}}}' | ConvertFrom-Json
        $s = ConvertTo-CodexSource -Response $resp -Now $script:Now
        $s.ok | Should -Be $true
        $s.plan | Should -Be 'plus'
        $s.windows.Count | Should -Be 2
        $s.windows[0].used_pct | Should -Be 7
        $s.windows[0].resets_at | Should -Be '2026-10-02T14:00:00Z'
        $s.windows[0].period_seconds | Should -Be 18000
        $s.windows[1].period_seconds | Should -Be 604800
    }
    It 'handles a missing secondary window' {
        $resp = '{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":1,"reset_at":1790949600}}}' | ConvertFrom-Json
        (ConvertTo-CodexSource -Response $resp -Now $script:Now).windows.Count | Should -Be 1
    }
}

Describe 'ConvertTo-PlatformSource' {
    It 'flattens bucketed usage and cost pages by day and model' {
        $usage = '{"data":[{"starting_at":"2026-10-01T00:00:00Z","ending_at":"2026-10-02T00:00:00Z","results":[{"model":"claude-opus-5-5","uncached_input_tokens":100,"cache_creation":{"ephemeral_1h_input_tokens":5,"ephemeral_5m_input_tokens":10},"cache_read_input_tokens":200,"output_tokens":50}]},{"starting_at":"2026-10-02T00:00:00Z","ending_at":"2026-10-03T00:00:00Z","results":[]}]}' | ConvertFrom-Json
        $cost = '{"data":[{"starting_at":"2026-10-01T00:00:00Z","ending_at":"2026-10-02T00:00:00Z","results":[{"amount":"123.45","currency":"USD","description":"Claude Opus 5.5 Usage - Input Tokens","model":"claude-opus-5-5"},{"amount":"100","currency":"USD","description":"Web Search Usage","model":null}]}]}' | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @($usage) -CostPages @($cost) -Now $script:Now
        $s.ok | Should -Be $true
        $s.usage.Count | Should -Be 1
        $s.usage[0].date | Should -Be '2026-10-01'
        $s.usage[0].model | Should -Be 'claude-opus-5-5'
        $s.usage[0].input | Should -Be 100
        $s.usage[0].cache_write | Should -Be 15
        $s.usage[0].cache_read | Should -Be 200
        $s.usage[0].output | Should -Be 50
        $s.costs.Count | Should -Be 2
        $s.costs[0].usd | Should -Be 1.2345
        $s.costs[1].model | Should -Be 'Web Search Usage'
        $s.costs[1].usd | Should -Be 1
    }
    It 'accepts flat rows with a date field' {
        $usage = '{"data":[{"date":"2026-10-01","model":"m","input_tokens":3,"cache_creation_input_tokens":1,"cache_read_input_tokens":2,"output_tokens":4}]}' | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @($usage) -CostPages @() -Now $script:Now
        $s.usage[0].input | Should -Be 3
        $s.usage[0].cache_write | Should -Be 1
        $s.costs.Count | Should -Be 0
    }
}

Describe 'Merge-Source' {
    It 'returns the new result when it succeeded' {
        $new = @{ ok = $true; fetched_at = 'b'; windows = @() }
        (Merge-Source -Previous @{ ok = $true; fetched_at = 'a' } -Result $new).fetched_at | Should -Be 'b'
    }
    It 'keeps previous data but flags the error when the new fetch failed' {
        $prev = '{"ok":true,"fetched_at":"a","plan":"max","windows":[{"id":"five_hour"}]}' | ConvertFrom-Json
        $m = Merge-Source -Previous $prev -Result @{ ok = $false; error = 'token expired' }
        $m.ok | Should -Be $false
        $m.error | Should -Be 'token expired'
        $m.fetched_at | Should -Be 'a'
        $m.windows[0].id | Should -Be 'five_hour'
    }
    It 'returns just the error when there is no previous data' {
        $m = Merge-Source -Previous $null -Result @{ ok = $false; error = 'x' }
        $m.ok | Should -Be $false
        $m.error | Should -Be 'x'
    }
}

Describe 'Select-ClaudeCredential' {
    It 'picks the credential that expires last' {
        $a = '{"claudeAiOauth":{"accessToken":"A","expiresAt":1000,"subscriptionType":"max"}}'
        $b = '{"claudeAiOauth":{"accessToken":"B","expiresAt":2000,"subscriptionType":"max"}}'
        (Select-ClaudeCredential -JsonCandidates @($a, $null, 'not json', $b)).accessToken | Should -Be 'B'
    }
    It 'returns null when nothing is usable' {
        Select-ClaudeCredential -JsonCandidates @($null, '') | Should -Be $null
    }
}

Describe 'Get-CodexCredential' {
    It 'reads token and account id from auth.json content' {
        $c = Get-CodexCredential -Json '{"tokens":{"access_token":"T","account_id":"acct"}}'
        $c.accessToken | Should -Be 'T'
        $c.accountId | Should -Be 'acct'
    }
    It 'returns null without tokens (API-key login)' {
        Get-CodexCredential -Json '{"OPENAI_API_KEY":"sk-x"}' | Should -Be $null
    }
}

Describe 'Admin key storage' {
    It 'round-trips the key through an encrypted file without storing it in plain text' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()); New-Item -ItemType Directory $dir | Out-Null
        $secure = [securestring]::new(); foreach ($c in 'sk-ant-admin01-TESTVALUE'.ToCharArray()) { $secure.AppendChar($c) }
        Save-AdminKey -ConfigDir $dir -Key $secure
        Read-AdminKey -ConfigDir $dir | Should -Be 'sk-ant-admin01-TESTVALUE'
        ((Get-Content -Raw (Join-Path $dir 'adminkey.xml')) -match 'sk-ant-admin01') | Should -Be $false
    }
    It 'returns null when no key is stored' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()); New-Item -ItemType Directory $dir | Out-Null
        Read-AdminKey -ConfigDir $dir | Should -Be $null
    }
}

Describe 'Workload identity federation' {
    It 'encodes bytes as unpadded base64url' {
        ConvertTo-Base64Url ([byte[]](251, 255)) | Should -Be '-_8'
    }
    It 'builds a public JWK with a stable RFC 7638 thumbprint as kid' {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $jwk = ConvertTo-Jwk -Rsa $rsa
        $jwk.kty | Should -Be 'RSA'
        $jwk.alg | Should -Be 'RS256'
        $jwk.use | Should -Be 'sig'
        $jwk.kid.Length | Should -Be 43
        $jwk.kid | Should -Be (ConvertTo-Jwk -Rsa $rsa).kid
        ($jwk.Keys -contains 'd') | Should -Be $false
        $p = $rsa.ExportParameters($false)
        $jwk.n | Should -Be (ConvertTo-Base64Url $p.Modulus)
        $canon = '{"e":"' + $jwk.e + '","kty":"RSA","n":"' + $jwk.n + '"}'
        $jwk.kid | Should -Be (ConvertTo-Base64Url ([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($canon))))
    }
    It 'signs a short-lived RS256 assertion that verifies with the public key' {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $wif = @{ issuer = 'https://build-host.ai-usage.internal'; subject = 'ai-usage-collector'; audience = 'https://api.anthropic.com' }
        $jwt = New-WifAssertion -Wif $wif -Rsa $rsa -Now $script:Now
        $parts = $jwt.Split('.')
        $parts.Count | Should -Be 3
        $dec = { param($s) $s = $s.Replace('-', '+').Replace('_', '/'); $s += '=' * ((4 - $s.Length % 4) % 4); [Convert]::FromBase64String($s) }
        $h = [Text.Encoding]::UTF8.GetString((& $dec $parts[0])) | ConvertFrom-Json
        $c = [Text.Encoding]::UTF8.GetString((& $dec $parts[1])) | ConvertFrom-Json
        $h.alg | Should -Be 'RS256'
        $h.kid | Should -Be (ConvertTo-Jwk -Rsa $rsa).kid
        $c.iss | Should -Be 'https://build-host.ai-usage.internal'
        $c.sub | Should -Be 'ai-usage-collector'
        $c.aud | Should -Be 'https://api.anthropic.com'
        $c.exp | Should -Be ($script:Now.ToUnixTimeSeconds() + 120)
        ($c.iat -le $script:Now.ToUnixTimeSeconds()) | Should -Be $true
        ($c.jti.Length -ge 32) | Should -Be $true
        $signed = [Text.Encoding]::ASCII.GetBytes($parts[0] + '.' + $parts[1])
        $rsa.VerifyData($signed, (& $dec $parts[2]), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1) | Should -Be $true
        (New-WifAssertion -Wif $wif -Rsa $rsa -Now $script:Now) -eq $jwt | Should -Be $false
    }
    It 'builds the token exchange body, adding workspace_id only when set' {
        $wif = @{ ruleId = 'fdrl_1'; organizationId = 'org-uuid'; serviceAccountId = 'svac_1' }
        $b = New-WifTokenRequest -Wif $wif -Assertion 'a.b.c'
        $b.grant_type | Should -Be 'urn:ietf:params:oauth:grant-type:jwt-bearer'
        $b.assertion | Should -Be 'a.b.c'
        $b.federation_rule_id | Should -Be 'fdrl_1'
        $b.organization_id | Should -Be 'org-uuid'
        $b.service_account_id | Should -Be 'svac_1'
        $b.Contains('workspace_id') | Should -Be $false
        $wif.workspaceId = 'wrkspc_1'
        (New-WifTokenRequest -Wif $wif -Assertion 'a.b.c').workspace_id | Should -Be 'wrkspc_1'
    }
    It 'prefers federation over a stored key, and reports when neither is set up' {
        $ready = '{"wif":{"ruleId":"fdrl_1","organizationId":"o","serviceAccountId":"svac_1"}}' | ConvertFrom-Json
        $half = '{"wif":{"issuer":"https://x","subject":"s"}}' | ConvertFrom-Json
        Select-PlatformAuth -Config $ready -AdminKey 'k' | Should -Be 'wif'
        Select-PlatformAuth -Config $half -AdminKey 'k' | Should -Be 'key'
        Select-PlatformAuth -Config $half -AdminKey $null | Should -Be $null
        Select-PlatformAuth -Config ('{}' | ConvertFrom-Json) -AdminKey $null | Should -Be $null
    }
}

Describe 'Codex window labels' {
    It 'labels each window by its real length, not its position' {
        $resp = '{"plan_type":"prolite","rate_limit":{"primary_window":{"used_percent":50,"reset_at":1791331200,"limit_window_seconds":604800}}}' | ConvertFrom-Json
        $s = ConvertTo-CodexSource -Response $resp -Now $script:Now
        $s.windows[0].label | Should -Be 'Week'
        $s.windows[0].period_seconds | Should -Be 604800
    }
    It 'names 5-hour, multi-day and odd-length windows' {
        Get-WindowLabel 18000 | Should -Be 'Session (5 h)'
        Get-WindowLabel 604800 | Should -Be 'Week'
        Get-WindowLabel 2592000 | Should -Be '30-day window'
        Get-WindowLabel 10800 | Should -Be '3-hour window'
        # not banker's rounding, and not whole hours for a part-hour window
        Get-WindowLabel 9000 | Should -Be '2.5-hour window'
        Get-WindowLabel 12600 | Should -Be '3.5-hour window'
        Get-WindowLabel 5400 | Should -Be '1.5-hour window'
    }
}

Describe 'Usage encryption' {
    BeforeAll {
        $script:Key = New-UsageKey
        $script:Doc = '{"schema":1,"host":"example-host","note":"caf\u00e9 ✓"}'
    }
    It 'makes a 32-byte base64url key without padding' {
        $script:Key.Length | Should -Be 43
        (ConvertFrom-Base64Url $script:Key).Length | Should -Be 32
        ($script:Key -match '^[A-Za-z0-9_-]{43}$') | Should -Be $true
    }
    It 'round-trips the exact JSON, including non-ASCII' {
        Unprotect-UsageJson -Envelope (Protect-UsageJson -Json $script:Doc -Key $script:Key) -Key $script:Key | Should -Be $script:Doc
    }
    It 'uses a fresh IV, so two encryptions of the same input differ' {
        $a = Protect-UsageJson -Json $script:Doc -Key $script:Key
        $b = Protect-UsageJson -Json $script:Doc -Key $script:Key
        ($a -eq $b) | Should -Be $false
        ((ConvertFrom-Json $a).iv -eq (ConvertFrom-Json $b).iv) | Should -Be $false
    }
    It 'has exactly v, enc, iv and ct, with a 12-byte IV and a 16-byte tag after the ciphertext' {
        $e = Protect-UsageJson -Json $script:Doc -Key $script:Key | ConvertFrom-Json
        ($e.PSObject.Properties.Name -join ',') | Should -Be 'v,enc,iv,ct'
        $e.v | Should -Be 1
        $e.enc | Should -Be 'A256GCM'
        (ConvertFrom-Base64Url $e.iv).Length | Should -Be 12
        (ConvertFrom-Base64Url $e.ct).Length | Should -Be ([Text.Encoding]::UTF8.GetByteCount($script:Doc) + 16)
    }
    It 'throws on a tampered ciphertext, a tampered tag, or the wrong key' {
        $e = Protect-UsageJson -Json $script:Doc -Key $script:Key | ConvertFrom-Json
        $threw = @()
        foreach ($at in 0, -1) {
            $b = ConvertFrom-Base64Url $e.ct
            $b[$(if ($at -lt 0) { $b.Length - 1 } else { 0 })] = $b[$(if ($at -lt 0) { $b.Length - 1 } else { 0 })] -bxor 1
            $bad = [ordered]@{ v = 1; enc = 'A256GCM'; iv = $e.iv; ct = ConvertTo-Base64Url $b } | ConvertTo-Json -Compress
            $threw += try { Unprotect-UsageJson -Envelope $bad -Key $script:Key; $false } catch { $true }
        }
        $threw += try { Unprotect-UsageJson -Envelope ($e | ConvertTo-Json -Compress) -Key (New-UsageKey); $false } catch { $true }
        ($threw -join ',') | Should -Be 'True,True,True'
    }
    It 'rejects a key that is not 32 bytes' {
        $threw = try { Protect-UsageJson -Json $script:Doc -Key 'c2hvcnQ'; $false } catch { $true }
        $threw | Should -Be $true
    }
}

Describe 'Get-CollectDays' {
    It 'defaults to 30 when days is missing, empty, zero, negative or not a number' {
        foreach ($c in @{}, @{ days = '' }, @{ days = 0 }, @{ days = -5 }, @{ days = 'abc' }) { Get-CollectDays $c | Should -Be 30 }
    }
    It 'keeps a sensible value and caps at 300, inside the 310 daily buckets the paging can read' {
        Get-CollectDays @{ days = 90 } | Should -Be 90
        Get-CollectDays ([pscustomobject]@{ days = 300 }) | Should -Be 300
        Get-CollectDays @{ days = 301 } | Should -Be 300
        Get-CollectDays @{ days = 100000 } | Should -Be 300
    }
}

Describe 'ConvertTo-PlatformSource aggregation' {
    It 'sums rows to one per date and model, as decimals, keeping first-seen order' {
        $cost = '{"data":[{"starting_at":"2026-10-01T00:00:00Z","results":[' +
            '{"amount":"0.1","model":"m1","description":"Input"},{"amount":"0.2","model":"m1","description":"Output"},{"amount":"0.2","model":"m1","description":"Cache"},' +
            '{"amount":"50","model":"m2","description":"Input"}]},{"starting_at":"2026-10-02T00:00:00Z","results":[{"amount":"100","model":"m1"}]}]}' | ConvertFrom-Json
        $usage = '{"data":[{"starting_at":"2026-10-01T00:00:00Z","results":[{"model":"m1","uncached_input_tokens":1,"cache_read_input_tokens":2,"output_tokens":3},{"model":"m1","uncached_input_tokens":10,"cache_read_input_tokens":20,"output_tokens":30,"cache_creation_input_tokens":4}]}]}' | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @($usage) -CostPages @($cost) -Now $script:Now
        $s.costs.Count | Should -Be 3
        ($s.costs | % { "$($_.date) $($_.model) $($_.usd)" }) -join ';' | Should -Be '2026-10-01 m1 0.005;2026-10-01 m2 0.5;2026-10-02 m1 1'
        $s.usage.Count | Should -Be 1
        $s.usage[0].input | Should -Be 11
        $s.usage[0].cache_read | Should -Be 22
        $s.usage[0].output | Should -Be 33
        $s.usage[0].cache_write | Should -Be 4
    }
    It 'turns 300 days x 4 models x 5 cost lines into 1200 cost rows' {
        $buckets = foreach ($d in 0..299) {
            $day = ([datetime]'2026-01-01').AddDays($d).ToString('yyyy-MM-ddT00:00:00Z')
            $results = foreach ($m in 1..4) { foreach ($c in 1..5) { @{ amount = '1.5'; model = "example-model-$m"; description = "line $c" } } }
            @{ starting_at = $day; results = @($results) }
        }
        $cost = @{ data = @($buckets) } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @() -CostPages @($cost) -Now $script:Now
        $s.ok | Should -Be $true
        $s.costs.Count | Should -Be 1200
        $s.costs[0].usd | Should -Be 0.075
    }
    It 'reports an error rather than publishing more rows than the page accepts' {
        $rows = foreach ($i in 1..10001) { @{ date = '2026-10-01'; model = "m$i"; input_tokens = 1; output_tokens = 1 } }
        $usage = @{ data = @($rows) } | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @($usage) -CostPages @() -Now $script:Now
        $s.ok | Should -Be $false
        ($s.error -match 'Too many usage rows') | Should -Be $true
    }
}

Describe 'Get-ErrorText' {
    It 'maps each failure to a short fixed phrase with the source name' {
        $cases = [ordered]@{
            'Response status code does not indicate success: 401 (Unauthorized).' = 'claude: HTTP 401'
            'Response status code does not indicate success: 429 (Too Many Requests).' = 'claude: HTTP 429'
            'The request was canceled due to the configured HttpClient.Timeout of 30 seconds elapsing.' = 'claude: timeout'
            'Name or service not known (api.anthropic.com:443)' = 'claude: DNS failure'
            'No such host is known. (api.anthropic.com:443)' = 'claude: DNS failure'
            'Connection refused (127.0.0.1:1)' = 'claude: connection refused'
            'Token exchange failed: Response status code does not indicate success: 400 (Bad Request).' = 'claude: token exchange failed (HTTP 400)'
            'Token exchange failed: something odd' = 'claude: token exchange failed'
            'Federation was refused (401). Check the rule (issuer, subject, audience, service account) and the events on the Console.' = 'claude: federation refused (HTTP 401); check the rule and issuer in the Console'
            'No Claude Code login found. Run `claude` and log in.' = 'claude: no Claude Code login; run claude and log in'
            'Claude Code token expired. Open Claude Code to renew it.' = 'claude: Claude Code login expired; open Claude Code to renew it'
            'No Codex ChatGPT login found. Run `codex login`.' = 'claude: no Codex login; run codex login'
            'Claude platform access is not set up. Run Install.ps1 -SetupWif (or -SetAdminKey).' = 'claude: platform access is not set up; run Install.ps1 -SetupWif'
            'Could not create a key in the TPM (is the TPM present and enabled?): boom' = 'claude: signing key unavailable'
            'Bearer token is invalid' = 'claude: request failed'
            'something unexpected' = 'claude: request failed'
            'Claude usage rate-limited until 2026-12-05T16:24:00Z' = 'claude: rate-limited (HTTP 429); next try after 2026-12-05T16:24:00Z'
        }
        foreach ($m in $cases.Keys) { Get-ErrorText ([Exception]::new($m)) 'claude' | Should -Be $cases[$m] }
    }
    It 'prefers the real response status code when the exception carries one' {
        $ex = [pscustomobject]@{ Message = 'whatever'; Response = [pscustomobject]@{ StatusCode = 503 } }
        Get-ErrorText $ex 'codex' | Should -Be 'codex: HTTP 503'
    }
    It 'never lets any secret shape from the raw message into the output' {
        $secrets = 'sk-proj-ABCDEF123456', 'sk-OLDSTYLEKEY123456', 'sk-ant-admin01-SECRETVALUE', 'ghp_0123456789abcdefghij', 'github_pat_11ABCDEFG0123456789', 'x-api-key: HEADERSECRET', 'api_key=QUERYSECRET', 'token=TOKENSECRET', 'Authorization: Basic dXNlcjpwYXNz', 'Bearer abc.def.ghi', 'eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ4In0.c2ln'
        $raw = "GET https://api.example.com/v1/x?api_key=QUERYSECRET&token=TOKENSECRET failed: " + ($secrets -join ' ') + ' ' + ('x' * 5000)
        $out = Get-ErrorText ([Exception]::new($raw)) 'platform'
        $out | Should -Be 'platform: request failed'
        foreach ($s in $secrets) { $out.Contains($s) | Should -Be $false }
        $out.Length | Should -BeLessThan 100
    }
}

Describe 'ConvertTo-PlatformSource robustness' {
    It 'keeps models that differ only in case apart' {
        $usage = '{"data":[{"date":"2026-10-01","model":"Model-A","input_tokens":1},{"date":"2026-10-01","model":"model-a","input_tokens":2}]}' | ConvertFrom-Json
        $cost = '{"data":[{"date":"2026-10-01","model":"Model-A","amount":"100"},{"date":"2026-10-01","model":"model-a","amount":"200"}]}' | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @($usage) -CostPages @($cost) -Now $script:Now
        $s.usage.Count | Should -Be 2
        $s.costs.Count | Should -Be 2
        ($s.costs | % { $_.usd }) -join ',' | Should -Be '1,2'
    }
    It 'floors a net-negative (date, model) cost at 0 and records how many were floored' {
        $cost = '{"data":[{"date":"2026-10-01","model":"m1","amount":"-500"},{"date":"2026-10-01","model":"m1","amount":"300"},{"date":"2026-10-01","model":"m2","amount":"-100"},{"date":"2026-10-01","model":"m2","amount":"300"}]}' | ConvertFrom-Json
        $s = ConvertTo-PlatformSource -UsagePages @() -CostPages @($cost) -Now $script:Now
        ($s.costs | % { "$($_.model)=$($_.usd)" }) -join ',' | Should -Be 'm1=0,m2=2'
        $s.floored_credits | Should -Be 1
        ($s.costs | ? { $_.usd -lt 0 }).Count | Should -Be 0
    }
    It 'omits floored_credits when nothing was floored' {
        $cost = '{"data":[{"date":"2026-10-01","model":"m1","amount":"100"}]}' | ConvertFrom-Json
        (ConvertTo-PlatformSource -UsagePages @() -CostPages @($cost) -Now $script:Now).Contains('floored_credits') | Should -Be $false
    }
    It 'reports an error for more than 300 models or a model name over 200 characters' {
        $rows = foreach ($i in 1..301) { @{ date = '2026-10-01'; model = "m$i"; input_tokens = 1 } }
        $s = ConvertTo-PlatformSource -UsagePages @(@{ data = @($rows) } | ConvertTo-Json -Depth 4 | ConvertFrom-Json) -CostPages @() -Now $script:Now
        $s.ok | Should -Be $false
        ($s.error -match 'Too many models') | Should -Be $true
        $ok = foreach ($i in 1..300) { @{ date = '2026-10-01'; model = "m$i"; input_tokens = 1 } }
        (ConvertTo-PlatformSource -UsagePages @(@{ data = @($ok) } | ConvertTo-Json -Depth 4 | ConvertFrom-Json) -CostPages @() -Now $script:Now).ok | Should -Be $true
        $long = @{ data = @(@{ date = '2026-10-01'; model = ('m' * 201); input_tokens = 1 }) } | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        $s2 = ConvertTo-PlatformSource -UsagePages @($long) -CostPages @() -Now $script:Now
        $s2.ok | Should -Be $false
        ($s2.error -match 'longer than the page accepts') | Should -Be $true
        $edge = @{ data = @(@{ date = '2026-10-01'; model = ('m' * 200); input_tokens = 1 }) } | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        (ConvertTo-PlatformSource -UsagePages @($edge) -CostPages @() -Now $script:Now).ok | Should -Be $true
    }
}

Describe 'New-PublishPayload' {
    BeforeAll {
        $script:Key = New-UsageKey
        $script:Big = { param($Models, $Days)
            $usage = New-Object System.Collections.ArrayList; $costs = New-Object System.Collections.ArrayList
            foreach ($d in 0..($Days - 1)) { $date = ([datetime]'2026-10-04').AddDays(-$d).ToString('yyyy-MM-dd')
                foreach ($m in 1..$Models) {
                    [void]$usage.Add([ordered]@{ date = $date; model = "example-model-$m"; input = 123456789; cache_write = 123456; cache_read = 1234567890; output = 12345678 })
                    [void]$costs.Add([ordered]@{ date = $date; model = "example-model-$m"; usd = 12.3456789 }) } }
            [ordered]@{ claude = [ordered]@{ ok = $true; plan = 'max'; windows = @() }; platform = [ordered]@{ ok = $true; fetched_at = '2026-10-04T12:00:00Z'; usage = @($usage); costs = @($costs) } }
        }
    }
    It 'keeps a real loop status forecast with every basis window intact, however deep' {
        # tests/fixtures/loop-forecast-by-window.json is skills-evals scripts/loop_status.py output (forecast_section),
        # parsed as Get-LoopSource parses the command's stdout.
        $forecast = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../../tests/fixtures/loop-forecast-by-window.json')
        $status = "{`"schema`":1,`"forecast`":$forecast}" | ConvertFrom-Json
        $sources = [ordered]@{ loop = [ordered]@{ ok = $true; fetched_at = '2026-10-04T12:00:00Z'; status = $status } }
        $out = (New-PublishPayload -Sources $sources -Now $script:Now).json | ConvertFrom-Json
        $windows = $out.sources.loop.status.forecast.by_window
        foreach ($days in '14', '28', '56') {
            $subject = $windows.$days.calculation.subjects[0]
            $subject | Should -BeOfType [pscustomobject]
            $subject.kind | Should -BeOfType [string]
        }
        $out.sources.loop.status.forecast.calculation.subjects[0].subject | Should -Be $status.forecast.calculation.subjects[0].subject
    }
    It 'publishes compact JSON that decrypts to exactly the stored text' {
        $p = New-PublishPayload -Sources (& $script:Big 2 3) -Now $script:Now -Key $script:Key
        ($p.json -match '\n') | Should -Be $false
        Unprotect-UsageJson -Envelope $p.text -Key $script:Key | Should -Be $p.json
    }
    It 'fits 300 days x 33 models inside the page cap, encrypted, with headroom' {
        $p = New-PublishPayload -Sources (& $script:Big 33 300) -Now $script:Now -Key $script:Key
        (ConvertFrom-Json $p.json).sources.platform.ok | Should -Be $true
        [Text.Encoding]::UTF8.GetByteCount($p.text) | Should -BeLessThan 3000000
    }
    It 'replaces the platform source with an error when the final text would exceed the limit, keeping the rest' {
        $p = New-PublishPayload -Sources (& $script:Big 5 20) -Now $script:Now -Key $script:Key -MaxBytes 20000
        $doc = Unprotect-UsageJson -Envelope $p.text -Key $script:Key | ConvertFrom-Json
        $doc.sources.platform.ok | Should -Be $false
        ($doc.sources.platform.error -match 'too much data') | Should -Be $true
        $doc.sources.claude.plan | Should -Be 'max'
        [Text.Encoding]::UTF8.GetByteCount($p.text) | Should -BeLessThan 20000
    }
    It 'keeps earlier platform rows when a size error and the previous snapshot fit' {
        foreach ($key in @('', $script:Key)) {
            $previous = (& $script:Big 2 3).platform
            $previous.fetched_at = '2026-10-01T12:00:00Z'
            $before = $previous | ConvertTo-Json -Depth 8 -Compress
            $p = New-PublishPayload -Sources (& $script:Big 5 20) -PreviousPlatform $previous -Now $script:Now -Key $key -MaxBytes 10000
            $doc = $p.json | ConvertFrom-Json
            $doc.sources.platform.ok | Should -Be $false
            ($p.json.Contains('"fetched_at":"2026-10-01T12:00:00Z"')) | Should -Be $true
            ($doc.sources.platform.usage | ConvertTo-Json -Depth 8 -Compress) | Should -Be ($previous.usage | ConvertTo-Json -Depth 8 -Compress)
            ($doc.sources.platform.costs | ConvertTo-Json -Depth 8 -Compress) | Should -Be ($previous.costs | ConvertTo-Json -Depth 8 -Compress)
            ($doc.sources.platform.error -match 'too much data') | Should -Be $true
            $doc.sources.claude.plan | Should -Be 'max'
            ([Text.Encoding]::UTF8.GetByteCount($p.text) -le 10000) | Should -Be $true
            ($previous | ConvertTo-Json -Depth 8 -Compress) | Should -Be $before
            if ($key) { Unprotect-UsageJson -Envelope $p.text -Key $key | Should -Be $p.json }
        }
    }
    It 'drops even the earlier platform rows when they cannot fit with the size error' {
        foreach ($key in @('', $script:Key)) {
            $previous = (& $script:Big 5 20).platform
            $before = $previous | ConvertTo-Json -Depth 8 -Compress
            $p = New-PublishPayload -Sources (& $script:Big 5 20) -PreviousPlatform $previous -Now $script:Now -Key $key -MaxBytes 10000
            $doc = $p.json | ConvertFrom-Json
            $doc.sources.platform.ok | Should -Be $false
            $doc.sources.platform.usage | Should -Be $null
            $doc.sources.platform.costs | Should -Be $null
            ($doc.sources.platform.error -match 'too much data') | Should -Be $true
            $doc.sources.claude.plan | Should -Be 'max'
            ([Text.Encoding]::UTF8.GetByteCount($p.text) -le 10000) | Should -Be $true
            ($previous | ConvertTo-Json -Depth 8 -Compress) | Should -Be $before
            if ($key) { Unprotect-UsageJson -Envelope $p.text -Key $key | Should -Be $p.json }
        }
    }
    It 'checks the encrypted text, not just the plain JSON' {
        $plain = New-PublishPayload -Sources (& $script:Big 5 20) -Now $script:Now
        $len = [Text.Encoding]::UTF8.GetByteCount($plain.text)
        $enc = New-PublishPayload -Sources (& $script:Big 5 20) -Now $script:Now -Key $script:Key -MaxBytes ($len + 100)
        (ConvertFrom-Json (Unprotect-UsageJson -Envelope $enc.text -Key $script:Key)).sources.platform.ok | Should -Be $false
    }
}

Describe 'CI workflow' {
    It 'pins every cross-repo reusable workflow to a full commit SHA' {
        if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
            if ($env:GITHUB_ACTIONS -or $env:CI) { throw 'ConvertFrom-Yaml is required in CI; the workflow must install the pinned powershell-yaml parser before running Pester.' }
            if (Get-Command Set-ItResult -ErrorAction SilentlyContinue) { Set-ItResult -Skipped -Because 'No YAML parser is installed locally; CI installs the pinned powershell-yaml parser.' }
            return
        }
        # actions.lock does not lock jobs.<id>.uses and sha_pinning_required covers actions only,
        # so this is the only automated check on a reusable-workflow ref.
        $files = @(Get-ChildItem "$PSScriptRoot/../../.github/workflows" -File | Where-Object { $_.Extension -in '.yml', '.yaml' })
        $files.Count | Should -BeGreaterThan 0
        foreach ($file in $files) {
            $wf = Get-Content -Raw $file.FullName | ConvertFrom-Yaml
            foreach ($id in @($wf.jobs.Keys)) {
                $ref = $wf.jobs[$id]['uses']
                if ($null -eq $ref -or $ref.StartsWith('./') -or $ref.StartsWith('$/') -or $ref.StartsWith('Adam-S-Daniel/cms-platform/')) { continue }
                $ref | Should -MatchExactly '@[0-9a-f]{40}$' -Because "$($file.Name) job $id calls a reusable workflow, which actions.lock does not lock"
            }
        }
    }
    It 'keeps both required checks available and locks every action in actions.lock' {
        if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
            if ($env:GITHUB_ACTIONS -or $env:CI) { throw 'ConvertFrom-Yaml is required in CI; the workflow must install the pinned powershell-yaml parser before running Pester.' }
            Write-Host '  YAML policy assertions skipped locally: no YAML parser is installed; CI installs the pinned powershell-yaml parser.'
            if (Get-Command Set-ItResult -ErrorAction SilentlyContinue) { Set-ItResult -Skipped -Because 'No YAML parser is installed locally; CI installs the pinned powershell-yaml parser.' }
            return
        }
        $ci = Get-Content -Raw "$PSScriptRoot/../../.github/workflows/ci.yml" | ConvertFrom-Yaml
        $lock = Get-Content -Raw "$PSScriptRoot/../../.github/workflows/actions.lock" | ConvertFrom-Yaml
        (@($ci.jobs.Keys | Sort-Object) -join ',') | Should -Be 'node-test,pester'
        $ci.on.Contains('pull_request') | Should -Be $true
        (@($ci.on.push.branches) -join ',') | Should -Be 'main'
        $ci.Contains('concurrency') | Should -Be $false
        $ci.permissions.contents | Should -Be 'read'
        foreach ($event in @('pull_request', 'push')) {
            if ($null -ne $ci.on[$event]) {
                $ci.on[$event].Contains('paths') | Should -Be $false
                $ci.on[$event].Contains('paths-ignore') | Should -Be $false
            }
        }
        foreach ($id in @('node-test', 'pester')) {
            $job = $ci.jobs[$id]
            $job.Contains('concurrency') | Should -Be $false
            $job.Contains('timeout-minutes') | Should -Be $false
            $job['runs-on'] | Should -Be 'ubuntu-latest'
            foreach ($step in $job.steps) {
                $step.Contains('timeout-minutes') | Should -Be $false
                if ($step.Contains('uses')) {
                    if (-not ($step.uses.StartsWith('./') -or $step.uses.StartsWith('$/') -or $step.uses.StartsWith('docker://'))) {
                        # actions.lock lowercases owner/repo; the tag after '@' keeps its case.
                        $at = $step.uses.LastIndexOf('@')
                        $useParts = @($step.uses.Substring(0, $at), $step.uses.Substring($at + 1))
                        $lockKey = $useParts[0].ToLowerInvariant() + '@' + $useParts[1]
                        $lock.dependencies.Contains($lockKey) | Should -Be $true -Because "$($step.uses) needs an actions.lock entry"
                        $lock.dependencies[$lockKey].commit | Should -MatchExactly '^sha1-[0-9a-f]{40}$'
                        $lock.dependencies[$lockKey].ref | Should -BeExactly $useParts[1]
                        @($lock.workflows['.github/workflows/ci.yml']) | Should -Contain $lockKey
                    }
                    if ($step.uses.StartsWith('actions/checkout@')) {
                        $step.with['persist-credentials'] | Should -Be $false
                    }
                }
            }
            # One detect script for both jobs (tools/ci-salient.sh), called with the job's own id and nothing else in the
            # step that decides: its output is the step's `run`, and every later step is gated on it.
            $detect = @($job.steps | Where-Object { $_.name -eq 'Detect salient changes' })
            $detect.Count | Should -Be 1
            $detect[0].id | Should -Be 'changes'
            $detect[0].shell | Should -Be 'bash'
            $calls = @($detect[0].run -split "`n" | Where-Object { $_ -match 'ci-salient' })
            $calls.Count | Should -Be 1
            $calls[0].Trim() | Should -BeExactly "bash tools/ci-salient.sh $id `"`$base`" `"`$head`" >> `"`$GITHUB_OUTPUT`""
            $detect[0].run | Should -Not -Match 'run=|git diff'
            foreach ($step in @($job.steps | Select-Object -Skip ([array]::IndexOf(@($job.steps), $detect[0]) + 1))) {
                if ($step.name -eq 'No salient changes') { $step['if'] | Should -Be "steps.changes.outputs.run != 'true'"; continue }
                if ($step.name -eq 'Verify action lockfile') { continue }
                $step['if'] | Should -Be "steps.changes.outputs.run == 'true'" -Because "$id step '$($step.name)' runs only when something salient changed"
            }
            $command = if ($id -eq 'node-test') { 'node --test tests/*.test.mjs' } else { 'pwsh -NoProfile -File collector/tests/Run-Tests.ps1' }
            @($job.steps | Where-Object { $_.run -eq $command }).Count | Should -Be 1
        }

        # The salient paths themselves are in tools/ci-salient.sh, whose behavior tests/ci-salient.test.mjs runs for each job.
        $salient = Get-Content -Raw "$PSScriptRoot/../../tools/ci-salient.sh"
        $lists = [regex]::Matches($salient, '(?m)^\s*(node-test|pester)\)\s*\n\s*case "\$1" in\s*\n\s*([^\n]+)\) return 0 ;;$')
        $lists.Count | Should -Be 2
        $paths = @{}
        foreach ($m in $lists) { $paths[$m.Groups[1].Value] = @($m.Groups[2].Value -split '\|') }
        # Lockfile verification covers every workflow and local action; the one tool these tests run as a script
        # (Timeline.Tests.ps1, "runs as the tool") and this script itself; both suites read the port documents
        # (tests/account-export.test.mjs, tests/usage-feed-port.test.mjs and "the port documents" below).
        foreach ($p in '.github/workflows/*', '.github/actions/*', 'tools/fill-sealed-evals.ps1', 'tools/ci-salient.sh', 'docs/ports/*', 'collector/tests/*') { $paths.pester | Should -Contain $p }
        foreach ($p in '.github/workflows/actions.lock', '.github/workflows/ci.yml', 'tools/*', 'docs/ports/*', 'tests/*') { $paths['node-test'] | Should -Contain $p }

        $verifySteps = @($ci.jobs.pester.steps | Where-Object { $_.name -eq 'Verify action lockfile' })
        $verifySteps.Count | Should -Be 1
        $verifySteps[0].uses | Should -MatchExactly '^Adam-S-Daniel/verify-actions-lock@v\d+\.\d+\.\d+$'
        $verifySteps[0].Contains('if') | Should -Be $false
        $verifySteps[0].Contains('continue-on-error') | Should -Be $false

        $parserSteps = @($ci.jobs.pester.steps | Where-Object { $_.name -eq 'Install YAML parser' })
        $parserSteps.Count | Should -Be 1
        $parserStep = $parserSteps[0]
        $parserStep['if'] | Should -Be "steps.changes.outputs.run == 'true'"
        $parserStep.shell | Should -Be 'pwsh'
        $pesterRunIndex = -1
        $parserRunIndex = -1
        for ($i = 0; $i -lt $ci.jobs.pester.steps.Count; $i++) {
            if ($ci.jobs.pester.steps[$i].name -eq 'Run tests') { $pesterRunIndex = $i }
            if ($ci.jobs.pester.steps[$i].name -eq 'Install YAML parser') { $parserRunIndex = $i }
        }
        ($parserRunIndex -lt $pesterRunIndex) | Should -Be $true

        $tokens = $null
        $parseErrors = $null
        $installerAst = [System.Management.Automation.Language.Parser]::ParseInput($parserStep.run, [ref]$tokens, [ref]$parseErrors)
        @($parseErrors).Count | Should -Be 0
        $installerCommands = @($installerAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Install-PSResource' }, $true))
        $installerCommands.Count | Should -Be 1
        ($installerCommands[0].CommandElements | ForEach-Object { $_.Extent.Text }) -join ' ' | Should -Be 'Install-PSResource -Name powershell-yaml -Version 0.4.12 -Repository PSGallery -Scope CurrentUser -TrustRepository -ErrorAction Stop'
    }
    It 'installs Pester 5 only when the image lacks it, at an exact version, before the tests run' {
        if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
            if ($env:GITHUB_ACTIONS -or $env:CI) { throw 'ConvertFrom-Yaml is required in CI; the workflow must install the pinned powershell-yaml parser before running Pester.' }
            if (Get-Command Set-ItResult -ErrorAction SilentlyContinue) { Set-ItResult -Skipped -Because 'No YAML parser is installed locally; CI installs the pinned powershell-yaml parser.' }
            return
        }
        $steps = @((Get-Content -Raw "$PSScriptRoot/../../.github/workflows/ci.yml" | ConvertFrom-Yaml).jobs.pester.steps)
        $names = @($steps | ForEach-Object { $_.name })
        $at = [array]::IndexOf($names, 'Install Pester 5 if missing')
        $at | Should -BeGreaterThan -1
        $at | Should -BeLessThan ([array]::IndexOf($names, 'Run tests'))
        $step = $steps[$at]
        $step['if'] | Should -Be "steps.changes.outputs.run == 'true'"
        $step.shell | Should -Be 'pwsh'
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($step.run, [ref]$tokens, [ref]$parseErrors)
        @($parseErrors).Count | Should -Be 0
        # One `if`, on there being no Pester 5.x, around the one install.
        $ifs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true))
        $ifs.Count | Should -Be 1
        $ifs[0].Clauses[0].Item1.Extent.Text | Should -BeExactly '-not (Get-Module -ListAvailable Pester | Where-Object { $_.Version.Major -eq 5 })'
        $installs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Install-PSResource' }, $true))
        $installs.Count | Should -Be 1
        $ifs[0].Clauses[0].Item2.Extent.Text | Should -Match ([regex]::Escape($installs[0].Extent.Text))
        ($installs[0].CommandElements | ForEach-Object { $_.Extent.Text }) -join ' ' | Should -Be 'Install-PSResource -Name Pester -Version 5.9.1 -Repository PSGallery -Scope CurrentUser -TrustRepository -ErrorAction Stop'
    }
    It 'installs every PowerShell module in every workflow at an exact version, from a pwsh step' {
        if (-not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
            if ($env:GITHUB_ACTIONS -or $env:CI) { throw 'ConvertFrom-Yaml is required in CI; the workflow must install the pinned powershell-yaml parser before running Pester.' }
            if (Get-Command Set-ItResult -ErrorAction SilentlyContinue) { Set-ItResult -Skipped -Because 'No YAML parser is installed locally; CI installs the pinned powershell-yaml parser.' }
            return
        }
        $installers = 'Install-Module', 'Install-PSResource', 'Save-Module', 'Save-PSResource', 'Install-Package', 'Update-Module', 'Update-PSResource'
        $found = 0
        foreach ($file in @(Get-ChildItem "$PSScriptRoot/../../.github/workflows" -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
            $wf = Get-Content -Raw $file.FullName | ConvertFrom-Yaml
            foreach ($id in @($wf['jobs'].Keys)) {
                foreach ($step in @($wf['jobs'][$id]['steps'] | Where-Object { $null -ne $_ })) {
                    $run = [string]$step['run']
                    if (-not $run) { continue }
                    $where = "$($file.Name) job $id step '$($step['name'])'"
                    if ($step['shell'] -ne 'pwsh') {
                        # An install hidden in another shell (pwsh -c "...") would escape the check below.
                        foreach ($i in $installers) { $run | Should -Not -Match "\b$i\b" -Because "$where installs a module outside a pwsh step" }
                        continue
                    }
                    $tokens = $null; $parseErrors = $null
                    $ast = [System.Management.Automation.Language.Parser]::ParseInput($run, [ref]$tokens, [ref]$parseErrors)
                    @($parseErrors).Count | Should -Be 0 -Because "$where must parse"
                    foreach ($cmd in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $installers -contains $n.GetCommandName() }, $true))) {
                        $found++
                        $cmd.GetCommandName() | Should -BeIn 'Install-Module', 'Install-PSResource' -Because "$where may only install"
                        $elements = @($cmd.CommandElements)
                        $want = if ($cmd.GetCommandName() -eq 'Install-Module') { 'RequiredVersion' } else { 'Version' }
                        $params = @($elements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })
                        @($params | Where-Object { $_.ParameterName -in 'MinimumVersion', 'MaximumVersion', 'AllowPrerelease', 'Prerelease' }).Count | Should -Be 0 -Because "$where installs at a range"
                        $versions = @($params | Where-Object { $_.ParameterName -eq $want })
                        $versions.Count | Should -Be 1 -Because "$where must name -$want"
                        $value = $elements[[array]::IndexOf($elements, $versions[0]) + 1]
                        $value | Should -BeOfType ([System.Management.Automation.Language.ConstantExpressionAst]) -Because "$where must give the version as a literal"
                        [string]$value.Value | Should -MatchExactly '^[0-9]+\.[0-9]+\.[0-9]+$' -Because "$where must give one exact version"
                    }
                }
            }
        }
        $found | Should -BeGreaterOrEqual 2
    }
}

Describe 'Claude pacing from a manual reset' {
    BeforeAll {
        $script:PaceCfg = '{"claudePaceFrom":{"start":"2026-11-04T18:15:00Z","until":"2026-11-09T17:00:00Z"}}' | ConvertFrom-Json
        $script:PaceResp = '{"five_hour":{"utilization":5,"resets_at":"2026-11-04T22:00:00Z"},"seven_day":{"utilization":3,"resets_at":"2026-11-09T17:00:00Z"},"limits":[{"kind":"weekly_scoped","percent":1,"resets_at":"2026-11-09T17:00:00Z","scope":{"model":{"display_name":"Fable"}}}]}'
    }
    It 'is off when the setting is missing, not started yet, or expired' {
        Get-ClaudePaceFrom -Config ('{"days":30}' | ConvertFrom-Json) -Now ([datetimeoffset]'2026-11-05T00:00:00Z') | Should -Be $null
        Get-ClaudePaceFrom -Config $script:PaceCfg -Now ([datetimeoffset]'2026-11-04T18:14:59Z') | Should -Be $null
        Get-ClaudePaceFrom -Config $script:PaceCfg -Now ([datetimeoffset]'2026-11-09T17:00:00Z') | Should -Be $null
    }
    It 'throws a descriptive error for a malformed setting' {
        foreach ($bad in '{"claudePaceFrom":{"start":"2026-11-04T18:15:00Z"}}', '{"claudePaceFrom":{"start":"soon","until":"2026-11-09T17:00:00Z"}}',
            '{"claudePaceFrom":{"start":"2026-11-04T18:15:00","until":"2026-11-09T17:00:00Z"}}', '{"claudePaceFrom":{"start":"2026-11-09T17:00:00Z","until":"2026-11-04T18:15:00Z"}}') {
            $msg = try { Get-ClaudePaceFrom -Config ($bad | ConvertFrom-Json) -Now ([datetimeoffset]'2026-11-05T00:00:00Z'); 'no error' } catch { $_.Exception.Message }
            $msg | Should -Be 'config.json claudePaceFrom needs "start" and "until" as ISO 8601 times with an offset, start before until'
            (Get-ErrorText ([Exception]::new($msg)) 'claude') | Should -Be 'claude: claudePaceFrom in config.json is invalid; see the README'
        }
    }
    It 'paces every weekly window that resets in range from start, and leaves the session window alone' {
        $now = [datetimeoffset]'2026-11-05T00:00:00Z'
        $s = ConvertTo-ClaudeSource -Response ($script:PaceResp | ConvertFrom-Json) -Plan 'max' -Now $now
        $s = Set-ClaudePace $s (Get-ClaudePaceFrom -Config $script:PaceCfg -Now $now)
        $s.windows[0].period_seconds | Should -Be 18000
        $s.windows[0].Contains('paced_from') | Should -Be $false
        foreach ($w in $s.windows[1], $s.windows[2]) {
            $w.period_seconds | Should -Be 427500
            $w.paced_from | Should -Be '2026-11-04T18:15:00Z'
        }
    }
    It 'keeps the full week once the API reports the next weekly reset' {
        $now = [datetimeoffset]'2026-11-09T16:59:00Z'
        $resp = $script:PaceResp -replace '2026-11-09T17:00:00Z', '2026-11-16T17:00:00Z'
        $s = ConvertTo-ClaudeSource -Response ($resp | ConvertFrom-Json) -Plan 'max' -Now $now
        $s = Set-ClaudePace $s (Get-ClaudePaceFrom -Config $script:PaceCfg -Now $now)
        $s.windows[1].period_seconds | Should -Be 604800
        $s.windows[1].Contains('paced_from') | Should -Be $false
    }
}

Describe 'Meter history' {
    BeforeAll {
        $script:Source = [ordered]@{
            ok = $true; fetched_at = '2026-11-15T12:00:00Z'
            windows = @(
                [ordered]@{ id = 'five_hour'; used_pct = 10.0; resets_at = '2026-11-15T15:00:00Z' }
                [ordered]@{ id = 'seven_day'; used_pct = 88.0; resets_at = '2026-11-16T17:00:00Z' }
                [ordered]@{ id = 'seven_day_fable'; used_pct = 1.5; resets_at = '2026-11-16T17:00:00Z' })
            other = @([ordered]@{ id = 'extra_meter'; used_pct = 100.0; resets_at = '2026-11-18T08:00:00Z' })
        }
    }

    It 'turns a fresh reading into one row per weekly or extra meter' {
        $rows = @(ConvertTo-MeterRows -ClaudeSource $script:Source)
        $rows.Count | Should -Be 3
        $rows[0] | Should -Be '2026-11-15T12:00:00Z,seven_day,88,2026-11-16T17:00:00Z'
        $rows[1] | Should -Be '2026-11-15T12:00:00Z,seven_day_fable,1.5,2026-11-16T17:00:00Z'
        $rows[2] | Should -Be '2026-11-15T12:00:00Z,extra_meter,100,2026-11-18T08:00:00Z'
    }

    It 'skips a failed, carried-forward or already recorded reading' {
        $failed = [ordered]@{}; foreach ($k in $script:Source.Keys) { $failed[$k] = $script:Source[$k] }; $failed.ok = $false
        @(ConvertTo-MeterRows -ClaudeSource $failed).Count | Should -Be 0
        @(ConvertTo-MeterRows -ClaudeSource $script:Source -After '2026-11-15T12:00:00Z').Count | Should -Be 0
        @(ConvertTo-MeterRows -ClaudeSource $script:Source -After '2026-11-15T11:55:00Z').Count | Should -Be 3
    }

    It 'appends pending rows to the branch and pushes, keeping them when the push fails' {
        $root = Join-Path ([IO.Path]::GetTempPath()) ("meter-" + [guid]::NewGuid())
        try {
            $remote = Join-Path $root 'remote.git'; $seed = Join-Path $root 'seed'; $clone = Join-Path $root 'clone'
            $config = Join-Path $root 'config'
            New-Item -ItemType Directory -Force -Path $seed, $config | Out-Null
            git init -q --bare $remote
            git -C $seed init -q -b data; git -C $seed config user.email 'test@example.com'; git -C $seed config user.name test
            New-Item -ItemType Directory -Path (Join-Path $seed 'spend') | Out-Null
            # The seed is LF whatever this machine's git settings say. The clone converts to CRLF on checkout, as a Git for
            # Windows install does by default, and its file is made older than the index so git takes it as unchanged:
            # otherwise whether `reset --hard` rewrites it depends on how fast the test ran.
            [IO.File]::WriteAllText((Join-Path $seed 'spend/meter.csv'), "ts_utc,meter_name,percent,resets_at`n")
            git -C $seed -c core.autocrlf=false add -A; git -C $seed commit -q -m seed; git -C $seed push -q $remote data
            git clone -q -c core.autocrlf=true -b data $remote $clone 2>$null
            git -C $clone config user.email 'test@example.com'; git -C $clone config user.name test
            $held = Join-Path $clone 'spend/meter.csv'
            [IO.File]::ReadAllText($held) | Should -Be "ts_utc,meter_name,percent,resets_at`r`n"
            (Get-Item -LiteralPath $held).LastWriteTimeUtc = [datetime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
            git -C $clone update-index -q --refresh
            $settings = [pscustomobject]@{ meterHistory = [pscustomobject]@{ clone = $clone; branch = 'data'; path = 'spend/meter.csv'; pushEveryMinutes = 60 } }
            $now = [datetimeoffset]'2026-11-15T12:01:00Z'
            Invoke-MeterHistory -ConfigDir $config -Config $settings -ClaudeSource $script:Source -Now $now -Wait {}
            $lines = @((git -C $remote show 'data:spend/meter.csv') | Where-Object { $_ })
            $lines.Count | Should -Be 4
            Test-Path (Join-Path $config 'meter-pending.csv') | Should -Be $false
            # Within the hour, a new reading waits in the pending file.
            $next = [ordered]@{}; foreach ($k in $script:Source.Keys) { $next[$k] = $script:Source[$k] }; $next.fetched_at = '2026-11-15T12:05:00Z'
            Invoke-MeterHistory -ConfigDir $config -Config $settings -ClaudeSource $next -Now $now.AddMinutes(4) -Wait {}
            @(Get-Content (Join-Path $config 'meter-pending.csv')).Count | Should -Be 3
            # A failing push keeps the pending rows.
            $settings.meterHistory.branch = 'missing'
            Invoke-MeterHistory -ConfigDir $config -Config $settings -ClaudeSource $next -Now $now.AddMinutes(70) -Wait {}
            @(Get-Content (Join-Path $config 'meter-pending.csv')).Count | Should -Be 3
            $settings.meterHistory.branch = 'data'
            Invoke-MeterHistory -ConfigDir $config -Config $settings -ClaudeSource $next -Now $now.AddMinutes(75) -Wait {}
            @((git -C $remote show 'data:spend/meter.csv') | Where-Object { $_ }).Count | Should -Be 7
            # Rows the branch already holds are not appended again, and a dirty clone is cleaned first.
            Set-Content -LiteralPath (Join-Path $clone 'spend/meter.csv') -Value 'leftover'
            Push-MeterRows -Clone $clone -Branch data -Path 'spend/meter.csv' -Wait {} `
                -Rows @('2026-11-15T12:05:00Z,seven_day,88,2026-11-16T17:00:00Z') | Should -Be $true
            @((git -C $remote show 'data:spend/meter.csv') | Where-Object { $_ }).Count | Should -Be 7
            # A corrupt state file is read as none.
            Set-Content -LiteralPath (Join-Path $config 'meter-state.json') -Value '{"last_'
            Invoke-MeterHistory -ConfigDir $config -Config $settings -ClaudeSource $next -Now $now.AddMinutes(200) -Wait {}
            @((git -C $remote show 'data:spend/meter.csv') | Where-Object { $_ }).Count | Should -Be 7
            # The pushed bytes, not `git show` output: PowerShell splits that into lines and rejoins them with the
            # platform's newline, which on Windows is CRLF.
            $check = Join-Path $root 'check'
            git clone -q -c core.autocrlf=false -b data $remote $check 2>$null
            [IO.File]::ReadAllText((Join-Path $check 'spend/meter.csv')).Contains("`r") | Should -Be $false
        }
        finally { Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue }
    }
}

Describe 'Loop status source' {
    BeforeAll {
        $script:LoopSettings = '{"command":["status-tool","collect"],"timeoutSeconds":30}' | ConvertFrom-Json
        $script:LoopClaude = [ordered]@{
            ok = $true; fetched_at = '2026-11-20T18:44:35Z'
            windows = @(
                [ordered]@{ id = 'five_hour'; used_pct = 5.0; resets_at = '2026-11-20T22:00:00Z' }
                [ordered]@{ id = 'seven_day'; used_pct = 76.5; resets_at = '2026-11-23T17:00:00Z' })
        }
        $script:LoopDoc = '{"schema":1,"computed_at":"2026-11-20T18:50:00Z","guard":{"ok":true,"verdict":"open"}}'
        $script:LoopSeen = $null
        $script:LoopRun = { param($Command, $TimeoutSeconds) $script:LoopSeen = @{ Command = $Command; Timeout = $TimeoutSeconds }; @{ ExitCode = 0; Output = $script:LoopDoc } }
    }
    It 'appends the Claude weekly reading as arguments' {
        $s = Get-LoopSource -Now $script:Now -Settings $script:LoopSettings -ClaudeSource $script:LoopClaude -Invoke $script:LoopRun
        ($script:LoopSeen.Command -join ' ') | Should -Be 'status-tool collect --week-used 76.5 --week-at 2026-11-20T18:44:35Z --week-resets 2026-11-23T17:00:00Z'
        $script:LoopSeen.Timeout | Should -Be 30
        $s.ok | Should -Be $true
        $s.fetched_at | Should -Be '2026-10-02T12:00:00Z'
        $s.status.guard.verdict | Should -Be 'open'
    }
    It 'adds no arguments when the Claude source failed or has no weekly window' {
        $failed = [ordered]@{ ok = $false; error = 'claude: HTTP 401'; windows = $script:LoopClaude.windows }
        $none = [ordered]@{ ok = $true; fetched_at = '2026-11-20T18:44:35Z'; windows = @($script:LoopClaude.windows[0]) }
        foreach ($c in $failed, $none, $null) {
            $null = Get-LoopSource -Now $script:Now -Settings $script:LoopSettings -ClaudeSource $c -Invoke $script:LoopRun
            ($script:LoopSeen.Command -join ' ') | Should -Be 'status-tool collect'
        }
    }
    It 'defaults the timeout to 120 seconds' {
        $null = Get-LoopSource -Now $script:Now -Settings ('{"command":["x"]}' | ConvertFrom-Json) -ClaudeSource $null -Invoke $script:LoopRun
        $script:LoopSeen.Timeout | Should -Be 120
    }
    It 'throws a fixed message on a non-zero exit, without the output' {
        $run = { param($Command, $TimeoutSeconds) @{ ExitCode = 3; Output = 'secret detail' } }
        $msg = try { Get-LoopSource -Now $script:Now -Settings $script:LoopSettings -ClaudeSource $null -Invoke $run; 'no error' } catch { $_.Exception.Message }
        $msg | Should -Be 'loop: status command failed (exit 3)'
        (Get-ErrorText ([Exception]::new($msg)) 'loop') | Should -Be 'loop: status command failed (exit 3)'
    }
    It 'rejects oversize output, a wrong schema and text that is not JSON' {
        $cases = @(
            @{ Out = ('{"schema":1,"pad":"' + ('x' * 262144) + '"}'); Want = 'loop: status output is too large' }
            @{ Out = '{"schema":2}'; Want = 'loop: status output is not a schema 1 document' }
            @{ Out = '{"computed_at":"x"}'; Want = 'loop: status output is not a schema 1 document' }
            @{ Out = 'not json'; Want = 'loop: status output is not a schema 1 document' })
        foreach ($c in $cases) {
            $out = $c.Out
            $run = { param($Command, $TimeoutSeconds) @{ ExitCode = 0; Output = $out } }.GetNewClosure()
            $msg = try { Get-LoopSource -Now $script:Now -Settings $script:LoopSettings -ClaudeSource $null -Invoke $run; 'no error' } catch { $_.Exception.Message }
            $msg | Should -Be $c.Want
        }
    }
    It 'rejects a missing command' {
        $msg = try { Get-LoopSource -Now $script:Now -Settings ('{"timeoutSeconds":5}' | ConvertFrom-Json) -ClaudeSource $null -Invoke $script:LoopRun; 'no error' } catch { $_.Exception.Message }
        (Get-ErrorText ([Exception]::new($msg)) 'loop') | Should -Be 'loop: loopStatus.command in config.json is invalid; see the README'
    }
    It 'keeps the previous status with the error through Merge-Source' {
        $prev = [ordered]@{ ok = $true; fetched_at = '2026-10-02T11:00:00Z'; status = [ordered]@{ schema = 1 } }
        $m = Merge-Source -Previous $prev -Result @{ ok = $false; error = 'loop: status command failed (exit 1)' }
        $m.ok | Should -Be $false
        $m.status.schema | Should -Be 1
        $m.error | Should -Be 'loop: status command failed (exit 1)'
    }
    It 'publishes a loop source only when loopStatus is configured' {
        # A child pwsh with an empty HOME: no logins or keys, so every other source fails before any network call.
        $home2 = Join-Path ([IO.Path]::GetTempPath()) ("loop-collect-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path "$home2/cfg" | Out-Null
        try {
            $run = {
                param($extra)
                Set-Content -LiteralPath "$home2/cfg/config.json" -Value ('{"gistId":"x"' + $extra + '}')
                $env:HOME = $home2
                $mod = (Resolve-Path "$PSScriptRoot/../AiUsage.psm1").Path
                $json = pwsh -NoProfile -Command "Import-Module '$mod'; Invoke-AiUsageCollect -ConfigDir '$home2/cfg' -NoPublish"
                ($json -join '') | ConvertFrom-Json
            }
            $without = & $run ''
            $without.sources.PSObject.Properties.Name -contains 'loop' | Should -Be $false
            $with = & $run ',"loopStatus":{"command":["loop-status-tool-that-does-not-exist"]}'
            $with.sources.loop.ok | Should -Be $false
            $with.sources.loop.error | Should -Be 'loop: request failed'
        }
        finally { Remove-Item -LiteralPath $home2 -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Loop status file' {
    BeforeAll {
        $script:PortsDir = (Resolve-Path "$PSScriptRoot/../../tests/fixtures/ports").Path
        $script:StatusDir = Join-Path $script:PortsDir 'loop-status-file'
        $script:FileCases = Get-Content -Raw (Join-Path $script:StatusDir 'cases.json') | ConvertFrom-Json
        $script:FileNow = [datetimeoffset]$script:FileCases.now
        $script:FileTmp = Join-Path ([IO.Path]::GetTempPath()) ("loop-file-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:FileTmp | Out-Null
        $script:FileRan = 0
        $script:FileCommand = { param($Command, $TimeoutSeconds) $script:FileRan++; @{ ExitCode = 0; Output = '{"schema":1,"computed_at":"2026-12-09T11:59:00Z","guard":{"verdict":"from-command"}}' } }
        $script:FileSettings = { param($Path, $MaxAge) $o = [ordered]@{ file = $Path }; if ($null -ne $MaxAge) { $o.maxAgeMinutes = $MaxAge }; $o | ConvertTo-Json | ConvertFrom-Json }
        $script:FileError = { param($Settings) try { $null = Get-LoopSource -Now $script:FileNow -Settings $Settings -ClaudeSource $null -Invoke $script:FileCommand; 'no error' } catch { $_.Exception.Message } }
    }
    AfterAll { Remove-Item -LiteralPath $script:FileTmp -Recurse -Force -ErrorAction SilentlyContinue }
    It 'answers every case of the port as its fixtures say' {
        $phrase = @{ missing = 'loop: status file is missing'; invalid = 'loop: status file is not a schema 1 document' }
        foreach ($c in $script:FileCases.cases) {
            $max = $c.max_age_minutes
            $settings = & $script:FileSettings (Join-Path $script:StatusDir $c.file) $max
            $got = & $script:FileError $settings
            $want = switch ($c.result) {
                'ok' { 'no error' }
                'stale' { "loop: status file is older than $(if ($max) { $max } else { $script:FileCases.default_max_age_minutes }) minutes" }
                default { $phrase[$c.result] }
            }
            "$($c.file) $max -> $got" | Should -Be "$($c.file) $max -> $want"
        }
    }
    It 'returns the document whole, with the collector time, and runs no command' {
        $script:FileRan = 0
        $settings = & $script:FileSettings (Join-Path $script:StatusDir 'valid-more-keys.status.json') $null
        $s = Get-LoopSource -Now $script:FileNow -Settings $settings -ClaudeSource $script:LoopClaude -Invoke $script:FileCommand
        $s.ok | Should -Be $true
        $s.fetched_at | Should -Be '2026-12-09T12:00:00Z'
        $s.status.schema | Should -Be 1
        $s.status.guard.verdict | Should -Be 'open'
        $s.status.note | Should -Be 'keys the transport does not read'
        $script:FileRan | Should -Be 0
    }
    It 'prefers the file when the command is set too, and falls back to the command without a file' {
        $script:FileRan = 0
        $both = '{"command":["status-tool","collect"],"file":"' + ((Join-Path $script:StatusDir 'valid-minimal.status.json') -replace '\\', '\\') + '"}' | ConvertFrom-Json
        $s = Get-LoopSource -Now $script:FileNow -Settings $both -ClaudeSource $null -Invoke $script:FileCommand
        (ConvertTo-IsoUtc $s.status.computed_at) | Should -Be '2026-12-09T11:55:00Z'
        $script:FileRan | Should -Be 0
        # A stale file is an error even though the command would have worked: the file wins in failure too.
        $staleBoth = '{"command":["status-tool"],"file":"' + ((Join-Path $script:StatusDir 'limit-stale.status.json') -replace '\\', '\\') + '"}' | ConvertFrom-Json
        (& $script:FileError $staleBoth) | Should -Be 'loop: status file is older than 20 minutes'
        $script:FileRan | Should -Be 0
        $nullFile = '{"command":["status-tool"],"file":null}' | ConvertFrom-Json
        $s = Get-LoopSource -Now $script:FileNow -Settings $nullFile -ClaudeSource $null -Invoke $script:FileCommand
        $s.status.guard.verdict | Should -Be 'from-command'
        $script:FileRan | Should -Be 1
    }
    It 'accepts a document of exactly 256 KB and refuses one byte more, without parsing it' {
        $head = '{"schema":1,"computed_at":"2026-12-09T11:59:00Z","pad":"'
        foreach ($extra in 0, 1) {
            $path = Join-Path $script:FileTmp "size-$extra.json"
            $body = $head + ('x' * (262144 - $head.Length - 2 + $extra)) + '"}'
            [IO.File]::WriteAllText($path, $body)
            ([IO.FileInfo]$path).Length | Should -Be (262144 + $extra)
            $want = if ($extra) { 'loop: status file is too large' } else { 'no error' }
            (& $script:FileError (& $script:FileSettings $path $null)) | Should -Be $want
        }
        # Past the cap, even text that is not JSON gets the size answer.
        $junk = Join-Path $script:FileTmp 'junk.json'
        [IO.File]::WriteAllText($junk, ('x' * 300000))
        (& $script:FileError (& $script:FileSettings $junk $null)) | Should -Be 'loop: status file is too large'
    }
    It 'reads a file with a byte order mark' {
        $path = Join-Path $script:FileTmp 'bom.json'
        [IO.File]::WriteAllText($path, '{"schema":1,"computed_at":"2026-12-09T11:59:00Z"}', [Text.UTF8Encoding]::new($true))
        (& $script:FileError (& $script:FileSettings $path $null)) | Should -Be 'no error'
    }
    It 'refuses an empty file, a folder, an empty or relative path with fixed phrases' {
        $empty = Join-Path $script:FileTmp 'empty.json'
        [IO.File]::WriteAllText($empty, '')
        (& $script:FileError (& $script:FileSettings $empty $null)) | Should -Be 'loop: status file is not a schema 1 document'
        (& $script:FileError (& $script:FileSettings $script:FileTmp $null)) | Should -Be 'loop: status file could not be read'
        foreach ($bad in '', 'status.json', './status.json') {
            (& $script:FileError (& $script:FileSettings $bad $null)) | Should -Be 'loop: loopStatus.file in config.json is invalid; see the README'
        }
        (Get-ErrorText ([Exception]::new('loop: status file is missing')) 'loop') | Should -Be 'loop: status file is missing'
    }
    It 'uses 20 minutes for a missing, zero, negative or non-numeric maxAgeMinutes' {
        $stale = Join-Path $script:StatusDir 'limit-stale.status.json'
        foreach ($m in $null, 0, -5, 'soon') {
            (& $script:FileError (& $script:FileSettings $stale $m)) | Should -Be 'loop: status file is older than 20 minutes'
        }
        (& $script:FileError (& $script:FileSettings $stale 45)) | Should -Be 'no error'
    }
    It 'keeps the last good status when the file is refused' {
        $prev = [ordered]@{ ok = $true; fetched_at = '2026-12-09T11:00:00Z'; status = [ordered]@{ schema = 1; computed_at = '2026-12-09T10:59:00Z' } }
        $msg = & $script:FileError (& $script:FileSettings (Join-Path $script:StatusDir 'limit-stale.status.json') $null)
        $m = Merge-Source -Previous $prev -Result @{ ok = $false; error = (Get-ErrorText ([Exception]::new($msg)) 'loop') }
        $m.ok | Should -Be $false
        $m.status.computed_at | Should -Be '2026-12-09T10:59:00Z'
        $m.error | Should -Be 'loop: status file is older than 20 minutes'
    }
    It 'agrees with the schema on every fixture, as its name says' {
        $schema = Join-Path $script:StatusDir 'schema.json'
        foreach ($f in Get-ChildItem -LiteralPath $script:StatusDir -Filter '*.status.json') {
            $ok = Test-Json -Json (Get-Content -Raw -LiteralPath $f.FullName) -SchemaFile $schema -ErrorAction SilentlyContinue
            "$($f.Name) $ok" | Should -Be "$($f.Name) $(-not $f.Name.StartsWith('invalid-'))"
        }
    }
}

Describe 'Meter export' {
    BeforeAll {
        $script:PortsDir = (Resolve-Path "$PSScriptRoot/../../tests/fixtures/ports").Path
        $script:MeterDir = Join-Path $script:PortsDir 'meter-latest'
        $script:MeterSchema = Join-Path $script:MeterDir 'schema.json'
        $script:RunDir = Join-Path $script:PortsDir 'collector-run'
        $script:MeterTmp = Join-Path ([IO.Path]::GetTempPath()) ("meter-export-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:MeterTmp | Out-Null
        $script:MeterClaude = [ordered]@{
            ok = $true; fetched_at = '2026-11-20T18:44:35Z'
            windows = @(
                [ordered]@{ id = 'five_hour'; label = 'Session (5 h)'; used_pct = 5.0; resets_at = '2026-11-20T22:00:00Z'; period_seconds = 18000 }
                [ordered]@{ id = 'seven_day'; label = 'Week, all models'; used_pct = 76.53125; resets_at = '2026-11-23T17:00:00Z'; period_seconds = 604800 }
                [ordered]@{ id = 'seven_day_fable'; label = 'Week, Fable'; used_pct = 1.0000000001; resets_at = $null; period_seconds = 604800 }
                [ordered]@{ id = 'Not A Port Id'; label = 'x'; used_pct = 1; resets_at = $null })
        }
        $script:MeterCfg = { param($Dir) [ordered]@{ export = [ordered]@{ dir = $Dir } } | ConvertTo-Json | ConvertFrom-Json }
        $script:MeterRun = { param($Cfg, $Claude, $Cdir) Invoke-MeterExport -ConfigDir $Cdir -Config $Cfg -ClaudeSource $Claude -Now $script:Now }
        $script:NewCdir = { $d = Join-Path $script:MeterTmp ([guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $d | Out-Null; $d }
    }
    AfterAll { Remove-Item -LiteralPath $script:MeterTmp -Recurse -Force -ErrorAction SilentlyContinue }
    It 'writes the windows of the fresh reading, at full precision, in a folder it creates' {
        $cdir = & $script:NewCdir
        $dir = Join-Path $cdir 'a/b/export'
        & $script:MeterRun (& $script:MeterCfg $dir) $script:MeterClaude $cdir
        $path = Join-Path $dir 'meter-latest.json'
        $text = [IO.File]::ReadAllText($path)
        $text.EndsWith("`n") | Should -Be $true
        $text.TrimEnd("`n").Contains("`n") | Should -Be $false
        ($text[0] -eq [char]0xFEFF) | Should -Be $false
        $d = $text | ConvertFrom-Json
        $d.schema | Should -Be 1
        # ConvertFrom-Json reads a time as a DateTime: back to the text the file holds.
        (ConvertTo-IsoUtc $d.fetched_at) | Should -Be '2026-11-20T18:44:35Z'
        # Not the page's label or period: numbers the port names, and only windows whose id has the port's shape.
        @($d.windows).Count | Should -Be 3
        ($d.windows[0].PSObject.Properties.Name -join ',') | Should -Be 'id,used_pct,resets_at'
        $d.windows[0].id | Should -Be 'five_hour'
        $d.windows[0].used_pct | Should -Be 5
        (ConvertTo-IsoUtc $d.windows[0].resets_at) | Should -Be '2026-11-20T22:00:00Z'
        $d.windows[1].id | Should -Be 'seven_day'
        $d.windows[1].used_pct | Should -Be 76.53125
        (ConvertTo-IsoUtc $d.windows[1].resets_at) | Should -Be '2026-11-23T17:00:00Z'
        $d.windows[2].id | Should -Be 'seven_day_fable'
        $d.windows[2].used_pct | Should -Be 1.0000000001
        $null -eq $d.windows[2].resets_at | Should -Be $true
        (Test-Json -Json $text -SchemaFile $script:MeterSchema -ErrorAction SilentlyContinue) | Should -Be $true
        (Test-Path (Join-Path $cdir 'error.log')) | Should -Be $false
    }
    It 'passes the weekly values the loop command gets today' {
        $cdir = & $script:NewCdir
        & $script:MeterRun (& $script:MeterCfg (Join-Path $cdir 'out')) $script:MeterClaude $cdir
        $d = Get-Content -Raw (Join-Path $cdir 'out/meter-latest.json') | ConvertFrom-Json
        $week = @($d.windows) | Where-Object id -eq 'seven_day'
        $run = { param($Command, $TimeoutSeconds) $script:MeterSeen = $Command -join ' '; @{ ExitCode = 0; Output = '{"schema":1}' } }
        $null = Get-LoopSource -Now $script:Now -Settings ('{"command":["t"]}' | ConvertFrom-Json) -ClaudeSource $script:MeterClaude -Invoke $run
        $script:MeterSeen | Should -Be "t --week-used $($week.used_pct) --week-at $(ConvertTo-IsoUtc $d.fetched_at) --week-resets $(ConvertTo-IsoUtc $week.resets_at)"
    }
    It 'replaces the file by rename and leaves no temp file or part of one' {
        $cdir = & $script:NewCdir
        $dir = Join-Path $cdir 'out'
        & $script:MeterRun (& $script:MeterCfg $dir) $script:MeterClaude $cdir
        $newer = [ordered]@{ ok = $true; fetched_at = '2026-11-20T18:49:35Z'; windows = @([ordered]@{ id = 'seven_day'; used_pct = 77.0; resets_at = '2026-11-23T17:00:00Z' }) }
        & $script:MeterRun (& $script:MeterCfg $dir) $newer $cdir
        @(Get-ChildItem -LiteralPath $dir -Force).Name -join ',' | Should -Be 'collector-run.json,meter-latest.json'
        $d = Get-Content -Raw (Join-Path $dir 'meter-latest.json') | ConvertFrom-Json
        (ConvertTo-IsoUtc $d.fetched_at) | Should -Be '2026-11-20T18:49:35Z'
        @($d.windows).Count | Should -Be 1
        $d.windows[0].used_pct | Should -Be 77
    }
    It 'writes a one-window reading as an array' {
        $cdir = & $script:NewCdir
        $one = [ordered]@{ ok = $true; fetched_at = '2026-11-20T18:49:35Z'; windows = @([ordered]@{ id = 'seven_day'; used_pct = 77.0; resets_at = '2026-11-23T17:00:00Z' }) }
        & $script:MeterRun (& $script:MeterCfg (Join-Path $cdir 'o')) $one $cdir
        $text = [IO.File]::ReadAllText((Join-Path $cdir 'o/meter-latest.json'))
        $text.StartsWith('{"schema":1,"fetched_at":"2026-11-20T18:49:35Z","windows":[{"id":"seven_day","used_pct":77', [StringComparison]::Ordinal) | Should -Be $true
        $text.EndsWith(',"resets_at":"2026-11-23T17:00:00Z"}]}' + "`n", [StringComparison]::Ordinal) | Should -Be $true
    }
    It 'writes nothing for a failed or time-less reading, and keeps the file it has' {
        $cdir = & $script:NewCdir
        $dir = Join-Path $cdir 'out'
        $failed = [ordered]@{ ok = $false; error = 'claude: HTTP 401'; fetched_at = '2026-11-20T18:00:00Z'; windows = $script:MeterClaude.windows }
        & $script:MeterRun (& $script:MeterCfg $dir) $failed $cdir
        # No meter file, but the run record: the collector ran, it just had no reading.
        @(Get-ChildItem -LiteralPath $dir -Force).Name -join ',' | Should -Be 'collector-run.json'
        & $script:MeterRun (& $script:MeterCfg $dir) $script:MeterClaude $cdir
        $before = [IO.File]::ReadAllText((Join-Path $dir 'meter-latest.json'))
        foreach ($c in $failed, $null, [ordered]@{ ok = $true; windows = $script:MeterClaude.windows }) { & $script:MeterRun (& $script:MeterCfg $dir) $c $cdir }
        [IO.File]::ReadAllText((Join-Path $dir 'meter-latest.json')) | Should -Be $before
        (Test-Path (Join-Path $cdir 'error.log')) | Should -Be $false
    }
    It 'does nothing when export is not set' {
        $cdir = & $script:NewCdir
        & $script:MeterRun ('{"gistId":"x"}' | ConvertFrom-Json) $script:MeterClaude $cdir
        @(Get-ChildItem -LiteralPath $cdir -Force).Count | Should -Be 0
    }
    It 'logs one fixed line for a dir that is not an absolute path, and does not throw' {
        foreach ($bad in '', 'relative/out', './out', 7) {
            $cdir = & $script:NewCdir
            & $script:MeterRun (& $script:MeterCfg $bad) $script:MeterClaude $cdir
            @(Get-Content -LiteralPath (Join-Path $cdir 'error.log')) -join '|' | Should -Be '2026-10-02T12:00:00Z export: export.dir in config.json is invalid; see the README'
        }
        $cdir = & $script:NewCdir
        & $script:MeterRun ('{"export":{}}' | ConvertFrom-Json) $script:MeterClaude $cdir
        @(Get-Content -LiteralPath (Join-Path $cdir 'error.log')).Count | Should -Be 1
    }
    It 'logs one line with the exception type when it cannot write, and never fails the run' {
        $cdir = & $script:NewCdir
        # A file where the folder should be; then a folder where the file should be (the rename fails).
        $blocker = Join-Path $cdir 'blocker'
        Set-Content -LiteralPath $blocker -Value 'x'
        & $script:MeterRun (& $script:MeterCfg (Join-Path $blocker 'sub')) $script:MeterClaude $cdir
        $dir = Join-Path $cdir 'out'
        New-Item -ItemType Directory -Path (Join-Path $dir 'meter-latest.json') | Out-Null
        & $script:MeterRun (& $script:MeterCfg $dir) $script:MeterClaude $cdir
        $lines = @(Get-Content -LiteralPath (Join-Path $cdir 'error.log'))
        $lines.Count | Should -Be 2
        foreach ($l in $lines) { ($l -match '^2026-10-02T12:00:00Z export: could not write (collector-run|meter-latest)\.json \(\w+\)$') | Should -Be $true }
        # The first folder could not take the run record, so the meter file was not tried there; the second took the
        # run record, and the failed rename of the meter file took its temp file with it.
        $lines[0] | Should -Match 'collector-run\.json'
        $lines[1] | Should -Match 'meter-latest\.json'
        @(Get-ChildItem -LiteralPath $dir -Force).Name | Sort-Object | Join-String -Separator ',' | Should -Be 'collector-run.json,meter-latest.json'
    }
    It 'agrees with the schema on every fixture, as its name says' {
        foreach ($f in Get-ChildItem -LiteralPath $script:MeterDir -Filter '*.json' | Where-Object Name -ne 'schema.json') {
            $ok = Test-Json -Json (Get-Content -Raw -LiteralPath $f.FullName) -SchemaFile $script:MeterSchema -ErrorAction SilentlyContinue
            "$($f.Name) $ok" | Should -Be "$($f.Name) $($f.Name.StartsWith('valid-'))"
        }
    }
    It 'names no other system in the port files' {
        $docs = (Resolve-Path (Join-Path $script:PortsDir '../../../docs/ports')).Path
        $files = @(Join-Path $docs 'meter-latest.md'; Join-Path $docs 'loop-status-file.md'; Join-Path $docs 'collector-run.md')
        $files += (Get-ChildItem -LiteralPath (Join-Path $script:PortsDir 'meter-latest'), (Join-Path $script:PortsDir 'loop-status-file'), (Join-Path $script:PortsDir 'collector-run') -File).FullName
        foreach ($f in $files) {
            $hit = Select-String -LiteralPath $f -Pattern 'skills-evals|loop_status|self-improvement|forecast' -SimpleMatch:$false -Quiet
            "$(Split-Path $f -Leaf) $hit" | Should -Be "$(Split-Path $f -Leaf) False"
        }
    }
    It 'writes the run record on every run, with or without a reading, in the port shape' {
        $cdir = & $script:NewCdir
        $dir = Join-Path $cdir 'out'
        $schema = Join-Path $script:RunDir 'schema.json'
        $failed = [ordered]@{ ok = $false; error = 'claude: HTTP 429' }
        foreach ($claude in $failed, $null, $script:MeterClaude) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
            & $script:MeterRun (& $script:MeterCfg $dir) $claude $cdir
            $text = [IO.File]::ReadAllText((Join-Path $dir 'collector-run.json'))
            $text | Should -Be ('{"schema":1,"ran_at":"2026-10-02T12:00:00Z"}' + "`n")
            (Test-Json -Json $text -SchemaFile $schema -ErrorAction SilentlyContinue) | Should -Be $true
            ($text[0] -eq [char]0xFEFF) | Should -Be $false
        }
        (Test-Path (Join-Path $cdir 'error.log')) | Should -Be $false
    }
    It 'moves the run record on while the meter file stands still, as during a Retry-After hold' {
        $cdir = & $script:NewCdir
        $dir = Join-Path $cdir 'out'
        $cfg = & $script:MeterCfg $dir
        Invoke-MeterExport -ConfigDir $cdir -Config $cfg -ClaudeSource $script:MeterClaude -Now ([datetimeoffset]'2026-12-10T13:35:00Z')
        $meter = [IO.File]::ReadAllText((Join-Path $dir 'meter-latest.json'))
        foreach ($t in '2026-12-10T13:40:00Z', '2026-12-10T13:45:00Z') {
            Invoke-MeterExport -ConfigDir $cdir -Config $cfg -ClaudeSource ([ordered]@{ ok = $false; error = 'claude: HTTP 429' }) -Now ([datetimeoffset]$t)
            [IO.File]::ReadAllText((Join-Path $dir 'collector-run.json')) | Should -Be ('{"schema":1,"ran_at":"' + $t + '"}' + "`n")
            [IO.File]::ReadAllText((Join-Path $dir 'meter-latest.json')) | Should -Be $meter
        }
        @(Get-ChildItem -LiteralPath $dir -Force).Name -join ',' | Should -Be 'collector-run.json,meter-latest.json'
        (Test-Path (Join-Path $cdir 'error.log')) | Should -Be $false
    }
    It 'agrees with the run record schema on every fixture, as its name says' {
        foreach ($f in Get-ChildItem -LiteralPath $script:RunDir -Filter '*.json' | Where-Object Name -ne 'schema.json') {
            $ok = Test-Json -Json (Get-Content -Raw -LiteralPath $f.FullName) -SchemaFile (Join-Path $script:RunDir 'schema.json') -ErrorAction SilentlyContinue
            "$($f.Name) $ok" | Should -Be "$($f.Name) $($f.Name.StartsWith('valid-'))"
        }
    }
    It 'writes the run record inside a collector run even when the Claude reading failed' {
        $home2 = Join-Path $script:MeterTmp ("run-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path "$home2/cfg" | Out-Null
        $mod = (Resolve-Path "$PSScriptRoot/../AiUsage.psm1").Path
        $fake = ([ordered]@{ ok = $false; error = 'claude: HTTP 429' } | ConvertTo-Json -Compress)
        Set-Content -LiteralPath "$home2/cfg/config.json" -Value ('{"gistId":"x","export":{"dir":"' + "$home2/export" + '"}}')
        $env:HOME = $home2
        $cmd = "Import-Module '$mod'; `$fake = '$fake' | ConvertFrom-Json -AsHashtable; & (Get-Module AiUsage) { param(`$f) Set-Item Function:\Get-ClaudeSource { `$f }.GetNewClosure() } `$fake; Invoke-AiUsageCollect -ConfigDir '$home2/cfg' -NoPublish"
        $null = pwsh -NoProfile -Command $cmd
        (Test-Path "$home2/export/meter-latest.json") | Should -Be $false
        $d = Get-Content -Raw "$home2/export/collector-run.json" | ConvertFrom-Json
        $d.schema | Should -Be 1
        # The time of a run that has just happened, give or take the clock.
        $age = ([datetimeoffset]::UtcNow - [datetimeoffset]$d.ran_at).TotalMinutes
        $age | Should -BeLessThan 5
        $age | Should -BeGreaterThan -1
    }
    It 'runs inside a collector run: the file appears with a fresh reading, and only when export is set' {
        $home2 = Join-Path $script:MeterTmp ("run-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path "$home2/cfg" | Out-Null
        $mod = (Resolve-Path "$PSScriptRoot/../AiUsage.psm1").Path
        $fake = $script:MeterClaude | ConvertTo-Json -Depth 5 -Compress
        $run = {
            param($Extra)
            Set-Content -LiteralPath "$home2/cfg/config.json" -Value ('{"gistId":"x"' + $Extra + '}')
            $env:HOME = $home2
            # The Claude fetch is replaced inside the module so the run needs no login; everything else fails as it does without one.
            $cmd = "Import-Module '$mod'; `$fake = '$fake' | ConvertFrom-Json -AsHashtable; & (Get-Module AiUsage) { param(`$f) Set-Item Function:\Get-ClaudeSource { `$f }.GetNewClosure() } `$fake; Invoke-AiUsageCollect -ConfigDir '$home2/cfg' -NoPublish"
            $json = pwsh -NoProfile -Command $cmd
            ($json -join '') | ConvertFrom-Json
        }
        $without = & $run ''
        $without.sources.claude.ok | Should -Be $true
        (Test-Path -LiteralPath "$home2/export") | Should -Be $false
        $with = & $run (',"export":{"dir":"' + "$home2/export" + '"}')
        $with.sources.claude.ok | Should -Be $true
        $d = Get-Content -Raw "$home2/export/meter-latest.json" | ConvertFrom-Json
        (ConvertTo-IsoUtc $d.fetched_at) | Should -Be '2026-11-20T18:44:35Z'
        @($d.windows).Count | Should -Be 3
    }
}

Describe 'Claude login renewal' {
    BeforeAll {
        $script:RenewDir = Join-Path ([IO.Path]::GetTempPath()) ("renew-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:RenewDir | Out-Null
        $script:RenewOn = '{"claudeRenew":true}' | ConvertFrom-Json
        $script:Expired = '{"claudeAiOauth":{"accessToken":"A","expiresAt":' + $script:Now.AddHours(-1).ToUnixTimeMilliseconds() + '}}'
        $script:Fresh = '{"claudeAiOauth":{"accessToken":"B","expiresAt":' + $script:Now.AddHours(8).ToUnixTimeMilliseconds() + '}}'
        $script:Renewals = 0
        $script:Renew = { $script:Renewals++; 0 }
        function Invoke-Renewal($Config, $Wsl, $All, $At = $script:Now, $With = $script:Renew) {
            Update-ClaudeLogin -ConfigDir $script:RenewDir -Config $Config -Now $At -ReadWsl { $Wsl }.GetNewClosure() -ReadAll { $All }.GetNewClosure() -Renew $With
        }
    }

    It 'does nothing unless turned on, WSL has a login and every login has expired' {
        Invoke-Renewal ('{}' | ConvertFrom-Json) $script:Expired @($script:Expired)
        Invoke-Renewal $script:RenewOn $null @($script:Expired)
        Invoke-Renewal $script:RenewOn $script:Expired @($script:Fresh, $script:Expired)
        $script:Renewals | Should -Be 0
    }

    It 'renews an expired login, then waits an hour before trying again' {
        Invoke-Renewal $script:RenewOn $script:Expired @($script:Expired)
        Invoke-Renewal $script:RenewOn $script:Expired @($script:Expired) $script:Now.AddMinutes(59)
        $script:Renewals | Should -Be 1
        Invoke-Renewal $script:RenewOn $script:Expired @($script:Expired) $script:Now.AddMinutes(60)
        $script:Renewals | Should -Be 2
    }

    It 'logs only the exit code of a failed try' {
        Invoke-Renewal $script:RenewOn $script:Expired @($script:Expired) $script:Now.AddHours(3) { 124 }
        $log = Get-Content -Raw (Join-Path $script:RenewDir 'error.log')
        ($log.Trim() -replace '^\S+ ', '') | Should -Be 'claude login renewal failed (exit 124)'
        Remove-Item -Recurse -Force -LiteralPath $script:RenewDir
    }
}

Describe 'Claude Duet credit source' {
    BeforeAll {
        $script:DuetDir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:DuetDir
        '{"as_of":"2026-12-02T00:00:00Z","week_end":"2026-12-07T17:00:00Z","hide_after":"2027-01-01T05:00:00Z","spent_usd":120.5,"weekly_usd":500,"complete":true}' |
            Set-Content (Join-Path $script:DuetDir 'duet-credit.json')
        $script:DuetOn = '{"timeline":{"duetCredit":{}}}' | ConvertFrom-Json
    }
    It 'publishes what the timeline left while its week runs and it is turned on' {
        $s = Get-DuetSource $script:DuetDir $script:DuetOn ([datetimeoffset]'2026-12-02T00:05:00Z')
        $s.spent_usd | Should -Be 120.5
        $s.week_end | Should -Be '2026-12-07T17:00:00Z'
        (Get-DuetSource $script:DuetDir $script:DuetOn ([datetimeoffset]'2026-12-07T17:00:00Z')) | Should -Be $null
        (Get-DuetSource $script:DuetDir ('{"timeline":{}}' | ConvertFrom-Json) ([datetimeoffset]'2026-12-02T00:05:00Z')) | Should -Be $null
        (Get-DuetSource $script:DuetDir $script:DuetOn ([datetimeoffset]'2027-01-01T05:00:00Z')) | Should -Be $null
        # An older file has no calibration.
        $s.ratio | Should -Be $null
        $s.calibrated_usd | Should -Be $null
    }
    It 'passes on the calibration by Duet''s own figure and when the week runs out at its pace' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $dir
        '{"as_of":"2026-12-02T00:00:00Z","week_end":"2026-12-07T17:00:00Z","hide_after":"2027-01-01T05:00:00Z","spent_usd":200,"weekly_usd":500,"complete":true,"ratio":1.25,"ratio_at":"2026-12-01T11:30:00Z","calibrated_usd":250,"official_usd":250,"official_at":"2026-12-01T11:30:00Z","projected_usd":1750,"runs_out_at":"2026-12-02T17:00:00Z"}' |
            Set-Content (Join-Path $dir 'duet-credit.json')
        $s = Get-DuetSource $dir $script:DuetOn ([datetimeoffset]'2026-12-02T00:05:00Z')
        $s.ratio | Should -Be 1.25
        $s.calibrated_usd | Should -Be 250
        $s.official_usd | Should -Be 250
        $s.official_at | Should -Be '2026-12-01T11:30:00Z'
        $s.projected_usd | Should -Be 1750
        $s.runs_out_at | Should -Be '2026-12-02T17:00:00Z'
    }
}

Describe 'Claude usage rate limit' {
    It 'waits out a 429 until the time it gave, without calling again' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')); $null = New-Item -ItemType Directory -Path $dir
        $hold = Join-Path $dir 'claude-retry-after.txt'
        $now = [datetimeoffset]'2026-12-05T16:06:00Z'
        (Get-ClaudeRetryAfter $hold $now) | Should -Be $null
        '2026-12-05T16:24:00Z' | Set-Content $hold
        (Get-ClaudeRetryAfter $hold $now) | Should -Be ([datetimeoffset]'2026-12-05T16:24:00Z')
        (Get-ClaudeRetryAfter $hold ([datetimeoffset]'2026-12-05T16:24:00Z')) | Should -Be $null
        'not a time' | Set-Content $hold
        (Get-ClaudeRetryAfter $hold $now) | Should -Be $null
        '2026-12-05T16:24:00Z' | Set-Content $hold
        $err = try { & (Get-Module AiUsage) { param($n, $d) Get-ClaudeSource $n $d } $now $dir; $null } catch { $_.Exception.Message }
        $err | Should -Be 'Claude usage rate-limited until 2026-12-05T16:24:00Z'
    }
    It 'takes the wait from Retry-After, ten minutes without one, between a minute and an hour' {
        $r = [Net.Http.HttpResponseMessage]::new(429)
        & (Get-Module AiUsage) { param($x) Get-RetryAfterSeconds $x } $r | Should -Be 600
        $r.Headers.RetryAfter = [Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(1108))
        & (Get-Module AiUsage) { param($x) Get-RetryAfterSeconds $x } $r | Should -Be 1108
        $r.Headers.RetryAfter = [Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(9000))
        & (Get-Module AiUsage) { param($x) Get-RetryAfterSeconds $x } $r | Should -Be 3600
        $r.Headers.RetryAfter = [Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(5))
        & (Get-Module AiUsage) { param($x) Get-RetryAfterSeconds $x } $r | Should -Be 60
    }
}

Describe 'Platform history' {
    It 'keeps every day the API ever gave, replacing only the days a new answer covers' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory $dir
        $row = { param($date, $usd) [ordered]@{ date = $date; model = 'example-model'; usd = $usd } }
        $null = Add-PlatformHistory -ConfigDir $dir -Source ([ordered]@{ ok = $true; usage = @(); costs = @((& $row '2026-08-01' 1), (& $row '2026-09-01' 2)) })
        $r = Add-PlatformHistory -ConfigDir $dir -Source ([ordered]@{ ok = $true; usage = @(); costs = @((& $row '2026-09-01' 3), (& $row '2026-10-01' 4)) })
        (@($r.costs | ForEach-Object { "$($_.date)=$($_.usd)" }) -join ',') | Should -Be '2026-08-01=1,2026-09-01=3,2026-10-01=4'
        $failed = Add-PlatformHistory -ConfigDir $dir -Source @{ ok = $false; error = 'x' }
        $failed.ok | Should -Be $false
        Set-Content (Join-Path $dir 'platform-history.json') 'not json'
        $r = Add-PlatformHistory -ConfigDir $dir -Source ([ordered]@{ ok = $true; usage = @(); costs = @((& $row '2026-10-02' 5)) }) 3>$null
        @($r.costs).Count | Should -Be 1
        (Get-Content -Raw (Join-Path $dir 'platform-history.json')).Trim() | Should -Be 'not json'
    }
}

Describe 'Add-RunTiming' {
    It 'appends one JSON line with ts, seconds and timeline_seconds' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $dir | Out-Null
        Add-RunTiming -ConfigDir $dir -Now ([datetimeoffset]'2026-12-08T12:00:00Z') -Seconds 12.34 -TimelineSeconds 5.06
        Add-RunTiming -ConfigDir $dir -Now ([datetimeoffset]'2026-12-08T12:05:00Z') -Seconds 3 -TimelineSeconds 0
        $lines = @([IO.File]::ReadAllLines((Join-Path $dir 'run-times.jsonl')))
        $lines.Count | Should -Be 2
        $keys = (($lines[0] | ConvertFrom-Json).PSObject.Properties.Name) -join ','
        $keys | Should -Be 'ts,seconds,timeline_seconds'
        $lines[0].StartsWith('{"ts":"2026-12-08T12:00:00Z","seconds":12.3,"timeline_seconds":5.1') | Should -Be $true
        $second = $lines[1] | ConvertFrom-Json
        [double]$second.seconds | Should -Be 3
        [double]$second.timeline_seconds | Should -Be 0
        Remove-Item -Recurse -Force $dir
    }
    It 'keeps only the last MaxLines lines' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($i in 1..7) { Add-RunTiming -ConfigDir $dir -Now ([datetimeoffset]'2026-12-08T12:00:00Z') -Seconds $i -TimelineSeconds 0 -MaxLines 5 }
        $lines = @([IO.File]::ReadAllLines((Join-Path $dir 'run-times.jsonl')))
        $lines.Count | Should -Be 5
        [double]($lines[0] | ConvertFrom-Json).seconds | Should -Be 3
        [double]($lines[4] | ConvertFrom-Json).seconds | Should -Be 7
        Test-Path (Join-Path $dir 'run-times.jsonl.tmp') | Should -Be $false
        Remove-Item -Recurse -Force $dir
    }
    It 'never throws when the file cannot be written, and says so in error.log' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $dir | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $dir 'run-times.jsonl') | Out-Null
        $threw = $false
        try { Add-RunTiming -ConfigDir $dir -Now ([datetimeoffset]'2026-12-08T12:00:00Z') -Seconds 1 -TimelineSeconds 0 } catch { $threw = $true }
        $threw | Should -Be $false
        (Get-Content -Raw (Join-Path $dir 'error.log')).Contains('run times') | Should -Be $true
        Remove-Item -Recurse -Force $dir
    }
}

Describe 'Collector self-update' {
    BeforeAll {
        # Every remote is a bare repository in a temp folder, reached by a file:// URL: nothing here touches the network.
        $script:SuGit = { param([string]$Dir, [string[]]$GitArgs) $o = git -C $Dir -c user.email=test@example.com -c user.name=test -c commit.gpgsign=false -c core.autocrlf=false @GitArgs 2>&1; if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs[0]) failed: $o" }; $o }
        $script:SuHead = { param([string]$Dir) ((& $script:SuGit $Dir 'rev-parse', 'HEAD') -join '').Trim() }
        # A commit on the remote, made through a second clone ("work") so the checkout under test has to fetch it.
        $script:SuAdvance = {
            param($S, [string]$Text)
            [IO.File]::WriteAllText((Join-Path $S.Work 'file.txt'), $Text)
            & $script:SuGit $S.Work 'commit', '-q', '-am', $Text | Out-Null
            & $script:SuGit $S.Work 'push', '-q', 'origin', 'main' | Out-Null
        }
        $script:SuMake = {
            $root = Join-Path ([IO.Path]::GetTempPath()) ('selfupdate-' + [guid]::NewGuid().ToString('N'))
            $s = @{ Root = $root; Remote = (Join-Path $root 'remote.git'); Work = (Join-Path $root 'work'); Checkout = (Join-Path $root 'checkout'); Config = (Join-Path $root 'cfg') }
            New-Item -ItemType Directory -Path $s.Work, $s.Config | Out-Null
            git init -q --bare -b main $s.Remote
            $url = [uri]::new($s.Remote).AbsoluteUri
            git init -q -b main $s.Work
            [IO.File]::WriteAllText((Join-Path $s.Work 'file.txt'), "one`n")
            & $script:SuGit $s.Work 'add', '-A' | Out-Null
            & $script:SuGit $s.Work 'commit', '-q', '-m', 'one' | Out-Null
            & $script:SuGit $s.Work 'remote', 'add', 'origin', $url | Out-Null
            & $script:SuGit $s.Work 'push', '-q', 'origin', 'main' | Out-Null
            git clone -q -c core.autocrlf=false $url $s.Checkout 2>$null
            $s
        }
        $script:SuCase = { param($Body) $s = & $script:SuMake; try { & $Body $s } finally { Remove-Item -LiteralPath $s.Root -Recurse -Force -ErrorAction SilentlyContinue } }
        # A whole collector run in a child pwsh with an empty HOME (no logins or keys, so every source fails before any
        # network call), pointed at the scratch checkout. Returns the child's exit code and the run's last run-times line.
        $script:SuRun = {
            param($S, [string]$Extra)
            Set-Content -LiteralPath (Join-Path $S.Config 'config.json') -Value ('{"gistId":"x","somethingNew":1' + $Extra + '}')
            $home2 = Join-Path $S.Root 'home'
            New-Item -ItemType Directory -Force -Path $home2 | Out-Null
            $mod = (Resolve-Path "$PSScriptRoot/../AiUsage.psm1").Path
            $saved = $env:HOME
            try {
                $env:HOME = $home2
                $null = pwsh -NoProfile -Command "Import-Module '$mod'; Invoke-AiUsageCollect -ConfigDir '$($S.Config)' -NoPublish -RepoDir '$($S.Checkout)' | Out-Null"
                $code = $LASTEXITCODE
            }
            finally { $env:HOME = $saved }
            $times = Join-Path $S.Config 'run-times.jsonl'
            $line = if (Test-Path -LiteralPath $times) { @([IO.File]::ReadAllLines($times))[-1] | ConvertFrom-Json } else { $null }
            @{ Code = $code; Line = $line; Said = $(if ($null -ne $line -and $line.PSObject.Properties.Name -contains 'self_update') { $line.self_update } else { '' }) }
        }
    }
    It 'does nothing without the key, and with a value that is not true' {
        & $script:SuCase {
            param($s)
            & $script:SuAdvance $s "two`n"
            $before = & $script:SuHead $s.Checkout
            foreach ($extra in @('', ',"selfUpdate":false', ',"selfUpdate":"true"', ',"selfUpdate":1')) {
                $r = & $script:SuRun $s $extra
                "$extra $($r.Code)" | Should -Be "$extra 0"
                "$extra [$($r.Said)]" | Should -Be "$extra []"
                (& $script:SuHead $s.Checkout) | Should -Be $before
            }
            Test-Path -LiteralPath (Join-Path $s.Config 'self-update.json') | Should -Be $false
        }
    }
    It 'says it is up to date when the checkout already holds origin/main' {
        & $script:SuCase {
            param($s)
            $before = & $script:SuHead $s.Checkout
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'up to date'
            (& $script:SuHead $s.Checkout) | Should -Be $before
            Test-Path -LiteralPath (Join-Path $s.Config 'self-update.json') | Should -Be $true
        }
    }
    It 'fast-forwards a clean checkout on main that is behind' {
        & $script:SuCase {
            param($s)
            $old = & $script:SuHead $s.Checkout
            & $script:SuAdvance $s "two`n"
            & $script:SuAdvance $s "three`n"
            $new = & $script:SuHead $s.Work
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be "updated $($old.Substring(0, 7))..$($new.Substring(0, 7))"
            (& $script:SuHead $s.Checkout) | Should -Be $new
            [IO.File]::ReadAllText((Join-Path $s.Checkout 'file.txt')) | Should -Be "three`n"
            (& $script:SuGit $s.Checkout 'status', '--porcelain') -join '' | Should -Be ''
        }
    }
    It 'leaves a checkout on another branch alone' {
        & $script:SuCase {
            param($s)
            & $script:SuGit $s.Checkout 'checkout', '-q', '-b', 'topic' | Out-Null
            & $script:SuAdvance $s "two`n"
            $before = & $script:SuHead $s.Checkout
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'left alone: not on branch main'
            (& $script:SuHead $s.Checkout) | Should -Be $before
            ((& $script:SuGit $s.Checkout 'symbolic-ref', '--short', 'HEAD') -join '') | Should -Be 'topic'
        }
    }
    It 'leaves a checkout with an edited tracked file alone, edit and all' {
        & $script:SuCase {
            param($s)
            & $script:SuAdvance $s "two`n"
            [IO.File]::WriteAllText((Join-Path $s.Checkout 'file.txt'), "mine`n")
            $before = & $script:SuHead $s.Checkout
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'left alone: local changes'
            (& $script:SuHead $s.Checkout) | Should -Be $before
            [IO.File]::ReadAllText((Join-Path $s.Checkout 'file.txt')) | Should -Be "mine`n"
        }
    }
    It 'leaves a diverged checkout alone' {
        & $script:SuCase {
            param($s)
            [IO.File]::WriteAllText((Join-Path $s.Checkout 'local.txt'), "local`n")
            & $script:SuGit $s.Checkout 'add', 'local.txt' | Out-Null
            & $script:SuGit $s.Checkout 'commit', '-q', '-m', 'local' | Out-Null
            & $script:SuAdvance $s "two`n"
            $before = & $script:SuHead $s.Checkout
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'left alone: diverged from origin/main'
            (& $script:SuHead $s.Checkout) | Should -Be $before
        }
    }
    It 'leaves a checkout with commits of its own on top of origin/main alone' {
        & $script:SuCase {
            param($s)
            [IO.File]::WriteAllText((Join-Path $s.Checkout 'local.txt'), "local`n")
            & $script:SuGit $s.Checkout 'add', 'local.txt' | Out-Null
            & $script:SuGit $s.Checkout 'commit', '-q', '-m', 'local' | Out-Null
            $before = & $script:SuHead $s.Checkout
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'left alone: local commits not on origin/main'
            (& $script:SuHead $s.Checkout) | Should -Be $before
        }
    }
    It 'leaves the checkout alone when the remote cannot be reached, and the run still succeeds' {
        & $script:SuCase {
            param($s)
            $before = & $script:SuHead $s.Checkout
            Remove-Item -LiteralPath $s.Remote -Recurse -Force
            $r = & $script:SuRun $s ',"selfUpdate":true'
            $r.Code | Should -Be 0
            $r.Said | Should -Be 'left alone: fetch failed (offline or remote unreachable)'
            (& $script:SuHead $s.Checkout) | Should -Be $before
        }
    }
    It 'leaves a folder that is not a git checkout alone' {
        & $script:SuCase {
            param($s)
            $plain = Join-Path $s.Root 'plain'
            New-Item -ItemType Directory -Path $plain | Out-Null
            $config = '{"selfUpdate":true}' | ConvertFrom-Json
            Invoke-CollectorSelfUpdate -ConfigDir $s.Config -Config $config -Now ([datetimeoffset]'2026-12-09T12:00:00Z') -RepoDir $plain | Should -Be 'left alone: not a git checkout'
        }
    }
    It 'tries at most once in 15 minutes, by the time stored in the config folder' {
        & $script:SuCase {
            param($s)
            $config = '{"selfUpdate":true}' | ConvertFrom-Json
            $t0 = [datetimeoffset]'2026-12-09T12:00:00Z'
            $try = { param($At) Invoke-CollectorSelfUpdate -ConfigDir $s.Config -Config $config -Now $At -RepoDir $s.Checkout }
            (& $try $t0) | Should -Be 'up to date'
            ConvertTo-IsoUtc (Get-Content -Raw (Join-Path $s.Config 'self-update.json') | ConvertFrom-Json).last_attempt | Should -Be '2026-12-09T12:00:00Z'
            & $script:SuAdvance $s "two`n"
            $before = & $script:SuHead $s.Checkout
            $early = & $try $t0.AddMinutes(14).AddSeconds(59)
            $null -eq $early | Should -Be $true
            (& $script:SuHead $s.Checkout) | Should -Be $before
            ConvertTo-IsoUtc (Get-Content -Raw (Join-Path $s.Config 'self-update.json') | ConvertFrom-Json).last_attempt | Should -Be '2026-12-09T12:00:00Z'
            (& $try $t0.AddMinutes(15)) -like 'updated *' | Should -Be $true
            (& $script:SuHead $s.Checkout) | Should -Be (& $script:SuHead $s.Work)
            # A stored time in the future (the clock moved back) does not hold the next try off.
            (& $try $t0) | Should -Be 'up to date'
        }
    }
    It 'gives up and leaves the checkout alone when its time is spent' {
        & $script:SuCase {
            param($s)
            & $script:SuAdvance $s "two`n"
            $before = & $script:SuHead $s.Checkout
            $config = '{"selfUpdate":true}' | ConvertFrom-Json
            $said = Invoke-CollectorSelfUpdate -ConfigDir $s.Config -Config $config -Now ([datetimeoffset]'2026-12-09T12:00:00Z') -RepoDir $s.Checkout -TimeoutSeconds 0
            $said | Should -Be 'left alone: timed out after 0 seconds'
            (& $script:SuHead $s.Checkout) | Should -Be $before
        }
    }
    It 'puts the self-update result in the run-times line only when it tried' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Add-RunTiming -ConfigDir $dir -Now ([datetimeoffset]'2026-12-09T12:00:00Z') -Seconds 2 -TimelineSeconds 0 -SelfUpdate 'up to date'
            $line = @([IO.File]::ReadAllLines((Join-Path $dir 'run-times.jsonl')))[0]
            $entry = $line | ConvertFrom-Json
            ($entry.PSObject.Properties.Name -join ',') | Should -Be 'ts,seconds,timeline_seconds,self_update'
            $entry.self_update | Should -Be 'up to date'
        }
        finally { Remove-Item -Recurse -Force $dir }
    }
}
