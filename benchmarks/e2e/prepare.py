#!/usr/bin/env python3
"""Fetch pinned sources and create controlled, content-distinct edit variants."""

import argparse
import io
import pathlib
import re
import subprocess
import tarfile

PINS = {
    "ripgrep": (
        "BurntSushi/ripgrep",
        "14.1.1",
        "4649aa9700619f94cf9c66876e9549d83420e16c",
        "crates/core/main.rs",
    ),
    "just": (
        "casey/just",
        "1.40.0",
        "679a9403ac29d7fc9045285453e58e2534d98d8d",
        "src/main.rs",
    ),
    "crane": (
        "ipetkov/crane",
        "v0.23.0",
        "4b6527687cfd20da3c2ef8287e01b74c2d6c705b",
        None,
    ),
}


def prepare(root):
    for name, (repo, tag, sha, main) in PINS.items():
        checkout = root / name
        if not checkout.exists():
            subprocess.run(
                [
                    "git",
                    "-c",
                    "advice.detachedHead=false",
                    "clone",
                    "--quiet",
                    "--depth=1",
                    "--branch",
                    tag,
                    f"https://github.com/{repo}.git",
                    str(checkout),
                ],
                check=True,
            )
        actual = subprocess.check_output(
            ["git", "-C", checkout, "rev-parse", "HEAD"], text=True
        ).strip()
        if actual != sha:
            raise RuntimeError(f"{name}: expected {sha}, got {actual}")
        if main is None:
            continue
        archive = subprocess.check_output(["git", "-C", checkout, "archive", sha])
        for marker in range(4):
            variant = "base" if marker == 0 else f"edit{marker}"
            dest = root / "sources" / name / variant
            dest.mkdir(parents=True, exist_ok=True)
            with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
                # Upstream uses symlinks only for distribution/docs in these
                # fixtures. Give all lanes the same symlink-free build input.
                tar.extractall(
                    dest,
                    [member for member in tar if not member.issym()],
                    filter="data",
                )
            manifest = dest / "Cargo.toml"
            with manifest.open("a") as file:
                file.write(
                    '\n[profile.rdt-bench]\ninherits = "release"\n'
                    "debug = 0\nlto = false\ncodegen-units = 1\nincremental = false\n"
                )
            entry = dest / main
            text, count = re.subn(
                r"^(fn main\(\).*?\{)",
                r'\1\n    if std::env::var_os("RDT_BENCH_MARK").is_some() {\n'
                f'        println!("rdt-edit-{marker}");\n        std::process::exit(0);\n    }}',
                entry.read_text(),
                count=1,
                flags=re.M,
            )
            if count != 1:
                raise RuntimeError(f"could not instrument {entry}")
            entry.write_text(text)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=pathlib.Path)
    args = parser.parse_args()
    prepare(args.root.resolve())
