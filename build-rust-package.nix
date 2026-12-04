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
  cargoPackages ? [ ],
  checkPackages ? cargoPackages,
  doCheck ? true,
  useNextest ? false,
  nativeCheckInputs ? [ ],
  preBuild ? "",
  postInstall ? "",
  postFixup ? "",
  desktopItems ? [ ],
  doInstallCheck ? false,
  installCheckPhase ? null,
  disallowedReferences ? [ ],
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
  crates = import ./rust-cache/fetch-crates.nix {
    inherit
      pkgs
      lib
      rustPlatform
      ;
    inherit (lock) lockFileContents;
    outputHashes = lock.outputHashes or { };
  };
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
  makeSourcePy = builtins.path {
    path = ./rust-cache/make-source.py;
    name = "make-source.py";
  };
  makeVendorPy = builtins.path {
    path = ./rust-cache/make-vendor.py;
    name = "make-vendor.py";
  };
  planGraphPy = builtins.path {
    path = ./rust-cache/plan-graph.py;
    name = "plan-graph.py";
  };
  graphStubSource =
    pkgs.runCommand "${sourceName}-graph-stub"
      {
        planJSON = builtins.toJSON plan;
        passAsFile = [ "planJSON" ];
      }
      ''
        ${python}/bin/python ${makeSourcePy} "$planJSONPath" "$out"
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
  cargo = command: "${rust}/bin/cargo ${command}";

  rustEnv = pkgs.rust.envVars;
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

  explicitRustflags = env ? RUSTFLAGS;
  compileRustflags = if explicitRustflags then env.RUSTFLAGS else "";
  linkRustflags = if explicitRustflags then "" else defaults.linkFlags or "";

  autoGraphDrv =
    pkgs.runCommand "${packageName}-build-graph.json"
      {
        nativeBuildInputs = [
          rust
          pkgs.python3
        ];
        RUSTFLAGS = compileRustflags;
        vendorPlanJSON = builtins.toJSON crates.vendorPlan;
        passAsFile = [ "vendorPlanJSON" ];
      }
      ''
        cp -R ${graphStubSource} "$NIX_BUILD_TOP/src"
        chmod -R u+w "$NIX_BUILD_TOP/src"
        cd "$NIX_BUILD_TOP/src"
        export CARGO_HOME="$NIX_BUILD_TOP/cargo-home"
        mkdir -p "$CARGO_HOME"
        ${pkgs.python3}/bin/python ${makeVendorPy} \
          "$vendorPlanJSONPath" \
          "$NIX_BUILD_TOP/vendor" \
          "$CARGO_HOME/config.toml"
        cp ${lockFile} Cargo.lock
        export __CARGO_TEST_CHANNEL_OVERRIDE_DO_NOT_USE_THIS=nightly
        ${cargo "metadata"} --locked --offline --format-version 1 ${featureArgs} > "$NIX_BUILD_TOP/metadata.json"
        ${cargo "build"} ${buildArgs} --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/build.json"
        testArgs=()
        ${lib.optionalString doCheck ''
          ${cargo "test"} ${checkArgs} --no-run --unit-graph -Z unstable-options > "$NIX_BUILD_TOP/test.json"
          testArgs=(--test-graph "$NIX_BUILD_TOP/test.json")
        ''}
        ${pkgs.python3}/bin/python ${planGraphPy} \
          --metadata "$NIX_BUILD_TOP/metadata.json" \
          --workspace-root "$NIX_BUILD_TOP/src" \
          --build-graph "$NIX_BUILD_TOP/build.json" \
          "''${testArgs[@]}" > "$out"
      '';

  directGraph = lib.importJSON autoGraphDrv;
  directBuilt = import ./rust-cache/build-graph.nix {
    inherit
      pkgs
      lib
      rust
      target
      src
      graphStubSource
      crates
      crateOverrides
      nativeCheckInputs
      preBuild
      doCheck
      useNextest
      ;
    env = generatedEnv;
    packageEnv = mergedEnv;
    rustflags = compileRustflags;
    inherit linkRustflags;
    packageBuildInputs = defaults.buildInputs ++ buildInputs;
    packageNativeBuildInputs = defaults.nativeBuildInputs ++ nativeBuildInputs;
  } directGraph;

  cargoArtifacts = pkgs.stdenvNoCC.mkDerivation {
    name = "${packageName}-dependencies-${packageVersion}";
    dontUnpack = true;
    dontPatch = true;
    dontConfigure = true;
    dontFixup = true;
    dontStrip = true;
    externalCrates = lib.concatMapStrings (d: "${d}\n") directBuilt.externalDrvs;
    lockHash = builtins.hashString "sha256" lock.lockFileContents;
    featuresJson = builtins.toJSON { inherit buildFeatures buildNoDefaultFeatures; };
    passAsFile = [ "externalCrates" ];
    env = mergedEnv // {
      CARGO_PROFILE = profile;
    };
    buildInputs = defaults.buildInputs ++ buildInputs;
    nativeBuildInputs = defaults.nativeBuildInputs ++ nativeBuildInputs ++ [ rust ];
    buildPhase = ''
      mkdir -p "$out"
      cp "$externalCratesPath" "$out/external-crates.txt"
    '';
    installPhase = "true";
    passthru = {
      layers = directBuilt.externalDrvs;
    };
  };

  buildUnitsJson = builtins.toJSON (
    map (entry: {
      pkg_id = entry.unit.pkg_id;
      pkg_name = entry.unit.pkg_name;
      target_name = entry.unit.target_name;
      crate_name = entry.unit.crate_name;
      crate_types = entry.unit.crate_types;
      is_bin = entry.unit.is_bin;
      is_workspace_member = entry.unit.is_workspace_member;
      fresh = entry.unit.kind != "path";
      drv_dir = if entry.unit.is_workspace_member then "${entry.drv}" else null;
    }) directBuilt.allBuildUnits
  );
  installRootsJson = builtins.toJSON (
    map (entry: {
      target_name = entry.unit.target_name;
      crate_name = entry.unit.crate_name;
      crate_types = entry.unit.crate_types;
      svh_seed = entry.unit.svh_seed;
      is_bin = entry.unit.is_bin;
      is_workspace_member = entry.unit.is_workspace_member;
      drv_dir = "${entry.drv}";
    }) directBuilt.buildRootDrvs
  );
  checkResultPaths = directBuilt.testRunDrvs ++ directBuilt.doctestRunDrvs;
in
assert lib.assertMsg (
  builtins.isString buildType && buildType != ""
) "buildRustPackage: buildType must be a nonempty Cargo profile name";
assert lib.assertMsg (
  builtins.isList buildFeatures && builtins.all builtins.isString buildFeatures
) "buildRustPackage: buildFeatures must be a list of feature names";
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
pkgs.stdenv.mkDerivation (
  {
    src = directBuilt.cleanPackageSrc;
    inherit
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
    rdtBuildUnits = buildUnitsJson;
    rdtInstallRoots = installRootsJson;
    rdtCheckResults = lib.concatMapStrings (d: "${d}\n") checkResultPaths;
    passAsFile = [
      "rdtBuildUnits"
      "rdtInstallRoots"
      "rdtCheckResults"
    ];
    configurePhase = ''
      export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$PWD/target}"
      mkdir -p "$CARGO_TARGET_DIR"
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

      def list_artifacts(drv_dir):
          return sorted(str(p) for p in pathlib.Path(drv_dir).iterdir())

      def find_executable(drv_dir, crate_name):
          candidate = pathlib.Path(drv_dir) / crate_name
          if candidate.is_file() and os.access(candidate, os.X_OK):
              return str(candidate)
          for p in sorted(pathlib.Path(drv_dir).iterdir()):
              if p.is_file() and os.access(p, os.X_OK):
                  return str(p)
          return None

      with open(log_path, "w") as log:
          for u in build_units:
              if u["drv_dir"]:
                  filenames = list_artifacts(u["drv_dir"])
                  executable = find_executable(u["drv_dir"], u["crate_name"]) if u["is_bin"] else None
              else:
                  filenames = []
                  executable = None
              record = {
                  "reason": "compiler-artifact",
                  "package_id": u["pkg_id"],
                  "target": {
                      "name": u["target_name"],
                      "crate_types": u["crate_types"],
                  },
                  "filenames": filenames,
                  "executable": executable,
                  "fresh": u["fresh"],
              }
              log.write(json.dumps(record) + "\n")

      seen = {}
      for r in install_roots:
          if not r["is_workspace_member"]:
              continue
          artifacts = list_artifacts(r["drv_dir"])
          files = []
          if r["is_bin"]:
              exe = find_executable(r["drv_dir"], r["crate_name"])
              if exe:
                  files.append(("bin", exe, r["target_name"]))
          if any(k in ("cdylib", "staticlib", "dylib") for k in r["crate_types"]):
              svh = r.get("svh_seed", "")
              for f in artifacts:
                  if not f.endswith((".rlib", ".rmeta", ".d")):
                      p = pathlib.Path(f)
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
      while IFS= read -r _rdt_check; do
        [ -n "$_rdt_check" ] && test -f "$_rdt_check"
      done < "$rdtCheckResultsPath"
    '';
    installPhase = ''
      mkdir -p "$out"
      if [ -d "$NIX_BUILD_TOP/install-artifacts" ] && [ -n "$(ls -A "$NIX_BUILD_TOP/install-artifacts")" ]; then
        cp -R "$NIX_BUILD_TOP/install-artifacts/." "$out/"
      fi
      runHook postInstall
    '';
    passthru = passthru // {
      inherit cargoArtifacts;
      crates = directBuilt.crateDrvs;
      checks = checkResultPaths;
      buildOnly = [
        graphStubSource
        (rust.sysroot or rust)
      ];
    };
  }
  // lib.optionalAttrs (installCheckPhase != null) { inherit installCheckPhase; }
)
