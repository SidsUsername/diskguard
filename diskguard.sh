#!/bin/sh
# diskguard - pause Transmission downloads and send a notification when the
# free space on a disk drops below a limit.
#
# POSIX sh (also runs on busybox ash / Alpine). Needs: curl, jq.
# Usage: diskguard [run|check|status|resume|test|health|help]

set -u

# --------------------------------------------------------------------------
# Configuration (environment variables, all optional)
# --------------------------------------------------------------------------
: "${WATCH_PATH:=/data}"        # directory on the disk to watch
: "${MIN_FREE_GB:=10}"          # pause downloads at or below this many GB free
: "${HYSTERESIS_GB:=5}"         # must climb above MIN_FREE_GB + this to re-arm/resume
: "${CHECK_INTERVAL:=30}"       # seconds between checks (minimum 5)
: "${AUTO_RESUME:=false}"       # resume paused torrents once space has recovered
: "${STOP_SEEDING:=false}"      # also pause seeding torrents (default: downloads only)
: "${TR_URL:=http://localhost:9091/transmission/rpc}"
: "${TR_USER:=}"
: "${TR_PASS:=}"
: "${TR_HOST_HEADER:=}"         # override Host header (rpc-host-whitelist workaround)
: "${NTFY_URL:=}"               # e.g. https://ntfy.sh/my-secret-topic
: "${NTFY_TOKEN:=}"             # optional bearer token for protected ntfy servers
: "${NTFY_PRIORITY:=high}"
: "${WEBHOOK_URL:=}"            # e.g. Home Assistant webhook (JSON POST)
: "${STATE_DIR:=/state}"        # persistent: remembers what we paused
: "${TMP_DIR:=/tmp}"            # scratch space

PAUSED_FILE="$STATE_DIR/paused_hashes"
ALERT_FLAG="$STATE_DIR/alert_sent"
HEARTBEAT="$TMP_DIR/diskguard.heartbeat"
REQ="$TMP_DIR/diskguard.req"
RPC_OUT="$TMP_DIR/diskguard.out"
RPC_HDR="$TMP_DIR/diskguard.hdr"
RPC_ERRF="$TMP_DIR/diskguard.curlerr"
LIST_FILE="$TMP_DIR/diskguard.list"
HOOK_FILE="$TMP_DIR/diskguard.webhook"
NOTE_ERRF="$TMP_DIR/diskguard.notifyerr"

SID=""          # Transmission session id (kept between calls)
RPC_ERR=""      # human readable reason of the last failed RPC call
CUR_GB="0"      # free space in GB (one decimal) from the last check
RESUMED=0       # number of torrents resumed by the last resume_paused

# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------
ts()  { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '%s [diskguard] %s\n' "$(ts)" "$*"; }
err() { printf '%s [diskguard] ERROR: %s\n' "$(ts)" "$*" >&2; }
die() { err "$*"; exit 1; }

is_uint() {
  case ${1:-} in
    '' | *[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

# Log a problem only once until it clears, so a 30 s loop does not spam logs.
warn_once() {
  _k=$1
  shift
  if [ ! -f "$TMP_DIR/diskguard.warn.$_k" ]; then
    : > "$TMP_DIR/diskguard.warn.$_k"
    log "WARNING: $*"
  fi
}
clear_warn() {
  if [ -f "$TMP_DIR/diskguard.warn.$1" ]; then
    rm -f "$TMP_DIR/diskguard.warn.$1"
    log "OK again: $2"
  fi
}

validate_config() {
  is_uint "$MIN_FREE_GB"    || die "MIN_FREE_GB must be a whole number (got '$MIN_FREE_GB')"
  is_uint "$HYSTERESIS_GB"  || die "HYSTERESIS_GB must be a whole number (got '$HYSTERESIS_GB')"
  is_uint "$CHECK_INTERVAL" || die "CHECK_INTERVAL must be a whole number of seconds (got '$CHECK_INTERVAL')"
  [ "$CHECK_INTERVAL" -ge 5 ] || die "CHECK_INTERVAL must be at least 5 seconds"
  case $AUTO_RESUME in true | false) ;; *) die "AUTO_RESUME must be 'true' or 'false' (got '$AUTO_RESUME')" ;; esac
  case $STOP_SEEDING in true | false) ;; *) die "STOP_SEEDING must be 'true' or 'false' (got '$STOP_SEEDING')" ;; esac
  case $TR_URL in http://* | https://*) ;; *) die "TR_URL must start with http:// or https:// (got '$TR_URL')" ;; esac
  command -v curl > /dev/null 2>&1 || die "curl is required but not installed"
  command -v jq > /dev/null 2>&1 || die "jq is required but not installed"
  [ -d "$WATCH_PATH" ] || die "WATCH_PATH '$WATCH_PATH' does not exist - mount the disk you want to watch into the container"
  mkdir -p "$STATE_DIR" "$TMP_DIR" 2> /dev/null
  [ -w "$STATE_DIR" ] || die "STATE_DIR '$STATE_DIR' is not writable"
  [ -w "$TMP_DIR" ] || die "TMP_DIR '$TMP_DIR' is not writable"
}

# --------------------------------------------------------------------------
# Disk space
# --------------------------------------------------------------------------
# Prints free space in KiB for WATCH_PATH. Non-zero exit if it cannot be read.
free_kb() {
  _kb=$(df -Pk "$WATCH_PATH" 2> /dev/null | awk 'NR==2 {print $4}')
  is_uint "$_kb" || return 1
  printf '%s\n' "$_kb"
}

fmt_gb() { awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }

warn_if_container_fs() {
  _fs=$(df -Pk "$WATCH_PATH" 2> /dev/null | awk 'NR==2 {print $1}')
  case $_fs in
    overlay | overlayfs | rootfs)
      log "WARNING: $WATCH_PATH is on the container's own filesystem ($_fs), not a mounted host disk."
      log "WARNING: Mount the disk that holds your downloads, e.g. '- /path/on/host:$WATCH_PATH:ro'."
      ;;
  esac
}

# --------------------------------------------------------------------------
# Transmission RPC (JSON over HTTP, with the X-Transmission-Session-Id dance)
# --------------------------------------------------------------------------
# Sends the JSON request stored in $REQ. Response body -> $RPC_OUT.
# NOTE: never call this inside $( ) - SID and RPC_ERR must survive the call.
rpc_send() {
  RPC_ERR=""
  _attempt=0
  while [ "$_attempt" -lt 2 ]; do
    _attempt=$((_attempt + 1))
    set -- -sS --max-time 20 -o "$RPC_OUT" -D "$RPC_HDR" -w '%{http_code}' \
      -H 'Content-Type: application/json' \
      -H "X-Transmission-Session-Id: $SID" \
      --data-binary "@$REQ"
    [ -n "$TR_USER" ] && set -- "$@" -u "$TR_USER:$TR_PASS"
    [ -n "$TR_HOST_HEADER" ] && set -- "$@" -H "Host: $TR_HOST_HEADER"
    if ! _code=$(curl "$@" "$TR_URL" 2> "$RPC_ERRF"); then
      RPC_ERR="cannot reach $TR_URL ($(tr -d '\n' < "$RPC_ERRF"))"
      return 1
    fi
    case $_code in
      200)
        if jq -e '.result == "success"' "$RPC_OUT" > /dev/null 2>&1; then
          return 0
        fi
        _res=$(jq -r '.result // empty' "$RPC_OUT" 2> /dev/null)
        RPC_ERR="unexpected reply (${_res:-not a Transmission RPC response, is TR_URL correct?})"
        return 1
        ;;
      409)
        SID=$(grep -i '^x-transmission-session-id:' "$RPC_HDR" | tail -n 1 | cut -d' ' -f2 | tr -d '\r\n')
        ;; # retry with the new session id
      401)
        RPC_ERR="authentication failed (check TR_USER / TR_PASS)"
        return 1
        ;;
      403 | 421)
        RPC_ERR="Transmission refused the request (HTTP $_code): hostname not in rpc-host-whitelist or IP not in rpc-whitelist, see README"
        return 1
        ;;
      *)
        RPC_ERR="unexpected HTTP status $_code from $TR_URL"
        return 1
        ;;
    esac
  done
  RPC_ERR="could not negotiate a Transmission session id"
  return 1
}

# Transmission torrent status codes: 0 stopped, 1/2 verifying, 3 queued to
# download, 4 downloading, 5 queued to seed, 6 seeding.
want_statuses() {
  if [ "$STOP_SEEDING" = "true" ]; then printf '[3,4,5,6]'; else printf '[3,4]'; fi
}

# Writes the hashes of torrents that should be held back to $LIST_FILE.
list_running() {
  printf '%s' '{"method":"torrent-get","arguments":{"fields":["hashString","status"]}}' > "$REQ"
  rpc_send || return 1
  if ! jq -r --argjson st "$(want_statuses)" \
    '.arguments.torrents[] | select(.status as $s | $st | any(. == $s)) | .hashString' \
    "$RPC_OUT" > "$LIST_FILE" 2> /dev/null; then
    RPC_ERR="could not parse the torrent list"
    return 1
  fi
}

# Stops every running download and remembers which ones we stopped.
pause_downloads() {
  list_running || return 1
  [ -s "$LIST_FILE" ] || return 0
  _n=$(wc -l < "$LIST_FILE" | tr -d ' ')
  if { cat "$PAUSED_FILE" 2> /dev/null; cat "$LIST_FILE"; } | sed '/^$/d' | sort -u > "$PAUSED_FILE.tmp" 2> /dev/null \
    && mv "$PAUSED_FILE.tmp" "$PAUSED_FILE" 2> /dev/null; then
    clear_warn state "can write to $STATE_DIR again"
  else
    warn_once state "cannot write to $STATE_DIR, the list of paused torrents may be incomplete"
  fi
  jq -Rnc '{method:"torrent-stop",arguments:{ids:[inputs]}}' < "$LIST_FILE" > "$REQ"
  rpc_send || return 1
  log "stopped $_n torrent(s)"
}

# Starts only the torrents that diskguard itself stopped earlier.
resume_paused() {
  RESUMED=0
  [ -s "$PAUSED_FILE" ] || return 0
  _n=$(wc -l < "$PAUSED_FILE" | tr -d ' ')
  jq -Rnc '{method:"torrent-start",arguments:{ids:[inputs]}}' < "$PAUSED_FILE" > "$REQ" || return 1
  rpc_send || return 1
  rm -f "$PAUSED_FILE"
  RESUMED=$_n
  log "resumed $_n torrent(s)"
}

paused_count() {
  if [ -s "$PAUSED_FILE" ]; then wc -l < "$PAUSED_FILE" | tr -d ' '; else printf '0'; fi
}

# --------------------------------------------------------------------------
# Notifications (ntfy and/or generic JSON webhook, e.g. Home Assistant)
# --------------------------------------------------------------------------
send_ntfy() { # title message priority tags
  set -- -fsS --max-time 15 -H "Title: $1" -H "Priority: $3" -H "Tags: $4" -d "$2"
  [ -n "$NTFY_TOKEN" ] && set -- "$@" -H "Authorization: Bearer $NTFY_TOKEN"
  curl "$@" "$NTFY_URL" > /dev/null
}

send_webhook() { # event title message
  jq -n --arg event "$1" --arg title "$2" --arg message "$3" --arg path "$WATCH_PATH" \
    --argjson free_gb "$CUR_GB" --argjson min_free_gb "$MIN_FREE_GB" \
    '{event:$event,title:$title,message:$message,path:$path,free_gb:$free_gb,min_free_gb:$min_free_gb}' > "$HOOK_FILE" || return 1
  curl -fsS --max-time 15 -H 'Content-Type: application/json' --data-binary "@$HOOK_FILE" "$WEBHOOK_URL" > /dev/null
}

# notify EVENT TITLE MESSAGE NTFY_PRIORITY NTFY_TAGS
# Succeeds if at least one configured channel accepted it (or none is configured).
notify() {
  _cfg=0
  _ok=0
  if [ -n "$NTFY_URL" ]; then
    _cfg=1
    if send_ntfy "$2" "$3" "$4" "$5" 2> "$NOTE_ERRF"; then
      _ok=1
      clear_warn ntfy "ntfy notifications work again"
    else
      warn_once ntfy "ntfy notification failed: $(tr -d '\n' < "$NOTE_ERRF")"
    fi
  fi
  if [ -n "$WEBHOOK_URL" ]; then
    _cfg=1
    if send_webhook "$1" "$2" "$3" 2> "$NOTE_ERRF"; then
      _ok=1
      clear_warn webhook "webhook notifications work again"
    else
      warn_once webhook "webhook notification failed: $(tr -d '\n' < "$NOTE_ERRF")"
    fi
  fi
  [ "$_cfg" -eq 0 ] && return 0
  [ "$_ok" -eq 1 ]
}

# --------------------------------------------------------------------------
# One check cycle
# --------------------------------------------------------------------------
handle_low() {
  if pause_downloads; then
    clear_warn tr "Transmission is reachable again"
    _pause_msg="Transmission downloads were paused."
  else
    warn_once tr "cannot pause Transmission: $RPC_ERR"
    _pause_msg="WARNING: could not pause Transmission ($RPC_ERR)."
  fi
  if [ ! -f "$ALERT_FLAG" ]; then
    log "LOW DISK: ${CUR_GB} GB free on $WATCH_PATH (limit ${MIN_FREE_GB} GB)"
    if [ "$AUTO_RESUME" = "true" ]; then
      _next="Downloads resume automatically once more than $((MIN_FREE_GB + HYSTERESIS_GB)) GB are free."
    else
      _next="Free up space, then resume with: docker exec diskguard diskguard resume"
    fi
    if notify low "Server maintenance needed" \
      "Only ${CUR_GB} GB free on ${WATCH_PATH} (limit ${MIN_FREE_GB} GB). ${_pause_msg} ${_next}" \
      "$NTFY_PRIORITY" "warning,floppy_disk"; then
      : > "$ALERT_FLAG" 2> /dev/null || warn_once state "cannot write to $STATE_DIR, alert may repeat"
    fi
  fi
}

handle_ok() {
  _recovered=0
  if [ -f "$ALERT_FLAG" ]; then
    rm -f "$ALERT_FLAG"
    _recovered=1
    log "disk space recovered: ${CUR_GB} GB free on $WATCH_PATH"
  fi
  if [ "$AUTO_RESUME" = "true" ] && [ -s "$PAUSED_FILE" ]; then
    if resume_paused; then
      clear_warn tr "Transmission is reachable again"
      notify recovered "Disk space recovered" \
        "${CUR_GB} GB free on ${WATCH_PATH}. Resumed ${RESUMED} torrent(s)." default "white_check_mark" || true
    else
      warn_once tr "cannot resume Transmission torrents: $RPC_ERR (will retry)"
    fi
  elif [ "$_recovered" -eq 1 ] && [ -s "$PAUSED_FILE" ]; then
    log "$(paused_count) torrent(s) stay stopped. Resume them with: docker exec diskguard diskguard resume"
  fi
}

check_once() {
  if ! _kb=$(free_kb); then
    warn_once df "cannot read free space of $WATCH_PATH, skipping check (torrents left untouched)"
    return 0
  fi
  clear_warn df "reading free space of $WATCH_PATH works again"
  CUR_GB=$(fmt_gb "$_kb")
  _low_kb=$((MIN_FREE_GB * 1048576))
  _high_kb=$(((MIN_FREE_GB + HYSTERESIS_GB) * 1048576))
  if [ "$_kb" -le "$_low_kb" ]; then
    handle_low
  elif [ "$_kb" -gt "$_high_kb" ]; then
    handle_ok
  fi
  # between the two limits: do nothing (hysteresis band)
}

# --------------------------------------------------------------------------
# Commands
# --------------------------------------------------------------------------
cmd_run() {
  validate_config
  trap 'log "shutting down"; exit 0' TERM INT
  _chan=""
  [ -n "$NTFY_URL" ] && _chan="ntfy "
  [ -n "$WEBHOOK_URL" ] && _chan="${_chan}webhook"
  log "started: watching $WATCH_PATH, pause at <= ${MIN_FREE_GB} GB free, re-arm above $((MIN_FREE_GB + HYSTERESIS_GB)) GB, every ${CHECK_INTERVAL}s"
  log "notifications: ${_chan:-NONE configured (set NTFY_URL and/or WEBHOOK_URL)}; auto-resume: $AUTO_RESUME; pause seeding: $STOP_SEEDING"
  warn_if_container_fs
  if [ -s "$PAUSED_FILE" ]; then
    log "$(paused_count) torrent(s) are still paused from an earlier run"
  fi
  printf '%s' '{"method":"session-get"}' > "$REQ"
  if rpc_send; then
    log "connected to Transmission $(jq -r '.arguments.version // "?"' "$RPC_OUT" 2> /dev/null)"
  else
    warn_once tr "cannot talk to Transmission yet: $RPC_ERR"
  fi
  while :; do
    date +%s > "$HEARTBEAT"
    check_once
    sleep "$CHECK_INTERVAL" &
    wait $!
  done
}

cmd_check() {
  validate_config
  check_once
}

cmd_status() {
  validate_config
  if _kb=$(free_kb); then
    printf 'Watching       : %s\n' "$WATCH_PATH"
    printf 'Free space     : %s GB (pause at <= %s GB, re-arm above %s GB)\n' \
      "$(fmt_gb "$_kb")" "$MIN_FREE_GB" "$((MIN_FREE_GB + HYSTERESIS_GB))"
  else
    printf 'Free space     : unknown (cannot read %s)\n' "$WATCH_PATH"
  fi
  if [ -f "$ALERT_FLAG" ]; then _al="yes (low-space alert already sent)"; else _al="no"; fi
  printf 'Alert sent     : %s\n' "$_al"
  printf 'Paused by us   : %s torrent(s)\n' "$(paused_count)"
  printf 'Auto resume    : %s\n' "$AUTO_RESUME"
  printf '%s' '{"method":"torrent-get","arguments":{"fields":["status"]}}' > "$REQ"
  if rpc_send; then
    printf 'Transmission   : reachable - %s\n' "$(jq -r '[.arguments.torrents[].status] |
      "\(map(select(. == 3 or . == 4)) | length) downloading/queued, \(map(select(. == 5 or . == 6)) | length) seeding, \(map(select(. == 0)) | length) stopped"' "$RPC_OUT")"
  else
    printf 'Transmission   : NOT reachable - %s\n' "$RPC_ERR"
  fi
}

cmd_resume() {
  validate_config
  if _kb=$(free_kb) && [ "$_kb" -le $((MIN_FREE_GB * 1048576)) ]; then
    log "WARNING: only $(fmt_gb "$_kb") GB free, torrents will be paused again within ${CHECK_INTERVAL}s unless you free up space"
  fi
  if [ ! -s "$PAUSED_FILE" ]; then
    log "nothing to resume (diskguard has not paused any torrents)"
    exit 0
  fi
  if resume_paused; then
    exit 0
  fi
  die "could not resume torrents: $RPC_ERR"
}

cmd_test() {
  validate_config
  [ -n "$NTFY_URL$WEBHOOK_URL" ] || die "no notification channel configured (set NTFY_URL and/or WEBHOOK_URL)"
  if _kb=$(free_kb); then CUR_GB=$(fmt_gb "$_kb"); fi
  if notify test "diskguard test" "Test notification from diskguard. ${CUR_GB} GB free on ${WATCH_PATH}." default "white_check_mark"; then
    log "test notification sent"
  else
    die "test notification failed (see warnings above)"
  fi
}

cmd_health() {
  is_uint "$CHECK_INTERVAL" || exit 1
  _hb=$(cat "$HEARTBEAT" 2> /dev/null) || exit 1
  is_uint "$_hb" || exit 1
  _now=$(date +%s)
  # one cycle can take ~70 s in a full outage (RPC and notification timeouts)
  [ $((_now - _hb)) -le $((CHECK_INTERVAL * 3 + 120)) ]
}

usage() {
  cat << 'USAGE'
diskguard - pause Transmission and notify when disk space runs low

Commands:
  run      watch the disk forever (default)
  check    run a single check and exit
  status   show free space, alert state and Transmission connectivity
  resume   start the torrents that diskguard paused
  test     send a test notification
  health   exit 0 if the watch loop is alive (used by Docker HEALTHCHECK)

Configuration is done with environment variables, see the README.
USAGE
}

case ${1:-run} in
  run) cmd_run ;;
  check) cmd_check ;;
  status) cmd_status ;;
  resume) cmd_resume ;;
  test) cmd_test ;;
  health) cmd_health ;;
  help | -h | --help) usage ;;
  *)
    usage >&2
    exit 2
    ;;
esac
