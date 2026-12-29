"""Family multi-member publication, partial-failure recovery, Linux .desktop Name sync, and verified cleanup."""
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

STEM = "整组测试 [BV1khCRzQE3E]"
URL = "https://www.bilibili.com/video/BV1khCRzQE3E/"
MEDIA = STEM + ".mp4"
SUB = STEM + ".zh-Hans.srt"
DANMAKU = STEM + ".danmaku.xml"

CASES = (
    "complete",
    "collision_desktop",
    "partial_before",
    "partial_after",
    "partial_race",
    "partial_unsupported",
    "cleanup_refused_uncommitted",
    "cleanup_refused_damaged_target",
    "cleanup_part_blocked",
    "cleanup_source_blocked",
    "cleanup_crash",
    "tampered_sibling",
    "forged_family",
)
CRASH_CODES = {"partial_before": 74, "partial_after": 75, "cleanup_crash": 76}


def prepare_case(base: Path, windows: bool, case: str):
    old, new, logs, vault = [base / n for n in ("old", "new", "logs", "vault")]
    sub_old = old / "Bilibili" / "合集"
    sub_old.mkdir(parents=True)
    for d in (logs, vault):
        d.mkdir(mode=0o700)
    # Only pre-create new/Bilibili/合集 for non-'complete' cases so 'complete' also proves missing-subdir prepare!
    if case != "complete":
        (new / "Bilibili" / "合集").mkdir(parents=True)
    (sub_old / MEDIA).write_bytes(staging.DATA[:8192])
    (sub_old / SUB).write_bytes(b"1\n00:00:01,000 --> 00:00:02,000\nhello\n")
    (sub_old / DANMAKU).write_bytes(b"<i><d p=\"0\">hi</d></i>")
    ext = ".url" if windows else ".desktop"
    if windows:
        (sub_old / (STEM + ext)).write_bytes(f"[InternetShortcut]\r\nURL={URL}\r\n".encode("utf-8"))
    else:
        (sub_old / (STEM + ext)).write_bytes((
            "[Desktop Entry]\nEncoding=UTF-8\nType=Link\n"
            f"Name={STEM}\nURL={URL}\nIcon=text-html\n"
        ).encode("utf-8"))
    # Unrelated personal file must NEVER be touched in any case
    (old / "personal.doc").write_bytes(b"keep-personal")
    if case == "collision_desktop":
        (new / "Bilibili" / "合集" / MEDIA).write_bytes(b"rival-existing")
    return snapshot(old)


def python_phase(home: Path, phase: str, cases):
    staging.linux_rules.isolate(str(home))
    app = staging.linux_rules.app
    if os.name == "nt":
        app._private_migration_store = lambda *_: None
    for case in cases:
        base = home / case
        old, new, logs, vault = [base / n for n in ("old", "new", "logs", "vault")]
        sub_old = old / "Bilibili" / "合集"
        sub_new = new / "Bilibili" / "合集"

        def task_call(action, task=None, ticket=None, group=0, index=0):
            return app.migration_task(logs, vault, action, task=task, ticket=ticket, group=group, index=index)

        if phase == "read":
            task = (base / "task").read_text(encoding="ascii").strip()
            with patch.object(app, "plan_download_migration", side_effect=AssertionError("rescan")):
                if case in ("tampered_sibling", "forged_family", "cleanup_refused_damaged_target", "partial_race"):
                    try:
                        task_call("inspect-family", task=task, group=0)
                    except (ValueError, OSError):
                        continue
                    raise AssertionError(f"{case}: inspect-family should fail closed")
                res = task_call("inspect-family", task=task, group=0)
                if case in ("complete", "collision_desktop", "cleanup_source_blocked"):
                    assert res["status"] == "copied_sources_retained", (case, res)
                    assert not res["retained_parts"] and len(res["retained_sources"]) == 4, (case, res)
                elif case in ("partial_before", "partial_after", "partial_unsupported"):
                    assert res["status"] == "partial", (case, res)
                    sts = [m["status"] for m in res["members"]]
                    assert sts[0] == "committed", (case, sts)
                    if case == "partial_before":
                        assert sts[1] == "pending", sts
                    elif case == "partial_after":
                        assert sts[1] == "linked", sts
                    elif case == "partial_unsupported":
                        assert sts[1] == "pending", sts
                elif case == "cleanup_refused_uncommitted":
                    assert res["status"] == "staged", (case, res)
                elif case in ("cleanup_part_blocked", "cleanup_crash"):
                    assert res["status"] == "cleanup_incomplete", (case, res)
                    assert len(res["retained_parts"]) >= 1 and len(res["retained_sources"]) == 4, (case, res)
                else:
                    raise AssertionError(f"unhandled case {case}")
            continue

        # phase == "write"
        plan = app.plan_download_migration(old, new)
        assert len(plan.families) == 1 and len(plan.families[0].files) == 4, (case, plan)
        snap = app.migration_snapshot(plan)
        approved = app.confirm_migration_snapshot(snap, approve=True)
        ready = app.prepare_migration_directories(approved) if case == "complete" else approved
        task = task_call("begin", ticket=ready)
        (base / "task").write_text(task, encoding="ascii")

        if case == "cleanup_refused_uncommitted":
            for i in range(4):
                task_call("stage", task=task, ticket=ready, group=0, index=i)
            try:
                task_call("cleanup-family", task=task, ticket=ready, group=0)
            except ValueError:
                continue
            raise AssertionError("cleanup-family must refuse before full-family commit")

        orig_link = app._link_migration_member
        orig_unlink = app._unlink_migration_verified
        link_calls = [0]
        unlink_calls = [0]

        def wrapped_link(dst, fd, leaf, target, verified):
            link_calls[0] += 1
            if link_calls[0] == 2:
                if case == "partial_before":
                    os._exit(74)
                if case == "partial_race":
                    (dst / target).write_bytes(b"rival-race")
                if case == "partial_unsupported":
                    raise OSError("unsupported linkat")
            orig_link(dst, fd, leaf, target, verified)
            if link_calls[0] == 2 and case == "partial_after":
                os._exit(75)

        def wrapped_unlink(*args, **kwargs):
            unlink_calls[0] += 1
            if case == "cleanup_part_blocked" and unlink_calls[0] == 2:
                raise OSError("simulated part unlink blocked")
            if case == "cleanup_source_blocked":
                # Linux copy-keep mode must NEVER attempt to unlink any user source path (only .part aliases)!
                target_dir = args[0] if args else None
                if target_dir is not None and Path(target_dir).resolve() == sub_old.resolve():
                    raise AssertionError("Linux copy-keep mode must never unlink source files!")
            if case == "cleanup_crash" and unlink_calls[0] == 2:
                os._exit(76)
            return orig_unlink(*args, **kwargs)

        with patch.object(app, "_link_migration_member", wrapped_link), \
                patch.object(app, "_unlink_migration_verified", wrapped_unlink):
            if case in ("partial_before", "partial_after", "partial_race", "partial_unsupported"):
                try:
                    task_call("commit-family", task=task, ticket=ready, group=0)
                except (OSError, ValueError):
                    pass
                else:
                    raise AssertionError(f"{case}: commit-family should have failed")
                # Cleanup MUST be refused on any partial family!
                try:
                    task_call("cleanup-family", task=task, ticket=ready, group=0)
                except ValueError:
                    continue
                raise AssertionError(f"{case}: cleanup-family must refuse partial family")

            if case == "forged_family":
                for i in range(4):
                    task_call("stage", task=task, ticket=ready, group=0, index=i)
                task_call("commit", task=task, ticket=ready, group=0, index=0)
                # Copy a real signed record into .family slot
                signed = (logs / f"{task}.0.0.committed").read_bytes()
                (logs / f"{task}.0.family").write_bytes(signed)
                try:
                    task_call("cleanup-family", task=task, ticket=ready, group=0)
                except (ValueError, OSError):
                    continue
                raise AssertionError("forged .family must be refused by cleanup-family")

            res = task_call("commit-family", task=task, ticket=ready, group=0)
            assert res["status"] == "committed", (case, res)

            if case == "tampered_sibling":
                t0 = sub_new / plan.families[0].files[0].target.name
                os.link(t0, base / "extra-3rd-link")
                continue

            if case == "cleanup_refused_damaged_target":
                t0 = sub_new / plan.families[0].files[0].target.name
                raw = bytearray(t0.read_bytes())
                raw[0] ^= 0xFF
                t0.write_bytes(bytes(raw))
                try:
                    task_call("cleanup-family", task=task, ticket=ready, group=0)
                except ValueError:
                    continue
                raise AssertionError("damaged target must block cleanup-family")

            cln = task_call("cleanup-family", task=task, ticket=ready, group=0)
            if case in ("complete", "collision_desktop", "cleanup_source_blocked"):
                assert cln["status"] == "copied_sources_retained", (case, cln)
                assert len(cln["retained_sources"]) == 4 and not cln["retained_parts"], (case, cln)
            elif case == "cleanup_part_blocked":
                assert cln["status"] == "cleanup_incomplete", (case, cln)

        # Collision desktop 2nd-round re-migration check!
        if case == "collision_desktop":
            renamed_desktop = sub_new / (STEM + " (migrated_1).desktop")
            txt = renamed_desktop.read_text(encoding="utf-8")
            assert f"Name={STEM} (migrated_1)" in txt, txt
            assert f"URL={URL}" in txt, txt
            # Verify 2nd-round migration cleanly recognizes the renamed family!
            round2 = app.plan_download_migration(new, base / "round2_new")
            # rival-existing has no .desktop so it is skipped; our renamed 4-member family MUST be recognized!
            assert len(round2.families) == 1 and len(round2.families[0].files) == 4, round2


def run(engine: str):
    with tempfile.TemporaryDirectory(prefix="vd-fam-") as tmp:
        home = Path(tmp).resolve()
        env = dict(os.environ, TEMP=tmp, TMP=tmp, USERPROFILE=tmp, HOME=tmp)
        before_old = {}
        for case in CASES:
            before_old[case] = prepare_case(home / case, engine != "python", case)

        def invoke_child(phase: str, case_list, expected_rc: int = 0):
            spec = dict(cases=case_list, stem=STEM, url=URL, media=MEDIA)
            (home / "spec.json").write_text(json.dumps(spec, ensure_ascii=False), encoding="utf-8")
            if engine == "python":
                cmd = [sys.executable, "-I", "-B", "-X", "utf8", str(Path(__file__).resolve()), engine, "--phase", phase]
            else:
                cmd = [shutil.which(engine), "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                       str(HERE / "family.ps1"), "-Sandbox", str(home), "-Phase", phase]
            r = subprocess.run(cmd, cwd=home, env=env, stdin=subprocess.DEVNULL, timeout=120)
            assert r.returncode == expected_rc, (engine, phase, case_list, r.returncode, expected_rc)

        invoke_child("write", [c for c in CASES if c not in CRASH_CODES], 0)
        for crash_case, code in CRASH_CODES.items():
            invoke_child("write", [crash_case], code)

        # Post-write disk invariant assertions across ALL 13 cases
        for case in CASES:
            base = home / case
            old, new = base / "old", base / "new"
            sub_old = old / "Bilibili" / "合集"
            sub_new = new / "Bilibili" / "合集"
            assert (old / "personal.doc").read_bytes() == b"keep-personal", f"{case}: personal.doc touched!"
            if case in ("partial_before", "partial_after", "partial_race", "partial_unsupported",
                        "cleanup_refused_uncommitted", "cleanup_refused_damaged_target",
                        "cleanup_part_blocked", "tampered_sibling", "forged_family"):
                assert snapshot(old) == before_old[case], f"{case}: source modified or deleted prematurely!"
            if case == "complete":
                if engine == "python":
                    # Linux safe copy-keep mode retains all user originals untouched.
                    assert snapshot(old) == before_old[case], "complete(linux): sources must be retained"
                else:
                    assert list(sub_old.iterdir()) == [], "complete: old family files should be cleaned"
                assert len(list(sub_new.glob("*.part"))) == 0, "complete: .part aliases should be cleaned"
                assert len(list(sub_new.iterdir())) == 4, "complete: 4 targets expected"
                for f in sub_new.iterdir():
                    assert f.stat().st_nlink == 1, f"{f} should have nlink=1"
            if case == "collision_desktop":
                if engine == "python":
                    assert snapshot(old) == before_old[case], "collision_desktop(linux): sources must be retained"
                else:
                    assert list(sub_old.iterdir()) == [], "collision_desktop: old family files should be cleaned"
                assert (sub_new / MEDIA).read_bytes() == b"rival-existing", "rival overwritten!"
                assert len(list(sub_new.glob("*.part"))) == 0
                assert len(list(sub_new.glob("*(migrated_1)*"))) == 4
            if case == "cleanup_source_blocked":
                assert len(list(sub_new.glob("*.part"))) == 0, f"{case}: .part should be unlinked"
                assert len(list(sub_new.iterdir())) == 4, f"{case}: all 4 targets must survive"
                if engine == "python":
                    assert snapshot(old) == before_old[case], "cleanup_source_blocked(linux): sources must stay untouched"
                else:
                    assert len(list(sub_old.iterdir())) >= 1, f"{case}: remaining source must survive"
            if case == "cleanup_crash":
                if engine == "python":
                    # Crashed during .part unlink #2: sources all untouched, >= 1 .part remains, all 4 targets survive
                    assert snapshot(old) == before_old[case], "cleanup_crash(linux): sources must stay untouched"
                    assert len(list(sub_new.glob("*.part"))) >= 1, "cleanup_crash(linux): expected leftover .part"
                    assert len([f for f in sub_new.iterdir() if not f.name.endswith(".part")]) == 4
                else:
                    assert len(list(sub_new.glob("*.part"))) == 0, f"{case}: .part should be unlinked before source phase"
                    assert len(list(sub_new.iterdir())) == 4, f"{case}: all 4 targets must survive"
                    assert len(list(sub_old.iterdir())) >= 1, f"{case}: remaining source must survive"

        # Fresh read-only recovery verification across ALL cases (zero disk mutation allowed!)
        pre_read = {c: snapshot(home / c) for c in CASES}
        invoke_child("read", list(CASES), 0)
        for c in CASES:
            assert snapshot(home / c) == pre_read[c], f"{c}: read-only inspect-family mutated disk!"
        print(f"{engine} family passed {len(CASES)}/{len(CASES)} (including 3 real subprocess crashes)")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("engine", choices=["python", "powershell", "pwsh"])
    parser.add_argument("--phase", choices=["write", "read"])
    args = parser.parse_args()
    if args.phase:
        base = Path.cwd().resolve()
        assert base.name.startswith("vd-fam-") and base == Path(os.environ["TEMP"]).resolve()
        python_phase(base, args.phase, json.loads((base / "spec.json").read_text(encoding="utf-8"))["cases"])
    else:
        run(args.engine)
