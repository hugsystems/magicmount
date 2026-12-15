"""Offline release checks. No external commands or credentials required."""
import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"
RELEASE = (WORKFLOWS / "release.yml").read_text(encoding="utf-8")


class WorkflowTests(unittest.TestCase):
    def test_version_does_not_leak_into_unsigned_build(self):
        before_signing, signing = RELEASE.split("- name: Build, sign, notarize")
        self.assertNotIn('echo "VERSION=$VERSION" >> "$GITHUB_ENV"', before_signing)
        self.assertIn('echo "version=$VERSION" >> "$GITHUB_OUTPUT"', before_signing)
        self.assertIn('VERSION: ${{ steps.version.outputs.version }}', signing.split("run:")[0])

    def test_release_only_merged_main_or_manual(self):
        self.assertIn("push:\n    branches: [main]", RELEASE)
        self.assertIn('commits/$GITHUB_SHA/pulls', RELEASE)
        self.assertIn("needs.gate.outputs.publish == 'true'", RELEASE)
        self.assertIn('RELEASE_SHA: ${{ github.sha }}', RELEASE)
        self.assertIn('if [ "$GITHUB_EVENT_NAME" = push ]; then', RELEASE)
        self.assertIn('id: publish\n        env:\n          VERSION: ${{ steps.version.outputs.version }}', RELEASE)
        self.assertIn("github.ref == 'refs/heads/main'", RELEASE)
        self.assertIn("workflow_dispatch:", RELEASE)
        self.assertIn("queue: max", RELEASE)
        self.assertNotIn("pull_request.head", RELEASE)
        self.assertNotRegex(RELEASE, r"(?m)^\s*(pull_request_target|pull_request):")
        self.assertIn('target_commitish="$RELEASE_SHA"', RELEASE)
        self.assertIn('VERSION: ${{ needs.release.outputs.version }}', RELEASE)
        self.assertNotRegex(RELEASE, r"release delete|--cleanup-tag|git push .*--delete|-X DELETE")

    def test_gate_requires_exact_merge_in_this_repo(self):
        import json
        import sys
        code = textwrap.dedent(RELEASE.split("python3 -c '", 1)[1].split("' >>", 1)[0])
        base = {"ref": "main", "repo": {"full_name": "test/repo"}}
        pr = dict(merged_at="2026-01-01", merge_commit_sha="merge", base=base)
        for pages, expected in [([[], [pr]], "true"), ([[]], "false"),
                                ([[dict(pr, merged_at=None)]], "false"),
                                ([[dict(pr, merge_commit_sha="head")]], "false"),
                                ([[dict(pr, base=dict(base, ref="dev"))]], "false"),
                                ([[dict(pr, base=dict(base, repo={"full_name": "other/repo"}))]], "false")]:
            result = subprocess.run([sys.executable, "-c", code], text=True, check=True,
                                    input=json.dumps(pages), capture_output=True,
                                    env=dict(os.environ, GITHUB_SHA="merge", GITHUB_REPOSITORY="test/repo"))
            self.assertEqual(result.stdout.strip(), "publish=" + expected)

    def test_cask_is_independently_retryable_after_publication(self):
        self.assertIn("\n  cask:\n    needs: release", RELEASE)
        publish, sync = RELEASE.split("\n  cask:")
        self.assertIn("make_latest", publish)
        self.assertNotIn("git push", publish)
        self.assertIn("releases/latest", sync)
        self.assertLess(sync.index("Scripts/update_cask.py"), sync.index("git push"))

    def test_publish_only_after_both_uploads(self):
        step = RELEASE.split("id: publish\n")[1].split("run: |\n")[1].split("\n      - name:")[0]
        # No executable search path, credentials or network clients in the fixture.
        stubs = r"""
set -eo pipefail
export PATH=/nonexistent VERSION=1.1.0 GITHUB_REPOSITORY=test/repo RELEASE_SHA=test
export GITHUB_OUTPUT="$PWD/output"
shasum() { echo "fakehash  $4"; }
cut() { read -r hash rest; echo "$hash"; }
gh() {
  echo "$*" >&2
  case "$*" in
    *"tag_name=v1.1.0"*) echo 42 ;;
    *"/42/assets?name=MagicMount-1.1.0.zip"*) return 0 ;;
    *"/42/assets?name=appcast.xml"*) return "$UPLOAD_STATUS" ;;
    *"PATCH repos/test/repo/releases/42 "*) return 0 ;;
    *) return 99 ;;
  esac
}
"""
        bash = "C:/Program Files/Git/bin/bash.exe" if os.name == "nt" else "/bin/bash"
        for status in (7, 0):
            with self.subTest(status=status), tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
                (Path(tmp) / "build/release").mkdir(parents=True)
                env = {k: os.environ[k] for k in ("SystemRoot", "WINDIR") if k in os.environ}
                result = subprocess.run([bash, "--noprofile", "--norc"], cwd=tmp,
                                        input=stubs + textwrap.dedent(step), text=True,
                                        capture_output=True, env=dict(env, UPLOAD_STATUS=str(status)))
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertIn("assets?name=MagicMount-1.1.0.zip", result.stderr)
                self.assertIn("assets?name=appcast.xml", result.stderr)
                self.assertEqual("PATCH" in result.stderr, status == 0)
                self.assertEqual("id=42" in (Path(tmp) / "output").read_text(), status == 0)

    def test_feature_release_then_resume_patch_releases(self):
        from release_version import select_version
        self.assertEqual(select_version("v1.0.0", ""), "1.1.0")
        self.assertEqual(select_version("v1.1.0", ""), "1.1.1")
        self.assertEqual(select_version("v1.0.0", "1.2.0"), "1.2.0")

    def test_version_selection(self):
        from release_version import select_version
        self.assertEqual(select_version("v1.9.9", ""), "1.9.10")
        self.assertEqual(select_version("v1.9.9", "1.10.0"), "1.10.0")
        for invalid in ("1.9.9", "1.9.8", "2.0.0-beta", "1.09.10"):
            with self.assertRaises(ValueError):
                select_version("v1.9.9", invalid)
        with self.assertRaises(ValueError):
            select_version("unknown", "")

    def test_build_leaves_cask_alone(self):
        script = Path(__file__).with_name("release.sh").read_text(encoding="utf-8")
        self.assertNotIn("Casks/magicmount.rb", script)

    def test_sparkle_fixture_uses_real_updater_and_local_feed(self):
        fixture = Path(__file__).with_name("test_sparkle.py")
        self.assertTrue(fixture.exists(), "missing isolated Sparkle install test")
        script = fixture.read_text()
        for marker in ("127.0.0.1", "Updater.swift", "TemporaryDirectory", "codesign",
                       "CFBundleVersion", "SUPublicEDKey", "SUFeedURL", "appcast.xml"):
            self.assertIn(marker, script)
        self.assertNotIn("github.com", script)

    def test_ci(self):
        ci = WORKFLOWS / "ci.yml"
        self.assertTrue(ci.is_file(), "missing CI workflow")
        workflow = ci.read_text(encoding="utf-8")
        for marker in ("pull_request:", "push:", "branches: [main]", "macos-",
                       "swift test", "Scripts/build-app.sh", "contents: read",
                       "persist-credentials: false"):
            self.assertIn(marker, workflow)
        self.assertNotIn("secrets.", workflow)


class CaskTests(unittest.TestCase):
    def setUp(self):
        from update_cask import updated
        self.sha = "a" * 64
        self.cask = '  version "1.0.0"\n  sha256 "' + "b" * 64 + '"\n  auto_updates true\n'
        self.latest = dict(id=42, tag_name="v1.1.0", draft=False, prerelease=False,
                           published_at="2026-01-01", assets=[
                               dict(name="MagicMount-1.1.0.zip", state="uploaded", size=12,
                                    digest="sha256:" + self.sha),
                               dict(name="appcast.xml", state="uploaded", size=25)])
        self.sync = lambda cask: updated(cask, self.latest, "42", "1.1.0", self.sha)

    def test_idempotent(self):
        expected = self.cask.replace("1.0.0", "1.1.0").replace("b" * 64, self.sha)
        self.assertEqual(self.sync(self.cask), expected)
        self.assertEqual(self.sync(expected), expected)

    def test_wrong_release(self):
        for key, bad in dict(id=43, tag_name="v1.2.0", draft=True, prerelease=True,
                             published_at=None, assets=[]).items():
            with self.subTest(key=key):
                old = self.latest[key]
                self.latest[key] = bad
                with self.assertRaises(ValueError):
                    self.sync(self.cask)
                self.latest[key] = old

    def test_wrong_zip(self):
        self.latest["assets"][0]["digest"] = "sha256:" + "b" * 64
        with self.assertRaises(ValueError):
            self.sync(self.cask)

    def test_no_downgrade_or_replacement(self):
        for version in ("1.10.0", "1.1.0"):
            with self.assertRaises(ValueError):
                self.sync(self.cask.replace("1.0.0", version))


if __name__ == "__main__":
    unittest.main()
