"""Check a Git source archive as an independently fetched Baalloc dependency."""

import argparse
import gzip
import io
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile

PACKAGE_FILES = {
    "build.zig",
    "build.zig.zon",
    "LICENSE",
    "README.md",
    "docs/design.md",

    "src/baalloc.zig",
    "src/BlockAllocator.zig",
    "src/Demand.zig",
    "src/PagePool.zig",
    "src/ReservationQueue.zig",
    "src/SizeClassAllocator.zig",
    "src/FixedAllocator/InventoryGuard.zig",
    "src/FixedAllocator/tests.zig",
    "src/SizeClassAllocator/adapter.zig",
    "src/SizeClassAllocator/arena.zig",
    "src/SizeClassAllocator/backing_layout.zig",
    "src/SizeClassAllocator/batch.zig",
    "src/SizeClassAllocator/classes.zig",
    "src/SizeClassAllocator/direct.zig",
    "src/SizeClassAllocator/fixtures.zig",
    "src/SizeClassAllocator/recovery.zig",
    "src/SizeClassAllocator/slot_groups.zig",
    "src/SizeClassAllocator/snapshot.zig",
    "src/SizeClassAllocator/span_returns.zig",
    "src/SizeClassAllocator/spans.zig",
    "src/SizeClassAllocator/storage_model.zig",
    "src/direct_runs.zig",
    "src/return_stack.zig",
    "src/test_sync.zig",

    "examples/blocks.zig",
    "examples/cross_thread.zig",
    "examples/mixed_cross_thread.zig",
    "examples/mixed_size.zig",
    "examples/objects.zig",
    "examples/consumer/build.zig",
    "examples/consumer/build.zig.zon",
    "examples/consumer/main.zig",
}


def with_canaries(source: bytes) -> bytes:
    content = b"This file must not enter the package.\n"
    probe = io.BytesIO(source)
    with tarfile.open(fileobj=probe, mode="a") as bundle:
        existing = set(bundle.getnames())
        for name in (
            "not-in-package.txt",
            ".github/package-canary.txt",
            "examples/consumer/zig-pkg/package-canary.txt",
            "examples/consumer/zig-out/package-canary.txt",
            "examples/consumer/.zig-cache/package-canary.txt",
        ):
            if name in existing:
                raise SystemExit(f"source already contains package canary: {name}")
            entry = tarfile.TarInfo(name)
            entry.size = len(content)
            bundle.addfile(entry, io.BytesIO(content))
    return probe.getvalue()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "revision", nargs="?", default="HEAD", help="Git commit or tree"
    )
    parser.add_argument("--zig", default="zig", help="selected Zig 0.17.1 executable")
    args = parser.parse_args()
    executable = shutil.which(args.zig)
    if executable is None:
        raise SystemExit(f"compiler not found: {args.zig}")
    zig = str(Path(executable).resolve())
    root = Path(__file__).resolve().parents[2]
    tree = subprocess.check_output(
        ["git", "rev-parse", "--verify", "--end-of-options", args.revision + "^{tree}"],
        cwd=root,
        text=True,
    ).strip()
    version = subprocess.check_output([zig, "version"], text=True).strip()
    if version != "0.17.1":
        raise SystemExit(f"expected Zig 0.17.1, found {version}")
    data = subprocess.check_output(["git", "archive", "--format=tar", tree], cwd=root)
    with tarfile.open(fileobj=io.BytesIO(data)) as bundle:
        files: dict[str, bytes] = {}
        for entry in bundle.getmembers():
            if entry.name not in PACKAGE_FILES:
                continue
            if entry.name in files or not entry.isfile():
                raise SystemExit(f"expected one regular archive member for {entry.name}")
            member = bundle.extractfile(entry)
            if member is None:
                raise SystemExit(f"archive lacks bytes for {entry.name}")
            with member:
                files[entry.name] = member.read()
    missing = PACKAGE_FILES - files.keys()
    if missing:
        raise SystemExit(f"source tree lacks package files: {sorted(missing)}")

    with tempfile.TemporaryDirectory(prefix="baalloc-package-") as directory:
        scratch = Path(directory)
        source = scratch / "baalloc.tar.gz"
        probe = scratch / "probe.tar.gz"
        # Preserve every Git archive member and its metadata. Add canaries only in the probe.
        source.write_bytes(gzip.compress(data, mtime=0))
        probe.write_bytes(gzip.compress(with_canaries(data), mtime=0))
        hashes = [
            subprocess.check_output([zig, "fetch", path.as_uri()], text=True).strip()
            for path in (source, probe)
        ]
        if hashes[0] != hashes[1]:
            raise SystemExit("excluded files changed the package hash")
        package_hash = hashes[0]
        packages = scratch / "packages"
        fetch = [zig, "fetch", "--pkg-dir", str(packages)]
        consumer = scratch / "consumer"
        consumer.mkdir()
        subprocess.run([zig, "init", "--minimal"], cwd=consumer, check=True)
        for name in ("build.zig", "main.zig"):
            (consumer / name).write_bytes(files["examples/consumer/" + name])
        subprocess.run(
            [*fetch, "--save=baalloc", source.as_uri()],
            cwd=consumer,
            check=True,
        )
        fetched = packages / package_hash
        actual = {}
        for path in fetched.rglob("*"):
            if path.is_symlink():
                raise SystemExit(f"unexpected package symlink: {path.relative_to(fetched)}")
            if path.is_file():
                actual[path.relative_to(fetched).as_posix()] = path.read_bytes()
        missing = PACKAGE_FILES - actual.keys()
        extra = actual.keys() - PACKAGE_FILES
        changed = {name for name in actual.keys() & PACKAGE_FILES if actual[name] != files[name]}
        if missing or extra or changed:
            raise SystemExit(
                "fetched package mismatch\n"
                f"  missing: {sorted(missing)}\n"
                f"  unexpected: {sorted(extra)}\n"
                f"  changed bytes: {sorted(changed)}"
            )

        options = [
            "-Doptimize=safe",
            "-Dcpu=baseline",
            "--pkg-dir",
            str(packages),
            "-j2",
            "--seed=0",
            "--summary",
            "all",
        ]
        subprocess.run([zig, "build", "test", *options], cwd=consumer, check=True)
        subprocess.run(
            [
                zig,
                "build",
                "test",
                "examples",
                "docs",
                *options,
                "--prefix",
                str(scratch / "reference"),
            ],
            cwd=fetched,
            check=True,
        )
        print(f"Verified {package_hash}: {len(actual)} exact files; canaries excluded")


if __name__ == "__main__":
    main()
