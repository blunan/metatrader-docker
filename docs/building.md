---
description: Build and test the metatrader-docker image in throwaway containers, see what CI checks, how releases work and how to preview this guide.
---

# Build it yourself

Build and test the image, see what CI checks and how releases work, and preview this guide. There's no dev container: Docker is the toolchain, so everything below runs in throwaway containers, with local tools only without Docker.

## Build and test

```sh
git clone https://github.com/blunan/metatrader-docker.git
cd metatrader-docker
docker build -t metatrader-docker:dev .
tests/access.sh
docker build --target headless -t metatrader-docker:dev-headless .
tests/headless.sh
```

The `Dockerfile` builds both images from one set of files: `root/` for both, `root-desktop/` or `root-headless/` on top, and `build/` for the Wine install and the build-time checks they share. The desktop image is the last stage, so `docker build .` builds it.

- `docker build --build-arg STRIP_WINE_DEBUG=false`: Retains Wine debug symbols for crash backtraces (adds ~1 GB).
- `docker build --build-arg WINE_VERSION=<version>`: Installs custom WineHQ staging release (e.g. `11.20~trixie-1`).
- `tests/access.sh`: Validates access controls, refusals, origins, TLS certificates, ports, and Authenticode verification (including spoofed signer names and Docker seccomp checks; WebView2's and Python's checks run unchanged against a test certificate authority that stands in for Microsoft's pinned roots and CRL host: a valid signer passes, and a revoked, spoofed, tampered, unpinned or CRL-less one is refused), the steps after MetaTrader's install (the AI-agent servers in `Config/assistant.ini`, the `/mql5` links and the `accounts.dat` restore, run over a made-up installation with a stand-in for `wine`), the startup warnings, the trading status in the health check and the journal's upkeep against made-up journals, that links the desktop user plants in `/config` don't hand it root's files, and that a listener the desktop user binds at Selkies' socket receives neither the login nor a reverse proxy's single sign-on cookies and tokens. Offline and leaves no artifacts. Add `--host` to test host networking (binds `127.0.0.1:3911`); on Docker Desktop, turn on **Settings** > **Resources** > **Network** > **Enable host networking** first.
- `tests/headless.sh`: Checks the headless image: nothing listens (TCP, UDP or abstract Unix sockets, stream or datagram, with Wine's services running; a stray socket proves the check sees one), the refusals, the warnings for desktop settings and for a container without `no-new-privileges` or with an open `/config`, the startup summary and the health check. Offline and leaves no artifacts. Add `--host` to check that host networking adds no listener to the machine.
- **Firewall egress:** If building behind a firewall restricting outbound egress, ensure endpoints listed under `Build` in [What the container connects to](verify.md#what-the-container-connects-to) are allowed.
- `tests/compose.dev.yaml`: Runs a local development container on port 3201 alongside existing deployments:

    ```sh
    docker compose -f compose.yaml -f tests/compose.dev.yaml build
    docker compose -f compose.yaml -f tests/compose.dev.yaml up -d
    ```

    Prefix with `MT_PYTHON=true` to provision Python, or `MT_HEALTH=trading` to check the trading status.

- `tests/python.sh`: Verifies Python IPC connection and port isolation against a running container logged into an account.
- `tests/canary.sh`: Installs and starts MetaTrader in a fresh container, as a first-time user would: the three installer signatures (WebView2, MetaTrader and Python: it sets `MT_PYTHON=true`, so the packages install too), the health check, 5 minutes without a restart, a screenshot, that only HTTPS on 3001 listens (with MetaTrader running, and again while WebView2's processes run), and a clean restart. It runs under compose's `pids_limit`, reports the container's process and memory peaks, and fails if the limit refused a process or thread. Needs internet access and takes about 10 minutes (Python's step adds about 80 s); it can't log in, so it doesn't cover trading or Python's connection to MetaTrader (`tests/python.sh` does). Set `CANARY_OUT` to keep the logs and screenshot. Give it the headless image as a second argument (`tests/canary.sh metatrader-docker:dev metatrader-docker:dev-headless`) to then run that on the same `/config`: no installation, the Python the desktop installed, the health check, 5 minutes without a restart, nothing listening, and a clean restart (about 6 minutes more).
- `shellcheck`: Lints every shell script, as CI does, in a throwaway container:

    ```sh
    git ls-files | while read -r f; do head -n 1 "$f" | grep -q -E '^#!.*[/ ](ba)?sh$' && echo "$f"; done |
      xargs docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:v0.11.0
    ```

    Without Docker, pipe the same file list to a local `xargs shellcheck` instead.

## In CI

`.github/workflows/image.yml` runs automated verification on pull requests and `main` pushes:

- `shellcheck` across all scripts.
- Builds of both images, then `tests/access.sh --host` and `tests/headless.sh --host`, on pinned Docker Engine (`DOCKER_VERSION`).
- The builds pass `PACKAGES_DATE`, the UTC date, as a build argument. It rebuilds the layer that installs Wine and upgrades Debian packages once a day, so the layer cache never ships packages older than a day, and Trivy never scans stale ones against a current database. Unset, as in a local build, it changes nothing.
- Trivy vulnerability and secret scanning of both images (fails on fixable HIGH/CRITICAL findings; exceptions documented in `.trivyignore.yaml`).

On `main`, the workflow pushes each verified image to GHCR and Docker Hub in one push, so both registries get the same digest, signs it on each with Cosign, and tags it `latest`, a month tag, a build tag and `sha-<commit>` on each, with `-headless` added for the headless image and `headless` in place of `latest` (see [Security and verification](verify.md)). It also creates the git tags `YYYY.M.N` and `YYYY.M.N-headless` on the built commit, in a separate job that has `contents: write` and no registry credentials. The Docker Hub token is an environment secret of `docker-hub`, which only `main` can use. If its login fails, the build still goes to GHCR, and the job fails at the end so you renew the token.

`.github/workflows/hub-readme.yml` publishes `README.md` as the Docker Hub overview whenever it changes on `main`, so the two never drift. It uses its own token, `DOCKERHUB_README_TOKEN` in the same environment, because Docker Hub only lets a token with the Read, Write, Delete scope change the overview, and the push token doesn't need that scope.

`.github/workflows/canary.yml` runs `tests/canary.sh` on both images every Monday at 10:00 Mexico City time (16:00 UTC), on pull requests labeled `manual-test`, and on changes to the canary. It isn't a required check, so an outage at MetaQuotes or Microsoft never blocks a merge; its logs and screenshot are kept as a run artifact for 30 days.

Renovate opens two grouped pull requests a month for minor, patch and digest updates: image dependencies (base image digests, Wine, osslsigncode, Windows Python and its packages) and CI tooling (Actions and the workflows' tool versions). Major updates come as their own PRs. Every image update, majors included, carries the `manual-test` label, which runs the canary on it. The canary installs MetaTrader, Python and its packages, but can't log in, so before merging an image PR, check on the development container, on an existing `dev/` directory, that a saved login survives a restart, and with `MT_PYTHON=true` check the health check and run `tests/python.sh`. Dependencies (`MetaTrader5`, `numpy`) are pinned with SHA-256 hashes in `root/opt/mt/python-requirements.txt`. One failing update holds back its whole group: to split it out, add a temporary package rule for it (`matchDepNames` with `allowedVersions` that skips the bad version), and remove the rule once a fixed version merges. The desktop base is held on linuxserver's last Selkies 2.2.1 build (`debiantrixie-7f8aa92e-ls154`), and a package rule skips it: later builds ship Selkies 2.3, which drops the nginx, Openbox, X and PulseAudio services the desktop image depends on, so moving to it is a migration, not a digest update. Renovate rebases a PR only on conflicts, so update its branch before merging it; otherwise each merge to `main` would rebuild every open PR and exhaust GHCR's pull rate limit.

Versions come from `.github/workflows/release.yml`, which runs [release-please](https://github.com/googleapis/release-please) on every `main` push. Pull request titles follow [Conventional Commits](https://www.conventionalcommits.org/), and since `main` takes squash merges only, each title becomes the commit release-please reads:

- `feat:` (new or changed behavior) proposes a minor version, and `fix:` (a fix, or an update to what's in the image) a patch. `feat!:` or a `BREAKING CHANGE:` footer proposes a major.
- Other types (`docs:`, `ci:`, `chore:`, `refactor:`, `test:`, `build:`, `style:`) propose no release, even when the image is rebuilt.
- Renovate titles updates found in `Dockerfile`, `build/` and the `root` folders as `fix(deps):`, and workflow updates as `chore(deps):`.

release-please keeps a release pull request open with the next version and its `CHANGELOG.md` entry. Merging it tags `vX.Y.Z` and publishes the [GitHub release](https://github.com/blunan/metatrader-docker/releases). A release builds no new image: each image is published when its change merges.

## This guide

The documentation is built with [Material for MkDocs](https://squidfunk.github.io/mkdocs-material/) from `docs/`, `overrides/` and `mkdocs.yml`. Dependencies are pinned with hashes in `docs/requirements.txt` (generated from `docs/requirements.in` via `pip-compile --generate-hashes`). Renovate ignores both files (`ignorePaths` in `renovate.json`): it would bump the hashed pins one package at a time instead of resolving them together, and it can't re-run the lock command with its Python version and `--uploaded-prior-to` cutoff.

Preview it in a throwaway container on the same Python version as CI (`python-version` in `.github/workflows/docs.yml`):

```sh
docker run --rm -it -p 127.0.0.1:8000:8000 -v "$PWD:/work:ro" -w /work python:3.15-slim-trixie \
  sh -c 'pip install -q --root-user-action=ignore --require-hashes -r docs/requirements.txt && mkdocs serve -a 0.0.0.0:8000'
```

Browse to `http://127.0.0.1:8000`. `mkdocs build --strict` verifies links, matching CI checks; in the container, run it with `--site-dir /tmp/site`, since the checkout is mounted read-only.

Without Docker, preview it locally with Python 3.15:

```sh
python3 -m venv .venv
.venv/bin/pip install --require-hashes -r docs/requirements.txt
.venv/bin/mkdocs serve
```
