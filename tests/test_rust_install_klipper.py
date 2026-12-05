"""Release CLI and Bash bridge contracts for install-klipper / install-moonraker.

Every host tool the installer could reach (sudo, apt-get, git, virtualenv,
pip, systemctl, journalctl) is a recording stub on PATH; destinations are
temporary directories. No network, systemd or real system path is used.
"""
import getpass
import json
import os
from pathlib import Path
import shlex
import subprocess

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
    script(tools / "journalctl", RECORD + 'echo "moonraker[42]: fixture failure"\n')
    script(tools / "systemctl", RECORD + """case "$1 $2" in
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
def test_plan_runs_no_host_tool_and_writes_nothing(binary, host, component):
    root, env = host
    before = tree(root)
    detail = result(invoke(binary, env, component, *args(root, component), "--dry-run"), 0,
                    "plan_" + component)
    assert detail.startswith("Plan: clone ") and f"{component}.service" in detail
    assert tree(root) == before and calls(root) == []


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
    assert recorded[0] == "sudo -n -- timeout -k 10 600s apt-get -o DPkg::Lock::Timeout=60 update -qq"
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
    assert not any(c.startswith("virtualenv") or "systemctl" in c for c in calls(root))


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


def test_bridge_passes_moonraker_port_and_polkit_dir(sandbox):
    home = sandbox / "home"
    proc = bash(sandbox, "do_install_moonraker", fake_binary(home, "install_moonraker"))
    assert proc.returncode == 0, proc.stderr
    argv = lines(home / "rust-args")
    assert argv[:3] == ["install-moonraker", "--home", str(home)]
    assert argv[-6:] == ["--json", "--port", "7125", "--polkit-dir", str(sandbox / "polkit"), "--yes"]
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
