"""push-image.sh in a scratch git repo, with `aws` and `docker` replaced by stubs that log calls."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / ".github" / "scripts" / "push-image.sh"

# Tags that exist are listed in $STUBS/tags; without that file, every call fails (no registry).
AWS = r"""#!/usr/bin/env bash
echo "aws $*" >> "$STUBS/calls"
case "$2" in
  batch-get-image)
    [ -f "$STUBS/tags" ] || { echo RepositoryNotFoundException >&2; exit 254; }
    if [[ "$*" == *"length(images)"* ]]; then
      tag="$(sed -E 's/.*imageTag=([^ ]+).*/\1/' <<< "$*")"
      grep -cx "$tag" "$STUBS/tags" || true
    else
      echo '{"imageManifest": "the-manifest", "imageManifestMediaType": "the-type"}'
    fi ;;
  get-login-password) echo password ;;
esac
"""
DOCKER = """#!/usr/bin/env bash
if [ "$1" = login ]; then cat > /dev/null; fi # the password
echo "docker $*" >> "$STUBS/calls"
"""


class PushImageTest(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.stubs, self.repo = Path(scratch.name, "stubs"), Path(scratch.name, "repo")
        self.stubs.mkdir()
        self.repo.mkdir()
        for name, text in (("aws", AWS), ("docker", DOCKER)):
            (self.stubs / name).write_text(text)
            (self.stubs / name).chmod(0o755)
        self.git("init", "-q")
        self.before = self.commit("app/main.py", "one")

    def git(self, *args):
        identity = ["-c", "user.name=test", "-c", "user.email=test@example.test"]
        command = ["git", *identity, *args]
        return subprocess.run(command, cwd=self.repo, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, path, text):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text)
        self.git("add", "-A")
        self.git("commit", "-qm", "change")
        return self.git("rev-parse", "HEAD")

    def push(self, sha, tags, before=None):
        """Runs the script for `sha`; returns its exit code and the aws and docker calls it made."""
        if tags is not None:
            (self.stubs / "tags").write_text("".join(f"{tag}\n" for tag in tags))
        env = {
            **os.environ,
            "PATH": f"{self.stubs}:{os.environ['PATH']}",
            "STUBS": str(self.stubs),
            "IMAGE": "app",
            "IMAGE_PATHS": "app shared",
            "REGISTRY": "registry.test",
            "BEFORE": self.before if before is None else before,
            "GITHUB_REPOSITORY": "org/project",
            "GITHUB_SHA": sha,
            "GITHUB_STEP_SUMMARY": str(self.stubs / "summary"),
        }
        run = subprocess.run(
            ["bash", str(SCRIPT)],
            cwd=self.repo,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
        calls = self.stubs / "calls"
        return run.returncode, calls.read_text() if calls.exists() else ""

    def assertBuilt(self, calls, sha):
        self.assertIn("docker buildx build", calls)
        self.assertIn(f"--file app/Dockerfile --tag registry.test/project-app:{sha} .", calls)
        self.assertNotIn("put-image", calls)

    def test_builds_when_an_input_changed(self):
        sha = self.commit("app/main.py", "two")
        code, calls = self.push(sha, tags=[self.before])
        self.assertEqual(code, 0)
        self.assertBuilt(calls, sha)

    def test_tags_the_previous_image_again_when_no_input_changed(self):
        sha = self.commit("README.md", "words")
        code, calls = self.push(sha, tags=[self.before])
        self.assertEqual(code, 0)
        self.assertNotIn("docker buildx", calls)
        self.assertIn(
            f"put-image --repository-name project-app --image-tag {sha} "
            "--image-manifest the-manifest --image-manifest-media-type the-type",
            calls,
        )

    def test_builds_when_the_previous_commit_has_no_image(self):
        sha = self.commit("README.md", "words")
        code, calls = self.push(sha, tags=[])
        self.assertEqual(code, 0)
        self.assertBuilt(calls, sha)

    def test_builds_when_the_previous_commit_is_unknown(self):
        sha = self.commit("README.md", "words")
        for before in ("", "0" * 40):  # started by hand; a branch's first push
            with self.subTest(before=before):
                code, calls = self.push(sha, tags=[self.before], before=before)
                self.assertEqual(code, 0)
                self.assertBuilt(calls, sha)

    def test_does_nothing_when_the_commit_has_an_image(self):
        code, calls = self.push(self.before, tags=[self.before])
        self.assertEqual(code, 0)
        self.assertNotIn("docker buildx", calls)
        self.assertNotIn("put-image", calls)

    def test_fails_when_the_registry_cant_be_read(self):
        code, calls = self.push(self.before, tags=None)
        self.assertNotEqual(code, 0)
        self.assertNotIn("docker buildx", calls)


if __name__ == "__main__":
    unittest.main()
