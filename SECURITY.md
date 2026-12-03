# Security policy

MetaTrader in Docker runs trading accounts 24/7, so a weakness in it can cost someone money. Report one privately, and it gets fixed before it's discussed in public.

## Reporting a vulnerability

Report it through GitHub's private vulnerability reporting: [open a draft advisory](https://github.com/blunan/metatrader-docker/security/advisories/new). Don't open a public issue, discussion or pull request for it.

Include what you found, the image tag or digest, and the steps or settings that show it. Never send passwords, broker logins, account numbers, or a `/config` folder: describe them, or use a demo account.

- **First reply:** within 3 days.
- **Fix:** a new image as soon as there's one, usually within 2 weeks. The advisory is published with the fix, crediting you unless you'd rather stay anonymous.

## Supported versions

Only the newest image gets fixes: `latest`, and the newest month and build tags (see [Image tags](https://metatrader-docker.blunan.com/operations/#updating-the-image)). Older build tags never change, so move to the fixed one.

## Scope

In scope, everything this repository builds and recommends:

- the images, the `Dockerfile` and everything under `build/`, `root/`, `root-desktop/` and `root-headless/` (access checks, nginx configuration, installer signature checks, start and stop);
- the GitHub Actions workflows that build, sign and publish the images;
- configurations the documentation recommends.

Out of scope:

- MetaTrader, MetaEditor, Microsoft Edge WebView2, Wine and linuxserver.io's base image themselves: report those to MetaQuotes, Microsoft, WineHQ or linuxserver.io. Once they ship a fix, a new image picks it up;
- setups that turn protections off on purpose, such as `HARDEN_DESKTOP=false`, `SELKIES_COMMAND_ENABLED=true`, or port 3001 published to the internet without a proxy in front;
- what your own Expert Advisors, scripts and Python code do inside the container.
