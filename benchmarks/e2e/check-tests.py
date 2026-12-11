#!/usr/bin/env python3
"""Compare upstream test names and outcomes separately from build timings."""

import argparse
import collections
import json
import os
import pathlib
import re
import subprocess

NIX_FILE = pathlib.Path(__file__).resolve().with_name("default.nix")
TEST = re.compile(r"^(?:[^>]+> )?test (.+) \.\.\. (ok|FAILED|ignored)(?:,.*)?$", re.M)


def parse(log):
    return collections.Counter(TEST.findall(log))


def read_nix_test_logs(lane, command, cwd, env):
    # A repeated invocation can substitute an already-executed test result.
    # Read its recorded execution logs, not an empty successful build log.
    query = [
        "nix",
        "eval",
        "--impure",
        "--option",
        "impure-env",
        "",
        *command[command.index("--file") : -1],
    ]
    if lane == "direct":
        query += [
            "--json",
            "testDirect.checks",
            "--apply",
            "map (check: check.drvPath)",
        ]
    else:
        query += ["--raw", "testCrane.drvPath"]
    try:
        result = subprocess.check_output(query, cwd=cwd, env=env, text=True)
        drvs = json.loads(result) if lane == "direct" else [result.strip()]
        return "\n".join(
            subprocess.check_output(["nix", "log", drv], cwd=cwd, env=env, text=True)
            for drv in drvs
        )
    except subprocess.CalledProcessError:
        return None


def main(root, jobs, workloads, lanes, legacy):
    env = dict(
        os.environ,
        CARGO_HOME=str(root / "cargo-home"),
        CARGO_INCREMENTAL="0",
        RUST_TEST_THREADS=str(jobs),
    )
    for key in (
        "RUSTC_WRAPPER",
        "RUSTC_WORKSPACE_WRAPPER",
        "CARGO_ENCODED_RUSTFLAGS",
        "RUSTFLAGS",
    ):
        env.pop(key, None)
    suffix = "-legacy" if legacy else ""
    if legacy:
        env["__CARGO_TEMPORARY_BUILD_DIR_NEW_LAYOUT_OPT_OUT"] = "1"
    summary_file = root / f"tests{suffix}.json"
    summary = json.loads(summary_file.read_text()) if summary_file.exists() else {}
    failed = False
    for workload in workloads:
        commands = {
            "cargo": [
                "cargo",
                "test",
                "--offline",
                "--locked",
                "--no-fail-fast",
                "--jobs",
                str(jobs),
                "--target",
                "x86_64-unknown-linux-gnu",
                "--profile",
                "rdt-bench",
                "--package",
                workload,
            ],
        }
        for lane, attr in [("crane", "testCrane"), ("direct", "testDirect")]:
            commands[lane] = [
                "nix",
                "build",
                "--impure",
                "--no-link",
                "--keep-going",
                "-L",
                "--option",
                "impure-env",
                "",
                "--max-jobs",
                str(jobs),
                "--cores",
                str(jobs),
                "--file",
                str(NIX_FILE),
                "--argstr",
                "root",
                str(root),
                "--argstr",
                "workload",
                workload,
                "--arg",
                "jobs",
                str(jobs),
                "--arg",
                "legacyTestLayout",
                "true" if legacy else "false",
                attr,
            ]
        control_log = root / "logs" / f"{workload}-cargo-tests{suffix}.log"
        control = parse(control_log.read_text()) if "cargo" not in lanes else None
        current = summary.setdefault(workload, {})
        for lane, command in commands.items():
            if lane not in lanes:
                continue
            print(f"checking upstream tests: {workload} {lane}", flush=True)
            cwd = (
                root / "sources" / workload / "base"
                if lane == "cargo"
                else NIX_FILE.parent
            )
            log = root / "logs" / f"{workload}-{lane}-tests{suffix}.log"
            with log.open("w") as stream:
                proc = subprocess.run(
                    command,
                    cwd=cwd,
                    env={**env, "CARGO_TARGET_DIR": str(root / f"test-target{suffix}")},
                    stdout=stream,
                    stderr=subprocess.STDOUT,
                )
            executed = log.read_text()
            if lane != "cargo" and not proc.returncode:
                prior_log = read_nix_test_logs(lane, command, cwd, env)
                if prior_log and parse(prior_log):
                    log.with_suffix(".recorded.log").write_text(prior_log)
                    executed = prior_log
            tests = parse(executed)
            if lane == "cargo":
                control = tests
            counts = collections.Counter()
            for (_, outcome), count in tests.items():
                counts[outcome] += count
            result = {"status": proc.returncode, "counts": dict(counts)}
            failed |= bool(proc.returncode or not tests)
            if lane != "cargo":
                result["matches_cargo"] = control == tests and bool(tests)
                result["missing_tests"] = sum((control - tests).values())
                result["different_or_extra_tests"] = sum((tests - control).values())
                result["missing_examples"] = [
                    test for test, _ in (control - tests).most_common(8)
                ]
                result["different_or_extra_examples"] = [
                    test for test, _ in (tests - control).most_common(8)
                ]
                failed |= not result["matches_cargo"]
            if lane == "direct":
                crane_log = root / "logs" / f"{workload}-crane-tests{suffix}.log"
                if crane_log.with_suffix(".recorded.log").exists():
                    crane_log = crane_log.with_suffix(".recorded.log")
                if crane_log.exists():
                    result["matches_crane"] = parse(
                        crane_log.read_text()
                    ) == tests and bool(tests)
            current[lane] = result
            print(json.dumps(result), flush=True)
            summary_file.write_text(json.dumps(summary, indent=2) + "\n")
    return int(failed)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=pathlib.Path)
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--legacy-layout", action="store_true")
    parser.add_argument(
        "--workloads",
        nargs="+",
        choices=("ripgrep", "just"),
        default=("ripgrep", "just"),
    )
    parser.add_argument(
        "--lanes",
        nargs="+",
        choices=("cargo", "crane", "direct"),
        default=("cargo", "crane", "direct"),
    )
    args = parser.parse_args()
    raise SystemExit(
        main(
            args.root.resolve(),
            args.jobs,
            args.workloads,
            args.lanes,
            args.legacy_layout,
        )
    )
