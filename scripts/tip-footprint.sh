#!/usr/bin/env bash
# Record the footprint of the address-tree service of a network at the tip.
#
# usage: tip-footprint.sh <network>
# Writes <results>/<network>/address-tree-tip.json.
#
# A service whose /ready answers ready: true yields status measured: the size of
# its database directory, the resident memory of the recorded service process
# (its pid and start time must match run.env: the restart's, when the run record names one), and the number of UTxO changes it
# reports. All of them are read between two reads of the block the service last
# processed; when that block differs the reads are repeated (TIP_ATTEMPTS, default
# 5) and, if it never holds still, no result is written. The chain point of the
# result is that block, so every figure carries the point it was observed at.
#
# A service that is not ready yields status in-progress with its processed slot
# and no footprint. The service does not expose a leaf count; none is recorded.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
base=$root/$network
hardware=$(hardware_id)
api=$(api_url "$network")
proc=/proc
if [[ -n ${PROC_DIR:-} ]]; then
  [[ ${LOCKNESS_FIXTURES:-} == 1 ]] || die "PROC_DIR is honoured only in fixture mode"
  proc=$PROC_DIR
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

ready=$(api_json "$api/ready")

if [[ $(jq '.ready' <<<"$ready") != true ]]; then
  point=$(service_point "$api")
  result=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$point" --argjson ready "$ready" '
    {recipe: "tip-footprint \($network)", network: $network, part: "address-tree", status: "in-progress",
     chain_point: $point, hardware: $hardware, processed_slot: $ready.processedSlot}')
else
  [[ -d $base/db ]] || die "no database directory at $base/db"
  pid=$(sed -n 's/^pid=//p' "$base/run.env")
  started=$(sed -n 's/^proc_start=//p' "$base/run.env")
  which=first
  # a run that was stopped and started again is served by the process its run record names as the restart
  restart_pid=$(sed -n 's/^restart_pid=\([0-9][0-9]*\).*/\1/p' "$base/run.env" | head -n 1)
  restart_started=$(sed -n 's/.*restart_proc_start=\([0-9][0-9]*\).*/\1/p' "$base/run.env" | head -n 1)
  if [[ -n $restart_pid && -n $restart_started ]]; then
    pid=$restart_pid
    started=$restart_started
    which=restart
  fi
  [[ $pid =~ ^[0-9]+$ && $started =~ ^[0-9]+$ ]] || die "$base/run.env records no process"
  attempts=${TIP_ATTEMPTS:-5}
  stable=0
  for ((i = 1; i <= attempts; i++)); do
    before=$(service_point "$api")
    du_line=$(du -sb "$base/db")
    db_bytes=$(cut -f1 <<<"$du_line")
    [[ $(awk '{print $22}' "$proc/$pid/stat" 2>/dev/null) == "$started" ]] ||
      die "process $pid is not the service this run recorded"
    rss_kb=$(awk '/^VmRSS/ { print $2 }' "$proc/$pid/status")
    hwm_kb=$(awk '/^VmHWM/ { print $2 }' "$proc/$pid/status")
    status_lines=$(grep -E '^(VmRSS|VmHWM):' "$proc/$pid/status")
    metrics=$(api_json "$api/metrics")
    after=$(service_point "$api")
    if [[ $before == "$after" ]]; then
      stable=1
      break
    fi
  done
  [[ $stable == 1 ]] || die "the tip moved during each of $attempts attempts; no footprint recorded"
  [[ $rss_kb =~ ^[0-9]+$ && $hwm_kb =~ ^[0-9]+$ ]] || die "process $pid reports no resident memory"
  # the raw readings the figures are taken from, kept as one file named by its hash in the result
  {
    printf 'process: %s pid %s proc_start %s\n' "$which" "$pid" "$started"
    printf '%s\n' "$status_lines"
    printf 'du -sb of the database directory: %s\n' "$du_line"
    printf 'point read before: %s\n' "$before"
    printf 'point read after: %s\n' "$after"
    printf 'metrics utxoChangesCount: %s\n' "$(jq -c '.utxoChangesCount' <<<"$metrics")"
  } >"$stage/address-tree-tip-readings.txt"
  readings=1
  raw_json=$(jq -n --arg sha "$(sha256sum "$stage/address-tree-tip-readings.txt" | cut -d' ' -f1)" '[{file: "address-tree-tip-readings.txt", sha256: $sha}]')
  result=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$before" \
    --argjson db "$db_bytes" --argjson rss "$rss_kb" --argjson hwm "$hwm_kb" --argjson pid "$pid" --argjson started "$started" --arg which "$which" --argjson metrics "$metrics" --argjson raw "$raw_json" '
    {recipe: "tip-footprint \($network)", network: $network, part: "address-tree", status: "measured",
     chain_point: $point, hardware: $hardware, db_bytes: $db, rss_kb: $rss, hwm_kb: $hwm, process_id: $pid, process: {which: $which, pid: $pid, proc_start: $started}, raw: $raw}
    + (if ($metrics.utxoChangesCount | type) == "number" then {utxo_changes_count: $metrics.utxoChangesCount} else {} end)')
fi

jq -S . <<<"$result" >"$stage/address-tree-tip.json"
if [[ ${readings:-0} == 1 ]]; then
  publish "$network" "$stage" address-tree-tip-readings.txt address-tree-tip.json
else
  publish "$network" "$stage" address-tree-tip.json
  rm -f "$results/$network/address-tree-tip-readings.txt"
fi
