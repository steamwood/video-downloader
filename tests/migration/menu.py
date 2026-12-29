"""Targeted D and S/4 smoke test using a synthetic, local-only installation."""
import argparse
import contextlib
import io
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
os.environ["VD_SOURCE"] = str(ROOT)
sys.path.insert(0, str(ROOT / "tests/phase0"))
import linux_rules
from replay import isolated_env


def smoke(work, tools):
    src = work / "测试 app"
    old = src / "Downloads"
    old.mkdir(parents=True)
    cfg = dict(DownloadDir=str(old), AutoUpdate=False, UseAria2=False, GuideShown=True, CookieMode="file")
    cfg.update({k + "LastCheck": "2099-01-01" for k in ("Deno", "Ffmpeg", "Aria2", "Launcher")})
    url = "https://youtu.be/ExAmple1234"
    media = old / "标题 [ExAmple1234].mp4"
    media.write_bytes(b"synthetic")
    series = old / "Bilibili" / "合集2025~2026"
    series.mkdir(parents=True)
    episode = series / "P02 [BV1khCRzQE3E_p2] [双语字幕].mp4"
    episode_url = "https://www.bilibili.com/video/BV1khCRzQE3E?p=2"
    episode.write_bytes(b"episode")
    episode.with_suffix(".jpn.srt").write_bytes(b"sub")
    episode.with_suffix(".danmaku.xml").write_bytes(b"danmaku")
    legacy = series / "旧片 [av123].mp4"
    legacy.write_bytes(b"legacy")
    legacy.with_suffix(".eng.vtt").write_bytes(b"en")
    (series / "unselected.mp4").write_bytes(b"other")
    if tools:
        from windows_entry import call
        env = isolated_env(work, src)
        system = Path(env["SystemRoot"]) / "System32"
        env["PATH"] = os.pathsep.join(map(str, (src, system / "WindowsPowerShell/v1.0", system, system.parent)))
        for name in ("启动下载器.bat", "downloader.ps1"):
            shutil.copyfile(ROOT / name, src / name)
        tools = tools.resolve(strict=True)
        for name in ("yt-dlp.exe", "deno.exe", "ffmpeg.exe", "ffprobe.exe", "aria2c.exe"):
            if (tools / name).resolve(strict=True).parent != tools:
                raise ValueError("unexpected tool path")
            shutil.copyfile(tools / name, src / name)
        (src / "yt-dlp.conf").write_bytes(b"--ignore-config\n--no-cache-dir\n")
        media.with_suffix(".url").write_bytes(f"[InternetShortcut]\r\nURL={url}\r\n".encode())
        episode.with_suffix(".url").write_bytes(f"[InternetShortcut]\r\nURL={episode_url}\r\n".encode())
        config = src / "launcher.json"
    else:
        app = linux_rules.app
        app.CONFIG_DIR = work / "cfg"
        app.DATA_DIR = work / "data"
        app.BIN_DIR = app.DATA_DIR / "bin"
        app.RUNTIME_DIR = work / "run"
        app.STATE_FILE = app.CONFIG_DIR / "launcher.json"
        app.LOCAL_CONF = app.CONFIG_DIR / "yt-dlp.conf"
        app.CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        app.write_url_shortcut_for_media(str(media), url, cfg)
        app.write_url_shortcut_for_media(str(episode), episode_url, cfg)
        config = app.STATE_FILE
    config.write_text(json.dumps(cfg), encoding="utf8")
    def inventory():
        return {f.relative_to(old): f.read_bytes() if f.is_file() else None for f in old.rglob("*")}
    before = inventory()
    # Preview, cancel, then accept the path-only default. No installer or network.
    inputs = ["s", "4", str(work / "preview"), "2", "", "0",
              "d", str(work / "manual"), "3", str(legacy), "", "d", str(work / "cancel"),
              "0", "d", str(work / "selected"), "", "q"]
    if tools:
        out = call([system / "cmd.exe", "/d", "/c", "启动下载器.bat"], src, env,
                   ("\r\n".join(inputs) + "\r\n").encode())
        output = out.decode("utf8", "replace")
    else:
        text = io.StringIO()
        with contextlib.ExitStack() as stack:
            for name in ("ensure_core_dependencies", "detect_local_versions", "start_background_maintenance",
                         "fast_local_bili_status", "yt_cookie_status", "show_header", "get_clipboard_text"):
                stack.enter_context(patch.object(app, name, return_value=""))
            stack.enter_context(patch.object(sys, "argv", ["video-downloader"]))
            stack.enter_context(patch("builtins.input", side_effect=inputs))
            stack.enter_context(contextlib.redirect_stdout(text))
            if app.main() != 0:
                raise AssertionError("main failed")
        output = text.getvalue()
    if "可迁移 2 组" not in output or "可迁移 1 组" not in output or output.count("已改为 ") != 1:
        raise AssertionError("missing preview or unexpected changes")
    def members(count):
        # BAT echoes redirected input. Only the mapping lines belong to this preview.
        pairs = []
        for line in output.split(f"可迁移 {count} 组", 1)[1].splitlines()[1:]:
            if not line.startswith("  ") or " → " not in line:
                break
            source, target = line.strip().split(" → ")
            if source != target:
                raise AssertionError("unexpected rename")
            pairs.append(old / source)
        return sorted(pairs)
    ext = ".url" if tools else ".desktop"
    if members(2) != sorted([media, media.with_suffix(ext), episode, episode.with_suffix(ext),
                             episode.with_suffix(".jpn.srt"), episode.with_suffix(".danmaku.xml")]):
        raise AssertionError(f"unexpected automatic preview: {members(2)}")
    if members(1) != sorted([legacy, legacy.with_suffix(".eng.vtt")]):
        raise AssertionError(f"unexpected manual preview: {members(1)}")
    if any((work / name).exists() for name in ("preview", "manual", "cancel")):
        raise AssertionError("unexpected destination")
    after = json.loads(config.read_text(encoding="utf-8-sig"))
    if Path(after["DownloadDir"]) != work / "selected" or any((work / "selected").iterdir()):
        raise AssertionError("default path or destination contents changed")
    if inventory() != before:
        raise AssertionError("source changed")
    print("PASS", "Windows BAT" if tools else "Python main (mocked dependencies/input)",
          "S/4 preview, D manual preview, cancel, path-only default, source intact")


def smoke_execute(work, tools):
    """Verify explicit 'y' confirmation executes family migration + verified cleanup end-to-end."""
    src = work / "执行 app"
    old = src / "Downloads"
    old.mkdir(parents=True)
    cfg = dict(DownloadDir=str(old), AutoUpdate=False, UseAria2=False, GuideShown=True, CookieMode="file")
    cfg.update({k + "LastCheck": "2099-01-01" for k in ("Deno", "Ffmpeg", "Aria2", "Launcher")})
    url = "https://youtu.be/ExAmple1234"
    media = old / "标题 [ExAmple1234].mp4"
    media.write_bytes(b"synthetic-main")
    series = old / "Bilibili" / "合集2025~2026"
    series.mkdir(parents=True)
    episode = series / "P02 [BV1khCRzQE3E_p2] [双语字幕].mp4"
    episode_url = "https://www.bilibili.com/video/BV1khCRzQE3E?p=2"
    episode.write_bytes(b"episode-data")
    episode.with_suffix(".jpn.srt").write_bytes(b"sub-data")
    episode.with_suffix(".danmaku.xml").write_bytes(b"<i><d p=\"0\">dm</d></i>")
    legacy = series / "旧片 [av123].mp4"
    legacy.write_bytes(b"legacy-data")
    legacy.with_suffix(".eng.vtt").write_bytes(b"WEBVTT\n")
    (series / "unselected.mp4").write_bytes(b"keep-unselected")
    (old / "personal.doc").write_bytes(b"keep-doc")

    dest = work / "migrated_dest"
    # Pre-seed a rival file at root to prove collision rename + Linux .desktop Name sync end-to-end!
    dest.mkdir(parents=True)
    (dest / media.name).write_bytes(b"existing-rival")

    if tools:
        from windows_entry import call
        env = isolated_env(work, src)
        system = Path(env["SystemRoot"]) / "System32"
        env["PATH"] = os.pathsep.join(map(str, (src, system / "WindowsPowerShell/v1.0", system, system.parent)))
        for name in ("启动下载器.bat", "downloader.ps1"):
            shutil.copyfile(ROOT / name, src / name)
        tools = tools.resolve(strict=True)
        for name in ("yt-dlp.exe", "deno.exe", "ffmpeg.exe", "ffprobe.exe", "aria2c.exe"):
            if (tools / name).resolve(strict=True).parent != tools:
                raise ValueError("unexpected tool path")
            shutil.copyfile(tools / name, src / name)
        (src / "yt-dlp.conf").write_bytes(b"--ignore-config\n--no-cache-dir\n")
        media.with_suffix(".url").write_bytes(f"[InternetShortcut]\r\nURL={url}\r\n".encode())
        episode.with_suffix(".url").write_bytes(f"[InternetShortcut]\r\nURL={episode_url}\r\n".encode())
        config = src / "launcher.json"
    else:
        app = linux_rules.app
        app.CONFIG_DIR = work / "cfg"
        app.DATA_DIR = work / "data"
        app.BIN_DIR = app.DATA_DIR / "bin"
        app.RUNTIME_DIR = work / "run"
        app.STATE_FILE = app.CONFIG_DIR / "launcher.json"
        app.LOCAL_CONF = app.CONFIG_DIR / "yt-dlp.conf"
        app.CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        app.write_url_shortcut_for_media(str(media), url, cfg)
        app.write_url_shortcut_for_media(str(episode), episode_url, cfg)
        config = app.STATE_FILE
    config.write_text(json.dumps(cfg), encoding="utf8")

    # D -> dest -> 2 -> y (explicit confirm!), then quit
    inputs = ["d", str(dest), "2", "y", "q"]
    if tools:
        out = call([system / "cmd.exe", "/d", "/c", "启动下载器.bat"], src, env,
                   ("\r\n".join(inputs) + "\r\n").encode())
        output = out.decode("utf8", "replace")
    else:
        text = io.StringIO()
        with contextlib.ExitStack() as stack:
            for name in ("ensure_core_dependencies", "detect_local_versions", "start_background_maintenance",
                         "fast_local_bili_status", "yt_cookie_status", "show_header", "get_clipboard_text"):
                stack.enter_context(patch.object(app, name, return_value=""))
            if os.name == "nt":
                stack.enter_context(patch.object(app, "_private_migration_store", lambda *_: None))
            stack.enter_context(patch.object(sys, "argv", ["video-downloader"]))
            stack.enter_context(patch("builtins.input", side_effect=inputs))
            stack.enter_context(contextlib.redirect_stdout(text))
            if app.main() != 0:
                raise AssertionError("main execute failed")
        output = text.getvalue()

    ext = ".url" if tools else ".desktop"
    if tools:
        assert "已迁移 2 组并改为" in output, output
    else:
        assert "已安全复制 2 组到" in output and "保留原目录文件" in output, output
    after = json.loads(config.read_text(encoding="utf-8-sig"))
    assert Path(after["DownloadDir"]) == dest, after
    # Rival preserved; collided root family renamed cleanly with unified (migrated_1)
    assert (dest / media.name).read_bytes() == b"existing-rival"
    renamed_media = dest / "标题 [ExAmple1234] (migrated_1).mp4"
    renamed_link = dest / f"标题 [ExAmple1234] (migrated_1){ext}"
    assert renamed_media.read_bytes() == b"synthetic-main" and renamed_media.stat().st_nlink == 1
    assert renamed_link.is_file() and renamed_link.stat().st_nlink == 1
    if not tools:
        dtxt = renamed_link.read_text(encoding="utf-8")
        assert "Name=标题 [ExAmple1234] (migrated_1)" in dtxt and f"URL={url}" in dtxt, dtxt
    # Multi-P + burned subtitle + 3-letter sub + danmaku family landed intact
    ep_dst = dest / "Bilibili" / "合集2025~2026"
    for suf, content in ((".mp4", b"episode-data"), (".jpn.srt", b"sub-data"), (".danmaku.xml", b"<i><d p=\"0\">dm</d></i>")):
        f = ep_dst / ("P02 [BV1khCRzQE3E_p2] [双语字幕]" + suf)
        assert f.read_bytes() == content and f.stat().st_nlink == 1
    assert (ep_dst / f"P02 [BV1khCRzQE3E_p2] [双语字幕]{ext}").is_file()
    assert not list(dest.rglob("*.part")), "stray .part left behind"
    # Windows cleans verified migrated sources; Linux copy-keep preserves originals; unrelated/legacy files always untouched!
    if tools:
        assert not media.exists() and not episode.exists()
    else:
        assert media.read_bytes() == b"synthetic-main" and episode.read_bytes() == b"episode-data"
    assert (old / "personal.doc").read_bytes() == b"keep-doc"
    assert legacy.read_bytes() == b"legacy-data"
    assert legacy.with_suffix(".eng.vtt").read_bytes() == b"WEBVTT\n"
    assert (series / "unselected.mp4").read_bytes() == b"keep-unselected"

    # Also verify option [3] (explicitly picked no-shortcut legacy file) + 'y' end-to-end!
    # Reset DownloadDir back to old in config, then run D -> manual_dest -> 3 -> legacy -> y -> q
    cfg_back = json.loads(config.read_text(encoding="utf-8-sig"))
    cfg_back["DownloadDir"] = str(old)
    config.write_text(json.dumps(cfg_back), encoding="utf8")
    manual_dest = work / "manual_dest"
    inputs3 = ["d", str(manual_dest), "3", str(legacy), "y", "q"]
    if tools:
        out3 = call([system / "cmd.exe", "/d", "/c", "启动下载器.bat"], src, env,
                    ("\r\n".join(inputs3) + "\r\n").encode()).decode("utf8", "replace")
    else:
        text3 = io.StringIO()
        with contextlib.ExitStack() as stack:
            for name in ("ensure_core_dependencies", "detect_local_versions", "start_background_maintenance",
                         "fast_local_bili_status", "yt_cookie_status", "show_header", "get_clipboard_text"):
                stack.enter_context(patch.object(app, name, return_value=""))
            if os.name == "nt":
                stack.enter_context(patch.object(app, "_private_migration_store", lambda *_: None))
            stack.enter_context(patch.object(sys, "argv", ["video-downloader"]))
            stack.enter_context(patch("builtins.input", side_effect=inputs3))
            stack.enter_context(contextlib.redirect_stdout(text3))
            if app.main() != 0:
                raise AssertionError("main option 3 execute failed")
        out3 = text3.getvalue()
    if tools:
        assert "已迁移 1 组并改为" in out3, out3
    else:
        assert "已安全复制 1 组到" in out3 and "保留原目录文件" in out3, out3
    m_dst = manual_dest / "Bilibili" / "合集2025~2026"
    assert (m_dst / legacy.name).read_bytes() == b"legacy-data"
    assert (m_dst / legacy.with_suffix(".eng.vtt").name).read_bytes() == b"WEBVTT\n"
    if tools:
        assert not legacy.exists() and not legacy.with_suffix(".eng.vtt").exists()
    else:
        assert legacy.read_bytes() == b"legacy-data" and legacy.with_suffix(".eng.vtt").read_bytes() == b"WEBVTT\n"
    assert (series / "unselected.mp4").read_bytes() == b"keep-unselected"
    assert (old / "personal.doc").read_bytes() == b"keep-doc"
    print("PASS", "Windows BAT" if tools else "Python main (mocked dependencies/input)",
          "D -> 2/3 -> y confirmed migration, collision rename, verified",
          "cleanup" if tools else "safe copy-keep", "unrelated intact")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--tools", type=Path, help="run BAT with copies of the five local tools")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="vd-menu-") as folder:
        root_tmp = Path(folder).resolve()
        if not args.tools:
            linux_rules.isolate(root_tmp)
        p1 = root_tmp / "preview_run"
        p2 = root_tmp / "execute_run"
        p1.mkdir()
        p2.mkdir()
        smoke(p1, args.tools)
        smoke_execute(p2, args.tools)
