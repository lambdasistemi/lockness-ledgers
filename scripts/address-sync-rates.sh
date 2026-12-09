#!/usr/bin/env bash
# Publish the throughput of each era that an address-tree sync has been observed at. An observation, not a projection:
# no remaining time and no total are computed.
#
# usage: address-sync-rates.sh <network>
# Environment: ARCHIVE_DIR (the archive whose block-stats.tsv gives the changes of each block), RETAIN_DIR (where the
# copy of the block statistics is kept, default <TMPDIR>/lockness-snapshots/<network>, never under the production
# volume), SIZING_ROOT, RESULTS_DIR.
#
# Reads <root>/<network>/samples.tsv, <root>/<network>/<ARCHIVE_DIR>/block-stats.tsv (one line per block: slot, hash,
# transactions, outputs created, bytes created, outputs spent) and the era history
# <results>/<network>/inputs/eras.json. Both files are appended to by other processes: each is copied once and
# everything, the hashes included, is computed from the copies. Each pair of consecutive samples that lies inside one
# era gives the changes (outputs created plus spent) of the blocks between them over the time between them; the rate
# of an era is the sum of those changes over the sum of those times. A pair that crosses an era boundary is left out
# and counted. Every slot that a sample and the block statistics both name must name the same block hash.
# Writes <results>/<network>/address-tree-rates.json.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
samples_source=$root/$network/samples.tsv
stats_source=$(archive_dir "$network")/block-stats.tsv
eras=$results/$network/inputs/eras.json
[[ -s $samples_source ]] || die "no samples at $samples_source"
[[ -s $stats_source ]] || die "no block statistics at $stats_source"
[[ -s $eras ]] || die "no era history at $eras"
hardware=$(hardware_id)
jq -e '.eras | type == "array" and length > 0 and all(.[]; (.name | type == "string") and (.start_slot | type == "number"))' "$eras" >/dev/null ||
  die "$eras holds no era with a name and a start slot"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "$samples_source" "$stage/address-tree-rates-samples.tsv"
cp "$stats_source" "$stage/block-stats.tsv"
samples=$stage/address-tree-rates-samples.tsv
stats=$stage/block-stats.tsv

rows=$(jq -Rs '
  def n: try tonumber catch null;
  split("\n")[1:] | map(select(length > 0) | split("\t"))
  | map({elapsed_s: (.[1] | n), ready: (try (.[9] | fromjson) catch null), point: (.[10] // "-")})
  | map(select((.ready.processedSlot | type) == "number" and (.elapsed_s | type) == "number"))
  | map({elapsed_s, slot: .ready.processedSlot,
         point: ((.point | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$")? | .slot |= tonumber) // null)})' "$samples")
[[ $(jq length <<<"$rows") -ge 2 ]] || die "$samples_source holds fewer than two samples with a processed slot"
last=$(jq -c 'last' <<<"$rows")
jq -e '.point | type == "object"' <<<"$last" >/dev/null || die "the last sample carries no block hash for its processed slot"
processed=$(jq '.slot' <<<"$last")

pairs_arg=$(jq -r '[range(1; length) as $i | {lo: .[$i - 1].slot, hi: .[$i].slot}] | map("\(.lo):\(.hi)") | join(",")' <<<"$rows")
named_arg=$(jq -r 'map(select(.point != null) | "\(.point.slot):\(.point.block_hash)") | unique | join(",")' <<<"$rows")

# per pair of samples the changes of the blocks in (lo, hi]; the last slot read; the shared slots whose hashes differ
totals=$(awk -F'\t' -v pairs="$pairs_arg" -v named="$named_arg" '
  BEGIN {
    np = split(pairs, p, ","); for (i = 1; i <= np; i++) { split(p[i], f, ":"); lo[i] = f[1] + 0; hi[i] = f[2] + 0; chg[i] = 0 }
    nn = split(named, nm, ","); for (i = 1; i <= nn; i++) { split(nm[i], f, ":"); want[f[1] + 0] = f[2] }
    k = 1; previous = -1
  }
  {
    s = $1 + 0
    if (s <= previous) { print "UNSORTED\t" NR; exit 3 }
    previous = s
    while (k <= np && s > hi[k]) k++
    if (k <= np && s > lo[k]) chg[k] += $4 + $6
    if ((s in want) && want[s] != $2) wrong = wrong s ":" want[s] ":" $2 " "
  }
  END {
    for (i = 1; i <= np; i++) print "P\t" i "\t" chg[i]
    print "M\t" previous
    print "X\t" wrong
  }' "$stats") || die "$stats_source is not in increasing slot order"
last_stat_slot=$(awk -F'\t' '$1 == "M" { print $2 }' <<<"$totals")
(( last_stat_slot >= processed )) || die "the block statistics end at slot $last_stat_slot, before the processed slot $processed of the last sample"
mismatch=$(awk -F'\t' '$1 == "X" { print $2 }' <<<"$totals")
if [[ -n $mismatch ]]; then
  IFS=: read -r bad_slot sample_hash statistics_hash _ <<<"$mismatch"
  statistics_hash=${statistics_hash%% *}
  die "slot $bad_slot is named by two sources with different block hashes: the sample $sample_hash, the block statistics $statistics_hash"
fi

observed=$(jq -n --argjson rows "$rows" --argjson eras "$(jq -c '.eras | sort_by(.start_slot)' "$eras")" --arg totals "$totals" '
  def round4: (. * 10000 | round) / 10000;
  def era_of($s): ($eras | map(select(.start_slot <= $s)) | last // $eras[0]).name;
  ($totals | split("\n") | map(split("\t"))) as $t
  | [range(1; $rows | length) as $i
      | {lo: $rows[$i - 1].slot, hi: $rows[$i].slot, dt: ($rows[$i].elapsed_s - $rows[$i - 1].elapsed_s),
         changes: (($t | map(select(.[0] == "P" and (.[1] | tonumber) == $i)) | .[0][2] | tonumber))}
      | . + {era: era_of(.lo), end_era: era_of(.hi)}] as $pairs
  | ($pairs | map(select(.era == .end_era and .dt > 0))) as $used
  | {excluded_intervals: (($pairs | length) - ($used | length)),
     eras: [$eras[] | .name as $n | ($used | map(select(.era == $n))) as $u | select($u | length > 0)
            | {name: $n, slot_range: {from: ($u | map(.lo) | min), to: ($u | map(.hi) | max)}, intervals: ($u | length),
               changes: ($u | map(.changes) | add), seconds: ($u | map(.dt) | add)}
              + (if ($u | map(.dt) | add) > 0 then {rate_changes_per_s: (($u | map(.changes) | add) / ($u | map(.dt) | add) | round4)} else {} end)]}')
[[ $(jq '.eras | length' <<<"$observed") -gt 0 ]] || die "no pair of samples lies inside one era: no rate to publish"

stats_sha=$(sha256sum "$stats" | cut -d' ' -f1)
snapshots=${RETAIN_DIR:-${TMPDIR:-/tmp}/lockness-snapshots}/$network
if [[ ${LOCKNESS_FIXTURES:-} != 1 ]]; then
  case $(realpath -m -- "$snapshots") in
    /srv/prod-hot | /srv/prod-hot/*) die "RETAIN_DIR $snapshots is under the production volume" ;;
  esac
fi
mkdir -p "$snapshots"
snapshot=$snapshots/block-stats-$stats_sha.tsv
cp "$stats" "$snapshot"
jq -S -n --arg network "$network" --arg hardware "$hardware" --argjson o "$observed" --argjson last "$last" \
  --arg stats "$stats_source" --arg snapshot "$snapshot" --arg stats_sha "$stats_sha" --argjson stats_bytes "$(stat -c %s "$stats")" \
  --arg raw_sha "$(sha256sum "$samples" | cut -d' ' -f1)" \
  --arg eras_sha "$(sha256sum "$eras" | cut -d' ' -f1)" --arg eras_source "$(jq -r '.source' "$eras")" '
  {recipe: "address-sync-rates \($network)", network: $network, part: "address-tree", status: "measured",
   chain_point: $last.point, hardware: $hardware, processed_slot: $last.slot, elapsed_s: $last.elapsed_s,
   excluded_intervals: $o.excluded_intervals, eras: $o.eras,
   observation: "UTxO changes per second of the sync inside each era, from the samples of the run and the block statistics of the archive scan; no total and no projection",
   sources: {samples: "address-tree-rates-samples.tsv", block_statistics: $stats, era_history: "inputs/eras.json (\($eras_source))"},
   inputs: [{file: "block-stats.tsv", path: $stats, snapshot: $snapshot, sha256: $stats_sha, bytes: $stats_bytes}, {file: "inputs/eras.json", sha256: $eras_sha}],
   raw: [{file: "address-tree-rates-samples.tsv", sha256: $raw_sha}]}' >"$stage/address-tree-rates.json"
publish "$network" "$stage" address-tree-rates-samples.tsv address-tree-rates.json
