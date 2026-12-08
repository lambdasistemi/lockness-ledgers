#!/usr/bin/env bash
# Summarise the sync of the address tree that sync-start started.
#
# usage: sync-summary.sh <network>
# Reads <root>/<network>/{run.env,samples.tsv}; keeps verbatim copies of both in
# <results>/<network>/ and computes the summary from those copies, so the result
# can be recomputed from what is committed. Writes
# <results>/<network>/address-tree-sync.json.
#
# A run that has reached the tip (the first sample whose /ready answers
# ready: true) yields status measured: duration up to that sample, peak resident
# memory and CPU seconds up to it, database size at it, and the chain point of
# that sample. The chain point is the point the sampler recorded with the
# sample or, for samples without one, the entry of the service's block listing
# whose slot equals the sample's processed slot; when neither exists no result
# is written, and a later point is never substituted.
#
# A run that has not reached the tip yields status in-progress: processed slot,
# rate in slots per second over the whole run, elapsed time. It never carries a
# duration.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
base=$root/$network
[[ -s $base/run.env && -s $base/samples.tsv ]] || die "no run recorded under $base"
hardware=$(hardware_id)
api=$(api_url "$network")

dest=$results/$network
mkdir -p "$dest"
cp "$base/run.env" "$dest/address-tree-run.env"
cp "$base/samples.tsv" "$dest/address-tree-samples.tsv"
samples=$dest/address-tree-samples.tsv
run_env=$dest/address-tree-run.env

header=$(head -n 1 "$samples")
case $header in
  $'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready' | \
    $'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point') ;;
  *) die "$samples has an unexpected header" ;;
esac

# one JSON array of the samples; an unreadable field ("-") becomes null
rows=$(jq -Rs '
  def n: try tonumber catch null;
  split("\n")[1:] | map(select(length > 0) | split("\t")) | map({
    utc: .[0], elapsed_s: (.[1] | n), hwm_kb: (.[3] | n), cpu_ticks: (.[4] | n), db_bytes: (.[7] | n),
    ready: (try (.[9] | fromjson) catch null), last_block_point: (.[10] // "-")})' "$samples")
[[ $(jq length <<<"$rows") -gt 0 ]] || die "$samples holds no sample"

start_utc=$(sed -n 's/^start_utc=//p' "$run_env")
service=$(jq -n --arg line "$(grep -E '^(image|binary)=' "$run_env" | head -n 1)" '
  if ($line | startswith("image=")) then
    ($line | capture("^image=(?<image>[^ ]+) id=(?<image_id>.+)$"))
  else {binary: ($line | sub("^binary="; ""))} end')

ready_index=$(jq 'map(.ready.ready == true) | index(true)' <<<"$rows")

if [[ $ready_index != null ]]; then
  ready_row=$(jq --argjson i "$ready_index" '.[$i]' <<<"$rows")
  slot=$(jq -e '.ready.processedSlot | numbers' <<<"$ready_row") || die "the first ready sample carries no processed slot"
  point=$(jq -ce '.last_block_point | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$") | .slot |= tonumber' <<<"$ready_row" 2>/dev/null || true)
  if [[ -z $point ]]; then
    point=$(api_json "$api/merkle-roots" 2>/dev/null |
      jq -ce --argjson s "$slot" 'map(select(.slotNo == $s)) | first | {slot: .slotNo, block_hash: .blockHash} | select(.block_hash != null)' || true)
  fi
  [[ -n $point ]] ||
    die "chain point at readiness unavailable: the first ready sample (slot $slot) records no block hash and the service no longer lists that slot"
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" \
    --argjson rows "$rows" --argjson i "$ready_index" --argjson point "$point" --argjson service "$service" '
    ($rows[$i]) as $r
    | ($rows[: $i + 1] | map(.hwm_kb | numbers)) as $hwm
    | {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "measured",
       chain_point: $point, hardware: $hardware, service: $service, started_utc: $start,
       ready_utc: $r.utc, duration_s: $r.elapsed_s,
       duration_lower_s: (if $i > 0 then $rows[$i - 1].elapsed_s else 0 end),
       ready_processed_slot: $r.ready.processedSlot}
      + (if ($hwm | length) > 0 then {peak_rss_kb: ($hwm | max)} else {} end)
      + (if ($r.cpu_ticks | type) == "number" then {cpu_seconds: ($r.cpu_ticks / 100)} else {} end)
      + (if ($r.db_bytes | type) == "number" then {db_bytes: $r.db_bytes} else {} end)')
else
  point=$(service_point "$api")
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" \
    --argjson rows "$rows" --argjson point "$point" --argjson service "$service" '
    ($rows | map(select((.ready.processedSlot | type) == "number"))) as $read
    | ($read | first) as $first | ($read | last) as $last
    | {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "in-progress",
       chain_point: $point, hardware: $hardware, service: $service, started_utc: $start,
       processed_slot: $last.ready.processedSlot, elapsed_s: $last.elapsed_s,
       tip_slot: $last.ready.tipSlot}
      + (if ($last.elapsed_s > $first.elapsed_s)
         then {slots_per_s: ((($last.ready.processedSlot - $first.ready.processedSlot) / ($last.elapsed_s - $first.elapsed_s) * 10000 | round) / 10000)}
         else {} end)')
  jq -e '.processed_slot | numbers' <<<"$result" >/dev/null || die "no sample of $base carries a processed slot yet"
fi

write_result "$network" address-tree-sync.json "$result"
