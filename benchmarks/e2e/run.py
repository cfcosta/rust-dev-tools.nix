#!/usr/bin/env python3
"""Run release builds sequentially and validate the resulting CLI binaries."""

import argparse
import json
import os
import pathlib
import re
import shutil
import subprocess
import time

NIX_FILE = pathlib.Path(__file__).resolve().with_name("default.nix")
TARGET = "x86_64-unknown-linux-gnu"
PROFILE = "rdt-bench"
WORKLOADS = {
    "ripgrep": ("rg", "crates/core/main.rs", "pcre2"),
    "just": ("just", "src/main.rs", "clap/string"),
}
LANES = ("cargo", "sccache", "crane", "direct")


def text_command(args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def verify(executable, workload, marker, feature, cwd, env):
    env = env.copy()
    env.pop("RDT_BENCH_MARK", None)
    env.pop("RIPGREP_CONFIG_PATH", None)
    env.pop("JUST_JUSTFILE", None)
    observed = text_command([executable, "--version"], env=env)
    expected_version = "ripgrep 14.1.1" if workload == "ripgrep" else "just 1.40.0"
    if observed.splitlines()[0] != expected_version:
        raise RuntimeError(f"version mismatch: {observed!r}")
    if workload == "ripgrep" and feature and "PCRE2 10.43 is available" not in observed:
        raise RuntimeError(f"expected ripgrep's bundled PCRE2 10.43: {observed!r}")
    result = text_command([executable], env={**env, "RDT_BENCH_MARK": "1"})
    if result != f"rdt-edit-{marker}":
        raise RuntimeError(f"stale application output: {result!r}")
    if workload == "ripgrep":
        flags = ["--pcre2", "bench(?=-ok)"] if feature else ["^bench-ok$"]
        result = text_command(
            [executable, "--no-config", *flags], input="wrong\nbench-ok\n", env=env
        )
        expected = "bench-ok"
    else:
        (cwd / "justfile").write_text("default:\n    @echo bench-ok\n")
        result = text_command(
            [executable, "--justfile", cwd / "justfile", "--no-dotenv"],
            cwd=cwd,
            env=env,
        )
        expected = "bench-ok"
    if result != expected:
        raise RuntimeError(f"CLI output mismatch: {result!r}")
    return {"marker": marker, "version": observed, "output": result}


def counters(lane, stdout, stderr):
    if lane in ("cargo", "sccache"):
        messages = [
            json.loads(line) for line in stdout.splitlines() if line.startswith("{")
        ]
        artifacts = [m for m in messages if m.get("reason") == "compiler-artifact"]
        return {
            "cargo_compiled": sum(not m["fresh"] for m in artifacts),
            "cargo_fresh": sum(m["fresh"] for m in artifacts),
        }
    if lane == "direct":
        built = re.findall(r"^building '([^']+)'", stderr, re.M)
        names = [pathlib.Path(path).name.split("-", 1)[1] for path in built]
        return {
            "compile_units": sum(
                name.startswith("crate-") and not name.startswith("crate-source-")
                for name in names
            ),
            "source_unpacks": sum(name.startswith("crate-source-") for name in names),
            "build_script_runs": sum(
                name.startswith("rust-build-run-") for name in names
            ),
            "graph_plans": sum("-cargo-graph.drv" in d for d in built),
            "nix_builds": len(built),
        }
    return {
        "cargo_compiled": len(re.findall(r">\s+Compiling ", stderr)),
        "dependency_stage_built": bool(
            re.search(r"^building '.*-deps-.*'", stderr, re.M)
        ),
    }


def main(args):
    root = args.root.resolve()
    root.mkdir(parents=True, exist_ok=True)
    logs = root / "logs"
    logs.mkdir(exist_ok=True)
    results = root / "results.jsonl"
    recorded = {}
    if results.exists():
        if not args.resume:
            raise RuntimeError("results already exist; use a fresh root or --resume")
        for line in results.read_text().splitlines():
            row = json.loads(line)
            recorded[row["workload"], row["lane"], row["phase"], row["index"]] = row
    env = os.environ.copy()
    for k in list(env):
        if k.startswith(("CARGO_", "RUSTC_", "SCCACHE_")) or k in (
            "RUSTFLAGS",
            "RUSTDOCFLAGS",
        ):
            env.pop(k)
    cargo_home = root / "cargo-home"
    env.update(
        CARGO_HOME=str(cargo_home),
        CARGO_INCREMENTAL="0",
        SCCACHE_DIR=str(root / "sccache"),
        SCCACHE_SERVER_UDS=str(root / "sccache.sock"),
    )
    for name in ("cargo", "rustc", "sccache"):
        if not shutil.which(name):
            raise RuntimeError(
                f"{name} unavailable; enter the benchmark devShell first"
            )
    timings = shutil.which("time")
    if not timings:
        raise RuntimeError("GNU time required")
    (root / "metadata.json").write_text(
        json.dumps(
            {
                "cargo": text_command(["cargo", "--version"], env=env),
                "rustc": text_command(["rustc", "-vV"], env=env),
                "sccache": text_command(["sccache", "--version"], env=env),
                "nix": text_command(["nix", "--version"]),
                "jobs": args.jobs,
                "platform": text_command(["uname", "-sm"]),
            },
            indent=2,
        )
        + "\n"
    )

    def measure(workload, lane, phase, index=0, marker=0, feature=False):
        prev = recorded.get((workload, lane, phase, index))
        if prev and (prev["status"] == 0 or phase != "sccache-replay"):
            return prev["status"] == 0
        binary, main_file, feature_flag = WORKLOADS[workload]
        label = f"{workload}-{lane}-{phase}-{index}"
        if prev:
            label += f"-retry-{time.time_ns()}"
        base = root / "sources" / workload
        variant = "base" if marker == 0 else f"edit{marker}"
        running_env = env.copy()
        if workload == "ripgrep" and feature:
            running_env["PCRE2_SYS_STATIC"] = "1"
        worktree = root / "cargo-work" / workload / lane
        if lane in ("cargo", "sccache"):
            target = root / "target" / workload / lane
            running_env["CARGO_TARGET_DIR"] = str(target)
            if lane == "sccache":
                running_env["RUSTC_WRAPPER"] = shutil.which("sccache")
            if phase == "cold":
                if target.exists() or worktree.exists():
                    raise RuntimeError(
                        f"{label}: refusing to label existing artifacts cold"
                    )
                shutil.copytree(base / "base", worktree)
            if phase == "sccache-replay":
                shutil.rmtree(target)
            if phase in ("edit", "sccache-replay"):
                shutil.copyfile(base / variant / main_file, worktree / main_file)
            cmd = [
                "cargo",
                "build",
                "--offline",
                "--locked",
                "--target",
                TARGET,
                "--profile",
                PROFILE,
                "--package",
                workload,
                "--jobs",
                str(args.jobs),
                "--message-format=json",
            ]
            if feature:
                cmd.extend(["--features", feature_flag])
            cwd = worktree
            executable = target / TARGET / PROFILE / binary
        else:
            cmd = [
                "nix",
                "build",
                "--impure",
                "--no-link",
                "--print-out-paths",
                "-L",
                "--option",
                "impure-env",
                "",
                "--max-jobs",
                str(args.jobs),
                "--cores",
                str(args.jobs),
                "--file",
                str(NIX_FILE),
                "--argstr",
                "root",
                str(root),
                "--argstr",
                "workload",
                workload,
                "--argstr",
                "variant",
                variant,
                "--argstr",
                "scenario",
                "feature" if feature else "base",
                "--arg",
                "jobs",
                str(args.jobs),
                lane,
            ]
            cwd = NIX_FILE.parent
            executable = None

        print(f"running {label}", flush=True)
        stats_file = logs / f"{label}.time"
        started = time.monotonic()
        run = subprocess.run(
            [timings, "-f", "%e %U %S %M", "-o", stats_file, *cmd],
            cwd=cwd,
            env=running_env,
            capture_output=True,
            text=True,
        )
        elapsed = time.monotonic() - started
        (logs / f"{label}.stdout").write_text(run.stdout)
        (logs / f"{label}.stderr").write_text(run.stderr)
        record = {
            "workload": workload,
            "lane": lane,
            "phase": phase,
            "index": index,
            "marker": marker,
            "feature": feature,
            "seconds": round(elapsed, 3),
            "status": run.returncode,
            **counters(lane, run.stdout, run.stderr),
        }
        if lane in ("cargo", "sccache"):
            record["process_peak_rss_kib"] = int(
                stats_file.read_text().splitlines()[-1].split()[-1]
            )
        if run.returncode == 0:
            if executable is None:
                executable = (
                    pathlib.Path(run.stdout.strip().splitlines()[-1]) / "bin" / binary
                )
            try:
                record.update(verify(executable, workload, marker, feature, root, env))
                record["executable"] = str(executable)
            except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
                record["status"] = 1
                record["verification_error"] = str(error)
        with results.open("a") as file:
            file.write(json.dumps(record) + "\n")
        print(json.dumps(record), flush=True)
        return record["status"] == 0

    for workload in args.workloads:
        base = root / "sources" / workload / "base"
        subprocess.run(
            ["cargo", "fetch", "--locked", "--target", TARGET],
            cwd=base,
            env=env,
            check=True,
        )
    failed = False
    for workload in args.workloads:
        for lane in args.lanes:
            if not measure(workload, lane, "cold"):
                failed = True
                continue
            for index in range(1, args.noops + 1):
                if not measure(workload, lane, "noop", index):
                    failed = True
                    break
            last_marker = 0
            for marker in range(1, args.edits + 1):
                if not measure(workload, lane, "edit", marker, marker):
                    failed = True
                    break
                last_marker = marker
            if last_marker == args.edits:
                failed |= not measure(
                    workload, lane, "feature", marker=last_marker, feature=True
                )
            if lane == "sccache":
                failed |= not measure(workload, lane, "sccache-replay")
                subprocess.run(
                    ["sccache", "--show-stats"],
                    env=env,
                    stdout=(logs / f"{workload}-sccache-stats.txt").open("w"),
                    check=True,
                )
    return int(failed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=pathlib.Path)
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument(
        "--workloads", nargs="+", choices=WORKLOADS, default=list(WORKLOADS)
    )
    parser.add_argument("--lanes", nargs="+", choices=LANES, default=list(LANES))
    parser.add_argument("--noops", type=int, default=5)
    parser.add_argument("--edits", type=int, choices=range(4), default=3)
    raise SystemExit(main(parser.parse_args()))
