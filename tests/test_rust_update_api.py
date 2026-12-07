"""Wire and service contracts using a private HOME and local release fixtures."""
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import time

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


@pytest.mark.parametrize("native", [False, True])
@pytest.mark.parametrize("boundary", range(5))
def test_interrupted_web_rotation_keeps_all_generations(binary, layout, boundary, native):
    home, env = layout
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

    def identity(path):
        st = path.stat()
        return f"{st.st_dev}-{st.st_ino}"

    journal = state / "horizon.webswap"
    journal.write_text(f"swap={swap}\noperation=upgrade\nbefore={identity(live)}\n"
                       f"after={identity(payload)}\nprevious={identity(old)}\n")
    for src, dst in [(live, swap / "bundle"), (old, swap / "previous"),
                     (payload, live), (swap / "bundle", old)][:boundary]:
        src.rename(dst)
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
