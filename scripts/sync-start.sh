#!/usr/bin/env bash
# Start one cardano-utxo-csmt genesis sync as a detached process and sample it.
#
# usage: sync-start.sh <network> <api-port> <binary | image:tag>
# A target containing ':' is a container image, run in its own container named
# lockness-sizing-utxo-<network>; anything else is a binary run directly.
# SAMPLE_INTERVAL_S sets the seconds between samples (default 60); STOP_GRACE_S the
# seconds each stop signal is given before the next (default 30). DRY_RUN=1 prints
# the launch command line (the "command=" line of run.env) and starts nothing.
#
# Writes under /srv/prod-hot/lockness-sizing/<network>/ (SIZING_ROOT overrides
# the parent), and nowhere else:
#   db/           the RocksDB store
#   sync.log      the service log
#   stdout.log    stdout and stderr of the service (metrics reporting)
#   samples.tsv   one row per minute: resources, progress and last block point
#   run.env       launch facts (pid, process start time, binary, command)
#
# The sampler signals only the process it recorded: the pid and the start time
# in /proc/<pid>/stat must both still match.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
port=${2:-}
target=${3:-}

check_network "$network"
[[ $port =~ ^[0-9]+$ ]] || die "the API port must be a number"
[[ -n $target ]] || die "a binary or an image:tag is required"

cardano=${CARDANO_ROOT:-/srv/prod-hot/cardano}
base=$root/$network
cfg=$cardano/$network/configs
sock=$cardano/$network/ipc/node.socket
min_free_gb=${MIN_FREE_GB:-32}
interval=${SAMPLE_INTERVAL_S:-60}
grace=${STOP_GRACE_S:-30}

args=(--network "$network"
  --genesis-file "$cfg/shelley-genesis.json"
  --byron-genesis-file "$cfg/byron-genesis.json"
  --enable-metrics-reporting)
if [[ $target == *:* ]]; then
  name=lockness-sizing-utxo-$network
  cmd=(docker run -d --name "$name" --user 1000:132
    -p "127.0.0.1:$port:8080"
    -v "$sock:$sock:ro" -v "$cfg:$cfg:ro" -v "$base:$base"
    "$target" "${args[@]}" --socket-path "$sock" --db-path "$base/db"
    --api-port 8080 --log-path "$base/sync.log")
else
  cmd=("$target" "${args[@]}" --socket-path "$sock" --db-path "$base/db"
    --api-port "$port" --log-path "$base/sync.log")
fi

if [[ ${DRY_RUN:-} == 1 ]]; then
  echo "command=${cmd[*]}"
  exit 0
fi

mkdir -p "$base"
[[ -e $base/db ]] && { echo "refusing: $base/db exists" >&2; exit 1; }

if [[ $target == *:* ]]; then
  "${cmd[@]}" >"$base/container.id"
  pid=$(docker inspect -f '{{.State.Pid}}' "$name")
  setsid nohup docker logs -f "$name" >"$base/stdout.log" 2>&1 </dev/null &
else
  setsid nohup "${cmd[@]}" >"$base/stdout.log" 2>&1 </dev/null &
  pid=$!
fi
proc_start=$(awk '{print $22}' "/proc/$pid/stat")
start_epoch=$(date -u +%s)
{
  echo "network=$network"
  echo "pid=$pid"
  echo "proc_start=$proc_start"
  echo "start_utc=$(date -u -d "@$start_epoch" +%FT%TZ)"
  echo "start_epoch=$start_epoch"
  if [[ $target == *:* ]]; then
    echo "image=$target id=$(docker image inspect -f '{{.Id}}' "$target")"
  else
    echo "binary=$(readlink -f "$target")"
  fi
  echo "command=${cmd[*]}"
} >"$base/run.env"

# Stop the recorded process, and only it: each step first checks that the pid still has
# the recorded start time. INT, then TERM, then KILL, each given $grace seconds; every
# step and its outcome is written to run.env.
stop_recorded() {
  local signal waited
  for signal in INT TERM KILL; do
    if [[ $(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null) != "$proc_start" ]]; then
      echo "$(date -u +%FT%TZ) STOPPED pid=$pid is gone" >>"$base/run.env"
      return 0
    fi
    kill "-$signal" "$pid"
    echo "$(date -u +%FT%TZ) STOP signal=$signal pid=$pid" >>"$base/run.env"
    for ((waited = 0; waited < grace; waited++)); do
      sleep 1
      if [[ $(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null) != "$proc_start" ]]; then
        echo "$(date -u +%FT%TZ) STOPPED pid=$pid after signal=$signal" >>"$base/run.env"
        return 0
      fi
    done
  done
  echo "$(date -u +%FT%TZ) STOP FAILED pid=$pid still running after KILL" >>"$base/run.env"
  return 1
}

sampler() {
  local out=$base/samples.tsv
  printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n' >"$out"
  while [[ $(awk '{print $22}' "/proc/$pid/stat" 2>/dev/null) == "$proc_start" ]]; do
    local now rss hwm cpu rb wb dbb free ready lbp
    now=$(date -u +%s)
    rss=$(awk '/^VmRSS/{print $2}' "/proc/$pid/status" 2>/dev/null || echo -)
    hwm=$(awk '/^VmHWM/{print $2}' "/proc/$pid/status" 2>/dev/null || echo -)
    cpu=$(awk '{print $14+$15}' "/proc/$pid/stat" 2>/dev/null || echo -)
    rb=$(awk '/^read_bytes/{print $2}' "/proc/$pid/io" 2>/dev/null || echo -)
    wb=$(awk '/^write_bytes/{print $2}' "/proc/$pid/io" 2>/dev/null || echo -)
    dbb=$(du -sb "$base/db" 2>/dev/null | cut -f1 || echo -)
    free=$(df -BG --output=avail "$root" | tail -1 | tr -dc 0-9)
    ready=$(curl -s -m 5 "localhost:$port/ready" | tr -d '\n\t' || true)
    lbp=$(curl -s -m 5 "localhost:$port/metrics" | jq -r '.lastBlockPoint // "-"' 2>/dev/null || true)
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(date -u -d "@$now" +%FT%TZ)" $((now - start_epoch)) \
      "$rss" "$hwm" "$cpu" "$rb" "$wb" "$dbb" "$free" "${ready:--}" "${lbp:--}" >>"$out"
    if [[ $free -lt $min_free_gb ]]; then
      echo "$(date -u +%FT%TZ) STOP free=${free}G below ${min_free_gb}G" >>"$base/run.env"
      stop_recorded || true
      break
    fi
    sleep "$interval"
  done
  echo "end_utc=$(date -u +%FT%TZ)" >>"$base/run.env"
}

setsid nohup bash -c "$(declare -f stop_recorded sampler); base=$base root=$root pid=$pid proc_start=$proc_start port=$port start_epoch=$start_epoch min_free_gb=$min_free_gb interval=$interval grace=$grace sampler" \
  >"$base/sampler.log" 2>&1 </dev/null &
echo "sampler_pid=$!" >>"$base/run.env"
cat "$base/run.env"
