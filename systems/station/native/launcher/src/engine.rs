//! Selection is per spawn. Keep each child's stamp until reap, including during handover.
use crate::{data, lifecycle::Options, log};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, UNIX_EPOCH};

#[derive(Default)]
pub struct Engines {
    probe: Option<(String, String)>,
    running: HashMap<u32, String>,
    crashes: Vec<(Instant, Value)>,
    latch: Option<String>,
    file: PathBuf,
}

fn strict() -> bool {
    std::env::var("COMMA_STATION_ENGINE_STRICT").is_ok_and(|s| matches!(s.trim().to_ascii_lowercase().as_str(), "1" | "true"))
}

fn requested(data: &Path) -> io::Result<bool> {
    let invalid = || io::Error::other("engine must be a string: node or pion");
    let raw = match std::env::var_os("COMMA_STATION_ENGINE").filter(|s| !s.is_empty()) {
        Some(s) => s.into_string().map_err(|_| invalid())?,
        None => {
            let path = data::var("CONFIG").map(PathBuf::from).unwrap_or_else(|| data.join("config.json"));
            let bytes = match std::fs::read(path) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
                r => r?,
            };
            let v: Value = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
            match v.as_object().ok_or_else(invalid)?.get("engine") {
                None => return Ok(false),
                Some(s) => s.as_str().ok_or_else(invalid)?.to_owned(),
            }
        }
    };
    match raw.trim().to_ascii_lowercase().as_str() {
        "node" => Ok(false),
        "pion" => Ok(true),
        _ => Err(invalid()),
    }
}

fn version(line: &str) -> Option<String> {
    let mut lines = line.lines();
    let fields = lines.next()?.split_ascii_whitespace().collect::<Vec<_>>();
    let ["comma-station-pion", version, roles, commands] = fields.as_slice() else { return None };
    let valid = |s: &str| s.split(',').all(|x| !x.is_empty() && x.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'));
    let roles = roles.strip_prefix("roles:")?;
    let commands = commands.strip_prefix("commands:")?;
    (lines.next().is_none() && valid(roles) && valid(commands) && commands.split(',').any(|x| x == "run")).then(|| version.to_string())
}

fn probe(path: &Path) -> io::Result<String> {
    let mut child = Command::new(path).arg("--version").stdin(Stdio::null()).stderr(Stdio::null()).stdout(Stdio::piped()).spawn()?;
    let mut output = child.stdout.take().unwrap().take(4097);
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let result = output.read_to_string(&mut line).ok().filter(|&n| n <= 4096).and_then(|_| version(&line));
        let _ = tx.send(result);
    });
    // At most one probe per spawn, up to 200 checks. Never block on inherited stdout.
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if let Some(status) = child.try_wait()? {
            if status.success() && let Ok(Some(v)) = rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                return Ok(v);
            }
            return Err(io::Error::other("invalid Pion --version or missing run capability"));
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::other("Pion --version timed out"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

impl Engines {
    fn select(&mut self, options: &Options) -> io::Result<Option<(PathBuf, String)>> {
        self.file = options.data.join("run/engine-circuit-breaker.json");
        if !requested(&options.data)? {
            self.latch = None;
            self.crashes.clear();
            self.running.clear();
            if let Err(e) = std::fs::remove_file(&self.file) && e.kind() != io::ErrorKind::NotFound {
                log::warn(&format!("cannot clear engine circuit breaker: {e}"));
            }
            return Ok(None);
        }
        let path = std::env::var_os("COMMA_STATION_PION").map(PathBuf::from)
            .unwrap_or_else(|| options.app.join(format!("station/comma-station-pion{}", std::env::consts::EXE_SUFFIX)));
        let meta = path.metadata()?;
        let stamp = format!("{}:{}:{}", path.display(), meta.modified()?.duration_since(UNIX_EPOCH).map_err(io::Error::other)?.as_nanos(), meta.len());
        if self.latch.is_none() && let Ok(bytes) = std::fs::read(&self.file) && let Ok(v) = serde_json::from_slice::<Value>(&bytes) {
            self.latch = v["pionStamp"].as_str().map(str::to_owned);
        }
        if self.latch.as_ref() == Some(&stamp) {
            return Err(io::Error::other("Pion circuit breaker open"));
        }
        if self.probe.as_ref().is_none_or(|(key, _)| key != &stamp) {
            self.crashes.clear();
            self.probe = Some((stamp.clone(), probe(&path)?));
        }
        Ok(Some((path, stamp)))
    }

    pub fn command(&mut self, options: &Options) -> io::Result<(Command, Option<String>)> {
        match self.select(options) {
            Ok(Some((path, stamp))) => return Ok((Command::new(path), Some(stamp))),
            Err(e) if strict() => return Err(e),
            Err(e) => log::warn(&format!("engine selection: {e}; falling back to Node")),
            Ok(None) => {}
        }
        let mut cmd = Command::new(crate::node(&options.app));
        cmd.arg(crate::main_js(&options.app));
        Ok((cmd, None))
    }

    pub fn started(&mut self, pid: u32, stamp: Option<String>) {
        if let Some(key) = stamp {
            self.running.insert(pid, key);
        }
    }

    pub fn is_pion(&self, pid: u32) -> bool {
        self.running.contains_key(&pid)
    }

    pub fn ended(&mut self, pid: u32, unexpected: bool, how: &str) -> bool {
        let Some(key) = self.running.remove(&pid) else { return false };
        let Some((_, version)) = self.probe.as_ref().filter(|(stamp, _)| *stamp == key && unexpected) else { return false };
        let now = Instant::now();
        let at = data::now_ms();
        self.crashes.retain(|(t, _)| now.duration_since(*t) <= Duration::from_secs(900));
        self.crashes.push((now, json!({"atMs":at,"pid":pid,"how":how})));
        if self.crashes.len() < 3 { return false; }
        let record = json!({"trippedAtMs":at,"pionStamp":key,"pionVersion":version,"fallbackEngine":"node",
            "reason":"three crashes within 900 seconds","crashes":self.crashes.drain(..).map(|(_,v)|v).collect::<Vec<_>>()});
        self.latch = Some(key);
        if let Err(e) = data::write_whole(&self.file, &record.to_string()) {
            log::warn(&format!("cannot persist engine circuit breaker: {e}"));
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_recent_abnormal_exits_of_this_binary_count() {
        let mut engines = Engines { probe: Some(("new".into(), "1".into())), ..Default::default() };
        engines.crashes.push((Instant::now() - Duration::from_secs(901), Value::Null));
        for (pid, key, abnormal) in [(1, "new", false), (2, "old", true), (3, "new", true)] {
            engines.started(pid, Some(key.into()));
            engines.ended(pid, abnormal, "test");
        }
        assert_eq!(engines.crashes.len(), 1);
        assert_eq!(engines.crashes[0].1["pid"], 3);
        assert!(engines.running.is_empty());
    }
}
