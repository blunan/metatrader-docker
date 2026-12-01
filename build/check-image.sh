#!/bin/bash
# check-image.sh: build-time checks for both images. osslsigncode finds its libraries, the
# runtime Python scripts parse, GTK 3 loads on the desktop image (for notice.py), and the pinned
# root CAs hold exactly the expected certificates:
# - WebView2: Microsoft Root CA 2011 (signing) and 2010 (timestamps)
# - Python: Microsoft Identity Verification Root CA 2020
set -euo pipefail

osslsigncode --version
for f in /opt/mt/*.py; do
  /usr/bin/python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$f"
done
if [[ "$(cat /etc/mt/image)" == desktop ]]; then
  /usr/bin/python3 -I -c 'import gi; gi.require_version("Gtk", "3.0"); from gi.repository import Gtk'
fi

# pinned <file> <SHA-256>...: asserts pem file contains exact certificate fingerprints.
pinned() {
  local pem="$1" tmp actual
  shift
  if grep -v -E '^(-----(BEGIN|END) CERTIFICATE-----|[A-Za-z0-9+/=]+)$' "$pem"; then
    echo "$pem holds more than certificates" >&2
    exit 1
  fi
  # Verify openssl can inspect each certificate block individually.
  test "$(grep -c -- '-----BEGIN CERTIFICATE-----' "$pem")" -eq $#
  tmp="$(mktemp -d)"
  awk -v d="$tmp" '/-----BEGIN CERTIFICATE-----/ { n++ } n { print > (d "/" n ".pem") }' "$pem"
  actual="$(for f in "$tmp"/*.pem; do openssl x509 -in "$f" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d :; done | sort)"
  rm -rf "$tmp"
  test "$actual" = "$(printf '%s\n' "$@" | sort)"
}
pinned /opt/mt/certs/microsoft-roots.pem \
  847DF6A78497943F27FC72EB93F9A637320A02B561D0A91B09E87A7807ED7C61 \
  DF545BF919A2439C36983B54CDFC903DFA4F37D3996D8D84B4C31EEC6F3C163E
pinned /opt/mt/certs/microsoft-identity-root.pem \
  5367F20C7ADE0E2BCA790915056D086B720C33C1FA2A2661ACF787E3292E1270
