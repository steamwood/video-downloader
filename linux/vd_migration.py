#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Verified VDJ2 download directory migration module (snapshot, staging, journal, publish, cleanup)."""

import ctypes
import fcntl
import hashlib
import hmac
import io
import json
import os
import re
import shutil
import stat
import unicodedata
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Dict, List, NamedTuple, Optional, Tuple
from urllib.parse import urlsplit

from vd_common import BIN_DIR, CONFIG_DIR, DATA_DIR, RUNTIME_DIR, detect_site, web_host
from vd_console import C, cprint
from vd_media import format_size

_HOST: Any = None


def bind_host(mod: Any) -> None:
    global _HOST
    _HOST = mod


def _h(name: str, default: Any) -> Any:
    return getattr(_HOST, name, default) if _HOST is not None else default


def _default_download_dir() -> Path:
    return Path.home() / "Videos" / "VideoDownloader"


def _missing_save_state(_state: Dict[str, Any]) -> None:
    raise RuntimeError("vd_migration host not bound: save_state unavailable")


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
    for protected in (_h("CONFIG_DIR", CONFIG_DIR), _h("DATA_DIR", DATA_DIR), _h("BIN_DIR", BIN_DIR), _h("RUNTIME_DIR", RUNTIME_DIR), Path("/usr"), Path("/etc"),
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
    _h("_sync_migration_stage", _sync_migration_stage)(stage)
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
            name = _h("_migration_stage_name", _migration_stage_name)() if stage_leaf is None else stage_leaf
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
        _h("_sync_migration_journal", _sync_migration_journal)(stream)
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
        _h("_private_migration_store", _private_migration_store)(os.fstat(fd) if fd is not None else store.lstat(), True)
        if action == "begin":
            task, key = os.urandom(16).hex(), os.urandom(32)
            migration_journal(logs, task, key, ticket, "begin", group, index)
            _journal_publish(store, fd, task + ".key", key)
        elif not isinstance(task, str) or not re.fullmatch("[0-9a-f]{32}", task):
            raise ValueError("缺少有效的任务编号。")
        with _journal_reader(store, fd, task + ".key", 32) as (stream, info):
            _h("_private_migration_store", _private_migration_store)(info, False)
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
            copied_leaf = f"{task}.{group}.copied"
            if fam_leaf not in logs_now:
                raise ValueError("整组尚未完成提交核验，禁止整理或清理。")
            if cln_leaf in logs_now or done_leaf in logs_now or copied_leaf in logs_now:
                raise ValueError("已有清理或整理记录，请先核对状态。")
            metas = [_auth_committed_member_meta(folder, fd, task, key, begin_tag, group, i)
                     for i in range(len(family.files))]
            fam_exp = (f"VDJ2|{task}.{group}|family|" + "|".join(m["committed_tag"] for m in metas)).encode("ascii")
            fam_rec = read(fam_leaf, 4096)
            if fam_rec != fam_exp:
                raise ValueError("整组提交回执不匹配，禁止整理或清理。")
            src = (plan.source_root / family.files[0].source).parent
            dst = (plan.target_root / family.files[0].target).parent
            ids = snap.parents[group]
            if _migration_dirs(plan.source_root, plan.target_root) != snap.roots or _migration_dirs(src, dst) != ids:
                raise ValueError("迁移目录已变化，停止整理并保留原文件。")
            # Full pre-cleanup verification of EVERY target, .part alias, and source before any unlink.
            with _migration_directory(src, ids.source) as src_fd, _migration_directory(dst, ids.target) as dest_fd:
                for i, member in enumerate(family.files):
                    m = metas[i]
                    with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=2) as (t_st, t_inf):
                        if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"] or _migration_digest(t_st) != m["digest"]:
                            raise ValueError("目标文件校验失败，停止整理并保留原文件。")
                    with _journal_reader(dst, dest_fd, m["leaf"], m["size"], links=2) as (_, p_inf):
                        if f"{p_inf.st_dev}:{p_inf.st_ino}" != m["dev_ino"]:
                            raise ValueError("暂存别名身份不匹配，停止整理并保留原文件。")
                    with _journal_reader(src, src_fd, member.source.name, member.size, links=1) as (s_st, s_inf):
                        _check_migration_file(s_inf, member)
                        exp_sz, exp_dg = _stage_expected_for_source(s_st, member)
                        if exp_sz != m["size"] or exp_dg != m["digest"]:
                            raise ValueError("源文件校验失败，停止整理并保留原文件。")
                cln_body = f"VDJ2|{task}.{group}|cleanup|".encode() + sign(fam_rec)
                publish(cln_leaf, cln_body)

                retained_parts = []
                retained_sources = [src / member.source.name for member in family.files]
                verified_targets = [dst / member.target.name for member in family.files]
                # Phase A: unlink ONLY verified .part hard-link aliases; user sources stay untouched.
                for i, member in enumerate(family.files):
                    m = metas[i]
                    try:
                        _h("_unlink_migration_verified", _unlink_migration_verified)(dst, dest_fd, m["leaf"], m["dev_ino"], m["size"], links=2)
                    except (OSError, ValueError):
                        retained_parts.append(dst / m["leaf"])
                if retained_parts:
                    return {
                        "status": "cleanup_incomplete",
                        "group": group,
                        "retained_parts": retained_parts,
                        "retained_sources": retained_sources,
                        "verified_targets": verified_targets,
                        "message": "目标文件已写入，部分暂存别名未能清理；已保留全部原文件，请人工核对。",
                    }
                # Phase B: re-verify ALL targets at nlink==1 with full SHA-256 and confirm no .part remains.
                # POSIX cannot reliably deny same-UID external writers on target files, so Linux intentionally
                # performs verified safe copy-keep without auto-deleting user originals (never falsely claims 'cleaned').
                dest_after = set(os.listdir(dst if dest_fd is None else dest_fd))
                for i, member in enumerate(family.files):
                    m = metas[i]
                    if m["leaf"] in dest_after:
                        raise ValueError("整理后仍有暂存文件残留，请人工核对。")
                    with _journal_reader(dst, dest_fd, member.target.name, m["size"], links=1) as (t_st, t_inf):
                        if f"{t_inf.st_dev}:{t_inf.st_ino}" != m["dev_ino"] or _migration_digest(t_st) != m["digest"]:
                            raise ValueError("目标文件校验失败，目标已不可信，已保留全部原文件。")
            copied_body = f"VDJ2|{task}.{group}|copied|".encode() + sign(cln_body)
            publish(copied_leaf, copied_body)
            return {
                "status": "copied_sources_retained",
                "group": group,
                "retained_parts": [],
                "retained_sources": retained_sources,
                "verified_targets": verified_targets,
                "message": "目标文件已安全复制并校验通过；Linux 保留原目录文件未自动删除，核对目标无误后可自行整理原目录。",
            }
        if action == "inspect-family":
            logs_now = set(os.listdir(folder if fd is None else fd))
            fam_leaf = f"{task}.{group}.family"
            cln_leaf = f"{task}.{group}.cleanup"
            done_leaf = f"{task}.{group}.cleaned"
            copied_leaf = f"{task}.{group}.copied"
            if (done_leaf in logs_now or copied_leaf in logs_now) and cln_leaf not in logs_now:
                raise ValueError("清理回执缺少清理意图。")
            if done_leaf in logs_now and copied_leaf in logs_now:
                raise ValueError("清理回执状态冲突。")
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
                has_copied = copied_leaf in logs_now
                if has_done:
                    done_exp = f"VDJ2|{task}.{group}|cleaned|".encode() + sign(cln_rec)
                    if read(done_leaf, 1024) != done_exp:
                        raise ValueError("清理完成回执不匹配。")
                if has_copied:
                    copied_exp = f"VDJ2|{task}.{group}|copied|".encode() + sign(cln_rec)
                    if read(copied_leaf, 1024) != copied_exp:
                        raise ValueError("复制完成回执不匹配。")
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
                            try:
                                s_inf = os.stat(member.source.name if src_fd is not None else src / member.source.name,
                                                dir_fd=src_fd, follow_symlinks=False)
                                _check_migration_file(s_inf, member)
                            except (OSError, ValueError):
                                if has_done:
                                    raise
                            retained_sources.append(src / member.source.name)
                        if has_copied and not part_exists:
                            m_st = "copied_sources_retained"
                        else:
                            m_st = "cleaned" if (not part_exists and not src_exists) else "cleanup_incomplete"
                        member_rows.append({"index": i, "source": member.source, "target": member.target,
                                            "status": m_st, "path": dst / member.target.name})
                if has_done:
                    if retained_parts or retained_sources:
                        raise ValueError("清理完成回执与残留文件不匹配。")
                    return {"status": "cleaned", "group": group, "members": member_rows,
                            "retained_parts": [], "retained_sources": []}
                if has_copied:
                    if retained_parts:
                        raise ValueError("复制完成回执与残留暂存文件不匹配。")
                    return {
                        "status": "copied_sources_retained",
                        "group": group,
                        "members": member_rows,
                        "retained_parts": [],
                        "retained_sources": retained_sources,
                        "message": "目标文件已安全复制并校验通过；Linux 保留原目录文件未自动删除，核对目标无误后可自行整理原目录。",
                    }
                return {
                    "status": "cleanup_incomplete",
                    "group": group,
                    "members": member_rows,
                    "retained_parts": retained_parts,
                    "retained_sources": retained_sources,
                    "message": "目标文件已安全写入，临时文件清理尚未完成，原文件已保留，请人工核对。",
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
            leaf = _h("_migration_stage_name", _migration_stage_name)()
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
                        _h("_link_migration_member", _link_migration_member)(dst, dest_fd, leaf, target.name, info)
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
    base = _h("DATA_DIR", DATA_DIR) / "migration"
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
    confirm = input("输入 y 确认安全复制到新目录并更改保存位置（原目录文件会保留，核对后再自行整理），直接回车取消：").strip()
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
        copied = 0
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
                st = cln.get("status")
                if st == "cleaned":
                    cleaned += 1
                elif st == "copied_sources_retained":
                    copied += 1
                    retained_sources.extend(cln.get("retained_sources", ()))
                else:
                    if cln.get("retained_parts"):
                        failed += 1
                        errors.append(f"第 {g + 1} 组暂存文件未清理完，目标文件未完成复核。请保留原件和暂存文件，核对新目录。")
                    else:
                        incomplete += 1
                    retained_parts.extend(cln.get("retained_parts", ()))
                    retained_sources.extend(cln.get("retained_sources", ()))
            except (OSError, ValueError, RuntimeError) as exc:
                failed += 1
                errors.append(f"第 {g + 1} 组目标校验或整理失败：{exc}")
        return {
            "task_id": task_id,
            "total": len(plan.families),
            "cleaned": cleaned,
            "copied": copied,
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
        old_dir = Path(state.get("DownloadDir") or _h("default_download_dir", _default_download_dir)()).expanduser().absolute()
        if (new_dir == old_dir or _is_protected_migrate_dir(new_dir)
                or (new_dir.exists() and old_dir.is_dir() and new_dir.samefile(old_dir))):
            _h("cprint", cprint)("请选择其他下载文件夹。", C.YELLOW)
            return False
        if interactive:
            answer = input("[1] 只改保存位置（默认）  [2] 预览并安全复制历史下载（保留原件）  [3] 选单个无原链文件复制  [0] 取消：").strip()
            if answer in ("2", "3"):
                selected = None
                if answer == "3":
                    selected = input("粘贴原目录里的视频或音频路径（回车取消）：").strip().strip('"')
                    if not selected:
                        return False
                plan = _h("plan_download_migration", plan_download_migration)(old_dir, new_dir, selected_media=selected)
                if not plan.families:
                    _preview_download_migration(plan, ask_confirm=False)
                    return False
                snap = migration_snapshot(plan)
                if not _preview_download_migration(snap.plan, ask_confirm=True):
                    return False
                approved = confirm_migration_snapshot(snap, approve=True)
                run = execute_confirmed_migration(approved)
                if run["failed"] > 0:
                    ok_cnt = run["cleaned"] + run["copied"] + run["incomplete"]
                    _h("cprint", cprint)(f"迁移未全部完成（成功 {ok_cnt}/{run['total']} 组，失败 {run['failed']} 组）。", C.YELLOW)
                    _h("cprint", cprint)(f"任务编号：{run['task_id']}；原文件已保留，未更改保存位置，请先人工核对。", C.YELLOW)
                    for err in run["errors"]:
                        _h("cprint", cprint)(f"  - {err}", C.YELLOW)
                    return False
                _h("save_state", _missing_save_state)(dict(state, DownloadDir=str(new_dir)))
                state["DownloadDir"] = str(new_dir)
                if run["incomplete"] > 0:
                    _h("cprint", cprint)(f"已改为 {new_dir}，全部 {run['total']} 组已写入目标，但有 {run['incomplete']} 组临时文件或原文件未整理完成（任务 {run['task_id']}），请人工核对：", C.YELLOW)
                    for p in list(run["retained_parts"]) + list(run["retained_sources"]):
                        _h("cprint", cprint)(f"  - {p}", C.YELLOW)
                    for err in run["errors"]:
                        _h("cprint", cprint)(f"  - {err}", C.YELLOW)
                elif run["copied"] > 0:
                    _h("cprint", cprint)(f"已安全复制 {run['copied']} 组到 {new_dir} 并更改保存位置；Linux 保留原目录文件未自动删除，核对目标无误后可自行清理原目录。", C.GREEN)
                else:
                    _h("cprint", cprint)(f"已迁移 {run['cleaned']} 组并改为 {new_dir}，其余无关文件留在原处。", C.GREEN)
                return True
            if answer not in ("", "1"):
                return False
        new_dir.mkdir(parents=True, exist_ok=True)
        _h("save_state", _missing_save_state)(dict(state, DownloadDir=str(new_dir)))
        state["DownloadDir"] = str(new_dir)
        _h("cprint", cprint)(f"已改为 {new_dir}，原文件留在原处。", C.GREEN)
        return True
    except (EOFError, KeyboardInterrupt):
        return False
    except (OSError, ValueError, RuntimeError) as exc:
        _h("cprint", cprint)(f"未更改下载目录：{exc}", C.YELLOW)
        return False
