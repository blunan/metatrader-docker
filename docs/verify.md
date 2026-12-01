---
description: See what the metatrader-docker defaults protect against, verify the image signature, inspect its SBOM and see every endpoint it contacts.
---

# Security and verification

See what the defaults protect against and how to check your setup, verify the image you run, inspect its SBOM and build provenance, and see every endpoint the container contacts.

## What the defaults protect against

Anyone who reaches the desktop can trade on your account and read the logins MetaTrader saved. The defaults keep it to you:

| Who | Gets in? | What stops them |
|---|---|---|
| Anyone on the internet | No | The port is published on `127.0.0.1` only; you reach it through an SSH tunnel, a VPN or a proxy |
| A website open in your browser | No | The stream accepts only its own origin, and other sites can't frame the page |
| Someone on your network without the password | No | HTTPS and the password come first, for every request |
| Another container on the same Docker network | Only the login | The password; [`TRUSTED_PROXIES`](settings.md#reverse-proxy-vpn-and-host-networking) narrows it to your proxy |
| Code running inside the container (your EAs, your Python) | Yes | Nothing: Wine isn't a sandbox, so it has your rights. Run only code you trust |

Only HTTPS on port 3001 listens. On the [headless image](operations.md#lockdown), nothing listens at all, not even on the container's loopback, so only the last row applies. There's no remote Python server: RPyC servers such as mt5linux's run in RPyC's "classic" mode, which executes any Python code a client sends, so anyone who reaches that port controls the container, its trades and its saved logins.

### Check your own setup

On the server, the port should be published on `127.0.0.1` only:

```sh
docker port metatrader-docker
sudo ss -tlnp | grep ':3001 '
```

Both should show `127.0.0.1:3001`, nothing else. From another machine, outside your VPN, the connection must fail:

```sh
curl -kv --max-time 5 https://<server-address>:3001/
```

!!! warning "Docker's published ports bypass `ufw`"
    Docker writes its own firewall rules, so a `ufw` rule doesn't close a port published as `0.0.0.0:3001`. Keep the `127.0.0.1` binding instead of relying on the firewall.

## Pin a digest and check its signature

Every published image is cryptographically signed keyless with Cosign via GitHub Actions, on GHCR and on Docker Hub. Only builds passing all automated tests and vulnerability scans are signed and tagged.

Inspect and verify an image:

```sh
docker buildx imagetools inspect ghcr.io/blunan/metatrader-docker:2026.11.0
cosign verify ghcr.io/blunan/metatrader-docker@sha256:<digest> \
  --certificate-identity https://github.com/blunan/metatrader-docker/.github/workflows/image.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Pin the verified digest in `compose.yaml` (or `docker run`): `ghcr.io/blunan/metatrader-docker:2026.11.0@sha256:<digest>`.

The headless image is signed by the same workflow: inspect its tag, such as `2026.12.6-headless`, and verify its digest with the same identity.

The Docker Hub mirror carries the same digest, signed by the same workflow. To pull from it, swap the image name and keep the identity:

```sh
cosign verify docker.io/blunan/metatrader-docker@sha256:<digest> \
  --certificate-identity https://github.com/blunan/metatrader-docker/.github/workflows/image.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## SBOM and build provenance

Inspect the Software Bill of Materials (SBOM) and SLSA build provenance:

```sh
docker buildx imagetools inspect ghcr.io/blunan/metatrader-docker:latest --format '{{ json .SBOM }}'
docker buildx imagetools inspect ghcr.io/blunan/metatrader-docker:latest --format '{{ json .Provenance }}'
```

## What the container connects to

For firewalls restricting outbound egress:

| Lifecycle | Endpoint | Purpose |
|---|---|---|
| Build | `pkg-containers.githubusercontent.com` | Base image layer downloads (GHCR blob storage) |
| Build | `dl.winehq.org` | WineHQ archive signing key and Debian staging packages |
| Build | `deb.debian.org` | Debian package repository (dependencies, and the tools that build `osslsigncode`) |
| Build | `github.com`, `release-assets.githubusercontent.com` | `osslsigncode` source and its signature |
| Build | `keyserver.ubuntu.com` | The `osslsigncode` release key, checked against its pinned fingerprint |
| Build | `security.debian.org` | Debian security updates (`apt-get upgrade`) |
| Build | `deb.nodesource.com` | NodeSource repository in upstream base image (`apt-get update`) |
| Build | `download.mql5.com` | MetaTrader installer and binary components |
| Initial boot (desktop image) | `msedge.sf.dl.delivery.mp.microsoft.com` | Microsoft Edge WebView2 installer |
| Initial boot | `www.microsoft.com` | CRL revocation lists for Microsoft signature verification |
| Initial boot & background | `config.edge.skype.com`, `msedge.api.cdp.microsoft.com`, `msedge.f.tlu.dl.delivery.mp.microsoft.com` | Edge Update service |
| Initial boot | `download.mql5.com` | MetaTrader installer and binary components |
| Initial boot | `crl3.digicert.com` | DigiCert CRL for MetaQuotes signature verification |
| Initial boot | `content.finteza.com` | MetaQuotes installer telemetry endpoint |
| With `MT_PYTHON=true` | `www.python.org`, `www.microsoft.com` | Python installer and CRL endpoints |
| With `MT_PYTHON=true` | `pypi.org`, `files.pythonhosted.org` | PyPI package downloads (`MetaTrader5`, `numpy`) |
| Ongoing | `download.terminal.free` | MetaTrader LiveUpdate |
| Post-login | Broker access points | Market data, trade execution, broker LiveUpdate |
| Interactive use | MetaQuotes MQL5 services | Market, Signals, and Code Base |

## MetaTrader's AI-agent servers

MetaTrader and MetaEditor can run Model Context Protocol (MCP) servers on container loopback (MetaTrader: 22346, MetaEditor: 22345), protected by an API key stored in `Config/assistant.ini`. These servers are disabled by default and enabled only when `MT_AI_AGENTS=true`. With host networking, these ports bind directly to the server's loopback interface. The headless image refuses `MT_AI_AGENTS=true`, since nothing listens there; on a `/config` from the desktop image, it turns the servers off.
