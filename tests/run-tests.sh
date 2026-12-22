#!/usr/bin/env bash
# Test-suite for diskguard.sh using a fake Transmission server and a fake df.
# Usage: tests/run-tests.sh            (uses `sh`)
#        SH="busybox sh" tests/run-tests.sh
# Needs: bash, curl, jq, python3
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SH=${SH:-sh}
SCRIPT="$ROOT/diskguard.sh"
WORK=$(mktemp -d)
PASS=0
FAIL=0

cleanup() { [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2> /dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

python3 "$ROOT/tests/mock_transmission.py" "$WORK/port" &
MOCK_PID=$!
for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
PORT=$(cat "$WORK/port")
MOCK="http://127.0.0.1:$PORT"

export PATH="$ROOT/tests/bin:$PATH"
# Some busybox builds always run their built-in df (SH_STANDALONE) and ignore PATH,
# so for busybox only, point the script's df calls at the fake binary explicitly.
case $SH in
  busybox*)
    export DF_BIN="$ROOT/tests/bin/df"
    SCRIPT="$WORK/diskguard.busybox.sh"
    # shellcheck disable=SC2016
    sed 's/df -Pk/"$DF_BIN" -Pk/' "$ROOT/diskguard.sh" > "$SCRIPT"
    ;;
esac
export FAKE_DF_FILE="$WORK/df"
export WATCH_PATH="$WORK/watch"; mkdir -p "$WATCH_PATH"
export MIN_FREE_GB=10 HYSTERESIS_GB=5
export TR_URL="$MOCK/transmission/rpc" NTFY_URL="$MOCK/ntfy" WEBHOOK_URL="$MOCK/webhook"
export AUTO_RESUME=false STOP_SEEDING=false
unset TR_USER TR_PASS TR_HOST_HEADER NTFY_TOKEN

ctl()   { curl -fsS -X POST -d "$1" "$MOCK/_control" > /dev/null; }
state() { curl -fsS "$MOCK/_state"; }
q()     { state | jq -r "$1"; }
set_gb() { echo $(($1 * 1048576)) > "$FAKE_DF_FILE"; }
run()   { $SH "$SCRIPT" "$@" > "$WORK/last.out" 2>&1; }
status_of() { q ".torrents[] | select(.hashString==\"$1\") | .status"; }
n_notes() { q "[.notifications[] | select(.channel==\"${1:-ntfy}\")] | length"; }

reset() {
  rm -rf "$WORK/state" "$WORK/tmp"
  export STATE_DIR="$WORK/state" TMP_DIR="$WORK/tmp"
  mkdir -p "$STATE_DIR" "$TMP_DIR"
  set_gb 100
  ctl '{"notifications":[],"failed":{"ntfy":0,"webhook":0},"fail_next":{"ntfy":0,"webhook":0},"auth":null,"require_host":null,
        "torrents":[
          {"hashString":"dl1","status":4,"complete":false},
          {"hashString":"dl2","status":3,"complete":false},
          {"hashString":"seed1","status":6,"complete":true},
          {"hashString":"manual","status":0,"complete":false}]}'
}

check() { # description, actual, expected
  if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$3" "$2"; fi
}
check_contains() { # description, file, text
  if grep -qF -- "$3" "$2"; then PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL %s (missing "%s")\n--- output ---\n%s\n--------------\n' "$1" "$3" "$(cat "$2")"; fi
}

echo "shell under test: $SH"

echo "[1] healthy disk does nothing"
reset; run check
check "exit code 0" "$?" 0
check "downloading torrent untouched" "$(status_of dl1)" 4
check "no notification" "$(n_notes ntfy)" 0

echo "[2] low disk pauses downloads only and notifies once"
reset; set_gb 9; run check
check "downloading stopped" "$(status_of dl1)" 0
check "queued download stopped" "$(status_of dl2)" 0
check "seeding left alone" "$(status_of seed1)" 6
check "manually stopped one stays stopped" "$(status_of manual)" 0
check "paused list has the two we stopped" "$(sort "$STATE_DIR/paused_hashes" | tr '\n' ' ')" "dl1 dl2 "
check "one ntfy notification" "$(n_notes ntfy)" 1
check "one webhook notification" "$(n_notes webhook)" 1
check "ntfy title" "$(q '[.notifications[]|select(.channel=="ntfy")][0].title')" "Server maintenance needed"
check "ntfy priority" "$(q '[.notifications[]|select(.channel=="ntfy")][0].priority')" "high"
check "webhook event" "$(q '[.notifications[]|select(.channel=="webhook")][0].event')" "low"
check "webhook free_gb is a number" "$(q '[.notifications[]|select(.channel=="webhook")][0].free_gb|type')" "number"

echo "[3] still low: no repeat notification, new downloads get stopped too"
ctl "{\"torrents\":$(state | jq -c '.torrents + [{"hashString":"new1","status":4,"complete":false}]')}"
run check
check "new download stopped" "$(status_of new1)" 0
check "still one ntfy notification" "$(n_notes ntfy)" 1
check "new one remembered" "$(grep -c new1 "$STATE_DIR/paused_hashes")" 1

echo "[4] hysteresis band (12 GB) does nothing, alert stays armed-off"
set_gb 12; run check
check "no extra notification" "$(n_notes ntfy)" 1
check "alert flag kept" "$([ -f "$STATE_DIR/alert_sent" ] && echo yes || echo no)" yes
check "torrents stay stopped" "$(status_of dl1)" 0

echo "[5] recovery without auto-resume re-arms, keeps torrents stopped"
set_gb 20; run check
check "alert flag cleared" "$([ -f "$STATE_DIR/alert_sent" ] && echo yes || echo no)" no
check "dl1 still stopped" "$(status_of dl1)" 0
check "paused list retained" "$(wc -l < "$STATE_DIR/paused_hashes" | tr -d ' ')" 3
run resume
check "resume exit code" "$?" 0
check "dl1 resumed (downloading)" "$(status_of dl1)" 4
check "dl2 resumed" "$(status_of dl2)" 4
check "manually stopped torrent NOT resumed" "$(status_of manual)" 0
check "paused list removed" "$([ -f "$STATE_DIR/paused_hashes" ] && echo yes || echo no)" no
set_gb 8; run check
check "second low event notifies again" "$(n_notes ntfy)" 2

echo "[6] AUTO_RESUME=true"
reset; export AUTO_RESUME=true
set_gb 9; run check
check "paused" "$(status_of dl1)" 0
set_gb 12; run check
check "band: not resumed yet" "$(status_of dl1)" 0
set_gb 40; run check
check "resumed after recovery" "$(status_of dl1)" 4
check "manual stays stopped" "$(status_of manual)" 0
check "recovered webhook sent" "$(q '[.notifications[]|select(.channel=="webhook" and .event=="recovered")]|length')" 1
export AUTO_RESUME=false

echo "[7] STOP_SEEDING=true also stops seeding"
reset; export STOP_SEEDING=true; set_gb 9; run check
check "seeding stopped" "$(status_of seed1)" 0
export STOP_SEEDING=false

echo "[8] broken df must not touch torrents"
reset; echo fail > "$FAKE_DF_FILE"; run check
check "exit code 0" "$?" 0
check "downloading untouched" "$(status_of dl1)" 4
check "warning logged" "$(grep -c 'cannot read free space' "$WORK/last.out")" 1

echo "[9] Transmission unreachable: still alerts, says it could not pause"
reset; set_gb 9
TR_URL="http://127.0.0.1:1/transmission/rpc" run check
check "exit code 0" "$?" 0
check "notification sent" "$(n_notes ntfy)" 1
check "message admits failure" "$(q '[.notifications[]|select(.channel=="ntfy")][0].message' | grep -c 'could not pause')" 1

echo "[10] failed notification is retried"
reset; set_gb 9; export WEBHOOK_URL_SAVED=$WEBHOOK_URL; unset WEBHOOK_URL
ctl '{"fail_next":{"ntfy":1,"webhook":0}}'
run check
check "first attempt failed" "$(q .failed.ntfy)" 1
check "no flag yet" "$([ -f "$STATE_DIR/alert_sent" ] && echo yes || echo no)" no
run check
check "retry delivered" "$(n_notes ntfy)" 1
check "flag set after success" "$([ -f "$STATE_DIR/alert_sent" ] && echo yes || echo no)" yes
export WEBHOOK_URL=$WEBHOOK_URL_SAVED

echo "[11] RPC authentication"
reset; set_gb 9; ctl '{"auth":"sid:secret"}'
TR_USER=sid TR_PASS=wrong run check
check "wrong password: nothing stopped" "$(status_of dl1)" 4
check "wrong password: reason in alert" "$(q '[.notifications[]|select(.channel=="ntfy")][0].message' | grep -c 'authentication failed')" 1
reset; set_gb 9; ctl '{"auth":"sid:secret"}'
TR_USER=sid TR_PASS=secret run check
check "right password: stopped" "$(status_of dl1)" 0

echo "[12] host whitelist workaround"
reset; set_gb 9; ctl '{"require_host":"tr.example"}'
run check
check "421 leaves torrents running" "$(status_of dl1)" 4
check_contains "421 explained in alert" "$WORK/last.out" "HTTP 421"
reset; set_gb 9; ctl '{"require_host":"tr.example"}'
TR_HOST_HEADER=tr.example run check
check "with TR_HOST_HEADER it works" "$(status_of dl1)" 0

echo "[13] config validation"
reset
CHECK_INTERVAL=abc run check; check "bad CHECK_INTERVAL rejected" "$?" 1
check_contains "message names the variable" "$WORK/last.out" "CHECK_INTERVAL"
CHECK_INTERVAL=2 run check; check "interval < 5 rejected" "$?" 1
MIN_FREE_GB=ten run check; check "bad MIN_FREE_GB rejected" "$?" 1
AUTO_RESUME=maybe run check; check "bad AUTO_RESUME rejected" "$?" 1
WATCH_PATH=/does/not/exist run check; check "missing WATCH_PATH rejected" "$?" 1
run bogus; check "unknown command exits 2" "$?" 2

echo "[14] health command"
reset
run health; check "no heartbeat -> unhealthy" "$?" 1
date +%s > "$TMP_DIR/diskguard.heartbeat"; run health; check "fresh heartbeat -> healthy" "$?" 0
echo $(($(date +%s) - 1000)) > "$TMP_DIR/diskguard.heartbeat"; run health; check "stale heartbeat -> unhealthy" "$?" 1

echo "[15] status and test commands"
reset; run status; check "status exit code" "$?" 0
check_contains "status shows free space" "$WORK/last.out" "Free space"
check_contains "status shows Transmission reachable" "$WORK/last.out" "reachable - 2 downloading/queued"
run test; check "test exit code" "$?" 0
check "test event delivered to webhook" "$(q '[.notifications[]|select(.event=="test")]|length')" 1
(unset NTFY_URL WEBHOOK_URL; run test; check "test without channel fails" "$?" 1)

echo "[16] run loop: starts, works, stops quickly on SIGTERM"
reset; set_gb 9
CHECK_INTERVAL=5 $SH "$SCRIPT" run > "$WORK/loop.out" 2>&1 &
LOOP=$!
sleep 2
check "loop paused downloads" "$(status_of dl1)" 0
check "heartbeat written" "$([ -s "$TMP_DIR/diskguard.heartbeat" ] && echo yes || echo no)" yes
$SH "$SCRIPT" health; check "health passes while running" "$?" 0
kill -TERM $LOOP; start=$(date +%s); wait $LOOP; rc=$?
check "exit code 0 on SIGTERM" "$rc" 0
check "stopped within 2s" "$(( $(date +%s) - start <= 2 ))" 1
check_contains "startup log shows Transmission version" "$WORK/loop.out" "connected to Transmission 4.0.5"

echo "[17] ntfy bearer token is sent"
reset; set_gb 9; NTFY_TOKEN=tk_secret run check
check "Authorization header" "$(q '[.notifications[]|select(.channel=="ntfy")][0].auth')" "Bearer tk_secret"

echo
echo "passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ]
