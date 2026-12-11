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
  isolateWorkspaceMembers ? false,
  targetSourceFiles ? { },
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

  writePlanFile = path: contents: ''
    mkdir -p "$out/"$(dirname ${lib.escapeShellArg path})
    printf '%s' ${lib.escapeShellArg contents} > "$out/"${lib.escapeShellArg path}
  '';

  graphStubSource = pkgs.runCommand "${sourceName}-graph-stub" { } ''
    mkdir -p "$out"
    ${lib.concatMapStrings (path: ''
      mkdir -p "$out/"$(dirname ${lib.escapeShellArg path})
      printf 'fn main() {}\n' > "$out/"${lib.escapeShellArg path}
    '') plan.stubFiles}
    ${lib.concatStrings (lib.mapAttrsToList writePlanFile plan.configs)}
    ${lib.concatStrings (lib.mapAttrsToList writePlanFile plan.rawManifests)}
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

  # Deduplicated TSV lists for parallel pure-bash vendor assembly inside autoGraphDrv.
  registryVendorRows =
    (lib.foldl'
      (
        acc: entry:
        let
          base = "${entry.name}-${entry.version}";
          dest = if acc.seen ? ${base} then "${base}-${toString acc.idx}" else base;
        in
        {
          idx = acc.idx + 1;
          seen = acc.seen // {
            ${dest} = true;
          };
          rows = acc.rows ++ [ "${dest}\t${entry.checksum}\t${entry.tarball}" ];
        }
      )
      {
        idx = 0;
        seen = { };
        rows = [ ];
      }
      crates.vendorPlan.registry
    ).rows;

  gitVendorRows = lib.imap0 (
    i: g: "${g.name}-${g.version}-git-${toString i}\t${g.dir}"
  ) crates.vendorPlan.git;

  autoGraphDrv =
    pkgs.runCommand "${packageName}-cargo-graph"
      {
        nativeBuildInputs = [ rust ];
        RUSTFLAGS = compileRustflags;
        registryVendorList =
          lib.concatStringsSep "\n" registryVendorRows + lib.optionalString (registryVendorRows != [ ]) "\n";
        gitVendorList =
          lib.concatStringsSep "\n" gitVendorRows + lib.optionalString (gitVendorRows != [ ]) "\n";
        passAsFile = [
          "registryVendorList"
          "gitVendorList"
        ];
      }
      ''
        cp -R ${graphStubSource} "$NIX_BUILD_TOP/src"
        chmod -R u+w "$NIX_BUILD_TOP/src"
        cd "$NIX_BUILD_TOP/src"
        export CARGO_HOME="$NIX_BUILD_TOP/cargo-home"
        vendor_dir="$NIX_BUILD_TOP/vendor"
        mkdir -p "$CARGO_HOME" "$vendor_dir"

        jobs=$(( ''${NIX_BUILD_CORES:-4} * 2 ))
        [ "$jobs" -gt 32 ] && jobs=32
        [ "$jobs" -lt 1 ] && jobs=1
        if [ -s "$registryVendorListPath" ]; then
          export RDT_VENDOR_DIR="$vendor_dir"
          xargs -r -P "$jobs" -n 3 bash -c '
            mkdir -p "$RDT_VENDOR_DIR/$1"
            tar xf "$3" -C "$RDT_VENDOR_DIR/$1" --strip-components=1
            printf "{\"files\":{},\"package\":\"%s\"}" "$2" > "$RDT_VENDOR_DIR/$1/.cargo-checksum.json"
          ' _ < "$registryVendorListPath"
        fi

        cat > "$CARGO_HOME/config.toml" <<EOF
        [source.crates-io]
        replace-with = "vendored-sources"

        [source.vendored-sources]
        directory = "$vendor_dir"
        EOF

        if [ -s "$gitVendorListPath" ]; then
          declare -A seen_git_sources=()
          while IFS=$'\t' read -r dest dir; do
            [ -n "$dest" ] || continue
            ln -s "$dir" "$vendor_dir/$dest"
            if [ -f "$dir/.cargo-config" ]; then
              header="$(grep -m1 '^\[source\.' "$dir/.cargo-config" || true)"
              if [ -n "$header" ] && [ -z "''${seen_git_sources[$header]+x}" ]; then
                seen_git_sources[$header]=1
                printf '\n' >> "$CARGO_HOME/config.toml"
                cat "$dir/.cargo-config" >> "$CARGO_HOME/config.toml"
              fi
            fi
          done < "$gitVendorListPath"
        fi

        cp ${lockFile} Cargo.lock
        mkdir -p "$out"
        printf '%s' "$NIX_BUILD_TOP/src" > "$out/workspace-root.txt"
        export __CARGO_TEST_CHANNEL_OVERRIDE_DO_NOT_USE_THIS=nightly
        ${cargo "metadata"} --locked --offline --format-version 1 ${featureArgs} > "$out/metadata.json"
        ${cargo "build"} ${buildArgs} --unit-graph -Z unstable-options > "$out/build.json"
        ${lib.optionalString doCheck ''
          ${cargo "test"} ${checkArgs} --no-run --unit-graph -Z unstable-options > "$out/test.json"
        ''}
      '';

  directGraph = import ./rust-cache/plan-graph.nix { inherit lib; } {
    metadata = lib.importJSON "${autoGraphDrv}/metadata.json";
    workspaceRoot = builtins.readFile "${autoGraphDrv}/workspace-root.txt";
    buildGraph = lib.importJSON "${autoGraphDrv}/build.json";
    testGraph = if doCheck then lib.importJSON "${autoGraphDrv}/test.json" else null;
  };

  directBuilt = import ./rust-cache/build-graph.nix {
    inherit
      pkgs
      lib
      rust
      target
      src
      graphStubSource
      lockFile
      isolateWorkspaceMembers
      targetSourceFiles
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
    inputsHash = builtins.hashString "sha256" (
      builtins.toJSON {
        buildInputs = map (d: builtins.unsafeDiscardStringContext (d.drvPath or (toString d))) (
          defaults.buildInputs ++ buildInputs
        );
        nativeBuildInputs = map (d: builtins.unsafeDiscardStringContext (d.drvPath or (toString d))) (
          defaults.nativeBuildInputs ++ nativeBuildInputs ++ [ rust ]
        );
      }
    );
    passAsFile = [ "externalCrates" ];
    env = mergedEnv // {
      CARGO_PROFILE = profile;
    };
    buildPhase = ''
      mkdir -p "$out"
      cp "$externalCratesPath" "$out/external-crates.txt"
    '';
    installPhase = "true";
    passthru = {
      layers = directBuilt.externalDrvs;
      units = builtins.attrValues directBuilt.crateDrvs;
    };
  };

  hostSharedExt = pkgs.stdenv.buildPlatform.extensions.sharedLibrary;
  targetSharedExt = pkgs.stdenv.hostPlatform.extensions.sharedLibrary;

  unitFilenames =
    u: drv:
    if !u.is_workspace_member then
      [ ]
    else if u.is_bin then
      [ "${drv}/${u.crate_name}" ]
    else if u.is_proc_macro then
      [ "${drv}/lib${u.crate_name}-${u.svh_seed}${hostSharedExt}" ]
    else
      lib.concatMap (
        ct:
        if ct == "lib" || ct == "rlib" then
          [
            "${drv}/lib${u.crate_name}-${u.svh_seed}.rlib"
            "${drv}/lib${u.crate_name}-${u.svh_seed}.rmeta"
          ]
        else if ct == "cdylib" || ct == "dylib" then
          [ "${drv}/lib${u.crate_name}-${u.svh_seed}${targetSharedExt}" ]
        else if ct == "staticlib" then
          [ "${drv}/lib${u.crate_name}-${u.svh_seed}.a" ]
        else
          [ ]
      ) u.crate_types;

  cargoBuildLogContent = lib.concatMapStrings (
    entry:
    let
      u = entry.unit;
    in
    builtins.toJSON {
      reason = "compiler-artifact";
      package_id = u.pkg_id;
      target = {
        name = u.target_name;
        crate_types = u.crate_types;
      };
      filenames = unitFilenames u entry.drv;
      executable = if u.is_workspace_member && u.is_bin then "${entry.drv}/${u.crate_name}" else null;
      fresh = u.kind != "path";
    }
    + "\n"
  ) directBuilt.allBuildUnits;

  installEntries = lib.concatMap (
    entry:
    let
      u = entry.unit;
      drv = entry.drv;
    in
    if !u.is_workspace_member then
      [ ]
    else
      lib.optional u.is_bin {
        subdir = "bin";
        src = "${drv}/${u.crate_name}";
        dst = u.target_name;
      }
      ++ lib.concatMap (
        ct:
        if ct == "cdylib" || ct == "dylib" then
          [
            {
              subdir = "lib";
              src = "${drv}/lib${u.crate_name}-${u.svh_seed}${targetSharedExt}";
              dst = "lib${u.crate_name}${targetSharedExt}";
            }
          ]
        else if ct == "staticlib" then
          [
            {
              subdir = "lib";
              src = "${drv}/lib${u.crate_name}-${u.svh_seed}.a";
              dst = "lib${u.crate_name}.a";
            }
          ]
        else
          [ ]
      ) u.crate_types
  ) directBuilt.buildRootDrvs;

  installPlanList = lib.concatMapStrings (e: "${e.subdir}\t${e.src}\t${e.dst}\n") installEntries;
  checkResultPaths = directBuilt.testRunDrvs ++ directBuilt.doctestRunDrvs;
in
assert lib.assertMsg (
  builtins.isString buildType && buildType != ""
) "buildRustPackage: buildType must be a nonempty Cargo profile name";
assert lib.assertMsg (
  builtins.isList buildFeatures && builtins.all builtins.isString buildFeatures
) "buildRustPackage: buildFeatures must be a list of feature names";
assert lib.assertMsg (builtins.isAttrs targetSourceFiles)
  "buildRustPackage: targetSourceFiles must be an attribute set";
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
    inherit src;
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
      ];
    inherit cargoBuildLogContent installPlanList;
    rdtCheckResults = lib.concatMapStrings (d: "${d}\n") checkResultPaths;
    passAsFile = [
      "cargoBuildLogContent"
      "installPlanList"
      "rdtCheckResults"
    ];
    configurePhase = ''
      cp ${lockFile} Cargo.lock
      export CARGO_TARGET_DIR="''${CARGO_TARGET_DIR:-$PWD/target}"
      mkdir -p "$CARGO_TARGET_DIR"
    '';
    buildPhase = ''
      runHook preBuild
      export cargoBuildLog="$NIX_BUILD_TOP/cargo-build.json"
      cp "$cargoBuildLogContentPath" "$cargoBuildLog"
      install_dir="$NIX_BUILD_TOP/install-artifacts"
      mkdir -p "$install_dir"
      declare -A seen_dst=()
      while IFS=$'\t' read -r subdir src_file dst_name; do
        [ -n "$subdir" ] || continue
        dst="$install_dir/$subdir/$dst_name"
        if [ -n "''${seen_dst[$dst]+x}" ] && [ "''${seen_dst[$dst]}" != "$src_file" ]; then
          echo "workspace artifacts collide at $dst" >&2
          exit 1
        fi
        seen_dst[$dst]="$src_file"
        mkdir -p "$install_dir/$subdir"
        cp -p "$src_file" "$dst"
      done < "$installPlanListPath"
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
