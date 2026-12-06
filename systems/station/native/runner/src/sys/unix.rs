//! What the runner does through the system on macOS and Linux: a Unix socket, a session and a process group of the
//! agent's own, signals.

use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::net::Shutdown;
use std::os::unix::fs::{DirBuilderExt, FileExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicI32, Ordering};

use serde_json::{Value, json};

use super::Signal;

/// Where the parent of a forked runner waits to hear it is ready (see `leave_session`); -1 when there is none.
static READY_FD: AtomicI32 = AtomicI32::new(-1);

/// The longest path a Unix socket takes, its NUL aside (`sun_path` is 104 bytes on macOS, 108 on Linux).
#[cfg(target_os = "macos")]
const SOCKET_PATH_MAX: usize = 103;
#[cfg(not(target_os = "macos"))]
const SOCKET_PATH_MAX: usize = 107;

/// `<dir>/<id>.sock`, or, when that is too long for a socket (a data directory under `~/Library/Application Support`),
/// `/tmp/comma-runner-<uid>/<hash of dir>-<id>.sock`: the hash keeps two directories' runners of one id apart.
pub fn socket_path(dir: &Path, id: &str) -> PathBuf {
    let path = dir.join(format!("{id}.sock"));
    if path.as_os_str().len() <= SOCKET_PATH_MAX {
        return path;
    }
    // FNV-1a over the directory's bytes.
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in dir.as_os_str().as_encoded_bytes() {
        hash = (*byte as u64 ^ hash).wrapping_mul(0x0000_0100_0000_01b3);
    }
    // SAFETY: geteuid has no failure.
    let uid = unsafe { libc::geteuid() };
    PathBuf::from(format!("/tmp/comma-runner-{uid}/{hash:016x}-{id}.sock"))
}

/// Makes the directory `sock` goes in. One outside the runner's `--dir` is in /tmp, where anyone could have made it
/// first: it is used only as this user's own directory, 0700, and not a link.
pub fn create_socket_dir(sock: &Path, dir: &Path) -> Result<(), String> {
    let parent = sock.parent().unwrap_or(dir);
    if parent == dir {
        return Ok(());
    }
    create_dir(parent).map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
    let meta = fs::symlink_metadata(parent).map_err(|e| format!("cannot look at {}: {e}", parent.display()))?;
    use std::os::unix::fs::MetadataExt;
    // SAFETY: geteuid has no failure.
    let uid = unsafe { libc::geteuid() };
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
        return Err(format!("{} is not a directory of this user's alone", parent.display()));
    }
    Ok(())
}

/// Whether a runner listens on `sock` now. Nothing a runner left on disk says so: the record of one that was killed, or
/// of another boot of the machine (a restart, a disk restored from an archive), names a pid that is by now any
/// process's. Asking is only a connection that says nothing, which a runner leaves be (see `connection`).
pub fn answers(sock: &Path) -> bool {
    UnixStream::connect(sock).is_ok()
}

/// The socket is a file: it goes with the others.
pub fn remove_socket(sock: &Path) {
    let _ = fs::remove_file(sock);
}

/// Leaves the starter's session and process group, so that ending those (launchd ending the station, a terminal
/// closing) leaves the runner and its agent be. A group leader cannot setsid: it forks first, and the parent stays
/// only until the child is ready, then exits with what the child would have.
pub fn leave_session() {
    // SAFETY: plain syscalls; this runs before any thread is started, so fork is safe.
    unsafe {
        if libc::getsid(0) == libc::getpid() || libc::setsid() >= 0 {
            return;
        }
        let mut fds = [0; 2];
        if libc::pipe(fds.as_mut_ptr()) != 0 {
            eprintln!("comma-runner: pipe: {}", io::Error::last_os_error());
            std::process::exit(1);
        }
        // The agent must not hold either end, or the parent would wait on it.
        libc::fcntl(fds[0], libc::F_SETFD, libc::FD_CLOEXEC);
        libc::fcntl(fds[1], libc::F_SETFD, libc::FD_CLOEXEC);
        match libc::fork() {
            -1 => {
                eprintln!("comma-runner: fork: {}", io::Error::last_os_error());
                std::process::exit(1);
            }
            0 => {
                libc::close(fds[0]);
                libc::setsid();
                READY_FD.store(fds[1], Ordering::SeqCst);
            }
            child => {
                libc::close(fds[1]);
                let mut byte = 0u8;
                loop {
                    let n = libc::read(fds[0], (&raw mut byte).cast(), 1);
                    if n == 1 {
                        libc::_exit(0);
                    }
                    if n == 0 || io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                        break;
                    }
                }
                // It failed before being ready: its status is ours.
                let mut status = 0;
                while libc::waitpid(child, &mut status, 0) < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {}
                libc::_exit(if libc::WIFEXITED(status) { libc::WEXITSTATUS(status) } else { 1 });
            }
        }
    }
}

/// Tells a forked runner's parent it is ready, so it exits and lets go of the starter.
pub fn ready() {
    let fd = READY_FD.swap(-1, Ordering::SeqCst);
    if fd >= 0 {
        // SAFETY: the pipe's write end, ours alone.
        unsafe {
            libc::write(fd, [1u8].as_ptr().cast(), 1);
            libc::close(fd);
        }
    }
}

pub fn create_dir(dir: &Path) -> io::Result<()> {
    fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)
}

/// Opened for writing, created 0600.
pub fn create_file(options: &mut OpenOptions) -> &mut OpenOptions {
    options.mode(0o600)
}

pub fn write_all_at(file: &File, buf: &[u8], at: u64) -> io::Result<()> {
    file.write_all_at(buf, at)
}

pub fn read_exact_at(file: &File, buf: &mut [u8], at: u64) -> io::Result<()> {
    file.read_exact_at(buf, at)
}


/// Lets go of the starter's stdio: stdout closes (it reads the ready line to its end), and nothing it holds is
/// written to or read from again.
pub fn detach_stdio() {
    // SAFETY: open and dup2 onto the standard descriptors, which nothing else holds on to.
    unsafe {
        let null = libc::open(c"/dev/null".as_ptr(), libc::O_RDWR);
        if null >= 0 {
            for fd in 0..3 {
                libc::dup2(null, fd);
            }
            if null > 2 {
                libc::close(null);
            }
        }
    }
}

pub struct Listener(UnixListener);

impl Listener {
    pub fn bind(sock: &Path) -> Result<Listener, String> {
        // The socket is made 0600 from the start; the umask is the process's, so it is put back right after.
        // SAFETY: umask has no failure; no other thread runs yet.
        let old = unsafe { libc::umask(0o177) };
        let bound = UnixListener::bind(sock);
        unsafe { libc::umask(old) };
        let listener = bound.map_err(|e| format!("cannot listen on {}: {e}", sock.display()))?;
        let _ = fs::set_permissions(sock, fs::Permissions::from_mode(0o600));
        Ok(Listener(listener))
    }

    pub fn accept(&self) -> io::Result<Conn> {
        self.0.accept().map(|(stream, _)| Conn(stream))
    }
}

pub struct Conn(UnixStream);

impl Conn {
    pub fn try_clone(&self) -> io::Result<Conn> {
        self.0.try_clone().map(Conn)
    }

    /// Ends it both ways: its reader sees the end, the station sees it closed.
    pub fn shutdown(&self) {
        let _ = self.0.shutdown(Shutdown::Both);
    }
}

impl Read for Conn {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.0.read(buf)
    }
}

impl Write for Conn {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.0.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}

/// The agent: its pid, which is also its process group.
pub struct Agent {
    pid: i32,
}

#[cfg(target_os = "linux")]
const AGENT_OOM_SCORE_ADJ: &[u8] = b"300";

/// Best-effort OOM firewall: raises the child's Linux `oom_score_adj` before exec so memory-heavy
/// worker processes are reclaimed before the protected station service. Unprivileged processes may
/// always raise `oom_score_adj`; write failures (e.g., already higher or restricted procfs) are
/// ignored so agent startup is never blocked.
#[cfg(target_os = "linux")]
fn raise_oom_score_adj(path: &std::ffi::CStr, score: &[u8]) {
    // SAFETY: only async-signal-safe syscalls (open, write, close, __errno_location) on valid pointers.
    unsafe {
        let fd = libc::open(path.as_ptr(), libc::O_WRONLY | libc::O_CLOEXEC);
        if fd < 0 {
            return;
        }
        let mut rest = score;
        while !rest.is_empty() {
            let n = libc::write(fd, rest.as_ptr().cast(), rest.len());
            if n > 0 {
                rest = &rest[n as usize..];
            } else if n < 0 && *libc::__errno_location() == libc::EINTR {
                continue;
            } else {
                break;
            }
        }
        libc::close(fd);
    }
}

/// Starts the agent in a process group of its own.
pub fn spawn(program: &str, args: &[String], cwd: Option<&Path>) -> io::Result<(Child, Agent)> {
    let mut command = Command::new(program);
    command.args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).process_group(0);
    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }
    #[cfg(target_os = "linux")]
    // SAFETY: raise_oom_score_adj uses only async-signal-safe syscalls and never fails spawn.
    unsafe {
        command.pre_exec(|| {
            raise_oom_score_adj(c"/proc/self/oom_score_adj", AGENT_OOM_SCORE_ADJ);
            Ok(())
        });
    }
    let child = command.spawn()?;
    let pid = child.id() as i32;
    Ok((child, Agent { pid }))
}

impl Agent {
    pub fn pid(&self) -> i32 {
        self.pid
    }

    /// Ends the group just started, whose start did not go through.
    pub fn abandon(&self) {
        // SAFETY: the group was just started and is ours.
        unsafe { libc::kill(-self.pid, libc::SIGKILL) };
    }

    /// Waits for the agent to exit: `ended` is called once it has, before it is reaped (see `signal`). Its exit, as
    /// the runner says it.
    pub fn wait(&self, _child: Child, ended: impl FnOnce()) -> Value {
        let pid = self.pid;
        // It is seen ended before it is reaped, so a `signal` never reaches a pid that was reaped and reused.
        // SAFETY: waitid/waitpid on our own child, with somewhere to write.
        unsafe {
            let mut info: libc::siginfo_t = std::mem::zeroed();
            while libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT) < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {}
        }
        ended();
        let mut status = 0;
        unsafe { while libc::waitpid(pid, &mut status, 0) < 0 && io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {} }
        if libc::WIFSIGNALED(status) {
            json!({"op": "exit", "code": null, "signal": signal_name(libc::WTERMSIG(status))})
        } else {
            json!({"op": "exit", "code": libc::WEXITSTATUS(status), "signal": null})
        }
    }

    /// Sends `signal` to the agent's group, or to it alone. Called with the runner's state locked, so the agent is not
    /// reaped meanwhile (see `wait`): `exiting` is whether it has ended.
    pub fn signal(&self, signal: Signal, group: bool, exiting: bool) -> Result<(), String> {
        let signal = match signal {
            Signal::Term => libc::SIGTERM,
            Signal::Kill => libc::SIGKILL,
            Signal::Int => libc::SIGINT,
        };
        let target = target(self.pid, group, exiting)?;
        // SAFETY: kill on the agent or its group.
        if unsafe { libc::kill(target, signal) } != 0 {
            return Err(format!("signal: {}", io::Error::last_os_error()));
        }
        Ok(())
    }
}

fn signal_name(signal: i32) -> String {
    let name = match signal {
        libc::SIGTERM => "TERM",
        libc::SIGKILL => "KILL",
        libc::SIGINT => "INT",
        libc::SIGHUP => "HUP",
        libc::SIGQUIT => "QUIT",
        libc::SIGABRT => "ABRT",
        libc::SIGSEGV => "SEGV",
        libc::SIGBUS => "BUS",
        libc::SIGILL => "ILL",
        libc::SIGFPE => "FPE",
        libc::SIGPIPE => "PIPE",
        libc::SIGALRM => "ALRM",
        libc::SIGUSR1 => "USR1",
        libc::SIGUSR2 => "USR2",
        other => return other.to_string(),
    };
    name.into()
}

/// Whom a `signal` goes to: the agent's group (which outlives the agent), else the agent alone while it runs.
fn target(pid: i32, group: bool, exiting: bool) -> Result<i32, String> {
    if group {
        Ok(-pid)
    } else if exiting {
        Err("signal: the agent has exited".into())
    } else {
        Ok(pid)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_socket_too_long_for_its_directory_goes_under_tmp() {
        let short = Path::new("/tmp/sfr");
        assert_eq!(socket_path(short, "a"), PathBuf::from("/tmp/sfr/a.sock"));
        let long = PathBuf::from(format!("/Users/someone/Library/Application Support/@comma/station/run/runners{}", "/x".repeat(10)));
        let id = "claude-ember_c-27019641bb-9cdfc301a9";
        let sock = socket_path(&long, id);
        assert!(sock.as_os_str().len() <= SOCKET_PATH_MAX, "{}", sock.display());
        assert!(sock.starts_with(format!("/tmp/comma-runner-{}", unsafe { libc::geteuid() })));
        assert!(sock.to_string_lossy().ends_with(&format!("-{id}.sock")));
        assert_eq!(socket_path(&long, id), sock);
        assert_ne!(socket_path(&long.join("y"), id), sock);
    }

    #[test]
    fn a_signal_goes_to_the_agent_alone_unless_to_its_group() {
        assert_eq!(target(42, false, false), Ok(42));
        assert_eq!(target(42, true, false), Ok(-42));
        // Its group still: what it started may run on.
        assert_eq!(target(42, true, true), Ok(-42));
        assert_eq!(target(42, false, true), Err("signal: the agent has exited".into()));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn spawn_raises_child_oom_score_adj_on_linux() {
        let parent_adj: i32 = fs::read_to_string("/proc/self/oom_score_adj")
            .expect("read parent oom_score_adj")
            .trim()
            .parse()
            .expect("parse parent oom_score_adj");
        let (mut child, _agent) = spawn("/bin/cat", &["/proc/self/oom_score_adj".into()], None).expect("spawn cat");
        let mut out = String::new();
        child.stdout.take().unwrap().read_to_string(&mut out).expect("read child stdout");
        let status = child.wait().expect("wait child");
        assert!(status.success(), "child exited with {status}");
        let child_adj: i32 = out.trim().parse().expect("parse child oom_score_adj");
        if parent_adj <= 300 {
            assert_eq!(child_adj, 300);
        } else {
            assert_eq!(child_adj, parent_adj);
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn raise_oom_score_adj_writes_or_degrades_safely() {
        raise_oom_score_adj(c"/nonexistent/comma-runner-oom-score-adj", AGENT_OOM_SCORE_ADJ);

        let path = format!("/tmp/comma-runner-oom-test-{}", std::process::id());
        let cpath = std::ffi::CString::new(path.clone()).unwrap();
        let _ = fs::write(&path, b"0");
        raise_oom_score_adj(&cpath, AGENT_OOM_SCORE_ADJ);
        let got = fs::read_to_string(&path).expect("read temp oom file");
        let _ = fs::remove_file(&path);
        assert_eq!(got, "300");
    }
}
