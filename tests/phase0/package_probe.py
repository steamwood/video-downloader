"""Probe committed payloads only. Never stage a working installation or publish."""
import base64
import hashlib
import io
import json
import os
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASE = json.loads(Path(__file__).with_name("cases.json").read_text(encoding="utf8"))["baseline"]
WIN = ["启动下载器.bat", "downloader.ps1", "gui_downloader.ps1", "native_host.cs",
       "native_host.cmd", "native_host.ps1", "app.ico", "yt-dlp.conf", "使用说明.txt",
       "LICENSE", "README.md", "CHANGELOG.md", "AUDIT.md"]
EXT = [family + "-extension/" + name for family in ("chrome", "firefox")
       for name in ("manifest.json", "background.js", "content.js", "content.css",
                    "popup.html", "popup.js", "popup.css", "icons/icon16.png",
                    "icons/icon48.png", "icons/icon128.png")]
LINUX = ["linux/" + f for f in ("video_downloader.py", "native_host.py", "vd_common.py",
                                  "vd_console.py", "vd_media.py", "vd_subtitles.py", "vd_migration.py",
                                  "vd_download.py", "vd_transcode.py",
                                  "build_deb.py", "yt-dlp.conf", "README_LINUX.md")]


def git(*args):
    return subprocess.check_output(["git", "-c", "core.autocrlf=false", *args], cwd=ROOT)


def check(condition, reason):
    if not condition:
        raise AssertionError(reason)


def snapshot(ref, dest):
    commit = git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").decode().strip()
    # Keep historical migration expectations paired with their product revision.
    # These tests are outside the ZIP and deb payload lists.
    names = WIN + EXT + LINUX + ["tests/" + name for name in (
        "test_linux_titles_proxy_migrate.py", "test_linux_ytdlp.py", "test_media.py",
        "test_package.py", "test_hosts.py", "test_boundaries.py")]
    data = git("archive", "--format=zip", commit, "--", *names)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        check({n for n in archive.namelist() if not n.endswith("/")} == set(names), "update payload list")
        for name in names:
            out = dest / name
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_bytes(archive.read(name))
    return commit


def windows_zip(src):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name in WIN + EXT:
            raw = (src / name).read_bytes()
            if name.endswith((".ps1", ".bat", ".cmd")):
                crlf = raw.decode("utf-8-sig").replace("\r\n", "\n").replace("\n", "\r\n")
                raw = crlf.encode("utf-8-sig" if name.endswith(".ps1") else "utf8")
            item = zipfile.ZipInfo("video-downloader/" + name)
            item.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(item, raw)
    with zipfile.ZipFile(buf) as z:
        check(z.testzip() is None and len(z.namelist()) == len(WIN + EXT), "zip entries")
    return buf.getvalue()


def measure(src, scratch):
    sys.path.insert(0, str(src / "linux"))
    import build_deb
    os.environ["SOURCE_DATE_EPOCH"] = "1700000000"
    first = build_deb.build_deb(src, scratch / "one.deb")
    second = build_deb.build_deb(src, scratch / "two.deb")
    build_deb.verify_deb(first)
    deb = first.read_bytes()
    check(deb == second.read_bytes(), "deb is not reproducible")
    win = windows_zip(src)
    check(win == windows_zip(src), "zip is not reproducible")
    script = (src / "downloader.ps1").read_bytes()
    check(len(script) >= 50000 and script.startswith(b"\xef\xbb\xbf"), "raw updater input")
    chromium = json.loads((src / "chrome-extension/manifest.json").read_text(encoding="utf8"))
    firefox = json.loads((src / "firefox-extension/manifest.json").read_text(encoding="utf8"))
    identity = hashlib.sha256(base64.b64decode(chromium["key"])).hexdigest()[:32]
    identity = identity.translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop"))
    check(identity == "bpkddlfdkddbleehclcfmonjdpjlfokp", "Chromium ID")
    check(firefox["browser_specific_settings"]["gecko"]["id"] == "video-downloader@steamwood.dev", "Firefox ID")
    check(chromium["version"] == firefox["version"] == build_deb.PKG_VERSION, "manifest versions")
    for name, blob in [("raw script", script), ("Windows ZIP model", win), ("Linux deb", deb)]:
        print(name, len(blob), "bytes sha256", hashlib.sha256(blob).hexdigest(), flush=True)
