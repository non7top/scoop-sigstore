# scoop-sigstore

`scoop provenance <app>` checks which GitHub repo built the files an installed Scoop app was downloaded from. It uses the Sigstore build attestations that publishers already create on GitHub, so it needs no change by publishers and no change to Scoop.

Status: early. The offline tests pass on Linux with PowerShell 7. On Windows PowerShell 5.1 with a real Scoop install, `scoop provenance status` and `scoop provenance ripgrep` (verified by `sigstore-shell-cli`, no token, no `gh`) have each run once. The built-in check has verified files only on Linux with PowerShell 7; on the Windows test machine `status` reports it as usable, and no Windows run that verified a file with it is recorded here. Other apps, `gh` as the verifier, PowerShell 7 and the policy settings have not been run on Windows.

## Install

```
scoop bucket add sigstore-shell https://github.com/non7top/sigstore-shell
scoop bucket add scoop-sigstore https://github.com/non7top/scoop-sigstore
scoop install sigstore-shell-cli scoop-provenance
```

`sigstore-shell-cli` is the verifier that needs no login. `scoop-provenance` only suggests it, because Scoop cannot install from a bucket you have not added. The manifest lists the 64bit architecture only. On Windows 10 on arm64, Scoop looks for a 32bit entry, which the manifest does not have; this is read from Scoop's source, not run.

Each release carries `scoop-provenance.ps1`, `SHA256SUMS` and a cosign bundle for each, with a build attestation. Check the script with `gh attestation verify scoop-provenance.ps1 --repo non7top/scoop-sigstore`.

Without Scoop's bucket mechanism, copy `libexec/scoop-provenance.ps1` into the `shims` folder of your Scoop root (for example `~\scoop\shims`). Scoop runs any `scoop-<name>.ps1` it finds there as `scoop <name>`.

## Use

```
scoop provenance <app> [-g] [-a] [--json] [--no-receipt] [--policy off|warn|enforce] [--verifier auto|sigstore-shell-cli|gh|native]
scoop provenance status [--json] [--verifier auto|sigstore-shell-cli|gh|native]
scoop provenance check-file <file> --url <url> --sha256 <hash> [--json] [--policy off|warn|enforce] [--verifier ...]
```

For each file in the app's manifest it looks up the attestation by the manifest's sha256 digest, reads the repo from the signing certificate, and compares it with the repo in the download URL. Verdicts: `attested-by-repo`, `release-attestation-only`, `not-attested`, `mismatch`, `verification-failed`, `error`, `not-applicable`.

Example (the check of an installed ripgrep):

```
> scoop provenance ripgrep
Provenance of ripgrep 16.0.0 (policy: off)

attested-by-repo: built by the repo named in the download URL
  file       ripgrep-16.0.0-x86_64-pc-windows-msvc.zip [64bit]
  built by   BurntSushi/ripgrep (the repo in the URL)
  workflow   .github/workflows/release.yml @ refs/tags/16.0.0
  commit     669cb4c
  signed at  2026-11-22T22:56:46Z
  status     signature verified by native PowerShell check

Receipt: C:\Users\you\scoop\apps\ripgrep\16.0.0\provenance.json
```

Most apps print `not-attested`: the repo has not published an attestation for that file. That is not a sign the file is bad. `mismatch` and `verification-failed` are the ones to look at.

A lookup by digest alone does not verify a signature. The signature is verified by a verifier, and the result then says `verified`. Without any verifier the output says "lookup by digest, signature not verified".

Verifiers, tried in this order:
- The built-in PowerShell check, which needs nothing installed and no cached file. If it verifies, that is the result. If it finds the signature does not verify, that is final and the others are not asked. If it cannot judge (a root it does not know, a release attestation, a bundle type it does not handle), the next one runs.
- `sigstore-shell-cli` (https://github.com/non7top/sigstore-shell), which needs no login. It runs only on a download that is still in the Scoop cache. If it could not check the file and `gh` is logged in, `gh attestation verify` runs next.
- `gh attestation verify`, which needs `gh auth login` and also needs the cached file.

### Built-in check

It verifies the attestation bundle that GitHub returned, in PowerShell and .NET only: the Fulcio certificate chain, the Rekor signed entry timestamp (and the inclusion proof and checkpoint when the bundle has them), the DSSE signature, that the signed statement is SLSA build provenance naming the manifest sha256, and that the certificate was issued to GitHub Actions. The repo comes from the verified certificate.

What it does not do:
- The Sigstore root keys are built into the script, not fetched through TUF. After a Sigstore root change an old script says "could not verify it", which keeps the lookup verdict and fails `enforce`; it never says `verified` on stale roots. Update the script to refresh them.
- Without the cached file it checks that the signature is genuine for the manifest sha256, not the file bytes (Scoop checked those against the manifest hash when it downloaded). The output and the receipt (`file_checked`) say so.
- It does not check the certificate transparency SCT, RFC 3161 timestamps or Rekor v2 entries, and not GitHub's own release attestations. Bundles that need those are reported as not verifiable here, not as failed.
- It needs .NET Framework 4.7 or later on Windows PowerShell 5.1 (not run there yet).

`scoop config provenance_native false` turns it off for the default `auto` choice, which then starts with `sigstore-shell-cli`.

### Choosing the verifier

`--verifier <name>` picks one method for this run, and `scoop config provenance_verifier <name>` sets it for every run. The option wins over the config value. The names are `auto` (the default: the order above), `sigstore-shell-cli`, `gh` and `native`.

A named verifier is the only one used. If it cannot run (not installed, `gh` not logged in, no cached file for the two that need one), the file stays unverified and the output says why, and `enforce` fails it. `native` runs even when `provenance_native` is false. An unknown name is refused with exit 1. `gh release verify-asset`, used for release-only attestations, runs only with `auto` or `gh`.

`scoop provenance status` reports which tools are found, whether the built-in check is usable, where the API token comes from, and the GitHub API rate limit. It also runs without Scoop. Example:

```
> scoop provenance status
scoop-provenance 0.2.0 on PowerShell 5.1.26100.9818 (Desktop)
  scoop command        found
  scoop root           C:\Users\you\scoop (has apps), policy 'off'
  verifier             auto: the native check, then sigstore-shell-cli, then gh
  native check         built in (Sigstore public good roots)
  sigstore-shell-cli   found sigstore-shell-cli 0.4.2
  gh                   not found
  lookup cache         on, C:\Users\you\scoop\cache\provenance
  github api           reachable, 53 of 60 requests left, token from none (unauthenticated)
  signature checks via native PowerShell check
```

The GitHub API allows 60 requests an hour without a token. A token from `GH_TOKEN`, `GITHUB_TOKEN` or a logged-in `gh` raises that.

### Try it without installing

Download the script and run it as a file:

```
$f = "$env:TEMP\scoop-provenance.ps1"
iwr https://raw.githubusercontent.com/non7top/scoop-sigstore/master/libexec/scoop-provenance.ps1 -OutFile $f
& $f status
& $f ripgrep
```

Do not feed it to `iex`: the script ends with `exit`, which closes the PowerShell session when the text is evaluated that way.

### API limits

Each GitHub release file costs one request to `api.github.com` (the attestation lookup, a 404 included). GitHub allows 60 requests an hour per IP address without a token and 5,000 an hour with one, so updating many apps without a token can reach the limit, and so can several people behind one IP.

- Set a token once with `scoop config gh_token <token>`. The command reads the same places Scoop does for its own downloads, in this order: `SCOOP_GH_TOKEN`, `scoop config gh_token`, `GH_TOKEN`, `GITHUB_TOKEN`, then a logged-in `gh`. `status` shows which one is in use, never the value.
- Lookups are cached by digest in `<scoop cache>\provenance`: an attestation for 30 days, a not-attested answer for 24 hours (`scoop config provenance_cache_hours <n>`). `scoop config provenance_cache false` turns the cache off. Errors are never cached.
- When the limit is hit, the remaining lookups of that run are skipped, the reset time is remembered in the cache folder so later runs skip until then, and one note says how many files were not looked up. A lookup error never fails `enforce` unless `provenance_strict` is on.
- Downloading a release file from github.com (for example a Sigstore bundle shipped next to an asset) is not an API request and does not use the limit.

### Checking one file

`check-file` checks a file that is not an installed app yet. It looks the `--sha256` up for the GitHub repo in `--url` and prints one line, for example `provenance: built by BurntSushi/ripgrep, signature verified by native PowerShell check`. `--json` prints the result object instead. The exit code is 2 under `enforce` when the file fails, 1 for missing options, and 0 otherwise. A download hook in Scoop is meant to call it right after Scoop's own hash check.

### Bundle files shipped with a release

If the publisher ships the Sigstore bundle next to the asset, the check downloads it from the release page and verifies it with the built-in check. That is a plain download from github.com and not a request to `api.github.com`, so it does not use the API limit. The names looked for are `<asset>.sigstore.json`, `<asset>.sigstore` and `<asset>.cosign.bundle`. Examples: the `.cosign.bundle` files of sigstore-shell and of this repo, and the `.sigstore` file of apt-cosign.

- It checks the same things as for a GitHub attestation: the certificate chain, the log entry, the signature over the file's digest, and that the certificate was issued to GitHub Actions for the repository in the download URL. The result says `(release bundle)` after the verifier name.
- A bundle that fails verification is `verification-failed`. One that cannot be judged (unknown root, another repository, another kind of bundle) is skipped with a note, and the GitHub attestation lookup runs as before.
- Publishers add it to a release workflow with `cosign sign-blob --yes --bundle "$file.sigstore.json" "$file"` and upload the file.
- `scoop config provenance_release_bundles false` turns the lookup off. `check-file --bundle <path or url>` verifies the bundle you name instead of looking for one. It is used with the default verifier and with `native`.

## Policy

`scoop config provenance off|warn|enforce` (default `off`). The command always runs when called by hand. The policy only decides the exit code: 2 under `enforce` when a file is a mismatch, verification-failed, or attested but not checked by any verifier. `provenance_strict` makes lookup errors fail under `enforce`. `provenance_require` makes files without an attestation by the repo fail under `enforce`.

Exit codes: 0 when the check ran; 1 for a usage error, an app that is not installed, an unknown verifier, or `status` with no usable verifier or an unreachable GitHub API; 2 only under `enforce`, for the cases above.

## Tests

```
make test     # offline, in a throwaway PowerShell container
make smoke    # live GitHub API calls, unauthenticated
```

`make test` runs 143 checks. Setting `PROV_TEST_DATA`, `PROV_TEST_RG_ZIP` and `PROV_TEST_GG_MSI` (see the Makefile) adds the checks that need real downloads.

## Audit and plan

`scripts/audit.sh` counts how many manifests in a Scoop bucket point at a GitHub release with an attestation. Its output for ScoopInstaller/Main and Extras on 2026-11-24 is in `data/`: of 2622 queried manifests, 149 (5.7%) have a build provenance attestation from the repo in the download URL.

`project.md` holds the full plan, the audit method and numbers, the design choices and what is not tested.

## Licence

Apache-2.0, see [LICENSE](LICENSE).
