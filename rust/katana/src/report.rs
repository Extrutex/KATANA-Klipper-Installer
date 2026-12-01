//! Shared finding and JSON report contract for read-only checks.

use crate::json::Json;

pub struct Check {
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
