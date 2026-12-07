//! FLUXRAKER can kill its entire caller group with SIGKILL. A separate
//! unprivileged process observes closure of a private socket and terminates
//! the active child group even when the update CLI cannot run a signal handler.
use super::Result;
use std::cell::Cell;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::process::Command;

thread_local! {static CHANNEL:Cell<Option<RawFd>>=const{Cell::new(None)};}

pub struct GroupMonitor {
    channel: Option<UnixStream>,
    pid: libc::pid_t,
}

// Only async-signal-safe calls run in either post-fork context. A single
// process writes each four-byte frame; read can still return partial frames.
unsafe fn send_pid(fd: RawFd, pid: i32) -> bool {
    let bytes = pid.to_ne_bytes();
    let mut sent = 0;
    while sent < bytes.len() {
        let n = unsafe { libc::write(fd, bytes[sent..].as_ptr().cast(), bytes.len() - sent) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 {
            return false;
        }
        sent += n as usize;
    }
    true
}
unsafe fn observe(fd: RawFd) -> ! {
    let mut active = 0;
    let mut frame = [0u8; 4];
    let mut filled = 0;
    loop {
        let n = unsafe { libc::read(fd, frame[filled..].as_mut_ptr().cast(), 4 - filled) };
        if n < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if n <= 0 {
            break;
        }
        filled += n as usize;
        if filled == 4 {
            active = i32::from_ne_bytes(frame);
            filled = 0;
        }
    }
    if active > 0 {
        unsafe {
            // Give sudo the opportunity to relay TERM to the privileged
            // timeout wrapper before removing unprivileged descendants.
            if libc::kill(-active, libc::SIGTERM) == 0 {
                let ts = libc::timespec {
                    tv_sec: 0,
                    tv_nsec: 200_000_000,
                };
                libc::nanosleep(&ts, std::ptr::null_mut());
                libc::kill(-active, libc::SIGKILL);
            }
        }
    }
    unsafe { libc::_exit(0) }
}
impl GroupMonitor {
    pub fn start() -> Result<Self> {
        let (mut client, server) = UnixStream::pair()?;
        // SAFETY: the child performs no allocation or Rust unwinding. It
        // sends readiness only after leaving the caller's process group.
        let pid = unsafe { libc::fork() };
        if pid < 0 {
            return Err(io::Error::last_os_error().into());
        }
        if pid == 0 {
            unsafe {
                libc::close(client.as_raw_fd());
                if libc::setpgid(0, 0) != 0 || !send_pid(server.as_raw_fd(), 1) {
                    libc::_exit(1)
                }
                observe(server.as_raw_fd())
            }
        }
        drop(server);
        let mut ready = [0; 4];
        client.read_exact(&mut ready)?;
        if ready != 1i32.to_ne_bytes() {
            return Err("cannot supervise update process groups".into());
        }
        CHANNEL.set(Some(client.as_raw_fd()));
        Ok(Self {
            channel: Some(client),
            pid,
        })
    }
}
impl Drop for GroupMonitor {
    fn drop(&mut self) {
        CHANNEL.set(None);
        drop(self.channel.take());
        // SAFETY: this PID is our own unreaped child.
        while unsafe { libc::waitpid(self.pid, std::ptr::null_mut(), 0) } < 0
            && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted
        {}
    }
}

pub(super) fn register(command: &mut Command) {
    if let Some(fd) = CHANNEL.get() {
        // SAFETY: Command has already assigned the new process group when
        // pre_exec runs. The socket is close-on-exec. If the launcher dies
        // in spawn, the child publishes its PID before releasing its copy.
        unsafe {
            command.pre_exec(move || {
                if send_pid(fd, libc::getpid()) {
                    Ok(())
                } else {
                    Err(io::Error::other("cannot supervise update child"))
                }
            });
        }
    }
}
pub(super) fn finished(pid: u32) -> Result<()> {
    if let Some(fd) = CHANNEL.get() {
        // Successful shell commands may leave background workers. Their
        // group still belongs to this invocation.
        unsafe {
            libc::kill(-(i32::try_from(pid)?), libc::SIGKILL);
        }
        // Borrow the socket through a duplicate; the owning guard stays live.
        let borrowed = unsafe { std::os::fd::BorrowedFd::borrow_raw(fd) };
        UnixStream::from(borrowed.try_clone_to_owned()?).write_all(&0i32.to_ne_bytes())?;
    }
    Ok(())
}
