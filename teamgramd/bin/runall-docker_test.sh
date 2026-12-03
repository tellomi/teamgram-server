#!/usr/bin/env bash
# Supervisor behaviour of runall-docker.sh. No Docker and no real services.
set -u

root="$(cd "$(dirname "$0")" && pwd)"
script="$root/runall-docker.sh"

fail() {
  echo "runall-docker_test: $*" >&2
  exit 1
}

# shellcheck disable=SC1090
source "$script"

production_services
# shellcheck disable=SC2154 # order is a global in the sourced supervisor
[[ ${#order[@]} -eq 12 ]] || fail "expected 12 services, got ${#order[@]}"

sum=0
prev=0
for name in "${order[@]}"; do
  bytes="$(mem_limit_bytes "$name")"
  [[ "$bytes" -gt 0 ]] || fail "${name} has no memory limit"
  sum=$((sum + bytes))
  if [[ "$name" == "sync" ]]; then
    [[ "$bytes" -gt "$prev" ]] || fail "sync limit should exceed the previous service"
  fi
  prev=$bytes
done
# 3.5GiB cgroup is 3584 MiB. The soft targets have to sum below that with
# room for libvips and stacks, and they have to be large enough to cover
# the settled bff process.
cap=$((3400 * 1024 * 1024))
floor=$((2800 * 1024 * 1024))
[[ "$sum" -lt "$cap" ]] || fail "limits sum ${sum} is not under ${cap}"
[[ "$sum" -gt "$floor" ]] || fail "limits sum ${sum} is below ${floor}"
bff_bytes="$(mem_limit_bytes bff)"
sync_bytes="$(mem_limit_bytes sync)"
[[ "$bff_bytes" -gt "$sync_bytes" ]] || fail "bff limit is not above sync"
[[ "$bff_bytes" -lt $((1400 * 1024 * 1024)) ]] || fail "bff limit is above the size that was OOM-killed"
[[ "$sync_bytes" -gt $((700 * 1024 * 1024)) ]] || fail "sync limit is under the 50-minute RSS"
gw_bytes="$(mem_limit_bytes gnetway)"
[[ "$gw_bytes" -ge $((256 * 1024 * 1024)) ]] || fail "gnetway limit is under the measured RSS"
[[ "$(child_log_level bff)" == info ]] || fail "bff log level"
[[ "$(child_log_level sync)" == info ]] || fail "sync log level"
[[ -z "$(child_log_level gnetway)" ]] || fail "gnetway should keep its yaml log level"

grep -q './dfs -f=../etc2/dfs.yaml' "$script" || fail "dfs command line changed"
grep -q './bff -f=../etc2/bff.yaml' "$script" || fail "bff command line changed"
grep -q './gnetway -f=../etc2/gnetway.yaml' "$script" || fail "gnetway command line changed"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/show.sh" <<'EOF'
#!/bin/sh
printf '%s\n' "$GOMEMLIMIT" "$GODEBUG" "${TELLOMI_LOG_LEVEL-}" >"$1"
sleep 30
EOF
cat >"$tmp/crash.sh" <<'EOF'
#!/bin/sh
echo x >>"$1"
n=$(wc -l <"$1")
if [ "$n" -lt 2 ]; then
  exit 7
fi
sleep 30
EOF
cat >"$tmp/spin.sh" <<'EOF'
#!/bin/sh
echo x >>"$1"
exit 7
EOF
cat >"$tmp/stay.sh" <<'EOF'
#!/bin/sh
echo x >>"$1"
sleep 30
EOF
chmod +x "$tmp/show.sh" "$tmp/crash.sh" "$tmp/spin.sh" "$tmp/stay.sh"

# spec_pid is set in this shell. A command substitution would run the
# function in a subshell and SIGHUP the supervisor when that subshell returns.
run_spec() {
  local name="$1" cmd="$2" arg="$3"
  bash -c '
    set -u
    unset GODEBUG
    unset GOMEMLIMIT
    unset TELLOMI_LOG_LEVEL
    source "$1"
    order=()
    register "$2" 0 "$3" "$4"
    run_supervisor
  ' _ "$script" "$name" "$cmd" "$arg" &
  spec_pid=$!
}

wait_lines() {
  local file="$1" want="$2" tries="$3" n=0
  while ((tries > 0)); do
    if [[ -f "$file" ]]; then
      n=$(wc -l <"$file")
      if ((n >= want)); then
        return 0
      fi
    fi
    sleep 0.2
    tries=$((tries - 1))
  done
  return 1
}

stop_sup() {
  local pid="$1"
  kill -TERM "$pid" 2>/dev/null || true
  local tries=15
  while ((tries > 0)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid" 2>/dev/null || true
      return 0
    fi
    sleep 0.2
    tries=$((tries - 1))
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  fail "supervisor ${pid} did not exit after SIGTERM"
}

run_spec bff "$tmp/show.sh" "$tmp/show.out"
sup=$spec_pid
if ! wait_lines "$tmp/show.out" 3 25; then
  stop_sup "$sup" || true
  fail "child did not print its memory environment"
fi
got_limit="$(sed -n '1p' "$tmp/show.out")"
got_debug="$(sed -n '2p' "$tmp/show.out")"
got_level="$(sed -n '3p' "$tmp/show.out")"
[[ "$got_limit" == "$bff_bytes" ]] || fail "bff GOMEMLIMIT ${got_limit} != ${bff_bytes}"
[[ "$got_level" == info ]] || fail "bff TELLOMI_LOG_LEVEL ${got_level}"
case ",${got_debug}," in
  *,madvdontneed=1,*) ;;
  *) fail "GODEBUG ${got_debug} does not set madvdontneed=1" ;;
esac
stop_sup "$sup"

: >"$tmp/crash.out"
run_spec worker "$tmp/crash.sh" "$tmp/crash.out"
sup=$spec_pid
if ! wait_lines "$tmp/crash.out" 2 30; then
  stop_sup "$sup" || true
  fail "exited child was not restarted"
fi
stop_sup "$sup"
sleep 1.2
n=$(wc -l <"$tmp/crash.out")
[[ "$n" -eq 2 ]] || fail "shutdown restarted the child (${n} starts)"

: >"$tmp/spin.out"
run_spec worker "$tmp/spin.sh" "$tmp/spin.out"
sup=$spec_pid
sleep 3
stop_sup "$sup"
n=$(wc -l <"$tmp/spin.out")
[[ "$n" -ge 2 ]] || fail "crash loop was not restarted (${n})"
[[ "$n" -le 6 ]] || fail "crash loop restarted ${n} times in 3s"

: >"$tmp/stay.out"
run_spec worker "$tmp/stay.sh" "$tmp/stay.out"
sup=$spec_pid
if ! wait_lines "$tmp/stay.out" 1 20; then
  stop_sup "$sup" || true
  fail "stable child did not start"
fi
sleep 1.2
n=$(wc -l <"$tmp/stay.out")
[[ "$n" -eq 1 ]] || fail "stable child was started ${n} times"
stop_sup "$sup"
sleep 1.2
n=$(wc -l <"$tmp/stay.out")
[[ "$n" -eq 1 ]] || fail "SIGTERM to the supervisor started a new child"

echo "ok"
