#!/usr/bin/env python3
"""Generate an ESign / AltStore / SideStore compatible apps.json source manifest."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate apps.json software source manifest for iOS IPA releases."
    )
    parser.add_argument("--repo", required=True, help="GitHub repository (owner/name)")
    parser.add_argument("--tag", required=True, help="Release tag (e.g. v2.0.7)")
    parser.add_argument("--version", required=True, help="App version (e.g. 2.0.7)")
    parser.add_argument("--ipa", required=True, type=Path, help="Path to the .ipa file")
    parser.add_argument("--output", required=True, type=Path, help="Output apps.json path")
    parser.add_argument(
        "--notes-file",
        type=Path,
        default=None,
        help="Optional release notes markdown file",
    )
    return parser.parse_args()


def load_release_notes(notes_file: Path | None, version: str) -> str:
    if notes_file is None or not notes_file.is_file():
        return f"MoviePilot {version} (OmniHub iOS)"
    text = notes_file.read_text(encoding="utf-8").strip()
    if not text:
        return f"MoviePilot {version} (OmniHub iOS)"
    return text[:2000]


def main() -> int:
    args = parse_args()
    if not args.ipa.is_file():
        raise FileNotFoundError(f"IPA file not found: {args.ipa}")

    owner = args.repo.split("/", 1)[0]
    ipa_name = args.ipa.name
    ipa_size = args.ipa.stat().st_size
    now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    download_url = f"https://github.com/{args.repo}/releases/download/{args.tag}/{ipa_name}"
    source_url = f"https://github.com/{args.repo}/releases/latest/download/apps.json"
    icon_url = f"https://raw.githubusercontent.com/{args.repo}/main/shared/assets/brand/AppIcon.png"
    notes = load_release_notes(args.notes_file, args.version)

    manifest = {
        "name": "MoviePilot OmniHub",
        "identifier": "com.viaberry.mp-app",
        "sourceURL": source_url,
        "apps": [
            {
                "name": "MoviePilot",
                "bundleIdentifier": "com.moviepilot.app",
                "developerName": owner,
                "version": args.version,
                "versionDate": now_iso,
                "versionDescription": notes,
                "downloadURL": download_url,
                "localizedDescription": "MoviePilot v2 原生客户端（集成 OmniHub 115 / PanSou 资源搜与转存）",
                "iconURL": icon_url,
                "size": ipa_size,
                "versions": [
                    {
                        "version": args.version,
                        "date": now_iso,
                        "localizedDescription": notes,
                        "downloadURL": download_url,
                        "size": ipa_size,
                    }
                ],
            }
        ],
    }

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
