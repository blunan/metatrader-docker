#!/usr/bin/with-contenv bash
# shellcheck shell=bash
# stop-terminal.sh: Gracefully stops MetaTrader during s6 container shutdown.
# Requests a clean exit via taskkill so charts and settings persist (up to 20s).
# Restores pre-exit Config/accounts.dat to prevent Wine corruption on restart.
set -euo pipefail

log_file=/config/log/mt/run-terminal.log
mt_process='^[A-Za-z]:\\.*\\terminal64\.exe( |$)'
accounts="${WINEPREFIX:-/config/.wine}/drive_c/Program Files/MetaTrader 5/Config/accounts.dat"

# Log to run-terminal.log if the desktop user can write it, else stdout. Root opens nothing under
# /config for writing: that user owns it and could swap in a link between the check and the write,
# which root's rights would follow. The log is appended as that user instead (tee, and bash for
# taskkill's output); stdout is root's own, inherited.
to_file=no
if s6-setuidgid abc touch "$log_file" 2> /dev/null; then
  to_file=yes
fi
log() {
  local line
  line="$(printf '%s [mt-stop] %s' "$(date -u +%FT%TZ)" "$*")"
  if [[ "$to_file" == yes ]] &&
    printf '%s\n' "$line" | s6-setuidgid abc tee -a "$log_file" > /dev/null 2>&1; then
    return 0
  fi
  printf '%s\n' "$line"
}
now_us() { echo "${EPOCHREALTIME//[!0-9]/}"; }

timeout_s=20

# Inhibit run-terminal.sh from restarting MetaTrader during shutdown.
touch /run/mt/stopping

if ! pid="$(pgrep -o -f "$mt_process")"; then
  log "MetaTrader isn't running"
  exit 0
fi
saved=no
if [[ -f "$accounts" ]] && s6-setuidgid abc cp -p "$accounts" "$accounts.mt-stop"; then
  saved=yes
fi
log "asking MetaTrader (pid $pid) to close"
started="$(now_us)"
# Graceful close request (equivalent to File > Exit).
taskkill() {
  # The script is the desktop user's shell's to expand, not this one's.
  # shellcheck disable=SC2016
  s6-setuidgid abc bash -c '
    if [[ "$2" == yes ]] && { : >> "$1"; } 2> /dev/null; then
      exec timeout 10 wine taskkill /im terminal64.exe >> "$1" 2>&1
    fi
    exec timeout 10 wine taskkill /im terminal64.exe 2>&1' _ "$log_file" "$to_file"
}
taskkill || log "taskkill failed; waiting anyway"
closed=yes
while kill -0 "$pid" 2> /dev/null; do
  if (( $(now_us) - started > timeout_s * 1000000 )); then
    closed=no
    break
  fi
  sleep 0.2
done
if [[ "$closed" == yes ]]; then
  tenths=$((($(now_us) - started) / 100000))
  log "MetaTrader closed in $((tenths / 10)).$((tenths % 10)) s"
else
  log "MetaTrader didn't close within $timeout_s s; stopping unsaved with container"
fi
if [[ "$saved" == yes ]] && s6-setuidgid abc mv -f "$accounts.mt-stop" "$accounts"; then
  log "restored Config/accounts.dat from before shutdown for clean restart login"
fi
