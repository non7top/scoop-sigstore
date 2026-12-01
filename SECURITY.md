# Security policy

Report vulnerabilities privately through GitHub's "Report a vulnerability" button on the repository's Security tab. Do not open a public issue for them.

Only the latest release receives fixes.

The command reads Scoop's install files and calls the GitHub API. It writes only `provenance.json` next to an app's `scoop-manifest.json`, and it sends no data anywhere else. A GitHub token from `GH_TOKEN`, `GITHUB_TOKEN` or `gh auth token` is used for API calls and is never written to the receipt.
