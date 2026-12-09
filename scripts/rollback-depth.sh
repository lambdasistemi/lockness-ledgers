#!/usr/bin/env bash
# What rolling back the deepest blocks costs: the inverse operations of the last k blocks and the time to apply them.
#
# usage: rollback-depth.sh <network>
# Environment: ROLLBACK_DEPTH (default 2160, the deepest rollback the chain allows), UNDO_RATE_PER_S and RATE_SOURCE
# (the rate at which the engine undoes a UTxO change, and where it is cited from), ARCHIVE_DIR (the archive whose
# change-stream.tsv is read), RETAIN_DIR (where the copy of the change stream is kept, default
# <TMPDIR>/lockness-snapshots/<network>, never under the production volume), SIZING_ROOT, RESULTS_DIR.
#
# Reads the change stream of the archive, copied once and kept under its hash. The last ROLLBACK_DEPTH blocks of the
# stream give the outputs created, whose rollback is a removal, and the outputs spent, whose rollback is an insertion
# of the output again. The bytes of a created output are in its line; the bytes of a spent output are those of the line
# that created it when the stream holds it, and are counted apart as unknown otherwise. The time is the operations over
# the cited rate, an estimate. A stream of fewer blocks than the depth is refused. When the tip result of the address
# tree names the slot of the last block, it must name the same block hash.
# Writes <results>/<network>/address-tree-rollback.json.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
data=$(archive_dir "$network")
depth=${ROLLBACK_DEPTH:-2160}
[[ $depth =~ ^[1-9][0-9]*$ ]] || die "ROLLBACK_DEPTH must be a positive integer"
[[ ${UNDO_RATE_PER_S:-} =~ ^[0-9]+([.][0-9]+)?$ && ${UNDO_RATE_PER_S} != 0 && ${UNDO_RATE_PER_S} != 0.0 ]] || die "UNDO_RATE_PER_S must be a positive number"
[[ -n ${RATE_SOURCE:-} ]] || die "RATE_SOURCE must say where the undo rate is cited from"
[[ -s $data/change-stream.tsv ]] || die "no change stream at $data/change-stream.tsv"
hardware=$(hardware_id)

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
sha=$(sha256sum "$stage/change-stream.tsv" | cut -d' ' -f1)

blocks=$(grep -c '^B	' "$stage/change-stream.tsv" || true)
(( blocks >= depth )) || die "the change stream holds $blocks blocks, fewer than the depth $depth"
counts=$(awk -F'\t' -v from="$((blocks - depth + 1))" '
  $1 == "B" { idx++; last_slot = $2; last_hash = $3; next }
  $1 == "C" { size[$2] = $3; if (idx >= from) { created++; created_bytes += $3; made[$2] = 1 } next }
  $1 == "S" && idx >= from { spent++; if ($2 in size) known += size[$2]; else unknown++ }
  END { print created + 0 "\t" created_bytes + 0 "\t" spent + 0 "\t" known + 0 "\t" unknown + 0 "\t" last_slot "\t" last_hash }' "$stage/change-stream.tsv")
IFS=$'\t' read -r created created_bytes spent spent_known spent_unknown last_slot last_hash <<<"$counts"

tip=$results/$network/address-tree-tip.json
if [[ -s $tip ]] && [[ $(jq -r '.chain_point.slot' "$tip") == "$last_slot" ]]; then
  [[ $(jq -r '.chain_point.block_hash' "$tip") == "$last_hash" ]] ||
    die "slot $last_slot is named by two sources with different block hashes: the tip result $(jq -r '.chain_point.block_hash' "$tip"), the change stream $last_hash"
fi

mv "$stage/change-stream.tsv" "$snapshots/change-stream-$sha.tsv"
jq -S -n --arg network "$network" --arg hardware "$hardware" --argjson depth "$depth" --argjson created "$created" \
  --argjson created_bytes "$created_bytes" --argjson spent "$spent" --argjson known "$spent_known" --argjson unknown "$spent_unknown" \
  --argjson slot "$last_slot" --arg hash "$last_hash" --argjson rate "$UNDO_RATE_PER_S" --arg rate_source "$RATE_SOURCE" \
  --arg path "$data/change-stream.tsv" --arg snapshot "$snapshots/change-stream-$sha.tsv" --arg sha "$sha" --argjson bytes "$(stat -c %s "$snapshots/change-stream-$sha.tsv")" '
  ($created + $spent) as $ops
  | {recipe: "rollback-depth \($network)", network: $network, part: "address-tree", status: "measured",
     chain_point: {slot: $slot, block_hash: $hash}, hardware: $hardware,
     depth: $depth, blocks: $depth, created: $created, created_bytes: $created_bytes,
     spent: $spent, spent_bytes_known: $known, spent_size_unknown: $unknown,
     inverse_bytes_known: ($created_bytes + $known), operations: $ops,
     rates: {undo_per_s: $rate, source: $rate_source}, rollback_s: ($ops / $rate),
     estimates: {rollback_s: "operations of the last blocks over the cited undo rate"},
     derivation: "The inverse operations of the last \($depth) blocks are the outputs they created, removed again, and the outputs they spent, inserted again: \($ops) operations. The time is those operations over the cited undo rate of \($rate) per second. The bytes are those of the created outputs and of the spent outputs whose creating line the stream holds; \($unknown) spent outputs were created before the stream begins and their size is not counted.",
     inputs: [{file: "change-stream.tsv", path: $path, snapshot: $snapshot, sha256: $sha, bytes: $bytes}]}' >"$stage/address-tree-rollback.json"
publish "$network" "$stage" address-tree-rollback.json
