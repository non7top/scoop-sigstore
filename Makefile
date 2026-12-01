export DOCKER_UID := $(shell id -u)
export DOCKER_GID := $(shell id -g)

# Offline checks of libexec/scoop-provenance.ps1 in a throwaway pwsh container (Linux, PowerShell 7 only).
# Optional: PROV_TEST_DATA=<dir with rg.zip and gg.msi> PROV_TEST_RG_ZIP=/data/rg.zip PROV_TEST_GG_MSI=/data/gg.msi
.PHONY: test smoke
test:
	docker compose run --rm pwsh pwsh -NoProfile -File tests/dryrun.ps1

# Live GitHub API calls, unauthenticated: 60 requests per hour per IP.
smoke:
	docker compose run --rm pwsh pwsh -NoProfile -File tests/smoke.ps1
