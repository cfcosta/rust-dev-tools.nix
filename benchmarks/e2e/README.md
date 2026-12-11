# End-to-end build benchmark

See [the observed results](results.md) for the timing and correctness comparisons.

This compares Cargo, Cargo with local sccache, Crane's Cargo-driven Nix build,
and the direct-rustc Nix builder. The fixtures are upstream ripgrep 14.1.1,
just 1.40.0, and Crane v0.23.0. `prepare.py` verifies the revision of every
checkout. Use a new destination outside this repository. The harness runs the
workloads as build inputs, so use it on a machine where you would ordinarily
build these upstream projects.

```sh
bench=$(mktemp -d)
python3 benchmarks/e2e/prepare.py "$bench"
for workload in ripgrep just; do
  nix build --impure --no-link --file benchmarks/e2e/default.nix \
    --argstr root "$bench" --argstr workload "$workload" prep
done
nix develop --impure --file benchmarks/e2e/default.nix --argstr root "$bench" devShell \
  -c python3 benchmarks/e2e/run.py "$bench"
nix develop --impure --file benchmarks/e2e/default.nix --argstr root "$bench" devShell \
  -c python3 benchmarks/e2e/check-tests.py "$bench"
```

Run the timing and test commands sequentially. On a host with the incompatible
Nix fetcher environment described in the project README, add
`--option impure-env ''` to preparation. The runs leave the isolated Cargo
and compiler caches, input sources, and `logs/` under the destination. The Nix
store is shared. A second run on the same store may reuse package outputs, so
inspect the cold-run compilation counts before treating it as cold. `--resume`
continues a run from its recorded cases, not from an empty cache.

All lanes use the locked Nixpkgs C toolchain, Rust 1.100.1, the Linux GNU target,
and eight configured jobs. The common profile sets opt-level through release
inheritance, disables LTO and incremental compilation, and uses one codegen
unit. The fixtures remove distribution/documentation symlinks for all lanes
because the direct builder rejects them. They add a CLI marker for verifying
which source revision ran. The ripgrep feature build compiles and links the bundled PCRE2 10.43 in every lane. Crane uses `buildDepsOnly` with a build-only dependency phase,
then `buildPackage`, with no extra check-mode compilation. RDT and Crane both
include Nix evaluation, sandbox setup, and installation in their times.

The initial sample starts with fetched sources and no Cargo target directory.
Then the harness records five no-op runs, three edits to the root binary source,
and one feature switch. The switches are `pcre2` for ripgrep and `clap/string`
for just. Cargo+sccache also replays the base variant into an empty target
directory with its warmed compiler cache. The compiler cache directory is
private to the benchmark and shared between the two workloads. Every time is
paired with an untimed runtime check for version, edit marker, and CLI output.
The ripgrep feature build also runs an expression requiring PCRE2. The separate
test run compares the multiset of upstream test names and outcomes with Cargo.

These upstream releases look for their CLI relative to the test executable.
Cargo 1.100 changed its intermediate artifact layout, so the default test run
also records those upstream failures. To repeat the compatibility control, add
`--legacy-layout` to the `check-tests.py` command. It enables Cargo's temporary
opt-out in the Cargo and Crane test lanes only. A failing or missing test still
makes the test harness exit nonzero.

`results.jsonl` records elapsed time, status, and actual compiler activity.
Cargo counts fresh and non-fresh compiler artifacts. A non-fresh artifact on the
sccache lane can still be a compiler-cache hit. Direct builds count Nix
derivations actually started. Crane's counts come from Cargo's “Compiling”
lines and include every dependency phase. The counts are lane-specific rather
than directly interchangeable. Process RSS is recorded for the local Cargo
command tree only. Nix and sccache can execute work in separate daemons, so these
are not whole-system memory comparisons.

To try per-target source inputs on `just`, build `directScoped` with
`--argstr workload just` using the same Nix expression. Build the base variant
once to seed its scoped library cache, then time fresh variants such as
`--argstr variant edit1`. Use `direct` as the full-workspace control.
