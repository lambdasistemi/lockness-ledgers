#!/usr/bin/env bash
# Cost of retaining chain points: the changed leaves per retained point, the storage per day and the read latency,
# for four sampling intervals: every block, every 10 blocks, every hour (3600 s) and every epoch.
#
# usage: retained-curve.sh <network>
# Environment: ARCHIVE_DIR (the archive whose change-stream.tsv and block-stats.tsv are read), UNDO_RATE_PER_S and
# RATE_SOURCE (the rate at which the engine undoes a UTxO change, and where it is cited from), NODE_BYTES and
# NODE_BYTES_SOURCE (the size of one interior node of the tree, and where it is cited from), RETAIN_DIR (where the
# copies of the two inputs are kept, default <TMPDIR>/lockness-snapshots/<network>, never under the production
# volume), SIZING_ROOT, RESULTS_DIR.
#
# Reads the change stream of the archive (the blocks of the trailing window, with every output created and every
# output spent), its block statistics, the address-tree tip result <results>/<network>/address-tree-tip.json (the
# database bytes and the chain point) and the era history <results>/<network>/inputs/eras.json (epoch length and slot
# length). The two big files are appended to by the scan: each is moved into the retained copy once and everything,
# the hashes included, is computed from the copy. Every slot that two of the sources name must name the same block
# hash, and the stream and the statistics must agree on the number of outputs created and spent in every block: a
# block of the stream that disagrees is refused naming its slot, except the last, which is the one a scan still
# writing can have torn, and is cut back (with a final line left half written) before anything is computed; the
# result names the end point and the number of blocks cut.
#
# A changed leaf is an output created or spent inside an interval; one created and spent inside the same interval is
# not a change of that interval. The storage per retained day is the leaf term, the changed leaves times the bytes per
# leaf (database bytes over the leaf count at the tip, from the block statistics), plus the interior term, the changed
# leaves times the interior nodes per changed leaf (the depth of the tree, an estimate) times NODE_BYTES. The latency
# of reading a point d intervals back is the undo operations of d intervals over the undo rate, an estimate.
# Writes <results>/<network>/retained-points-curve.json.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
data=$(archive_dir "$network")
[[ ${UNDO_RATE_PER_S:-} =~ ^[0-9]+([.][0-9]+)?$ && ${UNDO_RATE_PER_S} != 0 && ${UNDO_RATE_PER_S} != 0.0 ]] || die "UNDO_RATE_PER_S must be a positive number"
[[ -n ${RATE_SOURCE:-} ]] || die "RATE_SOURCE must say where the undo rate is cited from"
[[ ${NODE_BYTES:-} =~ ^[1-9][0-9]*$ ]] || die "NODE_BYTES must be a positive integer"
[[ -n ${NODE_BYTES_SOURCE:-} ]] || die "NODE_BYTES_SOURCE must say where the size of an interior node is cited from"
tip=$results/$network/address-tree-tip.json
eras=$results/$network/inputs/eras.json
for f in "$data/change-stream.tsv" "$data/block-stats.tsv" "$tip" "$eras"; do
  [[ -s $f ]] || die "no $f"
done
hardware=$(hardware_id)
jq -e '.status == "measured" and (.db_bytes | type == "number" and . > 0) and (.chain_point.slot | type == "number") and (.chain_point.block_hash | test("^[0-9a-f]{64}$"))' "$tip" >/dev/null ||
  die "$tip is not a measured tip result with database bytes and a chain point"
jq -e '(.epoch_slots | type == "number" and . > 0) and (.slot_length_s | type == "number" and . > 0)' "$eras" >/dev/null || die "$eras holds no epoch length and slot length"
epoch_slots=$(jq '.epoch_slots' "$eras")
slot_length=$(jq '.slot_length_s' "$eras")
hour_slots=$(awk -v l="$slot_length" 'BEGIN { printf "%d", 3600 / l }')

snapshots=${RETAIN_DIR:-${TMPDIR:-/tmp}/lockness-snapshots}/$network
if [[ ${LOCKNESS_FIXTURES:-} != 1 ]]; then
  case $(realpath -m -- "$snapshots") in
    /srv/prod-hot | /srv/prod-hot/*) die "RETAIN_DIR $snapshots is under the production volume" ;;
  esac
fi
mkdir -p "$snapshots"
stage=$(mktemp -d "$snapshots/.stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
cp "$data/change-stream.tsv" "$stage/change-stream.tsv"
cp "$data/block-stats.tsv" "$stage/block-stats.tsv"
stream_sha=$(sha256sum "$stage/change-stream.tsv" | cut -d' ' -f1)
stats_sha=$(sha256sum "$stage/block-stats.tsv" | cut -d' ' -f1)

first_slot=$(awk -F'\t' '$1 == "B" { print $2; exit }' "$stage/change-stream.tsv")
[[ $first_slot =~ ^[0-9]+$ ]] || die "the change stream holds no block"
tip_slot=$(jq '.chain_point.slot' "$tip")

# block statistics: the leaves at the tip slot, the last slot, the hash of every slot of the window
stats=$(awk -F'\t' -v tip="$tip_slot" -v from="$first_slot" -v out="$stage/window-hashes.tsv" '
  { s = $1 + 0 }
  s <= tip { created += $4; spent += $6 }
  s == tip { at_tip = $2 }
  s >= from { print s "\t" $2 "\t" $4 "\t" $6 > out }
  END { print "L\t" created - spent; print "M\t" s; print "T\t" at_tip }' "$stage/block-stats.tsv")
leaves=$(awk -F'\t' '$1 == "L" { print $2 }' <<<"$stats")
last_stat=$(awk -F'\t' '$1 == "M" { print $2 }' <<<"$stats")
tip_stat_hash=$(awk -F'\t' '$1 == "T" { print $2 }' <<<"$stats")
(( last_stat >= tip_slot )) || die "the block statistics end at slot $last_stat, before the slot $tip_slot of the tip result"
(( leaves > 0 )) || die "the block statistics give no leaf at the tip slot $tip_slot"
tip_hash=$(jq -r '.chain_point.block_hash' "$tip")
[[ $tip_hash == "$tip_stat_hash" ]] ||
  die "slot $tip_slot is named by two sources with different block hashes: the tip result $tip_hash, the block statistics ${tip_stat_hash:-none}"

# a line half written at the end is dropped; a last block whose counts differ from the statistics is cut; any other disagreement refuses
torn_line=0
if [[ -n $(tail -c 1 "$stage/change-stream.tsv") ]]; then
  sed -i '$ d' "$stage/change-stream.tsv"
  torn_line=1
fi
check=$(awk -F'\t' -v hashes="$stage/window-hashes.tsv" '
  function finish() { if (idx > 0 && (c != cr[slot] || s != sp[slot])) { bad[idx] = slot; badline[idx] = bline } }
  BEGIN { while ((getline line < hashes) > 0) { split(line, f, "\t"); cr[f[1] + 0] = f[3] + 0; sp[f[1] + 0] = f[4] + 0 } }
  $1 == "B" { finish(); idx++; slot = $2 + 0; bline = NR; c = 0; s = 0; next }
  $1 == "C" { c++; next }
  $1 == "S" { s++ }
  END {
    finish()
    for (i in bad) if (i + 0 < idx) { print "ERR\tslot " bad[i] ": the change stream and the block statistics count a different number of outputs created or spent"; exit 4 }
    if (idx in bad) print "TRIM\t" badline[idx]; else print "OK"
  }' "$stage/change-stream.tsv") || die "$(awk -F'\t' '$1 == "ERR" { print $2 }' <<<"$check")"
trimmed=0
if [[ $check == TRIM* ]]; then
  cut_line=${check#TRIM$'\t'}
  head -n "$((cut_line - 1))" "$stage/change-stream.tsv" >"$stage/trimmed.tsv"
  mv "$stage/trimmed.tsv" "$stage/change-stream.tsv.cut"
  trimmed=1
fi
stream_input=$stage/change-stream.tsv
[[ $trimmed == 0 ]] || stream_input=$stage/change-stream.tsv.cut
grep -q '^B	' "$stream_input" || die "nothing is left of the change stream after the last block was cut"

# the stream: changed leaves per cadence, with the outputs created and spent inside one interval left out
counts=$(awk -F'\t' -v hour="$hour_slots" -v epoch="$epoch_slots" -v hashes="$stage/window-hashes.tsv" '
  function interval(cad, idx, slot) {
    if (cad == 1) return idx
    if (cad == 2) return int((idx - 1) / 10)
    if (cad == 3) return int(slot / hour)
    return int(slot / epoch)
  }
  BEGIN { while ((getline line < hashes) > 0) { split(line, f, "\t"); known[f[1] + 0] = f[2] } }
  $1 == "B" {
    idx++; slot = $2 + 0
    if (!(slot in known)) { print "ERR\tno block statistic at stream slot " slot; exit 4 }
    if (known[slot] != $3) { print "ERR\tslot " slot " is named by two sources with different block hashes: the change stream " $3 ", the block statistics " known[slot]; exit 4 }
    if (idx == 1) first = slot
    last = slot; lasthash = $3
    next
  }
  $1 == "C" { for (c = 1; c <= 4; c++) iv[c, $2] = interval(c, idx, slot); made[$2] = 1; next }
  $1 == "S" {
    for (c = 1; c <= 4; c++) {
      if ($2 in made) { if (iv[c, $2] != interval(c, idx, slot)) leaves[c] += 2 }
      else leaves[c] += 1
    }
    spent[$2] = 1; next
  }
  END {
    for (o in made) if (!(o in spent)) for (c = 1; c <= 4; c++) leaves[c] += 1
    print "W\t" first "\t" last "\t" idx "\t" lasthash
    for (c = 1; c <= 4; c++) print "N\t" c "\t" leaves[c] + 0
    print "I\t" interval(1, idx, last) - interval(1, 1, first) + 1 "\t" interval(2, idx, last) - interval(2, 1, first) + 1 "\t" interval(3, idx, last) - interval(3, 1, first) + 1 "\t" interval(4, idx, last) - interval(4, 1, first) + 1
  }' "$stream_input") || die "$(awk -F'\t' '$1 == "ERR" { print $2 }' <<<"$counts")"
window=$(awk -F'\t' '$1 == "W"' <<<"$counts")
IFS=$'\t' read -r _ w_first w_last w_blocks w_hash <<<"$window"
stream_end_hash=$w_hash
(( w_last > w_first )) || die "the change stream spans a single slot: no storage per day"
if (( w_last == tip_slot )) && [[ $stream_end_hash != "$tip_hash" ]]; then
  die "slot $tip_slot is named by two sources with different block hashes: the tip result $tip_hash, the change stream $stream_end_hash"
fi

mv "$stage/change-stream.tsv" "$snapshots/change-stream-$stream_sha.tsv"
mv "$stage/block-stats.tsv" "$snapshots/block-stats-$stats_sha.tsv"
db_bytes=$(jq '.db_bytes' "$tip")
jq -S -n --arg network "$network" --arg hardware "$hardware" --arg counts "$counts" \
  --argjson first "$w_first" --argjson last "$w_last" --argjson blocks "$w_blocks" --arg hash "$stream_end_hash" --argjson trimmed "$trimmed" --argjson torn "$torn_line" \
  --argjson leaves "$leaves" --argjson db "$db_bytes" --argjson slot_length "$slot_length" \
  --argjson rate "$UNDO_RATE_PER_S" --arg rate_source "$RATE_SOURCE" --argjson node "$NODE_BYTES" --arg node_source "$NODE_BYTES_SOURCE" \
  --arg stream "$data/change-stream.tsv" --arg stream_snapshot "$snapshots/change-stream-$stream_sha.tsv" --arg stream_sha "$stream_sha" --argjson stream_bytes "$(stat -c %s "$snapshots/change-stream-$stream_sha.tsv")" \
  --arg stats "$data/block-stats.tsv" --arg stats_snapshot "$snapshots/block-stats-$stats_sha.tsv" --arg stats_sha "$stats_sha" --argjson stats_bytes "$(stat -c %s "$snapshots/block-stats-$stats_sha.tsv")" \
  --arg eras_sha "$(sha256sum "$eras" | cut -d' ' -f1)" --arg tip_sha "$(sha256sum "$tip" | cut -d' ' -f1)" '
  def round1: (. * 10 | round) / 10;
  ($counts | split("\n") | map(split("\t"))) as $t
  | ($t | map(select(.[0] == "I"))[0] | .[1:] | map(tonumber)) as $points
  | ($leaves | log / (2 | log) | ceil) as $depth
  | ($db / $leaves) as $per_leaf
  | (($last - $first) * $slot_length / 86400) as $days
  | ["every-block", "every-10-blocks", "every-hour", "every-epoch"] as $names
  | {recipe: "retained-curve \($network)", network: $network, part: "retained-points", status: "measured",
     chain_point: {slot: $last, block_hash: $hash}, hardware: $hardware,
     window: {first_slot: $first, last_slot: $last, blocks: $blocks}, trimmed_blocks: $trimmed, torn_line_dropped: ($torn == 1),
     tree: {db_bytes: $db, leaves: $leaves, depth: $depth, bytes_per_leaf: $per_leaf, interior_nodes_per_changed_leaf: $depth,
            bytes_per_node: $node, bytes_per_node_source: $node_source},
     rates: {undo_per_s: $rate, source: $rate_source},
     intervals: [range(0; 4) as $i
       | ($t | map(select(.[0] == "N" and (.[1] | tonumber) == ($i + 1)))[0][2] | tonumber) as $n
       | $points[$i] as $p
       | ($n * $per_leaf / $days) as $leaf
       | ($n * $depth * $node / $days) as $interior
       | {name: $names[$i], retained_points: $p, changed_leaves: $n, leaves_per_point: ($n / $p),
          leaf_bytes_per_day: $leaf, interior_bytes_per_day: $interior, storage_bytes_per_day: ($leaf + $interior),
          latency_s: ([1, 10, 100] | map({key: tostring, value: ($n / $p * . / $rate)}) | from_entries)}],
     estimates: {interior_bytes_per_day: "changed leaves times the depth of the tree times the cited bytes per interior node",
                 latency_s: "undo operations of d intervals over the cited undo rate"},
     derivation: "A changed leaf is an output created or spent inside an interval; one created and spent inside the same interval is not counted for it. The leaf term of the storage per day is the changed leaves of the window times the bytes per leaf (database bytes of the address tree at the tip over the leaf count at the tip, from the block statistics), over the days of the window; the interior term is the changed leaves times the depth of the tree (interior nodes per changed leaf) times the cited bytes per interior node, over the same days. The latency of reading a point d intervals back is d times the changed leaves per retained point over the cited undo rate.",
     inputs: [{file: "change-stream.tsv", path: $stream, snapshot: $stream_snapshot, sha256: $stream_sha, bytes: $stream_bytes},
              {file: "block-stats.tsv", path: $stats, snapshot: $stats_snapshot, sha256: $stats_sha, bytes: $stats_bytes},
              {file: "address-tree-tip.json", sha256: $tip_sha}, {file: "inputs/eras.json", sha256: $eras_sha}]}' >"$stage/retained-points-curve.json"
publish "$network" "$stage" retained-points-curve.json
