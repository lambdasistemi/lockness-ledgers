#!/usr/bin/env bash
# Estimate the total time of an address-tree sync that has not reached the tip.
#
# usage: address-sync-estimate.sh <network>
# Environment: ARCHIVE_DIR (the archive whose block-stats.tsv gives the changes of each block),
# SIZING_ROOT, RESULTS_DIR.
#
# Reads <root>/<network>/samples.tsv, <root>/<network>/<ARCHIVE_DIR>/block-stats.tsv (one line per block:
# slot, hash, transactions, outputs created, bytes created, outputs spent) and the era history
# <results>/<network>/inputs/eras.json. Each pair of consecutive samples that lies inside one era gives the
# changes (outputs created plus spent) of the blocks between them over the time between them: the rate of that
# era. A pair that crosses an era boundary is left out and counted. The time still to come is, for each era, the
# changes of the blocks after the last processed slot up to the tip slot of the last sample divided by the rate
# of the era. Writes <results>/<network>/address-tree-estimate.json with status estimate and its derivation.
#
# Both files are appended to by other processes: each is copied once and everything, the hash included, is
# computed from the copy; the copy of the block statistics is kept, under RETAIN_DIR (default
# <TMPDIR>/lockness-snapshots/<network>, never under the sizing root), named by its sha256 in the result. Every
# slot that a sample and the block statistics both name must name the same block hash.
#
# Nothing is published when the block statistics end before the tip slot, when an era with changes still to
# come has no measured rate, or when the samples or the era history are missing.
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
cp "$samples_source" "$stage/address-tree-estimate-samples.tsv"
cp "$stats_source" "$stage/block-stats.tsv"
samples=$stage/address-tree-estimate-samples.tsv
stats=$stage/block-stats.tsv

rows=$(jq -Rs '
  def n: try tonumber catch null;
  split("\n")[1:] | map(select(length > 0) | split("\t"))
  | map({elapsed_s: (.[1] | n), ready: (try (.[9] | fromjson) catch null), point: (.[10] // "-")})
  | map(select((.ready.processedSlot | type) == "number" and (.elapsed_s | type) == "number"))
  | map({elapsed_s, slot: .ready.processedSlot, tip: .ready.tipSlot,
         point: ((.point | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$")? | .slot |= tonumber) // null)})' "$samples")
[[ $(jq length <<<"$rows") -ge 2 ]] || die "$samples holds fewer than two samples with a processed slot"
last=$(jq -c 'last' <<<"$rows")
jq -e '.point | type == "object" and .slot == ($last.slot)' --argjson last "$last" <<<"$last" >/dev/null ||
  die "the last sample carries no block hash for its processed slot"
processed=$(jq '.slot' <<<"$last")
tip=$(jq -e '.tip | numbers' <<<"$last") || die "the last sample carries no tip slot"
elapsed=$(jq '.elapsed_s' <<<"$last")

eras_arg=$(jq -r '.eras | sort_by(.start_slot) | map("\(.name):\(.start_slot)") | join(",")' "$eras")
named_arg=$(jq -r 'map(select(.point != null) | "\(.point.slot):\(.point.block_hash)") | unique | join(",")' <<<"$rows")
pairs_arg=$(jq -r '[range(1; length) as $i | {lo: .[$i - 1].slot, hi: .[$i].slot}] | map("\(.lo):\(.hi)") | join(",")' <<<"$rows")

# per pair of samples the changes of the blocks in (lo, hi]; per era the changes in (processed, tip]; the last slot read
totals=$(awk -F'\t' -v eras="$eras_arg" -v pairs="$pairs_arg" -v processed="$processed" -v tip="$tip" -v named="$named_arg" '
  function era_of(s,   i, r) { r = 1; for (i = 1; i <= ne; i++) if (s >= start[i]) r = i; return r }
  BEGIN {
    ne = split(eras, e, ","); for (i = 1; i <= ne; i++) { split(e[i], f, ":"); name[i] = f[1]; start[i] = f[2] + 0 }
    np = split(pairs, p, ","); for (i = 1; i <= np; i++) { split(p[i], f, ":"); lo[i] = f[1] + 0; hi[i] = f[2] + 0; chg[i] = 0 }
    nn = split(named, nm, ","); for (i = 1; i <= nn; i++) { split(nm[i], f, ":"); want[f[1] + 0] = f[2] }
    k = 1; previous = -1
  }
  {
    s = $1 + 0; c = $4 + $6
    if (s <= previous) { print "UNSORTED\t" NR; exit 3 }
    previous = s
    while (k <= np && s > hi[k]) k++
    if (k <= np && s > lo[k]) chg[k] += c
    if (s > processed && s <= tip) rem[era_of(s)] += c
    if (s == processed) atprocessed = $2
    if ((s in want) && want[s] != $2) wrong = wrong s ":" want[s] ":" $2 " "
  }
  END {
    for (i = 1; i <= np; i++) print "P\t" i "\t" chg[i]
    for (i = 1; i <= ne; i++) print "R\t" name[i] "\t" rem[i] + 0
    print "M\t" previous
    print "H\t" atprocessed
    print "X\t" wrong
  }' "$stats") || die "$stats is not in increasing slot order"
statistics_hash=$(awk -F'\t' '$1 == "H" { print $2 }' <<<"$totals")
[[ -n $statistics_hash ]] || die "the block statistics hold no block at the processed slot $processed"
mismatch=$(awk -F'\t' '$1 == "X" { print $2 }' <<<"$totals")
if [[ -n $mismatch ]]; then
  IFS=: read -r bad_slot sample_hash statistics_hash _ <<<"$mismatch"
  statistics_hash=${statistics_hash%% *}
  die "slot $bad_slot is named by two sources with different block hashes: the sample $sample_hash, the block statistics $statistics_hash"
fi
last_stat_slot=$(awk -F'\t' '$1 == "M" { print $2 }' <<<"$totals")
(( last_stat_slot >= tip )) || die "the block statistics end at slot $last_stat_slot, before the tip slot $tip: no complete estimate"

result=$(jq -n \
  --argjson rows "$rows" --argjson last "$last" --argjson eras "$(jq -c '.eras | sort_by(.start_slot)' "$eras")" \
  --arg totals "$totals" --argjson elapsed "$elapsed" --argjson processed "$processed" --argjson tip "$tip" '
  def round4: (. * 10000 | round) / 10000;
  def era_of($s): ($eras | map(select(.start_slot <= $s)) | last // $eras[0]).name;
  ($totals | split("\n") | map(split("\t"))) as $t
  | [range(1; $rows | length) as $i
      | {lo: $rows[$i - 1].slot, hi: $rows[$i].slot, dt: ($rows[$i].elapsed_s - $rows[$i - 1].elapsed_s),
         changes: (($t | map(select(.[0] == "P" and (.[1] | tonumber) == $i)) | .[0][2] | tonumber))}
      | . + {era: era_of(.lo), end_era: era_of(.hi)}] as $pairs
  | ($pairs | map(select(.era == .end_era and .dt > 0))) as $used
  | ($pairs | length - ($used | length)) as $excluded
  | [$eras[] | .name as $n
      | ($used | map(select(.era == $n))) as $u
      | {name: $n, intervals: ($u | length),
         remaining_changes: (($t | map(select(.[0] == "R" and .[1] == $n)) | .[0][2] | tonumber))}
        + (if ($u | map(.dt) | add // 0) > 0 then {rate_changes_per_s: (($u | map(.changes) | add) / ($u | map(.dt) | add) | round4)} else {} end)] as $by_era
  | ($by_era | map(select(.remaining_changes > 0 and (has("rate_changes_per_s") | not)) | .name)) as $unmeasured
  | if ($unmeasured | length) > 0 then error("no measured rate for the era \($unmeasured | join(", ")), which still has changes to come")
    else
      ($by_era | map(if .remaining_changes > 0 then .remaining_changes / .rate_changes_per_s else 0 end) | add | round4) as $remaining
      | {by_era: $by_era, excluded: $excluded, remaining_s: $remaining}
    end') || die "no estimate: an era with changes still to come has no measured rate"

derivation="The rate of an era is the changes (outputs created plus outputs spent, from the block statistics of the archive scan) of the blocks between two consecutive samples of the sync, over the time between them, summed over the samples inside the era; a pair of samples that crosses an era boundary is left out. The time still to come is, for each era, the changes of the blocks after slot $processed up to the tip slot $tip of the last sample divided by the rate of that era. The total is the time already elapsed plus the time still to come."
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
jq -S -n --arg network "$network" --arg hardware "$hardware" --arg derivation "$derivation" --argjson r "$result" --argjson last "$last" \
  --argjson elapsed "$elapsed" --argjson processed "$processed" --argjson tip "$tip" \
  --arg stats "$stats_source" --arg snapshot "$snapshot" --arg stats_sha "$stats_sha" --argjson stats_bytes "$(stat -c %s "$stats")" \
  --arg raw_sha "$(sha256sum "$stage/address-tree-estimate-samples.tsv" | cut -d' ' -f1)" \
  --arg eras_sha "$(sha256sum "$eras" | cut -d' ' -f1)" --arg eras_source "$(jq -r '.source' "$eras")" '
  {recipe: "address-sync-estimate \($network)", network: $network, part: "address-tree", status: "estimate",
   chain_point: $last.point, hardware: $hardware,
   elapsed_s: $elapsed, remaining_s: $r.remaining_s, estimate_total_s: (($elapsed + $r.remaining_s) * 10000 | round) / 10000,
   processed_slot: $processed, tip_slot: $tip, excluded_intervals: $r.excluded, eras: $r.by_era,
   sources: {samples: "address-tree-estimate-samples.tsv", block_statistics: $stats, era_history: "inputs/eras.json (\($eras_source))"},
   inputs: [{file: "block-stats.tsv", path: $stats, snapshot: $snapshot, sha256: $stats_sha, bytes: $stats_bytes}, {file: "inputs/eras.json", sha256: $eras_sha}],
   derivation: $derivation,
   formula: "estimate_total_s = elapsed_s + the sum over eras of remaining_changes / rate_changes_per_s",
   estimates: {estimate_total_s: "elapsed time plus, for each era, the changes still to come divided by the measured rate of that era"},
   raw: [{file: "address-tree-estimate-samples.tsv", sha256: $raw_sha}]}' >"$stage/address-tree-estimate.json"
publish "$network" "$stage" address-tree-estimate-samples.tsv address-tree-estimate.json
