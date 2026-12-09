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
# ready: true) yields status measured: duration up to that sample, the gap to the
# sample before it (duration_resolution_s: the service may have been ready that
# long before the duration says), peak resident memory and CPU seconds up to it,
# database size at it, and the chain point of that sample. The chain point is
# the point the sampler recorded with the sample when its slot equals the
# sample's processed slot; otherwise it is the entry of the service's block
# listing for that slot, and the listing is kept as address-tree-block-listing.raw, a
# raw file the result names with its hash (it is not itself a result). A point
# resolved that way was read later than the sample, from the listing as it stands
# then; the result says so (chain_point_source: block-listing).
# When neither exists no result is written, and a later point is never
# substituted.
#
# A run that has not reached the tip yields status in-progress: processed slot,
# rate in slots per second over the readable samples, elapsed time. It never
# carries a duration.
#
# Everything is staged first; the old files are replaced together or not at all.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
base=$root/$network
[[ -s $base/run.env && -s $base/samples.tsv ]] || die "no run recorded under $base"
hardware=$(hardware_id)
api=$(api_url "$network")

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "$base/run.env" "$stage/address-tree-run.env"
cp "$base/samples.tsv" "$stage/address-tree-samples.tsv"
samples=$stage/address-tree-samples.tsv
run_env=$stage/address-tree-run.env

header=$(head -n 1 "$samples")
case $header in
  $'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready' | \
    $'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point') ;;
  *) die "$base/samples.tsv has an unexpected header" ;;
esac

# one JSON array of the samples; an unreadable field ("-") becomes null
rows=$(jq -Rs '
  def n: try tonumber catch null;
  split("\n")[1:] | map(select(length > 0) | split("\t")) | map({
    utc: .[0], elapsed_s: (.[1] | n), hwm_kb: (.[3] | n), cpu_ticks: (.[4] | n), db_bytes: (.[7] | n),
    ready: (try (.[9] | fromjson) catch null), last_block_point: (.[10] // "-")})' "$samples")
[[ $(jq length <<<"$rows") -gt 0 ]] || die "$base/samples.tsv holds no sample"

start_utc=$(sed -n 's/^start_utc=//p' "$run_env")
service=$(jq -n --arg line "$(grep -E '^(image|binary)=' "$run_env" | head -n 1)" '
  if ($line | startswith("image=")) then
    ($line | capture("^image=(?<image>[^ ]+) id=(?<image_id>.+)$"))
  else {binary: ($line | sub("^binary="; ""))} end')

# the raw files of this summary, each with its sha256
raw_list() {
  local f
  for f in "${raw_files[@]}"; do
    jq -n --arg file "$f" --arg sha "$(sha256sum "$stage/$f" | cut -d' ' -f1)" '{file: $file, sha256: $sha}'
  done | jq -s .
}


# Phase times and the readiness time are published only for a sync with exactly one recorded start of the service:
# the starts are counted in the log and in the run record (its first start and each restart), and a stop, a restart
# or a file of restart samples counts as a second start. With more than one start the restore, replay and readiness
# cells read exactly "pending (sync restarted; phase times not measured)"; with none recorded they read exactly
# "pending (no start record; phase times not measured)". The stop and the restart as the run record states them, the
# number of starts and the point of the first sample that read ready are published as observations. The log is read
# once, by one pass, for the lines that show a start of the service; the service itself is not read.
starts=0
if [[ -s $base/sync.log ]]; then
  starts=$(awk -v out="$stage/address-tree-starts.log" '/Starting up Cardano UTxO CSMT client/ { n++; print > out } END { print n + 0 }' "$base/sync.log")
fi
recorded=$(grep -cE '^(start_utc|restart_utc)=' "$run_env" || true)
(( recorded > starts )) && starts=$recorded
if grep -qE '^(stopped_utc|restart_utc|restart_pid)=' "$run_env" || [[ -s $base/samples-restart.tsv ]]; then
  (( starts > 1 )) || starts=2
fi
if (( starts != 1 )); then
  if (( starts == 0 )); then pending_reason="no start record; phase times not measured"; else pending_reason="sync restarted; phase times not measured"; fi
  raw_files=(address-tree-run.env address-tree-samples.tsv)
  [[ ! -s $stage/address-tree-starts.log ]] || raw_files+=(address-tree-starts.log)
  stopped=$(sed -n 's/^stopped_utc=\([^ ]*\).*/\1/p' "$run_env" | head -n 1)
  stop_end=$(sed -n 's/^end_utc=//p' "$run_env" | head -n 1)
  restarted=$(sed -n 's/^restart_utc=//p' "$run_env" | head -n 1)
  if [[ -s $base/samples-restart.tsv ]]; then
    cp "$base/samples-restart.tsv" "$stage/address-tree-samples-restart.tsv"
    raw_files+=(address-tree-samples-restart.tsv)
    point_row=$(jq -Rs '
      def n: try tonumber catch null;
      split("\n")[1:] | map(select(length > 0) | split("\t")) | map({
        utc: .[0], elapsed_s: (.[1] | n), db_bytes: (.[4] | n),
        ready: (try (.[6] | fromjson) catch null), last_block_point: (.[7] // "-")})
      | map(select(.ready.ready == true)) | first // empty' -c "$stage/address-tree-samples-restart.tsv")
    [[ -n $point_row ]] || die "no sample after the restart reads ready"
  else
    # no sample of the restarted process: the point is the last of the first process
    point_row=$(jq -c 'map(select((.ready.processedSlot | type) == "number")) | last // empty' <<<"$rows")
    [[ -n $point_row ]] || die "a restart is evidenced, there are no restart samples and no sample of the first run with a processed slot"
  fi
  slot=$(jq -e '.ready.processedSlot | numbers' <<<"$point_row") || die "the sample that gives the point carries no processed slot"
  point=$(jq -ce --argjson s "$slot" '
    .last_block_point | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$") | .slot |= tonumber | select(.slot == $s)' \
    <<<"$point_row" 2>/dev/null || true)
  point_source=sample
  # the retained listing, copied once; when it names the slot it must name the block of the sample
  listed=
  for listing in "$base"/merkle-roots-*.json; do
    [[ -s $listing ]] || continue
    cp "$listing" "$stage/address-tree-merkle-roots.json"
    listed=$(jq -ce --argjson s "$slot" 'map(select(.slotNo == $s)) | first | {slot: .slotNo, block_hash: .blockHash} | select(.block_hash != null)' \
      "$stage/address-tree-merkle-roots.json" 2>/dev/null || true)
    [[ -n $listed ]] && break
    rm -f "$stage/address-tree-merkle-roots.json"
  done
  if [[ -n $point && -n $listed && $(jq -r .block_hash <<<"$point") != "$(jq -r .block_hash <<<"$listed")" ]]; then
    die "slot $slot is named by two sources with different block hashes: the sample $(jq -r .block_hash <<<"$point"), the retained listing $(jq -r .block_hash <<<"$listed")"
  fi
  if [[ -z $point && -n $listed ]]; then
    point=$listed
    point_source=retained-listing
  fi
  [[ ! -s $stage/address-tree-merkle-roots.json ]] || raw_files+=(address-tree-merkle-roots.json)
  [[ -n $point ]] || die "the sample at slot $slot records no block hash for that slot and no retained listing holds it"
  raw_json=$(raw_list)
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" --arg source "$point_source" --argjson raw "$raw_json" \
    --argjson point "$point" --argjson service "$service" --argjson r "$point_row" --argjson starts "$starts" \
    --arg pending_reason "$pending_reason" --arg stopped "$stopped" --arg stop_end "$stop_end" --arg restarted "$restarted" --argjson restart_samples "$([[ -s $base/samples-restart.tsv ]] && echo true || echo false)" '
    "pending (\($pending_reason))" as $pending
    | {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "measured",
       chain_point: $point, chain_point_source: $source, raw: $raw, hardware: $hardware, service: $service, started_utc: $start,
       pending_reason: $pending_reason,
       phases: [{name: "restore", status: $pending}, {name: "replay", status: $pending}, {name: "readiness", status: $pending}],
       observations: ({service_starts: $starts}
         + (if $stopped != "" then {stopped_utc: $stopped, stop_ended_utc: $stop_end} else {} end)
         + (if $restarted != "" then {restarted_utc: $restarted} else {} end)
         + (if $restart_samples and $r.ready.ready == true then {first_ready_utc: $r.utc, first_ready_processed_slot: $r.ready.processedSlot} else {} end))}
    + (if ($r.db_bytes | type) == "number" then {db_bytes: $r.db_bytes} else {} end)')
  jq -S . <<<"$result" >"$stage/address-tree-sync.json"
  publish "$network" "$stage" "${raw_files[@]}" address-tree-sync.json
  rm -f "$results/$network/address-tree-block-listing.raw" "$results/$network/address-tree-phases.log"
  [[ -s $stage/address-tree-merkle-roots.json ]] || rm -f "$results/$network/address-tree-merkle-roots.json"
  exit 0
fi

ready_index=$(jq 'map(.ready.ready == true) | index(true)' <<<"$rows")
raw_files=(address-tree-run.env address-tree-samples.tsv)
listing_used=0

if [[ $ready_index != null ]]; then
  ready_row=$(jq --argjson i "$ready_index" '.[$i]' <<<"$rows")
  slot=$(jq -e '.ready.processedSlot | numbers' <<<"$ready_row") || die "the first ready sample carries no processed slot"
  # the sampler's own point, when it is the point of the slot the sample reports
  point=$(jq -ce --argjson s "$slot" '
    .last_block_point | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$") | .slot |= tonumber | select(.slot == $s)' \
    <<<"$ready_row" 2>/dev/null || true)
  point_source=sample
  if [[ -z $point ]]; then
    point_source=block-listing
    if curl -sf -m 60 -o "$stage/address-tree-block-listing.raw" "$api/merkle-roots" 2>/dev/null; then
      point=$(jq -ce --argjson s "$slot" 'map(select(.slotNo == $s)) | first | {slot: .slotNo, block_hash: .blockHash} | select(.block_hash != null)' \
        "$stage/address-tree-block-listing.raw" || true)
    fi
    listing_used=1
    raw_files+=(address-tree-block-listing.raw)
  fi
  [[ -n $point ]] ||
    die "chain point at readiness unavailable: the first ready sample (slot $slot) records no block hash for that slot and the service no longer lists it"
  raw_json=$(raw_list)
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" --arg source "$point_source" --argjson raw "$raw_json" \
    --argjson rows "$rows" --argjson i "$ready_index" --argjson point "$point" --argjson service "$service" '
    ($rows[$i]) as $r
    | ($rows[: $i + 1] | map(.hwm_kb | numbers)) as $hwm
    | (($rows[: $i] | map(select(.ready.ready == false)) | last | .elapsed_s) // 0) as $before
    | {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "measured",
       chain_point: $point, chain_point_source: $source, raw: $raw, hardware: $hardware, service: $service, started_utc: $start,
       ready_utc: $r.utc, duration_s: $r.elapsed_s, duration_resolution_s: ($r.elapsed_s - $before),
       ready_processed_slot: $r.ready.processedSlot}
      + (if ($hwm | length) > 0 then {peak_rss_kb: ($hwm | max)} else {} end)
      + (if ($r.cpu_ticks | type) == "number" then {cpu_seconds: ($r.cpu_ticks / 100)} else {} end)
      + (if ($r.db_bytes | type) == "number" then {db_bytes: $r.db_bytes} else {} end)')
  jq -e '.chain_point.slot == .ready_processed_slot' <<<"$result" >/dev/null || die "the chain point is not the point of the first ready sample"
else
  point=$(service_point "$api")
  raw_json=$(raw_list)
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" --argjson raw "$raw_json" \
    --argjson rows "$rows" --argjson point "$point" --argjson service "$service" '
    ($rows | map(select((.ready.processedSlot | type) == "number"))) as $read
    | ($read | first) as $first | ($read | last) as $last
    | {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "in-progress",
       chain_point: $point, raw: $raw, hardware: $hardware, service: $service, started_utc: $start,
       processed_slot: $last.ready.processedSlot, elapsed_s: $last.elapsed_s,
       tip_slot: $last.ready.tipSlot}
      + (if ($last.elapsed_s > $first.elapsed_s)
         then {slots_per_s: ((($last.ready.processedSlot - $first.ready.processedSlot) / ($last.elapsed_s - $first.elapsed_s) * 10000 | round) / 10000)}
         else {} end)')
  jq -e '.processed_slot | numbers' <<<"$result" >/dev/null || die "no sample of $base carries a processed slot yet"
fi

jq -S . <<<"$result" >"$stage/address-tree-sync.json"
publish "$network" "$stage" "${raw_files[@]}" address-tree-sync.json
# a block listing kept by an earlier summary no longer belongs to this result
[[ $listing_used == 1 ]] || rm -f "$results/$network/address-tree-block-listing.raw"
