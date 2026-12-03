---
description: Find the metatrader-docker logs, fix common problems, and recognize the startup messages that are safe to ignore.
---

# Troubleshooting

Find the logs, fix common failures, and recognize startup messages you can ignore.

## Where the logs are

- **`docker logs metatrader-docker`** (or `docker compose logs`):
    - `[mt-cert]`: TLS certificate creation and renewals.
    - `[mt-access]`: Security and environment validation results.
    - `[mt]`: Component downloads, signature verification, and MetaTrader startup. Each start logs a `versions:` line with MetaTrader's build and the Wine and WebView2 versions (and Python's, with `MT_PYTHON=true`), e.g. `versions: MetaTrader 5 build 6331, Wine 11.22 (Staging), WebView2 156.0.4314.50`. Include it in bug reports.
    - `[mt-stop]`: Graceful shutdown and account state preservation.
    - nginx request and authentication logs.
    - Wine runtime output.
- **Terminal output log:** Persisted across container restarts in `/config/log/mt/run-terminal.log` (`data/log/mt/` on host).

## Common problems

- **Failed installation step:** The desktop displays an error countdown window and retries every 60 seconds. Transient network timeouts or CRL lookup failures typically resolve on retry. Installers with invalid signatures are never run.
- **Install fails at step 1 with `wine: socket : Function not implemented`:** Docker 29.4.2 seccomp profile blocks the `socketcall` syscall required by 32-bit Wine processes. Upgrade Docker to 29.4.3+ (check with `docker version`).
- **Python provisioning fails (`MT_PYTHON=true`):** Retried every 60s during initial setup. On existing accounts or image upgrades, MetaTrader launches normally while displaying a desktop notification and logging a `WARNING`. If operating behind a firewall, ensure endpoints in [What the container connects to](verify.md#what-the-container-connects-to) are allowed.
- **Container continuously restarts:** A configuration setting was rejected during startup validation. Inspect logs for `[mt-access] REFUSED:` (see [Refused](settings.md#refused)).
- **Container stops with `[mt-cert] ERROR: ... is a symbolic link`:** `/config/ssl`, `cert.pem` or `cert.key` is a link, and the container has to write the certificate there. It never writes through a link, because anything that runs in MetaTrader (an Expert Advisor) can plant one in `/config`. Remove the link (`rm data/ssl`, or the file) and the container makes its own certificate; to use yours, mount the files as files (see [Your own certificate](access.md#your-own-certificate)). A link to a certificate that needs no renewal is only read and still works; one that is due for renewal logs `[mt-cert] WARNING:` and keeps serving the current certificate (browsers warn once it has expired), which isn't renewed until you remove the link.
- **Processes or Strategy Tester agents fail to start, and the log says `[mt-edge-oom] The container reached its process limit`:** the container's `pids_limit` (4096 by default; Wine counts every thread, and each Strategy Tester agent adds some) refused a process or thread. Raise `pids_limit` in `compose.yaml` (`--pids-limit` with `docker run`) and recreate the container. The message only appears on the desktop image.
- **`/config` keeps growing:** MetaTrader's journal keeps every day, and a day of tick warnings can pass 400 MB. Compress or delete old days with `MT_LOG_COMPRESS_DAYS` and `MT_LOG_DELETE_DAYS` (see [MetaTrader's journal](operations.md#metatraders-journal)).
- **Unhealthy with `MT_HEALTH` set:** the health check's output says what failed, and `docker exec metatrader-docker mt status` shows the details (see [Health check](operations.md#health-check)).
- **Web page loads but desktop stream fails behind reverse proxy:** The proxy likely rewrote or dropped the `Host` header, triggering WebSocket origin rejection (see [What every proxy needs](access.md#what-every-proxy-needs)).
- **Verbose Wine debug output:** Configure `WINEDEBUG` (see [Wine's own settings](settings.md#wines-own)).

## Messages from MetaTrader

What MetaTrader, MetaEditor and the `MetaTrader5` package say when something's wrong, and what to do.

### A debugger has been found running in your system

MetaTrader's anti-debugging check misreads Wine when the Wine prefix reports an older Windows version ([WineHQ bug 58043](https://bugs.winehq.org/show_bug.cgi?id=58043)). Prefixes this image creates report Windows 11, so you see this only with a prefix made elsewhere, such as one brought from another setup. Switch it to Windows 11 and restart:

```sh
docker exec -u abc metatrader-docker wine reg add 'HKCU\Software\Wine' /v Version /t REG_SZ /d win11 /f
docker compose restart
```

### Unstable and unsupported Wine, please upgrade to Wine 10.0 or later

MetaTrader refuses old Wine releases. The image ships a current WineHQ staging release, so this means the image is old: [update it](operations.md#updating-the-image).

### IPC timeout (-10005)

`MetaTrader5.initialize()` waits for a terminal that's logged in. Log in to your account in MetaTrader first (see [Python](using.md#python)).

### Accounts deleted due security reason

MetaTrader rewrites its saved logins when it closes, and under Wine a close that's cut short leaves them unreadable. The container keeps a copy during a normal stop, so this follows a stop that didn't wait: `docker kill`, a `stop_grace_period` under 30s, or the container hitting its memory limit. Log in again with *Save password* checked, and keep `stop_grace_period: 30s`.

It also appears once after you [bring your data](operations.md#bring-your-metatrader-data) from another install: MetaTrader drops logins saved somewhere else. Log in again.

### Market, Signals or Help stay blank

These panes run in Microsoft Edge WebView2, the first thing stopped when the container reaches its memory limit (the log says `[mt-edge-oom]`). Close the pane and open it again. If it happens often, raise `mem_limit` to `6g` (see [HTML panes and memory](using.md#html-panes-and-memory)).

### The MQL5 community login or the Market doesn't load

Both need WebView2, which the first start installs: its log line reads `step 2 of 3 done in ... s: WebView2 <version>` (`of 4` with `MT_PYTHON=true`). Behind a firewall, allow the MQL5 and Edge endpoints in [What the container connects to](verify.md#what-the-container-connects-to).

## Harmless startup messages

Normal base image initialization messages:

- `17` / `18`: PulseAudio device initialization indices.
- `_XSERVTransmkdir: Cannot create /tmp/.X11-unix with root ownership` and `screen 0 shmid 0`: Xvfb running under non-root desktop user.
- `xsettingsd: Unable to open connection to X server`: Benign race condition resolved automatically on immediate retry.
- `No hardware encoder ... (nvenc)`: Fallback to software CPU video encoding when no Nvidia GPU is present.
- `Apps panel enabled`: Informational base desktop log; applications panel remains disabled.
