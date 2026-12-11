# rust-dev-tools.nix

Rust toolchains, development commands, and Nix package builds for Rust projects. The package builder uses Cargo to resolve a locked dependency graph, then runs rustc and rustdoc in individual Nix derivations. Identical dependency units can be reused after application edits and across projects. Nixpkgs is the only flake input, and toolchains come from Rust's official release manifests.

## Build a project

For a Cargo project with a checked-in `Cargo.lock`, add this `flake.nix`:

```nix
{
  inputs = {
    rust-dev-tools.url = "github:cfcosta/rust-dev-tools.nix";
    nixpkgs.follows = "rust-dev-tools/nixpkgs";
  };

  outputs = { nixpkgs, rust-dev-tools, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      rdt = rust-dev-tools.setup pkgs {
        name = "my-app";
        dependencies = [ pkgs.openssl ];
      };
    in
    {
      packages.${system}.default = rdt.buildRustPackage {
        src = ./.;
        cargoLock.lockFile = ./Cargo.lock;
      };
      devShells.${system}.default = pkgs.mkShell {
        packages = rdt.shellInputs;
      };
    };
}
```

Set `system` to your build platform. Remove OpenSSL if your project does not need it. No overlay is needed.

Run the package build:

```sh
nix build
```

The installed Cargo binaries appear in `result/bin`. The setup `name` controls development command names and the default derivation name; it does not rename your Cargo binaries.

Enter the development shell, then run the generated commands:

```sh
nix develop
my-app build
my-app check
my-app fmt
my-app test
```

`check` runs Clippy for tests and benchmarks. `test` runs cargo-nextest. The development commands use the same selected Rust toolchain as the package builder, but run in your working tree rather than the Nix package build.

## Configure the toolchain and build

`setup` defaults to the newest stable release in this repository's manifest index. To select another channel or release, set its `rust` option:

```nix
rdt = rust-dev-tools.setup pkgs {
  name = "my-app";
  rust = rust-dev-tools.version.fromToolchain "stable" "1.85.0";
  dependencies = [ pkgs.openssl ];
  env.OPENSSL_NO_VENDOR = "1";
};
```

The `rust` option takes one of these selections:

| Selection | Toolchain |
|---|---|
| `version.stable`, `version.nightly` | The newest indexed stable release or nightly. |
| `version.fromToolchain "stable" "1.85.0"` | That release. `"1.85"` takes the newest 1.85 patch, `"latest"` the newest release. |
| `version.fromToolchain "nightly" "2025-06-01"` | The nightly or beta of that date, or `"latest"`. |
| `version.fromToolchainFile ./rust-toolchain.toml` | The file's `channel`, `components`, `targets`, and `profile`. A legacy `rust-toolchain` file holding only a channel also works. |
| `version.fromCargoToml ./Cargo.toml` | The newest patch of the package or workspace `rust-version`. |

Every toolchain has `rustc`, `cargo`, and the host's `rust-std`. Unless the profile is `minimal`, it also has `clippy`, `rustfmt`, `rust-analyzer`, and `rust-src` when the release ships them. Add components or targets with `rust = version.fromToolchain "stable" "1.85.0" // { components = [ "llvm-tools" ]; targets = [ "wasm32-unknown-unknown" ]; };`. A requested component the release lacks fails during evaluation.

To build with stable but format with a nightly's unstable rustfmt options, give `rustfmt` a second selection: `rust = version.fromToolchainFile ./rust-toolchain.toml // { rustfmt = version.fromToolchain "nightly" "2026-11-18"; };`. The toolchain then has that nightly's `rustfmt` and `cargo-fmt`, and the rest is the stable release.

For a formatter outside any toolchain, such as one a treefmt configuration installs, `rust-dev-tools.rustfmt pkgs (version.fromToolchain "nightly" "2026-11-18")` has only `rustfmt` and `cargo-fmt`, with the compiler libraries rustfmt links. It leaves out `cargo`, `rust-std`, and the linker, so it closes over about 390 MiB rather than a toolchain's 1.4 GiB.

The index in `rust-toolchain/manifests.json` holds one sha256 per dated release manifest: every stable release from 1.8.0 except 1.14.0, whose manifest has no date, and each beta and nightly from 2025-01-01. Evaluation fetches the selected manifest, and the components are fixed-output fetches of the URLs and hashes it lists. A daily workflow (`.github/workflows/flake.yml`) runs `scripts/update-rust-manifests.sh` and commits new releases. Run it yourself to add releases sooner, or `scripts/update-rust-manifests.sh --since YYYY-MM-DD` to also index older betas and nightlies. See [the toolchain decision](docs/decisions/own-toolchain.md).

Configure features, profile, native tools, and final installation through the package call:

```nix
rdt.buildRustPackage {
  src = ./.;
  buildType = "release";
  buildNoDefaultFeatures = true;
  buildFeatures = [ "tls" ];
  nativeBuildInputs = [ pkgs.protobuf ];
  env.RUST_LOG = "info";
  postInstall = ''
    install -Dm644 assets/my-app.conf $out/share/my-app/my-app.conf
  '';
}
```

Use features and paths that exist in your project. Cargo resolves features and profiles per unit. Package-level inputs and environment apply to local crates. Use `crateOverrides` to configure external crates. `postInstall` runs only for the final package.

## Supported package arguments

This is a supported subset of the Nixpkgs builder interface, not a drop-in replacement for every `rustPlatform.buildRustPackage` option. Unknown arguments fail during evaluation.

| Argument | Meaning |
|---|---|
| `src` | Required Cargo project source. |
| `name` | Final derivation name; defaults to the setup `name`. |
| `pname`, `version` | Optional package identity overrides. The builder reads omitted values from the root manifest. Supply them when the root is a workspace without package identity. |
| `cargoLock` | Omit to discover `src/Cargo.lock`, or set `{ lockFile = ./Cargo.lock; outputHashes = { }; }`. These are the only accepted nested fields. |
| `buildInputs`, `nativeBuildInputs` | Additional inputs for local crates and final packaging. Use `crateOverrides` for external crates. |
| `env` | Local crate and final package environment overrides. Use `crateOverrides` for external crates and `RUSTFLAGS` for target compiler flags. |
| `buildType` | Cargo profile, default `"release"`. `"debug"` maps to Cargo's `"dev"` profile. |
| `buildFeatures`, `buildNoDefaultFeatures` | Feature list and default-feature toggle; defaults are `[ ]` and `false`. |
| `cargoPackages` | Workspace packages to build and install, as `--package` arguments; defaults to `[ ]`, Cargo's default selection. |
| `checkPackages` | Packages whose tests run; defaults to `cargoPackages`. |
| `doCheck` | Compile and run package tests and doctests as per-crate cached derivations; defaults to `true`. |
| `useNextest` | Run the compiled test binaries with `cargo-nextest` instead of direct execution; defaults to `false`. |
| `nativeCheckInputs` | Tools the tests need, in test derivations only. |
| `preBuild` | Commands before `rustc` in workspace crate derivations (such as copying generated assets into the source). |
| `isolateWorkspaceMembers` | Default `false`. Enable for path sources whose workspace members never read sibling-member files at build or test time. Keeps unrelated member edits out of local crate cache keys. |
| `targetSourceFiles` | Optional map from workspace-relative target entry files to their additional workspace-relative source files. Applies to ordinary compilation of local targets. |
| `postInstall` | Additional final-package installation commands. |
| `postFixup` | Final-package commands after fixup, such as `wrapProgram`. |
| `desktopItems` | Desktop entries for `copyDesktopItems`, which must be in `nativeBuildInputs`. |
| `doInstallCheck`, `installCheckPhase` | Checks against the installed package. |
| `disallowedReferences` | Store paths the final package must not reference, such as the toolchain. |
| `crateOverrides` | Native inputs, `env`, and `preBuild` by crate name, in the form of Nixpkgs' `defaultCrateOverrides`. |
| `meta`, `passthru` | Final-package metadata and caller passthru attributes. `passthru.cargoArtifacts` and `passthru.buildOnly` are reserved. |

For Git dependencies, place source hashes in `cargoLock.outputHashes`, keyed by `"crate-name-version"`. If multiple Git sources provide the same name and version, append a space and the full `source` value from `Cargo.lock` to distinguish them. A supplied lockfile replaces the workspace lockfile in graph planning, local builds, and final packaging. Its path context is discarded after reading, so using `"${src}/Cargo.lock"` does not by itself invalidate external crates on source edits.

Package `env` takes precedence over setup `env` for local units. An explicit package `RUSTFLAGS` replaces the generated linker flags. `CARGO_PROFILE` is reserved. Select the profile with `buildType`.

Hash-based vendoring options, raw Cargo flags, custom build phases, patches, and Nextest filters are not supported. Preprocess the source outside the builder or in `preBuild`. For Nixpkgs' Cargo-driven build path, use the lower-level `createRustPlatform` export.

## Cache behavior

Cargo generates the unit graph offline from a lightweight source tree with real manifests and stub target files. Only planning sees the stubs by default. Compilation and tests see the full workspace source so `include_str!`, build scripts, proc macros, and tests can read sibling files. If your workspace never reads another member's files directly, opt in to `isolateWorkspaceMembers` to keep unrelated member edits out of local unit keys. External crate reuse does not require this option.

Use `targetSourceFiles` when you can enumerate an individual compile target's
source inputs. For example, `{ "src/lib.rs" = [ "src/config.rs" "assets/config.toml" ]; "src/main.rs" = [ ]; }`
gives the library its own source key. Each projection includes its entry file,
the root manifest, and the effective lockfile. List all other files the compile
can observe, including member manifests, proc macro inputs, and files whose
existence or directory membership affects compilation. Builds stage the listed
files and their parent directories. Targets without a declaration, build
scripts, test compilation, and builds with pre-build hooks or derivation
sources use the regular source selection.

Nix caches individual rustc units, including external libraries, build scripts, and proc macros. Matching source, features, profiles, toolchains, and inputs can share artifacts across different projects without restoring a Cargo target archive. IDE-only components and linker choices do not invalidate shared pure Rust libraries. The dev-shell commands still run Cargo and use sccache.

`package.cargoArtifacts` exposes the dependency derivations for inspection. The JSON in `$cargoBuildLog` is a synthesized artifact inventory, not evidence of Cargo freshness or whether Nix actually rebuilt a unit. Compare derivation identities and inspect Nix build logs to check reuse.

Nixpkgs' `defaultCrateOverrides` supply native inputs for common `-sys` crates; give others theirs with `crateOverrides`:

```nix
crateOverrides.candle-kernels = _: {
  nativeBuildInputs = [ pkgs.cudaPackages.cuda_nvcc ];
  env.CUDA_PATH = "${pkgs.cudaPackages.cudatoolkit}";
};
```

See [the unit derivations decision](docs/decisions/unit-derivations.md) for the history of this design.

## Supported source layouts

`src` must be a directory with a root `Cargo.toml`. Omit `cargoLock` only when `src/Cargo.lock` exists. The builder supports packages with library and binary targets, virtual workspaces, in-tree path dependencies, procedural macros, local build scripts, explicit target paths, and named Cargo profiles. Supply explicit `pname` and `version` for a virtual workspace.

Local path dependencies must remain inside `src`. The source planner rejects symlinks in the supplied tree.

The source planner skips `.git` and `target` directories, then parses every nested `Cargo.toml`, including unrelated fixtures and excluded workspace members. All retained manifests must be valid and satisfy the same local-package restrictions. Manifests, Cargo configuration, and files used for Cargo target discovery are inputs to the graph planner.

Source planning and lockfile discovery read files during Nix evaluation. Derivation-produced sources or lockfiles therefore require import from derivation (IFD). The current verification covers native x86_64-linux builds. It does not establish Darwin or cross-compilation support.

## Check this repository

Run the flake checks and the focused cache regression:

```sh
nix flake check
bash scripts/verify-cache.sh
```

The flake includes Cargo differential checks for profile settings and workspace assets, plus checks for dependency derivation reuse, native linking, tests, and runtime closures. See [the planner benchmark](benchmarks/README.md) for evaluation performance. These checks do not establish full Cargo compatibility or end-to-end performance leadership.

On hosts that inject incompatible curl flags into Nix fetchers, run these commands with the command-local workaround:

```sh
nix flake check --option impure-env ''
bash scripts/verify-cache.sh --option impure-env ''
```

The workaround is not required by the builder and does not change host configuration.
