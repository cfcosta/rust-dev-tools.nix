{ pkgs }:
let
  inherit (pkgs) lib;
  name = "same";
  version = "1.0.0";
  registry = "registry+https://github.com/rust-lang/crates.io-index";
  spec = "git+https://example.test/repo";
  gitA = "${spec}#aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  gitB = "${spec}?branch=other#bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
  sources = [
    registry
    gitA
    gitB
  ];
  lockFileContents = lib.concatMapStrings (source: ''
    [[package]]
    name = "${name}"
    version = "${version}"
    source = "${source}"
    checksum = "fixture"
  '') sources;

  # Stub the network operations, but exercise the real lock parsing, key
  # selection, and hash forwarding used before fetching or unpacking.
  fetch =
    outputHashes:
    import ../../rust-cache/fetch-crates.nix {
      inherit lib lockFileContents outputHashes;
      pkgs = {
        fetchurl = args: args.url;
        runCommand =
          _: _: script:
          script;
      };
      rustPlatform.importCargoLock = args: "/mock/${args.outputHashes."${name}-${version}"}";
    };
  fetched = fetch {
    "${name}-${version} ${gitA}" = "git-a";
    "${name}-${version} ${gitB}" = "git-b";
  };
  ambiguous = fetch { "${name}-${version}" = "wrong-for-one-source"; };

  planFor =
    source:
    let
      id = "${spec}#${name}@${version}";
    in
    import ../../rust-cache/plan-graph.nix { inherit lib; } {
      metadata.packages = [
        {
          inherit id name source;
          manifest_path = "/vendor/${name}/Cargo.toml";
        }
      ];
      workspaceRoot = "/workspace";
      buildGraph = {
        # Model Cargo 1.80's legacy display with a commit suffix. New Cargo
        # uses the ID from metadata, which does not carry the resolved commit.
        units = [
          {
            pkg_id = if source == gitA then "${name} ${version} (${source})" else id;
            mode = "build";
            platform = "x86_64-unknown-linux-gnu";
            target = {
              inherit name;
              kind = [ "lib" ];
              crate_types = [ "lib" ];
              src_path = "/vendor/${name}/src/lib.rs";
            };
          }
        ];
        roots = [ 0 ];
      };
    };
  planA = builtins.head (planFor gitA).units;
  planMoved = builtins.head (planFor "${spec}#cccccccccccccccccccccccccccccccccccccccc").units;
in
assert
  (builtins.head fetched.vendorPlan.registry).tarball
  == "https://static.crates.io/crates/same/1.0.0/download";
assert lib.hasInfix "/mock/git-a/" (builtins.elemAt fetched.vendorPlan.git 0).dir;
assert lib.hasInfix "/mock/git-b/" (builtins.elemAt fetched.vendorPlan.git 1).dir;
assert !(builtins.tryEval (builtins.elemAt ambiguous.vendorPlan.git 0).dir).success;
assert planA.source == gitA;
assert planA.svh_seed != planMoved.svh_seed;
{
  testSourceIdentity = pkgs.runCommand "test-source-identity" { } "touch $out";
}
