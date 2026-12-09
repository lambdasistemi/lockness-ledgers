#!/usr/bin/env bash
# Record what each part of the archive database holds.
#
# usage: archive-sizes.sh <network>
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), SIZING_ROOT,
# RESULTS_DIR.
#
# Reads every entry of every column of <root>/<network>/archive/db (the scan must
# have ended) and writes, under <results>/<network>/, archive-index-tip.json
# (transaction index and block rows), archive-copy-tip.json (filtered copy and
# its live outputs) and lineage-indexes-tip.json (spent-by and asset columns),
# each with db_bytes, the bytes of the keys and values of its columns before
# compression, and the size of the database directory on disk, with the raw
# output of the scanner, archive-sizes.txt, named by its sha256. An empty
# database, a scanner that fails or an unreadable answer writes nothing.
#
# A database cannot be opened without changing its files. When <root>/<network>/<archive>/original-reading.txt exists
# the directory holds a copy made after that reading of the original (source=<path>, du_sb=<bytes of du -sb>, taken
# before the copy): the size on disk published is then the original's, the result names the original as copy_of, and the
# reading is kept as archive-db-original-reading.txt and named by its sha256. A reading with no source or no size
# stops the recipe.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
data=$(archive_dir "$network")
[[ -d $data/db ]] || die "no archive database at $data/db"
hardware=$(hardware_id)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
scan=${ARCHIVE_SCAN:-nix run .#archive-scan --}
# shellcheck disable=SC2086
$scan sizes --network "$network" --database "$data/db" >"$stage/archive-sizes.txt" || die "the scanner failed"
jq -e '.chain_point | type == "object"' "$stage/archive-sizes.txt" >/dev/null || die "the archive holds no block"

sha=$(sha256sum "$stage/archive-sizes.txt" | cut -d' ' -f1)

# a database that was copied before it was opened carries the reading of the original, taken before the copy
reading=$data/original-reading.txt
copy_of=
disk=null
readsha=
published=(archive-sizes.txt)
if [[ -e $reading ]]; then
  [[ $(grep -c '^source=.' "$reading" || true) -eq 1 && $(grep -c '^du_sb=[0-9][0-9]*$' "$reading" || true) -eq 1 ]] ||
    die "$reading names no single source and no single size in bytes (source=<path> and du_sb=<bytes>)"
  copy_of=$(sed -n 's/^source=//p' "$reading")
  disk=$(sed -n 's/^du_sb=//p' "$reading")
  cp "$reading" "$stage/archive-db-original-reading.txt"
  readsha=$(sha256sum "$stage/archive-db-original-reading.txt" | cut -d' ' -f1)
  published+=(archive-db-original-reading.txt)
fi
part() {  # <part> <column>...: the result of a part from the sizes of its columns
  local name=$1
  shift
  jq -S --arg network "$network" --arg hardware "$hardware" --arg part "$name" --arg sha "$sha" \
    --arg copy "$copy_of" --argjson disk "$disk" --arg readsha "$readsha" \
    --argjson columns "$(printf '%s\n' "$@" | jq -R . | jq -s .)" '
    . as $r
    | [$r.columns[] | select(.name as $n | $columns | index($n))] as $mine
    | {recipe: "archive-sizes \($network)", network: $network, part: $part, status: "measured",
       chain_point: $r.chain_point, hardware: $hardware,
       db_bytes: ($mine | map(.key_bytes + .value_bytes) | add),
       entries: ($mine | map({key: .name, value: .entries}) | from_entries),
       directory_bytes: (if $copy == "" then $r.directory_bytes else $disk end),
       engine_log_bytes: ($r.columns[] | select(.name == "rollback") | .key_bytes + .value_bytes),
       raw: ([{file: "archive-sizes.txt", sha256: $sha}] + (if $copy == "" then [] else [{file: "archive-db-original-reading.txt", sha256: $readsha}] end))}
      + (if $copy == "" then {} else {copy_of: $copy} end)' "$stage/archive-sizes.txt"
}
part archive-index tx_index blocks >"$stage/archive-index-tip.json"
part archive-copy filtered live >"$stage/archive-copy-tip.json"
part lineage-indexes spent_by asset_txs >"$stage/lineage-indexes-tip.json"
publish "$network" "$stage" "${published[@]}" archive-index-tip.json archive-copy-tip.json lineage-indexes-tip.json
