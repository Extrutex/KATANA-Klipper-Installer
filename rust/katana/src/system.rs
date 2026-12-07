//! External programs run through one adapter. Every command carries its own
//! deadline; a timeout or a non-zero exit is an error, never a success.
pub mod update_groups;
use crate::install_klipper::{fail, Result};
use std::cell::{Cell, RefCell};
use std::ffi::OsString;
use std::fs::File;
use std::io::{Read, Write};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::time::{Duration, Instant};

// The CLI runs a single installer. The handler only records the request so
// the normal command loop can reap the child and unwind the transaction.
static INTERRUPTED: AtomicBool = AtomicBool::new(false);
static CANCELLED: AtomicBool = AtomicBool::new(false);

static SIGNAL: AtomicI32 = AtomicI32::new(0);
pub fn cancellation_signal() -> i32 {
    SIGNAL.load(Ordering::Relaxed)
}

extern "C" fn cancel(signal: libc::c_int) {
    SIGNAL.store(signal, Ordering::Relaxed);
    INTERRUPTED.store(true, Ordering::Relaxed);
    CANCELLED.store(true, Ordering::Relaxed);
}

pub fn handle_cancellation() -> Result<()> {
    for signal in [libc::SIGINT, libc::SIGTERM, libc::SIGHUP] {
        // SAFETY: cancel is a process-lifetime C signal handler and only sets an atomic.
        if unsafe { libc::signal(signal, cancel as extern "C" fn(_) as libc::sighandler_t) }
            == libc::SIG_ERR
        {
            return Err(std::io::Error::last_os_error().into());
        }
    }
    Ok(())
}

// The handler continues to record signals during bounded operations whose
// effects must be journalled before rollback. Only delivery is deferred.
thread_local! {
    static RECORDING: Cell<bool> = const { Cell::new(false) };
}

pub fn record_changes(apply: impl FnOnce() -> Result<()>) -> Result<()> {
    finish_change(apply).and(check_cancelled())
}

pub fn interrupted() -> bool {
    INTERRUPTED.load(Ordering::Relaxed)
}

// A bounded filesystem command may already have published its change when
// the signal arrives. Let its caller record ownership before the next check.
pub fn finish_change(apply: impl FnOnce() -> Result<()>) -> Result<()> {
    check_cancelled()?;
    defer_cancellation(apply)
}

// Once rollback owns a transaction, its bounded cleanup must still run.
pub fn defer_cancellation(apply: impl FnOnce() -> Result<()>) -> Result<()> {
    let previous = RECORDING.replace(true);
    let result = apply();
    RECORDING.set(previous);
    result
}

pub fn check_cancelled() -> Result<()> {
    if !RECORDING.get() && CANCELLED.swap(false, Ordering::Relaxed) {
        return fail("installation cancelled");
    }
    Ok(())
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum CaptureMode {
    Truncate,
    Strict,
    OmitOnOverflow,
}

pub struct Cmd {
    pub program: OsString,
    pub args: Vec<OsString>,
    /// Run through `sudo -- timeout`; noninteractive runs add `-n`.
    pub privileged: bool,
    ignore_cached_credentials: bool,
    pub timeout: Duration,
    term_grace: Duration,
    capture_limit: u64,
    inherit_stderr: bool,
    inherit_stdout: bool,
    pub cwd: Option<std::path::PathBuf>,
    capture_mode: CaptureMode,
    capture_diagnostic: bool,
    pub input: Option<Vec<u8>>,
    pub env: Vec<(&'static str, &'static str)>,
}

impl Cmd {
    pub fn new(program: impl Into<OsString>, timeout: Duration) -> Self {
        Self {
            program: program.into(),
            args: Vec::new(),
            privileged: false,
            ignore_cached_credentials: false,
            timeout,
            term_grace: Duration::from_secs(10),
            capture_limit: 64 * 1024,
            inherit_stderr: false,
            inherit_stdout: false,
            cwd: None,
            capture_mode: CaptureMode::Truncate,
            capture_diagnostic: false,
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
    pub fn progress_output(mut self) -> Self {
        self.inherit_stdout = true;
        self.inherit_stderr = true;
        self
    }
    pub fn sudo_probe(timeout: Duration) -> Self {
        Self {
            ignore_cached_credentials: true,
            ..Self::sudo("true", timeout).hard_deadline()
        }
    }
    /// Read-only queries can be killed immediately when their budget expires.
    pub fn hard_deadline(mut self) -> Self {
        self.term_grace = Duration::ZERO;
        self
    }
    pub fn inherit_stderr(mut self) -> Self {
        self.inherit_stderr = true;
        self
    }
    pub fn capture_limit(mut self, bytes: u64) -> Self {
        self.capture_limit = bytes;
        self
    }
    pub fn arg(mut self, arg: impl Into<OsString>) -> Self {
        self.args.push(arg.into());
        self
    }
    pub fn args<I: IntoIterator<Item = S>, S: Into<OsString>>(mut self, args: I) -> Self {
        self.args.extend(args.into_iter().map(Into::into));
        self
    }
    pub fn diagnostic(mut self) -> Self {
        self.capture_diagnostic = true;
        self
    }
    pub fn strict_output(mut self, bytes: u64) -> Self {
        self.capture_limit = bytes;
        self.capture_mode = CaptureMode::Strict;
        self
    }
    pub fn optional_display_output(mut self, bytes: u64) -> Self {
        self.capture_limit = bytes;
        self.capture_mode = CaptureMode::OmitOnOverflow;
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
    fn monitor_update(&self) -> Result<Option<update_groups::GroupMonitor>> {
        Ok(None)
    }
    fn update_download(&self) -> &dyn crate::install_ui::bundle::Download {
        &crate::install_ui::bundle::Curl
    }
    fn update_files(&self) -> &dyn crate::update_api::files::UpdateFiles {
        &crate::update_api::files::Local
    }
    fn open_log(&self, path: &Path) -> Result<()>;
    fn euid(&self) -> u32;
    /// Spawn errors and deadline expiry are `Err`; the exit status is in `Output`.
    fn exec(&self, cmd: &Cmd, capture: bool) -> Result<Output>;
    fn now(&self) -> Instant {
        Instant::now()
    }
    fn pause(&self, duration: Duration);
    /// Progress line for the operator; never part of the JSON report.
    fn progress(&self, message: &str);
}

#[derive(Debug)]
pub struct CommandFailed(String);
impl std::fmt::Display for CommandFailed {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for CommandFailed {}

/// Run a command and turn a non-zero exit into an error.
pub fn run(system: &dyn System, cmd: Cmd) -> Result<()> {
    let out = system.exec(&cmd, false)?;
    if !out.status.success() {
        return Err(CommandFailed(format!("{} failed ({})", cmd.label(), out.status)).into());
    }
    Ok(())
}

/// Deadline-bounded host adapter. Command output goes to the explicit log file.
pub struct Host {
    pub noninteractive: bool,
    pub log: RefCell<Option<File>>,
}

impl Host {
    pub fn new(noninteractive: bool) -> Self {
        Self {
            noninteractive,
            log: RefCell::new(None),
        }
    }

    fn sink(&self) -> Stdio {
        match self.log.borrow().as_ref().map(File::try_clone) {
            Some(Ok(file)) => Stdio::from(file),
            _ => Stdio::null(),
        }
    }
}

// Signal the supervised group and let sudo relay TERM across the privilege boundary.
fn stop(child: &mut Child, group: bool, term_grace: Duration) {
    use rustix::process::{kill_process, kill_process_group, Pid, Signal};
    if let Some(pid) = i32::try_from(child.id()).ok().and_then(Pid::from_raw) {
        let signal = if group {
            kill_process_group
        } else {
            kill_process
        };
        let _ = signal(pid, Signal::TERM);
        let grace = Instant::now() + term_grace;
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

pub fn wait_for(
    child: &mut Child,
    group: bool,
    timeout: Duration,
    term_grace: Duration,
    label: &str,
    finished: impl Fn() -> bool,
) -> Result<ExitStatus> {
    let deadline = Instant::now() + timeout;
    let mut poll = Duration::from_millis(2);
    loop {
        if let Err(e) = check_cancelled() {
            stop(child, group, term_grace);
            return Err(e);
        }
        if let Some(status) = child.try_wait()? {
            if finished() {
                return Ok(status);
            }
        }
        if Instant::now() >= deadline {
            stop(child, group, term_grace);
            return fail(format!("{label} timed out after {} s", timeout.as_secs()));
        }
        std::thread::sleep(poll.min(deadline.saturating_duration_since(Instant::now())));
        poll = (poll * 2).min(Duration::from_millis(100));
    }
}

/// Keep the process group under supervision while a worker consumes binary
/// output. A descendant holding the pipe open is subject to the same deadline.
pub fn stream<T: Send + 'static>(
    command: &mut Command,
    timeout: Duration,
    read: impl FnOnce(std::process::ChildStdout, Option<std::process::ChildStderr>) -> std::io::Result<T>
        + Send
        + 'static,
) -> Result<(ExitStatus, T)> {
    check_cancelled()?;
    update_groups::register(command);
    let mut child = {
        #[cfg(test)]
        let _guard = crate::INSTALL_FD_GUARD.write().unwrap();
        command
            .process_group(0)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .spawn()?
    };
    let stdout = child.stdout.take().ok_or("missing child stdout")?;
    let stderr = child.stderr.take();
    let worker = std::thread::spawn(move || read(stdout, stderr));
    let status = wait_for(
        &mut child,
        true,
        timeout,
        Duration::from_secs(1),
        &command.get_program().to_string_lossy(),
        || worker.is_finished(),
    );
    update_groups::finished(child.id())?;
    let status = status?;
    Ok((status, worker.join().map_err(|_| "output reader failed")??))
}

fn capture_bytes(
    mut stream: impl Read + Send + 'static,
    limit: u64,
) -> std::thread::JoinHandle<std::io::Result<Vec<u8>>> {
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        (&mut stream).take(limit).read_to_end(&mut bytes)?;
        std::io::copy(&mut stream, &mut std::io::sink())?;
        Ok(bytes)
    })
}
impl System for Host {
    fn monitor_update(&self) -> Result<Option<update_groups::GroupMonitor>> {
        Ok(Some(update_groups::GroupMonitor::start()?))
    }
    fn open_log(&self, path: &Path) -> Result<()> {
        *self.log.borrow_mut() = Some(crate::install_klipper::open_log(path)?);
        Ok(())
    }

    fn euid(&self) -> u32 {
        rustix::process::geteuid().as_raw()
    }

    fn exec(&self, cmd: &Cmd, capture: bool) -> Result<Output> {
        check_cancelled()?;
        let grace = if cmd.privileged { 30 } else { 0 };
        let timeout = cmd.timeout + Duration::from_secs(grace);
        // A foreground job signal must reach unattended mutations only after
        // their caller can record the result. Interactive sudo needs the tty.
        let group = !cmd.privileged || self.noninteractive;
        let unattended_apt = cmd.privileged && self.noninteractive && cmd.program == "apt-get";
        let mut command = if cmd.privileged {
            let mut c = Command::new("sudo");
            if self.noninteractive {
                c.arg("-n");
            }
            if cmd.ignore_cached_credentials {
                c.arg("-k");
            }
            // coreutils timeout runs as root and can kill the root command;
            // a signal from this unprivileged process only reaches sudo.
            c.args(["--", "timeout", "-k", "10"])
                .arg(format!("{}s", cmd.timeout.as_secs()));
            if unattended_apt {
                c.args(["env", "DEBIAN_FRONTEND=noninteractive"]);
            }
            c.arg(&cmd.program);
            c
        } else {
            Command::new(&cmd.program)
        };
        if group {
            command.process_group(0);
        }
        if let Some(dir) = &cmd.cwd {
            command.current_dir(dir);
        }
        command.args(&cmd.args);
        if unattended_apt {
            command.args([
                "-o",
                "Dpkg::Options::=--force-confdef",
                "-o",
                "Dpkg::Options::=--force-confold",
            ]);
        }
        command
            .envs(cmd.env.iter().copied())
            .stdin(if cmd.input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(if capture {
                Stdio::piped()
            } else if cmd.inherit_stdout {
                Stdio::inherit()
            } else {
                self.sink()
            })
            .stderr(if cmd.capture_diagnostic {
                Stdio::piped()
            } else if cmd.inherit_stderr {
                Stdio::inherit()
            } else {
                self.sink()
            });
        update_groups::register(&mut command);
        let mut child = {
            #[cfg(test)]
            let _guard = crate::INSTALL_FD_GUARD.write().unwrap();
            command.spawn()
        }
        .map_err(|e| format!("cannot start {}: {e}", cmd.program.to_string_lossy()))?;
        let capture_limit =
            cmd.capture_limit + u64::from(cmd.capture_mode != CaptureMode::Truncate);
        let reader = child
            .stdout
            .take()
            .map(|out| capture_bytes(out, capture_limit));
        let diagnostic = child.stderr.take().map(|out| capture_bytes(out, 4096));
        let writer = child
            .stdin
            .take()
            .zip(cmd.input.clone())
            .map(|(mut stdin, data)| std::thread::spawn(move || stdin.write_all(&data)));
        let status = wait_for(
            &mut child,
            group,
            timeout,
            cmd.term_grace,
            &cmd.label(),
            || {
                reader.as_ref().is_none_or(|r| r.is_finished())
                    && diagnostic.as_ref().is_none_or(|d| d.is_finished())
                    && writer.as_ref().is_none_or(|w| w.is_finished())
            },
        );
        update_groups::finished(child.id())?;
        let status = status?;
        // timeout(1) reports an expired deadline as 124 (137 after KILL).
        if cmd.privileged && matches!(status.code(), Some(124 | 137)) {
            return fail(format!(
                "{} timed out after {} s",
                cmd.label(),
                cmd.timeout.as_secs()
            ));
        }
        if cmd.privileged && matches!(status.code(), Some(125..=127)) {
            return fail(format!(
                "cannot execute {} through sudo/timeout ({status})",
                cmd.label()
            ));
        }
        if let Some(signal) = status.signal() {
            return fail(format!("{} was killed by signal {signal}", cmd.label()));
        }
        if let Some(writer) = writer {
            writer.join().map_err(|_| "input writer failed")??;
        }
        if let Some(reader) = diagnostic {
            let bytes = reader.join().map_err(|_| "diagnostic reader failed")??;
            if !status.success() && !bytes.is_empty() {
                return fail(String::from_utf8_lossy(&bytes).trim_end().to_owned());
            }
        }
        let stdout = match reader {
            Some(r) => r.join().map_err(|_| "output reader failed")??,
            None => Vec::new(),
        };
        let overflow = stdout.len() as u64 > cmd.capture_limit;
        let stdout = match cmd.capture_mode {
            CaptureMode::Strict if overflow => return fail("command output exceeds size limit"),
            CaptureMode::Strict => String::from_utf8(stdout)?,
            CaptureMode::OmitOnOverflow if overflow => String::new(),
            _ => String::from_utf8_lossy(&stdout).into_owned(),
        };
        Ok(Output { status, stdout })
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
