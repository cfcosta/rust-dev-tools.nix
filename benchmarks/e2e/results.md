# Native Linux benchmark results

The direct builder had fewer compiler actions on feature changes, but didn't
turn that into a wall-time win over Crane. Cargo was substantially faster
for edits to a binary entry point, especially on just. The release-build
timings characterize RDT revision `486aad4` with the benchmark configuration
in this directory. The test-launch fix does not change the timed build path.

AMD Ryzen 9 7950X3D, x86_64 Linux, eight configured jobs, Rust 1.100.1,
sccache 0.19.0, Nix 2.35.6 (Determinate 3.24.5), and Nixpkgs `213f9cbe`.
Times are elapsed seconds. No-op and edit figures are medians of five and
three samples respectively. First-build and feature figures are single
observations, starting after source and toolchain fetches. Lanes ran
sequentially on the same host, not in randomized order or a reset Nix store.

| Project | Builder | First build | No-op | Entry-point edit | Feature switch | Empty target, warm sccache |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| ripgrep | Cargo | 17.186 | 0.027 | 8.421 | 13.172 | — |
| ripgrep | Cargo+sccache | 15.666 | 0.028 | 8.431 | 11.295 | 9.082 |
| ripgrep | Crane | 23.044 | 0.493 | 12.357 | 23.958 | — |
| ripgrep | RDT | 24.530 | 0.467 | 14.054 | 24.383 | — |
| just | Cargo | 17.318 | 0.059 | 0.390 | 13.447 | — |
| just | Cargo+sccache | 20.119 | 0.054 | 0.384 | 13.294 | 2.302 |
| just | Crane | 24.397 | 0.532 | 13.813 | 20.524 | — |
| just | RDT | 31.025 | 0.555 | 15.707 | 21.616 | — |

All 80 main samples passed the installed or built CLI checks, including the
three source markers and the ripgrep look-ahead that requires PCRE2. Both
corrected sccache replays passed. The first replay attempts had a harness
error: the target directory was cleared, but the edited entry point hadn't
been restored. The output check rejected both samples. They are kept in
`samples.jsonl` and excluded from the timing table.

- **Entry-point edits.** Cargo rebuilt one unit on both projects. RDT rebuilt
  ten compiler units plus one build-script run for ripgrep, and rebuilt both
  the library and the binary for just. The just RDT samples were
  14.236–22.192 s. The whole-workspace source key made an unchanged library
  miss its cache on every edit.
- **Feature switches.** RDT started 11 compiler units for ripgrep and six for
  just, excluding unpack derivations. Crane rebuilt its dependency stage for
  both switches and printed 50 and 100 package-level compile entries. Those
  entries are not directly interchangeable with Rust unit counts. Despite the
  reuse, RDT was within 1.1 s of Crane, and well behind local Cargo, in these
  single measurements.
- **No-op builds.** Neither Nix lane rebuilt anything. The measured Nix
  invocation still takes about half a second, including evaluation and store
  lookup. This is not a benchmark of a pre-evaluated derivation or a pure
  flake's evaluation cache.

The first performance priority is to keep an entry-point edit out of the
cache keys of units that never read it. A safe design needs per-target input
sets that account for assets, proc macros, and build scripts. Falling back to
a full-workspace key is still necessary when those inputs can't be determined.
Keep Cargo for the interactive build loop until that boundary is verified.

## Upstream test comparison

The table gives passed / failed / ignored tests. These are observed outcomes,
not just the number of tests discovered. The test inputs and feature sets
match the base builds. Cargo's temporary legacy-layout flag is only used for
the test controls. [Cargo build-cache changes](https://doc.rust-lang.org/cargo/reference/build-cache.html)

| Project | Cargo 1.100.1 default | Crane 0.23.0 default | Cargo legacy layout | Crane legacy layout | RDT after fix |
| --- | --- | --- | --- | --- | --- |
| ripgrep | 122 / 291 / 0 | 122 / 291 / 0 | 413 / 0 / 0 | 413 / 0 / 0 | 413 / 0 / 0 |
| just | 500 / 893 / 7 | 500 / 893 / 7 | 1,389 / 3 / 7 | 1,366 / 27 / 7 | 1,366 / 27 / 7 |

Both older upstream releases inferred the CLI location from the test
executable's path. Cargo 1.100 changed that path, breaking the assumption in
both Cargo lanes. The direct runner had its own incompatibility, running each
test executable alone from its store output. The fix stages integration tests
in a `deps/` directory with their CLI binaries beside it. A focused regression
failed before the change and passed afterward with both the direct runner and
Nextest. The same fixture passed in Cargo's legacy layout.

RDT matched Crane's legacy-layout test names and outcomes exactly on both
projects. Ripgrep was fully green. On just, both Nix lanes failed the same 27
tests, including recipes with a `/usr/bin/env` shebang unavailable in the
sandbox. Local Cargo with the legacy layout also failed three shell/editor
tests. This is executor parity under the tested Nix environment, not a claim
that just's full test suite is green there. All 33 repository flake checks
passed on x86_64 Linux.

## Per-target source prototype

On the same host, three fresh edits to `just`'s entry point took 19.017,
16.068, and 14.904 seconds with full-workspace inputs. With the explicit
target manifests they took 2.238, 2.288, and 2.279 seconds. The median fell
from **16.068 to 2.279 seconds**. Nix started one Rust compile derivation per
edit instead of two. All three binaries reported the expected edit marker,
and each matched the corresponding baseline binary byte for byte. Five
interleaved no-op samples had medians of
0.498 seconds and 0.494 seconds respectively.

The prototype uses the same Rust release, profile, and job count as the
original build experiment. The scoped cache was seeded with the base
source before timing the edits. The scoped build matched the names and
outcomes of all 1,400 upstream tests in the previous full-workspace run,
including its 27 failures and seven ignored tests. All 34 Linux flake
checks passed. The earlier Cargo edit median was 0.390 seconds.
