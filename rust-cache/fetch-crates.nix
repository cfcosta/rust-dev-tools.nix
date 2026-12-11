# Shared external crate fetcher for `Cargo.lock`.
#
# Fetches crates.io / sparse-index crates as pure `pkgs.fetchurl` tarballs and
# isolates each git crate behind a 1-package `importCargoLock` (resolving
# `outputHashes` by git commit SHA so multi-crate git workspaces share one hash).
#
# Used by both `build-rust-package.nix` (to assemble a lightweight vendor dir
# in a single parallel pass inside `autoGraphDrv`, avoiding ~400 separate
# `importCargoLock` unpack derivations on `Cargo.lock` bumps) and
# `rust-cache/build-graph.nix` (for per-crate compilation).
{
  pkgs,
  lib,
  rustPlatform,
  lockFileContents,
  outputHashes ? { },
}:
let
  lock = builtins.fromTOML lockFileContents;
  packages = lock.package or [ ];
  keyFor =
    name: version: source:
    builtins.toJSON [
      name
      version
      source
    ];
  key = package: keyFor package.name package.version (package.source or null);
  byKey = builtins.listToAttrs (
    map (package: {
      name = key package;
      value = package;
    }) packages
  );

  registries = {
    "https://github.com/rust-lang/crates.io-index" = "https://static.crates.io/crates";
    "sparse+https://index.crates.io/" = "https://static.crates.io/crates";
  };

  isRegistryPkg =
    pkg: pkg ? source && (lib.hasPrefix "registry+" pkg.source || lib.hasPrefix "sparse+" pkg.source);
  isGitPkg = pkg: pkg ? source && lib.hasPrefix "git+" pkg.source;

  registryCrateTarball =
    pkg:
    let
      registryIndexUrl = lib.removePrefix "registry+" pkg.source;
      downloadUrl =
        registries.${registryIndexUrl}
          or (throw "fetch-crates.nix: unsupported registry source: ${pkg.source}");
    in
    pkgs.fetchurl {
      name = "crate-source-${pkg.name}-${pkg.version}.tar.gz";
      url = "${downloadUrl}/${pkg.name}/${pkg.version}/download";
      sha256 = pkg.checksum;
    };

  unpackedRegistryCrate =
    pkg:
    let
      crateTarball = registryCrateTarball pkg;
    in
    pkgs.runCommand "crate-source-${pkg.name}-${pkg.version}"
      {
        strictDeps = true;
        __structuredAttrs = true;
      }
      ''
        mkdir $out
        tar xf "${crateTarball}" -C $out --strip-components=1
      '';

  # Extract the commit SHA after `#` from a Cargo.lock `git+...#<sha>` source.
  gitRevOf =
    source:
    let
      parts = builtins.match ''git\+[^#]+#(.+)'' source;
    in
    if parts == null then null else builtins.head parts;

  # Mirror nixpkgs `importCargoLock`: one `outputHashes."name-version"` entry
  # applies to every crate fetched from the same git commit SHA (e.g. a
  # multi-crate git workspace like `libghostty-vt` + `libghostty-vt-sys`).
  gitPackages = builtins.filter isGitPkg packages;
  gitHashKey = pkg: "${pkg.name}-${pkg.version}";
  qualifiedGitHashKey = pkg: "${gitHashKey pkg} ${pkg.source}";
  gitPackagesByHashKey = builtins.groupBy gitHashKey gitPackages;
  gitRevByHashKey =
    builtins.mapAttrs (_: matches: gitRevOf (builtins.head matches).source) (
      lib.filterAttrs (_: matches: builtins.length matches == 1) gitPackagesByHashKey
    )
    // builtins.listToAttrs (
      map (pkg: {
        name = qualifiedGitHashKey pkg;
        value = gitRevOf pkg.source;
      }) gitPackages
    );

  outputHashByGitRev = builtins.listToAttrs (
    builtins.filter (x: x.name != null) (
      lib.mapAttrsToList (nameVer: hash: {
        name = gitRevByHashKey.${nameVer} or null;
        value = hash;
      }) outputHashes
    )
  );

  # Fetch each git crate in isolation via a 1-package lockfile so unrelated
  # crates.io bumps in Cargo.lock never invalidate git crates (e.g. gpui).
  unpackedGitCrate =
    pkg:
    let
      hashKey = gitHashKey pkg;
      rev = gitRevOf pkg.source;
      resolvedHash =
        outputHashes.${qualifiedGitHashKey pkg} or (
          if builtins.length gitPackagesByHashKey.${hashKey} == 1 && outputHashes ? ${hashKey} then
            outputHashes.${hashKey}
          else if rev != null && outputHashByGitRev ? ${rev} then
            outputHashByGitRev.${rev}
          else if outputHashes ? ${hashKey} then
            throw "ambiguous cargoLock.outputHashes key ${hashKey}; use ${qualifiedGitHashKey pkg}"
          else
            null
        );
      singleLock = ''
        version = ${toString (lock.version or 3)}

        [[package]]
        name = ${builtins.toJSON pkg.name}
        version = ${builtins.toJSON pkg.version}
        source = ${builtins.toJSON pkg.source}
      '';
      singleVendor = rustPlatform.importCargoLock {
        lockFileContents = singleLock;
        outputHashes = lib.optionalAttrs (resolvedHash != null) {
          ${hashKey} = resolvedHash;
        };
      };
    in
    pkgs.runCommand "crate-source-git-${pkg.name}-${pkg.version}" { strictDeps = true; } ''
      if [ -d "${singleVendor}/${pkg.name}-${pkg.version}" ]; then
        cp -R "${singleVendor}/${pkg.name}-${pkg.version}" "$out"
      else
        match="$(find "${singleVendor}" -maxdepth 1 -mindepth 1 -type d ! -name '.cargo' | head -n 1)"
        if [ -z "$match" ]; then
          echo "fetch-crates.nix: git crate ${pkg.name}-${pkg.version} not found" >&2
          exit 1
        fi
        cp -R "$match" "$out"
      fi
    '';

  unpackedRegistryByKey = builtins.mapAttrs (
    _: pkg: if isRegistryPkg pkg then unpackedRegistryCrate pkg else null
  ) byKey;

  tarballRegistryByKey = builtins.mapAttrs (
    _: pkg: if isRegistryPkg pkg then registryCrateTarball pkg else null
  ) byKey;

  unpackedGitByKey = builtins.mapAttrs (
    _: pkg: if isGitPkg pkg then unpackedGitCrate pkg else null
  ) byKey;

  vendorPlan = {
    registry = map (pkg: {
      inherit (pkg) name version checksum;
      tarball = "${tarballRegistryByKey.${key pkg}}";
    }) (builtins.filter isRegistryPkg packages);
    git = map (pkg: {
      inherit (pkg) name version source;
      dir = "${unpackedGitByKey.${key pkg}}";
    }) (builtins.filter isGitPkg packages);
  };
in
{
  inherit
    keyFor
    unpackedRegistryByKey
    tarballRegistryByKey
    unpackedGitByKey
    vendorPlan
    ;
}
