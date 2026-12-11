{
  planner ? ../rust-cache/plan-graph.nix,
  count ? 4000,
}:
let
  lib = (builtins.getFlake (toString ../.)).inputs.nixpkgs.lib;
  id = i: "registry+https://github.com/rust-lang/crates.io-index#crate-${toString i}@1.0.0";
  member = i: {
    id = id i;
    name = "crate-${toString i}";
    manifest_path = "/vendor/${toString i}/Cargo.toml";
  };
  dep = i: {
    index = i;
    extern_crate_name = "crate_${toString i}";
  };
  unit = i: {
    pkg_id = id i;
    target = {
      name = (member i).name;
      kind = [ "lib" ];
      crate_types = [ "lib" ];
      src_path = "/vendor/${toString i}/src/lib.rs";
    };
    platform = "x86_64-unknown-linux-gnu";
    mode = "build";
    dependencies =
      if i < 40 then
        [ ]
      else
        map dep [
          (i - 40)
          (i - 39)
          (i - 38)
          (i - 37)
        ];
  };
in
import planner { inherit lib; } {
  metadata.packages = builtins.genList member count;
  workspaceRoot = "/workspace";
  buildGraph = {
    units = builtins.genList unit count;
    roots = builtins.genList (i: count - 2 - i) 40;
  };
}
