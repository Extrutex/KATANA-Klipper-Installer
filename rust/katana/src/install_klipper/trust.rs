//! Derive Moonraker trust only from addresses on the IPv4 default interface.
use super::{fail, Result, SECOND};
use crate::report::TrustedClients;
use crate::system::{Cmd, System};
use serde_json::Value;
use std::collections::BTreeSet;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};

const OUTPUT_LIMIT: usize = 256 * 1024;
type Networks = BTreeSet<(IpAddr, u8)>;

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

pub(super) fn explicit(value: &str) -> std::result::Result<Vec<String>, String> {
    let mut networks = Networks::new();
    for item in value.split(',') {
        let parsed = item.split_once('/').and_then(|(address, prefix)| {
            if !prefix.bytes().all(|c| c.is_ascii_digit()) {
                return None;
            }
            let ip = address.parse().ok()?;
            let prefix = prefix.parse().ok()?;
            (network(ip, prefix)? == ip).then_some((ip, prefix))
        });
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

fn discover(sys: &dyn System) -> Result<Vec<String>> {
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
    let mut networks = Networks::new();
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
            .ok_or("invalid prefix length")?;
        networks.insert((network(ip, prefix).ok_or("invalid on-link prefix")?, prefix));
    }
    if networks.is_empty() {
        return fail("no eligible on-link networks");
    }
    Ok(clients(networks))
}

pub(super) fn select(sys: &dyn System, override_list: Option<&[String]>) -> TrustedClients {
    let result = match override_list {
        Some(list) => Ok(list.to_vec()),
        None => discover(sys),
    };
    match result {
        Ok(clients) => TrustedClients { clients, warning: None },
        Err(e) => TrustedClients {
            clients: clients(Networks::new()),
            warning: Some(format!("localhost only ({e}). Edit [authorization] trusted_clients or set --trusted-clients (KATANA_TRUSTED_CLIENTS in Bash).")),
        },
    }
}
