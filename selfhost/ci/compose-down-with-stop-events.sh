#!/usr/bin/env bash
set -euo pipefail

container=$(docker compose ps --all --quiet comma) || container=
started=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ) || started=
shutdown_log=
log_pid=

stop_log_reader() {
  if [ -n "$log_pid" ]; then
    # GNU timeout also escalates a TERM sent to the monitor.
    kill "$log_pid" 2>/dev/null || true
    wait "$log_pid" 2>/dev/null || true
    log_pid=
  fi
}

cleanup() {
  stop_log_reader
  if [ -n "$shutdown_log" ]; then rm -f -- "$shutdown_log" || true; fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -n "$container" ] && [ -n "$started" ] && shutdown_log=$(mktemp); then
  timeout -k 1s 95s docker logs --follow --timestamps --since "$started" "$container" \
    >"$shutdown_log" 2>&1 &
  log_pid=$!
fi

status=0
docker compose down "$@" || status=$?

if [ -n "$container" ]; then
  ended=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ) || ended=
  if [ -n "$started" ] && [ -n "$ended" ]; then
    echo "Comma container stop events (time in Unix nanoseconds):"
    timeout 5s docker events --since "$started" --until "$ended" \
      --filter "container=$container" --filter event=kill --filter event=die --filter event=oom \
      --format '{{.TimeNano}} {{.Action}} signal={{index .Actor.Attributes "signal"}} exit={{index .Actor.Attributes "exitCode"}}' ||
      echo "Docker stop events unavailable"
  else
    echo "Docker stop events unavailable"
  fi
fi

if [ -n "$shutdown_log" ]; then
  stop_log_reader
  awk '
    $1 ~ /^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?Z$/ &&
      index($0, "\"msg\":\"SIGTERM received - shutting down\\n\"") {
      split($1, date_parts, /[-T]/)
      year = date_parts[1] + 0
      if (date_parts[2] == 2 && date_parts[3] > 28 + (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0))) next
      if (date_parts[3] == 31 && date_parts[2] ~ /^(04|06|09|11)$/) next
      print "Comma BEAM received SIGTERM at " $1
      found = 1
      exit
    }
    END { if (!found) print "Comma BEAM SIGTERM log unavailable" }
  ' "$shutdown_log" || true
  if rm -f -- "$shutdown_log"; then shutdown_log=; fi
fi

exit "$status"
