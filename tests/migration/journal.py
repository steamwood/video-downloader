"""S4b-1. A journal is never authority to remove a file. Run with -I -B."""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import staging as fixture

TASK = "a" * 32
CASES = ("read", "unconfirmed", "invalid-id", "wrong-key", "wrong-plan", "truncated", "forged",
         "other-file", "other-task", "unknown", "replaced", "damaged", "begin-flush", "stage-flush",
         "publish-race", "repeat", "interrupted", "occupied", "intent-flush", "stage-rival", "intent-corrupt", "sibling")


def python_case(app, base, writer=False):
    case = base.name
    logs = base / "logs"
    plan = app.plan_download_migration(base / "old", base / "new")
    idx = next(i for i, f in enumerate(plan.families[0].files) if f.source.name == fixture.MEDIA)
    snap = app.migration_snapshot(plan)
    ticket = app.confirm_migration_snapshot(snap, approve=True)
    task, key = TASK, os.urandom(32)
    if case == "interrupted":
        key = bytes(range(1, 33))  # Synthetic task key shared by independent fixture processes.
    record = logs / f"{task}.0.{idx}.stage"
    calls = 0
    sync = app._sync_migration_journal

    def inject(stream):
        nonlocal calls
        calls += 1
        if calls == 2 and case == "intent-flush":
            raise OSError("simulated intent flush")
        if (calls == 1 and case == "begin-flush") or (calls == 3 and case == "stage-flush"):
            raise OSError("simulated journal flush")
        sync(stream)
        if writer and calls == 3:
            os._exit(73)  # Receipt flushed, not yet renamed. No exception unwinding.
        if calls == 1 and case == "publish-race":
            (logs / (TASK + ".begin")).write_bytes(b"rival")

    def invoke(action):
        return app.migration_journal(logs, task, key, ticket, action, 0, idx)

    def refused(action):
        try:
            invoke(action)
        except (ValueError, OSError, TypeError) as exc:
            return str(exc)
        raise AssertionError("unexpected success: " + action)

    with patch.object(app, "_sync_migration_journal", inject):
        if case == "interrupted" and not writer:
            refused("check")
            return refused("stage")
        if case == "unconfirmed":
            ticket = snap
        if case == "invalid-id":
            task = "../bad"
        if case in ("unconfirmed", "invalid-id", "begin-flush", "publish-race"):
            return refused("begin")
        invoke("begin")
        if case == "unknown":
            (base / "new" / fixture.STAGE).write_bytes(fixture.DATA)
            return refused("check")
        if case == "intent-flush":
            return refused("stage")
        if case == "stage-rival":
            (base / "new" / fixture.STAGE).write_bytes(b"rival")
            with patch.object(app, "_migration_stage_name", return_value=fixture.STAGE):
                refused("stage")
            refused("check")
            return refused("stage")
        if case == "stage-flush":
            reason = refused("stage")
            refused("check")
            refused("stage")
            return reason
        receipt = invoke("stage")
        assert invoke("check") == receipt
        if case == "read":
            return "verified"
        if case == "repeat":
            reason = refused("stage")
            assert invoke("check") == receipt
            return reason
        if case == "sibling":
            (base / "old" / fixture.SUB).write_bytes(b"changed")
        if case == "intent-corrupt":
            intent = record.with_suffix(".intent")
            intent.write_bytes(intent.read_bytes().replace(receipt.path.name.encode(), fixture.STAGE.encode()))
        if case == "wrong-key":
            key = os.urandom(32)
        if case == "wrong-plan":
            other = snap._replace(plan=plan._replace(skipped=plan.skipped + 1))
            ticket = app.confirm_migration_snapshot(other, approve=True)
        if case == "truncated":
            record.write_bytes(record.read_bytes()[:-1])
        if case == "forged":
            data = record.read_bytes()
            assert receipt.path.name.encode() in data
            record.write_bytes(data.replace(receipt.path.name.encode(), fixture.STAGE.encode()))
            (base / "new" / fixture.STAGE).write_bytes(fixture.DATA)
        if case == "other-file":
            idx = 0
            for suffix in ("stage", "intent"):
                shutil.copyfile(record.with_suffix("." + suffix), logs / f"{task}.0.0.{suffix}")
        if case == "other-task":
            task = "b" * 32
            for p in list(logs.iterdir()):
                shutil.copyfile(p, logs / p.name.replace(TASK, task))
        if case == "replaced":
            receipt.path.rename(base / "saved")
            receipt.path.write_bytes(fixture.DATA)
        if case == "damaged":
            receipt.path.write_bytes(b"!" + fixture.DATA[1:])
        if case == "occupied":
            (base / "new" / fixture.MEDIA).write_bytes(b"rival")
        return refused("check")


def verify(base, before, outcome):
    case = base.name
    assert outcome and (outcome == "verified") == (case == "read"), outcome
    if case == "sibling":
        before[fixture.SUB] = b"changed"
    assert {p.name: p.read_bytes() for p in (base / "old").iterdir()} == before
    entries = list((base / "new").iterdir())
    logs = list((base / "logs").iterdir())
    if case == "occupied":
        rival = base / "new" / fixture.MEDIA
        assert rival.read_bytes() == b"rival" and "目标已被占用" in outcome
        entries.remove(rival)
    if case in ("unconfirmed", "invalid-id", "begin-flush", "publish-race"):
        assert not entries
        if case in ("unconfirmed", "invalid-id"):
            assert not logs
        if case == "begin-flush":
            assert not any(p.suffix == ".begin" for p in logs) and "simulated journal flush" in outcome
        if case == "publish-race":
            assert (base / "logs" / (TASK + ".begin")).read_bytes() == b"rival"
        return
    if case == "intent-flush":
        assert "simulated intent flush" in outcome and not entries
        assert not any(p.suffix in (".intent", ".stage") for p in logs)
        return
    if case in ("interrupted", "stage-flush", "stage-rival", "read"):
        assert len(entries) == 1
        intent = next(p for p in logs if p.suffix == ".intent")
        assert entries[0].name.encode() in intent.read_bytes(), "stage leaf missing from authenticated intent"
    if case == "stage-rival":
        assert entries[0].read_bytes() == b"rival" and not any(p.suffix == ".stage" for p in logs)
        assert "未完成的意图" in outcome
        return
    assert len(entries) == (2 if case == "forged" else 1)
    for path in entries:
        assert path.suffix == ".part"
        assert path.read_bytes() == (b"!" + fixture.DATA[1:] if case == "damaged" else fixture.DATA)
    if case == "replaced":
        assert (base / "saved").read_bytes() == fixture.DATA
    if case == "interrupted":
        assert "未完成的意图" in outcome
        assert sorted(p.suffix for p in logs) == [".begin", ".intent", ".tmp"]
    elif case == "stage-flush":
        assert "simulated journal flush" in outcome and not any(p.suffix == ".stage" for p in logs)
        assert any(p.suffix == ".intent" for p in logs)
    elif case == "unknown":
        assert entries[0].name == fixture.STAGE and len(logs) == 1
    else:
        assert {p.suffix for p in logs} == {".begin", ".intent", ".stage"}


def run(engine):
    with tempfile.TemporaryDirectory(prefix="vd-j-") as tmp:
        home = Path(tmp).resolve()
        before = {}
        for case in CASES:
            base = home / case
            before[case] = fixture.prepare(base, engine != "python")
            (base / "logs").mkdir()
        env = dict(os.environ, TEMP=tmp, TMP=tmp, USERPROFILE=tmp, HOME=tmp)
        if engine == "python":
            command = [sys.executable, "-I", "-B", "-X", "utf8", Path(__file__).resolve(), engine, "--child"]
        else:
            command = [shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                       HERE / "journal.ps1", "-Sandbox", home]
            (home / "cases.json").write_text(json.dumps(dict(cases=["interrupted"], media=fixture.MEDIA, writer=True)))
        dead = subprocess.run(command, cwd=home, stdin=subprocess.DEVNULL, env=env, timeout=35)
        assert dead.returncode == 73, dead.returncode
        if engine == "python":
            fixture.linux_rules.isolate(tmp)
            results = {c: python_case(fixture.linux_rules.app, home / c) for c in CASES}
        else:
            (home / "cases.json").write_text(json.dumps(dict(cases=CASES, media=fixture.MEDIA, stage=fixture.STAGE)))
            subprocess.run(command, check=True, stdin=subprocess.DEVNULL, env=env, timeout=55)
            results = json.loads((home / "result.json").read_text(encoding="utf8"))
        for case in CASES:
            verify(home / case, before[case], results[case])
        print(engine, "journal passed", len(CASES), "failed 0")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    parser.add_argument("--child", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.child:
        home = Path.cwd().resolve()
        assert home.name.startswith("vd-j-") and home == Path(os.environ["TEMP"]).resolve()
        fixture.linux_rules.isolate(str(home))
        python_case(fixture.linux_rules.app, home / "interrupted", writer=True)
        raise RuntimeError("missed exit point")
    run(args.engine)
