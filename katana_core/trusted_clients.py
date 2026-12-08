"""Resolve a new Moonraker config's trusted clients for the shell installer."""

import ipaddress
import json
import os
import selectors
import signal
import subprocess
import sys
import time

LIMIT = 256 * 1024
LOOPBACK = ["127.0.0.1", "::1"]
OVERRIDE_ERROR = "KATANA_TRUSTED_CLIENTS requires comma-separated network CIDRs with nonzero prefixes and no host bits"

ULA = ipaddress.IPv6Network("fc00::/7")
PRIVATE_SPACE = {
    4: tuple(map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))),
    6: (ULA,),
}
GUA = ipaddress.IPv6Network("2000::/3")


def invalid_constant(_):
    raise ValueError("invalid ip JSON")


def query(*args):
    try:
        proc = subprocess.Popen(["ip", *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError as exc:
        raise ValueError("ip unavailable or query timed out") from exc
    deadline = time.monotonic() + 3
    data = bytearray()
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            while selector.select(max(0, deadline - time.monotonic())):
                chunk = os.read(proc.stdout.fileno(), min(65536, LIMIT + 1 - len(data)))
                if not chunk:
                    break
                data.extend(chunk)
                if len(data) > LIMIT:
                    raise ValueError("ip output exceeds size limit")
            else:
                raise ValueError("ip unavailable or query timed out")
        if proc.wait(timeout=max(0, deadline - time.monotonic())):
            raise ValueError("ip query failed")
    except subprocess.TimeoutExpired as exc:
        raise ValueError("ip unavailable or query timed out") from exc
    finally:
        if proc.returncode is None:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except PermissionError:
                # A restricted host may permit signalling only the direct child.
                proc.kill()
            proc.wait()
        proc.stdout.close()
    try:
        return json.loads(data.decode("utf-8"), parse_constant=invalid_constant)
    except (ValueError, RecursionError) as exc:
        raise ValueError("invalid ip JSON") from exc


def devices(routes):
    if not isinstance(routes, list):
        raise ValueError("invalid route data")
    result = set()
    for route in routes:
        if route.get("dst", "default") not in ("default", "0.0.0.0/0"):
            raise ValueError("unexpected destination in default route data")
        hops = route.get("nexthops", [route])
        if not isinstance(hops, list) or not hops:
            raise ValueError("invalid route data")
        if "dev" in route and "nexthops" in route:
            hops = [route, *hops]
        for hop in hops:
            dev = hop.get("dev")
            if not isinstance(dev, str) or not dev or not dev.isprintable():
                raise ValueError("default route has no usable interface")
            result.add(dev)
    if not result:
        raise ValueError("no IPv4 default route")
    if len(result) != 1:
        raise ValueError("IPv4 default routes use different interfaces")
    return result.pop()


def has_indirect_hop(route):
    return any(key in route for key in ("gateway", "via", "nhid", "encap"))


def on_link(route, dev, version):
    if (route.get("type", "unicast") != "unicast" or route.get("scope") == "host"
            or route.get("dev", dev) != dev or has_indirect_hop(route)):
        return False
    if "nexthops" in route:
        hops = route["nexthops"]
        return (version == 6 and isinstance(hops, list) and (route.get("dev") == dev or bool(hops))
                and all(isinstance(hop, dict) and hop.get("dev", route.get("dev")) == dev
                        and not has_indirect_hop(hop) for hop in hops))
    return (route.get("dev") == dev
            and (version == 6 or route.get("scope") == "link" or route.get("protocol") == "kernel"))


def route_networks(dev, version):
    routes = query("-j", f"-{version}", "route", "show", "table", "all")
    if not isinstance(routes, list):
        raise ValueError("invalid connected route data")
    direct, routed = set(), set()
    for route in routes:
        if not isinstance(route, dict):
            raise ValueError("invalid connected route data")
        dst = route.get("dst", "default")
        if dst in ("default", "0.0.0.0/0", "::/0"):
            continue
        try:
            address, sep, prefix = dst.partition("/")
            net = parse_network(address, prefix if sep else ("32" if version == 4 else "128"))
            if net.version != version:
                raise ValueError
        except (ValueError, AttributeError) as exc:
            raise ValueError("invalid connected route prefix") from exc
        if local_host_route(route, net):
            continue
        if "from" in route:
            reason = "source-specific route"
        elif str(route.get("table", "main")) not in ("main", "254"):
            reason = "non-main table"
        elif not on_link(route, dev, version):
            reason = "off-link route"
        else:
            direct.add(net)
            continue
        routed.add((net, reason))
    return direct, routed


def local_host_route(route, net):
    hops = route.get("nexthops", [])
    return (net.prefixlen == net.max_prefixlen and str(route.get("table")) in ("local", "255")
            and route.get("type") in ("local", "broadcast", "anycast")
            and not has_indirect_hop(route) and isinstance(hops, list)
            and all(isinstance(hop, dict) and not has_indirect_hop(hop) for hop in hops))


def discover():
    dev = devices(query("-j", "-4", "route", "show", "default"))
    interfaces = query("-j", "addr", "show", "dev", dev)
    if not isinstance(interfaces, list) or len(interfaces) != 1:
        raise ValueError("invalid interface data")
    interface = interfaces[0]
    if interface.get("ifname") != dev:
        raise ValueError("unexpected interface in ip output")
    if not isinstance(interface.get("addr_info"), list):
        raise ValueError("invalid address data")
    addresses = set()
    for addr in interface["addr_info"]:
        family, scope = addr["family"], addr["scope"]
        if not isinstance(scope, str) or not isinstance(family, str):
            raise ValueError("invalid address data")
        if (family == "inet6" and scope != "global") or scope == "host" or "peer" in addr:
            continue
        flags = addr.get("flags", [])
        if not isinstance(flags, list):
            raise ValueError("invalid address flags")
        skip = False
        for flag in ("temporary", "deprecated", "tentative", "dadfailed"):
            if not isinstance(addr.get(flag, False), bool):
                raise ValueError("invalid address flag")
            skip |= addr.get(flag, False) or flag in flags
        if skip or addr.get("preferred_life_time") == 0:
            continue
        ip = parse_address(addr["local"])
        if family != ("inet" if ip.version == 4 else "inet6"):
            raise ValueError("address family mismatch")
        if ip.version == 4:
            if ip.is_link_local or ip.is_loopback:
                continue
        elif ip not in ULA and ip not in GUA:
            continue
        prefix = addr["prefixlen"]
        if type(prefix) is not int or not 1 <= prefix <= ip.max_prefixlen:
            raise ValueError("invalid on-link prefix")
        addresses.add(ip)
    networks = set()
    routed = set()
    for version in sorted({ip.version for ip in addresses}):
        routes, conflicts = route_networks(dev, version)
        routed.update(conflicts)
        for ip in addresses:
            if ip.version == version:
                matches = (route for route in routes if ip in route)
                closest = max(matches, key=lambda route: route.prefixlen, default=None)
                if closest is not None:
                    networks.add(closest)
    if not networks:
        raise ValueError("no eligible on-link networks")
    private = {net for net in networks if any(net.subnet_of(space) for space in PRIVATE_SPACE[net.version])}
    public = sorted(networks - private, key=lambda net: (net.version, net))
    reasons = []
    conflicts = sorted(routed, key=lambda entry: (entry[0].version, *entry))
    for candidate in sorted(private, key=lambda net: (net.version, net)):
        for subnet, reason in conflicts:
            if subnet.version == candidate.version and subnet.subnet_of(candidate):
                private.remove(candidate)
                reasons.append(f"{candidate} not trusted automatically: conflicting route {subnet} ({reason})")
                break
    if public:
        prefixes = ", ".join(map(str, public))
        reasons.append(f"{prefixes} not trusted automatically (public network)")
    warning = ""
    if reasons:
        warning = ". ".join(reasons) + " — use --trusted-clients / KATANA_TRUSTED_CLIENTS to allow"
        if not private:
            warning = "localhost only. " + warning
    return private, warning


def parse_address(text):
    if not isinstance(text, str) or "%" in text:
        raise ValueError("invalid local address")
    try:
        return ipaddress.ip_address(text)
    except ValueError as exc:
        raise ValueError("invalid local address") from exc


def parse_network(address, prefix):
    ip = parse_address(address)
    if not prefix.isascii() or not prefix.isdigit() or not 1 <= int(prefix) <= ip.max_prefixlen:
        raise ValueError("invalid network prefix")
    return ipaddress.ip_network((ip, int(prefix)))


def explicit(value):
    networks = set()
    for item in value.split(","):
        address, prefix = item.split("/")
        networks.add(parse_network(address, prefix))
    return networks


def format_network(network):
    ip = network.network_address
    if ip.version == 6 and ip.ipv4_mapped is not None:
        return f"::ffff:{ip.ipv4_mapped}/{network.prefixlen}"
    return str(network)


def main(mode, override=None):
    warning = ""
    if override is not None:
        try:
            networks = explicit(override)
        except ValueError:
            print(OVERRIDE_ERROR, file=sys.stderr)
            return 2
    elif mode == "validate":
        return 0
    else:
        try:
            networks, warning = discover()
        except (ValueError, KeyError, TypeError, AttributeError) as exc:
            reason = str(exc) if isinstance(exc, ValueError) else "invalid ip JSON"
            networks = set()
            warning = (f"localhost only ({reason}). Edit [authorization] trusted_clients or set "
                       "--trusted-clients (KATANA_TRUSTED_CLIENTS in Bash).")
    networks.difference_update(ipaddress.ip_network(ip) for ip in LOOPBACK)
    clients = LOOPBACK + [format_network(n) for n in sorted(networks, key=lambda n: (n.version, n))]
    if mode == "plan":
        print("Trusted clients: " + ", ".join(clients) + (". Warning: " + warning if warning else ""))
    elif mode == "config":
        if warning:
            print("Warning: " + warning, file=sys.stderr)
        print("\n".join("    " + client for client in clients))
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))
