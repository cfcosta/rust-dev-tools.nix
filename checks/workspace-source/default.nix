{ pkgs, self }:
let
  rdt = self.setup pkgs {
    name = "rdt-workspace-source";
    rust = self.version.stable // {
      profile = "minimal";
    };
  };
  src = ./fixture;
  build =
    extra:
    rdt.buildRustPackage (
      {
        inherit src;
        pname = "rdt-workspace-source";
        version = "0.1.0";
        doCheck = false;
      }
      // extra
    );
  package = build { };
  assetLibKey =
    extra:
    let
      units =
        (build ({ cargoPackages = [ "rdt-source-assets" ]; } // extra)).cargoArtifacts.passthru.units;
    in
    (pkgs.lib.findFirst (
      unit: unit.pname == "crate-rdt-source-assets"
    ) (throw "missing asset library") units).drvPath;
  withoutPrivate = builtins.path {
    path = src;
    name = "fixture";
    filter = path: _: builtins.baseNameOf path != "private.txt";
  };

in
assert assetLibKey { } != assetLibKey { src = withoutPrivate; };
assert
  assetLibKey { isolateWorkspaceMembers = true; } == assetLibKey {
    isolateWorkspaceMembers = true;
    src = withoutPrivate;
  };
{
  testWorkspaceSource =
    pkgs.runCommand "test-workspace-source"
      {
        nativeBuildInputs = [
          rdt.rust
          pkgs.stdenv.cc
        ];
      }
      ''
        cp -R ${src} workspace
        chmod -R u+w workspace
        cd workspace
        export CARGO_HOME="$NIX_BUILD_TOP/cargo-home"
        target=${pkgs.stdenv.hostPlatform.rust.rustcTargetSpec}
        cargo build --offline --locked --release --target "$target"
        cargo_output="$(target/$target/release/rdt-source-app)"
        rdt_output="$(${package}/bin/rdt-source-app)"
        test "$cargo_output" = 'shared workspace asset'
        test "$rdt_output" = "$cargo_output"
        touch "$out"
      '';
}
