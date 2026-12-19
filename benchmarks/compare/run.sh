#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BENCH_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BIN="/tmp/threading_compare_c"

cc -O2 -pthread "$SCRIPT_DIR/compare.c" -o "$BIN"

echo "| workload | threads | C time | Lua time | Lua/C ratio | checksum |"
echo "| --- | ---: | ---: | ---: | ---: | ---: |"

rows=(
	"primes|primes|primes"
	"fine tasks (pool)|tasks_pool|tasks_pool"
	"fine tasks (pool polling)|tasks_pool|tasks_pool_poll"
	"fine tasks (pool map, chunked strategy)|tasks_pool_map|tasks_pool_map"
	"fine tasks (channels)|tasks_pool|tasks_channels"
	"messages (int)|messages_int|messages_int"
	"messages (int typed)|messages_int|messages_int_typed"
	"messages (int bulk, batched strategy)|messages_int_batch|messages_int_typed_bulk"
	"messages (int wait+pop)|messages_int|messages_int_poll"
	"messages (string)|messages_string|messages_string"
	"messages (string typed)|messages_string|messages_string_typed"
	"messages (string wait+pop)|messages_string|messages_string_poll"
	"spawn latency|spawn|spawn"
	"large array (copy)|large|large_copy"
	"large array (shared)|large|large_shared"
	"large array (parallelFor, shared)|large|large_parallel"
	"large array (zero-copy)|large|large_zero"
)

for row in "${rows[@]}"; do
	IFS='|' read -r name c_workload lua_workload <<< "$row"
	for threads in 1 2 4 8; do
		c_times=()
		lua_times=()
		c_result=""
		lua_result=""
		for attempt in 1 2 3 4 5; do
			raw=$("$BIN" "$c_workload" "$threads")
			line=$(printf '%s\n' "$raw" | awk '/^result / { last = $0 } END { print last }')
			if [[ -z "$line" ]]; then
				echo "compare: no result from C for $c_workload (threads=$threads)" >&2
				exit 1
			fi
			read -r tag result tag2 elapsed <<< "$line"
			c_result="$result"
			c_times+=("$elapsed")
		done
		for attempt in 1 2 3 4 5; do
			raw=$(cd "$BENCH_DIR" && lde run compare/compare.lua -- "$lua_workload" "$threads")
			line=$(printf '%s\n' "$raw" | awk '/^result / { last = $0 } END { print last }')
			if [[ -z "$line" ]]; then
				echo "compare: no result from Lua for $lua_workload (threads=$threads)" >&2
				exit 1
			fi
			read -r tag result tag2 elapsed <<< "$line"
			lua_result="$result"
			lua_times+=("$elapsed")
		done
		if [[ "$c_result" != "$lua_result" ]]; then
			echo "compare: checksum mismatch for $name (threads=$threads): C=$c_result Lua=$lua_result" >&2
			exit 1
		fi
		c_median=$(printf '%s\n' "${c_times[@]}" | sort -n | sed -n '3p')
		lua_median=$(printf '%s\n' "${lua_times[@]}" | sort -n | sed -n '3p')
		ratio=$(awk -v c="$c_median" -v l="$lua_median" 'BEGIN { if (c > 0) printf "%.2fx", l / c; else printf "n/a" }')
		printf '| %s | %d | %.4f s | %.4f s | %s | %s |\n' "$name" "$threads" "$c_median" "$lua_median" "$ratio" "$c_result"
	done
done

echo
echo "All C and Lua checksums match."
