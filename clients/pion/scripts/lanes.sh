#!/usr/bin/env bash
# The time cap of comma-pion-ci.yml's lanes, sourced by its gates step (JOB_START_EPOCH, SOFT_CAP and RUNNER_TEMP set;
# PION_CAS_NO_SAVE true when the run saves no build cache). The shell that sources it starts, reaps and checks every
# lane itself, and keeps them in its own variables.
#   lane_start <lane> <out> <err, or - for out> <command...>
#       When the check just before it finds the cap (JOB_START_EPOCH + SOFT_CAP) passed, the lane is not started.
#       Else the command runs in the background under `timeout --signal=KILL`, for the time left at that check.
#       timeout makes its own process group: its PID, the group's id, is kept in LANE_PID.
#   lane_reap_next [pid...]
#       Waits for whichever ends first of the running lanes and the given pids, and sets REAPED_PID, REAPED_RC and
#       REAPED_LANE (empty for a given pid). For a lane it reads the clock once, then and there: when its end was seen,
#       how long it ran and whether the cap had been reached go to LANE_END. Then a KILL goes to the lane's group, for
#       what the command left running (a timeout may end the command alone).
#   said <lane> <what>    says how a lane ended.
#   lanes_ended           holds only when the group of every started lane is confirmed empty (pgrep exit 1), and
#                         lists what it finds. A process that left its lane's group (setsid) is not seen.
declare -gA LANE_PID=() LANE_T0=() LANE_END=() LANE_OF=()

lane_start() {
  local n="$1" out="$2" err="$3" t0 b
  shift 3
  t0=$(date +%s)
  b=$(( JOB_START_EPOCH + SOFT_CAP - t0 ))
  if [ "$b" -le 0 ]; then LANE_END[$n]=late; return 0; fi
  if [ "$err" = - ]; then
    timeout --signal=KILL "${b}s" "$@" < /dev/null > "$out" 2>&1 &
  else
    timeout --signal=KILL "${b}s" "$@" < /dev/null > "$out" 2> "$err" &
  fi
  LANE_PID[$n]=$!
  LANE_T0[$n]=$t0
  LANE_OF[$!]=$n
}

lane_reap_next() {
  local pids=("$@") n now pid
  for n in "${!LANE_PID[@]}"; do
    if [ -z "${LANE_END[$n]:-}" ]; then pids+=("${LANE_PID[$n]}"); fi
  done
  REAPED_PID='' REAPED_RC=0 REAPED_LANE=''
  [ "${#pids[@]}" -gt 0 ] || return 1
  # Bash 5.2 can drop a reported job from wait -n's list but still keeps its status
  # for wait PID. Collect it before wait -n can block on a slower sibling.
  for pid in "${pids[@]}"; do
    if ! kill -0 "$pid" 2> /dev/null; then pids=("$pid"); break; fi
  done
  if [ "${#pids[@]}" -gt 1 ]; then
    wait -n -p REAPED_PID "${pids[@]}" || REAPED_RC=$?
  fi
  # Also covers all remaining jobs disappearing between the check and wait -n.
  if [ -z "${REAPED_PID:-}" ]; then
    REAPED_PID=${pids[0]}
    REAPED_RC=0
    wait "$REAPED_PID" || REAPED_RC=$?
  fi
  now=$(date +%s)
  REAPED_LANE="${LANE_OF[$REAPED_PID]:-}"
  if [ -n "$REAPED_LANE" ]; then
    LANE_END[$REAPED_LANE]="$REAPED_RC $(( now - LANE_T0[$REAPED_LANE] )) $now"
    kill -KILL -- "-$REAPED_PID" 2> /dev/null || true
  fi
}

# lane_failed <lane>: not started, or ended with a non-zero status
lane_failed() {
  [ "${LANE_END[$1]:-late}" = late ] || [ "${LANE_END[$1]%% *}" != 0 ]
}

said() {
  local rc ran at
  if [ "${LANE_END[$1]:-}" = late ]; then
    echo "$2 was not run: the ${SOFT_CAP}s cap this job gives its lanes had passed when it was to start. $(kept)"
    return
  fi
  read -r rc ran at <<< "${LANE_END[$1]:-}"
  if [ -z "${rc:-}" ]; then echo "$2 was not seen to end."; return; fi
  if { [ "$rc" = 124 ] || [ "$rc" = 137 ]; } && [ "$at" -ge $(( JOB_START_EPOCH + SOFT_CAP )) ]; then
    echo "$2 ended with status $rc as it reached the ${SOFT_CAP}s cap this job gives its lanes, after running ${ran}s: it gives no test result. $(kept)"
  else
    echo "$2 failed (exit $rc)"
  fi
}

kept() {
  if [ "${PION_CAS_NO_SAVE:-}" = "true" ]; then
    echo "This run saves no build cache: the one it restored was already made from these exact sources, so there is nothing new to keep."
  else
    echo "Whether this run's progress was saved, so that a re-run continues from it: \"Save Pion build cache\" says \"Cache saved with key\" when it was."
  fi
}

lanes_ended() {
  local n g rc ok=0
  for n in "${!LANE_PID[@]}"; do
    g="${LANE_PID[$n]}"
    # (1: none listed; 0: one still listed, as a killed one may be for a moment, so asked again for up to 2s; any
    # other: the query failed)
    for _ in $(seq 1 20); do
      rc=0
      pgrep -g "$g" > /dev/null || rc=$?
      [ "$rc" -eq 0 ] || break
      sleep 0.1
    done
    if [ "$rc" -ne 1 ]; then
      echo "$n: pgrep -g $g exit $rc"
      pgrep -a -g "$g" || true
      ok=1
    fi
  done
  return "$ok"
}
