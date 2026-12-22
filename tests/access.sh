#!/usr/bin/env bash
# Integration tests for access control, TLS, origins, and signature verification.
# Runs container instances on an isolated internal network without internet access.
#
# Usage: tests/access.sh [--host] [image]
#   --host  Includes host-networking tests (binds 127.0.0.1:3911)
#   image   Container image to test (default: metatrader-docker:dev)
set -euo pipefail

host_test=no
if [[ "${1:-}" == --host ]]; then
  host_test=yes
  shift
fi
image="${1:-metatrader-docker:dev}"

run="mt-access-$$"
net="$run-net"
tmp="$(mktemp -d)"
user=trader
password='access-test-password-1'
key='dGhlIHNhbXBsZSBub25jZQ=='
passes=0
failures=0

# Every 'docker rm' here takes -v: the base image declares /config a volume, so each container
# gets an anonymous one, which would otherwise stay behind on the machine (a few GB per run).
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
# check_true <description> <command...>
check_true() {
  local description="$1"
  shift
  if "$@" > /dev/null 2>&1; then
    pass "$description"
  else
    fail "$description"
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
# Test password file with trailing newline.
printf '%s\n' "$password" > "$tmp/password"
printf '%s' 'only8chr' > "$tmp/short"
printf '%s' 'securepassword' > "$tmp/placeholder"
: > "$tmp/docker.sock"
with_password=(-v "$tmp/password:/run/secrets/password:ro" -e FILE__PASSWORD=/run/secrets/password)
# Custom certificate and mismatched key for validation testing.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=mt-access-test \
  -keyout "$tmp/tls.key" -out "$tmp/tls.crt" 2> /dev/null
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:prime256v1 -out "$tmp/other.key" 2> /dev/null
own_cert=(-v "$tmp/tls.crt:/config/ssl/cert.pem:ro" -v "$tmp/tls.key:/config/ssl/cert.key:ro")
# Seccomp profile simulating Docker 29.4.2 socketcall refusal (ENOSYS 38).
cat > "$tmp/no-socketcall.json" << 'EOF'
{"defaultAction": "SCMP_ACT_ALLOW",
 "architectures": ["SCMP_ARCH_X86_64", "SCMP_ARCH_X86", "SCMP_ARCH_X32"],
 "syscalls": [{"names": ["socketcall"], "action": "SCMP_ACT_ERRNO", "errnoRet": 38}]}
EOF

# start <network> <name> [docker run options...]
start() {
  local network="$1" name="$run-$2"
  shift 2
  docker run -d --name "$name" --network "$network" "${hardening[@]}" "$@" "$image" > /dev/null
}

# health <name> [path]: queries container healthcheck socket (defaults to /healthz).
health() {
  docker exec "$run-$1" curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    --unix-socket /run/mt/health.sock "http://localhost${2:-/healthz}" 2> /dev/null || true
}

# until_health <name> <status>: waits up to 60s for target health status.
until_health() {
  local _
  for _ in $(seq 1 60); do
    [[ "$(health "$1")" == "$2" ]] && return 0
    sleep 1
  done
  return 1
}

# ready <name>: waits up to 90s for healthy status (HTTP 200).
ready() {
  local name="$run-$1" _
  for _ in $(seq 1 90); do
    if [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2> /dev/null)" != true ]]; then
      fail "$1 stopped: $(docker logs "$name" 2>&1 | grep 'mt-access' | tr '\n' ' ')"
      return 1
    fi
    if [[ "$(health "$1")" == 200 ]]; then
      return 0
    fi
    sleep 1
  done
  fail "$1 wasn't ready after 90 s"
  return 1
}

# refused <description> <reason> [docker run options...]: launches container expected to halt on validation.
# A full boot, for refusals the container itself decides (a mount, a capability, the end-to-end
# halt); refusals that only read environment variables go through refused_in.
refusals=()
refused() {
  local name="$run-refused-$((${#refusals[@]} / 3))"
  docker run -d --name "$name" --network "$net" "${hardening[@]}" "${@:3}" "$image" > /dev/null
  refusals+=("$name" "$1" "$2")
}

# refusals_checked: asserts that all expected refusal containers halted with logged reason within 60s.
refusals_checked() {
  local i name description text state reason
  for ((i = 0; i < ${#refusals[@]}; i += 3)); do
    name="${refusals[i]}" description="${refusals[i + 1]}" text="${refusals[i + 2]}"
    timeout 60 docker wait "$name" > /dev/null 2>&1 || true
    state="$(docker inspect -f '{{.State.Status}}' "$name")"
    reason="$(docker logs "$name" 2>&1 | grep -F '[mt-access] REFUSED:' || true)"
    if [[ "$state" == exited ]] && grep -qF -- "$text" <<< "$reason"; then
      pass "$description"
    else
      fail "$description: state '$state', reason '${reason:-none}'"
    fi
    docker rm -f -v "$name" > /dev/null 2>&1 || true
  done
  refusals=()
}

# access_in [--password <file> | --no-password] [-e VAR=value...]: runs init-mt-access in the
# long-lived $run-exec container with that environment, setting access_out and access_rc. It
# stands in for a boot: init-mt-access only reads its environment here. Linuxserver's FILE__
# step is what puts the password file's content in the environment folder, so that's done by
# hand first (--no-password: it found no file). FILE__PASSWORD defaults to the secret's path
# (only its being set is read); a later -e overrides it. access_target names another container
# (one of the same image) to run it in.
access_target=
access_in() {
  local pw_file="$tmp/password" write_pw=yes
  case "${1:-}" in
    --password)
      pw_file="$2"
      shift 2
      ;;
    --no-password)
      pw_file=/dev/null write_pw=no
      shift
      ;;
  esac
  access_rc=0
  access_out="$(docker exec -i -e FILE__PASSWORD=/run/secrets/password "$@" "${access_target:-$run-exec}" sh -c '
    env_dir=/run/s6/container_environment
    rm -rf "$env_dir"
    mkdir -p "$env_dir"
    if [ "$1" = yes ]; then cat > "$env_dir/PASSWORD"; fi
    exec bash /etc/s6-overlay/s6-rc.d/init-mt-access/run' _ "$write_pw" < "$pw_file" 2>&1)" || access_rc=$?
}

# refused_in <description> <reason> [access_in options]: expects exit 1 with <reason> in the
# REFUSED line.
refused_in() {
  local description="$1" text="$2" reason
  shift 2
  access_in "$@"
  reason="$(grep -F '[mt-access] REFUSED:' <<< "$access_out" || true)"
  if [[ "$access_rc" == 1 ]] && grep -qF -- "$text" <<< "$reason"; then
    pass "$description"
  else
    fail "$description: exit $access_rc, reason '${reason:-none}'"
  fi
}

# warned_in <description> <text> [access_in options]: expects the settings to be accepted (exit 0)
# and a WARNING line with <text>. With a leading "!" on <text>, expects no such line.
warned_in() {
  local description="$1" text="$2" warnings want=yes found=no
  shift 2
  if [[ "$text" == '!'* ]]; then
    text="${text#!}" want=no
  fi
  access_in "$@"
  warnings="$(grep -F '[mt-access] WARNING:' <<< "$access_out" || true)"
  if grep -qF -- "$text" <<< "$warnings"; then
    found=yes
  fi
  if [[ "$access_rc" == 0 && "$found" == "$want" ]]; then
    pass "$description"
  else
    fail "$description: exit $access_rc, warnings '${warnings:-none}'$([[ "$access_rc" == 0 ]] || printf ', output: %s' "$access_out")"
  fi
}

# code [--from <probe>] <curl options and URL...>: returns HTTP status code (000 if unreachable).
code() {
  local from=probe
  if [[ "$1" == --from ]]; then
    from="$2"
    shift 2
  fi
  docker exec "$run-$from" curl -sk --http1.1 -o /dev/null -w '%{http_code}' --max-time 5 "$@" || true
}

# ws <host:port> <path> <origin> [curl options...]: returns WebSocket handshake HTTP status code.
ws() {
  code -u "$user:$password" --max-time 3 \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
    -H 'Sec-WebSocket-Version: 13' -H "Sec-WebSocket-Key: $key" \
    -H "Origin: $3" "${@:4}" "https://$1$2"
}

# security_headers <curl options and URL...>: asserts presence of all five security headers.
# Framing is restricted to self (required by embedded file panel).
security_headers() {
  local headers
  headers="$(docker exec "$run-probe" curl -sk -D - -o /dev/null --max-time 5 "$@" | tr -d '\r')"
  grep -qx "Content-Security-Policy: frame-ancestors 'self'" <<< "$headers" &&
    grep -qx 'X-Frame-Options: SAMEORIGIN' <<< "$headers" &&
    grep -qx 'X-Content-Type-Options: nosniff' <<< "$headers" &&
    grep -qx 'Referrer-Policy: no-referrer' <<< "$headers" &&
    grep -qx 'Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=()' <<< "$headers"
}

# logged <name> <text>: checks container logs for expected text.
# Reads full log before grepping to prevent SIGPIPE under pipefail.
logged() {
  local logs
  logs="$(docker logs "$run-$1" 2>&1)"
  grep -qF -- "$2" <<< "$logs"
}

# logged_re <name> <extended regex>: the same, as a regular expression.
logged_re() {
  local logs
  logs="$(docker logs "$run-$1" 2>&1)"
  grep -qE -- "$2" <<< "$logs"
}

# until_logged <name> <text>: waits up to 120s for text to appear in container log.
until_logged() {
  local _
  for _ in $(seq 1 120); do
    logged "$1" "$2" && return 0
    sleep 1
  done
  return 1
}

# dump_log <name>: prints run-terminal.log for troubleshooting test failures.
dump_log() {
  echo "  run-terminal.log:"
  docker exec "$run-$1" cat /config/log/mt/run-terminal.log 2>&1 | sed 's/^/    /' || true
}

# listen_script: what could take a connection in a network namespace: TCP sockets in LISTEN, UDP
# sockets without a peer, and every bound abstract Unix socket (an @ name, which host networking
# shares with the host): listening streams, but also datagram sockets, which take messages without
# listening. A name is listed once: the sockets a listener accepts carry its name. A stream socket
# that's connected without listening is left out, as that's the client's end. Read from /proc, so
# it works without ss. It runs in a container's shell, so it's single-quoted here.
# shellcheck disable=SC2016
listen_script='
  for f in tcp tcp6; do awk -v f="$f" "NR > 1 && \$4 == \"0A\" { print f, \$2 }" /proc/net/$f; done
  for f in udp udp6; do awk -v f="$f" "NR > 1 && \$3 ~ /^0+:0000$/ { print f, \$2 }" /proc/net/$f; done
  awk "NR > 1 && \$8 ~ /^@/ && (\$4 == \"00010000\" || \$5 != \"0001\" || \$6 == \"01\") { print \"unix\", \$8 }" /proc/net/unix'

# host_listeners: the listeners in the namespace host-network containers share: the host's own on
# Linux, the VM's on Docker Desktop. Sorted, one per line, as "tcp|tcp6|udp|udp6 <hex ip:port>" or
# "unix @<name>".
host_listeners() {
  local found
  found="$(docker run --rm --network host --cap-drop ALL --security-opt no-new-privileges:true \
    --entrypoint sh "$image" -c "$listen_script")" || return 1
  sort -u <<< "$found"
}

# one_line <lines on stdin>: joins them with spaces.
one_line() {
  tr '\n' ' ' | sed 's/ $//'
}

# listeners <name>: returns listening TCP/UDP sockets (hex IP:port), excluding Docker DNS (127.0.0.11).
listeners() {
  docker exec "$run-$1" sh -c '
    for f in tcp tcp6; do awk "NR > 1 && \$4 == \"0A\" { print \$2 }" /proc/net/$f; done
    for f in udp udp6; do awk "NR > 1 { print \$2 }" /proc/net/$f; done' |
    grep -v '^0B00007F:' | sort -u | tr '\n' ' ' | sed 's/ $//'
}

# abstract_sockets <name>: the bound abstract Unix sockets (an @ name; host networking would share
# them with the host), each name once. Not only listening streams: a datagram socket takes
# messages without listening. A stream socket that's connected without listening is the client's
# end (the sockets a listener accepts carry its name, and it's listed itself).
abstract_sockets() {
  local sockets
  # A failed docker exec would otherwise read as "no sockets".
  sockets="$(docker exec "$run-$1" awk 'NR > 1 && $8 ~ /^@/ && ($4 == "00010000" || $5 != "0001" || $6 == "01") { print $8 }' \
    /proc/net/unix)" || {
    echo "docker exec failed"
    return
  }
  sort -u <<< "$sockets" | tr '\n' ' ' | sed 's/ $//'
}

ip_of() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"$net\").IPAddress}}" "$run-$1"
}

# cert_field <name> <openssl options...>: extracts single certificate field value.
cert_field() {
  docker exec "$run-$1" openssl x509 -in /config/ssl/cert.pem -noout "${@:2}" | tail -n 1 | sed 's/^ *//'
}

# cert_days <name>: returns certificate validity period in days.
cert_days() {
  docker exec "$run-$1" sh -c '
    s=$(date -d "$(openssl x509 -in /config/ssl/cert.pem -noout -startdate | cut -d= -f2)" +%s)
    e=$(date -d "$(openssl x509 -in /config/ssl/cert.pem -noout -enddate | cut -d= -f2)" +%s)
    echo $(((e - s) / 86400))'
}

# selkies_env <name> <regex>: returns matching Selkies process environment variables, sorted.
selkies_env() {
  local pid
  pid="$(docker exec "$run-$1" pgrep -o -f 'selkies --addr')"
  docker exec -u abc "$run-$1" sh -c "tr '\0' '\n' < /proc/$pid/environ | grep -E '$2' | sort | paste -s -d ' '"
}

# trusted <URL> <curl options...>: queries URL using container certificate (/tmp/main.pem) as CA.
trusted() {
  docker exec "$run-probe" curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
    --cacert /tmp/main.pem "${@:2}" "$1" || true
}

# notice_window <name>: inspects notice.py window geometry and state.
# Returns "<count> framed|unframed small|full centred|off centre by <x>,<y>".
# Polls up to 10s for "1 framed small centred" (small: <screen geometry; centred: within 2px).
# Uses xwininfo to avoid double-counting frame offsets.
notice_window() {
  local window _
  for _ in $(seq 1 10); do
    window="$(docker exec "$run-$1" sh -c '
      set -- $(xdotool search --onlyvisible --classname "^mt-notice\$")
      [ $# -gt 0 ] || { echo 0; exit; }
      count=$#
      id=$1
      extents="$(xprop -id "$id" _NET_FRAME_EXTENTS | sed -n "s/.* = //p" | tr -d ,)"
      framed=framed
      [ -n "$extents" ] || { framed=unframed; extents="0 0 0 0"; }
      set -- $(xwininfo -id "$id" | awk "
        /Absolute upper-left X/ { x = \$NF } /Absolute upper-left Y/ { y = \$NF }
        /^ *Width:/ { w = \$NF } /^ *Height:/ { h = \$NF } END { print x, y, w, h }")
      x=$1 y=$2 w=$3 h=$4
      set -- $extents $(xdotool getdisplaygeometry)
      size=small
      if [ $((w + $1 + $2)) -ge "$5" ] || [ $((h + $3 + $4)) -ge "$6" ]; then size=full; fi
      dx=$(((2 * x + w - $1 + $2 - $5) / 2))
      dy=$(((2 * y + h - $3 + $4 - $6) / 2))
      place=centred
      if [ "${dx#-}" -gt 2 ] || [ "${dy#-}" -gt 2 ]; then place="off centre by $dx,$dy"; fi
      echo "$count $framed $size $place"' 2> /dev/null || true)"
    [[ "$window" == "1 framed small centred" ]] && break
    sleep 1
  done
  printf '%s' "$window"
}

# new_process <name> <process> <old pid>: waits up to 60s for <process> to run under another pid.
# A service's script becomes its process only after the script's own steps, so a new pid means
# those steps are done.
new_process() {
  local new _
  # An empty baseline means the process wasn't running before the restart: nothing to compare.
  [[ -n "$3" ]] || return 1
  for _ in $(seq 1 60); do
    new="$(docker exec "$run-$1" pgrep -ox "$2" || true)"
    [[ -n "$new" && "$new" != "$3" ]] && return 0
    sleep 1
  done
  return 1
}

mt_logs='/config/.wine/drive_c/Program Files/MetaTrader 5/logs'
# A process named as Wine names MetaTrader's: the health check then goes past its first step.
fake_mt='exec -a "C:\\Program Files\\MetaTrader 5\\terminal64.exe" sleep 900'

# journal <name> <minutes ago> <source> <message> [<end>] [<days ahead>]: appends a line to the
# day's journal as MetaTrader writes it (UTF-16LE, CRLF, a BOM first), as the desktop user.
journal() {
  docker exec -u abc "$run-$1" bash -c '
    file="$1/$(date -d "+$6 day" +%Y%m%d).log"
    mkdir -p "$1"
    [[ -s "$file" ]] || printf "\377\376" > "$file"
    printf "QQ\t0\t%s.000\t%s\t%s%s" "$(date -d "-$2 min" +%H:%M:%S)" "$3" "$4" "$5" |
      iconv -f UTF-8 -t UTF-16LE >> "$file"' _ "$mt_logs" "$2" "$3" "$4" "${5-$'\r\n'}" "${6:-0}"
}

# common_ini <name> <0|1|none>: writes Config/common.ini's Algo Trading switch, in UTF-16 as
# MetaTrader does; none writes it as a new installation has it, without the switch.
common_ini() {
  docker exec -u abc "$run-$1" bash -c '
    mkdir -p "$1/Config"
    if [[ "$2" == none ]]; then text="[Common]\r\n"; else text="[Experts]\r\nEnabled=$2\r\n"; fi
    { printf "\377\376"; printf "$text" | iconv -f UTF-8 -t UTF-16LE; } > "$1/Config/common.ini"' \
    _ "${mt_logs%/logs}" "$2"
}

# trading <name> <level>: runs the trading status's health check; prints "<exit code> <line>".
health_lines=()
trading() {
  local rc=0 out
  out="$(docker exec -u abc "$run-$1" /usr/bin/python3 -I /opt/mt/status.py --health "$2" 2>&1)" || rc=$?
  health_lines+=("$out")
  printf '%s %s' "$rc" "$out"
}

# healthcheck <name>: runs the container's health check; prints "<exit code> <line>".
healthcheck() {
  local rc=0 out
  out="$(docker exec "$run-$1" /opt/mt/healthcheck.sh 2>&1)" || rc=$?
  health_lines+=("$out")
  printf '%s %s' "$rc" "$out"
}

echo "Image: $image"
docker network create --internal "$net" > /dev/null
for probe in probe probe2; do
  docker run -d --name "$run-$probe" --network "$net" --memory 256m \
    --cap-drop ALL --security-opt no-new-privileges:true \
    --entrypoint sleep "$image" infinity > /dev/null
done

echo "T1, T10, T22, T23: settings that must stop the container"
# Full boots, in parallel: where the container is the input (no password, so s6 halts it end to
# end; a mount; a capability). The settings after them only matter to init-mt-access, which runs
# in one long-lived container (an own certificate and key, so it gets past their checks), which
# the installers' signature check and the runtime paths that follow use too: www.microsoft.com is
# its own loopback, where the test's CRL server answers. A second one runs without
# no-new-privileges, which can't be turned off inside a container.
docker run -d --name "$run-exec" --network "$net" "${hardening[@]}" "${own_cert[@]}" \
  --add-host www.microsoft.com:127.0.0.1 --entrypoint sleep "$image" infinity > /dev/null
docker run -d --name "$run-exec-nnp" --network "$net" "${hardening[@]/no-new-privileges:true/no-new-privileges:false}" \
  "${own_cert[@]}" --entrypoint sleep "$image" infinity > /dev/null
refused "T1: no password" "no password"
refused "T10: the Docker socket mounted" "Docker socket is mounted" "${with_password[@]}" -v "$tmp/docker.sock:/var/run/docker.sock:ro"
refused "T10: SYS_ADMIN (privileged)" "CAP_SYS_ADMIN" "${with_password[@]}" --cap-add SYS_ADMIN
refused "T10: a certificate and a key that don't belong together" "don't belong together" "${with_password[@]}" \
  -v "$tmp/tls.crt:/config/ssl/cert.pem:ro" -v "$tmp/other.key:/config/ssl/cert.key:ro"
refused "T10: a certificate without its key" "cert.pem and cert.key must both be there" "${with_password[@]}" \
  -v "$tmp/tls.crt:/config/ssl/cert.pem:ro"
refused_in "T1: 8 characters" "shorter than 12 characters" --password "$tmp/short"
refused_in "T1: unreadable password file" "can't be read" --no-password -e FILE__PASSWORD=/run/secrets/missing
refused_in "T1: placeholder" "well-known placeholder" --password "$tmp/placeholder"
refused_in "T10: SELKIES_ALLOWED_ORIGINS=*" "includes '*'" -e 'SELKIES_ALLOWED_ORIGINS=*'
refused_in "T10: TRUSTED_PROXIES=0.0.0.0/0" "covers every address" -e TRUSTED_PROXIES=0.0.0.0/0
refused_in "T10: TRUSTED_PROXIES=::/0" "covers every address" -e TRUSTED_PROXIES=::/0
refused_in "T10: TRUSTED_PROXIES that isn't an address" "isn't an IP address" -e TRUSTED_PROXIES=proxy.example
refused_in "T10: DEV_MODE" "DEV_MODE is set" -e DEV_MODE=1
refused_in "T10: PIXELFLUX_WAYLAND=true" "PIXELFLUX_WAYLAND=true" -e PIXELFLUX_WAYLAND=true
refused_in "T10: SELKIES_MODE=webrtc" "WebRTC streaming" -e SELKIES_MODE=webrtc
refused_in "T10: SELKIES_ENABLE_DUAL_MODE=true" "WebRTC streaming" -e SELKIES_ENABLE_DUAL_MODE=true
refused_in "T10: SELKIES_COMPUTER_USE_BIND" "SELKIES_COMPUTER_USE_BIND" -e SELKIES_COMPUTER_USE_BIND=8090
refused_in "T10: another SELKIES_UNIX_SOCKET" "SELKIES_UNIX_SOCKET must stay" -e SELKIES_UNIX_SOCKET=/tmp/other.sock
refused_in "T10: SELKIES_ENABLE_BASIC_AUTH=true" "SELKIES_ENABLE_BASIC_AUTH=true" -e SELKIES_ENABLE_BASIC_AUTH=true
refused_in "T10: LISTEN_ADDRESS that isn't an address" "LISTEN_ADDRESS must be one IP address" -e LISTEN_ADDRESS=all
refused_in "T10: SUBFOLDER without slashes" "SUBFOLDER must start and end with '/'" -e SUBFOLDER=mt
refused_in "T10: SELKIES_FILE_TRANSFERS=off" "SELKIES_FILE_TRANSFERS must be" -e SELKIES_FILE_TRANSFERS=off
refused_in "T10: SELKIES_FILE_TRANSFERS=none|locked" "SELKIES_FILE_TRANSFERS must be" -e 'SELKIES_FILE_TRANSFERS=none|locked'
refused_in "T10: SELKIES_CLIPBOARD_ENABLED=off" "SELKIES_CLIPBOARD_ENABLED must be" -e SELKIES_CLIPBOARD_ENABLED=off
refused_in "T22: MT_HEALTH=bogus" "MT_HEALTH must be running, connected or trading" -e MT_HEALTH=bogus
refused_in "T23: MT_LOG_COMPRESS_DAYS=0" "MT_LOG_COMPRESS_DAYS must be a whole number of days" -e MT_LOG_COMPRESS_DAYS=0
refused_in "T23: MT_LOG_DELETE_DAYS=forever" "MT_LOG_DELETE_DAYS must be a whole number of days" -e MT_LOG_DELETE_DAYS=forever
refused_in "T23: MT_LOG_DELETE_DAYS=4000" "MT_LOG_DELETE_DAYS must be a whole number of days" -e MT_LOG_DELETE_DAYS=4000
refused_in "T23: deletion no later than compression" "MT_LOG_DELETE_DAYS must be more than MT_LOG_COMPRESS_DAYS" \
  -e MT_LOG_COMPRESS_DAYS=30 -e MT_LOG_DELETE_DAYS=30
refusals_checked
echo "Warnings for settings the container accepts (T3, T13)"
# The warnings: what the container accepts but names. Runs end to end, so they come after the refusals.
warned_in "T3: no warning for the default desktop settings" '!SELKIES_'
warned_in "T3: HARDEN_DESKTOP=false" "HARDEN_DESKTOP is off" -e HARDEN_DESKTOP=false
warned_in "T3: SELKIES_COMMAND_ENABLED=true" "SELKIES_COMMAND_ENABLED=true" -e SELKIES_COMMAND_ENABLED=true
warned_in "T3: SELKIES_MICROPHONE_ENABLED=true" "SELKIES_MICROPHONE_ENABLED=true" -e SELKIES_MICROPHONE_ENABLED=true
warned_in "T3: SELKIES_WEBCAM_ENABLED=true|locked" "SELKIES_WEBCAM_ENABLED=true" -e 'SELKIES_WEBCAM_ENABLED=true|locked'
# "!SELKIES_" fails on a warning that names either setting.
warned_in "T3: the image's own microphone and webcam settings (false|locked) aren't warned about" '!SELKIES_' \
  -e 'SELKIES_MICROPHONE_ENABLED=false|locked' -e 'SELKIES_WEBCAM_ENABLED=false|locked'
warned_in "T3: DOCKER_MODS says the mods already ran" "mods already ran as root at this start" -e DOCKER_MODS=example/mod
warned_in "T13: no-new-privileges on: no warning" '!no-new-privileges is off'
access_target="$run-exec-nnp" warned_in "T13: no-new-privileges off is warned about" \
  "no-new-privileges is off. It's what keeps a desktop session from becoming root."
# /config holds saved broker logins: any permission for others on it is warned about, even to enter.
for mode in 700 750; do
  docker exec "$run-exec" chmod "$mode" /config
  warned_in "T14: /config with mode $mode isn't open to other users: no warning" '!/config is open to other users'
done
for mode in 701 755; do
  docker exec "$run-exec" chmod "$mode" /config
  warned_in "T14: /config with mode $mode is open to other users: warned about" \
    "/config is open to other users on the host (mode $mode)"
done

echo "The installers' signature check"
# An unsigned file must be refused before any network download.
rc=0
out="$(docker exec "$run-probe" /opt/mt/verify-signature.sh python /etc/hostname 2>&1)" || rc=$?
check "Signature check: an unsigned file is refused as Python's installer" 1 "$rc"
check_true "Signature check: ...because it isn't signed through Microsoft's ID Verified code signing" grep -qF \
  "REFUSED: hostname has no signature through Microsoft's ID Verified code signing" <<< "$out"
rc=0
docker exec "$run-probe" /opt/mt/verify-signature.sh pip /etc/hostname > /dev/null 2>&1 || rc=$?
check "Signature check: an unknown kind is a usage error" 2 "$rc"
# Signer organisation is validated from certificate Subject organizationName, not CN text.
# A test CA signs a binary as MetaQuotes Ltd and as Spoof Ltd (with CN containing MetaQuotes).
# Works offline as test certificates omit CRL distribution points, and a TSA on the container's
# loopback (signed by the test CA) timestamps the signatures: real installers all carry one, and
# the check refuses a signature without.
out="$(docker run --rm --network none --memory 256m --cap-drop ALL --security-opt no-new-privileges:true \
  --entrypoint bash "$image" -c '
    set -euo pipefail
    cd "$(mktemp -d)"
    exe=/opt/wine-staging/lib/wine/x86_64-windows/hostname.exe
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=mt-access test CA" \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
      -keyout ca.key -out ca.pem 2> /dev/null
    cat ca.pem >> /etc/ssl/certs/ca-certificates.crt
    printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=codeSigning\n" > leaf.ext
    printf "basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,timeStamping\n" > tsa.ext
    openssl req -newkey rsa:2048 -nodes -subj "/CN=mt-access test TSA" -keyout tsa.key -out tsa.csr 2> /dev/null
    openssl x509 -req -in tsa.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 \
      -extfile tsa.ext -out tsa.pem 2> /dev/null
    echo 01 > tsa.serial
    cat > ts.cnf <<CONF
[tsa]
default_tsa = tsa_config
[tsa_config]
serial = $PWD/tsa.serial
signer_cert = $PWD/tsa.pem
signer_key = $PWD/tsa.key
signer_digest = sha256
certs = $PWD/ca.pem
default_policy = 1.2.3.4
digests = sha256, sha384, sha512
CONF
    cat > tsa.py <<PY
import http.server, subprocess
class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open("q.tsq", "wb") as f:
            f.write(self.rfile.read(int(self.headers["Content-Length"])))
        subprocess.run(["openssl", "ts", "-reply", "-config", "ts.cnf", "-section", "tsa_config",
                        "-queryfile", "q.tsq", "-out", "r.tsr"], capture_output=True)
        with open("r.tsr", "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/timestamp-reply")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", 8318), Handler).serve_forever()
PY
    python3 -I tsa.py &
    tsa_up=no
    for _ in $(seq 100); do
      if (exec 3<> /dev/tcp/127.0.0.1/8318) 2> /dev/null; then tsa_up=yes; break; fi
      sleep 0.1
    done
    [[ "$tsa_up" == yes ]] || { echo "the test timestamp server didn'"'"'t answer within 10 s" >&2; exit 1; }
    for signer in "real:/O=MetaQuotes Ltd/CN=MetaQuotes Ltd" "spoofed:/O=Spoof Ltd/CN=Spoof\/O=MetaQuotes Ltd" "untimed:/O=MetaQuotes Ltd/CN=MetaQuotes Ltd"; do
      name="${signer%%:*}"
      openssl req -newkey rsa:2048 -nodes -subj "${signer#*:}" -keyout "$name.key" -out "$name.csr" 2> /dev/null
      openssl x509 -req -in "$name.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 \
        -extfile leaf.ext -out "$name.pem" 2> /dev/null
      ts=(-ts http://127.0.0.1:8318)
      [[ "$name" == untimed ]] && ts=()
      osslsigncode sign -certs "$name.pem" -key "$name.key" -h sha256 "${ts[@]}" -in "$exe" -out "$name.exe" > /dev/null 2>&1
      rc=0
      /opt/mt/verify-signature.sh metaquotes "$name.exe" || rc=$?
      echo "$name exit $rc"
    done' 2>&1)" || true
check_true "Signature check: a test CA's MetaQuotes Ltd passes, offline" grep -qx "real exit 0" <<< "$out"
check_true "Signature check: \"Spoof/O=MetaQuotes Ltd\" as the common name is refused" grep -qx "spoofed exit 1" <<< "$out"
check_true "Signature check: ...because the signer's organisation is Spoof Ltd" grep -qF \
  "REFUSED: spoofed.exe has a valid signature, but not from MetaQuotes Ltd" <<< "$out"
check_true "Signature check: a valid signature without a timestamp is refused" grep -qx "untimed exit 1" <<< "$out"
check_true "Signature check: ...because it has no trusted timestamp" grep -qF \
  "REFUSED: untimed.exe has a valid signature, but no trusted timestamp." <<< "$out"

echo "WebView2's and Python's signature checks (T1)"
# verify-signature.sh runs as it is, in $run-exec, against a test PKI shaped like Microsoft's: the
# pinned roots in /opt/mt/certs are replaced there with the test roots, and www.microsoft.com is
# the container's own loopback, where a CRL server answers under /pkiops/crl/. Python's signer
# carries the address of its issuer's CRL, as the real one does. A time-stamp authority for each
# root signs a copy of a Wine program as each signer.
cat > "$tmp/pki.sh" << 'PKI'
set -euo pipefail
exe=/opt/wine-staging/lib/wine/x86_64-windows/hostname.exe
mkdir -p /pki /srv/pkiops/crl && cd /pki
cdp='http://www.microsoft.com/pkiops/crl/Microsoft%20ID%20Verified%20CS%20AOC%20CA%2001.crl'
# ca <name> <common name> [<parent>]: a CA, the root when it has no parent, with a CRL database.
ca() {
  local name="$1" parent="${3:-}"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$name.key" -out "$name.csr" 2> /dev/null
  mkdir "$name.db"
  : > "$name.db/index"
  echo 01 > "$name.db/crlnumber"
  cat > "$name.cnf" << CONF
[ca]
default_ca = c
[c]
database = $PWD/$name.db/index
crlnumber = $PWD/$name.db/crlnumber
certificate = $PWD/$name.pem
private_key = $PWD/$name.key
default_md = sha256
default_crl_days = 1
[ext]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign,cRLSign
CONF
  if [[ -z "$parent" ]]; then
    openssl x509 -req -in "$name.csr" -signkey "$name.key" -days 2 -extfile "$name.cnf" -extensions ext -out "$name.pem" 2> /dev/null
    cp "$name.pem" "$name.chain.pem"
  else
    openssl x509 -req -in "$name.csr" -CA "$parent.pem" -CAkey "$parent.key" -CAcreateserial -days 2 \
      -extfile "$name.cnf" -extensions ext -out "$name.pem" 2> /dev/null
    cat "$name.pem" "$parent.chain.pem" > "$name.chain.pem"
  fi
}
# leaf <name> <issuer> <subject> <extended key usage> [<extension>...]: a certificate. Every
# certificate also has <name>.chain.pem: itself, then its CAs up to the root, as a signature carries them.
leaf() {
  local name="$1" issuer="$2" subject="$3" ext="$4"
  shift 4
  openssl req -newkey rsa:2048 -nodes -subj "$subject" -keyout "$name.key" -out "$name.csr" 2> /dev/null
  printf '%s\n' basicConstraints=CA:FALSE keyUsage=critical,digitalSignature "extendedKeyUsage=$ext" "$@" > "$name.ext"
  openssl x509 -req -in "$name.csr" -CA "$issuer.pem" -CAkey "$issuer.key" -CAcreateserial -days 2 \
    -extfile "$name.ext" -out "$name.pem" 2> /dev/null
  cat "$name.pem" "$issuer.chain.pem" > "$name.chain.pem"
}
# revoke <issuer> <leaf>: lists the leaf in the issuer's CRL, as revoked an hour before it signed.
revoke() {
  printf 'R\t%s\t%s,keyCompromise\t%s\tunknown\t/CN=%s\n' "$(date -u -d '+1 day' +%y%m%d%H%M%SZ)" \
    "$(date -u -d '-1 hour' +%y%m%d%H%M%SZ)" "$(openssl x509 -in "$2.pem" -noout -serial | cut -d= -f2)" "$2" \
    >> "$1.db/index"
}
# crl <issuer> <file name>: serves the issuer's CRL (DER) under the name Microsoft's host does.
crl() {
  openssl ca -config "$1.cnf" -gencrl -out "$1.crl.pem" 2> /dev/null
  openssl crl -in "$1.crl.pem" -outform DER -out "/srv/pkiops/crl/$2"
}
signer="/O=Microsoft Corporation/CN=Microsoft Corporation"
python="/O=Python Software Foundation/CN=Python Software Foundation"

# Microsoft's WebView2 chain: root, code signing CA and time-stamp CA, as the real one has.
ca msroot "Test Microsoft Root"
ca mscs "Test Microsoft Code Signing PCA" msroot
ca msts "Test Microsoft Time-Stamp PCA" msroot
leaf mstsa msts "/CN=Test Microsoft TSA" critical,timeStamping
for name in valid revoked; do leaf "ms-$name" mscs "$signer" codeSigning; done
leaf ms-spoof mscs "/O=Spoof Ltd/CN=Spoof\/O=Microsoft Corporation" codeSigning
# Python's: the ID Verified chain, whose signer's CRL address is in the certificate.
ca pyroot "Test Identity Verification Root"
ca pypca "Test ID Verified Code Signing PCA" pyroot
ca pycs "Test ID Verified CS AOC CA 01" pypca
ca pyts "Test Public RSA Timestamping CA" pyroot
leaf pytsa pyts "/CN=Test Python TSA" critical,timeStamping
for name in valid revoked; do leaf "py-$name" pycs "$python" codeSigning "crlDistributionPoints=URI:$cdp"; done
leaf py-spoof pycs "/O=Spoof Ltd/CN=Spoof\/O=Python Software Foundation" codeSigning "crlDistributionPoints=URI:$cdp"
# A signer that says Microsoft Corporation and chains to a CA the roots don't hold.
ca rogue "Test Rogue Root"
leaf ms-rogue rogue "$signer" codeSigning
revoke mscs ms-revoked
revoke pycs py-revoked
crl mscs MicCodSigPCA2011_2011-07-08.crl
cp /srv/pkiops/crl/MicCodSigPCA2011_2011-07-08.crl '/srv/pkiops/crl/Microsoft Code Signing PCA 2024.crl'
crl msts 'Microsoft Time-Stamp PCA 2010(1).crl'
crl pyroot 'Microsoft Identity Verification Root Certificate Authority 2020.crl'
crl pypca 'Microsoft ID Verified Code Signing PCA 2021.crl'
crl pycs 'Microsoft ID Verified CS AOC CA 01.crl'
crl pyts 'Microsoft Public RSA Timestamping CA 2020.crl'
# The pinned roots, replaced for this container.
cp msroot.pem /opt/mt/certs/microsoft-roots.pem
cp pyroot.pem /opt/mt/certs/microsoft-identity-root.pem

# One time-stamp authority for each root, on the container's loopback.
cat > tsa.py << 'PY'
import http.server, subprocess, sys
name, port = sys.argv[1], int(sys.argv[2])
class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open(name + ".tsq", "wb") as f:
            f.write(self.rfile.read(int(self.headers["Content-Length"])))
        subprocess.run(["openssl", "ts", "-reply", "-config", name + ".tsa.cnf", "-section", "t",
                        "-queryfile", name + ".tsq", "-out", name + ".tsr"], capture_output=True)
        with open(name + ".tsr", "rb") as f:
            body = f.read()
        self.send_response(200)
        self.send_header("Content-Type", "application/timestamp-reply")
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args): pass
http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
for name in mstsa pytsa; do
  echo 01 > "$name.serial"
  cat > "$name.tsa.cnf" << CONF
[tsa]
default_tsa = t
[t]
serial = $PWD/$name.serial
signer_cert = $PWD/$name.pem
signer_key = $PWD/$name.key
signer_digest = sha256
certs = $PWD/$name.chain.pem
default_policy = 1.2.3.4
digests = sha256, sha384, sha512
CONF
done
python3 -I tsa.py mstsa 8318 > /dev/null 2>&1 &
python3 -I tsa.py pytsa 8319 > /dev/null 2>&1 &
for port in 8318 8319; do
  tsa_up=no
  for _ in $(seq 100); do
    if (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null; then tsa_up=yes; break; fi
    sleep 0.1
  done
  [[ "$tsa_up" == yes ]] || { echo "the test timestamp server on port $port didn't answer within 10 s" >&2; exit 1; }
done
for name in ms-valid ms-revoked ms-spoof ms-rogue py-valid py-revoked py-spoof; do
  port=8318
  [[ "$name" == py-* ]] && port=8319
  osslsigncode sign -certs "$name.chain.pem" -key "$name.key" -h sha256 -ts "http://127.0.0.1:$port" \
    -in "$exe" -out "$name.exe" > /dev/null 2>&1
done
kill %1 %2
# A signed file with one changed byte in its code.
for kind in ms py; do
  python3 -I -c 'import sys; b = bytearray(open(sys.argv[1], "rb").read()); b[4096] ^= 0xFF; open(sys.argv[2], "wb").write(b)' \
    "$kind-valid.exe" "$kind-tampered.exe"
done
PKI
docker exec -i "$run-exec" bash -s < "$tmp/pki.sh"
docker exec -d "$run-exec" python3 -I -m http.server 80 --bind 127.0.0.1 --directory /srv

# verify_in <kind> <file>: runs verify-signature.sh on /pki/<file>.exe; sets verify_rc and verify_out.
verify_in() {
  verify_rc=0
  verify_out="$(docker exec "$run-exec" /opt/mt/verify-signature.sh "$1" "/pki/$2.exe" 2>&1)" || verify_rc=$?
}
# verify_refused <description> <kind> <file> <reason> [<text in the report>]: expects exit 1 with
# the REFUSED line "<file>.exe <reason>", and, when given, <text in the report> in what
# osslsigncode said (the cases that end before osslsigncode runs have none).
verify_refused() {
  verify_in "$2" "$3"
  if [[ "$verify_rc" == 1 ]] && grep -qF -- "[mt] REFUSED: $3.exe $4" <<< "$verify_out" &&
    { [[ -z "${5:-}" ]] || grep -qF -- "$5" <<< "$verify_out"; }; then
    pass "$1"
  else
    fail "$1: exit $verify_rc, $(grep -F 'REFUSED' <<< "$verify_out" || echo 'no REFUSED line')"
  fi
}
# verify_accepted <description> <kind> <file> <signer>
verify_accepted() {
  verify_in "$2" "$3"
  if [[ "$verify_rc" == 0 ]] && grep -F "[mt] signature ok: signed by " <<< "$verify_out" | grep -qF -- "$4"; then
    pass "$1"
  else
    fail "$1: exit $verify_rc, $(tail -n 1 <<< "$verify_out")"
  fi
}
# Each CRL fetch is retried for 15 s, so the cases that end in one run side by side.
# verify_later <label> <kind> <file>: verify_in in the background; verify_result <label> <description>
# <reason> reads it, after a wait.
verify_later() {
  (
    rc=0
    docker exec "$run-exec" /opt/mt/verify-signature.sh "$2" "/pki/$3.exe" > "$tmp/verify-$1.out" 2>&1 || rc=$?
    echo "$rc" > "$tmp/verify-$1.rc"
  ) &
}
verify_result() {
  if [[ "$(< "$tmp/verify-$1.rc")" == 1 ]] && grep -qF -- "$3" "$tmp/verify-$1.out"; then
    pass "$2"
  else
    fail "$2: exit $(< "$tmp/verify-$1.rc"), $(grep -F 'REFUSED' "$tmp/verify-$1.out" || echo 'no REFUSED line')"
  fi
}

verify_accepted "T1: WebView2's installer from the pinned Microsoft chain passes" microsoft ms-valid "O=Microsoft Corporation"
verify_refused "T1: a signer whose certificate its CA revoked is refused" microsoft ms-revoked \
  "failed its signature check" "Error: certificate revoked"
verify_refused "T1: a signer from another organisation is refused" microsoft ms-spoof \
  "has a valid signature, but not from Microsoft Corporation"
verify_refused "T1: a signer under a CA the pinned roots don't hold is refused, whatever its name" microsoft ms-rogue \
  "failed its signature check" "Error: Certificate not found in local repository: self-signed certificate in certificate chain"
verify_refused "T1: a signed file with one changed byte is refused" microsoft ms-tampered \
  "failed its signature check" "MISMATCH"
verify_refused "T1: Python's installer isn't accepted as WebView2's: its chain isn't in Microsoft's roots" microsoft py-valid \
  "failed its signature check" "Error: Certificate not found in local repository: self-signed certificate in certificate chain"
verify_accepted "T1: Python's installer from the pinned identity chain passes" python py-valid "O=Python Software Foundation"
verify_refused "T1: Python's revoked signer is refused" python py-revoked \
  "failed its signature check" "Error: certificate revoked"
verify_refused "T1: Python's signer from another organisation is refused" python py-spoof \
  "has a valid signature, but not from Python Software Foundation"
verify_refused "T1: Python's installer with one changed byte is refused" python py-tampered \
  "failed its signature check" "MISMATCH"
verify_refused "T1: a signer without an ID Verified CRL address isn't taken as Python's" python ms-valid \
  "has no signature through Microsoft's ID Verified code signing"
# One CRL missing on the server (the time-stamp CA's for WebView2; the one the signer's certificate
# names for Python), then the whole server gone.
docker exec "$run-exec" rm '/srv/pkiops/crl/Microsoft Time-Stamp PCA 2010(1).crl' \
  '/srv/pkiops/crl/Microsoft ID Verified CS AOC CA 01.crl'
verify_later ms-missing microsoft ms-valid
verify_later py-missing python py-valid
wait
verify_result ms-missing "T1: WebView2's installer is refused when a CRL can't be fetched" \
  "can't be checked: Microsoft's revocation lists couldn't be fetched"
verify_result py-missing "T1: Python's installer is refused when the CRL its signer's certificate names can't be fetched" \
  "can't be checked: Microsoft's revocation lists couldn't be fetched"
docker exec "$run-exec" pkill -f 'http.serve[r]'
verify_later ms-down microsoft ms-valid
verify_later py-down python py-valid
wait
verify_result ms-down "T1: WebView2's installer is refused when Microsoft's CRL host is unreachable" \
  "can't be checked: Microsoft's revocation lists couldn't be fetched"
verify_result py-down "T1: Python's installer is refused when Microsoft's CRL host is unreachable" \
  "can't be checked: Microsoft's revocation lists couldn't be fetched"

echo "The steps that follow MetaTrader's install (T3)"
# run-terminal.sh and stop-terminal.sh run here as they do after an install, over a made-up
# installation in /tmp/fakeprefix: the marker files, an empty terminal64.exe, and a user.reg that
# has Edge as Windows 11 already. A stand-in for wine, ahead of the real one in the PATH, records
# what it was asked; for taskkill it ends the made-up MetaTrader the way a close does, with
# MetaTrader rewriting accounts.dat on its way out.
fake_prefix=/tmp/fakeprefix
fake_dir="$fake_prefix/drive_c/Program Files/MetaTrader 5"
docker exec -i "$run-exec" bash -s -- "$fake_prefix" << 'SETUP'
prefix="$1"
dir="$prefix/drive_c/Program Files/MetaTrader 5"
mkdir -p "$dir" /config/log/mt /run/mt /run/s6/container_environment
touch "$prefix/.prefix-ready" "$prefix/.webview2-installed" "$prefix/.mt5-installed" "$dir/terminal64.exe"
printf '[Software\\\\Wine\\\\AppDefaults\\\\msedgewebview2.exe] 1700000000\n"Version"="win11"\n' > "$prefix/user.reg"
cat > /usr/local/bin/wine << 'STUB'
#!/bin/sh
echo "$*" >> "$WINEPREFIX/wine.calls"
case "$1" in
  --version) echo wine-11.0 ;;
  taskkill)
    accounts="$WINEPREFIX/drive_c/Program Files/MetaTrader 5/Config/accounts.dat"
    if [ -f "$accounts" ]; then printf 'closed badly' > "$accounts"; fi
    pkill -f '^C:.*terminal64\.exe' ;;
esac
STUB
chmod 755 /usr/local/bin/wine
chown -R abc: "$prefix" /config/log
SETUP

# terminal_in [docker exec options...]: runs run-terminal.sh as the desktop user, with an empty
# log; sets terminal_rc and terminal_out (its exit code, and what it logged).
terminal_in() {
  terminal_rc=0
  terminal_out="$(docker exec -u abc -e "WINEPREFIX=$fake_prefix" "$@" "$run-exec" bash -c '
    log=/config/log/mt/run-terminal.log
    : > "$log"
    rm -f "$WINEPREFIX/wine.calls"
    rc=0
    /opt/mt/run-terminal.sh || rc=$?
    cat "$log"
    exit "$rc"' 2>&1)" || terminal_rc=$?
}
# assistant_set <text>: Config/assistant.ini as MetaTrader writes it: UTF-16LE, a byte order mark first.
assistant_set() {
  docker exec -u abc "$run-exec" bash -c '
    mkdir -p "${1%/*}"
    { printf "\377\376"; printf "%b" "$2" | iconv -f UTF-8 -t UTF-16LE; } > "$1"' _ "$fake_dir/Config/assistant.ini" "$1"
}
# assistant_text: its lines, as text, joined with | (line endings are checked on their own).
assistant_text() {
  docker exec "$run-exec" bash -c 'iconv -f UTF-16 -t UTF-8 "$1" | tr -d "\r" | paste -s -d "|"' _ "$fake_dir/Config/assistant.ini"
}

terminal_in
check "T3: run-terminal.sh over an installed MetaTrader starts it, with /portable" "0 $fake_dir/terminal64.exe /portable" \
  "$terminal_rc $(docker exec "$run-exec" tail -n 1 "$fake_prefix/wine.calls")"
check "T3: no assistant.ini: written with both AI-agent servers off" \
  "[MCP.MetaEditor]|Enable=0|[MCP.MetaTrader]|Enable=0" "$(assistant_text)"
check_true "T3: ...and the log says so" grep -qF "MetaTrader's AI-agent servers: off" <<< "$terminal_out"
check "T3: ...in UTF-16LE with a byte order mark, and CRLF line endings" "ff fe 4" \
  "$(docker exec "$run-exec" bash -c 'echo "$(od -An -tx1 -N2 "$1" | sed "s/^ *//") $(iconv -f UTF-16 -t UTF-8 "$1" | tr -cd "\r" | wc -c)"' _ "$fake_dir/Config/assistant.ini")"
terminal_in -e MT_AI_AGENTS=true
check "T3: MT_AI_AGENTS=true turns both servers on" "[MCP.MetaEditor]|Enable=1|[MCP.MetaTrader]|Enable=1" "$(assistant_text)"
check_true "T3: ...and the log says so" grep -qF "MetaTrader's AI-agent servers: on (MT_AI_AGENTS=true)" <<< "$terminal_out"
terminal_in -e MT_AI_AGENTS=true
check "T3: the same setting again leaves the file, and the log quiet, and the script exits 0" "[MCP.MetaEditor]|Enable=1|[MCP.MetaTrader]|Enable=1 0 0" \
  "$(assistant_text) $(grep -c 'AI-agent servers' <<< "$terminal_out" || true) $terminal_rc"
terminal_in
check "T3: without MT_AI_AGENTS the servers are turned off again" "[MCP.MetaEditor]|Enable=0|[MCP.MetaTrader]|Enable=0" "$(assistant_text)"
check_true "T3: ...and the log says so" grep -qF "MetaTrader's AI-agent servers: off" <<< "$terminal_out"
# A file as MetaTrader keeps it: spaces around =, other keys, another section with its own Enable,
# a section name in other letters, and one that ends the file without an Enable.
assistant_set '[MCP.MetaTrader]\r\nEnable = 1\r\nPort=22345\r\n[Other]\r\nEnable=7\r\nName=x\r\n[mcp.metaeditor]\r\nPort=22346\r\n'
terminal_in
check "T3: only the servers' Enable lines change; the rest of the file stays" \
  "[MCP.MetaTrader]|Enable=0|Port=22345|[Other]|Enable=7|Name=x|[mcp.metaeditor]|Port=22346|Enable=0" "$(assistant_text)"
docker exec -u abc "$run-exec" bash -c 'printf "\377\376A" > "$1"' _ "$fake_dir/Config/assistant.ini"
terminal_in
check_true "T3: a file that can't be read is replaced, and the log says so" \
  grep -qF "Config/assistant.ini couldn't be read, so it's replaced" <<< "$terminal_out"
check "T3: ...by both servers off" "[MCP.MetaEditor]|Enable=0|[MCP.MetaTrader]|Enable=0" "$(assistant_text)"

# MT_PYTHON=true with a download that isn't a signed installer (a stand-in curl writes it, as the
# network is closed): verify-signature.sh refuses it before it runs, and MetaTrader starts all the
# same. The stand-in wine records every call.
docker exec -i "$run-exec" sh -c 'cat > /usr/local/bin/curl && chmod 755 /usr/local/bin/curl' << 'STUB'
#!/bin/sh
while [ $# -gt 0 ]; do [ "$1" = -o ] && out="$2"; shift; done
printf 'not the Python installer' > "$out"
STUB
terminal_in -e MT_PYTHON=true
docker exec "$run-exec" rm -f /usr/local/bin/curl
check "T3: an unsigned Python installer is refused, and MetaTrader starts all the same" "0 1 1" \
  "$terminal_rc $(grep -c -E "\[mt\] REFUSED: python-[0-9.]+-amd64\.exe has no signature through Microsoft's ID Verified code signing, which signs Python's installers\.\$" <<< "$terminal_out" || true) $(grep -c 'starting MetaTrader$' <<< "$terminal_out" || true)"
check_true "T3: ...the log says it wasn't run, and the next start tries again" grep -qF \
  "the Python installer didn't pass its signature check, so it wasn't run. MetaTrader starts all the same, and the next start tries again." <<< "$terminal_out"
check "T3: ...and wine was never given the installer, only MetaTrader" "$fake_dir/terminal64.exe /portable" \
  "$(docker exec "$run-exec" grep -v -x -e '--version' "$fake_prefix/wine.calls")"
check "T3: ...and Python isn't marked as installed" no \
  "$(docker exec "$run-exec" sh -c '[ -e "$1/.python-installed" ] && echo yes || echo no' _ "$fake_prefix")"

# mounts <section>...: each section's Mounted link and where it points, "-" where there's none.
mounts() {
  docker exec "$run-exec" bash -c '
    for section in "${@:2}"; do
      printf "%s=%s " "$section" "$(readlink "$1/MQL5/$section/Mounted" || echo -)"
    done' _ "$fake_dir" "$@" | sed 's/ $//'
}
sections=(Experts Indicators Scripts Include Libraries Presets)
terminal_in
check_true "T3: without /mql5, the log says there's no mount" grep -qF "no /mql5 mount" <<< "$terminal_out"
check "T3: ...and nothing is linked" "Experts=- Indicators=- Scripts=- Include=- Libraries=- Presets=-" "$(mounts "${sections[@]}")"
docker exec "$run-exec" sh -c 'mkdir -p /mql5/Experts && chown -R abc: /mql5'
terminal_in
check "T3: /mql5 is linked into each MQL5 section as Mounted" \
  "Experts=/mql5/Experts Indicators=/mql5/Indicators Scripts=/mql5/Scripts Include=/mql5/Include Libraries=/mql5/Libraries Presets=/mql5/Presets" \
  "$(mounts "${sections[@]}")"
check_true "T3: ...the log names the six" grep -qF \
  "/mql5 linked into MQL5 as <section>/Mounted: Experts Indicators Scripts Include Libraries Presets" <<< "$terminal_out"
check "T3: ...and the sections /mql5 lacked are made there" "Experts Include Indicators Libraries Presets Scripts" \
  "$(docker exec "$run-exec" ls /mql5 | paste -s -d ' ')"
# A real folder named Mounted is the user's: left alone, while the rest is linked again.
docker exec -u abc "$run-exec" bash -c 'rm "$1/MQL5/Scripts/Mounted" && mkdir "$1/MQL5/Scripts/Mounted" && touch "$1/MQL5/Scripts/Mounted/mine"' _ "$fake_dir"
terminal_in
check_true "T3: a folder named Mounted that isn't a link is left alone, and the log says so" \
  grep -qF "MQL5/Scripts/Mounted exists and isn't a link: left alone" <<< "$terminal_out"
check "T3: ...with what it held, and no link in it" "yes -" \
  "$(docker exec "$run-exec" bash -c '[[ -f "$1/MQL5/Scripts/Mounted/mine" ]] && echo yes; readlink "$1/MQL5/Scripts/Mounted" || echo -' _ "$fake_dir" | paste -s -d ' ')"
check_true "T3: ...and the other five are linked" grep -qF \
  "/mql5 linked into MQL5 as <section>/Mounted: Experts Indicators Include Libraries Presets" <<< "$terminal_out"
# A mount the desktop user can't write to (read-only): what's missing there is skipped, what's there is linked.
docker exec "$run-exec" sh -c 'rm -rf /mql5 "$1/MQL5" && mkdir -p /mql5/Experts' _ "$fake_dir"
terminal_in
check "T3: a /mql5 that can't be written to: each missing section is skipped, and says so" 5 \
  "$(grep -c "is missing and can't be created (read-only?): skipped" <<< "$terminal_out" || true)"
check_true "T3: ...and the one that's there is linked" grep -qF "/mql5 linked into MQL5 as <section>/Mounted: Experts" <<< "$terminal_out"
check "T3: ...as the only link" "Experts=/mql5/Experts Indicators=- Scripts=- Include=- Libraries=- Presets=-" "$(mounts "${sections[@]}")"
docker exec "$run-exec" rm -rf /mql5

# stop_in: runs stop-terminal.sh as root over a made-up MetaTrader process, as the desktop user's
# MetaTrader would be named under Wine; sets stop_log (what it logged to run-terminal.log). Its
# with-contenv shebang drops the environment for the container's own, so the prefix is put there.
stop_in() {
  docker exec -d -u abc "$run-exec" bash -c "$fake_mt"
  local _
  for _ in $(seq 1 50); do
    docker exec "$run-exec" pgrep -f '^C:.*terminal64\.exe' > /dev/null && break
    sleep 0.2
  done
  docker exec "$run-exec" sh -c '
    : > /config/log/mt/run-terminal.log
    rm -f /run/mt/stopping "$1/wine.calls"
    printf %s "$1" > /run/s6/container_environment/WINEPREFIX' _ "$fake_prefix"
  docker exec "$run-exec" /opt/mt/stop-terminal.sh > /dev/null 2>&1 || true
  stop_log="$(docker exec "$run-exec" cat /config/log/mt/run-terminal.log)"
}
accounts="$fake_dir/Config/accounts.dat"
docker exec -u abc "$run-exec" bash -c 'mkdir -p "${1%/*}" && printf "logged in" > "$1"' _ "$accounts"
stop_in
check "T3: stop-terminal.sh asks MetaTrader to close" "taskkill /im terminal64.exe" "$(docker exec "$run-exec" cat "$fake_prefix/wine.calls")"
check "T3: accounts.dat is back as it was before MetaTrader's close rewrote it, and no copy is left" "logged in no" \
  "$(docker exec "$run-exec" bash -c 'echo "$(cat "$1") $([[ -e "$1.mt-stop" ]] && echo yes || echo no)"' _ "$accounts")"
check_true "T3: ...and the log says it restored it" grep -q "\[mt-stop\] restored Config/accounts.dat from before shutdown for clean restart login\$" <<< "$stop_log"
docker exec "$run-exec" rm "$accounts"
stop_in
check "T3: without an accounts.dat, none is made or restored" "no" \
  "$(docker exec "$run-exec" bash -c '[[ -e "$1" || -e "$1.mt-stop" ]] && echo yes || echo no' _ "$accounts")"
check "T3: ...and the log has no restore, but the close" "0 1" \
  "$(grep -c 'restored Config/accounts.dat' <<< "$stop_log" || true) $(grep -c '\[mt-stop\] MetaTrader closed in' <<< "$stop_log" || true)"
docker exec "$run-exec" rm -f /run/mt/stopping

echo "T16: the check for abstract sockets sees one"
# A datagram socket and a listening stream socket, and a client connected to the second: the
# check lists the first two by name, the stream's once, and not the client's end.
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
  found="$(abstract_sockets exec)"
  [[ "$found" == *stray-stream* ]] && break
  sleep 0.2
done
check "T16: a stray datagram socket and a stray stream listener are found, each once" "@stray-datagram @stray-stream" "$found"
docker exec "$run-exec" pkill -f stray-sockets.py

echo "A link where the certificate is only renewed (T24)"
# init-mt-cert on another folder than /config/ssl, which holds this container's own certificate:
# the desktop's own certificate 10 days from expiry sits behind a link.
docker exec "$run-exec" sh -c '
  sed "s|^dir=/config/ssl\$|dir=/tmp/ssl-link/ssl|" /etc/s6-overlay/s6-rc.d/init-mt-cert/run > /tmp/init-mt-cert-test
  mkdir -p /tmp/ssl-link/real
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days 10 \
    -subj /O=metatrader-docker/CN=localhost -out /tmp/ssl-link/real/cert.pem -keyout /tmp/ssl-link/real/cert.key 2> /dev/null
  ln -s real /tmp/ssl-link/ssl'
before="$(docker exec "$run-exec" sha256sum /tmp/ssl-link/real/cert.pem)"
rc=0
out="$(docker exec "$run-exec" bash /tmp/init-mt-cert-test 2>&1)" || rc=$?
check "T24: a link to a certificate that needs renewing doesn't stop the start" 0 "$rc"
check_true "T24: ...the log warns and says it keeps serving the current one" grep -qF \
  "[mt-cert] WARNING: /tmp/ssl-link/ssl is a symbolic link, so the desktop's own certificate, which expires soon or has expired, isn't renewed. It keeps being served as it is" <<< "$out"
check "T24: ...and the certificate is left as it was" "$before" "$(docker exec "$run-exec" sha256sum /tmp/ssl-link/real/cert.pem)"
docker exec "$run-exec" rm /tmp/ssl-link/real/cert.pem /tmp/ssl-link/real/cert.key
rc=0
out="$(docker exec "$run-exec" bash /tmp/init-mt-cert-test 2>&1)" || rc=$?
check "T24: a link where a certificate has to be made still stops the start" 1 "$rc"
check_true "T24: ...and the log names the link" grep -qF "[mt-cert] ERROR: /tmp/ssl-link/ssl is a symbolic link" <<< "$out"
docker exec "$run-exec" rm -rf /tmp/ssl-link /tmp/init-mt-cert-test

# Root's scripts take PULSE_RUNTIME_PATH's folder as written: a setting of the user's can't send
# their chown, mkdir or rm elsewhere.
check "T24: root's PulseAudio paths don't read PULSE_RUNTIME_PATH" "0 0 0 5" \
  "$(docker exec "$run-exec" sh -c 'cd /etc/s6-overlay/s6-rc.d && echo "$(grep -c PULSE_RUNTIME_PATH init-adduser/run) $(grep -c PULSE_RUNTIME_PATH init-selkies-config/run) $(grep -c PULSE_RUNTIME_PATH svc-selkies/run) $(grep -h -o /run/pulse-runtime init-adduser/run init-selkies-config/run svc-selkies/run | wc -l)"')"
docker rm -f -v "$run-exec" "$run-exec-nnp" > /dev/null

echo "Defaults (T2, T3, T5-T8, T13, T14, T16, T17, T19-T24)"
# T24: the desktop user's home holds links to root's files from an earlier run, as an EA could
# leave them: init-selkies-config chowns and writes in it as root at this start.
mkdir -p "$tmp/home/.config" "$tmp/home/.local/bin"
ln -s /opt/mt/healthcheck.sh "$tmp/home/.bashrc"
ln -s /opt/mt "$tmp/home/.config/openbox"
ln -s /etc/ld.so.preload "$tmp/home/.local/bin/proot"
docker create --name "$run-main" --network "$net" "${hardening[@]}" "${with_password[@]}" "$image" > /dev/null
tar -C "$tmp/home" -cf - . | docker cp - "$run-main:/config"
docker start "$run-main" > /dev/null
if ready main; then
  t="$run-main:3001"
  check "T2: no login" 401 "$(code "https://$t/")"
  check "T2: login" 200 "$(code -u "$user:$password" "https://$t/")"
  check "T2: wrong password" 401 "$(code -u "$user:${password}x" "https://$t/")"
  check_true "T2: the five headers on a 401" security_headers "https://$t/"
  check_true "T2: the five headers on a 200" security_headers -u "$user:$password" "https://$t/"
  check_true "T2: a password file ending in a line break works, and the log says so" logged main "ends in a line break"
  check "T3: nothing on port 3000" 000 "$(code "http://$run-main:3000/")"
  check "T4: without TRUSTED_PROXIES, a second address also gets the login" 401 "$(code --from probe2 "https://$t/")"
  check "T5: stream from its own origin" 101 "$(ws "$t" /api/websockets "https://$t")"
  check "T5: stream from another port on the same host" 403 "$(ws "$t" /api/websockets "https://$run-main:3002")"
  check "T5: stream from another site" 403 "$(ws "$t" /api/websockets https://evil.example)"
  check "T6: POST /api/recording from another site" 403 \
    "$(code -u "$user:$password" -X POST -H 'Origin: https://evil.example' "https://$t/api/recording")"
  check "T7: /devmode" 404 "$(code -u "$user:$password" "https://$t/devmode")"
  check "T7: /pelorus/" 404 "$(code -u "$user:$password" "https://$t/pelorus/")"
  check "T8: POST /api/upload with transfers off" 403 \
    "$(code -u "$user:$password" -X POST -H "Origin: https://$t" -F 'file=@/etc/hostname' "https://$t/api/upload")"
  check "T8: GET /api/files/ with transfers off" 403 \
    "$(code -u "$user:$password" -H "Origin: https://$t" "https://$t/api/files/")"
  if docker exec -u abc "$run-main" sudo -n true > /dev/null 2>&1; then
    fail "T13: sudo works for the desktop user"
  else
    pass "T13: no sudo for the desktop user"
  fi
  # "end" proves the command ran: a failed docker exec prints nothing, as no terminals would.
  check "T13: runnable terminals" "end" "$(docker exec "$run-main" sh -c '
    for n in xterm st stterm uxterm lxterminal gnome-terminal konsole xfce4-terminal terminator foot weston-terminal; do
      p=$(command -v "$n" 2> /dev/null) && [ -x "$p" ] && echo "$n"
    done; echo end')"
  # Verify openbox menu contains no terminal emulators (MetaTrader terminal64.exe is not a shell).
  check "T13: terminals in the menu" 0 \
    "$(docker exec "$run-main" sh -c 'sed -n "s|.*<command>\([^ <]*\).*|\1|p" /config/.config/openbox/menu.xml |
      xargs -r -n 1 basename |
      grep -c -x -E "xterm|st|stterm|uxterm|lxterminal|gnome-terminal|konsole|xfce4-terminal|terminator|foot|weston-terminal|x-terminal-emulator" || true')"
  check "T13: the menu's entries" "MetaTrader,MetaEditor" \
    "$(docker exec "$run-main" sh -c 'sed -n "s|.*<item label=\"\([^\"]*\)\".*|\1|p" /config/.config/openbox/menu.xml | paste -s -d ,')"
  env_json="$(docker inspect -f '{{json .Config.Env}}' "$run-main")"
  check_true "T14: docker inspect shows the password file's path" grep -qF 'FILE__PASSWORD=/run/secrets/password' <<< "$env_json"
  if grep -qF -- "$password" <<< "$env_json"; then
    fail "T14: docker inspect shows the password"
  else
    pass "T14: docker inspect doesn't show the password"
  fi
  check "T14: the plain-text password left the startup environment" no \
    "$(docker exec "$run-main" sh -c '[ -e /run/s6/container_environment/PASSWORD ] && echo yes || echo no')"
  check "T14: /config belongs to the desktop's user, 1000:1000 by default" "1000:1000" \
    "$(docker exec "$run-main" stat -c '%u:%g' /config)"
  check "T2: a 401 asks for the login again, once" 1 \
    "$(docker exec "$run-probe" curl -sk -D - -o /dev/null --max-time 5 "https://$t/" | grep -c -i '^www-authenticate: Basic realm="Login"')"
  # Brute-force protection belongs to the proxy (docs/access.md): the container only
  # refuses a wrong password, every time, with the same headers.
  check "T2: wrong passwords are refused every time, not throttled" "401 401 401 " \
    "$(for _ in 1 2 3; do printf '%s ' "$(docker exec "$run-main" curl -sk -o /dev/null -w '%{http_code}' --max-time 5 -u "$user:wrong" "https://$t/")"; done)"
  # A wrong password is a 401 with the user name set, as docs/access.md describes.
  check_true "T2: ...and each one is logged as a 401 with the user name and the forwarded address" \
    logged_re main "^[0-9a-f.:]+ forwarded=\"-\" user=$user \\[[^]]+\\] \"GET / HTTP/1.1\" 401 "
  check_true "T2: a wrong password's refusal has the security headers" grep -qx 'Permissions-Policy: camera=(), microphone=(), geolocation=(), payment=()' \
    <<< "$(docker exec "$run-main" curl -sk -D - -o /dev/null --max-time 5 -u "$user:wrong" "https://$t/" | tr -d '\r')"
  check "T14: password file owner and mode" "640 root:www-data" "$(docker exec "$run-main" stat -c '%a %U:%G' /etc/nginx/.htpasswd)"
  check "T14: password hash type" "$user:\$6\$" "$(docker exec "$run-main" cut -c1-$((${#user} + 4)) /etc/nginx/.htpasswd)"
  check "T19: sharing, collaboration and printing are off, and locked so a browser can't turn them on" \
    "SELKIES_ENABLE_COLLAB=false|locked SELKIES_ENABLE_SHARING=false|locked SELKIES_PRINTING_ENABLED=false|locked" \
    "$(selkies_env main '^SELKIES_(ENABLE_(SHARING|COLLAB)|PRINTING_ENABLED)=')"
  selkies_pid="$(docker exec "$run-main" pgrep -o -f 'selkies --addr')"
  check "T14: Selkies' environment has no PASSWORD" 0 \
    "$(docker exec -u abc "$run-main" sh -c "tr '\0' '\n' < /proc/$selkies_pid/environ | grep -c '^PASSWORD=' || true")"
  check "T19: Selkies runs with sound, but without its own login, microphone, webcam, file transfers, or audio, video and file panels" \
    "SELKIES_AUDIO_ENABLED=true SELKIES_ENABLE_BASIC_AUTH=false SELKIES_FILE_TRANSFERS=none SELKIES_MICROPHONE_ENABLED=false|locked SELKIES_UI_SIDEBAR_SHOW_AUDIO_SETTINGS=false|locked SELKIES_UI_SIDEBAR_SHOW_FILES=false SELKIES_UI_SIDEBAR_SHOW_VIDEO_SETTINGS=false|locked SELKIES_WEBCAM_ENABLED=false|locked" \
    "$(selkies_env main '^SELKIES_((AUDIO|MICROPHONE|WEBCAM)_ENABLED|ENABLE_BASIC_AUTH|FILE_TRANSFERS|UI_SIDEBAR_SHOW_(AUDIO|VIDEO)_SETTINGS|UI_SIDEBAR_SHOW_FILES)=')"
  check "T20: the container's own certificate is issued to" "subject=O=metatrader-docker, CN=localhost" \
    "$(cert_field main -subject)"
  check "T20: ...for these names only" "DNS:localhost, IP Address:127.0.0.1, IP Address:0:0:0:0:0:0:0:1" \
    "$(cert_field main -ext subjectAltName)"
  check "T20: ...and can't sign others" "CA:FALSE" "$(cert_field main -ext basicConstraints)"
  check "T20: ...for TLS servers only" "TLS Web Server Authentication" "$(cert_field main -ext extendedKeyUsage)"
  check "T20: ...valid for 825 days" 825 "$(cert_days main)"
  check_true "T20: the log says it was made" logged main "[mt-cert] Made the desktop's own certificate"
  docker exec "$run-main" cat /config/ssl/cert.pem | docker exec -i "$run-probe" sh -c 'cat > /tmp/main.pem'
  main_ip="$(ip_of main)"
  check "T20: trusted, it's accepted for localhost" 401 \
    "$(trusted "https://localhost:3001/" --resolve "localhost:3001:$main_ip")"
  check "T20: trusted, it's accepted for 127.0.0.1" 401 \
    "$(trusted "https://127.0.0.1:3001/" --connect-to "127.0.0.1:3001:$main_ip:3001")"
  check "T20: trusted, it's refused for any other name" 000 \
    "$(trusted "https://mt.example.com:3001/" --resolve "mt.example.com:3001:$main_ip")"
  check "T16: listening sockets (only HTTPS on 3001)" "00000000:0BB9" "$(listeners main)"
  check "T16: bound abstract sockets" "" "$(abstract_sockets main)"
  check "T16: Selkies' socket folder and socket" "2750 abc:mtsock 775 abc:mtsock" \
    "$(docker exec "$run-main" stat -c '%a %U:%G' /run/selkies /run/selkies/selkies.sock | tr '\n' ' ' | sed 's/ $//')"
  check "T17: switching the stream to WebRTC" 403 \
    "$(code -u "$user:$password" -X POST -H "Origin: https://$t" -H 'Content-Type: application/json' -d '{"mode": "webrtc"}' "https://$t/api/switch")"
  check "Health: /healthz answers without a login" "200 ok" \
    "$(health main) $(docker exec "$run-main" curl -s --unix-socket /run/mt/health.sock http://localhost/healthz)"
  check "Health: other paths on the health socket" 404 "$(health main /)"
  check "Health: the HTTPS port is the desktop, whatever the host name" 401 \
    "$(code -H 'Host: localhost' "https://$t/")"
  docker exec "$run-main" s6-svc -d /run/service/svc-selkies
  check_true "Health: 500 while Selkies is down" until_health main 500
  docker exec "$run-main" s6-svc -u /run/service/svc-selkies
  check_true "Health: 200 once Selkies is back" until_health main 200
  docker exec "$run-main" pkill -9 nginx
  check_true "Health: nginx starts again after kill -9, despite its old socket" until_health main 200
  check "Health: the login works after nginx's restart" 200 "$(code -u "$user:$password" "https://$t/")"
  code -A access-test-agent -u "$user:$password" "https://$t/" > /dev/null
  agent_line="$(docker logs "$run-main" 2>&1 | grep -F access-test-agent || true)"
  check_true "Q5: a request is logged with its user and status" grep -q "user=$user \[.*\" 200 " <<< "$agent_line"
  if logged main 'GET /healthz'; then
    fail "Q5: health checks are logged"
  else
    pass "Q5: health checks aren't logged"
  fi
  # Without internet access, initial setup fails at step 2 and displays retry window.
  until_logged main "Retrying in 60 s" || true
  failures_before=$failures
  check_true "MT_PYTHON unset: three install steps" logged main "step 2 of 3: Microsoft Edge WebView2"
  check_true "MT_PYTHON unset: the log says Python: off" logged main "Python: off."
  check_true "T22: MT_HEALTH unset: the log says the health check covers MetaTrader and the desktop" \
    logged main "Health check: MetaTrader and the desktop."
  check_true "T23: MT_LOG_* unset: the log says the journal is kept as it is" \
    logged main "MetaTrader's journal: kept, every day of it, as MetaTrader leaves it."
  check "T23: MT_LOG_* unset: the upkeep service only sleeps" "sleep infinity" \
    "$(docker exec "$run-main" sh -c 'tr "\\0" " " < /proc/$(s6-svstat -p /run/service/svc-mt-journal)/cmdline' | sed 's/ $//')"
  check "svc-edge-oom runs on the desktop" up \
    "$(docker exec "$run-main" s6-svstat /run/service/svc-edge-oom | cut -d' ' -f1)"
  # The process limit, lowered on the running container to a few more than it uses: a refused
  # fork or thread is counted in pids.events, and svc-edge-oom says so. While the limit is full,
  # svc-edge-oom's own forks can be refused too, so the limit is raised and the hog stopped before
  # waiting for the message: the count stays, and the service reports it once it can fork again.
  pids_now="$(docker exec "$run-main" cat /sys/fs/cgroup/pids.current)"
  docker update --pids-limit "$((pids_now + 8))" "$run-main" > /dev/null
  docker exec -d -u abc "$run-main" bash -c 'for _ in $(seq 40); do sleep 987 & done; wait' > /dev/null 2>&1 || true
  sleep 2
  docker update --pids-limit 4096 "$run-main" > /dev/null
  docker exec "$run-main" pkill -f 'sleep 987' || true
  check "svc-edge-oom: the lowered limit refused a fork" yes \
    "$(docker exec "$run-main" sh -c 'grep -q -E "^max [1-9]" /sys/fs/cgroup/pids.events && echo yes || echo no')"
  pids_said=no
  for _ in $(seq 1 30); do
    if logged main "[mt-edge-oom] The container reached its process limit (pids_limit)"; then
      pids_said=yes
      break
    fi
    sleep 1
  done
  check "svc-edge-oom says when the process limit is reached" yes "$pids_said"
  check "the first install is marked as under way" yes \
    "$(docker exec "$run-main" sh -c '[ -f /config/.wine/.installing ] && echo yes || echo no')"
  if (( failures > failures_before )); then
    dump_log main
  fi
  check "T21: the startup window: one, framed like MetaTrader's windows, not filling the screen, centred" \
    "1 framed small centred" "$(notice_window main)"
  # Simulate resolution change on client connect (reverts on container restart).
  docker exec "$run-main" sh -c '
    mode="$(cvt 1600 900 | sed -n "s/^Modeline //p" | tr -d "\"")"
    name="${mode%% *}"
    xrandr --newmode $mode && xrandr --addmode screen "$name" && xrandr --output screen --mode "$name"' \
    > /dev/null 2>&1 || true
  check "T21: the screen changes size" "1600 900" "$(docker exec "$run-main" xdotool getdisplaygeometry)"
  check "T21: the window is centred again" "1 framed small centred" "$(notice_window main)"
  # Verify Python warning window keeps ABOVE hint, while standard retry notices do not.
  docker exec -d -u abc "$run-main" sh -c \
    'printf "warning\tThe Python download failed.\n" | timeout 30 /usr/bin/python3 -I /opt/mt/notice.py; echo $? > /tmp/notice-exit'
  above=0
  for _ in $(seq 1 10); do
    above="$(docker exec "$run-main" sh -c '
      for id in $(xdotool search --onlyvisible --classname "^mt-notice\$"); do xprop -id "$id" _NET_WM_STATE; done' \
      2> /dev/null | grep -c _NET_WM_STATE_ABOVE || true)"
    [[ "$above" == 1 ]] && break
    sleep 1
  done
  check "MT_PYTHON: Python's warning window stays above the others, and only it" 1 "$above"
  # That window's input has ended, so closing it (alt+F4 on the focused window) ends the
  # process: exit 0 instead of timeout's 124. Before the end of input it only hides.
  docker exec "$run-main" sh -c '
    for id in $(xdotool search --onlyvisible --classname "^mt-notice\$"); do
      xprop -id "$id" _NET_WM_STATE | grep -q _NET_WM_STATE_ABOVE || continue
      xdotool windowactivate "$id"
      sleep 1
      xdotool key alt+F4
    done' > /dev/null 2>&1 || true
  notice_exit=none
  for _ in $(seq 1 10); do
    notice_exit="$(docker exec "$run-main" cat /tmp/notice-exit 2> /dev/null || echo none)"
    [[ "$notice_exit" != none ]] && break
    sleep 1
  done
  check "closing the notice window after its input ended quits it" 0 "$notice_exit"
  # T24: the desktop user runs the EAs and owns /config. Root scripts and services mustn't follow
  # a link it plants there, or an EA could take root's files (here /opt/mt's) as its own.
  check "T24: init-selkies-config leaves the files links to were pointing at with root" \
    "root:root root:root none" \
    "$(docker exec "$run-main" sh -c 'echo "$(stat -c %U:%G /opt/mt /opt/mt/healthcheck.sh | paste -s -d " ") $([ -e /etc/ld.so.preload ] && echo made || echo none)"')"
  check_true "T24: ...removed the links, and said so" logged main "[mt-init] Removed /config/.bashrc: a link that leaves /config"
  check "T24: ...and no link is left where they were" "no no" \
    "$(docker exec "$run-main" sh -c 'echo "$([ -L /config/.bashrc ] && echo yes || echo no) $([ -L /config/.config/openbox ] && echo yes || echo no)"')"
  check "T24: /defaults stays root's, where nginx's configuration comes from" "root:root" \
    "$(docker exec "$run-main" stat -c '%U:%G' /defaults)"
  check "T24: ...and its nginx template and defaults too" "root:root root:root" \
    "$(docker exec "$run-main" stat -c '%U:%G' /defaults/nginx-site.conf.tmpl /defaults/default.conf | paste -s -d ' ')"
  rc=0
  # A file's own mode already keeps the desktop user from editing the template; a folder it owns
  # would let it delete the template and put its own there.
  out="$(docker exec -u abc "$run-main" touch /defaults/probe 2>&1)" || rc=$?
  check "T24: the desktop user can't add to /defaults, so can't replace what's in it" \
    "1 touch: cannot touch '/defaults/probe': Permission denied" "$rc $out"
  check "T24: PulseAudio runs from its own folder, which the desktop user owns" "abc yes" \
    "$(docker exec "$run-main" sh -c 'echo "$(stat -c %U "$PULSE_RUNTIME_PATH") $([ -S "$PULSE_RUNTIME_PATH/native" ] && echo yes || echo no)"')"
  # Links in the home folder, where the services chown: the desktop environment's own
  # .Xresources (svc-de) and .xsettingsd (svc-xsettingsd) are rewritten at each start.
  docker exec "$run-main" sh -c 'echo "Xft/DPI 98304" > /run/mt/xsettings-probe'
  docker exec "$run-main" sh -c '
    ln -sfn /opt/mt/healthcheck.sh /config/.Xresources
    ln -sfn /run/mt/xsettings-probe /config/.xsettingsd'
  old_pid="$(docker exec "$run-main" pgrep -ox xsettingsd || true)"
  docker exec "$run-main" s6-svc -r /run/service/svc-xsettingsd
  check_true "T24: svc-xsettingsd starts again" new_process main xsettingsd "$old_pid"
  check "T24: svc-xsettingsd leaves the file a link points to with root" "root:root" \
    "$(docker exec "$run-main" stat -c '%U:%G' /run/mt/xsettings-probe)"
  old_pid="$(docker exec "$run-main" pgrep -ox openbox || true)"
  docker exec -u abc "$run-main" pkill -x openbox
  check_true "T24: svc-de starts the desktop again after the desktop user stops it" new_process main openbox "$old_pid"
  check "T24: svc-de leaves the file a link points to with root" "root:root" \
    "$(docker exec "$run-main" stat -c '%U:%G' /opt/mt/healthcheck.sh)"
  docker exec -u abc "$run-main" rm -f /config/.Xresources /config/.xsettingsd
  docker exec "$run-main" rm -f /run/mt/xsettings-probe
  # stop-terminal.sh runs as root at shutdown. The log is a link to a file the desktop user owns
  # but can't write (0444): its touch check passes, and only root's rights could write it.
  docker exec "$run-main" sh -c '
    mv /config/log/mt/run-terminal.log /config/log/mt/run-terminal.log.keep
    : > /config/stop-target && chown abc:abc /config/stop-target && chmod 0444 /config/stop-target
    ln -s /config/stop-target /config/log/mt/run-terminal.log'
  # Owned by the desktop user: its touch must succeed, or the old code would log to stdout too.
  check "T24: (setup) the desktop user can touch the target but not write it" "yes no" \
    "$(docker exec -u abc "$run-main" bash -c 'echo "$(touch /config/stop-target 2> /dev/null && echo yes || echo no) $({ : >> /config/stop-target; } 2> /dev/null && echo yes || echo no)"')"
  docker exec -d -u abc "$run-main" bash -c "${fake_mt/900/8}"
  for _ in $(seq 1 50); do
    docker exec "$run-main" pgrep -f '^C:.*terminal64\.exe' > /dev/null && break
    sleep 0.2
  done
  out="$(docker exec "$run-main" /opt/mt/stop-terminal.sh 2>&1 || true)"
  check "T24: stop-terminal.sh doesn't write through the log's link as root" 0 \
    "$(docker exec "$run-main" stat -c %s /config/stop-target)"
  check_true "T24: ...and logs to stdout instead" grep -q '\[mt-stop\] asking MetaTrader (pid [0-9]*) to close$' <<< "$out"
  docker exec "$run-main" sh -c '
    rm -f /config/log/mt/run-terminal.log /config/stop-target
    mv /config/log/mt/run-terminal.log.keep /config/log/mt/run-terminal.log'
  out="$(docker exec "$run-main" /opt/mt/stop-terminal.sh 2>&1 || true)"
  check_true "T24: with a log the desktop user can write, it's logged there" \
    docker exec "$run-main" grep -q "\[mt-stop\] MetaTrader isn't running\$" /config/log/mt/run-terminal.log
  check "T24: ...and not to stdout" "" "$out"
  docker exec "$run-main" rm -f /run/mt/stopping
  docker exec -d -u abc "$run-main" bash -c "$fake_mt"
  sleep 1
  check "T22: MT_HEALTH unset: the health check's output is unchanged" \
    "0 ok: MetaTrader is running, and the desktop answers" "$(healthcheck main)"
  # Simulate default Linuxserver.io certificate to verify replacement.
  docker exec -u abc "$run-main" openssl req -new -x509 -days 3650 -nodes \
    -out /config/ssl/cert.pem -keyout /config/ssl/cert.key \
    -subj "/C=US/ST=CA/L=Carlsbad/O=Linuxserver.io/OU=LSIO Server/CN=*" > /dev/null 2>&1
  docker restart "$run-main" > /dev/null
  if ready main; then
    check "Restart: the login still works" 200 "$(code -u "$user:$password" "https://$t/")"
    check "Restart: the plain-text password left the startup environment again" no \
      "$(docker exec "$run-main" sh -c '[ -e /run/s6/container_environment/PASSWORD ] && echo yes || echo no')"
    check "T20: the base's certificate is replaced at a start" "subject=O=metatrader-docker, CN=localhost" \
      "$(cert_field main -subject)"
    check_true "T20: the log says so" logged main "[mt-cert] Replaced the base image's certificate"
  fi
fi
docker rm -f -v "$run-main" > /dev/null

echo "Trading status in the health check (T22)"
# A time zone that puts the container's clock near noon, so lines dated minutes ago never fall
# on another day's journal file.
noon=$(((12 - 10#$(date -u +%H) + 36) % 24 - 12))
start "$net" status "${with_password[@]}" -e MT_HEALTH=trading -e "TZ=NOON$((-noon))"
if ready status; then
  check_true "T22: the log says what the health check covers" logged status \
    "Health check: MetaTrader, the desktop, the trade server, Algo Trading and the EAs (MT_HEALTH=trading)."
  # A session from before the start, then 100 MB of tick warnings: the restart must skip them all.
  journal status 30 Terminal "MetaTrader 5 x64 build 6000 started for MetaQuotes Ltd."
  journal status 30 Network "'12345678': authorized on MetaQuotes-Demo through Access Point US 1"
  journal status 30 Experts "expert OldEA (EURUSD,H1) loaded successfully"
  docker exec -u abc "$run-status" /usr/bin/python3 -I -c '
import sys, time
line = "QQ\t0\t00:00:01.000\tTicks\told tick EURUSD (tick: 1.00000 00:00:00, last: 1.00000 00:00:01) 0/0\r\n"
with open(sys.argv[1] + "/" + time.strftime("%Y%m%d") + ".log", "ab") as f:
    f.write(line.encode("utf-16-le") * (100 * 2**20 // (2 * len(line))))' "$mt_logs"
  docker restart "$run-status" > /dev/null
  if ready status; then
    check "T22: the status folder belongs to the desktop user only" "700 abc" \
      "$(docker exec "$run-status" stat -c '%a %U' /run/mt/status)"
    docker exec -d -u abc "$run-status" bash -c "$fake_mt"
    sleep 1
    started_ms="$(date +%s%3N)"
    check "T22: after a restart, the journal's earlier lines are skipped" \
      "0 ok: MetaTrader is running, the desktop answers, MetaTrader is starting" "$(healthcheck status)"
    check_true "T22: ...without reading the 100 MB before the start (under 3 s)" \
      test $(($(date +%s%3N) - started_ms)) -lt 3000
    journal status 3 Terminal "MetaTrader 5 x64 build 6363 started for MetaQuotes Ltd."
    journal status 3 Network "'12345678': authorized on MetaQuotes-Demo through Access Point US 1 (ping: 86.65 ms, build 6363)"
    journal status 3 Network "'12345678': trading has been enabled, demo account - hedging mode"
    journal status 3 Experts "expert MyEA (EURUSD,H1) loaded successfully"
    check "T22: connected, without a word on Algo Trading" \
      "1 Algo Trading's state is unknown: no toggle in the journal, and Config/common.ini can't be read. Details: mt status" \
      "$(trading status trading)"
    journal status 2 Experts "automated trading is enabled"
    check "T22: connected, Algo Trading on, an EA loaded" \
      "0 ok: MetaTrader is running, the desktop answers, the trade server is connected, Algo Trading is on, 1 EA loaded" \
      "$(healthcheck status)"
    report="$(docker exec "$run-status" mt status 2>&1 || true)"
    check_true "T22: mt status names the server" grep -q '^Trade server  connected to MetaQuotes-Demo since ' <<< "$report"
    check_true "T22: mt status lists the EA" grep -q '^EAs  *MyEA (EURUSD,H1)$' <<< "$report"
    check_true "T22: mt status gives the health check's verdict" grep -q '^Health check  trading: healthy$' <<< "$report"
    check "T22: mt status --json" True "$(docker exec "$run-status" sh -c \
      'mt status --json | /usr/bin/python3 -I -c "import json, sys; print(json.load(sys.stdin)[\"health\"][\"healthy\"])"' 2>&1 || true)"
    rc=0
    docker exec -u www-data "$run-status" mt status > /dev/null 2>&1 || rc=$?
    check "T22: mt status is refused to other users" 1 "$rc"
    journal status 0 Network "'12345678': connection to MetaQuotes-Demo lost" ""
    check "T22: a line MetaTrader is still writing waits" "0 the trade server is connected" "$(trading status connected)"
    docker exec -u abc "$run-status" bash -c \
      'printf "\r\n" | iconv -f UTF-8 -t UTF-16LE >> "$1/$(date +%Y%m%d).log"' _ "$mt_logs"
    check "T22: ...and counts once complete: disconnected, still within the 10 minutes" \
      "0 the trade server is reconnecting (disconnected less than a minute ago)" "$(trading status connected)"
    journal status 0 Network "'12345678': authorized on MetaQuotes-Demo through Access Point EU 2"
    journal status 11 Network "'12345678': connection to MetaQuotes-Demo lost"
    check_true "T22: disconnected for 11 minutes" \
      grep -q '^1 the trade server has been disconnected for 11 min (since ' <<< "$(trading status connected)"
    journal status 0 Network "'12345678': authorized on MetaQuotes-Demo through Access Point US 1"
    journal status 0 Network "'12345678': trading has been disabled - investor mode"
    check "T22: the account's trading disabled" \
      "1 the account's trading is disabled (investor mode). Details: mt status" "$(trading status connected)"
    journal status 0 Network "'12345678': trading has been enabled, demo account - hedging mode"
    journal status 0 Experts "automated trading is disabled because the account has been changed"
    check_true "T22: Algo Trading off" grep -q '^1 Algo Trading is off (since ' <<< "$(trading status trading)"
    check "T22: ...which MT_HEALTH=connected ignores" "0 the trade server is connected" "$(trading status connected)"
    journal status 0 Experts "automated trading is enabled"
    journal status 0 Experts "expert MyEA (EURUSD,H1) removed"
    check "T22: no EA loaded, through the container's health check" \
      "1 no EA is loaded. Details: mt status" "$(healthcheck status)"
    journal status 11 Terminal "MetaTrader 5 x64 build 6363 started for MetaQuotes Ltd."
    check "T22: no login for 11 minutes after a start" \
      "1 no login to the trade server since MetaTrader started, 11 min ago. Details: mt status" \
      "$(trading status connected)"
    journal status 0 Terminal "MetaTrader 5 x64 build 6363 started for MetaQuotes Ltd."
    journal status 0 Network "'12345678': authorized on MetaQuotes-Demo through Access Point US 1"
    common_ini status 1
    check "T22: no EA yet, just after a start" \
      "0 the trade server is connected, Algo Trading is on, the EAs are loading" "$(trading status trading)"
    journal status 0 Experts "expert MyEA (EURUSD,H1) loaded successfully"
    common_ini status none
    check "T22: Algo Trading off on a new installation, before any toggle" \
      "1 Algo Trading is off (Config/common.ini). Details: mt status" "$(trading status trading)"
    common_ini status 0
    check "T22: Algo Trading off in Config/common.ini, before any toggle" \
      "1 Algo Trading is off (Config/common.ini). Details: mt status" "$(trading status trading)"
    common_ini status 1
    check "T22: ...and on" "0 the trade server is connected, Algo Trading is on, 1 EA loaded" "$(trading status trading)"
    journal status 0 Experts $'expert Evil\e[2JEA (EURUSD,M5) loaded successfully'
    check "T22: mt status prints EA names without control characters" 0 \
      "$(docker exec "$run-status" mt status 2>&1 | grep -c $'\e' || true)"
    journal status 11 Network "'12345678': connection to MetaQuotes-Demo lost"
    journal status 0 Network "'12345678': authorized on MetaQuotes-Demo through Access Point US 1" $'\r\n' 1
    check "T22: the next day's journal file is read" "0 the trade server is connected" "$(trading status connected)"
    check "T22: no health line shows the login or the server" 0 \
      "$(printf '%s\n' "${health_lines[@]}" | grep -c -E '12345678|MetaQuotes-Demo' || true)"
  fi
fi
docker rm -f -v "$run-status" > /dev/null

echo "Journal upkeep (T23)"
# A clock near noon again: the days' ages mustn't change while the test runs.
noon=$(((12 - 10#$(date -u +%H) + 36) % 24 - 12))
start "$net" journal "${with_password[@]}" -e MT_LOG_COMPRESS_DAYS=2 -e MT_LOG_DELETE_DAYS=5 -e "TZ=NOON$((-noon))"
if ready journal; then
  check_true "T23: the log says what's compressed and deleted" logged journal \
    "MetaTrader's journal: compressed after 2 days (MT_LOG_COMPRESS_DAYS), deleted after 5 days (MT_LOG_DELETE_DAYS)."
  # Days 3, 4, 6 and 8 back; day 7 already compressed; day 4's compression cut short; day 9 a link.
  # Day 3 is the newest file at the restart, so the status reader's cursor stays in it.
  docker exec -u abc "$run-journal" bash -c '
    mkdir -p "$1" && cd "$1"
    day() { date -d "-$1 day" +%Y%m%d; }
    for n in 3 4 6 8; do
      { printf "\377\376"; printf "QQ\t0\t10:00:00.000\tTerminal\tday %s\r\n" "$n" | iconv -f UTF-8 -t UTF-16LE; } > "$(day "$n").log"
    done
    printf old > "$(day 7).log.gz"
    printf partial > "$(day 4).log.gz.tmp"
    printf target > /config/journal-link-target
    ln -s /config/journal-link-target "$(day 9).log"' _ "$mt_logs"
  day4_sum="$(docker exec "$run-journal" bash -c 'md5sum < "$1/$(date -d "-4 day" +%Y%m%d).log"' _ "$mt_logs")"
  docker restart "$run-journal" > /dev/null
  if ready journal && until_logged journal "[mt-journal] Deleted 3 journal files older than 5 days."; then
    # present <days back> <suffix>: "yes" when that day's file exists.
    present() {
      docker exec "$run-journal" bash -c '[[ -e "$1/$(date -d "-$2 day" +%Y%m%d)$3" || -L "$1/$(date -d "-$2 day" +%Y%m%d)$3" ]] && echo yes || echo no' \
        _ "$mt_logs" "$1" "$2"
    }
    check_true "T23: the start's pass logs what it compressed" logged journal \
      "[mt-journal] Compressed 1 journal file older than 2 days"
    check "T23: day 4 is compressed, its leftover redone" "yes no no" \
      "$(present 4 .log.gz) $(present 4 .log) $(present 4 .log.gz.tmp)"
    check "T23: ...and holds the same journal" "$day4_sum" \
      "$(docker exec "$run-journal" bash -c '/usr/bin/python3 -I -c "import gzip, sys; sys.stdout.buffer.write(gzip.open(sys.argv[1]).read())" \
        "$1/$(date -d "-4 day" +%Y%m%d).log.gz" | md5sum' _ "$mt_logs")"
    check "T23: days past MT_LOG_DELETE_DAYS are deleted, compressed or not" "no no no" \
      "$(present 6 .log) $(present 7 .log.gz) $(present 8 .log)"
    check "T23: the status reader's file stays as it is, though past MT_LOG_COMPRESS_DAYS" "yes no" \
      "$(present 3 .log) $(present 3 .log.gz)"
    check "T23: a link named like a journal file stays, and so does its target" "link target" \
      "$(docker exec "$run-journal" bash -c '[[ -L "$1/$(date -d "-9 day" +%Y%m%d).log" ]] && printf "link "; cat /config/journal-link-target' _ "$mt_logs")"
    check "T23: the upkeep runs as the desktop user" abc \
      "$(docker exec "$run-journal" sh -c 'ps -o user= -p "$(s6-svstat -p /run/service/svc-mt-journal)"')"
    # Today's and yesterday's files appear; the next pass lets the reader catch up to them first.
    docker exec -u abc "$run-journal" bash -c '
      cd "$1"
      for n in 1 0; do
        { printf "\377\376"; printf "QQ\t0\t10:00:00.000\tTerminal\tday %s\r\n" "$n" | iconv -f UTF-8 -t UTF-16LE; } \
          > "$(date -d "-$n day" +%Y%m%d).log"
      done' _ "$mt_logs"
    docker exec -u abc "$run-journal" /usr/bin/python3 -I /opt/mt/journal-upkeep.py > /dev/null
    check "T23: once the reader moved on, day 3 is compressed; yesterday and today stay" "yes yes yes" \
      "$(present 3 .log.gz) $(present 1 .log) $(present 0 .log)"
  else
    fail "T23: the start's pass didn't log its deletions"
  fi
fi
docker rm -f -v "$run-journal" > /dev/null

echo "Credentials don't go on to Selkies (T25)"
# Selkies' own login is off, so nginx has no reason to pass on the password or the single sign-on
# cookies and tokens a reverse proxy in front adds. The desktop user (MetaTrader and its EAs) owns
# the socket's folder, so it can bind its own listener at the socket's path: a stand-in listener,
# in a container of its own, records what nginx sends it for the test's request, and only the
# header names, so no credential is ever written down. It answers any other request (the health
# check's probe goes through the same socket) and keeps waiting.
start "$net" authhdr "${with_password[@]}"
if ready authhdr; then
  docker exec -i -u abc "$run-authhdr" sh -c 'cat > /tmp/fake-selkies.py' << 'PY'
import os, socket, time
path = "/run/selkies/selkies.sock"
out = "/tmp/fake-selkies.headers"
os.unlink(path)
server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(path)
os.chmod(path, 0o775)
server.listen()
open("/tmp/fake-selkies.ready", "w").close()
deadline = time.monotonic() + 40
try:
    while (remaining := deadline - time.monotonic()) > 0:
        server.settimeout(remaining)
        conn, _ = server.accept()
        done = False
        try:
            with conn:
                conn.settimeout(5)
                data = b""
                while b"\r\n\r\n" not in data:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                lines = data.split(b"\r\n\r\n")[0].decode("latin-1").split("\r\n")
                request = lines[0].rsplit(" ", 1)[0]
                # Only a complete request counts: a cut-off one could miss the very headers checked.
                done = request == "GET /api/websockets" and b"\r\n\r\n" in data
                # Written before the reply, so the test finds the file once its request returns.
                if done:
                    names = [request] + [line.split(":", 1)[0].lower() for line in lines[1:]]
                    with open(out + ".tmp", "w") as f:
                        f.write("\n".join(names) + "\n")
                    os.rename(out + ".tmp", out)
                conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        except OSError:
            # A client that drops or stalls: wait for the next one.
            pass
        if done:
            break
finally:
    server.close()
PY
  docker exec -d -u abc "$run-authhdr" /usr/bin/python3 -I /tmp/fake-selkies.py
  stand_in=no
  for _ in $(seq 1 50); do
    if docker exec "$run-authhdr" test -e /tmp/fake-selkies.ready; then
      stand_in=yes
      break
    fi
    sleep 0.2
  done
  check "T25: (setup) the desktop user replaces Selkies' socket with its own listener" yes "$stand_in"
  # The browser's own request, with the login, and what Authelia, Authentik or Cloudflare Access
  # add in front.
  ws "$run-authhdr:3001" /api/websockets "https://$run-authhdr:3001" \
    -H 'Cookie: authelia_session=t25; authentik_session=t25; CF_Authorization=t25' \
    -H 'Cf-Access-Jwt-Assertion: t25' -H 'X-authentik-jwt: t25' > /dev/null
  seen="$(docker exec "$run-authhdr" cat /tmp/fake-selkies.headers 2> /dev/null || true)"
  arrived=no
  grep -qx 'GET /api/websockets' <<< "$seen" && arrived=yes
  check "T25: the request reached the stand-in listener" yes "$arrived"
  # With nothing recorded, each check reads "unknown" and fails rather than passing on silence.
  for header in authorization cookie cf-access-jwt-assertion x-authentik-jwt; do
    forwarded=unknown
    if [[ "$arrived" == yes ]]; then
      forwarded="$(grep -qx "$header" <<< "$seen" && echo yes || echo no)"
    fi
    check "T25: nginx doesn't pass the $header header on to Selkies" no "$forwarded"
  done
fi
docker rm -f -v "$run-authhdr" > /dev/null

echo "TRUSTED_PROXIES (T3, T4)"
start "$net" proxies "${with_password[@]}" -e "TRUSTED_PROXIES=$(ip_of probe)"
if ready proxies; then
  t="$run-proxies:3001"
  check "T4: the listed proxy without a login" 401 "$(code "https://$t/")"
  check "T4: the listed proxy with a login" 200 \
    "$(code -u "$user:$password" -H 'X-Forwarded-For: 203.0.113.7' "https://$t/")"
  check "T4: an unlisted address" 403 "$(code --from probe2 -u "$user:$password" "https://$t/")"
  check_true "T4: the listed proxy's X-Forwarded-For is logged" logged proxies 'forwarded="203.0.113.7"'
  # The probe stands for the proxy: what it sends after a client's own header is what a proxy
  # appends, so the last entry is the real address and the first a client's spoof.
  code -u "$user:wrong" -H 'X-Forwarded-For: 1.1.1.1, 203.0.113.9' "https://$t/" > /dev/null
  check_true "T4: a spoofed prefix is logged as the whole list, the proxy's entry last" \
    logged proxies 'forwarded="1.1.1.1, 203.0.113.9" user=trader '
  check_true "T4: a request with no X-Forwarded-For is logged with an empty one" \
    logged proxies 'forwarded="" user=- '
  check "T3: nothing on port 3000" 000 "$(code "http://$run-proxies:3000/")"
fi
docker rm -f -v "$run-proxies" > /dev/null

echo "File transfers on (T18), SELKIES_ENABLE_BASIC_AUTH empty (T19), a certificate near its expiry (T20)"
start "$net" files "${with_password[@]}" -e SELKIES_FILE_TRANSFERS=true -e SELKIES_ENABLE_BASIC_AUTH=
if ready files; then
  t="$run-files:3001"
  check "T18: SELKIES_FILE_TRANSFERS=true turns on both directions, and the file panel" \
    "SELKIES_FILE_TRANSFERS=upload,download SELKIES_UI_SIDEBAR_SHOW_FILES=true" \
    "$(selkies_env files '^SELKIES_(FILE_TRANSFERS|UI_SIDEBAR_SHOW_FILES)=')"
  check "T19: Selkies starts, its login off, when SELKIES_ENABLE_BASIC_AUTH is empty" false \
    "$(docker exec "$run-files" cat /run/s6/container_environment/SELKIES_ENABLE_BASIC_AUTH)"
  check "T18: upload" 200 \
    "$(code -u "$user:$password" -X POST -H "Origin: https://$t" -H 'X-Upload-Path: access-test.txt' \
      --data-binary @/etc/hostname "https://$t/api/upload")"
  check "T18: the file list" 200 "$(code -u "$user:$password" "https://$t/api/files/")"
  check_true "T18: the file list may be framed by the desktop's own page only" \
    security_headers -u "$user:$password" "https://$t/api/files/"
  check "T18: download" "$(docker exec "$run-probe" cat /etc/hostname)" \
    "$(docker exec "$run-probe" curl -sk --max-time 5 -u "$user:$password" "https://$t/api/files/access-test.txt" || true)"
  check "T18: the upload is in MetaTrader's Experts folder" yes \
    "$(docker exec "$run-files" sh -c '[ -f "/config/.wine/drive_c/Program Files/MetaTrader 5/MQL5/Experts/access-test.txt" ] && echo yes || echo no')"
  check "T18: the folder's spaces made no stray folders" no \
    "$(docker exec "$run-files" sh -c '[ -e /config/.wine/drive_c/Program ] && echo yes || echo no')"
  # The container's own certificate, 10 days from expiry.
  docker exec -u abc "$run-files" openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -days 10 \
    -subj /O=metatrader-docker/CN=localhost -out /config/ssl/cert.pem -keyout /config/ssl/cert.key > /dev/null 2>&1
  docker restart "$run-files" > /dev/null
  if ready files; then
    check "T20: a start in its last 30 days renews it" 825 "$(cert_days files)"
    check_true "T20: the log says so" logged files "[mt-cert] Renewed the desktop's own certificate"
  fi
fi
docker rm -f -v "$run-files" > /dev/null

echo "Uploads with the EA folder mounted (T18)"
# Mode 0777 allows container user (UID 1000) access regardless of host UID.
mkdir -m 0777 "$tmp/mql5"
start "$net" files-ro "${with_password[@]}" -e SELKIES_FILE_TRANSFERS=true -v "$tmp/mql5:/mql5:ro"
if ready files-ro; then
  check "T18: with the EA folder read-only, uploads go to MetaTrader's Experts folder" \
    "FILE_MANAGER_PATH=/config/.wine/drive_c/Program Files/MetaTrader 5/MQL5/Experts" \
    "$(selkies_env files-ro '^FILE_MANAGER_PATH=')"
fi
docker rm -f -v "$run-files-ro" > /dev/null
start "$net" files-ea "${with_password[@]}" -e SELKIES_FILE_TRANSFERS=true -v "$tmp/mql5:/mql5"
if ready files-ea; then
  t="$run-files-ea:3001"
  check "T18: with the EA folder writable, uploads go to its Experts" "FILE_MANAGER_PATH=/mql5/Experts" \
    "$(selkies_env files-ea '^FILE_MANAGER_PATH=')"
  check_true "T18: the log says so" logged files-ea "File transfers: upload,download, in /mql5/Experts."
  check "T18: upload into the EA folder" 200 \
    "$(code -u "$user:$password" -X POST -H "Origin: https://$t" -H 'X-Upload-Path: access-test.txt' \
      --data-binary @/etc/hostname "https://$t/api/upload")"
  check "T18: the upload is in the EA folder on the host" yes \
    "$([[ -f "$tmp/mql5/Experts/access-test.txt" ]] && echo yes || echo no)"
  # Clean up test files created by desktop user.
  docker exec "$run-files-ea" find /mql5 -mindepth 1 -delete
fi
docker rm -f -v "$run-files-ea" > /dev/null

echo "CUSTOM_PORT, PASSWORD and FILE_MANAGER_PATH (T3, warnings)"
start "$net" plain -e CUSTOM_PORT=3000 -e "PASSWORD=$password" -e FILE_MANAGER_PATH=/config/uploads
if ready plain; then
  check "T3: nothing on port 3000 with CUSTOM_PORT=3000" 000 "$(code "http://$run-plain:3000/")"
  check_true "CUSTOM_PORT is warned about" logged plain "CUSTOM_PORT is set, but there is no plain HTTP"
  check_true "PASSWORD given directly is warned about" logged plain "PASSWORD is set directly"
  check_true "FILE_MANAGER_PATH (removed) is ignored" \
    test "$(selkies_env plain '^FILE_MANAGER_PATH=')" != "FILE_MANAGER_PATH=/config/uploads"
  check_true "FILE_MANAGER_PATH is warned about" logged plain \
    "FILE_MANAGER_PATH is no longer read (removed in 2.0.0)"
  check "the login works with PASSWORD" 200 "$(code -u "$user:$password" "https://$run-plain:3001/")"
fi
docker rm -f -v "$run-plain" > /dev/null

# tls <name> [openssl s_client options]: returns s_client output for handshake and cipher inspection.
tls() {
  docker exec "$run-probe" sh -c "echo | openssl s_client -connect $run-$1:3001 ${2:-} 2>&1" || true
}

echo "A certificate of your own mounted in /config/ssl (T9)"
start "$net" tls "${with_password[@]}" "${own_cert[@]}"
if ready tls; then
  check_true "T9: the mounted certificate is served" grep -q 'subject=.*CN *= *mt-access-test' <<< "$(tls tls)"
  check_true "T9: TLS 1.2 accepted" grep -q '^New, TLSv1.2, Cipher is [A-Z]' <<< "$(tls tls -tls1_2)"
  check_true "T9: TLS 1.3 accepted" grep -q '^New, TLSv1.3, Cipher is [A-Z]' <<< "$(tls tls -tls1_3)"
  check_true "T9: TLS 1.1 refused" grep -q '^New, (NONE), Cipher is (NONE)' <<< "$(tls tls '-tls1_1 -cipher DEFAULT@SECLEVEL=0')"
  check_true "T9: the log says it's yours" logged tls "Certificate: yours, in /config/ssl."
  docker restart "$run-tls" > /dev/null
  if ready tls; then
    check_true "T9: still served after a restart" grep -q 'subject=.*CN *= *mt-access-test' <<< "$(tls tls)"
  fi
fi
docker rm -f -v "$run-tls" > /dev/null

echo "TLS_CERT_FILE and TLS_KEY_FILE, removed (T9)"
start "$net" tls-env "${with_password[@]}" \
  -v "$tmp/tls.crt:/run/secrets/tls.crt:ro" -v "$tmp/tls.key:/run/secrets/tls.key:ro" \
  -e TLS_CERT_FILE=/run/secrets/tls.crt -e TLS_KEY_FILE=/run/secrets/tls.key
if ready tls-env; then
  check_true "T9: the given certificate is ignored" grep -q 'subject=.*O *= *metatrader-docker' <<< "$(tls tls-env)"
  check_true "T9: the log says the container's own is served" logged tls-env \
    "Certificate: the container's own, in /config/ssl."
  check_true "T9: they're warned about" logged tls-env \
    "TLS_CERT_FILE and TLS_KEY_FILE are no longer read (removed in 2.0.0)"
fi
docker rm -f -v "$run-tls-env" > /dev/null

echo "A certificate of your own copied into /config/ssl, and an empty one (T20)"
start "$net" tls-copy "${with_password[@]}" \
  -v "$tmp/tls.crt:/run/secrets/tls.crt:ro" -v "$tmp/tls.key:/run/secrets/tls.key:ro"
if ready tls-copy; then
  # Copy certificate into /config/ssl and set abc:abc ownership.
  docker exec "$run-tls-copy" sh -c 'cp /run/secrets/tls.crt /config/ssl/cert.pem && cp /run/secrets/tls.key /config/ssl/cert.key && chown abc:abc /config/ssl/cert.pem /config/ssl/cert.key'
  own="$(docker exec "$run-tls-copy" sha256sum /config/ssl/cert.pem)"
  docker restart "$run-tls-copy" > /dev/null
  if ready tls-copy; then
    check "T20: a certificate of your own in /config/ssl is left alone" "$own" \
      "$(docker exec "$run-tls-copy" sha256sum /config/ssl/cert.pem)"
    # Simulate empty certificate files left after unmounting.
    docker exec "$run-tls-copy" sh -c ': > /config/ssl/cert.pem && : > /config/ssl/cert.key'
    docker restart "$run-tls-copy" > /dev/null
    if ready tls-copy; then
      check "T20: an empty cert.pem is replaced with the container's own" 825 "$(cert_days tls-copy)"
      check "T20: the log says it was made, at the first start and again now" 2 \
        "$(docker logs "$run-tls-copy" 2>&1 | grep -cF "[mt-cert] Made the desktop's own certificate" || true)"
    fi
  fi
fi
docker rm -f -v "$run-tls-copy" > /dev/null

echo "A link planted at /config/ssl (T24)"
# The desktop user plants /config/ssl as a link to /opt/mt, which holds no certificate: the
# start made one there, and gave /opt/mt to the desktop user. It needs a /config seeded before
# the start, so the container is created, filled and then started.
mkdir "$tmp/seed"
ln -s /opt/mt "$tmp/seed/ssl"
docker create --name "$run-ssl-link" --network "$net" "${hardening[@]}" "${with_password[@]}" "$image" > /dev/null
tar -C "$tmp/seed" -cf - ssl | docker cp - "$run-ssl-link:/config"
docker start "$run-ssl-link" > /dev/null
timeout 90 docker wait "$run-ssl-link" > /dev/null 2>&1 || true
check "T24: a link at /config/ssl stops the start" exited "$(docker inspect -f '{{.State.Status}}' "$run-ssl-link")"
check_true "T24: the log names the link" logged ssl-link "[mt-cert] ERROR: /config/ssl is a symbolic link"
check "T24: /opt/mt stays root's" "0/0" \
  "$(docker cp "$run-ssl-link:/opt/mt" - | tar -tvf - --numeric-owner | awk 'NR == 1 { print $2 }')"
docker rm -f -v "$run-ssl-link" > /dev/null

echo "A VPN sidecar's network (T11)"
docker run -d --name "$run-tailnet" --network "$net" --cap-add NET_ADMIN --memory 128m --entrypoint sh "$image" \
  -c 'ip link add tailscale0 type dummy && ip link set tailscale0 up && exec sleep infinity' > /dev/null
start "container:$run-tailnet" sidecar "${with_password[@]}"
if ready sidecar; then
  check_true "T11: a tailscale0 interface isn't taken for host networking" logged sidecar "Host networking: no"
  check "T11: reachable through the sidecar" 401 "$(code "https://$run-tailnet:3001/")"
fi
docker rm -f -v "$run-sidecar" "$run-tailnet" > /dev/null

echo "SUBFOLDER=/mt/ (T12), SELKIES_FILE_TRANSFERS=false (T8), MT_PYTHON=true, SELKIES_COMMAND_ENABLED=true (warning)"
start "$net" sub "${with_password[@]}" -e SUBFOLDER=/mt/ -e SELKIES_FILE_TRANSFERS=false -e MT_PYTHON=true -e SELKIES_COMMAND_ENABLED=true
if ready sub; then
  t="$run-sub:3001"
  check "T12: the desktop under /mt/" 200 "$(code -u "$user:$password" "https://$t/mt/")"
  check "T12: the stream under /mt/" 101 "$(ws "$t" /mt/api/websockets "https://$t")"
  check "T12: outside /mt/" 404 "$(code -u "$user:$password" "https://$t/")"
  check "T8: POST /api/upload with SELKIES_FILE_TRANSFERS=false" 403 \
    "$(code -u "$user:$password" -X POST -H "Origin: https://$t" -F 'file=@/etc/hostname' "https://$t/mt/api/upload")"
  check_true "T8: the log says file transfers: none" logged sub "File transfers: none."
  check_true "MT_PYTHON=true is logged" logged sub "Python: on (MT_PYTHON=true)."
  for _ in $(seq 1 60); do
    logged sub "step 1 of 4: creating the Wine prefix" && break
    sleep 1
  done
  check_true "MT_PYTHON=true: four install steps" logged sub "step 1 of 4: creating the Wine prefix"
  check_true "SELKIES_COMMAND_ENABLED=true is warned about" logged sub "WARNING: SELKIES_COMMAND_ENABLED=true"
fi
docker rm -f -v "$run-sub" > /dev/null

echo "A seccomp profile that blocks socketcall, as Docker 29.4.2's does"
start "$net" seccomp --security-opt "seccomp=$tmp/no-socketcall.json" "${with_password[@]}"
until_logged seccomp "Retrying in 60 s" || true
failures_before=$failures
check_true "Seccomp: the first install says Docker 29.4.2's profile stops it" \
  logged seccomp "as Docker 29.4.2's does"
if (( failures > failures_before )); then
  dump_log seccomp
fi
docker rm -f -v "$run-seccomp" > /dev/null

if [[ "$host_test" == yes ]]; then
  echo "Host networking (T15), on this machine's 127.0.0.1:3911"
  # The proxy on 127.0.0.1:9 (discard) refuses, so the first download (WebView2's, on the desktop
  # image) fails at once instead of reaching the internet. Wine's services then start (a Wine
  # program starts them, as MetaTrader would), so their abstract sockets are in the diff.
  before="$(host_listeners)"
  docker run -d --name "$run-host" --network host "${hardening[@]}" "${with_password[@]}" \
    -e CUSTOM_HTTPS_PORT=3911 -e https_proxy=http://127.0.0.1:9 "$image" > /dev/null
  if ! ready host; then
    : # ready recorded the failure
  elif ! until_logged host "the WebView2 download failed"; then
    fail "T15: no download attempt within 2 minutes"
  else
    docker exec -d -u abc "$run-host" wine notepad
    wine_services=no
    for _ in $(seq 1 60); do
      if docker exec "$run-host" pgrep -f 'rpcss\.exe' > /dev/null; then
        wine_services=yes
        break
      fi
      sleep 1
    done
    check "T15: Wine's services run" yes "$wine_services"
    after="$(host_listeners)"
    check_true "T15: the log warns about host networking" logged host "host networking: only nginx listens"
    check "T15: login on 127.0.0.1:3911" 401 \
      "$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 https://127.0.0.1:3911/ || true)"
    docker rm -f -v "$run-host" > /dev/null
    # What the container added is gone with it. A listener that's new but stays (another
    # container published a port meanwhile, a host service started) isn't the container's, so it's
    # left out: on a busy host it would fail the test at random.
    final="$(host_listeners)"
    added="$(comm -13 <(echo "$before") <(echo "$after") | comm -23 - <(echo "$final"))"
    check "T15: the only new listener on this machine (TCP, UDP)" "tcp 0100007F:0F47" \
      "$({ grep -E '^(tcp|udp)6? ' <<< "$added" || true; } | one_line)"
    check "T15: no new abstract Unix socket" "" \
      "$({ grep '^unix ' <<< "$added" || true; } | one_line)"
  fi
  docker rm -f -v "$run-host" > /dev/null 2>&1 || true
fi

echo
echo "$passes passed, $failures failed"
(( failures == 0 ))
