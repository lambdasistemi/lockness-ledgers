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
part() {  # <part> <column>...: the result of a part from the sizes of its columns
  local name=$1
  shift
  jq -S --arg network "$network" --arg hardware "$hardware" --arg part "$name" --arg sha "$sha" \
    --argjson columns "$(printf '%s\n' "$@" | jq -R . | jq -s .)" '
    . as $r
    | [$r.columns[] | select(.name as $n | $columns | index($n))] as $mine
    | {recipe: "archive-sizes \($network)", network: $network, part: $part, status: "measured",
       chain_point: $r.chain_point, hardware: $hardware,
       db_bytes: ($mine | map(.key_bytes + .value_bytes) | add),
       entries: ($mine | map({key: .name, value: .entries}) | from_entries),
       directory_bytes: $r.directory_bytes,
       engine_log_bytes: ($r.columns[] | select(.name == "rollback") | .key_bytes + .value_bytes),
       raw: [{file: "archive-sizes.txt", sha256: $sha}]}' "$stage/archive-sizes.txt"
}
part archive-index tx_index blocks >"$stage/archive-index-tip.json"
part archive-copy filtered live >"$stage/archive-copy-tip.json"
part lineage-indexes spent_by asset_txs >"$stage/lineage-indexes-tip.json"
publish "$network" "$stage" archive-sizes.txt archive-index-tip.json archive-copy-tip.json lineage-indexes-tip.json
