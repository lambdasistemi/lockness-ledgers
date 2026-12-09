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


# A sync that was stopped and started again over the same database has no total: any evidence of a restart (a stop
# or restart recorded in run.env, a second start in the log, a file of restart samples) puts the run here. The
# phases are published as measured, each bounded by observations of one process: a phase of the first process
# ends at a log line before the recorded stop, or it is `not completed before the stop`; a phase of the restarted
# process starts and ends at lines after the restart. The service is not read.
# The log is read once, by one pass: the lines where the phase changes are kept verbatim and the starts of the
# service are counted; nothing else of the log is used, and it is not read again.
starts=0
if [[ -s $base/sync.log ]]; then
  starts=$(awk -v out="$stage/address-tree-phases.log" '
    /Starting up Cardano UTxO CSMT client/ { n++; print > out }
    /phase=/ { p = $0; sub(/.*phase=/, "", p); if (p != last) { print > out; last = p } }
    END { print n + 0 }' "$base/sync.log")
fi
restart_evidence=0
grep -qE '^(stopped_utc|restart_utc|restart_pid)=' "$run_env" && restart_evidence=1
[[ -s $base/samples-restart.tsv ]] && restart_evidence=1
(( starts > 1 )) && restart_evidence=1
if [[ $restart_evidence == 1 ]]; then
  [[ -s $base/sync.log ]] || die "a restart is recorded and $base/sync.log is missing"
  stopped=$(sed -n 's/^stopped_utc=\([^ ]*\).*/\1/p' "$run_env" | head -n 1)
  stop_end=$(sed -n 's/^end_utc=//p' "$run_env" | head -n 1)
  restarted=$(sed -n 's/^restart_utc=//p' "$run_env" | head -n 1)
  [[ -n $stopped && -n $stop_end && -n $restarted ]] ||
    die "$base/run.env records no stop, end and restart although a restart is evidenced"
  raw_files=(address-tree-run.env address-tree-samples.tsv)
  [[ -s $stage/address-tree-phases.log ]] || die "$base/sync.log records no phase"
  raw_files+=(address-tree-phases.log)
  # <utc>\t<phase>\t<process> of each change, the time cut to the second; the process counts the starts of the service before the line
  changes=$(awk '
    /Starting up Cardano UTxO CSMT client/ { proc++; next }
    /phase=/ { t = substr($1, 2) "T" substr($2, 1, 8) "Z"; p = $0; sub(/.*phase=/, "", p); print t "\t" p "\t" proc + 0 }' "$stage/address-tree-phases.log")
  # each stay in Restoring up to the next Following: <n>\t<start>\t<end>\t<bounded|pending>; it is bounded only when both lines belong to one process
  stays=$(awk -F'\t' '
    function emit(state) { n++; printf "%d\t%s\t%s\t%s\n", n, s, e, state }
    $2 == "Restoring" { if (open) { e = "-"; emit("pending") } s = $1; sp = $3; open = 1; next }
    $2 == "Following" && open { e = $1; emit(($3 == sp) ? "bounded" : "pending"); open = 0 }
    END { if (open) { e = "-"; emit("pending") } }' <<<"$changes")
  [[ -n $stays ]] || die "$base/sync.log shows no restore phase"
  pending_text="pending (sync restarted; phase time not measured)"
  stay_phase() {  # <name> <n>: the phase of a stay, with its own bounds or exactly the pending text
    local line state s e
    line=$(awk -F'\t' -v n="$2" '$1 == n' <<<"$stays")
    [[ -n $line ]] || { jq -n --arg name "$1" --arg t "$pending_text" '{name: $name, status: $t}'; return; }
    IFS=$'\t' read -r _ s e state <<<"$line"
    if [[ $state == bounded ]]; then phase "$1" "$s" "$e"; else jq -n --arg name "$1" --arg t "$pending_text" '{name: $name, status: $t}'; fi
  }
  secs() { date -u -d "$1" +%s; }
  phase() {  # <name> <start> <end> [extra json]
    local extra=${4:-}
    [[ -n $extra ]] || extra='{}'
    jq -n --arg name "$1" --arg s "$2" --arg e "$3" --argjson d "$(($(secs "$3") - $(secs "$2")))" --argjson extra "$extra" \
      '{name: $name, start_utc: $s, end_utc: $e, duration_s: $d} + $extra'
  }
  phase_list=("$(stay_phase restore 1)")
  phase_list+=("$(phase stop "$stopped" "$stop_end")")
  if [[ -s $base/samples-restart.tsv ]]; then
    cp "$base/samples-restart.tsv" "$stage/address-tree-samples-restart.tsv"
    raw_files+=(address-tree-samples-restart.tsv)
    rrows=$(jq -Rs '
      def n: try tonumber catch null;
      split("\n")[1:] | map(select(length > 0) | split("\t")) | map({
        utc: .[0], elapsed_s: (.[1] | n), db_bytes: (.[4] | n),
        ready: (try (.[6] | fromjson) catch null), last_block_point: (.[7] // "-")})' "$stage/address-tree-samples-restart.tsv")
    ready_row=$(jq -c 'map(select(.ready.ready == true)) | first // empty' <<<"$rrows")
    [[ -n $ready_row ]] || die "no sample after the restart reads ready"
    slot=$(jq -e '.ready.processedSlot | numbers' <<<"$ready_row") || die "the first ready sample carries no processed slot"
    point_row=$ready_row
    reason="sync interrupted; phases measured"
  else
    # no sample of the restarted process: the point is the last of the first process
    rrows=$rows
    point_row=$(jq -c 'map(select((.ready.processedSlot | type) == "number")) | last // empty' <<<"$rows")
    [[ -n $point_row ]] || die "a restart is recorded, there are no restart samples and no sample of the first run with a processed slot"
    slot=$(jq -e '.ready.processedSlot | numbers' <<<"$point_row")
    reason="sync interrupted; restart samples missing; phases of the first process measured"
  fi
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
  if [[ -s $base/samples-restart.tsv ]]; then
    ready_utc=$(jq -r '.utc' <<<"$ready_row")
    replay_start=$(awk -F'\t' '$1 == 2 { print $2 }' <<<"$stays")
    [[ -z $replay_start ]] || phase_list+=("$(phase restart "$restarted" "$replay_start")")
    phase_list+=("$(stay_phase replay 2)")
    mapfile -t later < <(awk -F'\t' '$1 > 2 { print $1 }' <<<"$stays")
    for n in "${later[@]}"; do phase_list+=("$(stay_phase "replay-$((n - 1))" "$n")"); done
    phase_list+=("$(phase first-ready "$restarted" "$ready_utc" "$(jq -n --argjson p "$point" --argjson s "$slot" '{processed_slot: $s, chain_point: $p}')")")
  fi
  phases=$(printf '%s\n' "${phase_list[@]}" | jq -s .)
  raw_json=$(raw_list)
  result=$(jq -n \
    --arg network "$network" --arg hardware "$hardware" --arg start "$start_utc" --arg source "$point_source" --arg reason "$reason" --argjson raw "$raw_json" \
    --argjson point "$point" --argjson service "$service" --argjson phases "$phases" --argjson r "$point_row" '
    {recipe: "sync-summary \($network)", network: $network, part: "address-tree", status: "measured",
     chain_point: $point, chain_point_source: $source, raw: $raw, hardware: $hardware, service: $service, started_utc: $start,
     pending_reason: $reason, phases: $phases}
    + (if ($r.ready.ready == true) then {ready_utc: $r.utc, ready_processed_slot: $r.ready.processedSlot} else {} end)
    + (if ($r.db_bytes | type) == "number" then {db_bytes: $r.db_bytes} else {} end)')
  jq -S . <<<"$result" >"$stage/address-tree-sync.json"
  publish "$network" "$stage" "${raw_files[@]}" address-tree-sync.json
  rm -f "$results/$network/address-tree-block-listing.raw"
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
