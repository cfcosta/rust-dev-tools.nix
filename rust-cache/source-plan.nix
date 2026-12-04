{ lib }:
src:
let
  root = toString src;
  # Record names and manifest/config contents, never local Rust source contents.
  walk =
    dir: prefix:
    let
      entries = builtins.readDir dir;
    in
    lib.concatMap (
      name:
      let
        path = dir + "/${name}";
        relative = prefix + name;
        kind = entries.${name};
      in
      if
        kind == "directory"
        && !(builtins.elem name [
          ".git"
          ".jj"
          ".direnv"
          "node_modules"
          "result"
          "target"
        ])
      then
        walk path (relative + "/")
      else if kind == "regular" then
        [ relative ]
      else if kind == "symlink" then
        throw "buildRustPackage: symlinks inside Cargo sources are not supported by dependency-source planning: ${relative}"
      else
        [ ]
    ) (builtins.attrNames entries);
  files = walk root "";
  read = path: builtins.unsafeDiscardStringContext (builtins.readFile (root + "/${path}"));
  manifests = builtins.filter (path: builtins.baseNameOf path == "Cargo.toml") files;
  configs = builtins.filter (
    path:
    lib.hasSuffix "/.cargo/config" ("/" + path) || lib.hasSuffix "/.cargo/config.toml" ("/" + path)
  ) files;
  manifestPrefixes = map (
    path:
    let
      dir = builtins.dirOf path;
    in
    if dir == "." then "" else "${dir}/"
  ) manifests;
  isCargoTargetRoot =
    rel:
    rel == "build.rs"
    || rel == "src/lib.rs"
    || rel == "src/main.rs"
    || builtins.match "(src/bin|tests|examples|benches)/[^/]+(\\.rs|/main\\.rs)" rel != null;
  # Only .rs files that participate in Cargo's automatic target discovery enter
  # the dependency plan. Ordinary submodule files (e.g. src/foo.rs) never affect
  # Cargo's target graph, so adding or splitting modules does not bust caches.
  rustFiles = builtins.filter (
    path:
    lib.hasSuffix ".rs" path
    && builtins.any (
      prefix: lib.hasPrefix prefix path && isCargoTargetRoot (lib.removePrefix prefix path)
    ) manifestPrefixes
  ) files;
  rawManifests = builtins.listToAttrs (
    map (path: {
      name = path;
      value = read path;
    }) manifests
  );
  manifestData = builtins.mapAttrs (_: text: builtins.fromTOML text) rawManifests;

  # Normalize a relative POSIX path against `baseDir` ("" for root, or "a/b").
  inside =
    baseDir: relative:
    if lib.hasPrefix "/" relative then
      throw "absolute local Cargo path is unsupported: ${relative}"
    else
      let
        baseParts = if baseDir == "" || baseDir == "." then [ ] else lib.splitString "/" baseDir;
        relParts = builtins.filter (p: p != "" && p != ".") (lib.splitString "/" relative);
        resolved = lib.foldl' (
          acc: part:
          if part == ".." then
            if acc == [ ] then throw "Cargo path escapes src: ${baseDir}/${relative}" else lib.init acc
          else
            acc ++ [ part ]
        ) baseParts relParts;
      in
      lib.concatStringsSep "/" resolved;

  checkDeps =
    baseDir: deps:
    builtins.all (
      dep:
      if builtins.isAttrs dep && dep ? path then
        let
          dir = inside baseDir dep.path;
          manifest = if dir == "" then "Cargo.toml" else "${dir}/Cargo.toml";
        in
        if manifestData ? ${manifest} then
          true
        else
          throw "local dependency manifest is outside supplied src: ${manifest}"
      else
        true
    ) (builtins.attrValues deps);

  validateManifest =
    path: manifest:
    let
      baseDir =
        let
          d = builtins.dirOf path;
        in
        if d == "." then "" else d;
      depTables = [
        (manifest.dependencies or { })
        (manifest.build-dependencies or { })
        (manifest.dev-dependencies or { })
        (manifest.workspace.dependencies or { })
        (manifest.replace or { })
      ]
      ++ lib.concatMap (targetTable: [
        (targetTable.dependencies or { })
        (targetTable.build-dependencies or { })
        (targetTable.dev-dependencies or { })
      ]) (builtins.attrValues (manifest.target or { }))
      ++ builtins.attrValues (manifest.patch or { });
    in
    builtins.all (checkDeps baseDir) depTables;

  explicitTargetStubs = lib.concatMap (
    path:
    let
      manifest = manifestData.${path};
      baseDir =
        let
          d = builtins.dirOf path;
        in
        if d == "." then "" else d;
      pkg = manifest.package or { };
      buildField = pkg.build or null;
      buildStub = lib.optional (builtins.isString buildField) (inside baseDir buildField);
      libStub = lib.optional (manifest ? lib && manifest.lib ? path) (inside baseDir manifest.lib.path);
      arrayStubs =
        lib.concatMap
          (kind: lib.concatMap (t: lib.optional (t ? path) (inside baseDir t.path)) (manifest.${kind} or [ ]))
          [
            "bin"
            "example"
            "test"
            "bench"
          ];
    in
    buildStub ++ libStub ++ arrayStubs
  ) manifests;

  allValid = builtins.all (path: validateManifest path manifestData.${path}) manifests;
in
assert lib.assertMsg (builtins.elem "Cargo.toml" manifests)
  "buildRustPackage: src must contain a root Cargo.toml";
assert allValid;
{
  manifests = manifestData;
  inherit rawManifests;
  configs = builtins.listToAttrs (
    map (path: {
      name = path;
      value = read path;
    }) configs
  );
  stubFiles = lib.unique (rustFiles ++ explicitTargetStubs);
}
