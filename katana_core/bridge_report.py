"""Validate the report/exit-code boundary before Bash acts on a check backend.

This transitional JSON decoder is shared by the explicitly selected Rust binary
and the Python fallback. It emits validated JSON for checks and a single escaped message for UI and core installs.
"""
from __future__ import annotations

import argparse
import json
import re
import sys


CORE_COMMANDS = ("install-klipper", "plan-klipper", "install-moonraker", "plan-moonraker")
ENV_CHECKS = frozenset((
    "not_root", "os", "disk_space", "connectivity", "time_sync", "binaries", "apt_packages",
))


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON field: {key}")
        result[key] = value
    return result


def _one(checks, name):
    matches = [check for check in checks if check["name"] == name]
    if len(matches) != 1:
        raise ValueError(f"report requires exactly one {name} finding")
    return matches[0]


def validate(report, command, status, targets=()):
    if not isinstance(report, dict) or type(report.get("ready")) is not bool:
        raise ValueError("report must contain boolean ready")
    checks = report.get("checks")
    if not isinstance(checks, list) or not checks:
        raise ValueError("report must contain nonempty checks")
    for check in checks:
        if not isinstance(check, dict):
            raise ValueError("check must be an object")
        if not isinstance(check.get("name"), str) or not re.fullmatch(r"[a-z][a-z0-9_]*", check["name"]):
            raise ValueError("invalid check name")
        if any(type(check.get(key)) is not bool for key in ("ok", "fatal")):
            raise ValueError("check flags must be booleans")
        if check["ok"] and check["fatal"]:
            raise ValueError("successful check cannot be fatal")
        if not isinstance(check.get("detail"), str):
            raise ValueError("check detail must be a string")
        # Rendering one finding must not inject additional terminal/log records.
        check["detail"] = "".join(
            char if char.isprintable() else repr(char)[1:-1] for char in check["detail"]
        )
        if command == "env-check" and check["name"] in ("binaries", "apt_packages") and "missing" not in check:
            raise ValueError("dependency check must list missing packages")
        if "missing" in check:
            missing = check["missing"]
            if check["name"] not in ("binaries", "apt_packages") or not isinstance(missing, list):
                raise ValueError("missing packages allowed only on dependency checks")
            if any(not isinstance(pkg, str) or not re.fullmatch(r"[a-z0-9][a-z0-9+.-]*", pkg)
                   or pkg.endswith(("+", "-")) for pkg in missing):
                raise ValueError("invalid missing package name")
            if check["ok"] != (not missing):
                raise ValueError("dependency verdict disagrees with missing packages")
    names = {check["name"] for check in checks}
    if command == "env-check" and (names != ENV_CHECKS or len(checks) != len(ENV_CHECKS)):
        raise ValueError("incomplete environment report")
    if command in ("install-ui", "plan-ui"):
        if len(targets) != 1 or targets[0] not in ("mainsail", "fluidd", "horizon"):
            raise ValueError("installer report requires one requested UI")
        prefix = "install" if command == "install-ui" else "plan"
        check = _one(checks, f"{prefix}_{targets[0]}")
        if len(checks) != 1 or check["ok"] == check["fatal"]:
            raise ValueError("incomplete installer result")
    if command in CORE_COMMANDS:
        action, component = command.split("-")
        check = _one(checks, f"{action}_{component}")
        if len(checks) != 1 or check["ok"] == check["fatal"]:
            raise ValueError("incomplete installer result")
    if command == "config-check":
        if not targets or set(targets) - {"moonraker", "printer"}:
            raise ValueError("config report requires an explicit requested scope")
        for target in set(targets):
            syntax = _one(checks, f"{target}_syntax")
            if not syntax["ok"]:
                if not syntax["fatal"]:
                    raise ValueError("syntax failure must be fatal")
                continue
            if target == "moonraker":
                server = _one(checks, "server_section")
                if server["ok"]:
                    _one(checks, "server_port")
                    _one(checks, "authorization")
                elif not server["fatal"]:
                    raise ValueError("missing server section must be fatal")
            else:
                printer = _one(checks, "printer_section")
                if "mcu" not in names:
                    raise ValueError("printer report has no MCU check")
                if printer["ok"]:
                    _one(checks, "kinematics")
                elif not printer["fatal"]:
                    raise ValueError("missing printer section must be fatal")
                if ("max_velocity" in names) != ("max_accel" in names):
                    raise ValueError("motion limit checks must be reported together")
        actual_targets = {name.removesuffix("_syntax") for name in names
                          if name in ("moonraker_syntax", "printer_syntax")}
        if actual_targets != set(targets):
            raise ValueError("config report scope differs from requested files")
    fatal = [check["name"] for check in checks if check["fatal"]]
    if report.get("fatal_checks") != fatal or report["ready"] != (not fatal):
        raise ValueError("inconsistent report verdict")
    if status != (0 if report["ready"] else 1):
        raise ValueError("report verdict disagrees with process exit status")
    return report


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--command", choices=("env-check", "config-check", "install-ui", "plan-ui") + CORE_COMMANDS, required=True)
    parser.add_argument("--status", type=int, choices=(0, 1), required=True)
    parser.add_argument("--scope", choices=("moonraker", "printer", "mainsail", "fluidd", "horizon"), action="append", default=[])
    args = parser.parse_args(argv)
    try:
        report = json.load(sys.stdin, object_pairs_hook=_unique_object)
        validate(report, args.command, args.status, args.scope)
    except (ValueError, TypeError, OSError) as exc:
        print(f"invalid check report: {exc}", file=sys.stderr)
        return 2
    if args.command in ("install-ui", "plan-ui") + CORE_COMMANDS:
        print(report["checks"][0]["detail"])
        return 0
    json.dump(report, sys.stdout)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
