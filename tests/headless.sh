#!/usr/bin/env bash
# Integration tests for the headless image: nothing listens, the host-safety refusals, the
# startup summary and the health check. Runs containers on an isolated internal network without
# internet access, so MetaTrader isn't installed; Wine's own services run, which is what could
# listen before MetaTrader does. MetaTrader itself is covered by tests/canary.sh.
#
# Usage: tests/headless.sh [--host] [image]
#   --host  Includes the host-networking test (reads this machine's listeners)
#   image   Container image to test (default: metatrader-docker:dev-headless)
set -euo pipefail

host_test=no
if [[ "${1:-}" == --host ]]; then
  host_test=yes
  shift
fi
image="${1:-metatrader-docker:dev-headless}"

run="mt-headless-$$"
net="$run-net"
tmp="$(mktemp -d)"
passes=0
failures=0

# Every 'docker rm' here takes -v: the base image declares /config a volume, so each container
# gets an anonymous one, which would otherwise stay behind on the machine.
cleanup() {
  docker ps -aq --filter "name=^$run-" | xargs -r docker rm -f -v > /dev/null 2>&1 || true
  docker network rm "$net" > /dev/null 2>&1 || true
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

# Hardening profile matching compose.yaml defaults.
hardening=(
  --memory 1g --cpus 1 --pids-limit 4096 --shm-size 256m
  --security-opt no-new-privileges:true
  --cap-drop ALL
  --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER
  --cap-add SETUID --cap-add SETGID --cap-add KILL
)
printf '%s\n' 'headless-test-password-1' > "$tmp/password"
: > "$tmp/docker.sock"

# start <name> [docker run options...]
start() {
  local name="$run-$1"
  shift
  docker run -d --name "$name" --network "$net" "${hardening[@]}" "$@" "$image" > /dev/null
}

# logged <name> <text>: the container's log has <text>. The log is read whole first: grep -q
# stopping early would end docker logs with SIGPIPE, which pipefail reports as no match.
logged() {
  local logs
  logs="$(docker logs "$run-$1" 2>&1)"
  grep -qF -- "$2" <<< "$logs"
}

# until_logged <name> <text> <seconds>
until_logged() {
  local _
  for _ in $(seq 1 "$3"); do
    logged "$1" "$2" && return 0
    sleep 1
  done
  return 1
}

# refused <description> <reason> [docker run options...]: the container stops at init-mt-access
# with <reason> in its log. A full boot, for refusals the container itself decides (a mount, a
# capability) and one setting's end-to-end halt; the others go through refused_in.
refused() {
  local name="$run-refused" state reason
  docker run -d --name "$name" --network "$net" "${hardening[@]}" "${@:3}" "$image" > /dev/null
  timeout 60 docker wait "$name" > /dev/null 2>&1 || true
  state="$(docker inspect -f '{{.State.Status}}' "$name")"
  reason="$(docker logs "$name" 2>&1 | grep -F '[mt-access] REFUSED:' || true)"
  if [[ "$state" == exited ]] && grep -qF -- "$2" <<< "$reason"; then
    pass "$1"
  else
    fail "$1: state '$state', reason '${reason:-none}'"
  fi
  docker rm -f -v "$name" > /dev/null 2>&1 || true
}

# refused_in <description> <reason> [-e VAR=value...]: runs init-mt-access in the long-lived
# $run-exec container with that environment and expects it to exit 1 with <reason> in its REFUSED
# line. It stands in for a boot when the refusal only reads environment variables.
refused_in() {
  local description="$1" out rc=0 reason
  out="$(docker exec "${@:3}" "$run-exec" bash /etc/s6-overlay/s6-rc.d/init-mt-access/run 2>&1)" || rc=$?
  reason="$(grep -F '[mt-access] REFUSED:' <<< "$out" || true)"
  if [[ "$rc" == 1 ]] && grep -qF -- "$2" <<< "$reason"; then
    pass "$description"
  else
    fail "$description: exit $rc, reason '${reason:-none}'"
  fi
}

# What could take a connection in a network namespace: TCP sockets in LISTEN, UDP sockets without
# a peer, and every bound abstract Unix socket (an @ name, which host networking would share with
# the host): listening streams, but also datagram sockets, which take messages without listening.
# A name is listed once: the sockets a listener accepts carry its name. A stream socket that's
# connected without listening is left out, as that's the client's end: one shows up once Wine's
# services run, bound to a name nobody can connect to. The headless image has no ss, so it's read
# from /proc. The script runs in the container's shell, so it's single-quoted here.
# shellcheck disable=SC2016
listen_script='
  for f in tcp tcp6; do awk -v f="$f" "NR > 1 && \$4 == \"0A\" { print f, \$2 }" /proc/net/$f; done
  for f in udp udp6; do awk -v f="$f" "NR > 1 && \$3 ~ /^0+:0000$/ { print f, \$2 }" /proc/net/$f; done
  awk "NR > 1 && \$8 ~ /^@/ && (\$4 == \"00010000\" || \$5 != \"0001\" || \$6 == \"01\") { print \"unix\", \$8 }" /proc/net/unix'

# listeners <name>: the container's listeners, without Docker's DNS (127.0.0.11).
listeners() {
  local found
  # A failed docker exec would otherwise read as "nothing listens".
  found="$(docker exec "$run-$1" sh -c "$listen_script")" || {
    echo "docker exec failed"
    return
  }
  { grep -v -E '^(tcp|udp)6? 0B00007F:' <<< "$found" || true; } | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# host_listeners: the listeners in the namespace host-network containers share: the host's own
# on Linux, the VM's on Docker Desktop.
host_listeners() {
  local found
  found="$(docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges:true \
    --entrypoint sh "$image" -c "$listen_script")" || return 1
  sort -u <<< "$found"
}

# warned_in <description> <text> <container> [docker exec options]: runs init-mt-access in that
# long-lived container; expects exit 0 and a WARNING line with <text>. With a leading "!" on
# <text>, expects no such line.
warned_in() {
  local description="$1" text="$2" out rc=0 want=yes found=no
  if [[ "$text" == '!'* ]]; then
    text="${text#!}" want=no
  fi
  out="$(docker exec "${@:4}" "$run-$3" bash /etc/s6-overlay/s6-rc.d/init-mt-access/run 2>&1)" || rc=$?
  if grep -F '[mt-access] WARNING:' <<< "$out" | grep -qF -- "$text"; then
    found=yes
  fi
  if [[ "$rc" == 0 && "$found" == "$want" ]]; then
    pass "$description"
  else
    fail "$description: exit $rc, output: $out"
  fi
}

# wine_up <name>: starts a Wine program, which starts the same services MetaTrader runs with
# (services.exe, rpcss.exe, explorer.exe), and waits up to a minute for them.
wine_up() {
  local _
  docker exec -d -u abc "$run-$1" wine notepad
  for _ in $(seq 1 60); do
    if docker exec "$run-$1" pgrep -f 'rpcss\.exe' > /dev/null; then
      echo yes
      return
    fi
    sleep 1
  done
  echo no
}

docker network create --internal "$net" > /dev/null

echo "H1: start and summary"
start main -e FILE__PASSWORD=/run/secrets/password -v "$tmp/password:/run/secrets/password:ro" \
  -e TRUSTED_PROXIES=10.8.0.0/24 -e SELKIES_FILE_TRANSFERS=true
if until_logged main '[mt-access] Headless: no desktop, and nothing listens.' 60; then
  pass "H1: summary says nothing listens"
else
  fail "H1: no summary line"
  docker logs "$run-main" 2>&1 | tail -n 20 | sed 's/^/    /'
fi
check "H1: health check summary" yes \
  "$(logged main '[mt-access] Health check: MetaTrader.' && echo yes || echo no)"
check "H1: no nginx, Selkies or PulseAudio in the image" "end" \
  "$(docker exec "$run-main" sh -c 'command -v nginx selkies pulseaudio; echo end')"

# The name is split in the script so that pgrep -f doesn't match the shell running it.
check "H1: no svc-edge-oom service or process (WebView2 is never installed here)" none \
  "$(docker exec "$run-main" sh -c '
    name=svc-edge-; name="${name}oom"
    if [ -e "/etc/s6-overlay/s6-rc.d/$name" ] || [ -e "/run/service/$name" ] || pgrep -f "$name" > /dev/null; then
      echo found
    else
      echo none
    fi')"

echo "H2: settings for the desktop"
check "H2: password warning" yes \
  "$(logged main 'a password is set (FILE__PASSWORD or PASSWORD), but the headless image has no desktop' && echo yes || echo no)"
check "H2: password not in the environment folder" no \
  "$(docker exec "$run-main" test -e /run/s6/container_environment/PASSWORD && echo yes || echo no)"
check "H2: other desktop settings named" yes \
  "$(logged main 'desktop settings, which do nothing on the headless image: SELKIES_FILE_TRANSFERS TRUSTED_PROXIES.' && echo yes || echo no)"

echo "H3: nothing listens, with Wine running"
# Without internet the MetaTrader download fails once Wine has made its prefix. Wine's services
# are then what could listen here.
if until_logged main 'the MetaTrader download failed' 300; then
  pass "H3: Wine made its prefix and tried the download"
else
  fail "H3: no download attempt within 5 minutes"
fi
check "H3: Wine's services run" yes "$(wine_up main)"
check "H3: X display (svc-xvfb) runs" yes \
  "$(docker exec "$run-main" pgrep -x Xvfb > /dev/null && echo yes || echo no)"
check "H3: nothing listens (TCP, UDP or abstract Unix sockets)" "" "$(listeners main)"
docker exec -u abc "$run-main" wineserver -k > /dev/null 2>&1 || true

echo "H4: health check without MetaTrader"
check "H4: unhealthy, MetaTrader isn't running" "MetaTrader isn't running" \
  "$(docker exec "$run-main" /opt/mt/healthcheck.sh || true)"

echo "H5: refusals"
docker run -d --name "$run-exec" --network "$net" "${hardening[@]}" --entrypoint sleep "$image" infinity > /dev/null
# no-new-privileges can't be turned off inside a container, so its warning needs one without it.
docker run -d --name "$run-exec-nnp" --network "$net" "${hardening[@]/no-new-privileges:true/no-new-privileges:false}" \
  --entrypoint sleep "$image" infinity > /dev/null
refused "H5: the Docker socket mounted" "Docker socket is mounted" -v "$tmp/docker.sock:/var/run/docker.sock:ro"
refused "H5: SYS_ADMIN (privileged)" "CAP_SYS_ADMIN" --cap-add SYS_ADMIN
refused "H5: MT_AI_AGENTS=true (its servers would listen)" "MT_AI_AGENTS=true. MetaTrader's AI-agent servers would listen" \
  -e MT_AI_AGENTS=true
refused_in "H5: MT_HEALTH typo" "MT_HEALTH must be" -e MT_HEALTH=trade
refused_in "H5: MT_LOG_DELETE_DAYS before compression" "MT_LOG_DELETE_DAYS must be more" \
  -e MT_LOG_COMPRESS_DAYS=30 -e MT_LOG_DELETE_DAYS=7
warned_in "H5: no-new-privileges on: no warning" '!no-new-privileges is off' exec
warned_in "H5: no-new-privileges off is warned about" \
  "no-new-privileges is off. It keeps MetaTrader and its EAs from gaining privileges through setuid programs." exec-nnp
docker exec "$run-exec" chmod 700 /config
warned_in "H5: /config with mode 700 isn't open to other users: no warning" '!/config is open to other users' exec
docker exec "$run-exec" chmod 755 /config
warned_in "H5: /config with mode 755 is open to other users: warned about" \
  "/config is open to other users on the host (mode 755)" exec
# The listener check's own check: a datagram socket and a listening stream socket on abstract
# names, and a client connected to the second. The check lists the first two, the stream's once,
# and not the client's end.
docker exec -i "$run-exec" sh -c 'cat > /tmp/stray-sockets.py' << 'PY'
import signal, socket
datagram = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
datagram.bind("\0stray-datagram")
listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
listener.bind("\0stray-stream")
listener.listen()
client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.connect("\0stray-stream")
signal.pause()
PY
docker exec -d "$run-exec" python3 -I /tmp/stray-sockets.py
found=
for _ in $(seq 1 50); do
  found="$(listeners exec)"
  [[ "$found" == *stray-stream* ]] && break
  sleep 0.2
done
check "H5: a stray datagram socket and a stray stream listener on abstract names are found, each once" \
  "unix @stray-datagram unix @stray-stream" "$found"
docker rm -f -v "$run-exec" "$run-exec-nnp" > /dev/null

if [[ "$host_test" == yes ]]; then
  echo "H6: host networking adds no listener to this machine"
  # The proxy on 127.0.0.1:9 (discard) refuses, so the MetaTrader download fails at once instead
  # of reaching the internet, and Wine's services start as in H3.
  before="$(host_listeners)"
  docker run -d --name "$run-host" --network host "${hardening[@]}" \
    -e https_proxy=http://127.0.0.1:9 "$image" > /dev/null
  check "H6: summary" yes \
    "$(until_logged host 'Host networking: yes.' 60 && echo yes || echo no)"
  check "H6: the log warns about host networking" yes \
    "$(logged host 'host networking: nothing listens, but MetaTrader and EAs can reach' && echo yes || echo no)"
  if until_logged host 'the MetaTrader download failed' 300; then
    check "H6: Wine's services run" yes "$(wine_up host)"
    after="$(host_listeners)"
    check "H6: no new listener on this machine (TCP, UDP or abstract Unix sockets)" "" \
      "$(comm -13 <(echo "$before") <(echo "$after") | tr '\n' ' ' | sed 's/ $//')"
  else
    fail "H6: no download attempt within 5 minutes"
  fi
  docker rm -f -v "$run-host" > /dev/null
fi

echo
echo "$passes passed, $failures failed"
((failures == 0))
