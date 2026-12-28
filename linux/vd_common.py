"""Shared boundaries for the Linux launcher and Native Messaging host."""

import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Any, Dict, Optional
from urllib.parse import urlsplit

CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config")) / "video-downloader"
DATA_DIR = Path(os.environ.get("XDG_DATA_HOME") or (Path.home() / ".local" / "share")) / "video-downloader"
BIN_DIR = DATA_DIR / "bin"
MANAGED_YTDLP = BIN_DIR / "yt-dlp"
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


def is_executable_regular_file(path: Path) -> bool:
    try:
        return path.exists() and path.is_file() and not path.is_symlink() and os.access(path, os.X_OK)
    except OSError:
        return False


def resolve_ytdlp(prefer_managed_only: bool = False, bin_dir: Optional[Path] = None) -> Optional[str]:
    """Always prefer the app-managed standalone yt-dlp inside BIN_DIR regardless of PATH order."""
    local_bin = (bin_dir or BIN_DIR) / "yt-dlp"
    if is_executable_regular_file(local_bin):
        return str(local_bin)
    if prefer_managed_only:
        return None
    return shutil.which("yt-dlp")


def get_apt_ytdlp_status() -> Dict[str, Any]:
    """Read-only check for Debian/Ubuntu apt-managed yt-dlp package (no sudo required)."""
    dpkg_q = shutil.which("dpkg-query")
    if not dpkg_q:
        return {"installed": False, "version": "", "path": ""}
    try:
        env = dict(os.environ, LC_ALL="C", LANG="C")
        r = subprocess.run(
            [dpkg_q, "-W", "-f=${Status}\t${Version}\n", "yt-dlp"],
            capture_output=True,
            text=True,
            timeout=4,
            env=env,
        )
        if r.returncode == 0 and r.stdout:
            parts = r.stdout.strip().split("\t", 1)
            status = parts[0] if parts else ""
            version = parts[1].strip() if len(parts) > 1 else ""
            if "install ok installed" in status:
                sys_path = "/usr/bin/yt-dlp" if os.path.exists("/usr/bin/yt-dlp") else ""
                return {"installed": True, "version": version, "path": sys_path}
    except Exception:
        pass
    return {"installed": False, "version": "", "path": ""}


def is_apt_managed_ytdlp(path: Optional[str]) -> bool:
    """Return True iff the given yt-dlp executable path is owned by the Debian/Ubuntu yt-dlp apt package."""
    if not path:
        return False
    dpkg_q = shutil.which("dpkg-query")
    if not dpkg_q:
        return False
    candidates = [path]
    try:
        real = os.path.realpath(path)
        if real and real not in candidates:
            candidates.append(real)
    except OSError:
        pass
    env = dict(os.environ, LC_ALL="C", LANG="C")
    for cand in candidates:
        try:
            r = subprocess.run([dpkg_q, "-S", cand], capture_output=True, text=True, timeout=4, env=env)
            if r.returncode == 0 and r.stdout:
                for line in r.stdout.splitlines():
                    pkg_part = line.split(":", 1)[0].strip()
                    pkgs = [p.strip().split(":")[0] for p in pkg_part.split(",")]
                    if "yt-dlp" in pkgs:
                        return True
        except Exception:
            pass
    return False


def ytdlp_runtime_info(bin_dir: Optional[Path] = None) -> Dict[str, Any]:
    """Unified yt-dlp runtime resolution metadata shared by CLI, GUI, and Native Messaging host."""
    bdir = bin_dir or BIN_DIR
    managed = bdir / "yt-dlp"
    active = resolve_ytdlp(prefer_managed_only=False, bin_dir=bdir) or ""
    is_managed = bool(active and Path(active) == managed)
    apt_info = get_apt_ytdlp_status()
    is_apt_active = bool(active and not is_managed and is_apt_managed_ytdlp(active))
    return {
        "active_path": active,
        "managed_path": str(managed),
        "is_managed": is_managed,
        "is_apt_active": is_apt_active,
        "apt_installed": bool(apt_info["installed"]),
        "apt_version": str(apt_info["version"]),
    }
