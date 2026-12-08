"""Release and bridge contracts for unattended installation, using a local prefix."""
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import time

import pytest

from test_rust_install_klipper import ROOT, USER, binary, host, script


def argv(root, profile, ui):
    args = ["install", "--profile", profile, "--ui", ui, "--home", str(root / "home"),
            "--data-dir", str(root / "data"), "--log-file", str(root / "install.log"),
            "--user", USER, "--systemd-dir", str(root / "systemd"), "--port", "7125",
            "--polkit-dir", str(root / "polkit")]
    if profile == "standard" and ui != "none":
        args += ["--versions-file", str(ROOT / "configs/ui_versions.conf"),
                 "--nginx-dir", str(root / "nginx"), "--nginx-log-dir", str(root / "nginx-logs")]
    return args


def run(binary, env, *args):
    return subprocess.run([binary, *args], env=env, stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, timeout=15)


def plan_host(host):
    root, env = host
    (root / "nginx").mkdir()
    (root / "nginx/nginx.conf").write_text("http { include sites-enabled/*; }\n")
    for tool in ("git", "apt-get", "virtualenv", "curl", "nginx"):
        script(root / "bin" / tool, 'echo unexpected >> "$HOME/mutation"; exit 91\n')
    # This account may run the privileged timeout wrapper, including the probe.
    script(root / "bin/sudo", '[ "$*" = "-n -k -- timeout -k 10 5s true" ] || { echo unexpected >> "$HOME/mutation"; exit 91; }\n')
    env = {k: v for k, v in env.items() if not k.startswith(("KATANA_MAINSAIL_", "KATANA_HORIZON_", "KATANA_FLUIDD_"))}
    return root, env


@pytest.mark.parametrize("profile,ui,expected", [
    ("minimal", "fluidd", []), ("standard", "none", []), ("standard", "mainsail", ["mainsail"]),
    ("standard", "fluidd", ["fluidd"]), ("standard", "horizon", ["horizon"]),
])
def test_native_plan_text_json_and_exit_code(binary, host, profile, ui, expected):
    root, env = plan_host(host)
    args = argv(root, profile, ui) + ["--dry-run"]
    text = run(binary, env, *args)
    result = run(binary, env, *args, "--json")
    blocked = ui == "horizon"
    assert result.returncode == text.returncode == int(blocked), (text.stdout, text.stderr)
    report = json.loads(result.stdout)
    assert (report["operation"], report["profile"], report["ui"]) == ("plan", profile, ui)
    assert report["ready"] is (not blocked)
    steps = ["klipper", "moonraker"] + expected
    assert [c["name"] for c in report["checks"]] == ["plan_" + s for s in steps]
    for i, step in enumerate(steps, 1):
        assert f"    {i}. {step}" in text.stdout
    if blocked:
        assert "3. horizon   BLOCKED: no pinned release" in text.stdout
    assert "complete" not in text.stdout and not (root / "home/mutation").exists()


@pytest.mark.parametrize("extra,code", [([], 3), (["--unknown"], 2), (["--profile"], 2),
                                         (["--yes", "-y"], 2)])
def test_confirmation_and_usage_never_reach_the_host(binary, host, extra, code):
    root, env = plan_host(host)
    proc = run(binary, env, *argv(root, "minimal", "none"), "--json", *extra)
    assert proc.returncode == code
    if code == 3:
        assert json.loads(proc.stdout)["fatal_checks"] == ["confirmation"]
        assert "--yes" in run(binary, env, *argv(root, "minimal", "none")).stderr
    else:
        assert proc.stderr and not proc.stdout
    assert not (root / "calls").exists()


@pytest.mark.parametrize("fault", ["mirror", "alias", "config-target", "fifo", "lock", "foreign-env"])
def test_known_blockers_precede_packages_and_services(binary, host, fault):
    root, env = plan_host(host)
    args = argv(root, "standard", "mainsail")
    lock = os.open(root / "home", os.O_RDONLY)
    try:
        if fault == "mirror":
            env["KATANA_MAINSAIL_URL"] = "https://mirror.invalid/site.zip"
        elif fault == "alias":
            args[args.index("--data-dir") + 1] = str(root / "home/mainsail/config")
        elif fault == "config-target":
            (root / "data/config").mkdir(parents=True)
            (root / "data/config/printer.cfg").symlink_to(root / "home/mainsail/config.cfg")
        elif fault == "fifo":
            os.mkfifo(root / "pins")
            args[args.index("--versions-file") + 1] = str(root / "pins")
        elif fault == "foreign-env":
            (root / "home/klippy-env").mkdir()
            (root / "home/moonraker-env").symlink_to(root / "home/klippy-env")
        else:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        proc = run(binary, env, *args, "--yes", "--json")
        assert proc.returncode == 1, (proc.stdout, proc.stderr)
        report = json.loads(proc.stdout)
        assert not report["ready"]
        assert report["fatal_checks"] == ["lock" if fault == "lock" else "plan_mainsail"]
        if fault == "mirror":
            assert "KATANA_MAINSAIL_URL is set without KATANA_MAINSAIL_SHA256" in report["checks"][0]["detail"]
        assert not (root / "calls").exists() and not (root / "home/mutation").exists()
    finally:
        os.close(lock)


@pytest.mark.parametrize("plan", [True, False])
def test_web_replacement_protects_a_core_inode_below_the_root(binary, host, plan):
    root, env = plan_host(host)
    args = argv(root, "standard", "mainsail")
    script(root / "bin/systemctl", 'echo queried >> "$CALLS"; exit 91\n')
    instance = root / "home/mainsail/instance"
    instance.mkdir(parents=True)
    original = instance / "operator.log"
    original.write_bytes(b"keep this instance")
    # Two names on the same device reproduce the identity seen via a bind mount.
    os.link(original, root / "install.log")
    env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
    proc = run(binary, env, *args, "--dry-run" if plan else "--yes", "--json")
    report = json.loads(proc.stdout)
    detail = next(c["detail"] for c in report["checks"] if c["name"] == "plan_mainsail")
    assert proc.returncode == 1 and str(original) in detail and "install.log" in detail
    assert original.read_bytes() == b"keep this instance"
    if not plan:
        assert not (root / "calls").exists()
    assert not (root / "home/mutation").exists()


@pytest.mark.parametrize("plan", [True, False])
def test_ui_and_core_file_alias_blocks_before_core(binary, host, plan):
    root, env = plan_host(host)
    args = argv(root, "standard", "mainsail")
    pins = root / "pins"
    original = (ROOT / "configs/ui_versions.conf").read_bytes()
    pins.write_bytes(original)
    os.link(pins, root / "install.log")
    args[args.index("--versions-file") + 1] = str(pins)
    script(root / "bin/systemctl", 'echo queried >> "$CALLS"; exit 91\n')
    proc = run(binary, env, *args, "--dry-run" if plan else "--yes", "--json")
    checks = json.loads(proc.stdout)["checks"]
    assert proc.returncode == 1
    assert all(c["fatal"] and "overlaps" in c["detail"] and str(pins) in c["detail"]
               for c in checks)
    assert not (root / "calls").exists() and pins.read_bytes() == original


@pytest.mark.parametrize("host_address,listen,blocked", [
    ("127.0.0.1", "192.0.2.31:7125", False),
    ("::1", "127.0.0.1:7125", False),
    ("::1", "[::1]:7125", True),
    ("127.0.0.1", "[::ffff:127.0.0.1]:7125", True),
    ("127.0.0.1", "[::]:7125", True),
    ("::1", "*:7125", True),
    ("0.0.0.0", "192.0.2.31:7125", True),
    ("::", "192.0.2.31:7125", True),
    ("127.0.0.1", "unresolved.invalid:7125", True),
])
def test_moonraker_and_nginx_bind_overlap(binary, host, host_address, listen, blocked):
    root, env = plan_host(host)
    config = root / "data/config/moonraker.conf"
    config.parent.mkdir(parents=True)
    config.write_text(f"[server]\nhost: {host_address}\nport: 7125\n")
    enabled = root / "nginx/sites-enabled"
    enabled.mkdir()
    (enabled / "other").write_text(f"server {{ listen {listen}; }}\n")
    proc = run(binary, env, *argv(root, "standard", "mainsail"), "--dry-run", "--json")
    assert proc.returncode == int(blocked), proc.stdout
    ui = json.loads(proc.stdout)["checks"][-1]
    assert ui["name"] == "plan_mainsail" and ui["fatal"] is blocked
    if blocked:
        assert "Moonraker port 7125" in ui["detail"]


@pytest.mark.parametrize("plan", [True, False])
@pytest.mark.parametrize("source", ["include", "other", "default", "mainsail"])
def test_uncertain_or_occupied_upstream_blocks_before_core(binary, host, plan, source):
    root, env = plan_host(host)
    args = argv(root, "standard", "mainsail")
    args[args.index("--port") + 1] = "8080"
    if source == "include":
        config = root / "data/config"
        config.mkdir(parents=True)
        (config / "moonraker.conf").write_text("[server]\n[include ports/*.conf] # local\n")
        (config / "ports").mkdir()
        (config / "ports/instance.conf").write_text("[server]\nport: 7131\n")
        reason = "include"
    else:
        enabled = root / "nginx/sites-enabled"
        enabled.mkdir()
        site = root / "nginx/site"
        site.write_text("server { listen 0.0.0.0:8080; }\n")
        (enabled / source).symlink_to(site)
        env["KATANA_ALLOW_DESTRUCTIVE"] = "overwrite"
        reason = "8080"
    # Stop an incorrect apply at the first core query, before environment probes.
    script(root / "bin/systemctl", 'echo queried >> "$CALLS"; exit 91\n')
    proc = run(binary, env, *args, "--dry-run" if plan else "--yes", "--json")
    assert proc.returncode == 1
    checks = json.loads(proc.stdout)["checks"]
    ui, = (c for c in checks if c["name"] == "plan_mainsail")
    assert ui["fatal"] and reason in ui["detail"] and "port" in ui["detail"]
    if not plan:
        assert checks == [ui] and not (root / "calls").exists()
    assert not (root / "home/mutation").exists()


def test_managed_horizon_can_be_reused_without_a_release(binary, host):
    root, env = plan_host(host)
    web = root / "home/horizon"
    web.mkdir(mode=0o755)
    for name in (".version", "index.html"):
        (web / name).write_text("existing")
        (web / name).chmod(0o644)
    web.chmod(0o755)
    proc = run(binary, env, *argv(root, "standard", "horizon"), "--dry-run", "--json")
    assert proc.returncode == 0, proc.stdout
    assert "reuse existing horizon" in json.loads(proc.stdout)["checks"][-1]["detail"]
    assert not (root / "home/mutation").exists()


@pytest.mark.parametrize("plan", [True, False])
@pytest.mark.parametrize("settings,address", [
    ("[server]\nhost: 192.0.2.31", "192.0.2.31"),
    ("[DEFAULT]\nhost: 2001:db8::31\n[server]", "2001:db8::31"),
    ("[server]\nhost: 127.0.0.2", "127.0.0.2"),
    ("[server]\nhost: backend.invalid", "backend.invalid"),
    ("[server]\nhost:", ""),
])
def test_unverified_bind_blocks_ui_before_install(binary, host, plan, settings, address):
    root, env = plan_host(host)
    config = root / "data/config/moonraker.conf"
    config.parent.mkdir(parents=True)
    config.write_text(settings + "\nport: 7131\n")
    script(root / "bin/systemctl", 'echo queried >> "$CALLS"; exit 91\n')
    proc = run(binary, env, *argv(root, "standard", "mainsail"),
               "--dry-run" if plan else "--yes", "--json")
    checks = json.loads(proc.stdout)["checks"]
    ui, = (c for c in checks if c["name"] == "plan_mainsail")
    assert proc.returncode == 1 and ui["fatal"]
    assert "localhost" in ui["detail"] and f'"{address}"' in ui["detail"]
    if not plan:
        assert checks == [ui] and not (root / "calls").exists()
    assert not (root / "home/mutation").exists()


@pytest.mark.parametrize("address", ["localhost", "127.0.0.1", "::1", "0.0.0.0", "::"])
def test_local_bind_allows_the_ui_plan(binary, host, address):
    root, env = plan_host(host)
    config = root / "data/config/moonraker.conf"
    config.parent.mkdir(parents=True)
    config.write_text(f"[DEFAULT]\nhost: backend.invalid\n[server]\nhost: {address}\n")
    proc = run(binary, env, *argv(root, "standard", "mainsail"), "--dry-run", "--json")
    assert proc.returncode == 0, proc.stdout
    assert json.loads(proc.stdout)["ready"]


def bridge(root, env, binary, command):
    env = dict(env, KATANA_RUST_BIN=binary, KATANA_ROOT=str(ROOT),
               LOG_FILE=str(root / "katana.log"), KATANA_SYSTEMD_DIR=str(root / "systemd"),
               KATANA_POLKIT_DIR=str(root / "polkit"))
    return subprocess.run(["bash", "-c", 'source "$KATANA_ROOT/core/headless.sh"\n' + command],
                          env=env, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL)


@pytest.mark.skipif(os.geteuid() == 0, reason="root skips the sudo probe")
@pytest.mark.parametrize("plan", [True, False])
def test_cached_password_protected_sudo_blocks_before_component_queries(binary, host, plan):
    root, env = plan_host(host)
    script(root / "bin/sudo", 'echo "$*" >> "$HOME/probes"\n[ "$1 $2" != "-n -k" ]\n')
    script(root / "bin/systemctl", 'echo unexpected >> "$CALLS"; exit 91\n')
    reason = "passwordless sudo is required for an unattended install (sudo -n refused)"
    native = run(binary, env, *argv(root, "minimal", "none"), "--dry-run" if plan else "--yes")
    bash = bridge(root, env, "", f"run_headless_install minimal none {int(not plan)} {int(plan)}")
    assert native.returncode == bash.returncode == 1
    for result in (native, bash):
        assert reason in (result.stdout if plan else result.stderr)
    if plan:
        assert native.stdout == bash.stdout and "BLOCKED:" in native.stdout
    assert (root / "home/probes").read_text().splitlines() == ["-n -k -- timeout -k 10 5s true", "-n -k true"]
    assert not (root / "calls").exists()


def test_redirected_summary_is_plain_text(host):
    root, env = host
    proc = bridge(root, env, "", r"""
source "$KATANA_ROOT/core/ui_renderer.sh"
source "$KATANA_ROOT/core/dispatchers.sh"
KATANA_VERSION=fixture
clear() { printf '\033[H\033[2J\033[3J'; }
systemctl() { return 0; }
post_install_verify
""")
    assert proc.returncode == 0 and "INSTALLATION SUMMARY" in proc.stdout
    assert "klipper.service  RUNNING" in proc.stdout and "\x1b" not in proc.stdout


def test_bridge_matches_native_plan_and_confirmation(binary, host):
    root, env = plan_host(host)
    for flags, native in [("0 1", ["--dry-run"]), ("0 0", [])]:
        shell = bridge(root, env, binary, "run_headless_install minimal none " + flags)
        proc = run(binary, env, *argv(root, "minimal", "none"), *native)
        assert (shell.returncode, shell.stdout, shell.stderr) == (proc.returncode, proc.stdout, proc.stderr)
    assert not (root / "home/mutation").exists()


@pytest.mark.parametrize("corrupt", ["empty", "wrong-ui", "wrong-operation", "missing-step", "missing-trust", "bad-status"])
def test_selected_backend_cannot_silently_report_success_or_fall_back(binary, host, corrupt):
    root, env = plan_host(host)
    proc = run(binary, env, *argv(root, "minimal", "none"), "--dry-run", "--json")
    report = json.loads(proc.stdout)
    if corrupt == "wrong-ui":
        report["ui"] = "fluidd"
    if corrupt == "wrong-operation":
        report["operation"] = "install"
    if corrupt == "missing-trust":
        report["checks"][1].pop("trusted_clients")
        report["checks"][1].pop("trust_warning", None)
    if corrupt == "missing-step":
        report["checks"].pop()
    fake = root / "broken"
    script(fake, "cat \"$HOME/report\"\nexit " + ("1" if corrupt == "bad-status" else "0"))
    (root / "home/report").write_text("" if corrupt == "empty" else json.dumps(report))
    shell = bridge(root, env, str(fake), "run_headless_install minimal none 0 1")
    assert shell.returncode == 1 and "Invalid Rust headless" in shell.stderr
    assert not shell.stdout and not (root / "home/mutation").exists()


@pytest.mark.parametrize("shell", [False, True])
def test_term_to_installer_pid_stops_query_descendants(binary, host, shell):
    root, env = plan_host(host)
    script(root / "bin/systemctl", """
sh -c 'trap "" TERM; echo ready > "$HOME/ready"; sleep 1; echo orphan > "$HOME/orphan"' &
wait
""")
    if shell:
        command = ["bash", "-c", 'source "$KATANA_ROOT/core/headless.sh"; run_headless_install minimal none 1 0']
        env.update(KATANA_ROOT=str(ROOT), KATANA_RUST_BIN=binary, LOG_FILE=str(root / "log"),
                   KATANA_SYSTEMD_DIR=str(root / "systemd"), KATANA_POLKIT_DIR=str(root / "polkit"))
    else:
        command = [binary, *argv(root, "minimal", "none"), "--yes"]
    with subprocess.Popen(command, env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as proc:
        try:
            for _ in range(150):
                if (root / "home/ready").exists():
                    break
                assert proc.poll() is None
                time.sleep(.05)
            assert (root / "home/ready").exists()
            proc.send_signal(signal.SIGTERM)
            stdout, stderr = proc.communicate(timeout=10)
            assert proc.returncode == 1 and "cancel" in stderr
            assert "install complete" not in stdout
        finally:
            if proc.poll() is None:
                proc.terminate()
    time.sleep(1.1)
    assert not (root / "home/orphan").exists() and not (root / "home/mutation").exists()


@pytest.mark.parametrize("profile,ui", [("minimal", "fluidd"), ("standard", "none"),
                                         ("standard", "mainsail"), ("standard", "fluidd"),
                                         ("standard", "horizon")])
def test_native_plan_matches_sourced_bash_fallback_byte_for_byte(binary, host, profile, ui):
    root, env = plan_host(host)
    bash = bridge(root, env, "", f'''
sudo() {{ [[ "$*" == "-n -k true" ]]; }}
source "$KATANA_ROOT/core/integrity.sh"
source "$KATANA_ROOT/modules/engine/install_klipper.sh"
source "$KATANA_ROOT/modules/ui/install_ui.sh"
run_headless_install {profile} {ui} 0 1
''')
    native = run(binary, env, *argv(root, profile, ui), "--dry-run")
    assert (native.returncode, native.stdout, native.stderr) == (bash.returncode, bash.stdout, bash.stderr)
    assert not (root / "home/mutation").exists()


@pytest.mark.parametrize("interrupted", [False, True])
@pytest.mark.parametrize("failed", [False, True])
def test_bridge_renders_only_confirmed_apply_results(host, failed, interrupted):
    root, env = plan_host(host)
    names = ["plan_klipper", "plan_moonraker", "environment", "install_klipper"]
    if not failed:
        names.append("install_moonraker")
    checks = [dict(name=name, ok=not (failed and name == names[-1]),
                   fatal=failed and name == names[-1], detail="recorded") for name in names]
    for check in checks:
        if check["name"].endswith("_moonraker"):
            check["trusted_clients"] = ["127.0.0.1", "::1"]
    warning = "time_sync: clock NOT synchronized"
    checks[2]["detail"] = warning
    if failed:
        checks[-1]["detail"] = "rollback failed; inspect " + str(root / "recovery")
    report = dict(ready=not failed, fatal_checks=[names[-1]] if failed else [], checks=checks,
                  profile="minimal", ui="none", operation="install",
                  stdout=["unverified output", "KATANA headless install complete."])
    (root / "home/report").write_text(json.dumps(report))
    interrupt = 'trap ":" TERM\nkill -TERM "$PPID"\n' if interrupted else ""
    fake = script(root / "backend", interrupt + 'printf "%s\\n" "$@" > "$HOME/args"\ncat "$HOME/report"\n'
                  + f"exit {int(failed)}\n")
    shell = bridge(root, env, str(fake), '''
post_install_verify() { echo verified; }
run_headless_install minimal none 1 0
''')
    assert shell.returncode == int(failed or interrupted) and "unverified output" not in shell.stdout
    assert ("verified" in shell.stdout) is (not failed and not interrupted)
    assert ("install complete." in shell.stdout) is (not failed and not interrupted)
    args = (root / "home/args").read_text().splitlines()
    assert args[0] == "install" and "--yes" in args and "--json" in args
    if not interrupted:
        assert warning in shell.stderr
    if interrupted:
        assert "installation cancelled" in shell.stderr
    if failed:
        assert checks[-1]["detail"] in shell.stderr
        assert "step 'klipper' failed." in shell.stderr and "── moonraker ──" not in shell.stdout


def test_headless_override_matches_native_json_and_both_shell_plans(binary, host):
    root, env = plan_host(host)
    nets = "192.0.2.0/24,2001:db8::/64"
    args = [*argv(root, "minimal", "none"), "--dry-run", "--trusted-clients", nets]
    proc = run(binary, env, *args, "--json")
    assert proc.returncode == 0
    check = json.loads(proc.stdout)["checks"][1]
    assert check["trusted_clients"] == ["127.0.0.1", "::1", *nets.split(",")]
    native = run(binary, env, *args)
    assert ", ".join(check["trusted_clients"]) in native.stdout
    env["KATANA_TRUSTED_CLIENTS"] = nets
    for selected in ("", binary):
        proc = bridge(root, env, selected, """
source "$KATANA_ROOT/modules/engine/install_klipper.sh"
sudo() { [[ "$*" == "-n -k true" ]]; }
run_headless_install minimal none 0 1""")
        assert proc.returncode == 0 and proc.stdout == native.stdout
    for value in ("0.0.0.0/0", "::/0", "192.0.2.0", "192.0.2.0/24,"):
        assert run(binary, env, *args[:-1], value).returncode == 2

@pytest.mark.parametrize("routes,only_address,expected,reason", [
    ([{"dst": "default", "dev": "lan0"}],
     None, ["10.23.42.0/24", "192.168.3.0/24", "fd01:2:3:4::/64"],
     "192.0.2.0/24, 192.168.0.0/15, 198.51.100.32/27, 2001:db8::/56, fc00::/6 not trusted automatically (public network) — use --trusted-clients / KATANA_TRUSTED_CLIENTS to allow"),
    ([{"dev": "lan0"}], "2001:db8:0:1::82", [], "localhost only. 2001:db8::/56 not trusted automatically (public network)"),
    ([{"dev": "lan0"}], "192.0.2.82", [], "localhost only. 192.0.2.0/24 not trusted automatically (public network)"),
    ([{"dev": "lan0"}], "172.23.42.82", [], "no eligible on-link networks"),
    ([{"dev": "lan0"}], "10.77.0.82", [], "10.77.0.0/24 (off-link route)"),
    ([{"dev": "lan0"}], "10.77.1.82", [], "10.77.1.128/25 (non-main table)"),
    ([{"dev": "lan0"}], "172.16.42.82", [], "172.16.0.0/16 not trusted automatically: conflicting route 172.16.99.0/24"),
    ([{"dev": "lan0"}], "fd01:2:3:4::82", ["fd01:2:3:4::/64"], None),
    ([{"dev": "lan0"}], "fd01:2:3:5::82", [], "fd01:2:3:5::/64 not trusted automatically: conflicting route fd01:2:3:5:abcd::/80"),
    ([{"dev": "lan0"}], "fd01:2:3:6::82", [], "fd01:2:3:6::/64 not trusted automatically: conflicting route fd01:2:3:6:abcd::/80"),
    ([{"dev": "lan0"}], "fd01:2:3:7::82", [], "localhost only. fc00::/6 not trusted automatically (public network)"),
    ([{"dev": "lan0"}], "fd01:2:3:8::82", [], "fd01:2:3:8:abcd::/80 (source-specific route)"),
    ([{"dev": "lan0"}], "fd01:2:3:9::82", [], "fd01:2:3:9::/128 (non-main table)"),
    ([{"dev": "lan0"}], "fd01:2:3:a::82", [], "fd01:2:3:a::/128 (non-main table)"),
    ([{"dev": "lan0", "nexthops": [{"dev": "lan1"}]}], None, [], "different interfaces"),
    ([{"dst": "192.0.2.0/24", "dev": "lan0"}], None, [], "unexpected destination"),
])
def test_subnet_discovery_agrees_across_native_and_shell_previews(binary, host, routes, only_address, expected, reason):
    root, env = plan_host(host)
    (root / "routes").write_text(json.dumps(routes))
    fixtures = ROOT / "rust/katana/tests/fixtures"
    env["FIXTURES"] = str(fixtures)
    addresses = json.loads((fixtures / "moonraker-addresses.json").read_text())
    if only_address:
        addresses[0]["addr_info"] = [a for a in addresses[0]["addr_info"] if a["local"] == only_address]
    (root / "addresses").write_text(json.dumps(addresses))
    script(root / "bin/ip", """case "$*" in
        "-j -4 route show default") cat "$HOME/../routes" ;;
        "-j addr show dev lan0") cat "$HOME/../addresses" ;;
        "-j -4 route show table all") cat "$FIXTURES/moonraker-routes-v4.json" ;;
        "-j -6 route show table all") cat "$FIXTURES/moonraker-routes-v6.json" ;;
        *) exit 91 ;;
    esac
    """)
    args = [*argv(root, "minimal", "none"), "--dry-run"]
    proc = run(binary, env, *args, "--json")
    assert proc.returncode == 0
    check = json.loads(proc.stdout)["checks"][1]
    assert check["trusted_clients"] == ["127.0.0.1", "::1", *expected]
    if reason is None:
        assert "trust_warning" not in check
    else:
        assert reason in check["trust_warning"] and reason in check["detail"]
    native = run(binary, env, *args)
    assert ", ".join(check["trusted_clients"]) in native.stdout
    shell = bridge(root, env, "", """
source "$KATANA_ROOT/modules/engine/install_klipper.sh"
sudo() { [[ "$*" == "-n -k true" ]]; }
run_headless_install minimal none 0 1""")
    assert (shell.returncode, shell.stdout, shell.stderr) == (0, native.stdout, native.stderr)
