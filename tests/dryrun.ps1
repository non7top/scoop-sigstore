# Offline checks for libexec/scoop-provenance.ps1: no Pester, no network. HTTP and gh are replaced
# by fixtures recorded from the real services. Run: pwsh -File tests/dryrun.ps1
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path (Join-Path $here '..') 'libexec/scoop-provenance.ps1')
$fx = Join-Path $here 'fixtures'

$RG = 'f418ae83e63046a94a7b5f3a44bf3a169f66e689164856ecee02547131c73931'
$GG = '6b83a091e29b40c1e674c9d0a02bf028e663dd4753bd057874dfcceff6676f7d'
$GH = '8813a72c899900afaa10e3fec8fbc64b908c89dbfe837e95ed2fa500fc140627'

$script:pass = 0
$script:fail = 0
function Check([string]$Name, $Cond, $Info) {
    if ($Cond) { $script:pass++; Write-Host "ok    $Name" } else { $script:fail++; Write-Host "FAIL  $Name  $Info" }
}
function Skip([string]$Name, [string]$Why) { Write-Host "skip  $Name ($Why)" }

function Read-Fx([string]$Name) { return ,[IO.File]::ReadAllBytes((Join-Path $fx $Name)) }
function New-Resp([int]$Status, $Body, [string]$Link = '') {
    $bytes = if ($Body -is [byte[]]) { $Body } else { [Text.Encoding]::UTF8.GetBytes([string]$Body) }
    return @{ Status = $Status; Bytes = $bytes; Link = $Link; Error = $null }
}

$script:Routes = @()
$script:HttpLog = @()
function Invoke-Http([string]$Uri, [bool]$Authenticated = $false) {
    $script:HttpLog += $Uri
    foreach ($r in $script:Routes) { if ($Uri -match $r.Pattern) { return $r.Response } }
    return (New-Resp 404 '{"message":"Not Found"}')
}
function Set-Routes($Routes) { $script:Routes = $Routes; $script:HttpLog = @() }
function Route([string]$Pattern, $Response) { return @{ Pattern = $Pattern; Response = $Response } }

$script:GhHandler = { param($a) @{ ExitCode = 1; Stdout = ''; Stderr = 'no handler' } }
function Invoke-Gh([string[]]$GhArgs) { & $script:GhHandler $GhArgs }
$script:SscHandler = { param($a) @{ ExitCode = 1; Stdout = ''; Stderr = 'no handler' } }
function Invoke-Ssc([string[]]$SscArgs) { & $script:SscHandler $SscArgs }
$script:NativeOn = $false
function Test-NativeEnabled { return $script:NativeOn }
function Reset-Verifiers { $script:Verifier = $null; $script:TokenResolved = $false; $script:Token = $null; $script:TokenFrom = $null }
$script:TestCacheDir = $null
function Get-LookupCacheDir { return $script:TestCacheDir }

$rgJson = [Text.Encoding]::UTF8.GetString((Read-Fx 'api-ripgrep.json'))
$ggJson = [Text.Encoding]::UTF8.GetString((Read-Fx 'api-gg-release.json'))
$nbJson = [Text.Encoding]::UTF8.GetString((Read-Fx 'api-gh-nullbundle.json'))
$ripgrepRoutes = @(Route "repos/BurntSushi/ripgrep/attestations/sha256:$RG" (New-Resp 200 $rgJson))

# ---- snappy and bundle decoding
$plain = Expand-Snappy (Read-Fx 'bundle.sn')
Check 'snappy: length from header' ($plain.Length -eq 6332) $plain.Length
$bundle = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
Check 'snappy: output is a sigstore bundle' ($bundle.mediaType -like 'application/vnd.dev.sigstore.bundle*') $bundle.mediaType
if ($env:PROV_DUMP_DIR) { [IO.File]::WriteAllBytes((Join-Path $env:PROV_DUMP_DIR 'bundle.json'), $plain) }

$rgDoc = $rgJson | ConvertFrom-Json
$a = Read-Attestation $rgDoc.attestations[0] $RG
Check 'cert: repo from Source Repository URI' ($a.CertRepo -eq 'BurntSushi/ripgrep') $a.CertRepo
Check 'cert: workflow' ($a.Workflow -eq 'https://github.com/BurntSushi/ripgrep/.github/workflows/release.yml@refs/tags/16.0.0') $a.Workflow
Check 'cert: commit' ($a.Commit -eq '669cb4c755db20b26c3af3d923c042ae224c7496') $a.Commit
Check 'cert: ref' ($a.Ref -eq 'refs/tags/16.0.0') $a.Ref
Check 'cert: signed_at from NotBefore' ($a.SignedAt -eq '2026-11-22T22:56:46Z') $a.SignedAt
Check 'cert: statement subject matches digest' $a.SubjectMatches
Check 'cert: not a release attester' (-not $a.ReleaseAttester)
Check 'cert: no error' ($null -eq $a.Error) $a.Error

$ggDoc = $ggJson | ConvertFrom-Json
$g = Read-Attestation $ggDoc.attestations[0] $GG
Check 'release attester: detected' $g.ReleaseAttester
Check 'release attester: no repo in certificate' ($null -eq $g.CertRepo) $g.CertRepo
Check 'release attester: subject matches' $g.SubjectMatches

Set-Routes @(Route 'fixture\.invalid/bundle-0\.sn' (New-Resp 200 (Read-Fx 'bundle.sn')))
$nbDoc = $nbJson | ConvertFrom-Json
Check 'null bundle fixture has bundle = null' ($null -eq $nbDoc.attestations[0].bundle)
$n = Read-Attestation $nbDoc.attestations[0] $GH
Check 'bundle_url: followed' ($n.Source -eq 'bundle_url' -and $null -eq $n.Error) $n.Error
Check 'bundle_url: first attestation is a release attestation' ($n.ReleaseAttester -and $null -eq $n.CertRepo) "CertRepo=$($n.CertRepo) Release=$($n.ReleaseAttester)"
Check 'bundle_url: subject matches' $n.SubjectMatches
Set-Routes @(Route 'fixture\.invalid/bundle-1\.sn' (New-Resp 200 (Read-Fx 'bundle-1.sn')))
$n1 = Read-Attestation $nbDoc.attestations[1] $GH
Check 'bundle_url: second attestation is build provenance from cli/cli' ($n1.CertRepo -eq 'cli/cli' -and $n1.Workflow -like '*deployment.yml@refs/heads/trunk' -and $n1.SubjectMatches) "$($n1.CertRepo) $($n1.Workflow) $($n1.Error)"
Set-Routes @(
    Route "repos/cli/cli/attestations/sha256:$GH" (New-Resp 200 $nbJson)
    Route 'fixture\.invalid/bundle-0\.sn' (New-Resp 200 (Read-Fx 'bundle.sn'))
    Route 'fixture\.invalid/bundle-1\.sn' (New-Resp 200 (Read-Fx 'bundle-1.sn')))
Check 'verdict: both bundles only via bundle_url still give attested-by-repo' ((Get-LookupVerdict 'cli/cli' $GH).Verdict -eq 'attested-by-repo')
Set-Routes @(Route 'fixture\.invalid/bundle-0\.sn' (New-Resp 200 (Read-Fx 'bundle.sn')))
Set-Routes @(Route 'fixture\.invalid/bundle-0\.sn' (New-Resp 403 'denied'))
$n2 = Read-Attestation $nbDoc.attestations[0] $GH
Check 'bundle_url: fetch failure is reported' ($n2.Error -like 'bundle_url answered 403*') $n2.Error

# ---- lookup verdicts
Set-Routes $ripgrepRoutes
$v = Get-LookupVerdict 'BurntSushi/ripgrep' $RG
Check 'verdict: attested-by-repo' ($v.Verdict -eq 'attested-by-repo') $v.Detail
Check 'verdict: repo comparison ignores case' ((Get-LookupVerdict 'burntsushi/RIPGREP' $RG).Verdict -eq 'attested-by-repo')
Check 'verdict: sends authenticated API call to api.github.com' ($script:HttpLog[0] -like 'https://api.github.com/repos/BurntSushi/ripgrep/attestations/sha256:*per_page=100*') $script:HttpLog[0]

Set-Routes @(
    Route "repos/other/tool/attestations/sha256:$RG" (New-Resp 200 $rgJson)
    Route 'repos/other/tool$' (New-Resp 200 '{"full_name":"other/tool"}')
    Route 'repos/BurntSushi/ripgrep$' (New-Resp 200 '{"full_name":"BurntSushi/ripgrep"}'))
$m = Get-LookupVerdict 'other/tool' $RG
Check 'verdict: mismatch when the certificate names another repo' ($m.Verdict -eq 'mismatch' -and $m.CertRepo -eq 'BurntSushi/ripgrep') "$($m.Verdict) $($m.CertRepo)"

Set-Routes @(
    Route "repos/old/name/attestations/sha256:$RG" (New-Resp 200 $rgJson)
    Route 'repos/old/name$' (New-Resp 200 '{"full_name":"BurntSushi/ripgrep"}')
    Route 'repos/BurntSushi/ripgrep$' (New-Resp 200 '{"full_name":"BurntSushi/ripgrep"}'))
$rn = Get-LookupVerdict 'old/name' $RG
Check 'verdict: renamed repo counts as attested, with a note' ($rn.Verdict -eq 'attested-by-repo' -and $rn.Detail -like 'repo renamed*') "$($rn.Verdict) $($rn.Detail)"

Set-Routes @(Route "repos/gulbanana/gg/attestations/sha256:$GG" (New-Resp 200 $ggJson))
Check 'verdict: release-attestation-only' ((Get-LookupVerdict 'gulbanana/gg' $GG).Verdict -eq 'release-attestation-only')

Set-Routes @()
Check 'verdict: 404 is not-attested' ((Get-LookupVerdict 'a/b' $RG).Verdict -eq 'not-attested')
Set-Routes @(Route 'attestations' (New-Resp 500 'oops'))
$e = Get-LookupVerdict 'a/b' $RG
Check 'verdict: 500 is error, not not-attested' ($e.Verdict -eq 'error' -and $e.Detail -like '*HTTP 500*') $e.Detail
Set-Routes @(Route 'attestations' (New-Resp 403 '{"message":"rate limit"}'))
$e = Get-LookupVerdict 'a/b' $RG
Check 'verdict: a 403 that names the limit is an error that says so' ($e.Verdict -eq 'error' -and $e.Detail -like '*limit reached*') $e.Detail
Reset-RateLimitState
Set-Routes @(Route 'attestations' (New-Resp 403 '{"message":"Resource not accessible"}'))
$e = Get-LookupVerdict 'o/r' ('a' * 64)
Check 'verdict: another 403 is an error with the token hint' ($e.Verdict -eq 'error' -and $e.Detail -like '*scoop config gh_token*') $e.Detail
Reset-RateLimitState
Set-Routes @(Route 'attestations' (New-Resp 200 'not json'))
Check 'verdict: bad JSON is error' ((Get-LookupVerdict 'a/b' $RG).Verdict -eq 'error')
Set-Routes @(Route 'attestations' (New-Resp 200 '{"attestations":[]}'))
Check 'verdict: empty list is not-attested' ((Get-LookupVerdict 'a/b' $RG).Verdict -eq 'not-attested')
Set-Routes @(Route "repos/BurntSushi/ripgrep/attestations/sha256:$GG" (New-Resp 200 $rgJson))
$sm = Get-LookupVerdict 'BurntSushi/ripgrep' $GG
Check 'verdict: statement for another digest is error' ($sm.Verdict -eq 'error' -and $sm.Detail -like 'statement subject*') $sm.Detail

Set-Routes @(
    Route '&page=1$' (New-Resp 200 '{"attestations":[]}' '<https://api.github.com/x?page=2>; rel="next"')
    Route '&page=2$' (New-Resp 200 $rgJson))
Check 'lookup: follows rel=next' ((Get-Attestations 'BurntSushi/ripgrep' $RG).Items.Count -eq 1)

# ---- descriptors, manifest files, arguments, policy
$d = Get-FileDescriptor 'https://github.com/o/r/releases/download/v1%2Fx/App-1.zip#/dl.7z' ('SHA256:' + $RG.ToUpper())
Check 'descriptor: repo, tag, asset, hash' ($d.Repo -eq 'o/r' -and $d.Tag -eq 'v1/x' -and $d.Asset -eq 'App-1.zip' -and $d.Sha256 -eq $RG -and -not $d.NotApplicable) ($d | Out-String)
Check 'descriptor: other host is not-applicable' ((Get-FileDescriptor 'https://example.com/a.zip' $RG).NotApplicable -like 'not a GitHub*')
Check 'descriptor: source archive is not-applicable' ((Get-FileDescriptor 'https://github.com/o/r/archive/v1.zip' $RG).NotApplicable -like 'not a GitHub*')
Check 'descriptor: sha1 is not-applicable' ((Get-FileDescriptor 'https://github.com/o/r/releases/download/v1/a.zip' 'da39a3ee5e6b4b0d3255bfef95601890afd80709').NotApplicable -like '*not sha256')
Check 'descriptor: missing hash is not-applicable' ((Get-FileDescriptor 'https://github.com/o/r/releases/download/v1/a.zip' $null).NotApplicable -like '*no hash')

$mf = [pscustomobject]@{ version = '1'; url = @('https://github.com/o/r/releases/download/v1/a.zip', 'https://github.com/o/r/releases/download/v1/b.zip'); hash = @($RG, $GG) }
$files = @(Get-ManifestFiles $mf @('64bit'))
Check 'manifest files: array url pairs with array hash' ($files.Count -eq 2 -and $files[1].Hash -eq $GG)
$rgMan = Get-Content (Join-Path $fx 'manifest-ripgrep.json') -Raw | ConvertFrom-Json
$archNames = @($rgMan.architecture.PSObject.Properties.Name)
Check 'manifest files: --all style lists every architecture' (@(Get-ManifestFiles $rgMan $archNames).Count -eq $archNames.Count) ($archNames -join ',')
Check 'manifest files: only the installed architecture by default' (@(Get-ManifestFiles $rgMan @('64bit')).Count -eq 1)

$o = Read-Args @('ripgrep', '-g', '--all', '--json', '--no-receipt', '--policy', 'enforce')
Check 'args: all options' ($o.App -eq 'ripgrep' -and $o.Global -and $o.All -and $o.Json -and $o.NoReceipt -and $o.Policy -eq 'enforce' -and -not $o.Bad)
Check 'args: --policy=x form' ((Read-Args @('a', '--policy=warn')).Policy -eq 'warn')
Check 'args: unknown option is rejected' ($null -ne (Read-Args @('a', '--nope')).Bad)
Check 'args: second app is rejected' ($null -ne (Read-Args @('a', 'b')).Bad)

$rs = @(
    [ordered]@{ verdict = 'attested-by-repo'; verified = $true }, [ordered]@{ verdict = 'not-attested' }, [ordered]@{ verdict = 'release-attestation-only'; verified = $true },
    [ordered]@{ verdict = 'error' }, [ordered]@{ verdict = 'not-applicable' })
Check 'policy: off never fails' (@(Get-PolicyFailures $rs 'off' $true $true).Count -eq 0)
Check 'policy: warn never fails' (@(Get-PolicyFailures $rs 'warn' $true $true).Count -eq 0)
Check 'policy: enforce alone ignores missing attestations and errors' (@(Get-PolicyFailures $rs 'enforce' $false $false).Count -eq 0)
Check 'policy: enforce + strict fails on error' (@(Get-PolicyFailures $rs 'enforce' $true $false).Count -eq 1)
Check 'policy: enforce + require fails on not-attested and release-only' (@(Get-PolicyFailures $rs 'enforce' $false $true).Count -eq 2)
Check 'policy: mismatch and verification-failed always fail under enforce' (@(Get-PolicyFailures @([ordered]@{ verdict = 'mismatch' }, [ordered]@{ verdict = 'verification-failed' }) 'enforce' $false $false).Count -eq 2)

$unv = @([ordered]@{ verdict = 'attested-by-repo'; verified = $false; backend = 'lookup'; detail = $null }, [ordered]@{ verdict = 'release-attestation-only'; verified = $false; backend = 'lookup'; detail = $null })
Check 'policy: enforce fails lookup-only attested results' (@(Get-PolicyFailures $unv 'enforce' $false $false).Count -eq 2 -and $unv[0].detail -match 'gh auth login')
Check 'policy: warn accepts lookup-only attested results' (@(Get-PolicyFailures $unv 'warn' $true $true).Count -eq 0)

# ---- whole command against a fake scoop root
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('scoop-prov-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
function New-FakeApp([string]$Root, [string]$App, $Manifest, [string]$Arch) {
    $ver = [string]$Manifest.version
    $vdir = Join-Path (Join-Path (Join-Path $Root 'apps') $App) $ver
    New-Item -ItemType Directory -Force $vdir | Out-Null
    $Manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $vdir 'scoop-manifest.json')
    (@{ architecture = $Arch; bucket = 'main' } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $vdir 'scoop-install.json')
    New-Item -ItemType SymbolicLink -Path (Join-Path (Join-Path (Join-Path $Root 'apps') $App) 'current') -Target $vdir | Out-Null
    return $vdir
}
function Run-Cmd([string[]]$CmdArgs) {
    $all = @(Invoke-Provenance $CmdArgs 6>&1)
    $code = @($all | Where-Object { $_ -is [int] })[-1]
    $text = (@($all | Where-Object { $_ -isnot [int] }) | ForEach-Object { "$_" }) -join "`n"
    return @{ Code = $code; Text = $text }
}

$env:SCOOP = $tmp
$env:XDG_CONFIG_HOME = Join-Path $tmp 'xdg'
$vdir = New-FakeApp $tmp 'ripgrep' $rgMan '64bit'
Set-Routes $ripgrepRoutes
Reset-Verifiers

$r = Run-Cmd @('ripgrep')
Check 'run: exit 0 under default policy off' ($r.Code -eq 0) $r.Text
Check 'run: prints the verdict and repo' ($r.Text -match 'attested-by-repo' -and $r.Text -match 'built by\s+BurntSushi/ripgrep') $r.Text
Check 'run: says lookup only when nothing verified the signature' ($r.Text -match 'signature not verified') $r.Text
Check 'run: says no verifier was found' ($r.Text -match 'no verifier found') $r.Text
$rc = Join-Path $vdir 'provenance.json'
Check 'run: receipt written beside scoop-manifest.json' (Test-Path $rc)
$rj = Get-Content $rc -Raw | ConvertFrom-Json
Check 'receipt: fields' ($rj.schema -eq 1 -and $rj.app -eq 'ripgrep' -and $rj.version -eq $rgMan.version -and $rj.policy -eq 'off' -and $rj.files[0].verdict -eq 'attested-by-repo' -and $rj.files[0].verified -eq $false -and $rj.files[0].backend -eq 'lookup' -and $rj.files[0].sha256 -eq $RG -and $rj.files[0].commit -eq '669cb4c755db20b26c3af3d923c042ae224c7496') ($rj | ConvertTo-Json -Depth 5)
$bytes = [IO.File]::ReadAllBytes($rc)
Check 'receipt: UTF-8 without BOM' (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB))

Remove-Item $rc
$r = Run-Cmd @('ripgrep', '--no-receipt')
Check 'run: --no-receipt writes nothing' (-not (Test-Path $rc))
$r = Run-Cmd @('ripgrep', '--json', '--no-receipt')
$jj = $r.Text | ConvertFrom-Json
Check 'run: --json prints a receipt' ($jj.files[0].verdict -eq 'attested-by-repo') $r.Text

$r = Run-Cmd @('nosuchapp')
Check 'run: app not installed exits 1' ($r.Code -eq 1 -and $r.Text -match "isn't installed") $r.Text
$r = Run-Cmd @()
Check 'run: missing app exits 1' ($r.Code -eq 1)
$r = Run-Cmd @('ripgrep', '--all', '--no-receipt', '--json')
$jj = $r.Text | ConvertFrom-Json
Check 'run: --all checks every architecture' (@($jj.files).Count -eq $archNames.Count) $r.Text

# policy through config file and flags, with a mismatching URL repo
$mmMan = $rgMan | ConvertTo-Json -Depth 8 | ConvertFrom-Json
$mmMan.architecture.'64bit'.url = $mmMan.architecture.'64bit'.url -replace 'BurntSushi/ripgrep', 'other/tool'
$vdir2 = New-FakeApp $tmp 'mm' $mmMan '64bit'
Set-Routes @(
    Route "repos/other/tool/attestations/sha256:$RG" (New-Resp 200 $rgJson)
    Route 'repos/other/tool$' (New-Resp 200 '{"full_name":"other/tool"}')
    Route 'repos/BurntSushi/ripgrep$' (New-Resp 200 '{"full_name":"BurntSushi/ripgrep"}'))
$r = Run-Cmd @('mm', '--no-receipt')
Check 'run: mismatch printed, exit 0 under off' ($r.Code -eq 0 -and $r.Text -match 'mismatch') $r.Text
$r = Run-Cmd @('mm', '--no-receipt', '--policy', 'enforce')
Check 'run: enforce exits 2 on mismatch' ($r.Code -eq 2) $r.Text
New-Item -ItemType Directory -Force (Join-Path $env:XDG_CONFIG_HOME 'scoop') | Out-Null
'{"provenance":"enforce"}' | Set-Content (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')
$r = Run-Cmd @('mm', '--no-receipt')
Check 'run: policy read from the scoop config file' ($r.Code -eq 2) $r.Text
$r = Run-Cmd @('mm', '--no-receipt', '--policy', 'warn')
Check 'run: --policy overrides the config' ($r.Code -eq 0) $r.Text
Remove-Item (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')

# Scoop's own get_config reads a missing key as a property; under this script's strict mode that throws
function get_config($name, $default) {
    $scoopConfig = [pscustomobject]@{ root_path = 'x' }
    if ($null -eq $scoopConfig.$name -and $null -ne $default) { return $default }
    return $scoopConfig.$name
}
$errBefore = $Error.Count
$pv = Get-ProvConfig 'provenance' 'off'
Check 'scoop get_config with a missing key: no error, default returned' ($pv -eq 'off' -and $Error.Count -eq $errBefore) "value=$pv new errors=$($Error.Count - $errBefore)"
Remove-Item function:\get_config

# cached download and verifier backends
$zip = $env:PROV_TEST_RG_ZIP
$cache = Join-Path $tmp 'cache'
New-Item -ItemType Directory -Force $cache | Out-Null
$ghVerifyOk = [Text.Encoding]::UTF8.GetString((Read-Fx 'gh-verify-ripgrep.json'))
function gh { }
$script:GhCalls = @()
$script:GhHandler = {
    param($a)
    $script:GhCalls += ,$a
    if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'gh version 0.0-test'; Stderr = '' } }
    if ($a[0] -eq 'auth' -and $a[1] -eq 'status') { return @{ ExitCode = $script:GhLogin; Stdout = ''; Stderr = '' } }
    if ($a[0] -eq 'auth' -and $a[1] -eq 'token') { return @{ ExitCode = 0; Stdout = 'ghp_faketoken'; Stderr = '' } }
    if ($a[0] -eq 'attestation') { return $script:GhVerify }
    if ($a[0] -eq 'release') { return $script:GhRelease }
    return @{ ExitCode = 1; Stdout = ''; Stderr = 'unexpected' }
}
Set-Routes $ripgrepRoutes

$script:GhLogin = 1
Reset-Verifiers
$r = Run-Cmd @('ripgrep', '--no-receipt')
Check 'gh not logged in: says so and names the fix' ($r.Text -match 'gh auth login') $r.Text
Check 'gh not logged in: lookup still works' ($r.Text -match 'attested-by-repo') $r.Text
Check 'gh not logged in: no gh attestation call' (@($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 0)

$script:GhLogin = 0
if ($zip -and (Test-Path $zip)) {
    Copy-Item $zip (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
    $script:GhVerify = @{ ExitCode = 0; Stdout = $ghVerifyOk; Stderr = '' }
    Reset-Verifiers; $script:GhCalls = @()
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    $call = @($script:GhCalls | Where-Object { $_[0] -eq 'attestation' })[0]
    Check 'gh backend: called with the cached file and the URL repo' ($call -and $call[1] -eq 'verify' -and $call[2] -like '*ripgrep#16.0.0#abc1234.zip' -and $call[3] -eq '--repo' -and $call[4] -eq 'BurntSushi/ripgrep') ($call -join ' ')
    Check 'gh backend: verified, from the verified certificate' ($r.Text -match 'signature verified by gh attestation verify' -and $r.Text -match 'commit\s+669cb4c') $r.Text
    $savedGh = $env:GH_TOKEN; $savedGithub = $env:GITHUB_TOKEN; $env:GH_TOKEN = $null; $env:GITHUB_TOKEN = $null
    Reset-Verifiers
    Check 'API token comes from gh auth token when no env token is set' ((Get-ApiToken) -eq 'ghp_faketoken')
    $env:GH_TOKEN = 'envtoken'; Reset-Verifiers
    Check 'API token: GH_TOKEN wins over gh' ((Get-ApiToken) -eq 'envtoken')
    $env:GH_TOKEN = $savedGh; $env:GITHUB_TOKEN = $savedGithub; Reset-Verifiers
    $r = Run-Cmd @('ripgrep')
    $rj = Get-Content $rc -Raw | ConvertFrom-Json
    Check 'receipt: verified true and backend recorded' ($rj.files[0].verified -eq $true -and $rj.files[0].backend -eq 'gh attestation verify' -and $rj.files[0].backend_version -eq 'gh version 0.0-test' -and $rj.files[0].signed_at -eq '2026-11-22T22:56:46Z') ($rj.files[0] | ConvertTo-Json)
    Check 'receipt: token never written' ((Get-Content $rc -Raw) -notmatch 'ghp_')

    $script:GhVerify = @{ ExitCode = 1; Stdout = 'Error: verifying with issuer sigstore.dev'; Stderr = '' }
    Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
    Check 'gh backend: failure after a positive lookup is verification-failed, exit 2' ($r.Text -match 'verification-failed' -and $r.Code -eq 2) $r.Text

    Remove-Item (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
    $script:GhVerify = @{ ExitCode = 1; Stdout = ''; Stderr = 'must not be called' }
    $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'no cached download: no verifier call, lookup only' (@($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 0 -and $r.Text -match 'signature not verified') $r.Text

    [IO.File]::WriteAllText((Join-Path $cache 'ripgrep#16.0.0#bad.zip'), 'not the real file')
    Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'cached file with another sha256 is not verified' ($r.Text -match 'different sha256' -and $r.Text -match 'signature not verified') $r.Text
    Remove-Item (Join-Path $cache 'ripgrep#16.0.0#bad.zip')

    function sigstore-shell-cli { }
    $script:GhLogin = 1
    $script:SscHandler = { param($a) $script:SscCalls += ,$a; if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 0; Stdout = 'ok'; Stderr = '' } }
    $script:SscCalls = @()
    Copy-Item $zip (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
    Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    $sc = @($script:SscCalls | Where-Object { $_[0] -eq 'verify' })[0]
    Check 'sigstore-shell-cli: used when gh is not logged in (wrapper only; the real CLI is not tested)' ($sc -and $sc[2] -eq '--repo' -and $r.Text -match 'signature verified by sigstore-shell-cli') $r.Text
    $script:SscHandler = { param($a) if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 12; Stdout = 'LOOKUP FAILED'; Stderr = '' } }
    Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
    Check 'sigstore-shell-cli exit 12 (lookup failed): not a failed signature, but not verified, so enforce still stops' ($r.Text -notmatch 'verification-failed' -and $r.Text -match 'could not check' -and $r.Code -eq 2) $r.Text
    $script:SscHandler = { param($a) if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 13; Stdout = 'ATTESTATION DID NOT VERIFY'; Stderr = '' } }
    Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'sigstore-shell-cli exit 13: verification-failed' ($r.Text -match 'verification-failed') $r.Text

    $script:GhLogin = 0
    $script:GhVerify = @{ ExitCode = 0; Stdout = $ghVerifyOk; Stderr = '' }
    $script:SscHandler = { param($a) $script:SscCalls += ,$a; if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 0; Stdout = 'ok'; Stderr = '' } }
    $script:SscCalls = @(); $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'both installed, gh logged in: sigstore-shell-cli goes first and gh is not called' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 1 -and @($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 0 -and $r.Text -match 'signature verified by sigstore-shell-cli') $r.Text
    $script:SscHandler = { param($a) if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 12; Stdout = 'LOOKUP FAILED'; Stderr = '' } }
    $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'sigstore-shell-cli could not check (exit 12) and gh is logged in: falls back to gh' (@($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 1 -and $r.Text -match 'signature verified by gh attestation verify') $r.Text
    $script:SscHandler = { param($a) if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 13; Stdout = 'ATTESTATION DID NOT VERIFY'; Stderr = '' } }
    $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'sigstore-shell-cli exit 13 with gh logged in: no second opinion from gh, verification-failed' (@($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 0 -and $r.Text -match 'verification-failed') $r.Text

    # choosing the verifier
    $script:GhLogin = 0
    $script:SscHandler = { param($a) $script:SscCalls += ,$a; if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 0; Stdout = 'ok'; Stderr = '' } }
    $script:SscCalls = @(); $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--verifier', 'gh')
    Check 'verifier gh: sigstore-shell-cli is not called, gh verifies' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 0 -and $r.Text -match 'signature verified by gh attestation verify') $r.Text
    $script:SscHandler = { param($a) $script:SscCalls += ,$a; if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 12; Stdout = 'LOOKUP FAILED'; Stderr = '' } }
    $script:SscCalls = @(); $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--verifier=sigstore-shell-cli', '--policy', 'enforce')
    Check 'verifier sigstore-shell-cli: no fall back to gh when it cannot check, enforce exits 2' (@($script:GhCalls | Where-Object { $_[0] -eq 'attestation' }).Count -eq 0 -and $r.Text -match 'could not check' -and $r.Text -notmatch 'verified by gh' -and $r.Code -eq 2) $r.Text
    $script:GhLogin = 1
    $script:SscCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--verifier', 'gh')
    Check 'verifier gh: not logged in is said, nothing else is tried' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 0 -and $r.Text -match 'gh is not logged in' -and $r.Text -notmatch 'signature verified') $r.Text
    $script:GhLogin = 0
    Remove-Item function:\sigstore-shell-cli
    Remove-Item (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
} else {
    Skip 'gh and sigstore-shell-cli backend tests' 'PROV_TEST_RG_ZIP not set'
}

$ggMan = [pscustomobject]@{ version = '0.46.0'; architecture = [pscustomobject]@{ '64bit' = [pscustomobject]@{ url = 'https://github.com/gulbanana/gg/releases/download/v0.46.0/gg_0.46.0_x64_en-US.msi'; hash = $GG } } }
New-FakeApp $tmp 'gg' $ggMan '64bit' | Out-Null
Set-Routes @(Route "repos/gulbanana/gg/attestations/sha256:$GG" (New-Resp 200 $ggJson))
$script:GhLogin = 0
Reset-Verifiers
$r = Run-Cmd @('gg', '--no-receipt')
Check 'release-only: verdict printed without a file' ($r.Text -match 'release-attestation-only' -and $r.Text -match '(built by|URL repo)\s+gulbanana/gg') $r.Text
$msi = $env:PROV_TEST_GG_MSI
if ($msi -and (Test-Path $msi)) {
    Copy-Item $msi (Join-Path $cache 'gg#0.46.0#abc1234.msi')
    $script:GhRelease = @{ ExitCode = 0; Stdout = 'Verification succeeded'; Stderr = '' }
    $script:GhCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('gg', '--no-receipt')
    $call = @($script:GhCalls | Where-Object { $_[0] -eq 'release' })[0]
    Check 'release-only: gh release verify-asset with tag and repo' ($call -and $call[1] -eq 'verify-asset' -and $call[2] -eq 'v0.46.0' -and $call[4] -eq '-R' -and $call[5] -eq 'gulbanana/gg') ($call -join ' ')
    Check 'release-only: verified, verdict unchanged' ($r.Text -match 'release-attestation-only' -and $r.Text -match 'signature verified by gh release verify-asset') $r.Text
} else {
    Skip 'release verify-asset test' 'PROV_TEST_GG_MSI not set'
}

# ---- native check (built-in Sigstore verification of the attestation bundle)
function New-RgBundle { return (($rgJson | ConvertFrom-Json).attestations[0].bundle) }
function Edit-Char([string]$Text, [int]$Pos) {
    $c = $Text.ToCharArray()
    $c[$Pos] = if ($c[$Pos] -eq 'A') { 'B' } else { 'A' }
    return (-join $c)
}

Check 'native: ECDSA support is available' (Test-NativeSupport) $script:NativeSupportWhy
$nb = Test-NativeBundle (New-RgBundle) $RG
Check 'native: ripgrep bundle verifies' ($nb.State -eq 'verified') $nb.Detail
Check 'native: identity read from the verified certificate' ($nb.CertRepo -eq 'BurntSushi/ripgrep' -and $nb.Commit -eq '669cb4c755db20b26c3af3d923c042ae224c7496' -and $nb.Ref -eq 'refs/tags/16.0.0') ($nb | Out-String)
Check 'native: signing time is the logged time' ($nb.SignedAt -eq '2026-11-22T22:56:46Z') $nb.SignedAt
$bad = Test-NativeBundle (New-RgBundle) $GG
Check 'native: statement for another digest fails' ($bad.State -eq 'failed' -and $bad.Detail -like '*does not name this sha256*') ($bad | Out-String)

$x = New-RgBundle; $x.dsseEnvelope.payload = Edit-Char $x.dsseEnvelope.payload 40
$t = Test-NativeBundle $x $RG
Check 'native: changed payload fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.dsseEnvelope.signatures[0].sig = Edit-Char $x.dsseEnvelope.signatures[0].sig 30
$t = Test-NativeBundle $x $RG
Check 'native: changed envelope signature fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].inclusionPromise.signedEntryTimestamp = Edit-Char $x.verificationMaterial.tlogEntries[0].inclusionPromise.signedEntryTimestamp 30
$t = Test-NativeBundle $x $RG
Check 'native: changed signed entry timestamp fails' ($t.State -eq 'failed' -and $t.Detail -like '*signed entry timestamp*') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].integratedTime = [string]([long]$x.verificationMaterial.tlogEntries[0].integratedTime + 1)
$t = Test-NativeBundle $x $RG
Check 'native: changed integrated time fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].canonicalizedBody = Edit-Char $x.verificationMaterial.tlogEntries[0].canonicalizedBody 60
$t = Test-NativeBundle $x $RG
Check 'native: changed log entry body fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].inclusionProof.rootHash = Edit-Char $x.verificationMaterial.tlogEntries[0].inclusionProof.rootHash 10
$t = Test-NativeBundle $x $RG
Check 'native: changed inclusion proof root fails' ($t.State -eq 'failed' -and $t.Detail -like '*inclusion proof*') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].inclusionProof.hashes[3] = Edit-Char $x.verificationMaterial.tlogEntries[0].inclusionProof.hashes[3] 10
$t = Test-NativeBundle $x $RG
Check 'native: changed inclusion proof path fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].inclusionProof.checkpoint.envelope = $x.verificationMaterial.tlogEntries[0].inclusionProof.checkpoint.envelope.Replace('rekor.sigstore.dev - ', 'rekor.sigstore.dev - 9')
$t = Test-NativeBundle $x $RG
Check 'native: changed checkpoint fails' ($t.State -eq 'failed') ($t | Out-String)
$other = [Text.Encoding]::UTF8.GetString((Expand-Snappy (Read-Fx 'bundle-1.sn'))) | ConvertFrom-Json
$x = New-RgBundle; $x.verificationMaterial.certificate.rawBytes = $other.verificationMaterial.certificate.rawBytes
$t = Test-NativeBundle $x $RG
Check 'native: another valid certificate fails' ($t.State -eq 'failed') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].logId.keyId = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA='
$t = Test-NativeBundle $x $RG
Check 'native: unknown log key is unavailable, not failed' ($t.State -eq 'unavailable' -and $t.Detail -like '*log key*') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries = @()
$t = Test-NativeBundle $x $RG
Check 'native: no log entry is unavailable' ($t.State -eq 'unavailable') ($t | Out-String)
$x = New-RgBundle; $x.verificationMaterial.tlogEntries[0].inclusionPromise = $null
$t = Test-NativeBundle $x $RG
Check 'native: no signed entry timestamp is unavailable' ($t.State -eq 'unavailable') ($t | Out-String)
$x = New-RgBundle; $x.PSObject.Properties.Remove('dsseEnvelope')
Check 'native: message-signature bundle is unavailable' ((Test-NativeBundle $x $RG).State -eq 'unavailable')

$gb = [Text.Encoding]::UTF8.GetString((Expand-Snappy (Read-Fx 'bundle.sn'))) | ConvertFrom-Json
$t = Test-NativeBundle $gb $GH
Check 'native: GitHub release attestation (not a built-in root) is unavailable, not failed' ($t.State -eq 'unavailable') ($t | Out-String)
$t = Test-NativeBundle $other $GH
Check 'native: second real bundle (cli/cli provenance) verifies' ($t.State -eq 'verified' -and $t.CertRepo -eq 'cli/cli') ($t | Out-String)

$savedFulcio = $script:NativeTrust.Fulcio
$script:NativeTrust.Fulcio = @()
$t = Test-NativeBundle (New-RgBundle) $RG
Check 'native: no built-in CA is unavailable' ($t.State -eq 'unavailable' -and $t.Detail -like '*Fulcio root*') ($t | Out-String)
$script:NativeTrust.Fulcio = $savedFulcio
$leafCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,[Convert]::FromBase64String((New-RgBundle).verificationMaterial.certificate.rawBytes))
$at = [DateTimeOffset]::Parse('2026-11-22T22:56:46Z')
Check 'native: chain ok' ((Test-FulcioChain $leafCert $at).State -eq 'ok')
Check 'native: chain before any built-in CA existed is unavailable' ((Test-FulcioChain $leafCert ([DateTimeOffset]::Parse('2020-01-01T00:00:00Z'))).State -eq 'unavailable')
$der = [byte[]]$leafCert.RawData
$der[$der.Length - 1] = $der[$der.Length - 1] -bxor 1
$forged = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$der)
$t = Test-FulcioChain $forged $at
Check 'native: certificate with a changed CA signature fails' ($t.State -eq 'failed') ($t | Out-String)
Check 'native: leaf is not valid after its 10 minutes' (-not (Test-CertValidAt $leafCert ([DateTimeOffset]::Parse('2026-11-22T23:07:00Z'))))
Check 'native: leaf checks pass' ($null -eq (Get-LeafProblem $leafCert)) (Get-LeafProblem $leafCert)

Check 'native: DER integer to P1363 pads and strips' ((ConvertFrom-DerSignature ([byte[]](0x30, 6, 2, 1, 5, 2, 1, 7)) 4) -join ',' -eq '0,0,0,5,0,0,0,7')
Check 'native: built-in Rekor key id matches its key' ([Convert]::ToBase64String((Get-HashBytes 'sha256' ([Convert]::FromBase64String($script:NativeTrust.Rekor[0].Spki)))) -ceq $script:NativeTrust.Rekor[0].KeyId)

$ix = Invoke-NativeVerification @((New-RgBundle)) $RG 'someone/else'
Check 'native: verified bundle for another repo is not accepted' ($ix.State -eq 'unavailable' -and $ix.Detail -like '*expected someone/else*') ($ix | Out-String)
Check 'native: no bundles is unavailable' ((Invoke-NativeVerification @() $RG 'BurntSushi/ripgrep').State -eq 'unavailable')
$good = Invoke-NativeVerification @($x, (New-RgBundle)) $RG 'BurntSushi/ripgrep'
Check 'native: one good bundle among others is enough' ($good.State -eq 'verified')

# release bundles: message signatures made with cosign sign-blob, shipped next to the asset
$SPD = '7265538b72a1ba746962f03a2e0ac0b99021cd5ec4ec65b8d70be47c7a08876f'
$ACD = '37673145ec0f6ffedd8ccfdb73a2b97db378543331aa4af171db81fe9cb5ed29'
$spText = [Text.Encoding]::UTF8.GetString((Read-Fx 'release-bundle-scoop-provenance-0.3.0.json'))
$acText = [Text.Encoding]::UTF8.GetString((Read-Fx 'release-bundle-apt-cosign-0.8.2.json'))
$mb = Test-NativeBundle ($spText | ConvertFrom-Json) $SPD
Check 'release bundle: a cosign blob bundle verifies and names the repo and workflow' ($mb.State -eq 'verified' -and $mb.CertRepo -eq 'non7top/scoop-sigstore' -and $mb.Workflow -like '*release.yml*') ($mb | Out-String)
$ab = Test-NativeBundle ($acText | ConvertFrom-Json) $ACD
Check 'release bundle: a second real bundle (apt-cosign, .sigstore) verifies' ($ab.State -eq 'verified' -and $ab.CertRepo -eq 'non7top/apt-cosign') ($ab | Out-String)
$t = Test-NativeBundle ($spText | ConvertFrom-Json) $RG
Check 'release bundle: another digest fails' ($t.State -eq 'failed' -and $t.Detail -like '*another digest*') ($t | Out-String)
$x = $spText | ConvertFrom-Json
$x.messageSignature.signature = Edit-Char $x.messageSignature.signature 20
$t = Test-NativeBundle $x $SPD
Check 'release bundle: a changed file signature fails' ($t.State -eq 'failed') ($t | Out-String)
$x = $spText | ConvertFrom-Json
$x.verificationMaterial.tlogEntries[0].inclusionPromise.signedEntryTimestamp = Edit-Char $x.verificationMaterial.tlogEntries[0].inclusionPromise.signedEntryTimestamp 30
$t = Test-NativeBundle $x $SPD
Check 'release bundle: a changed signed entry timestamp fails' ($t.State -eq 'failed' -and $t.Detail -like '*signed entry timestamp*') ($t | Out-String)
$x = $spText | ConvertFrom-Json
$x.verificationMaterial.tlogEntries[0].canonicalizedBody = Edit-Char $x.verificationMaterial.tlogEntries[0].canonicalizedBody 40
$t = Test-NativeBundle $x $SPD
Check 'release bundle: a changed log entry body fails' ($t.State -eq 'failed') ($t | Out-String)
$saved = $script:NativeTrust.Fulcio
$script:NativeTrust.Fulcio = @()
$t = Test-NativeBundle ($spText | ConvertFrom-Json) $SPD
Check 'release bundle: no built-in CA is unavailable, not failed' ($t.State -eq 'unavailable') ($t | Out-String)
$script:NativeTrust.Fulcio = $saved

# whole command with the native check on, no gh and no sigstore-shell-cli
$script:NativeOn = $true
Reset-Verifiers
Set-Routes $ripgrepRoutes
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
Check 'native run: verified by the native check, exit 0 under enforce' ($r.Code -eq 0 -and $r.Text -match 'signature verified by native PowerShell check for the manifest digest, file not hashed here') $r.Text
Check 'native run: no lookup-only warning' ($r.Text -notmatch 'no verifier found|signature not verified') $r.Text
$r = Run-Cmd @('ripgrep', '--json')
$jj = $r.Text | ConvertFrom-Json
Check 'native run: receipt says verified, native, file not checked' ($jj.files[0].verified -eq $true -and $jj.files[0].backend -eq 'native PowerShell check' -and $jj.files[0].file_checked -eq $false -and $jj.files[0].signed_at -eq '2026-11-22T22:56:46Z') $r.Text
Remove-Item (Join-Path $vdir 'provenance.json') -ErrorAction SilentlyContinue

$tamper = ($rgJson | ConvertFrom-Json)
$tamper.attestations[0].bundle.dsseEnvelope.signatures[0].sig = Edit-Char $tamper.attestations[0].bundle.dsseEnvelope.signatures[0].sig 30
Set-Routes @(Route "repos/BurntSushi/ripgrep/attestations/sha256:$RG" (New-Resp 200 ($tamper | ConvertTo-Json -Depth 20)))
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
Check 'native run: tampered bundle is verification-failed, exit 2' ($r.Code -eq 2 -and $r.Text -match 'verification-failed' -and $r.Text -match 'native check failed') $r.Text

$script:NativeTrust.Fulcio = @()
Set-Routes $ripgrepRoutes
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
Check 'native run: unknown root keeps the lookup verdict, says why, enforce exits 2' ($r.Code -eq 2 -and $r.Text -match 'attested-by-repo' -and $r.Text -match 'native check could not verify it' -and $r.Text -match 'signature not verified') $r.Text
$script:NativeTrust.Fulcio = $savedFulcio
$script:NativeOn = $false
Reset-Verifiers

# auto order: the native check first, then sigstore-shell-cli on a cached download
if ($zip -and (Test-Path $zip)) {
    Copy-Item $zip (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
    function sigstore-shell-cli { }
    $script:SscHandler = { param($a) $script:SscCalls += ,$a; if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'sigstore-shell-cli 0.0-test'; Stderr = '' } }; return @{ ExitCode = 0; Stdout = 'ok'; Stderr = '' } }
    $script:NativeOn = $true
    $script:SscCalls = @(); Reset-Verifiers; Set-Routes $ripgrepRoutes
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'auto: the native check goes first and sigstore-shell-cli is not called when it verifies' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 0 -and $r.Text -match 'signature verified by native PowerShell check' -and $r.Text -notmatch 'file not hashed here') $r.Text
    $fulcioKeep = $script:NativeTrust.Fulcio
    $script:NativeTrust.Fulcio = @()
    $script:SscCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt')
    Check 'auto: when the native check cannot judge, sigstore-shell-cli verifies and the native note is dropped' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 1 -and $r.Text -match 'signature verified by sigstore-shell-cli' -and $r.Text -notmatch 'could not verify it') $r.Text
    $script:NativeTrust.Fulcio = $fulcioKeep
    $tamper2 = ($rgJson | ConvertFrom-Json)
    $tamper2.attestations[0].bundle.dsseEnvelope.signatures[0].sig = Edit-Char $tamper2.attestations[0].bundle.dsseEnvelope.signatures[0].sig 30
    Set-Routes @(Route "repos/BurntSushi/ripgrep/attestations/sha256:$RG" (New-Resp 200 ($tamper2 | ConvertTo-Json -Depth 20)))
    $script:SscCalls = @(); Reset-Verifiers
    $r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
    Check 'auto: a failed native check is final, the file verifiers are not asked, exit 2' (@($script:SscCalls | Where-Object { $_[0] -eq 'verify' }).Count -eq 0 -and $r.Text -match 'verification-failed' -and $r.Code -eq 2) $r.Text
    Remove-Item function:\sigstore-shell-cli
    Remove-Item (Join-Path $cache 'ripgrep#16.0.0#abc1234.zip')
    $script:NativeOn = $false
    Set-Routes $ripgrepRoutes
    Reset-Verifiers
} else {
    Skip 'auto order with a cached download' 'PROV_TEST_RG_ZIP not set'
}

# choosing the verifier: native runs when asked even if the config switch is off, others skip it
$script:NativeOn = $false
Reset-Verifiers
Set-Routes $ripgrepRoutes
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce', '--verifier', 'native')
Check 'verifier native: runs with provenance_native off, exit 0 under enforce' ($r.Code -eq 0 -and $r.Text -match 'signature verified by native PowerShell check') $r.Text
$script:NativeOn = $true
Reset-Verifiers
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce', '--verifier', 'gh')
Check 'verifier gh: native check is not used as a fallback, enforce exits 2' ($r.Code -eq 2 -and $r.Text -notmatch 'native PowerShell check' -and $r.Text -match 'signature not verified') $r.Text
New-Item -ItemType Directory -Force (Join-Path $env:XDG_CONFIG_HOME 'scoop') | Out-Null
'{"provenance_verifier":"gh"}' | Set-Content (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')
Reset-Verifiers
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
Check 'verifier from the config file: gh only, so no native check' ($r.Code -eq 2 -and $r.Text -notmatch 'native PowerShell check') $r.Text
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce', '--verifier', 'native')
Check 'verifier option overrides the config file' ($r.Code -eq 0 -and $r.Text -match 'signature verified by native PowerShell check') $r.Text
Remove-Item (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')
$r = Run-Cmd @('ripgrep', '--verifier', 'bogus')
Check 'verifier: an unknown name is refused with exit 1' ($r.Code -eq 1 -and $r.Text -match "unknown verifier 'bogus'") $r.Text
$r = Run-Cmd @('ripgrep', '--verifier')
Check 'verifier: a missing value is refused with exit 1' ($r.Code -eq 1 -and $r.Text -match '--verifier needs a value') $r.Text
$script:NativeOn = $true
Reset-Verifiers
Set-Routes @((Route 'api.github.com/rate_limit' (New-Resp 200 '{"resources":{"core":{"limit":60,"remaining":59}}}')))
$r = Run-Cmd @('status', '--json', '--verifier', 'gh')
$sj2 = $r.Text | ConvertFrom-Json
Check 'status --verifier gh: choice shown, gh is the verifier, exit 0' ($sj2.verifier_choice -eq 'gh' -and $sj2.signature_verification -eq 'gh attestation verify' -and $r.Code -eq 0) $r.Text
$r = Run-Cmd @('status', '--json', '--verifier', 'sigstore-shell-cli')
$sj3 = $r.Text | ConvertFrom-Json
Check 'status --verifier sigstore-shell-cli: not installed, so no verifier, exit 1' ($sj3.verifier_choice -eq 'sigstore-shell-cli' -and $null -eq $sj3.signature_verification -and $r.Code -eq 1) $r.Text
$r = Run-Cmd @('status', '--verifier', 'gh')
Check 'status text: verifier row shows the choice' ($r.Text -match 'verifier\s+gh only') $r.Text
$script:NativeOn = $false
Reset-Verifiers

# ---- token sources, lookup cache and the API limit
$savedT = @{ S = $env:SCOOP_GH_TOKEN; G = $env:GH_TOKEN; H = $env:GITHUB_TOKEN }
$env:SCOOP_GH_TOKEN = 't-scoop-env'; $env:GH_TOKEN = 't-gh'; $env:GITHUB_TOKEN = 't-github'
Reset-Verifiers
Check 'token: SCOOP_GH_TOKEN wins' ((Get-ApiToken) -eq 't-scoop-env' -and $script:TokenFrom -eq 'SCOOP_GH_TOKEN')
$env:SCOOP_GH_TOKEN = $null
New-Item -ItemType Directory -Force (Join-Path $env:XDG_CONFIG_HOME 'scoop') | Out-Null
'{"gh_token":"t-cfg"}' | Set-Content (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')
Reset-Verifiers
Check 'token: scoop config gh_token is next' ((Get-ApiToken) -eq 't-cfg' -and $script:TokenFrom -eq 'scoop config gh_token')
Remove-Item (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'scoop') 'config.json')
Reset-Verifiers
Check 'token: then GH_TOKEN, then GITHUB_TOKEN' ((Get-ApiToken) -eq 't-gh' -and $script:TokenFrom -eq 'GH_TOKEN')
$env:GH_TOKEN = $null
Reset-Verifiers
Check 'token: GITHUB_TOKEN last of the environment ones' ((Get-ApiToken) -eq 't-github' -and $script:TokenFrom -eq 'GITHUB_TOKEN')
$env:SCOOP_GH_TOKEN = $savedT.S; $env:GH_TOKEN = $savedT.G; $env:GITHUB_TOKEN = $savedT.H
Reset-Verifiers

$script:TestCacheDir = Join-Path $tmp 'lookup-cache'
Reset-RateLimitState
Set-Routes $ripgrepRoutes
$c1 = Get-Attestations 'BurntSushi/ripgrep' $RG
$c2 = Get-Attestations 'BurntSushi/ripgrep' $RG
$reqs = @($script:HttpLog | Where-Object { $_ -match 'attestations' }).Count
Check 'cache: the second lookup of a digest makes no request' ($c1.State -eq 'ok' -and $c2.State -eq 'ok' -and $c2['Cached'] -eq $true -and $reqs -eq 1) "requests=$reqs"
Check 'cache: a cached lookup still gives the verdict' ((Get-LookupVerdict 'BurntSushi/ripgrep' $RG).Verdict -eq 'attested-by-repo')
Set-Routes @((Route 'attestations' (New-Resp 404 '{}')))
$z = '0' * 64
$n1 = Get-Attestations 'o/none' $z
$n2 = Get-Attestations 'o/none' $z
Check 'cache: a not-attested answer is cached too' ($n1.State -eq 'none' -and $n2.State -eq 'none' -and @($script:HttpLog | Where-Object { $_ -match 'attestations' }).Count -eq 1)
$nf = Join-Path $script:TestCacheDir ('o_none#' + $z + '.json')
$nd = Get-Content $nf -Raw | ConvertFrom-Json
$nd.fetched_at = [DateTimeOffset]::UtcNow.AddHours(-30).ToString('o')
[IO.File]::WriteAllText($nf, ($nd | ConvertTo-Json -Depth 10))
$null = Get-Attestations 'o/none' $z
Check 'cache: a not-attested answer older than a day is asked again' (@($script:HttpLog | Where-Object { $_ -match 'attestations' }).Count -eq 2)
Set-Routes @((Route 'attestations' (New-Resp 500 'oops')))
$h = '1' * 64
$e = Get-Attestations 'o/err' $h
Set-Routes $ripgrepRoutes
$e2 = Get-Attestations 'BurntSushi/ripgrep' $RG
Check 'cache: an error is not cached' ($e.State -eq 'error' -and -not (Test-Path (Join-Path $script:TestCacheDir ('o_err#' + $h + '.json'))))

$limited = New-Resp 403 '{"message":"API rate limit exceeded"}'
$limited.RateRemaining = 0
$limited.RateReset = [long][DateTimeOffset]::UtcNow.AddMinutes(30).ToUnixTimeSeconds()
Set-Routes @((Route 'attestations' $limited))
Reset-RateLimitState
$l1 = Get-Attestations 'o/r1' ('2' * 64)
$l2 = Get-Attestations 'o/r2' ('3' * 64)
Check 'limit: the first answer says so and the next lookup makes no request' ($l1.State -eq 'error' -and $l1.Detail -like '*limit reached*' -and $l2.Detail -like '*skipped*' -and @($script:HttpLog | Where-Object { $_ -match 'attestations' }).Count -eq 1 -and $script:RateLimit.Limited -eq 2) ($l1.Detail + ' / ' + $l2.Detail)
Check 'limit: the reset time is remembered in the cache folder' (Test-Path (Join-Path $script:TestCacheDir 'rate-limit.json'))
Reset-RateLimitState
Set-Routes $ripgrepRoutes
$l3 = Get-Attestations 'o/r4' ('4' * 64)
Check 'limit: a later run skips lookups until the reset' ($l3.Detail -like '*skipped*' -and @($script:HttpLog | Where-Object { $_ -match 'attestations' }).Count -eq 0)
$rf = Join-Path $script:TestCacheDir 'rate-limit.json'
[IO.File]::WriteAllText($rf, (@{ reset = [DateTimeOffset]::UtcNow.AddMinutes(-5).ToString('o') } | ConvertTo-Json))
Reset-RateLimitState
$l4 = Get-Attestations 'o/r5' ('5' * 64)
Check 'limit: after the reset time lookups work again' ($l4.State -in 'none', 'ok' -and $l4.Detail -notlike '*skipped*')
Remove-Item $rf -ErrorAction SilentlyContinue
Set-Routes @((Route 'attestations' $limited))
$script:TestCacheDir = Join-Path $tmp 'lookup-cache-limit'
$r = Run-Cmd @('ripgrep', '--no-receipt', '--policy', 'enforce')
Check 'limit: the command prints one note, with the fix, and enforce does not fail on it' ($r.Code -eq 0 -and ([regex]::Matches($r.Text, 'GitHub API limit was reached')).Count -eq 1 -and $r.Text -match '1 file\(s\) were not looked up' -and $r.Text -match 'scoop config gh_token') $r.Text
$script:TestCacheDir = $null
Reset-RateLimitState

# ---- check-file: the call a download hook in Scoop makes
$rgUrl = 'https://github.com/BurntSushi/ripgrep/releases/download/16.0.0/ripgrep-16.0.0-x86_64-pc-windows-msvc.zip'
$script:NativeOn = $true
Reset-Verifiers
Set-Routes $ripgrepRoutes
$r = Run-Cmd @('check-file', 'nofile.zip', '--url', $rgUrl, '--sha256', $RG, '--policy', 'enforce')
Check 'check-file: one line, verified by the native check, exit 0 under enforce' ($r.Code -eq 0 -and $r.Text -match 'provenance: built by BurntSushi/ripgrep, signature verified by native PowerShell check' -and @($r.Text.Trim() -split "`n").Count -eq 1) $r.Text
$r = Run-Cmd @('check-file', 'nofile.zip', '--url', $rgUrl, '--sha256', $RG, '--json')
$cj = $r.Text | ConvertFrom-Json
Check 'check-file --json: the result object' ($cj.verdict -eq 'attested-by-repo' -and $cj.verified -eq $true -and $cj.repo -eq 'BurntSushi/ripgrep') $r.Text
$script:NativeOn = $false
Reset-Verifiers
$r = Run-Cmd @('check-file', 'nofile.zip', '--url', $rgUrl, '--sha256', $RG, '--policy', 'enforce')
Check 'check-file: no verifier means exit 2 under enforce' ($r.Code -eq 2 -and $r.Text -match 'signature not verified') $r.Text
$r = Run-Cmd @('check-file', 'nofile.zip', '--url', $rgUrl, '--sha256', $RG, '--policy', 'warn')
Check 'check-file: the same under warn is exit 0' ($r.Code -eq 0 -and $r.Text -match 'signature not verified') $r.Text
$r = Run-Cmd @('check-file', 'x.zip', '--url', 'https://example.org/x.zip', '--sha256', $RG, '--policy', 'enforce')
Check 'check-file: a URL that is not a GitHub release is skipped, exit 0' ($r.Code -eq 0 -and $r.Text -match 'provenance: not a GitHub release download URL') $r.Text
Set-Routes @((Route 'attestations' (New-Resp 404 '{}')))
$r = Run-Cmd @('check-file', 'nofile.zip', '--url', $rgUrl, '--sha256', $RG, '--policy', 'enforce')
Check 'check-file: no attestation is a note, exit 0 under enforce' ($r.Code -eq 0 -and $r.Text -match 'provenance: no attestation found') $r.Text
$r = Run-Cmd @('check-file', 'nofile.zip')
Check 'check-file: missing options are refused, exit 1' ($r.Code -eq 1 -and $r.Text -match 'needs <file>, --url and --sha256') $r.Text
Set-Routes $ripgrepRoutes


# release bundles found next to the asset, through check-file
$spUrl = 'https://github.com/non7top/scoop-sigstore/releases/download/v0.3.0/scoop-provenance.ps1'
$acUrl = 'https://github.com/non7top/apt-cosign/releases/download/v0.8.2/apt-cosign_0.8.2_amd64.deb'
$script:NativeOn = $true
Reset-Verifiers
Set-Routes @((Route 'v0\.3\.0/scoop-provenance\.ps1\.cosign\.bundle$' (New-Resp 200 $spText)))
$r = Run-Cmd @('check-file', 'x', '--url', $spUrl, '--sha256', $SPD, '--policy', 'enforce')
Check 'release bundle: found next to the asset, verified, and no API request' ($r.Code -eq 0 -and $r.Text -match 'provenance: built by non7top/scoop-sigstore, signature verified by native PowerShell check \(release bundle\)' -and @($script:HttpLog | Where-Object { $_ -match 'api\.github\.com' }).Count -eq 0 -and @($script:HttpLog).Count -eq 3) (($script:HttpLog -join ' ') + ' ' + $r.Text)
Set-Routes @((Route 'v0\.8\.2/apt-cosign_0\.8\.2_amd64\.deb\.sigstore$' (New-Resp 200 $acText)))
$r = Run-Cmd @('check-file', 'x', '--url', $acUrl, '--sha256', $ACD, '--policy', 'enforce')
Check 'release bundle: the .sigstore name of apt-cosign works too' ($r.Code -eq 0 -and $r.Text -match 'built by non7top/apt-cosign, signature verified by native PowerShell check \(release bundle\)') $r.Text
$bf = Join-Path $tmp 'explicit-bundle.json'
[IO.File]::WriteAllText($bf, $spText)
Set-Routes @()
$r = Run-Cmd @('check-file', 'x', '--url', $spUrl, '--sha256', $SPD, '--bundle', $bf, '--policy', 'enforce')
Check 'release bundle: --bundle with a path is used, with no request at all' ($r.Code -eq 0 -and $r.Text -match 'signature verified by native PowerShell check \(release bundle\)' -and @($script:HttpLog).Count -eq 0) (($script:HttpLog -join ' ') + ' ' + $r.Text)
Set-Routes @((Route 'v0\.3\.0/scoop-provenance\.ps1\.cosign\.bundle$' (New-Resp 200 $spText)))
$r = Run-Cmd @('check-file', 'x', '--url', $spUrl, '--sha256', $RG, '--policy', 'enforce')
Check 'release bundle: a bundle for another digest is verification-failed, exit 2' ($r.Code -eq 2 -and $r.Text -match 'verification-failed|did not verify' -and $r.Text -match 'another digest') $r.Text
$script:NativeTrust.Fulcio = @()
$r = Run-Cmd @('check-file', 'x', '--url', $spUrl, '--sha256', $SPD, '--policy', 'enforce')
Check 'release bundle: one that cannot be judged falls back to the lookup and says so, exit 0 when nothing is attested' ($r.Code -eq 0 -and $r.Text -match 'no attestation found' -and @($script:HttpLog | Where-Object { $_ -match 'api\.github\.com' }).Count -eq 1) $r.Text
$script:NativeTrust.Fulcio = $saved
Set-Routes @((Route 'v0\.3\.0/scoop-provenance\.ps1\.cosign\.bundle$' (New-Resp 200 $spText)))
$r = Run-Cmd @('check-file', 'x', '--url', $spUrl, '--sha256', $SPD, '--policy', 'enforce', '--verifier', 'gh')
Check 'release bundle: not looked for when another verifier is chosen' (@($script:HttpLog | Where-Object { $_ -match 'releases/download' }).Count -eq 0) ($script:HttpLog -join ' ')
$script:NativeOn = $false
Reset-Verifiers
Set-Routes $ripgrepRoutes

# ---- status
function gh { }
$script:GhHandler = { param($a) if ($a[0] -eq '--version') { return @{ ExitCode = 0; Stdout = 'gh version 0.0-test'; Stderr = '' } }; return @{ ExitCode = 0; Stdout = 'ok'; Stderr = '' } }
$savedTok = $env:GH_TOKEN; $env:GH_TOKEN = 'statustoken'
Set-Routes @((Route 'api.github.com/rate_limit' (New-Resp 200 '{"resources":{"core":{"limit":5000,"remaining":4990}}}')))
Reset-Verifiers
$r = Run-Cmd @('status')
Check 'status: reports gh, token source and rate limit, exit 0' ($r.Code -eq 0 -and $r.Text -match 'gh version 0.0-test, logged in' -and $r.Text -match '4990 of 5000' -and $r.Text -match 'token from GH_TOKEN' -and $r.Text -match 'signature checks via gh attestation verify') $r.Text
Check 'status: token value is never printed' ($r.Text -notmatch 'statustoken')
$r = Run-Cmd @('status', '--json')
$sj = $r.Text | ConvertFrom-Json
Check 'status: --json' ($sj.gh.logged_in -eq $true -and $sj.github_api.remaining -eq 4990 -and $sj.signature_verification -eq 'gh attestation verify') $r.Text
Set-Routes @((Route 'api.github.com/rate_limit' (New-Resp 403 '{}')))
Reset-Verifiers
$r = Run-Cmd @('status')
Check 'status: API failure gives exit 1' ($r.Code -eq 1 -and $r.Text -match 'NOT reachable \(HTTP 403\)') $r.Text
Remove-Item function:\gh
$env:GH_TOKEN = $savedTok
$script:GhHandler = { param($a) @{ ExitCode = 1; Stdout = ''; Stderr = 'no handler' } }
Reset-Verifiers
Set-Routes @((Route 'api.github.com/rate_limit' (New-Resp 200 '{"resources":{"core":{"limit":60,"remaining":59}}}')))
$r = Run-Cmd @('status')
Check 'status: no verifier gives exit 1 and says lookups only' ($r.Code -eq 1 -and $r.Text -match 'none available' -and $r.Text -match 'native check\s+off') $r.Text
$script:NativeOn = $true
Reset-Verifiers
$r = Run-Cmd @('status')
Check 'status: native check counts as a verifier, exit 0' ($r.Code -eq 0 -and $r.Text -match 'native check\s+built in' -and $r.Text -match 'signature checks via native PowerShell check') $r.Text
$sj = (Run-Cmd @('status', '--json')).Text | ConvertFrom-Json
Check 'status: --json native_check' ($sj.native_check.enabled -eq $true -and $sj.native_check.usable -eq $true -and $sj.signature_verification -eq 'native PowerShell check') ($sj | ConvertTo-Json -Depth 4)
$script:NativeOn = $false
Reset-Verifiers

# The entry point as a real script: the JSON and the exit code both have to come through
$shimFile = Join-Path (Join-Path $here '..') 'libexec/scoop-provenance.ps1'
$pwshExe = (Get-Process -Id $PID).Path
$env:HTTPS_PROXY = 'http://127.0.0.1:9'
$childOut = @(& $pwshExe -NoProfile -File $shimFile status --json)
$childCode = $LASTEXITCODE
$env:HTTPS_PROXY = $null
$childJson = try { ($childOut -join "`n") | ConvertFrom-Json } catch { $null }
Check 'script run: status --json prints the report' ($childJson -and $childJson.tool.name -eq 'scoop-provenance') ($childOut -join ' ')
Check 'script run: exit code 1 when the API is unreachable' ($childCode -eq 1) "exit $childCode"

Remove-Item -Recurse -Force $tmp
Write-Host ''
Write-Host "$($script:pass) passed, $($script:fail) failed"
exit $(if ($script:fail -gt 0) { 1 } else { 0 })
