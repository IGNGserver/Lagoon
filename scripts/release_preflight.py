#!/usr/bin/env python3
"""Validate a release tag, channel, notes and publication order before building.

Runs before signing material is injected. Uses the same SemVer ordering as
scripts/publish-update-feed.py so a release cannot be accepted by the
workflow while the update manifest classifies it differently.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path


def _load_feed_module():
    path = Path(__file__).with_name("publish-update-feed.py")
    spec = importlib.util.spec_from_file_location("lagoon_update_feed", path)
    if spec is None or spec.loader is None:
        raise RuntimeError("无法加载更新清单脚本")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_feed = _load_feed_module()

# Documented release format: stable vMAJOR.MINOR.PATCH, preview with alpha/beta/rc.N.
TAG_PATTERN = re.compile(
    r"^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-(alpha|beta|rc)\.(0|[1-9]\d*))?$"
)
RELEASE_TYPES = ("release", "pre-release")


class ReleasePreflightError(ValueError):
    """Raised when a release must not start or publish."""


def validate_tag(tag: str) -> bool:
    return bool(TAG_PATTERN.fullmatch(tag or ""))


def _is_prerelease_tag(tag: str) -> bool:
    match = TAG_PATTERN.fullmatch(tag or "")
    return bool(match and match.group(4))


def validate_release_type(tag: str, release_type: str) -> None:
    if release_type not in RELEASE_TYPES:
        raise ReleasePreflightError(f"未知发布类型：{release_type!r}")
    if _is_prerelease_tag(tag):
        if release_type != "pre-release":
            raise ReleasePreflightError(
                f"预发布 tag {tag} 必须选择 pre-release，禁止标记为正式版或 Latest"
            )
    elif release_type != "release":
        raise ReleasePreflightError(
            f"稳定版 tag {tag} 必须显式选择 release；默认的 pre-release 不允许发布稳定版"
        )


def validate_notes(tag: str, notes_root: Path = Path(".")) -> Path:
    notes = notes_root / "docs" / "releases" / f"{tag}.md"
    if not notes.is_file():
        raise ReleasePreflightError(f"缺少中文版本说明：docs/releases/{tag}.md")
    if not notes.read_text(encoding="utf-8").strip():
        raise ReleasePreflightError(f"中文版本说明为空：docs/releases/{tag}.md")
    return notes


def channel_name(release_type: str) -> str:
    return "stable" if release_type == "release" else "preview"


def validate_order(tag: str, release_type: str, releases) -> None:
    if not isinstance(releases, list):
        raise ReleasePreflightError("Releases 接口返回格式无效")
    target_key = _feed.version_key(tag)
    if target_key is None:
        raise ReleasePreflightError(f"版本号无法比较：{tag}")
    blocking = []
    for release in releases:
        if not isinstance(release, dict):
            continue
        if release.get("draft") or not release.get("published_at"):
            continue
        other_tag = release.get("tag_name") or ""
        if other_tag == tag:
            # Same-tag recovery is allowed only when no newer version exists in channel.
            continue
        other_key = _feed.version_key(other_tag)
        other_match = _feed.VERSION.fullmatch(other_tag)
        if other_key is None or other_match is None:
            continue
        other_prerelease = bool(release.get("prerelease")) or bool(other_match.group(4))
        if release_type == "release" and other_prerelease:
            continue
        if other_key >= target_key:
            blocking.append((other_tag, other_key))
    if blocking:
        blocking.sort(key=lambda item: item[1], reverse=True)
        highest = blocking[0][0]
        channel = channel_name(release_type)
        raise ReleasePreflightError(
            f"目标通道 {channel} 已有更高或相同版本 {highest}；"
            f"禁止发布或重跑旧 tag {tag}，请改发更高版本"
        )


def validate_release(tag: str, release_type: str, releases, notes_root: Path = Path(".")) -> str:
    if not validate_tag(tag):
        raise ReleasePreflightError(
            f"版本 tag 不符合 vMAJOR.MINOR.PATCH 或 vMAJOR.MINOR.PATCH-(alpha|beta|rc).N：{tag!r}"
        )
    validate_release_type(tag, release_type)
    validate_notes(tag, notes_root)
    validate_order(tag, release_type, releases)
    return channel_name(release_type)


def fetch_releases(repository: str, token: str):
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", repository or ""):
        raise ReleasePreflightError("GITHUB_REPOSITORY 格式无效")
    if not token:
        raise ReleasePreflightError("缺少 GH_TOKEN/GITHUB_TOKEN")
    releases = []
    for page in range(1, 101):
        query = urllib.parse.urlencode({"per_page": 100, "page": page})
        request = urllib.request.Request(
            f"https://api.github.com/repos/{repository}/releases?{query}",
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": f"Bearer {token}",
                "X-GitHub-Api-Version": "2022-11-28",
                "User-Agent": "lagoon-release-preflight",
            },
        )
        with urllib.request.urlopen(request, timeout=30) as response:
            batch = json.load(response)
        if not isinstance(batch, list):
            raise ReleasePreflightError("Releases 接口返回格式无效")
        releases.extend(batch)
        if len(batch) < 100:
            return releases
    raise ReleasePreflightError("Release 分页超过安全上限，拒绝继续")


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", default=os.environ.get("RELEASE_TAG", ""))
    parser.add_argument("--release-type", default=os.environ.get("RELEASE_TYPE", ""))
    parser.add_argument("--notes-root", default=".")
    parser.add_argument("--releases-json", help="离线校验时读取本地的 Release JSON 数组")
    args = parser.parse_args(argv)
    try:
        if args.releases_json:
            releases = json.loads(Path(args.releases_json).read_text(encoding="utf-8"))
        else:
            releases = fetch_releases(
                os.environ.get("GITHUB_REPOSITORY", ""),
                os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "",
            )
        channel = validate_release(
            args.tag,
            args.release_type,
            releases,
            Path(args.notes_root),
        )
    except (ReleasePreflightError, json.JSONDecodeError, OSError) as error:
        print(f"发布前置校验失败：{error}", file=sys.stderr)
        return 1
    print(f"发布前置校验通过：{args.tag} → {channel}（{args.release_type}）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
