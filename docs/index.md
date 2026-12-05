---
description: Run MetaTrader 5, MetaEditor, Expert Advisors and Strategy Tester 24/7 on your own server, in a hardened Linux Docker container you open from any browser.
---

# MetaTrader in Docker

MetaTrader 5, 24/7, in a hardened container. Run MetaTrader 5 and MetaEditor around the clock on your own Linux server, secure by default, and open them from any browser: charts, Expert Advisors (EAs), MetaEditor, and Strategy Tester. One container runs one trading account.

![MetaTrader 5 on the container desktop, showing Market Watch, the Navigator and a gold chart on a demo account](assets/screenshot.png)

Runs under WineHQ staging on [linuxserver.io's Selkies desktop](https://github.com/linuxserver/docker-baseimage-selkies) (Debian 13). Secure defaults include:

- Required password authentication, served exclusively over HTTPS.
- Published to loopback (`127.0.0.1`) by default.
- Strict origin controls preventing external streaming or framing.
- Hardened desktop environment without terminal access or `sudo`.
- Authenticode signature verification on initial downloads (MetaQuotes, Edge WebView2, optional Python). Base image contains no proprietary binaries.

Each build also comes as a headless image, for an account that's set up and should only run: the same MetaTrader on the same `/config`, with no desktop, and nothing listening at all. See [Lockdown](operations.md#lockdown).

Not affiliated with or endorsed by MetaQuotes or Microsoft.

## What you need

- **System:** Linux host on amd64 (x86-64) with Docker Engine (Compose v2 optional). MetaTrader is 64-bit Windows software without ARM support.
- **Resources:** ~4 GB RAM and ~10 GB disk space: the image takes about 5.5 GB (the headless one 2.3 GB), and `/config` grows with price history. A 2 GB server runs one account without HTML panes or backtests (see [Small servers](using.md#small-servers)).
- **Access:** SSH or local console access to the host.

Follow the [quick start](quick-start.md) to begin.

## What isn't supported

- **ARM architecture:** MetaTrader 5 is a 64-bit x86 Windows binary; amd64 only.
- **VNC:** The desktop streams over WebSockets to browsers only, inside the same HTTPS and password as the page, so there's one way in to protect.
- **Microphone and webcam:** Disabled by default. MetaTrader doesn't use them, and they'd hand your browser's devices to the desktop.
- **Remote Python bridge:** `MT_PYTHON=true` provides Python and `MetaTrader5` inside the container (on charts or via `docker exec`), with no network API. The common RPyC servers, such as mt5linux's, run any code a client sends (see [What the defaults protect against](verify.md#what-the-defaults-protect-against)).
- **`init: true` / `--init`:** The container requires its built-in s6 supervisor as process 1.
- **.NET-dependent EAs:** Wine Mono is not included. Few EAs need it, and it has no publisher signature to verify, as the other downloads do.
- **Wayland / WebRTC:** The desktop runs X11 and WebSockets; alternative modes are refused at startup.

## License

Copyright (c) 2026 Brayan Luna. Released under the [MIT License](https://github.com/blunan/metatrader-docker/blob/main/LICENSE); versions up to 1.1.9 were released under GPL-3.0.

The image is built on [linuxserver.io's](https://www.linuxserver.io/) Selkies base image, and the headless one on their Debian base image (both GPL-3.0; [support their work](https://www.linuxserver.io/donate/)). Both include Wine (LGPL) and Debian packages, each under its own license; each image's [SBOM](verify.md#sbom-and-build-provenance) lists them. During initial setup, the container downloads MetaTrader 5 and Edge WebView2 Runtime from their publishers (and Python and its packages if `MT_PYTHON=true`), which are subject to their own license terms. Not affiliated with or endorsed by MetaQuotes or Microsoft.
