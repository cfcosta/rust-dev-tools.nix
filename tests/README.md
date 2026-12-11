# Package-builder cache regression checks

Run the checks through the public `setup` API:

```sh
scripts/verify-cache.sh
```

The script accepts extra Nix options. For example, use `--option impure-env ''` when a host injects incompatible fetcher environment variables. The script does not change host configuration.

`default.nix` returns four flake checks when imported with `{ pkgs, self }`:

- `testLocalLifecycle` exercises a workspace with path libraries, a proc macro, custom target paths, a custom profile, and a build script reading a changed non-Rust input. The custom profile enables debug assertions that the installed executable requires. The check requires the caller's linker and target-directory overrides to take precedence, installs a shared library, and checks automatic and explicit lockfile discovery. Changing only the build-script input keeps the dependency artifact derivation unchanged while changing the executable output from `before 42` to `after 42`.
- `testCacheReuse` builds two applications differing only in their existing Rust source. Their dependency-artifact derivation is identical, their final derivations differ, and their installed binaries print different results. The check also compares the actual `cfg-if` derivation paths.
- `testCacheInvalidation` checks that features, profile, Rust flags, native inputs, configured toolchain, and lockfile inputs change the dependency-artifact derivation. These variants are evaluated, not all compiled.
- `testBuilderArguments` checks evaluation rejection for invalid supported-field values. The script additionally checks unknown top-level arguments in separate Nix processes, because Nix function-argument errors cannot be caught by `builtins.tryEval`.

A compiler wrapper requires configured and caller environment variables, environment precedence, configured dependencies, caller build inputs, and caller native tools when compiling local crates. The installation hook verifies and saves the synthesized artifact inventory. Its `fresh` fields are not observations of cache hits.

The tiny registry dependency is intentional. This isolates external dependency reuse from legitimate recompilation of edited local crates. The fixtures have identical manifests and lockfiles and the same stable source name.

These are behavior checks, not timing benchmarks. They run native builds for the selected package set and do not prove cross-compilation support.
