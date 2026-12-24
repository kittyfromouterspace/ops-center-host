#!/bin/sh
# procsup: background process supervisor for a guest VM (B-46).
#
# Pushed into the VM by the host agent (Fusebox.Processes) as /run/ops/procsup
# together with one launcher and one settings file per declared process:
#
#   $ROOT/procs.d/<name>.cmd    launcher: sources /etc/app.env, cd, exec argv
#   $ROOT/procs.d/<name>.conf   N= START= STOP= SIG= GEN= RUNUSER=  (validated
#                               by the host: integers, enum tokens, user name)
#   $ROOT/procs.d/.hash         spec hash, reported back
#
# Commands:
#   procsup run        the supervisor (started detached by the host)
#   procsup reload     re-read procs.d (signal USR1 to the running supervisor)
#   procsup stop-all   graceful stop of every process, then the supervisor exits
#
# Rules: a run FAILS when it exits non-zero or within START seconds. A clean
# exit (0) after START seconds is a normal restart (queue workers do that with
# --max-time / --max-jobs) and never counts. FLAP_COUNT failed runs within
# FLAP_WINDOW seconds mark the instance flapping; restarts after a short run
# back off from BACKOFF_BASE doubling to BACKOFF_MAX. Stop: SIG, wait STOP
# seconds, SIGKILL. Process output goes to /dev/null: apps log through their
# own logger, the platform stores none of it.
#
# Signals: USR1 reloads, TERM stops (HUP is unusable: a supervisor started
# under nohup inherits it ignored, and POSIX sh cannot trap it then).

ROOT=${PROCSUP_ROOT:-/run/ops}
D="$ROOT/procs.d"
S="$ROOT/procs"
PIDF="$ROOT/procsup.pid"
BACKOFF_BASE=${PROCSUP_BACKOFF_BASE:-5}
BACKOFF_MAX=${PROCSUP_BACKOFF_MAX:-60}
FLAP_COUNT=${PROCSUP_FLAP_COUNT:-5}
FLAP_WINDOW=${PROCSUP_FLAP_WINDOW:-600}
TICK=${PROCSUP_TICK:-2}

now() { date +%s; }

valid_name() {
  case "$1" in
    ''|*[!a-z0-9_-]*) return 1 ;;
    [a-z0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}

# --- one instance ------------------------------------------------------------

write_state() {
  tmp="$sf.tmp"
  {
    echo "name=$name"
    echo "instance=$inst"
    echo "pid=${cpid:-}"
    echo "started_at=${started:-}"
    echo "restarts=$restarts"
    echo "failed=$failed"
    echo "last_exit=${last_exit:-}"
    echo "last_exit_at=${last_exit_at:-}"
    echo "flapping=$flapping"
    echo "gen=${GEN:-0}"
  } > "$tmp" && mv "$tmp" "$sf"
}

run_cmd() {
  if [ -z "$RUNUSER" ]; then
    exec sh "$D/$name.cmd"
  elif command -v su-exec >/dev/null 2>&1; then
    exec su-exec "$RUNUSER" sh "$D/$name.cmd"
  else
    exec su -s /bin/sh "$RUNUSER" -c "exec sh '$D/$name.cmd'"
  fi
}

instance() {
  name=$1; inst=$2
  N=1; START=1; STOP=30; SIG=TERM; GEN=0; RUNUSER=
  . "$D/$name.conf"
  sf="$S/$name.$inst.state"
  restarts=0; failed=0; fails=""; flapping=0; backoff=$BACKOFF_BASE
  last_exit=""; last_exit_at=""; cpid=""; spid=""; started=""; stopping=0

  trap 'stopping=1; [ -n "$spid" ] && kill "$spid" 2>/dev/null; [ -n "$cpid" ] && kill -s "$SIG" "$cpid" 2>/dev/null' TERM
  trap '' USR1

  while [ "$stopping" = 0 ]; do
    started=$(now)
    ( trap - TERM; run_cmd ) </dev/null >/dev/null 2>&1 &
    cpid=$!
    write_state
    rc=0
    wait "$cpid" || rc=$?
    if [ "$stopping" = 1 ]; then
      # Grace: SIG was sent by the trap; wait up to STOP seconds, then KILL.
      waited=0
      while kill -0 "$cpid" 2>/dev/null && [ "$waited" -lt "$STOP" ]; do
        sleep 1; waited=$((waited + 1))
      done
      kill -0 "$cpid" 2>/dev/null && kill -s KILL "$cpid" 2>/dev/null
      wait "$cpid" 2>/dev/null
      break
    fi
    t=$(now); dur=$((t - started))
    restarts=$((restarts + 1)); last_exit=$rc; last_exit_at=$t; cpid=""
    short=0; [ "$dur" -lt "$START" ] && short=1
    if [ "$rc" != 0 ] || [ "$short" = 1 ]; then
      failed=$((failed + 1))
      kept=""
      for f in $fails; do [ $((t - f)) -lt "$FLAP_WINDOW" ] && kept="$kept $f"; done
      fails="$kept $t"
      n=0; for f in $fails; do n=$((n + 1)); done
      if [ "$n" -ge "$FLAP_COUNT" ]; then flapping=1; fi
    else
      fails=""; flapping=0; backoff=$BACKOFF_BASE
    fi
    write_state
    if [ "$short" = 1 ] || [ "$flapping" = 1 ]; then
      delay=$backoff
      backoff=$((backoff * 2)); [ "$backoff" -gt "$BACKOFF_MAX" ] && backoff=$BACKOFF_MAX
      [ "$backoff" -lt 1 ] && backoff=1
      [ "$BACKOFF_BASE" = 0 ] && backoff=0
    else
      delay=1
    fi
    if [ "$delay" -gt 0 ] && [ "$stopping" = 0 ]; then
      sleep "$delay" &
      spid=$!
      wait "$spid" 2>/dev/null
      spid=""
    fi
  done
  cpid=""
  rm -f "$sf"
  exit 0
}

# --- the supervisor ----------------------------------------------------------

fingerprint() {
  # The settings and launcher of one process: a change restarts its instances.
  cat "$D/$1.conf" "$D/$1.cmd" 2>/dev/null | cksum | cut -d' ' -f1
}

loop_alive() { [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }

stop_loops() {
  # stop_loops <loopfile...>: TERM them all, then wait for all (each loop
  # enforces its own STOP grace and SIGKILL), with a bound of max STOP + 10.
  bound=10
  for lf in "$@"; do
    [ -f "$lf" ] || continue
    pn=$(basename "$lf" .loop); pn=${pn%.*}
    st=$(sed -n 's/^STOP=//p' "$D/$pn.conf" 2>/dev/null)
    [ -n "$st" ] && [ "$st" -ge 0 ] 2>/dev/null && [ $((st + 10)) -gt "$bound" ] && bound=$((st + 10))
    kill "$(cat "$lf")" 2>/dev/null
  done
  waited=0
  while [ "$waited" -lt "$bound" ]; do
    alive=0
    for lf in "$@"; do loop_alive "$lf" && alive=1; done
    [ "$alive" = 0 ] && break
    sleep 1; waited=$((waited + 1))
  done
  for lf in "$@"; do
    loop_alive "$lf" && kill -s KILL "$(cat "$lf")" 2>/dev/null
    rm -f "$lf" "${lf%.loop}.fp" "${lf%.loop}.state"
  done
}

reconcile() {
  # Stop instances whose process is gone, changed, or beyond N.
  stale=""
  for lf in "$S"/*.loop; do
    [ -f "$lf" ] || continue
    base=$(basename "$lf" .loop); pn=${base%.*}; i=${base##*.}
    keep=0
    if [ -f "$D/$pn.conf" ] && [ -f "$D/$pn.cmd" ] && loop_alive "$lf"; then
      n=$(sed -n 's/^N=//p' "$D/$pn.conf")
      paused=$(sed -n 's/^PAUSED=//p' "$D/$pn.conf")
      fp=$(fingerprint "$pn")
      if [ "$paused" != 1 ] && [ "$i" -le "${n:-0}" ] 2>/dev/null && [ "$(cat "${lf%.loop}.fp" 2>/dev/null)" = "$fp" ]; then
        keep=1
      fi
    fi
    [ "$keep" = 0 ] && stale="$stale $lf"
  done
  # shellcheck disable=SC2086
  [ -n "$stale" ] && stop_loops $stale
  # Start missing instances.
  for cf in "$D"/*.conf; do
    [ -f "$cf" ] || continue
    pn=$(basename "$cf" .conf)
    valid_name "$pn" || continue
    [ -f "$D/$pn.cmd" ] || continue
    [ "$(sed -n 's/^PAUSED=//p' "$cf")" = 1 ] && continue
    n=$(sed -n 's/^N=//p' "$cf"); i=1
    while [ "$i" -le "${n:-0}" ] 2>/dev/null; do
      lf="$S/$pn.$i.loop"
      if ! loop_alive "$lf"; then
        fingerprint "$pn" > "$S/$pn.$i.fp"
        ( instance "$pn" "$i" ) &
        echo $! > "$lf"
      fi
      i=$((i + 1))
    done
  done
}

write_sup_state() {
  {
    echo "pid=$$"
    echo "started_at=$sup_started"
    echo "heartbeat_at=$(now)"
    echo "hash=$(cat "$D/.hash" 2>/dev/null)"
  } > "$ROOT/procsup.state.tmp" && mv "$ROOT/procsup.state.tmp" "$ROOT/procsup.state"
}

supervise() {
  mkdir -p "$D" "$S"
  if loop_alive "$PIDF"; then echo "procsup: already running" >&2; exit 0; fi
  echo $$ > "$PIDF"
  sup_started=$(now)
  reload=0; shutdown=0
  trap 'reload=1' USR1
  trap 'shutdown=1' TERM INT
  reconcile
  write_sup_state
  while :; do
    sleep "$TICK" &
    wait $! 2>/dev/null
    if [ "$shutdown" = 1 ]; then
      # shellcheck disable=SC2046
      stop_loops $(ls "$S"/*.loop 2>/dev/null)
      rm -f "$PIDF" "$ROOT/procsup.state"
      exit 0
    fi
    if [ "$reload" = 1 ]; then reload=0; fi
    # Every tick: restart anything that died outside a reload, apply changes.
    reconcile
    write_sup_state
  done
}

case "$1" in
  run) supervise ;;
  reload) loop_alive "$PIDF" && kill -s USR1 "$(cat "$PIDF")" ;;
  stop-all)
    if loop_alive "$PIDF"; then
      p=$(cat "$PIDF")
      kill "$p" 2>/dev/null
      while kill -0 "$p" 2>/dev/null; do sleep 1; done
    fi
    ;;
  *) echo "usage: procsup run|reload|stop-all" >&2; exit 2 ;;
esac
