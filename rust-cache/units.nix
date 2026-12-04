# One derivation per planned crate: the crate compiled exactly as the build
# that planned it compiles it. A derivation's inputs are the crate, its
# features, the crates it needs, the toolchain, the flags and profile that
# enter Cargo's unit key, and the native inputs the crate itself declares.
# Builds that plan the same crate the same way share its derivation.
{
  pkgs,
  lib,
  rust,
  target,
  profile,
  rustflags,
  manifestProfile,
  config,
  lockFileContents,
  crateOverrides,
  env,
  unpackParallel,
}:
nodes:
let
  lock = builtins.fromTOML lockFileContents;
  packages = lock.package or [ ];
  key = package: "${package.name} ${package.version}";
  byKey = builtins.listToAttrs (
    map (package: {
      name = key package;
      value = package;
    }) packages
  );
  byName = lib.groupBy (package: package.name) packages;

  # A lockfile dependency is `name`, `name version`, or `name version (source)`.
  resolve =
    ref:
    let
      parts = lib.splitString " " ref;
    in
    if builtins.length parts == 1 then
      key (builtins.head byName.${ref})
    else
      "${builtins.elemAt parts 0} ${builtins.elemAt parts 1}";

  # Every locked package reachable from `roots`, on any platform: Cargo
  # resolves a lockfile across all targets, so the vendored crates must too.
  lockClosure =
    roots:
    builtins.sort (a: b: if a.name != b.name then a.name < b.name else a.version < b.version) (
      map (entry: byKey.${entry.key}) (
        builtins.genericClosure {
          startSet = map (name: { key = name; }) roots;
          operator = entry: map (ref: { key = resolve ref; }) (byKey.${entry.key}.dependencies or [ ]);
        }
      )
    );

  # Unpack each registry crate ONCE per lockfile entry using the exact same
  # derivation shape as Nixpkgs' importCargoLock so unpacked crates are shared
  # with the main package's vendor directory without per-unit vendor derivations.
  registries = {
    "https://github.com/rust-lang/crates.io-index" = "https://static.crates.io/crates";
    "sparse+https://index.crates.io/" = "https://static.crates.io/crates";
  };

  unpackedCrate =
    pkg:
    let
      registryIndexUrl = lib.removePrefix "registry+" pkg.source;
      downloadUrl =
        registries.${registryIndexUrl} or (throw "units.nix: unsupported registry source: ${pkg.source}");
      crateTarball = pkgs.fetchurl {
        name = "crate-${pkg.name}-${pkg.version}.tar.gz";
        url = "${downloadUrl}/${pkg.name}/${pkg.version}/download";
        sha256 = pkg.checksum;
      };
    in
    pkgs.runCommand "${pkg.name}-${pkg.version}"
      {
        strictDeps = true;
        __structuredAttrs = true;
      }
      ''
        mkdir $out
        tar xf "${crateTarball}" -C $out --strip-components=1

        # Cargo is happy with largely empty metadata.
        printf '{"files":{},"package":"${crateTarball.outputHash}"}' > "$out/.cargo-checksum.json"
      '';

  unpackedByKey = builtins.mapAttrs (_: unpackedCrate) byKey;

  drvKey = drv: builtins.unsafeDiscardStringContext (drv.drvPath or (toString drv));

  dedupDrvs =
    drvs:
    builtins.attrValues (
      builtins.listToAttrs (
        map (drv: {
          name = drvKey drv;
          value = drv;
        }) drvs
      )
    );

  # Cargo wants one name per crate version, even across dependency kinds.
  alias =
    node: "u_${builtins.substring 0 16 (builtins.hashString "sha256" "${node.name}@${node.version}")}";

  overrides = pkgs.defaultCrateOverrides // crateOverrides;
  # The native inputs and environment a crate declares, from Nixpkgs'
  # crate overrides or the package's own. Memoized once per node.
  overrideFor =
    node:
    let
      found = overrides.${node.name} or null;
      result =
        if found == null then
          { }
        else
          found {
            crateName = node.name;
            inherit (node) version features;
            dependencies = [ ];
            buildDependencies = [ ];
          };
      field =
        name: fallback:
        let
          attempt = builtins.tryEval (result.${name} or fallback);
        in
        if attempt.success then attempt.value else fallback;
    in
    {
      buildInputs = field "buildInputs" [ ];
      nativeBuildInputs = field "nativeBuildInputs" [ ];
      env = field "env" { };
      preBuild = field "preBuild" "";
    };

  nodeOverrides = map overrideFor nodes;

  closureOf =
    index:
    map (entry: entry.key) (
      builtins.genericClosure {
        startSet = map (dep: { key = dep; }) (builtins.elemAt nodes index).deps;
        operator = entry: map (dep: { key = dep; }) (builtins.elemAt nodes entry.key).deps;
      }
    );

  tomlKey = k: if builtins.match "[A-Za-z0-9_-]+" k != null then k else builtins.toJSON k;

  tomlValue =
    v:
    if builtins.isBool v then
      (if v then "true" else "false")
    else if builtins.isInt v || builtins.isFloat v then
      toString v
    else if builtins.isString v then
      builtins.toJSON v
    else if builtins.isList v then
      "[${lib.concatMapStringsSep ", " tomlValue v}]"
    else if builtins.isAttrs v then
      "{ ${
        lib.concatStringsSep ", " (lib.mapAttrsToList (k: val: "${tomlKey k} = ${tomlValue val}") v)
      } }"
    else
      throw "units.nix: unsupported TOML value in [profile]";

  renderTable =
    path: attrs:
    let
      scalars = lib.filterAttrs (_: v: !(builtins.isAttrs v)) attrs;
      subtables = lib.filterAttrs (_: v: builtins.isAttrs v) attrs;
      header = lib.optionalString (scalars != { } || subtables == { }) (
        "[${lib.concatMapStringsSep "." tomlKey path}]\n"
        + lib.concatStrings (lib.mapAttrsToList (k: v: "${tomlKey k} = ${tomlValue v}\n") scalars)
        + "\n"
      );
    in
    header + lib.concatStrings (lib.mapAttrsToList (k: v: renderTable (path ++ [ k ]) v) subtables);

  # Avoid LLVM optimizations on the throwaway rdt-unit wrapper crate.
  unitProfileToml = renderTable [ "profile" ] (
    lib.recursiveUpdate (if manifestProfile != null then manifestProfile else { }) {
      ${profile}.package.rdt-unit.opt-level = 0;
    }
  );

  renderDep =
    dep:
    "${alias dep} = { package = ${builtins.toJSON dep.name}, version = ${builtins.toJSON "=${dep.version}"}, default-features = false, features = ${tomlValue dep.features} }\n";

  renderUnitToml =
    deps:
    let
      normalDeps = builtins.filter (dep: !dep.host) deps;
      buildDeps = builtins.filter (dep: dep.host) deps;
      hasBuildDeps = buildDeps != [ ];
    in
    ''
      [package]
      name = "rdt-unit"
      version = "0.0.0"
      edition = "2021"
      publish = false
    ''
    + lib.optionalString hasBuildDeps ''
      build = "build.rs"
    ''
    + ''

      [lib]
      path = "src/lib.rs"

      [dependencies]
    ''
    + lib.concatMapStrings renderDep normalDeps
    + lib.optionalString hasBuildDeps (
      "\n[build-dependencies]\n" + lib.concatMapStrings renderDep buildDeps
    )
    + "\n[workspace]\n\n"
    + unitProfileToml;

  renderUnitLock =
    deps: locked:
    let
      rootDeps = builtins.attrNames (
        builtins.listToAttrs (
          map (dep: {
            name = "${dep.name} ${dep.version}";
            value = null;
          }) deps
        )
      );
      root = {
        name = "rdt-unit";
        version = "0.0.0";
        dependencies = rootDeps;
      };
      allPkgs = builtins.sort (
        a: b: if a.name != b.name then a.name < b.name else a.version < b.version
      ) (locked ++ [ root ]);
      renderPkg =
        pkg:
        "[[package]]\n"
        + "name = ${builtins.toJSON pkg.name}\n"
        + "version = ${builtins.toJSON pkg.version}\n"
        + lib.optionalString (pkg ? source) "source = ${builtins.toJSON pkg.source}\n"
        + lib.optionalString (pkg ? checksum) "checksum = ${builtins.toJSON pkg.checksum}\n"
        + lib.optionalString ((pkg.dependencies or [ ]) != [ ]) (
          "dependencies = [\n"
          + lib.concatMapStrings (ref: " ${builtins.toJSON ref},\n") pkg.dependencies
          + "]\n"
        )
        + "\n";
    in
    ''
      # This file is automatically @generated by Cargo.
      # It is not intended for manual editing.
      version = ${toString (lock.version or 3)}

    ''
    + lib.concatMapStrings renderPkg allPkgs;

  build =
    index:
    let
      node = builtins.elemAt nodes index;
      depIndices = closureOf index;
      neededIndices = [ index ] ++ depIndices;
      needed = map (builtins.elemAt nodes) neededIndices;
      locked = lockClosure (map (dep: "${dep.name} ${dep.version}") needed);
      neededOverrides = map (builtins.elemAt nodeOverrides) neededIndices;
      # What this crate and every crate it needs declare: a dependent checks
      # their build scripts again, and links what they found.
      override = {
        buildInputs = dedupDrvs (lib.concatMap (o: o.buildInputs) neededOverrides);
        nativeBuildInputs = dedupDrvs (lib.concatMap (o: o.nativeBuildInputs) neededOverrides);
        env = lib.foldl' (acc: o: acc // o.env) { } neededOverrides;
        preBuild = lib.concatStrings (
          lib.unique (builtins.filter (s: s != "") (map (o: o.preBuild) neededOverrides))
        );
      };
      hasBuildDeps = builtins.any (dep: dep.host) needed;
      layers = map (dep: units.${toString dep}) depIndices;
      vendorCrates = map (pkg: unpackedByKey.${key pkg}) locked;
    in
    pkgs.stdenv.mkDerivation (
      {
        pname = "rust-unit-${node.name}${lib.optionalString node.host "-host"}";
        inherit (node) version;
        dontUnpack = true;
        unitCargoToml = renderUnitToml needed;
        unitCargoLock = renderUnitLock needed locked;
        rdtVendorCrates = lib.concatMapStrings (crate: "${crate}\n") vendorCrates;
        rdtLayers = lib.concatMapStrings (layer: "${layer}\n") layers;
        passAsFile = [
          "unitCargoToml"
          "unitCargoLock"
          "rdtVendorCrates"
          "rdtLayers"
        ]
        ++ lib.optional (config != null) "unitCargoConfig";
        env =
          env
          // override.env
          // {
            RUSTFLAGS = rustflags;
          };
        buildInputs = override.buildInputs;
        nativeBuildInputs = override.nativeBuildInputs ++ [
          rust
          pkgs.pkg-config
          pkgs.zstd
        ];
        configurePhase = ''
          mkdir -p src
          cp "$unitCargoTomlPath" Cargo.toml
          cp "$unitCargoLockPath" Cargo.lock
          : > src/lib.rs
          ${lib.optionalString hasBuildDeps ''printf 'fn main() {}\n' > build.rs''}
          ${lib.optionalString (config != null) ''
            mkdir -p .cargo
            cp "$unitCargoConfigPath" .cargo/config.toml
          ''}

          export CARGO_HOME="''${CARGO_HOME:-$NIX_BUILD_TOP/cargo-home}"
          export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$PWD/target}"
          export CARGO_BUILD_JOBS="''${CARGO_BUILD_JOBS:-$NIX_BUILD_CORES}"
          export CARGO_INCREMENTAL="''${CARGO_INCREMENTAL:-0}"
          export RUST_TEST_THREADS="''${RUST_TEST_THREADS:-$NIX_BUILD_CORES}"
          if [ "$NIX_BUILD_TOP" = /build ]; then
            vendorDir=/build/cargo-vendor-dir
            mkdir -p /build/rdt-pkg-config
            for dir in ''${PKG_CONFIG_PATH//:/ } ''${PKG_CONFIG_PATH_FOR_BUILD//:/ }; do
              for file in "$dir"/*.pc; do
                [ -e "$file" ] && ln -sn "$file" /build/rdt-pkg-config/ 2>/dev/null || true
              done
            done
            export PKG_CONFIG_PATH=/build/rdt-pkg-config PKG_CONFIG_PATH_FOR_BUILD=/build/rdt-pkg-config
          else
            vendorDir="$NIX_BUILD_TOP/cargo-vendor-dir"
          fi
          mkdir -p "$vendorDir" "$CARGO_HOME"
          while IFS= read -r crate; do
            [ -n "$crate" ] || continue
            base="''${crate##*/}"
            ln -sfn "$crate" "$vendorDir/''${base:33}"
          done < "$rdtVendorCratesPath"
          printf '[source.crates-io]\nreplace-with = "vendored-sources"\n\n[source.vendored-sources]\ndirectory = "%s"\n' \
            "$vendorDir" > "$CARGO_HOME/config.toml"
          export RUSTFLAGS="''${RUSTFLAGS:-} --remap-path-prefix=$vendorDir=/cargo-vendor-dir --remap-path-prefix=$(${rust}/bin/rustc --print sysroot)=/rust-toolchain"

          ${unpackParallel "$rdtLayersPath"}
          # Unpacked files carry mtime 1; whatever this build writes is newer.
          touch "$NIX_BUILD_TOP/layers-unpacked"
        '';
        buildPhase = ''
          ${override.preBuild}
          ${rust}/bin/cargo build --offline --target ${lib.escapeShellArg target} --profile ${lib.escapeShellArg profile}
        '';
        installPhase = ''
          mkdir -p "$out"
          # Only this crate: the workspace's own package and Cargo's
          # bookkeeping belong to no unit.
          (cd "$CARGO_TARGET_DIR" && find . ! -type d -newer "$NIX_BUILD_TOP/layers-unpacked" \
            ! -path '*/build/rdt-unit/*' ! -name '*rdt_unit*' ! -name '*rdt-unit*' \
            ! -name .cargo-lock ! -name .cargo-artifact-lock ! -name .rustc_info.json ! -name CACHEDIR.TAG -print0) |
            LC_ALL=C sort -z |
            tar --mtime=@1 --mode=u+w --owner=0 --group=0 --numeric-owner \
              -C "$CARGO_TARGET_DIR" --null -T - -cf - | zstd -1 -T1 -o "$out/target.tar.zst"
        '';
        dontFixup = true;
        passthru = {
          inherit layers;
          nativeInputs = { inherit (override) buildInputs nativeBuildInputs env; };
        };
      }
      // lib.optionalAttrs (config != null) { unitCargoConfig = config; }
    );

  units = builtins.listToAttrs (
    lib.imap0 (index: _: {
      name = toString index;
      value = build index;
    }) nodes
  );
in
builtins.genList (index: units.${toString index}) (builtins.length nodes)
