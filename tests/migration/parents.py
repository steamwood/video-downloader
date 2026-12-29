"""F3: missing roots and shared platform paths, including races before and after approval."""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import staging
import check

CASES = ("missing", "empty", "cancel", "replaced", "occupied", "source-change", "late", "after")


def fixture(base, windows):
    old, new = base / "old", base / "parent" / "new"
    staging.prepare(base, windows)
    (base / "new").rename(base / "parent")
    if base.name not in ("missing", "replaced", "cancel"):
        new.mkdir()
    items = list(old.iterdir())
    for name in ("one", "two"):
        folder = old / "Bilibili" / name
        folder.mkdir(parents=True)
        for item in items:
            shutil.copyfile(item, folder / item.name)
    return check.snapshot(old)


def python_case(app, base):
    old, new = base / "old", base / "parent" / "new"
    case = base.name
    snap = app.migration_snapshot(app.plan_download_migration(old, new))
    assert len(snap.parents) == 3 and not (new / "Bilibili").exists()
    assert new.exists() == (case not in ("missing", "replaced", "cancel"))
    ticket = app.confirm_migration_snapshot(snap, approve=case != "cancel")
    if case == "cancel":
        assert ticket is None
        ticket = snap
    if case == "replaced":
        new.parent.rename(base / "saved")
        new.parent.mkdir()
    if case == "occupied":
        (new / "Bilibili").mkdir()
    if case == "source-change":
        (old / staging.SUB).write_bytes(b"changed")
    if case == "late":
        (old / "late").mkdir()
    try:
        ready = app.prepare_migration_directories(ticket)
    except (OSError, ValueError, TypeError):
        return "refused"
    assert ready.snapshot.plan == snap.plan
    i = next(i for i, f in enumerate(snap.plan.families) if f.files[0].source.parent.name == "one")
    if case == "after":
        (new / "Bilibili" / "one").rename(base / "saved")
        (new / "Bilibili" / "one").mkdir()
        try:
            app.stage_migration_file(ready, i, 0)
        except (OSError, ValueError):
            return "changed"
        raise AssertionError("staged into a substituted directory")
    receipt = app.stage_migration_file(ready, i, 0)
    assert receipt.path.parent == new / "Bilibili" / "one"
    return "ok"


def verify(base, before, result):
    old, new = base / "old", base / "parent" / "new"
    case = base.name
    if case == "source-change":
        before[staging.SUB] = b"changed"
    if case == "late":
        before["late"] = None
    assert check.snapshot(old) == before, case
    if case in ("cancel", "replaced", "occupied", "source-change"):
        assert result == "refused", case
        expected = {"occupied": {"Bilibili": None}, "source-change": {}}.get(case)
        assert check.snapshot(new) == expected, case
    else:
        files = check.snapshot(new)
        assert {k for k, value in files.items() if value is None} == {"Bilibili", "Bilibili/one", "Bilibili/two"}
        parts = [k for k, value in files.items() if value is not None]
        if case == "after":
            assert result == "changed" and parts == []
        else:
            assert result == "ok" and len(parts) == 1 and parts[0].startswith("Bilibili/one/.vd-")
    if case in ("after", "replaced"):
        assert check.snapshot(base / "saved") == {}


def run(engine):
    with tempfile.TemporaryDirectory(prefix="vd-dir-") as tmp:
        home = Path(tmp).resolve()
        before = {c: fixture(home / c, engine != "python") for c in CASES}
        if engine == "python":
            check.linux_rules.isolate(tmp)
            results = {c: python_case(check.linux_rules.app, home / c) for c in CASES}
        else:
            (home / "cases.json").write_text(json.dumps(dict(cases=CASES, sub=staging.SUB)))
            env = dict(os.environ, TEMP=tmp, TMP=tmp, USERPROFILE=tmp, HOME=tmp)
            subprocess.run([shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                            HERE / "parents.ps1", "-Sandbox", home], check=True, stdin=subprocess.DEVNULL,
                           env=env, timeout=45)
            results = json.loads((home / "result.json").read_text(encoding="utf8"))
        for name in CASES:
            verify(home / name, before[name], results[name])
        print(engine, "parents passed", len(CASES), "failed 0")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    run(parser.parse_args().engine)
