# Usage: scoop provenance <app> [options] | scoop provenance status [--json]
# Summary: Check which GitHub repo built the files an installed app was downloaded from
# Help: Looks up GitHub (Sigstore) attestations for the files in an installed app's manifest and
# reports, per file, whether the repo named in the download URL built it.
#
# Options:
#   -g, --global       Check an app installed globally
#   -a, --all          Check every architecture in the manifest, not only the installed one
#       --json         Print the receipt as JSON instead of text
#       --no-receipt   Do not write provenance.json
#       --policy <p>   Override the 'provenance' config value (off|warn|enforce)
#       --verifier <v> Choose the signature check: auto (default), sigstore-shell-cli, gh or native.
#                      Overrides the 'provenance_verifier' config value. A named verifier is the only
#                      one used; if it cannot run, the file stays unverified.
#
# A Sigstore bundle shipped next to the asset (<asset>.sigstore.json, .sigstore or .cosign.bundle) is
# verified first by the built-in check and needs no API request; 'provenance_release_bundles' false turns
# that off, and check-file --bundle <path|url> names one.
#
# 'check-file <file> --url <url> --sha256 <hash>' checks one downloaded file and prints one line; it is
# what a download hook in Scoop calls. Exit 2 under 'enforce' when the file fails.
#
# 'status' reports PowerShell, gh, sigstore-shell-cli, the API token and rate limit; exit 0 when a
# verifier is ready and the GitHub API answers, 1 otherwise. The file also runs without scoop.
#
# Verdicts: attested-by-repo, release-attestation-only, not-attested, mismatch,
# verification-failed, error, not-applicable.
#
# Config: 'scoop config provenance off|warn|enforce' (default off). The command always runs when
# called by hand; the policy only decides the exit code (2 under 'enforce' when a file fails).
# 'provenance_strict' true: lookup errors fail under 'enforce'. 'provenance_require' true: files
# without an attestation by the repo fail under 'enforce'. 'provenance_native' false: no built-in check.
#
# With the default verifier 'auto', signatures are checked first by a built-in PowerShell check of the
# attestation bundle against the manifest digest ('scoop config provenance_native false' turns that off),
# then, on the cached download, by sigstore-shell-cli, then by gh attestation verify. Without any of them
# the result is a lookup by digest and says so. 'provenance_verifier' or --verifier picks one.
#
# API limit: each GitHub release file costs one api.github.com request (60 an hour without a token, 5000
# with one). The token is read from SCOOP_GH_TOKEN, 'scoop config gh_token', GH_TOKEN, GITHUB_TOKEN, or
# gh. Lookups are cached by digest in <scoop cache>\provenance ('scoop config provenance_cache false' turns
# that off; 'provenance_cache_hours' sets how long a not-attested answer is kept, default 24). After the
# limit is hit, later lookups are skipped until it resets and one note says so.

Set-StrictMode -Version 2.0

$script:ToolName = 'scoop-provenance'
$script:ToolVersion = '0.4.0' # x-release-please-version
$script:HttpClient = $null
$script:Token = $null
$script:TokenResolved = $false
$script:Verifier = $null
$script:TokenFrom = $null
$script:RateLimit = @{ Hit = $false; Reset = $null; Limited = 0 }
$script:VerifierChoice = 'auto'

function Write-Prov([string]$Text, [string]$Color) {
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
}

function Get-PropValue($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Get-ScoopVariable([string]$Name) {
    $v = Get-Variable -Name $Name -ValueOnly -ErrorAction SilentlyContinue
    if ($v) { return [string]$v }
    return $null
}

function Read-ConfigFile {
    $home1 = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.config' }
    $path = Join-Path (Join-Path $home1 'scoop') 'config.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { return (Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json) } catch { return $null }
}

function Get-ProvConfig([string]$Name, $Default) {
    $Name = $Name.ToLowerInvariant()
    if (Get-Command get_config -ErrorAction SilentlyContinue) {
        $v = & { Set-StrictMode -Off; get_config $Name }
    } else {
        $v = Get-PropValue (Read-ConfigFile) $Name
    }
    if ($null -eq $v -or "$v" -eq '') { return $Default }
    return $v
}

function ConvertTo-Bool($Value) {
    if ($Value -is [bool]) { return $Value }
    return ("$Value" -match '^(true|1|yes|on)$')
}

function Get-ScoopRoot([bool]$Global) {
    if ($Global) {
        $d = Get-ScoopVariable 'globaldir'
        if (-not $d) { $d = $env:SCOOP_GLOBAL }
        if (-not $d) { $d = Get-ProvConfig 'global_path' $null }
        if (-not $d) { $d = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'scoop' }
        return [string]$d
    }
    $d = Get-ScoopVariable 'scoopdir'
    if (-not $d) { $d = $env:SCOOP }
    if (-not $d) { $d = Get-ProvConfig 'root_path' $null }
    if (-not $d) { $d = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'scoop' }
    return [string]$d
}

function Get-CacheDir([string]$ScoopRoot) {
    $d = Get-ScoopVariable 'cachedir'
    if (-not $d) { $d = $env:SCOOP_CACHE }
    if (-not $d) { $d = Get-ProvConfig 'cache_path' $null }
    if (-not $d) { $d = Join-Path $ScoopRoot 'cache' }
    return [string]$d
}

function Read-Args($Argv) {
    $o = @{ App = $null; File = $null; Url = $null; Sha256 = $null; Bundle = $null; Global = $false; All = $false; Json = $false; NoReceipt = $false; Policy = $null; Verifier = $null; Help = $false; Bad = $null }
    $list = @($Argv)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = [string]$list[$i]
        switch -Regex ($a) {
            '^(-g|--global)$' { $o.Global = $true; break }
            '^(-a|--all)$' { $o.All = $true; break }
            '^--json$' { $o.Json = $true; break }
            '^--no-receipt$' { $o.NoReceipt = $true; break }
            '^(-h|--help|/\?)$' { $o.Help = $true; break }
            '^--verifier=(.*)$' { $o.Verifier = $Matches[1]; break }
            '^--verifier$' { if ($i + 1 -lt $list.Count) { $i++; $o.Verifier = [string]$list[$i] } else { $o.Bad = '--verifier needs a value' }; break }
            '^--bundle=(.*)$' { $o.Bundle = $Matches[1]; break }
            '^--bundle$' { if ($i + 1 -lt $list.Count) { $i++; $o.Bundle = [string]$list[$i] } else { $o.Bad = '--bundle needs a value' }; break }
            '^--url=(.*)$' { $o.Url = $Matches[1]; break }
            '^--url$' { if ($i + 1 -lt $list.Count) { $i++; $o.Url = [string]$list[$i] } else { $o.Bad = '--url needs a value' }; break }
            '^--sha256=(.*)$' { $o.Sha256 = $Matches[1]; break }
            '^--sha256$' { if ($i + 1 -lt $list.Count) { $i++; $o.Sha256 = [string]$list[$i] } else { $o.Bad = '--sha256 needs a value' }; break }
            '^--policy=(.*)$' { $o.Policy = $Matches[1]; break }
            '^--policy$' { if ($i + 1 -lt $list.Count) { $i++; $o.Policy = [string]$list[$i] } else { $o.Bad = '--policy needs a value' }; break }
            '^-' { $o.Bad = "unknown option '$a'"; break }
            default { if ($null -eq $o.App) { $o.App = $a } elseif ($o.App -eq 'check-file' -and $null -eq $o.File) { $o.File = $a } else { $o.Bad = "unexpected argument '$a'" } }
        }
    }
    return $o
}

function Show-Usage {
    Write-Prov 'Usage: scoop provenance <app> [-g|--global] [-a|--all] [--json] [--no-receipt] [--policy off|warn|enforce] [--verifier auto|sigstore-shell-cli|gh|native]'
    Write-Prov '       scoop provenance status [--json] [--verifier auto|sigstore-shell-cli|gh|native]'
    Write-Prov '       scoop provenance check-file <file> --url <url> --sha256 <hash> [--bundle <path|url>] [--json] [--policy off|warn|enforce] [--verifier ...]'
}

# ---------------------------------------------------------------- external programs and HTTP

function Invoke-Native([string]$Name, [string[]]$NativeArgs) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $all = @(& $Name @NativeArgs 2>&1)
        $code = $LASTEXITCODE
    } catch {
        return @{ ExitCode = 127; Stdout = ''; Stderr = $_.Exception.Message }
    } finally {
        $ErrorActionPreference = $prev
    }
    $out = New-Object System.Collections.Generic.List[string]
    $err = New-Object System.Collections.Generic.List[string]
    foreach ($item in $all) {
        if ($item -is [System.Management.Automation.ErrorRecord]) { $err.Add([string]$item) } else { $out.Add([string]$item) }
    }
    return @{ ExitCode = $code; Stdout = ($out -join "`n"); Stderr = ($err -join "`n") }
}

function Invoke-Gh([string[]]$GhArgs) {
    return Invoke-Native 'gh' $GhArgs
}

function Invoke-Ssc([string[]]$SscArgs) {
    return Invoke-Native 'sigstore-shell-cli' $SscArgs
}

function Get-FirstLines([string]$Text, [int]$Count) {
    return (($Text -split "`n") | Where-Object { $_.Trim() } | Select-Object -First $Count) -join ' '
}

function Get-VerifierState {
    if ($null -ne $script:Verifier) { return $script:Verifier }
    $state = @{ Gh = $false; GhLoggedIn = $false; GhVersion = $null; Ssc = $false; SscVersion = $null }
    if (Get-Command gh -ErrorAction SilentlyContinue) {
        $state.Gh = $true
        $v = Invoke-Gh @('--version')
        if ($v.ExitCode -eq 0) { $state.GhVersion = (Get-FirstLines $v.Stdout 1) }
        $a = Invoke-Gh @('auth', 'status')
        $state.GhLoggedIn = ($a.ExitCode -eq 0)
    }
    if (Get-Command sigstore-shell-cli -ErrorAction SilentlyContinue) {
        $state.Ssc = $true
        $v = Invoke-Ssc @('--version')
        if ($v.ExitCode -eq 0) { $state.SscVersion = (Get-FirstLines $v.Stdout 1) }
    }
    $script:Verifier = $state
    return $state
}

function Get-ApiToken {
    if ($script:TokenResolved) { return $script:Token }
    $script:TokenResolved = $true
    $t = $null; $from = $null
    $candidates = @(
        @('SCOOP_GH_TOKEN', $env:SCOOP_GH_TOKEN),
        @('scoop config gh_token', (Get-ProvConfig 'gh_token' $null)),
        @('GH_TOKEN', $env:GH_TOKEN),
        @('GITHUB_TOKEN', $env:GITHUB_TOKEN)
    )
    foreach ($c in $candidates) { if ($c[1]) { $t = [string]$c[1]; $from = $c[0]; break } }
    if (-not $t) {
        $st = Get-VerifierState
        if ($st.GhLoggedIn) {
            $r = Invoke-Gh @('auth', 'token')
            if ($r.ExitCode -eq 0 -and $r.Stdout.Trim()) { $t = $r.Stdout.Trim(); $from = 'gh auth token' }
        }
    }
    $script:Token = $t
    $script:TokenFrom = $from
    return $t
}

function Invoke-Http([string]$Uri, [bool]$Authenticated = $false) {
    if ($null -eq $script:HttpClient) {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { $null = $_ }
        Add-Type -AssemblyName System.Net.Http
        $script:HttpClient = New-Object System.Net.Http.HttpClient
        $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(60)
    }
    $result = @{ Status = 0; Bytes = [byte[]]@(); Link = ''; Error = $null; RateRemaining = $null; RateReset = $null }
    try {
        $req = New-Object System.Net.Http.HttpRequestMessage -ArgumentList ([System.Net.Http.HttpMethod]::Get), $Uri
        $null = $req.Headers.TryAddWithoutValidation('User-Agent', "$($script:ToolName)/$($script:ToolVersion)")
        if ($Authenticated) {
            $null = $req.Headers.TryAddWithoutValidation('Accept', 'application/vnd.github+json')
            $tok = Get-ApiToken
            if ($tok) { $null = $req.Headers.TryAddWithoutValidation('Authorization', "Bearer $tok") }
        }
        $resp = $script:HttpClient.SendAsync($req).GetAwaiter().GetResult()
        $result.Status = [int]$resp.StatusCode
        $result.Bytes = [byte[]]$resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
        $vals = $null
        if ($resp.Headers.TryGetValues('Link', [ref]$vals)) { $result.Link = ($vals -join ', ') }
        if ($resp.Headers.TryGetValues('X-RateLimit-Remaining', [ref]$vals)) { $result.RateRemaining = [int]($vals | Select-Object -First 1) }
        if ($resp.Headers.TryGetValues('X-RateLimit-Reset', [ref]$vals)) { $result.RateReset = [long]($vals | Select-Object -First 1) }
        $resp.Dispose()
    } catch {
        $result.Error = $_.Exception.Message
    }
    return $result
}

function Get-HttpText($Response) {
    return [System.Text.Encoding]::UTF8.GetString($Response.Bytes)
}

# ---------------------------------------------------------------- decoding (no signature work here)

function Expand-Snappy([byte[]]$Source) {
    $pos = 0
    $len = 0
    $shift = 0
    do {
        $b = [int]$Source[$pos]
        $pos++
        $len = $len -bor (($b -band 0x7f) -shl $shift)
        $shift += 7
    } while ($b -band 0x80)
    $out = New-Object byte[] $len
    $o = 0
    while ($pos -lt $Source.Length) {
        $tag = [int]$Source[$pos]
        $pos++
        $type = $tag -band 3
        if ($type -eq 0) {
            $n = $tag -shr 2
            if ($n -ge 60) {
                $extra = $n - 59
                $n = 0
                for ($i = 0; $i -lt $extra; $i++) {
                    $n = $n -bor ([int]$Source[$pos] -shl (8 * $i))
                    $pos++
                }
            }
            $n++
            [Array]::Copy($Source, $pos, $out, $o, $n)
            $pos += $n
            $o += $n
        } else {
            if ($type -eq 1) {
                $n = (($tag -shr 2) -band 7) + 4
                $off = (($tag -shr 5) -shl 8) -bor [int]$Source[$pos]
                $pos++
            } elseif ($type -eq 2) {
                $n = ($tag -shr 2) + 1
                $off = [int]$Source[$pos] -bor ([int]$Source[$pos + 1] -shl 8)
                $pos += 2
            } else {
                $n = ($tag -shr 2) + 1
                $off = [int]$Source[$pos] -bor ([int]$Source[$pos + 1] -shl 8) -bor ([int]$Source[$pos + 2] -shl 16) -bor ([int]$Source[$pos + 3] -shl 24)
                $pos += 4
            }
            if ($off -le 0 -or $off -gt $o) { throw 'snappy: bad copy offset' }
            for ($i = 0; $i -lt $n; $i++) {
                $out[$o] = $out[$o - $off]
                $o++
            }
        }
    }
    if ($o -ne $len) { throw 'snappy: length mismatch' }
    return ,$out
}

function ConvertTo-UtcIso($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    return [string]$Value
}

function Get-FulcioText($Cert, [string]$Oid) {
    $ext = $Cert.Extensions | Where-Object { $_.Oid.Value -eq $Oid } | Select-Object -First 1
    if (-not $ext) { return $null }
    $raw = [byte[]]$ext.RawData
    if ($raw.Length -gt 2 -and $raw[0] -eq 0x0c) {
        $len = [int]$raw[1]
        $off = 2
        if ($len -band 0x80) {
            $n = $len -band 0x7f
            $len = 0
            for ($i = 0; $i -lt $n; $i++) { $len = ($len -shl 8) -bor [int]$raw[2 + $i] }
            $off = 2 + $n
        }
        return [System.Text.Encoding]::UTF8.GetString($raw, $off, $len)
    }
    return [System.Text.Encoding]::UTF8.GetString($raw)
}

function Read-Attestation($Attestation, [string]$Sha256) {
    $r = @{ CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null; ReleaseAttester = $false; SubjectMatches = $false; Source = 'inline'; Error = $null; Bundle = $null }
    $bundle = Get-PropValue $Attestation 'bundle'
    if ($null -eq $bundle) {
        $url = Get-PropValue $Attestation 'bundle_url'
        if (-not $url) { $r.Error = 'no bundle and no bundle_url'; return $r }
        $r.Source = 'bundle_url'
        $resp = Invoke-Http $url $false
        if ($resp.Status -ne 200) { $r.Error = "bundle_url answered $($resp.Status) $($resp.Error)"; return $r }
        try {
            $bundle = (Get-HttpText @{ Bytes = (Expand-Snappy $resp.Bytes) }) | ConvertFrom-Json
        } catch {
            $r.Error = "bundle_url content not readable: $($_.Exception.Message)"
            return $r
        }
    }
    $r.Bundle = $bundle
    $vm = Get-PropValue $bundle 'verificationMaterial'
    $b64 = Get-PropValue (Get-PropValue $vm 'certificate') 'rawBytes'
    if (-not $b64) {
        $chain = Get-PropValue (Get-PropValue $vm 'x509CertificateChain') 'certificates'
        if ($chain) { $b64 = Get-PropValue @($chain)[0] 'rawBytes' }
    }
    if ($b64) {
        try {
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,[Convert]::FromBase64String($b64))
            $idn = Get-CertIdentity $cert
            $r.CertRepo = $idn.CertRepo; $r.Workflow = $idn.Workflow; $r.Commit = $idn.Commit; $r.Ref = $idn.Ref
            $r.SignedAt = $cert.NotBefore.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            $san = $cert.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' } | Select-Object -First 1
            if ($san -and $cert.Issuer -match 'GitHub, Inc\.' -and $san.Format($false) -match 'https://dotcom\.releases\.github\.com(?![\w.-])') {
                $r.ReleaseAttester = $true
            }
        } catch {
            $r.Error = "certificate not readable: $($_.Exception.Message)"
        }
    } else {
        $r.Error = 'bundle has no certificate'
    }
    $payload = Get-PropValue (Get-PropValue $bundle 'dsseEnvelope') 'payload'
    if ($payload) {
        try {
            $stmt = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) | ConvertFrom-Json
            foreach ($s in @(Get-PropValue $stmt 'subject')) {
                if ((Get-PropValue (Get-PropValue $s 'digest') 'sha256') -eq $Sha256) { $r.SubjectMatches = $true }
            }
        } catch {
            $null = $_
        }
    }
    return $r
}

# ---------------------------------------------------------------- native Sigstore check (PowerShell and .NET only)
# Verifies a GitHub attestation bundle with no gh and no sigstore-shell-cli. Trust anchors are built in
# (below), so a Sigstore key rotation makes this check say "unavailable", never "verified".

$script:NativeTrust = @{
    Rekor = @(
        @{
            KeyId = 'wNI9atQGlz+VWfO6LRygH4QUfY/8W4RFwiT5i5WRgB0='
            Spki = 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE2G2Y+2tabdTV5BcGiBIx0a9fAFwrkBbmLSGtks4L3qX6yYY0zufBnhC8Ur/iy55GhWP/9A/bY2LhC30M9+RYtw=='
            Start = '2021-01-12T11:53:27Z'; End = $null
        }
    )
    Fulcio = @(
        @{
            Start = '2021-03-07T03:20:29Z'; End = '2022-12-31T23:59:59.999Z'
            Chain = @(
            'MIIB+DCCAX6gAwIBAgITNVkDZoCiofPDsy7dfm6geLbuhzAKBggqhkjOPQQDAzAqMRUwEwYDVQQKEwxzaWdzdG9yZS5kZXYxETAPBgNVBAMTCHNpZ3N0b3JlMB4XDTIxMDMwNzAzMjAyOVoXDTMxMDIyMzAzMjAyOVowKjEVMBMGA1UEChMMc2lnc3RvcmUuZGV2MREwDwYDVQQDEwhzaWdzdG9yZTB2MBAGByqGSM49AgEGBSuBBAAiA2IABLSyA7Ii5k+pNO8ZEWY0ylemWDowOkNa3kL+GZE5Z5GWehL9/A9bRNA3RbrsZ5i0JcastaRL7Sp5fp/jD5dxqc/UdTVnlvS16an+2Yfswe/QuLolRUCrcOE2+2iA5+tzd6NmMGQwDgYDVR0PAQH/BAQDAgEGMBIGA1UdEwEB/wQIMAYBAf8CAQEwHQYDVR0OBBYEFMjFHQBBmiQpMlEk6w2uSu1KBtPsMB8GA1UdIwQYMBaAFMjFHQBBmiQpMlEk6w2uSu1KBtPsMAoGCCqGSM49BAMDA2gAMGUCMH8liWJfMui6vXXBhjDgY4MwslmN/TJxVe/83WrFomwmNf056y1X48F9c4m3a3ozXAIxAKjRay5/aj/jsKKGIkmQatjI8uupHr/+CxFvaJWmpYqNkLDGRU+9orzh5hI2RrcuaQ=='
            )
        }
        @{
            Start = '2022-04-13T20:06:15Z'; End = $null
            Chain = @(
            'MIICGjCCAaGgAwIBAgIUALnViVfnU0brJasmRkHrn/UnfaQwCgYIKoZIzj0EAwMwKjEVMBMGA1UEChMMc2lnc3RvcmUuZGV2MREwDwYDVQQDEwhzaWdzdG9yZTAeFw0yMjA0MTMyMDA2MTVaFw0zMTEwMDUxMzU2NThaMDcxFTATBgNVBAoTDHNpZ3N0b3JlLmRldjEeMBwGA1UEAxMVc2lnc3RvcmUtaW50ZXJtZWRpYXRlMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAE8RVS/ysH+NOvuDZyPIZtilgUF9NlarYpAd9HP1vBBH1U5CV77LSS7s0ZiH4nE7Hv7ptS6LvvR/STk798LVgMzLlJ4HeIfF3tHSaexLcYpSASr1kS0N/RgBJz/9jWCiXno3sweTAOBgNVHQ8BAf8EBAMCAQYwEwYDVR0lBAwwCgYIKwYBBQUHAwMwEgYDVR0TAQH/BAgwBgEB/wIBADAdBgNVHQ4EFgQU39Ppz1YkEZb5qNjpKFWixi4YZD8wHwYDVR0jBBgwFoAUWMAeX5FFpWapesyQoZMi0CrFxfowCgYIKoZIzj0EAwMDZwAwZAIwPCsQK4DYiZYDPIaDi5HFKnfxXx6ASSVmERfsynYBiX2X6SJRnZU84/9DZdnFvvxmAjBOt6QpBlc4J/0DxvkTCqpclvziL6BCCPnjdlIB3Pu3BxsPmygUY7Ii2zbdCdliiow='
            'MIIB9zCCAXygAwIBAgIUALZNAPFdxHPwjeDloDwyYChAO/4wCgYIKoZIzj0EAwMwKjEVMBMGA1UEChMMc2lnc3RvcmUuZGV2MREwDwYDVQQDEwhzaWdzdG9yZTAeFw0yMTEwMDcxMzU2NTlaFw0zMTEwMDUxMzU2NThaMCoxFTATBgNVBAoTDHNpZ3N0b3JlLmRldjERMA8GA1UEAxMIc2lnc3RvcmUwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAT7XeFT4rb3PQGwS4IajtLk3/OlnpgangaBclYpsYBr5i+4ynB07ceb3LP0OIOZdxexX69c5iVuyJRQ+Hz05yi+UF3uBWAlHpiS5sh0+H2GHE7SXrk1EC5m1Tr19L9gg92jYzBhMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQWBBRYwB5fkUWlZql6zJChkyLQKsXF+jAfBgNVHSMEGDAWgBRYwB5fkUWlZql6zJChkyLQKsXF+jAKBggqhkjOPQQDAwNpADBmAjEAj1nHeXZp+13NWBNa+EDsDP8G1WWg1tCMWP/WHPqpaVo0jhsweNFZgSs0eE7wYI4qAjEA2WB9ot98sIkoF3vZYdd3/VtWB5b9TNMea7Ix/stJ5TfcLLeABLE4BNJOsQ4vnBHJ'
            )
        }
    )
}

$script:NativeSupport = $null
$script:NativeSupportWhy = ''
$script:NativeGithubIssuer = 'https://token.actions.githubusercontent.com'

function Get-ByteSlice([byte[]]$Data, [int]$Start, [int]$Count) {
    $o = New-Object byte[] $Count
    [Array]::Copy($Data, $Start, $o, 0, $Count)
    return ,$o
}

function Join-Bytes($Parts) {
    $ms = New-Object System.IO.MemoryStream
    foreach ($p in $Parts) {
        $b = [byte[]]$p
        $ms.Write($b, 0, $b.Length)
    }
    $r = $ms.ToArray()
    $ms.Dispose()
    return ,$r
}

function Test-BytesEqual([byte[]]$A, [byte[]]$B) {
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) { if ($A[$i] -ne $B[$i]) { return $false } }
    return $true
}

function Get-HashBytes([string]$Algorithm, [byte[]]$Data) {
    $h = switch ($Algorithm) {
        'sha256' { [System.Security.Cryptography.SHA256]::Create() }
        'sha384' { [System.Security.Cryptography.SHA384]::Create() }
        'sha512' { [System.Security.Cryptography.SHA512]::Create() }
        default { throw "unsupported hash $Algorithm" }
    }
    try { return ,$h.ComputeHash($Data) } finally { $h.Dispose() }
}

function ConvertTo-Hex([byte[]]$Bytes) {
    return (($Bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function ConvertTo-Instant([string]$Text) {
    return [DateTimeOffset]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Read-Der([byte[]]$Data, [int]$Offset) {
    if ($Offset + 2 -gt $Data.Length) { throw 'der: truncated' }
    $tag = [int]$Data[$Offset]
    $len = [int]$Data[$Offset + 1]
    $hdr = 2
    if ($len -band 0x80) {
        $n = $len -band 0x7f
        if ($n -lt 1 -or $n -gt 3 -or $Offset + 2 + $n -gt $Data.Length) { throw 'der: bad length' }
        $len = 0
        for ($i = 0; $i -lt $n; $i++) { $len = ($len -shl 8) -bor [int]$Data[$Offset + 2 + $i] }
        $hdr = 2 + $n
    }
    if ($Offset + $hdr + $len -gt $Data.Length) { throw 'der: truncated value' }
    return @{ Tag = $tag; Start = $Offset; Value = $Offset + $hdr; Length = $len; End = $Offset + $hdr + $len }
}

function Get-DerChildren([byte[]]$Data, $Node) {
    $kids = New-Object System.Collections.Generic.List[object]
    $pos = $Node.Value
    while ($pos -lt $Node.End) {
        $k = Read-Der $Data $pos
        $kids.Add($k)
        $pos = $k.End
    }
    return ,$kids.ToArray()
}

function ConvertFrom-DerOid([byte[]]$Data, $Node) {
    $parts = New-Object System.Collections.Generic.List[string]
    $first = [int]$Data[$Node.Value]
    $parts.Add([string][int][Math]::Floor($first / 40))
    $parts.Add([string]($first % 40))
    $v = [long]0
    for ($i = $Node.Value + 1; $i -lt $Node.End; $i++) {
        $b = [int]$Data[$i]
        $v = ($v -shl 7) -bor ($b -band 0x7f)
        if (-not ($b -band 0x80)) { $parts.Add([string]$v); $v = 0 }
    }
    return ($parts -join '.')
}

function Split-Certificate([byte[]]$Der) {
    $top = Read-Der $Der 0
    if ($top.Tag -ne 0x30 -or $top.End -ne $Der.Length) { throw 'certificate: unexpected structure' }
    $k = Get-DerChildren $Der $top
    if ($k.Count -ne 3) { throw 'certificate: unexpected structure' }
    $alg = Get-DerChildren $Der $k[1]
    $bits = $k[2]
    if ($bits.Tag -ne 0x03 -or $bits.Length -lt 2 -or $Der[$bits.Value] -ne 0) { throw 'certificate: bad signature field' }
    return @{
        Tbs = (Get-ByteSlice $Der $k[0].Start ($k[0].End - $k[0].Start))
        SigOid = (ConvertFrom-DerOid $Der $alg[0])
        Sig = (Get-ByteSlice $Der ($bits.Value + 1) ($bits.Length - 1))
    }
}

function ConvertFrom-DerSignature([byte[]]$Der, [int]$Size) {
    $seq = Read-Der $Der 0
    if ($seq.Tag -ne 0x30 -or $seq.End -ne $Der.Length) { throw 'signature: not a DER sequence' }
    $k = Get-DerChildren $Der $seq
    if ($k.Count -ne 2 -or $k[0].Tag -ne 2 -or $k[1].Tag -ne 2) { throw 'signature: not two integers' }
    $out = New-Object byte[] (2 * $Size)
    $pos = 0
    foreach ($n in $k) {
        $start = $n.Value
        $len = $n.Length
        while ($len -gt 1 -and $Der[$start] -eq 0) { $start++; $len-- }
        if ($len -gt $Size) { throw 'signature: integer too large' }
        [Array]::Copy($Der, $start, $out, $pos + $Size - $len, $len)
        $pos += $Size
    }
    return ,$out
}

function Test-EcdsaSignature($Key, [byte[]]$Data, [byte[]]$SignatureDer, [string]$HashName) {
    try {
        $size = [int][Math]::Ceiling($Key.KeySize / 8.0)
        $sig = ConvertFrom-DerSignature $SignatureDer $size
        return [bool]$Key.VerifyHash((Get-HashBytes $HashName $Data), $sig)
    } catch {
        return $false
    }
}

function New-EcdsaFromSpki([byte[]]$Spki) {
    $top = Read-Der $Spki 0
    $k = Get-DerChildren $Spki $top
    $alg = Get-DerChildren $Spki $k[0]
    if ((ConvertFrom-DerOid $Spki $alg[0]) -ne '1.2.840.10045.2.1') { throw 'public key is not an EC key' }
    $curve = ConvertFrom-DerOid $Spki $alg[1]
    if ($curve -notin '1.2.840.10045.3.1.7', '1.3.132.0.34', '1.3.132.0.35') { throw "unsupported curve $curve" }
    $pt = $k[1].Value + 1
    if ($Spki[$pt] -ne 4) { throw 'uncompressed EC point expected' }
    $n = [int](($k[1].Length - 2) / 2)
    $p = New-Object System.Security.Cryptography.ECParameters
    $p.Curve = [System.Security.Cryptography.ECCurve]::CreateFromValue($curve)
    $q = New-Object System.Security.Cryptography.ECPoint
    $q.X = Get-ByteSlice $Spki ($pt + 1) $n
    $q.Y = Get-ByteSlice $Spki ($pt + 1 + $n) $n
    $p.Q = $q
    return [System.Security.Cryptography.ECDsa]::Create($p)
}

function Get-CertEcdsa($Cert) {
    return [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($Cert)
}

function Test-NativeSupport {
    if ($null -ne $script:NativeSupport) { return $script:NativeSupport }
    try {
        $rekor = $script:NativeTrust.Rekor[0]
        $spki = [Convert]::FromBase64String($rekor.Spki)
        $id = [Convert]::ToBase64String((Get-HashBytes 'sha256' $spki))
        if ($id -cne $rekor.KeyId) { throw 'built-in Rekor key does not match its id' }
        $key = New-EcdsaFromSpki $spki
        $script:NativeSupport = ($null -ne $key)
    } catch {
        $script:NativeSupport = $false
        $script:NativeSupportWhy = $_.Exception.Message
    }
    return $script:NativeSupport
}

function Get-CertExtension($Cert, [string]$Oid) {
    return ($Cert.Extensions | Where-Object { $_.Oid.Value -eq $Oid } | Select-Object -First 1)
}

function Test-CertSignedBy($Cert, $Issuer) {
    $parts = Split-Certificate ([byte[]]$Cert.RawData)
    $hash = switch ($parts.SigOid) {
        '1.2.840.10045.4.3.2' { 'sha256' }
        '1.2.840.10045.4.3.3' { 'sha384' }
        '1.2.840.10045.4.3.4' { 'sha512' }
        default { $null }
    }
    if (-not $hash) { return $false }
    $key = Get-CertEcdsa $Issuer
    if ($null -eq $key) { return $false }
    return (Test-EcdsaSignature $key $parts.Tbs $parts.Sig $hash)
}

function Test-CertValidAt($Cert, [DateTimeOffset]$At) {
    $t = $At.UtcDateTime
    return ($t -ge $Cert.NotBefore.ToUniversalTime() -and $t -le $Cert.NotAfter.ToUniversalTime())
}

function Test-FulcioChain($Leaf, [DateTimeOffset]$At) {
    $failed = $null
    foreach ($ca in $script:NativeTrust.Fulcio) {
        if ($At -lt (ConvertTo-Instant $ca.Start)) { continue }
        if ($ca.End -and $At -gt (ConvertTo-Instant $ca.End)) { continue }
        $pool = @($ca.Chain | ForEach-Object { New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,[Convert]::FromBase64String($_)) })
        $current = $Leaf
        for ($depth = 0; $depth -lt 4; $depth++) {
            $issuer = $null
            foreach ($c in $pool) {
                if (Test-BytesEqual $c.SubjectName.RawData $current.IssuerName.RawData) {
                    if (Test-CertSignedBy $current $c) { $issuer = $c; break }
                    $failed = 'certificate signature does not verify against the Fulcio CA'
                }
            }
            if (-not $issuer) { break }
            if (-not (Test-CertValidAt $issuer $At)) { $failed = 'a Fulcio CA certificate was not valid at the signing time'; break }
            $bc = Get-CertExtension $issuer '2.5.29.19'
            if (-not $bc -or -not (New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension -ArgumentList $bc, $bc.Critical).CertificateAuthority) {
                $failed = 'a Fulcio issuer certificate is not a CA'
                break
            }
            if (Test-BytesEqual $issuer.SubjectName.RawData $issuer.IssuerName.RawData) { return @{ State = 'ok'; Detail = '' } }
            $current = $issuer
        }
    }
    if ($failed) { return @{ State = 'failed'; Detail = $failed } }
    return @{ State = 'unavailable'; Detail = 'the certificate does not chain to a Fulcio root built into this script (the script may predate a Sigstore root change)' }
}

function Get-LeafProblem($Leaf) {
    $bc = Get-CertExtension $Leaf '2.5.29.19'
    if ($bc -and (New-Object System.Security.Cryptography.X509Certificates.X509BasicConstraintsExtension -ArgumentList $bc, $bc.Critical).CertificateAuthority) { return 'signing certificate is a CA' }
    $ku = Get-CertExtension $Leaf '2.5.29.15'
    if ($ku) {
        $flags = (New-Object System.Security.Cryptography.X509Certificates.X509KeyUsageExtension -ArgumentList $ku, $ku.Critical).KeyUsages
        if (-not ($flags -band [System.Security.Cryptography.X509Certificates.X509KeyUsageFlags]::DigitalSignature)) { return 'signing certificate may not make digital signatures' }
    }
    $eku = Get-CertExtension $Leaf '2.5.29.37'
    if (-not $eku) { return 'signing certificate has no extended key usage' }
    $usages = @((New-Object System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension -ArgumentList $eku, $eku.Critical).EnhancedKeyUsages | ForEach-Object { $_.Value })
    if ('1.3.6.1.5.5.7.3.3' -notin $usages) { return 'signing certificate is not for code signing' }
    $issuer = Get-FulcioText $Leaf '1.3.6.1.4.1.57264.1.8'
    if (-not $issuer) { $issuer = Get-FulcioText $Leaf '1.3.6.1.4.1.57264.1.1' }
    if ($issuer -cne $script:NativeGithubIssuer) { return "certificate was not issued to GitHub Actions (issuer: $issuer)" }
    return $null
}

function ConvertFrom-PemText([string]$Pem) {
    return [Convert]::FromBase64String((($Pem -replace '-----[^-]+-----', '') -replace '\s', ''))
}

function Test-RekorInclusion($Proof, [byte[]]$BodyBytes, $Key, [byte[]]$KeyIdBytes) {
    $index = [long](Get-PropValue $Proof 'logIndex')
    $size = [long](Get-PropValue $Proof 'treeSize')
    $root = [Convert]::FromBase64String([string](Get-PropValue $Proof 'rootHash'))
    if ($index -lt 0 -or $index -ge $size) { return @{ State = 'bad'; Detail = 'inclusion proof index is outside the tree' } }
    $r = Get-HashBytes 'sha256' (Join-Bytes @([byte[]]@(0), $BodyBytes))
    $fn = $index
    $sn = $size - 1
    foreach ($h in @(Get-PropValue $Proof 'hashes')) {
        $p = [Convert]::FromBase64String([string]$h)
        if ($sn -eq 0) { return @{ State = 'bad'; Detail = 'inclusion proof is too long' } }
        if (($fn -band 1) -eq 1 -or $fn -eq $sn) {
            $r = Get-HashBytes 'sha256' (Join-Bytes @([byte[]]@(1), $p, $r))
            if (($fn -band 1) -eq 0) {
                while (($fn -band 1) -eq 0 -and $fn -ne 0) { $fn = $fn -shr 1; $sn = $sn -shr 1 }
            }
        } else {
            $r = Get-HashBytes 'sha256' (Join-Bytes @([byte[]]@(1), $r, $p))
        }
        $fn = $fn -shr 1
        $sn = $sn -shr 1
    }
    if ($sn -ne 0 -or -not (Test-BytesEqual $r $root)) { return @{ State = 'bad'; Detail = 'inclusion proof does not lead to its root hash' } }

    $envelope = [string](Get-PropValue (Get-PropValue $Proof 'checkpoint') 'envelope')
    $sep = $envelope.IndexOf("`n`n")
    if (-not $envelope -or $sep -lt 0) { return @{ State = 'skipped'; Detail = 'inclusion proof has no signed checkpoint' } }
    $note = $envelope.Substring(0, $sep + 1)
    $lines = $note -split "`n"
    if ($lines.Count -lt 3 -or $lines[1] -ne [string]$size -or $lines[2] -cne [Convert]::ToBase64String($root)) {
        return @{ State = 'bad'; Detail = 'checkpoint does not match the inclusion proof' }
    }
    foreach ($line in ($envelope.Substring($sep + 2) -split "`n")) {
        $tok = @($line.Trim() -split ' ')
        if ($tok.Count -lt 3) { continue }
        $raw = [Convert]::FromBase64String($tok[$tok.Count - 1])
        if ($raw.Length -lt 8 -or -not (Test-BytesEqual (Get-ByteSlice $raw 0 4) (Get-ByteSlice $KeyIdBytes 0 4))) { continue }
        if (Test-EcdsaSignature $Key ([Text.Encoding]::UTF8.GetBytes($note)) (Get-ByteSlice $raw 4 ($raw.Length - 4)) 'sha256') { return @{ State = 'ok'; Detail = '' } }
        return @{ State = 'bad'; Detail = 'checkpoint signature does not verify' }
    }
    return @{ State = 'skipped'; Detail = 'checkpoint is not signed by a built-in log key' }
}

function Test-RekorEntry($Entry, [byte[]]$Payload, [byte[]]$Signature, [byte[]]$LeafDer) {
    $kv = Get-PropValue $Entry 'kindVersion'
    $kind = [string](Get-PropValue $kv 'kind')
    $kindVer = [string](Get-PropValue $kv 'version')
    if ($kind -notin 'dsse', 'hashedrekord' -or $kindVer -ne '0.0.1') { return @{ State = 'unavailable'; Detail = "log entry type '$kind $kindVer' is not supported"; Time = $null } }
    $keyId = [string](Get-PropValue (Get-PropValue $Entry 'logId') 'keyId')
    $trust = $script:NativeTrust.Rekor | Where-Object { $_.KeyId -ceq $keyId } | Select-Object -First 1
    if (-not $trust) { return @{ State = 'unavailable'; Detail = 'the log key is not built into this script'; Time = $null } }
    $promise = [string](Get-PropValue (Get-PropValue $Entry 'inclusionPromise') 'signedEntryTimestamp')
    if (-not $promise) { return @{ State = 'unavailable'; Detail = 'log entry has no signed entry timestamp'; Time = $null } }

    $bodyB64 = [string](Get-PropValue $Entry 'canonicalizedBody')
    $time = [long](Get-PropValue $Entry 'integratedTime')
    $index = [long](Get-PropValue $Entry 'logIndex')
    $at = [DateTimeOffset]::FromUnixTimeSeconds($time)
    if ($at -lt (ConvertTo-Instant $trust.Start) -or ($trust.End -and $at -gt (ConvertTo-Instant $trust.End))) {
        return @{ State = 'failed'; Detail = 'the log key was not valid at the integrated time'; Time = $null }
    }
    $keyIdBytes = [Convert]::FromBase64String($keyId)
    $key = New-EcdsaFromSpki ([Convert]::FromBase64String($trust.Spki))
    $setText = '{"body":"' + $bodyB64 + '","integratedTime":' + $time + ',"logID":"' + (ConvertTo-Hex $keyIdBytes) + '","logIndex":' + $index + '}'
    if (-not (Test-EcdsaSignature $key ([Text.Encoding]::UTF8.GetBytes($setText)) ([Convert]::FromBase64String($promise)) 'sha256')) {
        return @{ State = 'failed'; Detail = 'signed entry timestamp does not verify'; Time = $null }
    }

    $bodyBytes = [Convert]::FromBase64String($bodyB64)
    $spec = Get-PropValue ([Text.Encoding]::UTF8.GetString($bodyBytes) | ConvertFrom-Json) 'spec'
    $same = $false
    if ($kind -eq 'dsse') {
        $payloadHash = [string](Get-PropValue (Get-PropValue $spec 'payloadHash') 'value')
        if ($payloadHash -ne (ConvertTo-Hex (Get-HashBytes 'sha256' $Payload))) {
            return @{ State = 'failed'; Detail = 'log entry is for a different payload'; Time = $null }
        }
        foreach ($s in @(Get-PropValue $spec 'signatures')) {
            $logged = [Convert]::FromBase64String([string](Get-PropValue $s 'signature'))
            $cert = ConvertFrom-PemText ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string](Get-PropValue $s 'verifier'))))
            if ((Test-BytesEqual $logged $Signature) -and (Test-BytesEqual $cert $LeafDer)) { $same = $true }
        }
    } else {
        # hashedrekord: $Payload is the raw digest of the signed file
        $loggedDigest = [string](Get-PropValue (Get-PropValue (Get-PropValue $spec 'data') 'hash') 'value')
        if ($loggedDigest -ne (ConvertTo-Hex $Payload)) {
            return @{ State = 'failed'; Detail = 'log entry is for a different digest'; Time = $null }
        }
        $sigDoc = Get-PropValue $spec 'signature'
        $logged = [Convert]::FromBase64String([string](Get-PropValue $sigDoc 'content'))
        $cert = ConvertFrom-PemText ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string](Get-PropValue (Get-PropValue $sigDoc 'publicKey') 'content'))))
        if ((Test-BytesEqual $logged $Signature) -and (Test-BytesEqual $cert $LeafDer)) { $same = $true }
    }
    if (-not $same) { return @{ State = 'failed'; Detail = 'log entry has another signature or certificate'; Time = $null } }

    $proof = Get-PropValue $Entry 'inclusionProof'
    $detail = ''
    if ($proof) {
        $inc = Test-RekorInclusion $proof $bodyBytes $key $keyIdBytes
        if ($inc.State -eq 'bad') { return @{ State = 'failed'; Detail = $inc.Detail; Time = $null } }
        if ($inc.State -eq 'skipped') { $detail = $inc.Detail }
    }
    return @{ State = 'ok'; Detail = $detail; Time = $at }
}

function Get-CertIdentity($Cert) {
    $id = @{ CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null }
    $uri = Get-FulcioText $Cert '1.3.6.1.4.1.57264.1.12'
    if (-not $uri) {
        $legacy = Get-FulcioText $Cert '1.3.6.1.4.1.57264.1.5'
        if ($legacy) { $uri = "https://github.com/$legacy" }
    }
    if ($uri -match '^https://github\.com/([^/]+/[^/]+?)(\.git)?/?$') { $id.CertRepo = $Matches[1] }
    $id.Workflow = Get-FulcioText $Cert '1.3.6.1.4.1.57264.1.9'
    $id.Commit = Get-FulcioText $Cert '1.3.6.1.4.1.57264.1.13'
    $id.Ref = Get-FulcioText $Cert '1.3.6.1.4.1.57264.1.14'
    return $id
}

function New-NativeResult([string]$State, [string]$Detail) {
    return @{ State = $State; Detail = $Detail; CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null }
}

function Test-BundleTrust($Vm, $Leaf, [byte[]]$LeafDer, [byte[]]$LogPayload, [byte[]]$Signature) {
    $entries = @(Get-PropValue $Vm 'tlogEntries')
    $time = $null
    $problems = @()
    $unsupported = @()
    foreach ($e in $entries) {
        $x = Test-RekorEntry $e $LogPayload $Signature $LeafDer
        if ($x.State -eq 'ok') { if (-not $time) { $time = $x.Time } }
        elseif ($x.State -eq 'failed') { $problems += $x.Detail }
        else { $unsupported += $x.Detail }
    }
    if ($problems.Count -gt 0) { return @{ State = 'failed'; Detail = ($problems -join '; '); Time = $null } }
    if (-not $time) {
        $why = if ($unsupported.Count -gt 0) { $unsupported -join '; ' } else { 'bundle has no transparency log entry' }
        return @{ State = 'unavailable'; Detail = $why; Time = $null }
    }
    if (-not (Test-CertValidAt $Leaf $time)) { return @{ State = 'failed'; Detail = 'signing certificate was not valid at the logged time'; Time = $null } }
    $c = Test-FulcioChain $Leaf $time
    if ($c.State -ne 'ok') { return @{ State = $c.State; Detail = $c.Detail; Time = $null } }
    $bad = Get-LeafProblem $Leaf
    if ($bad) { return @{ State = 'failed'; Detail = $bad; Time = $null } }
    return @{ State = 'ok'; Detail = ''; Time = $time }
}

function Test-NativeMessageBundle($Bundle, [string]$Sha256) {
    $ms = Get-PropValue $Bundle 'messageSignature'
    $vm = Get-PropValue $Bundle 'verificationMaterial'
    $b64 = Get-PropValue (Get-PropValue $vm 'certificate') 'rawBytes'
    if (-not $b64) {
        $chain = Get-PropValue (Get-PropValue $vm 'x509CertificateChain') 'certificates'
        if ($chain) { $b64 = Get-PropValue @($chain)[0] 'rawBytes' }
    }
    if (-not $b64) { return (New-NativeResult 'unavailable' 'bundle has no certificate') }
    $leafDer = [Convert]::FromBase64String($b64)
    $leaf = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$leafDer)

    $md = Get-PropValue $ms 'messageDigest'
    if (([string](Get-PropValue $md 'algorithm')) -ne 'SHA2_256') { return (New-NativeResult 'unavailable' 'the signed digest is not SHA-256') }
    $digest = [Convert]::FromBase64String([string](Get-PropValue $md 'digest'))
    if ((ConvertTo-Hex $digest) -ne $Sha256) { return (New-NativeResult 'failed' 'the bundle is for another digest') }
    $sigBytes = [Convert]::FromBase64String([string](Get-PropValue $ms 'signature'))

    $t = Test-BundleTrust $vm $leaf $leafDer $digest $sigBytes
    if ($t.State -ne 'ok') { return (New-NativeResult $t.State $t.Detail) }

    $key = Get-CertEcdsa $leaf
    $signed = $false
    if ($null -ne $key) {
        try { $signed = [bool]$key.VerifyHash($digest, (ConvertFrom-DerSignature $sigBytes ([int][Math]::Ceiling($key.KeySize / 8.0)))) } catch { $signed = $false }
    }
    if (-not $signed) { return (New-NativeResult 'failed' 'file signature does not verify') }

    $ok = New-NativeResult 'verified' ''
    $idn = Get-CertIdentity $leaf
    $ok.CertRepo = $idn.CertRepo; $ok.Workflow = $idn.Workflow; $ok.Commit = $idn.Commit; $ok.Ref = $idn.Ref
    $ok.SignedAt = $t.Time.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    return $ok
}

function Test-NativeBundle($Bundle, [string]$Sha256) {
    try {
        if (([string](Get-PropValue $Bundle 'mediaType')) -notlike 'application/vnd.dev.sigstore.bundle*') { return (New-NativeResult 'unavailable' 'not a Sigstore bundle') }
        if ($null -ne (Get-PropValue $Bundle 'messageSignature')) { return (Test-NativeMessageBundle $Bundle $Sha256) }
        $env1 = Get-PropValue $Bundle 'dsseEnvelope'
        if ($null -eq $env1) { return (New-NativeResult 'unavailable' 'bundle has no DSSE envelope') }
        $vm = Get-PropValue $Bundle 'verificationMaterial'
        $b64 = Get-PropValue (Get-PropValue $vm 'certificate') 'rawBytes'
        if (-not $b64) {
            $chain = Get-PropValue (Get-PropValue $vm 'x509CertificateChain') 'certificates'
            if ($chain) { $b64 = Get-PropValue @($chain)[0] 'rawBytes' }
        }
        if (-not $b64) { return (New-NativeResult 'unavailable' 'bundle has no certificate') }
        $leafDer = [Convert]::FromBase64String($b64)
        $leaf = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$leafDer)

        $payloadType = [string](Get-PropValue $env1 'payloadType')
        $payload = [Convert]::FromBase64String([string](Get-PropValue $env1 'payload'))
        $sigs = @(Get-PropValue $env1 'signatures')
        if ($sigs.Count -ne 1) { return (New-NativeResult 'unavailable' 'expected exactly one envelope signature') }
        $sigBytes = [Convert]::FromBase64String([string](Get-PropValue $sigs[0] 'sig'))

        $t = Test-BundleTrust $vm $leaf $leafDer $payload $sigBytes
        if ($t.State -ne 'ok') { return (New-NativeResult $t.State $t.Detail) }
        $time = $t.Time

        $type = [Text.Encoding]::UTF8.GetBytes($payloadType)
        $pae = Join-Bytes @([Text.Encoding]::UTF8.GetBytes("DSSEv1 $($type.Length) $payloadType $($payload.Length) "), $payload)
        $key = Get-CertEcdsa $leaf
        if ($null -eq $key -or -not (Test-EcdsaSignature $key $pae $sigBytes 'sha256')) { return (New-NativeResult 'failed' 'envelope signature does not verify') }

        $stmt = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
        $found = $false
        foreach ($s in @(Get-PropValue $stmt 'subject')) {
            if ((Get-PropValue (Get-PropValue $s 'digest') 'sha256') -eq $Sha256) { $found = $true }
        }
        if (-not $found) { return (New-NativeResult 'failed' 'signed statement does not name this sha256') }
        $pt = [string](Get-PropValue $stmt 'predicateType')
        if ($pt -notlike 'https://slsa.dev/provenance/*') { return (New-NativeResult 'unavailable' "signed statement is not build provenance ($pt)") }

        $ok = New-NativeResult 'verified' ''
        $idn = Get-CertIdentity $leaf
        $ok.CertRepo = $idn.CertRepo; $ok.Workflow = $idn.Workflow; $ok.Commit = $idn.Commit; $ok.Ref = $idn.Ref
        $ok.SignedAt = $time.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
        return $ok
    } catch {
        return (New-NativeResult 'unavailable' "native check could not run: $($_.Exception.Message)")
    }
}

function Invoke-NativeVerification($Bundles, [string]$Sha256, [string]$ExpectedRepo) {
    if (-not (Test-NativeSupport)) { return (New-NativeResult 'unavailable' "this PowerShell cannot run the native check ($($script:NativeSupportWhy))") }
    $failed = @()
    $other = @()
    foreach ($b in @($Bundles)) {
        $x = Test-NativeBundle $b $Sha256
        if ($x.State -eq 'verified') {
            if ($x.CertRepo -and $x.CertRepo.ToLowerInvariant() -eq $ExpectedRepo.ToLowerInvariant()) { return $x }
            $other += "verified certificate names $($x.CertRepo), expected $ExpectedRepo"
        } elseif ($x.State -eq 'failed') { $failed += $x.Detail }
        else { $other += $x.Detail }
    }
    if ($failed.Count -gt 0) { return (New-NativeResult 'failed' (($failed | Select-Object -Unique) -join '; ')) }
    $why = if ($other.Count -gt 0) { ($other | Select-Object -Unique) -join '; ' } else { 'no attestation bundle to check' }
    return (New-NativeResult 'unavailable' $why)
}

function Test-ReleaseBundlesWanted {
    if (-not (Test-NativeWanted)) { return $false }
    return (ConvertTo-Bool (Get-ProvConfig 'provenance_release_bundles' $true))
}

function Get-ReleaseBundle($Descriptor, [string]$Explicit = '') {
    # A Sigstore bundle that the publisher ships next to the asset: .sigstore.json, .sigstore or .cosign.bundle
    if ($Explicit) {
        try {
            if ($Explicit -match '^https?://') {
                $resp = Invoke-Http $Explicit $false
                if ($resp.Status -ne 200) { return @{ Bundle = $null; Name = $Explicit; Error = "could not be downloaded ($($resp.Status) $($resp.Error))" } }
                $text = Get-HttpText $resp
            } else {
                $text = Get-Content -LiteralPath $Explicit -Raw -ErrorAction Stop
            }
            return @{ Bundle = ($text | ConvertFrom-Json); Name = $Explicit; Error = $null }
        } catch {
            return @{ Bundle = $null; Name = $Explicit; Error = "could not be read ($($_.Exception.Message))" }
        }
    }
    $base = ($Descriptor.Url -split '#')[0]
    if ($base -notmatch '^https://github\.com/[^/]+/[^/]+/releases/download/[^?]+$') { return $null }
    foreach ($suffix in '.sigstore.json', '.sigstore', '.cosign.bundle') {
        $resp = Invoke-Http ($base + $suffix) $false
        if ($resp.Status -ne 200) { continue }
        try { $doc = (Get-HttpText $resp) | ConvertFrom-Json } catch { continue }
        if (([string](Get-PropValue $doc 'mediaType')) -like 'application/vnd.dev.sigstore.bundle*') {
            return @{ Bundle = $doc; Name = (($base -split '/')[-1]) + $suffix; Error = $null }
        }
    }
    return $null
}

function Test-NativeEnabled {
    return (ConvertTo-Bool (Get-ProvConfig 'provenance_native' $true))
}

function Resolve-VerifierChoice($Override) {
    $v = if ($Override) { [string]$Override } else { [string](Get-ProvConfig 'provenance_verifier' 'auto') }
    $v = $v.Trim().ToLowerInvariant()
    if ($v -in 'auto', 'sigstore-shell-cli', 'gh', 'native') { return $v }
    return $null
}

function Test-NativeWanted {
    if ($script:VerifierChoice -eq 'native') { return $true }
    if ($script:VerifierChoice -eq 'auto') { return (Test-NativeEnabled) }
    return $false
}

# ---------------------------------------------------------------- lookup and verdict

# ---------------------------------------------------------------- API limit and lookup cache

function Reset-RateLimitState { $script:RateLimit = @{ Hit = $false; Reset = $null; Limited = 0 } }

function Get-LookupCacheDir {
    if (-not (ConvertTo-Bool (Get-ProvConfig 'provenance_cache' $true))) { return $null }
    return (Join-Path (Get-CacheDir (Get-ScoopRoot $false)) 'provenance')
}

function Get-LookupCacheFile([string]$Repo, [string]$Sha256) {
    $dir = Get-LookupCacheDir
    if (-not $dir) { return $null }
    return (Join-Path $dir (($Repo -replace '[^A-Za-z0-9._-]', '_') + '#' + $Sha256 + '.json'))
}

function Read-LookupCache([string]$Repo, [string]$Sha256) {
    $f = Get-LookupCacheFile $Repo $Sha256
    if (-not $f -or -not (Test-Path -LiteralPath $f)) { return $null }
    try {
        $doc = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json
        $state = [string](Get-PropValue $doc 'state')
        $age = [DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse([string](Get-PropValue $doc 'fetched_at'))
        $maxHours = if ($state -eq 'ok') { 720 } else { [double](Get-ProvConfig 'provenance_cache_hours' 24) }
        if ($state -notin 'ok', 'none' -or $age.TotalHours -gt $maxHours -or $age.TotalSeconds -lt -60) { return $null }
        return @{ State = $state; Items = @(Get-PropValue $doc 'items'); Detail = ''; Cached = $true }
    } catch { return $null }
}

function Write-LookupCache([string]$Repo, [string]$Sha256, $Lookup) {
    $f = Get-LookupCacheFile $Repo $Sha256
    if (-not $f) { return }
    try {
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f)
        $doc = [ordered]@{ fetched_at = [DateTimeOffset]::UtcNow.ToString('o'); state = $Lookup.State; items = @($Lookup.Items) }
        $tmp = "$f.tmp"
        [System.IO.File]::WriteAllText($tmp, ($doc | ConvertTo-Json -Depth 30), (New-Object System.Text.UTF8Encoding $false))
        Move-Item -LiteralPath $tmp -Destination $f -Force
    } catch { $null = $_ }
}

function Get-RateLimitFile {
    $dir = Get-LookupCacheDir
    if (-not $dir) { return $null }
    return (Join-Path $dir 'rate-limit.json')
}

function ConvertFrom-UnixTime([long]$Seconds) {
    return (New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)).AddSeconds($Seconds)
}

function Import-RateLimitFile {
    if ($script:RateLimit.Hit) { return }
    $f = Get-RateLimitFile
    if (-not $f -or -not (Test-Path -LiteralPath $f)) { return }
    try {
        $reset = [DateTimeOffset]::Parse([string](Get-PropValue (Get-Content -LiteralPath $f -Raw | ConvertFrom-Json) 'reset'))
        if ($reset -gt [DateTimeOffset]::UtcNow) { $script:RateLimit.Hit = $true; $script:RateLimit.Reset = $reset }
    } catch { $null = $_ }
}

function Test-RateLimitResponse($Resp) {
    if ($Resp.Status -eq 429) { return $true }
    if ($Resp.Status -ne 403) { return $false }
    $rem = $Resp['RateRemaining']
    if ($null -ne $rem -and $rem -eq 0) { return $true }
    return ((Get-HttpText $Resp) -match 'rate limit')
}

function Set-RateLimited($Resp) {
    $reset = $Resp['RateReset']
    $when = if ($reset) { [DateTimeOffset](ConvertFrom-UnixTime ([long]$reset)) } else { [DateTimeOffset]::UtcNow.AddMinutes(10) }
    $script:RateLimit.Hit = $true
    $script:RateLimit.Reset = $when
    $f = Get-RateLimitFile
    if ($f) {
        try {
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f)
            [System.IO.File]::WriteAllText($f, (@{ reset = $when.ToString('o') } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding $false))
        } catch { $null = $_ }
    }
}

function Get-Attestations([string]$Repo, [string]$Sha256) {
    $cached = Read-LookupCache $Repo $Sha256
    if ($cached) { return $cached }
    Import-RateLimitFile
    if ($script:RateLimit.Hit) {
        $script:RateLimit.Limited++
        return @{ State = 'error'; Items = @(); Detail = 'lookup skipped: the GitHub API limit was reached' }
    }
    $wasHit = $script:RateLimit.Hit
    $r = Get-AttestationsLive $Repo $Sha256
    if ($r.State -in 'ok', 'none') { Write-LookupCache $Repo $Sha256 $r }
    elseif ($script:RateLimit.Hit -and -not $wasHit) { $script:RateLimit.Limited++ }
    return $r
}

function Get-AttestationsLive([string]$Repo, [string]$Sha256) {
    $items = New-Object System.Collections.Generic.List[object]
    $page = 1
    while ($true) {
        $uri = "https://api.github.com/repos/$Repo/attestations/sha256:$Sha256" + "?per_page=100&page=$page"
        $resp = Invoke-Http $uri $true
        if ($resp.Status -eq 404 -and $page -eq 1) { return @{ State = 'none'; Items = @(); Detail = '' } }
        if ($resp.Status -ne 200) {
            $why = if ($resp.Error) { $resp.Error } else { "HTTP $($resp.Status)" }
            if (Test-RateLimitResponse $resp) { Set-RateLimited $resp; $why += ' (GitHub API limit reached)' }
            elseif ($resp.Status -in 403, 429) { $why += ' (rate limit or access; set a token with: scoop config gh_token <token>)' }
            return @{ State = 'error'; Items = @(); Detail = "lookup failed: $why" }
        }
        try {
            $doc = (Get-HttpText $resp) | ConvertFrom-Json
        } catch {
            return @{ State = 'error'; Items = @(); Detail = 'lookup failed: response is not JSON' }
        }
        foreach ($a in @(Get-PropValue $doc 'attestations')) { $items.Add($a) }
        if ($resp.Link -notmatch 'rel="next"') { break }
        $page++
        if ($page -gt 20) { return @{ State = 'error'; Items = @(); Detail = 'lookup failed: more than 20 pages' } }
    }
    if ($items.Count -eq 0) { return @{ State = 'none'; Items = @(); Detail = '' } }
    return @{ State = 'ok'; Items = $items.ToArray(); Detail = '' }
}

function Resolve-RepoName([string]$Repo) {
    $resp = Invoke-Http "https://api.github.com/repos/$Repo" $true
    if ($resp.Status -ne 200) { return $null }
    try { return ([string](Get-PropValue ((Get-HttpText $resp) | ConvertFrom-Json) 'full_name')).ToLowerInvariant() } catch { return $null }
}

function Get-LookupVerdict([string]$Repo, [string]$Sha256) {
    $res = @{ Verdict = 'error'; Detail = ''; CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null; Bundles = @() }
    $lookup = Get-Attestations $Repo $Sha256
    if ($lookup.State -eq 'error') { $res.Detail = $lookup.Detail; return $res }
    if ($lookup.State -eq 'none') { $res.Verdict = 'not-attested'; return $res }
    $parsed = @($lookup.Items | ForEach-Object { Read-Attestation $_ $Sha256 })
    $readable = @($parsed | Where-Object { -not $_.Error })
    if ($readable.Count -eq 0) {
        $res.Detail = 'attestation found but unreadable: ' + (($parsed | ForEach-Object { $_.Error } | Select-Object -Unique) -join '; ')
        return $res
    }
    $bad = @($readable | Where-Object { -not $_.SubjectMatches })
    if ($bad.Count -gt 0) {
        $res.Detail = 'statement subject does not contain the manifest sha256'
        return $res
    }
    $want = $Repo.ToLowerInvariant()
    $hit = @($readable | Where-Object { $_.CertRepo -and $_.CertRepo.ToLowerInvariant() -eq $want }) | Select-Object -First 1
    if ($hit) {
        $res.Verdict = 'attested-by-repo'
        $res.CertRepo = $hit.CertRepo; $res.Workflow = $hit.Workflow; $res.Commit = $hit.Commit; $res.Ref = $hit.Ref; $res.SignedAt = $hit.SignedAt
        $res.Bundles = @($readable | Where-Object { $_.CertRepo -and $_.CertRepo.ToLowerInvariant() -eq $want } | ForEach-Object { $_.Bundle })
        return $res
    }
    $other = @($readable | Where-Object { $_.CertRepo })
    if ($other.Count -gt 0) {
        $names = @($other | ForEach-Object { $_.CertRepo } | Select-Object -Unique)
        $now = Resolve-RepoName $Repo
        foreach ($n in $names) {
            $theirs = Resolve-RepoName $n
            if ($now -and $theirs -and $now -eq $theirs) {
                $o = $other | Where-Object { $_.CertRepo -eq $n } | Select-Object -First 1
                $res.Verdict = 'attested-by-repo'
                $res.CertRepo = $o.CertRepo; $res.Workflow = $o.Workflow; $res.Commit = $o.Commit; $res.Ref = $o.Ref; $res.SignedAt = $o.SignedAt
                $res.Bundles = @($other | Where-Object { $_.CertRepo -eq $n } | ForEach-Object { $_.Bundle })
                $res.Detail = "repo renamed or transferred: certificate names $n"
                return $res
            }
        }
        $res.Verdict = 'mismatch'
        $res.CertRepo = ($names -join ',')
        $res.Detail = "certificate names $($res.CertRepo), URL names $Repo"
        return $res
    }
    if (@($readable | Where-Object { $_.ReleaseAttester }).Count -gt 0) {
        $res.Verdict = 'release-attestation-only'
        $res.Detail = 'GitHub release attestation; the certificate has no repo field'
        return $res
    }
    $res.Detail = 'attestation found but its certificate names no repo'
    return $res
}

# ---------------------------------------------------------------- file checks

function Get-FileDescriptor([string]$Url, $Hash) {
    $d = @{ Url = $Url; Asset = $null; Repo = $null; Tag = $null; Sha256 = $null; NotApplicable = $null }
    $clean = ($Url -split '#')[0]
    if ($clean -match '^https?://github\.com/([^/]+)/([^/]+)/releases/download/([^/]+)/([^/?]+)') {
        $d.Repo = "$($Matches[1])/$($Matches[2])"
        $d.Tag = [Uri]::UnescapeDataString($Matches[3])
        $d.Asset = [Uri]::UnescapeDataString($Matches[4])
    } else {
        $d.NotApplicable = 'not a GitHub release download URL'
        $d.Asset = ($clean -split '/')[-1]
    }
    $h = if ($null -eq $Hash) { '' } else { ([string]$Hash).ToLowerInvariant() }
    if ($h -match '^(sha256:)?([0-9a-f]{64})$') {
        $d.Sha256 = $Matches[2]
    } elseif (-not $d.NotApplicable) {
        $d.NotApplicable = if ($h) { 'manifest hash is not sha256' } else { 'manifest has no hash' }
    }
    return $d
}

function Find-CachedFile([string]$CacheDir, [string]$App, [string]$Version, [string]$Sha256) {
    if (-not $CacheDir -or -not (Test-Path -LiteralPath $CacheDir)) { return @{ Path = $null; Note = $null } }
    $note = $null
    foreach ($f in @(Get-ChildItem -LiteralPath $CacheDir -File -Filter "$App#$Version#*" -ErrorAction SilentlyContinue)) {
        $actual = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -eq $Sha256) { return @{ Path = $f.FullName; Note = $null } }
        $note = "cached file $($f.Name) has a different sha256, not used"
    }
    return @{ Path = $null; Note = $note }
}

function New-FileVerification {
    return @{ Ran = $false; Ok = $false; Unavailable = $false; Backend = $null; BackendVersion = $null; Detail = ''; CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null }
}

function New-MissingVerifier([string]$Backend, [string]$Why) {
    $r = New-FileVerification
    $r.Ran = $true; $r.Backend = $Backend; $r.Unavailable = $true; $r.Detail = $Why
    return $r
}

function Invoke-FileVerification($Descriptor, [string]$Path) {
    $state = Get-VerifierState
    $choice = $script:VerifierChoice
    $ghReady = $state.Gh -and $state.GhLoggedIn
    $r = New-FileVerification
    if ($choice -eq 'native') { return $r }
    if ($choice -eq 'sigstore-shell-cli' -and -not $state.Ssc) { return (New-MissingVerifier 'sigstore-shell-cli' 'sigstore-shell-cli is not installed') }
    if ($choice -eq 'gh' -and -not $ghReady) { return (New-MissingVerifier 'gh attestation verify' $(if ($state.Gh) { 'gh is not logged in (run: gh auth login)' } else { 'gh is not installed' })) }
    if ($state.Ssc -and $choice -in 'auto', 'sigstore-shell-cli') {
        $r.Ran = $true; $r.Backend = 'sigstore-shell-cli'; $r.BackendVersion = $state.SscVersion
        $s = Invoke-Ssc @('verify', $Path, '--repo', $Descriptor.Repo)
        if ($s.ExitCode -eq 0) { $r.Ok = $true }
        else {
            $r.Detail = "exit $($s.ExitCode): " + (Get-FirstLines ($s.Stdout + "`n" + $s.Stderr) 2)
            if ($s.ExitCode -notin 11, 13) { $r.Unavailable = $true }
        }
        if (-not ($r.Unavailable -and $ghReady -and $choice -eq 'auto')) { return $r }
        $r = New-FileVerification
    }
    if ($ghReady -and $choice -in 'auto', 'gh') {
        $r.Ran = $true; $r.Backend = 'gh attestation verify'; $r.BackendVersion = $state.GhVersion
        $g = Invoke-Gh @('attestation', 'verify', $Path, '--repo', $Descriptor.Repo, '--format', 'json')
        if ($g.ExitCode -eq 0) {
            try {
                $first = @($g.Stdout | ConvertFrom-Json)[0]
                $c = Get-PropValue (Get-PropValue (Get-PropValue $first 'verificationResult') 'signature') 'certificate'
                $uri = [string](Get-PropValue $c 'sourceRepositoryURI')
                if ($uri -match '^https://github\.com/([^/]+/[^/]+?)(\.git)?/?$') { $r.CertRepo = $Matches[1] }
                $r.Workflow = Get-PropValue $c 'buildSignerURI'
                $r.Commit = Get-PropValue $c 'sourceRepositoryDigest'
                $r.Ref = Get-PropValue $c 'sourceRepositoryRef'
                $ts = @(Get-PropValue (Get-PropValue $first 'verificationResult') 'verifiedTimestamps')
                if ($ts.Count -gt 0) { $r.SignedAt = ConvertTo-UtcIso (Get-PropValue $ts[0] 'timestamp') }
            } catch {
                $r.Detail = 'gh verified the file but its JSON was not readable'
            }
            if ($r.CertRepo -and $r.CertRepo.ToLowerInvariant() -eq $Descriptor.Repo.ToLowerInvariant()) { $r.Ok = $true }
            elseif ($r.CertRepo) { $r.Detail = "gh verified a certificate for $($r.CertRepo), URL names $($Descriptor.Repo)" }
        } else {
            $r.Detail = Get-FirstLines ($g.Stdout + "`n" + $g.Stderr) 2
        }
        return $r
    }
    return $r
}

function Invoke-ReleaseVerification($Descriptor, [string]$Path) {
    $state = Get-VerifierState
    if (-not ($state.Gh -and $state.GhLoggedIn)) { return @{ Ran = $false; Ok = $false; Detail = '' } }
    $g = Invoke-Gh @('release', 'verify-asset', $Descriptor.Tag, $Path, '-R', $Descriptor.Repo)
    if ($g.ExitCode -eq 0) { return @{ Ran = $true; Ok = $true; Detail = '' } }
    return @{ Ran = $true; Ok = $false; Detail = Get-FirstLines ($g.Stdout + "`n" + $g.Stderr) 2 }
}

function Test-File($Descriptor, [string]$Arch, [string]$CacheDir, [string]$App, [string]$Version, [string]$File = '', [string]$Bundle = '') {
    $res = [ordered]@{
        url = $Descriptor.Url; asset = $Descriptor.Asset; architecture = $Arch; sha256 = $Descriptor.Sha256; repo = $Descriptor.Repo
        verdict = 'error'; verified = $false; file_checked = $false; backend = 'lookup'; backend_version = $null
        certificate_repo = $null; workflow = $null; commit = $null; ref = $null; signed_at = $null; detail = ''
    }
    if ($Descriptor.NotApplicable) {
        $res.verdict = 'not-applicable'; $res.backend = $null; $res.detail = $Descriptor.NotApplicable
        return $res
    }
    $cached = if ($File) { @{ Path = $(if (Test-Path -LiteralPath $File) { $File } else { $null }); Note = $null } } else { Find-CachedFile $CacheDir $App $Version $Descriptor.Sha256 }

    # a bundle the publisher ships with the release needs no API request
    $bundleNote = $null
    if (($Bundle -and $script:VerifierChoice -in 'auto', 'native') -or (Test-ReleaseBundlesWanted)) {
        $rb = Get-ReleaseBundle $Descriptor $Bundle
        if ($rb -and $rb.Error) {
            $bundleNote = "release bundle $($rb.Name) $($rb.Error)"
        } elseif ($rb) {
            $n = Invoke-NativeVerification @($rb.Bundle) $Descriptor.Sha256 $Descriptor.Repo
            if ($n.State -eq 'verified') {
                $res.verdict = 'attested-by-repo'; $res.verified = $true; $res.file_checked = [bool]$cached.Path
                $res.backend = 'native PowerShell check (release bundle)'; $res.backend_version = $null
                $res.certificate_repo = $n.CertRepo; $res.workflow = $n.Workflow; $res.commit = $n.Commit; $res.ref = $n.Ref; $res.signed_at = $n.SignedAt
                if ($cached.Note) { $res.detail = $cached.Note }
                return $res
            } elseif ($n.State -eq 'failed') {
                $res.verdict = 'verification-failed'; $res.backend = 'native PowerShell check (release bundle)'
                $res.detail = "release bundle $($rb.Name) failed: $($n.Detail)"
                return $res
            }
            $bundleNote = "release bundle $($rb.Name) could not be verified ($($n.Detail))"
        }
    }

    $look = Get-LookupVerdict $Descriptor.Repo $Descriptor.Sha256
    $res.verdict = $look.Verdict; $res.detail = $look.Detail
    $res.certificate_repo = $look.CertRepo; $res.workflow = $look.Workflow; $res.commit = $look.Commit; $res.ref = $look.Ref; $res.signed_at = $look.SignedAt

    if ($cached.Note) { $res.detail = (($res.detail, $cached.Note) | Where-Object { $_ }) -join '; ' }
    if ($bundleNote -and $look.Verdict -ne 'attested-by-repo') { $res.detail = (($res.detail, $bundleNote) | Where-Object { $_ }) -join '; ' }
    if ($look.Verdict -eq 'attested-by-repo') {
        $nativeNote = $null
        if (Test-NativeWanted) {
            $n = Invoke-NativeVerification $look.Bundles $Descriptor.Sha256 $look.CertRepo
            if ($n.State -eq 'verified') {
                $res.verified = $true; $res.file_checked = [bool]$cached.Path
                $res.backend = 'native PowerShell check'; $res.backend_version = $null
                $res.certificate_repo = $n.CertRepo; $res.workflow = $n.Workflow; $res.commit = $n.Commit; $res.ref = $n.Ref; $res.signed_at = $n.SignedAt
            } elseif ($n.State -eq 'failed') {
                $res.verdict = 'verification-failed'; $res.backend = 'native PowerShell check'
                $res.detail = (($res.detail, "native check failed: $($n.Detail)") | Where-Object { $_ }) -join '; '
            } else {
                $nativeNote = "native check could not verify it ($($n.Detail))"
            }
        }
        $v = New-FileVerification
        if (-not $res.verified -and $res.verdict -eq 'attested-by-repo') {
            if ($cached.Path) { $v = Invoke-FileVerification $Descriptor $cached.Path }
            if ($v.Ran) {
                $res.backend = $v.Backend; $res.backend_version = $v.BackendVersion
                if ($v.Ok) {
                    $res.verified = $true; $res.file_checked = $true
                    if ($v.CertRepo) { $res.certificate_repo = $v.CertRepo; $res.workflow = $v.Workflow; $res.commit = $v.Commit; $res.ref = $v.Ref; $res.signed_at = $v.SignedAt }
                } elseif (-not $v.Unavailable) {
                    $res.verdict = 'verification-failed'
                    $res.detail = (($res.detail, "$($v.Backend) failed: $($v.Detail)") | Where-Object { $_ }) -join '; '
                }
            }
        }
        if (-not $res.verified -and $res.verdict -eq 'attested-by-repo') {
            if ($nativeNote) { $res.detail = (($res.detail, $nativeNote) | Where-Object { $_ }) -join '; ' }
            if ($v.Ran -and $v.Unavailable) {
                $res.detail = (($res.detail, "$($v.Backend) could not check the file, so it is not verified ($($v.Detail))") | Where-Object { $_ }) -join '; '
            }
        }
    } elseif ($look.Verdict -eq 'release-attestation-only' -and $cached.Path -and $script:VerifierChoice -in 'auto', 'gh') {
        $v = Invoke-ReleaseVerification $Descriptor $cached.Path
        if ($v.Ran) {
            $res.backend = 'gh release verify-asset'; $res.backend_version = (Get-VerifierState).GhVersion
            if ($v.Ok) { $res.verified = $true; $res.file_checked = $true } else { $res.verdict = 'verification-failed'; $res.detail = "gh release verify-asset failed: $($v.Detail)" }
        }
    }
    return $res
}

# ---------------------------------------------------------------- policy, output, receipt

function Get-PolicyFailures($Results, [string]$Policy, [bool]$Strict, [bool]$Require) {
    if ($Policy -ne 'enforce') { return @() }
    $bad = foreach ($r in $Results) {
        switch ($r.verdict) {
            'mismatch' { $r; break }
            'verification-failed' { $r; break }
            { $_ -in 'attested-by-repo', 'release-attestation-only' } {
                if ($r['verified'] -ne $true) {
                    $why = if ($r['backend'] -eq 'lookup') { 'enforce needs a verified signature; no verifier ran (install gh and run gh auth login)' } else { 'enforce needs a verified signature' }
                    $r['detail'] = (($r['detail'], $why) | Where-Object { $_ }) -join '; '
                    $r
                } elseif ($Require -and $r.verdict -eq 'release-attestation-only') { $r }
                break
            }
            'error' { if ($Strict) { $r }; break }
            'not-attested' { if ($Require) { $r }; break }
            default { }
        }
    }
    return @($bad)
}

$script:VerdictMeaning = @{
    'attested-by-repo'         = 'built by the repo named in the download URL'
    'release-attestation-only' = 'GitHub release attestation only, no build provenance'
    'not-attested'             = 'no attestation found for this file'
    'mismatch'                 = 'built by a different repo than the URL names'
    'verification-failed'      = 'the attestation did not verify'
    'error'                    = 'could not check'
    'not-applicable'           = 'not a GitHub release download'
}

function Write-RateLimitNote {
    $when = if ($script:RateLimit.Reset) { " (resets at $($script:RateLimit.Reset.UtcDateTime.ToString('HH:mm')) UTC)" } else { '' }
    $hint = if ($script:Token) { "A token ($($script:TokenFrom)) was already in use." } else { "Set a token with 'scoop config gh_token <token>' to go from 60 to 5000 requests an hour." }
    Write-Prov ''
    Write-Prov "note: the GitHub API limit was reached$when; $($script:RateLimit.Limited) file(s) were not looked up. $hint" 'Yellow'
}

function Write-Result($R) {
    $color = switch ($R.verdict) {
        'attested-by-repo' { 'Green' }
        'release-attestation-only' { 'Yellow' }
        'not-attested' { 'Yellow' }
        'not-applicable' { 'DarkGray' }
        default { 'Red' }
    }
    $meaning = $script:VerdictMeaning[[string]$R.verdict]
    Write-Prov ''
    Write-Prov $(if ($meaning) { "$($R.verdict): $meaning" } else { [string]$R.verdict }) $color
    $name = if ($R.asset) { $R.asset } else { $R.url }
    Write-Prov ("  file       {0} [{1}]" -f $name, $R.architecture)
    $urlRepo = if ($R.repo) { [string]$R.repo } else { $null }
    $certRepo = if ($R.certificate_repo) { [string]$R.certificate_repo } else { $null }
    if ($certRepo -and $urlRepo -and $certRepo.ToLowerInvariant() -eq $urlRepo.ToLowerInvariant()) {
        Write-Prov "  built by   $certRepo (the repo in the URL)"
    } else {
        if ($urlRepo) { Write-Prov "  URL repo   $urlRepo" }
        if ($certRepo) { Write-Prov "  built by   $certRepo" }
    }
    if ($R.workflow) {
        $wf = [string]$R.workflow
        if ($wf -match '^https://github\.com/[^/]+/[^/]+/(\.github/workflows/[^@]+)@(.+)$') { $wf = "$($Matches[1]) @ $($Matches[2])" }
        Write-Prov "  workflow   $wf"
    }
    if ($R.commit) { Write-Prov "  commit     $($R.commit.Substring(0, [Math]::Min(7, $R.commit.Length)))" }
    if ($R.signed_at) { Write-Prov "  signed at  $($R.signed_at)" }
    if ($R.verified) { Write-Prov ("  status     signature verified by $($R.backend)" + $(if ($R['file_checked']) { '' } else { ' for the manifest digest, file not hashed here' })) }
    elseif ($R.verdict -in 'attested-by-repo', 'release-attestation-only', 'mismatch') { Write-Prov '  status     lookup by digest only, signature not verified' }
    if ($R.detail) { Write-Prov "  note       $($R.detail)" }
}

function Get-InstalledArchitecture([string]$VersionDir) {
    foreach ($n in 'scoop-install.json', 'install.json') {
        $p = Join-Path $VersionDir $n
        if (Test-Path -LiteralPath $p) {
            try {
                $a = Get-PropValue (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) 'architecture'
                if ($a) { return [string]$a }
            } catch { $null = $_ }
        }
    }
    if ([Environment]::GetEnvironmentVariable('ProgramFiles(Arm)')) { return 'arm64' }
    if ([Environment]::Is64BitOperatingSystem) { return '64bit' }
    return '32bit'
}

function Get-ArchValue($Manifest, [string]$Arch, [string]$Prop) {
    $v = Get-PropValue (Get-PropValue (Get-PropValue $Manifest 'architecture') $Arch) $Prop
    if ($v) { return $v }
    return Get-PropValue $Manifest $Prop
}

function Get-ManifestFiles($Manifest, [string[]]$Archs) {
    $seen = @{}
    foreach ($arch in $Archs) {
        $urls = @(Get-ArchValue $Manifest $arch 'url')
        $hashes = @(Get-ArchValue $Manifest $arch 'hash')
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $u = [string]$urls[$i]
            if (-not $u) { continue }
            $h = if ($i -lt $hashes.Count) { $hashes[$i] } else { $null }
            $key = "$u|$h"
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [pscustomobject]@{ Architecture = $arch; Url = $u; Hash = $h }
        }
    }
}

function Write-StatusRow([string]$Label, [string]$Value, [string]$Color) {
    Write-Prov ("  {0,-20} {1}" -f $Label, $Value) $Color
}

function Invoke-Status($Opts) {
    $state = Get-VerifierState
    $token = Get-ApiToken
    $tokenFrom = $script:TokenFrom
    $cacheDir = Get-LookupCacheDir
    $psv = $PSVersionTable.PSVersion.ToString()
    $edition = if ($PSVersionTable.PSEdition) { $PSVersionTable.PSEdition } else { 'Desktop' }
    $root = Get-ScoopRoot $Opts.Global
    $rootFound = Test-Path -LiteralPath (Join-Path $root 'apps')
    $scoopCmd = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
    $policy = [string](Get-ProvConfig 'provenance' 'off')
    $nativeOn = Test-NativeEnabled
    $nativeOk = Test-NativeSupport
    $choice = $script:VerifierChoice
    if ($choice -eq 'sigstore-shell-cli') { $verify = if ($state.Ssc) { 'sigstore-shell-cli' } else { $null } }
    elseif ($choice -eq 'gh') { $verify = if ($state.Gh -and $state.GhLoggedIn) { 'gh attestation verify' } else { $null } }
    elseif ($choice -eq 'native') { $verify = if ($nativeOk) { 'native PowerShell check' } else { $null } }
    else { $verify = if ($nativeOn -and $nativeOk) { 'native PowerShell check' } elseif ($state.Ssc) { 'sigstore-shell-cli' } elseif ($state.Gh -and $state.GhLoggedIn) { 'gh attestation verify' } else { $null } }

    $api = @{ Reachable = $false; Limit = $null; Remaining = $null; Detail = $null }
    $resp = Invoke-Http 'https://api.github.com/rate_limit' $true
    if ($resp.Error) { $api.Detail = $resp.Error }
    elseif ($resp.Status -eq 200) {
        $api.Reachable = $true
        try {
            $core = Get-PropValue (Get-PropValue (Get-HttpText $resp | ConvertFrom-Json) 'resources') 'core'
            $api.Limit = Get-PropValue $core 'limit'
            $api.Remaining = Get-PropValue $core 'remaining'
        } catch { $api.Detail = 'rate limit answer not readable' }
    } else { $api.Detail = "HTTP $($resp.Status)" }

    $report = [ordered]@{
        tool = [ordered]@{ name = $script:ToolName; version = $script:ToolVersion }
        powershell = [ordered]@{ version = $psv; edition = $edition }
        scoop = [ordered]@{ command_found = $scoopCmd; root = $root; root_has_apps = $rootFound; provenance_policy = $policy }
        gh = [ordered]@{ found = $state.Gh; version = $state.GhVersion; logged_in = $state.GhLoggedIn }
        sigstore_shell_cli = [ordered]@{ found = $state.Ssc; version = $state.SscVersion }
        verifier_choice = $choice
        lookup_cache = [ordered]@{ enabled = [bool]$cacheDir; dir = $cacheDir }
        native_check = [ordered]@{ enabled = $nativeOn; usable = $nativeOk; detail = $script:NativeSupportWhy }
        api_token = $tokenFrom
        github_api = [ordered]@{ reachable = $api.Reachable; limit = $api.Limit; remaining = $api.Remaining; detail = $api.Detail }
        signature_verification = $verify
    }
    if ($Opts.Json) {
        $report | ConvertTo-Json -Depth 5
    } else {
        $ok = 'Green'; $no = 'Yellow'
        Write-Prov "scoop-provenance $($script:ToolVersion) on PowerShell $psv ($edition)"
        Write-StatusRow 'scoop command' $(if ($scoopCmd) { 'found' } else { 'not found (standalone use is fine)' }) $(if ($scoopCmd) { $ok } else { $no })
        Write-StatusRow 'scoop root' ("{0} ({1}), policy '{2}'" -f $root, $(if ($rootFound) { 'has apps' } else { 'no apps folder' }), $policy) $(if ($rootFound) { $ok } else { $no })
        Write-StatusRow 'verifier' $(if ($choice -eq 'auto') { 'auto: the native check, then sigstore-shell-cli, then gh' } else { "$choice only" }) $ok
        Write-StatusRow 'native check' $(if (-not $nativeOn) { "off ('scoop config provenance_native true' turns it on)" } elseif ($nativeOk) { 'built in (Sigstore public good roots)' } else { "NOT usable ($($script:NativeSupportWhy))" }) $(if ($nativeOn -and $nativeOk) { $ok } else { $no })
        Write-StatusRow 'sigstore-shell-cli' $(if ($state.Ssc) { "found $($state.SscVersion)" } else { 'not found' }) $(if ($state.Ssc) { $ok } else { $no })
        Write-StatusRow 'gh' $(if (-not $state.Gh) { 'not found' } elseif ($state.GhLoggedIn) { "$($state.GhVersion), logged in" } else { "$($state.GhVersion), NOT logged in (gh auth login)" }) $(if ($state.Gh -and $state.GhLoggedIn) { $ok } else { $no })
        Write-StatusRow 'lookup cache' $(if ($cacheDir) { "on, $cacheDir" } else { 'off' }) $ok
        Write-StatusRow 'github api' $(if ($api.Reachable) { "reachable, $($api.Remaining) of $($api.Limit) requests left, token from $(if ($tokenFrom) { $tokenFrom } else { 'none (unauthenticated)' })" } else { "NOT reachable ($($api.Detail))" }) $(if ($api.Reachable) { $ok } else { 'Red' })
        if ($verify) { Write-Prov "  signature checks via $verify" $ok }
        else { Write-Prov '  signature checks: none available, results would be lookups by digest only' $no }
    }
    if ($api.Reachable -and $verify) { return 0 }
    return 1
}

function Get-PolicySettings($Override) {
    $policy = if ($Override) { [string]$Override } else { [string](Get-ProvConfig 'provenance' 'off') }
    $policy = $policy.ToLowerInvariant()
    if ($policy -notin 'off', 'warn', 'enforce') {
        Write-Prov "scoop provenance: unknown policy '$policy', using 'off'" 'Yellow'
        $policy = 'off'
    }
    return @{
        Policy = $policy
        Strict = (ConvertTo-Bool (Get-ProvConfig 'provenance_strict' $false))
        Require = (ConvertTo-Bool (Get-ProvConfig 'provenance_require' $false))
    }
}

function Write-ResultLine($R) {
    $color = switch ($R.verdict) {
        'attested-by-repo' { 'Green' }
        'release-attestation-only' { 'Yellow' }
        'not-attested' { 'Yellow' }
        'not-applicable' { 'DarkGray' }
        default { 'Red' }
    }
    $how = if ($R.verified) { "signature verified by $($R.backend)" } else { 'signature not verified' }
    $by = if ($R.certificate_repo) { [string]$R.certificate_repo } else { [string]$R.repo }
    $text = switch ($R.verdict) {
        'attested-by-repo' { "built by $by, $how" }
        'release-attestation-only' { "GitHub release attestation only, $how" }
        'not-attested' { 'no attestation found for this file' }
        'mismatch' { "built by $by, not the repo named in the URL, $how" }
        'verification-failed' { 'the attestation did not verify' }
        'error' { 'could not check' }
        'not-applicable' { if ($R.detail) { [string]$R.detail } else { 'not a GitHub release download' } }
        default { [string]$R.verdict }
    }
    Write-Prov "provenance: $text" $color
    if ($R.detail -and $R.verdict -notin 'not-applicable', 'not-attested') { Write-Prov "            $($R.detail)" }
}

function Invoke-CheckFile($Opts) {
    if (-not $Opts.File -or -not $Opts.Url -or -not $Opts.Sha256) {
        Write-Prov 'scoop provenance: check-file needs <file>, --url and --sha256' 'Red'
        Show-Usage
        return 1
    }
    $pol = Get-PolicySettings $Opts.Policy
    $res = Test-File (Get-FileDescriptor $Opts.Url $Opts.Sha256) '-' $null '' '' $Opts.File $(if ($Opts.Bundle) { [string]$Opts.Bundle } else { '' })
    $failures = @(Get-PolicyFailures @($res) $pol.Policy $pol.Strict $pol.Require)
    if ($Opts.Json) { $res | ConvertTo-Json -Depth 8 } else { Write-ResultLine $res }
    if ($failures.Count -gt 0) { return 2 }
    return 0
}

function Invoke-Provenance($Argv) {
    $o = Read-Args $Argv
    if ($o.Help) { Show-Usage; return 0 }
    Reset-RateLimitState
    $choice = Resolve-VerifierChoice $o.Verifier
    if (-not $choice) {
        $given = if ($o.Verifier) { $o.Verifier } else { [string](Get-ProvConfig 'provenance_verifier' 'auto') }
        Write-Prov "scoop provenance: unknown verifier '$given'. Use auto, sigstore-shell-cli, gh or native." 'Red'
        Show-Usage
        return 1
    }
    $script:VerifierChoice = $choice
    if ($o.App -eq 'status' -and -not $o.Bad) { return Invoke-Status $o }
    if ($o.App -eq 'check-file' -and -not $o.Bad) { return Invoke-CheckFile $o }
    if ($o.Bad -or -not $o.App) {
        $why = if ($o.Bad) { $o.Bad } else { '<app> missing' }
        Write-Prov "scoop provenance: $why" 'Red'
        Show-Usage
        return 1
    }

    $pol = Get-PolicySettings $o.Policy
    $policy = $pol.Policy; $strict = $pol.Strict; $require = $pol.Require

    $root = Get-ScoopRoot $o.Global
    $appDir = Join-Path (Join-Path $root 'apps') $o.App
    $currentManifest = Join-Path (Join-Path $appDir 'current') 'scoop-manifest.json'
    if (-not (Test-Path -LiteralPath $currentManifest)) {
        $where = if ($o.Global) { ' globally' } else { '' }
        Write-Prov "scoop provenance: '$($o.App)' isn't installed$where." 'Red'
        return 1
    }
    $manifest = Get-Content -LiteralPath $currentManifest -Raw | ConvertFrom-Json
    $version = [string](Get-PropValue $manifest 'version')
    $versionDir = Join-Path $appDir $version
    if (-not (Test-Path -LiteralPath $versionDir)) { $versionDir = Join-Path $appDir 'current' }

    if ($o.All) {
        $names = @()
        $archSection = Get-PropValue $manifest 'architecture'
        if ($archSection) { $names = @($archSection.PSObject.Properties.Name) }
        $archs = if ($names.Count -gt 0) { $names } else { @('any') }
    } else {
        $archs = @(Get-InstalledArchitecture $versionDir)
    }
    $files = @(Get-ManifestFiles $manifest $archs)
    if ($files.Count -eq 0) {
        Write-Prov "scoop provenance: no download URL in the manifest of '$($o.App)' for $($archs -join ', ')." 'Red'
        return 1
    }

    $cacheDir = Get-CacheDir $root
    $results = @()
    foreach ($f in $files) {
        $results += ,(Test-File (Get-FileDescriptor $f.Url $f.Hash) $f.Architecture $cacheDir $o.App $version)
    }

    $failures = @(Get-PolicyFailures $results $policy $strict $require)
    $state = Get-VerifierState

    $receipt = [ordered]@{
        schema = 1
        app = $o.App
        version = $version
        checked_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        policy = $policy
        tool = [ordered]@{ name = $script:ToolName; version = $script:ToolVersion }
        note = 'Local record of one check. A live lookup is stronger; files with verified=false were matched by digest only.'
        files = $results
    }

    if ($o.Json) {
        $receipt | ConvertTo-Json -Depth 8
    } else {
        Write-Prov "Provenance of $($o.App) $version (policy: $policy)" 'Cyan'
        $nativeReady = (Test-NativeEnabled) -and (Test-NativeSupport)
        if ($state.Gh -and -not $state.GhLoggedIn -and -not $state.Ssc -and -not $nativeReady) {
            Write-Prov '  note: gh is installed but not logged in, so signatures are not verified. Run: gh auth login' 'Yellow'
        } elseif (-not $state.Gh -and -not $state.Ssc -and -not $nativeReady) {
            Write-Prov '  note: no verifier found (gh or sigstore-shell-cli), so results are lookups by digest only.' 'Yellow'
        }
        foreach ($r in $results) { Write-Result $r }
        if ($script:RateLimit.Limited -gt 0) { Write-RateLimitNote }
    }

    if (-not $o.NoReceipt) {
        $path = Join-Path $versionDir 'provenance.json'
        try {
            [System.IO.File]::WriteAllText($path, ($receipt | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding $false))
            if (-not $o.Json) { Write-Prov ''; Write-Prov "Receipt: $path" 'DarkGray' }
        } catch {
            Write-Prov "  could not write the receipt: $($_.Exception.Message)" 'Yellow'
        }
    }

    if ($failures.Count -gt 0) {
        if (-not $o.Json) { Write-Prov "provenance policy 'enforce': $($failures.Count) file(s) failed" 'Red' }
        return 2
    }
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    $out = @(Invoke-Provenance $args)
    for ($i = 0; $i -lt $out.Count - 1; $i++) { $out[$i] }
    exit $(if ($out.Count -gt 0) { [int]$out[$out.Count - 1] } else { 0 })
}
