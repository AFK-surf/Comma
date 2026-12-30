#![cfg(windows)]

//! End-to-end Windows launcher test with a real `comma-station-pion.exe`.
//! Run with:
//!   E1_BIN=... COMMA_STATION_NODE=... cargo test --locked --test windows_pion -- --ignored

use std::ffi::c_void;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, AsRawSocket};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus, Stdio};

use serde_json::Value;

type Handle = *mut c_void;

const INVALID_HANDLE_VALUE: Handle = (-1isize) as Handle;
const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;
const WAIT_FAILED: u32 = 0xFFFF_FFFF;
const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x0000_0001;
const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x0000_0002;
const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x0000_0008;
const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x0000_0010;
const ERROR_PIPE_BUSY: i32 = 231;
const SOL_SOCKET: i32 = 0xFFFF;
const SO_RCVTIMEO: i32 = 0x1006;
const SOCKET_ERROR: i32 = -1;
const DIR_WAIT_MS: u32 = 15_000;
const PIPE_WAIT_MS: u32 = 5_000;
const TCP_RECV_MS: u32 = 5_000;

#[link(name = "kernel32")]
unsafe extern "system" {
    fn FindFirstChangeNotificationW(path_name: *const u16, watch_subtree: i32, notify_filter: u32) -> Handle;
    fn FindNextChangeNotification(change_handle: Handle) -> i32;
    fn FindCloseChangeNotification(change_handle: Handle) -> i32;
    fn WaitForMultipleObjects(count: u32, handles: *const Handle, wait_all: i32, milliseconds: u32) -> u32;
    fn WaitNamedPipeW(named_pipe_name: *const u16, wait_ms: u32) -> i32;
    fn GetLastError() -> u32;
}

#[link(name = "ws2_32")]
unsafe extern "system" {
    fn setsockopt(s: usize, level: i32, optname: i32, optval: *const u8, optlen: i32) -> i32;
    fn WSAGetLastError() -> i32;
}

fn wide_str(s: &str) -> Vec<u16> {
    std::ffi::OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
}

fn wide_path(p: &Path) -> Vec<u16> {
    p.as_os_str().encode_wide().chain(std::iter::once(0)).collect()
}

fn set_recv_limit(stream: &TcpStream, ms: u32) -> Result<(), i32> {
    let rc = unsafe {
        setsockopt(
            stream.as_raw_socket() as usize,
            SOL_SOCKET,
            SO_RCVTIMEO,
            (&ms as *const u32).cast::<u8>(),
            std::mem::size_of::<u32>() as i32,
        )
    };
    if rc == SOCKET_ERROR { Err(unsafe { WSAGetLastError() }) } else { Ok(()) }
}

enum WaitOutcome {
    Changed,
    Exited,
    TimedOut,
}

struct ChangeWatch(Handle);

impl ChangeWatch {
    fn new(dir: &Path) -> Self {
        let wide = wide_path(dir);
        let filter = FILE_NOTIFY_CHANGE_FILE_NAME
            | FILE_NOTIFY_CHANGE_DIR_NAME
            | FILE_NOTIFY_CHANGE_SIZE
            | FILE_NOTIFY_CHANGE_LAST_WRITE;
        let h = unsafe { FindFirstChangeNotificationW(wide.as_ptr(), 1, filter) };
        assert!(
            h != INVALID_HANDLE_VALUE && !h.is_null(),
            "FindFirstChangeNotificationW failed for {}: os error {}",
            dir.display(),
            unsafe { GetLastError() }
        );
        Self(h)
    }

    fn arm(&self) {
        let ok = unsafe { FindNextChangeNotification(self.0) };
        assert!(ok != 0, "FindNextChangeNotification failed: os error {}", unsafe { GetLastError() });
    }

    fn wait(&self, child: &mut Child, wait_ms: u32) -> WaitOutcome {
        let handles = [self.0, child.as_raw_handle()];
        let rc = unsafe { WaitForMultipleObjects(handles.len() as u32, handles.as_ptr(), 0, wait_ms) };
        assert!(rc != WAIT_FAILED, "WaitForMultipleObjects failed: os error {}", unsafe { GetLastError() });
        match rc {
            WAIT_OBJECT_0 => WaitOutcome::Changed,
            x if x == WAIT_OBJECT_0 + 1 => WaitOutcome::Exited,
            WAIT_TIMEOUT => WaitOutcome::TimedOut,
            _ => panic!("WaitForMultipleObjects returned unexpected status {rc}"),
        }
    }
}

impl Drop for ChangeWatch {
    fn drop(&mut self) {
        unsafe {
            let _ = FindCloseChangeNotification(self.0);
        }
    }
}

const BUILT: &str = env!("CARGO_BIN_EXE_comma-station");
const BREAKER: &str = "engine-circuit-breaker.json";
const QUICK: &str = "backoff=20,backoff_max=100,stop=3000";

const WIN_FAKE_NODE_JS: &str = r#""use strict";
const fs = require("fs");
const net = require("net");
const path = require("path");
const args = process.argv.slice(2);
const flag = (name) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};
const data = flag("--data");
const pipeName = flag("--launcher-pipe");
const log = (what) => fs.appendFileSync(path.join(data, "fake.log"), `${Date.now()} ${process.pid} ${what}\n`);
if (args[0] !== "run" || !pipeName) process.exit(2);
log(`start ${args.join(" ")}`);
const servers = ["mcp", "admin"].map((name) =>
  net.createServer((socket) => socket.end(`${process.pid} ${name}\n`))
);
const listen = (s) => new Promise((resolve) => s.listen(0, "127.0.0.1", resolve));
const pipe = net.createConnection(pipeName);
const say = (m) => pipe.write(JSON.stringify(m) + "\n");
let pending = "";
pipe.on("data", (chunk) => {
  pending += chunk;
  for (let at; (at = pending.indexOf("\n")) >= 0; ) {
    const msg = JSON.parse(pending.slice(0, at));
    pending = pending.slice(at + 1);
    log(`got ${msg.op}`);
    if (msg.op === "stop" || msg.op === "handover") {
      let left = servers.length;
      for (const s of servers) s.close(() => { if (--left === 0) process.exit(0); });
    } else if (msg.op === "drain") {
      say({ drained: "idle" });
    }
  }
});
pipe.on("close", () => process.exit(0));
Promise.all(servers.map(listen)).then(() => {
  const start = () => {
    say({ ready: true, version: "node" });
    say({ serving: "admin", port: servers[1].address().port });
    say({ serving: "mcp", port: servers[0].address().port });
    log(`ports ${servers[0].address().port} ${servers[1].address().port}`);
  };
  if (pipe.connecting) pipe.once("connect", start);
  else start();
});
"#;

fn node() -> String {
    std::env::var("COMMA_STATION_NODE").unwrap_or_else(|_| "node".to_string())
}

struct WinStation {
    dir: PathBuf,
    data: PathBuf,
    app: PathBuf,
    launcher: Option<Child>,
}

impl WinStation {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("launcher-win-pion-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let (data, app) = (dir.join("data"), dir.join("app"));
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&data).unwrap();
        std::fs::write(app.join("station/main.js"), WIN_FAKE_NODE_JS).unwrap();
        let bin = Path::new(&std::env::var_os("E1_BIN").expect("set E1_BIN to comma-station-pion.exe")).to_path_buf();
        std::fs::copy(bin, app.join("station/comma-station-pion.exe")).unwrap();
        std::fs::write(data.join("config.json"), r#"{"http":{"port":0},"engine":"pion"}"#).unwrap();
        Self { dir, data, app, launcher: None }
    }

    fn start(&mut self) {
        self.start_with_env(&[]);
    }

    fn start_with_env(&mut self, env: &[(&str, &str)]) {
        let log_file = std::fs::OpenOptions::new().create(true).append(true).open(self.dir.join("launcher.log")).unwrap();
        let child = Command::new(BUILT)
            .env("HOME", &self.dir)
            .env("USERPROFILE", &self.dir)
            .env("COMMA_STATION_NODE", node())
            .env("COMMA_STATION_LAUNCHER_TIMES", QUICK)
            .env_remove("COMMA_STATION_DATA")
            .env_remove("EMBER_DATA")
            .env_remove("COMMA_STATION_CONFIG")
            .env_remove("EMBER_CONFIG")
            .env_remove("COMMA_STATION_ENGINE")
            .env_remove("COMMA_DESKTOP_CHANNEL")
            .env_remove("COMMA_STATION_PION")
            .env_remove("COMMA_STATION_ENGINE_STRICT")
            .envs(env.iter().copied())
            .args(["run", "--app", self.app.to_str().unwrap(), "--data", self.data.to_str().unwrap(), "--port", "0"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(log_file)
            .spawn()
            .unwrap();
        self.launcher = Some(child);
    }

    fn pid(&self) -> u32 {
        self.launcher.as_ref().unwrap().id()
    }

    fn file(&self, name: &str) -> Option<String> {
        std::fs::read_to_string(self.data.join("run").join(name)).ok()
    }

    fn launcher_log(&self) -> String {
        std::fs::read_to_string(self.dir.join("launcher.log")).unwrap_or_default()
    }

    fn admin_port(&self) -> u16 {
        let v: Value = serde_json::from_str(&self.file("ports.json").unwrap()).unwrap();
        v["admin"].as_u64().unwrap() as u16
    }

    fn until<T>(&mut self, what: &str, mut f: impl FnMut(&mut Self) -> Option<T>) -> T {
        let watch = ChangeWatch::new(&self.dir);
        loop {
            if let Some(v) = f(self) {
                return v;
            }
            if let Some(status) = self.launcher.as_mut().unwrap().try_wait().unwrap() {
                panic!(
                    "launcher exited with {status} while waiting for {what}\nlauncher.log:\n{}\nfake.log:\n{}",
                    self.launcher_log(),
                    std::fs::read_to_string(self.data.join("fake.log")).unwrap_or_default()
                );
            }
            let outcome = {
                let child = self.launcher.as_mut().unwrap();
                watch.wait(child, DIR_WAIT_MS)
            };
            match outcome {
                WaitOutcome::Changed => watch.arm(),
                WaitOutcome::Exited => {
                    if let Some(v) = f(self) {
                        return v;
                    }
                    let status = self.launcher.as_mut().unwrap().wait().unwrap();
                    panic!(
                        "launcher exited with {status} while waiting for {what}\nlauncher.log:\n{}\nfake.log:\n{}",
                        self.launcher_log(),
                        std::fs::read_to_string(self.data.join("fake.log")).unwrap_or_default()
                    );
                }
                WaitOutcome::TimedOut => {
                    panic!(
                        "timed out after {DIR_WAIT_MS}ms waiting for {what}\nlauncher.log:\n{}\nfake.log:\n{}",
                        self.launcher_log(),
                        std::fs::read_to_string(self.data.join("fake.log")).unwrap_or_default()
                    );
                }
            }
        }
    }

    fn up(&mut self) -> Value {
        self.until("station.json", |s| {
            let text = s.file("station.json")?;
            serde_json::from_str(&text).ok()
        })
    }

    fn ask_launcher(&mut self, op: &str) {
        let pipe_name = format!(r"\\.\pipe\comma-station-launcher-{}", self.pid());
        let pipe_w = wide_str(&pipe_name);
        loop {
            match std::fs::OpenOptions::new().read(true).write(true).open(&pipe_name) {
                Ok(mut f) => {
                    writeln!(f, "{{\"op\":\"{op}\"}}").unwrap();
                    f.flush().unwrap();
                    return;
                }
                Err(e) => {
                    if let Some(status) = self.launcher.as_mut().unwrap().try_wait().unwrap() {
                        panic!("launcher exited with {status} before opening pipe {pipe_name}: {e}\n{}", self.launcher_log());
                    }
                    match e.raw_os_error() {
                        Some(ERROR_PIPE_BUSY) => {
                            let ok = unsafe { WaitNamedPipeW(pipe_w.as_ptr(), PIPE_WAIT_MS) };
                            if ok == 0 {
                                let err = unsafe { GetLastError() };
                                panic!(
                                    "WaitNamedPipeW failed after {PIPE_WAIT_MS}ms for {pipe_name}: os error {err}\n{}",
                                    self.launcher_log()
                                );
                            }
                        }
                        _ => panic!("cannot open launcher pipe {pipe_name}: {e}\n{}", self.launcher_log()),
                    }
                }
            }
        }
    }

    fn stop(&mut self) -> ExitStatus {
        self.ask_launcher("stop");
        self.launcher.as_mut().unwrap().wait().unwrap()
    }

    fn stop_graceful(&mut self, child_pid: u32, forbid_any_kill: bool) {
        let status = self.stop();
        let log = self.launcher_log();
        assert!(status.success(), "expected exit 0, got {status}\n{log}");
        assert!(!log.contains("did not stop within"), "launcher timed out waiting for stop:\n{log}");
        if forbid_any_kill {
            assert!(!log.contains("killed"), "launcher force-killed child:\n{log}");
        }
        assert!(
            log.contains(&format!("Node {child_pid} exited with 0")),
            "expected clean exit 0 for child pid {child_pid}:\n{log}"
        );
    }

    fn http(&self, method: &str, target: &str, headers: &str) -> String {
        let port = self.admin_port();
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        set_recv_limit(&stream, TCP_RECV_MS)
            .unwrap_or_else(|err| panic!("setsockopt(SO_RCVTIMEO) failed for {method} {target}: wsa error {err}"));
        write!(stream, "{method} {target} HTTP/1.1\r\n{headers}\r\n\r\n").unwrap();
        let mut resp = String::new();
        stream.read_to_string(&mut resp).unwrap_or_else(|err| {
            panic!("failed reading response for {method} {target}: {err}\nlauncher.log:\n{}", self.launcher_log())
        });
        resp
    }

    fn started_node_pids(&self) -> Vec<u32> {
        std::fs::read_to_string(self.data.join("fake.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| {
                let mut parts = l.splitn(3, ' ');
                let _ms = parts.next()?;
                let pid: u32 = parts.next()?.parse().ok()?;
                let what = parts.next()?;
                what.starts_with("start").then_some(pid)
            })
            .collect()
    }
}

impl Drop for WinStation {
    fn drop(&mut self) {
        if std::thread::panicking() {
            eprintln!("--- launcher.log\n{}", self.launcher_log());
            eprintln!("--- fake.log\n{}", std::fs::read_to_string(self.data.join("fake.log")).unwrap_or_default());
        }
        if let Some(child) = &mut self.launcher
            && child.try_wait().ok().flatten().is_none()
        {
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn split_http(resp: &str) -> (&str, &str) {
    resp.split_once("\r\n\r\n").expect("HTTP response separator")
}

#[test]
#[ignore = "requires E1_BIN"]
fn windows_staging_defaults_to_pion_with_a_node_override() {
    for engine in ["pion", "node"] {
        let mut station = WinStation::new(&format!("staging-{engine}"));
        std::fs::write(station.data.join("config.json"), r#"{"http":{"port":0}}"#).unwrap();
        let mut env = vec![("COMMA_DESKTOP_CHANNEL", "staging")];
        if engine == "node" {
            env.push(("COMMA_STATION_ENGINE", "node"));
        }
        station.start_with_env(&env);
        assert_eq!(station.up()["engine"], engine);
        assert_eq!(station.started_node_pids().len(), usize::from(engine == "node"));
        assert!(station.stop().success(), "{}", station.launcher_log());
    }
}

#[test]
#[ignore = "requires E1_BIN"]
fn windows_pion_routes_drain_and_crash_fallback() {
    let mut station = WinStation::new("e2e");
    let agent_dir = station.data.join("agent");
    std::fs::create_dir_all(agent_dir.join("skills/win-proj")).unwrap();
    let expected_memory = "# Windows Memory\nline 2 \"quoted\" 你好\n";
    std::fs::write(agent_dir.join("MEMORY.md"), expected_memory).unwrap();
    std::fs::write(agent_dir.join("skills/win-proj/SKILL.md"), "---\ndescription: 项目记忆：Windows\n---\nok").unwrap();

    station.start();
    assert_eq!(station.up()["version"], "0.1.0");
    let port = station.admin_port();

    // 1. Health + Host/Origin guards
    assert!(station.http("GET", "/healthz", &format!("Host: 127.0.0.1:{port}")).starts_with("HTTP/1.1 200"));
    assert!(station.http("GET", "/healthz", "Host: localhost").starts_with("HTTP/1.1 200"));
    for bad in [
        "Host: outside.invalid",
        "Host: localhost\r\nOrigin: http://outside.invalid",
        "Host: localhost\r\nHost: localhost",
    ] {
        assert!(station.http("GET", "/healthz", bad).starts_with("HTTP/1.1 403"), "{bad}");
    }

    // 2. Real business routes: /host, /memory, /footprint, 404
    let host_resp = station.http("GET", "/host", &format!("Host: 127.0.0.1:{port}"));
    let (host_head, host_body) = split_http(&host_resp);
    assert!(host_head.starts_with("HTTP/1.1 200"), "{host_head}");
    assert!(host_head.to_ascii_lowercase().contains("comma-station-idempotent: 1"), "{host_head}");
    assert!(host_head.to_ascii_lowercase().contains("stillfail-idempotent: 1"), "{host_head}");
    let host: Value = serde_json::from_str(host_body).unwrap();
    assert!(!host["hostname"].as_str().unwrap().is_empty(), "{host}");
    assert!(host["os"].as_str().unwrap().starts_with("Windows"), "{host}");
    assert_eq!(host["arch"], "x64", "{host}");
    assert!(host["cpus"].as_u64().unwrap() >= 1, "{host}");
    assert!(host["memory"]["totalBytes"].as_u64().unwrap() > 0, "{host}");
    assert!(host["disk"]["totalBytes"].as_u64().unwrap() > 0, "{host}");
    assert!(host["checkedAt"].as_u64().unwrap() > 1_700_000_000_000, "{host}");

    let mem_resp = station.http("GET", "/memory", "Host: localhost");
    let (mem_head, mem_body) = split_http(&mem_resp);
    assert!(mem_head.starts_with("HTTP/1.1 200"), "{mem_head}");
    let mem: Value = serde_json::from_str(mem_body).unwrap();
    assert_eq!(mem["global"]["text"], expected_memory);
    assert_eq!(mem["skills"][0]["name"], "win-proj");
    assert_eq!(mem["skills"][0]["project"], true);

    let fp_resp = station.http("GET", "/footprint", "Host: localhost");
    let (fp_head, fp_body) = split_http(&fp_resp);
    assert!(fp_head.starts_with("HTTP/1.1 200 OK"), "{fp_head}");
    let fp: Value = serde_json::from_str(fp_body).unwrap();
    assert_eq!(fp, serde_json::json!({
        "checkedAt": null, "tookMs": null, "scanning": false, "manage": false,
        "disk": { "totalBytes": 0, "freeBytes": 0 },
        "parts": [], "elsewhere": [], "chats": [],
        "unseen": { "count": 0, "bytes": 0 },
        "memory": { "totalBytes": 0, "usedBytes": 0, "stationBytes": 0 },
        "processes": []
    }));

    let miss_resp = station.http("GET", "/nope", "Host: localhost");
    let (miss_head, miss_body) = split_http(&miss_resp);
    assert!(miss_head.starts_with("HTTP/1.1 404"), "{miss_head}");
    assert_eq!(serde_json::from_str::<Value>(miss_body).unwrap()["error"], "no route GET /nope");

    // 3. Graceful drain & stop (exit 0, no timeout/kill, clean child exit, no breaker)
    let pion_pid = station.until("Pion took over", |s| {
        s.launcher_log()
            .lines()
            .filter_map(|l| l.split(" has taken over").next()?.split_whitespace().last()?.parse::<u32>().ok().filter(|_| l.ends_with(" has taken over")))
            .next()
    });
    station.ask_launcher("drain");
    station.until("drained", |s| s.file("drained").filter(|d| d == "idle\n"));
    station.stop_graceful(pion_pid, true);
    assert!(station.file(BREAKER).is_none(), "no breaker after graceful stop");

    // 4. Crash breaker: kill exact comma-station-pion.exe PID 3 times -> fallback to Node
    let mut crash_station = WinStation::new("breaker");
    crash_station.start();
    assert_eq!(crash_station.up()["version"], "0.1.0");
    for i in 0..3 {
        let pid = crash_station.until("Pion took over", |s| {
            s.launcher_log()
                .lines()
                .filter_map(|l| l.split(" has taken over").next()?.split_whitespace().last()?.parse::<u32>().ok().filter(|_| l.ends_with(" has taken over")))
                .nth(i)
        });
        assert!(crash_station.http("GET", "/healthz", "Host: localhost").starts_with("HTTP/1.1 200"));
        assert!(pid > 0);
        let kill = Command::new("taskkill").args(["/F", "/PID", &pid.to_string()]).status().unwrap();
        assert!(kill.success(), "taskkill failed for pid {pid}");
    }
    let breaker: Value = crash_station.until("engine-circuit-breaker.json", |s| {
        serde_json::from_str(&s.file(BREAKER)?).ok()
    });
    assert_eq!(breaker["fallbackEngine"], "node");
    assert_eq!(breaker["crashes"].as_array().unwrap().len(), 3);
    let pids = crash_station.until("Node took over", |s| {
        let pids = s.started_node_pids();
        if pids.is_empty() {
            return None;
        }
        let fake_log = std::fs::read_to_string(s.data.join("fake.log")).unwrap_or_default();
        if !fake_log.contains("ports ") {
            return None;
        }
        let ports: Value = serde_json::from_str(&s.file("ports.json")?).ok()?;
        if ports["admin"].as_u64().unwrap_or(0) == 0 {
            return None;
        }
        let log = s.launcher_log();
        pids.iter().any(|p| log.contains(&format!("Node {p} has taken over"))).then_some(pids)
    });
    let admin_port = crash_station.admin_port();
    let fake_before = std::fs::read_to_string(crash_station.data.join("fake.log")).unwrap_or_default();
    let mut stream = TcpStream::connect(("127.0.0.1", admin_port)).unwrap_or_else(|err| {
        panic!("failed connecting to fallback Node admin port {admin_port}: {err}\nlauncher.log:\n{}\nfake.log:\n{fake_before}", crash_station.launcher_log())
    });
    set_recv_limit(&stream, TCP_RECV_MS).unwrap_or_else(|err| {
        panic!("setsockopt(SO_RCVTIMEO) failed for fallback Node admin port {admin_port}: wsa error {err}\nlauncher.log:\n{}\nfake.log:\n{fake_before}", crash_station.launcher_log())
    });
    let mut out = String::new();
    stream.read_to_string(&mut out).unwrap_or_else(|err| {
        panic!("failed reading from fallback Node admin port {admin_port}: {err}\nlauncher.log:\n{}\nfake.log:\n{fake_before}", crash_station.launcher_log())
    });
    drop(stream);
    let node_pid: u32 = out.split_whitespace().next().and_then(|s| s.parse().ok()).unwrap_or_else(|| {
        panic!("unexpected fallback Node response {out:?}\nlauncher.log:\n{}\nfake.log:\n{fake_before}", crash_station.launcher_log())
    });
    assert!(
        pids.contains(&node_pid),
        "fallback Node response pid {node_pid} not in started pids {pids:?}\nlauncher.log:\n{}\nfake.log:\n{fake_before}",
        crash_station.launcher_log()
    );
    crash_station.stop_graceful(node_pid, false);
    let fake_log = std::fs::read_to_string(crash_station.data.join("fake.log")).unwrap_or_default();
    assert!(
        fake_log.lines().any(|l| l.ends_with(&format!(" {node_pid} got stop"))),
        "fallback Node pid {node_pid} did not record stop command:\n{fake_log}"
    );
}

impl WinStation {
    /// A release that has the Pion station and no Node: no station/main.js, and no engine asked for.
    fn without_node(name: &str) -> Self {
        let station = Self::new(name);
        std::fs::remove_file(station.app.join("station/main.js")).unwrap();
        std::fs::write(station.data.join("config.json"), r#"{"http":{"port":0}}"#).unwrap();
        station
    }
}

/// The pid of the `nth` station that has taken over, as the launcher logged it.
fn taken_over(station: &WinStation, nth: usize) -> Option<u32> {
    station.launcher_log().lines().filter_map(|l| l.strip_suffix(" has taken over")?.split_whitespace().last()?.parse().ok()).nth(nth)
}

#[test]
#[ignore = "requires E1_BIN"]
fn windows_pion_alone_in_the_release_serves_and_is_started_again() {
    let mut station = WinStation::without_node("alone");
    station.start();
    assert_eq!(station.up()["version"], "0.1.0");
    // Killed three times within the breaker's window: with no Node to switch to, Pion serves again each time.
    for crash in 0..4 {
        let pid = station.until("Pion took over", |s| taken_over(s, crash));
        assert!(station.http("GET", "/healthz", "Host: localhost").starts_with("HTTP/1.1 200"));
        if crash < 3 {
            let kill = Command::new("taskkill").args(["/F", "/PID", &pid.to_string()]).status().unwrap();
            assert!(kill.success(), "taskkill failed for pid {pid}");
        }
    }
    assert!(station.file(BREAKER).is_none(), "no breaker: there is no Node to switch to");
    let status = station.stop();
    assert!(status.success(), "expected exit 0, got {status}\n{}", station.launcher_log());
}

#[test]
#[ignore = "requires E1_BIN"]
fn windows_pion_alone_in_the_release_routes_cli_commands() {
    let station = WinStation::without_node("commands");
    // The launcher where a release has it: without --app, the release is found above it.
    let installed = station.app.join("mesh/target/release/comma-station.exe");
    std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
    std::fs::copy(BUILT, &installed).unwrap();
    // Missing Node path: any accidental Node dispatch fails loudly with exit 1.
    let missing_node = station.dir.join("missing-node.exe");
    let run_cli = |launcher: &Path, app: Option<&PathBuf>, extra: &[&str]| {
        let mut command = Command::new(launcher);
        command
            .env("HOME", &station.dir)
            .env("USERPROFILE", &station.dir)
            .env("COMMA_STATION_NODE", &missing_node)
            .env_remove("COMMA_STATION_DATA")
            .env_remove("EMBER_DATA")
            .env_remove("COMMA_STATION_CONFIG")
            .env_remove("EMBER_CONFIG")
            .env_remove("COMMA_STATION_ENGINE")
            .env_remove("COMMA_DESKTOP_CHANNEL")
            .env_remove("COMMA_STATION_PION")
            .env_remove("COMMA_STATION_ENGINE_STRICT")
            .args(extra)
            .arg("--data")
            .arg(&station.data);
        if let Some(app) = app {
            command.arg("--app").arg(app);
        }
        command.stdin(Stdio::null()).output().unwrap()
    };

    // 1. Real comma-station-pion.exe advertises all 6 commands and executes read-only CLI commands directly.
    for (launcher, app) in [(Path::new(BUILT), Some(&station.app)), (installed.as_path(), None)] {
        let out = run_cli(launcher, app, &["status", "--json"]);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "status failed: stdout={stdout} stderr={stderr}");
        let status: Value = serde_json::from_str(&stdout).unwrap_or_else(|e| panic!("invalid status json: {e}\n{stdout}"));
        assert_eq!(status["running"], false, "{status}");
        assert_eq!(status["enrolled"], false, "{status}");
        assert_eq!(status["channel"], "stable", "{status}");

        let out = run_cli(launcher, app, &["id"]);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "id failed: stdout={stdout} stderr={stderr}");
        assert!(!stdout.trim().is_empty(), "id stdout must be non-empty");

        let out = run_cli(launcher, app, &["channel"]);
        let stdout = String::from_utf8_lossy(&out.stdout);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert_eq!(out.status.code(), Some(0), "channel failed: stdout={stdout} stderr={stderr}");
        assert_eq!(stdout.trim(), "stable", "unexpected channel output: {stdout:?}");

        // `enroll` without required arguments reaches Pion's CLI handler (usage error, not launcher's `not available`).
        let out = run_cli(launcher, app, &["enroll"]);
        let stderr = String::from_utf8_lossy(&out.stderr);
        assert!(!out.status.success(), "enroll with no args should fail");
        assert!(
            !stderr.starts_with("comma-station enroll: not available"),
            "enroll should reach Pion instead of launcher fallback rejection: {stderr}"
        );
    }

    // 2. When the Pion binary in a pion-only release is unusable (probe fails), all 6 commands exit 2 with
    // `comma-station <cmd>: not available` and never look for Node.
    std::fs::write(station.app.join("station/comma-station-pion.exe"), b"not-a-valid-pe-binary").unwrap();
    for name in ["enroll", "status", "id", "channel", "comma-client", "computer-use"] {
        for (launcher, app) in [(Path::new(BUILT), Some(&station.app)), (installed.as_path(), None)] {
            let out = run_cli(launcher, app, &[name]);
            let said = String::from_utf8_lossy(&out.stderr);
            assert_eq!(out.status.code(), Some(2), "{name}: {said}");
            assert!(out.stdout.is_empty(), "{name}");
            assert!(said.starts_with(&format!("comma-station {name}: not available")) && said.contains("Pion"), "{said}");
        }
    }
}

#[test]
#[ignore = "requires E1_BIN"]
fn windows_pion_only_saves_last_known_good_falls_back_and_respects_strict() {
    let mut station = WinStation::without_node("lkg");
    station.start_with_env(&[("COMMA_STATION_LAUNCHER_TIMES", "backoff=20,backoff_max=100,stable=50,stop=3000")]);
    assert_eq!(station.up()["engine"], "pion");

    // 1. After stable window, Windows LKG snapshot exists at run/pion-last-good/station/comma-station-pion.exe.
    let meta: Value = station.until("pion-last-good/meta.json", |s| {
        serde_json::from_str(&s.file("pion-last-good/meta.json")?).ok()
    });
    assert_eq!(meta["version"], "0.1.0");
    let kept_exe = station.data.join("run/pion-last-good/station/comma-station-pion.exe");
    assert!(kept_exe.is_file(), "expected Windows LKG binary at {}", kept_exe.display());
    assert!(station.stop().success(), "{}", station.launcher_log());

    // 2. Corrupt the release binary -> strict=1 refuses silent fallback to pion-prev and exits 1.
    std::fs::write(station.app.join("station/comma-station-pion.exe"), b"corrupt-release-pe").unwrap();
    station.start_with_env(&[
        ("COMMA_STATION_LAUNCHER_TIMES", "backoff=20,backoff_max=40,stop=3000"),
        ("COMMA_STATION_ENGINE_STRICT", "1"),
    ]);
    let strict_status = station.launcher.as_mut().unwrap().wait().unwrap();
    assert_eq!(strict_status.code(), Some(1), "strict=1 must not silently fall back to pion-prev");
    assert!(station.file(BREAKER).is_none());

    // 3. Without strict, launcher falls back to run/pion-last-good/station/comma-station-pion.exe without persisting BREAKER.
    station.start_with_env(&[("COMMA_STATION_LAUNCHER_TIMES", "backoff=20,backoff_max=100,stable=50,stop=3000")]);
    let fallback_up = station.until("pion-prev serving", |s| {
        let v: Value = serde_json::from_str(&s.file("station.json")?).ok()?;
        (v["engine"] == "pion" && v["pid"] == s.pid()).then_some(v)
    });
    assert_eq!(fallback_up["version"], "0.1.0");
    assert!(station.http("GET", "/healthz", "Host: localhost").starts_with("HTTP/1.1 200"));
    assert!(station.file(BREAKER).is_none(), "transient probe failure must not persist circuit breaker");
    assert!(station.stop().success(), "{}", station.launcher_log());
}
