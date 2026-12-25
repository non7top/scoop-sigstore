# Changelog

## [0.4.0](https://github.com/non7top/scoop-sigstore/compare/v0.3.0...v0.4.0) (2026-12-25)


### Features

* **provenance:** add check-file for a download hook ([3a2f465](https://github.com/non7top/scoop-sigstore/commit/3a2f46525f2b66542e408046884a6c6f1efe965b))
* **provenance:** check-file for a download hook, and verify release bundle files ([1cc119a](https://github.com/non7top/scoop-sigstore/commit/1cc119a3fa0061973961e6d71d17449ed36e38de))
* **provenance:** read the Scoop token, cache lookups and stop at the API limit ([5f5933d](https://github.com/non7top/scoop-sigstore/commit/5f5933de9bb2d4e76b3f529c4eb6ebe461939f08))
* **provenance:** read the Scoop token, cache lookups by digest and stop at the API limit ([8437e43](https://github.com/non7top/scoop-sigstore/commit/8437e4308e7d07d211bd45e44dc75c07b625d405))
* **provenance:** verify the Sigstore bundle a release ships next to the asset ([aac44ad](https://github.com/non7top/scoop-sigstore/commit/aac44ad71d2edadc685b46f5db9b74bd6f5790de))


### Dependencies

* bump https://github.com/shellcheck-py/shellcheck-py ([b1c9372](https://github.com/non7top/scoop-sigstore/commit/b1c93720df03b0929324d85fb2d2a99dde0f24c8))
* bump the github-actions group across 1 directory with 3 updates ([1ea5189](https://github.com/non7top/scoop-sigstore/commit/1ea51898ab6795153c648b14f2c92859f8c5ba85))

## [0.3.0](https://github.com/non7top/scoop-sigstore/compare/v0.2.0...v0.3.0) (2026-12-03)


### Features

* **provenance:** choose the verifier with --verifier or provenance_verifier ([8cd61d6](https://github.com/non7top/scoop-sigstore/commit/8cd61d65a30de407333a45e0538a65714cd8f090))
* **provenance:** try the native check first in auto, then sigstore-shell-cli, then gh ([efe82c5](https://github.com/non7top/scoop-sigstore/commit/efe82c5b250e1610ddcfccb281d549803fb19de4))
* **provenance:** verify the attestation bundle natively in PowerShell ([fe0138f](https://github.com/non7top/scoop-sigstore/commit/fe0138fe73f800268e956e369fde221ab4522100))
* **provenance:** verify the attestation bundle natively in PowerShell ([81df76c](https://github.com/non7top/scoop-sigstore/commit/81df76c932cddb0ba473454681d237c568544808))


### Bug Fixes

* **provenance:** align the status rows to one label width ([9267080](https://github.com/non7top/scoop-sigstore/commit/926708018946f4a0b987fac762f3972317992146))
* **provenance:** print one labelled block per file ([45ffd46](https://github.com/non7top/scoop-sigstore/commit/45ffd46b22f72eb0a871d04cb04f273c2aca69b6))
* **provenance:** print one labelled block per file instead of one long line ([6e8ad44](https://github.com/non7top/scoop-sigstore/commit/6e8ad449e0b404503be2759b9f585f6dd044402c))

## [0.2.0](https://github.com/non7top/scoop-sigstore/compare/v0.1.0...v0.2.0) (2026-12-02)


### Features

* **scoop:** add the scoop-provenance manifest ([a62bb3e](https://github.com/non7top/scoop-sigstore/commit/a62bb3ec52a52fb2eb1de47c2b7e9595b285539c))
* **scoop:** add the scoop-provenance manifest and bucket workflow ([3c69e39](https://github.com/non7top/scoop-sigstore/commit/3c69e39cfe9b983244ba4d42fe78750b99ac3024))


### Bug Fixes

* **provenance:** print the --json output and keep the exit code ([10dda06](https://github.com/non7top/scoop-sigstore/commit/10dda063231a238623f82577578de7f97d77f2f0))
* **provenance:** print the --json output and keep the exit code when run as a script ([55e73c1](https://github.com/non7top/scoop-sigstore/commit/55e73c177082f783a2b5d70d2bfe9a3136b02ae1))
* **scoop:** copy the script into shims instead of a bin shim ([861abb7](https://github.com/non7top/scoop-sigstore/commit/861abb7a7d15bb67c79e042698e1d70852e2c5c2))

## 0.1.0 (2026-12-01)


### Features

* add the scoop-provenance command and the repo baseline ([3c31772](https://github.com/non7top/scoop-sigstore/commit/3c3177297ed7c40897efd3ff4f1c93a16cb4796f))
* **audit:** add the bucket audit script and its 2026-11-24 data ([3535e33](https://github.com/non7top/scoop-sigstore/commit/3535e3381f492df71bd2d51faa7efbd0157c1be2))
* **provenance:** add the scoop-provenance command ([884932d](https://github.com/non7top/scoop-sigstore/commit/884932dc443948b5cb21a6055181e19b7b5f8020))


### Bug Fixes

* **deps:** drop the docker Dependabot ecosystem ([26a85d0](https://github.com/non7top/scoop-sigstore/commit/26a85d0d9eb0de95feb46b49ec4ffc589b67c1f0))
* **deps:** drop the docker Dependabot ecosystem, the repo has no Dockerfile ([6f63503](https://github.com/non7top/scoop-sigstore/commit/6f635038331cc9945799c24e89f8b17037acda58))
* **provenance:** call scoop get_config with strict mode off ([3ab8610](https://github.com/non7top/scoop-sigstore/commit/3ab8610eeca9baba9cf4c509cb61a5fc3e5a1aad))


### Dependencies

* bump https://github.com/compilerla/conventional-pre-commit ([9f98e09](https://github.com/non7top/scoop-sigstore/commit/9f98e09cdd9d52034e1c80b923d0c38d95291bc3))
