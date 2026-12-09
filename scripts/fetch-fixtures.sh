#!/usr/bin/env bash
# Fetch the real blocks the tests read, once, from a node.
#
# usage: fetch-fixtures.sh
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), the scanner
# executable; FIXTURE_DIR (default test/fixtures).
#
# Reads <FIXTURE_DIR>/requests.tsv, one block per line, tab separated: name,
# network, slot and hash of the block before it (the word "origin" in both
# columns for the first block of a chain), and a note on why the test needs it.
# For each line the block is read from the node of that network through its
# node-to-client socket and written, as the node sends it, to
# <FIXTURE_DIR>/blocks/<name>.bin. <FIXTURE_DIR>/blocks.tsv records, for each
# file, the network, the points of the block before it and of the block itself,
# and the sha256 of the file.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

dir=${FIXTURE_DIR:-$here/test/fixtures}
scan=${ARCHIVE_SCAN:-nix run .#archive-scan --}
requests=$dir/requests.tsv
[[ -s $requests ]] || die "no requests at $requests"
mkdir -p "$dir/blocks"

record=$(mktemp)
trap 'rm -f "$record"' EXIT
printf 'name\tnetwork\tafter_slot\tafter_hash\tslot\thash\tsha256\tnote\n' >"$record"

while IFS=$'\t' read -r name network after_slot after_hash note; do
  [[ -n $name && $name != name ]] || continue
  [[ $name =~ ^[a-z0-9-]+$ ]] || die "bad fixture name '$name'"
  check_network "$network"
  file=$dir/blocks/$name.bin
  point_args=()
  if [[ $after_slot != origin ]]; then
    [[ $after_slot =~ ^[0-9]+$ && $after_hash =~ ^[0-9a-f]{64}$ ]] || die "$name: bad predecessor point"
    point_args=(--after-slot "$after_slot" --after-hash "$after_hash")
  fi
  # shellcheck disable=SC2086
  point=$($scan fetch-block --network "$network" "${point_args[@]}" --output "$file.part") || die "$name: the node did not give the block"
  mv "$file.part" "$file"
  read -r slot hash <<<"$point"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "$network" "$after_slot" "$after_hash" "$slot" "$hash" \
    "$(sha256sum "$file" | cut -d' ' -f1)" "$note" >>"$record"
done <"$requests"

mv "$record" "$dir/blocks.tsv"
trap - EXIT
echo "fetch-fixtures: wrote $dir/blocks.tsv" >&2
