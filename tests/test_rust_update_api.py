"""Wire and service contracts using a private HOME and local release fixtures."""
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import time
import zipfile

import pytest

from test_rust_install_klipper import ROOT, binary

MODULE = ROOT / "modules/system/update_api.sh"


@pytest.fixture
def layout(tmp_path):
    home = tmp_path.resolve()
    conf = home / "update.conf"
    mirror = home / "releases"
    mirror.mkdir()
    (mirror / "LATEST").write_text("v2\n")
    live = home / "horizon"
    (home / "file-as-repo").touch()
    live.mkdir()
    (live / ".version").write_text("v1\n")
    (live / "index.html").write_text("release one")
    conf.write_text(f"[katana]\nenabled=no\n[horizon]\nreleases={mirror.as_uri()}\nasset=.private+bundle.zip\n"
                    "[regular]\ntype=git_repo\npath=~/file-as-repo\n"
                    "[missing]\ntype=git_repo\npath=~/missing\n[custom]\ntype=other\n")
    env = {**os.environ, "HOME": str(home), "KATANA_UPDATE_CONF": str(conf),
           "KATANA_UPDATE_STATE_DIR": str(home / "state"), "GIT_ALLOW_PROTOCOL": "file",
           "GIT_CONFIG_NOSYSTEM": "1", "LANG": "C", "KATANA_ROOT": str(home / "checkout")}
    return home, env


def invoke(argv, env):
    return subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, capture_output=True,
                          text=True, timeout=30)


@pytest.mark.parametrize("args,code", [
    ([], 2), (["--help"], 0), (["bad"], 2), (["contract"], 0),
    (["contract", "--", "a"], 2), (["status", "--", "a"], 2),
    (["refresh", "--", ""], 2), (["upgrade", "a"], 2), (["rollback"], 2),
    (["rollback", "--", "../a"], 2), (["upgrade", "--", "x"*65], 2),
    (["upgrade", "--", "absent"], 2), (["status"], 0), (["refresh", "--", "horizon"], 0),
    (["rollback", "--", "missing"], 1), (["upgrade", "--", "custom"], 1),
])
def test_wire_parity(binary, layout, args, code):
    home, env = layout
    bash = invoke(["bash", MODULE, *args], {**env, "KATANA_RUST_BIN": ""})
    native = invoke([binary, "update-api", *args], env)
    assert native.returncode == bash.returncode == code, (native.stdout, native.stderr)
    assert native.stderr == bash.stderr
    if args in (["status"], ["refresh", "--", "horizon"]):
        assert json.loads(native.stdout) == json.loads(bash.stdout)
    else:
        assert native.stdout == bash.stdout
    if args in (["status"], ["contract"]):
        assert not (home / "state").exists()


@pytest.mark.parametrize("case", ["config-link", "state-link", "config-fifo",
                                  "config-large", "foreign-lock", "cached-error-link"])
def test_inputs_fail_closed(binary, layout, case):
    home, env = layout
    conf, state = home / "update.conf", home / "state"
    victim = home / "keep"
    victim.write_text("unchanged")
    if case.startswith("config"):
        conf.unlink()
        if case == "config-link":
            conf.symlink_to(victim)
        elif case == "config-fifo":
            os.mkfifo(conf)
        else:
            conf.write_bytes(b" " * (1 + 2**20))
    elif case == "state-link":
        state.symlink_to(home)
    else:
        state.mkdir(mode=0o700)
        if case == "foreign-lock":
            (state / "lock").write_text("foreign")
        else:
            (state / "horizon.status").symlink_to(victim)
    args = ["refresh", "--", "horizon"] if case == "foreign-lock" else ["status"]
    result = invoke([binary, "update-api", *args], env)
    assert result.returncode == 1 and not result.stdout
    assert victim.read_text() == "unchanged"
    if case == "foreign-lock":
        assert (state / "lock").read_text() == "foreign"


def test_failed_refresh_returns_status_and_failure(binary, layout):
    home, env = layout
    (home / "releases/LATEST").unlink()
    result = invoke([binary, "update-api", "refresh", "--", "horizon"], env)
    assert result.returncode == 1
    entry = json.loads(result.stdout)["version_info"]["horizon"]
    assert entry["remote_version"] == "?" and "fetch from" in entry["last_error"]
    assert not (home / "state/horizon.remote").exists()


def test_explicit_unusable_backend_stops_at_bridge(layout):
    _, env = layout
    result = invoke(["bash", MODULE, "contract"], {**env, "KATANA_RUST_BIN": "relative"})
    assert result.returncode == 1 and not result.stdout and "absolute" in result.stderr


def test_service_runs_selected_binary(binary, layout):
    home, env = layout
    # The runner sanitizes its environment. Pin the emulator path inside the
    # local recording executable for the ARM job, exactly as for a native CLI.
    argv = [binary]
    if os.environ.get("KATANA_TEST_TARGET_BINARY"):
        argv = [shutil.which(os.environ["QEMU_RUNNER"]), os.environ["KATANA_TEST_TARGET_BINARY"]]
    record = home / "selected"
    record.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$HOME/calls\"\nexec "
                      + shlex.join(argv) + ' "$@"\n')
    record.chmod(0o700)
    checkout = home / "checkout"
    for rel in ["modules/system/update_service.sh", "modules/system/update_api.sh", "core/integrity.sh"]:
        path = checkout / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / rel, path)
    env.update(KATANA_RUST_BIN=str(record), INVOCATION_ID="a"*32)
    result = invoke(["bash", checkout / "modules/system/update_service.sh", "run", "refresh-horizon"], env)
    state = home / "state/service"
    report = json.loads((state / "refresh-horizon.json").read_text())
    assert result.returncode == 0, (result.stderr, (state / report["log"]).read_text())
    assert (report["schema"], report["state"], report["exit_code"], report["cancelled"]) == (
        "katana-update-service/1", "done", 0, False)
    assert (home / "calls").read_text().splitlines() == ["update-api refresh -- horizon"]
    assert "version_info" not in (state / report["log"]).read_text()
    assert "version=v2" in (home / "state/horizon.remote").read_text()


@pytest.mark.parametrize("sig", [signal.SIGTERM, signal.SIGKILL])
def test_cancellation_reaps_descendants(binary, layout, sig):
    home, env = layout
    tools = home / "bin"
    tools.mkdir()
    curl = tools / "curl"
    curl.write_text("#!/bin/sh\n( trap '' TERM; sleep 2; echo survived > \"$HOME/survivor\" ) &\n"
                    'echo ready > "$HOME/ready"\nwait\n')
    curl.chmod(0o700)
    (home / "update.conf").write_text("[horizon]\nreleases=https://example.invalid/releases\n")
    env["PATH"] = str(tools) + os.pathsep + env["PATH"]
    proc = subprocess.Popen([binary, "update-api", "refresh", "--", "horizon"], env=env,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, start_new_session=True)
    try:
        until = time.monotonic() + 10
        while not (home / "ready").exists() and proc.poll() is None and time.monotonic() < until:
            time.sleep(0.02)
        assert (home / "ready").exists()
        os.killpg(proc.pid, sig)
        proc.communicate(timeout=10)
        assert proc.returncode in {-sig, 128 + sig}
        time.sleep(2.1)
        assert not (home / "survivor").exists()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def identity(path):
    st = path.stat()
    return f"{st.st_dev}-{st.st_ino}"


def upgrade_journal(home, boundary):
    """Stop a three-generation rotation immediately before or after a rename."""
    state = home / "state"
    state.mkdir(mode=0o700)
    live, old = home / "horizon", home / "horizon.old"
    stage = home / ".horizon.katana-stage.fixture"
    swap = home / ".horizon.katana-swap.fixture"
    swap.mkdir()
    stage.mkdir()
    payload = stage / "payload"
    for path, version in [(old, "v0"), (payload, "v2")]:
        path.mkdir()
        (path / ".version").write_text(version + "\n")
        (path / "index.html").write_text(version)

    journal = state / "horizon.webswap"
    journal.write_text(f"swap={swap}\noperation=upgrade\nbefore={identity(live)}\n"
                       f"after={identity(payload)}\nprevious={identity(old)}\n")
    for src, dst in [(live, swap / "bundle"), (old, swap / "previous"),
                     (payload, live), (swap / "bundle", old)][:boundary]:
        src.rename(dst)
    return live, old, swap, journal


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("boundary", range(5))
def test_interrupted_web_rotation_keeps_all_generations(binary, layout, boundary, native):
    home, env = layout
    (home / "update.conf").write_text("[katana]\nenabled=no\n")
    live, old, swap, journal = upgrade_journal(home, boundary)
    env["KATANA_RUST_BIN"] = binary if native else ""
    result = invoke(["bash", MODULE, "rollback", "--", "horizon"], env)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert (live / ".version").read_text() == "v1\n" and not journal.exists()
    assert (old / ".version").read_text() == ("v0\n" if boundary < 3 else "v2\n")
    if boundary >= 3:
        assert (swap / "previous/.version").read_text() == "v0\n"


def test_checked_out_git_status_matches_the_reference(binary, layout):
    home, env = layout
    repo = home / "repo"
    git_env = {**env, "GIT_AUTHOR_NAME": "Fixture", "GIT_COMMITTER_NAME": "Fixture",
               "GIT_AUTHOR_EMAIL": "one@example.invalid", "GIT_COMMITTER_EMAIL": "one@example.invalid"}
    def git(*args):
        result = invoke(["git", "-C", repo, *args], git_env)
        assert not result.returncode, result.stderr
        return result.stdout.strip()

    repo.mkdir()
    git("init", "--initial-branch=main")
    git("commit", "--allow-empty", "-m", "First release")
    first = git("rev-parse", "HEAD")
    git("commit", "--allow-empty", "-m", 'Fix "status" with a tab\tand Ü')
    git("remote", "add", "origin", "https://user:password@example.invalid/owner/repo.git")
    git("update-ref", "refs/remotes/origin/main", git("rev-parse", "HEAD"))
    git("branch", "--set-upstream-to=origin/main")
    git("reset", "--keep", first)
    (home / "update.conf").write_text("[katana]\nenabled=no\n[demo]\ntype=git_repo\npath=~/repo\n")
    bash = invoke(["bash", MODULE, "status"], {**env, "KATANA_RUST_BIN": ""})
    native = invoke([binary, "update-api", "status"], env)
    assert native.returncode == bash.returncode == 0
    assert json.loads(native.stdout) == json.loads(bash.stdout)
    assert "password" not in native.stdout
    assert json.loads(native.stdout)["version_info"]["demo"]["commits_behind_count"] == 1


@pytest.mark.parametrize("native", [False, True])
def test_bulk_upgrade_discovers_journal_without_live_or_old(binary, layout, native):
    home, env = layout
    (home / "update.conf").write_text("[katana]\nenabled=no\n")
    live = home / "horizon"
    swap = home / ".horizon.katana-swap.test"
    swap.mkdir()
    live.rename(swap / "bundle")
    state = home / "state"
    state.mkdir(mode=0o700)
    journal = state / "horizon.webswap"
    journal.write_text(f"swap={swap}\noperation=upgrade\nbefore={identity(swap / 'bundle')}\n"
                       f"after={identity(home)}\nprevious=\n")
    curl = home / "curl"
    curl.write_text("#!/bin/sh\nprintf %s https://example.invalid/tag/v1\n")
    curl.chmod(0o755)
    env.update(KATANA_RUST_BIN=binary if native else "", PATH=str(home) + os.pathsep + env["PATH"])
    result = invoke(["bash", MODULE, "upgrade"], env)
    assert result.returncode == 0 and not journal.exists(), (result.stdout, result.stderr)
    assert (live / ".version").read_text() == "v1\n"


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("boundary,replace,identities", [
    (0, None, "both"), (1, None, "both"), (2, None, "both"), (3, None, "both"), (4, None, "both"),
    (3, None, "after"), (3, None, "none"),
    (0, "old", "both"), (1, "old", "both"), (1, "held", "both"),
    (2, "live", "both"), (2, "held", "both"), (3, "old", "both"),
])
def test_rollback_journal_layout(binary, layout, boundary, replace, identities, native):
    home, env = layout
    live, old = home / "horizon", home / "horizon.old"
    shutil.copytree(live, old)
    (old / ".version").write_text("v0\n")
    swap = home / ".horizon.katana-swap.test"
    swap.mkdir()
    held = swap / "bundle"
    state = home / "state"
    state.mkdir(mode=0o700)
    journal = state / "horizon.webswap"
    before, after = identity(live), identity(old)
    record = f"swap={swap}\n"
    if identities == "both":
        record += f"before={before}\n"
    if identities != "none":
        record += f"after={after}\n"
    journal.write_text(record)
    for src, dst in [(live, held), (old, live), (held, old)][:boundary]:
        src.rename(dst)
    if boundary == 4:
        swap.rmdir()
    paths = {"live": live, "old": old, "held": held}
    if replace:
        path = paths[replace]
        path.rename(home / "original")
        shutil.copytree(home / "original", path)
    prior = {p: identity(p) for p in paths.values() if p.exists()}
    env["KATANA_RUST_BIN"] = binary if native else ""
    result = invoke(["bash", MODULE, "rollback", "--", "horizon"], env)
    if replace or identities == "none":
        assert result.returncode == 1 and journal.exists(), (result.stdout, result.stderr)
        assert prior == {p: identity(p) for p in paths.values() if p.exists()}
    else:
        assert result.returncode == 0 and not journal.exists(), (result.stdout, result.stderr)
        assert (identity(live), identity(old)) == (after, before)


def test_bash_records_both_rollback_identities(layout):
    home, env = layout
    live, old = home / "horizon", home / "horizon.old"
    shutil.copytree(live, old)
    before, after = identity(live), identity(old)
    mv = home / "mv"
    mv.write_text('#!/bin/sh\nif [ "$1" = "$HOME/horizon" ]; then\n'
                  '    cp "$HOME/state/horizon.webswap" "$HOME/journal" || exit 1\nfi\n'
                  'exec /bin/mv "$@"\n')
    mv.chmod(0o755)
    env.update(KATANA_RUST_BIN="", PATH=str(home) + os.pathsep + env["PATH"])
    assert invoke(["bash", MODULE, "rollback", "--", "horizon"], env).returncode == 0
    journal = (home / "journal").read_text().splitlines()
    assert f"before={before}" in journal and f"after={after}" in journal


@pytest.fixture
def checkout(layout):
    home, env = layout
    env.update(GIT_AUTHOR_NAME="Fixture", GIT_COMMITTER_NAME="Fixture",
               GIT_AUTHOR_EMAIL="a@example.invalid", GIT_COMMITTER_EMAIL="a@example.invalid")
    upstream = home / "upstream"
    upstream.mkdir()

    def git(repo, *args, data=None):
        return subprocess.run(["git", "-C", repo, *args], input=data, capture_output=True,
                              env=env, check=True).stdout.strip()

    git(upstream, "init", "--initial-branch=main")
    (upstream / "tracked").write_text("original")
    git(upstream, "add", "tracked")
    git(upstream, "commit", "-m", "First release")
    git(home, "clone", str(upstream), "klipper")
    (upstream / "new").write_text("upstream")
    git(upstream, "add", "new")
    git(upstream, "commit", "-m", "New file")
    (home / "update.conf").write_text("[katana]\nenabled=no\n[horizon]\nenabled=no\n")
    systemctl = home / "systemctl"
    systemctl.write_text('#!/bin/sh\necho "$*" >> "$HOME/restarts"\n')
    systemctl.chmod(0o755)
    env["PATH"] = str(home) + os.pathsep + env["PATH"]
    return home, env, git


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("error", ["dangling", "index"])
def test_probe_error_still_runs_later_components_and_restarts(binary, checkout, error, native):
    home, env, git = checkout
    git(home, "clone", str(home / "upstream"), "last")
    git(home / "last", "reset", "--keep", "HEAD^")
    if error == "dangling":
        (home / "broken").symlink_to(home / "absent")
    else:
        git(home, "clone", str(home / "upstream"), "broken")
        (home / "broken/.git/index").write_bytes(b"invalid index")
    with (home / "update.conf").open("a") as conf:
        conf.write("[bad]\ntype=git_repo\npath=~/broken\n"
                   "[last]\ntype=git_repo\npath=~/last\nservice=last\n")
    env["KATANA_RUST_BIN"] = binary if native else ""
    result = invoke(["bash", MODULE, "upgrade"], env)
    assert result.returncode == 1
    assert git(home / "last", "rev-parse", "HEAD") == git(home / "upstream", "rev-parse", "HEAD")
    assert (home / "restarts").read_text().split()[-3:] == ["restart", "last", "klipper"]


@pytest.mark.parametrize("native", [False, True])
def test_refused_merge_can_be_retried_without_rebuilding(binary, checkout, native):
    home, env, git = checkout
    env["KATANA_RUST_BIN"] = binary if native else ""
    with (home / "update.conf").open("a") as conf:
        conf.write("[klipper]\nbuild=echo built >> ~/builds\n")
    repo = home / "klipper"
    state = home / "state"
    state.mkdir(mode=0o700)
    original = git(repo, "rev-parse", "HEAD").decode()
    record = state / "klipper.rollback"
    previous = f"type=git_repo\ncommit={original}\nto={original}\nbranch=main\nphase=done\ntime=1\n"
    record.write_text(previous)
    obstruction = repo / "new"
    obstruction.write_text("local")
    cmd = ["bash", MODULE, "upgrade", "--", "klipper"]
    assert invoke(cmd, env).returncode == 1
    assert obstruction.read_text() == "local" and not (home / "builds").exists()
    assert record.read_text() == previous
    obstruction.rename(home / "kept")
    retry = invoke(cmd, env)
    assert retry.returncode == 0, (retry.stdout, retry.stderr)
    assert git(repo, "rev-parse", "HEAD") == git(home / "upstream", "rev-parse", "HEAD")
    assert (home / "builds").read_text() == "built\n"


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("filename", [None, "tracked", "new"], ids=["clean", "tracked", "new"])
def test_failed_merge_phase_matches_checkout(binary, checkout, native, filename):
    home, env, _ = checkout
    git = home / "git"
    change = f'echo partial > "$HOME/klipper/{filename}"\n' if filename else ""
    git.write_text('#!/bin/sh\ncase " $* " in *" merge --ff-only "*)\n'
                   f'{change}exit 1 ;;\nesac\n'
                   f'exec {shlex.quote(shutil.which("git"))} "$@"\n')
    git.chmod(0o755)
    cmd = ["bash", MODULE, "upgrade", "--", "klipper"]
    env["KATANA_RUST_BIN"] = binary if native else ""
    assert invoke(cmd, env).returncode == 1
    point = (home / "state/klipper.rollback").read_text()
    git.unlink()
    env["KATANA_RUST_BIN"] = "" if native else binary
    if filename is None:
        assert "phase=restored\n" in point
        assert invoke(cmd, env).returncode == 0
        return
    assert "phase=started\n" in point
    partial = home / "klipper" / filename
    assert partial.read_text() == "partial\n"
    if filename == "tracked":
        partial.write_text("original")
    else:
        partial.unlink()
    retry = invoke(cmd, env)
    assert retry.returncode == 1 and "unfinished" in retry.stdout
    assert (home / "state/klipper.rollback").read_text() == point


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("subject", [b"fix\xfftext", b"x" * (1 + 2**20), b"\xff" * 500000],
                         ids=["invalid", "overflow", "fits-before-decoding"])
def test_commit_display_preserves_status_and_count(binary, checkout, subject, native):
    home, env, git = checkout
    env["KATANA_RUST_BIN"] = binary if native else ""
    upstream = home / "upstream"
    header = git(upstream, "cat-file", "commit", "HEAD").split(b"\n\n")[0]
    header = header.replace(b"author Fixture", b"author Fix\xffture")
    commit = git(upstream, "hash-object", "-w", "-t", "commit", "--stdin",
                 data=header + b"\n\n" + subject + b"\n")
    git(upstream, "update-ref", "refs/heads/main", commit)
    for args in [["refresh", "--", "klipper"], ["status"]]:
        result = invoke(["bash", MODULE, *args], env)
        assert result.returncode == 0, result.stderr
        entry = json.loads(result.stdout)["version_info"]["klipper"]
        assert entry["commits_behind_count"] == 1
        commits = entry["commits_behind"]
        if len(subject) > 2**20:
            assert commits == []
        else:
            assert [(c["author"], c["subject"]) for c in commits] == [
                ("Fix�ture", subject[:200].decode("utf-8", errors="replace"))
            ]


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("failure", ["ref-lock", "record", "first-record"])
def test_failed_rollback_point_keeps_previous_state(binary, checkout, native, failure):
    home, env, git = checkout
    env["KATANA_RUST_BIN"] = binary if native else ""
    repo, upstream = home / "klipper", home / "upstream"
    point = home / "state/klipper.rollback"
    ref = "refs/katana/rollback"
    cmd = ["bash", MODULE, "upgrade", "--", "klipper"]
    if failure != "first-record":
        assert invoke(cmd, env).returncode == 0
        git(upstream, "commit", "--allow-empty", "-m", "Third release")
    prior = point.read_bytes() if point.exists() else None
    target = git(repo, "rev-parse", ref) if prior else None
    head = git(repo, "rev-parse", "HEAD")
    if failure == "ref-lock":
        lock = repo / f".git/{ref}.lock"
        lock.touch()
    else:
        # Make the state directory unavailable between securing the ref and
        # publishing the record. This works even when the suite runs as root.
        wrapper = home / "git"
        real = shlex.quote(shutil.which("git"))
        wrapper.write_text('#!/bin/sh\ncase " $* " in *" update-ref -m "*)\n'
                           f'  {real} "$@" || exit 1\n'
                           '  mv "$HOME/state" "$HOME/held-state" && touch "$HOME/state"\n'
                           f'  exit $? ;;\nesac\nexec {real} "$@"\n')
        wrapper.chmod(0o755)
    result = invoke(cmd, env)
    assert result.returncode == 1, (result.stdout, result.stderr)
    if failure == "ref-lock":
        lock.unlink()
    else:
        (home / "state").unlink()
        (home / "held-state").rename(home / "state")
        # The simulated outage also prevented normal lock cleanup.
        (home / "state/lock").unlink(missing_ok=True)
        wrapper.unlink()
    assert git(repo, "rev-parse", "HEAD") == head
    assert (point.read_bytes() if point.exists() else None) == prior
    assert git(repo, "for-each-ref", "--format=%(objectname)", ref) == (target or b"")
    env["KATANA_RUST_BIN"] = "" if native else binary
    assert invoke(cmd, env).returncode == 0


@pytest.mark.parametrize("native", [False, True])
def test_bad_index_preserves_component_status(binary, checkout, native):
    home, env, git = checkout
    env["KATANA_RUST_BIN"] = binary if native else ""
    git(home, "clone", str(home / "upstream"), "broken")
    (home / "broken/.git/index").write_bytes(b"damaged")
    with (home / "update.conf").open("a") as conf:
        conf.write("[bad]\ntype=git_repo\npath=~/broken\n")
    for args, rc in [(["status"], 0), (["refresh", "--", "klipper"], 0),
                     (["refresh", "--", "bad"], 1)]:
        result = invoke(["bash", MODULE, *args], env)
        assert result.returncode == rc, (result.stdout, result.stderr)
        entries = json.loads(result.stdout)["version_info"]
        assert entries["klipper"]["is_valid"] and not entries["bad"]["is_valid"]
        assert entries["bad"]["warnings"]
    assert not (home / "broken/.git/FETCH_HEAD").exists()


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("boundary,slot", [(1, "old"), (2, "previous")])
def test_refused_upgrade_recovery_keeps_every_slot(binary, layout, native, boundary, slot):
    home, env = layout
    live, old, swap, journal = upgrade_journal(home, boundary)
    replaced = old if slot == "old" else swap / slot
    replaced.rename(home / "original")
    shutil.copytree(home / "original", replaced)
    slots = [live, old, swap / "previous", swap / "bundle"]
    prior = {p: identity(p) for p in slots if p.exists()}
    record = journal.read_bytes()
    env["KATANA_RUST_BIN"] = binary if native else ""
    result = invoke(["bash", MODULE, "rollback", "--", "horizon"], env)
    assert result.returncode == 1
    assert journal.read_bytes() == record
    assert {p: identity(p) for p in slots if p.exists()} == prior


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("boundary", range(5))
def test_upgrade_recovery_restarts_published_release(binary, layout, native, boundary):
    home, env = layout
    live, old, _, journal = upgrade_journal(home, boundary)
    version = "v2" if boundary >= 3 else "v1"
    (home / "releases/LATEST").write_text(version + "\n")
    with (home / "update.conf").open("a") as conf:
        conf.write("[horizon]\nservice=ui\n")
    systemctl = home / "systemctl"
    systemctl.write_text('#!/bin/sh\necho "$*" >> "$HOME/restarts"\n')
    systemctl.chmod(0o755)
    env.update(KATANA_RUST_BIN=binary if native else "", PATH=str(home) + os.pathsep + env["PATH"])
    calls = home / "restarts"
    for _ in range(2):
        result = invoke(["bash", MODULE, "upgrade", "--", "horizon"], env)
        assert result.returncode == 0, (result.stdout, result.stderr)
        if boundary >= 3:
            assert calls.read_text().splitlines() == ["--no-ask-password --no-block restart ui"]
        else:
            assert not calls.exists()
    assert not journal.exists()
    assert (live / ".version").read_text().strip() == version
    assert (old / ".version").read_text().strip() == ("v1" if boundary >= 3 else "v0")


@pytest.mark.parametrize("native", [False, True])
def test_repeated_tilde_separator_selects_home_checkout(binary, checkout, native):
    home, env, git = checkout
    # A unique name ensures even a regressed backend cannot select a real
    # checkout at the filesystem root.
    repo = home / home.name
    (home / "klipper").rename(repo)
    with (home / "update.conf").open("a") as conf:
        conf.write(f"[klipper]\npath=~///{repo.name}\n")
    env["KATANA_RUST_BIN"] = binary if native else ""
    result = invoke(["bash", MODULE, "upgrade", "--", "klipper"], env)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert git(repo, "rev-parse", "HEAD") == git(home / "upstream", "rev-parse", "HEAD")


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("case", ["git-file", "git-directory", "encoded-mirror"])
def test_staged_web_release(binary, layout, native, case):
    home, env = layout
    env["KATANA_RUST_BIN"] = binary if native else ""
    mirror = home / "releases"
    if case == "encoded-mirror":
        mirror = mirror.rename(home / "release mirror+%20")
        # Opening the literal URL path would silently select a different tag.
        decoy = home / mirror.as_uri().split("/")[-1]
        decoy.mkdir()
        (decoy / "LATEST").write_text("v1\n")
    (home / "update.conf").write_text(f"[katana]\nenabled=no\n[horizon]\nreleases={mirror.as_uri()}\n")
    archive = mirror / "download/v2/horizon.zip"
    archive.parent.mkdir(parents=True)
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr("index.html", "second")
        if case.startswith("git-"):
            z.writestr(".git" if case == "git-file" else ".git/config", "fixture")
    Path(str(archive) + ".sha256").write_text(hashlib.sha256(archive.read_bytes()).hexdigest() + "  horizon.zip\n")
    live, old = home / "horizon", home / "horizon.old"
    shutil.copytree(live, old)
    prior = (identity(live), identity(old))
    result = invoke(["bash", MODULE, "upgrade", "--", "horizon"], env)
    if case == "encoded-mirror":
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert (live / ".version").read_text().strip() == "v2"
        assert identity(old) == prior[0]
    else:
        assert result.returncode == 1, (result.stdout, result.stderr)
        assert (identity(live), identity(old)) == prior
        assert not (home / "state/horizon.webswap").exists()


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("phase,collision", [("done", False), ("started", False), ("started", True)])
def test_nested_repository_during_rollback(binary, checkout, native, phase, collision):
    home, env, git = checkout
    repo, upstream = home / "klipper", home / "upstream"
    env["KATANA_RUST_BIN"] = binary if native else ""
    # Only the rollback target contains this path.
    git(upstream, "rm", "tracked")
    git(upstream, "commit", "-m", "Remove tracked file")
    assert invoke(["bash", MODULE, "upgrade", "--", "klipper"], env).returncode == 0
    point = home / "state/klipper.rollback"
    point.write_text(point.read_text().replace("phase=done", f"phase={phase}"))
    nested = repo / ("tracked" if collision else "local")
    nested.mkdir()
    git(nested, "init")
    git(nested, "commit", "--allow-empty", "-m", "Local checkout")
    head = git(nested, "rev-parse", "HEAD")
    result = invoke(["bash", MODULE, "rollback", "--", "klipper"], env)
    assert result.returncode == int(collision), (result.stdout, result.stderr)
    assert (nested / ".git").is_dir() and git(nested, "rev-parse", "HEAD") == head
    assert (repo / "new").exists() == collision


@pytest.mark.parametrize("native", [False, True])
def test_keep_rollback_saves_colliding_ignored_file(binary, checkout, native):
    home, env, git = checkout
    env["KATANA_RUST_BIN"] = binary if native else ""
    upstream, repo = home / "upstream", home / "klipper"
    git(upstream, "rm", "tracked")
    git(upstream, "commit", "-m", "Remove tracked file")
    assert invoke(["bash", MODULE, "upgrade", "--", "klipper"], env).returncode == 0
    (repo / ".git/info/exclude").write_text("/tracked\n")
    (repo / "tracked").write_text("local ignored contents")
    result = invoke(["bash", MODULE, "rollback", "--", "klipper"], env)
    assert result.returncode == 0, (result.stdout, result.stderr)
    assert (repo / "tracked").read_text() == "original"
    copies = list((home / "state").glob("klipper.preserved-*/untracked/tracked"))
    assert [p.read_text() for p in copies] == ["local ignored contents"]
