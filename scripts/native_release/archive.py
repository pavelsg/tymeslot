#!/usr/bin/env python3
"""Verify native release archive contents and assemble canonical checksum manifests."""

import argparse
import gzip
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import struct
import sys
import tarfile

NUMBER = r"(?:0|[1-9][0-9]{0,8})"
VERSION = rf"v{NUMBER}\.{NUMBER}\.{NUMBER}"
NATIVE_VERSION = rf"{VERSION}(?:-fork\.[1-9][0-9]{{0,8}})?"
PREFIX = r"[a-z][a-z0-9-]{0,47}"
MACHINES = {"amd64": 62, "arm64": 183}
ARCHIVE_NAME = re.compile(rf"(?P<prefix>{PREFIX})_(?P<version>{NATIVE_VERSION})_linux_(?P<arch>amd64|arm64)\.tar\.gz")
TOP_FILES = {"LICENSE", "COPYRIGHT", "TRADEMARK.md"}
FORBIDDEN = {
    ".env", ".erlang.cookie", ".postgres_password", ".secret_key_base", ".data_encryption_key",
    "node_modules", ".git", "erl_crash.dump", "COOKIE",
}
MAX_COMPRESSED = 512 * 1024 * 1024
MAX_EXPANDED = 768 * 1024 * 1024
MAX_MEMBERS = 16_000


class CountingReader:
    """Count the actual gzip expansion including tar headers and padding."""

    def __init__(self, source):
        """Measure decompressed bytes read from the given gzip stream."""
        self.source = source
        self.size = 0

    def read(self, size):
        """Enforce the total expansion limit as bytes are read."""
        data = self.source.read(size)
        self.size += len(data)
        if self.size > MAX_EXPANDED:
            raise ValueError("native archive exceeds its expanded size limit")
        return data


def checksum_line(path: Path) -> bytes:
    """Return the standard sha256sum record for an exact release basename."""
    if path.stat().st_size > MAX_COMPRESSED:
        raise ValueError("native archive exceeds its compressed size limit")
    with path.open("rb") as handle:
        checksum = hashlib.file_digest(handle, "sha256").hexdigest()
    return f"{checksum}  {path.name}\n".encode("ascii")


def require_checksum(path: Path) -> bytes:
    """Verify the archive against the independent producer's exact sidecar."""
    expected = checksum_line(path)
    with path.with_name(path.name + ".sha256").open("rb") as handle:
        if handle.read(len(expected) + 1) != expected:
            raise ValueError("invalid or mismatched native archive checksum")
    return expected


def validate_member(member: tarfile.TarInfo, directories: set[str], roots: set[str]) -> None:
    """Require normalized ordinary entries below the approved release roots."""
    name = member.name
    parts = PurePosixPath(name).parts
    if (not parts or name != "/".join(parts) or name.startswith("/") or
            any(part == ".." or part in FORBIDDEN or part.startswith(".env.") for part in parts) or
            any(ord(char) < 32 or ord(char) == 127 for char in name) or "\\" in name or
            parts[0] not in roots or (parts[0] in TOP_FILES and (len(parts) != 1 or not member.isfile()))):
        raise ValueError("unexpected path in native release archive")
    if len(parts) > 1 and str(PurePosixPath(name).parent) not in directories:
        raise ValueError("native archive member appears before its parent directory")
    if (member.type not in (tarfile.DIRTYPE, tarfile.REGTYPE) or member.sparse is not None or
            member.pax_headers or member.uid or member.gid or member.mtime or
            member.mode & 0o7000 or member.size < 0 or member.size > MAX_EXPANDED or
            (member.isdir() and member.size != 0)):
        raise ValueError("unsafe or unnormalized native archive member")


def verify(path: Path) -> dict:
    """Check checksum, safe layout, required executables, and bundled ELF architecture."""
    parsed = ARCHIVE_NAME.fullmatch(path.name)
    if not parsed:
        raise ValueError("unexpected native release archive name")
    require_checksum(path)
    prefix, version, arch = parsed.group("prefix", "version", "arch")
    release_dir = f"releases/{version[1:]}"
    tyme_dir = f"lib/tymeslot-{version[1:].partition('-fork.')[0]}"
    seen, directories, executables, erts_dirs = set(), set(), set(), set()
    roots = {"bin", "lib", "releases"} | TOP_FILES
    binary_machines = {}
    with gzip.open(path, "rb") as compressed:
        source = CountingReader(compressed)
        with tarfile.open(fileobj=source, mode="r|") as archive:
            for member in archive:
                root = member.name.partition("/")[0]
                if re.fullmatch(r"erts-[0-9]+(?:\.[0-9]+)+", root):
                    erts_dirs.add(root)
                    roots.add(root)
                validate_member(member, directories, roots)
                if member.name in seen or len(seen) == MAX_MEMBERS:
                    raise ValueError("native archive has duplicate entries or too many members")
                seen.add(member.name)
                if member.isdir():
                    directories.add(member.name)
                if member.isfile() and member.mode & 0o111:
                    executables.add(member.name)
                    if member.name.endswith("/bin/beam.smp"):
                        with archive.extractfile(member) as binary:
                            header = binary.read(20)
                        if len(header) != 20 or header[:6] != b"\x7fELF\x02\x01":
                            raise ValueError("bundled BEAM is not a 64-bit little-endian ELF")
                        binary_machines[member.name] = struct.unpack_from("<H", header, 18)[0]
        while source.read(1024 * 1024):
            pass
    if len(erts_dirs) != 1:
        raise ValueError("expected one bundled ERTS directory")
    erts = next(iter(erts_dirs))
    required_exec = {"bin/tymeslot", *(f"{erts}/bin/{name}" for name in ("erl", "erlexec", "beam.smp", "epmd"))}
    required_paths = TOP_FILES | {
        "releases/start_erl.data", f"{release_dir}/env.sh", f"{release_dir}/start.boot",
        f"{tyme_dir}/ebin/tymeslot.app", f"{tyme_dir}/priv/static/cache_manifest.json",
        f"{tyme_dir}/priv/static/assets/app.css", f"{tyme_dir}/priv/static/embed.js",
    }
    if (not required_paths <= seen - directories or not required_exec <= executables or
            binary_machines != {f"{erts}/bin/beam.smp": MACHINES[arch]}):
        raise ValueError("native release is missing required content or has the wrong architecture")
    return {
        "architecture": arch, "archive": path.name, "compressed_bytes": path.stat().st_size,
        "expanded_tar_bytes": source.size, "members": len(seen), "required_executables": sorted(required_exec),
        "release_version": version[1:], "package_prefix": prefix,
    }


def bundle(path: Path, version: str, prefix: str, *, check: bool) -> None:
    """Create or compare the checksum manifest in amd64, arm64 order."""
    if not re.fullmatch(NATIVE_VERSION, version) or not re.fullmatch(PREFIX, prefix):
        raise ValueError("invalid distribution prefix or version")
    archives = [path / f"{prefix}_{version}_linux_{arch}.tar.gz" for arch in MACHINES]
    sums = path / "SHA256SUMS"
    if check:
        expected = b"".join(checksum_line(archive) for archive in archives)
        with sums.open("rb") as handle:
            if handle.read(len(expected) + 1) != expected:
                raise ValueError("qualified archives disagree with SHA256SUMS")
    else:
        expected = b"".join(require_checksum(archive) for archive in archives)
        sums.write_bytes(expected)


def main() -> int:
    """Run the verification or checksum bundle operation."""
    parser = argparse.ArgumentParser(description=__doc__)
    operations = parser.add_subparsers(dest="operation", required=True)
    operations.add_parser("verify").add_argument("archive", type=Path)
    bundler = operations.add_parser("bundle")
    bundler.add_argument("directory", type=Path)
    bundler.add_argument("version")
    bundler.add_argument("prefix")
    bundler.add_argument("--check", action="store_true")
    args = parser.parse_args()
    try:
        if args.operation == "verify":
            print(json.dumps(verify(args.archive), sort_keys=True))
        else:
            bundle(args.directory, args.version, args.prefix, check=args.check)
    except (ValueError, OSError, EOFError, tarfile.TarError) as error:
        # Avoid displaying raw archive members or contents in CI diagnostics.
        message = str(error) if isinstance(error, ValueError) else type(error).__name__
        print(f"Native release verification failed: {message}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
