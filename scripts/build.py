#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Deterministic, zero-dependency source builder & drift checker for video-downloader.

Maintains clean modular sources under `src/` while keeping standalone root
`downloader.ps1` / `gui_downloader.ps1` (required by Windows BAT launcher,
PS 5.1 single-file GitHub self-updater, rollback U->7, and AST tests) and
`chrome-extension/` / `firefox-extension/` in sync.

Usage:
  python scripts/build.py           # regenerate all outputs
  python scripts/build.py --check   # fail with non-zero exit if any output drifted
"""

import argparse
import hashlib
import json
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent

WINDOWS_SHARED_PARTS: List[str] = [
    "src/windows/shared/10_network_paths.ps1",
    "src/windows/shared/20_process_media.ps1",
    "src/windows/shared/30_subtitles_ass.ps1",
]

WINDOWS_TARGETS: Dict[str, Dict[str, object]] = {
    "downloader.ps1": {
        "encoding": "utf-8-sig",
        "newline": "\r\n",
        "parts": [
            "src/windows/downloader/00_env_state.ps1",
            *WINDOWS_SHARED_PARTS,
            "src/windows/downloader/10_utils.ps1",
            "src/windows/downloader/20_updater.ps1",
            "src/windows/downloader/30_cookies.ps1",
            "src/windows/downloader/40_formats.ps1",
            "src/windows/downloader/50_winforms_ui.ps1",
            "src/windows/downloader/60_download_engine.ps1",
            "src/windows/downloader/65_burn_pipeline.ps1",
            "src/windows/downloader/70_menus_tools.ps1",
            "src/windows/downloader/80_migration.ps1",
            "src/windows/downloader/90_menus_main.ps1",
        ],
    },
    "gui_downloader.ps1": {
        "encoding": "utf-8-sig",
        "newline": "\r\n",
        "parts": [
            "src/windows/gui/00_header_env.ps1",
            *WINDOWS_SHARED_PARTS,
            "src/windows/gui/05_gui_helpers.ps1",
            "src/windows/gui/10_xaml_ui.ps1",
            "src/windows/gui/20_theme_tracks.ps1",
            "src/windows/gui/30_probe_queue.ps1",
            "src/windows/gui/40_ipc_loop_events.ps1",
        ],
    },
}


def _read_lf_text(path: Path) -> str:
    raw = path.read_text(encoding="utf-8-sig")
    return raw.replace("\r\n", "\n").replace("\r", "\n")


def render_windows_target(repo_root: Path, spec: Dict[str, object]) -> bytes:
    chunks: List[str] = []
    for rel in spec["parts"]:  # type: ignore[index]
        part_path = repo_root / str(rel)
        if not part_path.is_file():
            raise FileNotFoundError(f"Missing Windows source module: {part_path}")
        txt = _read_lf_text(part_path)
        if chunks and not chunks[-1].endswith("\n"):
            chunks.append("\n")
        chunks.append(txt)
    combined = "".join(chunks)
    nl = str(spec["newline"])
    if nl != "\n":
        combined = combined.replace("\n", nl)
    return combined.encode(str(spec["encoding"]))


def build_all(repo_root: Path, check_only: bool = False) -> Tuple[int, List[str]]:
    messages: List[str] = []
    drifted = 0

    for rel_out, spec in WINDOWS_TARGETS.items():
        out_path = repo_root / rel_out
        expected = render_windows_target(repo_root, spec)
        sha = hashlib.sha256(expected).hexdigest()[:12]
        if check_only:
            actual = out_path.read_bytes() if out_path.is_file() else b""
            if actual != expected:
                drifted += 1
                messages.append(
                    f"[DRIFT] {rel_out}: disk={len(actual)}B vs built={len(expected)}B (sha={sha})"
                )
            else:
                messages.append(f"[OK] {rel_out}: {len(expected)} bytes (sha={sha})")
        else:
            out_path.parent.mkdir(parents=True, exist_ok=True)
            out_path.write_bytes(expected)
            messages.append(f"[BUILT] {rel_out}: {len(expected)} bytes (sha={sha})")

    return (1 if drifted else 0), messages


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Build or verify generated sources for video-downloader")
    parser.add_argument("--repo", default=str(REPO_ROOT), help="Repository root path")
    parser.add_argument("--check", action="store_true", help="Verify generated outputs match src/ without modifying disk")
    args = parser.parse_args(argv)

    code, messages = build_all(Path(args.repo).resolve(), check_only=args.check)
    for msg in messages:
        print(msg)
    return code


if __name__ == "__main__":
    raise SystemExit(main())
