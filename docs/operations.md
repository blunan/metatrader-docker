---
description: Stop, restart, update and back up the metatrader-docker container, bring your MetaTrader data from Windows, and halt trading fast when you need to.
---

# Operations and updates

Stop, restart, update and back up the container, bring your MetaTrader data from Windows or another container, check its health, keep MetaTrader's journal small, halt trading fast when you need to, and lock an account down on the headless image.

## Stopping and restarts

- **Stopping:** Run `docker compose stop` or `docker stop metatrader-docker`. The shutdown hook sends a graceful exit signal (like **File** > **Exit**), allowing MetaTrader up to 20s to persist charts and parameters before the container stops (configured via `stop_grace_period: 30s` / `--stop-timeout 30`).
- **Account credential restoration:** During shutdown, the container backs up `Config/accounts.dat` before MetaTrader closes and restores it immediately afterward. Under Wine, MetaTrader's shutdown rewrite of this file can trigger "Accounts deleted due security reason" on subsequent boots.
- **Auto-restart:** If MetaTrader closes or crashes during normal operation, the container watchdog restarts it automatically within seconds.

## Health check

`docker ps` shows `healthy` while MetaTrader runs and the desktop answers (on the [headless image](#lockdown), while MetaTrader runs). Set `MT_HEALTH` to add MetaTrader's trading status, read from its own journal:

| `MT_HEALTH` | Unhealthy when |
|---|---|
| `running` (default) | MetaTrader isn't running, or, on the desktop image, the desktop doesn't answer. |
| `connected` | As `running`, or MetaTrader has been without its trade server for 10 minutes (disconnected, a failed login, or no login since it started), or the account's trading is disabled, as after a login with the investor password. |
| `trading` | As `connected`, or Algo Trading is off, or no EA is loaded. After a start, MetaTrader gets 2 minutes to load its EAs. |

- **Read-only:** the check reads MetaTrader's journal from where it stood when the container started, and never older history. Nothing runs inside MetaTrader.
- **Up to a minute late:** MetaTrader can write a journal line up to a minute after the event, and the check sees the change only then.
- **10 minutes:** trade servers drop connections several times a day, and nearly all come back within a minute. Some brokers restart their servers for longer on weekends, and the check reports that.
- **Output:** never the login, the server's name or an IP address, since anything with access to Docker's API can read it. For example, `ok: MetaTrader is running, the desktop answers, the trade server is connected, Algo Trading is on, 1 EA loaded`. View it with `docker inspect --format '{{range .State.Health.Log}}{{.Output}}{{end}}' metatrader-docker`.
- **Details:** `docker exec metatrader-docker mt status` shows MetaTrader's build, the server and since when it's connected, the account's trading, Algo Trading and the loaded EAs. Add `--json` for scripts.
- **Algo Trading:** a new installation starts with it off, so switch it on in the toolbar before you set `MT_HEALTH=trading`. Turning it off on purpose, as in [Stopping trading in a hurry](#stopping-trading-in-a-hurry), reports `unhealthy`.
- **Limits:** the journal must be in English, MetaTrader's language in this image unless you change it under **View** > **Languages**. An EA that's loaded but stuck, or whose own **Allow Algo Trading** box is off, isn't detected.
- **Start period:** 5 minutes, for the first start's installation.

!!! warning "Nothing restarts an unhealthy container, unless you add it"
    Docker itself only reports `unhealthy`. Alert from the host instead, for example with an Uptime Kuma Docker container monitor, or `docker events --filter event=health_status`. Docker Swarm, Dokploy applications and autoheal do restart unhealthy containers, so with `connected` or `trading` they'd restart MetaTrader during a broker's outage.

## Stopping trading in a hurry

From mildest to most disruptive:

1. Click **Algo Trading** in the MetaTrader toolbar (halts EA execution; leaves open positions intact).
2. Stop the container: `docker stop metatrader-docker` (MetaTrader halts; broker retains server-side SL/TP orders).
3. Manually close positions in MetaTrader or your broker's mobile/web app, then stop the container.

On the headless image there's no toolbar to click, so start at step 2.

## Lockdown: the headless image { #lockdown }

Each build also comes as a headless image: the same MetaTrader, Wine and `/config`, without the desktop. It has no Selkies, nginx or audio, and nothing listens, not even on the container's loopback, so nobody reaches MetaTrader through the container. Nobody sees it either: set the account up on the desktop image, then let the headless image run it.

| | Desktop image | Headless image |
|---|---|---|
| Tags | `latest`, `2026.12`, `2026.12.6` | `headless`, `2026.12-headless`, `2026.12.6-headless` |
| Size | About 5.5 GB | About 2.3 GB |
| Memory, with one EA | About 490 MiB | About 350 MiB |
| Listens | HTTPS, on port 3001 | Nothing |
| Log in, attach EAs, Algo Trading | In your browser | No: done on the desktop image beforehand |
| HTML panes (Edge WebView2) | Installed at the first start | Not installed; kept when the desktop image installed them |
| `MT_AI_AGENTS=true` | Allowed | Refused, since its servers would listen |

To lock an account down:

1. **Set it up on the desktop image:** log in with *Save password* checked, attach your EAs, turn on **Algo Trading**, and check `docker exec metatrader-docker mt status`.
2. **Change `compose.yaml`:** set the headless tag of the build you run, and remove what only the desktop uses: `ports`, `FILE__PASSWORD` and `secrets`. `MT_HEALTH: trading` tells you if the account stops trading, since nobody watches the screen:

    ```yaml
    services:
      metatrader-docker:
        image: ghcr.io/blunan/metatrader-docker:2026.12.6-headless
        container_name: metatrader-docker
        restart: unless-stopped
        stop_grace_period: 30s
        security_opt: [no-new-privileges:true]
        cap_drop: [ALL]
        cap_add: [CHOWN, DAC_OVERRIDE, FOWNER, SETUID, SETGID, KILL]
        shm_size: 1gb
        mem_limit: 4g
        pids_limit: 4096
        environment:
          MT_HEALTH: trading
        volumes:
          - ./data:/config
          - ./ea:/mql5
    ```

3. **Recreate the container:** `docker compose up -d`. MetaTrader starts without installing anything, still logged in, with the same EAs, and the log says `Headless: no desktop, and nothing listens.`

To change anything, switch back the same way: the desktop tag of the same build, with `ports`, `FILE__PASSWORD` and `secrets` back in.

- **One container per `/config`:** stop one image's container before you start the other's. Two MetaTraders on one account place every trade twice and overwrite each other's files.
- **Same build:** switch between the two tags of one build, such as `2026.12.6` and `2026.12.6-headless`. They hold the same Wine and scripts.
- **Unseen dialogs:** a dialog MetaTrader opens stays open, and nobody answers it. `mt status` and the [health check](#health-check) tell you whether it's still trading.
- **A new `/config`:** the headless image installs MetaTrader on it, but nothing can log it in. Start on the desktop image.
- **Left-over settings:** a password, or another setting only the desktop reads, does nothing here: the log names it at every start (see [On the headless image](settings.md#on-the-headless-image)).
- **`docker run`:** use the [quick start](quick-start.md#4-start-it)'s command with the headless tag, without `-p`, `-e FILE__PASSWORD` and the password's `-v`.

## MetaTrader's journal { #metatraders-journal }

MetaTrader starts a journal file each day, `data/.wine/drive_c/Program Files/MetaTrader 5/logs/YYYYMMDD.log` on the host, and never deletes one. Most days take a few kB, but a day of `Ticks` warnings can pass 400 MB. Two settings, both off by default, keep the folder small:

- **`MT_LOG_COMPRESS_DAYS`:** gzips journal files more than this many days old, about 20 times smaller.
- **`MT_LOG_DELETE_DAYS`:** deletes journal files more than this many days old, compressed or not. It must be more than `MT_LOG_COMPRESS_DAYS` when both are set.

```yaml
    environment:
      MT_LOG_COMPRESS_DAYS: 7
      MT_LOG_DELETE_DAYS: 90
```

- **When:** at the container's start, then every hour, at the lowest CPU priority. A 400 MB day takes about 5 seconds.
- **Never touched:** today's and yesterday's files, and any file the [health check](#health-check)'s status reader hasn't finished reading.
- **Age:** from the date in the file's name, in the container's time zone (`TZ`).
- **Compressed days:** they no longer open in MetaTrader's Journal tab. Read one on the host with `zless`.
- **Before you delete:** the journal's `Trades` lines are your own record of what MetaTrader sent the broker. The broker keeps the account's history either way.

## Updating the image

- **Registries:** `ghcr.io/blunan/metatrader-docker`, the default, and its mirror `docker.io/blunan/metatrader-docker` on Docker Hub. Each build goes to both with the same digest, tags and signature, so you can switch between them without changing what you run.
- **Image tags,** named by month:
    - `latest`: the most recent build.
    - Month tags (e.g. `2026.11`): the month's most recent build. A month tag stops moving when the month ends.
    - Build tags (e.g. `2026.11.0`): one fixed tag per build, counting from 0 each month. They never move, so pin one for a live account.
    - Commit tags (`sha-<commit>`): a commit's first build.
    - Headless tags: each tag above with `-headless` added (`2026.12.6-headless`), and `headless` for `latest`. Both images of a build share its number (see [Lockdown](#lockdown)).
    - Git tags: builds are also tagged in git, on the commit each was built from: `YYYY.M.N`, and `YYYY.M.N-headless` from `2026.12.6`, the first headless build. Older daily builds keep their day tag (`20261030.1` to `20261129.2`; the three oldest have none). The build tags between two `vX.Y.Z` release tags are the builds that release covers: `git tag --list '20*' --sort=v:refname --merged v2.3.2 --no-merged v2.3.1`.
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

## Bring your MetaTrader data { #bring-your-metatrader-data }

Move your EAs, indicators, charts and settings from MetaTrader on Windows, or from another container, into this one. Saved broker logins don't move: MetaTrader ties them to the install that saved them, so you log in again.

| Moves | Doesn't move |
|---|---|
| EAs, indicators, scripts and their source, `Include`, `Libraries` and presets | Saved logins: you enter the password again |
| Chart profiles and templates, with the EA on each chart | Price history: MetaTrader downloads it again |
| Files your EAs keep in `MQL5/Files` | Strategy Tester cache |
| MetaTrader's options and its list of broker servers | Market products: download them again (see below) |

1. **Find the data folder** in the old MetaTrader: **File** > **Open Data Folder**. On Windows it's usually `C:\Users\<you>\AppData\Roaming\MetaQuotes\Terminal\<ID>`. A portable install, or another container, keeps it in the `MetaTrader 5` install folder.
2. **Close the old MetaTrader,** so it saves your charts. Keep it closed: two terminals running the same EAs on one account place every trade twice.
3. **Copy `MQL5` and `Config`** from the data folder to the server, for example as a zip with `scp` or WinSCP. Leave out `Bases`, `logs` and `Tester`: they can take gigabytes, and MetaTrader rebuilds them.
4. **Install MetaTrader here first:** follow the [quick start](quick-start.md) until MetaTrader shows in your browser, then stop the container:

    ```sh
    cd metatrader-docker
    docker compose stop
    ```

5. **Copy the folders into MetaTrader's own folder** in `data`. `cp` merges them with what's there, and `chown` gives them to the container's user (`PUID` and `PGID`, `1000` by default), so MetaTrader can write to them:

    ```sh
    mt="data/.wine/drive_c/Program Files/MetaTrader 5"
    sudo cp -r ~/old-metatrader/MQL5 ~/old-metatrader/Config "$mt/"
    sudo chown -R 1000:1000 "$mt/MQL5" "$mt/Config"
    docker compose start
    ```

6. **Log in:** **File** > **Login to Trade Account**, with *Save password* checked. On this first start, MetaTrader's journal says `Accounts deleted due security reason`: that's the copied login being dropped, not a fault.
7. **Check before trading:** each chart has its EA, and **Tools** > **Options** > **Expert Advisors** has what your EAs need. Then turn on **Algo Trading**.

With `docker run`, use `docker stop metatrader-docker` and `docker start metatrader-docker` instead.

- **Keep each EA at the path its chart uses,** or MetaTrader drops it from the chart and saves the profile without it. Copying `MQL5` as above keeps the paths. An EA you move into the `ea` folder shows under `Mounted` instead (see [The EA folder](settings.md#the-ea-folder-mql5)), so charts that used it need it attached again. Coming from a container of this image, bring its `ea` folder too, before the first start: its charts load EAs from `Mounted`.
- **Market products:** log in to your MQL5 account in MetaTrader (**Tools** > **Options** > **Community**), then install them again from **Market** > **Purchased**. Each new install uses one of the product's activations.
- **DLLs:** EAs that call a DLL need *Allow DLL imports* in their settings. A DLL written for Windows itself may not run under Wine: try it on a demo account first.

## Updates inside the container

Two internal components update independently of the Docker image:

- **MetaTrader LiveUpdate:**
    - When *Welcome to LiveUpdate* indicates updates are ready, restart at a convenient time. LiveUpdate cannot be disabled in MetaTrader.
    - Keep a recent [backup](#back-up-and-restore) to protect against upstream regressions.
- **Microsoft Edge WebView2:** Edge Update runs in the background and applies runtime updates automatically.
