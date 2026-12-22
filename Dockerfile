# syntax=docker/dockerfile:1
# MetaTrader in Docker: MetaTrader 5, 24/7, in a hardened container. Two images from one build:
# the desktop image, on linuxserver's Selkies desktop (the last stage, so `docker build .` makes
# it), and `--target headless`, with no desktop at all.

# Both images install the same Wine, so a /config moves between them.
# Strip Wine debug symbols to save ~1 GB. Set false for crash backtraces.
ARG STRIP_WINE_DEBUG=true
# Pinned WineHQ staging release; updated via Renovate.
# renovate: datasource=deb depName=winehq-staging
ARG WINE_VERSION=11.23~trixie-1
# CI sets this to the UTC date, so the cached Wine and upgrade layer is rebuilt daily. Unset, it
# changes nothing.
ARG PACKAGES_DATE

# osslsigncode, built from its signed source. It parses each downloaded installer before
# trusting it, and Debian trixie's 2.9 has memory-safety bugs in that code, fixed in 2.12 and
# 2.13 (CVE-2026-39853, CVE-2026-39855, CVE-2026-39856, CVE-2025-70888).
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS osslsigncode

# renovate: datasource=github-releases depName=mtrojnar/osslsigncode
ARG OSSLSIGNCODE_VERSION=2.16

RUN --mount=type=bind,source=build/keys/osslsigncode.asc,target=/tmp/key.asc <<'EOF'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates cmake curl gcc gpg gpgv libc6-dev libssl-dev make zlib1g-dev

cd /tmp
src="osslsigncode-$OSSLSIGNCODE_VERSION"
url="https://github.com/mtrojnar/osslsigncode/releases/download/$OSSLSIGNCODE_VERSION"
curl -fsSLO "$url/$src.tar.gz"
curl -fsSLO "$url/$src.tar.gz.asc"
# Michał Trojnara's release key; Debian's osslsigncode package pins the same one. Vendored in
# build/keys/ (from keyserver.ubuntu.com), since the keyserver times out in CI.
key=AC915EA30645D9D3D4DAE4FEB1048932DD3AAAA3
gpg --dearmor -o key.gpg /tmp/key.asc
# VALIDSIG's last field is the primary key's fingerprint, whichever subkey signed.
gpgv --status-fd 1 --keyring ./key.gpg "$src.tar.gz.asc" "$src.tar.gz" 2> /dev/null |
  awk -v key="$key" '$2 == "VALIDSIG" && $NF == key { ok = 1 } END { exit !ok }'

tar -xzf "$src.tar.gz"
cmake -S "$src" -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build build -j "$(nproc)"
install -m 0755 -s build/osslsigncode /usr/local/bin/osslsigncode
/usr/local/bin/osslsigncode --version
EOF

# The headless image: MetaTrader on linuxserver's plain Debian base, without Selkies, nginx or
# audio, so nothing listens. You set MetaTrader up on the desktop image, then run this one on the
# same /config.
FROM ghcr.io/linuxserver/baseimage-debian:trixie@sha256:c20115d325106d012e0510eaa563ee694a4b3807b5f0a3e8cf90a02378f23b00 AS headless

ARG STRIP_WINE_DEBUG
ARG WINE_VERSION
ARG PACKAGES_DATE

# The same user, home and Wine prefix as the desktop image, so a /config moves between them.
ENV HOME=/config \
    PUID=1000 \
    PGID=1000 \
    DISPLAY=:1 \
    WINEPREFIX=/config/.wine \
    WINEDEBUG=fixme-all,err-toolbar \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2

# Wine, Xvfb and EGL for its display and OpenGL, Python for the status and journal scripts,
# openssl for the installers' signature checks, and procps for pgrep.
RUN --mount=type=bind,source=build,target=/tmp/build <<'EOF'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
/tmp/build/install-wine.sh xvfb libegl1 libegl-mesa0 python3 openssl procps
apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y
apt-get clean
rm -rf /var/lib/apt/lists/*
EOF

COPY root/ /
COPY root-headless/ /
COPY --from=osslsigncode /usr/local/bin/osslsigncode /usr/local/bin/osslsigncode
RUN --mount=type=bind,source=build/check-image.sh,target=/tmp/check-image.sh /tmp/check-image.sh

ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=
ARG IMAGE_CREATED=
LABEL org.opencontainers.image.title="MetaTrader in Docker (headless)" \
      org.opencontainers.image.description="MetaTrader 5, 24/7, in a hardened container, without the desktop: nothing listens. Set up on the desktop image, then run this one on the same /config. Not affiliated with MetaQuotes or Microsoft." \
      org.opencontainers.image.authors="Brayan Luna" \
      org.opencontainers.image.vendor="Brayan Luna" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/blunan/metatrader-docker" \
      org.opencontainers.image.url="https://github.com/blunan/metatrader-docker" \
      org.opencontainers.image.documentation="https://github.com/blunan/metatrader-docker#readme" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.ref.name="" \
      build_version="MetaTrader in Docker version ${IMAGE_VERSION}, headless" \
      maintainer="Brayan Luna"

# Healthcheck succeeds when MetaTrader runs (and, with MT_HEALTH, trades).
HEALTHCHECK --interval=30s --timeout=5s --start-period=5m --retries=3 \
  CMD ["/opt/mt/healthcheck.sh"]

# The desktop image, held on linuxserver's last Selkies 2.2.1 build (2026-11-28). linuxserver's
# later builds ship Selkies 2.3, which drops the nginx, Openbox, X and PulseAudio services this
# stage patches and depends on, so moving to it is a migration of its own. The tag names that one
# build, and renovate.json skips this image until that migration.
FROM ghcr.io/linuxserver/baseimage-selkies:debiantrixie-7f8aa92e-ls154@sha256:fd79232cd3b1ce0810ab84494fc0cc79e297981fd42101d74aab673f969574cb AS desktop

ARG STRIP_WINE_DEBUG
ARG WINE_VERSION
ARG PACKAGES_DATE

# Runtime defaults: locked-down Selkies streaming over Unix socket to nginx,
# audio enabled without mic/webcam, sharing, collaboration and printing locked off
# (an unlocked boolean can be overridden by any client), and default trader user (1000:1000).
ENV TITLE=MetaTrader \
    CUSTOM_USER=trader \
    PUID=1000 \
    PGID=1000 \
    PIXELFLUX_WAYLAND=false \
    WINEPREFIX=/config/.wine \
    WINEDEBUG=fixme-all,err-toolbar \
    HARDEN_DESKTOP=true \
    RESTART_APP=true \
    START_DOCKER=false \
    PELORUS=false \
    SELKIES_ALLOWED_ORIGINS= \
    SELKIES_COMMAND_ENABLED=false \
    SELKIES_UNIX_SOCKET=/run/selkies/selkies.sock \
    SELKIES_ENABLE_DUAL_MODE=false \
    SELKIES_ENABLE_SHARING='false|locked' \
    SELKIES_ENABLE_COLLAB='false|locked' \
    SELKIES_PRINTING_ENABLED='false|locked' \
    SELKIES_CLIPBOARD_ENABLED=true \
    SELKIES_FILE_TRANSFERS=none \
    SELKIES_UI_SIDEBAR_SHOW_FILES=auto \
    SELKIES_AUDIO_ENABLED=true \
    SELKIES_MICROPHONE_ENABLED='false|locked' \
    SELKIES_WEBCAM_ENABLED='false|locked' \
    SELKIES_UI_SIDEBAR_SHOW_AUDIO_SETTINGS='false|locked' \
    SELKIES_UI_SIDEBAR_SHOW_VIDEO_SETTINGS='false|locked' \
    NO_WEBCAM=true \
    NO_GAMEPAD=true \
    PULSE_RUNTIME_PATH=/run/pulse-runtime \
    S6_BEHAVIOUR_IF_STAGE2_FAILS=2

# Install WineHQ staging (verified by GPG fingerprint).
RUN --mount=type=bind,source=build,target=/tmp/build <<'EOF'
#!/bin/bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
/tmp/build/install-wine.sh

# Remove unused Docker packages to eliminate base image CVEs.
apt-get purge -y --auto-remove \
  docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin containerd.io
apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y
apt-get clean
rm -rf /var/lib/apt/lists/*

# Remove shared base snakeoil certificates (nginx generates unique certs in /config/ssl).
find /etc/ssl/certs -lname '*ssl-cert-snakeoil.pem' -delete
rm -f /etc/ssl/certs/ssl-cert-snakeoil.pem /etc/ssl/private/ssl-cert-snakeoil.key
EOF

# Base image patches (asserted against upstream changes):
# - Isolate sockets for host networking (group mtsock; drop Xvfb abstract socket).
# - Clean up stale healthcheck socket on nginx start.
# - Exclude threads from desktop shutdown signal waiting to prevent a 5s delay.
# - Defer upload directory creation to init-mt-access.
# - Keep /defaults root-owned: init-adduser gave it to abc for PulseAudio's runtime files, but
#   root renders and copies configuration from it (nginx, crontabs). PulseAudio gets its own folder.
# - Never let root follow a link in abc's home: svc-de, svc-xsettingsd and init-selkies-config
#   chown and write there, and abc, which runs the EAs, owns /config.
RUN <<'EOF'
#!/bin/bash
set -euo pipefail
groupadd --system mtsock
usermod -aG mtsock abc
usermod -aG mtsock www-data

run=/etc/s6-overlay/s6-rc.d/svc-selkies/run
test "$(grep -c '^exec s6-setuidgid abc \\$' "$run")" -eq 1
sed -i 's/^exec s6-setuidgid abc \\$/umask 0002\n&/' "$run"
test "$(grep -c -x 'umask 0002' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/svc-xorg/run
test "$(grep -c '^ *-nolisten "tcp" \\$' "$run")" -eq 1
sed -i 's/^\( *\)-nolisten "tcp" \\$/&\n\1-nolisten "local" \\/' "$run"
test "$(grep -c '^ *-nolisten "local" \\$' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/svc-nginx/run
test "$(grep -c '^exec /usr/sbin/nginx ' "$run")" -eq 1
sed -i 's|^exec /usr/sbin/nginx |rm -f /run/mt/health.sock\n&|' "$run"
test "$(grep -c -x 'rm -f /run/mt/health.sock' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/svc-de/finish
test "$(grep -c -F 'pstree -p "$PARENT_PID"' "$run")" -eq 1
sed -i 's/pstree -p "\$PARENT_PID"/pstree -p -T "$PARENT_PID"/' "$run"
test "$(grep -c -F 'pstree -p -T "$PARENT_PID"' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/init-nginx/run
test "$(grep -c -x -F 's6-setuidgid abc mkdir -p ${FILE_MANAGER_PATH}' "$run")" -eq 1
sed -i '/^s6-setuidgid abc mkdir -p \${FILE_MANAGER_PATH}$/d' "$run"
test "$(grep -c -F 'mkdir -p ${FILE_MANAGER_PATH}' "$run")" -eq 0

run=/etc/s6-overlay/s6-rc.d/init-adduser/run
test "$(grep -c -x 'lsiown abc:abc /defaults' "$run")" -eq 1
sed -i 's|^lsiown abc:abc /defaults$|mkdir -pm 0700 /run/pulse-runtime\nlsiown abc:abc /run/pulse-runtime|' "$run"
test "$(grep -c -F '/defaults' "$run")" -eq 0
test "$(grep -c -x -F 'lsiown abc:abc /run/pulse-runtime' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/svc-selkies/run
test "$(grep -c -x -F '  until [ -f /defaults/pid ]; do' "$run")" -eq 1
sed -i 's|^  until \[ -f /defaults/pid \]; do$|  until [ -f /run/pulse-runtime/pid ]; do|' "$run"
test "$(grep -c -x -F '  until [ -f /run/pulse-runtime/pid ]; do' "$run")" -eq 1

# The server runs where root's scripts look for it, whatever PULSE_RUNTIME_PATH says: the setting
# is the user's to change, and root's chown, mkdir and rm above take the path as written. The
# clients (Wine, Selkies) still read the variable.
run=/etc/s6-overlay/s6-rc.d/svc-pulseaudio/run
test "$(grep -c -x 'exec s6-setuidgid abc \\' "$run")" -eq 1
sed -i 's|^exec s6-setuidgid abc \\$|export PULSE_RUNTIME_PATH=/run/pulse-runtime\n&|' "$run"
test "$(grep -c -x 'export PULSE_RUNTIME_PATH=/run/pulse-runtime' "$run")" -eq 1

# svc-de and svc-xsettingsd are services: abc runs beside them and can swap a link in at any
# moment. abc writes the files itself, so a link leads nowhere root's rights reach; chown -h
# never follows one.
run=/etc/s6-overlay/s6-rc.d/svc-de/run
test "$(grep -c -x -F '  xrdb "${HOME}/.Xresources"' "$run")" -eq 2
test "$(grep -c -x -F '  echo "Xcursor.theme: breeze_cursors" > "${HOME}/.Xresources"' "$run")" -eq 1
test "$(grep -c -x -F 'chown abc:abc "${HOME}/.Xresources"' "$run")" -eq 1
sed -i \
  -e 's|^  xrdb "\${HOME}/.Xresources"$|  s6-setuidgid abc xrdb "${HOME}/.Xresources"|' \
  -e 's|^  echo "Xcursor.theme: breeze_cursors" > "\${HOME}/.Xresources"$|  echo "Xcursor.theme: breeze_cursors" \| s6-setuidgid abc tee "${HOME}/.Xresources" > /dev/null|' \
  -e 's|^chown abc:abc "\${HOME}/.Xresources"$|chown -h abc:abc "${HOME}/.Xresources"|' "$run"
test "$(grep -c -x -F '  s6-setuidgid abc xrdb "${HOME}/.Xresources"' "$run")" -eq 2
test "$(grep -c -x -F '  echo "Xcursor.theme: breeze_cursors" | s6-setuidgid abc tee "${HOME}/.Xresources" > /dev/null' "$run")" -eq 1
test "$(grep -c -x -F 'chown -h abc:abc "${HOME}/.Xresources"' "$run")" -eq 1

run=/etc/s6-overlay/s6-rc.d/svc-xsettingsd/run
test "$(grep -c -x -F '  echo "Xft/DPI 98304" > "${HOME}/.xsettingsd"' "$run")" -eq 1
test "$(grep -c -x -F 'chown abc:abc "${HOME}/.xsettingsd"' "$run")" -eq 1
sed -i \
  -e 's|^  echo "Xft/DPI 98304" > "\${HOME}/.xsettingsd"$|  echo "Xft/DPI 98304" \| s6-setuidgid abc tee "${HOME}/.xsettingsd" > /dev/null|' \
  -e 's|^chown abc:abc "\${HOME}/.xsettingsd"$|chown -h abc:abc "${HOME}/.xsettingsd"|' "$run"
test "$(grep -c -x -F '  echo "Xft/DPI 98304" | s6-setuidgid abc tee "${HOME}/.xsettingsd" > /dev/null' "$run")" -eq 1
test "$(grep -c -x -F 'chown -h abc:abc "${HOME}/.xsettingsd"' "$run")" -eq 1

# init-selkies-config runs before any abc process, so a check can't race: it removes the links
# that leave the home folder from the paths root touches, and chown -h covers the rest.
run=/etc/s6-overlay/s6-rc.d/init-selkies-config/run
test "$(grep -c -E 'chown (-R )?(abc|root):abc ' "$run")" -eq 17
sed -i -E 's/chown (-R )?(abc|root):abc /chown -h \1\2:abc /' "$run"
test "$(grep -c -E 'chown (-R )?(abc|root):abc ' "$run")" -eq 0
test "$(grep -c -E 'chown -h (-R )?(abc|root):abc ' "$run")" -eq 17
# Any other chown without -h, or an lsiown (which follows links), is new upstream: patch it too.
test "$(grep -c -E '(^|[^[:alnum:]_-])lsiown( |$)' "$run")" -eq 0
test "$(grep -E '(^|[^[:alnum:]_-])chown( |$)' "$run" | grep -c -v -E 'chown -h ')" -eq 0
cat > /tmp/mt-unlink <<'UNLINK'
# Root works in the desktop user's home: drop any link there that leaves it.
mt_unlink() {
  local path home
  home="$(realpath -m -- "$HOME")"
  for path in "$@"; do
    if [[ -L "$path" && "$(realpath -m -- "$path")" != "$home"/* ]]; then
      echo "[mt-init] Removed $path: a link that leaves $HOME"
      rm -f -- "$path"
    fi
  done
}
mt_unlink "$HOME/.config" "$HOME/.XDG" "$HOME/.local" "$HOME/.local/bin" "$HOME/.bashrc"
for wm in openbox labwc; do
  mt_unlink "$HOME/.config/$wm"
  for file in autostart menu.xml menu.xml.bak rc.xml; do
    mt_unlink "$HOME/.config/$wm/$file"
  done
done
for file in /proot-apps/*; do
  mt_unlink "$HOME/.local/bin/${file##*/}"
done
mt_unlink "$HOME/.config/eden" "$HOME/.config/azahar-emu" "$HOME/.config/Cemu" \
  "$HOME/.config/Cemu/controllerProfiles" "$HOME/.config/dolphin-emu" \
  "$HOME/.local/share" "$HOME/.local/share/xemu" "$HOME/.local/share/xemu/xemu"

UNLINK
test "$(grep -c -x '# default file copies first run' "$run")" -eq 1
sed -i '/^# default file copies first run$/r /tmp/mt-unlink' "$run"
rm /tmp/mt-unlink
test "$(grep -c -x -F 'mt_unlink() {' "$run")" -eq 1
test "$(grep -c -x -F 'rm -f /defaults/pid /defaults/native /dev/shm/audio.lock' "$run")" -eq 1
sed -i 's|^rm -f /defaults/pid /defaults/native /dev/shm/audio.lock$|rm -f /run/pulse-runtime/pid /run/pulse-runtime/native /dev/shm/audio.lock|' "$run"
test "$(grep -c -F '/defaults/pid' "$run")" -eq 0
test "$(grep -c -x -F 'rm -f /run/pulse-runtime/pid /run/pulse-runtime/native /dev/shm/audio.lock' "$run")" -eq 1
# Root's scripts must not read the path from the environment.
for script in init-adduser init-selkies-config svc-selkies; do
  if grep -q -F 'PULSE_RUNTIME_PATH' "/etc/s6-overlay/s6-rc.d/$script/run"; then exit 1; fi
done
EOF

COPY root/ /
COPY root-desktop/ /
COPY --from=osslsigncode /usr/local/bin/osslsigncode /usr/local/bin/osslsigncode
RUN --mount=type=bind,source=build/check-image.sh,target=/tmp/check-image.sh /tmp/check-image.sh

# Metadata labels (placed last to preserve layer cache).
ARG IMAGE_VERSION=dev
ARG IMAGE_REVISION=
ARG IMAGE_CREATED=
# Override upstream base labels.
LABEL org.opencontainers.image.title="MetaTrader in Docker" \
      org.opencontainers.image.description="MetaTrader 5, 24/7, in a hardened container: WineHQ staging on linuxserver's Selkies desktop, opened from any browser. Not affiliated with MetaQuotes or Microsoft." \
      org.opencontainers.image.authors="Brayan Luna" \
      org.opencontainers.image.vendor="Brayan Luna" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.source="https://github.com/blunan/metatrader-docker" \
      org.opencontainers.image.url="https://github.com/blunan/metatrader-docker" \
      org.opencontainers.image.documentation="https://github.com/blunan/metatrader-docker#readme" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.revision="${IMAGE_REVISION}" \
      org.opencontainers.image.created="${IMAGE_CREATED}" \
      org.opencontainers.image.ref.name="" \
      build_version="MetaTrader in Docker version ${IMAGE_VERSION}" \
      maintainer="Brayan Luna"

# Healthcheck succeeds when MetaTrader and desktop respond.
HEALTHCHECK --interval=30s --timeout=5s --start-period=5m --retries=3 \
  CMD ["/opt/mt/healthcheck.sh"]

EXPOSE 3001
