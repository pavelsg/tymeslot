"""Exercise the publication boundary with recorded Git and GitHub responses."""

import os
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import archive as native


@unittest.skipUnless(all(shutil.which(tool) for tool in ("jq", "sha256sum")), "requires the publishing runner tools")
class PublishTest(unittest.TestCase):
    """Test draft creation and exact asset verification without remote writes."""

    def setUp(self):
        """Set up the two qualified archive identities and disposable command stubs."""
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dist = self.root / "dist"
        self.dist.mkdir()
        tools = self.root / "bin"
        tools.mkdir()
        self.version = "v1.2.3"
        self.prefix = "fixture-scheduling"
        self.url = "https://github.com/pavelsg/tymeslot/releases/tag/untagged-fixture"
        for arch in native.MACHINES:
            path = self.dist / f"{self.prefix}_{self.version}_linux_{arch}.tar.gz"
            path.write_bytes(arch.encode())
            path.with_name(path.name + ".sha256").write_bytes(native.checksum_line(path))
        native.bundle(self.dist, self.version, self.prefix, check=False)
        digests = [native.checksum_line(path).decode().split() for path in (
            *sorted(self.dist.glob("*.tar.gz")), self.dist / "SHA256SUMS"
        )]
        self.assets = [{"digest": f"sha256:{digest}", "name": name, "state": "uploaded"}
                       for digest, name in digests]
        for name, script in {
            "git": '''#!/usr/bin/env bash
set -eu
if [[ $1 == -C ]]; then shift 2; fi
case $1 in
  rev-parse) printf '%s\\n' "$GITHUB_SHA" ;;
  merge-base) [[ $4 == "${APPROVED_BRANCH:-refs/remotes/origin/main}" ]] ;;
  ls-remote) printf '%s\\trefs/tags/%s\\n' "${REMOTE_SHA:-$GITHUB_SHA}" "$GITHUB_REF_NAME" ;;
  *) exit 88 ;;
esac
''',
            "gh": '''#!/usr/bin/env bash
set -eu
if [[ $1 == release && $2 == view ]]; then
  exit "${RELEASE_VIEW_EXIT:-1}"
elif [[ $1 == release && $2 == create ]]; then
  if [[ ${EXPECT_PRERELEASE:-} == yes ]]; then
    case " $* " in *' --prerelease '*) ;; *) exit 89 ;; esac
  fi
  printf '%s\\n' draft >> "$TEST_CALLS"
  printf '%s\\n' "$DRAFT_URL"
elif [[ $1 == api && $2 == --paginate ]]; then
  printf '%s\\n' "$DRAFT_JSON"
elif [[ $1 == api && $2 == repos/pavelsg/tymeslot/releases/42/assets ]]; then
  printf '%s\\n' "$ASSET_JSON"
elif [[ $1 == api && $2 == --method && $3 == PATCH && $4 == repos/pavelsg/tymeslot/releases/42 ]]; then
  printf '%s\\n' publish >> "$TEST_CALLS"
  printf '%s\\n' true
else
  exit 88
fi
''',
        }.items():
            path = tools / name
            path.write_text(script)
            path.chmod(0o755)
        self.calls = self.root / "calls"
        self.env = os.environ | {
            "PATH": f"{tools}:{os.environ['PATH']}", "GITHUB_REPOSITORY": "pavelsg/tymeslot",
            "GITHUB_EVENT_NAME": "push", "GITHUB_REF_TYPE": "tag", "GITHUB_REF_NAME": self.version,
            "GITHUB_REF": f"refs/tags/{self.version}", "GITHUB_SHA": "a" * 40,
            "PUBLISH_APPROVAL": f"immutable:{self.prefix}", "TEST_CALLS": str(self.calls),
            "DRAFT_URL": self.url,
            "DRAFT_JSON": json.dumps([{"id": 42, "tag_name": self.version, "html_url": self.url, "draft": True}]),
            "ASSET_JSON": json.dumps(self.assets),
        }

    def publish(self, **overrides):
        """Invoke the real publication script with isolated command responses."""
        release = Path(__file__).resolve().parent
        return subprocess.run(
            [release / "publish.sh", self.dist, self.version, self.prefix], cwd=release.parent.parent,
            env=self.env | overrides, capture_output=True, check=False,
        )

    def test_publishes_exact_verified_draft(self):
        result = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(self.calls.read_text(), "draft\npublish\n")

    def test_rejects_wrong_repository_missing_approval_and_moved_tag(self):
        for overrides in ({"GITHUB_REPOSITORY": "Tymeslot/tymeslot"}, {"PUBLISH_APPROVAL": ""},
                          {"REMOTE_SHA": "b" * 40}, {"RELEASE_VIEW_EXIT": "0"}):
            with self.subTest(overrides=overrides):
                self.assertNotEqual(self.publish(**overrides).returncode, 0)
                self.assertFalse(self.calls.exists())

    def test_does_not_publish_when_uploaded_assets_disagree(self):
        self.assets[0]["digest"] = "sha256:" + "b" * 64
        result = self.publish(ASSET_JSON=json.dumps(self.assets))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls.read_text(), "draft\n")

    def test_publishes_fork_version_from_base_maintenance_branch(self):
        base = self.version
        tag = base + "-fork.2"
        for path in self.dist.glob("*.tar.gz"):
            renamed = path.rename(path.with_name(path.name.replace(base, tag)))
            renamed.with_name(renamed.name + ".sha256").write_bytes(native.checksum_line(renamed))
        native.bundle(self.dist, tag, self.prefix, check=False)
        digests = [native.checksum_line(path).decode().split() for path in (
            *sorted(self.dist.glob("*.tar.gz")), self.dist / "SHA256SUMS"
        )]
        assets = [{"digest": f"sha256:{digest}", "name": name, "state": "uploaded"}
                  for digest, name in digests]
        self.version = tag
        result = self.publish(
            GITHUB_REF_NAME=tag, GITHUB_REF=f"refs/tags/{tag}", EXPECT_PRERELEASE="yes",
            APPROVED_BRANCH="refs/remotes/origin/release/v1.2",
            DRAFT_JSON=self.env["DRAFT_JSON"].replace(base, tag), ASSET_JSON=json.dumps(assets),
        )
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(self.calls.read_text(), "draft\npublish\n")


if __name__ == "__main__":
    unittest.main()
