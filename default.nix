{
  pkgs,
  utils,
  options,
}:

let
  inherit (builtins) readFile hasAttr fromTOML;
  inherit (pkgs.lib)
    concatStringsSep
    optionals
    makeLibraryPath
    mapAttrsToList
    escapeShellArg
    ;
  inherit (options.overrides) darwin linux;
  inherit (pkgs.stdenv) mkDerivation;

  # Rust setup
  rust = import ./rust-toolchain { inherit pkgs; } options.rust;
  buildRust = rust.passthru.buildToolchain or rust;

  createRustPlatform = pkgs.makeRustPlatform {
    cargo = buildRust;
    rustc = buildRust;
  };

  # Environment and flags
  flagsFromCargoConfig =
    if options.cargoConfig == null then
      [ ]
    else
      let
        toml = fromTOML (readFile options.cargoConfig);
      in
      if hasAttr "build" toml && hasAttr "rustflags" toml.build then toml.build.rustflags else [ ];

  systemFlags = {
    inherit (options.overrides) darwin linux;
    "x86_64-darwin" = optionals darwin.useLLD [ "-C link-arg=-fuse-ld=lld" ];
    "aarch64-darwin" = systemFlags."x86_64-darwin";
    "x86_64-linux" = optionals linux.useMold [ "-C link-arg=-fuse-ld=mold" ];
    "aarch64-linux" = systemFlags."x86_64-linux";
  };

  useSccache = options.overrides.useSccache or true;
  linkFlags = concatStringsSep " " systemFlags.${pkgs.stdenv.hostPlatform.system};
  compileFlags = concatStringsSep " " flagsFromCargoConfig;

  env = {
    RUSTFLAGS = concatStringsSep " " (
      (systemFlags.${pkgs.stdenv.hostPlatform.system}) ++ flagsFromCargoConfig
    );
    LD_LIBRARY_PATH = makeLibraryPath (options.dependencies ++ [ pkgs.stdenv.cc.cc.lib ]);
  };

  devEnv =
    env
    // pkgs.lib.optionalAttrs useSccache {
      RUSTC_WRAPPER = "${pkgs.sccache}/bin/sccache";
    };

  # System-specific dependencies. Nixpkgs' Darwin stdenv carries the
  # Apple SDK and its frameworks.
  systemSpecificDependencies = {
    "aarch64-darwin" = optionals darwin.useLLD [ pkgs.lld ];
    "x86_64-darwin" = systemSpecificDependencies."aarch64-darwin";
    "x86_64-linux" = optionals linux.useMold [ pkgs.mold ];
    "aarch64-linux" = systemSpecificDependencies."x86_64-linux";
  };

  # Build functions
  buildRustPackage = import ./build-rust-package.nix {
    inherit pkgs;
    rust = buildRust;
    rustPlatform = createRustPlatform;
    defaults = {
      name = options.name;
      env = env // options.env;
      inherit compileFlags linkFlags;
      buildInputs = options.dependencies;
      nativeBuildInputs = [
        pkgs.pkg-config
      ]
      ++ systemSpecificDependencies.${pkgs.stdenv.hostPlatform.system};
    };
  };

  # Cargo commands and extensions
  cargoCommands = {
    bench = "${rust}/bin/cargo bench";
    build = "${rust}/bin/cargo build";
    check = "${rust}/bin/cargo clippy --tests --benches";
    doc = "${rust}/bin/cargo doc";
    fmt = "${rust}/bin/cargo fmt";
  };

  bin = name: "${pkgs."${name}"}/bin/${name}";

  cargoExtensions = {
    audit = "${bin "cargo-audit"} audit";
    deny = "${bin "cargo-deny"} deny";
    expand = "${bin "cargo-expand"} expand";
    outdated = "${bin "cargo-outdated"} outdated";
    semver = "${bin "cargo-semver-checks"} semver-checks";
    test = "${bin "cargo-nextest"} nextest run";
    mutants = "${bin "cargo-mutants"} mutants";
  };

  allCommands = cargoCommands // cargoExtensions;

  installCommandScripts = concatStringsSep "\n" (
    mapAttrsToList (
      name: cmd:
      let
        baseScript = ''
          #!${pkgs.runtimeShell}
          set -o errexit
          set -o nounset
          set -o pipefail
          export PATH=${escapeShellArg "${rust}/bin"}:"$PATH"
          export CARGO=${escapeShellArg "${rust}/bin/cargo"}
          export RUSTC=${escapeShellArg "${rust}/bin/rustc"}
          export RUSTFLAGS=${escapeShellArg env.RUSTFLAGS}
          ${pkgs.lib.optionalString useSccache ''export RUSTC_WRAPPER="''${RUSTC_WRAPPER:-${pkgs.sccache}/bin/sccache}"''}
          exec ${cmd} "$@"
        '';
        watchScript = ''
          #!${pkgs.runtimeShell}
          set -o errexit
          set -o nounset
          set -o pipefail
          export PATH=${escapeShellArg "${pkgs.cargo-watch}/bin"}:"$PATH"
          exec ${pkgs.cargo-watch}/bin/cargo-watch -x "${options.name}-${name} $*"
        '';
      in
      ''
        printf '%s' ${escapeShellArg baseScript} > "$out/bin/${options.name}-${name}"
        chmod +x "$out/bin/${options.name}-${name}"
        printf '%s' ${escapeShellArg watchScript} > "$out/bin/${options.name}-watch-${name}"
        chmod +x "$out/bin/${options.name}-watch-${name}"
      ''
    ) allCommands
  );

  watchMainScript = ''
    #!${pkgs.runtimeShell}
    exec ${pkgs.cargo-watch}/bin/cargo-watch watch -s "${options.name}-check $@"
  '';

  # Shell completion
  proxyCompletion = ''
        _${options.name}_complete() {
    local cur prev opts cmds

          COMPREPLY=()
          cur="$\{COMP_WORDS[COMP_CWORD]\}"
          prev="$\{COMP_WORDS[COMP_CWORD-1]\}"
          cmds="$(compgen -c | grep ^${options.name}- | sed 's/${options.name}-//')"

          if [ $COMP_CWORD -eq 1 ]; then
            COMPREPLY=( $(compgen -W "$cmds" -- $cur) )
          elif [ $COMP_CWORD -gt 1 ]; then
            cmd="$\{COMP_WORDS[1]\}"
            opts="$(${options.name}-$cmd --help 2>&1 | grep -oE '^\s*-[a-zA-Z0-9-]+' | tr '\n' ' ')"
            COMPREPLY=( $(compgen -W "$opts" -- $cur) )
    fi

    return 0

        }
        complete -F _${options.name}_complete ${options.name}
  '';

  # All development command wrappers and shell completion in one derivation.
  rdtCommands = mkDerivation {
    name = "${options.name}-commands-1.0.0";
    version = "1.0.0";
    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    nativeBuildInputs = [ pkgs.installShellFiles ];
    installPhase = ''
      mkdir -p "$out/bin"
      install -Dm755 ${./scripts/proxy.sh} "$out/bin/${options.name}"
      installShellCompletion --name ${options.name} --bash <(echo "${proxyCompletion}")

      printf '%s' ${escapeShellArg watchMainScript} > "$out/bin/${options.name}-watch"
      chmod +x "$out/bin/${options.name}-watch"

      ${installCommandScripts}
    '';
  };

  # Shell inputs
  shellInputs = [
    rdtCommands
    rust
    pkgs.pkg-config
    pkgs.cargo-watch
  ]
  ++ optionals useSccache [ pkgs.sccache ]
  ++ systemSpecificDependencies.${pkgs.stdenv.hostPlatform.system}
  ++ options.dependencies;

in
{
  inherit
    utils
    shellInputs
    createRustPlatform
    buildRustPackage
    rust
    ;
  devShell = pkgs.mkShell (utils.deepMerge devEnv { buildInputs = shellInputs; });
}
