#!/usr/bin/env bash
# Canary: installs and starts MetaTrader in a fresh container, as a first-time user would.
# Needs internet access: it downloads WebView2 and MetaTrader from their publishers.
# It can't log in to a broker, so it covers install, start and restart, not trading.
# Given a headless image, it then runs that on the same /config, as the lockdown guide does.
#
# Usage: tests/canary.sh [image [headless image]]
#   image           Container image to test (default: metatrader-docker:dev)
#   headless image  The headless image of the same build (default: none, so that part is skipped)
# CANARY_OUT names a folder for the container logs and a screenshot (default: a temporary one).
set -euo pipefail

image="${1:-metatrader-docker:dev}"
headless="${2:-}"
run="mt-canary-$$"
tmp="$(mktemp -d)"
out="${CANARY_OUT:-$tmp/out}"
install_timeout=1200                           # first install: ~5 min normally, retries add more
stable_s=300                                   # a debugger or crash loop restarts within this
max_errors=5                                   # install retries (every 60 s) before giving up
passes=0
failures=0
log_file=container.log

cleanup() {
  docker rm -f "$run" > /dev/null 2>&1 || true
  docker volume rm "$run" > /dev/null 2>&1 || true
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
mt_log() { docker logs "$run" 2>&1 | grep -a -E '\[mt(-stop)?\] ' || true; }
count() { mt_log | grep -c -F -- "$1" || true; }
running() { [[ "$(docker inspect -f '{{.State.Running}}' "$run" 2> /dev/null)" == true ]]; }
terminal_pid() { docker exec "$run" pgrep -o -f '^[A-Za-z]:\\.*\\terminal64\.exe( |$)' 2> /dev/null || true; }

# until_log <text> <times> <seconds>: waits for <text> to appear <times> times in the log.
until_log() {
  local deadline=$((SECONDS + $3))
  while ((SECONDS < deadline)); do
    (($(count "$1") >= $2)) && return 0
    running || return 1
    (($(count 'REFUSED') == 0)) || return 1
    (($(count '[mt] ERROR:') < max_errors)) || return 1
    sleep 10
  done
  return 1
}

# until_healthy <seconds>: runs the image's own health check until it passes.
until_healthy() {
  local deadline=$((SECONDS + $1))
  while ((SECONDS < deadline)); do
    docker exec "$run" /opt/mt/healthcheck.sh > /dev/null 2>&1 && return 0
    sleep 5
  done
  return 1
}

finish() {
  mkdir -p "$out"
  docker logs "$run" > "$out/$log_file" 2>&1 || true
  echo
  echo "Notes from the log (retries and warnings; the canary passes with them):"
  mt_log | grep -E 'ERROR|WARNING' | sed 's/^/  /' || echo "  none"
  echo
  echo "$passes passed, $failures failed. Log: $out/$log_file"
  ((failures == 0)) || { echo "Last 40 log lines:"; tail -n 40 "$out/$log_file"; exit 1; }
}

# listeners: what could take a connection in the container: TCP sockets in LISTEN, UDP sockets
# without a peer, and listening abstract Unix sockets.
listeners() {
  # shellcheck disable=SC2016  # the script runs in the container's shell
  docker exec "$run" sh -c '
    for f in tcp tcp6; do awk -v f="$f" "NR > 1 && \$4 == \"0A\" { print f, \$2 }" /proc/net/$f; done
    for f in udp udp6; do awk -v f="$f" "NR > 1 && \$3 ~ /^0+:0000$/ { print f, \$2 }" /proc/net/$f; done
    awk "NR > 1 && \$4 == \"00010000\" && \$8 ~ /^@/ { print \"unix\", \$8 }" /proc/net/unix' |
    sort -u | tr '\n' ' ' | sed 's/ $//'
}

# A generated password, as a first-time user would set; nothing logs in with it.
openssl rand -base64 24 > "$tmp/password"
chmod 0644 "$tmp/password"

echo "Canary on $image"
# Same hardening and limits as compose.yaml; no published port, since nothing connects.
docker run -d --name "$run" \
  --security-opt no-new-privileges:true --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add SETUID --cap-add SETGID --cap-add KILL \
  --shm-size 1g --memory 4g --stop-timeout 30 \
  -v "$tmp/password:/run/secrets/password:ro" -e FILE__PASSWORD=/run/secrets/password \
  -v "$run:/config" "$image" > /dev/null

started=$SECONDS
if until_log 'starting MetaTrader' 1 "$install_timeout"; then
  pass "installed and started MetaTrader in $((SECONDS - started)) s"
else
  fail "MetaTrader didn't start: $(mt_log | grep -F -e 'REFUSED' -e '[mt] ERROR:' | tail -n 1 || echo "not within $install_timeout s")"
  finish
fi

versions="$(mt_log | grep -o -E 'versions: MetaTrader 5 build [0-9]+, Wine [0-9].*' | head -n 1 || true)"
if [[ -n "$versions" ]]; then
  pass "${versions/: / }"
else
  fail "no versions line naming MetaTrader's build and Wine's version"
fi
if (($(count 'REFUSED') == 0)); then
  pass "no installer refused"
else
  fail "an installer was refused: $(mt_log | grep -F 'REFUSED' | head -n 1)"
fi
for signer in 'O=Microsoft Corporation' 'O=MetaQuotes Ltd'; do
  if mt_log | grep -F 'signature ok' | grep -q -F "$signer"; then
    pass "signature checked: $signer"
  else
    fail "no signature check passed for $signer"
  fi
done

if until_healthy 300; then
  pass "health check passes"
else
  fail "health check: $(docker exec "$run" /opt/mt/healthcheck.sh 2>&1 || true)"
fi

# The debugger error and crashes end terminal64.exe, and the watchdog starts a new one.
pid="$(terminal_pid)"
sleep "$stable_s"
now="$(terminal_pid)"
if [[ -n "$pid" && "$now" == "$pid" && "$(count 'starting MetaTrader')" == 1 ]]; then
  pass "MetaTrader kept running for $stable_s s (pid $pid)"
else
  fail "MetaTrader didn't keep running: pid ${pid:-none}, then ${now:-none}; started $(count 'starting MetaTrader') times"
fi

mkdir -p "$out"
if docker exec -u abc -e DISPLAY=:1 "$run" /lsiopy/bin/python3 -c \
  'import sys; from PIL import ImageGrab; ImageGrab.grab(xdisplay=":1").save(sys.stdout.buffer, "PNG")' \
  > "$out/screenshot.png" 2> /dev/null; then
  pass "screenshot saved: $out/screenshot.png"
else
  fail "screenshot failed"
fi

# A restart must close MetaTrader cleanly and start it again without installing anything.
docker restart -t 30 "$run" > /dev/null
if until_log '[mt-stop] MetaTrader closed in' 1 60; then
  pass "MetaTrader closed cleanly on restart"
else
  fail "MetaTrader didn't close cleanly: $(mt_log | grep -F '[mt-stop]' | tail -n 1)"
fi
if until_log 'starting MetaTrader' 2 300 && until_healthy 300; then
  pass "MetaTrader started again after the restart, and the health check passes"
else
  fail "MetaTrader didn't come back after the restart"
fi
if [[ "$(count 'creating the Wine prefix')" == 1 && "$(count 'install done in')" == 1 &&
  "$(count '[mt] versions: ')" == 2 ]]; then
  pass "the restart kept the Wine prefix, installed nothing and logged the versions again"
else
  fail "the restart installed again"
fi

if [[ -z "$headless" ]]; then
  finish
fi

# The lockdown: the headless image of the same build on the /config the desktop set up. The
# volume stays; only the container is replaced.
echo "Headless image $headless on the same /config"
docker stop -t 30 "$run" > /dev/null
docker logs "$run" > "$out/$log_file" 2>&1 || true
docker rm "$run" > /dev/null
log_file=container-headless.log
docker run -d --name "$run" \
  --security-opt no-new-privileges:true --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add SETUID --cap-add SETGID --cap-add KILL \
  --shm-size 1g --memory 4g --stop-timeout 30 \
  -v "$run:/config" "$headless" > /dev/null

if until_log 'starting MetaTrader' 1 300; then
  pass "headless: started MetaTrader"
else
  fail "headless: MetaTrader didn't start: $(mt_log | grep -F -e 'REFUSED' -e '[mt] ERROR:' | tail -n 1 || echo "not within 300 s")"
  finish
fi
if [[ "$(count ' step ')" == 0 ]]; then
  pass "headless: installed nothing on the desktop's /config"
else
  fail "headless: installed again: $(mt_log | grep -F ' step ' | head -n 1)"
fi
if until_healthy 300; then
  pass "headless: health check passes"
else
  fail "headless: health check: $(docker exec "$run" /opt/mt/healthcheck.sh 2>&1 || true)"
fi
pid="$(terminal_pid)"
sleep "$stable_s"
now="$(terminal_pid)"
if [[ -n "$pid" && "$now" == "$pid" && "$(count 'starting MetaTrader')" == 1 ]]; then
  pass "headless: MetaTrader kept running for $stable_s s (pid $pid)"
else
  fail "headless: MetaTrader didn't keep running: pid ${pid:-none}, then ${now:-none}; started $(count 'starting MetaTrader') times"
fi
found="$(listeners)"
if [[ -z "$found" ]]; then
  pass "headless: nothing listens, with MetaTrader running"
else
  fail "headless: listening: $found"
fi
docker restart -t 30 "$run" > /dev/null
if until_log '[mt-stop] MetaTrader closed in' 1 60; then
  pass "headless: MetaTrader closed cleanly on restart"
else
  fail "headless: MetaTrader didn't close cleanly: $(mt_log | grep -F '[mt-stop]' | tail -n 1)"
fi
if until_log 'starting MetaTrader' 2 300 && until_healthy 300; then
  pass "headless: MetaTrader started again after the restart, and the health check passes"
else
  fail "headless: MetaTrader didn't come back after the restart"
fi

finish
