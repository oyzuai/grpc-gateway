# Building grpc-gateway on oyzu

This fork adds the least configuration needed to build grpc-gateway with an
oyzu remote cache, two ways, and a script that measures both.

## Stock Bazel (drop-in for a BuildBuddy remote cache)

One line in `.bazelrc`:

```
build:oyzu --remote_cache=grpcs://remote.oyzu.ai
```

and your key, outside the repository, in `~/.bazelrc`:

```
build:oyzu --remote_header=x-buildbuddy-api-key=<key>
```

Then `bazel test //... --config=oyzu`. Nothing else in the Bazel setup changes.
A BuildBuddy user changes only the host.

## oyzu

`build.yaml` names the module's four commands (oyzu finds `go.mod` itself, and
needs one build per `main` package). The cache location and key are user
settings, never project settings:

```sh
export OYZU_CACHE_REMOTE=grpcs://remote.oyzu.ai/<instance> OYZU_CACHE_WRITE=true
oyzu build --full
```

## Measuring

`bench/oyzu-bench.sh bazel|oyzu|all` primes downloads once, then times:

| Phase | What it is |
| --- | --- |
| `local` | Bazel only: fresh output base, no remote cache. The baseline. |
| `cold` | Fresh output base, empty remote instance: the build fills the cache. |
| `warm` | Fresh copy, fresh output base, the instance `cold` filled: a new CI machine. |

It prints one JSON line per run (wall seconds, exit code, remote cache hits,
actions) and appends them to `$OYZU_BENCH_WORK/results.jsonl`. Settings are in
the script's header. Create a new, empty remote instance for each tool and each
repetition, and report every repetition, not the best one.

```sh
OYZU_BENCH_REMOTE=grpcs://<host>:<port> \
OYZU_BENCH_KEY_FILE=$HOME/.oyzu-bench-key \
OYZU_BENCH_INSTANCE_BAZEL=bench-bazel-$(date +%s) \
OYZU_BENCH_INSTANCE_OYZU=bench-oyzu-$(date +%s) \
  bench/oyzu-bench.sh all
```

Hosts that cannot reach `bcr.bazel.build` add
`OYZU_BENCH_BAZEL_FLAGS="--registry=https://raw.githubusercontent.com/bazelbuild/bazel-central-registry/main/ --lockfile_mode=off"`.
