"""Run the existing config-check contract against the Rust CLI, plus edge parity.

Build first and set KATANA_RUST_BIN to the binary. The rust-core CI job does so;
Python-only installations skip these tests instead of requiring a Rust toolchain.
All configs are temporary fixtures. No host checks or printer commands are run.
"""
import glob
import json
import os
from pathlib import Path
import subprocess
from types import SimpleNamespace

import pytest
import test_config_check as reference_tests
from katana_core import config_check as python_check


@pytest.fixture(scope="session")
def rust_binary():
    value = os.environ.get("KATANA_RUST_BIN")
    if not value:
        pytest.skip("set KATANA_RUST_BIN to run the Rust config-check contract")
    path = Path(value).resolve()
    assert path.is_file(), f"Rust binary does not exist: {path}"
    return path


def invoke(binary, *args):
    return subprocess.run(
        [str(binary), "config-check", *map(str, args)],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10,
    )


@pytest.fixture
def rust_contract(rust_binary, monkeypatch):
    def main(args):
        result = invoke(rust_binary, *args)
        if result.returncode == 2:
            raise SystemExit(2)
        assert result.returncode in (0, 1), result.stderr
        print(result.stdout, end="")
        return result.returncode

    def check(flag, path):
        result = invoke(rust_binary, flag, path, "--json")
        assert result.returncode in (0, 1), result.stderr
        return json.loads(result.stdout)["checks"]

    adapter = SimpleNamespace(
        check_moonraker_conf=lambda path: check("--moonraker", path),
        check_printer_cfg=lambda path: check("--printer", path), main=main,
    )
    monkeypatch.setattr(reference_tests, "config_check", adapter)


@pytest.mark.usefixtures("rust_contract")
class TestRustMoonraker(reference_tests.TestMoonrakerConf):
    """The unchanged Moonraker contract cases executed against Rust."""


@pytest.mark.usefixtures("rust_contract")
class TestRustPrinter(reference_tests.TestPrinterCfg):
    """The unchanged printer contract cases executed against Rust."""


@pytest.mark.usefixtures("rust_contract")
class TestRustCli(reference_tests.TestCli):
    """The unchanged JSON and exit-code contract cases executed against Rust."""


def signature(report):
    return report["ready"], report["fatal_checks"], [
        (c["name"], c["ok"], c["fatal"]) for c in report["checks"]
    ]


@pytest.mark.parametrize("kind,content", [
    ("moonraker", "[server]\n"),
    *[("moonraker", f"[server]\nport: {port}\n[authorization]\n")
      for port in ("7_125", "7__125", "_7125", "7125_")],
    *[("printer", reference_tests.VALID_PRINTER.replace("max_accel: 3000", f"max_accel: {value}"))
      for value in ("10_000", "1.2_5e+0_2", "1_e3", "1e_3", "_3000", "3000_", "3__000")],
    ("moonraker", "[server]\nport:\n"),
    ("moonraker", "[server]\nPORT: 1 # inline\n"),
    ("moonraker", "[server]\nport: 65535\n"),
    ("moonraker", "[server]\nport: 0\n"),
    ("moonraker", "[server]\nport: -1\n"),
    ("moonraker", "[server]\nport: 65536\n"),
    ("moonraker", "[server]\nport: 1\nPORT: 2\n"),
    ("moonraker", "[DEFAULT]\nport: 7126\n[server]\n"),
    ("moonraker", "[server]\nklippy_uds_address: relative.sock\n"),
    ("moonraker", "[Server]\nport: 7125\n"),
    ("moonraker", "[server]\nthis is invalid\n"),
    ("moonraker", "outside: section\n"),
    ("printer", ""),
    ("printer", "[mcu]\n[printer]\nkinematics: none\n"),
    ("printer", "[mcu toolhead]\ncanbus_uuid: abc123\n[printer]\nkinematics: none\n"),
    ("printer", "[mcu]\nserial: /dev/CHANGE-ME\n[printer]\nkinematics: none\n"),
    ("printer", "[mcu]\nserial: /dev/test\n[printer]\n"),
    ("printer", "[DEFAULT]\nmax_accel: 30\nmax_velocity: 10\n" + reference_tests.VALID_PRINTER),
    ("printer", reference_tests.VALID_PRINTER.replace("max_accel: 3000", "max_accel: NaN")),
    ("printer", reference_tests.VALID_PRINTER.replace("serial:", "SERIAL:")),
    ("printer", reference_tests.VALID_PRINTER.replace("max_accel: 3000", "max_accel: 0")),
    ("printer", reference_tests.VALID_PRINTER + "\n[gcode_macro JINJA]\ngcode:\n    {% set x = 50 %}\n\n    ; full comment\n    G1 X{x}\n"),
])
def test_finding_parity(rust_binary, tmp_path, kind, content):
    path = tmp_path / "config.cfg"
    path.write_text(content)
    expected = python_check.run_all(**{kind: str(path)})
    result = invoke(rust_binary, f"--{kind}", path, "--json")
    actual = json.loads(result.stdout)
    assert signature(actual) == signature(expected)
    assert result.returncode == (0 if expected["ready"] else 1)


@pytest.mark.parametrize("target,count", [
    ("macros.cfg", 1), ("macros.cfg/", 0), ("conf.d/*.cfg/", 0), ("conf.d/nested/", 1), ("conf.d/*.cfg", 3), ("conf.d/?.cfg", 2),
    ("conf.d/[ab].cfg", 0), ("conf.d/[!b].cfg", 0),
    ("conf.d/*.missing", 0), ("conf.d/.*.cfg", 1),
    ("conf.d/**/*.cfg", 1), ("conf.d/a**.cfg", 1),
    ("conf.d/unclosed[.cfg", 1),
])
def test_include_parity(rust_binary, tmp_path, monkeypatch, target, count):
    # Deliberately put the entire config under a directory with glob metacharacters.
    base = tmp_path / "config[local]"
    base.mkdir()
    (base / "conf.d").mkdir()
    (base / "conf.d" / "nested").mkdir()
    for name in ["macros.cfg", "conf.d/a.cfg", "conf.d/b.cfg", "conf.d/.hidden.cfg",
                 "conf.d/nested/c.cfg", "conf.d/unclosed[.cfg"]:
        (base / name).write_text("")
    # ConfigParser ends section names at the first ], so bracket classes in
    # include section names are truncated by the reference parser as well.
    path = base / "printer.cfg"
    path.write_text(f"[include {target}]\n" + reference_tests.VALID_PRINTER)
    # Isolate the include pattern from Python's known base-directory glob bug.
    original_glob = glob.glob
    monkeypatch.setattr(python_check.glob, "glob", lambda pattern: original_glob(
        glob.escape(str(base)) + pattern[len(str(base)):]))
    expected = python_check.run_all(printer=str(path))
    result = invoke(rust_binary, "--printer", path, "--json")
    actual = json.loads(result.stdout)
    assert signature(actual) == signature(expected)
    inc = next(c for c in actual["checks"] if c["name"] == "include")
    if count:
        assert inc["detail"].endswith(f"-> {count} file(s)")
    else:
        assert not inc["ok"]
        assert inc["fatal"] == (not any(char in target for char in "*?["))


@pytest.mark.parametrize("args", [[], ["--json"], ["--printer"], ["--printer", "--json"],
    ["--moonraker", ""], ["--printer", "a", "--printer", "b"], ["--unknown"], ["extra"]])
def test_usage_errors_exit_two(rust_binary, args):
    result = invoke(rust_binary, *args)
    assert result.returncode == 2
    assert not result.stdout
    assert "usage:" in result.stderr


@pytest.mark.parametrize("limit", ["inf", "-inf", "NaN", "1e999"])
def test_nonfinite_limits_are_fatal(rust_binary, tmp_path, limit):
    path = tmp_path / "printer.cfg"
    path.write_text(reference_tests.VALID_PRINTER.replace("max_velocity: 300", f"max_velocity: {limit}"))
    result = invoke(rust_binary, "--printer", path, "--json")
    assert result.returncode == 1
    assert "max_velocity" in json.loads(result.stdout)["fatal_checks"]


def test_combined_report_text_and_no_writes(rust_binary, tmp_path):
    printer = tmp_path / "printer.cfg"
    moonraker = tmp_path / "moonraker.conf"
    printer.write_text(reference_tests.VALID_PRINTER)
    moonraker.write_text(reference_tests.VALID_MOONRAKER)
    before = {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in tmp_path.iterdir()}
    result = invoke(rust_binary, "--printer", printer, "--moonraker", moonraker, "--json")
    expected = python_check.run_all(printer=str(printer), moonraker=str(moonraker))
    assert result.returncode == 0
    assert signature(json.loads(result.stdout)) == signature(expected)
    result = invoke(rust_binary, "--printer", printer)
    assert result.returncode == 0 and result.stdout.endswith("VALID\n")
    assert before == {p.name: (p.read_bytes(), p.stat().st_mtime_ns) for p in tmp_path.iterdir()}
