---
description: Stop, restart, update and back up the metatrader-docker container, check its health and halt trading fast when you need to.
---

# Operations and updates

Stop, restart, update and back up the container, check its health, and halt trading fast when you need to.

## Stopping and restarts

- **Stopping:** Run `docker compose stop` or `docker stop metatrader-docker`. The shutdown hook sends a graceful exit signal (like **File** > **Exit**), allowing MetaTrader up to 20s to persist charts and parameters before the container stops (configured via `stop_grace_period: 30s` / `--stop-timeout 30`).
- **Account credential restoration:** During shutdown, the container backs up `Config/accounts.dat` before MetaTrader closes and restores it immediately afterward. Under Wine, MetaTrader's shutdown rewrite of this file can trigger "Accounts deleted due security reason" on subsequent boots.
- **Auto-restart:** If MetaTrader closes or crashes during normal operation, the container watchdog restarts it automatically within seconds.

## Health check

`docker ps` indicates `healthy` once MetaTrader is running and the internal desktop server responds.

- Does not indicate broker connection status or EA execution (inspect MetaTrader's status bar and Journal tab for trading state).
- View health check output: `docker inspect --format '{{range .State.Health.Log}}{{.Output}}{{end}}' metatrader-docker`.
- Container healthchecks have a 5-minute start period to accommodate initial provisioning.

## Stopping trading in a hurry

From mildest to most disruptive:

1. Click **Algo Trading** in the MetaTrader toolbar (halts EA execution; leaves open positions intact).
2. Stop the container: `docker stop metatrader-docker` (MetaTrader halts; broker retains server-side SL/TP orders).
3. Manually close positions in MetaTrader or your broker's mobile/web app, then stop the container.

## Updating the image

- **Registries:** `ghcr.io/blunan/metatrader-docker`, the default, and its mirror `docker.io/blunan/metatrader-docker` on Docker Hub. Each build goes to both with the same digest, tags and signature, so you can switch between them without changing what you run.
- **Image tags,** named by month:
    - `latest`: the most recent build.
    - Month tags (e.g. `2026.11`): the month's most recent build. A month tag stops moving when the month ends.
    - Build tags (e.g. `2026.11.0`): one fixed tag per build, counting from 0 each month. They never move, so pin one for a live account.
    - Commit tags (`sha-<commit>`): a commit's first build.
    - Months have no leading zero (`2026.9.0`), so the tags are valid SemVer and update tools order them on their own. To keep an update tool on one kind of tag, give it a pattern: `^\d{4}\.\d{1,2}\.\d+$` for build tags, `^\d{4}\.\d{1,2}$` for month tags.
    - Images up to 1.1.9 were also tagged by day (e.g. `20261019.1`). Those tags stay in the registry but get no new builds: move to a build or month tag.
- **Rollbacks:** Pin the previous build tag instead of `latest`.
- **Versions:** [Releases](https://github.com/blunan/metatrader-docker/releases) list what changed in each version (e.g. `v1.1.0` added opt-in Python). Release versions are GitHub release tags, not container image tags: pull `latest`, a month tag or a build tag.
- **Python environments (`MT_PYTHON=true`):** Updated images automatically upgrade Python and pinned wheels in `/config` on boot. Rolling back restores previous pinned wheels while preserving newer Python binaries.

To update:

=== "Compose"

    ```sh
    docker compose pull && docker compose up -d
    ```

=== "docker run"

    ```sh
    docker pull ghcr.io/blunan/metatrader-docker:latest
    docker stop metatrader-docker && docker rm metatrader-docker
    ```

    Followed by the `docker run` command from the [quick start](quick-start.md#4-start-it).

## Back up and restore { #back-up-and-restore }

Everything the container keeps is in the project folder: `data` (the Wine prefix, MetaTrader with its saved logins, charts and history, the TLS certificate), `ea`, `secrets` and `compose.yaml`. Stop the container first, so MetaTrader saves its state and the files don't change while they're archived.

=== "Compose"

    ```sh
    cd metatrader-docker
    docker compose stop
    sudo tar --numeric-owner -czf ../metatrader-docker-$(date +%F).tar.gz data ea secrets compose.yaml
    docker compose start
    ```

=== "docker run"

    ```sh
    cd metatrader-docker
    docker stop metatrader-docker
    sudo tar --numeric-owner -czf ../metatrader-docker-$(date +%F).tar.gz data ea secrets
    docker start metatrader-docker
    ```

- **Why `sudo` and `--numeric-owner`:** a few files in `data` belong to root, and the archive must keep each file's owner as a number, so it restores the same way on a server with other user names.
- **Size:** about 1.3 GB after the first install. Price history adds more: an account used for a month can reach 4 GB.
- **The archive is sensitive:** it holds the desktop password and MetaTrader's saved broker logins. Keep it readable by root only (`sudo chmod 600`), and encrypted wherever you store it off the server.

To restore, on this server or a new one with Docker:

```sh
mkdir metatrader-docker && cd metatrader-docker
sudo tar --numeric-owner -xpzf ../metatrader-docker-2026-11-29.tar.gz
docker compose up -d
```

With `docker run`, run the command from the [quick start](quick-start.md#4-start-it) in the restored folder instead of `docker compose up -d`.

- MetaTrader starts without installing anything, still logged in, with the same certificate, so browsers that trust it keep trusting it.
- If your user's UID or GID on the new server isn't `1000`, set `PUID` and `PGID` as in the [quick start](quick-start.md#1-create-the-folders).
- **Moving to a new server:** stop the old container for good before starting the restored one. Two containers logged in to one account run the same EAs twice, so every trade is placed twice.

## Updates inside the container

Two internal components update independently of the Docker image:

- **MetaTrader LiveUpdate:**
    - When *Welcome to LiveUpdate* indicates updates are ready, restart at a convenient time. LiveUpdate cannot be disabled in MetaTrader.
    - Keep a recent [backup](#back-up-and-restore) to protect against upstream regressions.
- **Microsoft Edge WebView2:** Edge Update runs in the background and applies runtime updates automatically.
