"""Validator and installer bridge contracts, with external actions replaced by fixtures."""
import copy
import json
import os
from pathlib import Path
import shlex
import subprocess

import pytest

from katana_core import bridge_report
from test_config_check import VALID_PRINTER

ROOT = Path(__file__).resolve().parents[1]
CONFIG = {"ready": True, "fatal_checks": [], "checks": [
    {"name": name, "ok": True, "fatal": False, "detail": "fixture only"}
    for name in ("moonraker_syntax", "server_section", "server_port", "authorization")
]}
ENV = {"ready": True, "fatal_checks": [], "checks": [
    dict(name=name, ok=True, fatal=False, detail="fixture only",
         **({"missing": []} if name in ("binaries", "apt_packages") else {}))
    for name in sorted(bridge_report.ENV_CHECKS)
]}


@pytest.fixture
def sandbox(tmp_path):
    home = tmp_path / "home"
    config = home / "printer_data" / "config"
    config.mkdir(parents=True)
    (config / "moonraker.conf").write_text("[server]\nport: 7125\n")
    (config / "printer.cfg").write_text(VALID_PRINTER)
    return home


def shell(home, script, binary=None):
    env = os.environ.copy()
    env.update(HOME=str(home), KATANA_ROOT=str(ROOT), LOG_FILE=str(home / "bridge.log"))
    env.pop("KATANA_RUST_BIN", None)
    if binary is not None:
        env["KATANA_RUST_BIN"] = str(binary)
    prelude = r'''
set -euo pipefail
source "$KATANA_ROOT/core/env_check.sh"
source "$KATANA_ROOT/core/dispatchers.sh"
log_info() { printf 'INFO %s\n' "$*" >&2; }
log_warn() { printf 'WARN %s\n' "$*" >&2; }
log_error() { printf 'ERROR %s\n' "$*" >&2; }
log_success() { printf 'OK %s\n' "$*" >&2; }
draw_header() { :; }
katana_pause() { :; }
katana_is_interactive() { return 1; }
check_environment_bash() { echo bash >> "$HOME/fallback"; return 0; }
sudo() { printf '%s\n' "$*" >> "$HOME/sudo"; return 99; }
'''
    return subprocess.run(["bash", "-c", prelude + script], env=env,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)


def binary(home, report=CONFIG, code=0, raw=None):
    path = home / "rust core"
    output = json.dumps(report) if raw is None else raw
    path.write_text("#!/bin/bash\n"
                    "printf '%s\\n' \"$@\" > \"$HOME/rust-args\"\n"
                    f"printf '%s\\n' {shlex.quote(output)}\nexit {code}\n")
    path.chmod(0o755)
    return path


def test_explicit_rust_path_preserves_arguments_and_success(sandbox):
    result = shell(sandbox, 'katana_py_core_available() { return 1; }; '
                   'katana_check_report config-check --moonraker "$HOME/file with spaces"', binary(sandbox))
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == CONFIG
    assert (sandbox / "rust-args").read_text().splitlines() == [
        "config-check", "--moonraker", str(sandbox / "file with spaces"), "--json"]


def test_fatal_report_never_falls_back(sandbox):
    report = copy.deepcopy(CONFIG)
    report.update(ready=False, fatal_checks=["moonraker_syntax"])
    report["checks"][0].update(ok=False, fatal=True)
    report["checks"] = report["checks"][:1]
    result = shell(sandbox, 'katana_check_report config-check --moonraker "$HOME/anything"', binary(sandbox, report, 1))
    assert result.returncode == 1
    assert json.loads(result.stdout)["ready"] is False
    assert "falling back" not in result.stderr


@pytest.mark.parametrize("code,raw", [(1, "garbage"), (1, json.dumps(CONFIG))])
def test_invalid_fatal_report_stays_failed(sandbox, code, raw):
    result = shell(sandbox, 'katana_check_report config-check --moonraker "$HOME/printer_data/config/moonraker.conf"',
                   binary(sandbox, code=code, raw=raw))
    assert result.returncode == 3
    assert not result.stdout
    assert "invalid report" in result.stderr


@pytest.mark.parametrize("mode", ["unset", "missing", "relative", "nonexecutable", "directory", "crash", "invalid", "empty", "inconsistent"])
def test_transport_failure_or_absence_falls_back_to_python(sandbox, mode):
    path = None
    if mode == "missing":
        path = sandbox / "missing"
    elif mode == "relative":
        path = "rust-core"
    elif mode == "directory":
        path = sandbox
    elif mode == "nonexecutable":
        path = binary(sandbox)
        path.chmod(0o644)
    elif mode == "crash":
        path = binary(sandbox, code=139)
    elif mode in ("invalid", "empty", "inconsistent"):
        path = binary(sandbox, raw={"invalid": "not JSON", "empty": "{}",
                                   "inconsistent": json.dumps(dict(CONFIG, ready=False))}[mode])
    result = shell(sandbox, 'katana_check_report config-check --moonraker "$HOME/printer_data/config/moonraker.conf"', path)
    assert result.returncode == 0, result.stderr
    report = json.loads(result.stdout)
    assert report["ready"] and "server_port" in {c["name"] for c in report["checks"]}


def test_no_python_backend_uses_bash_only_when_no_report(sandbox):
    result = shell(sandbox, 'katana_py_core_available() { return 1; }; check_environment')
    assert result.returncode == 0, result.stderr
    assert (sandbox / "fallback").read_text() == "bash\n"
    assert not (sandbox / "sudo").exists()


def test_cancelled_env_report_renders_through_bash_without_provisioning(sandbox):
    report = dependencies()
    report["checks"].append(dict(name="cancelled", ok=False, fatal=True,
                                 detail="environment check cancelled"))
    report.update(ready=False, fatal_checks=["cancelled"])
    result = shell(sandbox, 'check_environment', binary(sandbox, report, 1))
    assert result.returncode == 1
    assert "ERROR cancelled: environment check cancelled" in result.stderr
    assert not (sandbox / "fallback").exists() and not (sandbox / "sudo").exists()


@pytest.mark.parametrize("fault", ["nonfatal", "duplicate", "missing-check"])
def test_cancellation_cannot_hide_an_invalid_env_report(fault):
    report = copy.deepcopy(ENV)
    cancelled = dict(name="cancelled", ok=False, fatal=fault != "nonfatal", detail="cancelled")
    if fault == "missing-check":
        report["checks"].pop()
    report["checks"].extend([cancelled] * (2 if fault == "duplicate" else 1))
    fatal = [c["name"] for c in report["checks"] if c["fatal"]]
    report.update(ready=not fatal, fatal_checks=fatal)
    with pytest.raises(ValueError):
        bridge_report.validate(report, "env-check", int(bool(fatal)))


def test_rust_preflight_no_dependencies_never_calls_sudo(sandbox):
    result = shell(sandbox, 'check_environment', binary(sandbox, ENV))
    assert result.returncode == 0, result.stderr
    assert not (sandbox / "sudo").exists()
    assert not (sandbox / "fallback").exists()


def dependencies():
    report = copy.deepcopy(ENV)
    check = next(c for c in report["checks"] if c["name"] == "apt_packages")
    check.update(ok=False, missing=["python3-can", "python3-serial"])
    return report


def test_unattended_dependencies_refuse_password_prompt(sandbox):
    result = shell(sandbox, 'check_environment', binary(sandbox, dependencies()))
    assert result.returncode == 1
    assert (sandbox / "sudo").read_text() == "-n true\n"
    assert "no passwordless sudo" in result.stderr


@pytest.mark.parametrize("fail", ["none", "update", "install"])
def test_dependencies_use_only_noninteractive_sudo_and_propagate_failure(sandbox, fail):
    apt = ("-n env DEBIAN_FRONTEND=noninteractive apt-get "
           "-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold")
    update = f"{apt} update"
    install = f"{apt} install --no-remove -y python3-can python3-serial"
    stub = f'''sudo() {{
    printf '%s\\n' "$*" >> "$HOME/sudo"
    case "$*" in
        "{update}") return {int(fail == "update")} ;;
        "{install}") return {int(fail == "install")} ;;
        "-n true") return 0 ;;
        *) return 99 ;;
    esac
}}; check_environment'''
    result = shell(sandbox, stub, binary(sandbox, dependencies()))
    assert result.returncode == (0 if fail == "none" else 1), result.stderr
    calls = (sandbox / "sudo").read_text().splitlines()
    assert calls == ["-n true", update] + ([] if fail == "update" else [install])


def test_fatal_preflight_does_not_install_packages(sandbox):
    report = dependencies()
    report.update(ready=False, fatal_checks=["not_root"])
    next(c for c in report["checks"] if c["name"] == "not_root").update(ok=False, fatal=True)
    result = shell(sandbox, 'check_environment', binary(sandbox, report, 1))
    assert result.returncode == 1
    assert not (sandbox / "sudo").exists()


@pytest.mark.parametrize("entry", ["moonraker", "menu"])
def test_config_callers_propagate_fatal(sandbox, entry):
    report = copy.deepcopy(CONFIG)
    report.update(ready=False, fatal_checks=["moonraker_syntax"])
    report["checks"][0].update(ok=False, fatal=True)
    report["checks"] = report["checks"][:1]
    if entry == "menu":
        report["checks"].extend(dict(name=name, ok=True, fatal=False, detail="fixture")
                                for name in ("printer_syntax", "printer_section", "kinematics", "mcu"))
    command = 'katana_moonraker_conf_valid "$HOME/printer_data/config/moonraker.conf"' if entry == "moonraker" else 'run_config_validator'
    result = shell(sandbox, command, binary(sandbox, report, 1))
    assert result.returncode == 1, result.stderr
    assert "Configuration is valid" not in result.stderr
    assert "invalid report" not in result.stderr
    if entry == "menu":
        assert "Fatal config problems found" in result.stderr


def test_bash_config_fallback_checks_missing_sections(sandbox):
    (sandbox / "printer_data/config/moonraker.conf").write_text("[file_manager]\n")
    result = shell(sandbox, 'katana_py_core_available() { return 1; }; run_config_validator')
    assert result.returncode == 1
    assert "basic checks only" in result.stderr


@pytest.mark.parametrize("mutation", ["empty", "flags", "verdict", "status", "missing", "unsafe_package", "incomplete", "missing_field", "empty_missing"])
def test_schema_rejects_unusable_reports(mutation):
    report = dependencies()
    status = 0
    if mutation == "empty":
        report["checks"] = []
    elif mutation == "flags":
        report["checks"][0]["ok"] = 1
    elif mutation == "verdict":
        report["ready"] = False
    elif mutation == "status":
        status = 1
    elif mutation == "missing":
        next(c for c in report["checks"] if c["name"] == "os")["missing"] = ["bash"]
    elif mutation == "unsafe_package":
        next(c for c in report["checks"] if c["name"] == "apt_packages")["missing"] = ["--allow-unauthenticated"]
    elif mutation == "incomplete":
        report["checks"].pop()
    elif mutation == "missing_field":
        next(c for c in report["checks"] if c["name"] == "apt_packages").pop("missing")
    elif mutation == "empty_missing":
        next(c for c in report["checks"] if c["name"] == "apt_packages")["missing"] = []
    with pytest.raises(ValueError):
        bridge_report.validate(report, "env-check", status)


def test_decoder_rejects_duplicate_fields():
    with pytest.raises(ValueError):
        json.loads('{"ready":true,"ready":false}', object_pairs_hook=bridge_report._unique_object)


def test_decoder_sanitizes_log_record_controls():
    report = copy.deepcopy(CONFIG)
    report["checks"][0]["detail"] = "path\nforged\tlog\x1b[31m"
    actual = bridge_report.validate(report, "config-check", 0, ("moonraker",))
    assert not any(c in actual["checks"][0]["detail"] for c in "\n\t\x1b")


def test_missing_json_decoder_uses_bash_without_running_rust(sandbox):
    script = r'''command() {
    if [ "$1" = "-v" ] && [ "$2" = "python3" ]; then return 1; fi
    builtin command "$@"
}; check_environment'''
    result = shell(sandbox, script, binary(sandbox, ENV))
    assert result.returncode == 0
    assert (sandbox / "fallback").is_file()
    assert not (sandbox / "rust-args").exists()


@pytest.mark.parametrize("entry", ["moonraker", "menu"])
@pytest.mark.parametrize("port", ["7125", "7_125"])
def test_real_rust_config_bridge_read_only(sandbox, entry, port):
    path = os.environ.get("KATANA_RUST_BIN")
    if not path:
        pytest.skip("set KATANA_RUST_BIN for real Rust bridge integration")
    config = sandbox / "printer_data" / "config"
    (config / "moonraker.conf").write_text(f"[server]\nport: {port}\n")
    before = {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in config.iterdir()}
    script = 'katana_py_core_available() { return 1; }; '
    script += 'katana_moonraker_conf_valid "$HOME/printer_data/config/moonraker.conf"' if entry == "moonraker" else 'run_config_validator'
    result = shell(sandbox, script, Path(path).resolve())
    assert result.returncode == 0, result.stderr
    assert before == {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in config.iterdir()}
    assert not (sandbox / "sudo").exists()


def test_invalid_report_is_not_a_broken_moonraker_config(sandbox):
    result = shell(sandbox, 'katana_moonraker_conf_valid "$HOME/printer_data/config/moonraker.conf"',
                   binary(sandbox, code=1, raw="invalid JSON"))
    assert result.returncode == 2


@pytest.mark.parametrize("backend", ["rust", "python"])
def test_installer_preserves_config_on_protocol_error(sandbox, backend):
    (sandbox / "moonraker").mkdir()
    venv = sandbox / "moonraker-env" / "bin"
    venv.mkdir(parents=True)
    pip = venv / "pip"
    pip.write_text("#!/bin/bash\nexit 0\n")
    pip.chmod(0o755)
    config = sandbox / "printer_data" / "config" / "moonraker.conf"
    before = config.read_bytes(), config.stat().st_mtime_ns
    script = r'''source "$KATANA_ROOT/modules/engine/install_klipper.sh"
wait_for_apt_lock() { :; }
sudo() { printf '%s\n' "$*" >> "$HOME/sudo"; return 0; }
exec_silent() { echo "unexpected external command" >&2; return 99; }
'''
    if backend == "rust":
        # A selected binary also runs the installer; its invalid result is final.
        result = shell(sandbox, script + "do_install_moonraker\n", binary(sandbox, code=1, raw="invalid JSON"))
        message = "Invalid Rust moonraker installer result"
    else:
        # Bash installer with the Python validator returning an invalid report.
        result = shell(sandbox, script + r'''
katana_py_core_available() { return 0; }
python3() {
    if [ "$1" = "-m" ]; then printf 'invalid JSON\n'; return 1; fi
    command python3 "$@"
}
do_install_moonraker
''')
        message = "Could not validate"
    assert result.returncode == 1, result.stderr
    assert message in result.stderr
    assert before == (config.read_bytes(), config.stat().st_mtime_ns)
    assert not list(config.parent.glob("*.broken.*"))


@pytest.mark.parametrize("code", [0, 1])
def test_invalid_python_report_uses_bash_only_for_success_status(sandbox, code):
    script = r'''
katana_py_core_available() { return 0; }
python3() {
    if [ "$1" = "-m" ]; then
        printf 'invalid JSON\n'
        return ''' + str(code) + r'''
    fi
    command python3 "$@"
}
check_environment
'''
    result = shell(sandbox, script)
    assert result.returncode == code, result.stderr
    assert (sandbox / "fallback").exists() == (code == 0)
    assert not (sandbox / "sudo").exists()


@pytest.mark.parametrize("names,targets", [
    (("moonraker_syntax",), ("moonraker",)),
    (("moonraker_syntax", "server_section"), ("moonraker",)),
    (("moonraker_syntax", "server_section", "server_port"), ("moonraker",)),
    (("moonraker_syntax", "server_section", "server_port", "authorization"), ("moonraker", "printer")),
    (("printer_syntax",), ("printer",)),
    (("printer_syntax", "printer_section"), ("printer",)),
    (("printer_syntax", "printer_section", "mcu"), ("printer",)),
])
def test_config_report_must_cover_requested_checks(names, targets):
    report = dict(ready=True, fatal_checks=[], checks=[
        dict(name=name, ok=True, fatal=False, detail="fixture") for name in names])
    with pytest.raises(ValueError):
        bridge_report.validate(report, "config-check", 0, targets)


@pytest.mark.parametrize("package", ["bash-", "bash+", "python3-can-", "python3-can+"])
def test_dependency_names_cannot_contain_apt_action_suffixes(package):
    report = dependencies()
    next(c for c in report["checks"] if c["name"] == "apt_packages")["missing"] = [package]
    with pytest.raises(ValueError):
        bridge_report.validate(report, "env-check", 0)


def test_incomplete_rust_success_report_falls_back_to_full_python_check(sandbox):
    report = copy.deepcopy(CONFIG)
    report["checks"] = report["checks"][:1]
    result = shell(sandbox, 'katana_check_report config-check --moonraker "$HOME/printer_data/config/moonraker.conf"',
                   binary(sandbox, report))
    assert result.returncode == 0
    assert "falling back to Python" in result.stderr
    assert "server_port" in {check["name"] for check in json.loads(result.stdout)["checks"]}


def ui_shell(home, code, selected):
    return shell(home, r'''
export KATANA_NGINX_DIR="$HOME/nginx" KATANA_NGINX_LOG_DIR="$HOME/logs" KATANA_NONINTERACTIVE=1
export KATANA_SYSTEMD_DIR="${HOME%/*}/units" KATANA_POLKIT_DIR="${HOME%/*}/polkit"
source "$KATANA_ROOT/core/integrity.sh"
source "$KATANA_ROOT/modules/ui/install_ui.sh"
source "$KATANA_ROOT/core/headless.sh"
install_web_ui_bundle() { echo fallback >> "$HOME/calls"; }
setup_nginx() { echo fallback-nginx >> "$HOME/calls"; }
''' + code, selected)


@pytest.mark.parametrize("status,name", [(0, "install_horizon"), (1, "install_horizon"),
                                         (0, "plan_horizon"), (0, "install_fluidd"), (2, None),
                                         (0, None), (1, None)])
def test_selected_ui_bridge_never_retries_mutation(sandbox, status, name):
    report = {"ready": status == 0, "fatal_checks": [] if status == 0 else [name],
              "checks": [dict(name=name, ok=status == 0, fatal=status != 0, detail="fixture")]}
    selected = binary(sandbox, report, status, raw=None if name else "bad report")
    proc = ui_shell(sandbox, "do_install_horizon --yes", selected)
    assert proc.returncode == (0 if (status, name) == (0, "install_horizon") else 1)
    assert (sandbox / "rust-args").read_text().splitlines() == [
        "install-ui", "--ui", "horizon", "--versions-file", str(ROOT / "configs/ui_versions.conf"),
        "--home", str(sandbox), "--nginx-dir", str(sandbox / "nginx"),
        "--nginx-log-dir", str(sandbox / "logs"), "--keep-installed", "--provision-nginx", "--json", "--yes"]
    assert not (sandbox / "calls").exists()


@pytest.fixture
def plan_tools(sandbox, monkeypatch):
    tools = sandbox / "bin"
    tools.mkdir()
    sudo = tools / "sudo"
    sudo.write_text('#!/bin/sh\n[ "$*" = "-n -k -- timeout -k 10 5s true" ] || { echo unexpected >> "$HOME/host-calls"; exit 98; }\n')
    sudo.chmod(0o755)
    monkeypatch.setenv("PATH", str(tools) + os.pathsep + os.environ["PATH"])
    return tools


def test_real_ui_bridge_blocked_plan_and_bash_fallback(sandbox, plan_tools):
    selected = os.environ.get("KATANA_RUST_BIN")
    if not selected:
        pytest.skip("set KATANA_RUST_BIN for the real installer bridge")
    for name in ("apt-get", "nginx", "systemctl", "curl", "dpkg-query"):
        stub = plan_tools / name
        stub.write_text('#!/bin/sh\nprintf "%s\\n" "$0 $*" >> "$HOME/host-calls"\nexit 98\n')
        stub.chmod(0o755)
    horizon = sandbox / "horizon"
    horizon.mkdir()
    (horizon / "index.html").touch()
    (horizon / ".version").touch()
    proc = ui_shell(sandbox, "headless_ui_blocked_reason horizon", selected)
    assert proc.returncode == 0 and proc.stdout.strip() == "no pinned release"
    # The complete unattended plan can reuse a managed bundle. A checkout
    # still requires a pinned release and must survive the refused plan.
    (horizon / ".git").mkdir()
    plan = ui_shell(sandbox, "headless_print_plan standard horizon", selected)
    assert plan.returncode == 1 and "    3. horizon   BLOCKED: no pinned release" in plan.stdout.splitlines()
    proc = ui_shell(sandbox, "do_install_horizon --yes", selected)
    assert proc.returncode == 1 and "BLOCKED" in proc.stdout
    assert not (sandbox / "calls").exists()
    assert not (sandbox / "host-calls").exists() and not (sandbox / "sudo").exists()
    proc = ui_shell(sandbox, "katana_install_ui_site mainsail", None)
    assert proc.returncode == 0 and (sandbox / "calls").read_text().splitlines() == ["fallback", "fallback-nginx"]


def test_ui_bridge_rejects_mirror_digest_override_before_running_binary(sandbox):
    selected = binary(sandbox)
    proc = ui_shell(sandbox, 'export KATANA_MAINSAIL_URL=file:///fixture.zip '
                    'KATANA_MAINSAIL_SHA256=' + '0' * 64 + '\nkatana_rust_web_ui mainsail --dry-run', selected)
    assert proc.returncode == 1 and "exact SHA-256" in proc.stderr
    assert not (sandbox / "rust-args").exists()


@pytest.mark.parametrize("unusable", ["private", "symlink"])
@pytest.mark.parametrize("approve", [False, True])
def test_menu_uses_rust_reuse_decision_for_overwrite(sandbox, unusable, approve):
    selected = os.environ.get("KATANA_RUST_BIN")
    if not selected:
        pytest.skip("set KATANA_RUST_BIN for the real installer plan")
    (sandbox / "nginx").mkdir()
    (sandbox / "nginx/nginx.conf").write_text("events {} http { include sites-enabled/*; }")
    web = sandbox / "mainsail"
    web.mkdir(mode=0o755)
    index = web / "index.html"
    index.write_text("existing UI")
    extra = web / "local"
    if unusable == "private":
        extra.write_text("private")
        extra.chmod(0o600)
    else:
        extra.symlink_to(index)

    # Real binary for inspection, recording stand-in for the approved mutation.
    wrapper = sandbox / "record-apply"
    wrapper.write_text("#!/bin/sh\n" + 'for arg do if [ "$arg" = --dry-run ]; then exec '
                       + shlex.quote(selected) + ' "$@"; fi; done\n'
                       + 'echo "$KATANA_ALLOW_DESTRUCTIVE" > "$HOME/applied"\n'
                       + """echo '{"ready":true,"fatal_checks":[],"checks":[{"name":"install_mainsail","ok":true,"fatal":false,"detail":"fixture"}]}'\n""")
    wrapper.chmod(0o755)
    prompt = 'katana_confirm_destructive() { echo "$2" >> "$HOME/prompts"; return %d; }' % (0 if approve else 1)
    proc = ui_shell(sandbox, 'katana_is_interactive() { return 0; }\n' + prompt
                    + '\nkatana_install_ui_site mainsail', wrapper)
    assert proc.returncode == (0 if approve else 1), proc.stderr
    assert (sandbox / "prompts").read_text().splitlines() == ["overwrite"]
    if approve:
        assert (sandbox / "applied").read_text().strip() == "overwrite"
    else:
        assert not (sandbox / "applied").exists()
    assert index.read_text() == "existing UI" and extra.exists()


def test_headless_preflight_refuses_before_starting_core_install(sandbox, plan_tools):
    selected = os.environ.get("KATANA_RUST_BIN")
    if not selected:
        pytest.skip("set KATANA_RUST_BIN for the real installer plan")
    web = sandbox / "mainsail"
    web.mkdir()
    original = web / "local"
    original.write_text("keep")
    proc = ui_shell(sandbox, """
check_environment() { echo preflight >> "$HOME/calls"; return 1; }
run_headless_install standard mainsail 1 0
""", selected)
    assert proc.returncode == 1 and "KATANA_ALLOW_DESTRUCTIVE=overwrite" in proc.stderr
    assert original.read_text() == "keep" and not (sandbox / "calls").exists()
