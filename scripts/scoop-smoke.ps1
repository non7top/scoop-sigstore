# Run after `scoop install bucket/scoop-provenance.json`: the shim as a real Scoop command on Windows.
$ErrorActionPreference = 'Stop'

$manifest = Get-Content (Join-Path $PSScriptRoot '..\bucket\scoop-provenance.json') -Raw | ConvertFrom-Json

# Exit code 1 only means no verifier is installed yet, so it is not checked here. Write-Host output
# is on the information stream, hence *>&1.
$statusText = (scoop provenance status *>&1 | Out-String)
Write-Host $statusText
if ($statusText -notmatch 'scoop-provenance (\S+) on PowerShell') { throw "no version line in the status output" }
if ($Matches[1] -ne $manifest.version) {
    throw "scoop provenance says $($Matches[1]), the manifest says $($manifest.version)"
}

scoop bucket add sigstore-shell https://github.com/non7top/sigstore-shell
scoop install sigstore-shell-cli ripgrep
if ($LASTEXITCODE -ne 0) { throw "scoop install exited with $LASTEXITCODE" }

$out = (scoop provenance ripgrep *>&1 | Out-String)
$code = $LASTEXITCODE
Write-Host $out
if ($code -ne 0) { throw "scoop provenance ripgrep exited with $code" }
if ($out -notmatch 'attested-by-repo' -or $out -notmatch 'signature verified by') {
    throw 'scoop provenance ripgrep did not report a verified signature'
}

# Versions with a verifier row in status take --verifier. sigstore-shell-cli must verify; the native
# check is only reported, so a problem there does not block the manifest update.
if ($statusText -match '(?m)^\s+verifier\s') {
    $viaSsc = (scoop provenance ripgrep --verifier sigstore-shell-cli *>&1 | Out-String)
    $code = $LASTEXITCODE
    Write-Host $viaSsc
    if ($code -ne 0 -or $viaSsc -notmatch 'signature verified by sigstore-shell-cli') {
        throw 'scoop provenance ripgrep --verifier sigstore-shell-cli did not report a signature verified by sigstore-shell-cli'
    }
    $viaNative = (scoop provenance ripgrep --verifier native *>&1 | Out-String)
    Write-Host $viaNative
    if ($viaNative -notmatch 'signature verified by native PowerShell check') {
        Write-Host '::warning::the native check did not verify ripgrep on this runner'
    }
}

# The uninstaller removes the copy in shims, so `scoop provenance` is gone with the app.
$shimCopy = Join-Path $env:USERPROFILE 'scoop\shims\scoop-provenance.ps1'
if (-not (Test-Path $shimCopy)) { throw "post_install did not put $shimCopy in place" }
scoop uninstall scoop-provenance
if ($LASTEXITCODE -ne 0) { throw "scoop uninstall exited with $LASTEXITCODE" }
if (Test-Path $shimCopy) { throw "the uninstaller left $shimCopy behind" }
