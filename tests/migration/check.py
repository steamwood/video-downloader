"""One synthetic filesystem matrix for PS5/7 and Python. No network, downloads or real profiles."""
import argparse
import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
os.environ["VD_SOURCE"] = str(ROOT)
sys.path.insert(0, str(ROOT / "tests/phase0"))
import linux_rules

STEM = "中文 标题 [BV1khCRzQE3E]"
URL = "https://www.bilibili.com/video/BV1khCRzQE3E/"


def write(path, value="fixture"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value.encode())


def snapshot(root):
    if not root.exists():
        return None
    return {p.relative_to(root).as_posix(): p.read_bytes() if p.is_file() else None
            for p in root.rglob("*") if not p.is_symlink()}


def fixtures(home, windows, links):
    ext = ".url" if windows else ".desktop"
    parts = [".mp4", ext, ".zh-Hans.srt", ".en.vtt", ".ass"]
    rows = []

    def add(name, action="plan", target="new", answer="", expected=None):
        base = home / name
        old, new = base / "old", base / target
        old.mkdir(parents=True)
        write(base / "launcher.json", json.dumps({"DownloadDir": str(old), "AutoUpdate": False}))
        rows.append(dict(name=name, action=action, target=target, answer=answer, expected=expected))
        return old, new

    def family(old, stem=STEM, url=URL):
        for suffix in parts:
            write(old / (stem + suffix))
        text = ("[InternetShortcut]\r\nURL=" + url + "\r\n" if windows else
                "[Desktop Entry]\nEncoding=UTF-8\nType=Link\nName=" + stem + "\nURL=" + url + "\nIcon=text-html\n")
        write(old / (stem + ext), text)

    for name, answer in (("default", ""), ("explicit-path", "1"), ("cancel", "0"), ("invalid", "y"),
                         ("silent", ""), ("preview", "2")):
        old, new = add(name, name, answer=answer)
        family(old)
        write(old / "personal.doc")
    add("same", "same", "old/../old")
    old, new = add("not-dir", "not-dir")
    write(new)
    for name, target in (("same-root", "old"), ("parent", "."), ("alias", "old/../old")):
        add(name, "reject", target)
    old, new = add("mixed", expected=1)
    family(old / "Bilibili")
    for name in ("personal.doc", "own.mp4", "unverified [BV1khCRzQE3E].mp4", "cookies.txt",
                 "clip.part", "x.exe", "own.url", STEM + ".srt.bak"):
        write(old / name)
    old, new = add("nested", target="old/new", expected=1)
    family(old)
    family(new / "Bilibili")
    for name, collision in (("video", ".mp4"), ("link", ext), ("sub", ".en.vtt"), ("case", ".MP4")):
        old, new = add(name, expected=1)
        family(old)
        write(new / (STEM + collision), "existing")
    old, new = add("reserve", expected=2)
    family(old)
    family(old, STEM + " (migrated_1)")
    write(new / (STEM + ".mp4"), "existing")
    old, new = add("already", expected=1)
    family(old)
    write(new / (STEM + ".mp4"))
    write(new / (STEM + " (migrated_1)" + ext))
    for name in ("two-media", "bad-link", "wrong-id", "no-id", "extra-directive", "incomplete"):
        old, new = add(name, expected=0)
        family(old, "clip" if name == "no-id" else STEM,
               URL.lower() if name == "wrong-id" else URL)
        if name == "two-media":
            write(old / (STEM + ".mkv"))
        if name == "bad-link":
            write(old / (STEM + ext), "URL=file:///test")
        if name == "extra-directive":
            with (old / (STEM + ext)).open("ab") as f:
                f.write(b"Exec=never-run\n")
        if name == "incomplete":
            write(old / (STEM + ".mp4.part"))
    old, new = add("multi", expected=2)
    family(old / "nested")
    family(old / "other")
    add("protected-source", "reject")
    add("protected-dest", "reject")
    for name, url in (("youtube", "https://www.youtube.com/watch?list=PL1&v=ExAmple1234"),
                      ("shorts", "https://youtube.com/shorts/ExAmple1234"),
                      ("shortlink", "https://youtu.be/ExAmple1234"),
                      ("spoof", "https://youtube.com.invalid/watch?v=ExAmple1234"),
                      ("encoded-key", "https://youtube.com/watch?v=ExAmple1234&%76=other"),
                      ("duplicate-v", "https://youtube.com/watch?v=ExAmple1234&v=other")):
        old, new = add(name, expected=int(name in ("youtube", "shorts", "shortlink")))
        family(old, "YouTube [ExAmple1234]", url)
    old, new = add("too-long", expected=0)
    long_stem = "x" * 220 + " [BV1khCRzQE3E]"
    family(old, long_stem)
    write(new / (long_stem + ".mp4"))
    old, new = add("no-link", expected=0)
    family(old)
    (old / (STEM + ext)).unlink()
    if links:
        def redirect(path, target):
            target.mkdir(parents=True, exist_ok=True)
            path.parent.mkdir(parents=True, exist_ok=True)
            if os.name == "nt":
                import _winapi
                _winapi.CreateJunction(str(target), str(path))
            else:
                path.symlink_to(target, target_is_directory=True)
        old, new = add("source-link", expected=0)
        redirect(old / "alias", old.parent / "outside")
        family(old.parent / "outside")
        old, new = add("source-root-link", "reject")
        old.rmdir()
        redirect(old, old.parent / "outside")
        family(old.parent / "outside")
        old, new = add("target-link", "reject")
        redirect(new, old)
        old, new = add("target-child-link", "reject")
        family(old / "Bilibili")
        redirect(new / "Bilibili", old.parent / "outside")
        old, new = add("ancestor-link", "reject", "alias/new")
        redirect(old.parent / "alias", old)
        old, new = add("hardlink", expected=0)
        family(old)
        os.link(old / (STEM + ext), old.parent / "outside.link")
    return rows, parts


def python_case(app, base, row):
    app.STATE_FILE = base / "launcher.json"
    state = dict(app.default_state(), DownloadDir=str(base / "old"), AutoUpdate=False)
    old, new = base / "old", base / row["target"]
    if row["action"] == "plan":
        plan = app.plan_download_migration(old, new, selected_media=row.get("selected"))
        write(old / "late.bin", "late")
        return {"families": len(plan.families),
                "pairs": [dict(source=str(f.source), target=str(f.target), bytes=f.size)
                          for family in plan.families for f in family.files]}
    if row["action"] == "reject":
        if row["name"] == "protected-source":
            old = base
        try:
            with patch.object(app, "CONFIG_DIR", new if row["name"] == "protected-dest" else base):
                app.plan_download_migration(old, new)
        except (OSError, ValueError) as exc:
            return {"rejected": bool(str(exc))}
        return {"rejected": False}
    output = io.StringIO()
    with patch("builtins.input", side_effect=[row["answer"], ""]), patch.object(app, "cprint"), contextlib.redirect_stdout(output):
        changed = app.change_download_dir(state, str(new), interactive=row["action"] != "silent")
    return {"changed": changed, "path": state["DownloadDir"], "output": output.getvalue()}


def verify(base, row, parts, before, result):
    if "error" in result:
        raise AssertionError(result["error"])
    name = row["name"]
    old, new = base / "old", base / row["target"]
    changes = name in ("default", "explicit-path", "silent")
    if row["action"] == "reject":
        assert result["rejected"], "accepted unsafe path"
    elif row["action"] != "plan":
        assert result["changed"] is changes, result
        assert Path(result["path"]) == (new if changes else old)
        if name == "preview":
            assert all(STEM + part in result["output"] for part in parts), "missing preview"
            assert "personal.doc" not in result["output"]
    if changes:
        cfg = json.loads((base / "launcher.json").read_text(encoding="utf-8-sig"))
        assert Path(cfg["DownloadDir"]) == new and cfg["AutoUpdate"] is False
        assert new.is_dir() and not any(new.iterdir())
        assert snapshot(old) == before[0], "source changed"
    else:
        assert (base / "launcher.json").read_bytes() == before[2], "config written"
        expected_old = before[0].copy()
        if row["action"] == "plan":
            expected_old["late.bin"] = b"late"
        assert snapshot(old) == expected_old, "source changed"
        assert snapshot(new) == before[1], "destination changed"
    if row["action"] != "plan":
        return
    assert result["families"] == row["expected"], result
    expected = {}
    if row["expected"]:
        folders = {"mixed": ["Bilibili"], "multi": ["nested", "other"]}.get(name, [""])
        suffix = {"video": 1, "link": 1, "sub": 1, "case": 1, "already": 2}.get(name)
        for folder in folders:
            for part in parts:
                src = Path(folder) / (STEM + part)
                dst = Path(folder) / (STEM + (f" (migrated_{suffix})" if suffix else "") + part)
                expected[str(src)] = str(dst)
        if name == "reserve":
            expected = {stem + part: STEM + f" (migrated_{i})" + part
                        for stem, i in [(STEM, 1), (STEM + " (migrated_1)", 2)] for part in parts}
        if name in ("youtube", "shorts", "shortlink"):
            expected = {"YouTube [ExAmple1234]" + p: "YouTube [ExAmple1234]" + p for p in parts}
    actual = {str(Path(f["source"])): str(Path(f["target"])) for f in result["pairs"]}
    assert len(actual) == len(result["pairs"]) and actual == expected, actual
    for f in result["pairs"]:
        assert f["bytes"] == (old / f["source"]).stat().st_size


def run(engine, scope, links):
    with tempfile.TemporaryDirectory(prefix="vd-safety-") as tmp:
        home = Path(tmp).resolve()
        rows, parts = fixtures(home, engine != "python", links)
        if scope == "settings":
            rows = [r for r in rows if r["action"] not in ("plan", "reject")]
        before = {r["name"]: (snapshot(home / r["name"] / "old"), snapshot(home / r["name"] / r["target"]),
                             (home / r["name"] / "launcher.json").read_bytes()) for r in rows}
        if engine == "python":
            linux_rules.isolate(tmp)
            results = {}
            for row in rows:
                try:
                    results[row["name"]] = python_case(linux_rules.app, home / row["name"], row)
                except Exception as e:
                    results[row["name"]] = {"error": repr(e)}
        else:
            write(home / "cases.json", json.dumps(rows))
            subprocess.run([shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                            HERE / "driver.ps1", "-Sandbox", home], check=True, timeout=45, stdin=subprocess.DEVNULL)
            results = json.loads((home / "result.json").read_text(encoding="utf8"))
        failures = 0
        for row in rows:
            try:
                verify(home / row["name"], row, parts, before[row["name"]], results[row["name"]])
            except Exception as exc:
                failures += 1
                print("FAIL", row["name"], str(exc)[:240])
        print(engine, "passed", len(rows) - failures, "failed", failures, "total", len(rows))
        return bool(failures)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["powershell", "pwsh", "python"])
    parser.add_argument("--settings", action="store_true")
    parser.add_argument("--links", action="store_true", help="include synthetic junction/symlink and hardlink cases")
    args = parser.parse_args()
    sys.exit(run(args.engine, "settings" if args.settings else "all", args.links))
