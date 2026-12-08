//! Shared finding and JSON report contract for CLI subcommands.

use crate::json::Json;

pub struct TrustedClients {
    pub clients: Vec<String>,
    pub warning: Option<String>,
}

impl TrustedClients {
    pub fn summary(&self) -> String {
        let mut detail = format!("Trusted clients: {}", self.clients.join(", "));
        if let Some(reason) = &self.warning {
            detail.push_str(&format!(". Warning: {reason}"));
        }
        detail
    }
}

pub const KEPT_TRUST: &str = "Trusted clients: keep existing moonraker.conf settings";

pub struct Check {
    pub trust: Option<TrustedClients>,
    pub name: &'static str,
    pub ok: bool,
    pub fatal: bool,
    pub detail: String,
    pub missing: Option<Vec<String>>,
}

impl Check {
    pub fn new(name: &'static str, ok: bool, fatal: bool, detail: String) -> Check {
        Check {
            name,
            ok,
            fatal,
            detail,
            missing: None,
            trust: None,
        }
    }

    fn to_json(&self) -> Json {
        let mut fields = vec![
            ("name", Json::str(self.name)),
            ("ok", Json::Bool(self.ok)),
            ("fatal", Json::Bool(self.fatal)),
            ("detail", Json::str(self.detail.clone())),
        ];
        if let Some(m) = &self.missing {
            fields.push((
                "missing",
                Json::Arr(m.iter().map(|s| Json::str(s.clone())).collect()),
            ));
        }
        if let Some(trust) = &self.trust {
            fields.push((
                "trusted_clients",
                Json::Arr(trust.clients.iter().cloned().map(Json::str).collect()),
            ));
            if let Some(reason) = &trust.warning {
                fields.push(("trust_warning", Json::str(reason)));
            }
        } else if self.ok && matches!(self.name, "plan_moonraker" | "install_moonraker") {
            fields.push(("trust_preserved", Json::Bool(true)));
        }
        Json::Obj(fields)
    }
}

pub struct Report {
    pub checks: Vec<Check>,
}

impl Report {
    pub fn fatal_checks(&self) -> Vec<&'static str> {
        self.checks
            .iter()
            .filter(|c| c.fatal)
            .map(|c| c.name)
            .collect()
    }

    pub fn ready(&self) -> bool {
        self.fatal_checks().is_empty()
    }

    pub fn to_json(&self) -> Json {
        Json::Obj(vec![
            ("ready", Json::Bool(self.ready())),
            (
                "fatal_checks",
                Json::Arr(self.fatal_checks().into_iter().map(Json::str).collect()),
            ),
            (
                "checks",
                Json::Arr(self.checks.iter().map(Check::to_json).collect()),
            ),
        ])
    }

    pub fn render_text(&self) -> String {
        self.render_text_with_summary("READY")
    }

    pub fn render_text_with_summary(&self, summary: &str) -> String {
        let mut out = String::new();
        for c in &self.checks {
            let mark = if c.ok {
                "OK "
            } else if c.fatal {
                "!! "
            } else {
                "warn"
            };
            out.push_str(&format!("[{}] {}: {}\n", mark, c.name, c.detail));
        }
        if self.ready() {
            out.push_str(summary);
            out.push('\n');
        } else {
            out.push_str(&format!("FATAL: {}\n", self.fatal_checks().join(", ")));
        }
        out
    }
}
