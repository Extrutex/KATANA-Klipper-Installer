//! External programs run through one adapter. Every command carries its own
//! deadline; a timeout or a non-zero exit is an error, never a success.
use super::{fail, Result};
use std::cell::RefCell;
use std::ffi::OsString;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::time::{Duration, Instant};

pub struct Cmd {
    pub program: OsString,
    pub args: Vec<OsString>,
    /// Run through `sudo -- timeout`; noninteractive runs add `-n`.
    pub privileged: bool,
    pub timeout: Duration,
    pub input: Option<Vec<u8>>,
    pub env: Vec<(&'static str, &'static str)>,
}

impl Cmd {
    pub fn new(program: impl Into<OsString>, timeout: Duration) -> Self {
        Self {
            program: program.into(),
            args: Vec::new(),
            privileged: false,
            timeout,
            input: None,
            env: Vec::new(),
        }
    }
    pub fn sudo(program: impl Into<OsString>, timeout: Duration) -> Self {
        Self {
            privileged: true,
            ..Self::new(program, timeout)
        }
    }
    pub fn arg(mut self, arg: impl Into<OsString>) -> Self {
        self.args.push(arg.into());
        self
    }
    pub fn args<I: IntoIterator<Item = S>, S: Into<OsString>>(mut self, args: I) -> Self {
        self.args.extend(args.into_iter().map(Into::into));
        self
    }
    pub fn input(mut self, data: &[u8]) -> Self {
        self.input = Some(data.to_vec());
        self
    }
    pub fn env(mut self, key: &'static str, value: &'static str) -> Self {
        self.env.push((key, value));
        self
    }
    /// Short human label for messages: program and the first operand.
    pub fn label(&self) -> String {
        let mut label = self.program.to_string_lossy().into_owned();
        if let Some(first) = self
            .args
            .iter()
            .find(|a| !a.to_string_lossy().starts_with('-'))
        {
            label.push(' ');
            label.push_str(&first.to_string_lossy());
        }
        label
    }
}

pub struct Output {
    pub status: ExitStatus,
    pub stdout: String,
}

pub trait System {
    fn open_log(&self, path: &Path) -> Result<()>;
    fn euid(&self) -> u32;
    /// Spawn errors and deadline expiry are `Err`; the exit status is in `Output`.
    fn exec(&self, cmd: &Cmd, capture: bool) -> Result<Output>;
    fn pause(&self, duration: Duration);
    /// Progress line for the operator; never part of the JSON report.
    fn progress(&self, message: &str);
}

/// Run a command and turn a non-zero exit into an error.
pub fn run(system: &dyn System, cmd: Cmd) -> Result<()> {
    let out = system.exec(&cmd, false)?;
    if !out.status.success() {
        return fail(format!("{} failed ({})", cmd.label(), out.status));
    }
    Ok(())
}

/// Deadline-bounded host adapter. Command output goes to the explicit log file.
pub struct Host {
    pub noninteractive: bool,
    pub log: RefCell<Option<File>>,
}

impl Host {
    fn sink(&self) -> Stdio {
        match self.log.borrow().as_ref().map(File::try_clone) {
            Some(Ok(file)) => Stdio::from(file),
            _ => Stdio::null(),
        }
    }
}

// sudo relays TERM to its privileged command. Unprivileged jobs have a
// dedicated process group, so compilers and other helpers receive it too.
fn stop(child: &mut Child, group: bool) {
    use rustix::process::{kill_process, kill_process_group, Pid, Signal};
    if let Some(pid) = i32::try_from(child.id()).ok().and_then(Pid::from_raw) {
        let signal = if group {
            kill_process_group
        } else {
            kill_process
        };
        let _ = signal(pid, Signal::TERM);
        let grace = Instant::now() + Duration::from_secs(10);
        while Instant::now() < grace {
            if matches!(child.try_wait(), Ok(Some(_))) {
                // The leader exiting does not imply its children exited.
                if group {
                    let _ = signal(pid, Signal::KILL);
                }
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = signal(pid, Signal::KILL);
    }
    let _ = child.wait();
}

impl System for Host {
    fn open_log(&self, path: &Path) -> Result<()> {
        *self.log.borrow_mut() = Some(super::open_log(path)?);
        Ok(())
    }

    fn euid(&self) -> u32 {
        rustix::process::geteuid().as_raw()
    }

    fn exec(&self, cmd: &Cmd, capture: bool) -> Result<Output> {
        let mut command = if cmd.privileged {
            let mut c = Command::new("sudo");
            if self.noninteractive {
                c.arg("-n");
            }
            // coreutils timeout runs as root and can kill the root command;
            // a signal from this unprivileged process only reaches sudo.
            c.args(["--", "timeout", "-k", "10"])
                .arg(format!("{}s", cmd.timeout.as_secs()))
                .arg(&cmd.program);
            c
        } else {
            let mut c = Command::new(&cmd.program);
            c.process_group(0);
            c
        };
        command
            .args(&cmd.args)
            .envs(cmd.env.iter().copied())
            .stdin(if cmd.input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(if capture { Stdio::piped() } else { self.sink() })
            .stderr(self.sink());
        let mut child = {
            #[cfg(test)]
            let _guard = crate::INSTALL_FD_GUARD.write().unwrap();
            command.spawn()
        }
        .map_err(|e| format!("cannot start {}: {e}", cmd.program.to_string_lossy()))?;
        let reader = child.stdout.take().map(|mut out| {
            std::thread::spawn(move || {
                let mut text = Vec::new();
                // Captured queries are short; cap what is kept in memory.
                let _ = (&mut out).take(64 * 1024).read_to_end(&mut text);
                let _ = std::io::copy(&mut out, &mut std::io::sink());
                text
            })
        });
        if let (Some(data), Some(mut stdin)) = (&cmd.input, child.stdin.take()) {
            // A failed write shows up as the command's own failure status.
            let _ = stdin.write_all(data);
        }
        let grace = if cmd.privileged { 30 } else { 0 };
        let deadline = Instant::now() + cmd.timeout + Duration::from_secs(grace);
        let status = loop {
            if let Some(status) = child.try_wait()? {
                if reader.as_ref().is_none_or(|r| r.is_finished()) {
                    break status;
                }
            }
            if Instant::now() >= deadline {
                stop(&mut child, !cmd.privileged);
                return fail(format!(
                    "{} timed out after {} s",
                    cmd.label(),
                    cmd.timeout.as_secs()
                ));
            }
            std::thread::sleep(Duration::from_millis(100));
        };
        // timeout(1) reports an expired deadline as 124 (137 after KILL).
        if cmd.privileged && matches!(status.code(), Some(124 | 137)) {
            return fail(format!(
                "{} timed out after {} s",
                cmd.label(),
                cmd.timeout.as_secs()
            ));
        }
        let stdout = reader
            .map(|r| r.join().unwrap_or_default())
            .unwrap_or_default();
        Ok(Output {
            status,
            stdout: String::from_utf8_lossy(&stdout).into_owned(),
        })
    }

    fn pause(&self, duration: Duration) {
        std::thread::sleep(duration);
    }

    fn progress(&self, message: &str) {
        eprintln!("katana: {message}");
        if let Some(log) = self.log.borrow_mut().as_mut() {
            let _ = writeln!(log, "katana: {message}");
        }
    }
}
