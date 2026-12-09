{ pkgs, site, src, components, lintPkgs, haskellChecks }:
let
  # A static HTTP server standing in for the sync service of the fixtures; in
  # "moving" mode every /metrics answer reports a later block.
  fixtureServer = pkgs.writeText "fixture-api.py" ''
    import http.server
    import json
    import sys

    directory, port_file, mode = sys.argv[1], sys.argv[2], sys.argv[3]
    calls = 0


    class Handler(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=directory, **kwargs)

        def log_message(self, *args):
            pass

        def do_GET(self):
            global calls
            if "broken" in self.path:
                self.send_error(500)
                return
            if "truncated" in self.path:
                self.send_response(200)
                self.send_header("Content-Length", "100")
                self.end_headers()
                self.wfile.write(b"x" * 10)
                return
            if mode == "moving" and self.path == "/metrics":
                calls += 1
                body = json.dumps({"lastBlockPoint": "%s@%d" % ("d" * 64, 1000 + calls)}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            super().do_GET()


    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(port_file, "w") as f:
        f.write(str(server.server_address[1]))
    server.serve_forever()
  '';

  # Every check is one writeShellApplication with a strict PATH, run inside
  # a runCommand so that `nix build .#checks.<system>.<name>` executes it.
  # The same store path is exposed as an app.
  scripts = {
    shellcheck = {
      runtimeInputs = [ pkgs.shellcheck pkgs.findutils pkgs.coreutils pkgs.gnugrep ];
      text = ''
        mapfile -t files < <(find scripts -type f | sort)
        if [ "''${#files[@]}" -eq 0 ]; then
          echo "shellcheck: no recipe scripts under scripts/" >&2
          exit 1
        fi
        for f in "''${files[@]}"; do
          if [ "$(head -n 1 "$f")" != "#!/usr/bin/env bash" ]; then
            echo "shellcheck: $f is not a bash recipe script" >&2
            exit 1
          fi
        done
        shellcheck --external-sources --source-path=SCRIPTDIR "''${files[@]}"
        echo "shellcheck: ''${#files[@]} recipe scripts clean"
      '';
    };

    # The strict build is the `site` package this check depends on.
    docs = {
      runtimeInputs = [ pkgs.coreutils pkgs.gnugrep ];
      text = ''
        site=${site}
        test -s "$site/sizing/index.html"
        if ! grep -q 'sizing/' "$site/index.html"; then
          echo "docs: the sizing page is not reachable from the front page navigation" >&2
          exit 1
        fi
        echo "docs: site built strictly, sizing page present and linked"
      '';
    };

    report-matches-results = {
      runtimeInputs = [
        pkgs.jq
        pkgs.gawk
        pkgs.just
        pkgs.coreutils
        pkgs.diffutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.findutils
      ];
      text = ''
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        LOCKNESS_FIXTURES=1
        export LOCKNESS_FIXTURES
        networks="preprod mainnet"
        rows="Address tree|Asset tree|Retained chain points|Archive index|Archive filtered copy|Lineage indexes"
        header="Part|Initial sync|Disk at tip|Memory at tip|Rollback at maximum depth|Answer size|Proof size|Latency"

        # report-matches-results: the page equals what the recipe generates.
        cp docs/sizing.md "$work/page.md"
        chmod u+w "$work/page.md"
        bash scripts/report.sh --results docs/results --page "$work/page.md"
        diff -u docs/sizing.md "$work/page.md"

        # the generation is idempotent
        cp "$work/page.md" "$work/again.md"
        bash scripts/report.sh --results docs/results --page "$work/again.md"
        diff -u "$work/page.md" "$work/again.md"

        # The results are discovered, never listed; an empty set proves nothing.
        mapfile -t results < <(find docs/results -mindepth 2 -maxdepth 2 -name '*.json' | sort)
        if [ "''${#results[@]}" -eq 0 ]; then
          echo "report-matches-results: no result files under docs/results" >&2
          exit 1
        fi
        test -s docs/results/host.json
        test -s docs/results/pending.json
        # hardware-recorded-once: one machine, every fact present
        jq -e '.hardware | (.id | type == "string" and length > 0)
          and (.cpu_model | type == "string" and length > 0)
          and (.logical_cpus | type == "number" and . > 0)
          and (.ram_bytes | type == "number" and . > 0)
          and (.data_volume.type | IN("nvme", "ssd", "hdd"))
          and (.data_volume.model | type == "string" and length > 0)' docs/results/host.json >/dev/null

        # reproducible-by-recipe: every result names the recipe that produced it,
        # and that recipe exists in the justfile.
        just --justfile justfile --summary | tr ' ' '\n' | sort >"$work/recipes"
        for f in docs/results/host.json "''${results[@]}"; do
          recipe=$(jq -er '.recipe | split(" ")[0]' "$f")
          if ! grep -qx -- "$recipe" "$work/recipes"; then
            echo "report-matches-results: $f names recipe '$recipe' which the justfile lacks" >&2
            exit 1
          fi
        done

        # one table per network: six rows, seven columns, in a fixed order
        for net in $networks; do
          awk -v net="$net" '
            $0 == "<!-- report:begin " net " -->" { on = 1; next }
            $0 == "<!-- report:end " net " -->" { on = 0 }
            on && /^\|/ { print }
          ' docs/sizing.md >"$work/$net.table"
          lines=$(wc -l <"$work/$net.table")
          if [ "$lines" -ne 8 ]; then
            echo "report-matches-results: $net table has $lines lines, expected 8 (header, rule, six rows)" >&2
            exit 1
          fi
          got_header=$(sed -n 1p "$work/$net.table" | awk -F'|' '{ for (i = 2; i < NF; i++) { gsub(/^ +| +$/, "", $i); printf "%s%s", (i > 2 ? "|" : ""), $i } }')
          if [ "$got_header" != "$header" ]; then
            echo "report-matches-results: $net header is '$got_header'" >&2
            exit 1
          fi
          got_rows=$(sed -n '3,$p' "$work/$net.table" | awk -F'|' '{ gsub(/^ +| +$/, "", $2); printf "%s%s", (NR > 1 ? "|" : ""), $2 }')
          if [ "$got_rows" != "$rows" ]; then
            echo "report-matches-results: $net rows are '$got_rows'" >&2
            exit 1
          fi
          bad=$(sed -n '3,$p' "$work/$net.table" | awk -F'|' 'NF != 10 { print }')
          if [ -n "$bad" ]; then
            echo "report-matches-results: $net row without seven columns: $bad" >&2
            exit 1
          fi

          # asset-tree-pending-honestly: no result exists for the asset tree yet
          asset=$(grep '^| Asset tree ' "$work/$net.table" | awk -F'|' '{ for (i = 3; i < NF; i++) { gsub(/^ +| +$/, "", $i); print $i } }')
          if [ "$(printf '%s\n' "$asset" | grep -c '^pending (')" -ne 7 ]; then
            echo "report-matches-results: $net asset tree row is not pending in every cell: $asset" >&2
            exit 1
          fi

          # every-cell-qualified: a cell is pending or carries a footnote reference
          # whose definition names the slot, the block hash and the hardware.
          awk -F'|' 'NR > 2 { for (i = 3; i < NF; i++) { gsub(/^ +| +$/, "", $i); print $i } }' "$work/$net.table" >"$work/$net.cells"
          while IFS= read -r cell; do
            case "$cell" in
              "pending ("*")") ;;
              *"[^"*"]")
                id=$(printf '%s' "$cell" | sed 's/.*\[^\(.*\)\]$/\1/')
                def=$(grep -F "[^$id]: " docs/sizing.md || true)
                if ! printf '%s' "$def" | grep -Eq 'slot [0-9]+, block [0-9a-f]{64}, hardware '; then
                  echo "report-matches-results: footnote $id lacks slot, block hash and hardware: $def" >&2
                  exit 1
                fi
                ;;
              *)
                echo "report-matches-results: unqualified cell in $net: $cell" >&2
                exit 1
                ;;
            esac
          done <"$work/$net.cells"
        done
        echo "report-matches-results: ''${#results[@]} results, 2 tables of 6 rows by 7 columns, page equals generator output"
      '';
    };

    report-fixtures = {
      runtimeInputs = [
        pkgs.jq
        pkgs.gawk
        pkgs.coreutils
        pkgs.diffutils
        pkgs.gnugrep
        pkgs.gnused
      ];
      text = ''
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        LOCKNESS_FIXTURES=1
        export LOCKNESS_FIXTURES
        hash_a=$(printf 'a%.0s' $(seq 1 64))
        hash_b=$(printf 'b%.0s' $(seq 1 64))
        hash_c=$(printf 'c%.0s' $(seq 1 64))

        make_tree() {
          local d=$1
          mkdir -p "$d/preprod" "$d/mainnet"
          jq -n '{recipe: "host-facts", hardware: {id: "fixture-host", cpu_model: "Fixture CPU", logical_cpus: 8, ram_bytes: 34359738368, data_volume: {path: "/srv/prod-hot", type: "nvme", model: "Fixture disk"}}}' >"$d/host.json"
          jq -n '[("preprod", "mainnet") as $n | ("address-tree", "asset-tree", "retained-points", "archive-index", "archive-copy", "lineage-indexes", "fits") as $p | {key: "\($n)/\($p)", value: "fixture reason for \($n)/\($p)"}] | from_entries' >"$d/pending.json"
          jq -n --arg h "$hash_a" '{recipe: "tip-footprint preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 123456, block_hash: $h}, hardware: "fixture-host", db_bytes: 53687091200, rss_kb: 2097152}' >"$d/preprod/address-tree-tip.json"
          jq -n --arg h "$hash_b" '{recipe: "sync-summary preprod", network: "preprod", part: "address-tree", status: "in-progress", chain_point: {slot: 777, block_hash: $h}, hardware: "fixture-host", processed_slot: 777, elapsed_s: 600, slots_per_s: 1.5}' >"$d/preprod/address-tree-sync.json"
          printf 'output\tendpoint\n' >"$d/preprod/address-tree-requests.tsv"
          rawsha=$(sha256sum "$d/preprod/address-tree-requests.tsv" | cut -d' ' -f1)
          jq -n --arg h "$hash_a" --arg rawsha "$rawsha" '{recipe: "request-sample preprod 2", raw: [{file: "address-tree-requests.tsv", sha256: $rawsha}], network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 123456, block_hash: $h}, hardware: "fixture-host", outputs: 2, utxos_by_address: {answer_bytes: {p50: 2048, p90: 3072, p99: 3072, max: 3072}}, proof: {bytes: {p50: 4096, p90: 5120, p99: 5120, max: 5120}, latency_ms: {p50: 12.5, p90: 40, p99: 80, max: 80}}}' >"$d/preprod/address-tree-requests.json"
          jq -n --arg h "$hash_c" '{recipe: "sync-summary mainnet", chain_point_source: "block-listing", network: "mainnet", part: "address-tree", status: "measured", chain_point: {slot: 888888, block_hash: $h}, hardware: "fixture-host", duration_s: 7200, duration_resolution_s: 60, peak_rss_kb: 1024, cpu_seconds: 100, db_bytes: 107374182400}' >"$d/mainnet/address-tree-sync.json"
          jq -n --arg h "$hash_c" '{recipe: "tip-footprint mainnet", network: "mainnet", part: "address-tree", status: "in-progress", chain_point: {slot: 9999, block_hash: $h}, hardware: "fixture-host", processed_slot: 9999}' >"$d/mainnet/address-tree-tip.json"
          jq -n --arg h "$hash_c" '{recipe: "request-sample mainnet 2", network: "mainnet", part: "address-tree", status: "tip-moved", chain_point: {slot: 100, block_hash: $h}, chain_point_after: {slot: 101, block_hash: $h}, hardware: "fixture-host", outputs: 2}' >"$d/mainnet/address-tree-requests.json"
        }

        cat >"$work/page.md" <<'PAGE'
        # Fixture page

        Sentinel line outside the generated regions.

        <!-- report:begin preprod -->
        <!-- report:end preprod -->

        <!-- report:begin curve preprod -->
        <!-- report:end curve preprod -->

        <!-- report:begin fits preprod -->
        <!-- report:end fits preprod -->

        <!-- report:begin derivations preprod -->
        <!-- report:end derivations preprod -->

        <!-- report:begin mainnet -->
        <!-- report:end mainnet -->

        <!-- report:begin curve mainnet -->
        <!-- report:end curve mainnet -->

        <!-- report:begin fits mainnet -->
        <!-- report:end fits mainnet -->

        <!-- report:begin derivations mainnet -->
        <!-- report:end derivations mainnet -->
        PAGE

        cell() {
          awk -v net="$2" -v label="$3" -v col="$4" '
            $0 == "<!-- report:begin " net " -->" { on = 1; next }
            $0 == "<!-- report:end " net " -->" { on = 0 }
            on && /^\|/ {
              split($0, f, "|")
              gsub(/^ +| +$/, "", f[2])
              if (f[2] == label) {
                c = f[col + 2]
                gsub(/^ +| +$/, "", c)
                print c
                found = 1
              }
            }
            END { if (!found) exit 1 }
          ' "$1"
        }

        expect_cell() {
          local page=$1 net=$2 label=$3 col=$4 want=$5 got
          got=$(cell "$page" "$net" "$label" "$col")
          if [ "$got" != "$want" ]; then
            echo "FAIL $net / $label / column $col: got '$got', want '$want'" >&2
            exit 1
          fi
          echo "ok   $net / $label / column $col = $want"
        }

        # Positive control: the unmutated tree is accepted and renders as stated.
        make_tree "$work/base"
        cp "$work/page.md" "$work/base/page.md"
        bash scripts/report.sh --results "$work/base" --page "$work/base/page.md"
        page=$work/base/page.md
        grep -qx 'Sentinel line outside the generated regions.' "$page"
        expect_cell "$page" preprod "Address tree" 1 "pending (sync not at the tip)"
        expect_cell "$page" preprod "Address tree" 2 "50.0 GiB [^preprod-address-tree-tip]"
        expect_cell "$page" preprod "Address tree" 3 "2.0 GiB [^preprod-address-tree-tip]"
        expect_cell "$page" preprod "Address tree" 4 "pending (fixture reason for preprod/address-tree)"
        expect_cell "$page" preprod "Address tree" 5 "2.0 KiB [^preprod-address-tree-requests]"
        expect_cell "$page" preprod "Address tree" 6 "4.0 KiB [^preprod-address-tree-requests]"
        expect_cell "$page" preprod "Address tree" 7 "p50 12.5 ms, p99 80.0 ms [^preprod-address-tree-requests]"
        expect_cell "$page" mainnet "Address tree" 1 "2.0 h (up to 60 s late) [^mainnet-address-tree-sync]"
        expect_cell "$page" mainnet "Address tree" 2 "pending (sync in progress at slot 9999)"
        expect_cell "$page" mainnet "Address tree" 3 "pending (sync in progress at slot 9999)"
        expect_cell "$page" mainnet "Address tree" 5 "pending (tip moved during the sample from slot 100 to slot 101)"
        expect_cell "$page" mainnet "Address tree" 7 "pending (tip moved during the sample from slot 100 to slot 101)"
        expect_cell "$page" preprod "Asset tree" 1 "pending (fixture reason for preprod/asset-tree)"
        expect_cell "$page" mainnet "Lineage indexes" 7 "pending (fixture reason for mainnet/lineage-indexes)"
        grep -Fq "[^preprod-address-tree-tip]: slot 123456, block $hash_a, hardware fixture-host" "$page"
        grep -Fq "[^mainnet-address-tree-sync]: slot 888888, block $hash_c, hardware fixture-host" "$page"
        grep -F "[^mainnet-address-tree-sync]: " "$page" | grep -Fq "resolved afterwards from the block listing of the service"
        if grep -F "[^preprod-address-tree-tip]: " "$page" | grep -Fq "resolved afterwards"; then
          echo "FAIL a point read at the time carries the later-resolution note" >&2
          exit 1
        fi
        cp "$page" "$work/rerun.md"
        bash scripts/report.sh --results "$work/base" --page "$work/rerun.md"
        diff -u "$page" "$work/rerun.md"

        # An unreadable field never becomes a number: the cell is pending with its reason.
        t=$work/unreadable
        cp -r "$work/base" "$t"
        jq '.rss_kb = "-"' "$work/base/preprod/address-tree-tip.json" >"$t/preprod/address-tree-tip.json"
        jq '. + {"preprod/address-tree/memory": "memory was not readable"}' "$work/base/pending.json" >"$t/pending.json"
        cp "$work/page.md" "$t/page.md"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" preprod "Address tree" 3 "pending (memory was not readable)"
        expect_cell "$t/page.md" preprod "Address tree" 2 "50.0 GiB [^preprod-address-tree-tip]"

        # A result that says why it gives no figure: its own reason is the cell, not the one of the part.
        t=$work/own-reason
        cp -r "$work/base" "$t"
        jq 'del(.duration_s, .duration_resolution_s) + {pending_reason: "scan resumed; total time not measured"}' "$work/base/mainnet/address-tree-sync.json" >"$t/mainnet/address-tree-sync.json"
        cp "$work/page.md" "$t/page.md"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" mainnet "Address tree" 1 "pending (scan resumed; total time not measured)"
        expect_cell "$t/page.md" mainnet "Address tree" 2 "pending (sync in progress at slot 9999)"
        jq 'del(.duration_s, .duration_resolution_s)' "$work/base/mainnet/address-tree-sync.json" >"$t/mainnet/address-tree-sync.json"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" mainnet "Address tree" 1 "pending (fixture reason for mainnet/address-tree)"

        # Each mutation must apply (the file changes) and must be refused with a
        # diagnostic naming the file and the field.
        refuse() {
          local label=$1 want=$2 file=$3 filter=$4 t=$work/refuse-$1
          cp -r "$work/base" "$t"
          cp "$work/page.md" "$t/page.md"
          jq "$filter" "$work/base/$file" >"$t/$file"
          if cmp -s "$work/base/$file" "$t/$file"; then
            echo "FAIL $label: the mutation did not change $file" >&2
            exit 1
          fi
          if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
            echo "FAIL $label: the generator accepted the mutated tree" >&2
            exit 1
          fi
          if ! grep -qF -- "$want" "$t/err"; then
            echo "FAIL $label: diagnostic lacks '$want'; got:" >&2
            cat "$t/err" >&2
            exit 1
          fi
          echo "ok   $label refused: $want"
        }

        refuse no-slot "preprod/address-tree-tip.json: missing chain_point.slot" preprod/address-tree-tip.json 'del(.chain_point.slot)'
        refuse no-block-hash "preprod/address-tree-tip.json: missing chain_point.block_hash" preprod/address-tree-tip.json 'del(.chain_point.block_hash)'
        refuse no-chain-point "preprod/address-tree-requests.json: missing chain_point.slot" preprod/address-tree-requests.json 'del(.chain_point)'
        refuse no-hardware "mainnet/address-tree-sync.json: missing hardware" mainnet/address-tree-sync.json 'del(.hardware)'
        refuse unknown-hardware "mainnet/address-tree-sync.json: unknown hardware nowhere" mainnet/address-tree-sync.json '.hardware = "nowhere"'
        refuse network-mismatch "preprod/address-tree-tip.json: network is mainnet, expected preprod" preprod/address-tree-tip.json '.network = "mainnet"'
        refuse part-mismatch "preprod/address-tree-tip.json: part is asset-tree, expected address-tree" preprod/address-tree-tip.json '.part = "asset-tree"'
        refuse blank-pending-reason "pending reason for preprod/asset-tree is empty or not text" pending.json '."preprod/asset-tree" = "   "'
        refuse non-text-pending-reason "pending reason for preprod/asset-tree is empty or not text" pending.json '."preprod/asset-tree" = 5'
        refuse orphan-pending-entry "pending entry preprod/adress-tree names no cell" pending.json '. + {"preprod/adress-tree": "typo"}'
        refuse tip-moved-without-second-point "mainnet/address-tree-requests.json: missing chain_point_after.slot" mainnet/address-tree-requests.json 'del(.chain_point_after.slot)'
        refuse in-progress-without-point "preprod/address-tree-sync.json: missing chain_point.block_hash" preprod/address-tree-sync.json 'del(.chain_point.block_hash)'
        refuse short-block-hash "mainnet/address-tree-tip.json: chain_point.block_hash is not 64 hexadecimal digits" mainnet/address-tree-tip.json '.chain_point.block_hash = "abc"'
        refuse no-pending-reason "no result and no pending reason for preprod/asset-tree/sync" pending.json 'del(."preprod/asset-tree")'

        # An unreadable field with no reason of its own falls back to the row reason;
        # with no reason at all it is refused, naming the cell.
        t=$work/unreadable-row
        cp -r "$work/base" "$t"
        jq '.rss_kb = "-"' "$work/base/preprod/address-tree-tip.json" >"$t/preprod/address-tree-tip.json"
        cp "$work/page.md" "$t/page.md"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" preprod "Address tree" 3 "pending (fixture reason for preprod/address-tree)"
        jq 'del(."preprod/address-tree")' "$work/base/pending.json" >"$t/pending.json"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL unreadable-without-reason: the generator accepted an unreadable field with no reason" >&2
          exit 1
        fi
        grep -qF -- "field absent and no pending reason for preprod/address-tree/memory" "$t/err"
        echo "ok   unreadable field without a reason refused"

        # A sync whose sample gap is not recorded has no honest precision: pending, not a bare duration.
        t=$work/no-precision
        cp -r "$work/base" "$t"
        jq 'del(.duration_resolution_s)' "$work/base/mainnet/address-tree-sync.json" >"$t/mainnet/address-tree-sync.json"
        cp "$work/page.md" "$t/page.md"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" mainnet "Address tree" 1 "pending (fixture reason for mainnet/address-tree)"

        # The published readiness bound never rounds down: the duration and the gap are upper bounds.
        # Each pair is (duration, gap, expected cell); the boundaries sit one second past a display step.
        n=0
        while IFS='|' read -r duration gap want; do
          n=$((n + 1))
          t=$work/bound-$n
          cp -r "$work/base" "$t"
          jq --argjson d "$duration" --argjson g "$gap" '.duration_s = $d | .duration_resolution_s = $g' "$work/base/mainnet/address-tree-sync.json" >"$t/mainnet/address-tree-sync.json"
          cp "$work/page.md" "$t/page.md"
          bash scripts/report.sh --results "$t" --page "$t/page.md"
          expect_cell "$t/page.md" mainnet "Address tree" 1 "$want [^mainnet-address-tree-sync]"
        done <<'BOUNDS'
        7200|120|2.0 h (up to 2.0 min late)
        7201|121|2.1 h (up to 2.1 min late)
        7200|119|2.0 h (up to 119 s late)
        7200|3599|2.0 h (up to 60.0 min late)
        7200|3600|2.0 h (up to 1.0 h late)
        7200|3601|2.0 h (up to 1.1 h late)
        7200|3610|2.0 h (up to 1.1 h late)
        3601|60|1.1 h (up to 60 s late)
        3599|60|60.0 min (up to 60 s late)
        60|59|1.0 min (up to 59 s late)
        66|59|1.1 min (up to 59 s late)
        7200|132|2.0 h (up to 2.2 min late)
        7200|660|2.0 h (up to 11.0 min late)
        61|59|1.1 min (up to 59 s late)
        BOUNDS
        echo "ok   the readiness bound is rounded up, never down"

        # Paths outside the repository results are refused unless fixtures are declared.
        t=$work/confined
        cp -r "$work/base" "$t"
        cp "$work/page.md" "$t/page.md"
        if env -u LOCKNESS_FIXTURES bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL the generator wrote outside the allowed paths" >&2
          exit 1
        fi
        grep -qF "outside the allowed" "$t/err"
        cmp "$work/page.md" "$t/page.md"
        echo "ok   paths outside the repository are refused before any write"

        # A raw file a result names must still be what the result recorded.
        t=$work/raw-edited
        cp -r "$work/base" "$t"
        cp "$work/page.md" "$t/page.md"
        printf 'tampered\n' >>"$t/preprod/address-tree-requests.tsv"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL the generator accepted a raw file that differs from its recorded hash" >&2
          exit 1
        fi
        grep -qF "preprod/address-tree-requests.json: raw file address-tree-requests.tsv differs from the recorded sha256" "$t/err"
        t=$work/raw-missing
        cp -r "$work/base" "$t"
        cp "$work/page.md" "$t/page.md"
        rm "$t/preprod/address-tree-requests.tsv"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL the generator accepted a result whose raw file is missing" >&2
          exit 1
        fi
        grep -qF "preprod/address-tree-requests.json: raw file address-tree-requests.tsv is missing" "$t/err"
        echo "ok   a raw file that differs from, or is missing against, its recorded hash is refused"
        refuse raw-path-escape "raw file name ../pending.json is not a plain file name" preprod/address-tree-requests.json '.raw[0].file = "../pending.json"'

        # A page lacking a generated region marker is refused, naming the marker.
        t=$work/refuse-marker
        cp -r "$work/base" "$t"
        grep -v '<!-- report:begin mainnet -->' "$work/page.md" >"$t/page.md"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL marker: the generator accepted a page without a region marker" >&2
          exit 1
        fi
        grep -qF -- "<!-- report:begin mainnet -->" "$t/err"
        echo "ok   marker refused"

        # The final page: estimates are labelled and linked, curve and fits have their own regions, interruptions stay pending
        region() {  # <page> <name>: the lines between the markers of a region
          awk -v name="$2" '$0 == "<!-- report:begin " name " -->" { on = 1; next } $0 == "<!-- report:end " name " -->" { on = 0 } on' "$1"
        }
        final_tree() {
          local t=$1
          cp -r "$work/base" "$t"
          cp "$work/page.md" "$t/page.md"
          jq -n --arg h "$hash_b" '{recipe: "address-sync-rates preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 777, block_hash: $h}, hardware: "fixture-host", processed_slot: 777, elapsed_s: 600, excluded_intervals: 0, eras: [{name: "byron", slot_range: {from: 0, to: 500}, intervals: 3, changes: 900, seconds: 100, rate_changes_per_s: 9}, {name: "shelley", slot_range: {from: 600, to: 777}, intervals: 2, changes: 5000, seconds: 100, rate_changes_per_s: 50}], raw: []}' >"$t/preprod/address-tree-rates.json"
          jq -n --arg h "$hash_a" '{recipe: "rollback-depth preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 123456, block_hash: $h}, hardware: "fixture-host", depth: 2160, operations: 4320, rollback_s: 120, estimates: {rollback_s: "operations over the cited rate"}, derivation: "4320 operations at 36 per second"}' >"$t/preprod/address-tree-rollback.json"
          jq -n --arg h "$hash_a" '{recipe: "retained-curve preprod", network: "preprod", part: "retained-points", status: "measured", chain_point: {slot: 123456, block_hash: $h}, hardware: "fixture-host", window: {first_slot: 1000, last_slot: 25000, blocks: 25}, estimates: {storage_bytes_per_day: "changed leaves times bytes per changed leaf", latency_s: "undo operations over the cited rate"}, derivation: "see the recipe", intervals: [{name: "every-block", retained_points: 25, changed_leaves: 9, leaves_per_point: 0.36, storage_bytes_per_day: 16200000, latency_s: {"1": 0.18, "10": 1.8, "100": 18}}, {name: "every-10-blocks", retained_points: 3, changed_leaves: 5, leaves_per_point: 1.6667, storage_bytes_per_day: 9000000, latency_s: {"1": 0.8333, "10": 8.333, "100": 83.33}}, {name: "every-hour", retained_points: 7, changed_leaves: 7, leaves_per_point: 1, storage_bytes_per_day: 12600000, latency_s: {"1": 0.5, "10": 5, "100": 50}}, {name: "every-epoch", retained_points: 5, changed_leaves: 3, leaves_per_point: 0.6, storage_bytes_per_day: 5400000, latency_s: {"1": 0.3, "10": 3, "100": 30}}]}' >"$t/preprod/retained-points-curve.json"
          jq -n --arg h "$hash_a" '{recipe: "fits preprod", network: "preprod", part: "fits", status: "measured", chain_point: {slot: 123456, block_hash: $h}, hardware: "fixture-host", targets: [{name: "measuring host"}, {name: "small"}], configurations: [{components: ["address-tree", "archive-index", "retained-points"], retention: {interval: "every-hour", days: 7}, complete: true, disk_bytes: 335000000000, memory_bytes: 10000000000, verdicts: [{target: "measuring host", disk: "fits"}, {target: "small", disk: "exceeds"}]}, {components: ["address-tree", "asset-tree"], retention: {interval: "none", days: 0}, complete: false, verdicts: [{target: "measuring host", disk: "not established"}, {target: "small", disk: "not established"}]}]}' >"$t/preprod/fits.json"
        }

        # no curve and no fits result: both regions say pending with the reason of the part
        t=$work/final-pending
        cp -r "$work/base" "$t"
        cp "$work/page.md" "$t/page.md"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        region "$t/page.md" "curve preprod" | grep -Fq "pending (fixture reason for preprod/retained-points)"
        region "$t/page.md" "fits preprod" | grep -Fq "pending (fixture reason for preprod/fits)"
        echo "ok   a network without a curve or a fits result says pending, with the reason"

        t=$work/final
        final_tree "$t"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" preprod "Address tree" 1 "pending (sync not at the tip)"
        rates=$(region "$t/page.md" "preprod")
        echo "$rates" | grep -Fq "Observed throughput"
        echo "$rates" | grep -F "byron" | grep -F "0 to 500" | grep -Fq "9.0"
        echo "$rates" | grep -F "shelley" | grep -F "600 to 777" | grep -Fq "50.0"
        got=$(cell "$t/page.md" preprod "Address tree" 4)
        case $got in
          "estimate: 2.0 min ([derivation](#derivation-preprod-address-tree-rollback))"*"[^preprod-address-tree-rollback]") ;;
          *) echo "FAIL the rollback cell reads '$got'" >&2; exit 1 ;;
        esac
        grep -Fq "[^preprod-address-tree-rollback]: slot 123456, block $hash_a, hardware fixture-host" "$t/page.md"
        region "$t/page.md" "derivations preprod" | grep -Fq "4320 operations at 36 per second"
        region "$t/page.md" "derivations preprod" | grep -Fq 'id="derivation-preprod-address-tree-rollback"'
        curve=$(region "$t/page.md" "curve preprod")
        echo "$curve" | grep -F "every block" | grep -Fq "25"
        echo "$curve" | grep -F "every block" | grep -Fq "estimate: 15.4 MiB"
        echo "$curve" | grep -F "every epoch" | grep -Fq "estimate: 5.1 MiB"
        fits=$(region "$t/page.md" "fits preprod")
        echo "$fits" | grep -F "address-tree + archive-index + retained-points" | grep -Fq "312.0 GiB"
        echo "$fits" | grep -F "address-tree + archive-index + retained-points" | grep -Fq "exceeds"
        echo "$fits" | grep -F "address-tree + asset-tree" | grep -Fq "not established"
        cp "$t/page.md" "$work/final-rerun.md"
        bash scripts/report.sh --results "$t" --page "$work/final-rerun.md"
        diff -u "$t/page.md" "$work/final-rerun.md"
        echo "ok   estimates are labelled and linked; curve, fits and derivations render and regenerate identically"

        # an estimate without its derivation is refused, naming the file
        t=$work/estimate-no-derivation
        final_tree "$t"
        jq '.derivation = ""' "$work/final/preprod/address-tree-rollback.json" >"$t/preprod/address-tree-rollback.json"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL the generator accepted an estimate without a derivation" >&2
          exit 1
        fi
        grep -qF "preprod/address-tree-rollback.json: an estimate carries no derivation" "$t/err"
        t=$work/estimate-unlabelled
        final_tree "$t"
        jq 'del(.estimates)' "$work/final/preprod/address-tree-rollback.json" >"$t/preprod/address-tree-rollback.json"
        if bash scripts/report.sh --results "$t" --page "$t/page.md" 2>"$t/err"; then
          echo "FAIL the generator accepted a rollback time that is not labelled an estimate" >&2
          exit 1
        fi
        grep -qF "preprod/address-tree-rollback.json: rollback_s is an estimate and the result does not label it" "$t/err"
        echo "ok   an estimate without a derivation, and a rollback time without its label, are refused"

        # an interrupted sync and an archive that failed continuity stay pending with their own reasons
        t=$work/interrupted
        final_tree "$t"
        rm "$t/preprod/address-tree-rates.json"
        jq -n --arg h "$hash_a" '{recipe: "sync-summary preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 100, block_hash: $h}, hardware: "fixture-host", pending_reason: "sync restarted; phase times not measured", phases: [{name: "restore", status: "pending (sync restarted; phase times not measured)"}, {name: "replay", status: "pending (sync restarted; phase times not measured)"}, {name: "readiness", status: "pending (sync restarted; phase times not measured)"}], observations: {service_starts: 2}}' >"$t/preprod/address-tree-sync.json"
        jq -n --arg h "$hash_a" '{recipe: "archive-duration preprod", network: "preprod", part: "archive-index", status: "measured", chain_point: {slot: 900, block_hash: $h}, hardware: "fixture-host", pending_reason: "the continuity record has a gap of 420 s"}' >"$t/preprod/archive-index-sync.json"
        bash scripts/report.sh --results "$t" --page "$t/page.md"
        expect_cell "$t/page.md" preprod "Address tree" 1 "pending (sync restarted; phase times not measured)"
        expect_cell "$t/page.md" preprod "Archive index" 1 "pending (the continuity record has a gap of 420 s)"
        region "$t/page.md" "preprod" | grep -F "restore" | grep -Fq "phase times not measured"
        echo "ok   a restarted sync lists its phases as pending and stays pending; a failed continuity stays pending with its reason"
        echo "report-fixtures: all fixture cases behave as stated"
      '';
    };
    launch-matches-run = {
      runtimeInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.findutils pkgs.gawk pkgs.curl pkgs.jq pkgs.util-linux pkgs.diffutils ];
      text = ''
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT

        # a binary target is launched directly, not through a container
        bin=$(DRY_RUN=1 bash scripts/sync-start.sh preprod 18181 /opt/fixture/bin/cardano-utxo)
        case "$bin" in
          "command=/opt/fixture/bin/cardano-utxo --network preprod "*) ;;
          *) echo "launch-matches-run: binary launch is '$bin'" >&2; exit 1 ;;
        esac

        # The recorded launches are discovered; an empty set proves nothing.
        mapfile -t recorded < <(find docs/results -mindepth 2 -maxdepth 2 -name 'address-tree-run.env' | sort)
        if [ "''${#recorded[@]}" -eq 0 ]; then
          echo "launch-matches-run: no recorded launch under docs/results" >&2
          exit 1
        fi
        # both named runs must have their launch recorded
        for need in mainnet preprod; do
          if [ ! -s "docs/results/$need/address-tree-run.env" ]; then
            echo "launch-matches-run: no recorded launch for $need" >&2
            exit 1
          fi
        done

        for env in "''${recorded[@]}"; do
          net=$(basename "$(dirname "$env")")
          want=$(grep '^command=' "$env")
          image=$(sed -n 's/^image=\([^ ]*\) id=.*/\1/p' "$env")
          port=$(printf '%s' "$want" | sed -n 's/.* -p 127\.0\.0\.1:\([0-9]*\):8080 .*/\1/p')
          if [ -z "$image" ] || [ -z "$port" ]; then
            echo "launch-matches-run: $env lacks an image or a port" >&2
            exit 1
          fi
          got=$(DRY_RUN=1 bash scripts/sync-start.sh "$net" "$port" "$image")
          if [ "$got" != "$want" ]; then
            echo "launch-matches-run: $net launch differs from the recorded one" >&2
            printf 'recorded: %s\nrecipe:   %s\n' "$want" "$got" >&2
            exit 1
          fi
          # control: a different port must be seen as a different launch
          other=$(DRY_RUN=1 bash scripts/sync-start.sh "$net" "$((port + 1))" "$image")
          if [ "$other" = "$want" ]; then
            echo "launch-matches-run: the comparison cannot tell two launches apart" >&2
            exit 1
          fi
          echo "launch-matches-run: $net launch equals the recorded command line"
        done

        # network names are restricted before they enter a path
        for bad in "../etc" "mainnet/../x" "testnet" ""; do
          if DRY_RUN=1 bash scripts/sync-start.sh "$bad" 18180 image:tag 2>"$work/err"; then
            echo "launch-matches-run: network '$bad' was accepted" >&2
            exit 1
          fi
          grep -qF "unknown network" "$work/err"
        done

        # the launch itself, with a stand-in binary and a short sampling interval
        fake=$work/fake-bin
        printf '#!%s\n' "${pkgs.bash}/bin/bash" >"$fake"
        cat >>"$fake" <<'FAKE'
        db=
        while [ $# -gt 0 ]; do
          case $1 in
            --db-path) db=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        mkdir -p "$db"
        sleep 6
        FAKE
        chmod +x "$fake"
        wait_ended() {
          for _ in $(seq 1 80); do
            grep -q '^end_utc=' "$1/run.env" && return 0
            sleep 0.5
          done
          return 1
        }
        LOCKNESS_FIXTURES=1 SIZING_ROOT=$work/root CARDANO_ROOT=$work/cardano MIN_FREE_GB=0 SAMPLE_INTERVAL_S=1 \
          bash scripts/sync-start.sh preview 18999 "$fake" >"$work/start.out"
        run=$work/root/preview
        grep -q '^binary=' "$run/run.env"
        grep -q "^command=$fake --network preview " "$run/run.env"
        grep -Eq '^proc_start=[0-9]+$' "$run/run.env"
        wait_ended "$run"
        test "$(head -n 1 "$run/samples.tsv" | awk -F'\t' '{ print NF " " $NF }')" = "11 last_block_point"
        rows=$(($(wc -l <"$run/samples.tsv") - 1))
        if [ "$rows" -lt 2 ]; then
          echo "launch-matches-run: the sampler wrote $rows rows" >&2
          exit 1
        fi
        awk -F'\t' 'NR > 1 && NF != 11 { bad = 1 } END { exit bad }' "$run/samples.tsv"
        echo "launch-matches-run: a started run is sampled with eleven columns ($rows rows)"
        if LOCKNESS_FIXTURES=1 SIZING_ROOT=$work/root CARDANO_ROOT=$work/cardano SAMPLE_INTERVAL_S=1 bash scripts/sync-start.sh preview 18999 "$fake" 2>"$work/err"; then
          echo "launch-matches-run: a second launch over an existing database was accepted" >&2
          exit 1
        fi
        grep -qF "refusing" "$work/err"

        # a path override outside the allowed roots is refused before anything is written
        if env -u LOCKNESS_FIXTURES SIZING_ROOT="$work/elsewhere" bash scripts/sync-start.sh preview 18997 "$fake" 2>"$work/err"; then
          echo "launch-matches-run: a launch wrote outside the allowed roots" >&2
          exit 1
        fi
        grep -qF "outside the allowed" "$work/err"
        test ! -e "$work/elsewhere"
        echo "launch-matches-run: a path override outside the allowed roots is refused"

        # a volume below the free-space floor stops the run it started: INT first, then TERM
        LOCKNESS_FIXTURES=1 SIZING_ROOT=$work/root CARDANO_ROOT=$work/cardano MIN_FREE_GB=999999999 SAMPLE_INTERVAL_S=1 STOP_GRACE_S=2 \
          bash scripts/sync-start.sh preprod 18998 "$fake" >"$work/start.out"
        wait_ended "$work/root/preprod"
        grep -q '^[0-9TZ:-]* STOP free=' "$work/root/preprod/run.env"
        grep -q 'STOP signal=INT pid=' "$work/root/preprod/run.env"
        grep -q 'STOPPED pid=[0-9]* after signal=TERM' "$work/root/preprod/run.env"
        echo "launch-matches-run: the free-space floor stops the recorded process"

        # a process that ignores INT and TERM is killed, and every step is recorded
        stubborn=$work/stubborn-bin
        printf '#!%s\n' "${pkgs.bash}/bin/bash" >"$stubborn"
        cat >>"$stubborn" <<'STUBBORN'
        trap "" INT TERM
        db=
        while [ $# -gt 0 ]; do
          case $1 in
            --db-path) db=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        mkdir -p "$db"
        while :; do sleep 1; done
        STUBBORN
        chmod +x "$stubborn"
        LOCKNESS_FIXTURES=1 SIZING_ROOT=$work/root CARDANO_ROOT=$work/cardano MIN_FREE_GB=999999999 SAMPLE_INTERVAL_S=1 STOP_GRACE_S=2 \
          bash scripts/sync-start.sh mainnet 18996 "$stubborn" >"$work/start.out"
        wait_ended "$work/root/mainnet"
        for step in 'STOP signal=INT pid=' 'STOP signal=TERM pid=' 'STOP signal=KILL pid=' 'STOPPED pid=[0-9]* after signal=KILL'; do
          grep -q "$step" "$work/root/mainnet/run.env"
        done
        stubborn_pid=$(sed -n 's/^pid=//p' "$work/root/mainnet/run.env")
        if kill -0 "$stubborn_pid" 2>/dev/null; then
          echo "launch-matches-run: the stand-in that ignores INT and TERM is still running" >&2
          exit 1
        fi
        echo "launch-matches-run: a process that ignores INT and TERM is killed, every step recorded"

        echo "launch-matches-run: ''${#recorded[@]} recorded launches reproduced"
      '';
    };

    recipes-on-fixtures = {
      runtimeInputs = [
        pkgs.jq
        pkgs.gawk
        pkgs.curl
        pkgs.coreutils
        pkgs.gnugrep
        pkgs.findutils
        pkgs.diffutils
        pkgs.python3
        pkgs.just
        pkgs.bash
        pkgs.gnused
      ];
      text = ''
        work=$(mktemp -d)
        server_pid=
        stop_server() {
          if [ -n "$server_pid" ]; then
            kill "$server_pid" 2>/dev/null || true
            wait "$server_pid" 2>/dev/null || true
            server_pid=
          fi
        }
        trap 'stop_server; rm -rf "$work"' EXIT
        hash_d=$(printf 'd%.0s' $(seq 1 64))

        start_server() {  # dir mode(static|moving)
          rm -f "$work/port"
          python3 ${fixtureServer} "$1" "$work/port" "$2" &
          server_pid=$!
          for _ in $(seq 1 50); do
            [ -s "$work/port" ] && break
            sleep 0.1
          done
          test -s "$work/port"
          API_URL="http://127.0.0.1:$(cat "$work/port")"
          export API_URL
        }

        results=$work/results
        root=$work/root
        api=$work/api
        mkdir -p "$results/preprod" "$root/preprod/db" "$api"
        jq -n '{recipe: "host-facts", hardware: {id: "fixture-host", cpu_model: "Fixture CPU", logical_cpus: 8, ram_bytes: 34359738368, data_volume: {path: "/srv/prod-hot", type: "nvme", model: "Fixture disk"}}}' >"$results/host.json"
        head -c 1000000 /dev/zero >"$root/preprod/db/data"
        printf 'network=preprod\nstart_utc=2026-12-08T19:09:21Z\nstart_epoch=1796756961\nimage=ghcr.io/example/fixture:abc id=sha256:fixture\ncommand=docker run fixture\npid=4242\nproc_start=777\n' >"$root/preprod/run.env"
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\n' >"$root/preprod/samples.tsv"
        row() { printf '%s\t%s\t%s\t%s\t%s\t-\t-\t%s\t196\t%s\n' "$@" >>"$root/preprod/samples.tsv"; }
        row 2026-12-08T19:09:21Z 0 100 100 10 1000 '{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}'
        row 2026-12-08T19:10:21Z 60 2000 2500 6000 1073741824 '{"processedSlot":95,"ready":false,"slotsBehind":5,"tipSlot":100}'
        cp "$root/preprod/samples.tsv" "$work/samples-before-ready.tsv"
        row 2026-12-08T19:11:21Z 120 3000 3500 12000 2147483648 '{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}'
        row 2026-12-08T19:12:21Z 180 3100 3600 18000 2200000000 '{"processedSlot":101,"ready":true,"slotsBehind":0,"tipSlot":101}'
        printf '{"processedSlot":101,"ready":true,"slotsBehind":0,"tipSlot":101}' >"$api/ready"
        jq -n --arg h "$hash_d" '{lastBlockPoint: "\($h)@101", syncPhase: "synced", utxoChangesCount: 7}' >"$api/metrics"

        LOCKNESS_FIXTURES=1
        SIZING_ROOT=$root
        RESULTS_DIR=$results
        export LOCKNESS_FIXTURES SIZING_ROOT RESULTS_DIR
        start_server "$api" static

        # the files of a result directory, to prove that a refusal replaced none of them
        sums() { (cd "$results/preprod" && sha256sum -- * | sort); }
        listing=$results/preprod/address-tree-block-listing.raw

        # sync-summary, a run that reached the tip. The samples of the running syncs
        # carry no block hash, so the point of the first ready sample is resolved
        # from /merkle-roots, and the response used is kept; the later point /metrics
        # reports must not be attached.
        hash_e=$(printf 'e%.0s' $(seq 1 64))
        hash_f=$(printf 'f%.0s' $(seq 1 64))
        jq -n --arg d "$hash_d" --arg e "$hash_e" --arg f "$hash_f" '[{blockHash: $f, merkleRoot: $f, slotNo: 99}, {blockHash: $e, merkleRoot: $f, slotNo: 100}, {blockHash: $d, merkleRoot: $f, slotNo: 101}]' >"$api/merkle-roots"
        bash scripts/sync-summary.sh preprod
        r=$results/preprod/address-tree-sync.json
        jq -e --arg h "$hash_e" '
          .status == "measured" and .recipe == "sync-summary preprod" and .part == "address-tree"
          and .hardware == "fixture-host" and .chain_point == {slot: 100, block_hash: $h}
          and .chain_point_source == "block-listing"
          and .duration_s == 120 and .duration_resolution_s == 60 and .peak_rss_kb == 3500 and .cpu_seconds == 120
          and .db_bytes == 2147483648 and .ready_processed_slot == 100
          and .started_utc == "2026-12-08T19:09:21Z"' "$r" >/dev/null
        cmp "$root/preprod/run.env" "$results/preprod/address-tree-run.env"
        cmp "$root/preprod/samples.tsv" "$results/preprod/address-tree-samples.tsv"
        jq -e '(.raw | map(.file)) == ["address-tree-run.env", "address-tree-samples.tsv", "address-tree-block-listing.raw"]' "$r" >/dev/null
        for f in $(jq -r '.raw[].file' "$r"); do
          want=$(jq -r --arg f "$f" '.raw[] | select(.file == $f) | .sha256' "$r")
          test "$(sha256sum "$results/preprod/$f" | cut -d' ' -f1)" = "$want"
        done

        # the result and the report work together: a fallback summary must not break the report
        jq -n '[("preprod", "mainnet") as $n | ("address-tree", "asset-tree", "retained-points", "archive-index", "archive-copy", "lineage-indexes", "fits") as $p | {key: "\($n)/\($p)", value: "fixture reason for \($n)/\($p)"}] | from_entries' >"$results/pending.json"
        printf '<!-- report:begin preprod -->\n<!-- report:end preprod -->\n<!-- report:begin mainnet -->\n<!-- report:end mainnet -->\n' >"$work/seam-page.md"
        bash scripts/report.sh --results "$results" --page "$work/seam-page.md"
        grep -F '| Address tree | 2.0 min (up to 60 s late) [^preprod-address-tree-sync] |' "$work/seam-page.md" >/dev/null
        grep -F '[^preprod-address-tree-sync]: ' "$work/seam-page.md" | grep -Fq "resolved afterwards from the block listing of the service"
        rm "$results/pending.json"
        cmp "$api/merkle-roots" "$listing"
        echo "ok   sync-summary measured, readiness point resolved from the kept block listing"

        # a sampler that records the point with every sample is used without any lookup
        mv "$api/merkle-roots" "$work/merkle-roots.kept"
        cp "$root/preprod/samples.tsv" "$work/samples-legacy.tsv"
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n' >"$root/preprod/samples.tsv"
        row11() { printf '%s\t%s\t%s\t%s\t%s\t-\t-\t%s\t196\t%s\t%s\n' "$@" >>"$root/preprod/samples.tsv"; }
        row11 2026-12-08T19:10:21Z 60 2000 2500 6000 1073741824 '{"processedSlot":95,"ready":false,"slotsBehind":5,"tipSlot":100}' "$hash_d@95"
        row11 2026-12-08T19:11:21Z 120 3000 3500 12000 2147483648 '{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}' "$hash_f@100"
        row11 2026-12-08T19:12:21Z 180 3100 3600 18000 2200000000 '{"processedSlot":101,"ready":true,"slotsBehind":0,"tipSlot":101}' "$hash_d@101"
        bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_f" '.status == "measured" and .chain_point == {slot: 100, block_hash: $h} and .chain_point_source == "sample" and .duration_s == 120' "$r" >/dev/null
        test ! -e "$listing"
        echo "ok   sync-summary uses the point recorded with the first ready sample"

        # a recorded point at another slot than the sample reports is not that sample's point
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n' >"$root/preprod/samples.tsv"
        row11 2026-12-08T19:10:21Z 60 2000 2500 6000 1073741824 '{"processedSlot":95,"ready":false,"slotsBehind":5,"tipSlot":100}' "$hash_d@95"
        row11 2026-12-08T19:11:21Z 120 3000 3500 12000 2147483648 '{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}' "$hash_d@101"
        cp "$work/merkle-roots.kept" "$api/merkle-roots"
        bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_e" '.chain_point == {slot: 100, block_hash: $h} and .chain_point_source == "block-listing"' "$r" >/dev/null
        cmp "$api/merkle-roots" "$listing"
        echo "ok   sync-summary falls back to the block listing when the recorded point is at another slot"

        # neither a matching recorded point nor a listing entry: no result, and nothing replaced
        rm -f "$api/merkle-roots"
        before=$(sums)
        if bash scripts/sync-summary.sh preprod 2>"$work/err"; then
          echo "FAIL sync-summary accepted a readiness point it cannot establish" >&2
          exit 1
        fi
        test "$(sums)" = "$before"
        grep -qF "chain point at readiness" "$work/err"
        echo "ok   sync-summary refuses when the readiness point cannot be established, replacing nothing"

        # the bound on the readiness time starts at the last sample that readably said not ready
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n' >"$root/preprod/samples.tsv"
        row11 2026-12-08T19:09:21Z 0 100 100 10 1000 '{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}' "$hash_d@10"
        row11 2026-12-08T19:10:21Z 60 2000 2500 6000 1073741824 '-' "-"
        row11 2026-12-08T19:11:21Z 120 3000 3500 12000 2147483648 '{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}' "$hash_f@100"
        bash scripts/sync-summary.sh preprod
        jq -e '.status == "measured" and .duration_s == 120 and .duration_resolution_s == 120' "$r" >/dev/null
        echo "ok   sync-summary bounds the readiness time from the last readable not-ready sample"

        # paths outside the allowed roots are refused before anything is written
        before=$(sums)
        if env -u LOCKNESS_FIXTURES bash scripts/sync-summary.sh preprod 2>"$work/err"; then
          echo "FAIL sync-summary wrote outside the allowed roots" >&2
          exit 1
        fi
        grep -qF "outside the allowed" "$work/err"
        test "$(sums)" = "$before"
        if env -u LOCKNESS_FIXTURES RESULTS_DIR="$work/elsewhere" bash scripts/host-facts.sh 2>"$work/err"; then
          echo "FAIL host-facts wrote outside the allowed roots" >&2
          exit 1
        fi
        grep -qF "outside the allowed" "$work/err"
        test ! -e "$work/elsewhere"
        echo "ok   a path override outside the allowed roots is refused"

        # sync-summary, a run that has not reached the tip: a state, never a duration
        cp "$work/samples-before-ready.tsv" "$root/preprod/samples.tsv"
        bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_d" '
          .status == "in-progress" and .processed_slot == 95 and .elapsed_s == 60
          and .chain_point == {slot: 101, block_hash: $h}
          and (has("duration_s") | not) and (has("peak_rss_kb") | not)
          and (.slots_per_s > 1.41 and .slots_per_s < 1.42)' "$r" >/dev/null
        test ! -e "$listing"
        echo "ok   sync-summary in progress carries slot, rate and elapsed time, no duration"

        # a first sample taken before the service knew its slot (null) is not a reading
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\n' >"$root/preprod/samples.tsv"
        row 2026-12-08T19:09:21Z 0 100 100 10 1000 '{"processedSlot":null,"ready":false,"slotsBehind":null,"tipSlot":null}'
        row 2026-12-08T19:10:21Z 60 2000 2500 6000 1073741824 '{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}'
        row 2026-12-08T19:11:21Z 120 2100 2600 7000 1073741825 '{"processedSlot":70,"ready":false,"slotsBehind":30,"tipSlot":100}'
        bash scripts/sync-summary.sh preprod
        jq -e '.status == "in-progress" and .processed_slot == 70 and .elapsed_s == 120 and .slots_per_s == 1' "$r" >/dev/null
        echo "ok   sync-summary ignores a sample the service did not answer"

        # tip-footprint at the tip: memory is read from the recorded process, between two equal points
        mkdir -p "$work/proc/4242"
        awk 'BEGIN { printf "4242 (fixture) S"; for (i = 4; i <= 52; i++) printf " %d", (i == 22 ? 777 : 0); print "" }' >"$work/proc/4242/stat"
        printf 'Name:\tfixture\nVmHWM:\t    4300 kB\nVmRSS:\t    4200 kB\n' >"$work/proc/4242/status"
        PROC_DIR=$work/proc
        export PROC_DIR
        bash scripts/tip-footprint.sh preprod
        t=$results/preprod/address-tree-tip.json
        want_db=$(du -sb "$root/preprod/db" | cut -f1)
        jq -e --arg h "$hash_d" --argjson db "$want_db" '
          .status == "measured" and .recipe == "tip-footprint preprod" and .rss_kb == 4200 and .hwm_kb == 4300
          and .process_id == 4242 and .db_bytes == $db and .utxo_changes_count == 7 and (has("leaf_count") | not)
          and .chain_point == {slot: 101, block_hash: $h} and .hardware == "fixture-host"' "$t" >/dev/null
        echo "ok   tip-footprint measured, memory from the recorded process"

        # a process that is not the recorded one is not the service: no result, nothing replaced
        before=$(sums)
        sed -i 's/ 777 / 778 /' "$work/proc/4242/stat"
        if bash scripts/tip-footprint.sh preprod 2>"$work/err"; then
          echo "FAIL tip-footprint read the memory of a process that is not the recorded service" >&2
          exit 1
        fi
        grep -qF "is not the service this run recorded" "$work/err"
        test "$(sums)" = "$before"
        sed -i 's/ 778 / 777 /' "$work/proc/4242/stat"
        echo "ok   tip-footprint refuses a process that does not match the run record"

        # a tip that never holds still while the footprint is read yields no footprint
        stop_server
        start_server "$api" moving
        if TIP_ATTEMPTS=3 bash scripts/tip-footprint.sh preprod 2>"$work/err"; then
          echo "FAIL tip-footprint recorded a footprint over a moving tip" >&2
          exit 1
        fi
        grep -qF "the tip moved during each of 3 attempts" "$work/err"
        test "$(sums)" = "$before"
        stop_server
        start_server "$api" static
        echo "ok   tip-footprint refuses when the point moves during every attempt"

        # tip-footprint while syncing: a state, never a footprint
        printf '{"processedSlot":95,"ready":false,"slotsBehind":5,"tipSlot":100}' >"$api/ready"
        bash scripts/tip-footprint.sh preprod
        jq -e '.status == "in-progress" and .processed_slot == 95 and (has("db_bytes") | not) and (has("rss_kb") | not)' "$t" >/dev/null
        echo "ok   tip-footprint in progress carries no footprint"
        printf '{"processedSlot":101,"ready":true,"slotsBehind":0,"tipSlot":101}' >"$api/ready"


        # request-sample: n of m outputs drawn, statistics from the answered ones only
        : >"$work/outputs.txt"
        for i in 1 2 3 4; do
          tx=$(printf "%064d" 0 | tr 0 "$i")
          printf '%s#%s addr_fixture%s\n' "$tx" "$i" "$i" >>"$work/outputs.txt"
          mkdir -p "$api/proof/$tx" "$api/utxos-by-address"
          head -c "$((1000 * i))" /dev/zero >"$api/proof/$tx/$i"
          head -c "$((100 * i))" /dev/zero >"$api/utxos-by-address/addr_fixture$i"
        done
        SAMPLE_SOURCE="fixture list"
        SEED=7
        export SAMPLE_SOURCE SEED
        bash scripts/request-sample.sh preprod 2 "$work/outputs.txt"
        q=$results/preprod/address-tree-requests.json
        want_sha=$(sha256sum "$work/outputs.txt" | cut -d' ' -f1)
        jq -e --arg h "$hash_d" --arg sha "$want_sha" '
          .status == "measured" and .outputs == 2 and (.drawn | length) == 2 and ((.drawn | unique | length) == 2)
          and .answered == 2 and .not_live == 0
          and .source == "fixture list" and .list_sha256 == $sha and .seed == 7
          and .chain_point == {slot: 101, block_hash: $h} and .chain_point_after == {slot: 101, block_hash: $h}
          and .hardware == "fixture-host"
          and (.proof.latency_ms | .p50 <= .p90 and .p90 <= .p99 and .p99 <= .max and .p50 >= 0)
          and (.utxos_by_address.latency_ms | .p50 <= .p90 and .p90 <= .p99 and .p99 <= .max and .p50 >= 0)' "$q" >/dev/null
        mapfile -t drawn < <(jq -r '.drawn[]' "$q")
        for d in "''${drawn[@]}"; do
          grep -qxF -- "$d" <(cut -d' ' -f1 "$work/outputs.txt")
        done
        # nearest-rank statistics from the sizes of what was drawn
        proof_sizes=$(for d in "''${drawn[@]}"; do i=''${d##*#}; echo "$((1000 * i))"; done | sort -n | paste -sd' ')
        read -r lo hi <<<"$proof_sizes"
        jq -e --argjson lo "$lo" --argjson hi "$hi" '.proof.bytes == {p50: $lo, p90: $hi, p99: $hi, max: $hi}' "$q" >/dev/null
        raw=$results/preprod/address-tree-requests.tsv
        jq -e --arg sha "$(sha256sum "$raw" | cut -d' ' -f1)" '.raw == [{file: "address-tree-requests.tsv", sha256: $sha}]' "$q" >/dev/null
        test "$(wc -l <"$raw")" -eq 5
        echo "ok   request-sample measured from the drawn outputs (proof bytes $lo and $hi)"

        # an output the service no longer holds (404) is counted, never timed or sized
        first_tx=$(cut -d'#' -f1 "$work/outputs.txt" | head -n 1)
        mv "$api/proof/$first_tx" "$work/hidden-proof"
        bash scripts/request-sample.sh preprod 4 "$work/outputs.txt"
        jq -e '
          .status == "measured" and .outputs == 4 and .answered == 3 and .not_live == 1
          and .proof.samples == 3 and .utxos_by_address.samples == 3
          and .proof.bytes == {p50: 3000, p90: 4000, p99: 4000, max: 4000}
          and .utxos_by_address.answer_bytes == {p50: 300, p90: 400, p99: 400, max: 400}' "$q" >/dev/null
        test "$(wc -l <"$raw")" -eq 8
        jq -e --arg sha "$(sha256sum "$raw" | cut -d' ' -f1)" '.raw[0].sha256 == $sha' "$q" >/dev/null
        mv "$work/hidden-proof" "$api/proof/$first_tx"
        echo "ok   request-sample counts a 404 as not live and leaves it out of every statistic"

        # any other non-200 answer yields no number and no result
        rm -f "$q"
        tx5=$(printf "%064d" 0 | tr 0 5)
        mkdir -p "$api/proof/$tx5"
        head -c 10 /dev/zero >"$api/proof/$tx5/5"
        printf '%s#5 addr_broken\n' "$tx5" >"$work/outputs-broken.txt"
        if bash scripts/request-sample.sh preprod 1 "$work/outputs-broken.txt" 2>"$work/err"; then
          echo "FAIL request-sample accepted a 500 answer" >&2
          exit 1
        fi
        test ! -e "$q"
        grep -q '500' "$work/err"
        echo "ok   request-sample refuses a non-200, non-404 answer"

        # a transfer that curl reports as failed or truncated is never an answer
        tx6=$(printf "%064d" 0 | tr 0 6)
        mkdir -p "$api/proof/$tx6"
        head -c 10 /dev/zero >"$api/proof/$tx6/6"
        printf '%s#6 addr_truncated\n' "$tx6" >"$work/outputs-truncated.txt"
        before=$(sums)
        if bash scripts/request-sample.sh preprod 1 "$work/outputs-truncated.txt" 2>"$work/err"; then
          echo "FAIL request-sample counted a truncated transfer as an answer" >&2
          exit 1
        fi
        grep -q 'curl exit' "$work/err"
        test "$(sums)" = "$before"
        echo "ok   request-sample refuses a truncated transfer, replacing nothing"

        # a tip that moves during the sample is reported with both points and no statistics
        stop_server
        start_server "$api" moving
        bash scripts/request-sample.sh preprod 2 "$work/outputs.txt"
        jq -e '
          .status == "tip-moved" and .chain_point.slot == 1001 and .chain_point_after.slot == 1002
          and (has("proof") | not) and (has("utxos_by_address") | not)' "$q" >/dev/null
        echo "ok   request-sample reports a moved tip with both points and no sizes"
        stop_server
        start_server "$api" static

        # a service not at the tip: a state, never an answer size
        printf '{"processedSlot":95,"ready":false,"slotsBehind":5,"tipSlot":100}' >"$api/ready"
        bash scripts/request-sample.sh preprod 2 "$work/outputs.txt"
        jq -e '.status == "in-progress" and .processed_slot == 95 and (has("proof") | not)' "$q" >/dev/null
        test ! -e "$raw"
        echo "ok   request-sample while syncing carries no sizes"

        # the source of the list is stated
        unset SAMPLE_SOURCE
        if bash scripts/request-sample.sh preprod 2 "$work/outputs.txt" 2>"$work/err"; then
          echo "FAIL request-sample accepted a list without a stated source" >&2
          exit 1
        fi
        grep -qF "SAMPLE_SOURCE" "$work/err"
        SAMPLE_SOURCE="fixture list"
        export SAMPLE_SOURCE
        echo "ok   request-sample requires the source of the list"

        # network names are restricted before they enter a path
        for recipe in sync-summary tip-footprint; do
          if bash scripts/$recipe.sh "../preprod" 2>"$work/err"; then
            echo "FAIL $recipe accepted a path-like network" >&2
            exit 1
          fi
          grep -qF "unknown network" "$work/err"
        done
        if bash scripts/request-sample.sh "../preprod" 2 "$work/outputs.txt" 2>"$work/err"; then
          echo "FAIL request-sample accepted a path-like network" >&2
          exit 1
        fi
        grep -qF "unknown network" "$work/err"
        # the ci recipe, against stand-ins for the tools it calls
        (
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        mkdir "$work/bin"
        # the sandbox has no /usr/bin/env: the recipe body runs unchanged under an explicit interpreter
        sed 's|^    #!/usr/bin/env bash$|    #!${pkgs.bash}/bin/bash|' justfile >"$work/justfile"
        grep -qF "#!${pkgs.bash}/bin/bash" "$work/justfile"
        TMPDIR=$work
        export TMPDIR

        # Stand-ins for the tools the recipe calls; each records its calls and answers as the case says.
        cat >"$work/bin/nix" <<'FAKE'
        #!${pkgs.bash}/bin/bash
        echo "nix $*" >>"$LOG"
        case "$1" in
          eval)
            case "$FAKE_LIST" in
              fails) echo "error: flake evaluation failed" >&2; exit 1 ;;
              empty) echo '[]' ;;
              garbage) echo 'not json' ;;
              two) echo '["alpha","beta"]' ;;
            esac ;;
          build) [ "$FAKE_BROKEN_CHECK" != "''${3##*.}" ] || exit 1 ;;
        esac
        FAKE
        cat >"$work/bin/git" <<'FAKE'
        #!${pkgs.bash}/bin/bash
        echo "git $*" >>"$LOG"
        [ "$FAKE_PAGE" != changed ] || exit 1
        FAKE
        chmod +x "$work/bin/nix" "$work/bin/git"

        # run_ci <list> <broken check> <page>: the recipe against the stand-ins, its exit status in $status
        run_ci() {
          LOG=$work/log
          FAKE_LIST=$1
          FAKE_BROKEN_CHECK=$2
          FAKE_PAGE=$3
          export LOG FAKE_LIST FAKE_BROKEN_CHECK FAKE_PAGE
          : >"$LOG"
          status=0
          PATH=$work/bin:$PATH just --justfile "$work/justfile" --working-directory . ci >"$work/out" 2>&1 || status=$?
        }
        ran() { grep -qF -- "$1" "$work/log"; }

        # Positive control: every discovered check is built, the report is regenerated and compared.
        run_ci two none same
        if [ "$status" -ne 0 ]; then
          cat "$work/out" >&2
          echo "FAIL the recipe rejected a healthy run" >&2
          exit 1
        fi
        ran "nix build -L .#checks.x86_64-linux.alpha"
        ran "nix build -L .#checks.x86_64-linux.beta"
        ran "nix develop -c just report"
        ran "git diff --exit-code docs/sizing.md"
        echo "ok   a healthy run builds every discovered check and compares the report"

        refused() {
          if [ "$status" -eq 0 ]; then
            cat "$work/out" >&2
            echo "FAIL $1: the recipe succeeded" >&2
            exit 1
          fi
          echo "ok   $1 refused (exit $status)"
        }
        nothing_after_discovery() {
          if ran "nix build" || ran "nix develop" || ran "git diff"; then
            echo "FAIL work went on after $1" >&2
            exit 1
          fi
        }

        run_ci two beta same
        refused "a failing check"
        ran "nix build -L .#checks.x86_64-linux.beta"
        if ran "nix develop"; then
          echo "FAIL the report was regenerated after a failing check" >&2
          exit 1
        fi

        run_ci fails none same
        refused "a failing check discovery"
        nothing_after_discovery "the discovery failed"

        run_ci garbage none same
        refused "a discovery whose names cannot be read"
        nothing_after_discovery "the names could not be read"

        run_ci empty none same
        refused "a discovery that finds nothing"
        grep -qiF "no checks" "$work/out"
        nothing_after_discovery "no check was discovered"

        run_ci two none changed
        refused "a report that differs from the committed page"
        )
        # the recipes of the archive scanner, against a stand-in of the scanner
        (
        w=$(mktemp -d)
        trap 'rm -rf "$w"' EXIT
        mkdir -p "$w/results/preprod" "$w/root/preprod/archive/db" "$w/bin"
        jq -n '{recipe: "host-facts", hardware: {id: "fixture-host", cpu_model: "Fixture CPU", logical_cpus: 8, ram_bytes: 34359738368, data_volume: {path: "/srv/prod-hot", type: "nvme", model: "Fixture disk"}}}' >"$w/results/host.json"
        cat >"$w/bin/scanner" <<'FAKE'
        #!${pkgs.bash}/bin/bash
        # a stand-in of archive-scan: the answer of each subcommand, or a failure
        sub=$1
        shift
        [ -z "$FAKE_LOG" ] || printf '%s %s\n' "$sub" "$*" >>"$FAKE_LOG"
        [ -z "$FAKE_MARKER" ] || touch "$FAKE_MARKER"
        [ "$FAKE_MODE" != fail ] || exit 3
        while [ $# -gt 0 ]; do
          case $1 in
            --output-dir | --output) target=$2; shift 2 ;;
            *) shift ;;
          esac
        done
        point='{"slot": 5000, "block_hash": "'$(printf 'a%.0s' $(seq 1 64))'"}'
        case $sub in
          scan)
            reached=true
            [ "$FAKE_MODE" != short ] || reached=false
            echo '{"network": "preprod", "blocks": 1000, "transactions": 4000, "outputs_created": 9000, "first": '"$point"', "last": '"$point"', "started_utc": "2026-12-09T00:00:00Z", "finished_utc": "2026-12-09T01:00:00Z", "seconds": 3600.4, "reached_tip": '$reached', "live_outputs": 12}' >"$target/scan-summary.json" ;;
          sizes)
            echo '{"network": "preprod", "chain_point": '"$point"', "directory_bytes": 1000000, "columns": [{"name": "tx_index", "entries": 10, "key_bytes": 320, "value_bytes": 450}, {"name": "blocks", "entries": 2, "key_bytes": 16, "value_bytes": 200}, {"name": "spent_by", "entries": 20, "key_bytes": 720, "value_bytes": 640}, {"name": "asset_txs", "entries": 5, "key_bytes": 400, "value_bytes": 0}, {"name": "filtered", "entries": 3, "key_bytes": 96, "value_bytes": 3000}, {"name": "live", "entries": 1, "key_bytes": 36, "value_bytes": 57}, {"name": "rollback", "entries": 2, "key_bytes": 16, "value_bytes": 70}]}' ;;
          fetch-sample)
            printf 'transaction\tstatus\tslot\tvalid\tbytes\tindex_s\tblock_s\textract_s\ttotal_s\n' >"$target"
            for i in 1 2 3 4; do printf 'tx%s\tok\t%s\tTrue\t%s\t0.001\t0.0%s\t0.002\t0.0%s\n' "$i" "$i" "$((i * 100))" "$i" "$i" >>"$target"; done
            printf 'txr\trefused UnknownTransaction\n' >>"$target"
            echo '{"network": "preprod", "chain_point": '"$point"', "seed": 1, "requested": 5, "answered": 4, "refused": 1}' ;;
          lineage-sample)
            printf 'asset\tkind\toutcome\tlinks_or_output_bytes\tbytes\tseconds\n' >"$target"
            printf 'p.n1\twalk\tmint\t3\t900\t0.5\np.n1\treadback\tok\t80\t300\t0.2\np.n2\twalk\tbroken: NoCarrier\t2\t600\t0.4\np.n2\treadback\tok\t90\t310\t0.1\npolicy\treplay\tcomplete\t7\t2000\t1.5\n' >>"$target"
            echo '{"network": "preprod", "chain_point": '"$point"', "policy": "x", "assets": 2, "replay_complete": true, "replay_issues": 0}' ;;
        esac
        FAKE
        chmod +x "$w/bin/scanner"
        LOCKNESS_FIXTURES=1 SIZING_ROOT=$w/root RESULTS_DIR=$w/results ARCHIVE_SCAN=$w/bin/scanner \
          POLICY=$(printf 'c%.0s' $(seq 1 56)) WINDOW_START_SLOT=100 MIN_FREE_GB=0 FAKE_MODE=ok
        export LOCKNESS_FIXTURES SIZING_ROOT RESULTS_DIR ARCHIVE_SCAN POLICY WINDOW_START_SLOT MIN_FREE_GB FAKE_MODE
        sums() { (cd "$w/results/preprod" && { sha256sum -- * 2>/dev/null || true; } | sort); }
        refuses() {  # <name> <command...>: it fails and leaves every result as it was
          local name=$1 before after
          shift
          before=$(sums)
          if "$@" 2>"$w/err"; then
            echo "FAIL $name: the recipe succeeded" >&2
            exit 1
          fi
          after=$(sums)
          [ "$before" = "$after" ] || { echo "FAIL $name: a result changed" >&2; exit 1; }
          echo "ok   $name refused"
        }

        bash scripts/archive-scan.sh preprod
        r=$w/results/preprod/archive-index-sync.json
        jq -e '.part == "archive-index" and .status == "measured" and .hardware == "fixture-host" and .chain_point.slot == 5000 and .live_outputs == 12 and .window_start_slot == 100 and .pending_reason == "initial-scan time published separately" and (has("duration_s") | not) and (has("blocks") | not) and (has("last_invocation") | not)' "$r" >/dev/null
        [ "$(jq -r '.raw[0].sha256' "$r")" = "$(sha256sum "$w/results/preprod/archive-scan-summary.txt" | cut -d' ' -f1)" ]
        echo "ok   archive-scan publishes the chain point of the last block and no duration"
        refuses archive-scan-invalid-network bash scripts/archive-scan.sh ../preprod
        refuses archive-scan-unknown-network bash scripts/archive-scan.sh nowhere
        refuses archive-scan-failed-scanner env FAKE_MODE=fail bash scripts/archive-scan.sh preprod
        refuses archive-scan-short-of-the-tip env FAKE_MODE=short bash scripts/archive-scan.sh preprod
        refuses archive-scan-below-the-disk-floor env MIN_FREE_GB=999999999 bash scripts/archive-scan.sh preprod
        refuses archive-scan-without-policy env SIZING_ROOT="$w/fresh" POLICY= bash scripts/archive-scan.sh preprod
        refuses archive-scan-without-window env SIZING_ROOT="$w/fresh" WINDOW_START_SLOT= bash scripts/archive-scan.sh preprod
        refuses archive-scan-bad-start-point bash scripts/archive-scan.sh preprod 12 nothex
        # a rerun relaunches exactly the recorded command: another policy or window is refused
        grep -q "^command=$w/bin/scanner scan --network preprod " "$w/root/preprod/archive/run.env"
        refuses archive-scan-another-policy env POLICY="$(printf 'd%.0s' $(seq 1 56))" bash scripts/archive-scan.sh preprod
        refuses archive-scan-another-window env WINDOW_START_SLOT=999 bash scripts/archive-scan.sh preprod
        env -u POLICY -u WINDOW_START_SLOT bash scripts/archive-scan.sh preprod
        echo "ok   a rerun takes the policy and the window from the recorded launch"
        # the free space is read in bytes: before the scan a volume below the floor by half a GiB
        # does not pass as 30 GiB, and the scanner is not started; after the scan a volume that fell
        # below the floor publishes nothing, the scanner having run
        mkdir -p "$w/dfbin"
        cat >"$w/dfbin/df" <<'FAKEDF'
        #!${pkgs.bash}/bin/bash
        echo Avail
        if [ -e "$FAKE_MARKER" ]; then echo "$DF_AFTER"; else echo "$DF_BEFORE"; fi
        FAKEDF
        chmod +x "$w/dfbin/df"
        gib=1073741824
        rm -f "$w/ran"
        refuses archive-scan-below-the-floor-after-the-scan env PATH="$w/dfbin:$PATH" FAKE_MARKER="$w/ran" DF_BEFORE=$((100 * gib)) DF_AFTER=$((5 * gib)) MIN_FREE_GB=10 bash scripts/archive-scan.sh preprod
        [ -e "$w/ran" ] || { echo "FAIL the scanner did not run: the refusal did not come from the reading after it" >&2; exit 1; }
        echo "ok   the scanner ran and the reading after it refused the publication"
        rm -f "$w/ran"
        refuses archive-scan-half-a-gib-below-the-floor env PATH="$w/dfbin:$PATH" FAKE_MARKER="$w/ran" DF_BEFORE=$((30 * gib - gib / 2)) DF_AFTER=$((100 * gib)) MIN_FREE_GB=30 bash scripts/archive-scan.sh preprod
        [ ! -e "$w/ran" ] || { echo "FAIL the scanner started below the floor" >&2; exit 1; }
        echo "ok   29.5 GiB do not pass a floor of 30 GiB and the scanner is not started"
        rm -f "$w/ran"
        env PATH="$w/dfbin:$PATH" FAKE_MARKER="$w/ran" DF_BEFORE=$((30 * gib)) DF_AFTER=$((30 * gib)) MIN_FREE_GB=30 bash scripts/archive-scan.sh preprod
        [ -e "$w/ran" ] || { echo "FAIL the scanner did not run at the floor" >&2; exit 1; }
        echo "ok   a volume exactly at the floor runs and publishes"
        # a run.env written by hand, as the official launches are, is relaunched as it stands
        mkdir -p "$w/hand/preprod/archive"
        printf 'start_utc=2026-12-09T00:00:00Z\nrevision=abc\ncommand=%s scan --network preprod --database %s/db --output-dir %s --policy %s --window-start-slot 100 --stop-at-tip\n' "$w/bin/scanner" "$w/hand/preprod/archive" "$w/hand/preprod/archive" "$POLICY" >"$w/hand/preprod/archive/run.env"
        env SIZING_ROOT="$w/hand" bash scripts/archive-scan.sh preprod
        echo "ok   a run.env of the official launches is relaunched as it stands"

        bash scripts/archive-sizes.sh preprod
        jq -e '.db_bytes == 986 and .entries == {tx_index: 10, blocks: 2} and .directory_bytes == 1000000 and .engine_log_bytes == 86' "$w/results/preprod/archive-index-tip.json" >/dev/null
        jq -e '.db_bytes == 3189 and .part == "archive-copy"' "$w/results/preprod/archive-copy-tip.json" >/dev/null
        jq -e '.db_bytes == 1760 and .part == "lineage-indexes"' "$w/results/preprod/lineage-indexes-tip.json" >/dev/null
        echo "ok   archive-sizes publishes the bytes of the columns of each part"
        # a completed scan and its sizes reach the report: the sizes are published, the duration is pending
        mkdir -p "$w/rep"
        jq -n '[("preprod", "mainnet") as $n | ("address-tree", "asset-tree", "retained-points", "archive-index", "archive-copy", "lineage-indexes", "fits") as $p | {key: "\($n)/\($p)", value: "fixture reason for \($n)/\($p)"}] | from_entries' >"$w/results/pending.json"
        printf '# Page\n\n<!-- report:begin preprod -->\n<!-- report:end preprod -->\n\n<!-- report:begin mainnet -->\n<!-- report:end mainnet -->\n' >"$w/rep/page.md"
        bash scripts/report.sh --results "$w/results" --page "$w/rep/page.md"
        row=$(grep -F '| Archive index |' "$w/rep/page.md" | head -n 1)
        case $row in
          *"| pending (initial-scan time published separately) | "*"[^preprod-archive-index-tip]"*) ;;
          *) echo "FAIL the archive index row does not show the pending duration and the published size: $row" >&2; exit 1 ;;
        esac
        echo "ok   a completed scan publishes its sizes and the pending initial-scan cell"
        refuses archive-sizes-failed-scanner env FAKE_MODE=fail bash scripts/archive-sizes.sh preprod
        refuses archive-sizes-invalid-network bash scripts/archive-sizes.sh ../preprod

        bash scripts/archive-fetch-sample.sh preprod 5
        jq -e '.answered == 4 and .refused == 1 and .transaction_bytes.p50 == 200 and .transaction_bytes.max == 400 and .latency_ms.index.p50 == 1 and .latency_ms.total.max == 40 and .chain_point.slot == 5000' "$w/results/preprod/archive-index-requests.json" >/dev/null
        [ "$(jq -r '.raw[0].sha256' "$w/results/preprod/archive-index-requests.json")" = "$(sha256sum "$w/results/preprod/archive-index-requests.tsv" | cut -d' ' -f1)" ]
        echo "ok   archive-fetch-sample reports the stages of the fetches that were answered, refusals apart"
        refuses archive-fetch-sample-failed-scanner env FAKE_MODE=fail bash scripts/archive-fetch-sample.sh preprod 5
        refuses archive-fetch-sample-bad-count bash scripts/archive-fetch-sample.sh preprod zero
        refuses archive-fetch-sample-invalid-network bash scripts/archive-fetch-sample.sh ../preprod 5

        bash scripts/lineage-sample.sh preprod "$POLICY"
        jq -e '.assets == 2 and .walks.count == 2 and .walks.reached_mint == 1 and .walks.not_reached == 1 and .readbacks.failed == 0 and .replay.outcome == "complete" and .replay.transactions == 7' "$w/results/preprod/lineage-indexes-requests.json" >/dev/null
        echo "ok   lineage-sample counts a walk that does not reach the mint as not reached"
        refuses lineage-sample-failed-scanner env FAKE_MODE=fail bash scripts/lineage-sample.sh preprod "$POLICY"
        refuses lineage-sample-bad-policy bash scripts/lineage-sample.sh preprod nothex
        refuses lineage-sample-invalid-network bash scripts/lineage-sample.sh ../preprod "$POLICY"

        # the archive directory is named by ARCHIVE_DIR: a plain name under the sizing root of the network, never a path
        for recipe in archive-sizes archive-fetch-sample lineage-sample archive-scan; do
          case $recipe in
            archive-sizes | archive-scan) args="preprod" ;;
            archive-fetch-sample) args="preprod 5" ;;
            lineage-sample) args="preprod $POLICY" ;;
          esac
          for bad in ../archive /srv/prod-hot a/b Archive -x; do
            # shellcheck disable=SC2086
            if env ARCHIVE_DIR=$bad bash scripts/$recipe.sh $args 2>"$w/err"; then
              echo "FAIL $recipe accepted ARCHIVE_DIR=$bad" >&2
              exit 1
            fi
            grep -qF "ARCHIVE_DIR" "$w/err"
          done
        done
        for recipe in archive-sizes archive-fetch-sample lineage-sample; do
          case $recipe in
            archive-sizes) args="preprod" ;;
            archive-fetch-sample) args="preprod 5" ;;
            lineage-sample) args="preprod $POLICY" ;;
          esac
          # shellcheck disable=SC2086
          if env ARCHIVE_DIR=elsewhere bash scripts/$recipe.sh $args 2>"$w/err"; then
            echo "FAIL $recipe read the default directory although ARCHIVE_DIR names another" >&2
            exit 1
          fi
          grep -qF "elsewhere/db" "$w/err"
        done
        # the path each recipe hands to the scanner is under the directory named, never the default one
        mkdir -p "$w/root/preprod/archive-final/db"
        : >"$w/calls"
        export FAKE_LOG="$w/calls"
        ARCHIVE_DIR=archive-final bash scripts/archive-sizes.sh preprod
        ARCHIVE_DIR=archive-final bash scripts/archive-fetch-sample.sh preprod 5
        ARCHIVE_DIR=archive-final bash scripts/lineage-sample.sh preprod "$POLICY"
        ARCHIVE_DIR=archive-final bash scripts/archive-scan.sh preprod
        unset FAKE_LOG
        [ "$(wc -l <"$w/calls")" -eq 4 ]
        [ "$(grep -cF -- "--database $w/root/preprod/archive-final/db" "$w/calls")" -eq 4 ]
        [ "$(grep -c -- "root/preprod/archive/" "$w/calls")" -eq 0 ]
        grep -F "scan " "$w/calls" | grep -qF -- "--output-dir $w/root/preprod/archive-final"
        test -s "$w/root/preprod/archive-final/run.env"
        echo "ok   the archive recipes take their directory from ARCHIVE_DIR, a plain name"
        echo "ok   recipes-archive-and-lineage"
        )
        # the recipes of the final report, on fixtures: nothing here reads the host
        (
        w=$(mktemp -d)
        trap 'rm -rf "$w"' EXIT
        LOCKNESS_FIXTURES=1
        SIZING_ROOT=$w/root
        RESULTS_DIR=$w/results
        API_URL=http://127.0.0.1:1
        UNDO_RATE_PER_S=2
        RATE_SOURCE="fixture rate, cardano-utxo-csmt measured apply rate"
        NODE_BYTES=100
        NODE_BYTES_SOURCE="fixture size of an interior node"
        export LOCKNESS_FIXTURES SIZING_ROOT RESULTS_DIR API_URL UNDO_RATE_PER_S RATE_SOURCE NODE_BYTES NODE_BYTES_SOURCE
        mkdir -p "$w/results/preprod/inputs" "$w/results/mainnet/inputs" "$w/root/preprod" "$w/root/mainnet"
        jq -n '{recipe: "host-facts", hardware: {id: "fixture-host", cpu_model: "Fixture CPU", logical_cpus: 8, ram_bytes: 34359738368, data_volume: {path: "/srv/prod-hot", type: "nvme", model: "Fixture disk", size_bytes: 500000000000}}}' >"$w/results/host.json"
        hx() { printf "$1%.0s" $(seq 1 64); }
        hash_c=$(hx c)
        hash_d=$(hx d)
        hash_e=$(hx e)
        sums() { (cd "$w/results" && { find . -type f -print0 | xargs -0 sha256sum 2>/dev/null || true; } | sort); }
        refuses() {  # <name> <command...>: it fails and leaves every result as it was
          local name=$1 before after
          shift
          before=$(sums)
          if "$@" 2>"$w/err"; then
            echo "FAIL $name: the recipe succeeded" >&2
            exit 1
          fi
          grep -Eq '^[a-z-]+: ' "$w/err" && ! grep -q 'No such file' "$w/err" || { echo "FAIL $name: it did not refuse in the recipe's own words" >&2; exit 1; }
          after=$(sums)
          [ "$before" = "$after" ] || { echo "FAIL $name: a result changed" >&2; exit 1; }
          echo "ok   $name refused"
        }

        # sync-summary after a restart: a sync started more than once publishes no phase time and no readiness time, and says so; one start publishes them
        b=$w/root/preprod
        printf 'network=preprod\nstart_utc=2026-12-08T19:09:21Z\nstart_epoch=1796756961\nimage=ghcr.io/example/fixture:abc id=sha256:fixture\ncommand=docker run fixture\npid=4242\nproc_start=777\nstopped_utc=2026-12-09T01:14:34Z reason=host memory pressure; replay done 00:40:56Z; resumes from db\nend_utc=2026-12-09T01:15:33Z\nrestart_utc=2026-12-09T01:29:15Z\nrestart_pid=4343 restart_proc_start=888\n' >"$b/run.env"
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\n2026-12-08T19:09:21Z\t0\t100\t100\t10\t-\t-\t1000\t196\t{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}\n2026-12-09T01:14:28Z\t21907\t5000\t5000\t900\t-\t-\t5000\t175\t-\n' >"$b/samples.tsv"
        printf 'utc\telapsed_s\trss_kb\tcpu_ticks\tdb_bytes\tavail_gb\tready\tlast_block_point\n2026-12-09T01:29:15Z\t0\t207720\t324\t5377706749\t120\t-\t-\n2026-12-09T01:30:15Z\t60\t2344868\t11273\t2310775939\t113\t{"processedSlot":90,"ready":false,"slotsBehind":10,"tipSlot":100}\t%s@90\n2026-12-09T01:31:35Z\t140\t2400000\t12000\t2310775940\t113\t{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}\t%s@100\n2026-12-09T01:32:35Z\t200\t2400100\t12100\t2310775941\t113\t{"processedSlot":101,"ready":true,"slotsBehind":0,"tipSlot":101}\t%s@101\n' "$hash_c" "$hash_d" "$hash_e" >"$b/samples-restart.tsv"
        start_line() { printf '[%s] Starting up Cardano UTxO CSMT client...\n' "$1"; }
        filler() { printf '[%s] blocks=1 utxos=1 blk/s=1 utxo/s=1 tip=N/A phase=Restoring\n' "$1"; }
        { start_line '2026-12-08 19:09:21.591023055'; filler '2026-12-08 19:09:22.685363336'; start_line '2026-12-09 01:29:22.500000000'; filler '2026-12-09 01:29:23.890689522'; } >"$b/sync.log"
        cp "$b/sync.log" "$w/sync.log.keep"
        cp "$b/run.env" "$w/run.env.keep"
        cp "$b/samples-restart.tsv" "$w/restart.keep"
        bash scripts/sync-summary.sh preprod
        r=$w/results/preprod/address-tree-sync.json
        jq -e --arg h "$hash_d" '
          .status == "measured" and .part == "address-tree" and .hardware == "fixture-host" and (has("duration_s") | not)
          and .pending_reason == "sync restarted; phase times not measured"
          and .phases == [{name: "restore", status: "pending (sync restarted; phase times not measured)"}, {name: "replay", status: "pending (sync restarted; phase times not measured)"}, {name: "readiness", status: "pending (sync restarted; phase times not measured)"}]
          and .observations == {service_starts: 2, stopped_utc: "2026-12-09T01:14:34Z", stop_ended_utc: "2026-12-09T01:15:33Z", restarted_utc: "2026-12-09T01:29:15Z", first_ready_utc: "2026-12-09T01:31:35Z", first_ready_processed_slot: 100}
          and .chain_point == {slot: 100, block_hash: $h}' "$r" >/dev/null
        for f in $(jq -r '.raw[].file' "$r"); do
          [ "$(jq -r --arg f "$f" '.raw[] | select(.file == $f) | .sha256' "$r")" = "$(sha256sum "$w/results/preprod/$f" | cut -d' ' -f1)" ]
        done
        [ "$(jq '[.raw[].file] | sort' -c "$r")" = '["address-tree-run.env","address-tree-samples-restart.tsv","address-tree-samples.tsv","address-tree-starts.log"]' ]
        [ "$(wc -l <"$w/results/preprod/address-tree-starts.log")" -eq 2 ]
        echo "ok   sync-summary: two starts of the service publish no phase time and no readiness time, without reading the service"

        # three starts
        { start_line '2026-12-08 19:09:21.591023055'; filler '2026-12-08 19:09:22.685363336'; start_line '2026-12-09 01:29:22.500000000'; filler '2026-12-09 01:29:23.890689522'; start_line '2026-12-09 02:00:00.100000000'; } >"$b/sync.log"
        bash scripts/sync-summary.sh preprod
        jq -e '.observations.service_starts == 3 and (has("duration_s") | not) and ([.phases[].status] | unique) == ["pending (sync restarted; phase times not measured)"] and ([.phases[] | keys[]] | unique) == ["name", "status"]' "$r" >/dev/null
        [ "$(wc -l <"$w/results/preprod/address-tree-starts.log")" -eq 3 ]
        echo "ok   sync-summary: three starts publish no phase time either"

        # a second start in the log alone, with no marker in the run record and no restart samples
        printf 'network=preprod\nstart_utc=2026-12-08T19:09:21Z\nimage=ghcr.io/example/fixture:abc id=sha256:fixture\ncommand=docker run fixture\npid=4242\nproc_start=777\n' >"$b/run.env"
        mv "$b/samples-restart.tsv" "$w/restart.moved"
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n2026-12-08T19:09:21Z\t0\t100\t100\t10\t-\t-\t1000\t196\t{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}\t%s@10\n2026-12-08T22:00:00Z\t10000\t200\t200\t10\t-\t-\t1000\t196\t{"processedSlot":50,"ready":true,"slotsBehind":0,"tipSlot":50}\t%s@50\n' "$hash_c" "$hash_c" >"$b/samples.tsv"
        bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_c" '(has("duration_s") | not) and .pending_reason == "sync restarted; phase times not measured" and .chain_point == {slot: 50, block_hash: $h} and .observations == {service_starts: 3}' "$r" >/dev/null
        echo "ok   sync-summary: a second start seen only in the log, with the first run already ready, publishes no total"

        # a restart recorded in the run record and no sample of the restarted process
        cp "$w/run.env.keep" "$b/run.env"
        { start_line '2026-12-08 19:09:21.591023055'; } >"$b/sync.log"
        bash scripts/sync-summary.sh preprod
        jq -e '(has("duration_s") | not) and .pending_reason == "sync restarted; phase times not measured" and .observations.stopped_utc == "2026-12-09T01:14:34Z" and (.observations | has("first_ready_utc") | not)' "$r" >/dev/null
        echo "ok   sync-summary: a restart recorded in the run record puts the run here whatever else is missing"

        # exactly one start of the service: the time is published
        pv=$w/root/preview
        mkdir -p "$pv"
        printf 'network=preview\nstart_utc=2026-12-08T19:09:21Z\nimage=ghcr.io/example/fixture:abc id=sha256:fixture\ncommand=docker run fixture\npid=4242\nproc_start=777\n' >"$pv/run.env"
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n2026-12-08T19:09:21Z\t0\t100\t100\t10\t-\t-\t1000\t196\t{"processedSlot":10,"ready":false,"slotsBehind":90,"tipSlot":100}\t%s@10\n2026-12-08T19:19:21Z\t600\t200\t200\t10\t-\t-\t1000\t196\t{"processedSlot":100,"ready":true,"slotsBehind":0,"tipSlot":100}\t%s@100\n' "$hash_c" "$hash_d" >"$pv/samples.tsv"
        start_line '2026-12-08 19:09:21.591023055' >"$pv/sync.log"
        bash scripts/sync-summary.sh preview
        jq -e '.status == "measured" and .duration_s == 600 and (has("pending_reason") | not) and (has("phases") | not)' "$w/results/preview/address-tree-sync.json" >/dev/null
        echo "ok   sync-summary: a sync with exactly one start of the service publishes its time"
        # no start recorded anywhere: a ready row still publishes no time
        rm -f "$pv/sync.log"
        grep -v '^start_utc=' "$pv/run.env" >"$pv/run.env.new" && mv "$pv/run.env.new" "$pv/run.env"
        bash scripts/sync-summary.sh preview
        jq -e '(has("duration_s") | not) and .pending_reason == "no start record; phase times not measured" and ([.phases[].status] | unique) == ["pending (no start record; phase times not measured)"] and .observations.service_starts == 0' "$w/results/preview/address-tree-sync.json" >/dev/null
        echo "ok   sync-summary: with no start recorded in the log or the run record, a ready row publishes no time"

        # the point of the first ready sample after a restart: its own sample, else the retained listing, else nothing
        { start_line '2026-12-08 19:09:21.591023055'; start_line '2026-12-09 01:29:22.500000000'; } >"$b/sync.log"
        cp "$w/restart.keep" "$b/samples-restart.tsv"
        cp "$w/run.env.keep" "$b/run.env"
        sed -i "s/$hash_d@100/-/" "$b/samples-restart.tsv"
        refuses sync-summary-first-ready-without-its-point bash scripts/sync-summary.sh preprod
        jq -n --arg d "$hash_d" '[{blockHash: $d, merkleRoot: $d, slotNo: 100}]' >"$b/merkle-roots-20261209T013927Z.json"
        bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_d" '.chain_point == {slot: 100, block_hash: $h} and .chain_point_source == "retained-listing" and ([.raw[].file] | index("address-tree-merkle-roots.json") != null)' "$r" >/dev/null
        echo "ok   sync-summary takes the first-ready point from the retained listing when its sample carries none"
        cp "$w/restart.keep" "$b/samples-restart.tsv"
        rm -f "$b/merkle-roots-20261209T013927Z.json"

        # a file another process appends to is read once: copied, hashed and computed from the copy; an append after the copy changes nothing
        shim=$w/shim
        mkdir -p "$shim"
        cat >"$shim/cp" <<SHIM
        #!$(command -v bash)
        $(command -v cp) "\$@" || exit
        prev=
        for a in "\$@"; do src=\$prev; prev=\$a; done
        if [ -n "\$APPEND_TO" ] && [ "\$src" = "\$APPEND_TO" ]; then printf '%s\n' "\$APPEND_LINE" >>"\$APPEND_TO"; fi
        SHIM
        chmod +x "$shim/cp"
        sha_restart=$(sha256sum "$b/samples-restart.tsv" | cut -d' ' -f1)
        PATH="$shim:$PATH" APPEND_TO="$b/samples-restart.tsv" APPEND_LINE=$(printf '2026-12-09T01:33:35Z\t260\t1\t1\t1\t1\t{"processedSlot":200,"ready":true}\t%s@200' "$hash_e") bash scripts/sync-summary.sh preprod
        jq -e --arg h "$hash_d" --arg sha "$sha_restart" '.chain_point == {slot: 100, block_hash: $h} and (.raw[] | select(.file == "address-tree-samples-restart.tsv") | .sha256 == $sha)' "$r" >/dev/null
        [ "$(sha256sum "$b/samples-restart.tsv" | cut -d' ' -f1)" != "$sha_restart" ]
        [ "$(sha256sum "$w/results/preprod/address-tree-samples-restart.tsv" | cut -d' ' -f1)" = "$sha_restart" ]
        cp "$w/restart.keep" "$b/samples-restart.tsv"
        echo "ok   sync-summary reads the restart samples once: a line appended after the copy changes neither the result nor its hash"
        jq -n --arg e "$hash_e" '[{blockHash: $e, merkleRoot: $e, slotNo: 100}]' >"$b/merkle-roots-20261209T013927Z.json"
        if bash scripts/sync-summary.sh preprod 2>"$w/err"; then echo "FAIL sync-summary took one of two different hashes of a slot" >&2; exit 1; fi
        grep -qF "$hash_d" "$w/err" && grep -qF "$hash_e" "$w/err"
        rm -f "$b/merkle-roots-20261209T013927Z.json"
        echo "ok   sync-summary refuses two sources that name one slot with different block hashes, naming both"

        # address-sync-rates: the throughput of each era the sync was observed at, as observations: no total and no projection
        m=$w/root/mainnet
        mkdir -p "$m/archive"
        jq -n '{network: "mainnet", source: "fixture era history", epoch_slots: 6000, slot_length_s: 1, eras: [{name: "byron", start_slot: 0}, {name: "shelley", start_slot: 1000}]}' >"$w/results/mainnet/inputs/eras.json"
        sample() { printf '%s\t%s\t100\t100\t10\t-\t-\t1000\t196\t{"processedSlot":%s,"ready":false,"slotsBehind":%s,"tipSlot":3000}\t%s@%s\n' "$1" "$2" "$3" "$((3000 - $3))" "$4" "$3" >>"$m/samples.tsv"; }
        printf 'utc\telapsed_s\trss_kb\thwm_kb\tcpu_ticks\tread_bytes\twrite_bytes\tdb_bytes\tfree_gb\tready\tlast_block_point\n' >"$m/samples.tsv"
        sample 2026-12-09T00:00:00Z 0 0 "$hash_c"
        sample 2026-12-09T00:01:40Z 100 900 "$hash_c"
        sample 2026-12-09T00:02:30Z 150 1000 "$hash_d"
        sample 2026-12-09T00:04:10Z 250 2000 "$hash_e"
        : >"$m/archive/block-stats.tsv"
        for s in 100 200 300 400 500 600 700 800 900; do printf '%s\t%s\t1\t60\t6000\t40\n' "$s" "$hash_c" >>"$m/archive/block-stats.tsv"; done
        printf '1000\t%s\t1\t3000\t300000\t2000\n' "$hash_d" >>"$m/archive/block-stats.tsv"
        for s in 1100 1200 1300 1400 1500 1600 1700 1800 1900 2000 2100 2200 2300 2400 2500 2600 2700 2800 2900 3000; do printf '%s\t%s\t1\t300\t30000\t200\n' "$s" "$hash_e" >>"$m/archive/block-stats.tsv"; done
        bash scripts/address-sync-rates.sh mainnet
        r=$w/results/mainnet/address-tree-rates.json
        jq -e --arg h "$hash_e" '
          .status == "measured" and .part == "address-tree" and .hardware == "fixture-host" and .chain_point == {slot: 2000, block_hash: $h}
          and .processed_slot == 2000 and .excluded_intervals == 1 and (.sources.block_statistics | type == "string")
          and (.eras | map({key: .name, value: .}) | from_entries
               | (.byron | .rate_changes_per_s == 9 and .slot_range == {from: 0, to: 900} and .changes == 900 and .seconds == 100)
                 and (.shelley | .rate_changes_per_s == 50 and .slot_range == {from: 1000, to: 2000} and .changes == 5000 and .seconds == 100))
          and ([keys[] | select(. == "estimate_total_s" or . == "remaining_s" or . == "formula" or . == "estimates" or . == "derivation")] == [])' "$r" >/dev/null
        echo "ok   address-sync-rates publishes the rate of each era as an observation, leaves out an interval that crosses an era boundary and projects nothing"
        cp "$m/archive/block-stats.tsv" "$w/stats.keep"

        # the same rule for the rates: its inputs are read once, and a sample and the statistics must agree on the block of a slot
        sha_stats=$(sha256sum "$m/archive/block-stats.tsv" | cut -d' ' -f1)
        sha_samples=$(sha256sum "$m/samples.tsv" | cut -d' ' -f1)
        cp "$m/samples.tsv" "$w/samples.keep2"
        PATH="$shim:$PATH" APPEND_TO="$m/archive/block-stats.tsv" APPEND_LINE=$(printf '3100\t%s\t1\t300\t30000\t200' "$hash_e") bash scripts/address-sync-rates.sh mainnet
        jq -e --arg sha "$sha_stats" '(.eras[] | select(.name == "shelley") | .rate_changes_per_s == 50) and (.inputs[] | select(.file == "block-stats.tsv") | .sha256 == $sha)' "$r" >/dev/null
        [ "$(sha256sum "$m/archive/block-stats.tsv" | cut -d' ' -f1)" != "$sha_stats" ]
        kept=$(jq -r '.inputs[] | select(.file == "block-stats.tsv") | .snapshot' "$r")
        [ -s "$kept" ] && [ "$(sha256sum "$kept" | cut -d' ' -f1)" = "$sha_stats" ]
        cp "$w/stats.keep" "$m/archive/block-stats.tsv"
        PATH="$shim:$PATH" APPEND_TO="$m/samples.tsv" APPEND_LINE=$(printf '2026-12-09T00:06:00Z\t360\t1\t1\t1\t-\t-\t1\t1\t{"processedSlot":2500,"ready":false,"tipSlot":3000}\t%s@2500' "$hash_e") bash scripts/address-sync-rates.sh mainnet
        jq -e --arg h "$hash_e" --arg sha "$sha_samples" '.chain_point == {slot: 2000, block_hash: $h} and .processed_slot == 2000 and (.raw[0].sha256 == $sha)' "$r" >/dev/null
        cp "$w/samples.keep2" "$m/samples.tsv"
        echo "ok   address-sync-rates reads its two inputs once: an append after the copy changes neither the rates nor the recorded hashes"
        sed -i "s/^2000\t$hash_e/2000\t$hash_c/" "$m/archive/block-stats.tsv"
        if bash scripts/address-sync-rates.sh mainnet 2>"$w/err"; then echo "FAIL address-sync-rates took one of two different hashes of a slot" >&2; exit 1; fi
        grep -qF "$hash_c" "$w/err" && grep -qF "$hash_e" "$w/err"
        cp "$w/stats.keep" "$m/archive/block-stats.tsv"
        echo "ok   address-sync-rates refuses a sample and statistics that name one slot with different block hashes, naming both"
        sed -i "s/^1000\t$hash_d/1000\t$hash_c/" "$m/archive/block-stats.tsv"
        if bash scripts/address-sync-rates.sh mainnet 2>"$w/err"; then echo "FAIL address-sync-rates accepted a mismatch at a slot that is not the last" >&2; exit 1; fi
        grep -qF "slot 1000 " "$w/err" && grep -qF "$hash_c" "$w/err" && grep -qF "$hash_d" "$w/err"
        cp "$w/stats.keep" "$m/archive/block-stats.tsv"
        echo "ok   address-sync-rates checks every slot that both sources name, not only the last"
        cp "$m/archive/block-stats.tsv" "$w/stats.keep"
        head -n 5 "$w/stats.keep" >"$m/archive/block-stats.tsv"
        refuses address-sync-rates-statistics-short-of-the-last-sample bash scripts/address-sync-rates.sh mainnet
        cp "$w/stats.keep" "$m/archive/block-stats.tsv"
        sed -n '1p;3,4p' "$m/samples.tsv" >"$w/samples.crossing"
        cp "$m/samples.tsv" "$w/samples.keep"
        cp "$w/samples.crossing" "$m/samples.tsv"
        refuses address-sync-rates-no-pair-inside-one-era bash scripts/address-sync-rates.sh mainnet
        cp "$w/samples.keep" "$m/samples.tsv"
        refuses address-sync-rates-without-era-history env RESULTS_DIR="$w/results" bash scripts/address-sync-rates.sh preprod
        refuses address-sync-rates-invalid-network bash scripts/address-sync-rates.sh ../mainnet

        # archive-duration: a time only when the run files prove one process from launch to summary
        a=$w/root/preprod/archive-final
        mkdir -p "$a"
        printf 'scanner_pid=100\nproc_start=200\nstart_utc=2026-12-09T02:34:51Z\ncommand=scan\n' >"$a/run.env"
        printf '2026-12-09T02:34:47Z\tfresh\n' >"$a/invocations.tsv"
        jq -n --arg h "$hash_d" '{network: "preprod", reached_tip: true, last: {slot: 900, block_hash: $h}, live_outputs: 12, blocks: 9}' >"$a/scan-summary.json"
        touch -d '2026-12-09T02:40:55Z' "$a/scan-summary.json"
        cont() {  # <utc> <pid> <start> <alive> <slot>
          printf '%s\t%s\t%s\t%s\t%s\n' "$@" >>"$a/continuity.tsv"
        }
        good_continuity() {
          printf 'utc\tpid\tproc_start\talive\tslot\n' >"$a/continuity.tsv"
          cont 2026-12-09T02:34:51Z 100 200 1 -
          cont 2026-12-09T02:35:51Z 100 200 1 300
          cont 2026-12-09T02:36:51Z 100 200 1 500
          cont 2026-12-09T02:37:51Z 100 200 1 700
          cont 2026-12-09T02:38:51Z 100 200 1 800
          cont 2026-12-09T02:39:51Z 100 200 1 850
          cont 2026-12-09T02:40:51Z 100 200 1 900
          cont 2026-12-09T02:41:51Z 100 200 0 900
        }
        pending_with() {  # <name> <regular expression the reason must match>
          env ARCHIVE_DIR=archive-final bash scripts/archive-duration.sh preprod
          jq -e --arg re "$2" '.status == "measured" and (has("duration_s") | not) and (.pending_reason | test($re))' "$w/results/preprod/archive-index-sync.json" >/dev/null ||
            { echo "FAIL $1: $(jq -c '[.duration_s, .pending_reason]' "$w/results/preprod/archive-index-sync.json")" >&2; exit 1; }
          echo "ok   archive-duration $1: no time, reason named"
        }
        good_continuity
        env ARCHIVE_DIR=archive-final bash scripts/archive-duration.sh preprod
        r=$w/results/preprod/archive-index-sync.json
        jq -e --arg h "$hash_d" '.status == "measured" and .part == "archive-index" and .hardware == "fixture-host" and .chain_point == {slot: 900, block_hash: $h} and .live_outputs == 12 and .duration_s == 364 and .duration_resolution_s == 60 and .summary_mtime_utc == "2026-12-09T02:40:55Z" and (has("pending_reason") | not)' "$r" >/dev/null
        for f in run.env continuity.tsv scan-summary.json invocations.tsv; do
          [ "$(jq -r --arg f "archive-index-$f" '.raw[] | select(.file == $f) | .sha256' "$r")" = "$(sha256sum "$a/$f" | cut -d' ' -f1)" ]
        done
        echo "ok   archive-duration publishes the time of one process from launch to summary, with its evidence"
        # the record is read once: a row appended after the copy changes neither the time nor the recorded hash
        sha_cont=$(sha256sum "$a/continuity.tsv" | cut -d' ' -f1)
        cp "$a/continuity.tsv" "$w/continuity.keep"
        PATH="$shim:$PATH" APPEND_TO="$a/continuity.tsv" APPEND_LINE=$(printf '2026-12-09T02:42:51Z\t999\t999\t1\t900') env ARCHIVE_DIR=archive-final bash scripts/archive-duration.sh preprod
        jq -e --arg sha "$sha_cont" '.duration_s == 364 and (.raw[] | select(.file == "archive-index-continuity.tsv") | .sha256 == $sha)' "$r" >/dev/null
        [ "$(sha256sum "$a/continuity.tsv" | cut -d' ' -f1)" != "$sha_cont" ]
        cp "$w/continuity.keep" "$a/continuity.tsv"
        echo "ok   archive-duration reads the continuity record once: a row appended after the copy changes nothing"
        good_continuity; sed -i 's/^\(2026-12-09T02:37:51Z\)\t100/\1\t101/' "$a/continuity.tsv"
        pending_with "a row of another pid" 'pid'
        good_continuity; sed -i 's/^\(2026-12-09T02:37:51Z\t100\)\t200/\1\t201/' "$a/continuity.tsv"
        pending_with "a row of another start time" 'start time'
        good_continuity; sed -i '/02:36:51Z/d;/02:37:51Z/d;/02:38:51Z/d;/02:39:51Z/d;/02:40:51Z/d' "$a/continuity.tsv"
        pending_with "a gap of more than five minutes" 'gap'
        good_continuity; sed -i '/02:34:51Z/d;/02:35:51Z/d;/02:36:51Z/d;/02:37:51Z/d;/02:38:51Z/d;/02:39:51Z/d' "$a/continuity.tsv"
        pending_with "no observation near the launch" 'launch'
        good_continuity; touch -d '2026-12-09T02:41:51Z' "$a/scan-summary.json"
        pending_with "a summary written at the first dead observation" 'summary'
        touch -d '2026-12-09T02:40:55Z' "$a/scan-summary.json"
        good_continuity; jq '.last.slot = 899' "$a/scan-summary.json" >"$w/s.json"
        cp "$a/scan-summary.json" "$w/s.keep"; cp "$w/s.json" "$a/scan-summary.json"; touch -d '2026-12-09T02:40:55Z' "$a/scan-summary.json"
        pending_with "a summary that ends before the last live slot" 'end'
        cp "$w/s.keep" "$a/scan-summary.json"; touch -d '2026-12-09T02:40:55Z' "$a/scan-summary.json"
        good_continuity; printf '2026-12-09T03:00:00Z\tresumed\n' >>"$a/invocations.tsv"
        pending_with "a record of a resumed run" 'resumed'
        printf '2026-12-09T02:34:47Z\tfresh\n' >"$a/invocations.tsv"
        rm -f "$a/continuity.tsv"
        pending_with "no continuity record" 'continuity'
        good_continuity
        mv "$a/scan-summary.json" "$w/s.moved"
        refuses archive-duration-without-a-summary env ARCHIVE_DIR=archive-final bash scripts/archive-duration.sh preprod
        mv "$w/s.moved" "$a/scan-summary.json"; touch -d '2026-12-09T02:40:55Z' "$a/scan-summary.json"
        refuses archive-duration-invalid-network env ARCHIVE_DIR=archive-final bash scripts/archive-duration.sh ../preprod
        refuses archive-duration-path-like-directory env ARCHIVE_DIR=../archive-final bash scripts/archive-duration.sh preprod

        # retained-curve: a block of the stream holds the changes of one slot; outputs created and spent inside one interval cancel
        c=$w/root/preprod/archive
        mkdir -p "$c"
        jq -n '{network: "preprod", source: "fixture era history", epoch_slots: 6000, slot_length_s: 1, eras: [{name: "shelley", start_slot: 0}]}' >"$w/results/preprod/inputs/eras.json"
        jq -n --arg h "$hash_d" '{recipe: "tip-footprint preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 25000, block_hash: $h}, hardware: "fixture-host", db_bytes: 2100000, rss_kb: 2048}' >"$w/results/preprod/address-tree-tip.json"
        out() { printf 'S\t%s#0\n' "$1"; }
        {
          for k in $(seq 1 25); do
            printf 'B\t%s\t%s\n' "$((k * 1000))" "$hash_c"
            case $k in
              1) printf 'C\to3#0\t100\taddr\n' ;;
              2) printf 'C\to1#0\t100\taddr\n' ;;
              3) out o1; printf 'C\to2#0\t100\taddr\n' ;;
              5) out o2 ;;
              6) out o4 ;;
              9) printf 'C\to6#0\t100\taddr\n' ;;
              11) out o6 ;;
              12) printf 'C\to5#0\t100\taddr\n' ;;
            esac
          done
        } >"$c/change-stream.tsv"
        {
          printf '100\t%s\t1\t10\t1000\t0\n' "$hash_c"
          for k in $(seq 1 25); do
            case $k in
              1 | 2 | 9 | 12) printf '%s\t%s\t1\t1\t100\t0\n' "$((k * 1000))" "$hash_c" ;;
              3) printf '%s\t%s\t1\t1\t100\t1\n' "$((k * 1000))" "$hash_c" ;;
              5 | 6 | 11) printf '%s\t%s\t1\t0\t0\t1\n' "$((k * 1000))" "$hash_c" ;;
              *) printf '%s\t%s\t0\t0\t0\t0\n' "$((k * 1000))" "$hash_c" ;;
            esac
          done
        } >"$c/block-stats.tsv"
        bash scripts/retained-curve.sh preprod
        r=$w/results/preprod/retained-points-curve.json
        jq -e --arg h "$hash_c" '
          def near($want; $tol): . as $got | ($got | length) == ($want | length) and ([range(0; $want | length) | ($got[.] - $want[.]) | fabs < $tol] | all);
          .status == "measured" and .part == "retained-points" and .hardware == "fixture-host" and .chain_point == {slot: 25000, block_hash: $h}
          and .window == {first_slot: 1000, last_slot: 25000, blocks: 25}
          and .tree.db_bytes == 2100000 and .tree.leaves == 11 and .tree.depth == 4 and .tree.interior_nodes_per_changed_leaf == 4
          and .tree.bytes_per_node == 100 and (.tree.bytes_per_node_source | length > 0) and ((.tree.bytes_per_leaf - 190909.0909 | fabs) < 0.001)
          and .rates.undo_per_s == 2 and (.rates.source | length > 0)
          and ([.intervals[].name] == ["every-block", "every-10-blocks", "every-hour", "every-epoch"])
          and ([.intervals[] | [.retained_points, .changed_leaves]] == [[25, 9], [3, 5], [7, 7], [5, 3]])
          and ([.intervals[].leaf_bytes_per_day] | near([6185454.5, 3436363.6, 4810909.1, 2061818.2]; 0.5))
          and ([.intervals[].interior_bytes_per_day] | near([12960, 7200, 10080, 4320]; 0.001))
          and ([.intervals[] | .storage_bytes_per_day - .leaf_bytes_per_day - .interior_bytes_per_day | fabs] | all(. < 0.001))
          and ((.intervals[0].latency_s["1"] - 0.18 | fabs) < 0.000001) and ((.intervals[0].latency_s["10"] - 1.8 | fabs) < 0.000001)
          and ((.intervals[2].latency_s["1"] - 0.5 | fabs) < 0.000001)
          and (.estimates | keys | index("interior_bytes_per_day") != null and index("latency_s") != null)
          and (.derivation | length > 0)' "$r" >/dev/null
        [ "$(jq -r '.inputs[] | select(.file == "change-stream.tsv") | .sha256' "$r")" = "$(sha256sum "$c/change-stream.tsv" | cut -d' ' -f1)" ]
        echo "ok   retained-curve counts each cadence with cancellation inside an interval"
        refuses retained-curve-without-a-rate env UNDO_RATE_PER_S= bash scripts/retained-curve.sh preprod
        refuses retained-curve-invalid-network bash scripts/retained-curve.sh ../preprod
        cp "$c/block-stats.tsv" "$w/bs.keep"; head -n 10 "$w/bs.keep" >"$c/block-stats.tsv"
        refuses retained-curve-statistics-short-of-the-tip bash scripts/retained-curve.sh preprod
        cp "$w/bs.keep" "$c/block-stats.tsv"

        # rollback-depth: the inverse operations of the last k blocks, from the same stream
        ROLLBACK_DEPTH=20 bash scripts/rollback-depth.sh preprod
        r=$w/results/preprod/address-tree-rollback.json
        jq -e --arg h "$hash_c" '
          .status == "measured" and .part == "address-tree" and .hardware == "fixture-host" and .chain_point == {slot: 25000, block_hash: $h}
          and .depth == 20 and .blocks == 20 and .created == 2 and .created_bytes == 200 and .spent == 2 and .spent_bytes_known == 100 and .spent_size_unknown == 1
          and .operations == 4 and .rollback_s == 2 and (.estimates | has("rollback_s")) and (.derivation | length > 0)' "$r" >/dev/null
        echo "ok   rollback-depth counts both sides of the inverse operations of the last blocks"
        refuses rollback-depth-stream-shorter-than-the-depth bash scripts/rollback-depth.sh preprod
        refuses rollback-depth-bad-depth env ROLLBACK_DEPTH=0 bash scripts/rollback-depth.sh preprod
        refuses rollback-depth-without-a-rate env UNDO_RATE_PER_S= ROLLBACK_DEPTH=20 bash scripts/rollback-depth.sh preprod

        # fits: component sums against the measuring host and named sizes
        p=$w/results/preprod
        jq -n --arg h "$hash_d" '{recipe: "tip-footprint preprod", network: "preprod", part: "address-tree", status: "measured", chain_point: {slot: 25000, block_hash: $h}, hardware: "fixture-host", db_bytes: 100000000000, rss_kb: 9765625}' >"$p/address-tree-tip.json"
        for part in archive-index:200000000000 archive-copy:50000000000 lineage-indexes:30000000000; do
          jq -n --arg h "$hash_d" --arg part "''${part%%:*}" --argjson bytes "''${part##*:}" '{recipe: "archive-sizes preprod", network: "preprod", part: $part, status: "measured", chain_point: {slot: 25000, block_hash: $h}, hardware: "fixture-host", db_bytes: $bytes}' >"$p/''${part%%:*}-tip.json"
        done
        jq '.intervals |= [{name: "every-block", storage_bytes_per_day: 20000000000}, {name: "every-10-blocks", storage_bytes_per_day: 10000000000}, {name: "every-hour", storage_bytes_per_day: 5000000000}, {name: "every-epoch", storage_bytes_per_day: 1000000000}]' "$p/retained-points-curve.json" >"$w/curve.json" && cp "$w/curve.json" "$p/retained-points-curve.json"
        jq -n '{sizes: [{name: "small", cpus: 8, ram_bytes: 34359738368, disk_bytes: 300000000000}, {name: "medium", cpus: 16, ram_bytes: 68719476736, disk_bytes: 600000000000}]}' >"$w/sizes.json"
        bash scripts/fits.sh preprod "$w/sizes.json"
        r=$p/fits.json
        jq -e '
          def cfg($c; $i; $d): .configurations[] | select(.components == $c and .retention == {interval: $i, days: $d});
          .part == "fits" and .hardware == "fixture-host" and (.chain_point.slot == 25000)
          and ([.targets[].name] == ["measuring host", "small", "medium"])
          and (cfg(["address-tree", "archive-index", "retained-points"]; "every-hour"; 7)
               | .disk_bytes == 335000000000 and .complete == true and has("memory_bytes") == false and .memory_missing == ["archive-index"]
                 and (.verdicts | map({key: .target, value: .disk}) | from_entries) == {"measuring host": "fits", "small": "exceeds", "medium": "fits"}
                 and ([.verdicts[].memory] | all(. == "not established: archive-index not measured")))
          and (cfg(["address-tree", "archive-index", "retained-points"]; "every-block"; 30)
               | .disk_bytes == 900000000000 and (.verdicts | map({key: .target, value: .disk}) | from_entries) == {"measuring host": "exceeds", "small": "exceeds", "medium": "exceeds"})
          and (cfg(["address-tree"]; "none"; 0) | .disk_bytes == 100000000000)
          and ([.configurations[] | select(.components | index("asset-tree"))] | length > 0)
          and ([.configurations[] | select(.components | index("asset-tree")) | .complete == false and (has("disk_bytes") | not) and ([.verdicts[].disk] | unique) == ["not established: asset-tree not measured"]] | all)' "$r" >/dev/null
        # the memory of the archive is measured: the sum of the memory of every component is a total, and it is compared
        jq '. + {rss_kb: 39062500}' "$p/archive-index-tip.json" >"$w/ai.json" && cp "$w/ai.json" "$p/archive-index-tip.json"
        bash scripts/fits.sh preprod "$w/sizes.json"
        jq -e '
          .configurations[] | select(.components == ["address-tree", "archive-index", "retained-points"] and .retention == {interval: "every-hour", days: 7})
          | .memory_bytes == 50000000000 and (has("memory_missing") | not)
            and (.verdicts | map({key: .target, value: .memory}) | from_entries) == {"measuring host": "exceeds", "small": "exceeds", "medium": "fits"}' "$r" >/dev/null
        echo "ok   fits sums the components, flags what exceeds a named size, and never counts a missing component as zero"
        refuses fits-unknown-sizes-file bash scripts/fits.sh preprod "$w/nothing.json"
        refuses fits-invalid-network bash scripts/fits.sh ../preprod "$w/sizes.json"
        mv "$p/archive-index-tip.json" "$w/ai.moved"
        bash scripts/fits.sh preprod "$w/sizes.json"
        jq -e '[.configurations[] | select(.components | index("archive-index")) | .complete == false and (has("disk_bytes") | not)] | all' "$r" >/dev/null
        echo "ok   fits without a measured component leaves its configurations unestablished"
        mv "$w/ai.moved" "$p/archive-index-tip.json"
        echo "ok   recipes-final-report"
        )
        echo "recipes-on-fixtures: all fixture cases behave as stated"
      '';
    };
  };

  mkApp = name: { runtimeInputs, text }:
    pkgs.writeShellApplication {
      inherit name text runtimeInputs;
      # jq and awk programs are single-quoted on purpose
      excludeShellChecks = [ "SC2016" ];
    };

  mkCheck = name: spec:
    let app = mkApp name spec;
    in pkgs.runCommand name { } ''
      set -euo pipefail
      cd ${src}
      ${pkgs.lib.getExe app}
      touch $out
    '';

  apps = builtins.mapAttrs mkApp scripts;
in
let
  haskellSources = "app src test";

  lintCheck = name: tools: command:
    pkgs.runCommand name { nativeBuildInputs = tools; } ''
      set -euo pipefail
      export HOME=$TMPDIR
      cp -r ${src} source
      cd source
      files=$(find ${haskellSources} -name '*.hs' | sort)
      test -n "$files"
      ${command}
      touch $out
    '';
in
(builtins.mapAttrs mkCheck scripts)
// {
  inherit apps;

  # The library and the executable build from the pinned project, and the executable starts.
  archive-build = pkgs.runCommand "archive-build" { } ''
    test -e ${components.library}
    ${components.exes.archive-scan}/bin/archive-scan --help >/dev/null
    touch $out
  '';

  # The tests run inside the derivation: its log is the evidence.
  archive-tests = haskellChecks.archive-tests;

  cabal-check = pkgs.runCommand "cabal-check" { nativeBuildInputs = [ lintPkgs.cabal-install ]; } ''
    set -euo pipefail
    export HOME=$TMPDIR
    cp -r ${src} source
    cd source
    cabal check
    touch $out
  '';

  fourmolu = lintCheck "fourmolu" [ lintPkgs.haskellPackages.fourmolu ] ''
    # shellcheck disable=SC2086
    fourmolu --mode check $files
  '';

  hlint = lintCheck "hlint" [ lintPkgs.haskellPackages.hlint ] ''
    # shellcheck disable=SC2086
    hlint $files
  '';
}
