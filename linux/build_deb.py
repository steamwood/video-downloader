#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Pure-Python Debian (.deb) binary package builder & verifier for video-downloader.
Works identically on Debian/Ubuntu Linux AND Windows without requiring dpkg-deb.
Produces a 100% Debian Policy / dpkg-deb spec-compliant GNU ar archive:
  - debian-binary ("2.0\n")
  - control.tar.gz (./control, ./md5sums, ./postinst, ./prerm, ./postrm)
  - data.tar.gz    (/usr/bin/video-downloader, /usr/share/video-downloader/*,
                    /usr/share/applications/video-downloader.desktop,
                    /usr/share/icons/hicolor/256x256/apps/video-downloader.png,
                    /usr/share/doc/video-downloader/{README.md,copyright})
"""

import argparse
import gzip
import hashlib
import io
import math
import os
import struct
import tarfile
import time
from pathlib import Path
from typing import Dict, List, Tuple

PKG_NAME = "video-downloader"
PKG_VERSION = "1.6.3"
PKG_ARCH = "all"
NATIVE_HOST_NAME = "com.steamwood.videodownloader"
CHROME_EXT_ID = "bpkddlfdkddbleehclcfmonjdpjlfokp"
FIREFOX_EXT_ID = "video-downloader@steamwood.dev"


def to_lf_bytes(text: str) -> bytes:
    return text.replace("\r\n", "\n").replace("\r", "\n").encode("utf-8")


def extract_png_from_ico(ico_path: Path) -> bytes:
    """Extract the largest embedded PNG layer (256x256) from a Windows .ico file."""
    data = ico_path.read_bytes()
    if len(data) < 6:
        raise ValueError("Invalid ICO file")
    reserved, ico_type, count = struct.unpack_from("<HHH", data, 0)
    if reserved != 0 or ico_type != 1:
        raise ValueError("Not a valid ICO header")
    best_png = b""
    for i in range(count):
        w, h, _cc, _res, _pl, _bpp, size, offset = struct.unpack_from("<BBBBHHII", data, 6 + i * 16)
        chunk = data[offset : offset + size]
        if chunk.startswith(b"\x89PNG\r\n\x1a\n") and len(chunk) > len(best_png):
            best_png = chunk
    if not best_png:
        raise ValueError("No embedded PNG layer found inside app.ico")
    return best_png


def make_tar_gz(entries: List[Tuple[str, bytes, int]], mtime: int) -> bytes:
    """Create a deterministic, root:root USTAR tar.gz matching dpkg-deb layout (./ prefix)."""
    raw_tar = io.BytesIO()
    seen_dirs = set()

    def ensure_dir(tf: tarfile.TarFile, rel_dir: str) -> None:
        if rel_dir in seen_dirs:
            return
        if rel_dir != ".":
            parent = str(Path(rel_dir).parent).replace("\\", "/")
            ensure_dir(tf, "." if parent in ("", ".") else parent)
        seen_dirs.add(rel_dir)
        ti = tarfile.TarInfo(name="./" if rel_dir == "." else f"./{rel_dir}/")
        ti.type = tarfile.DIRTYPE
        ti.mode = 0o755
        ti.uid = 0
        ti.gid = 0
        ti.uname = "root"
        ti.gname = "root"
        ti.mtime = mtime
        tf.addfile(ti)

    with tarfile.open(fileobj=raw_tar, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        ensure_dir(tf, ".")
        for rel_path, payload, mode in sorted(entries, key=lambda x: x[0]):
            rel_norm = rel_path.strip("/").replace("\\", "/")
            parent = str(Path(rel_norm).parent).replace("\\", "/")
            if parent not in ("", "."):
                ensure_dir(tf, parent)
            ti = tarfile.TarInfo(name=f"./{rel_norm}")
            ti.type = tarfile.REGTYPE
            ti.size = len(payload)
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.uname = "root"
            ti.gname = "root"
            ti.mtime = mtime
            tf.addfile(ti, io.BytesIO(payload))

    gz_buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=gz_buf, compresslevel=9, mtime=mtime) as gz:
        gz.write(raw_tar.getvalue())
    return gz_buf.getvalue()


def pack_ar_member(name: str, payload: bytes, mtime: int) -> bytes:
    if len(name) > 16:
        raise ValueError(f"AR member name too long: {name}")
    header = (
        f"{name:<16}"
        f"{mtime:<12}"
        f"{'0':<6}"
        f"{'0':<6}"
        f"{'100644':<8}"
        f"{len(payload):<10}"
        "`\n"
    ).encode("ascii")
    assert len(header) == 60
    pad = b"\n" if (len(payload) % 2 == 1) else b""
    return header + payload + pad


def verify_deb(deb_path: Path) -> Dict[str, object]:
    """Parse back and strictly verify every layer of the generated .deb archive."""
    raw = deb_path.read_bytes()
    if not raw.startswith(b"!<arch>\n"):
        raise AssertionError("Missing GNU ar magic !<arch>\\n")

    pos = 8
    members: Dict[str, bytes] = {}
    order: List[str] = []
    while pos < len(raw):
        hdr = raw[pos : pos + 60]
        if len(hdr) != 60 or hdr[58:60] != b"`\n":
            raise AssertionError(f"Corrupt ar header at offset {pos}")
        name = hdr[0:16].decode("ascii").strip().rstrip("/")
        size = int(hdr[48:58].decode("ascii").strip())
        pos += 60
        payload = raw[pos : pos + size]
        if len(payload) != size:
            raise AssertionError(f"Truncated member {name}")
        members[name] = payload
        order.append(name)
        pos += size + (size % 2)

    if order != ["debian-binary", "control.tar.gz", "data.tar.gz"]:
        raise AssertionError(f"Unexpected member order: {order}")
    if members["debian-binary"] != b"2.0\n":
        raise AssertionError(f"Invalid debian-binary: {members['debian-binary']!r}")

    # Verify control.tar.gz
    ctrl_files: Dict[str, Tuple[int, bytes]] = {}
    with tarfile.open(fileobj=io.BytesIO(members["control.tar.gz"]), mode="r:gz") as tf:
        for m in tf.getmembers():
            if m.uid != 0 or m.gid != 0:
                raise AssertionError(f"Non-root owner in control: {m.name}")
            if m.isfile():
                ctrl_files[m.name] = (m.mode, tf.extractfile(m).read())

    for req in ("./control", "./md5sums", "./postinst", "./prerm", "./postrm"):
        if req not in ctrl_files:
            raise AssertionError(f"Missing control file {req}")
    for script in ("./postinst", "./prerm", "./postrm"):
        mode, body = ctrl_files[script]
        if mode != 0o755:
            raise AssertionError(f"Script {script} mode {oct(mode)} != 0o755")
        if b"\r" in body or not body.startswith(b"#!/bin/sh\n"):
            raise AssertionError(f"Script {script} has CR or bad shebang")

    # Verify data.tar.gz & cross-check EVERY entry against DEBIAN/md5sums!
    data_files: Dict[str, Tuple[int, bytes]] = {}
    with tarfile.open(fileobj=io.BytesIO(members["data.tar.gz"]), mode="r:gz") as tf:
        for m in tf.getmembers():
            if m.uid != 0 or m.gid != 0:
                raise AssertionError(f"Non-root owner in data: {m.name}")
            if m.isfile():
                data_files[m.name.lstrip("./")] = (m.mode, tf.extractfile(m).read())

    md5_text = ctrl_files["./md5sums"][1].decode("utf-8")
    md5_map: Dict[str, str] = {}
    for line in md5_text.splitlines():
        h, rel = line.split("  ", 1)
        md5_map[rel] = h
    if set(md5_map.keys()) != set(data_files.keys()):
        raise AssertionError("md5sums file list mismatch with data.tar.gz")
    for rel, (mode, body) in data_files.items():
        actual_md5 = hashlib.md5(body).hexdigest()
        if md5_map[rel] != actual_md5:
            raise AssertionError(f"MD5 mismatch for {rel}")
        if rel.endswith((".py", ".sh", ".desktop", ".conf", ".md", "video-downloader")) and b"\r" in body:
            raise AssertionError(f"CRLF detected in Linux text file {rel}")

    return {
        "deb_bytes": len(raw),
        "control_files": sorted(ctrl_files.keys()),
        "data_files": sorted(data_files.keys()),
        "sha256": hashlib.sha256(raw).hexdigest(),
    }


def build_deb(repo_root: Path, output_path: Path) -> Path:
    import json as _json
    linux_dir = repo_root / "linux"
    ext_dir = repo_root / "chrome-extension"
    ff_ext_dir = repo_root / "firefox-extension"
    py_src = to_lf_bytes((linux_dir / "video_downloader.py").read_text(encoding="utf-8"))
    native_src = to_lf_bytes((linux_dir / "native_host.py").read_text(encoding="utf-8"))
    common_src = to_lf_bytes((linux_dir / "vd_common.py").read_text(encoding="utf-8"))
    console_src = to_lf_bytes((linux_dir / "vd_console.py").read_text(encoding="utf-8"))
    media_src = to_lf_bytes((linux_dir / "vd_media.py").read_text(encoding="utf-8"))
    subtitles_src = to_lf_bytes((linux_dir / "vd_subtitles.py").read_text(encoding="utf-8"))
    migration_src = to_lf_bytes((linux_dir / "vd_migration.py").read_text(encoding="utf-8"))
    download_src = to_lf_bytes((linux_dir / "vd_download.py").read_text(encoding="utf-8"))
    transcode_src = to_lf_bytes((linux_dir / "vd_transcode.py").read_text(encoding="utf-8"))
    conf_src = to_lf_bytes((linux_dir / "yt-dlp.conf").read_text(encoding="utf-8"))
    readme_src = to_lf_bytes((linux_dir / "README_LINUX.md").read_text(encoding="utf-8"))
    license_src = (repo_root / "LICENSE").read_text(encoding="utf-8")
    icon_png = extract_png_from_ico(repo_root / "app.ico")

    native_manifest_bytes = to_lf_bytes(
        _json.dumps(
            {
                "name": NATIVE_HOST_NAME,
                "description": "Video Downloader Companion Native Messaging Host",
                "path": "/usr/share/video-downloader/native_host.py",
                "type": "stdio",
                "allowed_origins": [f"chrome-extension://{CHROME_EXT_ID}/"],
            },
            indent=2,
            ensure_ascii=False,
        )
        + "\n"
    )

    firefox_manifest_bytes = to_lf_bytes(
        _json.dumps(
            {
                "name": NATIVE_HOST_NAME,
                "description": "Video Downloader Companion Native Messaging Host (Firefox)",
                "path": "/usr/share/video-downloader/native_host.py",
                "type": "stdio",
                "allowed_extensions": [FIREFOX_EXT_ID],
            },
            indent=2,
            ensure_ascii=False,
        )
        + "\n"
    )

    bin_wrapper = to_lf_bytes(
        "#!/bin/sh\n"
        "exec python3 /usr/share/video-downloader/video_downloader.py \"$@\"\n"
    )

    desktop_entry = to_lf_bytes(
        "[Desktop Entry]\n"
        "Type=Application\n"
        "Version=1.0\n"
        "Name=Video Downloader\n"
        "Name[zh_CN]=视频下载器\n"
        "GenericName=yt-dlp Video Downloader\n"
        "GenericName[zh_CN]=B站/YouTube全站视频下载器\n"
        "Comment=Download videos with pure-video mode, zero-overlap bilingual subtitles & GPU acceleration\n"
        "Comment[zh_CN]=支持 B站/YouTube/全站视频下载、纯视频无声模式与零重叠双语字幕硬件加速压制\n"
        "Exec=/usr/bin/video-downloader\n"
        "Icon=video-downloader\n"
        "Terminal=true\n"
        "Categories=AudioVideo;Video;Network;\n"
        "Keywords=yt-dlp;video;bilibili;youtube;downloader;subtitle;\n"
    )

    copyright_body = "\n".join(" " + (ln if ln.strip() else ".") for ln in license_src.replace("\r\n", "\n").splitlines())
    copyright_deb = to_lf_bytes(
        "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n"
        f"Upstream-Name: {PKG_NAME}\n"
        "Source: https://github.com/steamwood/video-downloader\n\n"
        "Files: *\n"
        "Copyright: 2026 steamwood\n"
        "License: MIT\n"
        f"{copyright_body}\n"
    )

    data_entries: List[Tuple[str, bytes, int]] = [
        ("usr/bin/video-downloader", bin_wrapper, 0o755),
        ("usr/share/video-downloader/video_downloader.py", py_src, 0o755),
        ("usr/share/video-downloader/native_host.py", native_src, 0o755),
        ("usr/share/video-downloader/vd_common.py", common_src, 0o644),
        ("usr/share/video-downloader/vd_console.py", console_src, 0o644),
        ("usr/share/video-downloader/vd_media.py", media_src, 0o644),
        ("usr/share/video-downloader/vd_subtitles.py", subtitles_src, 0o644),
        ("usr/share/video-downloader/vd_migration.py", migration_src, 0o644),
        ("usr/share/video-downloader/vd_download.py", download_src, 0o644),
        ("usr/share/video-downloader/vd_transcode.py", transcode_src, 0o644),
        ("usr/share/video-downloader/yt-dlp.conf", conf_src, 0o644),
        (f"etc/opt/chrome/native-messaging-hosts/{NATIVE_HOST_NAME}.json", native_manifest_bytes, 0o644),
        (f"etc/chromium/native-messaging-hosts/{NATIVE_HOST_NAME}.json", native_manifest_bytes, 0o644),
        (f"etc/opt/edge/native-messaging-hosts/{NATIVE_HOST_NAME}.json", native_manifest_bytes, 0o644),
        (f"etc/opt/brave.com/brave/native-messaging-hosts/{NATIVE_HOST_NAME}.json", native_manifest_bytes, 0o644),
        (f"usr/lib/mozilla/native-messaging-hosts/{NATIVE_HOST_NAME}.json", firefox_manifest_bytes, 0o644),
        ("usr/share/applications/video-downloader.desktop", desktop_entry, 0o644),
        ("usr/share/icons/hicolor/256x256/apps/video-downloader.png", icon_png, 0o644),
        ("usr/share/doc/video-downloader/README.md", readme_src, 0o644),
        ("usr/share/doc/video-downloader/copyright", copyright_deb, 0o644),
    ]
    # Do not ship local files such as exported cookies or development profiles.
    extension_files = ("manifest.json", "background.js", "content.js", "content.css", "popup.js",
                       "popup.html", "popup.css", "icons/icon16.png", "icons/icon48.png", "icons/icon128.png")
    for folder_name, folder_path in (("chrome-extension", ext_dir), ("firefox-extension", ff_ext_dir)):
        for rel_ext in extension_files:
            fp = folder_path / rel_ext
            if not fp.is_file() or fp.is_symlink() or folder_path.resolve() not in fp.resolve().parents:
                raise ValueError(f"Missing or unsafe extension asset: {fp}")
            raw_bytes = fp.read_bytes() if fp.suffix == ".png" else to_lf_bytes(fp.read_text(encoding="utf-8"))
            data_entries.append((f"usr/share/video-downloader/{folder_name}/{rel_ext}", raw_bytes, 0o644))

    installed_kb = max(1, math.ceil(sum(len(p) for _, p, _ in data_entries) / 1024.0))
    md5_lines = [f"{hashlib.md5(payload).hexdigest()}  {rel}" for rel, payload, _ in sorted(data_entries, key=lambda x: x[0])]
    md5sums_bytes = to_lf_bytes("\n".join(md5_lines) + "\n")

    control_bytes = to_lf_bytes(
        f"Package: {PKG_NAME}\n"
        f"Version: {PKG_VERSION}\n"
        "Section: video\n"
        "Priority: optional\n"
        f"Architecture: {PKG_ARCH}\n"
        "Maintainer: steamwood <17490386+steamwood@users.noreply.github.com>\n"
        "Homepage: https://github.com/steamwood/video-downloader\n"
        f"Installed-Size: {installed_kb}\n"
        "Depends: python3 (>= 3.8), ffmpeg, curl, ca-certificates\n"
        "Recommends: aria2, python3-tk, xdg-utils, fonts-noto-cjk\n"
        "Suggests: xclip | wl-clipboard\n"
        "Description: Visual & CLI video downloader for Bilibili, YouTube & 1000+ sites\n"
        " User-friendly portable video downloader powered by yt-dlp, FFmpeg and aria2.\n"
        " Features smart per-site download routing, pure video-only mode (no audio),\n"
        " unified sweep-line zero-overlap bilingual ASS subtitle burning with GPU\n"
        " hardware acceleration (NVENC/VAAPI), non-blocking Esc/Ctrl+C emergency stop,\n"
        " instant startup with background async update checks, and Tkinter GUI + SSH TUI.\n"
    )

    postinst_bytes = to_lf_bytes(
        "#!/bin/sh\n"
        "set -e\n"
        "if command -v update-desktop-database >/dev/null 2>&1; then\n"
        "    update-desktop-database -q /usr/share/applications || true\n"
        "fi\n"
        "if command -v gtk-update-icon-cache >/dev/null 2>&1; then\n"
        "    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true\n"
        "fi\n"
        "echo ''\n"
        "echo '[video-downloader] 安装完成！在终端输入 video-downloader 或从应用菜单打开「视频下载器」即可使用。'\n"
        "echo '[video-downloader] 已自动注册 Chrome / Chromium / Edge / Brave / Firefox Native Messaging 宿主！'\n"
        "echo '[video-downloader] Chromium系请加载 /usr/share/video-downloader/chrome-extension，Firefox请载入 /usr/share/video-downloader/firefox-extension/manifest.json。'\n"
        "echo '[video-downloader] 首次运行将自动拉取最新版 yt-dlp 到 ~/.local/share/video-downloader/bin/yt-dlp。'\n"
        "exit 0\n"
    )

    prerm_bytes = to_lf_bytes(
        "#!/bin/sh\n"
        "set -e\n"
        "exit 0\n"
    )

    postrm_bytes = to_lf_bytes(
        "#!/bin/sh\n"
        "set -e\n"
        "if command -v update-desktop-database >/dev/null 2>&1; then\n"
        "    update-desktop-database -q /usr/share/applications || true\n"
        "fi\n"
        "if command -v gtk-update-icon-cache >/dev/null 2>&1; then\n"
        "    gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true\n"
        "fi\n"
        "exit 0\n"
    )

    mtime = int(os.environ.get("SOURCE_DATE_EPOCH", time.time()))
    control_tar_gz = make_tar_gz(
        [
            ("control", control_bytes, 0o644),
            ("md5sums", md5sums_bytes, 0o644),
            ("postinst", postinst_bytes, 0o755),
            ("prerm", prerm_bytes, 0o755),
            ("postrm", postrm_bytes, 0o755),
        ],
        mtime,
    )
    data_tar_gz = make_tar_gz(data_entries, mtime)

    deb_bytes = (
        b"!<arch>\n"
        + pack_ar_member("debian-binary", b"2.0\n", mtime)
        + pack_ar_member("control.tar.gz", control_tar_gz, mtime)
        + pack_ar_member("data.tar.gz", data_tar_gz, mtime)
    )
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_bytes(deb_bytes)
    return output_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Build & verify Debian .deb package for video-downloader")
    parser.add_argument("--repo", default=str(Path(__file__).resolve().parent.parent), help="Path to repo root")
    parser.add_argument("--out", default="", help="Output .deb file path")
    args = parser.parse_args()

    repo_root = Path(args.repo).resolve()
    out_path = Path(args.out).resolve() if args.out else (repo_root / f"{PKG_NAME}_{PKG_VERSION}_{PKG_ARCH}.deb")

    deb = build_deb(repo_root, out_path)
    info = verify_deb(deb)
    print(f"[OK] Built & verified: {deb}")
    print(f"     Size    : {info['deb_bytes']} bytes ({info['deb_bytes'] / 1024:.1f} KB)")
    print(f"     SHA256  : {info['sha256']}")
    print(f"     Control : {', '.join(info['control_files'])}")
    print(f"     Data    : {len(info['data_files'])} files -> {', '.join(info['data_files'])}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
