"""One approved member, real exit before/after linking. No deletion or menu wiring."""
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

STATES = dict(complete="committed", collision="committed", occupied="refused", race="refused",
              source="refused", parent="refused", substitute="refused", unsupported="pending",
              corrupt="refused", swapped="refused", damaged="refused", intent_flush="verified",
              receipt_flush="linked", before="pending", after="linked", wrong_intent="refused",
              extra="refused", moved_parent="refused", lost_target="refused")
CRASH = ("before", "after")
SUCCESS = ("complete", "collision", "corrupt", "swapped", "damaged",
           "wrong_intent", "extra", "moved_parent", "lost_target")
MEDIA = staging.MEDIA
RENAMED = staging.STEM + " (migrated_1).mp4"


def python_phase(home, phase, cases):
    staging.linux_rules.isolate(str(home))
    app = staging.linux_rules.app
    if os.name == "nt":
        print("Windows: disposable POSIX permissions adapter, no native linkat coverage", flush=True)
        app._private_migration_store = lambda *_: None
    for case in cases:
        base = home / case
        old, new, logs, vault = [base / name for name in ("old", "new", "logs", "vault")]
        task = ticket = None
        index = 0

        def call(action):
            return app.migration_task(logs, vault, action, ticket=ticket, task=task, index=index)

        def refuse():
            try:
                call("commit")
            except (ValueError, OSError):
                return
            raise AssertionError(case + " unexpected commit")

        if phase == "read":
            task, idx = (base / "task").read_text(encoding="ascii").split()
            index = int(idx)
            with patch.object(app, "plan_download_migration", side_effect=AssertionError("rescan")):
                try:
                    result = call("inspect")
                except ValueError:
                    assert STATES[case] == "refused", case
                else:
                    assert result["status"] == STATES[case], (case, result)
                    if result["status"] in ("linked", "committed"):
                        assert result["path"] == new / (RENAMED if case == "collision" else MEDIA)
            continue
        plan = app.plan_download_migration(old, new)
        index = next(i for i, f in enumerate(plan.families[0].files) if f.source.name == MEDIA)
        ticket = app.confirm_migration_snapshot(app.migration_snapshot(plan), approve=True)
        task = call("begin")
        (base / "task").write_text(f"{task} {index}", encoding="ascii")
        stage = call("stage")
        assert stage.path.is_file()
        saved = ticket
        ticket = None
        refuse()
        ticket = saved
        if case == "occupied":
            (new / MEDIA).write_bytes(b"rival")
        if case == "source":
            src = old / MEDIA
            stamp = src.stat().st_mtime_ns
            src.write_bytes(b"!" + staging.DATA[1:])
            os.utime(src, ns=(stamp, stamp))
        if case == "parent":
            new.rename(base / "original")
            new.mkdir()
            shutil.copyfile(base / "original" / stage.path.name, stage.path)
        if case == "substitute":
            stage.path.rename(base / "original")
            shutil.copyfile(base / "original", stage.path)
        link = app._link_migration_member
        sync = app._sync_migration_journal
        calls = 0

        def inject(*args):
            assert len(list(logs.glob("*.commit"))) == 1
            if case == "before":
                os._exit(71)
            if case == "race":
                (new / MEDIA).write_bytes(b"rival")
            if case == "unsupported":
                raise OSError("unsupported")
            link(*args)
            if case == "after":
                os._exit(72)

        def fault(stream):
            nonlocal calls
            calls += 1
            if (case, calls) in (("intent_flush", 1), ("receipt_flush", 2)):
                raise OSError("flush")
            sync(stream)

        with patch.object(app, "_link_migration_member", inject), patch.object(app, "_sync_migration_journal", fault):
            if case in SUCCESS:
                assert call("commit")["status"] == "committed"
                refuse()
            else:
                refuse()


def run(engine):
    with tempfile.TemporaryDirectory(prefix="vd-link-") as tmp:
        home = Path(tmp).resolve()
        env = dict(os.environ, TEMP=tmp, TMP=tmp, USERPROFILE=tmp, HOME=tmp)
        sources = {}
        for case in STATES:
            base = home / case
            sources[case] = staging.prepare(base, engine != "python")
            for directory in ("logs", "vault"):
                (base / directory).mkdir(mode=0o700)
        (home / "collision" / "new" / MEDIA).write_bytes(b"rival")

        def child(phase, cases, expected=0):
            spec = dict(cases=cases, media=MEDIA, states=STATES, success=SUCCESS, renamed=RENAMED)
            (home / "spec.json").write_text(json.dumps(spec), encoding="ascii")
            if engine == "python":
                cmd = [sys.executable, "-I", "-B", "-X", "utf8", Path(__file__).resolve(), engine, "--phase", phase]
            else:
                cmd = [shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                       HERE / "publish.ps1", "-Sandbox", home, "-Phase", phase]
            result = subprocess.run(cmd, cwd=home, env=env, stdin=subprocess.DEVNULL, timeout=70)
            assert result.returncode == expected, (phase, result.returncode)

        child("write", [c for c in STATES if c not in CRASH])
        child("write", ["before"], 71)
        child("write", ["after"], 72)
        for case in STATES:
            base = home / case
            new, logs = base / "new", base / "logs"
            target = new / (RENAMED if case == "collision" else MEDIA)
            part, = new.glob("*.part")
            assert part.read_bytes() == staging.DATA
            if case == "source":
                sources[case][MEDIA] = b"!" + staging.DATA[1:]
            assert {p.name: p.read_bytes() for p in (base / "old").iterdir()} == sources[case]
            expect_final = case in SUCCESS or case in ("after", "receipt_flush")
            if expect_final:
                assert target.samefile(part) and target.stat().st_nlink == 2
                assert not target.samefile(base / "old" / MEDIA)
            elif case not in ("race", "occupied"):
                assert not target.exists(), case
            if case in ("collision", "race", "occupied"):
                assert (new / MEDIA).read_bytes() == b"rival"
            assert len(list(logs.glob("*.committed"))) == int(case in SUCCESS)
            assert len(list(logs.glob("*.commit"))) == int(expect_final or case in ("race", "before", "unsupported")), case
            if case == "corrupt":
                receipt, = logs.glob("*.committed")
                receipt.write_bytes(receipt.read_bytes()[:-1])
            if case == "wrong_intent":
                # Authenticated with the right key, but belongs to a different step.
                pending, = logs.glob("*.commit")
                signed_stage, = logs.glob("*.stage")
                pending.write_bytes(signed_stage.read_bytes())
            if case == "extra":
                os.link(part, base / "extra-link")
            if case == "moved_parent":
                # Preserve both original file IDs and link count. Only the directory ID changes.
                moved = new.rename(base / "parent")
                new.mkdir()
                (moved / part.name).rename(part)
                (moved / target.name).rename(target)
                assert part.samefile(target) and target.stat().st_nlink == 2
            if case in ("swapped", "lost_target"):
                target.rename(base / "saved")
                if case == "swapped":
                    shutil.copyfile(base / "saved", target)
            if case == "damaged":
                target.write_bytes(b"!" + staging.DATA[1:])
        before = {case: snapshot(home / case) for case in STATES}
        child("read", list(STATES))
        assert before == {case: snapshot(home / case) for case in STATES}
        print(engine, "publish passed", len(STATES), "including both real exits")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    parser.add_argument("--phase", choices=["write", "read"])
    args = parser.parse_args()
    if args.phase:
        base = Path.cwd().resolve()
        assert base.name.startswith("vd-link-") and base == Path(os.environ["TEMP"]).resolve()
        python_phase(base, args.phase, json.loads((base / "spec.json").read_text())["cases"])
    else:
        run(args.engine)
