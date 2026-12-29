#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Deterministic, zero-dependency source builder & drift checker for video-downloader.

Maintains clean modular sources under `src/` while keeping standalone root
`downloader.ps1` / `gui_downloader.ps1` (required by Windows BAT launcher,
PS 5.1 single-file GitHub self-updater, rollback U->7, and AST tests) and
`chrome-extension/` / `firefox-extension/` in sync.

Usage:
  python scripts/build.py                       # regenerate all outputs
  python scripts/build.py --check               # fail non-zero if any output drifted
  python scripts/build.py --target windows      # build/check Windows PS1 only
  python scripts/build.py --target extension    # build/check browser extensions only
"""

import argparse
import hashlib
import json
from pathlib import Path
from typing import Dict, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parent.parent

WINDOWS_SHARED_PARTS: List[str] = [
    "src/windows/shared/10_network_paths.ps1",
    "src/windows/shared/15_download_policy.ps1",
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
            "src/windows/downloader/60_download_runner.ps1",
            "src/windows/downloader/62_subtitle_burn.ps1",
            "src/windows/downloader/64_burn_pipeline.ps1",
            "src/windows/downloader/66_studio_download.ps1",
            "src/windows/downloader/68_batch_studio.ps1",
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
            "src/windows/gui/30_draft_probe.ps1",
            "src/windows/gui/34_queue_download.ps1",
            "src/windows/gui/38_subtitles_burn.ps1",
            "src/windows/gui/40_ipc_loop_events.ps1",
        ],
    },
}

EXTENSION_SHARED_FILES: Tuple[str, ...] = (
    "background.js",
    "content.js",
    "content.css",
    "popup.html",
    "popup.js",
    "popup.css",
    "icons/icon16.png",
    "icons/icon48.png",
    "icons/icon128.png",
)

EXTENSION_MANIFEST_ORDER: Tuple[str, ...] = (
    "manifest_version",
    "name",
    "short_name",
    "version",
    "description",
    "key",
    "browser_specific_settings",
    "icons",
    "action",
    "permissions",
    "host_permissions",
    "background",
    "content_scripts",
)

EXTENSION_TARGETS: Dict[str, str] = {
    "chrome-extension": "src/extension/manifest.chrome.json",
    "firefox-extension": "src/extension/manifest.firefox.json",
}


def _read_lf_text(path: Path) -> str:
    raw = path.read_text(encoding="utf-8-sig")
    return raw.replace("\r\n", "\n").replace("\r", "\n")


def _normalize_lf_bytes(raw: bytes) -> bytes:
    if raw.startswith(b"\xef\xbb\xbf"):
        raise ValueError("Unexpected UTF-8 BOM in extension text file")
    return raw.replace(b"\r\n", b"\n").replace(b"\r", b"\n")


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


def render_extension_manifest(repo_root: Path, override_rel: str) -> bytes:
    base_path = repo_root / "src/extension/manifest.base.json"
    over_path = repo_root / override_rel
    base = json.loads(base_path.read_text(encoding="utf-8"))
    over = json.loads(over_path.read_text(encoding="utf-8"))
    merged_raw = {**base, **over}
    ordered: Dict[str, object] = {}
    for k in EXTENSION_MANIFEST_ORDER:
        if k in merged_raw:
            ordered[k] = merged_raw[k]
    for k, v in merged_raw.items():
        if k not in ordered:
            ordered[k] = v
    text = json.dumps(ordered, indent=2, ensure_ascii=False) + "\n"
    return text.encode("utf-8")


def build_extension_map(repo_root: Path, override_rel: str) -> Dict[str, Tuple[bytes, bool]]:
    """Return rel_path -> (canonical_bytes, is_binary) for one browser extension target."""
    shared_root = repo_root / "src/extension/shared"
    files: Dict[str, Tuple[bytes, bool]] = {
        "manifest.json": (render_extension_manifest(repo_root, override_rel), False),
    }
    for rel in EXTENSION_SHARED_FILES:
        src = shared_root / rel
        if not src.is_file():
            raise FileNotFoundError(f"Missing extension shared asset: {src}")
        is_bin = src.suffix.lower() == ".png"
        data = src.read_bytes() if is_bin else _read_lf_text(src).encode("utf-8")
        files[rel] = (data, is_bin)
    return files


def build_all(repo_root: Path, check_only: bool = False, target: str = "all") -> Tuple[int, List[str]]:
    messages: List[str] = []
    drifted = 0

    if target in ("all", "windows"):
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

    if target in ("all", "extension"):
        for ext_dir_name, override_rel in EXTENSION_TARGETS.items():
            ext_dir = repo_root / ext_dir_name
            expected_map = build_extension_map(repo_root, override_rel)
            if check_only:
                disk_files = {
                    p.relative_to(ext_dir).as_posix()
                    for p in ext_dir.rglob("*")
                    if p.is_file()
                } if ext_dir.is_dir() else set()
                extra = sorted(disk_files - set(expected_map.keys()))
                missing = sorted(set(expected_map.keys()) - disk_files)
                bad_files: List[str] = []
                for rel, (exp_bytes, is_bin) in sorted(expected_map.items()):
                    fp = ext_dir / rel
                    if not fp.is_file():
                        continue
                    act_bytes = fp.read_bytes()
                    if is_bin:
                        if act_bytes != exp_bytes:
                            bad_files.append(rel)
                    else:
                        try:
                            if _normalize_lf_bytes(act_bytes) != exp_bytes:
                                bad_files.append(rel)
                        except ValueError:
                            bad_files.append(f"{rel} (BOM)")
                if extra or missing or bad_files:
                    drifted += 1
                    messages.append(
                        f"[DRIFT] {ext_dir_name}: missing={missing} extra={extra} changed={bad_files}"
                    )
                else:
                    messages.append(f"[OK] {ext_dir_name}: {len(expected_map)} files synced")
            else:
                ext_dir.mkdir(parents=True, exist_ok=True)
                for rel, (exp_bytes, _is_bin) in sorted(expected_map.items()):
                    dst = ext_dir / rel
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_bytes(exp_bytes)
                messages.append(f"[BUILT] {ext_dir_name}: {len(expected_map)} files")

    return (1 if drifted else 0), messages


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Build or verify generated sources for video-downloader")
    parser.add_argument("--repo", default=str(REPO_ROOT), help="Repository root path")
    parser.add_argument("--check", action="store_true", help="Verify generated outputs match src/ without modifying disk")
    parser.add_argument(
        "--target",
        choices=("all", "windows", "extension"),
        default="all",
        help="Which generated targets to build or verify",
    )
    args = parser.parse_args(argv)

    code, messages = build_all(Path(args.repo).resolve(), check_only=args.check, target=args.target)
    for msg in messages:
        print(msg)
    return code


if __name__ == "__main__":
    raise SystemExit(main())
