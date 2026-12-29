#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
yt-dlp 视频下载启动器 (Linux Edition) — B站 / YouTube / 全站
Feature parity with Windows v1.5.0:
  - Instant zero-wait startup + background async update & Bilibili live verify
  - Smart per-site engine routing (YouTube native 10M chunks; Bilibili aria2c 4-conn; others 8-conn)
  - Full-pipeline Pure Video-Only mode (no audio; lossless ffmpeg -an strip fallback on muxed sites)
  - Unified O((N+M)log(N+M)) sweep-line bilingual ASS subtitle merger (mathematically zero overlap)
  - Hardware GPU auto-detect (NVENC / VAAPI / QSV / CPU libx264)
  - Visual Studio GUI (Tkinter 3-Tab) + full interactive TUI fallback for headless SSH servers
  - Non-blocking Esc / Ctrl+C emergency stop with process-group kill & smart partial cleanup
  - Auto platform subfolders + XDG .desktop URL link shortcuts + embedded MP4/MKV metadata
"""

import argparse
import datetime
import fcntl
import io
import json
import os
import queue
import re
import select
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Dict, List, NamedTuple, Optional, Tuple
from urllib.parse import urlsplit

import hashlib
from vd_common import (
    BIN_DIR,
    CONFIG_DIR,
    DATA_DIR,
    RUNTIME_DIR,
    SITES,
    detect_site,
    get_apt_ytdlp_status,
    is_apt_managed_ytdlp,
    managed_file,
    resolve_ytdlp,
    web_host,
    write_private,
    ytdlp_runtime_info,
)

try:
    import termios
    import tty
    HAS_TERMIOS = True
except ImportError:
    HAS_TERMIOS = False

APP_VERSION = "v1.6.3"
# Separate the default title-based filename before yt-dlp checks for an existing download.
VIDEO_ONLY_TITLE = ["--replace-in-metadata", "title", r"\Z", " [VideoOnly]"]
OUTPUT_RECORD = "after_move:[%(filepath|null)j,%(webpage_url|null)j]"
APP_REPO = "steamwood/video-downloader"
YTDLP_RELEASE_BASE = "https://github.com/yt-dlp/yt-dlp/releases"

STATE_FILE = CONFIG_DIR / "launcher.json"
SYSTEM_CONF = Path("/usr/share/video-downloader/yt-dlp.conf")
LOCAL_CONF = CONFIG_DIR / "yt-dlp.conf"

# Prepend user-managed bin dir so freshly updated yt-dlp / deno override outdated distro packages
os.environ["PATH"] = f"{BIN_DIR}{os.pathsep}{os.environ.get('PATH', '')}"
os.environ["PYTHONUNBUFFERED"] = "1"


# ============================================================================
# 1. ANSI Colors & Console Display Helpers
# ============================================================================
class C:
    RESET = "\033[0m"
    BOLD = "\033[1m"
    DIM = "\033[2m"
    RED = "\033[31m"
    GREEN = "\033[32m"
    YELLOW = "\033[33m"
    BLUE = "\033[34m"
    CYAN = "\033[36m"
    WHITE = "\033[97m"
    GRAY = "\033[90m"


def use_color() -> bool:
    return sys.stdout.isatty() and os.environ.get("NO_COLOR") is None


def cprint(text: str, color: str = "", end: str = "\n") -> None:
    if color and use_color():
        sys.stdout.write(f"{color}{text}{C.RESET}{end}")
    else:
        sys.stdout.write(f"{text}{end}")
    sys.stdout.flush()


def clear_screen() -> None:
    if sys.stdout.isatty():
        sys.stdout.write("\033[2J\033[H")
        sys.stdout.flush()


def display_width(text: str) -> int:
    w = 0
    for ch in text:
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w


def limit_display_text(text: str, max_cols: int) -> str:
    if max_cols <= 0:
        return ""
    if display_width(text) <= max_cols:
        return text
    out = []
    w = 0
    lim = max(1, max_cols - 3)
    for ch in text:
        cw = 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        if w + cw > lim:
            break
        out.append(ch)
        w += cw
    if max_cols >= 4:
        out.append("...")
    return "".join(out)


def render_progress_bar(label: str, pct: float, detail: str, completed: bool = False) -> None:
    pct = max(0.0, min(100.0, pct))
    if not sys.stdout.isatty():
        cprint(f"[{label}] {pct:5.1f}% | {detail}")
        return
    cols = shutil.get_terminal_size((100, 24)).columns
    bar_len = 20 if cols >= 96 else (14 if cols >= 76 else 10)
    filled = max(0, min(bar_len, round((pct / 100.0) * bar_len)))
    empty = bar_len - filled
    pct_str = f"{pct:5.1f}%"
    prefix_cols = display_width(f"[{label}] ") + bar_len + 3 + len(pct_str) + 3
    detail_out = limit_display_text(detail, max(8, cols - 1 - prefix_cols))
    bar_col = C.GREEN if (completed or pct >= 100.0) else C.CYAN
    line = (
        f"\r{C.CYAN}[{label}] {C.GRAY}[{bar_col}{'█' * filled}{C.GRAY}{'░' * empty}] "
        f"{C.WHITE}{pct_str}{C.RESET}{C.GRAY} | {detail_out}{C.RESET}\033[K"
    )
    sys.stdout.write(line)
    if completed:
        sys.stdout.write("\n")
    sys.stdout.flush()


def clear_progress_line() -> None:
    if sys.stdout.isatty():
        sys.stdout.write("\r\033[K")
        sys.stdout.flush()


# ============================================================================
# 2. Persistent State & Default Paths
# ============================================================================
def default_download_dir() -> str:
    xdg_videos = Path.home() / "Videos"
    user_dirs = Path.home() / ".config" / "user-dirs.dirs"
    if user_dirs.exists():
        try:
            for line in user_dirs.read_text(encoding="utf-8", errors="ignore").splitlines():
                m = re.match(r'^XDG_VIDEOS_DIR="(.+)"$', line.strip())
                if m:
                    p = m.group(1).replace("$HOME", str(Path.home()))
                    if p:
                        xdg_videos = Path(p)
                        break
        except OSError:
            pass
    return str(xdg_videos / "VideoDownloader")


def default_state() -> Dict[str, Any]:
    return {
        "Proxy": "",
        "DownloadDir": default_download_dir(),
        "AutoUpdate": True,
        "CookieMode": "file",
        "CookieBrowser": "firefox",
        "PreferredEncoder": "",
        "SiteSubfolder": True,
        "SaveUrlShortcut": True,
        "UseAria2": True,
        "GuideShown": False,
        "YtDlpAvailableVersion": "",
        "DenoLastCheck": "",
        "DenoAvailableVersion": "",
        "DenoPendingUpdate": False,
        "FfmpegLastCheck": "",
        "FfmpegAvailableVersion": "",
        "Aria2LastCheck": "",
        "Aria2AvailableVersion": "",
        "LauncherLastCheck": "",
        "LauncherAvailableVersion": "",
    }


def migrate_legacy_local_conf(conf_path: Path) -> bool:
    """Replace legacy --restrict-filenames (which turns CJK titles into '_') with --windows-filenames."""
    if not conf_path.is_file():
        return False
    try:
        raw = conf_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False
    lines = raw.splitlines()
    changed = False
    has_trim = any(ln.strip().startswith("--trim-filenames") for ln in lines)
    new_lines: List[str] = []
    for ln in lines:
        if ln.strip() == "--restrict-filenames":
            new_lines.append("--windows-filenames")
            if not has_trim:
                new_lines.append("--trim-filenames 200")
                has_trim = True
            changed = True
        else:
            new_lines.append(ln)
    if changed:
        try:
            conf_path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")
            return True
        except OSError:
            return False
    return False


def load_state() -> Dict[str, Any]:
    CONFIG_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    if not LOCAL_CONF.exists():
        if SYSTEM_CONF.exists():
            shutil.copy2(SYSTEM_CONF, LOCAL_CONF)
        else:
            LOCAL_CONF.write_text(
                '-o "%(title)s [%(id)s].%(ext)s"\n--windows-filenames\n--trim-filenames 200\n--merge-output-format mp4\n--embed-metadata\n--embed-thumbnail\n',
                encoding="utf-8",
            )
    else:
        migrate_legacy_local_conf(LOCAL_CONF)
    st = default_state()
    if STATE_FILE.exists():
        try:
            loaded = json.loads(STATE_FILE.read_text(encoding="utf-8"))
            if not isinstance(loaded, dict):
                return st
            for k in loaded:
                if k not in st:
                    st[k] = loaded[k]
                    continue
                if not isinstance(loaded[k], type(st[k])):
                    continue
                if k == "DownloadDir" and not loaded[k].strip():
                    continue
                st[k] = loaded[k]
        except Exception:
            pass
    if st["CookieMode"] not in ("file", "browser"):
        st["CookieMode"] = "file"
    return st


def save_state(state: Dict[str, Any]) -> None:
    CONFIG_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    write_private(STATE_FILE, (json.dumps(state, ensure_ascii=False, indent=2) + "\n").encode())


# ============================================================================
# 3. Utility, SemVer, Site Detection, Shortcuts & Clipboard
# ============================================================================
def is_remote_newer(remote_ver: str, local_ver: str) -> bool:
    if not remote_ver or not local_ver:
        return False
    r = remote_ver.strip().lstrip("vV")
    local = local_ver.strip().lstrip("vV")
    if r == local:
        return False
    rp = [int(x) for x in re.findall(r"\d+", r)]
    lp = [int(x) for x in re.findall(r"\d+", local)]
    if rp and lp:
        mx = max(len(rp), len(lp))
        rp += [0] * (mx - len(rp))
        lp += [0] * (mx - len(lp))
        return rp > lp
    return r != local


def check_interval_due(last_iso: str, days: int) -> bool:
    if not last_iso:
        return True
    try:
        dt = datetime.datetime.fromisoformat(last_iso.replace("Z", "+00:00"))
        now = datetime.datetime.now(datetime.timezone.utc)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return (now - dt).total_seconds() >= days * 86400
    except Exception:
        return True


def format_size(num_bytes: Optional[float]) -> str:
    if not num_bytes or num_bytes <= 0:
        return "未知"
    if num_bytes >= 1024 ** 3:
        return f"{num_bytes / (1024 ** 3):.2f} GB"
    if num_bytes >= 1024 ** 2:
        return f"{num_bytes / (1024 ** 2):.1f} MB"
    if num_bytes >= 1024:
        return f"{num_bytes / 1024:.0f} KB"
    return f"{int(num_bytes)} B"


def format_duration(sec: float) -> str:
    sec = max(0, int(round(sec)))
    h, rem = divmod(sec, 3600)
    m, s = divmod(rem, 60)
    return f"{h:02d}:{m:02d}:{s:02d}" if h > 0 else f"{m:02d}:{s:02d}"


def extract_urls(text: str) -> Tuple[List[str], int, int]:
    if not text:
        return [], 0, 0
    raw_matches = re.findall(r'https?://(?:(?!https?://)[^\s"\'<>])+', text, re.I)
    seen = set()
    urls: List[str] = []
    dup = 0
    for m in raw_matches:
        u = m.rstrip(")]},.;。！，；")
        if not web_host(u):
            continue
        if u in seen:
            dup += 1
        else:
            seen.add(u)
            urls.append(u)
    return urls, len(urls) + dup, dup


def get_site_folder_name(site: str, url: str = "") -> str:
    if site in SITES:
        return site
    host = re.sub(r"^www\.", "", web_host(url))
    return re.sub(r"[^a-zA-Z0-9._-]+", "_", host)[:40].strip("_.") or "Other"


def get_effective_download_dir(site: str, state: Dict[str, Any], url: str = "", override_sub: Optional[bool] = None) -> Path:
    use_sub = state.get("SiteSubfolder", True) if override_sub is None else override_sub
    base = Path(state.get("DownloadDir") or default_download_dir()).expanduser()
    out = base / get_site_folder_name(site, url) if use_sub else base
    if use_sub and out.is_symlink() and out.resolve().parent != base.resolve():
        raise ValueError("站点子目录链接指向下载目录外部")
    out.mkdir(parents=True, exist_ok=True)
    return out


def _sanitize_proxy_url(cand: str) -> str:
    s = (cand or "").strip().strip("'\"")
    if not s or any(c.isspace() or c in "\"'`" or ord(c) < 32 or ord(c) == 127 for c in s):
        return ""
    if not re.match(r"^(?:https?|socks[45]h?)://", s, re.I):
        return ""
    return s


def _detect_gnome_proxy() -> str:
    gs = shutil.which("gsettings")
    if not gs:
        return ""
    try:
        rc, mode = run_capture([gs, "get", "org.gnome.system.proxy", "mode"], 2)
        if rc != 0 or mode.strip().strip("'\"") != "manual":
            return ""
        for sub, scheme in (("https", "http"), ("http", "http"), ("socks", "socks5")):
            rc_h, host = run_capture([gs, "get", f"org.gnome.system.proxy.{sub}", "host"], 2)
            rc_p, port = run_capture([gs, "get", f"org.gnome.system.proxy.{sub}", "port"], 2)
            if rc_h == 0 and rc_p == 0:
                h = host.strip().strip("'\"")
                p = port.strip().strip("'\"")
                if h and p.isdigit() and int(p) > 0:
                    cand = _sanitize_proxy_url(f"{scheme}://{h}:{p}")
                    if cand:
                        return cand
    except Exception:
        pass
    return ""


def _detect_kde_proxy() -> str:
    kread = shutil.which("kreadconfig6") or shutil.which("kreadconfig5")
    if not kread:
        return ""
    try:
        rc, ptype = run_capture([kread, "--file", "kioslaverc", "--group", "Proxy Settings", "--key", "ProxyType"], 2)
        if rc != 0 or ptype.strip() != "1":
            return ""
        for key, default_scheme in (("httpsProxy", "http"), ("httpProxy", "http"), ("socksProxy", "socks5")):
            rc_v, val = run_capture([kread, "--file", "kioslaverc", "--group", "Proxy Settings", "--key", key], 2)
            if rc_v == 0 and val.strip():
                parts = val.strip().split()
                raw = parts[0]
                if len(parts) >= 2 and parts[1].isdigit() and ":" not in raw.split("://")[-1]:
                    raw = f"{raw}:{parts[1]}"
                if "://" not in raw:
                    raw = f"{default_scheme}://{raw}"
                cand = _sanitize_proxy_url(raw)
                if cand:
                    return cand
    except Exception:
        pass
    return ""


def get_system_proxy() -> str:
    for var in ("https_proxy", "HTTPS_PROXY", "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"):
        val = os.environ.get(var, "").strip()
        if val:
            if "://" not in val:
                val = f"http://{val}"
            safe = _sanitize_proxy_url(val)
            if safe:
                return safe
    gnome_p = _detect_gnome_proxy()
    if gnome_p:
        return gnome_p
    kde_p = _detect_kde_proxy()
    if kde_p:
        return kde_p
    return ""


def get_effective_proxy(state: Dict[str, Any]) -> str:
    manual = (state.get("Proxy") or "").strip() if state else ""
    if manual:
        return manual
    return get_system_proxy()


def is_youtube_radio_mix_url(url: str) -> bool:
    return bool(re.search(r"youtube\.com/watch\?(?:[^#]*&)?v=[A-Za-z0-9_-]+", url, re.I) and re.search(r"[?&]list=RD", url, re.I))


def _is_download_link(info: os.stat_result) -> bool:
    return stat.S_ISLNK(info.st_mode) or bool(getattr(info, "st_file_attributes", 0) & 0x400)


def _checked_download_path(path: Path) -> Path:
    if ".." in path.parts or str(path).startswith(("//", "\\\\")) or any(ord(c) < 32 for c in str(path)):
        raise ValueError("请使用完整目录名。")
    path = path.expanduser().absolute()
    if path == path.parent:
        raise ValueError("请选择根目录中的子文件夹。")
    for part in (*reversed(path.parents), path):
        try:
            info = part.lstat()
        except FileNotFoundError:
            break
        if _is_download_link(info):
            raise ValueError("请选择实际文件夹，不能使用文件或链接。")
        if not stat.S_ISDIR(info.st_mode):
            raise NotADirectoryError("请选择实际文件夹，不能使用文件或链接。")
    return path


def _is_protected_migrate_dir(path: Path) -> bool:
    if path in (Path.home(), Path("/tmp"), Path("/home"), Path("/root"), Path("/opt"), Path("/run"),
                Path("/run/media"), Path("/media"), Path("/mnt"), Path(__file__).parent):
        return True
    for protected in (CONFIG_DIR, DATA_DIR, BIN_DIR, RUNTIME_DIR, Path("/usr"), Path("/etc"),
                      Path("/var"), Path("/dev"), Path("/proc"), Path("/sys"), Path("/boot")):
        if protected == path or protected in path.parents:
            return True
    return False


class MigrationFile(NamedTuple):
    source: Path  # Relative to source_root, never an arbitrary absolute job path.
    target: Path
    size: int
    mtime_ns: int
    device: int
    inode: int


class MigrationFamily(NamedTuple):
    files: Tuple[MigrationFile, ...]


class MigrationPlan(NamedTuple):
    source_root: Path
    target_root: Path
    families: Tuple[MigrationFamily, ...]
    skipped: int


_MIGRATION_NAME = re.compile(r"^(.+ \[[A-Za-z0-9_+.-]+\](?: \[(?:字幕|双语字幕)\])?)(?: \(migrated_[1-9][0-9]*\))?(\..+)$")
_MEDIA_PART = re.compile(r"\.(mp4|mkv|webm|mov|flv|m4v|mp3|m4a|aac|flac|opus|ogg|wav)", re.I)
_SUB_PART = re.compile(r"(?:\.[a-z]{2,3}(?:-[a-z0-9]{2,8})*)?\.(srt|ass|vtt)|\.(?:danmaku\.)?xml", re.I | re.ASCII)


def _migration_key(name: str) -> str:
    return unicodedata.normalize("NFC", name).casefold()


# Only item routes that identify one media ID. Redirectors and arbitrary hosts need separate evidence.
_MIGRATION_ROUTES = tuple(re.compile(r"(?:[a-z0-9-]+\.)*" + route) for route in (
    r"(?:douyin\.com|iesdouyin\.com)/(?:share/)?(?:video|note)/([0-9]+)",
    r"(?:x\.com|twitter\.com)/(?:[A-Za-z0-9_]+|i/web)/status/([0-9]+)(?:/video/[1-9][0-9]*)?",
    r"tiktok\.com/@[A-Za-z0-9_.-]+/video/([0-9]+)",
    r"vimeo\.com/(?:video/)?([0-9]+)",
    r"nicovideo\.jp/watch/((?:sm|so|nm)?[0-9]+)",
    r"twitch\.tv/videos/([0-9]+)",
    r"instagram\.com/(?:reel|p|tv)/([A-Za-z0-9_-]+)",
    r"weibo\.com/[0-9]+/([A-Za-z0-9]+)",
    r"xiaohongshu\.com/(?:explore|discovery/item)/([A-Za-z0-9]+)",
    r"facebook\.com/[A-Za-z0-9_.-]+/videos/([0-9]+)",
    r"acfun\.cn/v/(ac[0-9]+)",
    r"iqiyi\.com/(v_[A-Za-z0-9]+)\.html",
    r"v\.qq\.com/x/(?:cover/[A-Za-z0-9]+|page)/([A-Za-z0-9]+)\.html",
))


def _migration_link_id(url: str) -> str:
    host = web_host(url)
    if not host:
        return ""
    parts = urlsplit(url)
    path = parts.path.rstrip("/")
    if "%" in path or any(part in (".", "..") for part in path.split("/")):
        return ""
    params = parts.query.split("&")
    if any("%" in p.partition("=")[0] for p in params) or ";" in parts.query:
        return ""
    if re.fullmatch(r"(?:[a-z0-9-]+\.)*bilibili\.com", host):
        episode = re.fullmatch(r"/bangumi/play/((?:ep|ss)[0-9]+)", path)
        if episode:
            return episode[1]
        video = re.fullmatch(r"/video/(BV[A-Za-z0-9]+|av[0-9]+)", path)
        pages = [p for p in params if p.partition("=")[0] == "p"]
        if not video or (pages and (len(pages) != 1 or not re.fullmatch(r"p=[1-9][0-9]*", pages[0]))):
            return ""
        return video[1] + ("_p" + pages[0][2:] if pages else "")
    if detect_site(url) == "YouTube":
        if host == "youtu.be" or host.endswith(".youtu.be"):
            return path[1:] if path.startswith("/") else ""
        if parts.path == "/watch":
            ids = [p for p in params if p.partition("=")[0] == "v"]
            return ids[0][2:] if len(ids) == 1 and ids[0].startswith("v=") else ""
        short = re.fullmatch(r"/(?:shorts|live)/([A-Za-z0-9_-]+)", path)
        return short[1] if short else ""
    for route in _MIGRATION_ROUTES:
        match = route.fullmatch(host + path)
        if match:
            return match[1]
    return ""


def _migration_link_matches(link: Path, stem: str, base: str) -> bool:
    # Only the bounded, non-executable Link form produced by write_url_shortcut_for_media.
    try:
        with link.open("rb") as handle:
            data = handle.read(16385)
        lines = data.decode("utf-8").splitlines()
        if len(data) > 16384 or len(lines) != 6 or not lines[4].startswith("URL="):
            return False
        if lines[:4] != ["[Desktop Entry]", "Encoding=UTF-8", "Type=Link", "Name=" + stem] or lines[5] != "Icon=text-html":
            return False
        url = lines[4][4:]
        media_id = _migration_link_id(url)
        if not re.fullmatch(r"[A-Za-z0-9_-]+", media_id):
            return False
        # The Windows workbench joins id-format_id. Older names can use two brackets.
        fmt = r"[0-9][A-Za-z0-9_-]*(?:\+[0-9][A-Za-z0-9_-]*)*"
        identity = re.escape(media_id)
        if "_p" in media_id and detect_site(url) == "Bilibili":
            # Some downloads keep the plain BV/av ID even with an explicit page query.
            video, page = media_id.split("_p")
            identity = re.escape(video) + r"(?:_p" + page + r")?"
        tail = r" \[" + identity + r"(?:(?:-|\] \[)" + fmt + r")?\](?: \[(?:字幕|双语字幕|VideoOnly)\])?\Z"
        return re.search(tail, base) is not None
    except (OSError, ValueError):
        return False


def _migration_xml(path: Path) -> bool:
    # A generic .xml may be personal. Check a bounded Bilibili header, never parse entities.
    try:
        with path.open("rb") as stream:
            header = stream.read(4096).decode("utf-8-sig", errors="replace")
        return bool(re.match(r'\s*(?:<\?xml[^>]*>\s*)?<i>\s*(?:<chatserver>chat\.bilibili\.com</chatserver>|<d p=")', header))
    except OSError:
        return False


def _migration_candidates(folder: Path, names: List[str], selected: Optional[str] = None):
    if selected is not None:
        if selected not in names or not _MEDIA_PART.fullmatch(Path(selected).suffix):
            return
        chosen = Path(selected).stem
    groups: Dict[str, list] = {}
    for name in names:
        if selected is None:
            m = _MIGRATION_NAME.fullmatch(name)
            if not m:
                continue
            base, suffix = m.groups()
        else:
            # Compare enumerated names only. Never open an arbitrary user-supplied path.
            if not name.casefold().startswith(chosen.casefold() + "."):
                continue
            suffix = name[len(chosen):]
            base = re.sub(r" \(migrated_[1-9][0-9]*\)$", "", chosen)
        if suffix.lower().endswith(".xml") and not re.search(r" \[(?:BV[A-Za-z0-9]+|(?:av|ss|ep)[0-9]+)(?:_p[0-9]+)?(?:-|\])", base):
            continue
        if not (_MEDIA_PART.fullmatch(suffix) or _SUB_PART.fullmatch(suffix)
                or suffix.lower() in (".desktop", ".url") or suffix.lower().endswith((".part", ".aria2", ".ytdl"))):
            continue
        stem = name[:-len(suffix)]
        groups.setdefault(_migration_key(stem), []).append((stem, base, suffix))
    for key in sorted(groups):
        members = groups[key]
        stem, base, _ = members[0]
        suffixes = [m[2] for m in members]
        if (len({m[0] for m in members}) != 1 or len(set(map(_migration_key, suffixes))) != len(members)
                or sum(bool(_MEDIA_PART.fullmatch(s)) for s in suffixes) != 1
                or (".desktop" in suffixes) != (selected is None)
                or any(s != ".desktop" and not _MEDIA_PART.fullmatch(s) and not _SUB_PART.fullmatch(s) for s in suffixes)):
            continue
        files = []
        for suffix in sorted(suffixes):
            path = folder / (stem + suffix)
            try:
                info = path.lstat()
            except OSError:
                break  # Incomplete observation invalidates this family only.
            if _is_download_link(info) or not stat.S_ISREG(info.st_mode) or info.st_size == 0 or info.st_nlink != 1:
                break
            files.append((path, suffix, info))
        else:
            if selected is not None or _migration_link_matches(folder / (stem + ".desktop"), stem, base):
                yield stem, base, [f for f in files if f[1].lower() != ".xml" or _migration_xml(f[0])]


def plan_download_migration(old_dir: Path, new_dir: Path, *, selected_media: Optional[str] = None) -> MigrationPlan:
    '''S3: one read-only inventory. S4 must consume this exact plan, never scan to extend it.'''
    old, new = _checked_download_path(old_dir), _checked_download_path(new_dir)
    if (not old.is_dir() or old == new or new in old.parents or (new.exists() and old.samefile(new))
            or _is_protected_migrate_dir(old) or _is_protected_migrate_dir(new)):
        raise ValueError("无法预览，请检查原目录和目标目录。")
    selected = None
    if selected_media is not None:
        path = Path(selected_media)
        selected = old / path
        if (not path.name or path.name.startswith(".") or ".." in path.parts or old not in selected.parents
                or any(c in path.name for c in "*?") or not _MEDIA_PART.fullmatch(path.suffix)):
            return MigrationPlan(old, new, (), 0)
    families: List[MigrationFamily] = []
    pending = [old]
    skipped = 0
    while pending:
        folder = pending.pop()
        rel = folder.relative_to(old)
        try:
            _checked_download_path(folder)
            entries = list(folder.iterdir())
        except (OSError, ValueError):
            if folder == old:
                raise
            skipped += 1
            continue
        # A regular file can block a single target subtree. Links still reject the plan.
        try:
            target = _checked_download_path(new / rel)
            occupied = {_migration_key(p.name) for p in target.iterdir()} if target.exists() else set()
        except OSError:
            if folder == old:
                raise
            skipped += 1
            continue
        names = []
        for entry in entries:
            if selected is not None and folder != selected.parent and entry not in selected.parents:
                continue
            try:
                info = entry.lstat()
            except OSError:
                names.append(entry.name)  # Keep a possibly conflicting name in the inventory.
                continue
            if _is_download_link(info):
                # Its name can make an otherwise ordinary family ambiguous.
                # _migration_candidates rejects it via lstat without opening it.
                names.append(entry.name)
                continue
            if stat.S_ISDIR(info.st_mode):
                if (entry == new or entry.name.startswith(".") or _is_protected_migrate_dir(entry)
                        or entry.is_mount() or any(ord(c) < 32 for c in entry.name)):
                    skipped += 1
                    continue
                if selected is None or entry in selected.parents:
                    pending.append(entry)
            else:
                names.append(entry.name)
        skipped += len(names)
        if selected is not None and folder != selected.parent:
            continue
        for stem, base, members in _migration_candidates(folder, names, selected.name if selected else None):
            if any(ord(c) < 32 for c in stem):
                continue
            for idx in range(10000):
                proposed = stem if idx == 0 else f"{base} (migrated_{idx})"
                targets = [proposed + suffix for _, suffix, _ in members]
                if any(len(os.fsencode(t)) > 255 for t in targets):
                    break
                keys = set(map(_migration_key, targets))
                if occupied.intersection(keys):
                    continue
                occupied.update(keys)
                files = tuple(MigrationFile(rel / path.name, rel / name, info.st_size, info.st_mtime_ns,
                                            info.st_dev, info.st_ino)
                              for (path, _, info), name in zip(members, targets))
                families.append(MigrationFamily(files))
                skipped -= len(files)
                break
    return MigrationPlan(old, new, tuple(families), skipped)


# S4a primitives only. No menu dispatch, final rename, unlink or configuration changes.
class _MigrationDirs(NamedTuple):
    source: Tuple[int, int]
    target: Tuple[int, int]  # Nearest existing ancestor until the approved directories are ready.
    missing: Tuple[str, ...] = ()


class _MigrationSnapshot(NamedTuple):
    plan: MigrationPlan
    roots: _MigrationDirs
    parents: Tuple[_MigrationDirs, ...]


class _ConfirmedMigration(NamedTuple):
    snapshot: _MigrationSnapshot


class MigrationStage(NamedTuple):
    path: Path
    size: int
    sha256: str
    device: int
    inode: int


def _migration_dir_id(info):
    if not stat.S_ISDIR(info.st_mode) or _is_download_link(info) or not info.st_ino:
        raise ValueError("迁移目录无效。")
    return info.st_dev, info.st_ino


def _migration_dirs(source, target, *, allow_missing=False):
    if any(_is_protected_migrate_dir(p) for p in (source, target)):
        raise ValueError("迁移目录不可用。")
    src = _migration_dir_id(_checked_download_path(source).lstat())
    anchor = _checked_download_path(target)
    missing = []
    while True:
        try:
            dst = _migration_dir_id(anchor.lstat())
            break
        except FileNotFoundError:
            if not allow_missing or anchor == anchor.parent:
                raise
            missing.append(anchor.name)
            anchor = anchor.parent
    if src == dst and not missing:
        raise ValueError("迁移目录相同。")
    return _MigrationDirs(src, dst, tuple(reversed(missing)))


def _check_migration_file(info, item):
    if (not stat.S_ISREG(info.st_mode) or _is_download_link(info) or info.st_nlink != 1 or not info.st_ino
            or (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns)
            != (item.device, item.inode, item.size, item.mtime_ns)):
        raise ValueError("源文件已变化。")


def migration_snapshot(plan: MigrationPlan) -> _MigrationSnapshot:
    """Freeze S3 entries, nearest existing target identities and missing relative components."""
    old, new = plan.source_root, plan.target_root
    if not old.is_absolute() or not new.is_absolute() or new in old.parents:
        raise ValueError("迁移根目录无效。")
    roots = _migration_dirs(old, new, allow_missing=True)
    parents = []
    for family in plan.families:
        rel = family.files[0].source.parent
        for item in family.files:
            for path in (item.source, item.target):
                if path.anchor or not path.name or ".." in path.parts or path.parent != rel:
                    raise ValueError("计划路径无效。")
        parents.append(_migration_dirs(old / rel, new / rel, allow_missing=True))
        for item in family.files:
            _check_migration_file((old / item.source).lstat(), item)
    return _MigrationSnapshot(plan, roots, tuple(parents))


def confirm_migration_snapshot(snapshot: _MigrationSnapshot, *, approve=False) -> Optional[_ConfirmedMigration]:
    if not isinstance(snapshot, _MigrationSnapshot):
        raise TypeError("缺少迁移快照。")
    return _ConfirmedMigration(snapshot) if approve is True else None


@contextmanager
def _migration_directory(path, expected):
    # Linux: pin each component without following links. Windows is a portable test adapter only.
    if os.name == "nt":
        checked = path if path == path.parent else _checked_download_path(path)
        if _migration_dir_id(checked.lstat()) != expected:
            raise ValueError("目录已变化。")
        yield None
        return
    flags = os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW
    fd = os.open(path.anchor, flags)
    try:
        for name in path.parts[1:]:
            child = os.open(name, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        if _migration_dir_id(os.fstat(fd)) != expected:
            raise ValueError("目录已变化。")
        yield fd
    finally:
        os.close(fd)


def prepare_migration_directories(ticket: _ConfirmedMigration) -> _ConfirmedMigration:
    """After approval, before journal begin. Bind only the missing levels in the frozen plan."""
    if not isinstance(ticket, _ConfirmedMigration):
        raise ValueError("未确认迁移。")
    snap = ticket.snapshot
    plan = snap.plan
    # Re-stat listed members only. Never rediscover files or adopt a raced-in directory.
    if not plan.families or migration_snapshot(plan) != snap:
        raise ValueError("确认后目录或文件已变化。")
    created = {}

    def prepare(target, binding):
        if not binding.missing:
            return binding
        parent = target.parents[len(binding.missing) - 1]
        identity = binding.target
        for leaf in binding.missing:
            child = parent / leaf
            with _migration_directory(parent, identity) as fd:
                name = child if fd is None else leaf
                if child not in created:
                    os.mkdir(name, 0o700, dir_fd=fd)  # EEXIST must fail, including links.
                    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
                    if fd is not None and (info.st_uid != os.geteuid() or info.st_mode & 0o077):
                        raise PermissionError("新目录归属或权限异常。")
                    created[child] = _migration_dir_id(info)
                identity = created[child]
                if _migration_dir_id(child.lstat()) != identity:
                    raise ValueError("新目录已变化。")
            parent = child
        return _MigrationDirs(binding.source, identity)

    roots = prepare(plan.target_root, snap.roots)
    parents = tuple(prepare((plan.target_root / family.files[0].target).parent, ids)
                    for family, ids in zip(plan.families, snap.parents))
    ready = _MigrationSnapshot(plan, roots, parents)
    if migration_snapshot(plan) != ready:
        raise ValueError("创建目录时文件或路径已变化。")
    return _ConfirmedMigration(ready)


def _migration_stage_name():
    return ".vd-" + os.urandom(16).hex() + ".part"


def _sync_migration_stage(handle):
    handle.flush()
    os.fsync(handle.fileno())


def _copy_migration_bytes(source, stage, size):
    digest = hashlib.sha256()
    remaining = size
    while remaining:
        block = source.read(min(remaining, 1024 * 1024))
        if not block or stage.write(block) != len(block):
            raise OSError("复制不完整。")
        digest.update(block)
        remaining -= len(block)
    if source.read(1):
        raise ValueError("复制时源文件变大。")
    _sync_migration_stage(stage)
    stage.seek(0)
    check = hashlib.sha256()
    for block in iter(lambda: stage.read(1024 * 1024), b""):
        check.update(block)
    if stage.tell() != size or digest.digest() != check.digest():
        raise OSError("暂存文件校验失败。")
    return digest.hexdigest()


def _expected_desktop_bytes(raw: bytes, item: MigrationFile) -> Optional[bytes]:
    """Derive deterministic rewritten .desktop bytes when conflict-renamed; preserve URL strictly."""
    if item.target.suffix.lower() != ".desktop" or item.source.name == item.target.name:
        return None
    if len(raw) > 16384:
        raise ValueError("改名的原链内容过大。")
    try:
        lines = raw.decode("utf-8").splitlines()
    except UnicodeDecodeError as exc:
        raise ValueError("改名的原链内容无效。") from exc
    if (len(lines) != 6 or lines[:4] != ["[Desktop Entry]", "Encoding=UTF-8", "Type=Link", "Name=" + item.source.stem]
            or not lines[4].startswith("URL=") or lines[5] != "Icon=text-html"):
        raise ValueError("改名的原链内容无效。")
    url = lines[4][4:]
    if not web_host(url) or any(ch in url for ch in ("\r", "\n")):
        raise ValueError("改名的原链地址无效。")
    safe_name = item.target.stem.replace("\n", " ").replace("\r", " ")
    if safe_name != item.target.stem:
        raise ValueError("改名的原链名称无效。")
    return (
        "[Desktop Entry]\n"
        "Encoding=UTF-8\n"
        "Type=Link\n"
        f"Name={safe_name}\n"
        f"URL={url}\n"
        "Icon=text-html\n"
    ).encode("utf-8")


def _stage_expected_for_source(source, item: MigrationFile):
    """Return (expected_size, expected_digest) for item from an open verified source stream."""
    if item.target.suffix.lower() == ".desktop" and item.source.name != item.target.name:
        raw = source.read(16385)
        if len(raw) != item.size or source.read(1):
            raise ValueError("源文件内容已变化。")
        rewritten = _expected_desktop_bytes(raw, item)
        assert rewritten is not None
        return len(rewritten), hashlib.sha256(rewritten).hexdigest()
    return item.size, _migration_digest(source)


def stage_migration_file(ticket: _ConfirmedMigration, family_index: int, file_index: int,
                         *, stage_leaf: Optional[str] = None,
                         allowed_targets: Tuple[str, ...] = ()) -> MigrationStage:
    """Return a verified temporary copy only. S4b must journal, revalidate and publish without replacement."""
    if not isinstance(ticket, _ConfirmedMigration) or family_index < 0 or file_index < 0:
        raise ValueError("没有确认此文件。")
    snap = ticket.snapshot
    plan, ids = snap.plan, snap.parents[family_index]
    if ids.missing or snap.roots.missing:
        raise ValueError("尚未准备确认的目标目录。")
    family = plan.families[family_index]
    item = family.files[file_index]
    old, new = plan.source_root, plan.target_root
    src, dst = (old / item.source).parent, (new / item.target).parent
    allowed_set = set(allowed_targets)

    def check_family():
        if _migration_dirs(old, new) != snap.roots or _migration_dirs(src, dst) != ids:
            raise ValueError("目录已变化。")
        occupied = {_migration_key(name) for name in os.listdir(dst if dest_fd is None else dest_fd)
                    if name not in allowed_set}
        for member in family.files:
            _check_migration_file((old / member.source).lstat(), member)
            if _migration_key(member.target.name) in occupied:
                raise FileExistsError("目标已被占用。")

    with _migration_directory(src, ids.source) as src_fd, _migration_directory(dst, ids.target) as dest_fd:
        check_family()
        renamed_desktop = (item.target.suffix.lower() == ".desktop" and item.source.name != item.target.name)
        if shutil.disk_usage(dst).free < max(item.size, 16384 if renamed_desktop else item.size):
            raise OSError("暂存空间不足。")
        flags = getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0)
        read_flags = flags | os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
        src_name = old / item.source if src_fd is None else item.source.name
        with os.fdopen(os.open(src_name, read_flags, dir_fd=src_fd), "rb") as source:
            before = os.fstat(source.fileno())
            _check_migration_file(before, item)
            name = _migration_stage_name() if stage_leaf is None else stage_leaf
            if not re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", name):
                raise ValueError("无效的暂存名。")
            path = dst / name
            create_flags = flags | os.O_CREAT | os.O_EXCL | os.O_RDWR
            fd = os.open(path if dest_fd is None else name, create_flags, 0o600, dir_fd=dest_fd)
            # Never clean by path on failure, another writer may already own that name.
            with os.fdopen(fd, "w+b") as stage:
                if renamed_desktop:
                    raw = source.read(16385)
                    if len(raw) != item.size or source.read(1):
                        raise ValueError("复制时源文件已变化。")
                    rewritten = _expected_desktop_bytes(raw, item)
                    assert rewritten is not None
                    expected_size = len(rewritten)
                    digest = _copy_migration_bytes(io.BytesIO(rewritten), stage, expected_size)
                else:
                    expected_size = item.size
                    digest = _copy_migration_bytes(source, stage, expected_size)
                check_family()
                after = os.fstat(source.fileno())
                _check_migration_file(after, item)
                if before.st_ctime_ns != after.st_ctime_ns:
                    raise ValueError("复制时源文件已变化。")
                info = os.fstat(stage.fileno())
                entry = os.stat(path if dest_fd is None else name, dir_fd=dest_fd, follow_symlinks=False)
                if dest_fd is not None:
                    os.fsync(dest_fd)
                if (not info.st_ino or info.st_nlink != 1 or info.st_size != expected_size
                        or _is_download_link(entry) or not os.path.samestat(info, entry)):
                    raise ValueError("暂存文件已变化。")
                return MigrationStage(path, info.st_size, digest, info.st_dev, info.st_ino)


# Append-only records in a caller-provided private directory. Never trust a path from disk.
def _sync_migration_journal(stream):
    stream.flush()
    os.fsync(stream.fileno())


def _journal_publish(folder, fd, leaf, data):
    temp = ".vd-" + os.urandom(16).hex() + ".tmp"
    flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_BINARY", 0)
    handle = os.open(folder / temp if fd is None else temp, flags, 0o600, dir_fd=fd)
    with os.fdopen(handle, "wb") as stream:
        if stream.write(data) != len(data):
            raise OSError("迁移日志写入不完整。")
        _sync_migration_journal(stream)
    # A failed publication deliberately leaves the temp alone. Never replace another record.
    if fd is None:  # Windows test adapter: os.rename refuses an existing destination.
        os.rename(folder / temp, folder / leaf)
    else:
        import ctypes
        libc = ctypes.CDLL(None, use_errno=True)
        rename = getattr(libc, "renameat2", None)
        if rename is None:
            raise OSError("系统不支持独占日志提交。")
        rename.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        if rename(fd, os.fsencode(temp), fd, os.fsencode(leaf), 1) != 0:  # RENAME_NOREPLACE
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err))
        os.fsync(fd)


@contextmanager
def _journal_reader(folder, fd, leaf, limit, *, links=1):
    name = folder / leaf if fd is None else leaf
    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    if (_is_download_link(info) or not stat.S_ISREG(info.st_mode) or info.st_nlink != links
            or not 0 < info.st_size <= limit):
        raise ValueError("迁移记录或暂存文件无效。")
    flags = os.O_RDONLY | getattr(os, "O_BINARY", 0) | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as stream:
        opened = os.fstat(stream.fileno())
        if not os.path.samestat(info, opened) or opened.st_nlink != links or opened.st_size != info.st_size:
            raise ValueError("文件已被替换。")
        yield stream, opened
        after = os.fstat(stream.fileno())
        if ((opened.st_size, opened.st_mtime_ns, opened.st_ctime_ns, opened.st_nlink) !=
                (after.st_size, after.st_mtime_ns, after.st_ctime_ns, after.st_nlink)
                or not os.path.samestat(info, os.stat(name, dir_fd=fd, follow_symlinks=False))
                or (fd is not None and not os.path.samestat(os.fstat(fd), folder.lstat()))):
            raise ValueError("读取时文件已变化。")


def _private_migration_store(info, directory):
    # No permissive fallback on platforms without POSIX ownership and mode checks.
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if (os.name != "posix" or not expected(info.st_mode) or info.st_uid != os.geteuid()
            or info.st_mode & 0o077 or (not directory and info.st_nlink != 1)):
        raise PermissionError("恢复目录须归当前用户独占，目录权限 0700，文件权限 0600。")


def _read_journal_record(folder, fd, leaf, key, limit):
    import hmac
    with _journal_reader(folder, fd, leaf, limit) as (stream, _):
        raw = stream.read(limit + 1)
    tag, sep, body = raw.partition(b"\n")
    expected = hmac.new(key, body, hashlib.sha256).hexdigest().encode("ascii")
    if not sep or len(raw) > limit or not hmac.compare_digest(tag, expected):
        raise ValueError("迁移日志认证失败。")
    return body


def _inspection_ticket(folder, task, key):
    # Decode only a trusted begin. Re-encoding must match exactly in migration_journal.
    identity = _migration_dir_id(folder.lstat())
    with _migration_directory(folder, identity) as fd:
        raw = _read_journal_record(folder, fd, task + ".begin", key, 8 * 1024 * 1024)
    header = f"VDJ2|{task}|begin|{identity[0]}:{identity[1]}\n".encode()
    if not raw.startswith(header):
        raise ValueError("任务或日志目录不匹配。")
    data, roots, parents = json.loads(raw[len(header):])
    old, new, groups, skipped = data
    families = tuple(MigrationFamily(tuple(MigrationFile(Path(src), Path(dst), size, stamp, dev, ino)
                                           for src, dst, size, stamp, dev, ino in files))
                     for files, in groups)
    plan = MigrationPlan(Path(old), Path(new), families, skipped)

    def dirs(row):
        return _MigrationDirs(*(tuple(part) for part in row))

    return _ConfirmedMigration(_MigrationSnapshot(plan, dirs(roots), tuple(map(dirs, parents))))


def migration_task(directory, vault, action, *, task=None, ticket=None, group=0, index=0):
    """Caller supplies independent private storage. Reopening by ID grants inspection only."""
    try:
        return _migration_task(directory, vault, action, task, ticket, group, index)
    except (OSError, ValueError, TypeError, IndexError) as exc:
        if action not in ("inspect", "inspect-family"):
            raise
        raise ValueError("无法核实暂存记录。保留原文件和所有副本，人工核对后重新确认并新建任务。") from exc


def _migration_task(directory, vault, action, task, ticket, group, index):
    if action not in ("begin", "stage", "inspect", "commit", "commit-family", "inspect-family", "cleanup-family"):
        raise ValueError("不支持此迁移操作。")
    logs, store = _checked_download_path(directory), _checked_download_path(vault)
    store_id = _migration_dir_id(store.lstat())
    if (store_id == _migration_dir_id(logs.lstat()) or store in logs.parents or logs in store.parents):
        raise ValueError("恢复目录必须与日志目录分开。")
    if action not in ("inspect", "inspect-family"):
        if not isinstance(ticket, _ConfirmedMigration):
            raise ValueError("未确认迁移。")
        plan = ticket.snapshot.plan
        if any(p == store or p in store.parents for p in (plan.source_root, plan.target_root)):
            raise ValueError("请使用独立的恢复目录。")
    with _migration_directory(store, store_id) as fd:
        _private_migration_store(os.fstat(fd) if fd is not None else store.lstat(), True)
        if action == "begin":
            task, key = os.urandom(16).hex(), os.urandom(32)
            migration_journal(logs, task, key, ticket, "begin", group, index)
            _journal_publish(store, fd, task + ".key", key)
        elif not isinstance(task, str) or not re.fullmatch("[0-9a-f]{32}", task):
            raise ValueError("缺少有效的任务编号。")
        with _journal_reader(store, fd, task + ".key", 32) as (stream, info):
            _private_migration_store(info, False)
            saved = stream.read(33)
        if len(saved) != 32 or (action == "begin" and saved != key):
            raise ValueError("恢复凭据异常。请保留文件并人工核对。")
        if action == "begin":
            return task
        if action in ("inspect", "inspect-family"):
            ticket = _inspection_ticket(logs, task, saved)
        return migration_journal(logs, task, saved, ticket, action, group, index)


def _link_migration_member(dst, fd, leaf, target, verified):
    """Keep both names. Link the verified descriptor, never replace a target or unlink by path."""
    name = leaf if fd is not None else dst / leaf
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    with os.fdopen(os.open(name, flags, dir_fd=fd), "rb") as stage:
        info = os.fstat(stage.fileno())
        if (not os.path.samestat(info, verified) or info.st_nlink != 1 or not stat.S_ISREG(info.st_mode)
                or info.st_size != verified.st_size or info.st_mtime_ns != verified.st_mtime_ns
                or info.st_ctime_ns != verified.st_ctime_ns):
            raise ValueError("落盘前暂存文件已变化。")
        if fd is None:  # Windows test adapter. The open handle excludes deletion.
            os.link(name, dst / target, follow_symlinks=False)
        else:
            # Linux linkat(AT_SYMLINK_FOLLOW) from our own pinned FD. Missing procfs or hard-link
            # support must fail; never fall back to moving a possibly substituted path.
            os.link(f"/proc/self/fd/{stage.fileno()}", target, dst_dir_fd=fd, follow_symlinks=True)
            os.fsync(stage.fileno())
            os.fsync(fd)


def _migration_digest(stream):
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(block)
    return digest.hexdigest()


def _verified_sibling_targets(folder, fd, dst, dest_fd, task, key, begin_tag, family, group, exclude_index, logs_set):
    """Return target leaf names of sibling members proven published (linked/committed) by this task."""
    import hmac
    exempt = []
    dest_entries = set(os.listdir(dst if dest_fd is None else dest_fd))
    for sib in range(len(family.files)):
        if sib == exclude_index:
            continue
        stem = f"{task}.{group}.{sib}"
        c_leaf = stem + ".commit"
        d_leaf = stem + ".committed"
        if d_leaf in logs_set and c_leaf not in logs_set:
            raise ValueError("兄弟成员提交记录异常。")
        if c_leaf not in logs_set:
            continue
        i_hdr = f"VDJ2|{stem}|intent|".encode() + begin_tag + b"\n"
        intent = _read_journal_record(folder, fd, stem + ".intent", key, 1024)
        if not intent.startswith(i_hdr):
            raise ValueError("兄弟成员意图不匹配。")
        s_leaf = intent[len(i_hdr):].decode("ascii")
        if not re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", s_leaf):
            raise ValueError("兄弟成员暂存名无效。")
        i_tag = hmac.new(key, intent, hashlib.sha256).hexdigest().encode("ascii")
        s_pfx = f"VDJ2|{stem}|stage|".encode() + i_tag + b"\n"
        stage_rec = _read_journal_record(folder, fd, stem + ".stage", key, 1024)
        if not stage_rec.startswith(s_pfx + s_leaf.encode("ascii") + b"|"):
            raise ValueError("兄弟成员暂存回执不匹配。")
        s_tag = hmac.new(key, stage_rec, hashlib.sha256).hexdigest().encode("ascii")
        commit_exp = f"VDJ2|{stem}|commit|".encode() + s_tag
        if _read_journal_record(folder, fd, c_leaf, key, 1024) != commit_exp:
            raise ValueError("兄弟成员提交意图不匹配。")
        parts = stage_rec[len(s_pfx):].decode("ascii").split("|")
        if len(parts) != 4:
            raise ValueError("兄弟成员暂存回执格式无效。")
        dev_ino, size_s, digest_s = parts[1], parts[2], parts[3]
        exp_size = int(size_s)
        t_leaf = family.files[sib].target.name
        if t_leaf not in dest_entries:
            if d_leaf in logs_set:
                raise ValueError("已提交的兄弟成员目标缺失。")
            continue
        with _journal_reader(dst, dest_fd, s_leaf, exp_size, links=2) as (s_stream, s_info):
            with _journal_reader(dst, dest_fd, t_leaf, exp_size, links=2) as (_, t_info):
                if (f"{s_info.st_dev}:{s_info.st_ino}" != dev_ino or s_info.st_size != exp_size
                        or not os.path.samestat(s_info, t_info) or _migration_digest(s_stream) != digest_s):
                    raise ValueError("兄弟成员目标身份不匹配。")
        if d_leaf in logs_set:
            c_tag = hmac.new(key, commit_exp, hashlib.sha256).hexdigest().encode("ascii")
            rec_exp = f"VDJ2|{stem}|committed|".encode() + c_tag + b"\n" + stage_rec[len(s_pfx):]
            if _read_journal_record(folder, fd, d_leaf, key, 1024) != rec_exp:
                raise ValueError("兄弟成员提交回执不匹配。")
        exempt.append(t_leaf)
    return tuple(exempt)


def _unlink_migration_verified(folder, fd, leaf, expected_dev_ino, expected_size, *, links=1, expected_mtime=None,
                               expected_digest=None, item=None):
    """Unlink one verified regular file inside a pinned directory; never unlink links or swapped files."""
    name = leaf if fd is not None else folder / leaf
    info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    if (_is_download_link(info) or not stat.S_ISREG(info.st_mode) or info.st_nlink != links
            or info.st_size != expected_size or f"{info.st_dev}:{info.st_ino}" != expected_dev_ino
            or (expected_mtime is not None and info.st_mtime_ns != expected_mtime)):
        raise ValueError("待清理文件身份不匹配。")
    if expected_digest is not None:
        with _journal_reader(folder, fd, leaf, expected_size, links=links) as (stream, opened):
            if f"{opened.st_dev}:{opened.st_ino}" != expected_dev_ino:
                raise ValueError("待清理文件身份已变化。")
            if item is not None:
                _, actual_digest = _stage_expected_for_source(stream, item)
            else:
                actual_digest = _migration_digest(stream)
            if actual_digest != expected_digest:
                raise ValueError("待清理文件内容不匹配。")
    after = os.stat(name, dir_fd=fd, follow_symlinks=False)
    if not os.path.samestat(info, after) or after.st_nlink != links:
        raise ValueError("待清理文件已变化。")
    os.unlink(name, dir_fd=fd)
    if fd is not None:
        os.fsync(fd)


def _auth_committed_member_meta(folder, fd, task, key, begin_tag, group, idx):
    """Authenticate full VDJ2 chain (intent->stage->commit->committed) for one member and return metadata."""
    import hmac
    stem = f"{task}.{group}.{idx}"
    i_hdr = f"VDJ2|{stem}|intent|".encode() + begin_tag + b"\n"
    intent = _read_journal_record(folder, fd, stem + ".intent", key, 1024)
    if not intent.startswith(i_hdr):
        raise ValueError("成员意图不匹配。")
    leaf = intent[len(i_hdr):].decode("ascii")
    if not re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", leaf):
        raise ValueError("成员暂存名无效。")
    i_tag = hmac.new(key, intent, hashlib.sha256).hexdigest().encode("ascii")
    s_pfx = f"VDJ2|{stem}|stage|".encode() + i_tag + b"\n"
    stage_rec = _read_journal_record(folder, fd, stem + ".stage", key, 1024)
    if not stage_rec.startswith(s_pfx + leaf.encode("ascii") + b"|"):
        raise ValueError("成员暂存回执不匹配。")
    s_tag = hmac.new(key, stage_rec, hashlib.sha256).hexdigest().encode("ascii")
    commit_exp = f"VDJ2|{stem}|commit|".encode() + s_tag
    if _read_journal_record(folder, fd, stem + ".commit", key, 1024) != commit_exp:
        raise ValueError("成员提交意图不匹配。")
    c_tag = hmac.new(key, commit_exp, hashlib.sha256).hexdigest().encode("ascii")
    payload = stage_rec[len(s_pfx):]
    rec_exp = f"VDJ2|{stem}|committed|".encode() + c_tag + b"\n" + payload
    committed_rec = _read_journal_record(folder, fd, stem + ".committed", key, 1024)
    if committed_rec != rec_exp:
        raise ValueError("成员提交回执不匹配。")
    parts = payload.decode("ascii").split("|")
    if len(parts) != 4:
        raise ValueError("成员提交回执格式无效。")
    return {
        "leaf": leaf,
        "dev_ino": parts[1],
        "size": int(parts[2]),
        "digest": parts[3],
        "committed_tag": hmac.new(key, committed_rec, hashlib.sha256).hexdigest(),
    }


def migration_journal(directory, task, key, ticket, action, group, index):
    """Read or append authenticated member/family records."""
    import hmac
    valid_actions = ("begin", "stage", "check", "inspect", "commit",
                     "commit-family", "inspect-family", "cleanup-family")
    if (not isinstance(ticket, _ConfirmedMigration) or not isinstance(key, bytes) or len(key) != 32
            or not re.fullmatch("[0-9a-f]{32}", task) or action not in valid_actions
            or type(group) is not int or type(index) is not int or min(group, index) < 0):
        raise ValueError("迁移日志参数无效。")
    snap = ticket.snapshot
    plan = snap.plan
    if snap.roots.missing or any(ids.missing for ids in snap.parents):
        raise ValueError("请在开始日志前准备确认的目标目录。")
    folder = _checked_download_path(directory)
    if any(root == folder or root in folder.parents for root in (plan.source_root, plan.target_root)):
        raise ValueError("请使用独立日志目录。")
    folder_id = _migration_dir_id(folder.lstat())
    if folder_id in snap.roots or any(folder_id in pair for pair in snap.parents):
        raise ValueError("日志目录与迁移目录重合。")

    def sign(body):
        return hmac.new(key, body, hashlib.sha256).hexdigest().encode("ascii")

    def publish(leaf, body):
        _journal_publish(folder, fd, leaf, sign(body) + b"\n" + body)
        if read(leaf, len(body) + 65) != body:
            raise ValueError("迁移日志回读不匹配。")

    def read(leaf, limit):
        return _read_journal_record(folder, fd, leaf, key, limit)

    with _migration_directory(folder, folder_id) as fd:
        begin = (f"VDJ2|{task}|begin|{folder_id[0]}:{folder_id[1]}\n" + json.dumps(snap, default=os.fspath,
                 separators=(",", ":"))).encode("utf-8")
        if len(begin) + 65 > 8 * 1024 * 1024:
            raise ValueError("迁移快照过大。")
        if action == "begin":
            return publish(task + ".begin", begin)
        if read(task + ".begin", len(begin) + 65) != begin:
            raise ValueError("迁移快照不匹配。")
        begin_tag = sign(begin)
        family = plan.families[group]
        if action == "commit-family":
            fam_leaf = f"{task}.{group}.family"
            logs_now = set(os.listdir(folder if fd is None else fd))
            if fam_leaf in logs_now:
                raise ValueError("整组已提交，请先核对。")
            for i in range(len(family.files)):
                stem_i = f"{task}.{group}.{i}"
                if (stem_i + ".intent") not in logs_now and (stem_i + ".stage") not in logs_now:
                    migration_journal(directory, task, key, ticket, "stage", group, i)
                else:
                    st = migration_journal(directory, task, key, ticket, "inspect", group, i)
                    if st["status"] != "verified":
                        raise ValueError(f"成员 {i} 状态为 {st['status']}，停止整组提交并保留原文件。")
            committed_tags = []
            for i in range(len(family.files)):
                res = migration_journal(directory, task, key, ticket, "commit", group, i)
                if res["status"] != "committed":
                    raise ValueError("成员提交未完成。")
                rec_bytes = read(f"{task}.{group}.{i}.committed", 1024)
                committed_tags.append(sign(rec_bytes).decode("ascii"))
            fam_body = (f"VDJ2|{task}.{group}|family|" + "|".join(committed_tags)).encode("ascii")
            publish(fam_leaf, fam_body)
            return {
                "status": "committed",
                "group": group,
                "members": [{"index": i, "path": plan.target_root / family.files[i].target, "status": "committed"}
                            for i in range(len(family.files))],
            }
        if action == "cleanup-family":
            logs_now = set(os.listdir(folder if fd is None else fd))
            fam_leaf = f"{task}.{group}.family"
            cln_leaf = f"{task}.{group}.cleanup"
            done_leaf = f"{task}.{group}.cleaned"
            if fam_leaf not in logs_now:
                raise ValueError("整组尚未完成提交核验，禁止清理原文件。")
            if cln_leaf in logs_now or done_leaf in logs_now:
                raise ValueError("已有清理记录，请先核对状态。")
            metas = [_auth_committed_member_meta(folder, fd, task, key, begin_tag, group, i)
                     for i in range(len(family.files))]
            fam_exp = (f"VDJ2|{task}.{group}|family|" + "|".join(m["committed_tag"] for m in metas)).encode("ascii")
            fam_rec = read(fam_leaf, 4096)
            if fam_rec != fam_exp:
                raise ValueError("整组提交回执不匹配，禁止清理原文件。")
            src = (plan.source_root / family.files[0].source).parent
            dst = (plan.target_root / family.files[0].target).parent
            ids = snap.parents[group]
            if _migration_dirs(plan.source_root, plan.target_root) != snap.roots or _migration_dirs(src, dst) != ids:
                raise ValueError("迁移目录已变化，停止清理并保留原文件。")
            # Full pre-cleanup verification of EVERY target, .part alias, and source before any unlink.
            with _migration_directory(src, ids.source) as src_fd, _migration_directory(dst, ids.target) as dest_fd:
                for i, member in enumerate(family.files):
                    m = metas[i]
                    with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=2) as (t_st, t_inf):
                        if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"] or _migration_digest(t_st) != m["digest"]:
                            raise ValueError("目标文件校验失败，停止清理并保留原文件。")
                    with _journal_reader(dst, dest_fd, m["leaf"], m["size"], links=2) as (_, p_inf):
                        if f"{p_inf.st_dev}:{p_inf.st_ino}" != m["dev_ino"]:
                            raise ValueError("暂存别名身份不匹配，停止清理并保留原文件。")
                    with _journal_reader(src, src_fd, member.source.name, member.size, links=1) as (s_st, s_inf):
                        _check_migration_file(s_inf, member)
                        exp_sz, exp_dg = _stage_expected_for_source(s_st, member)
                        if exp_sz != m["size"] or exp_dg != m["digest"]:
                            raise ValueError("源文件校验失败，停止清理并保留原文件。")
                cln_body = f"VDJ2|{task}.{group}|cleanup|".encode() + sign(fam_rec)
                publish(cln_leaf, cln_body)

                retained_parts = []
                retained_sources = []
                # Phase A: unlink verified .part hard-link aliases first (sources stay 100% untouched).
                for i, member in enumerate(family.files):
                    m = metas[i]
                    try:
                        _unlink_migration_verified(dst, dest_fd, m["leaf"], m["dev_ino"], m["size"], links=2)
                    except (OSError, ValueError):
                        retained_parts.append(dst / m["leaf"])
                if retained_parts:
                    retained_sources = [src / member.source.name for member in family.files]
                    return {
                        "status": "cleanup_incomplete",
                        "group": group,
                        "retained_parts": retained_parts,
                        "retained_sources": retained_sources,
                        "verified_targets": [dst / member.target.name for member in family.files],
                        "message": "目标文件已写入，部分暂存别名未能清理；已保留全部原文件，请人工核对。",
                    }
                # Phase B: re-verify ALL targets intact at nlink==1 before removing ANY source!
                for i, member in enumerate(family.files):
                    m = metas[i]
                    with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=1) as (t_st, t_inf):
                        if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"] or _migration_digest(t_st) != m["digest"]:
                            raise ValueError("目标文件复核失败，已保留全部原文件。")
                # Phase C: unlink verified sources one-by-one; never remove any target on failure.
                for i, member in enumerate(family.files):
                    m = metas[i]
                    try:
                        t_now = os.stat(member.target.name if dest_fd is not None else dst / member.target.name,
                                        dir_fd=dest_fd, follow_symlinks=False)
                        if (not stat.S_ISREG(t_now.st_mode) or t_now.st_nlink != 1
                                or f"{t_now.st_dev}:{t_now.st_ino}" != m["dev_ino"] or t_now.st_size != m["size"]):
                            raise ValueError("目标文件状态异常。")
                        _unlink_migration_verified(
                            src, src_fd, member.source.name, f"{member.device}:{member.inode}", member.size,
                            links=1, expected_mtime=member.mtime_ns, expected_digest=m["digest"], item=member)
                    except (OSError, ValueError):
                        retained_sources.append(src / member.source.name)
                if retained_sources:
                    return {
                        "status": "cleanup_incomplete",
                        "group": group,
                        "retained_parts": [],
                        "retained_sources": retained_sources,
                        "verified_targets": [dst / member.target.name for member in family.files],
                        "message": "目标文件已安全写入，部分原文件未能自动清理，请人工核对处理。",
                    }
                # Phase D: final check that all targets remain intact and no source/.part remains.
                dest_after = set(os.listdir(dst if dest_fd is None else dest_fd))
                src_after = set(os.listdir(src if src_fd is None else src_fd))
                for i, member in enumerate(family.files):
                    m = metas[i]
                    if m["leaf"] in dest_after or member.source.name in src_after:
                        raise ValueError("清理后仍有残留文件，请人工核对。")
                    with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=1) as (_, t_inf):
                        if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"]:
                            raise ValueError("目标文件复核失败。")
            cleaned_body = f"VDJ2|{task}.{group}|cleaned|".encode() + sign(cln_body)
            publish(done_leaf, cleaned_body)
            return {
                "status": "cleaned",
                "group": group,
                "retained_parts": [],
                "retained_sources": [],
                "verified_targets": [dst / member.target.name for member in family.files],
            }
        if action == "inspect-family":
            logs_now = set(os.listdir(folder if fd is None else fd))
            fam_leaf = f"{task}.{group}.family"
            cln_leaf = f"{task}.{group}.cleanup"
            done_leaf = f"{task}.{group}.cleaned"
            if done_leaf in logs_now and cln_leaf not in logs_now:
                raise ValueError("清理回执缺少清理意图。")
            if cln_leaf in logs_now:
                if fam_leaf not in logs_now:
                    raise ValueError("清理记录缺少整组提交回执。")
                metas = [_auth_committed_member_meta(folder, fd, task, key, begin_tag, group, i)
                         for i in range(len(family.files))]
                fam_exp = (f"VDJ2|{task}.{group}|family|" + "|".join(m["committed_tag"] for m in metas)).encode("ascii")
                fam_rec = read(fam_leaf, 4096)
                if fam_rec != fam_exp:
                    raise ValueError("整组提交回执不匹配。")
                cln_exp = f"VDJ2|{task}.{group}|cleanup|".encode() + sign(fam_rec)
                cln_rec = read(cln_leaf, 1024)
                if cln_rec != cln_exp:
                    raise ValueError("清理意图不匹配。")
                has_done = done_leaf in logs_now
                if has_done:
                    done_exp = f"VDJ2|{task}.{group}|cleaned|".encode() + sign(cln_rec)
                    if read(done_leaf, 1024) != done_exp:
                        raise ValueError("清理完成回执不匹配。")
                src = (plan.source_root / family.files[0].source).parent
                dst = (plan.target_root / family.files[0].target).parent
                ids = snap.parents[group]
                if _migration_dirs(plan.source_root, plan.target_root) != snap.roots or _migration_dirs(src, dst) != ids:
                    raise ValueError("迁移目录已变化。")
                retained_parts = []
                retained_sources = []
                member_rows = []
                with _migration_directory(src, ids.source) as src_fd, _migration_directory(dst, ids.target) as dest_fd:
                    dest_entries = set(os.listdir(dst if dest_fd is None else dest_fd))
                    src_entries = set(os.listdir(src if src_fd is None else src_fd))
                    for i, member in enumerate(family.files):
                        m = metas[i]
                        part_exists = m["leaf"] in dest_entries
                        src_exists = member.source.name in src_entries
                        exp_links = 2 if part_exists else 1
                        with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=exp_links) as (t_st, t_inf):
                            if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"] or _migration_digest(t_st) != m["digest"]:
                                raise ValueError("目标文件身份或内容不匹配。")
                        if part_exists:
                            with _journal_reader(dst, dest_fd, m["leaf"], m["size"], links=2) as (_, p_inf):
                                if f"{p_inf.st_dev}:{p_inf.st_ino}" != m["dev_ino"]:
                                    raise ValueError("暂存别名身份不匹配。")
                            retained_parts.append(dst / m["leaf"])
                        if src_exists:
                            s_inf = os.stat(member.source.name if src_fd is not None else src / member.source.name,
                                            dir_fd=src_fd, follow_symlinks=False)
                            _check_migration_file(s_inf, member)
                            retained_sources.append(src / member.source.name)
                        m_st = "cleaned" if (not part_exists and not src_exists) else "cleanup_incomplete"
                        member_rows.append({"index": i, "source": member.source, "target": member.target,
                                            "status": m_st, "path": dst / member.target.name})
                if has_done:
                    if retained_parts or retained_sources:
                        raise ValueError("清理完成回执与残留文件不匹配。")
                    return {"status": "cleaned", "group": group, "members": member_rows,
                            "retained_parts": [], "retained_sources": []}
                return {
                    "status": "cleanup_incomplete",
                    "group": group,
                    "members": member_rows,
                    "retained_parts": retained_parts,
                    "retained_sources": retained_sources,
                    "message": "目标文件已安全写入，清理尚未完成，请人工核对残留文件。",
                }
            member_rows = []
            committed_tags = []
            for i, member in enumerate(family.files):
                stem_i = f"{task}.{group}.{i}"
                if (stem_i + ".intent") not in logs_now:
                    if (stem_i + ".stage") in logs_now or (stem_i + ".commit") in logs_now or (stem_i + ".committed") in logs_now:
                        raise ValueError("成员日志残缺。")
                    member_rows.append({"index": i, "source": member.source, "target": member.target,
                                        "status": "unstarted", "path": plan.target_root / member.target})
                    continue
                res = migration_journal(directory, task, key, ticket, "inspect", group, i)
                row = {"index": i, "source": member.source, "target": member.target,
                       "status": res["status"], "path": res["path"]}
                if "message" in res:
                    row["message"] = res["message"]
                member_rows.append(row)
                if res["status"] == "committed":
                    committed_tags.append(sign(read(stem_i + ".committed", 1024)).decode("ascii"))
            statuses = [r["status"] for r in member_rows]
            all_committed = all(s == "committed" for s in statuses)
            if fam_leaf in logs_now:
                if not all_committed:
                    raise ValueError("整组回执与成员状态不匹配。")
                exp_fam = (f"VDJ2|{task}.{group}|family|" + "|".join(committed_tags)).encode("ascii")
                if read(fam_leaf, 4096) != exp_fam:
                    raise ValueError("整组提交回执不匹配。")
                fam_status = "committed"
            elif all_committed:
                fam_status = "partial"  # All members linked & receipted, but family barrier not yet persisted.
            elif any(s in ("committed", "linked", "pending") for s in statuses):
                fam_status = "partial"
            elif all(s == "verified" for s in statuses):
                fam_status = "staged"
            elif all(s == "unstarted" for s in statuses):
                fam_status = "unstarted"
            else:
                fam_status = "manual"
            return {"status": fam_status, "group": group, "members": member_rows}
        item = family.files[index]
        stem = f"{task}.{group}.{index}"
        header = f"VDJ2|{stem}|intent|".encode() + begin_tag + b"\n"
        stage_header = f"VDJ2|{stem}|stage|".encode()
        if action == "stage":
            # Reserve this exact member before copying. A missing receipt is not permission to retry.
            entries = os.listdir(folder if fd is None else fd)
            if stem + ".stage" in entries or stem + ".intent" in entries:
                raise FileExistsError("已有暂存记录或未完成的意图。")
            leaf = _migration_stage_name()
            if not re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", leaf):
                raise ValueError("无效的暂存名。")
            intent = header + leaf.encode("ascii")
            publish(stem + ".intent", intent)
            result = stage_migration_file(ticket, group, index, stage_leaf=leaf)
            if result.path.name != leaf:
                raise ValueError("暂存文件与计划不符。")
            payload = f"{leaf}|{result.device}:{result.inode}|{result.size}|{result.sha256}"
            publish(stem + ".stage", stage_header + sign(intent) + b"\n" + payload.encode("ascii"))
            return result
        intent = read(stem + ".intent", 1024)
        if not intent.startswith(header):
            raise ValueError("迁移意图不匹配。")
        leaf = intent[len(header):].decode("ascii")
        if not re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", leaf):
            raise ValueError("无效的暂存名。")
        prefix = stage_header + sign(intent) + b"\n"
        src = (plan.source_root / item.source).parent
        dst = (plan.target_root / item.target).parent
        ids = snap.parents[group]
        def check_members():
            if _migration_dirs(plan.source_root, plan.target_root) != snap.roots or _migration_dirs(src, dst) != ids:
                raise ValueError("迁移目录已变化。")
            for member in family.files:
                _check_migration_file((plan.source_root / member.source).lstat(), member)

        check_members()
        with _migration_directory(dst, ids.target) as dest_fd:
            pending, done = stem + ".commit", stem + ".committed"
            logs = set(os.listdir(folder if fd is None else fd))
            publishing = pending in logs
            if (done in logs and not publishing) or (publishing and action != "inspect"):
                raise ValueError("已有提交记录，请先核对。")
            exempt_siblings = set(_verified_sibling_targets(
                folder, fd, dst, dest_fd, task, key, begin_tag, family, group, index, logs))
            target = dst / item.target.name
            occupied = os.listdir(dst if dest_fd is None else dest_fd)
            linked = publishing and target.name in occupied
            allowed_names = set(exempt_siblings)
            if linked:
                allowed_names.add(target.name)  # Only this exact name can be justified by the receipt below.
            keys = {_migration_key(n) for n in occupied if n not in allowed_names}
            if any(_migration_key(f.target.name) in keys for f in family.files):
                raise FileExistsError("目标已被占用。")
            try:
                record = read(stem + ".stage", 1024)
            except FileNotFoundError:
                if action != "inspect" or publishing:
                    raise
                return {"status": "manual", "path": dst / leaf,
                        "message": "缺少已认证回执。保留原文件和暂存文件，人工核对后重新确认并新建任务。"}
            # stage -> intent -> begin binds the exact target, parent IDs, task and member.
            commit = f"VDJ2|{stem}|commit|".encode() + sign(record)
            if publishing and read(pending, 1024) != commit:
                raise ValueError("提交意图不匹配。")
            renamed_desktop = (target.suffix.lower() == ".desktop" and item.source.name != target.name)
            max_stage_len = 16384 if renamed_desktop else item.size
            with _journal_reader(dst, dest_fd, leaf, max_stage_len, links=2 if linked else 1) as (stream, info):
                identity = f"{leaf}|{info.st_dev}:{info.st_ino}|{info.st_size}|".encode("ascii")
                if (not renamed_desktop and info.st_size != item.size) or not record.startswith(prefix + identity):
                    raise ValueError("暂存身份不匹配。")
                digest = _migration_digest(stream)
                if record != prefix + identity + digest.encode("ascii"):
                    raise ValueError("暂存身份或内容不匹配。")
            if action == "check":
                if renamed_desktop:
                    with _migration_directory(src, ids.source) as src_fd:
                        with _journal_reader(src, src_fd, item.source.name, item.size) as (source, original):
                            _check_migration_file(original, item)
                            exp_size, exp_digest = _stage_expected_for_source(source, item)
                            if info.st_size != exp_size or digest != exp_digest:
                                raise ValueError("暂存内容与源文件不匹配。")
                return MigrationStage(dst / leaf, info.st_size, digest, info.st_dev, info.st_ino)

            receipt = f"VDJ2|{stem}|committed|".encode() + sign(commit) + b"\n" + identity + digest.encode("ascii")
            if done in logs and (not linked or read(done, 1024) != receipt):
                raise ValueError("提交回执或最终文件不匹配。")
            with _migration_directory(src, ids.source) as src_fd:
                with _journal_reader(src, src_fd, item.source.name, item.size) as (source, original):
                    _check_migration_file(original, item)
                    exp_size, exp_digest = _stage_expected_for_source(source, item)
                    if info.st_size != exp_size or exp_digest != digest:
                        raise ValueError("源文件内容已变化。")
                    if action == "inspect" and not publishing:
                        return {"status": "verified", "path": dst / leaf}
                    if action == "commit":
                        publish(pending, commit)
                        check_members()
                        _link_migration_member(dst, dest_fd, leaf, target.name, info)
                        linked = True
                    if not linked:
                        return {"status": "pending", "path": target}
                    with _journal_reader(dst, dest_fd, target.name, info.st_size, links=2) as (final, landed):
                        if not os.path.samestat(info, landed) or _migration_digest(final) != digest:
                            raise ValueError("最终文件身份或内容不匹配。")
                    other = os.stat(leaf if dest_fd is not None else dst / leaf, dir_fd=dest_fd, follow_symlinks=False)
                    if not os.path.samestat(info, other) or other.st_nlink != 2:
                        raise ValueError("暂存名称已变化。")
            check_members()
            if action == "commit":
                publish(done, receipt)
            status = "committed" if action == "commit" or done in logs else "linked"
            return {"status": status, "path": target}


def _migration_private_dirs() -> Tuple[Path, Path, Path]:
    base = DATA_DIR / "migration"
    base.mkdir(mode=0o700, parents=True, exist_ok=True)
    logs = base / "logs"
    vault = base / "vault"
    logs.mkdir(mode=0o700, exist_ok=True)
    vault.mkdir(mode=0o700, exist_ok=True)
    return base, logs, vault


def _preview_download_migration(plan: MigrationPlan, ask_confirm: bool = False) -> bool:
    print(f"{plan.source_root} → {plan.target_root}")
    total = sum(f.size for family in plan.families for f in family.files)
    print(f"可迁移 {len(plan.families)} 组，共 {format_size(total)}，跳过 {plan.skipped} 项。")
    for family in plan.families:
        for item in family.files:
            print(f"  {item.source} → {item.target}")
    if not ask_confirm or not plan.families:
        prompt = "没有可迁移的文件，按回车返回。" if not plan.families else "仅预览，未移动文件或更改目录。按回车返回。"
        input(prompt)
        return False
    confirm = input("输入 y 确认迁移以上文件并更改保存位置，直接回车取消：").strip()
    return confirm.lower() == "y"


def execute_confirmed_migration(approved: _ConfirmedMigration) -> Dict[str, Any]:
    base, logs, vault = _migration_private_dirs()
    lock_file = None
    try:
        if os.name == "posix":
            lock_fd = os.open(base / "migration.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
            lock_file = os.fdopen(lock_fd, "r+b")
            try:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as exc:
                raise RuntimeError("已有另一个迁移任务正在运行，请稍后再试。") from exc
        ready = prepare_migration_directories(approved)
        plan = ready.snapshot.plan
        task_id = migration_task(logs, vault, "begin", ticket=ready)
        cleaned = 0
        incomplete = 0
        failed = 0
        retained_parts: List[Path] = []
        retained_sources: List[Path] = []
        errors: List[str] = []
        for g in range(len(plan.families)):
            try:
                pub = migration_task(logs, vault, "commit-family", task=task_id, ticket=ready, group=g)
                if pub.get("status") != "committed":
                    raise RuntimeError("整组提交未完成。")
            except (OSError, ValueError, RuntimeError) as exc:
                failed += 1
                errors.append(f"第 {g + 1} 组提交失败：{exc}")
                continue
            try:
                cln = migration_task(logs, vault, "cleanup-family", task=task_id, ticket=ready, group=g)
                if cln.get("status") == "cleaned":
                    cleaned += 1
                else:
                    incomplete += 1
                    retained_parts.extend(cln.get("retained_parts", ()))
                    retained_sources.extend(cln.get("retained_sources", ()))
            except (OSError, ValueError, RuntimeError) as exc:
                incomplete += 1
                errors.append(f"第 {g + 1} 组目标已写入，但清理失败：{exc}")
        return {
            "task_id": task_id,
            "total": len(plan.families),
            "cleaned": cleaned,
            "incomplete": incomplete,
            "failed": failed,
            "retained_parts": retained_parts,
            "retained_sources": retained_sources,
            "errors": errors,
        }
    finally:
        if lock_file is not None:
            try:
                fcntl.flock(lock_file.fileno(), fcntl.LOCK_UN)
            except OSError:
                pass
            lock_file.close()


def change_download_dir(state: Dict[str, Any], new_dir_raw: str, interactive: bool = True) -> bool:
    nd = new_dir_raw.strip().strip('"').strip("'")
    if not nd:
        return False
    try:
        new_dir = _checked_download_path(Path(nd))
        old_dir = Path(state.get("DownloadDir") or default_download_dir()).expanduser().absolute()
        if (new_dir == old_dir or _is_protected_migrate_dir(new_dir)
                or (new_dir.exists() and old_dir.is_dir() and new_dir.samefile(old_dir))):
            cprint("请选择其他下载文件夹。", C.YELLOW)
            return False
        if interactive:
            answer = input("[1] 只改保存位置（默认）  [2] 预览并迁移历史下载  [3] 选单个无原链文件迁移  [0] 取消：").strip()
            if answer in ("2", "3"):
                selected = None
                if answer == "3":
                    selected = input("粘贴原目录里的视频或音频路径（回车取消）：").strip().strip('"')
                    if not selected:
                        return False
                plan = plan_download_migration(old_dir, new_dir, selected_media=selected)
                if not plan.families:
                    _preview_download_migration(plan, ask_confirm=False)
                    return False
                snap = migration_snapshot(plan)
                if not _preview_download_migration(snap.plan, ask_confirm=True):
                    return False
                approved = confirm_migration_snapshot(snap, approve=True)
                run = execute_confirmed_migration(approved)
                if run["failed"] > 0:
                    cprint(f"迁移未全部完成（成功 {run['cleaned'] + run['incomplete']}/{run['total']} 组，失败 {run['failed']} 组）。", C.YELLOW)
                    cprint(f"任务编号：{run['task_id']}；未完成组的原文件已保留，未更改保存位置，请先人工核对。", C.YELLOW)
                    for err in run["errors"]:
                        cprint(f"  - {err}", C.YELLOW)
                    return False
                save_state(dict(state, DownloadDir=str(new_dir)))
                state["DownloadDir"] = str(new_dir)
                if run["incomplete"] > 0:
                    cprint(f"已改为 {new_dir}，全部 {run['total']} 组已写入目标，但有 {run['incomplete']} 组原文件或临时文件未自动清理（任务 {run['task_id']}），请人工核对：", C.YELLOW)
                    for p in list(run["retained_parts"]) + list(run["retained_sources"]):
                        cprint(f"  - {p}", C.YELLOW)
                else:
                    cprint(f"已迁移 {run['cleaned']} 组并改为 {new_dir}，其余无关文件留在原处。", C.GREEN)
                return True
            if answer not in ("", "1"):
                return False
        new_dir.mkdir(parents=True, exist_ok=True)
        save_state(dict(state, DownloadDir=str(new_dir)))
        state["DownloadDir"] = str(new_dir)
        cprint(f"已改为 {new_dir}，原文件留在原处。", C.GREEN)
        return True
    except (EOFError, KeyboardInterrupt):
        return False
    except (OSError, ValueError, RuntimeError) as exc:
        cprint(f"未更改下载目录：{exc}", C.YELLOW)
        return False


def get_clipboard_text() -> str:
    cmds = []
    if os.environ.get("WAYLAND_DISPLAY") and shutil.which("wl-paste"):
        cmds.append(["wl-paste", "--no-newline"])
    if os.environ.get("DISPLAY"):
        if shutil.which("xclip"):
            cmds.append(["xclip", "-o", "-selection", "clipboard"])
        if shutil.which("xsel"):
            cmds.append(["xsel", "--clipboard", "--output"])
    for cmd in cmds:
        try:
            r = subprocess.run(cmd, capture_output=True, text=True, timeout=0.6)
            if r.returncode == 0 and r.stdout:
                return r.stdout
        except Exception:
            pass
    return ""


def write_url_shortcut_for_media(media_path: str, source_url: str, state: Dict[str, Any]) -> None:
    if not state.get("SaveUrlShortcut", True):
        return
    if not media_path or not web_host(source_url) or not os.path.isfile(media_path):
        return
    try:
        p = Path(media_path)
        desktop_file = p.with_suffix(".desktop")
        safe_name = p.stem.replace("\n", " ").replace("\r", " ")
        content = (
            "[Desktop Entry]\n"
            "Encoding=UTF-8\n"
            "Type=Link\n"
            f"Name={safe_name}\n"
            f"URL={source_url.strip()}\n"
            "Icon=text-html\n"
        )
        if desktop_file != p:
            write_private(desktop_file, content.encode())
    except OSError:
        pass


def read_downloaded_entries(record_file: Path, fallback_url: str = "") -> List[Tuple[str, str]]:
    if not record_file.exists():
        return []
    entries: List[Tuple[str, str]] = []
    for line in record_file.read_text(encoding="utf-8", errors="replace").splitlines():
        line = line.strip()
        if not line:
            continue
        fp, su = line, fallback_url
        if line.startswith("["):
            try:
                fp, su = json.loads(line)
                if not isinstance(fp, str) or not isinstance(su, str):
                    continue
                if su in ("", "NA"):
                    su = fallback_url
            except (ValueError, TypeError):
                continue
        elif "@@URL@@" in line:
            fp_part, u_part = line.split("@@URL@@", 1)
            fp = fp_part.strip()
            if u_part.strip() and u_part.strip() != "NA":
                su = u_part.strip()
        if fp and os.path.isfile(fp):
            entries.append((fp, su))
    return entries


def parse_range_expression(expr: str, max_idx: int) -> List[int]:
    result = set()
    for part in re.split(r"[,，\s]+", expr.strip()):
        if not part:
            continue
        m = re.match(r"^(\d+)\s*[-~～]\s*(\d+)$", part)
        if m:
            a, b = int(m.group(1)), int(m.group(2))
            if a > b:
                a, b = b, a
            for k in range(max(1, a), min(max_idx, b) + 1):
                result.add(k)
        elif part.isdigit():
            k = int(part)
            if 1 <= k <= max_idx:
                result.add(k)
    return sorted(result)


def format_compact_index_spec(indices: List[int]) -> str:
    if not indices:
        return ""
    s = sorted(set(indices))
    parts = []
    start = prev = s[0]
    for cur in s[1:]:
        if cur == prev + 1:
            prev = cur
        else:
            parts.append(str(start) if start == prev else f"{start}-{prev}")
            start = prev = cur
    parts.append(str(start) if start == prev else f"{start}-{prev}")
    return ",".join(parts)


def read_yes_no(prompt: str, default_yes: bool = True) -> bool:
    suffix = "[Y/n]" if default_yes else "[y/N]"
    if not sys.stdin.isatty():
        return default_yes
    try:
        ans = input(f"{prompt} {suffix}: ").strip().lower()
    except EOFError:
        return default_yes
    if not ans:
        return default_yes
    return ans in ("y", "yes", "1", "是")


# ============================================================================
# 4. Tool Paths, Updates & Non-Blocking Background Maintenance
# ============================================================================
class RuntimeEnv:
    def __init__(self) -> None:
        self.ytdlp_ver: str = ""
        self.ytdlp_path: str = ""
        self.ytdlp_managed: bool = False
        self.ytdlp_is_apt: bool = False
        self.apt_ytdlp_installed: bool = False
        self.apt_ytdlp_ver: str = ""
        self.deno_ver: str = ""
        self.ffmpeg_ver: str = ""
        self.aria2_ver: str = ""
        self.version_status: str = ""
        self.bili_account: Dict[str, Any] = {}
        self.yt_cookie: Dict[str, Any] = {}
        self.encoders: Optional[List[Dict[str, Any]]] = None
        self.cancel_requested: bool = False
        self._bg_lock = threading.Lock()
        self._bg_result: Optional[Dict[str, Any]] = None
        self._bg_done = threading.Event()
        self._bg_thread: Optional[threading.Thread] = None


ENV = RuntimeEnv()


def find_ytdlp(prefer_managed_only: bool = False) -> Optional[str]:
    return resolve_ytdlp(prefer_managed_only=prefer_managed_only, bin_dir=BIN_DIR)


def is_ytdlp_version_outdated(ver: str, max_age_days: int = 90) -> bool:
    """Detect ancient Debian/Ubuntu apt yt-dlp versions (e.g. 2023.03.04 / 2024.04.09)."""
    m = re.match(r"^(\d{4})\.(\d{2})\.(\d{2})", (ver or "").strip())
    if not m:
        return True
    try:
        v_date = datetime.date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
        return (datetime.date.today() - v_date).days > max_age_days
    except ValueError:
        return True


def find_tool(name: str) -> Optional[str]:
    local_bin = BIN_DIR / name
    if local_bin.exists() and os.access(local_bin, os.X_OK):
        return str(local_bin)
    return shutil.which(name)


def run_capture(cmd: List[str], timeout: int = 8) -> Tuple[int, str]:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, (r.stdout or "").strip()
    except Exception:
        return 1, ""


def detect_local_versions() -> None:
    info = ytdlp_runtime_info(bin_dir=BIN_DIR)
    yt = info["active_path"]
    ENV.ytdlp_path = yt
    ENV.ytdlp_managed = bool(info["is_managed"])
    ENV.ytdlp_is_apt = bool(info["is_apt_active"])
    ENV.apt_ytdlp_installed = bool(info["apt_installed"])
    ENV.apt_ytdlp_ver = str(info["apt_version"])
    ENV.ytdlp_ver = ""
    if yt:
        rc, out = run_capture([yt, "--version"], 5)
        ENV.ytdlp_ver = out.splitlines()[0].strip() if rc == 0 and out else ""
    dn = find_tool("deno")
    if dn:
        rc, out = run_capture([dn, "--version"], 5)
        m = re.search(r"deno\s+([^\s]+)", out) if rc == 0 else None
        ENV.deno_ver = m.group(1) if m else ""
    ff = find_tool("ffmpeg")
    if ff:
        rc, out = run_capture([ff, "-version"], 5)
        if rc == 0 and out:
            first = out.splitlines()[0]
            m = re.search(r"ffmpeg version\s+([^\s]+)", first)
            ENV.ffmpeg_ver = m.group(1) if m else "installed"
    a2 = find_tool("aria2c")
    if a2:
        rc, out = run_capture([a2, "--version"], 5)
        m = re.search(r"aria2\s+version\s+([^\s]+)", out) if rc == 0 else None
        ENV.aria2_ver = m.group(1) if m else ""


def curl_effective_url(url: str, proxy: str = "", timeout: int = 6) -> str:
    cmd = ["curl", "-q", "--proto", "=https", "--proto-redir", "=https", "-sI", "-L", "--max-time", str(timeout), "-o", os.devnull, "-w", "%{url_effective}"]
    if proxy:
        cmd += ["-x", proxy]
    cmd.append(url)
    rc, out = run_capture(cmd, timeout + 2)
    return out if rc == 0 else ""


def curl_fetch_text(url: str, proxy: str = "", timeout: int = 15) -> Optional[str]:
    cmd = ["curl", "-q", "--proto", "=https", "--proto-redir", "=https", "-fsSL", "--retry", "2", "--connect-timeout", "10", "--max-time", str(timeout)]
    if proxy:
        cmd += ["-x", proxy]
    cmd.append(url)
    rc, out = run_capture(cmd, timeout + 4)
    return out if rc == 0 and out else None


def download_file_curl(url: str, dest: Path, proxy: str = "") -> bool:
    dest.parent.mkdir(parents=True, exist_ok=True)
    cmd = ["curl", "-q", "--proto", "=https", "--proto-redir", "=https", "-fL", "--retry", "2", "--connect-timeout", "10", "-#", "-o", str(dest)]
    if proxy:
        cmd += ["-x", proxy]
    cmd.append(url)
    try:
        r = subprocess.run(cmd)
        return r.returncode == 0 and dest.exists() and dest.stat().st_size > 10000
    except Exception:
        return False


def parse_sha256sums(text: str) -> Dict[str, str]:
    sums: Dict[str, str] = {}
    for line in (text or "").splitlines():
        s = line.strip()
        if not s:
            continue
        m = re.match(r"^([0-9a-fA-F]{64})\s+\*?(\S+)$", s)
        if m:
            sums[m.group(2)] = m.group(1).lower()
    return sums


def verify_file_sha256(path: Path, expected_hex: str) -> bool:
    if not expected_hex or not re.fullmatch(r"[0-9a-fA-F]{64}", expected_hex):
        return False
    h = hashlib.sha256()
    try:
        with path.open("rb") as f:
            for chunk in iter(lambda: f.read(65536), b""):
                h.update(chunk)
        return h.hexdigest().lower() == expected_hex.lower()
    except OSError:
        return False


def ytdlp_candidate_assets(machine: Optional[str] = None) -> List[str]:
    import platform

    arch = (machine or platform.machine()).lower()
    if arch in ("x86_64", "amd64"):
        return ["yt-dlp_linux", "yt-dlp"]
    if arch in ("aarch64", "arm64"):
        return ["yt-dlp_linux_aarch64", "yt-dlp"]
    return ["yt-dlp"]


def install_or_update_ytdlp(state: Dict[str, Any], label: str = "更新") -> bool:
    """Download, SHA-256 verify, smoke-test, and atomically install independent yt-dlp into BIN_DIR.

    Never invokes `yt-dlp -U` and never touches /usr/bin/yt-dlp. Any download, checksum, or
    smoke-test failure cleans up the temp file and leaves any existing managed binary intact.
    """
    proxy = get_effective_proxy(state)
    BIN_DIR.mkdir(parents=True, exist_ok=True)
    target = BIN_DIR / "yt-dlp"

    cprint(f"\n[{label}] 正在查询 GitHub 官方 yt-dlp 最新版本与 SHA2-256SUMS 校验清单...", C.YELLOW)
    eff_url = curl_effective_url(f"{YTDLP_RELEASE_BASE}/latest", proxy, timeout=10)
    m_tag = re.search(r"/releases/tag/([^/\s]+)$", eff_url)
    if not m_tag:
        cprint("[失败] 无法连接 GitHub 获取 yt-dlp 最新版本号，现有内核未改动。请检查网络或按 [P] 设置代理。", C.RED)
        return False
    tag = m_tag.group(1)

    sums_raw = curl_fetch_text(f"{YTDLP_RELEASE_BASE}/download/{tag}/SHA2-256SUMS", proxy, timeout=15)
    sums = parse_sha256sums(sums_raw or "")
    if not sums:
        cprint(f"[失败] 无法获取官方 {tag} 的 SHA2-256SUMS 校验清单，已取消{label}（现有内核未改动）。", C.RED)
        return False

    candidates = ytdlp_candidate_assets()
    for idx, asset in enumerate(candidates):
        expected_sha = sums.get(asset)
        if not expected_sha:
            cprint(f"[提示] 官方校验清单中未包含 {asset}，跳过。", C.YELLOW)
            continue

        cprint(f"[{label}] 正在下载官方独立版 yt-dlp {tag} ({asset})...", C.YELLOW)
        tmp: Optional[Path] = None
        try:
            with tempfile.NamedTemporaryFile(dir=BIN_DIR, prefix=".yt-dlp.tmp.", delete=False) as f:
                tmp = Path(f.name)
            url = f"{YTDLP_RELEASE_BASE}/download/{tag}/{asset}"
            if not download_file_curl(url, tmp, proxy):
                cprint(f"[失败] {asset} 下载失败，现有内核未改动。请检查网络或按 [P] 设置代理。", C.RED)
                return False

            if not verify_file_sha256(tmp, expected_sha):
                cprint(f"[失败] {asset} SHA-256 校验不匹配，已自动回滚并保留原内核！", C.RED)
                return False

            tmp.chmod(0o755)
            rc, out = run_capture([str(tmp), "--version"], 15)
            if rc == 0 and out:
                ver = out.splitlines()[0].strip()
                os.replace(tmp, target)
                tmp = None
                ENV.ytdlp_ver = ver
                ENV.ytdlp_path = str(target)
                ENV.ytdlp_managed = True
                ENV.ytdlp_is_apt = False
                apt_st = get_apt_ytdlp_status()
                ENV.apt_ytdlp_installed = bool(apt_st["installed"])
                ENV.apt_ytdlp_ver = str(apt_st["version"])
                ENV.version_status = f"{ver} [独立内核·已{label}]"
                state["YtDlpAvailableVersion"] = ""
                save_state(state)
                cprint(f"[完成] 独立版 yt-dlp {ver} 已通过 SHA-256 校验并就绪 ({target})！", C.GREEN)
                if ENV.apt_ytdlp_installed:
                    cprint("       提示：本程序固定优先调用独立内核，系统 apt 版 yt-dlp 不会抢占，也无需卸载。", C.GRAY)
                return True

            if idx + 1 < len(candidates):
                cprint(f"[提示] {asset} 在当前系统试运行未通过（可能因 glibc 或 /tmp noexec 限制），自动切换官方通用独立脚本 {candidates[idx + 1]}...", C.YELLOW)
                continue
            cprint("[失败] 下载的 yt-dlp 试运行校验未通过，已自动回滚并保留原内核。", C.RED)
            return False
        except OSError as exc:
            cprint(f"[失败] 写入独立版 yt-dlp 失败: {exc}（现有内核未改动）", C.RED)
            return False
        finally:
            if tmp is not None:
                tmp.unlink(missing_ok=True)

    cprint("[失败] 未找到可用的官方独立版 yt-dlp 资产，现有内核未改动。", C.RED)
    return False


def parse_apt_simulate_remove(output: str) -> List[str]:
    """Parse package names listed under 'The following packages will be REMOVED:' from `apt-get -s remove`."""
    removed: List[str] = []
    in_removed = False
    for raw_line in (output or "").splitlines():
        if re.match(r"^The following packages will be REMOVED:\s*$", raw_line.strip()):
            in_removed = True
            continue
        if in_removed:
            if not raw_line.startswith((" ", "\t")) or not raw_line.strip():
                in_removed = False
                continue
            for tok in raw_line.strip().split():
                pkg = tok.rstrip("*").split(":", 1)[0].strip()
                if pkg:
                    removed.append(pkg)
    return removed


def inspect_apt_ytdlp_removal() -> Dict[str, Any]:
    """Dry-run `apt-get -s remove yt-dlp` (no sudo, no autoremove) to check reverse dependencies."""
    apt_st = get_apt_ytdlp_status()
    if not apt_st["installed"]:
        return {"can_remove": False, "reason": "not_installed", "removed": [], "extra": [], "output": ""}
    apt_get = shutil.which("apt-get")
    if not apt_get:
        return {"can_remove": False, "reason": "no_apt_get", "removed": [], "extra": [], "output": ""}
    env = dict(os.environ, LC_ALL="C", LANG="C", DEBIAN_FRONTEND="noninteractive")
    try:
        r = subprocess.run(
            [apt_get, "-s", "remove", "yt-dlp"],
            capture_output=True,
            text=True,
            timeout=15,
            env=env,
        )
    except Exception as exc:
        return {"can_remove": False, "reason": "sim_error", "removed": [], "extra": [], "output": str(exc)}
    combined = ((r.stdout or "") + "\n" + (r.stderr or "")).strip()
    removed = parse_apt_simulate_remove(combined)
    extra = [p for p in removed if p != "yt-dlp"]
    if r.returncode != 0:
        return {"can_remove": False, "reason": "sim_failed", "removed": removed, "extra": extra, "output": combined}
    if "yt-dlp" not in removed:
        return {"can_remove": False, "reason": "not_in_plan", "removed": removed, "extra": extra, "output": combined}
    if extra:
        return {"can_remove": False, "reason": "reverse_deps", "removed": removed, "extra": extra, "output": combined}
    return {"can_remove": True, "reason": "ok", "removed": removed, "extra": [], "output": combined}


def offer_safe_apt_ytdlp_removal(state: Dict[str, Any]) -> bool:
    """Explicit, user-confirmed, non-destructive apt removal helper (never silent sudo, never autoremove)."""
    cprint("\n================ [可选] 安全检查并移除系统 apt 版 yt-dlp ================", C.CYAN)
    cprint("说明：通常【无需】移除系统 apt 版 yt-dlp！本程序已固定优先调用用户目录独立内核", C.GRAY)
    cprint(f"      ({BIN_DIR / 'yt-dlp'})，系统 /usr/bin/yt-dlp 不会被抢占，也不影响更新。", C.GRAY)

    if not find_ytdlp(prefer_managed_only=True):
        cprint("\n[前置检查] 尚未安装独立内核，移除 apt 版前必须先成功部署独立内核。", C.YELLOW)
        if not read_yes_no("是否先下载并校验独立版 yt-dlp？", True):
            return False
        if not install_or_update_ytdlp(state, "独立部署"):
            cprint("[中止] 独立内核未就绪，已取消移除 apt 版 yt-dlp。", C.RED)
            return False

    cprint("\n正在执行只读模拟检查：apt-get -s remove yt-dlp（不使用 autoremove）...", C.CYAN)
    sim = inspect_apt_ytdlp_removal()
    reason = sim["reason"]
    if reason == "not_installed":
        cprint("[提示] 当前系统未检测到通过 apt 安装的 yt-dlp 包。", C.GREEN)
        return False
    if reason == "reverse_deps":
        cprint("[已阻止] 检测到以下软件包依赖系统 yt-dlp，移除将会连带卸载它们：", C.RED)
        cprint("  " + ", ".join(sim["extra"]), C.YELLOW)
        cprint("为保护系统完整，本程序拒绝自动卸载。请直接保留 apt 版（独立内核已优先接管，互不冲突）。", C.CYAN)
        return False
    if not sim["can_remove"]:
        cprint(f"[中止] 模拟检查未通过（{reason}），未执行任何系统改动。", C.RED)
        if sim["output"]:
            cprint(sim["output"][:600], C.GRAY)
        return False

    cprint("[模拟通过] apt-get -s remove yt-dlp 仅会移除 yt-dlp 本身，不涉及其他软件包：", C.GREEN)
    cprint("  将被移除: yt-dlp（不使用 autoremove，不触碰任何其他依赖或独立内核）", C.WHITE)
    if not sys.stdin.isatty():
        cprint("[提示] 当前非交互终端，未执行移除。可手动运行：sudo apt-get remove yt-dlp", C.YELLOW)
        return False
    confirm = input("确认执行系统包移除？请输入大写 REMOVE 确认（其他任意键取消）: ").strip()
    if confirm != "REMOVE":
        cprint("已取消移除，系统 apt 版 yt-dlp 保持原样。", C.GRAY)
        return False

    is_root = hasattr(os, "geteuid") and os.geteuid() == 0
    if is_root:
        cmd = ["apt-get", "remove", "yt-dlp"]
    else:
        sudo_bin = shutil.which("sudo")
        if not sudo_bin:
            cprint("[提示] 当前账号无 sudo 命令，未执行移除。无需担心，独立内核已优先接管，功能完全正常。", C.YELLOW)
            cprint("       如需手动移除，请由管理员执行：apt-get remove yt-dlp", C.GRAY)
            return False
        cprint("\n即将调用 sudo apt-get remove yt-dlp（需要您亲自输入密码并确认，如无 sudo 权限可按 Ctrl+C 取消）...", C.YELLOW)
        cmd = [sudo_bin, "apt-get", "remove", "yt-dlp"]

    try:
        r = subprocess.run(cmd)
        detect_local_versions()
        if r.returncode == 0:
            cprint("[完成] 已通过 apt 安全移除系统 yt-dlp；当前继续使用独立内核。", C.GREEN)
            return True
        cprint(f"[未完成] apt-get remove 退出码 {r.returncode}（可能无 sudo 权限或您主动取消）。独立内核不受影响。", C.YELLOW)
        return False
    except KeyboardInterrupt:
        cprint("\n已取消移除，独立内核不受影响。", C.YELLOW)
        return False
    except OSError as exc:
        cprint(f"[失败] 无法调用移除命令: {exc}（独立内核不受影响）", C.RED)
        return False


def install_or_update_deno(state: Dict[str, Any], label: str = "安装") -> bool:
    import platform
    import zipfile

    arch = platform.machine().lower()
    asset = "deno-aarch64-unknown-linux-gnu.zip" if arch in ("aarch64", "arm64") else "deno-x86_64-unknown-linux-gnu.zip"
    cprint(f"\n[{label}] 正在下载 Deno ({asset})...", C.YELLOW)
    with tempfile.NamedTemporaryFile(dir=BIN_DIR, suffix=".zip", delete=False) as f:
        tmp_zip = Path(f.name)
    url = f"https://github.com/denoland/deno/releases/latest/download/{asset}"
    if not download_file_curl(url, tmp_zip, get_effective_proxy(state)):
        tmp_zip.unlink(missing_ok=True)
        cprint("[提示] Deno 下载失败（稍后可在 [U] 中重试）。", C.YELLOW)
        return False
    ok = False
    tmp_exe = None
    try:
        with zipfile.ZipFile(tmp_zip, "r") as zf:
            with zf.open("deno") as src, tempfile.NamedTemporaryFile(dir=BIN_DIR, prefix="deno.", delete=False) as dst:
                tmp_exe = Path(dst.name)
                shutil.copyfileobj(src, dst)
        tmp_exe.chmod(tmp_exe.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        rc, out = run_capture([str(tmp_exe), "--version"], 6)
        m = re.search(r"deno\s+([^\s]+)", out) if rc == 0 else None
        if m:
            tmp_exe.replace(BIN_DIR / "deno")
            ENV.deno_ver = m.group(1)
            state["DenoPendingUpdate"] = False
            state["DenoAvailableVersion"] = ""
            state["DenoLastCheck"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
            save_state(state)
            cprint(f"[完成] Deno {ENV.deno_ver} 已就绪！", C.GREEN)
            ok = True
        else:
            tmp_exe.unlink(missing_ok=True)
    except Exception as ex:
        cprint(f"[失败] 解压 Deno 失败: {ex}", C.RED)
    finally:
        tmp_zip.unlink(missing_ok=True)
        if tmp_exe:
            tmp_exe.unlink(missing_ok=True)
    return ok


def ensure_core_dependencies(state: Dict[str, Any]) -> bool:
    bootstrapped = False
    managed_yt = find_ytdlp(prefer_managed_only=True)
    need_fetch = managed_yt is None
    if need_fetch:
        sys_yt = shutil.which("yt-dlp")
        sys_ver = ""
        sys_is_apt = is_apt_managed_ytdlp(sys_yt) if sys_yt else False
        if sys_yt:
            rc, out = run_capture([sys_yt, "--version"], 5)
            sys_ver = out.splitlines()[0].strip() if rc == 0 and out else ""
        # Always deploy an independent updatable binary when none exists, or when AutoUpdate is ON
        # and the only yt-dlp found is apt-managed (blocks -U) or outdated. Respect AutoUpdate=False if sys_yt exists.
        if not sys_yt or (state.get("AutoUpdate", True) and (sys_is_apt or is_ytdlp_version_outdated(sys_ver, 60))):
            cprint("=" * 64, C.CYAN)
            if sys_is_apt:
                cprint(f"  检测到系统通过 apt 安装了 yt-dlp ({sys_ver or '未知'}，位于 {sys_yt})", C.YELLOW)
                cprint("  apt 版通常版本滞后且禁止自更新；正在自动部署独立可更新内核到用户目录（不影响系统包）...", C.CYAN)
            elif sys_yt:
                cprint(f"  检测到系统自带旧版 yt-dlp ({sys_ver or '未知'})，B站/YouTube 极易解析失败", C.YELLOW)
                cprint("  正在自动部署官方最新版 yt-dlp 到用户目录（不影响系统包）...", C.CYAN)
            else:
                cprint("  首次运行自动准备核心组件 (官方最新版 yt-dlp)", C.CYAN)
            cprint("=" * 64, C.CYAN)
            if not state.get("Proxy") and not get_system_proxy() and sys.stdin.isatty():
                cprint("提示：若国内直连 GitHub 较慢，可输入本地代理（如 http://127.0.0.1:7890），直接回车则直连。", C.GRAY)
                p_in = input("代理地址（直接回车跳过）: ").strip()
                if p_in:
                    state["Proxy"] = p_in
                    save_state(state)
            if install_or_update_ytdlp(state, "首次部署"):
                bootstrapped = True
            elif not sys_yt:
                cprint("请检查网络或代理后重新运行 video-downloader。", C.RED)
                sys.exit(1)
            else:
                cprint(f"[警告] 官方独立内核部署失败，暂回退到系统版 ({sys_ver or sys_yt})，稍后请按 [U]->[1] 更新！", C.YELLOW)
    if not find_tool("ffmpeg"):
        cprint("[警告] 未检测到 ffmpeg，请运行: sudo apt install ffmpeg", C.YELLOW)
    return bootstrapped


def show_failure_hint(site: str, state: Dict[str, Any]) -> None:
    if is_ytdlp_version_outdated(ENV.ytdlp_ver, 90):
        cprint(f"提示：当前 yt-dlp 版本过旧 ({ENV.ytdlp_ver})，极易导致 B站/YouTube 报 unable to extract play info！请返回主界面按 [U] -> [1] 升级最新版。", C.YELLOW)
    elif site == "Bilibili":
        cprint("提示：B站若报 unable to extract play info / 412，常见原因：", C.YELLOW)
        cprint("  1) 未登录 Cookie 或 Cookie 已失效 -> 按 [K] 导入最新 bilibili_cookies.txt 或开启浏览器直读；", C.GRAY)
        cprint("  2) 开了海外全局代理把 B 站流量代理出去了 -> 建议将 bilibili.com 设为直连，或检查代理设置 [P]。", C.GRAY)
    elif not get_effective_proxy(state) and site != "Bilibili":
        cprint("提示：访问 YouTube / 海外站若遇连接重置 (Connection reset by peer) 或超时，请按 [P] 配置本地代理（如 Clash http://127.0.0.1:7890 / 7897 或 v2rayN http://127.0.0.1:10809）。", C.YELLOW)


# ============================================================================
# 5. Cookies & Account Verification
# ============================================================================
def resolve_cookie_file(site: str) -> Optional[Path]:
    if site == "Bilibili":
        p = CONFIG_DIR / "bilibili_cookies.txt"
        if p.exists():
            return p
    elif site == "YouTube":
        p = CONFIG_DIR / "youtube_cookies.txt"
        if p.exists():
            return p
    common = CONFIG_DIR / "cookies.txt"
    return common if common.exists() else None


def inspect_cookie_auth(path: Path, keys: List[str]) -> Tuple[bool, bool, str]:
    now = int(time.time())
    has_auth = False
    valid_auth = False
    min_exp = 10 ** 18
    try:
        for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            clean = line[10:] if line.startswith("#HttpOnly_") else line
            if not clean.strip() or clean.startswith("#"):
                continue
            cols = clean.split("\t")
            if len(cols) >= 7 and cols[5] in keys:
                has_auth = True
                try:
                    exp = int(cols[4])
                except ValueError:
                    exp = 0
                if exp == 0 or exp > now:
                    valid_auth = True
                    if 0 < exp < min_exp:
                        min_exp = exp
    except OSError:
        pass
    exp_str = datetime.datetime.fromtimestamp(min_exp).strftime("%Y-%m-%d") if min_exp < 10 ** 18 else ""
    return has_auth, valid_auth, exp_str


def parse_bili_nav_json(raw: str, cookie_file: Path) -> Dict[str, Any]:
    leaf = cookie_file.name
    if raw:
        try:
            j = json.loads(raw)
            if j.get("code") == 0 and j.get("data", {}).get("isLogin"):
                data = j["data"]
                uname = str(data.get("uname", ""))
                is_vip = data.get("vipStatus") == 1
                vip_lbl = ("年度大会员 · 可下4K/高码率" if data.get("vipType") == 2 else "大会员 · 可下4K/高码率") if is_vip else "普通账号 · 最高1080P"
                return {"is_login": True, "summary": f"已登录 [{uname}] ({vip_lbl})  [{leaf}]", "color": C.GREEN, "short": f"已登录: {uname}"}
            return {"is_login": False, "summary": f"Cookie 已失效或未登录！({leaf}) — 请按 K 重新导入", "color": C.RED, "short": "Cookie已失效!"}
        except Exception:
            pass
    _, valid, exp = inspect_cookie_auth(cookie_file, ["SESSDATA"])
    if valid:
        return {"is_login": True, "summary": f"已加载 {leaf}（本地 SESSDATA 有效{f'至 {exp}' if exp else ''}）", "color": C.YELLOW, "short": leaf}
    return {"is_login": False, "summary": f"{leaf} 缺少有效 SESSDATA（请按 K 更新）", "color": C.RED, "short": "Cookie无效!"}


def fast_local_bili_status(state: Dict[str, Any]) -> Dict[str, Any]:
    if state.get("CookieMode") == "browser":
        b = state.get("CookieBrowser", "firefox")
        return {"is_login": None, "summary": f"实时直读浏览器 ({b}) — 下载时自动读取", "color": C.CYAN, "short": f"浏览器直读({b})"}
    cf = resolve_cookie_file("Bilibili")
    if not cf:
        return {"is_login": False, "summary": "未配置 Cookie（未登录常限 480P/720P，按 K 导入或开启浏览器直读）", "color": C.YELLOW, "short": "未登录"}
    _, valid, exp = inspect_cookie_auth(cf, ["SESSDATA"])
    if valid:
        return {"is_login": True, "summary": f"已加载 {cf.name}（本地有效{f'至 {exp}' if exp else ''}，后台验活中...）", "color": C.CYAN, "short": cf.name}
    return {"is_login": False, "summary": f"{cf.name} 缺少有效 SESSDATA（请按 K 更新）", "color": C.RED, "short": "Cookie无效!"}


def yt_cookie_status(state: Dict[str, Any]) -> Dict[str, Any]:
    if state.get("CookieMode") == "browser":
        return {"summary": f"实时直读浏览器 ({state.get('CookieBrowser', 'firefox')})", "color": C.CYAN}
    cf = resolve_cookie_file("YouTube")
    if not cf:
        return {"summary": "未配置（多数公开视频免登录可下；需登录视频按 K 导入）", "color": C.GRAY}
    has_a, valid, exp = inspect_cookie_auth(cf, ["SAPISID", "__Secure-3PAPISID", "LOGIN_INFO", "SID"])
    if valid:
        return {"summary": f"已加载 {cf.name}（{'有效至 ' + exp if exp else '含有效登录态'}）", "color": C.GREEN}
    if has_a:
        return {"summary": f"{cf.name} 登录 Cookie 已过期，请按 K 重新导入", "color": C.RED}
    return {"summary": f"{cf.name} 未含 YouTube 登录态", "color": C.YELLOW}


def start_background_maintenance(state: Dict[str, Any], skip_ytdlp: bool = False, force_all: bool = False) -> None:
    proxy = get_effective_proxy(state)
    bili_cf = resolve_cookie_file("Bilibili") if state.get("CookieMode") == "file" else None
    updates = force_all or state.get("AutoUpdate", True)
    cfg = {
        "proxy": proxy,
        "bili_cf": str(bili_cf) if bili_cf else "",
        "check_yt": bool(updates and not skip_ytdlp and ENV.ytdlp_ver),
        "check_deno": bool(updates and ENV.deno_ver and (force_all or check_interval_due(state.get("DenoLastCheck", ""), 7))),
        "check_aria2": bool(updates and ENV.aria2_ver and (force_all or check_interval_due(state.get("Aria2LastCheck", ""), 30))),
        "check_launcher": updates and (force_all or check_interval_due(state.get("LauncherLastCheck", ""), 7)),
    }
    if not any([cfg["bili_cf"], cfg["check_yt"], cfg["check_deno"], cfg["check_aria2"], cfg["check_launcher"]]):
        ENV._bg_done.set()
        return

    def worker() -> None:
        res: Dict[str, Any] = {}
        if cfg["bili_cf"]:
            cmd = ["curl", "-q", "-s", "--max-time", "5", "-b", cfg["bili_cf"], "-A", "Mozilla/5.0", "https://api.bilibili.com/x/web-interface/nav"]
            if proxy:
                cmd[2:2] = ["-x", proxy]
            _, out = run_capture(cmd, 7)
            res["bili_raw"] = out
            res["bili_cf"] = cfg["bili_cf"]
        if cfg["check_yt"]:
            u = curl_effective_url("https://github.com/yt-dlp/yt-dlp/releases/latest", proxy)
            m = re.search(r"/releases/tag/([^/\s]+)$", u)
            res["yt_remote"] = m.group(1) if m else ""
            res["yt_checked"] = True
        if cfg["check_deno"]:
            u = curl_effective_url("https://github.com/denoland/deno/releases/latest", proxy)
            m = re.search(r"/releases/tag/v?([^/\s]+)$", u)
            if m:
                res["deno_remote"] = m.group(1)
        if cfg["check_aria2"]:
            u = curl_effective_url("https://github.com/aria2/aria2/releases/latest", proxy)
            m = re.search(r"/releases/tag/release-([0-9.]+)$", u)
            if m:
                res["aria2_remote"] = m.group(1)
        if cfg["check_launcher"]:
            u = curl_effective_url(f"https://github.com/{APP_REPO}/releases/latest", proxy)
            m = re.search(r"/releases/tag/([^/\s]+)$", u)
            if m:
                res["launcher_remote"] = m.group(1)
        with ENV._bg_lock:
            ENV._bg_result = res
        ENV._bg_done.set()

    ENV._bg_done.clear()
    ENV._bg_thread = threading.Thread(target=worker, daemon=True)
    ENV._bg_thread.start()


def sync_background_maintenance(state: Dict[str, Any], wait_sec: float = 0.0) -> None:
    if wait_sec > 0:
        ENV._bg_done.wait(timeout=wait_sec)
    if not ENV._bg_done.is_set():
        return
    with ENV._bg_lock:
        res = ENV._bg_result
        ENV._bg_result = None
    if not res:
        return
    now_iso = datetime.datetime.now(datetime.timezone.utc).isoformat()
    dirty = False
    if res.get("yt_checked"):
        rv = res.get("yt_remote", "")
        if rv:
            if is_remote_newer(rv, ENV.ytdlp_ver):
                state["YtDlpAvailableVersion"] = rv
                ENV.version_status = f"{ENV.ytdlp_ver} [发现新版 {rv}，按 U 升级或下次启动自动升]"
                dirty = True
            else:
                ENV.version_status = f"{ENV.ytdlp_ver} (最新)"
                if state.get("YtDlpAvailableVersion"):
                    state["YtDlpAvailableVersion"] = ""
                    dirty = True
        elif "后台" in ENV.version_status:
            ENV.version_status = f"{ENV.ytdlp_ver} (后台检测超时，按 U 重试)"
    if res.get("deno_remote"):
        state["DenoLastCheck"] = now_iso
        state["DenoAvailableVersion"] = res["deno_remote"] if is_remote_newer(res["deno_remote"], ENV.deno_ver) else ""
        dirty = True
    if res.get("aria2_remote"):
        state["Aria2LastCheck"] = now_iso
        state["Aria2AvailableVersion"] = res["aria2_remote"] if is_remote_newer(res["aria2_remote"], ENV.aria2_ver) else ""
        dirty = True
    if res.get("launcher_remote"):
        state["LauncherLastCheck"] = now_iso
        state["LauncherAvailableVersion"] = res["launcher_remote"] if is_remote_newer(res["launcher_remote"], APP_VERSION) else ""
        dirty = True
    if "bili_raw" in res and state.get("CookieMode") == "file" and os.path.isfile(res["bili_cf"]):
        ENV.bili_account = parse_bili_nav_json(res["bili_raw"], Path(res["bili_cf"]))
    if dirty:
        save_state(state)


# ============================================================================
# 6. Unified Sweep-Line Bilingual ASS Subtitle Engine (Zero Overlap!)
# ============================================================================
def srt_time_to_ms(t: str) -> int:
    m = re.match(r"(\d+):(\d{2}):(\d{2})[,.](\d{1,3})", t.strip())
    if not m:
        return 0
    h, mn, s, ms = int(m.group(1)), int(m.group(2)), int(m.group(3)), int(m.group(4).ljust(3, "0")[:3])
    return ((h * 3600 + mn * 60 + s) * 1000) + ms


def format_ass_time(ms: int) -> str:
    ms = max(0, ms)
    cs = (ms // 10) % 100
    tot_s = ms // 1000
    h, rem = divmod(tot_s, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}.{cs:02d}"


def parse_srt_file(srt_path: str) -> List[Tuple[int, int, List[str]]]:
    raw = Path(srt_path).read_text(encoding="utf-8", errors="replace").lstrip("\ufeff")
    raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    raw_cues: List[Tuple[int, int, List[str]]] = []
    for blk in re.split(r"\n\n+", raw):
        lines = [ln.strip() for ln in blk.split("\n") if ln.strip()]
        if len(lines) < 2:
            continue
        t_idx = -1
        m_time = None
        for i in range(min(2, len(lines))):
            m = re.search(r"(\d+:\d{2}:\d{2}[,.]\d{1,3})\s*-->\s*(\d+:\d{2}:\d{2}[,.]\d{1,3})", lines[i])
            if m:
                t_idx = i
                m_time = m
                break
        if t_idx < 0 or m_time is None or t_idx + 1 >= len(lines):
            continue
        s_ms, e_ms = srt_time_to_ms(m_time.group(1)), srt_time_to_ms(m_time.group(2))
        if e_ms <= s_ms:
            continue
        t_lines = []
        for ln in lines[t_idx + 1 :]:
            c = re.sub(r"<[^>]+>", "", ln)
            for k, v in (("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", '"'), ("&#39;", "'"), ("&nbsp;", " ")):
                c = c.replace(k, v)
            c = c.strip()
            if c:
                t_lines.append(c)
        if t_lines:
            raw_cues.append((s_ms, e_ms, t_lines))

    # Deduplicate rolling YouTube captions & intra-track overlaps
    cleaned: List[List[Any]] = []
    for s_ms, e_ms, t_lines in sorted(raw_cues, key=lambda x: (x[0], x[1])):
        cur = list(t_lines)
        if cleaned:
            ps, pe, pl = cleaned[-1]
            if "\n".join(cur) == "\n".join(pl) and (s_ms - pe) <= 150:
                cleaned[-1][1] = max(pe, e_ms)
                continue
            if (e_ms - s_ms) < 45 and len(cur) == 1 and cur[0] in pl:
                continue
            if len(cur) >= 2 and pl and cur[0] == pl[-1] and (s_ms - pe) <= 180:
                cur.pop(0)
            if not cur:
                continue
            if s_ms < pe:
                if (s_ms - ps) >= 40:
                    cleaned[-1][1] = s_ms
                    if (cleaned[-1][1] - cleaned[-1][0]) < 40:
                        cleaned.pop()
                else:
                    for ln in cur:
                        if ln not in pl:
                            pl.append(ln)
                    cleaned[-1][1] = max(pe, e_ms)
                    continue
        cleaned.append([s_ms, e_ms, cur])
    return [(int(x[0]), int(x[1]), list(x[2])) for x in cleaned]


def detect_linux_cjk_font() -> str:
    if shutil.which("fc-list"):
        rc, out = run_capture(["fc-list", ":lang=zh", "family"], 4)
        if rc == 0 and out:
            fams = [x.split(",")[0].strip() for x in out.splitlines() if x.strip()]
            for pref in ("Noto Sans CJK SC", "Source Han Sans SC", "WenQuanYi Micro Hei", "Microsoft YaHei", "PingFang SC", "Droid Sans Fallback"):
                for f in fams:
                    if pref.lower() in f.lower():
                        return f
            if fams:
                return fams[0]
    return "Noto Sans CJK SC"


def build_merged_ass(primary_srt: str, secondary_srt: Optional[str], out_ass: str, video_w: int, video_h: int, font_scale: float = 1.0) -> None:
    if video_h > video_w:
        play_x, play_y = 1080, round(1080.0 * video_h / max(1, video_w))
        pri_sz, sec_sz, margin_lr, margin_v = round(50 * font_scale), round(36 * font_scale), 54, 88
    else:
        play_y, play_x = 1080, round(1080.0 * video_w / max(1, video_h))
        pri_sz, sec_sz, margin_lr, margin_v = round(54 * font_scale), round(38 * font_scale), 48, 34

    font = detect_linux_cjk_font()
    header = [
        "[Script Info]",
        "ScriptType: v4.00+",
        f"PlayResX: {play_x}",
        f"PlayResY: {play_y}",
        "WrapStyle: 0",
        "ScaledBorderAndShadow: yes",
        "Collisions: Normal",
        "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
        f"Style: SubPrimary,{font},{pri_sz},&H00FFFFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,2.8,1.4,2,{margin_lr},{margin_lr},{margin_v},1",
        f"Style: SubSecondary,{font},{sec_sz},&H007AE8FF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.2,1.2,2,{margin_lr},{margin_lr},{margin_v},1",
        "",
        "[Events]",
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text",
    ]

    pri_cues = parse_srt_file(primary_srt)
    sec_cues = parse_srt_file(secondary_srt) if (secondary_srt and os.path.isfile(secondary_srt)) else []

    def esc(lines: List[str]) -> str:
        return r"\N".join(lines).replace("{", r"\{").replace("}", r"\}")

    dialogues: List[str] = []
    if not sec_cues:
        for s, e, lines in pri_cues:
            dialogues.append(f"Dialogue: 0,{format_ass_time(s)},{format_ass_time(e)},SubPrimary,,0,0,0,,{esc(lines)}")
    else:
        # O((N+M) log(N+M)) sweep-line into ONE unified Layer-0 layout box -> mathematically zero overlap
        events: List[Tuple[int, int, int, Tuple[int, int, List[str]]]] = []
        for c in pri_cues:
            events.append((c[0], 1, 1, c))
            events.append((c[1], -1, 1, c))
        for c in sec_cues:
            events.append((c[0], 1, 2, c))
            events.append((c[1], -1, 2, c))
        events.sort(key=lambda x: (x[0], x[1]))

        cur_pri = None
        cur_sec = None
        merged: List[List[Any]] = []
        i, n = 0, len(events)
        while i < n:
            t = events[i][0]
            while i < n and events[i][0] == t:
                _, delta, track, cue = events[i]
                if track == 1:
                    if delta == -1:
                        if cur_pri is cue:
                            cur_pri = None
                    else:
                        cur_pri = cue
                else:
                    if delta == -1:
                        if cur_sec is cue:
                            cur_sec = None
                    else:
                        cur_sec = cue
                i += 1
            if i >= n:
                break
            t_next = events[i][0]
            if (t_next - t) < 40 or (cur_pri is None and cur_sec is None):
                continue
            if cur_pri and cur_sec:
                style = "SubPrimary"
                txt = f"{esc(cur_pri[2])}\\N{{\\rSubSecondary}}{esc(cur_sec[2])}"
            elif cur_pri:
                style = "SubPrimary"
                txt = esc(cur_pri[2])
            else:
                style = "SubSecondary"
                txt = esc(cur_sec[2])
            if merged and merged[-1][2] == style and merged[-1][3] == txt and (t - merged[-1][1]) <= 60:
                merged[-1][1] = t_next
            else:
                merged.append([t, t_next, style, txt])
        for s, e, style, txt in merged:
            dialogues.append(f"Dialogue: 0,{format_ass_time(s)},{format_ass_time(e)},{style},,0,0,0,,{txt}")

    Path(out_ass).write_text("\n".join(header + dialogues) + "\n", encoding="utf-8-sig")


# ============================================================================
# 7. Hardware GPU Auto-Detection & Audio Stripping / Subtitle Burning
# ============================================================================
def get_available_encoders() -> List[Dict[str, Any]]:
    if ENV.encoders is not None:
        return ENV.encoders
    ff = find_tool("ffmpeg")
    encs: List[Dict[str, Any]] = []
    if ff:
        base = [ff, "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.1", "-frames:v", "2"]
        probes = [
            ("hevc_nvenc", True, "NVIDIA GPU: HEVC (H.265 省空间高速)", "NVENC", ["-c:v", "hevc_nvenc", "-preset", "p2", "-rc", "vbr", "-cq", "23", "-pix_fmt", "yuv420p"]),
            ("h264_nvenc", True, "NVIDIA GPU: H.264 (极速高兼容)", "NVENC", ["-c:v", "h264_nvenc", "-preset", "p2", "-rc", "vbr", "-cq", "21", "-pix_fmt", "yuv420p"]),
        ]
        has_nv = False
        for eid, is_gpu, lbl, short, args in probes:
            rc, _ = run_capture(base + args + ["-f", "null", "-"], 6)
            if rc == 0:
                has_nv = True
                encs.append({"id": eid, "is_gpu": is_gpu, "label": lbl, "short": short})
        if not has_nv and os.path.exists("/dev/dri/renderD128"):
            for eid, lbl, codec in [
                ("hevc_vaapi", "Linux VAAPI GPU: HEVC (Intel/AMD 硬件加速)", "hevc_vaapi"),
                ("h264_vaapi", "Linux VAAPI GPU: H.264 (Intel/AMD 高兼容加速)", "h264_vaapi"),
            ]:
                rc, _ = run_capture(
                    [ff, "-hide_banner", "-loglevel", "error", "-vaapi_device", "/dev/dri/renderD128", "-f", "lavfi", "-i", "color=c=black:s=256x256:d=0.1", "-frames:v", "2", "-vf", "format=nv12,hwupload", "-c:v", codec, "-f", "null", "-"],
                    6,
                )
                if rc == 0:
                    encs.append({"id": eid, "is_gpu": True, "label": lbl, "short": "VAAPI"})
    encs.append({"id": "libx264", "is_gpu": False, "label": "CPU 软件压制 (libx264，通用最稳)", "short": "CPU"})
    ENV.encoders = encs
    return encs


def probe_video_info(media_path: str) -> Tuple[int, int, float, str]:
    ffp = find_tool("ffprobe")
    if not ffp:
        raise RuntimeError("缺少 ffprobe，无法校验音视频轨道")
    rc, out = run_capture([ffp, "-v", "error", "-show_entries",
                           "stream=codec_type,codec_name,width,height:format=duration", "-of", "json", media_path], 10)
    try:
        if rc != 0:
            raise ValueError
        data = json.loads(out)
        streams = data["streams"]
        video = next(st for st in streams if st["codec_type"] == "video")
        audio = next((st for st in streams if st["codec_type"] == "audio"), None)
        duration = data.get("format", {}).get("duration")
        return (int(video["width"]), int(video["height"]), float(duration or 0) if duration != "N/A" else 0.0,
                (audio.get("codec_name") or "unknown") if audio else "")
    except (ValueError, KeyError, TypeError, StopIteration) as exc:
        raise RuntimeError("ffprobe 未能读取有效的视频轨道") from exc


def strip_audio_if_present(media_path: str) -> None:
    _, _, _, acodec = probe_video_info(media_path)
    if not acodec:
        return
    ff = find_tool("ffmpeg")
    if not ff:
        raise RuntimeError("缺少 FFmpeg，无法移除音轨")
    p = Path(media_path)
    cprint(f"  [纯视频处理] 检测到原流含音轨 ({acodec})，正在无损剥离音轨...", C.CYAN)
    cmd = [ff, "-nostdin", "-hide_banner", "-loglevel", "error", "-i", str(p), "-map", "0:v:0", "-c:v", "copy", "-an", "-map_metadata", "0"]
    if p.suffix.lower() == ".mp4":
        cmd += ["-movflags", "+faststart"]
    with tempfile.TemporaryDirectory(dir=p.parent, prefix=".vd_audio_") as scratch:
        tmp = Path(scratch) / p.name
        if subprocess.run(cmd + [str(tmp)]).returncode or probe_video_info(str(tmp))[3]:
            raise RuntimeError("剥离音轨失败，已保留原片")
        tmp.replace(p)
    cprint("  [纯视频完成] 已无损剥离音轨（仅保留视频画面）。", C.GREEN)


# ============================================================================
# 8. Non-Blocking Esc / Ctrl+C Watcher & yt-dlp / FFmpeg Runners
# ============================================================================
class KeyCancelGuard:
    def __init__(self) -> None:
        self._old_settings = None
        self._old_sigint = None

    def __enter__(self) -> "KeyCancelGuard":
        ENV.cancel_requested = False
        self._old_sigint = signal.getsignal(signal.SIGINT)
        signal.signal(signal.SIGINT, self._on_sigint)
        if HAS_TERMIOS and sys.stdin.isatty():
            try:
                self._old_settings = termios.tcgetattr(sys.stdin.fileno())
                tty.setcbreak(sys.stdin.fileno())
            except Exception:
                self._old_settings = None
        return self

    def _on_sigint(self, _signum: int, _frame: Any) -> None:
        ENV.cancel_requested = True

    def poll_cancel(self) -> bool:
        if ENV.cancel_requested:
            return True
        if HAS_TERMIOS and self._old_settings is not None and sys.stdin.isatty():
            try:
                while select.select([sys.stdin], [], [], 0)[0]:
                    ch = os.read(sys.stdin.fileno(), 1)
                    if ch in (b"\x1b", b"\x03"):  # Esc or Ctrl+C
                        ENV.cancel_requested = True
                        return True
            except Exception:
                pass
        return False

    def __exit__(self, *_args: Any) -> None:
        if HAS_TERMIOS and self._old_settings is not None and sys.stdin.isatty():
            try:
                termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, self._old_settings)
            except Exception:
                pass
        if self._old_sigint is not None:
            signal.signal(signal.SIGINT, self._old_sigint)


def kill_process_group(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass
    try:
        proc.wait(timeout=2)
    except Exception:
        pass


def build_ytdlp_context(site: str, state: Dict[str, Any], url: str = "", override_sub: Optional[bool] = None, aria2_conn: int = 0) -> Dict[str, Any]:
    out_dir = get_effective_download_dir(site, state, url, override_sub)
    args = [
        "--config-location", str(LOCAL_CONF),
        "--encoding", "utf-8",
        "--embed-metadata",
        "--concurrent-fragments", "8",
        "--http-chunk-size", "10M",
        "--socket-timeout", "15",
        "--retries", "6",
        "--fragment-retries", "6",
        "-S", "res,fps,proto:https",
        "-P", str(out_dir),
    ]
    manual_proxy = state.get("Proxy", "").strip()
    sys_proxy = "" if manual_proxy else get_system_proxy()
    eff_proxy = manual_proxy or sys_proxy
    if eff_proxy:
        args += ["--proxy", eff_proxy]

    aria2_exe = find_tool("aria2c")
    aria2_active = False
    aria2_note = "yt-dlp 原生 10M 分块"
    if site == "YouTube":
        aria2_note = "yt-dlp 原生 10M 分块（YouTube 自动规避 aria2c 限速）"
    elif state.get("UseAria2", True) and aria2_exe:
        if eff_proxy.lower().startswith("socks"):
            aria2_note = "yt-dlp 原生 10M 分块（SOCKS 代理自动回退）"
        elif eff_proxy and any(c.isspace() or c in "\"'`" or ord(c) < 32 or ord(c) == 127 for c in eff_proxy):
            aria2_note = "yt-dlp 原生 10M 分块（代理格式不兼容 aria2c，自动回退）"
        else:
            conn = aria2_conn if aria2_conn > 0 else (4 if site == "Bilibili" else 8)
            a_opts = f"-x {conn} -s {conn} -k 1M --min-split-size=1M --file-allocation=none --check-certificate=true --connect-timeout=10 --timeout=15 --lowest-speed-limit=80K --max-tries=5 --retry-wait=1 --console-log-level=warn --summary-interval=0 --show-console-readout=true --human-readable=true --enable-color=false"
            if not manual_proxy and sys_proxy:
                a_opts += f" --all-proxy={sys_proxy}"
            args += ["--downloader", "http:aria2c", "--downloader", "https:aria2c", "--downloader-args", f"aria2c:{a_opts}"]
            aria2_active = True
            aria2_note = f"aria2c 多线程加速 ({conn} 线程) + 10M 分块"

    cookie_label = "无"
    temp_cookie: Optional[Path] = None
    if state.get("CookieMode") == "browser":
        b = state.get("CookieBrowser", "firefox")
        args += ["--cookies-from-browser", b]
        cookie_label = f"浏览器直读 ({b})"
    else:
        cf = resolve_cookie_file(site)
        if cf:
            with tempfile.NamedTemporaryFile(prefix="vd_cookies_", suffix=".txt", delete=False) as f:
                temp_cookie = Path(f.name)
                try:
                    with cf.open("rb") as src:
                        shutil.copyfileobj(src, f)
                except BaseException:
                    temp_cookie.unlink(missing_ok=True)
                    raise
            args += ["--cookies", str(temp_cookie)]
            cookie_label = cf.name

    return {
        "args": args,
        "out_dir": out_dir,
        "temp_cookie": temp_cookie,
        "cookie_label": cookie_label,
        "aria2_active": aria2_active,
        "aria2_note": aria2_note,
    }


def dispose_context(ctx: Dict[str, Any]) -> None:
    tc = ctx.get("temp_cookie")
    if tc and isinstance(tc, Path):
        tc.unlink(missing_ok=True)


def run_ytdlp_with_progress(yt_args: List[str], bar_label: str = "下载") -> int:
    yt = find_ytdlp()
    if not yt:
        cprint("[失败] 未找到 yt-dlp。", C.RED)
        return 1
    cmd = [
        yt, "--newline", "--color", "never", "--progress-delta", "0.25",
        "--progress-template",
        "download:@@PROG@@|%(progress._percent_str)s|%(progress._total_bytes_str,progress._total_bytes_estimate_str)s|%(progress._speed_str)s|%(progress._eta_str)s|%(info.vcodec)s|%(info.acodec)s",
    ] + yt_args

    bar_active = False
    is_aria2 = False
    stream_tag = ""
    last_size = ""
    last_speed = ""
    last_eta = ""
    last_spd_ts = 0.0

    re_aria = re.compile(r"^\s*\[#[0-9a-fA-F]+\s+([0-9.]+[A-Za-z]+)/([0-9.]+[A-Za-z]+)(?:\((\d+)%\))?(?:\s+CN:(\d+))?(?:\s+DL:([0-9.]+[A-Za-z]+))?(?:\s+ETA:([^\s\]]+))?")
    re_aria_noise = re.compile(r"^\s*(\*\*\* Download Progress Summary|={10,}|-{10,}|FILE:|Download Results:|gid\s+\|stat\||Status Legend:|\(OK\):download completed\.)")
    re_done = re.compile(r"^\[download\]\s+100%\s+of\s+(\S+)\s+in\s+(\S+)\s+at\s+(\S+)")

    with KeyCancelGuard() as guard:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        assert proc.stdout is not None
        fd = proc.stdout.fileno()
        buf = b""
        try:
            while True:
                if guard.poll_cancel():
                    if bar_active:
                        clear_progress_line()
                    cprint("[已急停] 收到急停指令，正在立即终止下载进程组...", C.YELLOW)
                    kill_process_group(proc)
                    return -99

                ready, _, _ = select.select([fd], [], [], 0.1)
                if ready:
                    chunk = os.read(fd, 8192)
                    if not chunk:
                        break
                    buf += chunk
                    parts = re.split(rb"\r\n|\r|\n", buf)
                    if buf.endswith((b"\n", b"\r")):
                        lines_raw, buf = parts, b""
                    else:
                        lines_raw, buf = parts[:-1], parts[-1]
                    for raw_l in lines_raw:
                        line = raw_l.decode("utf-8", errors="replace").strip()
                        if not line:
                            continue
                        if line.startswith("@@PROG@@|"):
                            p = line.split("|")
                            if len(p) >= 5:
                                pct = float(re.sub(r"[^0-9.]", "", p[1]) or 0.0)
                                sz, spd, eta = p[2].strip(), p[3].strip(), p[4].strip()
                                vc = p[5].strip().lower() if len(p) >= 6 else ""
                                ac = p[6].strip().lower() if len(p) >= 7 else ""
                                if vc and vc not in ("none", "na") and ac in ("", "none", "na"):
                                    stream_tag = "·视频"
                                elif ac and ac not in ("none", "na") and vc in ("", "none", "na"):
                                    stream_tag = "·音轨"
                                is_aria2 = False
                                now = time.monotonic()
                                if spd and not re.search(r"unknown|na", spd, re.I):
                                    last_speed, last_spd_ts = spd, now
                                elif last_spd_ts and (now - last_spd_ts) > 3.0:
                                    last_speed = "缓冲中..."
                                if eta and not re.search(r"unknown|na", eta, re.I):
                                    last_eta = eta
                                if sz and not re.search(r"unknown|na", sz, re.I):
                                    last_size = sz
                                detail = f"{last_size or '计算中'} | {last_speed or '连接中...'} | {'完成' if pct >= 100 else '剩余 ' + (last_eta or '--:--')} | Esc急停"
                                render_progress_bar(f"{bar_label}{stream_tag}", pct, detail)
                                bar_active = True
                            continue
                        m_a = re_aria.match(line)
                        if m_a:
                            is_aria2 = True
                            tot_s, pct_s, cn_s, dl_s, eta_s = m_a.group(2), m_a.group(3), m_a.group(4), m_a.group(5), m_a.group(6)
                            pct = float(pct_s) if pct_s else 0.0
                            now = time.monotonic()
                            if dl_s and dl_s != "0B":
                                last_speed, last_spd_ts = f"{dl_s}/s", now
                            elif last_spd_ts and (now - last_spd_ts) > 3.0:
                                last_speed = "缓冲中..."
                            if eta_s:
                                last_eta = eta_s
                            elif pct >= 95:
                                last_eta = ""
                            if tot_s and tot_s != "0B":
                                last_size = tot_s
                            cn_tag = f" ({cn_s}连)" if cn_s and int(cn_s) > 1 else ""
                            eta_disp = "完成" if pct >= 100 else (f"剩余 {last_eta}" if last_eta else ("即将完成" if pct >= 95 else "剩余 --:--"))
                            detail = f"{last_size or '计算中'} | {(last_speed + cn_tag) if last_speed else '连接中...'} | {eta_disp} | Esc急停"
                            render_progress_bar(f"{bar_label}{stream_tag}", pct, detail)
                            bar_active = True
                            continue
                        if re_aria_noise.match(line):
                            continue
                        m_d = re_done.match(line)
                        if m_d:
                            render_progress_bar(f"{bar_label}{stream_tag}", 100.0, f"{m_d.group(1)} | 均速 {m_d.group(3)} | 用时 {m_d.group(2)}", completed=True)
                            bar_active = is_aria2 = False
                            last_size = last_speed = last_eta = ""
                            last_spd_ts = 0.0
                            continue
                        if bar_active:
                            if is_aria2 and re.match(r"^\[(Merger|ExtractAudio|Fixup|EmbedThumbnail|Metadata|download)\]", line):
                                render_progress_bar(f"{bar_label}{stream_tag}", 100.0, f"{last_size + ' | ' if last_size else ''}下载完成", completed=True)
                            elif sys.stdout.isatty():
                                sys.stdout.write("\n")
                            bar_active = is_aria2 = False
                            last_size = last_speed = last_eta = ""
                            last_spd_ts = 0.0
                        if line.startswith("[download] Destination:"):
                            dest_l = line.lower()
                            stream_tag = "·音轨" if re.search(r"\.(m4a|opus|mp3|flac|aac|wav|ogg)$", dest_l) else "·视频"
                            cprint(line, C.CYAN)
                        elif line.startswith("ERROR:"):
                            cprint(line, C.RED)
                        elif line.startswith("WARNING:"):
                            cprint(line, C.YELLOW)
                        elif re.match(r"^\[(Merger|ExtractAudio|EmbedThumbnail|Metadata)\]", line):
                            cprint(line, C.CYAN)
                        else:
                            cprint(line, C.GRAY)
                elif proc.poll() is not None:
                    break
            rc = proc.wait()
            if bar_active:
                if rc == 0 and is_aria2:
                    render_progress_bar(f"{bar_label}{stream_tag}", 100.0, f"{last_size + ' | ' if last_size else ''}下载完成", completed=True)
                elif sys.stdout.isatty():
                    sys.stdout.write("\n")
            return rc
        finally:
            proc.stdout.close()
            if proc.poll() is None:
                kill_process_group(proc)


def clear_partial_files(dirs: List[Path], since_ts: float) -> None:
    # Only the user can distinguish another concurrent download's fragments.
    if not sys.stdin.isatty():
        return
    cutoff = since_ts
    found: List[Path] = []
    seen_dirs = set()
    pat = re.compile(r"(\.part(-Frag\d+)?|\.aria2|\.ytdl|\.temp\.[a-z0-9]+|\.f\d+\.(mp4|m4a|webm|mkv|mp3|opus|ts))$", re.I)
    for d in dirs:
        if not d.exists() or str(d) in seen_dirs:
            continue
        seen_dirs.add(str(d))
        for p in d.glob("*"):
            if pat.search(p.name) and not p.is_symlink() and p.is_file() and p.stat().st_mtime >= cutoff:
                found.append(p)
    if not found:
        return
    tot = sum(p.stat().st_size for p in found)
    cprint(f"\n检测到 {len(found)} 个未完成的半成品残留（共 {format_size(tot)}）：", C.YELLOW)
    for p in found:
        cprint(f"  - {p} ({format_size(p.stat().st_size)})", C.GRAY)
    if read_yes_no("确认这些文件都属于本任务并删除？（默认保留断点续传）", False):
        for p in found:
            p.unlink(missing_ok=True)
        cprint(f"[已清理] 已删除 {len(found)} 个未完成半成品文件。", C.GREEN)
    else:
        cprint("[已保留] 已保留断点文件，下次粘贴相同链接将自动续传。", C.CYAN)


def burn_subtitles_on_video(
    video_path: str,
    pri_srt: str,
    sec_srt: Optional[str],
    hard_burn: bool,
    enc: Dict[str, Any],
    quality_tier: int,
    font_scale: float,
    delete_raw: bool,
    keep_ass: bool,
    source_url: str,
    state: Dict[str, Any],
    work_dir: Path,
) -> bool:
    ff = find_tool("ffmpeg")
    if not ff:
        cprint("[失败] 未找到 ffmpeg，无法压制字幕。", C.RED)
        write_url_shortcut_for_media(video_path, source_url, state)
        return False

    w, h, total_sec, acodec = probe_video_info(video_path)
    p = Path(video_path).absolute()
    tag = "双语字幕" if sec_srt else "字幕"
    out_ext = ".mp4" if hard_burn else ".mkv"
    out_file = p.with_name(f"{p.stem} [{tag}]{out_ext}")
    if out_file.exists() or out_file.is_symlink():
        cprint(f"[失败] 已有同名成片，已保留原片和成片: {out_file}", C.RED)
        return False
    ass_path = work_dir / "merged.ass"
    build_merged_ass(pri_srt, sec_srt, str(ass_path), w, h, font_scale)

    meta_args = ["-map_metadata", "0"]
    if source_url:
        meta_args += ["-metadata", f"comment={source_url}", "-metadata", f"purl={source_url}"]

    if not hard_burn:
        cprint("正在软封装双语字幕到 MKV（无损秒完成）...", C.CYAN)
        cmd = [ff, "-hide_banner", "-loglevel", "warning", "-y", "-i", str(p), "-i", str(ass_path), "-map", "0:v:0", "-map", "0:a?", "-map", "1:0"] + meta_args + ["-c", "copy", "-disposition:s:0", "default", str(out_file)]
        r = subprocess.run(cmd)
        if r.returncode != 0 or not out_file.exists():
            out_file.unlink(missing_ok=True)
            write_url_shortcut_for_media(video_path, source_url, state)
            cprint("[失败] MKV 封装失败，已保留原片。", C.RED)
            return False
    else:
        aud_args = ["-an"] if not acodec else (["-c:a", "copy"] if acodec in ("aac", "mp3", "ac3", "eac3", "opus") else ["-c:a", "aac", "-b:a", "192k"])
        aud_note = "纯视频无音轨" if not acodec else ("音轨无损直拷" if aud_args[1] == "copy" else "音轨转 AAC")
        chain = [enc]
        if enc["id"] != "libx264":
            chain.append({"id": "libx264", "is_gpu": False, "label": "CPU 软件压制 (libx264)", "short": "CPU"})

        ff_rc = 1
        for k, cur in enumerate(chain):
            if k > 0:
                cprint(f"[提示] 硬件编码未通过，自动回退为 {cur['label']}...", C.YELLOW)
            else:
                cprint(f"正在使用 {cur['label']} 硬压字幕（{aud_note}），请稍候...", C.CYAN)
            eid = cur["id"]
            pre_in: List[str] = []
            vf = "ass=merged.ass"
            if eid == "hevc_nvenc":
                cq = [23, 19, 27][quality_tier]
                v_args = ["-c:v", "hevc_nvenc", "-preset", "p5" if quality_tier == 1 else "p2", "-rc", "vbr", "-cq", str(cq), "-b:v", "0", "-tag:v", "hvc1", "-pix_fmt", "yuv420p"]
            elif eid == "h264_nvenc":
                cq = [21, 17, 25][quality_tier]
                v_args = ["-c:v", "h264_nvenc", "-preset", "p5" if quality_tier == 1 else "p2", "-rc", "vbr", "-cq", str(cq), "-b:v", "0", "-pix_fmt", "yuv420p"]
            elif eid in ("hevc_vaapi", "h264_vaapi"):
                pre_in = ["-vaapi_device", "/dev/dri/renderD128"]
                vf = "ass=merged.ass,format=nv12,hwupload"
                qp = [23, 19, 27][quality_tier] if eid == "hevc_vaapi" else [21, 17, 25][quality_tier]
                v_args = ["-c:v", eid, "-qp", str(qp)]
            else:
                crf = [19, 16, 23][quality_tier]
                preset = ["fast", "medium", "veryfast"][quality_tier]
                v_args = ["-c:v", "libx264", "-preset", preset, "-crf", str(crf), "-pix_fmt", "yuv420p"]

            cmd = [ff, "-nostdin", "-hide_banner", "-loglevel", "error", "-nostats", "-progress", "pipe:1", "-y"] + pre_in + ["-i", str(p), "-map", "0:v:0", "-map", "0:a?", "-vf", vf] + v_args + aud_args + meta_args + ["-movflags", "+faststart", str(out_file)]
            with KeyCancelGuard() as guard:
                proc = subprocess.Popen(cmd, cwd=str(work_dir), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
                assert proc.stdout is not None
                fd = proc.stdout.fileno()
                cur_sec, spd_num = 0.0, 0.0
                buf = b""
                while True:
                    if guard.poll_cancel():
                        clear_progress_line()
                        cprint("[已急停] 已立即终止字幕压制（无字幕原片完好保留）...", C.YELLOW)
                        kill_process_group(proc)
                        proc.stdout.close()
                        out_file.unlink(missing_ok=True)
                        write_url_shortcut_for_media(video_path, source_url, state)
                        return False
                    rdy, _, _ = select.select([fd], [], [], 0.1)
                    if rdy:
                        ch = os.read(fd, 4096)
                        if not ch:
                            break
                        buf += ch
                        while b"\n" in buf:
                            raw_l, buf = buf.split(b"\n", 1)
                            ln = raw_l.decode("utf-8", errors="ignore").strip()
                            if ln.startswith("out_time_us="):
                                try:
                                    cur_sec = max(0.0, int(ln.split("=", 1)[1]) / 1e6)
                                except ValueError:
                                    pass
                            elif ln.startswith("speed="):
                                m_s = re.search(r"([0-9.]+)x", ln)
                                if m_s:
                                    spd_num = float(m_s.group(1))
                            elif ln.startswith("progress="):
                                pct = 100.0 if ln == "progress=end" else (min(99.9, (cur_sec / total_sec) * 100.0) if total_sec > 0 else 0.0)
                                eta = format_duration((total_sec - cur_sec) / spd_num) if (spd_num > 0.01 and total_sec > cur_sec) else "--:--"
                                spd_t = f"速度 {spd_num:.1f}x" if spd_num > 0.01 else "编码中"
                                render_progress_bar(f"{cur['short']}压制", pct, f"{format_duration(cur_sec)}/{format_duration(total_sec)} | {spd_t} | 剩余 {eta} | Esc急停")
                    elif proc.poll() is not None:
                        break
                ff_rc = proc.wait()
                proc.stdout.close()
            if ff_rc == 0:
                render_progress_bar(f"{cur['short']}压制", 100.0, f"{format_duration(total_sec)}/{format_duration(total_sec)} | 完成", completed=True)
                break
            clear_progress_line()
        if ff_rc != 0 or not out_file.exists():
            out_file.unlink(missing_ok=True)
            write_url_shortcut_for_media(video_path, source_url, state)
            cprint(f"[失败] 字幕压制失败（原片已保留: {video_path}）。", C.RED)
            return False

    try:
        probe_video_info(str(out_file))
    except RuntimeError:
        cprint("[失败] 字幕成片校验失败，保留原片。", C.RED)
        return False
    if keep_ass and ass_path.exists():
        write_private(p.with_name(f"{p.stem} [{tag}].ass"), ass_path.read_bytes())
    write_url_shortcut_for_media(str(out_file), source_url, state)
    if delete_raw and str(out_file) != video_path:
        p.unlink(missing_ok=True)
    elif not delete_raw:
        write_url_shortcut_for_media(video_path, source_url, state)
    cprint(f"[成片完成] {out_file}", C.GREEN)
    return True


# ============================================================================
# 9. Format & Subtitle Parsing + Visual Studio (Tkinter GUI / TUI Fallback)
# ============================================================================
def fetch_ytdlp_json(ctx: Dict[str, Any], extra_args: List[str], url: str) -> Optional[Dict[str, Any]]:
    yt = find_ytdlp()
    if not yt:
        return None
    cmd = [yt] + ctx["args"] + extra_args + ["-J", url]
    with KeyCancelGuard() as guard:
        # communicate drains both pipes. Poll cancellation even when stderr fills up.
        with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True) as proc:
            while True:
                if guard.poll_cancel():
                    kill_process_group(proc)
                    cprint("\n[已急停] 已取消链接解析。", C.YELLOW)
                    return None
                try:
                    out, _ = proc.communicate(timeout=0.1)
                    break
                except subprocess.TimeoutExpired:
                    continue
            if proc.returncode:
                cprint(f"[失败] yt-dlp 解析退出码 {proc.returncode}", C.RED)
                return None
            try:
                info = json.loads(out)
                return info if isinstance(info, dict) else None
            except (ValueError, UnicodeError):
                return None


def parse_media_formats(info: Dict[str, Any]) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    videos, audios = [], []
    dur = float(info.get("duration") or 0)
    for f in info.get("formats") or []:
        if not isinstance(f, dict) or f.get("format_id") is None:
            continue
        fid = str(f["format_id"])
        vc = str(f.get("vcodec") or "none").lower()
        ac = str(f.get("acodec") or "none").lower()
        proto = str(f.get("protocol") or "").lower()
        # Generic direct links commonly give null codecs. Explicit "none" means absent.
        if not f.get("vcodec") and f.get("video_ext") not in (None, "none", ""):
            vc = "unknown"
            if not f.get("acodec"):
                ac = "unknown"
        if not f.get("acodec") and f.get("audio_ext") not in (None, "none", ""):
            ac = "unknown"
        if vc == "none" and ac == "none":
            continue
        sz = f.get("filesize") or f.get("filesize_approx") or (dur * float(f.get("tbr") or 0) * 125.0 if dur else 0)
        is_hls = "m3u8" in proto
        if vc != "none":
            h = int(f.get("height") or 0)
            fps = int(round(float(f.get("fps") or 0)))
            fam = "H.264" if vc.startswith(("avc1", "h264")) else ("H.265" if vc.startswith(("hev1", "hvc1", "hevc")) else ("AV1" if vc.startswith(("av01", "av1")) else ("VP9" if vc.startswith("vp9") else vc[:8])))
            hls_tag = " [HLS分片·较慢]" if is_hls else ""
            resolution = f"{h}P" if h else "原始画质"
            videos.append({
                "id": fid,
                "height": h,
                "fps": fps,
                "tbr": int(round(float(f.get("tbr") or f.get("vbr") or 0))),
                "is_hls": is_hls,
                "has_audio": ac != "none",
                "codec": fam,
                "ext": f.get("ext", "mp4"),
                "size": format_size(sz),
                "label": f"{resolution} {f'{fps}fps ' if fps else ''}[{fam}] {format_size(sz)}{hls_tag} (ID:{fid})",
            })
        else:
            abr = int(round(float(f.get("abr") or f.get("tbr") or 0)))
            ac_short = "AAC" if ac.startswith("mp4a") else ("Opus" if "opus" in ac else ("FLAC" if "flac" in ac else ac[:8]))
            audios.append({
                "id": fid,
                "abr": abr,
                "codec": ac_short,
                "ext": f.get("ext", "m4a"),
                "size": format_size(sz),
                "label": f"{ac_short} {abr}k ({f.get('ext', '')}) {format_size(sz)} (ID:{fid})",
            })
    videos.sort(key=lambda x: (x["height"], 0 if x["is_hls"] else 1, x["fps"], x["tbr"]), reverse=True)
    audios.sort(key=lambda x: x["abr"], reverse=True)
    if not audios and videos and all(v["has_audio"] for v in videos):
        audios.append(dict(id=videos[0]["id"], embedded=True, label="保留视频内音轨（如有）"))
    return videos, audios


def parse_subtitle_tracks(info: Dict[str, Any]) -> List[Dict[str, str]]:
    tracks: List[Dict[str, str]] = []
    for key, src, tag in (("subtitles", "official", "官方/人工"), ("automatic_captions", "auto", "自动/机翻")):
        d = info.get(key) or {}
        for code, fmts in d.items():
            if code.lower() in ("danmaku", "live_chat"):
                continue
            exts = [str(x.get("ext", "")) for x in (fmts or []) if isinstance(x, dict)]
            if exts and all(e in ("xml", "live_chat") for e in exts):
                continue
            prio = 10 if code.lower().startswith(("zh-hans", "zh-cn", "ai-zh", "zh")) else (20 if code.lower().startswith(("en", "ai-en")) else (30 if code.lower().startswith(("ja", "ai-ja")) else 50))
            if src == "auto":
                prio += 100
            tracks.append({"code": code, "source": src, "prio": str(prio).zfill(3), "label": f"{code} [{tag}]"})
    tracks.sort(key=lambda x: (x["prio"], x["code"]))
    return tracks


def studio_gui_or_tui(title: str, videos: List[Dict[str, Any]], audios: List[Dict[str, Any]], tracks: List[Dict[str, str]], ep_count: int) -> Optional[Dict[str, Any]]:
    # Try Tkinter Visual Studio when a graphical display is available
    has_display = bool(os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"))
    if has_display:
        try:
            import tkinter as tk
            from tkinter import messagebox, ttk

            encs = get_available_encoders()
            res_box: Dict[str, Any] = {}
            root = tk.Tk()
            root.title(f"下载工作台 ({APP_VERSION}) - {title[:45]}")
            root.geometry("920x640")

            nb = ttk.Notebook(root)
            nb.pack(fill="both", expand=True, padx=10, pady=8)

            tab1 = ttk.Frame(nb, padding=8)
            tab2 = ttk.Frame(nb, padding=10)
            nb.add(tab1, text=f"1. 画质 ({len(videos)} 视频 / {len(audios)} 音频)")
            nb.add(tab2, text=f"2. 字幕 ({len(tracks)}) & 选集 ({ep_count} 集)")

            # Tab 1: Video & Audio selection + Pure Video / Pure Audio mode
            ttk.Label(tab1, text="视频:").pack(anchor="w")
            lb_v = tk.Listbox(tab1, height=9, exportselection=False)
            lb_v.insert("end", "不要画面")
            for v in videos:
                lb_v.insert("end", v["label"])
            lb_v.select_set(1 if videos else 0)
            lb_v.pack(fill="x", pady=(2, 8))

            ttk.Label(tab1, text="音频:").pack(anchor="w")
            lb_a = tk.Listbox(tab1, height=6, exportselection=False)
            lb_a.insert("end", "不要声音")
            for a in audios:
                lb_a.insert("end", a["label"])
            lb_a.select_set(1 if audios else 0)
            lb_a.pack(fill="x", pady=(2, 8))

            var_mp3 = tk.BooleanVar(value=False)
            bar1 = ttk.Frame(tab1)
            bar1.pack(fill="x", pady=4)
            ttk.Button(bar1, text="只要画面", command=lambda: (lb_v.selection_clear(0, "end"), lb_v.select_set(1 if videos else 0), lb_a.selection_clear(0, "end"), lb_a.select_set(0))).pack(side="left", padx=4)
            ttk.Button(bar1, text="只要声音 MP3", command=lambda: (lb_v.selection_clear(0, "end"), lb_v.select_set(0), lb_a.selection_clear(0, "end"), lb_a.select_set(1 if audios else 0), var_mp3.set(True))).pack(side="left", padx=4)
            ttk.Checkbutton(bar1, text="只要声音时转 MP3", variable=var_mp3).pack(side="left", padx=12)

            # Tab 2: Subtitles + Multi-P
            var_sub = tk.BooleanVar(value=False)
            ttk.Checkbutton(tab2, text=f"加字幕（共 {len(tracks)} 条）", variable=var_sub, state=("normal" if tracks else "disabled")).pack(anchor="w", pady=4)

            sub_names = [t["label"] for t in tracks]
            # Default bilingual selection: Primary = Chinese, Secondary = English (or Japanese)
            def _pick_bilingual_defaults(tlist):
                if not tlist:
                    return 0, 0
                best_p, best_ps = -1, 9999
                for idx, tr in enumerate(tlist):
                    lc = str(tr.get("code", "")).lower()
                    src = str(tr.get("source", ""))
                    if not re.match(r"^(ai-)?zh($|-)", lc):
                        continue
                    if src != "auto":
                        sc = 10 if lc in ("zh-hans", "zh-cn", "zh") else (12 if lc.startswith(("zh-hans", "zh-cn")) else (16 if lc.startswith("ai-zh") else 20))
                    else:
                        sc = 30 if lc in ("zh-hans", "zh-cn", "zh") else (32 if lc.startswith(("zh-hans", "zh-cn")) else 38)
                    if sc < best_ps:
                        best_ps, best_p = sc, idx
                pri_i = best_p if best_p >= 0 else 0
                if len(tlist) < 2:
                    return pri_i, 0
                pri_lc = str(tlist[pri_i].get("code", "")).lower()
                pri_zh = bool(re.match(r"^(ai-)?zh($|-)", pri_lc))
                best_s, best_ss = -1, 9999
                for idx, tr in enumerate(tlist):
                    if idx == pri_i:
                        continue
                    lc = str(tr.get("code", "")).lower()
                    src = str(tr.get("source", ""))
                    is_en = bool(re.match(r"^(ai-)?en($|-)", lc))
                    is_ja = bool(re.match(r"^(ai-)?(ja|jpn)($|-)", lc))
                    sc = 9999
                    if pri_zh:
                        if is_en:
                            sc = (10 if lc in ("en", "en-orig", "en-us", "en-gb") else 14) if src != "auto" else (30 if lc == "en-orig" else (50 if lc in ("en", "en-us", "en-gb") else 54))
                        elif is_ja:
                            sc = (18 if lc in ("ja", "ja-orig", "ja-jp") else 22) if src != "auto" else (32 if lc == "ja-orig" else (60 if lc in ("ja", "ja-jp") else 64))
                    elif re.match(r"^(ai-)?en($|-)", pri_lc) and is_ja:
                        sc = 10 if src != "auto" else (20 if lc == "ja-orig" else 30)
                    elif re.match(r"^(ai-)?(ja|jpn)($|-)", pri_lc) and is_en:
                        sc = 10 if src != "auto" else (20 if lc == "en-orig" else 30)
                    if sc < best_ss:
                        best_ss, best_s = sc, idx
                return pri_i, (best_s + 1 if best_s >= 0 else 0)

            def_pri_i, def_sec_i = _pick_bilingual_defaults(tracks)
            f_sub = ttk.Frame(tab2)
            f_sub.pack(fill="x", pady=4)
            ttk.Label(f_sub, text="主字幕:").grid(row=0, column=0, sticky="w", padx=4, pady=4)
            cmb_pri = ttk.Combobox(f_sub, values=sub_names, state="readonly", width=42)
            if sub_names:
                cmb_pri.current(def_pri_i)
            cmb_pri.grid(row=0, column=1, sticky="w", padx=4)

            ttk.Label(f_sub, text="副字幕:").grid(row=1, column=0, sticky="w", padx=4, pady=4)
            cmb_sec = ttk.Combobox(f_sub, values=["不加副字幕"] + sub_names, state="readonly", width=42)
            cmb_sec.current(def_sec_i)
            cmb_sec.grid(row=1, column=1, sticky="w", padx=4)

            ttk.Label(f_sub, text="方式:").grid(row=2, column=0, sticky="w", padx=4, pady=4)
            cmb_mode = ttk.Combobox(f_sub, values=["压进画面 MP4", "封装进 MKV（可开关）"], state="readonly", width=42)
            cmb_mode.current(0)
            cmb_mode.grid(row=2, column=1, sticky="w", padx=4)

            ttk.Label(f_sub, text="编码器:").grid(row=3, column=0, sticky="w", padx=4, pady=4)
            cmb_enc = ttk.Combobox(f_sub, values=[e["label"] for e in encs], state="readonly", width=42)
            cmb_enc.current(0)
            cmb_enc.grid(row=3, column=1, sticky="w", padx=4)

            var_del = tk.BooleanVar(value=True)
            var_keep = tk.BooleanVar(value=False)
            ttk.Checkbutton(tab2, text="压完删原片", variable=var_del).pack(anchor="w", pady=2)
            ttk.Checkbutton(tab2, text="保留 .ass", variable=var_keep).pack(anchor="w", pady=2)

            ep_var = tk.StringVar(value=f"1-{ep_count}" if ep_count > 1 else "1")
            if ep_count > 1:
                f_ep = ttk.Frame(tab2)
                f_ep.pack(fill="x", pady=10)
                ttk.Label(f_ep, text=f"集数 (1~{ep_count}，如 1-3,5):").pack(side="left", padx=4)
                ttk.Entry(f_ep, textvariable=ep_var, width=28).pack(side="left", padx=4)

            def on_ok() -> None:
                vs = lb_v.curselection()
                as_ = lb_a.curselection()
                vi = vs[0] if vs else 0
                ai = as_[0] if as_ else 0
                if vi == 0 and ai == 0:
                    messagebox.showwarning("提示", "请至少选择视频轨或音频轨！")
                    return
                v_obj = videos[vi - 1] if vi > 0 else None
                a_obj = audios[ai - 1] if ai > 0 else None
                pri_t = tracks[cmb_pri.current()] if (var_sub.get() and tracks and cmb_pri.current() >= 0) else None
                sec_t = tracks[cmb_sec.current() - 1] if (pri_t and cmb_sec.current() > 0) else None
                if sec_t and sec_t == pri_t:
                    sec_t = None
                eps = parse_range_expression(ep_var.get(), ep_count) if ep_count > 1 else [1]
                if not eps:
                    messagebox.showwarning("提示", "请输入有效的选集范围。")
                    return
                res_box.update({
                    "video": v_obj,
                    "audio": a_obj,
                    "audio_mp3": var_mp3.get(),
                    "pri_sub": pri_t,
                    "sec_sub": sec_t,
                    "hard_burn": cmb_mode.current() == 0,
                    "enc": encs[max(0, cmb_enc.current())],
                    "delete_raw": var_del.get(),
                    "keep_ass": var_keep.get(),
                    "eps": eps or [1],
                })
                root.destroy()

            bot = ttk.Frame(root, padding=(10, 6))
            bot.pack(fill="x")
            ttk.Button(bot, text="开始下载", command=on_ok).pack(side="right", padx=6)
            ttk.Button(bot, text="取消", command=root.destroy).pack(side="right", padx=6)
            root.mainloop()
            return res_box if res_box else None
        except Exception:
            pass

    # Headless / Terminal TUI Fallback
    def ask_int(prompt: str, default: int) -> int:
        raw = input(prompt).strip()
        if not raw:
            return default
        try:
            return int(raw)
        except ValueError:
            return default

    cprint(f"\n=== 交互式画质与字幕选择 ({title}) ===", C.CYAN)
    cprint("可选视频轨（输入 0 为纯音频）:", C.YELLOW)
    for i, v in enumerate(videos[:12], 1):
        cprint(f"  [{i}] {v['label']}", C.WHITE)
    vi = ask_int("选择视频编号 [默认 1]: ", 1 if videos else 0)
    v_obj = videos[vi - 1] if 1 <= vi <= len(videos) else None

    cprint("可选音频轨（输入 0 为纯视频·无音频）:", C.YELLOW)
    for i, a in enumerate(audios[:8], 1):
        cprint(f"  [{i}] {a['label']}", C.WHITE)
    ai = ask_int("选择音频编号 [默认 1，输入 0 为纯视频]: ", 1 if audios else 0)
    a_obj = audios[ai - 1] if 1 <= ai <= len(audios) else None
    if not v_obj and not a_obj:
        return None

    pri_sub = sec_sub = None
    if tracks and v_obj and read_yes_no(f"检测到 {len(tracks)} 条字幕，是否压制字幕？", False):
        for i, t in enumerate(tracks[:12], 1):
            cprint(f"  [{i}] {t['label']}", C.WHITE)
        pi = ask_int("主字幕编号 [默认 1]: ", 1)
        if 1 <= pi <= len(tracks):
            pri_sub = tracks[pi - 1]
        si = ask_int("副字幕编号 [0=单语，默认 0]: ", 0)
        if 1 <= si <= len(tracks) and tracks[si - 1] != pri_sub:
            sec_sub = tracks[si - 1]

    eps = [1]
    if ep_count > 1:
        raw_ep = input(f"多 P 共 {ep_count} 集，输入集数范围（如 1-3,5，回车全选）: ").strip()
        eps = parse_range_expression(raw_ep, ep_count) if raw_ep else list(range(1, ep_count + 1))
        if not eps:
            raise ValueError("无效的选集范围")

    return {
        "video": v_obj,
        "audio": a_obj,
        "audio_mp3": (v_obj is None),
        "pri_sub": pri_sub,
        "sec_sub": sec_sub,
        "hard_burn": True,
        "enc": get_available_encoders()[0],
        "delete_raw": True,
        "keep_ass": False,
        "eps": eps,
    }


def fetch_subtitle_srt(ctx: Dict[str, Any], track: Dict[str, str], work_dir: Path, prefix: str, url: str, ep_spec: str = "") -> Optional[str]:
    yt = find_ytdlp()
    if not yt:
        return None
    cmd = [yt] + ctx["args"]
    if ep_spec:
        cmd += ["--yes-playlist", "-I", ep_spec]
    else:
        cmd += ["--no-playlist"]
    cmd += ["--skip-download", "--no-embed-thumbnail", "--no-write-thumbnail"]
    cmd.append("--write-subs" if track["source"] == "official" else "--write-auto-subs")
    # Isolate episodes: a failed fetch must not reuse an earlier episode's SRT.
    work_dir = Path(tempfile.mkdtemp(dir=work_dir, prefix=prefix + "_"))
    cmd += ["--sub-langs", track["code"], "--convert-subs", "srt", "-P", f"home:{work_dir}", "-P", f"subtitle:{work_dir}", "-o", f"{prefix}.%(ext)s", url]
    if subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode:
        return None
    found = sorted(work_dir.glob(f"{prefix}*.srt"))
    return str(found[0]) if found and parse_srt_file(str(found[0])) else None


# ============================================================================
# 10. Download Orchestrators (Single / Studio / Batch)
# ============================================================================
def invoke_download(url: str, state: Dict[str, Any]) -> int:
    sync_background_maintenance(state, 0.0)
    session_start = time.time()
    site = detect_site(url)
    ctx = build_ytdlp_context(site, state, url)
    try:
        cprint(f"\n目标站点 : {site}", C.GREEN)
        cprint(f"保存位置 : {ctx['out_dir']}", C.GRAY)
        cprint(f"解析链接 : {url}", C.WHITE)
        cprint(f"凭据来源 : {ctx['cookie_label']}", C.CYAN)
        cprint(f"下载引擎 : {ctx['aria2_note']}", C.CYAN if ctx["aria2_active"] else C.GRAY)
        cprint("\n请选择下载模式（直接回车默认 [1]）：", C.YELLOW)
        cprint("  [1] 极速下载：最佳画质 MP4（自动合并音视频 + 封面/元数据）")
        cprint("  [2] 可视化下载工作台（选画质/纯视频/多P选集/零重叠双语字幕压制）", C.CYAN)
        cprint("  [3] 省空间：最高 1080P MP4")
        cprint("  [4] 仅提取音频：MP3 最高音质")
        cprint("  [5] 仅下载当前单 P / 单集（不下载合集/列表）")
        cprint("  [6] 仅下载纯视频（无音频，最高画质画面）")
        cprint("  [0] 取消返回\n")

        mode = input("模式编号 [默认 1]: ").strip() or "1"
        if mode == "0":
            return 0

        work_dir = Path(tempfile.mkdtemp(prefix="vd_work_"))
        try:
            if mode == "2":
                cprint("\n正在解析视频画质、分 P 与字幕信息（按 Esc/Ctrl+C 可取消）...", C.CYAN)
                flat = fetch_ytdlp_json(ctx, ["--yes-playlist", "--flat-playlist", "--write-subs", "--write-auto-subs"], url)
                if not flat:
                    if not ENV.cancel_requested:
                        cprint("[失败] 无法解析视频信息，请检查网络或代理。", C.RED)
                    return 130 if ENV.cancel_requested else 1
                entries = flat.get("entries") or []
                is_multi = len(entries) > 1
                detail = flat
                if is_multi or not flat.get("formats"):
                    detail = fetch_ytdlp_json(ctx, ["--yes-playlist", "-I", "1", "--write-subs", "--write-auto-subs"], url)
                    if not detail:
                        return 130 if ENV.cancel_requested else 1
                    if not detail.get("formats") and detail.get("entries"):
                        detail = detail["entries"][0]
                if not isinstance(detail, dict):
                    return 1
                videos, audios = parse_media_formats(detail)
                if not videos and not audios:
                    raise ValueError("未找到可下载的音视频格式")
                tracks = parse_subtitle_tracks(detail)
                choice = studio_gui_or_tui(str(flat.get("title") or detail.get("title") or "视频"), videos, audios, tracks, len(entries) if is_multi else 1)
                if not choice:
                    cprint("已取消下载。", C.YELLOW)
                    return 0

                v_obj, a_obj = choice["video"], choice["audio"]
                is_vid_only = v_obj is not None and a_obj is None
                is_aud_only = v_obj is None and a_obj is not None
                if v_obj and a_obj and not v_obj["has_audio"]:
                    base_spec = f"{v_obj['id']}+{a_obj['id']}"
                elif v_obj:
                    base_spec = v_obj["id"]
                else:
                    base_spec = a_obj["id"]
                if is_multi:
                    fmt_spec = f"{base_spec}/bv*[acodec=none]/bv*" if is_vid_only else (f"{base_spec}/ba/b" if is_aud_only else f"{base_spec}/bv*+ba/b")
                else:
                    fmt_spec = base_spec

                ep_batches = [str(e) for e in choice["eps"]] if (is_multi and choice["pri_sub"]) else ([format_compact_index_spec(choice["eps"])] if is_multi else [""])
                for ep_spec in ep_batches:
                    if ENV.cancel_requested:
                        return 130
                    pri_srt = sec_srt = None
                    if choice["pri_sub"] and not is_aud_only:
                        cprint("\n正在下载所选字幕...", C.CYAN)
                        pri_srt = fetch_subtitle_srt(ctx, choice["pri_sub"], work_dir, "sub1", url, ep_spec)
                        if choice["sec_sub"]:
                            sec_srt = fetch_subtitle_srt(ctx, choice["sec_sub"], work_dir, "sub2", url, ep_spec)
                        if not pri_srt or (choice["sec_sub"] and not sec_srt):
                            cprint("[失败] 所选字幕不可用，已停止本次下载。", C.RED)
                            return 1
                    rec_file = work_dir / "rec.txt"
                    rec_file.unlink(missing_ok=True)
                    dl = list(ctx["args"])
                    dl += (["--yes-playlist", "-I", ep_spec] if ep_spec else ["--no-playlist"])
                    dl += ["-f", fmt_spec]
                    if is_vid_only:
                        dl += VIDEO_ONLY_TITLE
                    if is_aud_only and a_obj.get("embedded") and not choice["audio_mp3"]:
                        dl += ["-x"]
                    if is_aud_only and choice["audio_mp3"]:
                        dl += ["-x", "--audio-format", "mp3", "--audio-quality", "0"]
                    dl += ["--print-to-file", OUTPUT_RECORD, str(rec_file), url]
                    rc = run_ytdlp_with_progress(dl, "下载")
                    if rc == -99 or ENV.cancel_requested:
                        clear_partial_files([ctx["out_dir"]], session_start)
                        return 130
                    if rc != 0:
                        cprint("[失败] 下载未成功完成。", C.RED)
                        show_failure_hint(site, state)
                        return 1
                    dl_entries = read_downloaded_entries(rec_file, url)
                    if not dl_entries:
                        raise RuntimeError("下载结束，但未找到记录的输出文件")
                    if is_vid_only:
                        for fp, _ in dl_entries:
                            strip_audio_if_present(fp)
                    if pri_srt and not is_aud_only and dl_entries:
                        fp, su = dl_entries[-1]
                        if not burn_subtitles_on_video(fp, pri_srt, sec_srt, choice["hard_burn"], choice["enc"], 0, 1.0, choice["delete_raw"], choice["keep_ass"], su, state, work_dir):
                            return 130 if ENV.cancel_requested else 1
                    else:
                        for fp, su in dl_entries:
                            write_url_shortcut_for_media(fp, su, state)
                cprint(f"[完成] 已保存到: {ctx['out_dir']}", C.GREEN)
            else:
                rec_file = work_dir / "rec.txt"
                dl = list(ctx["args"])
                if mode in ("1", "3", "4", "6") and is_youtube_radio_mix_url(url):
                    cprint("[提示] 检测到 YouTube 自动混音电台链接 (list=RD...)，已自动仅下载当前单视频（如需整张列表请选 [2] 可视化工作台）。", C.CYAN)
                    dl += ["--no-playlist"]
                if mode == "3":
                    dl += ["-f", "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b"]
                elif mode == "4":
                    dl += ["-x", "--audio-format", "mp3", "--audio-quality", "0"]
                elif mode == "5":
                    dl += ["--no-playlist"]
                elif mode == "6":
                    dl += VIDEO_ONLY_TITLE + ["-f", "bv*[acodec=none]/bv*"]
                elif mode != "1":
                    cprint("无效选项。", C.RED)
                    return 2
                dl += ["--print-to-file", OUTPUT_RECORD, str(rec_file), url]
                cprint("\n开始下载（随时按 Esc 或 Ctrl+C 急停取消）...", C.CYAN)
                rc = run_ytdlp_with_progress(dl, "下载")
                if rc == -99 or ENV.cancel_requested:
                    clear_partial_files([ctx["out_dir"]], session_start)
                    cprint("[已取消] 已急停并安全返回主界面。", C.YELLOW)
                    return 130
                elif rc == 0:
                    dl_entries = read_downloaded_entries(rec_file, url)
                    if not dl_entries:
                        raise RuntimeError("下载结束，但未找到记录的输出文件")
                    if mode == "6":
                        for fp, _ in dl_entries:
                            strip_audio_if_present(fp)
                    for fp, su in dl_entries:
                        write_url_shortcut_for_media(fp, su, state)
                    cprint(f"[完成] 已保存到: {ctx['out_dir']}", C.GREEN)
                else:
                    cprint("[失败] 下载未成功完成。", C.RED)
                    show_failure_hint(site, state)
                    return 1
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)
    finally:
        dispose_context(ctx)
    return 0


def invoke_batch_download(urls: List[str], state: Dict[str, Any], dup_count: int = 0) -> int:
    sync_background_maintenance(state, 0.0)
    session_start = time.time()
    cprint(f"\n检测到批量下载：共 {len(urls)} 个独立链接{f'（已去重 {dup_count} 条）' if dup_count else ''}", C.CYAN)
    for i, u in enumerate(urls, 1):
        cprint(f"  [{i}] [{detect_site(u)}] {u}", C.WHITE)
    cprint("\n请选择批量模式 [默认 1]：", C.YELLOW)
    cprint("  [1] 批量最佳画质 MP4")
    cprint("  [4] 批量最高 1080P MP4")
    cprint("  [5] 批量仅提取音频 MP3")
    cprint("  [6] 批量仅下载纯视频（无音频，最高画质画面）")
    cprint("  [0] 取消返回\n")
    mode = input("模式编号 [默认 1]: ").strip() or "1"
    if mode not in ("1", "4", "5", "6"):
        return 0 if mode == "0" else 2
    ok_cnt = 0
    touched: List[Path] = []
    for i, u in enumerate(urls, 1):
        site = detect_site(u)
        ctx = build_ytdlp_context(site, state, u)
        touched.append(ctx["out_dir"])
        work_dir = Path(tempfile.mkdtemp(prefix="vd_b_"))
        try:
            cprint(f"\n=== [批量 {i}/{len(urls)}] [{site}] {u} ===", C.CYAN)
            rec = work_dir / "rec.txt"
            dl = list(ctx["args"]) + ["--no-playlist"]
            if mode == "4":
                dl += ["-f", "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b"]
            elif mode == "5":
                dl += ["-x", "--audio-format", "mp3", "--audio-quality", "0"]
            elif mode == "6":
                dl += VIDEO_ONLY_TITLE + ["-f", "bv*[acodec=none]/bv*"]
            dl += ["--print-to-file", OUTPUT_RECORD, str(rec), u]
            rc = run_ytdlp_with_progress(dl, f"批量{i}/{len(urls)}")
            if rc == -99 or ENV.cancel_requested:
                clear_partial_files(touched, session_start)
                return 130
            if rc == 0:
                entries = read_downloaded_entries(rec, u)
                if not entries:
                    raise RuntimeError("下载结束，但未找到记录的输出文件")
                if mode == "6":
                    for fp, _ in entries:
                        strip_audio_if_present(fp)
                for fp, su in entries:
                    write_url_shortcut_for_media(fp, su, state)
                ok_cnt += 1
            else:
                cprint(f"[失败] 批量第 {i} 项下载失败。", C.RED)
                show_failure_hint(site, state)
        except (RuntimeError, OSError, ValueError) as exc:
            cprint(f"[失败] 批量第 {i} 项: {exc}", C.RED)
        finally:
            shutil.rmtree(work_dir, ignore_errors=True)
            dispose_context(ctx)
    cprint(f"\n批量任务结束：成功 {ok_cnt}/{len(urls)}", C.GREEN if ok_cnt == len(urls) else C.YELLOW)
    return 0 if ok_cnt == len(urls) else 1


# ============================================================================
# 11. Interactive Menus & Main Loop
# ============================================================================
def show_header(state: Dict[str, Any]) -> None:
    sync_background_maintenance(state, 0.0)
    clear_screen()
    l_tag = f"{APP_VERSION} [新版 {state['LauncherAvailableVersion']}]" if (state.get("LauncherAvailableVersion") and is_remote_newer(state["LauncherAvailableVersion"], APP_VERSION)) else APP_VERSION
    cprint("=" * 64, C.CYAN)
    cprint(f"    yt-dlp 视频下载启动器 {l_tag} (Linux · B站 / YouTube / 全站)", C.CYAN)
    cprint("=" * 64, C.CYAN)
    sub_t = "平台分目录:开" if state.get("SiteSubfolder", True) else "平台分目录:关"
    url_t = "原链快捷:开" if state.get("SaveUrlShortcut", True) else "原链快捷:关"
    cprint(f"  下载目录 : {state['DownloadDir']}  [{sub_t} | {url_t}]", C.GRAY)
    cprint(f"  B站账号  : {ENV.bili_account.get('summary', '')}", ENV.bili_account.get("color", C.GRAY))
    cprint(f"  YouTube  : {ENV.yt_cookie.get('summary', '')}", ENV.yt_cookie.get("color", C.GRAY))
    sys_p = get_system_proxy()
    p_line = "手动代理（已设置）" if state.get("Proxy") else ("跟随桌面/环境代理" if sys_p else "直连（访问 YouTube/海外站请按 P 设置代理）")
    cprint(f"  代理设置 : {p_line}", C.YELLOW if state.get("Proxy") else C.GRAY)
    cprint(f"  核心版本 : yt-dlp {ENV.version_status}  |  后台自动更新: {'已开' if state.get('AutoUpdate') else '已关'}", C.GRAY)
    dn_s = f"Deno {ENV.deno_ver}" if ENV.deno_ver else "Deno 未装"
    ff_s = f"FFmpeg {ENV.ffmpeg_ver}" if ENV.ffmpeg_ver else "FFmpeg 缺失"
    a2_s = f"aria2c {ENV.aria2_ver} ({'智能开' if state.get('UseAria2') else '已关'})" if ENV.aria2_ver else "aria2c 未装"
    cprint(f"  配套组件 : {dn_s}  |  {ff_s}  |  {a2_s}", C.GRAY)
    cprint("-" * 64, C.GRAY)
    cprint("  快捷命令 : [H] 新手指南/体检  [K] 账号Cookie  [B] 浏览器插件  [S] 归档与加速", C.CYAN)
    cprint("             [U] 更新管理  [P] 代理  [O] 打开目录  [D] 改目录  [A] 自动更新  [Q] 退出", C.CYAN)
    cprint("=" * 64 + "\n", C.CYAN)


def show_diagnostics(state: Dict[str, Any]) -> None:
    import platform
    cprint("\n================ Linux 本机环境与硬件诊断 ================", C.CYAN)
    cprint(f"  系统内核 : {platform.system()} {platform.release()} ({platform.machine()})", C.GREEN)
    cprint(f"  Python   : {platform.python_version()} | 图形桌面: {'可用' if (os.environ.get('DISPLAY') or os.environ.get('WAYLAND_DISPLAY')) else '无桌面 (终端 TUI 模式)'}", C.WHITE)
    yt_tag = "独立可更新内核" if ENV.ytdlp_managed else ("系统 apt 版 · 建议按 U→1 切换独立内核" if ENV.ytdlp_is_apt else "系统 PATH")
    cprint(f"  yt-dlp   : {ENV.ytdlp_path or find_ytdlp() or '未安装'} ({ENV.ytdlp_ver or '未知'}) [{yt_tag}]", C.GREEN if ENV.ytdlp_managed else C.YELLOW)
    if ENV.apt_ytdlp_installed:
        note = "已被独立内核优先接管，互不冲突" if ENV.ytdlp_managed else "当前正在回退使用，建议按 U→1 部署独立内核"
        cprint(f"  apt 内核 : 已安装 yt-dlp {ENV.apt_ytdlp_ver or ''}（{note}）", C.GRAY)
    cprint(f"  ffmpeg   : {ENV.ffmpeg_ver or '未安装'} | ffprobe: {find_tool('ffprobe') or '未安装'}", C.WHITE)
    cprint(f"  aria2c   : {find_tool('aria2c') or '未安装 (sudo apt install aria2)'} ({ENV.aria2_ver})", C.WHITE)
    cprint(f"  中文字体 : {detect_linux_cjk_font()}", C.WHITE)
    cprint("  字幕编码 : 可用引擎（排名越靠前越快）：", C.WHITE)
    for i, e in enumerate(get_available_encoders()):
        cprint(f"    {'[首选]' if i == 0 else '[备选]'} {e['label']}", C.GREEN if i == 0 and e["is_gpu"] else C.GRAY)
    cprint("=" * 58, C.CYAN)


def show_settings_menu(state: Dict[str, Any]) -> None:
    while True:
        cprint("\n================ 归档、原链与加速设置 ================", C.CYAN)
        cprint(f"  [1] 按平台分子目录 : {'已开启' if state['SiteSubfolder'] else '已关闭'}")
        cprint(f"  [2] 原链快捷方式   : {'已开启 (.desktop 网页快捷方式)' if state['SaveUrlShortcut'] else '已关闭'}")
        cprint(f"  [3] 智能多线程加速 : {'已开启 (YouTube 原生10M / B站 aria2c 4连 / 其它 8连)' if state['UseAria2'] else '已关闭'}")
        cprint(f"  [4] 更改下载目录   : {state['DownloadDir']}")
        cprint("  [0] 返回主界面")
        c = input("请选择 [0-4]: ").strip()
        if c == "1":
            state["SiteSubfolder"] = not state["SiteSubfolder"]
            save_state(state)
        elif c == "2":
            state["SaveUrlShortcut"] = not state["SaveUrlShortcut"]
            save_state(state)
        elif c == "3":
            state["UseAria2"] = not state["UseAria2"]
            save_state(state)
        elif c == "4":
            nd = input("输入新下载目录（留空取消）: ").strip()
            if nd:
                change_download_dir(state, nd, interactive=True)
        else:
            return


def show_cookie_menu(state: Dict[str, Any]) -> None:
    sync_background_maintenance(state, 1.5)
    while True:
        cprint("\n================ 账号与 Cookie 管理 ================", C.CYAN)
        cprint(f"  模式    : {state['CookieMode']} ({state['CookieBrowser']})")
        cprint(f"  B站状态 : {ENV.bili_account.get('summary', '')}", ENV.bili_account.get("color", C.GRAY))
        cprint(f"  YouTube : {ENV.yt_cookie.get('summary', '')}", ENV.yt_cookie.get("color", C.GRAY))
        cprint("  [1] 切换浏览器实时直读（Firefox / Chrome / Chromium）")
        cprint("  [2] 导入 Netscape cookies.txt 文件路径")
        cprint("  [3] 切换回本地 Cookie 文件模式")
        cprint("  [0] 返回")
        c = input("请选择 [0-3]: ").strip()
        if c == "1":
            b = input("输入浏览器名 [firefox/chrome/chromium，默认 firefox]: ").strip().lower() or "firefox"
            state["CookieMode"] = "browser"
            state["CookieBrowser"] = b
            save_state(state)
            ENV.bili_account = fast_local_bili_status(state)
            ENV.yt_cookie = yt_cookie_status(state)
        elif c == "2":
            fp = input("输入 cookies.txt 完整路径: ").strip().strip("'\"")
            if fp and os.path.isfile(fp):
                site_c = input("归属站点 [1=Bilibili, 2=YouTube, 3=通用，默认 1]: ").strip() or "1"
                dst = CONFIG_DIR / {"1": "bilibili_cookies.txt", "2": "youtube_cookies.txt"}.get(site_c, "cookies.txt")
                write_private(dst, Path(fp).read_bytes())
                state["CookieMode"] = "file"
                save_state(state)
                ENV.bili_account = fast_local_bili_status(state)
                ENV.yt_cookie = yt_cookie_status(state)
                cprint(f"[完成] 已导入到 {dst} (权限已设为 600 保护隐私)", C.GREEN)
        elif c == "3":
            state["CookieMode"] = "file"
            save_state(state)
            ENV.bili_account = fast_local_bili_status(state)
            ENV.yt_cookie = yt_cookie_status(state)
        else:
            return


def show_browser_extension_menu(state: Dict[str, Any]) -> None:
    host_name = "com.steamwood.videodownloader"
    chrome_id = "bpkddlfdkddbleehclcfmonjdpjlfokp"
    firefox_id = "video-downloader@steamwood.dev"
    base_dir = Path(__file__).resolve().parent
    native_py = base_dir / "native_host.py"
    if not native_py.exists():
        native_py = Path("/usr/share/video-downloader/native_host.py")
    if (base_dir.parent / "chrome-extension").is_dir() and base_dir.name == "linux":
        base_dir = base_dir.parent
    chrome_ext = base_dir / "chrome-extension"
    if not chrome_ext.exists():
        chrome_ext = Path("/usr/share/video-downloader/chrome-extension")
    ff_ext = base_dir / "firefox-extension"
    if not ff_ext.exists():
        ff_ext = Path("/usr/share/video-downloader/firefox-extension")

    home = Path.home()
    user_targets = [
        ("Chrome", "chromium", home / ".config/google-chrome/NativeMessagingHosts" / f"{host_name}.json"),
        ("Chromium", "chromium", home / ".config/chromium/NativeMessagingHosts" / f"{host_name}.json"),
        ("Edge", "chromium", home / ".config/microsoft-edge/NativeMessagingHosts" / f"{host_name}.json"),
        ("Brave", "chromium", home / ".config/BraveSoftware/Brave-Browser/NativeMessagingHosts" / f"{host_name}.json"),
        ("Firefox", "firefox", home / ".mozilla/native-messaging-hosts" / f"{host_name}.json"),
    ]
    sys_targets = [
        Path(f"/etc/opt/chrome/native-messaging-hosts/{host_name}.json"),
        Path(f"/etc/chromium/native-messaging-hosts/{host_name}.json"),
        Path(f"/usr/lib/mozilla/native-messaging-hosts/{host_name}.json"),
    ]

    while True:
        reg_ok = any(p.exists() for _, _, p in user_targets) or any(p.exists() for p in sys_targets)
        cprint("\n================ 浏览器插件与极简窗口管理 (Linux) ================", C.CYAN)
        cprint(f"  宿主路径 : {native_py} ({'就绪' if native_py.exists() else '缺失'})", C.GRAY)
        cprint(f"  关联状态 : {'已关联 Chrome / Chromium / Edge / Brave / Firefox' if reg_ok else '尚未注册（按 [1] 一键写入用户级清单）'}", C.GREEN if reg_ok else C.YELLOW)
        cprint(f"  Chromium : {chrome_ext}", C.WHITE)
        cprint(f"  Firefox  : {ff_ext}", C.WHITE)
        cprint("------------------------------------------------------------------", C.GRAY)
        cprint("  [1] 一键注册当前用户全浏览器关联（Chrome / Chromium / Edge / Brave / Firefox）", C.GREEN)
        cprint("  [2] 清理用户级浏览器关联清单", C.YELLOW)
        cprint("  [0] 返回主界面", C.GRAY)
        c = input("请选择 [0-2]: ").strip()
        if c == "1":
            if not native_py.is_file() or not os.access(native_py, os.X_OK):
                cprint("[失败] 请检查 native_host.py 路径及可执行权限。", C.RED)
                continue
            chrome_manifest = json.dumps({
                "name": host_name,
                "description": "Video Downloader Companion Native Messaging Host",
                "path": str(native_py),
                "type": "stdio",
                "allowed_origins": [f"chrome-extension://{chrome_id}/"],
            }, indent=2, ensure_ascii=False) + "\n"
            ff_manifest = json.dumps({
                "name": host_name,
                "description": "Video Downloader Companion Native Messaging Host (Firefox)",
                "path": str(native_py),
                "type": "stdio",
                "allowed_extensions": [firefox_id],
            }, indent=2, ensure_ascii=False) + "\n"
            for name, kind, dst in user_targets:
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_text(ff_manifest if kind == "firefox" else chrome_manifest, encoding="utf-8")
            cprint("[完成] 已为当前用户写入 Chrome / Chromium / Edge / Brave / Firefox 宿主清单！", C.GREEN)
            cprint(f"       Chromium系加载目录 : {chrome_ext}", C.GRAY)
            cprint(f"       Firefox 载入文件   : {ff_ext / 'manifest.json'} (about:debugging)", C.GRAY)
            input("按回车键继续...")
        elif c == "2":
            for _, _, dst in user_targets:
                dst.unlink(missing_ok=True)
            cprint("[完成] 已清理用户级 Native Messaging 宿主清单。", C.YELLOW)
            time.sleep(0.8)
        else:
            return


def show_update_menu(state: Dict[str, Any]) -> None:
    sync_background_maintenance(state, 1.5)
    while True:
        sync_background_maintenance(state, 0.0)
        detect_local_versions()
        yt_src = "独立内核" if ENV.ytdlp_managed else ("系统 apt 版 · 禁止 -U，请选 [1] 切换独立内核" if ENV.ytdlp_is_apt else "系统 PATH")
        cprint("\n================ 更新管理 ================", C.CYAN)
        cprint(f"  启动器 : {APP_VERSION} (GitHub: {APP_REPO})", C.CYAN)
        cprint(f"  yt-dlp : {ENV.version_status} [{yt_src}]", C.GREEN if ENV.ytdlp_managed else C.YELLOW)
        cprint(f"  内核路径: {ENV.ytdlp_path or '未安装'}", C.GRAY)
        if ENV.apt_ytdlp_installed:
            cprint(f"  apt 包 : 系统存在 apt yt-dlp ({ENV.apt_ytdlp_ver or '已装'}) — 独立内核优先，通常无需卸载", C.GRAY)
        cprint(f"  Deno   : {ENV.deno_ver or '未安装'} {('[新版 ' + state['DenoAvailableVersion'] + ']') if state.get('DenoAvailableVersion') else ''}")
        cprint(f"  FFmpeg : {ENV.ffmpeg_ver or '未安装'} (由 apt 系统包管理)")
        cprint(f"  aria2c : {ENV.aria2_ver or '未安装'} {('[新版 ' + state['Aria2AvailableVersion'] + ']') if state.get('Aria2AvailableVersion') else '(由 apt 管理)'}")
        cprint("------------------------------------------", C.GRAY)
        cprint("  [1] 立即安装 / 更新独立版 yt-dlp 到 GitHub 最新版（官方 SHA-256 校验，原子替换）")
        cprint("  [2] 立即安装 / 更新 Deno (YouTube JS 解析加速)")
        cprint("  [3] 立即联网检测全部组件是否有新版")
        if ENV.apt_ytdlp_installed:
            cprint("  [4] [可选] 安全检查并移除系统 apt 版 yt-dlp（先模拟检查反依赖，不使用 autoremove）", C.YELLOW)
        cprint("  [0] 返回")
        max_opt = "4" if ENV.apt_ytdlp_installed else "3"
        c = input(f"请选择 [0-{max_opt}]: ").strip()
        if c == "1":
            install_or_update_ytdlp(state, "手动更新")
        elif c == "2":
            install_or_update_deno(state, "手动更新")
        elif c == "3":
            start_background_maintenance(state, skip_ytdlp=False, force_all=True)
            sync_background_maintenance(state, 6.0)
            cprint("[完成] 已刷新全部组件远端版本信息。", C.GREEN)
        elif c == "4" and ENV.apt_ytdlp_installed:
            offer_safe_apt_ytdlp_removal(state)
            input("按回车键继续...")
        else:
            return


def run_minimal_gui_job(job_path: Path, state: Dict[str, Any]) -> int:
    owned = managed_file(job_path, r"vd_gui_job_[a-f0-9]{32}\.json")
    cookie = None
    try:
        job = json.loads(job_path.read_text(encoding="utf-8"))
        if not isinstance(job, dict) or not web_host(job.get("url")):
            return 2
        if owned and job.get("tempCookieFile"):
            candidate = Path(job["tempCookieFile"])
            if managed_file(candidate, r"vd_cookie_[a-f0-9]{12}\.txt"):
                cookie = candidate
        return show_minimal_gui(job, state, str(cookie) if cookie else "")
    except (ValueError, OSError, TypeError) as exc:
        cprint(f"[失败] 无法打开下载任务: {exc}", C.RED)
        return 1
    finally:
        if owned:
            job_path.unlink(missing_ok=True)
            if cookie:
                cookie.unlink(missing_ok=True)
            inst = RUNTIME_DIR / "vd_gui_instance.json"
            try:
                with (RUNTIME_DIR / "host.lock").open("a") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX)
                    if json.loads(inst.read_text(encoding="utf-8")).get("pid") == os.getpid():
                        inst.unlink(missing_ok=True)
            except (OSError, ValueError, AttributeError):
                pass


def show_minimal_gui(job: Dict[str, Any], state: Dict[str, Any], temp_cookie: str) -> int:
    url = job["url"]
    site = detect_site(url)
    title = str(job.get("title") or url)
    init_mode = str(job.get("mode") or "window")
    if init_mode not in ("best_mp4", "best_1080", "video_only", "audio_mp3"):
        init_mode = "window"
    theme = str(job.get("theme") or "system")
    cookie_synced = bool(job.get("cookieSynced"))
    is_dark = (theme == "dark")
    eff_dir = get_effective_download_dir(site, state, url)

    pal = {
        "bg": "#1E1F20" if is_dark else "#FFFFFF",
        "surface": "#28292A" if is_dark else "#F8F9FA",
        "border": "#3C4043" if is_dark else "#E8EAED",
        "fg": "#E3E3E3" if is_dark else "#1F1F1F",
        "muted": "#9AA0A6" if is_dark else "#5F6368",
        "pri": "#8AB4F8" if is_dark else "#1A73E8",
        "pri_fg": "#062E6F" if is_dark else "#FFFFFF",
        "pri_active": "#AECBFA" if is_dark else "#1557B0",
        "chip_bg": "#1F3A5F" if is_dark else "#E8F0FE",
        "chip_fg": "#A8C7FA" if is_dark else "#1A73E8",
        "ok_bg": "#1A3525" if is_dark else "#E6F4EA",
        "ok_fg": "#81C995" if is_dark else "#137333",
        "neu_bg": "#303134" if is_dark else "#F1F3F4",
        "neu_fg": "#C4C7C5" if is_dark else "#444746",
        "prog_bg": "#252A33" if is_dark else "#F0F4F9",
        "trough": "#344156" if is_dark else "#D3E3FD",
        "danger_bg": "#3E1F1E" if is_dark else "#FCE8E6",
        "danger_fg": "#F28B82" if is_dark else "#C5221F",
    }

    try:
        import tkinter as tk
        from tkinter import ttk
        root = tk.Tk()
    except (ImportError, RuntimeError):
        cprint("[失败] 需要 python3-tk 和图形桌面。", C.RED)
        return 1
    except tk.TclError:
        cprint("[失败] 无法连接图形桌面，请在终端中运行下载器。", C.RED)
        return 1
    root.title(f"视频下载器 {APP_VERSION}")
    root.configure(bg=pal["bg"])
    root.resizable(False, False)
    w, h = 500, 340
    sx = (root.winfo_screenwidth() - w) // 2
    sy = (root.winfo_screenheight() - h) // 2
    root.geometry(f"{w}x{h}+{sx}+{sy}")

    style = ttk.Style(root)
    try:
        style.theme_use("clam")
    except Exception:
        pass
    style.configure("M3.Horizontal.TProgressbar", troughcolor=pal["trough"], background=pal["pri"], bordercolor=pal["trough"], lightcolor=pal["pri"], darkcolor=pal["pri"])

    # Header bar
    hdr = tk.Frame(root, bg=pal["bg"], padx=18, pady=12)
    hdr.pack(fill="x")
    tk.Label(hdr, text="视频下载器", font=("Sans", 13, "bold"), fg=pal["fg"], bg=pal["bg"]).pack(side="left")
    tk.Label(hdr, text=f" {APP_VERSION} ", font=("Sans", 9, "bold"), fg=pal["chip_fg"], bg=pal["chip_bg"]).pack(side="left", padx=(8, 0))
    if cookie_synced:
        tk.Label(hdr, text=" ● 已登录 ", font=("Sans", 9), fg=pal["ok_fg"], bg=pal["ok_bg"]).pack(side="right")
    tk.Label(hdr, text=f" {site} ", font=("Sans", 9), fg=pal["neu_fg"], bg=pal["neu_bg"]).pack(side="right", padx=(0, 6))

    # Info card
    card = tk.Frame(root, bg=pal["surface"], padx=14, pady=10, highlightbackground=pal["border"], highlightthickness=1)
    card.pack(fill="x", padx=18, pady=(0, 10))
    tk.Label(card, text=title, font=("Sans", 11, "bold"), fg=pal["fg"], bg=pal["surface"], wraplength=435, justify="left", anchor="w").pack(fill="x")
    tk.Label(card, text=f"保存到：{eff_dir}", font=("Sans", 9), fg=pal["muted"], bg=pal["surface"], anchor="w").pack(fill="x", pady=(4, 0))

    # Mode radio row
    mode_var = tk.StringVar(value=init_mode if init_mode in ("best_mp4", "best_1080", "video_only", "audio_mp3") else "best_mp4")
    mode_frame = tk.Frame(root, bg=pal["bg"], padx=18)
    mode_frame.pack(fill="x", pady=(0, 10))
    mode_opts = [("最高画质", "best_mp4"), ("最高 1080P", "best_1080"), ("只要画面", "video_only"), ("只要声音 MP3", "audio_mp3")]
    radios = []
    for txt, val in mode_opts:
        rb = tk.Radiobutton(
            mode_frame, text=txt, variable=mode_var, value=val, indicatoron=False,
            bg=pal["surface"], selectcolor=pal["chip_bg"], fg=pal["fg"], activeforeground=pal["pri"],
            relief="flat", bd=1, padx=10, pady=7, font=("Sans", 9, "bold"), cursor="hand2"
        )
        rb.pack(side="left", expand=True, fill="x", padx=3)
        radios.append(rb)

    # Progress / Status area
    prog_frame = tk.Frame(root, bg=pal["prog_bg"], padx=14, pady=10)
    status_var = tk.StringVar(value="就绪")
    detail_var = tk.StringVar(value="")
    tk.Label(prog_frame, textvariable=status_var, font=("Sans", 10, "bold"), fg=pal["fg"], bg=pal["prog_bg"], anchor="w").pack(fill="x")
    pbar = ttk.Progressbar(prog_frame, style="M3.Horizontal.TProgressbar", maximum=100, mode="determinate")
    pbar.pack(fill="x", pady=(6, 4))
    tk.Label(prog_frame, textvariable=detail_var, font=("Sans", 9), fg=pal["muted"], bg=pal["prog_bg"], anchor="w").pack(fill="x")
    prog_frame.pack(fill="x", padx=18, pady=(0, 12))

    # Footer
    auto_close_var = tk.BooleanVar(value=True)
    foot = tk.Frame(root, bg=pal["bg"], padx=18, pady=6)
    foot.pack(fill="x", side="bottom")
    tk.Checkbutton(foot, text="下完自动关闭", variable=auto_close_var, bg=pal["bg"], fg=pal["fg"], selectcolor=pal["surface"], activebackground=pal["bg"], font=("Sans", 9)).pack(side="left")

    run_state: Dict[str, Any] = {"proc": None, "cancelled": False, "last_file": "", "countdown": 3, "timer_id": None}

    def cancel_countdown() -> None:
        if run_state["timer_id"]:
            try:
                root.after_cancel(run_state["timer_id"])
            except Exception:
                pass
            run_state["timer_id"] = None

    def open_folder() -> None:
        cancel_countdown()
        if shutil.which("xdg-open"):
            subprocess.Popen(["xdg-open", str(eff_dir)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def tick_close() -> None:
        run_state["countdown"] -= 1
        if run_state["countdown"] <= 0:
            on_close()
            return
        detail_var.set(f"已保存至 {eff_dir} · {run_state['countdown']} 秒后自动关闭")
        run_state["timer_id"] = root.after(1000, tick_close)

    def stop_download() -> None:
        run_state["cancelled"] = True
        p = run_state.get("proc")
        if p is not None:
            kill_process_group(p)

    btn_primary = tk.Button(foot, text="开始下载", bg=pal["pri"], fg=pal["pri_fg"], activebackground=pal["pri_active"], activeforeground=pal["pri_fg"], relief="flat", padx=18, pady=7, font=("Sans", 10, "bold"), cursor="hand2")
    btn_secondary = tk.Button(foot, text="关闭", bg=pal["neu_bg"], fg=pal["neu_fg"], relief="flat", padx=14, pady=7, font=("Sans", 10), cursor="hand2", command=lambda: on_close())
    btn_primary.pack(side="right")
    btn_secondary.pack(side="right", padx=(0, 8))

    # Create and execute Tcl callbacks only on the Tk thread.
    updates = queue.SimpleQueue()

    def poll_updates() -> None:
        while not updates.empty():
            updates.get_nowait()()
        if run_state.get("running"):
            root.after(50, poll_updates)

    def start_job() -> None:
        yt = find_ytdlp()
        need_gui_bootstrap = (
            find_ytdlp(prefer_managed_only=True) is None
            and (not yt or (state.get("AutoUpdate", True) and is_apt_managed_ytdlp(yt)))
        )
        if not yt and not need_gui_bootstrap:
            status_var.set("缺少 yt-dlp，请先在终端运行 video-downloader 完成初始化")
            return
        for rb in radios:
            rb.configure(state="disabled")
        btn_primary.configure(text="停止", bg=pal["danger_bg"], fg=pal["danger_fg"], command=stop_download)
        run_state["cancelled"] = False
        run_state["running"] = True
        sel = mode_var.get()
        status_var.set("准备 yt-dlp..." if need_gui_bootstrap else "连接中...")
        detail_var.set(url[:70])
        pbar["value"] = 0

        def worker() -> None:
            rc = 1
            ctx = {}
            rec_file = None
            try:
                if need_gui_bootstrap:
                    install_or_update_ytdlp(state, "自动部署")
                yt_exec = find_ytdlp()
                if not yt_exec:
                    raise RuntimeError("缺少 yt-dlp 内核")
                ctx = build_ytdlp_context(site, state, url)
                args = list(ctx["args"])
                if temp_cookie:
                    args += ["--cookies", temp_cookie]
                with tempfile.NamedTemporaryFile(prefix="vd_gui_rec_", delete=False) as rec:
                    rec_file = Path(rec.name)
                args += ["--newline", "--progress", "--no-playlist", "--embed-thumbnail"]
                if sel == "audio_mp3":
                    args += ["-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "0"]
                elif sel == "video_only":
                    args += VIDEO_ONLY_TITLE + ["-f", "bv*[acodec=none]/bv*", "--merge-output-format", "mp4"]
                elif sel == "best_1080":
                    args += ["-f", "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b", "--merge-output-format", "mp4"]
                else:
                    args += ["-f", "bv*+ba/b", "--merge-output-format", "mp4"]
                args += ["--print-to-file", OUTPUT_RECORD, str(rec_file), url]

                re_pct = re.compile(r"\[download\]\s+(\d+(?:\.\d+)?)%\s+of\s+~?(\S+)(?:\s+at\s+(\S+))?(?:\s+ETA\s+(\S+))?")
                re_aria = re.compile(r"\[#[0-9a-fA-F]+\s+(\S+?)/(\S+?)\((\d+)%\)\s+CN:(\d+)\s+DL:(\S+?)(?:\s+ETA:([^\]]+))?\]")
                proc = subprocess.Popen([yt_exec] + args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True, text=True, errors="replace")
                run_state["proc"] = proc
                if run_state["cancelled"]:
                    kill_process_group(proc)
                assert proc.stdout is not None
                for ln in proc.stdout:
                    s = ln.strip()
                    m = re_pct.search(s)
                    if m:
                        pct = float(m.group(1))
                        det = f"{m.group(3) or ''} · {m.group(2)} {('· 剩余 ' + m.group(4)) if m.group(4) else ''}"
                        updates.put(lambda p=pct, d=det: (pbar.configure(value=p), status_var.set(f"正在下载 · {p:.1f}%"), detail_var.set(d)))
                        continue
                    ma = re_aria.search(s)
                    if ma:
                        pct = float(ma.group(3))
                        det = f"{ma.group(5)}/s ({ma.group(4)}线程) · {ma.group(1)}/{ma.group(2)}"
                        updates.put(lambda p=pct, d=det: (pbar.configure(value=p), status_var.set(f"高速下载中 · {p:.1f}%"), detail_var.set(d)))
                rc = proc.wait()
                proc.stdout.close()
                if rc == 0:
                    outputs = read_downloaded_entries(rec_file, url)
                    if not outputs:
                        raise RuntimeError("未找到下载成片")
                    for ent in outputs:
                        if sel == "video_only":
                            strip_audio_if_present(ent[0])
                        write_url_shortcut_for_media(ent[0], ent[1], state)
                        run_state["last_file"] = str(ent[0])
            except (OSError, ValueError, RuntimeError):
                rc = 1
            finally:
                run_state["proc"] = None
                if rec_file:
                    rec_file.unlink(missing_ok=True)
                dispose_context(ctx)

            def finish_ui() -> None:
                run_state["running"] = False
                for rb in radios:
                    rb.configure(state="normal")
                if run_state["cancelled"]:
                    status_var.set("已急停取消")
                    detail_var.set("任务已终止。")
                    btn_primary.configure(text="重试", bg="#1A73E8", fg="#FFFFFF", command=start_job)
                elif rc == 0:
                    pbar["value"] = 100
                    status_var.set("下载完成 ✓")
                    btn_secondary.configure(text="打开文件夹", command=open_folder)
                    btn_primary.configure(text="立即关闭", bg="#137333", fg="#FFFFFF", command=on_close)
                    if auto_close_var.get():
                        run_state["countdown"] = 3
                        detail_var.set(f"已保存至 {eff_dir} · 3 秒后自动关闭")
                        run_state["timer_id"] = root.after(1000, tick_close)
                    else:
                        detail_var.set(f"已保存至 {eff_dir}")
                else:
                    status_var.set(f"下载失败（退出码 {rc}）")
                    detail_var.set("请检查网络、代理或登录态后重试")
                    btn_primary.configure(text="重试", bg="#1A73E8", fg="#FFFFFF", command=start_job)

            updates.put(finish_ui)

        threading.Thread(target=worker, daemon=True).start()
        root.after(50, poll_updates)

    btn_primary.configure(command=start_job)

    def on_close() -> None:
        stop_download()
        cancel_countdown()
        if run_state.get("running"):
            root.after(100, on_close)
            return
        root.destroy()

    root.protocol("WM_DELETE_WINDOW", on_close)
    if init_mode != "window":
        root.after(120, start_job)
    root.mainloop()
    return 0


def dispatch_download(urls: List[str], state: Dict[str, Any], duplicates: int) -> int:
    try:
        if len(urls) == 1:
            return invoke_download(urls[0], state)
        return invoke_batch_download(urls, state, duplicates)
    except (EOFError, KeyboardInterrupt):
        return 130
    except (RuntimeError, OSError, ValueError) as exc:
        cprint(f"[失败] {exc}", C.RED)
        return 1


def main() -> int:
    parser = argparse.ArgumentParser(prog="video-downloader", description="B站 / YouTube / 全站视频下载器 (Linux)")
    parser.add_argument("urls", nargs="*", help="直接传入一个或多个视频链接开始下载")
    parser.add_argument("--version", action="store_true", help="显示版本信息")
    parser.add_argument("--check", action="store_true", help="输出本机环境与硬件加速诊断")
    parser.add_argument("--gui-job", default="", help="由浏览器扩展 Native Messaging 唤起的极简下载任务 JSON")
    ns = parser.parse_args()

    state = load_state()
    if ns.gui_job:
        return run_minimal_gui_job(Path(ns.gui_job), state)
    if ns.version:
        detect_local_versions()
        src = "managed" if ENV.ytdlp_managed else ("apt" if ENV.ytdlp_is_apt else "system")
        print(f"video-downloader {APP_VERSION} (Linux) | yt-dlp {ENV.ytdlp_ver or 'n/a'} ({src}: {ENV.ytdlp_path or 'n/a'}) | ffmpeg {ENV.ffmpeg_ver or 'n/a'} | aria2c {ENV.aria2_ver or 'n/a'}")
        return 0
    if ns.check:
        detect_local_versions()
        show_diagnostics(state)
        return 0

    if ns.urls:
        parsed_urls, _, dup = extract_urls(" ".join(ns.urls))
        if not parsed_urls:
            parser.error("未识别到有效的 HTTP(S) 链接")
    bootstrapped = ensure_core_dependencies(state)
    detect_local_versions()

    skip_bg_yt = bootstrapped
    if not bootstrapped and state.get("AutoUpdate") and state.get("YtDlpAvailableVersion") and is_remote_newer(state["YtDlpAvailableVersion"], ENV.ytdlp_ver):
        if install_or_update_ytdlp(state, "自动更新"):
            skip_bg_yt = True
    if not ENV.version_status:
        ENV.version_status = f"{ENV.ytdlp_ver} (后台静默检测中...)" if state.get("AutoUpdate") else f"{ENV.ytdlp_ver} (自动更新已关)"

    ENV.bili_account = fast_local_bili_status(state)
    ENV.yt_cookie = yt_cookie_status(state)
    start_background_maintenance(state, skip_ytdlp=skip_bg_yt)

    if ns.urls:
        return dispatch_download(parsed_urls, state, dup)

    while True:
        show_header(state)
        clip_urls, _, _ = extract_urls(get_clipboard_text())
        try:
            if len(clip_urls) == 1:
                cprint(f"检测到剪贴板链接 : {clip_urls[0]}", C.GREEN)
                raw_in = input("直接回车使用剪贴板链接，或粘贴新链接 / 快捷命令: ").strip() or clip_urls[0]
            elif len(clip_urls) > 1:
                cprint(f"检测到剪贴板含 {len(clip_urls)} 个链接（批量模式）", C.GREEN)
                raw_in = input("直接回车进入批量下载，或粘贴新链接 / 快捷命令: ").strip() or " ".join(clip_urls)
            else:
                raw_in = input("请粘贴视频链接（支持分享文案/去重/多链接），或输入快捷命令: ").strip()
        except (EOFError, KeyboardInterrupt):
            return 0

        if not raw_in:
            continue
        low = raw_in.lower()
        if low == "q":
            return 0
        elif low in ("h", "?"):
            show_diagnostics(state)
            input("\n按回车键返回...")
        elif low == "k":
            show_cookie_menu(state)
        elif low == "b":
            show_browser_extension_menu(state)
        elif low == "s":
            show_settings_menu(state)
        elif low == "u":
            show_update_menu(state)
        elif low == "o":
            d = Path(state["DownloadDir"]).expanduser()
            d.mkdir(parents=True, exist_ok=True)
            if shutil.which("xdg-open"):
                subprocess.Popen(["xdg-open", str(d)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            else:
                cprint(f"下载目录: {d}", C.GREEN)
                input("按回车键继续...")
        elif low == "d":
            nd = input(f"当前目录: {state['DownloadDir']}\n输入新目录（留空取消）: ").strip()
            if nd:
                change_download_dir(state, nd, interactive=True)
                time.sleep(0.8)
        elif low == "p":
            np = input(f"当前代理: {'已设置' if state.get('Proxy') else '跟随系统'}\n输入代理（如 http://127.0.0.1:7890，clear 清除）: ").strip()
            if np.lower() in ("clear", "off"):
                state["Proxy"] = ""
                save_state(state)
            elif np:
                state["Proxy"] = np
                save_state(state)
        elif low == "a":
            state["AutoUpdate"] = not state.get("AutoUpdate", True)
            save_state(state)
        else:
            urls, raw_cnt, dup_cnt = extract_urls(raw_in)
            if urls:
                if len(urls) == 1 and dup_cnt:
                    cprint(f"[去重] 检测到重复粘贴 {raw_cnt} 次，已合并为 1 条。", C.YELLOW)
                dispatch_download(urls, state, dup_cnt)
                if sys.stdin.isatty():
                    input("\n按回车键继续...")
            else:
                cprint("未识别到有效链接或快捷命令。", C.RED)
                time.sleep(0.8)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyboardInterrupt, EOFError):
        sys.exit(130)
    except (OSError, ValueError) as exc:
        cprint(f"[失败] {exc}", C.RED)
        sys.exit(1)
