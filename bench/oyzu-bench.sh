#!/usr/bin/env bash
# Builds and tests this repository's root Go module two ways against one oyzu
# platform remote cache, cold then warm, and prints one JSON line per run:
#
#   bazel  stock Bazel (.bazelversion) with --config=oyzu: `bazel test //...`
#   oyzu   the oyzu CLI with build.yaml:                  `oyzu build --full`
#
# Both scopes are the root module. Gazelle excludes examples/ and tools/ from
# the Bazel graph, and they are separate Go modules that oyzu does not select.
#
# local fresh output base, no remote cache (Bazel only): the baseline
# cold  fresh output base / oyzu stores, empty remote instance
# warm  a fresh copy of the same commit, fresh output base / oyzu stores, the
#       instance the cold run filled. This is what a new CI machine sees.
# Dependency downloads (Bazel repository cache, Go modules, toolchains) are
# primed once before timing and shared by every run, so the numbers compare
# build work and cache traffic, not internet speed. `fetch` is reported too.
#
# Usage: bench/oyzu-bench.sh bazel|oyzu|all
#
# Settings (environment):
#   OYZU_BENCH_REMOTE     grpc[s]://host[:port] of the platform's REAPI endpoint (required)
#   OYZU_BENCH_KEY_FILE   file holding the API key or bearer token (required; never commit it)
#   OYZU_BENCH_AUTH       header name: x-buildbuddy-api-key (default, Bazel drop-in form)
#                         or authorization (the file holds a bearer token)
#   OYZU_BENCH_INSTANCE_BAZEL, OYZU_BENCH_INSTANCE_OYZU
#                         an EMPTY remote instance per tool, created for this
#                         run; its cold and warm runs share it
#   OYZU_BENCH_WORK       scratch directory (default: $TMPDIR/oyzu-bench)
#   BAZEL                 Bazel launcher (default: bazelisk or bazel on PATH)
#   OYZU                  oyzu executable (default: oyzu on PATH)
#   OYZU_BENCH_BAZEL_FLAGS extra Bazel flags for this machine (e.g. --registry=URL)
set -euo pipefail

tool=${1:-all}
src=$(git -C "$(dirname "$0")/.." rev-parse --show-toplevel)
rev=$(git -C "$src" rev-parse HEAD)
work=${OYZU_BENCH_WORK:-${TMPDIR:-/tmp}/oyzu-bench}
remote=${OYZU_BENCH_REMOTE:?set OYZU_BENCH_REMOTE}
keyfile=${OYZU_BENCH_KEY_FILE:?set OYZU_BENCH_KEY_FILE}
auth=${OYZU_BENCH_AUTH:-x-buildbuddy-api-key}
BAZEL=${BAZEL:-$(command -v bazelisk || command -v bazel)}
OYZU=${OYZU:-oyzu}
read -r -a extra <<<"${OYZU_BENCH_BAZEL_FLAGS:-}"
mkdir -p "$work/logs" "$work/repo-cache"

key() { tr -d '\r\n' <"$keyfile"; }
header() { if [ "$auth" = authorization ]; then echo "authorization=Bearer $(key)"; else echo "$auth=$(key)"; fi; }
now() { date +%s.%N; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }

# checkout NAME: a pristine copy of the benchmarked commit.
checkout() {
  rm -rf "$work/$1"
  git -C "$src" worktree add --detach --force "$work/$1" "$rev" >/dev/null 2>&1 ||
    git clone -q --no-hardlinks "$src" "$work/$1"
  git -C "$work/$1" checkout -q "$rev"
}

emit() { # tool phase seconds exit hits total log
  printf '{"tool":"%s","phase":"%s","commit":"%s","seconds":%s,"exit":%s,"cache_hits":%s,"actions":%s,"log":"%s"}\n' "$@" |
    tee -a "$work/results.jsonl"
}

bazel_run() { # phase instance
  local phase=$1 dir="$work/bazel-$1" log="$work/logs/bazel-$1.log" t0 t1 rc=0
  checkout "bazel-$1"
  local flags=(--repository_cache="$work/repo-cache" "${extra[@]}")
  # "local" is the no-remote baseline: same build, nothing sent anywhere.
  [ -n "$2" ] && flags+=(--config=oyzu --remote_cache="$remote" --remote_instance_name="$2" --remote_header="$(header)")
  t0=$(now)
  (cd "$dir" && "$BAZEL" --output_base="$work/ob-bazel-$1" test //... "${flags[@]}" >"$log" 2>&1) || rc=$?
  t1=$(now)
  # "INFO: 812 processes: 790 remote cache hit, 22 internal."
  local line hits total
  line=$(grep -E '^INFO: [0-9]+ process' "$log" | tail -1 || true)
  total=$(sed -E 's/^INFO: ([0-9]+) process.*/\1/' <<<"${line:-INFO: 0 process}")
  hits=$(grep -oE '[0-9]+ remote cache hit' <<<"$line" | grep -oE '^[0-9]+' || echo 0)
  emit bazel "$phase" "$rev" "$(secs "$t0" "$t1")" "$rc" "${hits:-0}" "${total:-0}" "$log"
  "$BAZEL" --output_base="$work/ob-bazel-$1" shutdown >/dev/null 2>&1 || true
}

bazel_all() {
  local inst=${OYZU_BENCH_INSTANCE_BAZEL:?set OYZU_BENCH_INSTANCE_BAZEL to an empty instance}
  checkout bazel-fetch
  local t0 t1
  t0=$(now)
  (cd "$work/bazel-fetch" && "$BAZEL" --output_base="$work/ob-bazel-fetch" fetch //... \
    --repository_cache="$work/repo-cache" "${extra[@]}" >"$work/logs/bazel-fetch.log" 2>&1)
  t1=$(now)
  emit bazel fetch "$rev" "$(secs "$t0" "$t1")" 0 0 0 "$work/logs/bazel-fetch.log"
  "$BAZEL" --output_base="$work/ob-bazel-fetch" shutdown >/dev/null 2>&1 || true
  bazel_run local ""
  bazel_run cold "$inst"
  bazel_run warm "$inst"
}

oyzu_run() { # phase instance
  local phase=$1 dir="$work/oyzu-$1" log="$work/logs/oyzu-$1.log" t0 t1 rc=0
  checkout "oyzu-$1"
  # A fresh local action cache per run; tools, plugins and images stay shared.
  local store="$work/oyzu-cache-$1"
  rm -rf "$store"
  local env=(OYZU_CACHE_REMOTE="$remote/$2" OYZU_CACHE_WRITE=true OYZU_CACHE_DIR="$store")
  if [ "$auth" = authorization ]; then env+=(OYZU_CACHE_TOKEN="$(key)"); else env+=(OYZU_CACHE_API_KEY="$(key)"); fi
  t0=$(now)
  (cd "$dir" && env "${env[@]}" "$OYZU" build --full --json >"$work/logs/oyzu-$1.json" 2>"$log") || rc=$?
  t1=$(now)
  # Reused vs executed actions, from the build's own manifest.
  local counts
  counts=$(python3 -I - "$dir/dist/manifest.json" <<'PY' || echo "0 0"
import json, sys
try:
    m = json.load(open(sys.argv[1]))
except Exception:
    print("0 0"); sys.exit()
acts = [a for t in m.get("targets", []) for a in t.get("actions", [])] or m.get("actions", [])
reused = sum(1 for a in acts if str(a.get("cache", a.get("status", ""))).lower() in ("hit", "reused", "restored", "remote-hit"))
print(reused, len(acts))
PY
)
  emit oyzu "$phase" "$rev" "$(secs "$t0" "$t1")" "$rc" "${counts% *}" "${counts#* }" "$log"
}

oyzu_all() {
  local inst=${OYZU_BENCH_INSTANCE_OYZU:?set OYZU_BENCH_INSTANCE_OYZU to an empty instance}
  checkout oyzu-fetch
  local t0 t1
  t0=$(now)
  (cd "$work/oyzu-fetch" && "$OYZU" install >"$work/logs/oyzu-fetch.log" 2>&1)
  t1=$(now)
  emit oyzu fetch "$rev" "$(secs "$t0" "$t1")" 0 0 0 "$work/logs/oyzu-fetch.log"
  oyzu_run cold "$inst"
  oyzu_run warm "$inst"
}

echo "commit $rev · $("$BAZEL" --version 2>/dev/null | head -1) · $("$OYZU" --version 2>/dev/null | head -1) · $(nproc) CPUs" >&2
case $tool in
  bazel) bazel_all ;;
  oyzu) oyzu_all ;;
  all) bazel_all; oyzu_all ;;
  *) echo "usage: $0 bazel|oyzu|all" >&2; exit 2 ;;
esac
