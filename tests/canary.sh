#!/usr/bin/env bash
# Canary: installs and starts MetaTrader in a fresh container, as a first-time user would.
# Needs internet access: it downloads WebView2, MetaTrader, Windows Python and its packages from
# their publishers (MT_PYTHON=true, so the Python installer's signature check runs too).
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
pids_limit=4096                                # compose.yaml's pids_limit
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

# peaks <label>: reports the container's highest process and thread count and memory use so far,
# and fails if the process limit refused a fork or thread (a refusal looks like a crash). Read
# before a restart, which starts a new cgroup.
peaks() {
  local pids memory refused
  pids="$(docker exec "$run" cat /sys/fs/cgroup/pids.peak 2> /dev/null || echo unknown)"
  memory="$(docker exec "$run" cat /sys/fs/cgroup/memory.peak 2> /dev/null || echo unknown)"
  [[ "$memory" == unknown ]] || memory="$((memory / 1048576)) MiB"
  echo "  peak  $1: $pids processes and threads (limit $pids_limit), $memory"
  # "absent" only when the exec worked and the file isn't there (cgroup v1); a failed exec is a failure.
  # shellcheck disable=SC2016
  if refused="$(docker exec "$run" sh -c '[ -f /sys/fs/cgroup/pids.events ] || { echo absent; exit 0; }
    awk "\$1 == \"max\" { print \$2 }" /sys/fs/cgroup/pids.events' 2> /dev/null)" && [[ -n "$refused" ]]; then
    if [[ "$refused" == 0 ]]; then
      pass "$1: the process limit ($pids_limit) never refused a process or thread"
    elif [[ "$refused" == absent ]]; then
      echo "  note  $1: this host's cgroups don't report the process limit's refusals"
    else
      fail "$1: the process limit ($pids_limit) refused a process or thread: $refused times"
    fi
  else
    fail "$1: the process limit's refusals couldn't be read from the container"
  fi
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

# listeners: the container's, one line.
listeners() {
  docker exec "$run" sh -c "$listen_script" | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# webview2_listeners: starts WebView2's browser as MetaTrader's HTML panes do (MetaTrader opens
# one only when a user asks for the Market or a start page), waits for its processes, and
# lists every listener seen while they run, one line. They end by themselves a few seconds later,
# having no page to host, so the sockets are read in a loop in the container. Fails if they don't
# start within a minute.
webview2_listeners() {
  local exe
  exe="$(docker exec "$run" sh -c 'ls "/config/.wine/drive_c/Program Files (x86)/Microsoft/EdgeWebView/Application/"*/msedgewebview2.exe' | head -n 1)"
  [[ -n "$exe" ]] || return 1
  docker exec -d -u abc -e DISPLAY=:1 "$run" sh -c \
    'wine "$1" --embedded-browser-webview=1 --webview-exe-name=terminal64.exe --user-data-dir='\''C:\windows\temp\wv2-canary'\'' --no-sandbox about:blank > /dev/null 2>&1' _ "$exe"
  docker exec "$run" sh -c '
    running() { pgrep -c -f "[m]sedgewebview2[.]exe"; }
    deadline=$(($(date +%s) + 60))
    until [ "$(running)" -ge 2 ]; do
      [ "$(date +%s)" -lt "$deadline" ] || exit 1
      sleep 0.5
    done
    while [ "$(running)" -ge 1 ]; do
      '"$listen_script"'
      sleep 0.5
    done' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# A generated password, as a first-time user would set; nothing logs in with it.
openssl rand -base64 24 > "$tmp/password"
chmod 0644 "$tmp/password"

echo "Canary on $image"
# Same hardening and limits as compose.yaml (pids_limit too: the peaks below say how much room
# it leaves); no published port, since nothing connects.
docker run -d --name "$run" \
  --security-opt no-new-privileges:true --cap-drop ALL \
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
  --cap-add SETUID --cap-add SETGID --cap-add KILL \
  --shm-size 1g --memory 4g --pids-limit "$pids_limit" --stop-timeout 30 \
  -v "$tmp/password:/run/secrets/password:ro" -e FILE__PASSWORD=/run/secrets/password \
  -e MT_PYTHON=true -v "$run:/config" "$image" > /dev/null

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
for signer in 'O=Microsoft Corporation' 'O=MetaQuotes Ltd' 'O=Python Software Foundation'; do
  if mt_log | grep -F 'signature ok' | grep -q -F "$signer"; then
    pass "signature checked: $signer"
  else
    fail "no signature check passed for $signer"
  fi
done

# MT_PYTHON=true: step 4 installs Python and the MetaTrader5 package, and a failure there is fatal
# on a first install, so MetaTrader starting at all also means Python's step passed.
python_line="$(mt_log | grep -F 'step 4 of 4 done in' | head -n 1 || true)"
if [[ -n "$python_line" ]]; then
  pass "Python and the MetaTrader5 package installed in ${python_line#*done in }"
else
  fail "no line saying Python's step finished: $(mt_log | grep -F 'step 4 of 4' | tail -n 1 || true)"
fi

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

# Everything is up: only nginx's HTTPS port may take a connection, with MetaTrader running and
# again with WebView2's processes running.
found="$(listeners)"
if [[ "$found" == 'tcp 00000000:0BB9' ]]; then
  pass "only HTTPS on 3001 listens, with MetaTrader running"
else
  fail "listening, with MetaTrader running: $found"
fi
if found="$(webview2_listeners)" && [[ "$found" == 'tcp 00000000:0BB9' ]]; then
  pass "only HTTPS on 3001 listens, with WebView2's processes running too"
else
  fail "listening, with WebView2 running: ${found:-no WebView2 processes within a minute}"
fi

peaks "desktop"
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
  "$(count 'step 4 of 4 done in')" == 1 && "$(count '[mt] versions: ')" == 2 ]]; then
  pass "the restart kept the Wine prefix, installed nothing and logged the versions again"
else
  fail "the restart installed again"
fi
peaks "desktop after the restart"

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
  --shm-size 1g --memory 4g --pids-limit "$pids_limit" --stop-timeout 30 \
  -e MT_PYTHON=true -v "$run:/config" "$headless" > /dev/null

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
if [[ "$(mt_log | grep -F '[mt] versions: ' | tail -n 1)" == *', Python 3.'* ]]; then
  pass "headless: the Python the desktop installed is there"
else
  fail "headless: no Python in the versions line: $(mt_log | grep -F '[mt] versions: ' | tail -n 1)"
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
peaks "headless"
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
peaks "headless after the restart"

finish
