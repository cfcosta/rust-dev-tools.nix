{
  pkgs,
  rust,
  rustPlatform ? pkgs.makeRustPlatform {
    cargo = rust;
    rustc = rust;
  },
  defaults,
}:
{
  src,
  name ? defaults.name,
  pname ? null,
  version ? null,
  cargoLock ? null,
  buildInputs ? [ ],
  nativeBuildInputs ? [ ],
  env ? { },
  buildType ? "release",
  buildFeatures ? [ ],
  buildNoDefaultFeatures ? false,
  checkType ? buildType,
  checkFeatures ? buildFeatures,
  checkNoDefaultFeatures ? buildNoDefaultFeatures,
  cargoPackages ? [ ],
  checkPackages ? cargoPackages,
  doCheck ? true,
  useNextest ? false,
  nativeCheckInputs ? [ ],
  preBuildDependencies ? "",
  preBuild ? "",
  postInstall ? "",
  postFixup ? "",
  desktopItems ? [ ],
  doInstallCheck ? false,
  installCheckPhase ? null,
  disallowedReferences ? [ ],
  dependencyLayers ? [ ],
  unitPlan ? "auto",
  crateOverrides ? { },
  meta ? { },
  passthru ? { },
}:
let
  inherit (pkgs) lib;
  mergedEnv = defaults.env // env;
  profile = if buildType == "debug" then "dev" else buildType;
  readContents = file: builtins.unsafeDiscardStringContext (builtins.readFile file);
  lockArgs =
    {
      lockFile,
      outputHashes ? { },
    }:
    {
      lockFileContents = readContents lockFile;
      inherit outputHashes;
    };
  lock =
    if cargoLock == null then
      {
        lockFileContents = readContents (toString src + "/Cargo.lock");
      }
    else
      lockArgs cargoLock;
  vendor = rustPlatform.importCargoLock lock;
  lockFile = pkgs.writeText "Cargo.lock" lock.lockFileContents;
  plan = import ./rust-cache/source-plan.nix { inherit lib; } src;
  sourceName = builtins.unsafeDiscardStringContext (
    let
      base = builtins.baseNameOf (toString src);
      match = builtins.match "[a-z0-9]{32}-(.*)" base;
    in
    if match == null then base else builtins.head match
  );
  python = pkgs.python3.withPackages (ps: [ ps.toml ]);
  dummySource =
    pkgs.runCommand sourceName
      {
        planJSON = builtins.toJSON plan;
        passAsFile = [ "planJSON" ];
      }
      ''
        ${python}/bin/python ${./rust-cache/make-source.py} "$planJSONPath" "$out"
        cp ${lockFile} "$out/Cargo.lock"
      '';
  # Planner stub tree that preserves real package `build` scripts (no fake
  # `.rdt-cache-dependency/build.rs`), so Cargo's `--unit-graph` reflects the
  # exact build-script units of workspace crates for direct-rustc compilation.
  graphStubSource =
    pkgs.runCommand "${sourceName}-graph-stub"
      {
        planJSON = builtins.toJSON plan;
        passAsFile = [ "planJSON" ];
      }
      ''
        ${python}/bin/python ${./rust-cache/make-source.py} --preserve-build-scripts "$planJSONPath" "$out"
        cp ${lockFile} "$out/Cargo.lock"
      '';
  rootPackage = plan.manifests."Cargo.toml".package or { };
  packageName =
    if pname != null then
      pname
    else
      rootPackage.name or (throw "buildRustPackage: supply pname for a virtual workspace");
  inheritedVersion = plan.manifests."Cargo.toml".workspace.package.version or null;
  manifestVersion = rootPackage.version or null;
  packageVersion =
    if version != null then
      version
    else if builtins.isAttrs manifestVersion && manifestVersion.workspace or false then
      inheritedVersion
    else if manifestVersion != null then
      manifestVersion
    else
      throw "buildRustPackage: supply version for a virtual workspace";
  target = pkgs.stdenv.hostPlatform.rust.rustcTargetSpec;
  profileDir = if profile == "dev" then "debug" else profile;
  featureArgs = lib.escapeShellArgs (
    lib.optional buildNoDefaultFeatures "--no-default-features"
    ++ lib.optionals (buildFeatures != [ ]) [
      "--features"
      (lib.concatStringsSep "," buildFeatures)
    ]
  );
  cargoArgs = "--locked --offline --target ${lib.escapeShellArg target} --profile ${lib.escapeShellArg profile} ${featureArgs}";
  packageArgs =
    packages:
    lib.escapeShellArgs (
      lib.concatMap (p: [
        "--package"
        p
      ]) packages
    );
  buildArgs = "${cargoArgs} ${packageArgs cargoPackages}";
  checkArgs = "${cargoArgs} ${packageArgs checkPackages}";
  # nextest names Cargo's profile --cargo-profile; --profile is its own.
  nextestArgs = "--locked --offline --target ${lib.escapeShellArg target} --cargo-profile ${lib.escapeShellArg profile} ${featureArgs} ${packageArgs checkPackages}";
  cargo = command: "${rust}/bin/cargo ${command}";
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
  # Compiled dependencies from other builds, each layer's own layers first.
  # Cargo keys a unit by its inputs and not by workspace, so a unit another
  # build left behind is fresh here when this build needs the same one.
  # plannedUnits is already a closed, file-disjoint DAG; only manual
  # dependencyLayers need transitive expansion and sequential unpacking.
  plannedDrvSet = builtins.listToAttrs (
    map (unit: {
      name = drvKey unit;
      value = true;
    }) plannedUnits
  );
  expandedDepLayers =
    if dependencyLayers == [ ] then
      [ ]
    else
      lib.unique (
        builtins.filter (layer: !(plannedDrvSet ? ${drvKey layer})) (
          lib.concatMap (layer: layer.passthru.layers ++ [ layer ]) dependencyLayers
        )
      );
  layers = plannedUnits ++ expandedDepLayers;
  unpackParallel = listVar: ''
    mkdir -p "$CARGO_TARGET_DIR" \
      "$CARGO_TARGET_DIR"/{debug,${lib.escapeShellArg profileDir}}/{deps,build,.fingerprint} \
      "$CARGO_TARGET_DIR"/${lib.escapeShellArg target}/{debug,${lib.escapeShellArg profileDir}}/{deps,build,.fingerprint}
    if [ -s "${listVar}" ]; then
      _rdt_count="$(wc -l < "${listVar}")"
      _rdt_jobs="''${NIX_BUILD_CORES:-1}"
      [ "$_rdt_jobs" -lt 1 ] && _rdt_jobs=1
      if [ "$_rdt_jobs" -eq 1 ] || [ "$_rdt_count" -le 1 ]; then
        while IFS= read -r _rdt_layer; do
          [ -n "$_rdt_layer" ] && zstd -dc "$_rdt_layer/target.tar.zst" | tar -xf - -C "$CARGO_TARGET_DIR"
        done < "${listVar}"
      else
        _rdt_batch=$(( (_rdt_count + _rdt_jobs - 1) / _rdt_jobs ))
        xargs -P "$_rdt_jobs" -n "$_rdt_batch" bash -euo pipefail -c '
          dest="$1"; shift
          for layer in "$@"; do
            zstd -dc "$layer/target.tar.zst" | tar -xf - -C "$dest"
          done
        ' _ "$CARGO_TARGET_DIR" < "${listVar}"
      fi
    fi
  '';
  unpackSequential = listVar: ''
    if [ -s "${listVar}" ]; then
      while IFS= read -r _rdt_layer; do
        [ -n "$_rdt_layer" ] && zstd -dc "$_rdt_layer/target.tar.zst" | tar -xf - -C "$CARGO_TARGET_DIR"
      done < "${listVar}"
    fi
  '';
  # Cargo's environment for a build whose crates are vendored in `vendor`.
  configure = vendor: ''
    export CARGO_HOME="''${CARGO_HOME:-$NIX_BUILD_TOP/cargo-home}"
    export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$PWD/target}"
    export CARGO_BUILD_JOBS="''${CARGO_BUILD_JOBS:-$NIX_BUILD_CORES}"
    export CARGO_INCREMENTAL="''${CARGO_INCREMENTAL:-0}"
    export RUST_TEST_THREADS="''${RUST_TEST_THREADS:-$NIX_BUILD_CORES}"
    # Cargo's unit keys include RUSTFLAGS and its freshness checks the
    # source path, so the vendored crates sit at one path in every build:
    # a unit compiled for another package is then the same unit here. The
    # Linux sandbox always builds in /build; elsewhere the build directory
    # varies, and the store path at least stays the same in both stages.
    if [ "$NIX_BUILD_TOP" = /build ]; then
      vendorDir=/build/cargo-vendor-dir
      ln -sfn ${vendor} "$vendorDir"
      # Build scripts that use pkg-config record PKG_CONFIG_PATH, which each
      # derivation's inputs set differently. One directory of the inputs'
      # .pc files keeps the recorded value, so the script stays fresh.
      mkdir -p /build/rdt-pkg-config
      for dir in ''${PKG_CONFIG_PATH//:/ } ''${PKG_CONFIG_PATH_FOR_BUILD//:/ }; do
        for file in "$dir"/*.pc; do
          [ -e "$file" ] && ln -sn "$file" /build/rdt-pkg-config/ 2>/dev/null || true
        done
      done
      export PKG_CONFIG_PATH=/build/rdt-pkg-config PKG_CONFIG_PATH_FOR_BUILD=/build/rdt-pkg-config
    else
      vendorDir=${vendor}
    fi
    # Panic locations name source files. Remapping the vendored crates and
    # the toolchain's rust-src keeps both out of the package's closure.
    export RUSTFLAGS="''${RUSTFLAGS:-} --remap-path-prefix=$vendorDir=/cargo-vendor-dir --remap-path-prefix=$(${rust}/bin/rustc --print sysroot)=/rust-toolchain"
    mkdir -p "$CARGO_HOME"
    sed "s#directory = \"cargo-vendor-dir\"#directory = \"$vendorDir\"#" \
      ${vendor}/.cargo/config.toml > "$CARGO_HOME/config.toml"
  '';

  # A committed plan of the registry crates this build compiles, which then
  # come ready-made from one derivation each (rust-cache/units.nix). The key
  # names the selection, `inputs` the manifests and lockfile it was made from.
  unitSelection = {
    packages = cargoPackages;
    inherit
      checkPackages
      target
      profile
      doCheck
      ;
    features = buildFeatures;
    noDefaultFeatures = buildNoDefaultFeatures;
  };
  unitKey = builtins.hashString "sha256" (builtins.toJSON unitSelection);
  unitInputs = builtins.hashString "sha256" (
    builtins.toJSON {
      inherit (plan) manifests configs;
      inherit (lock) lockFileContents;
    }
  );
  useDirectRustc = unitPlan == "auto" && dependencyLayers == [ ];
  explicitRustflags = env ? RUSTFLAGS;
  compileRustflags =
    if explicitRustflags then env.RUSTFLAGS else defaults.compileFlags or (mergedEnv.RUSTFLAGS or "");
  linkRustflags = if explicitRustflags then "" else defaults.linkFlags or "";

  autoGraphDrv =
    pkgs.runCommand "${packageName}-build-graph.json"
      {
        nativeBuildInputs = [
          rust
          pkgs.python3
        ];
        RUSTFLAGS = compileRustflags;
      }
      ''
        cp -R ${graphStubSource} "$NIX_BUILD_TOP/src"
        chmod -R u+w "$NIX_BUILD_TOP/src"
        cd "$NIX_BUILD_TOP/src"
        ${configure vendor}
        cp ${lockFile} Cargo.lock
        export __CARGO_TEST_CHANNEL_OVERRIDE_DO_NOT_USE_THIS=nightly
        ${cargo "metadata"} --locked --offline --format-version 1 ${featureArgs} > "$NIX_BUILD_TOP/metadata.json"
        ${cargo "build"} ${buildArgs} --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/build.json"
        testArgs=()
        ${lib.optionalString doCheck ''
          ${cargo "test"} ${checkArgs} --no-run --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/test.json"
          testArgs=(--test-graph "$NIX_BUILD_TOP/test.json")
        ''}
        ${pkgs.python3}/bin/python ${./rust-cache/plan-graph.py} \
          --metadata "$NIX_BUILD_TOP/metadata.json" \
          --workspace-root "$NIX_BUILD_TOP/src" \
          --build-graph "$NIX_BUILD_TOP/build.json" \
          "''${testArgs[@]}" > "$out"
      '';

  directGraph = if useDirectRustc then lib.importJSON autoGraphDrv else null;
  directBuilt =
    if useDirectRustc then
      import ./rust-cache/build-graph.nix {
        inherit
          pkgs
          lib
          rust
          target
          src
          graphStubSource
          vendor
          crateOverrides
          preBuild
          ;
        inherit (lock) lockFileContents;
        env = generatedEnv;
        packageEnv = mergedEnv;
        rustflags = compileRustflags;
        inherit linkRustflags;
        packageBuildInputs = defaults.buildInputs ++ buildInputs;
        packageNativeBuildInputs = defaults.nativeBuildInputs ++ nativeBuildInputs;
      } directGraph
    else
      null;

  directCargoArtifacts =
    if useDirectRustc then
      pkgs.stdenvNoCC.mkDerivation {
        name = "${packageName}-dependencies-${packageVersion}";
        dontUnpack = true;
        dontPatch = true;
        dontConfigure = true;
        dontFixup = true;
        dontStrip = true;
        externalCrates = lib.concatMapStrings (d: "${d}\n") directBuilt.externalDrvs;
        lockHash = builtins.hashString "sha256" lock.lockFileContents;
        passAsFile = [ "externalCrates" ];
        env = mergedEnv // {
          CARGO_PROFILE = profile;
        };
        buildInputs = defaults.buildInputs ++ buildInputs;
        nativeBuildInputs = defaults.nativeBuildInputs ++ nativeBuildInputs ++ [ rust ];
        buildPhase = ''
          mkdir -p "$out"
          cp "$externalCratesPath" "$out/external-crates.txt"
          ${lib.optionalString (preBuildDependencies != "") ''
            export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$NIX_BUILD_TOP/target}"
            mkdir -p "$CARGO_TARGET_DIR"
            ${preBuildDependencies}
            if [ -d "$CARGO_TARGET_DIR" ]; then
              cp -R "$CARGO_TARGET_DIR" "$out/pre-build-target"
            fi
          ''}
        '';
        installPhase = "true";
        passthru = {
          layers = directBuilt.externalDrvs;
        };
      }
    else
      null;

  autoPlanDrv =
    pkgs.runCommand "${packageName}-unit-plan.json"
      {
        nativeBuildInputs = [
          rust
          pkgs.python3
        ];
        RUSTFLAGS = mergedEnv.RUSTFLAGS or "";
      }
      ''
        cp -R ${dummySource} "$NIX_BUILD_TOP/src"
        chmod -R u+w "$NIX_BUILD_TOP/src"
        cd "$NIX_BUILD_TOP/src"
        ${configure vendor}
        cp ${lockFile} Cargo.lock
        export __CARGO_TEST_CHANNEL_OVERRIDE_DO_NOT_USE_THIS=nightly
        ${cargo "build"} ${buildArgs} --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/build.json"
        graphs=("$NIX_BUILD_TOP/build.json")
        ${lib.optionalString doCheck ''
          ${cargo "test"} ${checkArgs} --no-run --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/test.json"
          graphs+=("$NIX_BUILD_TOP/test.json")
        ''}
        ${pkgs.python3}/bin/python ${./rust-cache/plan-units.py} "''${graphs[@]}" > "$out"
      '';
  plannedNodes =
    if useDirectRustc then
      [ ]
    else if unitPlan == "auto" then
      lib.importJSON autoPlanDrv
    else if unitPlan != null && builtins.pathExists unitPlan then
      let
        entry = (lib.importJSON unitPlan).plans.${unitKey} or null;
      in
      if entry != null && entry.inputs == unitInputs then
        entry.nodes
      else
        builtins.trace
          "rdt: ${packageName} has no current unit plan, so its dependencies build in one derivation; run `nix run github:cfcosta/rust-dev-tools.nix#plan` to write one"
          [ ]
    else if unitPlan != null then
      builtins.trace
        "rdt: ${packageName} has no current unit plan, so its dependencies build in one derivation; run `nix run github:cfcosta/rust-dev-tools.nix#plan` to write one"
        [ ]
    else
      [ ];
  plannedUnits =
    if plannedNodes != [ ] then
      import ./rust-cache/units.nix {
        inherit
          pkgs
          lib
          rust
          target
          profile
          crateOverrides
          unpackParallel
          ;
        inherit (lock) lockFileContents;
        env = generatedEnv;
        rustflags = mergedEnv.RUSTFLAGS or "";
        manifestProfile = plan.manifests."Cargo.toml".profile or null;
        config = plan.configs.".cargo/config.toml" or plan.configs.".cargo/config" or null;
      } plannedNodes
    else
      [ ];

  rustEnv = pkgs.rust.envVars;
  # Nixpkgs links Rust through each platform's C compiler.
  compilerEnv = platform: cc: cxx: {
    "CC_${platform.rust.cargoEnvVarTarget}" = cc;
    "CXX_${platform.rust.cargoEnvVarTarget}" = cxx;
    "CARGO_TARGET_${platform.rust.cargoEnvVarTarget}_LINKER" = cc;
  };
  generatedEnv =
    compilerEnv pkgs.stdenv.buildPlatform rustEnv.ccForBuild rustEnv.cxxForBuild
    // compilerEnv pkgs.stdenv.hostPlatform rustEnv.ccForHost rustEnv.cxxForHost
    // {
      RUSTC = "${rust}/bin/rustc";
      RUSTDOC = "${rust}/bin/rustdoc";
      HOST_CC = rustEnv.ccForBuild;
      HOST_CXX = rustEnv.cxxForBuild;
    };

  # No real source enters this record: both derivations have the same compiler
  # configuration, while dummySource owns the dependency-relevant source key.
  shared = {
    pname = packageName;
    version = packageVersion;
    env =
      generatedEnv
      # The environment the planned crates' build scripts recorded, so they
      # stay fresh here.
      // lib.foldl' (env: unit: env // unit.passthru.nativeInputs.env) { } plannedUnits
      // mergedEnv
      // {
        CARGO_PROFILE = profile;
      };
    buildInputs =
      defaults.buildInputs
      ++ buildInputs
      ++ dedupDrvs (lib.concatMap (unit: unit.passthru.nativeInputs.buildInputs) plannedUnits)
      ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [ pkgs.libiconv ];
    nativeBuildInputs =
      defaults.nativeBuildInputs
      ++ nativeBuildInputs
      ++ dedupDrvs (lib.concatMap (unit: unit.passthru.nativeInputs.nativeBuildInputs) plannedUnits)
      ++ [
        rust
        pkgs.python3
        pkgs.zstd
      ];
    configurePhase = configure vendor + ''
      # Source overrides are copied into both stages before Cargo sees them.
      cp ${lockFile} Cargo.lock
    '';
    dontFixup = true;
  };
  unitLayersText = lib.concatMapStrings (layer: "${layer}\n") plannedUnits;
  depSeqLayersText = lib.concatMapStrings (layer: "${layer}\n") expandedDepLayers;
  finalSeqLayersText = lib.concatMapStrings (layer: "${layer}\n") (
    expandedDepLayers ++ [ cargoArtifacts ]
  );
  cargoArtifacts = pkgs.stdenv.mkDerivation (
    shared
    // {
      name = "${packageName}-dependencies-${packageVersion}";
      src = dummySource;
      preBuild = preBuildDependencies;
      rdtUnitLayers = unitLayersText;
      rdtSeqLayers = depSeqLayersText;
      passAsFile = [
        "rdtUnitLayers"
        "rdtSeqLayers"
      ];
      configurePhase = shared.configurePhase + ''
        ${unpackParallel "$rdtUnitLayersPath"}
        ${unpackSequential "$rdtSeqLayersPath"}
        # Unpacked files carry mtime 1; whatever this build writes is newer.
        touch "$NIX_BUILD_TOP/layers-unpacked"
      '';
      buildPhase = ''
        runHook preBuild
        ${cargo "build"} ${buildArgs}
        ${lib.optionalString doCheck "${cargo "test"} ${checkArgs} --no-run"}
      '';
      installPhase = ''
        mkdir -p "$out"
        # Only what the layers lack: the final stage unpacks them first.
        (cd "$CARGO_TARGET_DIR" && find . ! -type d -newer "$NIX_BUILD_TOP/layers-unpacked" -print0) |
          LC_ALL=C sort -z |
          tar --mtime=@1 --mode=u+w --owner=0 --group=0 --numeric-owner \
            -C "$CARGO_TARGET_DIR" --null -T - -cf - | zstd -1 -T"$NIX_BUILD_CORES" -o "$out/target.tar.zst"
      '';
      passthru = { inherit layers; };
    }
  );
  directRustcPackage =
    if useDirectRustc then
      let
        buildUnitsJson = builtins.toJSON (
          map (entry: {
            pkg_id = entry.unit.pkg_id;
            pkg_name = entry.unit.pkg_name;
            target_name = entry.unit.target_name;
            crate_name = entry.unit.crate_name;
            crate_types = entry.unit.crate_types;
            is_workspace_member = entry.unit.is_workspace_member;
            fresh = entry.unit.kind != "path";
            meta_path = "${entry.drv}/unit-meta.json";
          }) (builtins.filter (e: e != null) directBuilt.allBuildUnits)
        );
        installRootsJson = builtins.toJSON (
          map (entry: {
            target_name = entry.unit.target_name;
            crate_types = entry.unit.crate_types;
            is_bin = entry.unit.is_bin;
            is_workspace_member = entry.unit.is_workspace_member;
            meta_path = "${entry.drv}/unit-meta.json";
          }) directBuilt.buildRootDrvs
        );
        testRootsJson = builtins.toJSON (
          map (entry: {
            pkg_name = entry.unit.pkg_name;
            target_name = entry.unit.target_name;
            rel_dir = entry.unit.rel_dir;
            meta_path = "${entry.drv}/unit-meta.json";
          }) directBuilt.testRootDrvs
        );
      in
      pkgs.stdenv.mkDerivation (
        {
          inherit
            src
            name
            doCheck
            preBuild
            postInstall
            postFixup
            desktopItems
            doInstallCheck
            disallowedReferences
            meta
            ;
          pname = packageName;
          version = packageVersion;
          dontFixup = false;
          env =
            generatedEnv
            // mergedEnv
            // {
              CARGO_PROFILE = profile;
            };
          buildInputs =
            defaults.buildInputs
            ++ buildInputs
            ++ lib.optionals pkgs.stdenv.hostPlatform.isDarwin [ pkgs.libiconv ];
          nativeBuildInputs =
            defaults.nativeBuildInputs
            ++ nativeBuildInputs
            ++ [
              rust
              pkgs.python3
            ];
          nativeCheckInputs = nativeCheckInputs ++ lib.optionals useNextest [ pkgs.cargo-nextest ];
          rdtBuildUnits = buildUnitsJson;
          rdtInstallRoots = installRootsJson;
          rdtTestRoots = testRootsJson;
          passAsFile = [
            "rdtBuildUnits"
            "rdtInstallRoots"
            "rdtTestRoots"
          ];
          configurePhase = ''
            export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$PWD/target}"
            mkdir -p "$CARGO_TARGET_DIR"
            if [ -d "${directCargoArtifacts}/pre-build-target" ]; then
              cp -R "${directCargoArtifacts}/pre-build-target/." "$CARGO_TARGET_DIR/"
              chmod -R u+w "$CARGO_TARGET_DIR"
            fi
          '';
          buildPhase = ''
            runHook preBuild
            export cargoBuildLog="$NIX_BUILD_TOP/cargo-build.json"
            ${pkgs.python3}/bin/python - "$rdtBuildUnitsPath" "$rdtInstallRootsPath" "$cargoBuildLog" "$NIX_BUILD_TOP/install-artifacts" <<'PY'
            import json, os, pathlib, shutil, sys

            build_units = json.load(open(sys.argv[1]))
            install_roots = json.load(open(sys.argv[2]))
            log_path = sys.argv[3]
            out_dir = pathlib.Path(sys.argv[4])
            out_dir.mkdir(parents=True, exist_ok=True)

            with open(log_path, "w") as log:
                for u in build_units:
                    meta = json.load(open(u["meta_path"]))
                    record = {
                        "reason": "compiler-artifact",
                        "package_id": u["pkg_id"],
                        "target": {
                            "name": u["target_name"],
                            "crate_types": u["crate_types"],
                        },
                        "filenames": meta.get("artifacts", []),
                        "executable": meta.get("executable"),
                        "fresh": u["fresh"],
                    }
                    log.write(json.dumps(record) + "\n")

            seen = {}
            for r in install_roots:
                if not r["is_workspace_member"]:
                    continue
                meta = json.load(open(r["meta_path"]))
                files = []
                if r["is_bin"] and meta.get("executable"):
                    files.append(("bin", meta["executable"], r["target_name"]))
                if any(k in ("cdylib", "staticlib", "dylib") for k in r["crate_types"]):
                    for f in meta.get("artifacts", []):
                        if not f.endswith((".rlib", ".rmeta", ".d")):
                            # Strip -<svh> suffix from shared/static library names
                            p = pathlib.Path(f)
                            svh = meta.get("svh_seed", "")
                            clean_name = p.name.replace(f"-{svh}", "") if svh else p.name
                            files.append(("lib", f, clean_name))
                for subdir, src_file, dst_name in files:
                    dst = out_dir / subdir / dst_name
                    if dst in seen and seen[dst] != src_file:
                        raise ValueError(f"workspace artifacts collide at {dst}")
                    seen[dst] = src_file
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(src_file, dst)
            PY
          '';
          checkPhase = ''
            export RUST_TEST_THREADS="''${RUST_TEST_THREADS:-$NIX_BUILD_CORES}"
            ${lib.optionalString useNextest ''
              export NEXTEST=1
              export NEXTEST_RUN_ID="rdt-direct"
            ''}
            ${pkgs.python3}/bin/python - "$rdtTestRootsPath" "$PWD" <<'PY'
            import json, os, pathlib, subprocess, sys

            tests = json.load(open(sys.argv[1]))
            ws_root = pathlib.Path(sys.argv[2]).resolve()
            for t in tests:
                meta = json.load(open(t["meta_path"]))
                exe = meta.get("executable")
                if not exe:
                    continue
                manifest_dir = ws_root / t["rel_dir"] if t["rel_dir"] else ws_root
                env = os.environ.copy()
                env["CARGO_MANIFEST_DIR"] = str(manifest_dir)
                env["CARGO_PKG_NAME"] = t["pkg_name"]
                print(f"Running test {t['pkg_name']} ({t['target_name']}): {exe}", flush=True)
                subprocess.run([exe], cwd=str(manifest_dir), env=env, check=True)
            PY
          '';
          installPhase = ''
            mkdir -p "$out"
            if [ -d "$NIX_BUILD_TOP/install-artifacts" ] && [ -n "$(ls -A "$NIX_BUILD_TOP/install-artifacts")" ]; then
              cp -R "$NIX_BUILD_TOP/install-artifacts/." "$out/"
            fi
            runHook postInstall
          '';
          passthru = passthru // {
            cargoArtifacts = directCargoArtifacts;
            crates = directBuilt.rlibDrvs;
            unitPlan = unitSelection // {
              key = unitKey;
              inputs = unitInputs;
              toolchain = rust;
              units = builtins.length directBuilt.externalDrvs;
            };
            buildOnly = [
              vendor
              (rust.sysroot or rust)
            ];
          };
        }
        // lib.optionalAttrs (installCheckPhase != null) { inherit installCheckPhase; }
      )
    else
      null;
in
assert lib.assertMsg (
  builtins.isString buildType && buildType != ""
) "buildRustPackage: buildType must be a nonempty Cargo profile name";
assert lib.assertMsg (
  builtins.isList buildFeatures && builtins.all builtins.isString buildFeatures
) "buildRustPackage: buildFeatures must be a list of feature names";
assert lib.assertMsg
  (
    checkType == buildType
    && checkFeatures == buildFeatures
    && checkNoDefaultFeatures == buildNoDefaultFeatures
  )
  "buildRustPackage: checkType, checkFeatures, and checkNoDefaultFeatures must match the build settings so compiled dependencies can be shared";
assert lib.assertMsg (
  !(mergedEnv ? CARGO_PROFILE)
) "buildRustPackage: env.CARGO_PROFILE is reserved; select the shared profile with buildType";
assert lib.assertMsg (
  !(passthru ? cargoArtifacts || passthru ? buildOnly)
) "buildRustPackage: passthru.cargoArtifacts and passthru.buildOnly are reserved for the builder";
assert lib.assertMsg (builtins.all builtins.isString (
  cargoPackages ++ checkPackages
)) "buildRustPackage: cargoPackages and checkPackages must be lists of Cargo package names";
assert lib.assertMsg (builtins.isString packageName && builtins.isString packageVersion)
  "buildRustPackage: pname and version must be strings (supply overrides for inherited workspace identity)";
assert lib.assertMsg (
  unitPlan == null || unitPlan == "auto" || builtins.isPath unitPlan || builtins.isString unitPlan
) "buildRustPackage: unitPlan must be null, \"auto\", or a path to a unit plan JSON file";
if useDirectRustc then
  directRustcPackage
else
  pkgs.stdenv.mkDerivation (
    shared
    // {
      inherit
        src
        name
        doCheck
        preBuild
        postInstall
        postFixup
        desktopItems
        doInstallCheck
        disallowedReferences
        meta
        ;
      dontFixup = false;
      rdtUnitLayers = unitLayersText;
      rdtSeqLayers = finalSeqLayersText;
      passAsFile = [
        "rdtUnitLayers"
        "rdtSeqLayers"
      ];
      configurePhase = shared.configurePhase + ''
        ${unpackParallel "$rdtUnitLayersPath"}
        ${unpackSequential "$rdtSeqLayersPath"}
        ${cargo "metadata"} --locked --offline --no-deps --format-version 1 ${featureArgs} > "$NIX_BUILD_TOP/workspace.json"
      '';
      buildPhase = ''
        runHook preBuild
        export cargoBuildLog="$NIX_BUILD_TOP/cargo-build.json"
        ${cargo "build"} ${buildArgs} --message-format json-render-diagnostics > "$cargoBuildLog"
        ${pkgs.python3}/bin/python ${./rust-cache/install.py} \
          "$NIX_BUILD_TOP/workspace.json" "$cargoBuildLog" "$NIX_BUILD_TOP/install-artifacts"
      '';
      checkPhase =
        if useNextest then
          ''
            ${cargo "nextest run"} ${nextestArgs}
          ''
        else
          ''
            ${cargo "test"} ${checkArgs}
          '';
      nativeCheckInputs = nativeCheckInputs ++ lib.optionals useNextest [ pkgs.cargo-nextest ];
      installPhase = ''
        mkdir -p "$out"
        cp -R "$NIX_BUILD_TOP/install-artifacts/." "$out/"
        runHook postInstall
      '';
      passthru = passthru // {
        inherit cargoArtifacts;
        # What `nix run github:cfcosta/rust-dev-tools.nix#plan` plans.
        unitPlan = unitSelection // {
          key = unitKey;
          inputs = unitInputs;
          toolchain = rust;
          units = builtins.length plannedUnits;
        };
        # The build-time paths the remapping keeps out of the closure.
        buildOnly = [
          vendor
          (rust.sysroot or rust)
        ];
      };
    }
    // lib.optionalAttrs (installCheckPhase != null) { inherit installCheckPhase; }
  )
