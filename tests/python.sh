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

# What could take a connection in the container: TCP sockets in LISTEN, UDP sockets without a
# peer, and every bound abstract Unix socket (an @ name, which host networking would share with
# the host): listening streams, but also datagram sockets, which take messages without listening.
# A name is listed once: the sockets a listener accepts carry its name. A stream socket that's
# connected without listening is left out, as that's the client's end: one shows up once Wine's
# services run, bound to a name nobody can connect to. The script runs in the container's shell,
# so it's single-quoted here.
# shellcheck disable=SC2016
listen_script='
  for f in tcp tcp6; do awk -v f="$f" "NR > 1 && \$4 == \"0A\" { print f, \$2 }" /proc/net/$f; done
  for f in udp udp6; do awk -v f="$f" "NR > 1 && \$3 ~ /^0+:0000$/ { print f, \$2 }" /proc/net/$f; done
  awk "NR > 1 && \$8 ~ /^@/ && (\$4 == \"00010000\" || \$5 != \"0001\" || \$6 == \"01\") { print \"unix\", \$8 }" /proc/net/unix'

# listeners: the container's listeners (protocol and hexadecimal ip:port, or abstract name),
# without Docker's DNS (127.0.0.11).
listeners() {
  local found
  # A failed docker exec would otherwise read as "nothing listens".
  found="$(docker exec "$name" sh -c "$listen_script")" || {
    echo "docker exec failed"
    return
  }
  { grep -v -E '^(tcp|udp)6? 0B00007F:' <<< "$found" || true; } | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# Only HTTPS on 3001 listens on the desktop image, and nothing on the headless one. Images from
# before the headless one have no marker, and are desktop images.
expected='tcp 00000000:0BB9'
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
