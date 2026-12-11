{ pkgs, self }:
let
  inherit (pkgs) lib;
  rdt = self.setup pkgs {
    name = "rdt-target-source";
    rust = self.version.stable // {
      profile = "minimal";
    };
  };
  variant =
    file: pattern: replacement:
    # Realize fixture variants for evaluation just as an imported source path
    # would be realized. The builder sees a store path, as in the benchmark.
    toString (
      pkgs.runCommand "target-source-fixture" { } ''
        cp -R ${./fixture} "$out"
        chmod -R u+w "$out"
        substituteInPlace "$out/"${lib.escapeShellArg file} \
          --replace-fail ${lib.escapeShellArg pattern} ${lib.escapeShellArg replacement}
      ''
    );
  build =
    src:
    rdt.buildRustPackage {
      inherit src;
      doCheck = false;
      targetSourceFiles = {
        "src/lib.rs" = [ "asset.txt" ];
        "src/main.rs" = [ ];
      };
    };
  base = build ./fixture;
  binEdit = build (variant "src/main.rs" "bin {}" "new-bin {}");
  libEdit = build (variant "src/lib.rs" "lib {}" "new-lib {}");
  assetEdit = build (variant "asset.txt" "asset" "new-asset");
  key =
    pname: package:
    (lib.findFirst (unit: unit.pname == pname) (throw "missing ${pname}") (
      package.cargoArtifacts.passthru.units
    )).drvPath;
  libKey = key "crate-target-source-probe";
  binKey = key "crate-target-source-probe-bin-target-source-probe";
in
assert libKey base == libKey binEdit;
assert binKey base != binKey binEdit;
assert libKey base != libKey libEdit && binKey base != binKey libEdit;
assert libKey base != libKey assetEdit && binKey base != binKey assetEdit;
{
  testTargetSourceFiles = pkgs.runCommand "test-target-source-files" { } ''
    test "$(${base}/bin/target-source-probe)" = 'bin lib asset'
    test "$(${binEdit}/bin/target-source-probe)" = 'new-bin lib asset'
    test "$(${libEdit}/bin/target-source-probe)" = 'bin new-lib asset'
    test "$(${assetEdit}/bin/target-source-probe)" = 'bin lib new-asset'
    touch "$out"
  '';
}
