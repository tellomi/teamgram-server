#!/usr/bin/env bash
# Logs go to /app/logs/*.log (volume) for filebeat; works on Docker Desktop Mac/Win where
# /var/lib/docker/containers is not visible to filebeat container.
#
# This script is PID 1 (entrypoint execs it). It has to catch SIGTERM and
# forward it. Otherwise Docker kills the container without gnetway closing
# client sockets, and clients sit on the half-open connection for the 300s
# idle timer.
#
# A child that exits is started again. The 2026-12-03 memcg OOM killed bff
# and this script waited on the other children, so the gateway stayed up
# while chat refresh hung. Shutdown sets stopping before it signals anyone,
# and a child killed by that path is not started again.
#
# Each child gets its own GOMEMLIMIT. Twelve Go processes share one 3.5GiB
# cgroup and otherwise grow to GOGC's heap target with no view of that cap.
# The sum of the limits below stays under 3.5GiB. madvdontneed=1 makes the
# scavenger drop freed heap from the cgroup instead of leaving it charged
# until the kernel reclaims MADV_FREE pages. libvips in dfs is outside
# GOMEMLIMIT. This does not change the container memory limit.

# Bash 5.1+ for `wait -n -p`. The image is ubuntu:latest.

declare -a order=()
declare -A svc_cmd=()
declare -A svc_pause=()
declare -A pid_name=()
declare -A name_pid=()
declare -A name_born=()
declare -A name_next=()
declare -A name_delay=()

stopping=0

# mem_limit_bytes is the soft Go heap target for one process, in bytes.
# A name with no entry returns 0 so a new binary cannot inherit a huge default.
# Budget (MiB), measured against the process RSS after the 2026-12-03 restart
# (bff settled near 949, sync near 690 and still climbing, the rest far smaller):
#   bff 1152, sync 896, session 192, dfs 192, authsession 160,
#   gnetway 256, msg 128, biz 96, media 96, idgen 64, status 64, linkpreview 64.
# Sum 3360 MiB, about 224 MiB under the 3584 MiB cgroup.
# gnetway is 256 because a later sample the same day showed heap_inuse about
# 88MiB and RSS about 215MiB, still rising. 128 sat under that RSS.
mem_limit_bytes() {
  local mib=0
  case "$1" in
    bff) mib=1152 ;;
    sync) mib=896 ;;
    session) mib=192 ;;
    dfs) mib=192 ;;
    authsession) mib=160 ;;
    gnetway) mib=256 ;;
    msg) mib=128 ;;
    biz) mib=96 ;;
    media) mib=96 ;;
    idgen|status|linkpreview) mib=64 ;;
    *) mib=0 ;;
  esac
  echo $((mib * 1024 * 1024))
}

ensure_godebug() {
  case ",${GODEBUG:-}," in
    *,madvdontneed=*) ;;
    *)
      GODEBUG="${GODEBUG:+$GODEBUG,}madvdontneed=1"
      export GODEBUG
      ;;
  esac
}

# operator_log_level is copied from TELLOMI_LOG_LEVEL when the supervisor
# starts. Empty means sync and bff log at info even if the mounted yaml
# still says debug. Any other child keeps the level in its yaml.
operator_log_level=""

child_log_level() {
  case "$1" in
    sync|bff)
      if [[ -n "$operator_log_level" ]]; then
        printf '%s\n' "$operator_log_level"
      else
        printf '%s\n' info
      fi
      ;;
  esac
}

# register records one child. pause is the seconds to wait after the first
# start so etcd has the previous service. Later restarts do not wait.
register() {
  local name="$1" pause="$2"
  shift 2
  order+=("$name")
  svc_pause["$name"]="$pause"
  svc_cmd["$name"]="$(printf '%q ' "$@")"
}

production_services() {
  order=()
  register idgen 1 ./idgen -f=../etc2/idgen.yaml
  register status 1 ./status -f=../etc2/status.yaml
  register authsession 1 ./authsession -f=../etc2/authsession.yaml
  register dfs 1 ./dfs -f=../etc2/dfs.yaml
  register media 1 ./media -f=../etc2/media.yaml
  register biz 1 ./biz -f=../etc2/biz.yaml
  register msg 1 ./msg -f=../etc2/msg.yaml
  register sync 1 ./sync -f=../etc2/sync.yaml
  register bff 5 ./bff -f=../etc2/bff.yaml
  register session 1 ./session -f=../etc2/session.yaml
  register gnetway 1 ./gnetway -f=../etc2/gnetway.yaml
  register linkpreview 0 ./linkpreview -f=../etc2/linkpreview.yaml
}

launch() {
  local name="$1"
  shift
  if (($# == 0)); then
    echo "teamgram: ${name} has no command" >&2
    return 1
  fi
  local bytes
  bytes="$(mem_limit_bytes "$name")"
  if ((bytes == 0)); then
    bytes=$((64 * 1024 * 1024))
  fi
  ensure_godebug
  export GOMEMLIMIT="$bytes"
  local lvl
  lvl="$(child_log_level "$name")"
  if [[ -n "$lvl" ]]; then
    export TELLOMI_LOG_LEVEL="$lvl"
  else
    unset TELLOMI_LOG_LEVEL
  fi
  echo "run ${name} ..."
  "$@" &
  local pid=$!
  pid_name["$pid"]="$name"
  name_pid["$name"]="$pid"
  name_born["$name"]="$SECONDS"
}

start_name() {
  local name="$1"
  if [[ -n "${name_pid[$name]:-}" ]]; then
    return 0
  fi
  local cmd="${svc_cmd[$name]:-}"
  if [[ -z "$cmd" ]]; then
    echo "teamgram: no command for ${name}" >&2
    return 1
  fi
  # cmd is the %q form stored by register. The words are this script's own.
  eval "launch $(printf '%q' "$name") ${cmd}"
}

proc_state() {
  # The state is the field after the last ")". comm can contain spaces, so
  # splitting on whitespace is wrong. Z is a zombie, which kill -0 still
  # reports as alive. The image does not ship procps. A pid that has already
  # been reaped has no stat file; that open must not be printed.
  local stat path="/proc/$1/stat"
  [[ -r "$path" ]] || return 0
  { IFS= read -r stat <"$path"; } 2>/dev/null || return 0
  stat="${stat##*) }"
  printf '%s' "${stat%% *}"
}

schedule_restart() {
  local name="$1" lived="$2"
  local d="${name_delay[$name]:-1}"
  if ((lived >= 60)); then
    d=1
  fi
  if ((d < 1)); then
    d=1
  fi
  if ((d > 30)); then
    d=30
  fi
  echo "teamgram: restart ${name} in ${d}s"
  name_next["$name"]=$((SECONDS + d))
  if ((lived >= 60)); then
    name_delay["$name"]=1
  elif ((d >= 30)); then
    name_delay["$name"]=30
  else
    name_delay["$name"]=$((d * 2))
  fi
}

note_exit() {
  local name="$1" pid="$2" status="$3"
  local born="${name_born[$name]:-$SECONDS}"
  local lived=$((SECONDS - born))
  echo "teamgram: ${name} pid ${pid} exited ${status} after ${lived}s"
  if ((stopping)); then
    return 0
  fi
  schedule_restart "$name" "$lived"
}

# reap_once waits up to a quarter second for any child, including the timer
# it starts so a scheduled restart is not stuck behind a healthy process.
reap_once() {
  local pid="" status=0 timer
  sleep 0.25 &
  timer=$!
  if wait -n -p pid; then
    status=0
  else
    status=$?
  fi
  if [[ -z "${pid}" || "$pid" == "$timer" ]]; then
    return 0
  fi
  kill "$timer" 2>/dev/null || true
  wait "$timer" 2>/dev/null || true
  local name="${pid_name[$pid]:-}"
  unset "pid_name[$pid]"
  if [[ -z "$name" ]]; then
    return 0
  fi
  if [[ "${name_pid[$name]:-}" == "$pid" ]]; then
    unset "name_pid[$name]"
  fi
  note_exit "$name" "$pid" "$status"
}

restart_due() {
  if ((stopping)); then
    return 0
  fi
  local name when
  for name in "${order[@]}"; do
    if [[ -n "${name_pid[$name]:-}" ]]; then
      continue
    fi
    when="${name_next[$name]:-}"
    if [[ -z "$when" ]]; then
      continue
    fi
    if ((SECONDS >= when)); then
      unset "name_next[$name]"
      start_name "$name"
    fi
  done
}

pause_sec() {
  local secs="$1" deadline_at
  if ((secs <= 0)); then
    return 0
  fi
  deadline_at=$((SECONDS + secs))
  while ((SECONDS < deadline_at && !stopping)); do
    reap_once
    restart_due
  done
}

shutdown_children() {
  stopping=1
  echo "stopping teamgram processes"
  local i name pid state
  for ((i=${#order[@]}-1; i>=0; i--)); do
    name="${order[$i]}"
    pid="${name_pid[$name]:-}"
    if [[ -n "$pid" ]]; then
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  local deadline=$((SECONDS + 12)) alive
  while ((SECONDS < deadline)); do
    alive=0
    for name in "${order[@]}"; do
      pid="${name_pid[$name]:-}"
      [[ -z "$pid" ]] && continue
      state="$(proc_state "$pid")"
      if [[ -z "$state" || "$state" == "Z" ]]; then
        wait "$pid" 2>/dev/null || true
        unset "name_pid[$name]"
        unset "pid_name[$pid]"
        continue
      fi
      alive=1
      break
    done
    if ((alive == 0)); then
      break
    fi
    sleep 0.2
  done
  for name in "${order[@]}"; do
    pid="${name_pid[$name]:-}"
    if [[ -n "$pid" ]]; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  wait || true
  exit 0
}

run_supervisor() {
  operator_log_level=""
  if [[ -n "${TELLOMI_LOG_LEVEL:-}" ]]; then
    operator_log_level="$TELLOMI_LOG_LEVEL"
  fi
  trap shutdown_children TERM INT
  local name
  for name in "${order[@]}"; do
    if ((stopping)); then
      break
    fi
    start_name "$name"
    pause_sec "${svc_pause[$name]:-0}"
  done
  while (( !stopping )); do
    reap_once
    restart_due
  done
}

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
  return 0
fi

# Entrypoint already cds here. cd again so a direct exec from /app still
# finds the binaries. healthd is the image healthcheck (`healthd -check`).
# Startup does not probe dependencies; Docker runs that command itself.
cd /app/bin || exit 1
test -x ./healthd

production_services
run_supervisor
