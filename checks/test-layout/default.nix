{ pkgs, self }:
let
  rdt = self.setup pkgs { name = "rdt-test-layout"; };
  build =
    useNextest:
    rdt.buildRustPackage {
      src = ./fixture;
      inherit useNextest;
    };
  direct = build false;
  nextest = build true;
in
{
  testIntegrationExecutableLayout = pkgs.runCommand "test-integration-executable-layout" { } ''
    test "$(${direct}/bin/layout-probe)" = layout-ok
    test "$(${nextest}/bin/layout-probe)" = layout-ok
    touch "$out"
  '';
}
