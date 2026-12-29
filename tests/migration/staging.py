"""S4a: exercise the staging boundary with disposable source and destination trees."""
import argparse
import hashlib
import json
import os
import re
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

CASES = ("natural", "copy", "cancel", "unconfirmed", "outside", "replace-source", "changed-sibling",
         "replace-parent", "occupied", "stage-race", "late-final", "corrupt", "flush-error")
STEM = "合成 [ExAmple1234]"
MEDIA = STEM + ".mp4"
SUB = STEM + ".en.srt"
STAGE = ".vd-" + "a" * 32 + ".part"
DATA = bytes(range(256)) * 4097 + b"tail"
RIVAL = b"other"
URL = "https://youtu.be/ExAmple1234"


def prepare(base, windows):
    old, new = base / "old", base / "new"
    old.mkdir(parents=True)
    new.mkdir()
    (old / MEDIA).write_bytes(DATA)
    (old / SUB).write_bytes(b"sub")
    if windows:
        (old / (STEM + ".url")).write_bytes(("[InternetShortcut]\r\nURL=" + URL + "\r\n").encode())
    else:
        (old / (STEM + ".desktop")).write_bytes((
            "[Desktop Entry]\nEncoding=UTF-8\nType=Link\nName=" + STEM + "\nURL=" + URL + "\nIcon=text-html\n"
        ).encode())
    return {p.name: p.read_bytes() for p in old.iterdir()}


def python_case(app, base):
    case = base.name
    old, new = base / "old", base / "new"
    media = old / MEDIA
    plan = app.plan_download_migration(old, new)
    i = next(i for i, f in enumerate(plan.families[0].files) if f.source.name == MEDIA)
    snap = app.migration_snapshot(plan)
    assert app.confirm_migration_snapshot(snap) is None
    ticket = app.confirm_migration_snapshot(snap, approve=case != "cancel")
    if case == "natural":
        result = app.stage_migration_file(ticket, 0, i)
        assert result.inode and (result.device, result.inode) == (result.path.stat().st_dev, result.path.stat().st_ino)
        return {"status": "ok", "path": str(result.path), "sha256": result.sha256, "size": result.size}
    if case == "cancel":
        return {"status": "cancel" if ticket is None else "unexpected"}
    if case == "unconfirmed":
        ticket = snap
    if case == "outside":
        i = -1
    if case == "copy":
        (old / "late.txt").write_bytes(b"late")
    if case == "replace-source":
        stamp = media.stat().st_mtime_ns
        media.rename(old / "saved")
        media.write_bytes(DATA)
        os.utime(media, ns=(stamp, stamp))
        assert media.stat().st_mtime_ns == stamp
    if case == "changed-sibling":
        (old / SUB).write_bytes(b"changed")
    if case == "replace-parent":
        new.rename(base / "saved-dir")
        new.mkdir()
    if case == "occupied":
        (new / SUB).write_bytes(RIVAL)
    sync = app._sync_migration_stage

    def stage_name():
        if case == "stage-race":
            (new / STAGE).write_bytes(RIVAL)
        return STAGE

    def inject(handle):
        if case == "late-final":
            (new / MEDIA).write_bytes(RIVAL)
        if case == "corrupt":
            handle.seek(0)
            handle.write(b"!")
        if case == "flush-error":
            raise OSError("simulated fsync")
        sync(handle)

    with patch.object(app, "_migration_stage_name", stage_name), patch.object(app, "_sync_migration_stage", inject):
        try:
            result = app.stage_migration_file(ticket, 0, i)
        except (OSError, ValueError, TypeError, IndexError) as exc:
            return {"status": "refused", "reason": str(exc)}
        return {"status": "ok", "path": str(result.path), "sha256": result.sha256, "size": result.size}


def verify(base, before, result):
    case = base.name
    old, new = base / "old", base / "new"
    if case == "copy":
        before["late.txt"] = b"late"
    if case == "replace-source":
        before["saved"] = DATA
    if case == "changed-sibling":
        before[SUB] = b"changed"
    assert {p.name: p.read_bytes() for p in old.iterdir()} == before, "source changed"
    expected = {}
    if case == "natural":
        leaf = Path(result["path"]).name
        assert re.fullmatch(r"\.vd-[0-9a-f]{32}\.part", leaf)
        expected[leaf] = DATA
    if case == "occupied":
        expected[SUB] = RIVAL
    if case == "stage-race":
        expected[STAGE] = RIVAL
    if case == "late-final":
        expected[MEDIA] = RIVAL
    if case in ("copy", "late-final", "corrupt", "flush-error"):
        expected[STAGE] = (b"!" + DATA[1:]) if case == "corrupt" else DATA
    if case == "replace-parent":
        assert not list((base / "saved-dir").iterdir())
    assert {p.name: p.read_bytes() for p in new.iterdir()} == expected, "unexpected destination"
    if case in ("copy", "natural"):
        assert result["status"] == "ok" and Path(result["path"]) == new / next(iter(expected)), result
        assert result["sha256"].lower() == hashlib.sha256(DATA).hexdigest() and result["size"] == len(DATA)
    elif case == "cancel":
        assert result["status"] == "cancel", result
    else:
        assert result["status"] == "refused" and result["reason"], result
        reason = {"flush-error": "simulated fsync", "corrupt": "暂存文件校验失败", "occupied": "目标已被占用",
                  "late-final": "目标已被占用", "replace-parent": "目录已变化", "replace-source": "源文件已变化",
                  "unconfirmed": "没有确认此文件", "outside": "没有确认此文件"}.get(case)
        if reason:
            assert reason in result["reason"], result


def run(engine):
    with tempfile.TemporaryDirectory(prefix="vd-s4a-") as tmp:
        home = Path(tmp).resolve()
        before = {name: prepare(home / name, engine != "python") for name in CASES}
        if engine == "python":
            linux_rules.isolate(tmp)
            results = {c: python_case(linux_rules.app, home / c) for c in CASES}
        else:
            (home / "cases.json").write_text(json.dumps(dict(cases=CASES, media=MEDIA, sub=SUB, stage=STAGE)))
            env = dict(os.environ, TEMP=tmp, TMP=tmp, USERPROFILE=tmp, HOME=tmp)
            subprocess.run([shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                            HERE / "staging.ps1", "-Sandbox", home], check=True, stdin=subprocess.DEVNULL,
                           env=env, timeout=45)
            results = json.loads((home / "result.json").read_text(encoding="utf8"))
        failures = 0
        for name in CASES:
            try:
                verify(home / name, before[name], results[name])
            except Exception as exc:
                failures += 1
                print("FAIL", name, str(exc)[:300], str(results.get(name))[:200])
        print(engine, "passed", len(CASES) - failures, "failed", failures, "total", len(CASES))
        return bool(failures)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["powershell", "pwsh", "python"])
    sys.exit(run(parser.parse_args().engine))
