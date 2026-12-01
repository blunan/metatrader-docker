#!/usr/bin/env bash
# healthcheck.sh: Container healthcheck.
# Verifies terminal64.exe process is running and, on the desktop image, that the desktop/nginx
# responds on Unix socket. With MT_HEALTH=connected or trading, also checks MetaTrader's trading
# status in its journal.
set -euo pipefail

image="$(cat /etc/mt/image 2> /dev/null)" || image=desktop
running="MetaTrader is running, and the desktop answers"

# Match Wine Windows process path for terminal64.exe.
if ! pgrep -f '^[A-Za-z]:\\.*\\terminal64\.exe( |$)' > /dev/null; then
  echo "MetaTrader isn't running"
  exit 1
fi
if [[ "$image" == headless ]]; then
  running="MetaTrader is running"
else
  status="$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 \
    --unix-socket /run/mt/health.sock http://localhost/healthz)" || true
  if [[ "$status" != 200 ]]; then
    echo "the desktop doesn't answer (nginx's health check: ${status/#000/no answer})"
    exit 1
  fi
fi
# init-mt-access validated MT_HEALTH and wrote its level.
level="$(cat /run/mt/health-level 2> /dev/null)" || level=running
if [[ "$level" != connected && "$level" != trading ]]; then
  echo "ok: $running"
  exit 0
fi
# status.py runs as the desktop user, who owns its cursor; Docker allows the whole check 5 s.
rc=0
trading="$(timeout 3 s6-setuidgid abc /usr/bin/python3 -I /opt/mt/status.py --health "$level" 2> /dev/null)" || rc=$?
case "$rc" in
  0) echo "ok: ${running/, and/,}, $trading" ;;
  124)
    echo "MetaTrader's journal took longer than 3 s to read"
    exit 1
    ;;
  *)
    if [[ -z "$trading" ]]; then
      trading="MetaTrader's journal couldn't be read"
    fi
    echo "$trading"
    exit 1
    ;;
esac
