#!/usr/bin/env bash
# Benchmarks Phlex as it was when the first benchmark was added (54473be, 25 July 2022)
# against Phlex 3.0.0, on the same scenarios, with and without YJIT.
#
#   benchmarks/history/bench.sh [SECONDS_PER_SCENARIO]
#
# Use Ruby 4.0+ built with YJIT (the 3.0.0 C extension needs Ruby 4).
set -euo pipefail

seconds="${1:-5}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(git -C "$here" rev-parse --show-toplevel)"
work="$(mktemp -d)"
trap 'git -C "$repo" worktree remove --force "$work/first" 2>/dev/null; git -C "$repo" worktree remove --force "$work/v3" 2>/dev/null; rm -rf "$work"' EXIT

git -C "$repo" fetch -q origin tag 3.0.0 2>/dev/null || true
git -C "$repo" worktree add -q --detach "$work/first" 54473be
git -C "$repo" worktree add -q --detach "$work/v3" 3.0.0

echo "Building the 3.0.0 C extension"
mkdir -p "$work/build" "$work/native/phlex_native"
(cd "$work/build" && ruby "$work/v3/ext/phlex_native/extconf.rb" >/dev/null && make -s >/dev/null)
cp "$work/build"/phlex_native.* "$work/native/phlex_native/" 2>/dev/null || true


out="$here/results.json"
echo "[" > "$out"
sep=""
for yjit in "--yjit" ""; do
	for mode in first v3-runtime v3-compiled v3-native; do
		echo "$mode ${yjit:-(no YJIT)}"
		json="$(ruby $yjit "$here/run.rb" "$mode" "$work/first/lib" "$work/v3/lib" "$work/native" "$seconds")"
		printf '%s%s\n' "$sep" "$json" >> "$out"
		sep=","
	done
done
echo "]" >> "$out"

ruby "$here/compare.rb" "$out" | tee "$here/results.md"
