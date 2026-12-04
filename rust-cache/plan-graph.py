"""Build a canonical direct-rustc compilation DAG from Cargo metadata and unit graphs.

Usage:
    plan-graph.py --metadata META.json --workspace-root DIR \
        --build-graph BUILD.json [--test-graph TEST.json]

Emits a single JSON document describing every unit (registry, git, and workspace
path crates; build scripts, build-script runs, proc-macros, libs, bins, tests,
and doctests) with deterministic SVH metadata seeds and exact per-unit resolved
Cargo profiles and features.
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import sys

REGISTRY_PREFIXES = ("registry+", "sparse+")


def parse_package(pkg_id):
    # Cargo >=1.77 format: `source#name@version` or `path+file:///dir#version`
    match = re.fullmatch(r"(.+?)#(?:([^@]+)@)?(.+)", pkg_id)
    if match:
        source, name, version = match.groups()
        if name is None:
            name = source.rstrip("/").rsplit("/", 1)[-1]
        return name, version, source
    # Legacy format: `name version (source)`
    match = re.fullmatch(r"(\S+) (\S+) \((.+)\)", pkg_id)
    if match:
        name, version, source = match.groups()
        return name, version, source
    raise ValueError(f"unrecognised package id: {pkg_id}")


def parse_strip(raw):
    if raw is None or raw is False or raw == "none":
        return "none"
    if raw is True:
        return "symbols"
    if isinstance(raw, str):
        return raw.lower()
    if isinstance(raw, dict):
        resolved = raw.get("resolved", raw)
        if isinstance(resolved, str):
            return resolved.lower()
        if isinstance(resolved, dict):
            if "Named" in resolved:
                return str(resolved["Named"]).lower()
    return "none"


def parse_debuginfo(raw):
    if raw is None or raw is False or raw == 0 or raw == "none":
        return "0"
    if raw is True or raw == "full":
        return "2"
    if raw == "line-tables-only":
        return "line-tables-only"
    if raw == "line-directives-only":
        return "line-directives-only"
    if raw == "limited":
        return "1"
    return str(raw)


def parse_lto(raw):
    if raw is None or raw is False or raw == "off" or raw == "false":
        return "off"
    if raw is True or raw == "fat":
        return "fat"
    return str(raw).lower()


def normalize_profile(raw_profile, is_host, is_build_script, crate_types, mode, has_tests):
    opt_level = str(raw_profile.get("opt_level", "0"))
    cgu = raw_profile.get("codegen_units")
    debuginfo = parse_debuginfo(raw_profile.get("debuginfo", 0))
    debug_assertions = bool(raw_profile.get("debug_assertions", False))
    overflow_checks = bool(raw_profile.get("overflow_checks", False))
    panic = str(raw_profile.get("panic", "unwind"))
    strip = parse_strip(raw_profile.get("strip", "none"))
    raw_lto = parse_lto(raw_profile.get("lto", "off"))

    # Cargo's LTO rules normalized per-unit:
    # - Host crates and build scripts never use LTO.
    # - When `doCheck = false` (`not has_tests`), pure `lib`/`rlib` target
    #   crates under thin/fat LTO use `-C linker-plugin-lto` (matching Cargo),
    #   skipping native machine codegen and emitting LLVM bitcode + metadata.
    # - Mixed `cdylib+rlib` crates (like `redb`) or builds with tests use
    #   `-C embed-bitcode=yes` so both LTO bins and non-LTO tests link cleanly.
    # - Final linkable targets (`bin`, `cdylib`, `staticlib`, `test`) apply LTO
    #   only when `rlib`/`lib` is NOT also emitted in the same rustc invocation.
    is_rlib_like = any(ct in ("lib", "rlib") for ct in crate_types) and mode == "build"
    is_pure_rlib = (
        bool(crate_types)
        and all(ct in ("lib", "rlib") for ct in crate_types)
        and mode == "build"
    )
    linker_plugin_lto = False
    if is_host or is_build_script:
        lto = "off"
        embed_bitcode = False
    elif raw_lto in ("thin", "fat"):
        if is_pure_rlib and not has_tests:
            lto = "off"
            embed_bitcode = False
            linker_plugin_lto = True
        elif is_rlib_like:
            # rustc forbids `-C lto` when emitting rlib (including cdylib+rlib).
            lto = "off"
            embed_bitcode = True
        else:
            lto = raw_lto
            embed_bitcode = True
    else:
        lto = "off"
        embed_bitcode = False

    return {
        "name": str(raw_profile.get("name", "release")),
        "opt_level": opt_level,
        "codegen_units": cgu,
        "debuginfo": debuginfo,
        "debug_assertions": debug_assertions,
        "overflow_checks": overflow_checks,
        "panic": panic,
        "strip": strip,
        "lto": lto,
        "embed_bitcode": embed_bitcode,
        "linker_plugin_lto": linker_plugin_lto,
    }


def parse_semver(version):
    pre = ""
    base = version.split("+", 1)[0]
    if "-" in base:
        base, pre = base.split("-", 1)
    parts = base.split(".")
    major = parts[0] if len(parts) > 0 else "0"
    minor = parts[1] if len(parts) > 1 else "0"
    patch = parts[2] if len(parts) > 2 else "0"
    return major, minor, patch, pre


def relpath_posix(target_path, base_dir):
    rel = os.path.relpath(target_path, base_dir)
    return pathlib.PurePosixPath(*pathlib.Path(rel).parts).as_posix()


def build_plan(metadata, workspace_root, build_graph, test_graph):
    workspace_root = os.path.realpath(workspace_root)
    pkg_by_id = {pkg["id"]: pkg for pkg in metadata["packages"]}
    # Rust 1.80's `cargo --unit-graph` emits legacy `name ver (source)` pkg_ids
    # while `cargo metadata` emits `source#name@ver`; index by parsed triple too.
    pkg_by_parsed = {parse_package(pkg["id"]): pkg for pkg in metadata["packages"]}
    workspace_member_ids = set(metadata.get("workspace_members", []))
    workspace_member_parsed = {parse_package(pid) for pid in workspace_member_ids}

    workspace_members = {}
    for pkg_id in workspace_member_ids:
        pkg = pkg_by_id[pkg_id]
        manifest_dir = os.path.realpath(os.path.dirname(pkg["manifest_path"]))
        rel_dir = relpath_posix(manifest_dir, workspace_root)
        if rel_dir == ".":
            rel_dir = ""
        workspace_members[rel_dir] = pkg["name"]

    # Map canonical key -> merged unit index
    canonical_to_id = {}
    units_out = []

    def process_graph(graph):
        raw_units = graph["units"]
        local_to_global = {}

        def visit(idx):
            if idx in local_to_global:
                return local_to_global[idx]

            u = raw_units[idx]
            pkg_id = u["pkg_id"]
            parsed_pkg = parse_package(pkg_id)
            name, version, source = parsed_pkg
            pkg = pkg_by_id.get(pkg_id) or pkg_by_parsed[parsed_pkg]

            if source.startswith(REGISTRY_PREFIXES):
                kind = "registry"
                rel_dir = ""
            elif source.startswith("git+"):
                kind = "git"
                rel_dir = ""
            else:
                kind = "path"
                manifest_dir = os.path.realpath(os.path.dirname(pkg["manifest_path"]))
                rel_dir = relpath_posix(manifest_dir, workspace_root)
                if rel_dir == ".":
                    rel_dir = ""

            target = u["target"]
            target_kind = list(target["kind"])
            crate_types = list(target["crate_types"])
            target_name = target["name"]
            crate_name = target_name.replace("-", "_")
            edition = str(target.get("edition", pkg.get("edition", "2021")))
            mode = u["mode"]
            is_host = u["platform"] is None
            is_run_custom_build = mode == "run-custom-build"
            is_build_script = "custom-build" in target_kind and mode == "build"
            is_proc_macro = "proc-macro" in target_kind
            is_test = mode == "test"
            is_doctest = mode == "doctest"
            is_bin = "bin" in target_kind and mode == "build"

            manifest_dir = os.path.realpath(os.path.dirname(pkg["manifest_path"]))
            src_rel = relpath_posix(os.path.realpath(target["src_path"]), manifest_dir)

            features = sorted(u.get("features", []))
            profile = normalize_profile(
                u.get("profile", {}),
                is_host=is_host,
                is_build_script=is_build_script,
                crate_types=crate_types,
                mode=mode,
                has_tests=test_graph is not None,
            )

            # Visit dependencies first
            deps = []
            for d in u.get("dependencies", []):
                dep_global = visit(d["index"])
                dep_unit = units_out[dep_global]
                deps.append(
                    {
                        "index": dep_global,
                        "extern_name": d["extern_crate_name"],
                        "noprelude": bool(d.get("noprelude", False)),
                        "is_build_script_run": dep_unit["is_run_custom_build"],
                        "is_build_script_bin": dep_unit["is_build_script"],
                        "is_bin_dep": dep_unit["is_bin"],
                        "is_proc_macro": dep_unit["is_proc_macro"],
                    }
                )
            deps.sort(
                key=lambda d: (
                    d["extern_name"],
                    units_out[d["index"]]["svh_seed"],
                    d["is_build_script_run"],
                    d["is_build_script_bin"],
                )
            )

            # Canonical identity for deduplication and deterministic SVH seed.
            # Excludes workspace-global paths for registry/git crates so builds
            # across different projects produce identical SVH seeds & drvPaths.
            source_key = rel_dir if kind == "path" else source
            dep_seed_sig = tuple(
                (d["extern_name"], units_out[d["index"]]["svh_seed"], d["noprelude"])
                for d in deps
            )
            profile_sig = (
                profile["opt_level"],
                profile["codegen_units"],
                profile["debuginfo"],
                profile["debug_assertions"],
                profile["overflow_checks"],
                profile["panic"],
                profile["strip"],
                profile["lto"],
                profile["embed_bitcode"],
                profile["linker_plugin_lto"],
            )
            canonical_key = (
                kind,
                name,
                version,
                source_key,
                target_name,
                tuple(target_kind),
                tuple(crate_types),
                src_rel,
                edition,
                mode,
                is_host,
                tuple(features),
                profile_sig,
                dep_seed_sig,
            )

            if canonical_key in canonical_to_id:
                global_id = canonical_to_id[canonical_key]
                local_to_global[idx] = global_id
                return global_id

            svh_payload = json.dumps(canonical_key, separators=(",", ":")).encode("utf-8")
            svh_seed = hashlib.sha256(svh_payload).hexdigest()[:16]

            major, minor, patch, pre = parse_semver(version)
            pkg_meta = {
                "authors": ":".join(pkg.get("authors", [])),
                "description": pkg.get("description") or "",
                "homepage": pkg.get("homepage") or "",
                "repository": pkg.get("repository") or "",
                "license": pkg.get("license") or "",
                "license_file": pkg.get("license_file") or "",
                "readme": pkg.get("readme") or "",
                "rust_version": pkg.get("rust_version") or "",
                "links": pkg.get("links") or "",
                "version_major": major,
                "version_minor": minor,
                "version_patch": patch,
                "version_pre": pre,
                "all_features": sorted(pkg.get("features", {}).keys()),
            }

            needs_rlib_deps = (
                is_bin
                or is_test
                or is_doctest
                or is_build_script
                or is_proc_macro
                or any(ct in ("cdylib", "dylib", "staticlib", "proc-macro") for ct in crate_types)
            )

            global_id = len(units_out)
            canonical_to_id[canonical_key] = global_id
            units_out.append(
                {
                    "id": global_id,
                    "kind": kind,
                    "pkg_id": pkg_id,
                    "pkg_name": name,
                    "pkg_version": version,
                    "source": source,
                    "rel_dir": rel_dir,
                    "is_workspace_member": parsed_pkg in workspace_member_parsed,
                    "target_name": target_name,
                    "crate_name": crate_name,
                    "target_kind": target_kind,
                    "crate_types": crate_types,
                    "src_rel": src_rel,
                    "edition": edition,
                    "mode": mode,
                    "host": is_host,
                    "is_build_script": is_build_script,
                    "is_run_custom_build": is_run_custom_build,
                    "is_proc_macro": is_proc_macro,
                    "is_bin": is_bin,
                    "is_test": is_test,
                    "is_doctest": is_doctest,
                    "needs_rlib_deps": needs_rlib_deps,
                    "features": features,
                    "profile": profile,
                    "pkg_meta": pkg_meta,
                    "deps": deps,
                    "svh_seed": svh_seed,
                }
            )
            local_to_global[idx] = global_id
            return global_id

        roots = [visit(r) for r in graph.get("roots", [])]
        reachable = set(local_to_global.values())
        return roots, sorted(reachable)

    build_roots, all_build_units = process_graph(build_graph)
    test_roots = []
    doctest_roots = []
    if test_graph is not None:
        raw_test_roots, _ = process_graph(test_graph)
        for r in raw_test_roots:
            if units_out[r]["is_doctest"]:
                doctest_roots.append(r)
            elif units_out[r]["is_test"]:
                test_roots.append(r)

    return {
        "version": 2,
        "workspace_members": workspace_members,
        "units": units_out,
        "roots": {
            "build": build_roots,
            "test": test_roots,
            "doctest": doctest_roots,
        },
        "all_build_units": all_build_units,
    }


def main():
    sys.setrecursionlimit(100000)
    parser = argparse.ArgumentParser()
    parser.add_argument("--metadata", required=True)
    parser.add_argument("--workspace-root", required=True)
    parser.add_argument("--build-graph", required=True)
    parser.add_argument("--test-graph", default=None)
    args = parser.parse_args()

    metadata = json.load(open(args.metadata))
    build_graph = json.load(open(args.build_graph))
    test_graph = json.load(open(args.test_graph)) if args.test_graph else None

    result = build_plan(metadata, args.workspace_root, build_graph, test_graph)
    json.dump(result, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
