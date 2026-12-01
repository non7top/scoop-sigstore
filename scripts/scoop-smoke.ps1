# Run after `scoop install bucket/scoop-provenance.json`: the shim as a real Scoop command on Windows.
$ErrorActionPreference = 'Stop'

$manifest = Get-Content (Join-Path $PSScriptRoot '..\bucket\scoop-provenance.json') -Raw | ConvertFrom-Json

# Exit code 1 only means no verifier is installed yet, so it is not checked here.
$status = (scoop provenance status --json | Out-String) | ConvertFrom-Json
Write-Host "scoop provenance $($status.tool.version), PowerShell $($status.powershell.version) ($($status.powershell.edition))"
if ($status.tool.version -ne $manifest.version) {
    throw "scoop provenance says $($status.tool.version), the manifest says $($manifest.version)"
}

scoop bucket add sigstore-shell https://github.com/non7top/sigstore-shell
scoop install sigstore-shell-cli ripgrep
if ($LASTEXITCODE -ne 0) { throw "scoop install exited with $LASTEXITCODE" }

$out = (scoop provenance ripgrep | Out-String)
Write-Host $out
if ($LASTEXITCODE -ne 0) { throw "scoop provenance ripgrep exited with $LASTEXITCODE" }
if ($out -notmatch 'attested-by-repo' -or $out -notmatch 'signature verified by sigstore-shell-cli') {
    throw 'scoop provenance ripgrep did not report a signature verified by sigstore-shell-cli'
}

# The uninstaller removes the copy in shims, so `scoop provenance` is gone with the app.
$shimCopy = Join-Path $env:USERPROFILE 'scoop\shims\scoop-provenance.ps1'
if (-not (Test-Path $shimCopy)) { throw "post_install did not put $shimCopy in place" }
scoop uninstall scoop-provenance
if ($LASTEXITCODE -ne 0) { throw "scoop uninstall exited with $LASTEXITCODE" }
if (Test-Path $shimCopy) { throw "the uninstaller left $shimCopy behind" }
