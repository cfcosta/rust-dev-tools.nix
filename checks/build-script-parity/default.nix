{ pkgs, self }:
let
  rdt = self.setup pkgs {
    name = "rdt-build-script-parity";
    rust = self.version.stable // {
      profile = "minimal";
    };
  };
  src = ./fixture;
  package = rdt.buildRustPackage {
    inherit src;
    doCheck = false;
  };
in
{
  testBuildScriptParity =
    pkgs.runCommand "test-build-script-parity"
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
        cargo_output="$(target/$target/release/rdt-generated-input)"
        rdt_output="$(${package}/bin/rdt-generated-input)"
        test "$cargo_output" = 'generated through an absolute path'
        test "$rdt_output" = "$cargo_output"
        touch "$out"
      '';
}
