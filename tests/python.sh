#!/usr/bin/env bash
# Verifies Python integration (MT_PYTHON=true) against a running container, desktop or headless:
# asserts MetaTrader5 IPC connects and no unexpected network ports listen.
#
# Usage: tests/python.sh [container]
#   container  Container name (default: metatrader-docker-dev)
set -euo pipefail

name="${1:-metatrader-docker-dev}"
tmp="$(mktemp -d)"
script=
passes=0
failures=0

cleanup() {
  if [[ -n "$script" ]]; then
    kill "$script" 2> /dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

pass() {
  passes=$((passes + 1))
  printf '  ok    %s\n' "$1"
}
fail() {
  failures=$((failures + 1))
  printf '  FAIL  %s\n' "$1"
}
# check <description> <expected> <actual>
check() {
  if [[ "$3" == "$2" ]]; then
    pass "$1"
  else
    fail "$1: expected '$2', got '$3'"
  fi
}

# Return open TCP/UDP listening sockets (hexadecimal ip:port), excluding Docker DNS.
listeners() {
  docker exec "$name" sh -c '
    for f in tcp tcp6; do awk "NR > 1 && \$4 == \"0A\" { print \$2 }" /proc/net/$f; done
    for f in udp udp6; do awk "NR > 1 { print \$2 }" /proc/net/$f; done' |
    grep -v '^0B00007F:' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# Only HTTPS on 3001 listens on the desktop image, and nothing on the headless one. Images from
# before the headless one have no marker, and are desktop images.
expected=00000000:0BB9
allowed="only HTTPS on 3001"
if [[ "$(docker exec "$name" cat /etc/mt/image 2> /dev/null || true)" == headless ]]; then
  expected=
  allowed="none on the headless image"
fi

echo "Container: $name"
check "listening sockets before a script attaches ($allowed)" "$expected" "$(listeners)"

# Attach MetaTrader5 Python client and verify connection.
docker exec -u abc "$name" wine python -I -c '
import time
import MetaTrader5 as mt5
ok = mt5.initialize()
print("initialize", ok, mt5.last_error(), "version", mt5.version(), flush=True)
if ok:
    time.sleep(20)
    mt5.shutdown()
' > "$tmp/script.log" 2>&1 &
script=$!
for _ in $(seq 1 90); do
  grep -q '^initialize ' "$tmp/script.log" && break
  kill -0 "$script" 2> /dev/null || break
  sleep 1
done
result="$(grep '^initialize ' "$tmp/script.log" | tr -d '\r' || true)"
printf '        %s\n' "${result:-the script printed nothing: $(tr -d '\r' < "$tmp/script.log" | tail -n 3)}"
check "initialize() connects to MetaTrader (logged in to an account?)" "initialize True" \
  "$(cut -d' ' -f1-2 <<< "$result")"
check "listening sockets while a script is attached ($allowed)" "$expected" "$(listeners)"
wait "$script" || true
script=

echo
echo "$passes passed, $failures failed"
(( failures == 0 ))
