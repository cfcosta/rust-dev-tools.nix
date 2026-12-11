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
from 887 ms to 477 ms (seven runs, two warmups), and peak memory from 733 MiB to
203 MiB. Normalized JSON was byte-identical. This measures planner overhead, not
end-to-end Cargo or Nix builds.
