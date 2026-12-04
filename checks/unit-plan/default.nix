{ pkgs, self }:
let
  inherit (pkgs) lib;
  rdt = self.setup pkgs { name = "rdt-units"; };
  base = rdt.buildRustPackage {
    src = ../runtime-closure/fixture;
  };
  consumer = rdt.buildRustPackage {
    src = ./consumer;
    postInstall = ''
      mkdir -p "$out/share"
      cp "$cargoBuildLog" "$out/share/cargo-build.json"
    '';
  };
  # Different linker and IDE-component setups must still share compiled rlibs.
  rdtWithMold = self.setup pkgs {
    name = "rdt-units-mold";
    overrides.linux.useMold = true;
  };
  rdtWithIdeComponents = self.setup pkgs {
    name = "rdt-units-ide";
    rust = self.version.stable // {
      profile = "minimal";
      components = [
        "clippy"
        "llvm-tools-preview"
        "rust-analyzer"
        "rust-src"
        "rustfmt"
      ];
    };
  };
  baseWithMold = rdtWithMold.buildRustPackage {
    src = ../runtime-closure/fixture;
  };
  baseIde = rdtWithIdeComponents.buildRustPackage {
    src = ../runtime-closure/fixture;
  };
  units = package: map (unit: unit.drvPath) package.cargoArtifacts.passthru.layers;
  smallvecCrate =
    package: lib.filter (path: lib.hasInfix "rust-crate-smallvec-" path) (units package);
in
assert lib.assertMsg (
  builtins.length base.cargoArtifacts.passthru.layers == 1
) "base compiles smallvec as 1 external crate";
assert lib.assertMsg (
  builtins.length consumer.cargoArtifacts.passthru.layers == 2
) "consumer compiles smallvec and itoa as 2 external crates";
assert lib.assertMsg (
  smallvecCrate base == smallvecCrate consumer && smallvecCrate base != [ ]
) "both packages share the exact same direct-rustc smallvec derivation";
assert lib.assertMsg (
  smallvecCrate base == smallvecCrate baseWithMold
) "linker choice (useMold false vs true) must not bust shared rlib derivations";
assert lib.assertMsg (
  smallvecCrate base == smallvecCrate baseIde
) "IDE components in rust-toolchain.toml must not bust shared rlib derivations";
{
  testCrateSharing = pkgs.runCommand "test-crate-sharing" { } ''
    test "$(${consumer}/bin/rdt-layer-consumer)" = 4
    test ! -e ${consumer.cargoArtifacts}/target.tar.zst
    ${pkgs.jq}/bin/jq -e -s '
      [.[] | select(.reason == "compiler-artifact" and (.package_id | test("smallvec|itoa")))]
      | length == 2 and all(.fresh)
    ' ${consumer}/share/cargo-build.json
    touch "$out"
  '';
}
