"""F4 restart boundary. The reader gets paths and task IDs, never tickets or keys from the writer."""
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
import staging
from check import snapshot

CASES = ("verified", "family", "bad-key", "bad-intent", "substitute", "sibling", "moved-log", "crash")


def python_phase(home, phase):
    staging.linux_rules.isolate(str(home))
    app = staging.linux_rules.app
    if os.name == "nt":
        # This adapter cannot check POSIX uid/mode. The production guard must refuse it.
        try:
            app._private_migration_store((home / "verified" / "vault").stat(), True)
        except PermissionError:
            pass
        else:
            raise AssertionError("unavailable POSIX privacy checks must fail closed")
        app._private_migration_store = lambda *_: None
        print("TEST ONLY: POSIX owner/mode guard stubbed for disposable Windows fixtures", flush=True)
    for case in CASES:
        base = home / case
        old, new, logs, vault = [base / name for name in ("old", "new", "logs", "vault")]
        task = None

        def call(action, index=0, ticket=None):
            return app.migration_task(logs, vault, action, task=task, ticket=ticket, group=0, index=index)

        def refused(action, **kwargs):
            try:
                call(action, **kwargs)
            except (OSError, ValueError, TypeError) as exc:
                if action == "inspect":
                    assert "人工核对" in str(exc)
                return
            raise AssertionError(f"{case}: unexpected success {action}")

        if phase == "write":
            plan = app.plan_download_migration(old, new)
            snap = app.migration_snapshot(plan)
            ticket = app.confirm_migration_snapshot(snap, approve=True)
            refused("begin", ticket=snap)
            task = call("begin", ticket=ticket)
            (base / "id").write_text(task, encoding="ascii")
            refused("stage")
            if case == "crash":
                def stop(stream):
                    stream.flush()
                    os.fsync(stream.fileno())
                    os._exit(73)
                with patch.object(app, "_sync_migration_stage", stop):
                    call("stage", ticket=ticket)
                raise AssertionError("missed crash")
            call("stage", ticket=ticket)
            if case == "family":
                call("stage", 1, ticket)
            continue

        task = (base / "id").read_text(encoding="ascii")
        if phase == "retry":
            if case == "crash":
                ticket = app.confirm_migration_snapshot(app.migration_snapshot(app.plan_download_migration(old, new)),
                                                        approve=True)
                refused("stage", ticket=ticket)
                prior = task
                task = None
                task = call("begin", ticket=ticket)
                assert prior != task
                call("stage", ticket=ticket)
                assert call("inspect")["status"] == "verified"
            continue
        if os.name == "posix" and case == "verified":
            for entry, unsafe, private in ((vault, 0o755, 0o700), (next(vault.iterdir()), 0o644, 0o600)):
                entry.chmod(unsafe)
                try:
                    refused("inspect")
                finally:
                    entry.chmod(private)
        with patch.object(app, "plan_download_migration", side_effect=AssertionError("reader rescanned source")):
            if case in ("verified", "family"):
                assert call("inspect")["status"] == "verified"
                if case == "family":
                    assert call("inspect", 1)["status"] == "verified"
                    refused("inspect", index=2)
            elif case == "crash":
                result = call("inspect")
                assert result["status"] == "manual" and "人工" in result["message"]
                assert result["path"] == next(new.iterdir())
            else:
                refused("inspect")


def run(engine):
    with tempfile.TemporaryDirectory(prefix="vd-recover-") as temp:
        home = Path(temp).resolve()
        env = dict(os.environ, TEMP=temp, TMP=temp, USERPROFILE=temp, HOME=temp)
        for case in CASES:
            base = home / case
            staging.prepare(base, engine != "python")
            for name in ("logs", "vault"):
                (base / name).mkdir(mode=0o700)
        (home / "cases.json").write_text(json.dumps(CASES), encoding="ascii")

        def child(phase, expected):
            if engine == "python":
                cmd = [sys.executable, "-I", "-B", "-X", "utf8", Path(__file__).resolve(), engine, "--phase", phase]
            else:
                cmd = [shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                       HERE / "recovery.ps1", "-Sandbox", home, "-Phase", phase]
            result = subprocess.run(cmd, env=env, cwd=home, stdin=subprocess.DEVNULL, timeout=50)
            assert result.returncode == expected, (phase, result.returncode)

        child("write", 73)
        for case in CASES:
            base = home / case
            new, logs = base / "new", base / "logs"
            assert len(list(new.iterdir())) == (2 if case == "family" else 1)
            assert len(list((base / "vault").iterdir())) == 1
            for p in new.iterdir():
                assert any(p.name.encode() in f.read_bytes() for f in logs.glob("*.intent"))
            if case == "bad-key":
                key = next((base / "vault").iterdir())
                data = key.read_bytes()
                key.write_bytes(bytes([data[0] ^ 1]) + data[1:])
            if case == "bad-intent":
                intent = next(logs.glob("*.intent"))
                intent.write_bytes(intent.read_bytes()[:-1])
            if case == "substitute":
                part = next(new.iterdir())
                part.rename(base / "saved")
                shutil.copyfile(base / "saved", part)
            if case == "sibling":
                (base / "old" / staging.MEDIA).write_bytes(b"modified")
            if case == "moved-log":
                logs.rename(base / "saved-log")
                shutil.copytree(base / "saved-log", logs)
            if case == "crash":
                assert not list(logs.glob("*.stage"))
        before = {c: snapshot(home / c) for c in CASES}
        child("read", 0)
        assert {c: snapshot(home / c) for c in CASES} == before, "inspection wrote data"
        crash = home / "crash"
        part = next((crash / "new").iterdir())
        part.rename(crash / "preserved")
        part.write_bytes(b"foreign file at the planned path")
        child("read", 0)
        child("retry", 0)
        assert part.read_bytes() == b"foreign file at the planned path"
        assert len(list((crash / "new").iterdir())) == 2
        assert all((crash / p).read_bytes() == v for p, v in before["crash"].items()
                   if p.startswith("old/") and v is not None)
        print(engine, "restart passed", len(CASES), "including interrupted copy, rival and fresh retry")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    parser.add_argument("--phase", choices=["write", "read", "retry"])
    args = parser.parse_args()
    if args.phase:
        home = Path.cwd().resolve()
        assert home.name.startswith("vd-recover-") and home == Path(os.environ["TEMP"]).resolve()
        python_phase(home, args.phase)
    else:
        run(args.engine)
