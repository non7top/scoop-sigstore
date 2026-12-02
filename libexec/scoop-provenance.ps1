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
# without an attestation by the repo fail under 'enforce'.
#
# Signatures are verified only when a verifier ran (sigstore-shell-cli, else gh attestation verify)
# on the cached download. Without one the result is a lookup by digest and says so.

Set-StrictMode -Version 2.0

$script:ToolName = 'scoop-provenance'
$script:ToolVersion = '0.2.0' # x-release-please-version
$script:HttpClient = $null
$script:Token = $null
$script:TokenResolved = $false
$script:Verifier = $null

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
    $o = @{ App = $null; Global = $false; All = $false; Json = $false; NoReceipt = $false; Policy = $null; Help = $false; Bad = $null }
    $list = @($Argv)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $a = [string]$list[$i]
        switch -Regex ($a) {
            '^(-g|--global)$' { $o.Global = $true; break }
            '^(-a|--all)$' { $o.All = $true; break }
            '^--json$' { $o.Json = $true; break }
            '^--no-receipt$' { $o.NoReceipt = $true; break }
            '^(-h|--help|/\?)$' { $o.Help = $true; break }
            '^--policy=(.*)$' { $o.Policy = $Matches[1]; break }
            '^--policy$' { if ($i + 1 -lt $list.Count) { $i++; $o.Policy = [string]$list[$i] } else { $o.Bad = '--policy needs a value' }; break }
            '^-' { $o.Bad = "unknown option '$a'"; break }
            default { if ($null -eq $o.App) { $o.App = $a } else { $o.Bad = "unexpected argument '$a'" } }
        }
    }
    return $o
}

function Show-Usage {
    Write-Prov 'Usage: scoop provenance <app> [-g|--global] [-a|--all] [--json] [--no-receipt] [--policy off|warn|enforce]'
    Write-Prov '       scoop provenance status [--json]'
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
    $t = if ($env:GH_TOKEN) { $env:GH_TOKEN } elseif ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { $null }
    if (-not $t) {
        $st = Get-VerifierState
        if ($st.GhLoggedIn) {
            $r = Invoke-Gh @('auth', 'token')
            if ($r.ExitCode -eq 0 -and $r.Stdout.Trim()) { $t = $r.Stdout.Trim() }
        }
    }
    $script:Token = $t
    return $t
}

function Invoke-Http([string]$Uri, [bool]$Authenticated = $false) {
    if ($null -eq $script:HttpClient) {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { $null = $_ }
        Add-Type -AssemblyName System.Net.Http
        $script:HttpClient = New-Object System.Net.Http.HttpClient
        $script:HttpClient.Timeout = [TimeSpan]::FromSeconds(60)
    }
    $result = @{ Status = 0; Bytes = [byte[]]@(); Link = ''; Error = $null }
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
    $r = @{ CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null; ReleaseAttester = $false; SubjectMatches = $false; Source = 'inline'; Error = $null }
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
    $vm = Get-PropValue $bundle 'verificationMaterial'
    $b64 = Get-PropValue (Get-PropValue $vm 'certificate') 'rawBytes'
    if (-not $b64) {
        $chain = Get-PropValue (Get-PropValue $vm 'x509CertificateChain') 'certificates'
        if ($chain) { $b64 = Get-PropValue @($chain)[0] 'rawBytes' }
    }
    if ($b64) {
        try {
            $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,[Convert]::FromBase64String($b64))
            $uri = Get-FulcioText $cert '1.3.6.1.4.1.57264.1.12'
            if (-not $uri) {
                $legacy = Get-FulcioText $cert '1.3.6.1.4.1.57264.1.5'
                if ($legacy) { $uri = "https://github.com/$legacy" }
            }
            if ($uri -match '^https://github\.com/([^/]+/[^/]+?)(\.git)?/?$') { $r.CertRepo = $Matches[1] }
            $r.Workflow = Get-FulcioText $cert '1.3.6.1.4.1.57264.1.9'
            $r.Commit = Get-FulcioText $cert '1.3.6.1.4.1.57264.1.13'
            $r.Ref = Get-FulcioText $cert '1.3.6.1.4.1.57264.1.14'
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

# ---------------------------------------------------------------- lookup and verdict

function Get-Attestations([string]$Repo, [string]$Sha256) {
    $items = New-Object System.Collections.Generic.List[object]
    $page = 1
    while ($true) {
        $uri = "https://api.github.com/repos/$Repo/attestations/sha256:$Sha256" + "?per_page=100&page=$page"
        $resp = Invoke-Http $uri $true
        if ($resp.Status -eq 404 -and $page -eq 1) { return @{ State = 'none'; Items = @(); Detail = '' } }
        if ($resp.Status -ne 200) {
            $why = if ($resp.Error) { $resp.Error } else { "HTTP $($resp.Status)" }
            if ($resp.Status -in 403, 429) { $why += ' (rate limit or access; set GH_TOKEN or run: gh auth login)' }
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
    $res = @{ Verdict = 'error'; Detail = ''; CertRepo = $null; Workflow = $null; Commit = $null; Ref = $null; SignedAt = $null }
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

function Invoke-FileVerification($Descriptor, [string]$Path) {
    $state = Get-VerifierState
    $ghReady = $state.Gh -and $state.GhLoggedIn
    $r = New-FileVerification
    if ($state.Ssc) {
        $r.Ran = $true; $r.Backend = 'sigstore-shell-cli'; $r.BackendVersion = $state.SscVersion
        $s = Invoke-Ssc @('verify', $Path, '--repo', $Descriptor.Repo)
        if ($s.ExitCode -eq 0) { $r.Ok = $true }
        else {
            $r.Detail = "exit $($s.ExitCode): " + (Get-FirstLines ($s.Stdout + "`n" + $s.Stderr) 2)
            if ($s.ExitCode -notin 11, 13) { $r.Unavailable = $true }
        }
        if (-not ($r.Unavailable -and $ghReady)) { return $r }
        $r = New-FileVerification
    }
    if ($ghReady) {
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

function Test-File($Descriptor, [string]$Arch, [string]$CacheDir, [string]$App, [string]$Version) {
    $res = [ordered]@{
        url = $Descriptor.Url; asset = $Descriptor.Asset; architecture = $Arch; sha256 = $Descriptor.Sha256; repo = $Descriptor.Repo
        verdict = 'error'; verified = $false; backend = 'lookup'; backend_version = $null
        certificate_repo = $null; workflow = $null; commit = $null; ref = $null; signed_at = $null; detail = ''
    }
    if ($Descriptor.NotApplicable) {
        $res.verdict = 'not-applicable'; $res.backend = $null; $res.detail = $Descriptor.NotApplicable
        return $res
    }
    $look = Get-LookupVerdict $Descriptor.Repo $Descriptor.Sha256
    $res.verdict = $look.Verdict; $res.detail = $look.Detail
    $res.certificate_repo = $look.CertRepo; $res.workflow = $look.Workflow; $res.commit = $look.Commit; $res.ref = $look.Ref; $res.signed_at = $look.SignedAt

    $cached = Find-CachedFile $CacheDir $App $Version $Descriptor.Sha256
    if ($cached.Note) { $res.detail = (($res.detail, $cached.Note) | Where-Object { $_ }) -join '; ' }
    if (-not $cached.Path) { return $res }

    if ($look.Verdict -eq 'attested-by-repo') {
        $v = Invoke-FileVerification $Descriptor $cached.Path
        if ($v.Ran) {
            $res.backend = $v.Backend; $res.backend_version = $v.BackendVersion
            if ($v.Ok) {
                $res.verified = $true
                if ($v.CertRepo) { $res.certificate_repo = $v.CertRepo; $res.workflow = $v.Workflow; $res.commit = $v.Commit; $res.ref = $v.Ref; $res.signed_at = $v.SignedAt }
            } elseif ($v.Unavailable) {
                $res.detail = (($res.detail, "$($v.Backend) could not check the file, so it is not verified ($($v.Detail))") | Where-Object { $_ }) -join '; '
            } else {
                $res.verdict = 'verification-failed'
                $res.detail = (($res.detail, "$($v.Backend) failed: $($v.Detail)") | Where-Object { $_ }) -join '; '
            }
        }
    } elseif ($look.Verdict -eq 'release-attestation-only') {
        $v = Invoke-ReleaseVerification $Descriptor $cached.Path
        if ($v.Ran) {
            $res.backend = 'gh release verify-asset'; $res.backend_version = (Get-VerifierState).GhVersion
            if ($v.Ok) { $res.verified = $true } else { $res.verdict = 'verification-failed'; $res.detail = "gh release verify-asset failed: $($v.Detail)" }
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
    if ($R.verified) { Write-Prov "  status     signature verified by $($R.backend)" }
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

function Invoke-Status($Opts) {
    $state = Get-VerifierState
    $token = Get-ApiToken
    $tokenFrom = if ($env:GH_TOKEN) { 'GH_TOKEN' } elseif ($env:GITHUB_TOKEN) { 'GITHUB_TOKEN' } elseif ($token) { 'gh auth token' } else { $null }
    $psv = $PSVersionTable.PSVersion.ToString()
    $edition = if ($PSVersionTable.PSEdition) { $PSVersionTable.PSEdition } else { 'Desktop' }
    $root = Get-ScoopRoot $Opts.Global
    $rootFound = Test-Path -LiteralPath (Join-Path $root 'apps')
    $scoopCmd = [bool](Get-Command scoop -ErrorAction SilentlyContinue)
    $policy = [string](Get-ProvConfig 'provenance' 'off')
    $verify = if ($state.Ssc) { 'sigstore-shell-cli' } elseif ($state.Gh -and $state.GhLoggedIn) { 'gh attestation verify' } else { $null }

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
        api_token = $tokenFrom
        github_api = [ordered]@{ reachable = $api.Reachable; limit = $api.Limit; remaining = $api.Remaining; detail = $api.Detail }
        signature_verification = $verify
    }
    if ($Opts.Json) {
        $report | ConvertTo-Json -Depth 5
    } else {
        $ok = 'Green'; $no = 'Yellow'
        Write-Prov "scoop-provenance $($script:ToolVersion) on PowerShell $psv ($edition)"
        Write-Prov ("  scoop command    {0}" -f $(if ($scoopCmd) { 'found' } else { 'not found (standalone use is fine)' })) $(if ($scoopCmd) { $ok } else { $no })
        Write-Prov ("  scoop root       {0} ({1}), policy '{2}'" -f $root, $(if ($rootFound) { 'has apps' } else { 'no apps folder' }), $policy) $(if ($rootFound) { $ok } else { $no })
        Write-Prov ("  gh               {0}" -f $(if (-not $state.Gh) { 'not found' } elseif ($state.GhLoggedIn) { "$($state.GhVersion), logged in" } else { "$($state.GhVersion), NOT logged in (gh auth login)" })) $(if ($state.Gh -and $state.GhLoggedIn) { $ok } else { $no })
        Write-Prov ("  sigstore-shell-cli  {0}" -f $(if ($state.Ssc) { "found $($state.SscVersion)" } else { 'not found' })) $(if ($state.Ssc) { $ok } else { $no })
        Write-Prov ("  github api       {0}" -f $(if ($api.Reachable) { "reachable, $($api.Remaining) of $($api.Limit) requests left, token from $(if ($tokenFrom) { $tokenFrom } else { 'none (unauthenticated)' })" } else { "NOT reachable ($($api.Detail))" })) $(if ($api.Reachable) { $ok } else { 'Red' })
        if ($verify) { Write-Prov "  signature checks via $verify" $ok }
        else { Write-Prov '  signature checks: none available, results would be lookups by digest only' $no }
    }
    if ($api.Reachable -and $verify) { return 0 }
    return 1
}

function Invoke-Provenance($Argv) {
    $o = Read-Args $Argv
    if ($o.Help) { Show-Usage; return 0 }
    if ($o.App -eq 'status' -and -not $o.Bad) { return Invoke-Status $o }
    if ($o.Bad -or -not $o.App) {
        $why = if ($o.Bad) { $o.Bad } else { '<app> missing' }
        Write-Prov "scoop provenance: $why" 'Red'
        Show-Usage
        return 1
    }

    $policy = if ($o.Policy) { $o.Policy } else { [string](Get-ProvConfig 'provenance' 'off') }
    $policy = $policy.ToLowerInvariant()
    if ($policy -notin 'off', 'warn', 'enforce') {
        Write-Prov "scoop provenance: unknown policy '$policy', using 'off'" 'Yellow'
        $policy = 'off'
    }
    $strict = ConvertTo-Bool (Get-ProvConfig 'provenance_strict' $false)
    $require = ConvertTo-Bool (Get-ProvConfig 'provenance_require' $false)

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
        if ($state.Gh -and -not $state.GhLoggedIn -and -not $state.Ssc) {
            Write-Prov '  note: gh is installed but not logged in, so signatures are not verified. Run: gh auth login' 'Yellow'
        } elseif (-not $state.Gh -and -not $state.Ssc) {
            Write-Prov '  note: no verifier found (gh or sigstore-shell-cli), so results are lookups by digest only.' 'Yellow'
        }
        foreach ($r in $results) { Write-Result $r }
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
