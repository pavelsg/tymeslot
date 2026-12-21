"""Exercise native archive and checksum verification without building BEAM."""

import gzip
from io import BytesIO
from pathlib import Path
import struct
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import patch

import archive as native


class ArchiveTest(unittest.TestCase):
    """Use small ustar fixtures that exercise the production verifier."""

    def setUp(self):
        """Create a fresh bundle directory and a valid arm64 package fixture."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.path = self.directory / "tymeslot_v1.2.3_linux_arm64.tar.gz"
        self.release = Path(__file__).parent

    def make_archive(self, *, extra=(), machine=183, skip=(), release_version="1.2.3"):
        """Build a fixture with explicit member names, types and executable modes."""
        tree = {
            "bin/tymeslot": b"launcher", "releases/start_erl.data": f"17.1.2 {release_version}".encode(),
            f"releases/{release_version}/env.sh": b"env", f"releases/{release_version}/start.boot": b"boot",
            "lib/tymeslot-1.2.3/ebin/tymeslot.app": b"app",
            "lib/tymeslot-1.2.3/priv/static/cache_manifest.json": b"{}",
            "lib/tymeslot-1.2.3/priv/static/assets/app.css": b"css",
            "lib/tymeslot-1.2.3/priv/static/embed.js": b"js",
            "erts-17.1.2/bin/erl": b"erl", "erts-17.1.2/bin/erlexec": b"erlexec",
            "erts-17.1.2/bin/epmd": b"epmd", "erts-17.1.2/bin/beam.smp": (
                b"\x7fELF\x02\x01" + b"\x00" * 12 + struct.pack("<H", machine)
            ),
        } | dict.fromkeys(native.TOP_FILES, b"notice")
        directories = {str(parent) for name in tree for parent in Path(name).parents if parent != Path(".")}
        with self.path.open("wb") as compressed, gzip.GzipFile(fileobj=compressed, mode="wb", mtime=0) as data:
            with tarfile.open(fileobj=data, mode="w|", format=tarfile.USTAR_FORMAT) as tar:
                for name in sorted(directories | set(tree)):
                    if name in skip:
                        continue
                    info = tarfile.TarInfo(name)
                    if name in directories:
                        info.type = tarfile.DIRTYPE
                        info.mode = 0o755
                        tar.addfile(info)
                    else:
                        info.size = len(tree[name])
                        info.mode = 0o755 if name.startswith(("bin/", "erts-")) else 0o644
                        tar.addfile(info, BytesIO(tree[name]))
                for info in extra:
                    tar.addfile(info)
        self.sidecar(self.path)

    @staticmethod
    def sidecar(path):
        """Write the checksum sidecar expected by a consumer."""
        path.with_name(path.name + ".sha256").write_bytes(native.checksum_line(path))

    def test_verifies_metrics_and_architecture(self):
        self.make_archive()
        info = native.verify(self.path)
        self.assertEqual(info["architecture"], "arm64")
        self.assertEqual(info["compressed_bytes"], self.path.stat().st_size)
        self.assertEqual(info["expanded_tar_bytes"], len(gzip.decompress(self.path.read_bytes())))
        self.assertIn("bin/tymeslot", info["required_executables"])

    def test_internal_tag_has_its_own_release_version_and_keeps_base_app_version(self):
        self.path = self.directory / "tymeslot_v1.2.3-fork.1_linux_arm64.tar.gz"
        self.make_archive(release_version="1.2.3-fork.1")
        self.assertEqual(native.verify(self.path)["release_version"], "1.2.3-fork.1")
        other = self.path.with_name(self.path.name.replace("arm64", "amd64"))
        other.write_bytes(b"first builder archive")
        self.sidecar(other)
        native.bundle(self.directory, "v1.2.3-fork.1", "tymeslot", check=False)
        native.bundle(self.directory, "v1.2.3-fork.1", "tymeslot", check=True)
        self.make_archive()
        with self.assertRaisesRegex(ValueError, "required content"):
            native.verify(self.path)

    def test_rejects_archive_damage_and_wrong_sidecar_basename(self):
        self.make_archive()
        with self.path.open("ab") as archive:
            archive.write(b"corrupt")
        with self.assertRaisesRegex(ValueError, "checksum"):
            native.verify(self.path)
        self.make_archive()
        sidecar = self.path.with_name(self.path.name + ".sha256")
        sidecar.write_bytes(sidecar.read_bytes().replace(b"arm64", b"amd64"))
        with self.assertRaisesRegex(ValueError, "checksum"):
            native.verify(self.path)

    def test_rejects_secrets_unsafe_paths_links_and_duplicates(self):
        names = ["releases/COOKIE", "lib/.env", "lib/../escape", "/etc/passwd", "bin/tymeslot"]
        link = tarfile.TarInfo("lib/link")
        link.type = tarfile.SYMTYPE
        link.linkname = "../bin/tymeslot"
        for entry in [*(tarfile.TarInfo(name) for name in names), link]:
            with self.subTest(entry=entry.name):
                self.make_archive(extra=[entry])
                with self.assertRaises(ValueError):
                    native.verify(self.path)

    def test_rejects_wrong_arch_and_missing_executable(self):
        self.make_archive(machine=62)
        with self.assertRaisesRegex(ValueError, "architecture"):
            native.verify(self.path)
        self.make_archive(skip=("bin/tymeslot",))
        with self.assertRaisesRegex(ValueError, "required"):
            native.verify(self.path)

    def test_rejects_exceeding_expansion_and_member_limits(self):
        self.make_archive()
        with patch.object(native, "MAX_EXPANDED", 64), self.assertRaisesRegex(ValueError, "expanded"):
            native.verify(self.path)
        with patch.object(native, "MAX_MEMBERS", 2), self.assertRaisesRegex(ValueError, "members"):
            native.verify(self.path)

    def test_validates_both_sidecars_then_compares_bundle(self):
        self.make_archive()
        other = self.path.with_name(self.path.name.replace("arm64", "amd64"))
        other.write_bytes(b"first builder archive")
        with self.assertRaises(FileNotFoundError):
            native.bundle(self.directory, "v1.2.3", "tymeslot", check=False)
        self.sidecar(other)
        native.bundle(self.directory, "v1.2.3", "tymeslot", check=False)
        self.assertEqual((self.directory / "SHA256SUMS").read_bytes(),
                         native.checksum_line(other) + native.checksum_line(self.path))
        native.bundle(self.directory, "v1.2.3", "tymeslot", check=True)
        other.write_bytes(b"unqualified replacement")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            native.bundle(self.directory, "v1.2.3", "tymeslot", check=True)

    def test_invalid_tags_fail_before_build_or_bundle(self):
        for tag in ("1.2.3", "v01.2.3", "v1.2.3-beta", "v1.2", "v1.2.3\n",
                    "v1.2.3-fork.0", "v1.2.3-fork.01", "v1.2.3-fork.1000000000"):
            with self.subTest(tag=tag):
                result = subprocess.run([self.release / "package.sh", tag, self.directory], capture_output=True)
                self.assertEqual(result.returncode, 2)
                with self.assertRaisesRegex(ValueError, "version"):
                    native.bundle(self.directory, tag, "tymeslot", check=False)
                path = self.directory / f"tymeslot_{tag}_linux_arm64.tar.gz"
                with self.assertRaisesRegex(ValueError, "archive name"):
                    native.verify(path)


if __name__ == "__main__":
    unittest.main()
