# scoop-sigstore: Sigstore provenance checks for Scoop

Status: draft, 2026-11-24. Nothing is built. Third front end for the idea in the Sigstore
proposal, after sigstore-shell (Windows Explorer) and apt-cosign (apt).

## 1. Goal

Make Scoop check that a downloaded app is the file the publisher's CI built, and from which
repository, using the Sigstore attestations publishers already create. Full support means:
an install-time check, a command to inspect what was checked, a way for buckets to enforce it,
and a policy the user controls. The existing hash check stays; this adds to it.

This project stands on its own. It is a patch and proposal to Scoop, built on what already
exists: Scoop manifests (URL and hash) and GitHub attestations. It needs no official
Sigstore pattern and no change by publishers or by GitHub.

## 2. What Scoop does today (read from its source, 2026-11-24)

- A manifest has `url`, `hash`, `homepage`, and for GitHub projects `checkver: "github"`.
- Scoop checks the download against the manifest hash (`check_hash` in `lib/download.ps1`;
  md5, sha1, sha256, sha512). On mismatch it deletes the file and aborts. A manifest with no
  hash is accepted with a warning.
- Install order (`install_app` in `lib/install.ps1`): download and hash check, extract,
  `pre_install`, installer, shims, `post_install`. Manifest hooks run after extraction, too
  late to check the download.
- No extension point for extra verification exists in `lib/download.ps1`.
- When `autoupdate` has no `hash`, the bucket bot downloads the file and hashes it itself.
  The recorded hash is then whatever was served at that moment.
- Scoop finds commands as `scoop-<name>.ps1` in its own `libexec` and in `$scoopdir\shims`
  (`lib/commands.ps1`). A command script in `shims` needs no Scoop patch.
- Config is a JSON file at `%USERPROFILE%\.config\scoop\config.json` (or `XDG_CONFIG_HOME`),
  read with `get_config` and written with `set_config`.
- Scoop is licensed "Unlicense or MIT", at the user's option.
- Open request: ScoopInstaller/Scoop issue 6113 "Add `cosign` support". A maintainer asked
  whether it meant signing Scoop itself or manifests and buckets; the answer was "Scoop itself
  (as an app) and app downloads". No design followed.

## 3. Why it can work

- Publishers already attest. Latest release of four repos I checked (not taken from the
  buckets): fd 23 of 23 assets, gh 22 of 22, jq 27 of 29, ripgrep 16 of 34. All three Windows
  zips in Scoop's ripgrep manifest are attested, and the manifest hashes equal the attested
  digests. One ripgrep attestation I inspected is a Sigstore v0.3 bundle with a SLSA
  provenance statement.
- The manifest URL names the repo, as the apt URL does in apt-cosign. Audit of both big
  buckets (below): 2749 of 4200 manifests download from a GitHub release asset, 2130 of those
  are archives and 478 are single exes.
- GitHub's lookup by digest needs an owner or repo. The manifest URL supplies it, so no
  embedded claim in the binary is needed here.

### 3.1 Audit of Main and Extras (2026-11-24)

How: `scripts/audit.sh` (bash, jq, openssl, an authenticated `gh`), read-only. Shallow clones
of ScoopInstaller/Main (99925fc) and ScoopInstaller/Extras (321c034), every file in `bucket/`
(1721 + 2479 = 4200 manifests). Per manifest: the first download URL (`url`, then
`architecture` 64bit, arm64, 32bit) with the hash next to it. If the URL is
`github.com/<owner>/<repo>/releases/download/...` and the hash is sha256, the script calls
`gh api repos/<owner>/<repo>/attestations/sha256:<hash>`, decodes each returned certificate
with openssl and reads the repo from the Fulcio extension "Source Repository URI"
(1.3.6.1.4.1.57264.1.12, with 1.3.6.1.4.1.57264.1.5 as fallback). It does not use the
statement's predicate for the repo, and it does not verify signatures: "attested" means the
API returned an attestation whose certificate names the URL's repo. As a sanity check it also
confirmed that the statement's subject digest equals the manifest hash (true for every
attestation it could read, see the row on bundles not inline). Pacing: 0.25 s between calls,
stop below 100 remaining calls, retry 5xx, 403, 429 and transport errors (3 attempts in all). First a
run on every 20th manifest (209 manifests, 128 queries, 0 errors), then the full run, seeded
with those rows (the same script version). Data: `data/audit-full-2026-11-24.csv`, one row per
manifest.

| | Main | Extras | Both |
|---|---:|---:|---:|
| manifests | 1721 | 2479 | 4200 |
| GitHub release-download URL | 1240 | 1509 | 2749 |
| other github.com URL (source archive, raw, releases/latest), not applicable | 21 | 16 | 37 |
| other host, not applicable | 460 | 954 | 1414 |
| release-download URLs that are archives | 963 | 1167 | 2130 |
| release-download URLs that are single exes | 229 | 249 | 478 |
| release-download URLs that are msi or other | 48 | 93 | 141 |
| hash is not sha256 (sha512 93, sha1 28, md5 6), not queried | 22 | 105 | 127 |
| queried | 1218 | 1404 | 2622 |
| attested by the repo in the URL (build provenance) | 110 | 39 | 149 |
| attested, certificate names a different repo | 0 | 0 | 0 |
| GitHub release attestation only (see below) | 83 | 49 | 132 |
| attestation found, bundle not inline | 1 | 0 | 1 |
| not attested (API 404) | 1024 | 1316 | 2340 |
| API errors | 0 | 0 | 0 |

Reading the numbers:
- Of 2622 queried manifests, 149 (5.7%) have a build provenance attestation from the repo in
  the URL, 132 (5.0%) only a GitHub release attestation, and 2340 (89.2%) none. Main is
  ahead: 110 of 1218 (9.0%) build provenance and 194 of 1218 (15.9%) with either kind,
  against 39 of 1404 (2.8%) and 88 of 1404 (6.3%) in Extras.
- By file type, build provenance attested: archives 119 of 2130, exes 22 of 478, msi 5 of 96,
  other 3 of 45 (these denominators include the 127 manifests not queried).
- Error rate: 0 of 2622 queries ended in an error status. Retries were not logged, so I cannot
  say how many calls needed one. The rate-limit budget was not a problem: one call per
  queried manifest, plus 4 calls for the 2 renamed repos.
- No mismatch in the real data. The mismatch branch of the script has therefore never run
  on a real case. The only repo differences were 2 renames: Extras `goose` (URL block/goose,
  certificate aaif-goose/goose) and `yek` (URL bodo-run/yek, certificate prooflinedev/yek).
  The script looked up both names with the repos API, got the same current repo for each, and
  counted them as attested with a note. Without that lookup they would show as mismatches.
- "GitHub release attestation": the certificate is GitHub's own "Attester" certificate (SAN
  `https://dotcom.releases.github.com`) with no repo field; the repo is only in the signed
  statement (the one I read, for gulbanana/gg, is a release/v0.2 predicate with subject
  `pkg:github/gulbanana/gg@v0.46.0`; the other 131 were not read by hand). These are
  attestations for GitHub immutable releases, not build provenance. Under the rule "repo
  only from the certificate" they are not counted as attested. If the statement is verified
  against the public root they could be, since GitHub signs them; that is a decision for the
  design.
- The one bundle not inline is Main `gh` (cli/cli): the API returned 2 attestations, both with
  `bundle: null` and only a `bundle_url` (a snappy-compressed blob). Followed afterwards by
  hand, with an independent decoder and openssl: one is a GitHub release attestation
  (SAN `https://dotcom.releases.github.com`, 6332 bytes uncompressed), the other a SLSA
  provenance bundle whose certificate names cli/cli (workflow `deployment.yml@refs/heads/trunk`,
  13991 bytes uncompressed); both statements contain the manifest digest. So `gh` belongs
  under "attested by the repo in the URL" (Main 111, both buckets 150), and the audit script
  counted it separately only because it does not follow `bundle_url`. Why these two come
  without an inline bundle is unknown: the smaller blob is smaller than an inline ripgrep
  bundle (10483 bytes), so size alone does not explain it. A verifier has to follow
  `bundle_url`; the shim in 5.9 does.
- "Not attested" is the API's 404, which means no attestation for that digest in that repo.
  It cannot tell never attested from attested elsewhere, or a repo that no longer exists.
- Limits: a snapshot of two bucket heads; only the first URL of each manifest is checked
  (other architectures are not); the hash is whatever the manifest says now; no signature
  or log verification.
- Earlier numbers from a 33-manifest sample of Main (every 30th, sorted) said 21 of 33 download
  from GitHub (64%) and 17 of 21 are archives; the full count for Main is 1240 of 1721 (72%)
  and 963 of 1240 (78%). The 209-manifest every-20th run found 6 of 133 GitHub-URL manifests
  attested (4.5%), the full run 149 of 2749 (5.4%).

## 4. Mapping from apt-cosign

- apt method on a `sigstore+https` scheme -> a provenance step after `check_hash`.
- Repo derived from the source URL by default -> repo derived from the manifest download URL
  (`github.com/<owner>/<repo>/releases/download/...`).
- `Enforce::Repo { Owner; Name; Pipeline }` -> an optional per-app or per-bucket policy with
  the same three fields.
- `apt-cosign-sign` and the hosted repo -> a bucket CI check and an example bucket.
- Each fetched file verified on its own -> each downloaded archive or installer verified on
  its own, by the digest Scoop already computed.

## 5. Design

### 5.1 The check

For each downloaded file whose URL is a GitHub release asset:
1. `check_hash` runs as today. The file's SHA-256 is then known.
2. Derive `owner/repo` from the URL. Other hosts, source tarballs and `raw.githubusercontent`
   URLs are "not applicable" and are skipped without error.
3. Look up attestations for that digest in that repo, and verify each bundle against the
   Sigstore public root. Take the identity only from the verified certificate.
4. Compare the certificate's repository (and the workflow, if the policy pins one) with the
   expected one.
5. Report one of: verified, mismatch, no attestation, lookup failed, verification failed,
   not applicable. These are the same outcomes sigstore-shell reports today.
6. Apply the policy (5.3) and write a receipt (5.4).

"No attestation" is never reported as unsafe. A lookup by digest cannot tell "never
attested" from "modified" from "attestation exists but was not found".

### 5.2 Verifier backend

Scoop is PowerShell, so the check calls an external verifier. Two backends behind one small
interface (file and expected repo in, outcome and identity out):
- `gh attestation verify <downloaded file> --repo owner/repo`, when `gh` is installed. This
  needs nothing from us: Scoop has the file, and `gh` hashes it, fetches the attestation
  from GitHub and verifies it. It is also how Homebrew's attestation check works, via the
  `gh` tool. It is the natural backend for an upstream patch. Tested on Linux with gh on
  the ripgrep 16.0.0 Windows zip: verified, with repo, workflow and commit read from the
  certificate. It also needs a login: with no stored credentials and no `GH_TOKEN` it
  exits 4 and asks for `gh auth login`. `gh` itself is installable from Main (`gh.json`).
- `sigstore-shell-cli` (provenance-core, Rust). Tested on Linux with no token and an empty gh
  config: the v0.2.0 Linux build verified the ripgrep 16.0.0 Windows zip (same repo, workflow
  and commit as gh reported) and showed 59 of 60 unauthenticated requests left. Use it for
  what `gh` does not do: a digest-only mode
  (`verify --sha256 <hex> --repo owner/repo`, to audit a bucket without downloading files),
  the receipt, and the same outcomes the Explorer tab shows. The core library already has
  `verify_digest`; the CLI today takes a file path.

Bootstrap: the verifier is itself installed through Scoop, so its first install is
unchecked. Document a manual `gh attestation verify` for it, as apt-cosign documents a manual
`cosign verify-blob` for its first install.

### 5.3 Policy

`scoop config provenance <off|warn|enforce>`; default `off` at first, `warn` once data
supports it.
- `warn`: print the outcome, continue.
- `enforce`: abort on mismatch, verification failed, an attestation found by lookup only (no
  verifier ran; needs sigstore-shell-cli, or gh logged in), and (separate setting) no attestation.
  Default for "no attestation" under `enforce` is to continue, because most files have none.
- Optional pinning, same three fields as `Enforce::Repo`: owner, repo, workflow, set per app
  or per bucket. Whether this lives in config or in a manifest property is open (section 9).
- Lookup failures (offline, rate limit) never abort an install unless the user set
  `provenance_strict`.
- Implemented in the shim (5.9): `provenance`, `provenance_strict` and `provenance_require`
  (true: under `enforce`, files without an attestation by the repo fail; a release-only
  attestation counts as without).

### 5.4 Receipt

After a check, write `provenance.json` beside `scoop-manifest.json` in the app's version
directory: archive digest, repo, workflow, commit, signing time, outcome, verifier and
version. Reason: the attestation covers the archive, and the exe extracted from it usually
has none (ripgrep and fd: the zips are attested, the exes inside return 404 from the API).
The receipt lets `scoop provenance` and the Explorer tab report on installed files. It is a
local record, weaker than a live lookup, and says so.

### 5.5 Commands

- `scoop provenance <app>`: show the receipt, or run the check on the cached download.
- `scoop provenance --audit <bucket>`: for each manifest with a GitHub URL, look up its hash
  in the repo from its URL and print counts: matches its repo, attested by another repo, no
  attestation, not applicable.
- Delivered first as `scoop-provenance.ps1` in `shims`, with no Scoop patch.

### 5.6 Bucket side

- A CI check in a bucket: a changed `url` or `hash` must have an attestation from the repo in
  the URL, and a changed repo in a URL needs review.
- Cross-check `homepage`: in the 33-manifest sample, 6 of the 21 GitHub-URL manifests also
  have a GitHub homepage, and all 6 name the same repo. The other 15 have a non-GitHub
  homepage, so this guard covers little.
- An example bucket with this CI, for the PoC.

### 5.7 Rate limits and cost

Unauthenticated GitHub API use is limited to 60 requests per hour per IP. `scoop update *`
can touch many apps. Cache verified results by digest (re-verify the stored bundle on every
hit, as sigstore-shell does), use `GH_TOKEN` or `GITHUB_TOKEN` when set, and print the
remaining limit. The user attestations endpoint also has a bulk-list call that takes digests
in the body; whether it fits is open.

### 5.8 Verifying the bucket definition (later, low priority)

What it would add: protection for the anchor. The per-file check catches a manifest whose
hash or URL points to a file the named repo did not build, but not a manifest edited to point
at a different repo that also attests; and an edited manifest can change a pin too.

It also covers network attacks on the bucket itself (reasoning, not tested):
- A forged attestation cannot pass, because bundles are verified against Sigstore's roots.
  But a man in the middle of the lookup can hide the attestation, so "no attestation" under
  `warn` would pass silently. A bucket-signed pin saying "this app is attested, require it"
  stops that downgrade, and only if the pin itself is authentic.
- A redirected download is already caught by the manifest hash, as long as the manifest is
  authentic. A tampered manifest (changed URL and hash) is not caught by the hash, which is
  why the bucket content is the weak link.
- A redirect at update time makes the bucket bot hash the wrong file. Requiring the new
  asset to be attested by the repo in its URL, in bucket CI (5.6), catches that.

Why it is not first (read 2026-11-24):
- Recent Main commits: 13 of the last 15 are unsigned commits by `github-actions[bot]`, two
  are signed human commits. The bot is the Excavator workflow, which runs every 4 hours with
  `contents: write` through `ScoopInstaller/GithubActions`. Requiring signed commits would
  reject most of Main's history.
- gitsign (keyless commit signing with Sigstore) is not shown as Verified by GitHub and is
  checked with `gitsign verify` and an expected identity. Its README gives no Windows
  install instructions.
- All 10 recent commits of the sigstore-shell repo show as verified by GitHub, so the pilot
  bucket would pass, but that adds little over trusting the repository owner.

Cheaper first steps: the bucket CI check in 5.6 (a changed repo in a URL needs review), and
a bucket that attests a snapshot of its manifests in CI. Whether the shared Excavator action
could do the same for many buckets is a question for the Scoop maintainers.

### 5.9 The shim: libexec/scoop-provenance.ps1 (written 2026-11-24)

`scoop provenance <app> [-g] [-a|--all] [--json] [--no-receipt] [--policy off|warn|enforce]`.
It reads `apps/<app>/current/scoop-manifest.json`, takes url and hash of the installed
architecture (from `scoop-install.json`; every architecture with `--all`), and for each file with
a GitHub release URL and a sha256 hash:
1. Looks up `repos/<owner>/<repo>/attestations/sha256:<hash>` (token from GH_TOKEN, GITHUB_TOKEN
   or `gh auth token`, none otherwise), follows `rel="next"`, and for a null bundle the
   `bundle_url` blob (snappy; the PowerShell code only decompresses it).
2. Reads the certificate with .NET (Source Repository URI, workflow, commit, ref, validity
   start) and checks that the statement subject contains the digest. No signature or log
   check is written in PowerShell.
3. Gives one verdict per file: attested-by-repo, release-attestation-only, not-attested,
   mismatch (only after the repos API shows the two names are not one renamed repo),
   verification-failed, error, not-applicable.
4. If the download is still in the Scoop cache (a file `<app>#<version>#*` whose sha256 equals
   the manifest hash), a verifier checks its signature: `sigstore-shell-cli verify <file> --repo
   <owner/repo>` when it is installed (no login), and when it could not check (exit 10, 12, 14 or 1)
   and gh is logged in, `gh attestation verify <file> --repo <owner/repo> --format json`; exit 11 or
   13 from sigstore-shell-cli is final, gh is not asked again. With only gh, the output says to run
   `gh auth login`. For a release-only verdict `gh release verify-asset <tag> <file> -R <owner/repo>`. Only then is `verified` true.
   Otherwise the output says "lookup by digest, signature not verified". That is the state of
   every file whose download is no longer cached, until phase 0 exists: gh has no digest-only mode.
5. Writes `provenance.json` beside `scoop-manifest.json` (schema 1: app, version, checked_at,
   policy, tool, and per file url, asset, architecture, sha256, repo, verdict, verified, backend,
   backend_version, certificate_repo, workflow, commit, ref, signed_at, detail). `--no-receipt`
   skips it. `signed_at` is the certificate validity start or the verified timestamp from gh.

`scoop-provenance.ps1 status [--json]` runs without Scoop: it reports PowerShell, gh (logged in or not),
sigstore-shell-cli, the token source (never the value), and the API rate limit; exit 0 when a
verifier is ready and the API answers, else 1. The sigstore-shell-cli exit codes (0 verified, 11
mismatch, 13 did not verify, 10 and 12 and 14 and 1 not checked) were read from its source, not run.

Exit codes: 0; 1 for usage or an app that is not installed; 2 only under `enforce` when a file
is a mismatch or verification-failed, or an attested file that no verifier checked (enforce
needs sigstore-shell-cli, or gh logged in), or an error with `provenance_strict`, or not attested or release-only
with `provenance_require`. Under `off` and `warn` the command always runs
and prints; the policy only gates the install-time hook, which does not exist yet (phase 4).

Read in the Scoop source (ScoopInstaller/Scoop master, 2026-11-24): `exec` runs
`& $cmd_path @arguments` with a string array, so switches arrive as plain strings and the shim
parses `$args` itself; `scoop-<name>.ps1` in `shims` is found as a command; `scoop config
<name> <value>` stores any name in lowercase; the config file is `$XDG_CONFIG_HOME` or
`~/.config` plus `scoop/config.json`, with a portable `<root>/config.json` when Scoop sits
in `<root>/apps/scoop/current` (the shim gets this right only through `get_config` when it runs
inside Scoop; standalone it reads just the first file); install info is `scoop-install.json`
with `architecture`, `url`, `bucket`; the cache file is `<app>#<version>#<7 hex of the URL's
sha256><ext>`, which the shim does not rely on (it matches by content hash).

Tested: 163 offline checks, 186 with the cached-file backend tests (`make test`, `tests/dryrun.ps1`; the extra
checks need `PROV_TEST_DATA`, see the Makefile) and live runs
(`make smoke`, `tests/smoke.ps1`) in a throwaway container with PowerShell 7.4.2 on
Ubuntu 22.04, HTTP and gh replaced by recorded real responses in `tests/fixtures`. The
checks cover verdicts, mismatch, rename, 404, 403, 500, pagination, bundle_url, policy and
exit codes, receipt content, and the backend choice. The live runs gave attested-by-repo for
ripgrep and gh, release-attestation-only for gg, not-applicable for a non-GitHub URL, all as
lookups without a verifier. A Windows CI run found that `--json` printed nothing and the exit code was 0 when the file runs as a
script: `exit (Invoke-Provenance $args)` swallowed the pipeline output, because the function returns
its output and the exit code together. The entry point now prints all but the last item and exits with
the last; a test runs the file as a child process.
The container tests caught one real bug (a signing time printed
in the local date format), now fixed and covered.
Also run once with the Linux build in the sigstore-shell repo's dist folder (sigstore-shell-cli 0.1.0, no token,
no gh login) on the cached ripgrep 16.0.0 zip: verdict attested-by-repo, "signature verified by
sigstore-shell-cli", exit codes 0, receipt verified=true. A release-attestation-only file (gg) stays
lookup-only without gh, since only gh release verify-asset is wired for it.

Seen in CI, not run by us: PR 62 in the sigstore-shell repo (windows-latest, Scoop installed from the
new bucket manifest) installed sigstore-shell-cli.exe 0.2.0 (hash check OK), ran it (it prints 0.1.0 for that
release) and the exe verified itself (VERIFIED); that step had GITHUB_TOKEN set, so it does not show the
no-token case on Windows. The shim itself has run once on Windows: `scoop provenance status` on
Windows PowerShell 5.1 (Desktop) through a real Scoop install, with no gh and no token. It found
sigstore-shell-cli 0.4.2, reached the API (59 of 60 requests left) and reported signature checks via
sigstore-shell-cli. It also printed two PropertyNotFoundStrict errors from Scoop's `get_config`,
because the shim's strict mode applied inside that call; fixed by calling it with strict mode off,
covered by a test that reproduces the error. A second run, on the same machine with no token and no gh: `scoop install ripgrep` (16.0.0, Main bucket),
then `scoop provenance ripgrep` gave attested-by-repo for the 64bit zip, workflow release.yml at
refs/tags/16.0.0, commit 669cb4c, "signature verified by sigstore-shell-cli", and wrote
`apps\ripgrep\16.0.0\provenance.json`. So the cached download, the `current` junction and
`sigstore-shell-cli verify` on a real file work on Windows.

Native check (written 2026-12-02, `Test-NativeBundle` and the functions above it in the script): the shim verifies
the bundle it already downloaded, in PowerShell and .NET only, so a Windows machine with neither gh nor
sigstore-shell-cli, and no cached file, still gets a signature check (phase 0 for the shim; the audit
script is unchanged). Steps: leaf certificate chain to the built-in Fulcio CAs checked by hand (DER split
of the certificate, issuer name match, ECDSA signature, CA flag, validity at the logged time); Rekor v1
signed entry timestamp over {body, integratedTime, logID, logIndex}; the log entry body (dsse 0.0.1) must carry the
same payload hash, signature and certificate; inclusion proof (RFC 9162) and checkpoint signature when
present; DSSE PAE signature with the leaf key; statement subject contains the sha256 and the predicate is
SLSA provenance; key usage, code signing EKU and issuer https://token.actions.githubusercontent.com. Verdict
states: verified, failed (a check that ran did not pass), unavailable (cannot judge: unknown CA or log key,
no signed entry timestamp, other entry kinds, GitHub release attestations, exceptions). Unavailable keeps the
lookup verdict and, like no verifier, fails `enforce`. Trust anchors (Rekor v1 key, two Fulcio chains) were
copied from `gh attestation trusted-root` (gh checks it through TUF) on 2026-12-02; the script has no TUF
client, so a rotation needs a new script. Not done: SCT check, RFC 3161 timestamps, Rekor v2 (ed25519 is not in
.NET Framework), GitHub's own CA and TSA. `scoop config provenance_native false` disables it. Without a cached
file the result is a signature on the manifest digest; the receipt has `file_checked` false then. Run so far:
the 119 offline checks in the container (PowerShell 7 on Linux), including the real ripgrep and cli/cli bundles
and changes to each signed part; not run on Windows PowerShell 5.1, where .NET Framework 4.7 is needed for
`ECDsa.Create(ECParameters)`.

Bundle files: the built-in check also verifies a message-signature bundle (cosign sign-blob, a
hashedrekord log entry) that the publisher ships as <asset>.sigstore.json, .sigstore or .cosign.bundle.
Such a download comes from github.com and is not an API request, so it does not use the 60 an hour.
The two real bundles in tests/fixtures (this repo's v0.3.0 script and apt-cosign 0.8.2) verify.

Packaging: this repo is also a Scoop bucket. `release.yml` attaches `scoop-provenance.ps1` and
`SHA256SUMS` (both attested and cosign-signed) to each release; `bucket/scoop-provenance.json` copies
the script into Scoop's `shims` folder in `post_install` and removes it in the uninstaller. A `bin` entry
does not work: for a .ps1 it writes a shim whose `$path` line uses `$PSScriptRoot`, and Scoop's
`command_path` evaluates that line in a script block where `$PSScriptRoot` is empty (CI failed with
"Cannot bind argument to parameter 'Path' because it is an empty string"; the same error reproduces
in a PowerShell 7 container, while an absolute `$path` line works). The copy also means that Scoop
finds it only in the user's `shims`, not in a global one.
The bucket workflow calls the reusable `scoop.yml` of sigstore-shell: manifest tests, an install on
windows-latest followed by `scripts/scoop-smoke.ps1`, and the autoupdate PR. The manifest lists
64bit only, because that autoupdate job requires exactly that architecture; Scoop's
`Get-SupportedArchitecture` falls back to 64bit on Windows 11 arm64 and to 32bit on Windows 10
arm64 (read in the source, not run).

Not tested: PowerShell 7 on Windows, an app whose cached download is gone, `--all`, `--json` and the
enforce policy on Windows, a real `gh attestation verify`
or `gh release verify-asset` call from PowerShell (the calls are checked against stubs, and the
output shape was recorded from gh 2.103.3 on Linux), and `sigstore-shell-cli`, which is not on
this machine (its flags and exit codes follow 5.2 and are unconfirmed).

## 6. Phases

0. Digest-only mode in sigstore-shell-cli, needed only for the audit and for checks without
   a downloaded file. Accept: `verify --sha256 X --repo O/R` returns the same exit codes as
   file mode. The upstream patch does not wait for it.
1. Audit script over Main and Extras (read-only). Accept: published numbers for the share of
   GitHub-URL manifests that are attested and match their repo.
2. `scoop-provenance.ps1` in `shims`, run on a Windows machine. Accept: `scoop provenance
   ripgrep` reports verified for the installed version.
3. Receipt writing plus Explorer tab reading it. Accept: Properties of an installed exe from
   an archive shows the archive's provenance, labelled as a receipt.
4. Upstream issue then PR to Scoop: the `provenance` config and the hook after `check_hash`
   in both download paths (direct and aria2). Accept: maintainers agree on the design first,
   anchored on issue 6113.
5. Bucket CI check and an example bucket.

Status 2026-11-24: phase 1 is done (3.1). Phase 2 is written but not accepted: the shim runs on
Linux PowerShell 7 (5.9); the acceptance run on a Windows machine, and phase 0, are open.

Later, and not blocking anything above: if attesting the exe inside an archive becomes an
official pattern and publishers adopt it, Scoop gets a second path: after extraction, verify
the exes the manifest lists in `bin` (for example `rg.exe` in the ripgrep manifest) against
the repo from the download URL, the same way as the archive. The Explorer tab can then also
verify installed exes by a live lookup, and the receipt (5.4) becomes a fallback.

## 6a. Pilot: sigstore-shell

sigstore-shell publishes through its own repo as a Scoop bucket, so the first real manifest
that goes through the provenance check is ours. Facts checked on release v0.2.0
(non7top/sigstore-shell, 2026-11-24):
- The six real files each have one attestation: `SHA256SUMS`, `sigstore-shell-cli`
  (Linux), `sigstore-shell-cli.exe`, `sigstore-shell-ext-0.2.0-windows-x64.zip`,
  `sigstore-shell-Setup-0.2.0.exe` and `sigstore_shell_ext.dll`. The six `.cosign.bundle`
  files have none, which is expected: they are signatures, not attested subjects.
- The DLL inside the zip has the same SHA-256 as the attested `sigstore_shell_ext.dll`, so
  both the archive and the binary inside it are attested. This is what ripgrep and fd lack.
  The zip's `register.ps1`, `unregister.ps1` and `INSTALL.md` have no attestation of their
  own; the zip's covers them.
- `SHA256SUMS` lists five files, including the Windows CLI, and is itself attested, so an
  `autoupdate` hash taken from it comes from an attested file instead of "download and
  hash".

Plan:
1. Add `bucket/sigstore-shell-cli.json` to the sigstore-shell repo, following the layout of
   the Main bucket (manifests in `bucket/`, Scoop's own tests). A single exe is the
   standalone-file case. The extension stays on its installer: registering a shell
   extension needs administrator rights, which suits an installer better than a Scoop app.
2. Run the provenance check on it with `gh attestation verify` and with sigstore-shell-cli.
3. Keep the manifest hash equal to the attested digest with an `autoupdate` that reads
   `SHA256SUMS`.

Draft manifest, copying the shape of the ripgrep manifest in Main (`version`, `description`,
`homepage`, `license`, `architecture` with `url` and `hash`, `bin`, `checkver`,
`autoupdate`). Untested: the tag has a leading `v`, and the `autoupdate` hash regex and the
`checkver` handling of that `v` have not been run.

```json
{
    "version": "0.2.0",
    "description": "Shows where an exe came from, using its Sigstore attestation.",
    "homepage": "https://github.com/non7top/sigstore-shell",
    "license": "MIT",
    "architecture": {
        "64bit": {
            "url": "https://github.com/non7top/sigstore-shell/releases/download/v0.2.0/sigstore-shell-cli.exe",
            "hash": "09d2e6e08c024c296fbc42b52c7d4a9610e650b5e7b297217e85f551007bf639"
        }
    },
    "bin": "sigstore-shell-cli.exe",
    "checkver": "github",
    "autoupdate": {
        "architecture": {
            "64bit": {
                "url": "https://github.com/non7top/sigstore-shell/releases/download/v$version/sigstore-shell-cli.exe",
                "hash": {
                    "url": "https://github.com/non7top/sigstore-shell/releases/download/v$version/SHA256SUMS",
                    "regex": "$sha256\\s+sigstore-shell-cli\\.exe"
                }
            }
        }
    }
}
```

The `license` field changes if the relicense to Apache-2.0 goes ahead.

## 7. Non-goals

- No replacement for the hash check or for Authenticode.
- Not a malware scanner; "verified" says which repo and workflow built this file, not that
  the code is safe.
- No protection against a malicious but legitimate bucket owner or publisher. Sigstore
  shows who built a file and from what, not whether they can be trusted. What it adds is a
  public record, so a bad build can be traced afterwards.
- No change to the attestations themselves; publishers keep doing what they do.
- No embedded origin claim for this front end; the manifest supplies the repo.

## 8. Risks

- The bucket owns the URL, so the anchor is as good as the bucket. A manifest changed to
  another attested repo would pass and prove only "built by that repo". Bucket review and the
  CI check in 5.6 address this.
- Most downloads are archives and many releases are not attested at all; `enforce` on "no
  attestation" would break most installs, so it stays opt-in.
- Private-repo attestations use GitHub's own trust root and fail the public one; they are
  reported as "did not verify against the public root", not as unattested.
- Windows behaviour (cache paths, shims, PowerShell versions) is untested; this environment
  cannot run PowerShell.
- Maintainers may not want an external verifier in the install path.
- Licensing: Scoop is "Unlicense or MIT", so a patch to Scoop is offered under that. The
  verifier is a separate program with its own licence, and the two do not depend on each
  other.

## 9. Open questions

- Pin policy in config or as a manifest property? A new manifest property may need a schema
  change in Scoop.
- Which PowerShell versions Scoop supports; the verifier call must work on all of them.
- Does the user attestations bulk-list endpoint reduce API calls enough for `scoop update *`?
- Whether to enable `warn` by default after the audit numbers exist.
- Chocolatey and winget: not checked; separate projects if this works.

## 10. Readiness checklist

- [ ] Digest-only mode exists in sigstore-shell-cli: `sigstore-shell-cli verify --help`
- [x] Audit numbers for Main and Extras published in this file (section 3.1)
- [ ] `scoop provenance <app>` runs on a Windows machine and the run is recorded here (shim written; Linux pwsh 7 only, see 5.9)
- [ ] Receipt format written down (5.9) and read by the Explorer tab
- [ ] Issue opened on ScoopInstaller/Scoop referencing 6113 with the audit numbers
- [ ] Maintainers' answer on design recorded here
- [ ] Bucket CI check and example bucket published
- [ ] Added to the Sigstore proposal as the third front end
