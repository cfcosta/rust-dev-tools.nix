# Pure-Nix Cargo unit-graph normalizer (replaces plan-graph.py, zero Python).
#
# Consumes `metadata.json`, `build.json`, and optional `test.json` produced by
# Cargo inside `autoGraphDrv` and returns the canonical compilation DAG with
# workspace-independent `svh_seed`s for external crates.
{ lib }:
{
  metadata,
  workspaceRoot,
  buildGraph,
  testGraph ? null,
}:
let
  hasTests = testGraph != null;

  # Strip trailing slashes from workspaceRoot for clean prefix stripping.
  wsRoot = lib.removeSuffix "/" workspaceRoot;

  # Parse Cargo pkg_id:
  # - Modern: "registry+https://...#serde@1.0.210" or "path+file:///...#foo@0.1.0"
  # - Legacy (Rust 1.80): "serde 1.0.210 (registry+https://...)"
  parsePackage =
    pkgId:
    let
      legacyParts = builtins.match ''([^ ]+) ([^ ]+) \((.+)\)'' pkgId;
      hashParts = builtins.match "([^#]+)#(.+)" pkgId;
    in
    if legacyParts != null then
      {
        name = builtins.elemAt legacyParts 0;
        version = builtins.elemAt legacyParts 1;
        source = builtins.elemAt legacyParts 2;
      }
    else if hashParts != null then
      let
        source = builtins.elemAt hashParts 0;
        rest = builtins.elemAt hashParts 1;
        atParts = builtins.match "([^@]+)@(.+)" rest;
      in
      if atParts != null then
        {
          name = builtins.elemAt atParts 0;
          version = builtins.elemAt atParts 1;
          inherit source;
        }
      else
        let
          baseSource = lib.removeSuffix ".git" (builtins.head (lib.splitString "?" source));
          slashParts = builtins.match ".*/([^/?#]+)$" baseSource;
        in
        {
          name = if slashParts != null then builtins.elemAt slashParts 0 else rest;
          version = rest;
          inherit source;
        }
    else
      throw "plan-graph.nix: unrecognised Cargo package id: ${pkgId}";

  parsedKey =
    p:
    let
      # Legacy Git IDs may contain the lockfile commit. Modern package specs
      # omit it, but metadata.source preserves it for compilation below.
      specSource =
        if lib.hasPrefix "git+" p.source then builtins.head (lib.splitString "#" p.source) else p.source;
    in
    "${p.name}\t${p.version}\t${specSource}";

  pkgById = builtins.listToAttrs (
    map (pkg: {
      name = pkg.id;
      value = pkg;
    }) metadata.packages
  );

  # Rust 1.80's `cargo --unit-graph` emits legacy `name ver (source)` pkg_ids
  # while `cargo metadata` emits `source#name@ver`; index by parsed triple too.
  pkgByParsed = builtins.listToAttrs (
    map (pkg: {
      name = parsedKey (parsePackage pkg.id);
      value = pkg;
    }) metadata.packages
  );

  workspaceMemberParsed = builtins.listToAttrs (
    map (pid: {
      name = parsedKey (parsePackage pid);
      value = true;
    }) (metadata.workspace_members or [ ])
  );

  relPath =
    base: target:
    let
      b = lib.removeSuffix "/" base;
      prefix = "${b}/";
    in
    if target == b then
      ""
    else if lib.hasPrefix prefix target then
      lib.removePrefix prefix target
    else
      target;

  workspaceMembers = builtins.listToAttrs (
    map (
      pid:
      let
        pkg = pkgById.${pid};
        manifestDir = builtins.dirOf pkg.manifest_path;
        relDir = relPath wsRoot manifestDir;
      in
      {
        name = relDir;
        value = pkg.name;
      }
    ) (metadata.workspace_members or [ ])
  );

  parseStrip =
    raw:
    if raw == null || raw == false || raw == "none" then
      "none"
    else if raw == true then
      "symbols"
    else if builtins.isAttrs raw then
      let
        res = raw.resolved or null;
      in
      if res == null || res == "None" then
        "none"
      else if builtins.isAttrs res && res ? Named then
        toString res.Named
      else if builtins.isString res then
        lib.toLower res
      else
        "none"
    else
      toString raw;

  parseDebuginfo =
    raw:
    if raw == null || raw == false || raw == 0 || raw == "none" then
      "0"
    else if raw == true || raw == "full" then
      "2"
    else if raw == "line-tables-only" || raw == "line-directives-only" then
      raw
    else if raw == "limited" then
      "1"
    else
      toString raw;

  parseLto =
    raw:
    if raw == null || raw == false || raw == "off" || raw == "false" then
      "off"
    else if raw == true || raw == "fat" then
      "fat"
    else
      lib.toLower (toString raw);

  normalizeProfile =
    {
      rawProfile,
      isHost,
      isBuildScript,
      crateTypes,
      mode,
    }:
    let
      optLevel = toString (rawProfile.opt_level or "0");
      cgu = rawProfile.codegen_units or null;
      debuginfo = parseDebuginfo (rawProfile.debuginfo or 0);
      debugAssertions = rawProfile.debug_assertions or false;
      overflowChecks = rawProfile.overflow_checks or false;
      panic = toString (rawProfile.panic or "unwind");
      strip = parseStrip (rawProfile.strip or "none");
      rawLto = parseLto (rawProfile.lto or "off");

      isRlibLike = builtins.any (ct: ct == "lib" || ct == "rlib") crateTypes && mode == "build";
      isPureRlib =
        crateTypes != [ ] && builtins.all (ct: ct == "lib" || ct == "rlib") crateTypes && mode == "build";
      ltoFlags =
        if isHost || isBuildScript then
          {
            lto = "off";
            embed_bitcode = false;
            linker_plugin_lto = false;
          }
        else if rawLto == "thin" || rawLto == "fat" then
          if isPureRlib && !hasTests then
            {
              lto = "off";
              embed_bitcode = false;
              linker_plugin_lto = true;
            }
          else if isRlibLike then
            {
              lto = "off";
              embed_bitcode = true;
              linker_plugin_lto = false;
            }
          else
            {
              lto = rawLto;
              embed_bitcode = true;
              linker_plugin_lto = false;
            }
        else
          {
            lto = "off";
            embed_bitcode = false;
            linker_plugin_lto = false;
          };
    in
    {
      name = toString (rawProfile.name or "release");
      opt_level = optLevel;
      codegen_units = cgu;
      inherit
        debuginfo
        panic
        strip
        ;
      debug_assertions = debugAssertions;
      overflow_checks = overflowChecks;
    }
    // ltoFlags;

  parseSemver =
    version:
    let
      noBuild = builtins.head (lib.splitString "+" version);
      dashMatch = builtins.match "([^-]+)-(.*)" noBuild;
      base = if dashMatch != null then builtins.elemAt dashMatch 0 else noBuild;
      pre = if dashMatch != null then builtins.elemAt dashMatch 1 else "";
      parts = lib.splitString "." base;
      len = builtins.length parts;
    in
    {
      version_major = if len > 0 then builtins.elemAt parts 0 else "0";
      version_minor = if len > 1 then builtins.elemAt parts 1 else "0";
      version_patch = if len > 2 then builtins.elemAt parts 2 else "0";
      version_pre = pre;
    };

  # Resolve one raw Cargo unit-graph into memoized canonical units keyed by
  # local index string.
  resolveGraph =
    rawGraph:
    let
      rawUnits = rawGraph.units or [ ];
      resolved = builtins.listToAttrs (
        lib.imap0 (
          idx: u:
          let
            pkgId = u.pkg_id;
            parsedPkg = parsePackage pkgId;
            pKey = parsedKey parsedPkg;
            pkg = pkgById.${pkgId} or pkgByParsed.${pKey};
            source = if (pkg.source or null) != null then pkg.source else parsedPkg.source;
            kind =
              if lib.hasPrefix "registry+" source || lib.hasPrefix "sparse+" source then
                "registry"
              else if lib.hasPrefix "git+" source then
                "git"
              else
                "path";
            manifestDir = builtins.dirOf pkg.manifest_path;
            relDir = if kind == "path" then relPath wsRoot manifestDir else "";
            target = u.target;
            targetKind = target.kind;
            crateTypes = target.crate_types;
            targetName = target.name;
            crateName = lib.replaceStrings [ "-" ] [ "_" ] targetName;
            edition = toString (target.edition or pkg.edition or "2021");
            mode = u.mode;
            isHost = (u.platform or null) == null;
            isRunCustomBuild = mode == "run-custom-build";
            isBuildScript = builtins.elem "custom-build" targetKind && mode == "build";
            isProcMacro = builtins.elem "proc-macro" targetKind;
            isTest = mode == "test";
            isDoctest = mode == "doctest";
            isBin = builtins.elem "bin" targetKind && mode == "build";
            srcRel = relPath manifestDir target.src_path;
            features = lib.sort builtins.lessThan (u.features or [ ]);
            profile = normalizeProfile {
              rawProfile = u.profile or { };
              inherit
                isHost
                isBuildScript
                crateTypes
                mode
                ;
            };

            rawDeps = map (
              d:
              let
                depUnit = resolved.${toString d.index};
              in
              {
                extern_name = d.extern_crate_name;
                noprelude = d.noprelude or false;
                dep_svh = depUnit.svh_seed;
                is_build_script_run = depUnit.is_run_custom_build;
                is_build_script_bin = depUnit.is_build_script;
                is_bin_dep = depUnit.is_bin;
                is_proc_macro = depUnit.is_proc_macro;
              }
            ) (u.dependencies or [ ]);

            depSortKey =
              d:
              "${d.extern_name}\t${d.dep_svh}\t${if d.is_build_script_run then "1" else "0"}\t${
                if d.is_build_script_bin then "1" else "0"
              }";
            sortedDeps = lib.sort (a: b: depSortKey a < depSortKey b) rawDeps;

            sourceKey = if kind == "path" then relDir else source;
            canonicalPayload = builtins.toJSON [
              kind
              parsedPkg.name
              parsedPkg.version
              sourceKey
              targetName
              targetKind
              crateTypes
              srcRel
              edition
              mode
              isHost
              features
              [
                profile.opt_level
                profile.codegen_units
                profile.debuginfo
                profile.debug_assertions
                profile.overflow_checks
                profile.panic
                profile.strip
                profile.lto
                profile.embed_bitcode
                profile.linker_plugin_lto
              ]
              (map (d: [
                d.extern_name
                d.dep_svh
                d.noprelude
              ]) sortedDeps)
            ];
            svhSeed = builtins.substring 0 16 (builtins.hashString "sha256" canonicalPayload);
            semver = parseSemver parsedPkg.version;
            pkgMeta = {
              authors = lib.concatStringsSep ":" (pkg.authors or [ ]);
              description = if (pkg.description or null) == null then "" else pkg.description;
              homepage = if (pkg.homepage or null) == null then "" else pkg.homepage;
              repository = if (pkg.repository or null) == null then "" else pkg.repository;
              license = if (pkg.license or null) == null then "" else pkg.license;
              license_file = if (pkg.license_file or null) == null then "" else pkg.license_file;
              readme = if (pkg.readme or null) == null then "" else pkg.readme;
              rust_version = if (pkg.rust_version or null) == null then "" else pkg.rust_version;
              links = if (pkg.links or null) == null then "" else pkg.links;
              all_features = lib.sort builtins.lessThan (builtins.attrNames (pkg.features or { }));
            }
            // semver;

            needsRlibDeps =
              isBin
              || isTest
              || isDoctest
              || isBuildScript
              || isProcMacro
              || builtins.any (
                ct:
                builtins.elem ct [
                  "cdylib"
                  "dylib"
                  "staticlib"
                  "proc-macro"
                ]
              ) crateTypes;
          in
          {
            name = toString idx;
            value = {
              inherit
                kind
                source
                edition
                mode
                features
                profile
                ;
              pkg_id = pkgId;
              pkg_name = pkg.name or parsedPkg.name;
              pkg_version = pkg.version or parsedPkg.version;
              rel_dir = relDir;
              is_workspace_member = workspaceMemberParsed ? ${pKey};
              target_name = targetName;
              crate_name = crateName;
              target_kind = targetKind;
              crate_types = crateTypes;
              src_rel = srcRel;
              host = isHost;
              is_build_script = isBuildScript;
              is_run_custom_build = isRunCustomBuild;
              is_proc_macro = isProcMacro;
              is_bin = isBin;
              is_test = isTest;
              is_doctest = isDoctest;
              needs_rlib_deps = needsRlibDeps;
              pkg_meta = pkgMeta;
              deps_by_svh = sortedDeps;
              svh_seed = svhSeed;
            };
          }
        ) rawUnits
      );

      # Follow each edge once instead of materializing a transitive closure at
      # every node. Cargo's unit indices are unique within this graph.
      rootIndices = rawGraph.roots or [ ];
      reachable = builtins.genericClosure {
        startSet = map (key: { inherit key; }) rootIndices;
        operator =
          node: map (d: { key = d.index; }) ((builtins.elemAt rawUnits node.key).dependencies or [ ]);
      };
      # Keep the previous lexicographic index order for the public plan.
      reachableUnits = builtins.attrValues (
        builtins.listToAttrs (
          map (node: {
            name = toString node.key;
            value = resolved.${toString node.key};
          }) reachable
        )
      );
    in
    {
      bySvh = builtins.listToAttrs (
        map (u: {
          name = u.svh_seed;
          value = u;
        }) reachableUnits
      );
      rootSvhs = map (r: resolved.${toString r}.svh_seed) rootIndices;
      reachableSvhs = map (u: u.svh_seed) reachableUnits;
    };

  buildResolved = resolveGraph buildGraph;
  testResolved =
    if hasTests then
      resolveGraph testGraph
    else
      {
        bySvh = { };
        rootSvhs = [ ];
        reachableSvhs = [ ];
      };

  # Merge and deduplicate build + test units by canonical `svh_seed`.
  mergedBySvh = testResolved.bySvh // buildResolved.bySvh;
  mergedList = builtins.attrValues mergedBySvh;

  globalIdBySvh = builtins.listToAttrs (
    lib.imap0 (i: u: {
      name = u.svh_seed;
      value = i;
    }) mergedList
  );

  unitsOut = lib.imap0 (
    i: u:
    (builtins.removeAttrs u [ "deps_by_svh" ])
    // {
      id = i;
      deps = map (d: {
        index = globalIdBySvh.${d.dep_svh};
        inherit (d)
          extern_name
          noprelude
          is_build_script_run
          is_build_script_bin
          is_bin_dep
          is_proc_macro
          ;
      }) u.deps_by_svh;
    }
  ) mergedList;

  buildRoots = map (svh: globalIdBySvh.${svh}) buildResolved.rootSvhs;
  # Deduplicate without lib.unique's quadratic scan, in first-occurrence order.
  allBuildUnits = map (entry: entry.svh) (
    lib.sort (a: b: a.index < b.index) (
      map builtins.head (
        builtins.attrValues (
          builtins.groupBy (entry: entry.svh) (
            lib.imap0 (index: svh: { inherit index svh; }) buildResolved.reachableSvhs
          )
        )
      )
    )
  );
  testRootIds = map (svh: globalIdBySvh.${svh}) testResolved.rootSvhs;
  testRoots = builtins.filter (i: (builtins.elemAt unitsOut i).is_test) testRootIds;
  doctestRoots = builtins.filter (i: (builtins.elemAt unitsOut i).is_doctest) testRootIds;
in
{
  version = 2;
  workspace_members = workspaceMembers;
  units = unitsOut;
  roots = {
    build = buildRoots;
    test = testRoots;
    doctest = doctestRoots;
  };
  all_build_units = map (svh: globalIdBySvh.${svh}) allBuildUnits;
}
