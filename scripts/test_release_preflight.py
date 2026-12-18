import importlib.util
import pathlib
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("preflight", pathlib.Path(__file__).with_name("release_preflight.py"))
preflight = importlib.util.module_from_spec(spec)
spec.loader.exec_module(preflight)


def release(tag, prerelease=False, draft=False, published_at="2026-12-01T00:00:00Z"):
    return {
        "tag_name": tag,
        "prerelease": prerelease,
        "draft": draft,
        "published_at": published_at,
    }


class ReleasePreflightTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        (self.root / "docs" / "releases").mkdir(parents=True)
        self.write_notes("v6.0.2", "## 本次更新\n\n- 测试\n")

    def tearDown(self):
        self.tmp.cleanup()

    def write_notes(self, tag, content):
        (self.root / "docs" / "releases" / f"{tag}.md").write_text(content, encoding="utf-8")

    def validate(self, tag, release_type, releases=()):
        return preflight.validate_release(tag, release_type, list(releases), self.root)

    def assertRejects(self, tag, release_type, releases=(), fragment=None):
        with self.assertRaises(preflight.ReleasePreflightError) as context:
            self.validate(tag, release_type, releases)
        if fragment:
            self.assertIn(fragment, str(context.exception))

    def test_stable_tag_requires_explicit_release(self):
        self.write_notes("v1.2.3", "## 本次更新\n\n- test\n")
        self.assertRejects("v1.2.3", "pre-release", fragment="必须显式选择 release")
        self.assertEqual(self.validate("v1.2.3", "release"), "stable")

    def test_prerelease_tag_requires_pre_release(self):
        self.write_notes("v1.2.4-rc.1", "## 本次更新\n\n- test\n")
        self.assertRejects("v1.2.4-rc.1", "release", fragment="必须选择 pre-release")
        self.assertEqual(self.validate("v1.2.4-rc.1", "pre-release"), "preview")

    def test_tag_format_policy(self):
        for tag in ("v1.2.3", "v0.1.0-rc.10", "v5.3.0-alpha.2", "v9.9.9-beta.1"):
            self.write_notes(tag, "## 本次更新\n\n- valid\n")
            self.assertTrue(preflight.validate_tag(tag), tag)
        for tag in (
            "1.2.3",
            "v1.2",
            "v01.2.3",
            "v1.2.3-rc.01",
            "v1.2.3-alpha",
            "v1.2.3-rc.1.2",
            "v1.2.3+meta",
            "v1.2.3-RC.1",
        ):
            self.assertFalse(preflight.validate_tag(tag), tag)
            with self.assertRaises(preflight.ReleasePreflightError):
                preflight.validate_release(tag, "pre-release", [], self.root)

    def test_notes_missing_or_empty(self):
        self.assertRejects("v1.2.3", "release", fragment="缺少中文版本说明")
        self.write_notes("v1.2.3", "  \n")
        self.assertRejects("v1.2.3", "release", fragment="版本说明为空")

    def test_preview_channel_blocks_higher_stable(self):
        self.write_notes("v6.1.0-rc.1", "## 本次更新\n\n- test\n")
        self.assertRejects(
            "v6.1.0-rc.1",
            "pre-release",
            [release("v6.1.0")],
            fragment="目标通道 preview",
        )
        self.assertEqual(
            self.validate("v6.1.0-rc.1", "pre-release", [release("v6.0.1")]),
            "preview",
        )

    def test_stable_channel_ignores_higher_preview(self):
        self.write_notes("v6.0.2", "## 本次更新\n\n- test\n")
        self.assertEqual(
            self.validate(
                "v6.0.2",
                "release",
                [release("v6.0.1"), release("v6.1.0-rc.1", prerelease=True)],
            ),
            "stable",
        )

    def test_old_tag_rerun_is_rejected(self):
        self.write_notes("v5.3.0-rc.16", "## 本次更新\n\n- test\n")
        self.write_notes("v6.0.1", "## 本次更新\n\n- test\n")
        self.assertRejects(
            "v5.3.0-rc.16",
            "pre-release",
            [release("v6.0.1")],
            fragment="禁止发布或重跑旧 tag",
        )
        self.assertRejects(
            "v6.0.1",
            "release",
            [release("v6.0.2")],
            fragment="禁止发布或重跑旧 tag",
        )

    def test_same_tag_recovery_allowed_without_newer(self):
        self.write_notes("v6.0.2", "## 本次更新\n\n- test\n")
        self.assertEqual(
            self.validate("v6.0.2", "release", [release("v6.0.2"), release("v6.0.1")]),
            "stable",
        )
        self.assertRejects(
            "v6.0.2",
            "release",
            [release("v6.0.2"), release("v6.0.3")],
            fragment="禁止发布或重跑旧 tag",
        )

    def test_drafts_and_malformed_releases_do_not_block(self):
        self.assertEqual(
            self.validate(
                "v6.0.2",
                "release",
                [
                    release("v6.0.3", draft=True),
                    release("v9.9.9", published_at=""),
                    release("not-a-version"),
                ],
            ),
            "stable",
        )

    def test_github_flag_prerelease_is_respected_for_stable(self):
        self.assertEqual(
            self.validate("v6.0.2", "release", [release("v6.0.3", prerelease=True)]),
            "stable",
        )
        self.write_notes("v6.1.0-rc.1", "## 本次更新\n\n- test\n")
        self.assertRejects(
            "v6.1.0-rc.1",
            "pre-release",
            [release("v6.1.0", prerelease=True)],
        )


if __name__ == "__main__":
    unittest.main()
