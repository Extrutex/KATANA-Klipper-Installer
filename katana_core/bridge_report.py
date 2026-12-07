"""Validate the report/exit-code boundary before Bash acts on a check backend.

This transitional JSON decoder is shared by the explicitly selected Rust binary
and the Python fallback. It emits validated JSON for checks and a single escaped message for UI and core installs.
"""
from __future__ import annotations

import argparse
import ipaddress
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
        if check["ok"] and check["name"] in ("plan_moonraker", "install_moonraker"):
            if "trust_preserved" in check:
                if check["trust_preserved"] is not True or "trusted_clients" in check:
                    raise ValueError("invalid preserved trust result")
            elif "trusted_clients" not in check:
                raise ValueError("missing Moonraker trusted clients")
        if "trusted_clients" in check:
            clients = check["trusted_clients"]
            if not isinstance(clients, list) or clients[:2] != ["127.0.0.1", "::1"]:
                raise ValueError("invalid trusted clients")
            for cidr in clients[2:]:
                if not isinstance(cidr, str) or not re.fullmatch(r"[a-fA-F0-9:.]+/[0-9]+", cidr):
                    raise ValueError("invalid trusted network")
                if ipaddress.ip_network(cidr).prefixlen == 0:
                    raise ValueError("invalid trusted network prefix")
        if "trust_warning" in check:
            warning = check["trust_warning"]
            if "trusted_clients" not in check or not isinstance(warning, str) or not warning.isprintable():
                raise ValueError("invalid trusted clients warning")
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
    if command == "env-check":
        expected = ENV_CHECKS
        if "cancelled" in names:
            if not _one(checks, "cancelled")["fatal"]:
                raise ValueError("environment cancellation must be fatal")
            expected = expected | {"cancelled"}
        if names != expected or len(checks) != len(expected):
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


def render_headless(report, args):
    """Require the requested sequence, including all read-only plans on success."""
    if (report.get("profile"), report.get("ui"), report.get("operation")) != (
        args.profile, args.ui, args.mode
    ):
        raise ValueError("headless result does not match request")
    refused = args.mode == "install" and args.confirmed == "0"
    if refused != (args.status == 3) or args.status not in (0, 1, 3):
        raise ValueError("invalid headless exit status")
    validate(report, "headless", 1 if refused else args.status)
    checks = report["checks"]
    if any(c["ok"] == c["fatal"] for c in checks):
        raise ValueError("ambiguous headless outcome")
    steps = ["klipper", "moonraker"]
    if args.profile == "standard" and args.ui != "none":
        steps.append(args.ui)
    plans = steps if args.mode == "plan" else steps[2:] + steps[:2]
    expected = ["plan_" + name for name in plans]
    if refused:
        expected = ["confirmation"]
    elif args.mode == "install" and args.status == 1 and [c["name"] for c in checks] == ["lock"]:
        expected = ["lock"]
    elif args.mode == "install":
        expected += ["environment"] + ["install_" + name for name in steps]
        if args.status:
            if not checks[-1]["fatal"] or any(c["fatal"] for c in checks[:-1]):
                raise ValueError("installation continued after failure")
            expected = expected[:len(checks)]
    if [c["name"] for c in checks] != expected:
        raise ValueError("incomplete or unexpected headless sequence")
    if args.mode == "plan":
        ui = "none (profile minimal has no UI)" if args.profile == "minimal" else (
            "none (--ui none)" if args.ui == "none" else args.ui)
        print(f"KATANA headless plan\n  profile: {args.profile}\n  ui:      {ui}\n  steps:")
        for index, (step, check) in enumerate(zip(steps, checks), 1):
            reason = "" if check["ok"] else "   BLOCKED: " + check["detail"]
            print(f"    {index}. {step}{reason}")
            if step == "moonraker" and check["ok"]:
                clients = check.get("trusted_clients")
                summary = "keep existing moonraker.conf settings" if clients is None else ", ".join(clients)
                if check.get("trust_warning"):
                    summary += ". Warning: " + check["trust_warning"]
                print("       Trusted clients: " + summary)
        if args.status:
            print("  result:  BLOCKED — this run would fail; fix the step above first")
        return
    for check in checks:
        name, detail = check["name"], check["detail"]
        if name == "confirmation":
            print("KATANA: refusing to install unattended without --yes.", file=sys.stderr)
            print(f"        Preview the plan first: katanaos.sh install --profile {args.profile} --dry-run", file=sys.stderr)
        elif name == "lock":
            print(detail, file=sys.stderr)
        elif name.startswith("plan_") and check["fatal"]:
            print(f"KATANA: step '{name[5:]}' is BLOCKED: {detail} — nothing installed.", file=sys.stderr)
        elif name == "environment":
            if check["fatal"]:
                print(detail, "KATANA: environment check failed.", sep="\n", file=sys.stderr)
            else:
                if detail != "ready":
                    print(f"KATANA: warning: {detail}", file=sys.stderr)
                print(f"KATANA headless install — profile {args.profile}, ui {args.ui}")
        elif name.startswith("install_"):
            step = name[8:]
            print(f"── {step} ──")
            if check["fatal"]:
                print(f"KATANA: step '{step}' aborted — {detail}", file=sys.stderr)
                print(f"KATANA: step '{step}' failed.", file=sys.stderr)
            else:
                print(detail)
    if args.status == 0:
        print("KATANA headless install complete.")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--command", choices=("env-check", "config-check", "install-ui", "plan-ui", "headless") + CORE_COMMANDS, required=True)
    parser.add_argument("--status", type=int, choices=(0, 1, 3), required=True)
    parser.add_argument("--scope", choices=("moonraker", "printer", "mainsail", "fluidd", "horizon"), action="append", default=[])
    parser.add_argument("--profile", choices=("minimal", "standard"))
    parser.add_argument("--ui", choices=("none", "mainsail", "fluidd", "horizon"))
    parser.add_argument("--mode", choices=("plan", "install"))
    parser.add_argument("--confirmed", choices=("0", "1"))
    args = parser.parse_args(argv)
    try:
        report = json.load(sys.stdin, object_pairs_hook=_unique_object)
        if args.command == "headless":
            if not isinstance(report, dict):
                raise ValueError("expected a headless report")
            render_headless(report, args)
            return 0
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
