# Live run of libexec/scoop-provenance.ps1 as a separate process against the real GitHub API
# (unauthenticated unless GH_TOKEN is set). Uses a fake scoop root; needs network. pwsh -File tests/smoke.ps1
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cmd = Join-Path (Join-Path $here '..') 'libexec/scoop-provenance.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('scoop-smoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$env:SCOOP = $root
$env:XDG_CONFIG_HOME = Join-Path $root 'xdg'

function New-App([string]$App, $Manifest) {
    $app = Join-Path (Join-Path $root 'apps') $App
    $vdir = Join-Path $app ([string]$Manifest.version)
    New-Item -ItemType Directory -Force $vdir | Out-Null
    $Manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $vdir 'scoop-manifest.json')
    New-Item -ItemType SymbolicLink -Path (Join-Path $app 'current') -Target $vdir | Out-Null
}

New-App 'ripgrep' (Get-Content (Join-Path $here 'fixtures/manifest-ripgrep.json') -Raw | ConvertFrom-Json)
if ($env:PROV_TEST_RG_ZIP -and (Test-Path $env:PROV_TEST_RG_ZIP)) {
    New-Item -ItemType Directory -Force (Join-Path $root 'cache') | Out-Null
    Copy-Item $env:PROV_TEST_RG_ZIP (Join-Path $root 'cache/ripgrep#16.0.0#abc1234.zip')
}
New-App 'gg' ([pscustomobject]@{ version = '0.46.0'; architecture = [pscustomobject]@{ '64bit' = [pscustomobject]@{
    url = 'https://github.com/gulbanana/gg/releases/download/v0.46.0/gg_0.46.0_x64_en-US.msi'
    hash = '6b83a091e29b40c1e674c9d0a02bf028e663dd4753bd057874dfcceff6676f7d' } } })
New-App 'gh' ([pscustomobject]@{ version = '2.105.0'; architecture = [pscustomobject]@{ '64bit' = [pscustomobject]@{
    url = 'https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_windows_amd64.zip'
    hash = '8813a72c899900afaa10e3fec8fbc64b908c89dbfe837e95ed2fa500fc140627' } } })
New-App 'plain' ([pscustomobject]@{ version = '1'; url = 'https://example.com/x.zip'; hash = ('0' * 64) })

foreach ($a in @('ripgrep', 'gg', 'gh', 'plain')) {
    Write-Host "== scoop provenance $a"
    & pwsh -NoProfile -File $cmd $a
    Write-Host "exit code $LASTEXITCODE"
}
Write-Host '== receipt for ripgrep'
Get-Content (Join-Path $root 'apps/ripgrep/16.0.0/provenance.json')
Remove-Item -Recurse -Force $root
