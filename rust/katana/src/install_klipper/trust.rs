//! Confirm private on-link networks on the IPv4 default interface.
use super::{fail, Result, SECOND};
use crate::report::TrustedClients;
use crate::system::{Cmd, System};
use serde_json::Value;
use std::collections::BTreeSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

const OUTPUT_LIMIT: usize = 256 * 1024;
type Networks = BTreeSet<(IpAddr, u8)>;
type Conflicts = BTreeSet<(IpAddr, u8, &'static str)>;

fn network(ip: IpAddr, prefix: u8) -> Option<IpAddr> {
    match ip {
        IpAddr::V4(a) if (1..=32).contains(&prefix) => {
            Some(Ipv4Addr::from(u32::from(a) & (u32::MAX << (32 - prefix))).into())
        }
        IpAddr::V6(a) if (1..=128).contains(&prefix) => {
            Some(Ipv6Addr::from(u128::from(a) & (u128::MAX << (128 - prefix))).into())
        }
        _ => None,
    }
}

fn clients(networks: Networks) -> Vec<String> {
    let mut list = vec!["127.0.0.1".into(), "::1".into()];
    for (ip, prefix) in networks {
        if (ip, prefix) != (Ipv4Addr::LOCALHOST.into(), 32)
            && (ip, prefix) != (Ipv6Addr::LOCALHOST.into(), 128)
        {
            list.push(format!("{ip}/{prefix}"));
        }
    }
    list
}

fn parse_network(address: &str, prefix: &str) -> Option<(IpAddr, u8)> {
    if !prefix.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let ip = address.parse().ok()?;
    let prefix = prefix.parse().ok()?;
    (network(ip, prefix)? == ip).then_some((ip, prefix))
}

pub(super) fn explicit(value: &str) -> std::result::Result<Vec<String>, String> {
    let mut networks = Networks::new();
    for item in value.split(',') {
        let parsed = item
            .split_once('/')
            .and_then(|(address, prefix)| parse_network(address, prefix));
        networks.insert(parsed.ok_or("--trusted-clients requires comma-separated network CIDRs with nonzero prefixes and no host bits")?);
    }
    Ok(clients(networks))
}

fn query(sys: &dyn System, args: &[&str]) -> Result<Value> {
    let cmd = Cmd::new("ip", 3 * SECOND)
        .args(args.iter().copied())
        .hard_deadline()
        .capture_limit(OUTPUT_LIMIT as u64 + 1);
    let output = sys
        .exec(&cmd, true)
        .map_err(|_| "ip unavailable or query timed out")?;
    if !output.status.success() {
        return fail("ip query failed");
    }
    if output.stdout.len() > OUTPUT_LIMIT {
        return fail("ip output exceeds size limit");
    }
    // The host adapter replaces invalid UTF-8 when capturing command output.
    if output.stdout.contains(char::REPLACEMENT_CHARACTER) {
        return fail("invalid ip JSON");
    }
    serde_json::from_str(&output.stdout).map_err(|_| "invalid ip JSON".into())
}

fn default_interface(routes: &Value) -> Result<&str> {
    let mut devices = BTreeSet::new();
    for route in routes.as_array().ok_or("invalid route data")? {
        if route
            .get("dst")
            .is_some_and(|dst| dst != "default" && dst != "0.0.0.0/0")
        {
            return fail("unexpected destination in default route data");
        }
        let hops = match route.get("nexthops") {
            Some(hops) => hops
                .as_array()
                .filter(|v| !v.is_empty())
                .ok_or("invalid route data")?
                .as_slice(),
            None => &[],
        };
        let direct = (hops.is_empty() || route.get("dev").is_some()).then_some(route);
        for hop in direct.into_iter().chain(hops) {
            let dev = hop["dev"]
                .as_str()
                .filter(|s| !s.is_empty() && !s.chars().any(char::is_control))
                .ok_or("default route has no usable interface")?;
            devices.insert(dev);
        }
    }
    match devices.len() {
        0 => fail("no IPv4 default route"),
        1 => Ok(devices.into_iter().next().unwrap()),
        _ => fail("IPv4 default routes use different interfaces"),
    }
}

fn has_indirect_hop(route: &Value) -> bool {
    ["gateway", "via", "nhid", "encap"]
        .iter()
        .any(|key| route.get(key).is_some())
}

fn on_link(route: &Value, dev: &str, ipv4: bool) -> bool {
    if route.get("type").is_some_and(|v| v != "unicast")
        || route["scope"] == "host"
        || route.get("dev").is_some_and(|v| v != dev)
        || has_indirect_hop(route)
    {
        return false;
    }
    let bound = route["dev"] == dev;
    if let Some(hops) = route.get("nexthops") {
        return !ipv4
            && hops.as_array().is_some_and(|hops| {
                (bound || !hops.is_empty())
                    && hops.iter().all(|hop| {
                        hop.is_object()
                            && hop.get("dev").map_or(bound, |v| v == dev)
                            && !has_indirect_hop(hop)
                    })
            });
    }
    bound && (!ipv4 || route["scope"] == "link" || route["protocol"] == "kernel")
}

fn local_host_route(route: &Value, prefix: u8, ipv4: bool) -> bool {
    prefix == if ipv4 { 32 } else { 128 }
        && (route["table"] == "local" || route["table"] == "255" || route["table"] == 255)
        && matches!(
            route["type"].as_str(),
            Some("local" | "broadcast" | "anycast")
        )
        && !has_indirect_hop(route)
        && route.get("nexthops").is_none_or(|hops| {
            hops.as_array().is_some_and(|hops| {
                hops.iter()
                    .all(|hop| hop.is_object() && !has_indirect_hop(hop))
            })
        })
}

fn route_networks(sys: &dyn System, dev: &str, ipv4: bool) -> Result<(Networks, Conflicts)> {
    let family = if ipv4 { "-4" } else { "-6" };
    let routes = query(sys, &["-j", family, "route", "show", "table", "all"])?;
    let mut direct = Networks::new();
    let mut routed = Conflicts::new();
    for route in routes.as_array().ok_or("invalid connected route data")? {
        if !route.is_object() {
            return fail("invalid connected route data");
        }
        let Some(dst) = route.get("dst") else {
            continue;
        };
        let dst = dst.as_str().ok_or("invalid connected route prefix")?;
        if matches!(dst, "default" | "0.0.0.0/0" | "::/0") {
            continue;
        }
        let (address, prefix) = dst
            .split_once('/')
            .unwrap_or((dst, if ipv4 { "32" } else { "128" }));
        let (ip, prefix) = parse_network(address, prefix)
            .filter(|(ip, _)| ip.is_ipv4() == ipv4)
            .ok_or("invalid connected route prefix")?;
        if local_host_route(route, prefix, ipv4) {
            continue;
        }
        let reason = if route.get("from").is_some() {
            "source-specific route"
        } else if route
            .get("table")
            .is_some_and(|t| t != "main" && t != "254" && t != 254)
        {
            "non-main table"
        } else if !on_link(route, dev, ipv4) {
            "off-link route"
        } else {
            direct.insert((ip, prefix));
            continue;
        };
        routed.insert((ip, prefix, reason));
    }
    Ok((direct, routed))
}

fn private_network(ip: IpAddr, prefix: u8) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            let [a, b, _, _] = ip.octets();
            (a == 10 && prefix >= 8)
                || (a == 172 && (16..32).contains(&b) && prefix >= 12)
                || (a == 192 && b == 168 && prefix >= 16)
        }
        IpAddr::V6(ip) => ip.is_unique_local() && prefix >= 7,
    }
}

fn discover(sys: &dyn System) -> Result<TrustedClients> {
    let routes = query(sys, &["-j", "-4", "route", "show", "default"])?;
    let dev = default_interface(&routes)?;
    let addresses = query(sys, &["-j", "addr", "show", "dev", dev])?;
    let [interface] = addresses
        .as_array()
        .ok_or("invalid interface data")?
        .as_slice()
    else {
        return fail("invalid interface data");
    };
    if interface["ifname"].as_str() != Some(dev) {
        return fail("unexpected interface in ip output");
    }
    let mut local_addresses = BTreeSet::new();
    for addr in interface["addr_info"]
        .as_array()
        .ok_or("invalid address data")?
    {
        let family = addr["family"].as_str().ok_or("invalid address data")?;
        let scope = addr["scope"].as_str().ok_or("invalid address data")?;
        if (family == "inet6" && scope != "global") || scope == "host" || addr.get("peer").is_some()
        {
            continue;
        }
        let flags = addr
            .get("flags")
            .map(|v| v.as_array().ok_or("invalid address flags"))
            .transpose()?;
        let mut skip = false;
        for flag in ["temporary", "deprecated", "tentative", "dadfailed"] {
            if let Some(value) = addr.get(flag) {
                skip |= value.as_bool().ok_or("invalid address flag")?;
            }
            if let Some(flags) = flags {
                skip |= flags.iter().any(|v| v.as_str() == Some(flag));
            }
        }
        if skip || addr["preferred_life_time"].as_u64() == Some(0) {
            continue;
        }
        let ip: IpAddr = addr["local"]
            .as_str()
            .and_then(|v| v.parse().ok())
            .ok_or("invalid local address")?;
        match (family, ip) {
            ("inet", IpAddr::V4(ip)) if ip.is_link_local() || ip.is_loopback() => continue,
            ("inet6", IpAddr::V6(ip)) if !(ip.is_unique_local() || ip.segments()[0] >> 13 == 1) => {
                continue
            }
            ("inet", IpAddr::V4(_)) | ("inet6", IpAddr::V6(_)) => (),
            _ => return fail("address family mismatch"),
        }
        let prefix = addr["prefixlen"]
            .as_u64()
            .and_then(|p| u8::try_from(p).ok())
            .ok_or("invalid on-link prefix")?;
        network(ip, prefix).ok_or("invalid on-link prefix")?;
        local_addresses.insert(ip);
    }
    let mut confirmed = Networks::new();
    let mut routed = Conflicts::new();
    for ipv4 in [true, false] {
        let mut addresses = local_addresses
            .iter()
            .filter(|ip| ip.is_ipv4() == ipv4)
            .peekable();
        if addresses.peek().is_none() {
            continue;
        }
        let (routes, conflicts) = route_networks(sys, dev, ipv4)?;
        routed.extend(conflicts);
        for ip in addresses {
            if let Some(route) = routes
                .iter()
                .filter(|(net, len)| network(*ip, *len) == Some(*net))
                .max_by_key(|(_, len)| len)
            {
                confirmed.insert(*route);
            }
        }
    }
    if confirmed.is_empty() {
        return fail("no eligible on-link networks");
    }
    let (mut private, public): (Networks, Networks) = confirmed
        .into_iter()
        .partition(|&(ip, prefix)| private_network(ip, prefix));
    let mut reasons = Vec::new();
    private.retain(|&(ip, len)| {
        if let Some((subnet, prefix, reason)) = routed
            .iter()
            .find(|&&(net, prefix, _)| prefix >= len && network(net, len) == Some(ip))
        {
            reasons.push(format!(
                "{ip}/{len} not trusted automatically: conflicting route {subnet}/{prefix} ({reason})"
            ));
            return false;
        }
        true
    });
    if !public.is_empty() {
        let prefixes = public
            .into_iter()
            .map(|(ip, len)| format!("{ip}/{len}"))
            .collect::<Vec<_>>()
            .join(", ");
        reasons.push(format!(
            "{prefixes} not trusted automatically (public network)"
        ));
    }
    let warning = (!reasons.is_empty()).then(|| {
        let fallback = if private.is_empty() {
            "localhost only. "
        } else {
            ""
        };
        format!(
            "{fallback}{} — use --trusted-clients / KATANA_TRUSTED_CLIENTS to allow",
            reasons.join(". ")
        )
    });
    Ok(TrustedClients {
        clients: clients(private),
        warning,
    })
}

pub(super) fn select(sys: &dyn System, override_list: Option<&[String]>) -> TrustedClients {
    if let Some(list) = override_list {
        return TrustedClients {
            clients: list.to_vec(),
            warning: None,
        };
    }
    match discover(sys) {
        Ok(trust) => trust,
        Err(e) => TrustedClients {
            clients: clients(Networks::new()),
            warning: Some(format!("localhost only ({e}). Edit [authorization] trusted_clients or set --trusted-clients (KATANA_TRUSTED_CLIENTS in Bash).")),
        },
    }
}
