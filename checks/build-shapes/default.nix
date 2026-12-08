{ pkgs, self }:
let
  inherit (pkgs) lib;
  nativeTool = pkgs.writeShellScriptBin "rdt-shape-tool" ''
    printf native
  '';
  rdt = self.setup pkgs {
    name = "rdt-build-shapes";
    env.RDT_SHAPE_BUILD_VALUE = "configured";
  };
  source =
    shape: variant:
    builtins.path {
      path = ./fixtures + "/${shape}/${variant}";
      name = "rdt-${shape}-source";
    };
  build =
    shape: variant:
    rdt.buildRustPackage {
      src = source shape variant;
      pname = "rdt-${shape}-shape";
      version = "0.1.0";
      nativeBuildInputs = [
        nativeTool
        pkgs.jq
      ];
      # Cargo's public JSON output establishes reuse without relying on the
      # builder's artifact format or on local crates being compiled in one phase.
      postInstall = ''
        jq -es '
          [.[] | select(.reason == "compiler-artifact" and .target.name == "cfg_if")]
          | length > 0 and all(.fresh)
        ' "$cargoBuildLog" >/dev/null || {
          echo 'The external dependency must remain fresh in the final shape build' >&2
          jq -c 'select(.reason == "compiler-artifact") | {name: .target.name, fresh}' "$cargoBuildLog" >&2
          exit 1
        }
        mkdir -p "$out/share/rdt-build-shapes"
        cp "$cargoBuildLog" "$out/share/rdt-build-shapes/cargo-build.json"
      '';
    };
  checkPair =
    {
      shape,
      binary,
      beforeOutput,
      afterOutput,
    }:
    let
      before = build shape "before";
      after = build shape "after";
    in
    assert lib.assertMsg (
      before.cargoArtifacts.drvPath == after.cargoArtifacts.drvPath
    ) "local ${shape} Rust edits must preserve the external dependency artifact key";
    assert lib.assertMsg (
      before.drvPath != after.drvPath
    ) "local ${shape} Rust edits must change the final package";
    pkgs.runCommand "test-${shape}-build-shape" { } ''
      beforeResult="$(${before}/bin/${binary})"
      afterResult="$(${after}/bin/${binary})"
      printf 'before: %s\nafter: %s\n' "$beforeResult" "$afterResult"
      test "$beforeResult" = ${lib.escapeShellArg beforeOutput}
      test "$afterResult" = ${lib.escapeShellArg afterOutput}
      mkdir -p "$out"
      cp ${before}/share/rdt-build-shapes/cargo-build.json "$out/before.json"
      cp ${after}/share/rdt-build-shapes/cargo-build.json "$out/after.json"
    '';
  checkTool = pkgs.writeShellScriptBin "rdt-check-tool" ''
    printf check
  '';
  # One package built, another tested under nextest with a check-only input,
  # and the final-package hooks.
  selected = rdt.buildRustPackage {
    src = source "workspace" "before";
    pname = "rdt-selected-shape";
    version = "0.1.0";
    nativeBuildInputs = [
      nativeTool
      pkgs.copyDesktopItems
    ];
    env.RDT_EXPECT_NEXTEST = "1";
    cargoPackages = [ "rdt-workspace-app" ];
    checkPackages = [ "rdt-shape-support" ];
    useNextest = true;
    nativeCheckInputs = [ checkTool ];
    desktopItems = [
      (pkgs.makeDesktopItem {
        name = "rdt-selected";
        desktopName = "rdt selected";
        exec = "rdt-workspace-app";
      })
    ];
    preBuild = ''
      mkdir -p "$CARGO_TARGET_DIR"
      echo package > "$CARGO_TARGET_DIR/rdt-hooks"
    '';
    postInstall = ''
      mkdir -p "$out/share"
      cp "$CARGO_TARGET_DIR/rdt-hooks" "$out/share/hooks"
    '';
    disallowedReferences = [ checkTool ];
    postFixup = ''
      echo fixed > "$out/share/fixup"
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      test "$($out/bin/rdt-workspace-app)" = "app-before support-before generated-before macro-before"
      touch "$out/share/install-checked"
    '';
  };
  supportCrate = lib.findFirst (
    u: lib.hasInfix "rust-crate-rdt-shape-support-" u.drvPath && !lib.hasInfix "-test-" u.drvPath
  ) (throw "missing rdt-shape-support crate") selected.cargoArtifacts.passthru.units;
  cfgIfCrate = lib.findFirst (
    u: lib.hasInfix "rust-crate-cfg-if-" u.drvPath
  ) (throw "missing cfg-if crate") selected.cargoArtifacts.passthru.units;
  supportClosure = pkgs.closureInfo { rootPaths = [ supportCrate ]; };
in
{
  testCrateDepReferences = pkgs.runCommand "test-crate-dep-references" { } ''
    test -f ${supportCrate}/nix-support/rdt-deps
    grep -qx ${lib.escapeShellArg "${cfgIfCrate}"} ${supportClosure}/store-paths || {
      echo "upstream crate ${cfgIfCrate} missing from ${supportCrate} closure" >&2
      cat ${supportClosure}/store-paths >&2
      exit 1
    }
    test ! -e ${selected}/nix-support/rdt-deps
    touch "$out"
  '';

  testPackageSelection = pkgs.runCommand "test-package-selection" { } ''
    test "$(ls ${selected}/bin)" = rdt-workspace-app
    test "$(cat ${selected}/share/fixup)" = fixed
    test "$(cat ${selected}/share/hooks)" = "package"
    test -f ${selected}/share/install-checked
    test -f ${selected}/share/applications/rdt-selected.desktop
    touch "$out"
  '';

  testLibraryBinaryShape = checkPair {
    shape = "library";
    binary = "rdt-shape-library";
    beforeOutput = "library-before";
    afterOutput = "library-after";
  };
  testWorkspaceBuildScriptShape = checkPair {
    shape = "workspace";
    binary = "rdt-workspace-app";
    beforeOutput = "app-before support-before generated-before macro-before";
    afterOutput = "app-after support-after generated-after macro-after";
  };
}
