# Real installs with the Scoop prototype that has the download hook (fork branch) and the
# scoop-provenance.ps1 of this checkout. Run on a Windows runner after Scoop is installed.
param(
    [Parameter(Mandatory)][string]$ForkDir,
    [Parameter(Mandatory)][string]$Shim
)
$ErrorActionPreference = 'Stop'

$scoopRoot = Join-Path $env:USERPROFILE 'scoop'
$core = Join-Path $scoopRoot 'apps\scoop\current'

function Invoke-Scoop([string[]]$ScoopArgs) {
    $text = (& scoop @ScoopArgs *>&1 | Out-String)
    Write-Host $text
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text }
}

# 1. The fork's Scoop code over the installed core: all of it, since develop needs files the release lacks
robocopy $ForkDir $core /MIR /XD .git /NFL /NDL /NJH /NJS /NP | Out-Null
if ($LASTEXITCODE -ge 8) { throw "robocopy failed with $LASTEXITCODE" }
$global:LASTEXITCODE = 0
if (-not (Select-String -Path (Join-Path $core 'lib\download.ps1') -Pattern 'Invoke-ProvenanceCheck' -Quiet)) { throw 'the hook is not in the installed core' }

# 2. The command, in the place Scoop looks for external commands
Copy-Item $Shim (Join-Path $scoopRoot 'shims\scoop-provenance.ps1') -Force

# 3. enforce: an attested download is checked and installs
$null = Invoke-Scoop @('config', 'provenance', 'enforce')
$r = Invoke-Scoop @('install', 'ripgrep')
if ($r.Text -notmatch 'provenance: built by BurntSushi/ripgrep, signature verified by') { throw 'ripgrep: no verified provenance line' }
if (-not (Test-Path (Join-Path $scoopRoot 'apps\ripgrep\current'))) { throw 'ripgrep was not installed' }
Write-Host '== ok: an attested download installs under enforce'

# 4. enforce with a verifier that cannot run: the install stops before extraction
$null = Invoke-Scoop @('uninstall', 'ripgrep')
$null = Invoke-Scoop @('config', 'provenance_verifier', 'gh')
$r = Invoke-Scoop @('install', 'ripgrep')
if (Test-Path (Join-Path $scoopRoot 'apps\ripgrep\current')) { throw 'ripgrep was installed although the check could not verify it' }
if ($r.Text -notmatch 'provenance check of') { throw 'no provenance failure message' }
Write-Host '== ok: an unverified download is refused under enforce'

# 5. enforce: a download without an attestation is a note, not a failure
$null = Invoke-Scoop @('config', 'rm', 'provenance_verifier')
$r = Invoke-Scoop @('install', '7zip')
if ($r.Text -notmatch 'provenance: no attestation found') { throw '7zip: no not-attested line' }
if (-not (Test-Path (Join-Path $scoopRoot 'apps\7zip\current'))) { throw '7zip was not installed' }
Write-Host '== ok: a download without an attestation installs'

# 6. enforce: a release that ships its Sigstore bundle is verified from that file, with no API lookup
$null = Invoke-Scoop @('bucket', 'add', 'sigstore-shell', 'https://github.com/non7top/sigstore-shell')
$r = Invoke-Scoop @('install', 'sigstore-shell-cli')
if ($r.Text -notmatch 'provenance: built by non7top/sigstore-shell, signature verified by native PowerShell check \(release bundle\)') { throw 'sigstore-shell-cli: not verified from its release bundle' }
Write-Host '== ok: a release bundle is found next to the download and verified'

# 7. off: nothing is printed
$null = Invoke-Scoop @('uninstall', '7zip')
$null = Invoke-Scoop @('config', 'provenance', 'off')
$r = Invoke-Scoop @('install', '7zip')
if ($r.Text -match 'provenance') { throw 'provenance output with the setting off' }
Write-Host '== ok: off does nothing'
