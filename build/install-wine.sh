#!/bin/bash
# install-wine.sh [package...]: installs the pinned WineHQ staging release, plus the given Debian
# packages in the same apt run, for both images. One script, so the desktop and headless images
# get the same Wine, checked against the same signing key, and a /config moves between them.
# Reads WINE_VERSION and STRIP_WINE_DEBUG from the Dockerfile's build arguments.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
: "${WINE_VERSION:?}" "${STRIP_WINE_DEBUG:?}"

# WineHQ's archive key, vendored from https://dl.winehq.org/wine-builds/winehq.key so a build
# doesn't fetch it; apt still checks every package against it.
key="$(dirname "$0")/keys/winehq.asc"
fpr="$(gpg --show-keys --with-colons "$key" | awk -F: '$1 == "fpr" { print $10; exit }')"
test "$fpr" = D43F640145369C51D786DDEA76F1A20FF987672F
mkdir -p /etc/apt/keyrings
gpg --dearmor -o /etc/apt/keyrings/winehq-archive.gpg "$key"
echo "deb [arch=amd64,i386 signed-by=/etc/apt/keyrings/winehq-archive.gpg] https://dl.winehq.org/wine-builds/debian trixie main" \
  > /etc/apt/sources.list.d/winehq.list
dpkg --add-architecture i386
apt-get update

# The strip needs binutils; a base without it gets it for this run only.
build_only=()
if [[ "$STRIP_WINE_DEBUG" == true ]] && ! command -v strip > /dev/null; then
  build_only=(binutils)
fi
apt-get install -y --no-install-recommends \
  winehq-staging="$WINE_VERSION" wine-staging="$WINE_VERSION" \
  wine-staging-amd64="$WINE_VERSION" wine-staging-i386:i386="$WINE_VERSION" \
  "$@" "${build_only[@]}"
apt-mark hold winehq-staging wine-staging wine-staging-amd64 wine-staging-i386

if [[ "$STRIP_WINE_DEBUG" == true ]]; then
  lib=/opt/wine-staging/lib/wine
  before="$(du -sm "$lib" | cut -f1)"
  # One strip per core; each PE file stripped prints a line to count. A failed strip fails xargs.
  # shellcheck disable=SC2016 # the inner script expands its own arguments
  count="$(find "$lib/x86_64-windows" "$lib/i386-windows" -type f -print0 |
    xargs -0 -P "$(nproc)" -n 64 sh -c '
      for f; do
        objdump -f "$f" > /dev/null 2>&1 || continue
        strip --strip-debug "$f" || exit 1
        echo
      done' sh | wc -l)"
  # Verify stripped DLLs retain the Wine builtin mark.
  for f in "$lib/x86_64-windows/ntdll.dll" "$lib/i386-windows/ntdll.dll"; do
    test "$(head -c 80 "$f" | tail -c 16)" = "Wine builtin DLL"
  done
  echo "Stripped debug information from $count Wine DLLs: $before MB -> $(du -sm "$lib" | cut -f1) MB"
fi
if (( ${#build_only[@]} > 0 )); then
  apt-get purge -y --auto-remove "${build_only[@]}"
fi
