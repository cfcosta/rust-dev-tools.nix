{ pkgs, self }:
let
  rdt = self.setup pkgs {
    name = "rdt-profile-parity";
    rust = self.version.stable // {
      profile = "minimal";
    };
  };
  src = ./fixture;
  build =
    buildType:
    rdt.buildRustPackage {
      inherit src buildType;
      doCheck = false;
    };
  assertionsOff = build "assertions-off";
  overflowOff = build "overflow-off";
in
{
  testProfileParity =
    pkgs.runCommand "test-profile-parity"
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

        compare() {
          local profile="$1" expected="$2" executable="$3"
          cargo build --offline --locked --target "$target" --profile "$profile"
          cargo_output="$(target/$target/$profile/profile-probe)"
          rdt_output="$("$executable")"
          printf '%s\nCargo: %s\nrdt:   %s\n' "$profile" "$cargo_output" "$rdt_output"
          test "$cargo_output" = "$expected"
          test "$rdt_output" = "$cargo_output"
        }

        compare assertions-off 'debug=false overflow=true' ${assertionsOff}/bin/profile-probe
        compare overflow-off 'debug=true overflow=false' ${overflowOff}/bin/profile-probe
        touch "$out"
      '';
}
