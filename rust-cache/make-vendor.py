"""Assemble a Cargo vendor directory in parallel from fetchurl tarballs + git dirs.

Used inside `autoGraphDrv` so `cargo metadata` and `cargo --unit-graph` can
plan the build without running `rustPlatform.importCargoLock`'s ~400 separate
per-crate unpack derivations whenever `Cargo.lock` changes.
"""

import concurrent.futures
import json
import os
import pathlib
import sys
import tarfile


def unpack_registry(entry, dest):
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(entry["tarball"], "r:gz") as tf:
        members = tf.getmembers()
        for m in members:
            parts = pathlib.PurePosixPath(m.name).parts
            if len(parts) <= 1:
                continue
            rel = pathlib.PurePosixPath(*parts[1:])
            if rel.is_absolute() or ".." in rel.parts:
                continue
            target = dest / rel
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif m.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                src = tf.extractfile(m)
                if src is not None:
                    with open(target, "wb") as out:
                        out.write(src.read())
            elif m.issym():
                target.parent.mkdir(parents=True, exist_ok=True)
                try:
                    os.symlink(m.linkname, target)
                except FileExistsError:
                    pass
    (dest / ".cargo-checksum.json").write_text(
        json.dumps({"files": {}, "package": entry["checksum"]})
    )


def main():
    plan = json.load(open(sys.argv[1]))
    vendor_dir = pathlib.Path(sys.argv[2])
    cargo_config_path = pathlib.Path(sys.argv[3])
    vendor_dir.mkdir(parents=True, exist_ok=True)
    cargo_config_path.parent.mkdir(parents=True, exist_ok=True)

    workers = max(1, min(32, int(os.environ.get("NIX_BUILD_CORES", "4")) * 2))
    registry = plan.get("registry", [])
    used_names = set()
    tasks = []
    for i, entry in enumerate(registry):
        base = f"{entry['name']}-{entry['version']}"
        if base in used_names:
            base = f"{base}-{i}"
        used_names.add(base)
        tasks.append((entry, vendor_dir / base))
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        futs = [ex.submit(unpack_registry, entry, dest) for entry, dest in tasks]
        for f in futs:
            f.result()

    config_lines = [
        "[source.crates-io]",
        'replace-with = "vendored-sources"',
        "",
        "[source.vendored-sources]",
        f'directory = "{vendor_dir}"',
        "",
    ]
    seen_sources = set()
    for i, g in enumerate(plan.get("git", [])):
        dest = vendor_dir / f"{g['name']}-{g['version']}"
        if dest.exists() or dest.is_symlink():
            dest = vendor_dir / f"{g['name']}-{g['version']}-git-{i}"
        os.symlink(g["dir"], dest)
        cfg_file = pathlib.Path(g["dir"]) / ".cargo-config"
        if cfg_file.is_file():
            text = cfg_file.read_text()
            header = next(
                (l.strip() for l in text.splitlines() if l.strip().startswith("[source.")),
                g["source"],
            )
            if header not in seen_sources:
                seen_sources.add(header)
                config_lines.append(text.rstrip())
                config_lines.append("")

    cargo_config_path.write_text("\n".join(config_lines))


if __name__ == "__main__":
    main()
