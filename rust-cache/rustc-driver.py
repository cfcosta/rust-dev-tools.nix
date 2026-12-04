"""Direct rustc, build.rs, test, and doctest execution driver for Nix per-crate derivations.

Subcommands:
  run-build-script  Execute a compiled build.rs binary, capture OUT_DIR and
                    parse all cargo:/cargo:: directives into build-meta.json.
  compile           Compile a single Rust unit (lib, proc-macro, cdylib, bin,
                    build-script, or test executable) directly with rustc.
  run-test          Execute a compiled test binary directly or via cargo-nextest
                    (`--cargo-metadata` + `--binaries-metadata`, no Cargo).
  run-doctest       Run `rustdoc --test` against a compiled library crate.
"""

import argparse
import json
import os
import pathlib
import shlex
import shutil
import subprocess
import sys


def rustc_cfg_env(rustc, target, is_host):
    cmd = [rustc, "--print=cfg"]
    if not is_host and target:
        cmd += ["--target", target]
    out = subprocess.check_output(cmd, text=True)
    vals = {}
    for raw in out.splitlines():
        line = raw.strip()
        if not line:
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            v = v.strip().strip('"')
            vals.setdefault(k, []).append(v)
        else:
            vals.setdefault(line, [])
    env = {}
    for k, items in vals.items():
        env_key = "CARGO_CFG_" + k.upper().replace("-", "_")
        env[env_key] = ",".join(items)
    return env


def rustc_host_triple(rustc):
    out = subprocess.check_output([rustc, "-vV"], text=True)
    for line in out.splitlines():
        if line.startswith("host: "):
            return line.split("host: ", 1)[1].strip()
    raise RuntimeError("could not determine rustc host triple")


def common_cargo_env(unit, rustc, cargo, rustdoc, manifest_dir):
    meta = unit["pkg_meta"]
    env = {
        "CARGO": cargo,
        "RUSTC": rustc,
        "RUSTDOC": rustdoc,
        "CARGO_CRATE_NAME": unit["crate_name"],
        "CARGO_MANIFEST_DIR": str(manifest_dir),
        "CARGO_MANIFEST_PATH": str(pathlib.Path(manifest_dir) / "Cargo.toml"),
        "CARGO_PKG_NAME": unit["pkg_name"],
        "CARGO_PKG_VERSION": unit["pkg_version"],
        "CARGO_PKG_VERSION_MAJOR": meta["version_major"],
        "CARGO_PKG_VERSION_MINOR": meta["version_minor"],
        "CARGO_PKG_VERSION_PATCH": meta["version_patch"],
        "CARGO_PKG_VERSION_PRE": meta["version_pre"],
        "CARGO_PKG_AUTHORS": meta["authors"],
        "CARGO_PKG_DESCRIPTION": meta["description"],
        "CARGO_PKG_HOMEPAGE": meta["homepage"],
        "CARGO_PKG_REPOSITORY": meta["repository"],
        "CARGO_PKG_LICENSE": meta["license"],
        "CARGO_PKG_LICENSE_FILE": meta["license_file"],
        "CARGO_PKG_README": meta["readme"],
        "CARGO_PKG_RUST_VERSION": meta["rust_version"],
    }
    if meta.get("links"):
        env["CARGO_MANIFEST_LINKS"] = meta["links"]
    if unit.get("is_bin"):
        env["CARGO_BIN_NAME"] = unit["target_name"]
    return env


def parse_build_script_stdout(stdout_text, tmp_out_dir, final_out_dir, links):
    result = {
        "cfgs": [],
        "check_cfgs": [],
        "link_libs": [],
        "link_search": [],
        "rustc_env": {},
        "link_args": [],
        "link_arg_bins": [],
        "link_arg_bin": {},
        "link_arg_tests": [],
        "link_arg_cdylib": [],
        "metadata": {},
    }

    def rewrite(val):
        if tmp_out_dir and tmp_out_dir in val:
            return val.replace(tmp_out_dir, final_out_dir)
        return val

    for raw in stdout_text.splitlines():
        line = raw.strip()
        if line.startswith("cargo::"):
            body = line[len("cargo::") :]
            is_new_syntax = True
        elif line.startswith("cargo:"):
            body = line[len("cargo:") :]
            is_new_syntax = False
        else:
            continue

        if "=" not in body:
            continue
        key, val = body.split("=", 1)
        val = rewrite(val)

        if key == "rustc-cfg":
            result["cfgs"].append(val)
        elif key == "rustc-check-cfg":
            result["check_cfgs"].append(val)
        elif key == "rustc-link-lib":
            result["link_libs"].append(val)
        elif key == "rustc-link-search":
            result["link_search"].append(val)
        elif key == "rustc-flags":
            tokens = shlex.split(val)
            i = 0
            while i < len(tokens):
                tok = tokens[i]
                if tok in ("-l", "-L") and i + 1 < len(tokens):
                    arg = rewrite(tokens[i + 1])
                    if tok == "-l":
                        result["link_libs"].append(arg)
                    else:
                        result["link_search"].append(arg)
                    i += 2
                elif tok.startswith("-l") and len(tok) > 2:
                    result["link_libs"].append(rewrite(tok[2:]))
                    i += 1
                elif tok.startswith("-L") and len(tok) > 2:
                    result["link_search"].append(rewrite(tok[2:]))
                    i += 1
                else:
                    i += 1
        elif key == "rustc-env":
            if "=" in val:
                ek, ev = val.split("=", 1)
                result["rustc_env"][ek] = ev
        elif key == "rustc-link-arg":
            result["link_args"].append(val)
        elif key == "rustc-link-arg-bins":
            result["link_arg_bins"].append(val)
        elif key == "rustc-link-arg-bin":
            if "=" in val:
                bn, arg = val.split("=", 1)
                result["link_arg_bin"].setdefault(bn, []).append(arg)
        elif key == "rustc-link-arg-tests":
            result["link_arg_tests"].append(val)
        elif key in ("rustc-link-arg-cdylib", "rustc-cdylib-link-arg"):
            result["link_arg_cdylib"].append(val)
        elif key == "error" and is_new_syntax:
            sys.stderr.write(f"build script error: {val}\n")
            sys.exit(1)
        elif key in ("rerun-if-changed", "rerun-if-env-changed", "warning"):
            continue
        elif key == "metadata" and is_new_syntax:
            if "=" in val:
                mk, mv = val.split("=", 1)
                result["metadata"][mk] = mv
        elif not is_new_syntax and links:
            result["metadata"][key] = val

    return result


def cmd_run_build_script(args):
    unit = json.load(open(args.unit_json))
    out_dir = pathlib.Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    final_build_out = out_dir / "build-out"
    final_build_out.mkdir(parents=True, exist_ok=True)

    work_out = pathlib.Path(os.environ.get("NIX_BUILD_TOP", "/tmp")) / "rdt-build-out"
    if work_out.exists():
        shutil.rmtree(work_out)
    work_out.mkdir(parents=True, exist_ok=True)

    manifest_dir = pathlib.Path(args.manifest_dir).resolve()
    host_triple = rustc_host_triple(args.rustc)
    target_triple = host_triple if unit["host"] else args.target

    env = os.environ.copy()
    env.update(common_cargo_env(unit, args.rustc, args.cargo, args.rustdoc, manifest_dir))
    env.update(rustc_cfg_env(args.rustc, target_triple, unit["host"]))

    profile = unit["profile"]
    env["TARGET"] = target_triple
    env["HOST"] = host_triple
    env["OPT_LEVEL"] = profile["opt_level"]
    env["DEBUG"] = "true" if profile["debuginfo"] != "0" else "false"
    env["PROFILE"] = "debug" if profile["name"] in ("dev", "test") else "release"
    env["OUT_DIR"] = str(work_out)
    env["NUM_JOBS"] = os.environ.get("NIX_BUILD_CORES", "1")
    env["CARGO_CFG_PANIC"] = profile["panic"]
    if profile["debug_assertions"]:
        env["CARGO_CFG_DEBUG_ASSERTIONS"] = ""
    if args.linker:
        env["RUSTC_LINKER"] = args.linker

    for feat in unit["features"]:
        env["CARGO_FEATURE_" + feat.upper().replace("-", "_")] = "1"
    if unit["features"]:
        env["CARGO_CFG_FEATURE"] = ",".join(unit["features"])

    rustflags_list = shlex.split(args.rustflags) if args.rustflags else []
    env["CARGO_ENCODED_RUSTFLAGS"] = "\x1f".join(rustflags_list)

    for dep_meta_path in args.dep_build_meta:
        dep_meta = json.load(open(dep_meta_path))
        dep_links = dep_meta.get("links", "")
        if not dep_links:
            continue
        links_upper = dep_links.upper().replace("-", "_")
        for mk, mv in dep_meta.get("metadata", {}).items():
            key_upper = mk.upper().replace("-", "_")
            env[f"DEP_{links_upper}_{key_upper}"] = mv

    script_meta = json.load(open(args.script_unit_meta))
    script_bin = script_meta["executable"]
    if not script_bin or not os.path.exists(script_bin):
        raise RuntimeError(f"build script executable not found: {script_bin}")

    proc = subprocess.run(
        [script_bin],
        cwd=str(manifest_dir),
        env=env,
        capture_output=True,
        text=True,
    )
    if proc.stderr:
        sys.stderr.write(proc.stderr)
    if proc.returncode != 0:
        sys.stderr.write(proc.stdout)
        sys.exit(proc.returncode)

    for entry in os.listdir(work_out):
        src_p = work_out / entry
        dst_p = final_build_out / entry
        if src_p.is_dir():
            shutil.copytree(src_p, dst_p, symlinks=True)
        else:
            shutil.copy2(src_p, dst_p)

    links = unit["pkg_meta"].get("links", "")
    parsed = parse_build_script_stdout(
        proc.stdout, str(work_out), str(final_build_out), links
    )
    parsed["out_dir"] = str(final_build_out)
    parsed["links"] = links

    with open(out_dir / "build-meta.json", "w") as f:
        json.dump(parsed, f, indent=1, sort_keys=True)


def collect_native_search(build_meta_paths):
    """Collect deduplicated native `-L` paths from transitive build-meta.json files."""
    native_search = []
    seen_search = set()
    for p in build_meta_paths:
        meta = json.load(open(p))
        for s in meta.get("link_search", []):
            if s not in seen_search:
                seen_search.add(s)
                native_search.append(s)
    return native_search


def cmd_compile(args):
    unit = json.load(open(args.unit_json))
    out_dir = pathlib.Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    manifest_dir = pathlib.Path(args.manifest_dir).resolve()
    cwd = pathlib.Path(args.cwd).resolve() if args.cwd else manifest_dir
    src_file = manifest_dir / unit["src_rel"]
    try:
        src_arg = os.path.relpath(src_file, cwd)
    except ValueError:
        src_arg = str(src_file)

    sysroot = (
        args.sysroot
        if args.sysroot
        else subprocess.check_output([args.rustc, "--print=sysroot"], text=True).strip()
    )

    env = os.environ.copy()
    env.update(common_cargo_env(unit, args.rustc, args.cargo, args.rustdoc, manifest_dir))

    build_meta = None
    if args.build_meta:
        build_meta = json.load(open(args.build_meta))
        env["OUT_DIR"] = build_meta["out_dir"]
        for ek, ev in build_meta.get("rustc_env", {}).items():
            env[ek] = ev

    for bin_spec in args.bin_dep:
        bname, bmeta_path = bin_spec.split("=", 1)
        bmeta = json.load(open(bmeta_path))
        if bmeta.get("executable"):
            env[f"CARGO_BIN_EXE_{bname}"] = bmeta["executable"]

    rustc_cmd = [args.rustc]
    if args.use_rustc_wrapper and env.get("RUSTC_WRAPPER"):
        rustc_cmd = [env["RUSTC_WRAPPER"], args.rustc]

    rustc_args = [
        "--crate-name",
        unit["crate_name"],
        f"--edition={unit['edition']}",
        src_arg,
    ]

    if unit["is_test"]:
        rustc_args.append("--test")
    else:
        for ct in unit["crate_types"]:
            rustc_args += ["--crate-type", ct]

    if unit["is_test"] or unit["is_bin"] or unit["is_build_script"] or unit["is_proc_macro"]:
        rustc_args.append("--emit=link")
    elif any(ct in ("lib", "rlib") for ct in unit["crate_types"]):
        rustc_args.append("--emit=metadata,link")
    else:
        rustc_args.append("--emit=link")

    profile = unit["profile"]
    if profile["opt_level"] != "0":
        rustc_args += ["-C", f"opt-level={profile['opt_level']}"]
    if profile["codegen_units"] is not None:
        rustc_args += ["-C", f"codegen-units={profile['codegen_units']}"]
    if profile["debuginfo"] != "0":
        rustc_args += ["-C", f"debuginfo={profile['debuginfo']}"]
    if profile["debug_assertions"]:
        rustc_args += ["-C", "debug-assertions=on"]
    if profile["overflow_checks"]:
        rustc_args += ["-C", "overflow-checks=on"]
    if profile["panic"] != "unwind":
        rustc_args += ["-C", f"panic={profile['panic']}"]
    if profile["strip"] != "none" and not unit["is_proc_macro"] and not unit["is_build_script"]:
        rustc_args += ["-C", f"strip={profile['strip']}"]

    if profile["lto"] in ("thin", "fat"):
        rustc_args += ["-C", f"lto={profile['lto']}"]
    elif profile.get("linker_plugin_lto"):
        rustc_args += ["-C", "linker-plugin-lto"]
    elif profile["embed_bitcode"]:
        rustc_args += ["-C", "embed-bitcode=yes"]
    elif not unit["host"] and not unit["is_build_script"] and not unit["is_proc_macro"]:
        if any(ct in ("lib", "rlib") for ct in unit["crate_types"]) and unit["mode"] == "build":
            rustc_args += ["-C", "embed-bitcode=no"]

    for feat in unit["features"]:
        rustc_args += ["--cfg", f'feature="{feat}"']
    all_feats = unit["pkg_meta"].get("all_features", [])
    if all_feats:
        quoted = ", ".join(f'"{f}"' for f in all_feats)
        rustc_args += ["--check-cfg", f"cfg(feature, values({quoted}))"]
    else:
        rustc_args += ["--check-cfg", "cfg(feature, values())"]
    rustc_args += ["--check-cfg", "cfg(docsrs,test)"]

    svh = unit["svh_seed"]
    rustc_args += ["-C", f"metadata={svh}"]
    if not unit["is_bin"] and not unit["is_build_script"]:
        rustc_args += ["-C", f"extra-filename=-{svh}"]

    rustc_args += ["--out-dir", str(out_dir)]

    if not unit["host"] and args.target:
        rustc_args += ["--target", args.target]

    if unit["needs_rlib_deps"] and args.linker:
        rustc_args += ["-C", f"linker={args.linker}"]

    if unit["kind"] != "path":
        rustc_args += ["--cap-lints", "allow"]

    if unit["kind"] == "path":
        rustc_args += [f"--remap-path-prefix={cwd}=/workspace"]
    else:
        rustc_args += [
            f"--remap-path-prefix={manifest_dir}=/cargo-src/{unit['pkg_name']}-{unit['pkg_version']}"
        ]
    rustc_args += [f"--remap-path-prefix={sysroot}=/rust-toolchain"]

    if unit["is_proc_macro"]:
        rustc_args += ["--extern", "proc_macro"]

    use_rlibs = unit["needs_rlib_deps"]
    for spec in args.direct_extern:
        lhs, meta_path = spec.split("=", 1)
        extern_name, noprelude_s = lhs.rsplit(":", 1)
        noprelude = noprelude_s == "1"
        dep_meta = json.load(open(meta_path))
        if dep_meta.get("proc_macro_path"):
            artifact_path = dep_meta["proc_macro_path"]
        elif use_rlibs and dep_meta.get("rlib_path"):
            artifact_path = dep_meta["rlib_path"]
        elif dep_meta.get("rmeta_path"):
            artifact_path = dep_meta["rmeta_path"]
        elif dep_meta.get("rlib_path"):
            artifact_path = dep_meta["rlib_path"]
        else:
            raise RuntimeError(
                f"no linkable artifact in {meta_path} for extern {extern_name}"
            )
        prefix = "noprelude:" if noprelude else ""
        rustc_args += ["--extern", f"{prefix}{extern_name}={artifact_path}"]

    seen_dirs = set()
    for d in args.dep_dir:
        if d not in seen_dirs:
            seen_dirs.add(d)
            rustc_args += ["-L", f"dependency={d}"]

    seen_search = set()
    if build_meta:
        for cfg in build_meta.get("cfgs", []):
            rustc_args += ["--cfg", cfg]
        for ccfg in build_meta.get("check_cfgs", []):
            rustc_args += ["--check-cfg", ccfg]
        for ls in build_meta.get("link_search", []):
            if ls not in seen_search:
                seen_search.add(ls)
                rustc_args += ["-L", ls]
        for ll in build_meta.get("link_libs", []):
            rustc_args += ["-l", ll]
        if unit["needs_rlib_deps"]:
            for la in build_meta.get("link_args", []):
                rustc_args += ["-C", f"link-arg={la}"]
            if unit["is_bin"]:
                for la in build_meta.get("link_arg_bins", []):
                    rustc_args += ["-C", f"link-arg={la}"]
                for la in build_meta.get("link_arg_bin", {}).get(unit["target_name"], []):
                    rustc_args += ["-C", f"link-arg={la}"]
            if unit["is_test"]:
                for la in build_meta.get("link_arg_tests", []):
                    rustc_args += ["-C", f"link-arg={la}"]
            if "cdylib" in unit["crate_types"]:
                for la in build_meta.get("link_arg_cdylib", []):
                    rustc_args += ["-C", f"link-arg={la}"]

    if unit["needs_rlib_deps"]:
        for ls in collect_native_search(args.transitive_build_meta):
            if ls not in seen_search:
                seen_search.add(ls)
                rustc_args += ["-L", ls]

    if not unit["host"] and args.rustflags:
        rustc_args += shlex.split(args.rustflags)
    if not unit["host"] and unit["needs_rlib_deps"] and args.link_rustflags:
        rustc_args += shlex.split(args.link_rustflags)

    argsfile = pathlib.Path(os.environ.get("NIX_BUILD_TOP", "/tmp")) / "rustc.args"
    with open(argsfile, "w") as f:
        for a in rustc_args:
            f.write(a + "\n")

    proc = subprocess.run(rustc_cmd + [f"@{argsfile}"], cwd=str(cwd), env=env)
    if proc.returncode != 0:
        sys.exit(proc.returncode)

    rmeta_path = None
    rlib_path = None
    proc_macro_path = None
    executable = None
    artifacts = []

    for entry in sorted(out_dir.iterdir()):
        if entry.name == "unit-meta.json":
            continue
        p = str(entry)
        artifacts.append(p)
        if entry.suffix == ".rmeta":
            rmeta_path = p
        elif entry.suffix == ".rlib":
            rlib_path = p
        elif unit["is_proc_macro"] and entry.suffix in (".so", ".dylib", ".dll"):
            proc_macro_path = p
        elif (
            (unit["is_bin"] or unit["is_build_script"] or unit["is_test"])
            and os.access(p, os.X_OK)
            and entry.is_file()
        ):
            executable = p

    unit_meta = {
        "id": unit["id"],
        "pkg_id": unit["pkg_id"],
        "pkg_name": unit["pkg_name"],
        "pkg_version": unit["pkg_version"],
        "target_name": unit["target_name"],
        "crate_name": unit["crate_name"],
        "crate_types": unit["crate_types"],
        "target_kind": unit["target_kind"],
        "svh_seed": svh,
        "rmeta_path": rmeta_path,
        "rlib_path": rlib_path,
        "proc_macro_path": proc_macro_path,
        "executable": executable,
        "artifacts": artifacts,
    }
    with open(out_dir / "unit-meta.json", "w") as f:
        json.dump(unit_meta, f, indent=1, sort_keys=True)


def cmd_run_test(args):
    unit = json.load(open(args.unit_json))
    test_meta = json.load(open(args.test_unit_meta))
    exe = test_meta.get("executable")
    if not exe or not os.path.exists(exe):
        raise RuntimeError(f"test executable not found: {exe}")

    manifest_dir = pathlib.Path(args.manifest_dir).resolve()
    ws_root = pathlib.Path(args.workspace_root).resolve()

    env = os.environ.copy()
    env.update(common_cargo_env(unit, args.rustc, args.cargo, args.rustdoc, manifest_dir))
    env["RUST_TEST_THREADS"] = env.get("RUST_TEST_THREADS", env.get("NIX_BUILD_CORES", "1"))

    if args.build_meta:
        build_meta = json.load(open(args.build_meta))
        env["OUT_DIR"] = build_meta["out_dir"]
        for ek, ev in build_meta.get("rustc_env", {}).items():
            env[ek] = ev

    non_test_bins = {}
    for bin_spec in args.bin_dep:
        bname, bmeta_path = bin_spec.split("=", 1)
        bmeta = json.load(open(bmeta_path))
        if bmeta.get("executable"):
            env[f"CARGO_BIN_EXE_{bname}"] = bmeta["executable"]
            non_test_bins[bname] = bmeta["executable"]

    if args.nextest:
        # Genuine cargo-nextest execution via --cargo-metadata + --binaries-metadata
        work = pathlib.Path(os.environ.get("NIX_BUILD_TOP", "/tmp")) / "nextest-meta"
        work.mkdir(parents=True, exist_ok=True)
        pkg_id = f"path+file://{manifest_dir}#{unit['pkg_name']}@{unit['pkg_version']}"
        target_kind = unit["target_kind"][0] if unit["target_kind"] else "lib"
        bin_id = f"{unit['pkg_name']}::{unit['target_name']}"

        cargo_meta = {
            "packages": [
                {
                    "name": unit["pkg_name"],
                    "version": unit["pkg_version"],
                    "id": pkg_id,
                    "manifest_path": str(manifest_dir / "Cargo.toml"),
                    "dependencies": [],
                    "features": {},
                    "targets": [
                        {
                            "kind": unit["target_kind"],
                            "crate_types": unit["crate_types"],
                            "name": unit["target_name"],
                            "src_path": str(manifest_dir / unit["src_rel"]),
                            "edition": unit["edition"],
                            "doc": True,
                            "doctest": True,
                            "test": True,
                        }
                    ],
                    "edition": unit["edition"],
                }
            ],
            "workspace_members": [pkg_id],
            "resolve": None,
            "target_directory": str(work / "target"),
            "version": 1,
            "workspace_root": str(ws_root),
        }
        bin_meta = {
            "rust-build-meta": {
                "target-directory": str(work / "target"),
                "base-output-directories": [],
                "non-test-binaries": {
                    pkg_id: [
                        {"name": bn, "kind": "bin-exe", "path": bp}
                        for bn, bp in non_test_bins.items()
                    ]
                }
                if non_test_bins
                else {},
                "build-script-out-dirs": (
                    {pkg_id: env["OUT_DIR"]} if "OUT_DIR" in env else {}
                ),
                "linked-paths": [],
                "platforms": None,
                "target-platforms": [],
            },
            "rust-binaries": {
                bin_id: {
                    "binary-id": bin_id,
                    "binary-name": unit["target_name"],
                    "package-id": pkg_id,
                    "kind": target_kind,
                    "binary-path": exe,
                    "build-platform": "target",
                }
            },
        }
        cargo_meta_path = work / "cargo-meta.json"
        bin_meta_path = work / "bin-meta.json"
        cargo_meta_path.write_text(json.dumps(cargo_meta))
        bin_meta_path.write_text(json.dumps(bin_meta))

        proc = subprocess.run(
            [
                args.nextest,
                "nextest",
                "run",
                "--no-tests=pass",
                "--cargo-metadata",
                str(cargo_meta_path),
                "--binaries-metadata",
                str(bin_meta_path),
            ],
            cwd=str(ws_root),
            env=env,
        )
        if proc.returncode != 0:
            sys.exit(proc.returncode)
    else:
        print(f"Running test {unit['pkg_name']} ({unit['target_name']}): {exe}", flush=True)
        proc = subprocess.run([exe], cwd=str(manifest_dir), env=env)
        if proc.returncode != 0:
            sys.exit(proc.returncode)

    pathlib.Path(args.out).write_text("ok\n")


def cmd_run_doctest(args):
    unit = json.load(open(args.unit_json))
    manifest_dir = pathlib.Path(args.manifest_dir).resolve()
    cwd = pathlib.Path(args.cwd).resolve() if args.cwd else manifest_dir
    src_file = manifest_dir / unit["src_rel"]
    try:
        src_arg = os.path.relpath(src_file, cwd)
    except ValueError:
        src_arg = str(src_file)

    env = os.environ.copy()
    env.update(common_cargo_env(unit, args.rustc, args.cargo, args.rustdoc, manifest_dir))

    build_meta = None
    if args.build_meta:
        build_meta = json.load(open(args.build_meta))
        env["OUT_DIR"] = build_meta["out_dir"]
        for ek, ev in build_meta.get("rustc_env", {}).items():
            env[ek] = ev

    rustdoc_args = [
        "--crate-name",
        unit["crate_name"],
        f"--edition={unit['edition']}",
        "--test",
        src_arg,
        "--test-run-directory",
        str(manifest_dir),
    ]
    if unit["is_proc_macro"]:
        rustdoc_args += ["--crate-type", "proc-macro", "--extern", "proc_macro"]
    if not unit["host"] and not unit["is_proc_macro"] and args.target:
        rustdoc_args += ["--target", args.target]
    if args.linker:
        rustdoc_args += ["-C", f"linker={args.linker}"]

    for feat in unit["features"]:
        rustdoc_args += ["--cfg", f'feature="{feat}"']

    for spec in args.direct_extern:
        lhs, meta_path = spec.split("=", 1)
        extern_name, noprelude_s = lhs.rsplit(":", 1)
        noprelude = noprelude_s == "1"
        dep_meta = json.load(open(meta_path))
        artifact_path = (
            dep_meta.get("proc_macro_path")
            or dep_meta.get("rlib_path")
            or dep_meta.get("rmeta_path")
        )
        if not artifact_path:
            continue
        prefix = "noprelude:" if noprelude else ""
        rustdoc_args += ["--extern", f"{prefix}{extern_name}={artifact_path}"]

    seen_dirs = set()
    for d in args.dep_dir:
        if d not in seen_dirs:
            seen_dirs.add(d)
            rustdoc_args += ["-L", f"dependency={d}"]

    seen_search = set()
    if build_meta:
        for cfg in build_meta.get("cfgs", []):
            rustdoc_args += ["--cfg", cfg]
        for ls in build_meta.get("link_search", []):
            if ls not in seen_search:
                seen_search.add(ls)
                rustdoc_args += ["-L", ls]
        for ll in build_meta.get("link_libs", []):
            rustdoc_args += ["-l", ll]
    for ls in collect_native_search(args.transitive_build_meta):
        if ls not in seen_search:
            seen_search.add(ls)
            rustdoc_args += ["-L", ls]

    print(f"Running doctests {unit['pkg_name']} ({unit['crate_name']})", flush=True)
    proc = subprocess.run([args.rustdoc] + rustdoc_args, cwd=str(cwd), env=env)
    if proc.returncode != 0:
        sys.exit(proc.returncode)

    pathlib.Path(args.out).write_text("ok\n")


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_bs = sub.add_parser("run-build-script")
    p_bs.add_argument("--unit-json", required=True)
    p_bs.add_argument("--script-unit-meta", required=True)
    p_bs.add_argument("--manifest-dir", required=True)
    p_bs.add_argument("--rustc", required=True)
    p_bs.add_argument("--cargo", required=True)
    p_bs.add_argument("--rustdoc", required=True)
    p_bs.add_argument("--target", required=True)
    p_bs.add_argument("--linker", default="")
    p_bs.add_argument("--rustflags", default="")
    p_bs.add_argument("--dep-build-meta", action="append", default=[])
    p_bs.add_argument("--out", required=True)

    p_c = sub.add_parser("compile")
    p_c.add_argument("--unit-json", required=True)
    p_c.add_argument("--manifest-dir", required=True)
    p_c.add_argument("--cwd", default="")
    p_c.add_argument("--rustc", required=True)
    p_c.add_argument("--sysroot", default="")
    p_c.add_argument("--cargo", required=True)
    p_c.add_argument("--rustdoc", required=True)
    p_c.add_argument("--target", required=True)
    p_c.add_argument("--linker", default="")
    p_c.add_argument("--rustflags", default="")
    p_c.add_argument("--link-rustflags", default="")
    p_c.add_argument("--build-meta", default="")
    p_c.add_argument("--direct-extern", action="append", default=[])
    p_c.add_argument("--dep-dir", action="append", default=[])
    p_c.add_argument("--transitive-build-meta", action="append", default=[])
    p_c.add_argument("--bin-dep", action="append", default=[])
    p_c.add_argument("--use-rustc-wrapper", action="store_true")
    p_c.add_argument("--out", required=True)

    p_t = sub.add_parser("run-test")
    p_t.add_argument("--unit-json", required=True)
    p_t.add_argument("--test-unit-meta", required=True)
    p_t.add_argument("--manifest-dir", required=True)
    p_t.add_argument("--workspace-root", required=True)
    p_t.add_argument("--rustc", required=True)
    p_t.add_argument("--cargo", required=True)
    p_t.add_argument("--rustdoc", required=True)
    p_t.add_argument("--build-meta", default="")
    p_t.add_argument("--bin-dep", action="append", default=[])
    p_t.add_argument("--nextest", default="")
    p_t.add_argument("--out", required=True)

    p_dt = sub.add_parser("run-doctest")
    p_dt.add_argument("--unit-json", required=True)
    p_dt.add_argument("--manifest-dir", required=True)
    p_dt.add_argument("--cwd", default="")
    p_dt.add_argument("--rustc", required=True)
    p_dt.add_argument("--cargo", required=True)
    p_dt.add_argument("--rustdoc", required=True)
    p_dt.add_argument("--target", required=True)
    p_dt.add_argument("--linker", default="")
    p_dt.add_argument("--build-meta", default="")
    p_dt.add_argument("--direct-extern", action="append", default=[])
    p_dt.add_argument("--dep-dir", action="append", default=[])
    p_dt.add_argument("--transitive-build-meta", action="append", default=[])
    p_dt.add_argument("--out", required=True)

    args = parser.parse_args()
    if args.cmd == "run-build-script":
        cmd_run_build_script(args)
    elif args.cmd == "compile":
        cmd_compile(args)
    elif args.cmd == "run-test":
        cmd_run_test(args)
    elif args.cmd == "run-doctest":
        cmd_run_doctest(args)


if __name__ == "__main__":
    main()
