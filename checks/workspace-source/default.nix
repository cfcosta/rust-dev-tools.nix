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
  afterMacroEdit = pkgs.runCommand "workspace-source-macro-edit" { } ''
    cp -R ${src} "$out"
    chmod -R u+w "$out"
    printf '%s\n' macro-after > "$out/assets/macro.txt"
  '';
  editedPackage = build { src = afterMacroEdit; };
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
        export CARGO_HOME="$NIX_BUILD_TOP/cargo-home"
        target=${pkgs.stdenv.hostPlatform.rust.rustcTargetSpec}

        compare() (
          src="$1"
          binary="$2"
          marker="$3"
          cp -R "$src" "$marker"
          chmod -R u+w "$marker"
          cd "$marker"
          cargo build --offline --locked --release --target "$target"
          cargo_output="$(target/$target/release/rdt-source-app)"
          test "$cargo_output" = "$(printf 'shared workspace asset\n%s' "$marker")"
          test "$("$binary")" = "$cargo_output"
        )

        compare ${src} ${package}/bin/rdt-source-app macro-before
        compare ${afterMacroEdit} ${editedPackage}/bin/rdt-source-app macro-after
        touch "$out"
      '';
}
