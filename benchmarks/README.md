# Planner benchmark

This fixture measures Nix unit-graph normalization and serialization without
fetching crates or compiling Rust. It has 4,000 units with overlapping dependency
cones and one unreachable unit. Run it from the repository root with the locked
Nixpkgs input available.

```sh
nix eval --impure --json --expr '(import ./benchmarks/plan-graph.nix) {}' > /tmp/rdt-plan.json
hyperfine --warmup 2 --runs 7 "nix eval --impure --json --expr '(import ./benchmarks/plan-graph.nix) {}'"
```

For a paired comparison, save the baseline planner outside the checkout and pass
its absolute path as `planner`. Compare the JSON byte for byte with `cmp` before
comparing timings. An example baseline expression is
`(import ./benchmarks/plan-graph.nix) { planner = /tmp/rdt-plan-before.nix; }`.

On the development Linux host, the single-visit planner reduced mean wall time
from 909 ms to 492 ms (seven runs, two warmups), and peak memory from 734 MiB to
202 MiB. Normalized JSON was byte-identical. This measures planner overhead, not
end-to-end Cargo or Nix builds.

## End-to-end comparisons

See the [pinned ripgrep and just benchmark](e2e/README.md) for the runnable
comparison with Cargo, Cargo+sccache, and Crane.

The planner fixture is not a substitute for measuring real builds. Hold the
Rust toolchain, profile, target, feature selection, linker, and available cores
constant. Compare Cargo with and without sccache and compare against a
Cargo-driven Nix build separately. That separates interactive builds from
packaged builds, which include sandbox, evaluation, and installation costs.

Measure a clean build with sources present but no artifacts, a no-op build, an
application-only edit, and a dependency or feature change. Use both a
proc-macro-heavy workspace and a workspace with native build scripts. For each
scenario, compare executable output and which tests ran, then record wall
time, peak memory, and which units actually compiled. Don't infer cache hits
from the `fresh` field of the synthesized artifact inventory.
