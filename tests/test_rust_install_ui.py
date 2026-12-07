"""Release CLI contracts. All install destinations and tools are fixtures."""
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import zipfile

import pytest

ROOT = Path(__file__).resolve().parents[1]
PINS = ROOT / "configs" / "ui_versions.conf"


@pytest.fixture
def binary():
    selected = os.environ.get("KATANA_RUST_BIN")
    if not selected:
        pytest.skip("set KATANA_RUST_BIN to run the installer contract")
    assert Path(selected).is_absolute() and os.access(selected, os.X_OK)
    return selected


def script(path, body):
    path.write_text(body)
    path.chmod(0o755)
    return str(path)


@pytest.fixture
def env(tmp_path):
    tools = tmp_path / "bin"
    tools.mkdir()
    # Any unexpected external operation in a plan or refusal leaves a record.
    for name in ("curl", "sudo", "dpkg-query", "nginx", "systemctl"):
        script(tools / name, '#!/bin/sh\necho unexpected >> "$CALLS"\nexit 98\n')
    return dict(os.environ, HOME=str(tmp_path), KATANA_ROOT=str(ROOT),
                KATANA_NONINTERACTIVE="1", KATANA_ALLOW_DESTRUCTIVE="",
                KATANA_NGINX_DIR=str(tmp_path / "nginx"), CALLS=str(tmp_path / "calls"),
                PATH=str(tools) + os.pathsep + os.environ["PATH"])


def paths(env, ui="mainsail", pins=PINS):
    return ["--ui", ui, "--home", env["HOME"], "--nginx-dir", env["KATANA_NGINX_DIR"],
            "--nginx-log-dir", str(Path(env["HOME"]) / "logs"), "--versions-file", str(pins)]


def invoke(binary, env, *args):
    return subprocess.run([binary, "install-ui", "--json", *args], env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15, start_new_session=True)


def result(proc, code, name):
    assert proc.returncode == code, (proc.stderr, proc.stdout)
    report = json.loads(proc.stdout)
    assert report["ready"] is (code == 0)
    assert report["fatal_checks"] == ([] if code == 0 else [name])
    check, = report["checks"]
    assert check["name"] == name and check["ok"] == report["ready"]
    assert check["fatal"] == (code == 1)
    return check["detail"]


@pytest.mark.parametrize("ui,code", [("mainsail", 0), ("fluidd", 0), ("horizon", 1)])
def test_plan_leaves_destinations_untouched(binary, env, tmp_path, ui, code):
    nginx = tmp_path / "nginx"
    nginx.mkdir()
    main = nginx / "nginx.conf"
    config = "events {} http { include sites-enabled/*; }"
    main.write_text(config)
    detail = result(invoke(binary, env, *paths(env, ui), "--dry-run"), code, "plan_" + ui)
    assert ("BLOCKED" in detail) == (code == 1)
    assert set(tmp_path.iterdir()) == {tmp_path / "bin", nginx}
    assert list(nginx.iterdir()) == [main] and main.read_text() == config


@pytest.mark.parametrize("args", [[], ["--ui", "other"], ["--home", "relative"],
                                  ["--ui", "fluidd", "--ui", "mainsail"], ["--network"]])
def test_invocation_error(binary, env, args):
    proc = invoke(binary, env, *args)
    assert proc.returncode == 2 and not proc.stdout and "usage:" in proc.stderr


def test_noninteractive_consent(binary, env, tmp_path):
    assert "--yes" in result(invoke(binary, env, *paths(env)), 1, "install_mainsail")
    (tmp_path / "mainsail").mkdir()
    (tmp_path / "mainsail/local").write_text("keep")
    for allow in ("all", "flash,overwrites"):
        detail = result(invoke(binary, dict(env, KATANA_ALLOW_DESTRUCTIVE=allow),
                               *paths(env), "--yes"), 1, "install_mainsail")
        assert "KATANA_ALLOW_DESTRUCTIVE=overwrite" in detail
    assert (tmp_path / "mainsail/local").read_text() == "keep"
    assert not (tmp_path / "calls").exists()


@pytest.mark.parametrize("failure", ["", "curl", "nginx", "cancel-mkdir", "cancel-group-mkdir", "cancel-group-publish",
                                     "cancel-rollback", "stale", "redirect", "old-worker", "stale-generation",
                                     "final-stale", "final-delay", "final-index", "final-offline",
                                     "edit-during-probe", "edit-failed-probe"])
def test_real_cli_with_recording_commands(binary, env, tmp_path, failure):
    release = tmp_path / "fixture.zip"
    with zipfile.ZipFile(release, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("index.html", "fixture")
    pins = tmp_path / "ui_versions.conf"
    pins.write_text("fluidd fixture/repo ui.zip v1 " + hashlib.sha256(release.read_bytes()).hexdigest())
    nginx = tmp_path / "nginx"
    for d in ("sites-available", "sites-enabled"):
        (nginx / d).mkdir(parents=True)
    (nginx / "nginx.conf").write_text("events {} http { include sites-enabled/*; }")
    env.update(FIXTURE=str(release), FAIL=failure)
    site = nginx / "sites-available/fluidd"
    if failure in ("cancel-group-publish", "edit-failed-probe", "final-stale"):
        site.write_bytes(b"# local disabled site\n")
        env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    if failure == "cancel-rollback":
        default = nginx / "sites-available/default"
        default.write_text("server { listen 80; }")
        (nginx / "sites-enabled/default").symlink_to(default)
        env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    script(tmp_path / "bin/systemctl", """#!/bin/sh
[ "$1" = show ] || exit 98
if [ -n "${OLD_NONCE:-}" ]; then
    printf 'ActiveState=active\nUnitFileState=enabled\n'
else
    printf 'ActiveState=inactive\nUnitFileState=disabled\n'
fi
""")
    script(tmp_path / "bin/curl", r'''#!/bin/sh
case "$*" in
    *--noproxy*)
        [ "$1" = --disable ] && [ "$2" = --noproxy ] && [ "$3" = '*' ] || exit 98
        last=""
        for arg do last="$arg"; done
        case " $* " in *' --write-out %{stderr}%{http_code} '*) ;; *) exit 98 ;; esac
        case "$last" in
            "http://127.0.0.1:80/index.html")
                echo probe >> "$CALLS"
                if [ "$FAIL" = stale ] || { [ "$FAIL" = final-index ] && [ -f "$HOME/probe-nonce" ]; }; then
                    printf oldsite
                else
                    cat "$HOME/fluidd/index.html" || exit 1
                fi ;;
            "http://127.0.0.1:80/.katana-install")
                echo probe-config >> "$CALLS"
                site="$HOME/nginx/sites-enabled/fluidd"
                nonce=$(awk -F'"' '/location = \/[.]katana-install / {print $2}' "$site") || exit 1
                if [ -z "$nonce" ]; then
                    [ "$FAIL" != final-offline ] || exit 7
                    if [ "$FAIL" = final-stale ] || { [ "$FAIL" = final-delay ] && [ "$(grep -c '^probe-config$' "$CALLS")" = 2 ]; }; then
                        cat "$HOME/probe-nonce" || exit 1
                    else
                        cat "$HOME/fluidd/index.html" || exit 1
                    fi
                else
                    printf '%s' "$nonce" > "$HOME/probe-nonce"
                    case "$FAIL" in edit-*) printf '# local edit\n' > "$site" ;; esac
                    if [ "$FAIL" = stale-generation ] || { [ "$FAIL" = old-worker ] && [ "$(grep -c '^probe-config$' "$CALLS")" = 1 ]; }; then
                        [ "$nonce" != "$OLD_NONCE" ] || exit 98
                        nonce="$OLD_NONCE"
                    fi
                    [ "$FAIL" != edit-failed-probe ] || exit 7
                    printf '%s' "$nonce"
                fi
                ;;
            *) exit 98 ;;
        esac
        if [ "$FAIL" = redirect ]; then printf 301 >&2; else printf 200 >&2; fi
        exit 0 ;;
esac
echo curl >> "$CALLS"
cat "$FIXTURE" || exit 1
[ "$FAIL" != curl ]
''')
    script(tmp_path / "bin/sudo", f"#!{sys.executable}\n" + '''
import os, signal, sys, time
from pathlib import Path
a = sys.argv[1:]
assert a[:5] == ["-n", "--", "timeout", "-k", "10"] and a[5] == "120s"
cmd, args = a[6], a[7:]
root = Path(os.environ["HOME"])
assert all(root in Path(p).parents for p in args if p.startswith("/"))
calls = Path(os.environ["CALLS"])
with calls.open("a") as out:
    print(cmd, *args, file=out)
if os.environ["FAIL"] == "cancel-rollback" and (
    (cmd == "systemctl" and args[0] in ("reload", "stop")) or
    (cmd == "mv" and Path(args[-1]).name == "default" and Path(args[-2]).parent.name == ".katana-install-ui")
):
    os.kill(os.getppid(), signal.SIGTERM)
    time.sleep(.3)
if cmd == "mkdir":
    Path(args[-1]).mkdir()
    if os.environ["FAIL"] == "cancel-mkdir" and Path(args[-1]).name == ".katana-install-ui":
        os.kill(os.getppid(), signal.SIGTERM)
    if os.environ["FAIL"] == "cancel-group-mkdir" and Path(args[-1]).name == ".katana-install-ui":
        parent = os.getppid()
        assert os.getpgid(parent) == parent
        os.killpg(parent, signal.SIGTERM)
elif cmd == "rmdir":
    Path(args[-1]).rmdir()
elif cmd == "tee":
    Path(args[0]).write_bytes(sys.stdin.buffer.read())
elif cmd == "chmod":
    os.chmod(args[1], int(args[0], 8))
elif cmd == "cp":
    import shutil
    shutil.copy2(*args[-2:])
elif cmd == "mv":
    os.rename(*args[-2:])
    if os.environ["FAIL"] == "cancel-group-publish" and Path(args[-2]).name == "new-site":
        parent = os.getppid()
        assert os.getpgid(parent) == parent
        os.killpg(parent, signal.SIGTERM)
elif cmd == "ln":
    os.symlink(*args[-2:])
elif cmd == "rm" and args[0] == "-rf":
    import shutil
    shutil.rmtree(args[-1])
elif cmd == "rm":
    Path(args[-1]).unlink()
elif cmd == "nginx":
    assert args == ["-t", "-c", str(root / "nginx/nginx.conf")]
    if os.environ["FAIL"] == "nginx" and (root / "nginx/sites-enabled/fluidd").exists():
        print("fixture.conf:17: invalid directive", file=sys.stderr)
        sys.exit(1)
else:
    assert cmd == "systemctl" and args[1] == "nginx"
''')
    args = [*paths(env, "fluidd", pins), "--yes"]
    reinstall = failure in ("old-worker", "stale-generation")
    if reinstall:
        result(invoke(binary, dict(env, FAIL=""), *args), 0, "install_fluidd")
        previous = (nginx / "sites-available/fluidd").read_text()
        assert "/.katana-install" not in previous
        env["OLD_NONCE"] = (tmp_path / "probe-nonce").read_text()
        assert re.fullmatch(r"[0-9a-f]{32}", env["OLD_NONCE"])
        (tmp_path / "calls").unlink()
        if failure == "stale-generation":
            with zipfile.ZipFile(release, "w") as archive:
                archive.writestr("index.html", "second release")
            pins.write_text("fluidd fixture/repo ui.zip v2 " + hashlib.sha256(release.read_bytes()).hexdigest())
            env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
        else:
            args.append("--keep-installed")
    succeeds = failure in ("", "old-worker", "final-delay")
    proc = invoke(binary, env, *args)
    detail = result(proc, int(not succeeds), "install_fluidd")
    calls = (tmp_path / "calls").read_text().splitlines()
    if succeeds:
        assert "port 80" in detail and (tmp_path / "fluidd/index.html").read_text() == "fixture"
        assert calls.index("systemctl reload nginx") < calls.index("probe")
        assert calls.count("probe") == (3 if failure in ("old-worker", "final-delay") else 2)
    elif failure.startswith("edit-"):
        assert site.read_text() == "# local edit\n" and "nginx site changed" in detail
        assert calls.count("systemctl reload nginx") == 1
        assert not (nginx / "sites-enabled/fluidd").is_symlink()
        assert not (tmp_path / "fluidd").exists()
        if failure == "edit-failed-probe":
            backup = nginx / ".katana-install-ui/old-site"
            assert str(backup.parent) in detail and backup.read_bytes() == b"# local disabled site\n"
    elif failure.startswith("final-"):
        assert calls.count("probe") == 6 and calls.count("systemctl reload nginx") == 2
        assert "restored" in detail
        if failure == "final-stale":
            assert site.read_bytes() == b"# local disabled site\n"
        else:
            assert not site.exists()
        assert not (nginx / "sites-enabled/fluidd").is_symlink()
        assert not (tmp_path / "fluidd").exists()
    elif failure == "stale-generation":
        assert "expected index.html" in detail and "restored" in detail
        assert calls.count("probe") == calls.count("probe-config") == 5
        assert calls.count("curl") == 1 and calls.count("systemctl reload nginx") == 2
        assert (nginx / "sites-enabled/fluidd").read_text() == previous
        assert (tmp_path / "fluidd/index.html").read_bytes() == b"fixture"
    elif failure == "cancel-group-publish":
        assert site.read_bytes() == b"# local disabled site\n"
        assert not (nginx / "sites-enabled/fluidd").is_symlink()
        assert not (nginx / ".katana-install-ui").exists() and not (tmp_path / "fluidd").exists()
        assert "cancelled" in detail and "restored" in detail
    elif failure == "cancel-rollback":
        assert "cancelled" in detail and "restored to its previous state" in detail
        assert (nginx / "sites-enabled/default").readlink() == default
        assert not (nginx / "sites-enabled/fluidd").is_symlink()
        assert not (nginx / "sites-available/fluidd").exists()
        assert calls.index("systemctl stop nginx") < calls.index("systemctl disable nginx")
        assert not (nginx / ".katana-install-ui").exists() and not (tmp_path / "fluidd").exists()
    else:
        assert not (tmp_path / "fluidd").exists()
        assert list((nginx / "sites-enabled").iterdir()) == []
        assert list((nginx / "sites-available").iterdir()) == []
        if failure == "curl":
            assert calls == ["curl"] and "download failed" in detail
        elif failure in ("cancel-mkdir", "cancel-group-mkdir"):
            assert "cancelled" in detail
            assert calls[-1] == f"rmdir -- {nginx / '.katana-install-ui'}"
            assert not (nginx / ".katana-install-ui").exists()
            result(invoke(binary, dict(env, FAIL=""), *args), 0, "install_fluidd")
        elif failure in ("stale", "redirect"):
            assert "expected index.html on port 80" in detail and "restored" in detail
            assert calls.index("systemctl reload nginx") < calls.index("probe") < calls.index("systemctl stop nginx")
        else:
            assert "fixture.conf:17: invalid directive" in proc.stderr
            assert "fixture.conf:17" not in proc.stdout
            assert "restored" in detail and all("systemctl" not in line for line in calls)


@pytest.mark.parametrize("pin", ["v1 -", "- release", "v1 release"])
def test_mirror_cannot_supply_a_missing_pin(tmp_path, env, binary, pin):
    pins = tmp_path / "ui_versions.conf"
    pins.write_text(f"mainsail fixture/repo ui.zip {pin}\n")
    proc = invoke(binary, env, *paths(env, pins=pins), "--mirror-url", "file:///unused", "--dry-run")
    result(proc, 1, "plan_mainsail")
    assert not (tmp_path / "calls").exists()


@pytest.mark.parametrize("stalled", ["archive", "checksum"])
def test_stalled_release_transfers_are_bounded_and_cleaned_up(binary, env, tmp_path, stalled):
    nginx = tmp_path / "nginx"
    nginx.mkdir()
    (nginx / "nginx.conf").write_text("events {} http { include sites-enabled/*; }")
    pins = tmp_path / "pins"
    pins.write_text("fluidd fixture/repo ui.zip v1 release\n")
    env["STALLED"] = stalled
    script(tmp_path / "bin/curl", f"#!{sys.executable}\n" + """
import json, os, sys
args = sys.argv[1:]
asset = "checksum" if args[-1].endswith(".sha256") else "archive"
with open(os.environ["CALLS"], "a") as out:
    print(json.dumps([asset, args]), file=out)
sys.stdout.buffer.write(b"partial transfer")
sys.exit(28 if asset == os.environ["STALLED"] else 0)
""")
    detail = result(invoke(binary, env, *paths(env, "fluidd", pins), "--yes"), 1, "install_fluidd")
    calls = [json.loads(line) for line in (tmp_path / "calls").read_text().splitlines()]
    assert [asset for asset, _ in calls] == (["archive", "checksum"] if stalled == "checksum" else ["archive"])
    for _, args in calls:
        for option in ("--connect-timeout", "--max-time", "--speed-limit", "--speed-time"):
            assert int(args[args.index(option) + 1]) > 0
    assert "download failed" in detail and "28" in detail
    assert not list(tmp_path.glob(".katana-web-*")) and not (tmp_path / "fluidd").exists()
