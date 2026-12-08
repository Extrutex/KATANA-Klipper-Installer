"""Release CLI and Bash bridge contracts for install-klipper / install-moonraker.

Every host tool the installer could reach (sudo, apt-get, git, virtualenv,
pip, systemctl, journalctl) is a recording stub on PATH; destinations are
temporary directories. No network, systemd or real system path is used.
"""
import getpass
import json
import os
import resource
import signal
from pathlib import Path
import shutil
import shlex
import subprocess
import time

import pytest

ROOT = Path(__file__).resolve().parents[1]
USER = getpass.getuser()
RECORD = 'printf "%s\\n" "$(basename "$0") $*" >> "$CALLS"\n'


@pytest.fixture
def binary():
    selected = os.environ.get("KATANA_RUST_BIN")
    if not selected:
        pytest.skip("set KATANA_RUST_BIN to run the core installer contract")
    assert Path(selected).is_absolute() and os.access(selected, os.X_OK)
    return selected


def script(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)
    return path


@pytest.fixture
def host(tmp_path):
    root = tmp_path.resolve()
    tools = root / "bin"
    tools.mkdir()
    (root / "home").mkdir()
    (root / "systemd").mkdir()
    # sudo runs the command unprivileged so file effects stay in the fixture.
    # The privileged deadline is enforced by timeout(1) under sudo.
    script(tools / "sudo", RECORD + 'while [ "$1" = -n ] || [ "$1" = -- ]; do shift; done\n'
           '[ "$1 $2 $3" = "timeout -k 10" ] || exit 97\nshift 4\nexec "$@"\n')
    script(tools / "apt-get", RECORD + 'exit "${APT_RC:-0}"\n')
    script(tools / "ip", RECORD + 'echo "[]"\n')
    script(tools / "journalctl", RECORD + 'echo "moonraker[42]: fixture failure"\n')
    (root / "etc/systemd").mkdir(parents=True)
    (root / "etc/systemd/system").symlink_to(root / "systemd")
    script(tools / "systemd-path", '[ "$1" = system-configuration ] && echo "$HOME/../etc"\n')
    script(tools / "systemctl", RECORD + """case "$1 $2" in
  show*) for service do :; done
         unit="${HOME%/*}/systemd/$service.service"
         if [ -f "$unit" ] || { [ ! -x "${unit%/*}" ] && [ -f "$HOME/reloaded" ]; }; then
             printf 'LoadState=loaded\\nActiveState=inactive\\nUnitFileState=disabled\\nFragmentPath=%s\\n' "$unit"
             exit 0
         fi
         printf 'LoadState=not-found\\nActiveState=inactive\\nUnitFileState=\\n'; exit 4 ;;
  daemon-reload*) touch "$HOME/reloaded" ;;
  "is-active --quiet") exit "${ACTIVE_RC:-0}" ;;
  is-active*) echo inactive; exit 3 ;;
  is-enabled*) echo not-found; exit 1 ;;
esac
exit 0
""")
    script(tools / "git", RECORD + """[ "${GIT_RC:-0}" = 0 ] || exit "$GIT_RC"
for dest; do :; done
mkdir -p "$dest/klippy" "$dest/moonraker" "$dest/scripts"
: > "$dest/klippy/klippy.py"; : > "$dest/moonraker/moonraker.py"
: > "$dest/scripts/klippy-requirements.txt"; : > "$dest/scripts/moonraker-requirements.txt"
echo "cloned into $dest"
""")
    script(tools / "virtualenv", RECORD + """for dest; do :; done
mkdir -p "$dest/bin"
printf '#!/bin/sh\\nprintf "%%s\\\\n" "python $*" >> "$CALLS"\\nexit "${PIP_RC:-0}"\\n' > "$dest/bin/python"
chmod 755 "$dest/bin/python"
""")
    env = dict(os.environ, HOME=str(root / "home"), KATANA_NONINTERACTIVE="1",
               KATANA_ALLOW_DESTRUCTIVE="", CALLS=str(root / "calls"),
               PATH=str(tools) + os.pathsep + os.environ["PATH"])
    return root, env


def args(root, component, *extra):
    result = ["--home", str(root / "home"), "--data-dir", str(root / "home/printer_data"),
              "--service", component, "--user", USER, "--systemd-dir", str(root / "systemd"),
              "--log-file", str(root / "install.log")]
    if component == "moonraker":
        result += ["--port", "7125", "--polkit-dir", str(root / "polkit")]
    return result + list(extra)


def invoke(binary, env, component, *argv, timeout=30):
    return subprocess.run([binary, "install-" + component, "--json", *argv], env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)


def result(proc, code, name):
    assert proc.returncode == code, (proc.stderr, proc.stdout)
    report = json.loads(proc.stdout)
    assert report["ready"] is (code == 0)
    assert report["fatal_checks"] == ([] if code == 0 else [name])
    check, = report["checks"]
    assert check["name"] == name and check["ok"] is (code == 0) and check["fatal"] is (code == 1)
    return check["detail"]


def tree(root):
    return sorted(p.relative_to(root) for p in root.rglob("*"))


def calls(root):
    path = root / "calls"
    return path.read_text().splitlines() if path.exists() else []


@pytest.mark.parametrize("component", ["klipper", "moonraker"])
def test_plan_only_reads_service_state(binary, host, component):
    root, env = host
    before = tree(root)
    detail = result(invoke(binary, env, component, *args(root, component), "--dry-run"), 0,
                    "plan_" + component)
    assert detail.startswith("Plan: clone ") and f"{component}.service" in detail
    assert tree(root) == sorted(before + [Path("calls")])
    expected = [f"systemctl show --all --property=LoadState,UnitFileState,ActiveState,FragmentPath {component}"]
    if component == "moonraker":
        expected.append("ip -j -4 route show default")
        assert "localhost only (no IPv4 default route)" in detail
    assert calls(root) == expected


@pytest.mark.parametrize("argv", [[], ["--home", "relative"], ["--port", "7125"], ["--network"],
                                  ["--service", "a b"], ["--json", "--json"]])
def test_usage_errors_exit_2_without_report(binary, host, argv):
    root, env = host
    base = args(root, "klipper") if argv and argv[0] in ("--port", "--json", "--network") else []
    if argv and argv[0] in ("--home", "--service"):
        base = args(root, "klipper")
        i = base.index(argv[0])
        base[i + 1] = argv[1]
        argv = []
    proc = invoke(binary, env, "klipper", *base, *argv)
    assert proc.returncode == 2 and proc.stdout == "" and "usage:" in proc.stderr
    assert calls(root) == []


def test_apply_requires_yes(binary, host):
    root, env = host
    detail = result(invoke(binary, env, "klipper", *args(root, "klipper")), 1, "install_klipper")
    assert detail == "installation requires --yes"
    assert calls(root) == [] and not (root / "install.log").exists()


def test_changed_unit_requires_overwrite_consent(binary, host):
    root, env = host
    unit = root / "systemd/klipper.service"
    unit.write_text("[Service]\nExecStart=/opt/other\n")
    for argv in (["--dry-run"], ["--yes"]):
        detail = result(invoke(binary, env, "klipper", *args(root, "klipper"), *argv), 1,
                        "plan_klipper" if argv == ["--dry-run"] else "install_klipper")
        assert "KATANA_ALLOW_DESTRUCTIVE=overwrite" in detail
    assert calls(root) == [] and unit.read_text() == "[Service]\nExecStart=/opt/other\n"
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    detail = result(invoke(binary, env, "klipper", *args(root, "klipper"), "--dry-run"), 0, "plan_klipper")
    assert f"replace {unit}" in detail


def test_klipper_apply_through_real_processes(binary, host):
    root, env = host
    detail = result(invoke(binary, env, "klipper", *args(root, "klipper"), "--yes"), 0, "install_klipper")
    assert detail.startswith("Klipper instance 'klipper' ready")
    home = root / "home"
    unit = (root / "systemd/klipper.service").read_text()
    assert f"User={USER}\n" in unit and f"{home}/klipper/klippy/klippy.py" in unit
    assert oct((root / "systemd/klipper.service").stat().st_mode & 0o777) == "0o644"
    assert (home / "printer_data/config/printer.cfg").read_text().startswith("[stepper_x]\n")
    assert (home / "klipper/klippy/klippy.py").is_file()
    recorded = calls(root)
    package_calls = [c.split() for c in recorded if c.startswith("sudo ") and "apt-get" in c]
    assert len(package_calls) == 2
    for call, action in zip(package_calls, ["update", "install"]):
        assert call[:6] == ["sudo", "-n", "--", "timeout", "-k", "10"]
        assert call[7:10] == ["env", "DEBIAN_FRONTEND=noninteractive", "apt-get"]
        assert action in call and "DPkg::Lock::Timeout=60" in call
        for option in ("--force-confdef", "--force-confold"):
            assert call[call.index("Dpkg::Options::=" + option) - 1] == "-o"
    assert any(c.startswith("git -c http.lowSpeedLimit=1000") for c in recorded)
    assert any(c.startswith("python -m pip install") for c in recorded)
    assert recorded[-1] == "systemctl restart klipper"
    log = (root / "install.log").read_text()
    assert "cloned into" in log and "katana: cloning Klipper" in log


def test_failed_clone_is_fatal_and_leaves_no_checkout(binary, host):
    root, env = host
    env["GIT_RC"] = "128"
    detail = result(invoke(binary, env, "klipper", *args(root, "klipper"), "--yes"), 1, "install_klipper")
    assert "cloning https://github.com/Klipper3d/klipper.git failed" in detail
    assert sorted(p.name for p in (root / "home").iterdir()) == []
    assert not any(c.startswith("virtualenv") or c.startswith("sudo ") and "systemctl" in c for c in calls(root))


def test_failed_requirements_remove_the_new_virtualenv(binary, host):
    root, env = host
    env["PIP_RC"] = "1"
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker"), "--yes"), 1,
                    "install_moonraker")
    assert "cannot bootstrap pip/setuptools/wheel" in detail
    assert not (root / "home/moonraker-env").exists()
    assert not (root / "systemd/moonraker.service").exists()


def test_moonraker_apply_writes_config_unit_and_polkit(binary, host):
    root, env = host
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker"), "--yes"), 0,
                    "install_moonraker")
    assert detail.startswith("Moonraker 'moonraker' is running on port 7125")
    conf = (root / "home/printer_data/config/moonraker.conf").read_text()
    assert "port = 7125\n" in conf
    assert f'subject.user == "{USER}"' in (root / "polkit/rules.d/moonraker.rules").read_text()
    assert f"Identity=unix-user:{USER}\n" in (
        root / "polkit/localauthority/50-local.d/moonraker.pkla").read_text()
    assert (root / "home/printer_data/systemd").is_dir()


def test_moonraker_health_failure_rolls_back_and_reports_journal(binary, host):
    root, env = host
    env["ACTIVE_RC"] = "3"
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker"), "--yes", timeout=90), 1,
                    "install_moonraker")
    assert "did not stay active for 3 s within 15 s" in detail and "fixture failure" in detail
    assert "restored" in detail
    assert not (root / "systemd/moonraker.service").exists()
    assert not (root / "polkit/rules.d/moonraker.rules").exists()
    assert calls(root)[-1] == "systemctl daemon-reload"


# ---------------------------------------------------------------- Bash bridge

def fake_binary(home, name, code=0, raw=None):
    report = {"ready": code == 0, "fatal_checks": [] if code == 0 else [name],
              "checks": [{"name": name, "ok": code == 0, "fatal": code != 0, "detail": "fixture result"}]}
    if code == 0 and name in ("install_moonraker", "plan_moonraker"):
        report["checks"][0]["trusted_clients"] = ["127.0.0.1", "::1"]
    path = home / "fake katana"
    output = json.dumps(report) if raw is None else raw
    path.write_text("#!/bin/bash\nprintf '%s\\n' \"$@\" >> \"$HOME/rust-args\"\n"
                    'printf "%s\\n" "$KATANA_ALLOW_DESTRUCTIVE" >> "$HOME/rust-consent"\n'
                    f"printf '%s\\n' {shlex.quote(output)}\nexit {code}\n")
    path.chmod(0o755)
    return path


def bash(root, code, selected=None, extra_env=None):
    home = root / "home"
    env = dict(os.environ, HOME=str(home), KATANA_ROOT=str(ROOT), LOG_FILE=str(root / "katana.log"),
               KATANA_SYSTEMD_DIR=str(root / "systemd"), KATANA_POLKIT_DIR=str(root / "polkit"),
               KATANA_NGINX_DIR=str(root / "nginx"), KATANA_NONINTERACTIVE="1")
    env["PATH"] = str(root / "bin") + os.pathsep + env["PATH"]
    env.pop("KATANA_RUST_BIN", None)
    env.pop("KATANA_ALLOW_DESTRUCTIVE", None)
    if selected is not None:
        env["KATANA_RUST_BIN"] = str(selected)
    env.update(extra_env or {})
    prelude = r'''
set -euo pipefail
source "$KATANA_ROOT/core/interaction.sh"
source "$KATANA_ROOT/core/env_check.sh"
source "$KATANA_ROOT/core/service_manager.sh"
source "$KATANA_ROOT/modules/engine/install_klipper.sh"
source "$KATANA_ROOT/core/headless.sh"
log_info() { printf 'INFO %s\n' "$*" >&2; }
log_warn() { printf 'WARN %s\n' "$*" >&2; }
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_success() { printf 'OK %s\n' "$*" >&2; }
draw_header() { :; }
katana_pause() { :; }
wait_for_apt_lock() { :; }
exec_silent() { echo "bash-path $1" >> "$HOME/bash-calls"; return 0; }
sudo() { echo "bash-sudo $*" >> "$HOME/bash-calls"; return 0; }
'''
    return subprocess.run(["bash", "-c", prelude + code], env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=60)


@pytest.fixture
def sandbox(tmp_path):
    root = tmp_path.resolve()
    (root / "home").mkdir()
    (root / "systemd").mkdir()
    tools = root / "bin"
    tools.mkdir()
    script(tools / "ip", 'echo "[]"\n')
    script(tools / "sudo", '[ "$*" = "-n -k -- timeout -k 10 5s true" ]\n')
    script(tools / "systemctl", """[ "$1" = show ] || exit 98
printf 'LoadState=not-found\\nActiveState=inactive\\nUnitFileState=\\n'
exit 4
""")
    return root


def lines(path):
    return path.read_text().splitlines() if path.exists() else []


def test_bridge_passes_explicit_klipper_arguments_and_never_falls_back(sandbox):
    home = sandbox / "home"
    proc = bash(sandbox, 'do_install_klipper Standard "$HOME/printer_data_2" klipper-2',
                fake_binary(home, "install_klipper"))
    assert proc.returncode == 0, proc.stderr
    assert "fixture result" in proc.stdout
    assert lines(home / "rust-args") == [
        "install-klipper", "--home", str(home), "--data-dir", str(home / "printer_data_2"),
        "--service", "klipper-2", "--user", USER, "--systemd-dir", str(sandbox / "systemd"),
        "--log-file", str(sandbox / "katana.log"), "--json", "--yes"]
    assert lines(home / "rust-consent") == [""]
    assert not (home / "bash-calls").exists()


@pytest.mark.parametrize("command", ["do_install_moonraker", "run_headless_install minimal none 1 0"])
def test_old_binary_rejects_policy_before_host_changes(sandbox, command):
    home = sandbox / "home"
    old = script(home / "old-katana", """
for arg do
    if [ "$arg" = --require-private-on-link ]; then
        echo 'unknown option: --require-private-on-link' >&2
        exit 2
    fi
done
touch "$HOME/mutated"
echo '{"ready":true,"fatal_checks":[],"checks":[{"name":"install_moonraker","ok":true,"fatal":false,"detail":"installed"}]}'
""")
    proc = bash(sandbox, command, old)
    assert proc.returncode != 0 and "unknown option: --require-private-on-link" in proc.stderr
    assert not (home / "mutated").exists() and not (home / "bash-calls").exists()


def test_moonraker_bridge_rejects_success_without_trust(sandbox):
    report = {"ready": True, "fatal_checks": [], "checks": [
        {"name": "install_moonraker", "ok": True, "fatal": False, "detail": "installed"}]}
    proc = bash(sandbox, "do_install_moonraker",
                fake_binary(sandbox / "home", "install_moonraker", raw=json.dumps(report)))
    assert proc.returncode == 1 and "missing Moonraker trusted clients" in proc.stderr


def test_moonraker_bridge_forwards_trusted_clients(sandbox):
    home = sandbox / "home"
    proc = bash(sandbox, "KATANA_TRUSTED_CLIENTS=192.0.2.0/24 do_install_moonraker",
                fake_binary(home, "install_moonraker"))
    assert proc.returncode == 0, proc.stderr
    argv = lines(home / "rust-args")
    assert argv[argv.index("--trusted-clients") + 1] == "192.0.2.0/24"


def test_bridge_passes_moonraker_port_and_polkit_dir(sandbox):
    home = sandbox / "home"
    proc = bash(sandbox, "do_install_moonraker", fake_binary(home, "install_moonraker"))
    assert proc.returncode == 0, proc.stderr
    argv = lines(home / "rust-args")
    assert argv[:3] == ["install-moonraker", "--home", str(home)]
    assert argv[-7:] == ["--json", "--require-private-on-link", "--port", "7125", "--polkit-dir", str(sandbox / "polkit"), "--yes"]
    assert argv[argv.index("--data-dir") + 1] == str(home / "printer_data")
    assert not (home / "bash-calls").exists()


@pytest.mark.parametrize("code,raw,name", [(1, None, "install_klipper"), (2, "usage", None),
                                           (0, "not json", None), (0, None, "plan_klipper"),
                                           (1, None, "install_moonraker")])
def test_bridge_failure_or_invalid_report_is_final(sandbox, code, raw, name):
    home = sandbox / "home"
    proc = bash(sandbox, "do_install_klipper", fake_binary(home, name or "x", code, raw))
    assert proc.returncode == 1
    assert len(lines(home / "rust-args")) > 0 and not (home / "bash-calls").exists()


def test_bridge_refuses_variants_and_relative_binaries(sandbox):
    home = sandbox / "home"
    selected = fake_binary(home, "install_klipper")
    proc = bash(sandbox, "do_install_klipper Kalico", selected)
    assert proc.returncode == 1 and "Standard" in proc.stderr
    proc = bash(sandbox, "do_install_moonraker", "relative/katana")
    assert proc.returncode == 1 and "absolute executable" in proc.stderr
    assert not (home / "rust-args").exists() and not (home / "bash-calls").exists()


def test_unset_binary_keeps_the_bash_installer(sandbox):
    home = sandbox / "home"
    proc = bash(sandbox, "install_service_from_template() { echo unit >> \"$HOME/bash-calls\"; }\n"
                "do_install_klipper")
    assert proc.returncode == 0, proc.stderr
    assert "bash-path Cloning Klipper" in lines(home / "bash-calls")


@pytest.mark.parametrize("approve", [False, True])
def test_menu_offers_overwrite_only_when_it_makes_the_plan_viable(sandbox, binary, approve):
    home = sandbox / "home"
    unit = sandbox / "systemd/klipper.service"
    unit.write_text("customised unit\n")
    wrapper = home / "record-apply"
    wrapper.write_text("#!/bin/sh\n" + 'for arg do if [ "$arg" = --dry-run ]; then exec '
                       + shlex.quote(binary) + ' "$@"; fi; done\n'
                       + 'echo "$KATANA_ALLOW_DESTRUCTIVE" > "$HOME/applied"\n'
                       + """echo '{"ready":true,"fatal_checks":[],"checks":[{"name":"install_klipper","ok":true,"fatal":false,"detail":"fixture"}]}'\n""")
    wrapper.chmod(0o755)
    prompt = 'katana_confirm_destructive() { echo "$2" >> "$HOME/prompts"; return %d; }' % (0 if approve else 1)
    proc = bash(sandbox, "katana_is_interactive() { return 0; }\n" + prompt + "\ndo_install_klipper", wrapper)
    assert proc.returncode == (0 if approve else 1), proc.stderr
    assert lines(home / "prompts") == ["overwrite"]
    assert lines(home / "applied") == (["overwrite"] if approve else [])
    assert unit.read_text() == "customised unit\n"
    # A refusal that consent cannot fix is reported without a prompt.
    (home / "prompts").unlink()
    (home / "klippy-env").mkdir()
    proc = bash(sandbox, "katana_is_interactive() { return 0; }\n" + prompt + "\ndo_install_klipper", wrapper)
    assert proc.returncode == 1 and "has no bin/python" in proc.stderr
    assert not (home / "prompts").exists()


def test_headless_plan_and_preflight_stop_before_any_step(sandbox, binary):
    home = sandbox / "home"
    (sandbox / "systemd/moonraker.service").write_text("customised unit\n")
    plan = bash(sandbox, "headless_print_plan minimal none", binary)
    assert plan.returncode == 1, plan.stderr
    out = plan.stdout.splitlines()
    assert "    1. klipper" in out
    assert any(l.startswith("    2. moonraker   BLOCKED: replacing ") and
               l.endswith("requires KATANA_ALLOW_DESTRUCTIVE=overwrite") for l in out), out
    proc = bash(sandbox, 'check_environment() { echo preflight >> "$HOME/bash-calls"; }\n'
                "run_headless_install minimal none 1 0", binary)
    assert proc.returncode == 1
    assert "step 'moonraker' is BLOCKED" in proc.stderr and "nothing installed" in proc.stderr
    assert not (home / "bash-calls").exists() and not (home / "klipper").exists()
    allowed = bash(sandbox, "headless_print_plan minimal none", binary,
                   {"KATANA_ALLOW_DESTRUCTIVE": "overwrite"})
    assert allowed.returncode == 0, allowed.stdout


def state_stub(root, body):
    script(root / "bin/systemctl", RECORD + body)


@pytest.mark.parametrize("old", [None, "custom rule\n", "identical"])
def test_system_file_changed_during_provisioning_is_preserved(binary, host, old):
    root, env = host
    rule = root / "polkit/rules.d/moonraker.rules"
    rule.parent.mkdir(parents=True)
    if old is not None:
        template = ROOT / "rust/katana/src/install_klipper/templates/moonraker.rules"
        rule.write_text(template.read_text().replace("{{USER}}", USER) if old == "identical" else old)
    env.update(RULE=str(rule), KATANA_ALLOW_DESTRUCTIVE="overwrite")
    script(root / "bin/apt-get", RECORD + 'echo "concurrent edit" > "$RULE"\n')
    result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 1, "install_moonraker")
    assert rule.read_text() == "concurrent edit\n"
    assert not (root / "systemd/moonraker.service").exists()
    assert not Path(str(rule) + ".katana-bak").exists()


def test_create_loses_publication_race_without_removing_winner(binary, host):
    root, env = host
    unit = root / "systemd/klipper.service"
    real_link = shlex.quote(shutil.which("link"))
    script(root / "bin/link", f'echo "concurrent unit" > "$2"\nexec {real_link} "$@"\n')
    result(invoke(binary, env, "klipper", *args(root, "klipper", "--yes")), 1, "install_klipper")
    assert unit.read_text() == "concurrent unit\n"


def allow_fixture_sudo_in(root, env, private):
    env["PRIVATE"] = str(private)
    sudo = root / "bin/sudo"
    prelude = sudo.read_text().split('exec "$@"', 1)[0]
    sudo.write_text(prelude + 'chmod 700 "$PRIVATE" || exit 1\n'
                    'trap \'chmod 000 "$PRIVATE"\' EXIT\n"$@"\n')


@pytest.mark.parametrize("deny", [False, True])
def test_private_polkit_intermediate_directory(binary, host, deny):
    if os.geteuid() == 0:
        pytest.skip("permission denial needs an ordinary account")
    root, env = host
    private = root / "polkit/localauthority"
    leaf = private / "50-local.d"
    leaf.mkdir(parents=True)
    rule = leaf / "moonraker.pkla"
    rule.write_text("operator rule\n")
    if deny:
        script(root / "bin/sudo", RECORD + "exit 1\n")
    else:
        allow_fixture_sudo_in(root, env, private)
    # For denied inspection isolate the file probe behind a private leaf.
    barrier = leaf if deny else private
    barrier.chmod(0)
    try:
        proc = invoke(binary, env, "moonraker", *args(root, "moonraker", "--dry-run"))
        detail = result(proc, 1, "plan_moonraker")
        if deny:
            assert "inspect" in detail and "overwrite" not in detail
        else:
            assert str(rule) in detail and "requires KATANA_ALLOW_DESTRUCTIVE=overwrite" in detail
            env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
            result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 0, "install_moonraker")
            assert not any(c.startswith("sudo ") and "mkdir" in c and str(leaf) in c
                           for c in calls(root))
    finally:
        barrier.chmod(0o700)


@pytest.mark.parametrize("component", ["klipper", "moonraker"])
@pytest.mark.parametrize("target", ["printer.cfg", "moonraker.conf", "checkout"])
def test_log_alias_is_rejected_before_open(binary, host, component, target):
    root, env = host
    config = root / "home/printer_data/config"
    config.mkdir(parents=True)
    checkout = root / "home" / component
    entry = "klippy/klippy.py" if component == "klipper" else "moonraker/moonraker.py"
    requirements = "klippy" if component == "klipper" else "moonraker"
    for filename in (entry, f"scripts/{requirements}-requirements.txt"):
        file = checkout / filename
        file.parent.mkdir(parents=True)
        file.touch()
    alias = root / "alias"
    alias.symlink_to(checkout if target == "checkout" else config, target_is_directory=True)
    path = alias / ("install.log" if target == "checkout" else target)
    if target != "checkout":
        path.write_text("operator configuration\n")
    argv = args(root, component)
    argv[argv.index("--log-file") + 1] = str(path)
    for mode in ("--dry-run", "--yes"):
        proc = invoke(binary, env, component, *argv, mode)
        assert proc.returncode != 0 and "log-file" in (proc.stdout + proc.stderr)
    if target == "checkout":
        assert not path.exists()
    else:
        assert path.read_text() == "operator configuration\n"


def test_separate_log_in_instance_directory_is_allowed(binary, host):
    root, env = host
    data = root / "home/printer_data"
    data.mkdir()
    argv = args(root, "klipper")
    argv[argv.index("--log-file") + 1] = str(data / "install.log")
    result(invoke(binary, env, "klipper", *argv, "--yes"), 0, "install_klipper")
    assert "installing Klipper" in (data / "install.log").read_text()


def test_missing_local_unit_must_not_shadow_vendor_service(binary, host):
    root, env = host
    state_stub(root, """case "$1" in
  show) printf 'LoadState=loaded\\nUnitFileState=enabled\\nActiveState=active\\nFragmentPath=/usr/lib/systemd/system/klipper.service\\n' ;;
  is-enabled) echo enabled ;;
  is-active) echo active ;;
esac
""")
    for mode, name in [("--dry-run", "plan_klipper"), ("--yes", "install_klipper")]:
        detail = result(invoke(binary, env, "klipper", *args(root, "klipper", mode)), 1, name)
        assert "klipper" in detail and "shadow" in detail
    assert not any("apt-get" in c for c in calls(root))


@pytest.mark.parametrize("privileged_read", [False, True])
def test_restore_uses_private_binary_backup(binary, host, privileged_read):
    if privileged_read and os.geteuid() == 0:
        pytest.skip("permission denial needs an ordinary account")
    root, env = host
    unit = root / "systemd/klipper.service"
    original = bytes(range(256)) * 300
    unit.write_bytes(original)
    unit.chmod(0o600)
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    ctl = root / "bin/systemctl"
    ctl.write_text(ctl.read_text().replace('case "$1 $2"', '[ "$1" != enable ] || exit 1\ncase "$1 $2"'))
    if privileged_read:
        allow_fixture_sudo_in(root, env, unit.parent)
        unit.parent.chmod(0)
    try:
        detail = result(invoke(binary, env, "klipper", *args(root, "klipper", "--yes")), 1, "install_klipper")
        assert "could not enable" in detail and "rollback incomplete" not in detail
    finally:
        unit.parent.chmod(0o700)
    assert unit.read_bytes() == original and unit.stat().st_mode & 0o777 == 0o600


def test_config_write_failure_keeps_original_at_live_path(binary, host):
    root, env = host
    conf = root / "home/printer_data/config/moonraker.conf"
    conf.parent.mkdir(parents=True)
    conf.write_bytes(b"broken original\n")
    argv = args(root, "moonraker", "--yes")
    argv[argv.index("--log-file") + 1] = os.devnull
    env["CALLS"] = os.devnull

    # Limit regular-file writes in this child only. The generated Moonraker
    # config exceeds the limit, while the stub checkout and virtualenv fit.
    def limit_file_size():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (256, 256))

    proc = subprocess.run([binary, "install-moonraker", "--json", *argv], env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          preexec_fn=limit_file_size, timeout=30)
    detail = result(proc, 1, "install_moonraker")
    assert "File too large" in detail
    assert conf.read_bytes() == b"broken original\n" and list(conf.parent.iterdir()) == [conf]


@pytest.mark.parametrize("failure", ["bus", "failed-query", "enablement", "activity"])
def test_unknown_service_state_precedes_config_swap_and_provisioning(binary, host, failure):
    root, env = host
    unit = root / "systemd/moonraker.service"
    unit.write_text("previous unit\n")
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    conf = root / "home/printer_data/config/moonraker.conf"
    conf.parent.mkdir(parents=True)
    conf.write_text("broken original\n")
    enabled = "unfamiliar" if failure == "enablement" else "enabled"
    active = "unfamiliar" if failure == "activity" else "active"
    reply = f"echo LoadState=loaded; echo UnitFileState={enabled}; echo ActiveState={active}\n"
    reply += 'echo "FragmentPath=${HOME%/*}/systemd/moonraker.service"\n'
    state_stub(root, "exit 1\n" if failure == "bus" else reply + ("exit 1\n" if failure == "failed-query" else "exit 0\n"))
    result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 1, "install_moonraker")
    assert conf.read_text() == "broken original\n" and list(conf.parent.iterdir()) == [conf]
    assert not (root / "install.log").exists()
    assert not any("apt-get" in c for c in calls(root))


def test_failed_restart_of_active_moonraker_is_fatal(binary, host):
    root, env = host
    unit = root / "systemd/moonraker.service"
    unit.write_text("previous unit\n")
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    state_stub(root, """case "$1" in
  show) printf 'LoadState=loaded\\nActiveState=active\\nUnitFileState=enabled\\n'; echo "FragmentPath=${HOME%/*}/systemd/moonraker.service" ;;
  is-enabled) echo enabled ;;
  is-active) echo active ;;
  restart) exit 1 ;;
esac
""")
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 1, "install_moonraker")
    assert "restart" in detail and unit.read_text() == "previous unit\n"
    assert "systemctl is-active --quiet moonraker" not in calls(root)


def ctl_hook(root, body):
    ctl = root / "bin/systemctl"
    ctl.write_text(ctl.read_text().replace('case "$1 $2"', body + '\ncase "$1 $2"'))


@pytest.mark.parametrize("sig", [signal.SIGINT, signal.SIGTERM])
def test_cancel_reaps_provisioning_group(binary, host, sig):
    root, env = host
    # The descendant ignores TERM. Its delayed write must be impossible by
    # the time another install can acquire the home lock.
    script(root / "bin/virtualenv", RECORD + """
(trap '' TERM; echo ready > "$HOME/ready"; sleep 2; touch "$HOME/survived") &
wait
""")
    with subprocess.Popen([binary, "install-klipper", "--json", *args(root, "klipper", "--yes")],
                          env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as proc:
        deadline = time.monotonic() + 10
        while not (root / "home/ready").exists():
            assert time.monotonic() < deadline and proc.poll() is None
            time.sleep(.02)
        proc.send_signal(sig)
        stdout, stderr = proc.communicate(timeout=15)
    time.sleep(2.1)
    assert not (root / "home/survived").exists()
    assert proc.returncode == 1 and "cancelled" in stdout, (stdout, stderr)
    assert not (root / "home/klippy-env").exists()


def test_env_reservation_preserves_competing_directory(binary, host):
    root, env = host
    script(root / "bin/apt-get", 'mkdir -p "$HOME/klippy-env"; echo operator > "$HOME/klippy-env/keep"')
    env["PIP_RC"] = "1"
    result(invoke(binary, env, "klipper", *args(root, "klipper", "--yes")), 1, "install_klipper")
    assert (root / "home/klippy-env/keep").read_text() == "operator\n"
    assert not any(c.startswith("virtualenv ") for c in calls(root))


def test_config_repaired_during_provisioning(binary, host):
    root, env = host
    conf = root / "home/printer_data/config/moonraker.conf"
    conf.parent.mkdir(parents=True)
    conf.write_text("invalid original\n")
    fixed = "[server]\nport = 8132\n[authorization]\ntrusted_clients = 127.0.0.1\n"
    script(root / "bin/apt-get", f"printf %s {shlex.quote(fixed)} > {shlex.quote(str(conf))}")
    proc = invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes"))
    assert conf.read_text() == fixed and list(conf.parent.iterdir()) == [conf]
    assert proc.returncode == 1 and "changed during installation" in proc.stdout


@pytest.mark.parametrize("phase", ["preflight", "reload", "enable"])
def test_foreign_fragment_blocks_activation(binary, host, phase):
    root, env = host
    unit = root / "systemd/klipper.service"
    unit.write_text("previous unit\n")
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    when = {"preflight": "true", "reload": '[ -f "$HOME/reloaded" ]',
            "enable": '[ -f "$HOME/enabled" ]'}[phase]
    ctl_hook(root, f'''[ "$1" != enable ] || touch "$HOME/enabled"
if [ "$1" = show ] && {when}; then
    printf '%s\\n' LoadState=loaded UnitFileState=static ActiveState=inactive FragmentPath=/vendor/klipper.service
    exit 0
fi''')
    result(invoke(binary, env, "klipper", *args(root, "klipper", "--yes")), 1, "install_klipper")
    assert unit.read_text() == "previous unit\n"
    recorded = calls(root)
    assert not any(c in recorded for c in ("systemctl restart klipper", "systemctl stop klipper"))
    assert ("systemctl enable klipper" in recorded) == (phase == "enable")
    if phase == "preflight":
        assert not any("apt-get" in c for c in recorded)


@pytest.mark.parametrize("action", ["update", "install"])
def test_signal_killed_package_is_fatal(binary, host, action):
    root, env = host
    script(root / "bin/apt-get", RECORD + f'[ "$3" != "{action}" ] || kill -KILL $$\n')
    proc = invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes"))
    result(proc, 1, "install_moonraker")
    assert "signal" in proc.stdout and not (root / "home/moonraker").exists()


@pytest.mark.parametrize("prior", ["static", "enabled"])
def test_enable_rollback_preserves_only_prior_links(binary, host, prior):
    root, env = host
    unit = root / "systemd/moonraker.service"
    unit.write_text("[Install]\n" + ("WantedBy=old.target\n" if prior == "enabled" else ""))
    before = unit.parent / "old.target.wants" / unit.name
    if prior == "enabled":
        before.parent.mkdir()
        before.symlink_to("../moonraker.service")
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    link = unit.parent / "multi-user.target.wants" / unit.name
    ctl_hook(root, f'''case "$1" in
      show) printf '%s\\n' LoadState=loaded ActiveState=inactive UnitFileState={prior} "FragmentPath={unit}"; exit 0 ;;
      enable) mkdir -p "{link.parent}"; ln -s "{unit}" "{link}"; exit 1 ;;
    esac''')
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 1, "install_moonraker")
    assert "could not enable" in detail and "rollback incomplete" not in detail
    assert not link.is_symlink()
    assert before.is_symlink() == (prior == "enabled")


@pytest.mark.parametrize("component", ["klipper", "moonraker"])
def test_new_config_short_write_never_publishes(binary, host, component):
    root, env = host
    argv = args(root, component, "--yes")
    argv[argv.index("--log-file") + 1] = os.devnull
    env["CALLS"] = os.devnull

    def limit_file_size():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (256, 256))

    proc = subprocess.run([binary, "install-" + component, "--json", *argv], env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True,
                          preexec_fn=limit_file_size, timeout=30)
    assert "File too large" in result(proc, 1, "install_" + component)
    assert list((root / "home/printer_data/config").iterdir()) == []


@pytest.mark.parametrize("edited", [False, True])
def test_new_config_rollback_respects_edits(binary, host, edited):
    root, env = host
    conf = root / "home/printer_data/config/moonraker.conf"
    edit = f'echo operator > "{conf}"; ' if edited else ""
    ctl_hook(root, f'if [ "$1" = enable ]; then {edit}exit 1; fi')
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")), 1, "install_moonraker")
    if edited:
        assert conf.read_text() == "operator\n" and "rollback incomplete" in detail
    else:
        assert not conf.exists() and "restored" in detail


@pytest.mark.parametrize("directory", ["", "config", "logs", "comms", "gcodes", "systemd"])
def test_log_at_required_directory_refused_before_provisioning(binary, host, directory):
    root, env = host
    data = root / "home/printer_data"
    path = data / directory
    if directory:
        data.mkdir()
    argv = args(root, "moonraker")
    argv[argv.index("--log-file") + 1] = str(path)
    for mode in ("--dry-run", "--yes"):
        proc = invoke(binary, env, "moonraker", *argv, mode)
        assert proc.returncode == 1 and "log-file" in proc.stdout
    assert not path.exists() and calls(root) == []


def test_slow_active_queries_cannot_pass_after_deadline(binary, host):
    root, env = host
    ctl_hook(root, 'if [ "$1" = is-active ]; then [ -f "$HOME/first-poll" ] || touch "$HOME/first-poll"; trap "" TERM; sleep 5; exit 0; fi')
    script(root / "bin/journalctl", RECORD + 'touch "$HOME/health-expired"')
    proc = invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes"), timeout=40)
    detail = result(proc, 1, "install_moonraker")
    assert "did not stay active" in detail and not (root / "systemd/moonraker.service").exists()
    # The first poll starts after one second. Allow scheduling slack while
    # distinguishing the deadline from waiting for the full third query.
    assert (root / "home/health-expired").stat().st_mtime - (root / "home/first-poll").stat().st_mtime < 16.5


@pytest.mark.parametrize("destination", ["unit", "rule", "directory"])
def test_cancel_after_privileged_creation(binary, host, destination):
    root, env = host
    paths = {"unit": "systemd/moonraker.service", "rule": "polkit/rules.d/moonraker.rules",
             "directory": "polkit/rules.d"}
    env["INTERRUPT_AFTER"] = str(root / paths[destination])
    # Signal the installer from its direct child after the command succeeds,
    # then stay alive across a poll to exercise the ownership-recording gap.
    sudo = root / "bin/sudo"
    sudo.write_text(sudo.read_text().replace('exec "$@"', '''
for last do :; done
if [ "$last" = "$INTERRUPT_AFTER" ] && { [ "$1" = sh ] || [ "$1" = mkdir ]; }; then
    "$@" || exit $?
    kill -TERM "$PPID"
    sleep .25
    exit 0
fi
exec "$@"'''))
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")),
                    1, "install_moonraker")
    assert "cancelled" in detail and "rollback incomplete" not in detail
    assert not (root / "systemd/moonraker.service").exists()
    assert not (root / "polkit").exists()


def test_fifo_replacing_invalid_config_during_provisioning(binary, host):
    root, env = host
    conf = root / "home/printer_data/config/moonraker.conf"
    conf.parent.mkdir(parents=True)
    conf.write_text("invalid original\n")
    env["CONF"] = str(conf)
    script(root / "bin/apt-get", 'if [ "$3" = install ]; then rm "$CONF" && mkfifo "$CONF"; fi')
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes"), timeout=10),
                    1, "install_moonraker")
    assert "changed during installation" in detail and conf.is_fifo()
    assert list(conf.parent.iterdir()) == [conf]
    assert not (root / "systemd/moonraker.service").exists()


@pytest.mark.parametrize("status", [125, 126, 127])
def test_timeout_wrapper_launch_failure_is_fatal(binary, host, status):
    root, env = host
    sudo = root / "bin/sudo"
    sudo.write_text(sudo.read_text().replace("shift 4", ""))
    # Keep the real timeout boundary for command invocation errors. Inject
    # only 125, which denotes an internal failure of timeout itself.
    timeout = shlex.quote(shutil.which("timeout"))
    target = root / "apt-get"
    if status == 126:
        target.touch(mode=0o600)
    failure = "exit 125" if status == 125 else f'exec {timeout} "$1" "$2" "$3" {shlex.quote(str(target))}'
    script(root / "bin/timeout", RECORD + f'''
if [ "$6" = apt-get ] && [ "$9" = install ]; then
    {failure}
fi
exec {timeout} "$@"
''')
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")),
                    1, "install_moonraker")
    assert str(status) in detail and "apt-get" in detail
    assert any(line.startswith("timeout -k 10") for line in calls(root))
    assert not any(line.startswith(("git ", "virtualenv ", "python ")) for line in calls(root))


@pytest.mark.parametrize("failure", ["enable", "restart", "retarget"])
def test_enable_rollback_includes_also_unit(binary, host, failure):
    root, env = host
    units = root / "systemd"
    helper = units / "helper.service"
    helper.write_text("[Install]\nWantedBy=multi-user.target\n")
    dropin = units / "moonraker.service.d/also.conf"
    dropin.parent.mkdir()
    dropin.write_text("[Install]\nAlso=helper.service\n")
    wants = units / "multi-user.target.wants"
    wants.mkdir()
    old = wants / "existing.service"
    old.symlink_to(helper)
    env["FAILURE"] = failure
    ctl_hook(root, f'''case "$1" in
      enable)
        for name in moonraker.service helper.service; do
            ln -s "../$name" "{wants}/$name" || exit 1
            if [ "$FAILURE" = enable ]; then
                echo "Created symlink '{wants}/$name' → '{units}/$name'." >&2
            else
                echo "Created symlink {wants}/$name -> {units}/$name." >&2
            fi
        done
        [ "$FAILURE" != enable ] || exit 1 ;;
      restart)
        if [ "$FAILURE" = retarget ]; then
            rm "{wants}/helper.service" && ln -s operator.service "{wants}/helper.service"
        fi
        exit 1 ;;
    esac''')
    detail = result(invoke(binary, env, "moonraker", *args(root, "moonraker", "--yes")),
                    1, "install_moonraker")
    assert old.is_symlink() and old.resolve() == helper
    if failure == "retarget":
        assert "rollback incomplete" in detail
        assert (wants / "helper.service").readlink() == Path("operator.service")
        assert not (wants / "moonraker.service").is_symlink()
    else:
        assert failure in detail and "rollback incomplete" not in detail
        assert list(wants.iterdir()) == [old]


def test_explicit_moonraker_trust_is_previewed_rendered_and_retained(binary, host):
    root, env = host
    base = args(root, "moonraker")
    clients = ["127.0.0.1", "::1", "192.0.2.0/24", "2001:db8::/64"]
    for mode in ["--dry-run", "--yes"]:
        proc = invoke(binary, env, "moonraker", *base, mode, "--trusted-clients", ",".join(clients[2:]))
        assert proc.returncode == 0, proc.stderr
        check, = json.loads(proc.stdout)["checks"]
        assert check["trusted_clients"] == clients and "trust_warning" not in check
    conf = root / "home/printer_data/config/moonraker.conf"
    original = conf.read_bytes()
    assert ("trusted_clients =\n" + "".join("    " + c + "\n" for c in clients)).encode() in original
    proc = invoke(binary, env, "moonraker", *base, "--dry-run", "--trusted-clients", "198.51.100.0/24")
    check, = json.loads(proc.stdout)["checks"]
    assert check["ok"] and "keep existing" in check["detail"] and check["trust_preserved"] is True and "trusted_clients" not in check
    assert conf.read_bytes() == original and not any(c.startswith("ip ") for c in calls(root))
