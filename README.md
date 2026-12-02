# scoop-sigstore

`scoop provenance <app>` checks which GitHub repo built the files an installed Scoop app was downloaded from. It uses the Sigstore build attestations that publishers already create on GitHub, so it needs no change by publishers and no change to Scoop.

Status: early. The offline tests pass on Linux with PowerShell 7. On Windows PowerShell 5.1 with a real Scoop install, `scoop provenance status` and `scoop provenance ripgrep` (verified by `sigstore-shell-cli`, no token, no `gh`) have each run once. Other apps, `gh` as the verifier, PowerShell 7 and the policy settings have not been run on Windows.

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
scoop provenance <app> [-g] [-a] [--json] [--no-receipt] [--policy off|warn|enforce]
scoop provenance status [--json]
```

For each file in the app's manifest it looks up the attestation by the manifest's sha256 digest, reads the repo from the signing certificate, and compares it with the repo in the download URL. Verdicts: `attested-by-repo`, `release-attestation-only`, `not-attested`, `mismatch`, `verification-failed`, `error`, `not-applicable`.

A lookup by digest alone does not verify a signature. The signature is verified only when the download is still in the Scoop cache and a verifier ran on it. The result then says `verified`. Without a cached file the output says "lookup by digest, signature not verified".

Verifiers, tried in this order:
- `sigstore-shell-cli` (https://github.com/non7top/sigstore-shell), which needs no login. If it could not check the file and `gh` is logged in, `gh attestation verify` runs next.
- `gh attestation verify`, which needs `gh auth login`.

`scoop provenance status` reports which tools are found, where the API token comes from, and the GitHub API rate limit. It also runs without Scoop.

## Policy

`scoop config provenance off|warn|enforce` (default `off`). The command always runs when called by hand. The policy only decides the exit code: 2 under `enforce` when a file is a mismatch, verification-failed, or attested but not checked by any verifier. `provenance_strict` makes lookup errors fail under `enforce`. `provenance_require` makes files without an attestation by the repo fail under `enforce`.

## Tests

```
make test     # offline, in a throwaway PowerShell container
make smoke    # live GitHub API calls, unauthenticated
```

`make test` runs 81 checks. Setting `PROV_TEST_DATA`, `PROV_TEST_RG_ZIP` and `PROV_TEST_GG_MSI` (see the Makefile) adds the checks that need real downloads, 98 in all.

## Audit and plan

`scripts/audit.sh` counts how many manifests in a Scoop bucket point at a GitHub release with an attestation. Its output for ScoopInstaller/Main and Extras on 2026-11-24 is in `data/`: of 2622 queried manifests, 149 (5.7%) have a build provenance attestation from the repo in the download URL.

`project.md` holds the full plan, the audit method and numbers, the design choices and what is not tested.

## Licence

Apache-2.0, see [LICENSE](LICENSE).
