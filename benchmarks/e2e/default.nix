{
  root,
  workload ? "ripgrep",
  variant ? "base",
  scenario ? "base",
  jobs ? 8,
  legacyTestLayout ? false,
}:
let
  repo = builtins.getFlake (toString ../..);
  pkgs = import repo.inputs.nixpkgs { system = builtins.currentSystem; };
  inherit (pkgs) lib;
  toolchainSelection = repo.version.fromToolchain "stable" "1.100.1" // {
    profile = "minimal";
  };
  rdt = repo.setup pkgs { rust = toolchainSelection; };
  toolchain = rdt.rust.passthru.buildToolchain or rdt.rust;
  source = builtins.path {
    path = builtins.toPath "${root}/sources/${workload}/${variant}";
    name = "rdt-bench-${workload}";
  };
  crane =
    (pkgs.callPackage (builtins.toPath "${root}/crane/default.nix") { }).overrideToolchain
      toolchain;
  target = pkgs.stdenv.hostPlatform.rust.rustcTargetSpec;
  features = lib.optionals (scenario == "feature") [
    (if workload == "ripgrep" then "pcre2" else "clap/string")
  ];
  cargoArgs = lib.escapeShellArgs (
    [
      "--locked"
      "--offline"
      "--target"
      target
      "--package"
      workload
    ]
    ++ lib.optionals (features != [ ]) [
      "--features"
      (lib.concatStringsSep "," features)
    ]
  );
  native = lib.optionals (workload == "ripgrep") [ pkgs.pcre2 ];
  prepCrates = import ../../rust-cache/fetch-crates.nix {
    inherit pkgs lib;
    rustPlatform = rdt.createRustPlatform;
    lockFileContents = builtins.readFile "${source}/Cargo.lock";
  };
  common = {
    pname = "rdt-bench-${workload}";
    version = (builtins.fromTOML (builtins.readFile "${source}/Cargo.toml")).package.version;
    src = source;
    doCheck = false;
  };
  vendor = crane.vendorCargoDeps { src = source; };
  craneArgs = common // {
    cargoVendorDir = vendor;
    cargoExtraArgs = cargoArgs;
    nativeBuildInputs = [ pkgs.pkg-config ];
    buildInputs = native;
    env = {
      CARGO_PROFILE = "rdt-bench";
      CARGO_BUILD_JOBS = toString jobs;
      CARGO_INCREMENTAL = "0";
    }
    // lib.optionalAttrs (workload == "ripgrep" && scenario == "feature") {
      PCRE2_SYS_STATIC = "1";
    };
  };
  craneArtifacts = crane.buildDepsOnly (
    craneArgs
    // {
      # This benchmark builds release binaries, not check-mode artifacts.
      buildPhaseCargoCommand = "cargoWithProfile build ${cargoArgs}";
    }
  );
  direct =
    doCheck: scoped:
    rdt.buildRustPackage (
      common
      // {
        inherit doCheck;
        buildType = "rdt-bench";
        cargoPackages = [ workload ];
        buildFeatures = features;
        buildInputs = native;
        targetSourceFiles = lib.optionalAttrs (scoped && workload == "just") {
          "src/lib.rs" = [
            "CHANGELOG.md"
          ]
          ++ map (file: "src/${file}") (
            builtins.attrNames (
              lib.filterAttrs (file: type: file != "main.rs" && type == "regular") (
                builtins.readDir "${source}/src"
              )
            )
          );
          "src/main.rs" = [ ];
        };
        crateOverrides = lib.optionalAttrs (workload == "ripgrep") {
          pcre2-sys = _: {
            buildInputs = native;
            nativeBuildInputs = [ pkgs.pkg-config ];
            env.PCRE2_SYS_STATIC = "1";
          };
        };
      }
    );
  packaged =
    doCheck:
    crane.buildPackage (
      craneArgs
      // {
        inherit doCheck;
        cargoArtifacts = craneArtifacts;
        env =
          craneArgs.env
          // lib.optionalAttrs (doCheck && legacyTestLayout) {
            __CARGO_TEMPORARY_BUILD_DIR_NEW_LAYOUT_OPT_OUT = "1";
          };
      }
    );
in
{
  devShell = pkgs.mkShell {
    packages = [
      toolchain
      pkgs.sccache
      pkgs.pkg-config
      pkgs.time
    ];
    buildInputs = [ pkgs.pcre2 ];
  };
  prep = pkgs.linkFarm "rdt-bench-inputs-${workload}" (
    map (entry: {
      name = builtins.unsafeDiscardStringContext (builtins.baseNameOf entry.tarball);
      path = entry.tarball;
    }) prepCrates.vendorPlan.registry
    ++ [
      {
        name = "vendor";
        path = vendor;
      }
      {
        name = "toolchain";
        path = toolchain;
      }
    ]
  );
  direct = direct false false;
  directScoped = direct false true;
  crane = packaged false;
  testDirect = direct true false;
  testDirectScoped = direct true true;
  testCrane = packaged true;
}
