"""Shared boundaries for the Linux launcher and Native Messaging host."""

import os
import re
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "video-downloader"
RUNTIME_DIR = Path(os.environ.get("XDG_RUNTIME_DIR") or CONFIG_DIR) / "video-downloader-ipc"
SITES = {
    "Bilibili": ("bilibili.com", "b23.tv", "bili2233.cn"),
    "YouTube": ("youtube.com", "youtu.be"),
    "Douyin": ("douyin.com", "iesdouyin.com"),
    "X_Twitter": ("twitter.com", "x.com"),
    "TikTok": ("tiktok.com",),
    "Vimeo": ("vimeo.com",),
    "Niconico": ("nicovideo.jp",),
    "Twitch": ("twitch.tv",),
    "Instagram": ("instagram.com",),
}


def web_host(url: str) -> str:
    if not isinstance(url, str) or re.search(r'[\s\x00-\x1f\x7f\\"]', url):
        return ""
    try:
        parts = urlsplit(url)
        host = (parts.hostname or "").rstrip(".").lower()
        if parts.scheme not in ("http", "https") or parts.username is not None or parts.port == 0:
            return ""
        if not host or ".." in host or host.startswith("."):
            return ""
        return host
    except ValueError:
        return ""


def detect_site(url: str) -> str:
    host = web_host(url)
    for site, domains in SITES.items():
        if any(host == d or host.endswith("." + d) for d in domains):
            return site
    return "Other"


def write_private(dest: Path, content: bytes) -> None:
    """Create at 0600 from the beginning, then replace within the same filesystem."""
    dest.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as f:
        tmp = Path(f.name)
        try:
            f.write(content)
            f.close()
            os.replace(tmp, dest)
        finally:
            tmp.unlink(missing_ok=True)


def runtime_dir() -> Path:
    RUNTIME_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    st = RUNTIME_DIR.lstat()
    if RUNTIME_DIR.is_symlink() or st.st_uid != os.getuid() or st.st_mode & 0o077:
        raise PermissionError("需要当前用户专用的运行目录")
    return RUNTIME_DIR


def managed_file(path: Path, pattern: str) -> bool:
    if path.parent != RUNTIME_DIR or not re.fullmatch(pattern, path.name):
        return False
    try:
        runtime_dir()
        st = path.lstat()
        return path.is_file() and not path.is_symlink() and st.st_uid == os.getuid() and not st.st_mode & 0o077
    except OSError:
        return False
