//! Selection is per spawn. Keep each child's stamp until reap, including during handover.
//!
//! A release with the Pion station and without the Node one (no station/main.js) has one engine. Pion is started there
//! whatever engine is asked for, and nothing falls back to Node: not a Pion that does not start, not the breaker. A
//! launcher that found its release so keeps to it until Node's script is there, also while the Pion station is away.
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
    /// Pion was the release's only engine at the last selection (`alone`).
    only: bool,
}

/// Where the Pion station is in the release (`--app`).
pub fn pion_in(app: &Path) -> PathBuf {
    app.join(format!("station/comma-station-pion{}", std::env::consts::EXE_SUFFIX))
}

/// Whether the release has the Pion station and not the Node one: Pion is then its only engine, and nothing in it is
/// Node's to run.
pub fn pion_only(app: &Path) -> bool {
    !crate::main_js(app).is_file() && pion_in(app).is_file()
}

/// The Pion station to run: $COMMA_STATION_PION (tests, development), else the release's.
fn pion(app: &Path) -> PathBuf {
    std::env::var_os("COMMA_STATION_PION").filter(|v| !v.is_empty()).map(PathBuf::from).unwrap_or_else(|| pion_in(app))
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

fn parse_version(line: &str) -> Option<(String, Vec<String>)> {
    let mut lines = line.lines();
    let fields = lines.next()?.split_ascii_whitespace().collect::<Vec<_>>();
    let ["comma-station-pion", version, roles, commands] = fields.as_slice() else { return None };
    let valid = |s: &str| s.split(',').all(|x| !x.is_empty() && x.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'));
    let roles = roles.strip_prefix("roles:")?;
    let commands = commands.strip_prefix("commands:")?;
    (lines.next().is_none() && valid(roles) && valid(commands))
        .then(|| (version.to_string(), commands.split(',').map(str::to_owned).collect()))
}

#[cfg_attr(not(test), allow(dead_code))]
fn version(line: &str) -> Option<String> {
    let (version, commands) = parse_version(line)?;
    commands.iter().any(|x| x == "run").then_some(version)
}

fn probe_version(path: &Path) -> io::Result<(String, Vec<String>)> {
    let mut child = Command::new(path).arg("--version").stdin(Stdio::null()).stderr(Stdio::null()).stdout(Stdio::piped()).spawn()?;
    let mut output = child.stdout.take().unwrap().take(4097);
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let result = output.read_to_string(&mut line).ok().filter(|&n| n <= 4096).and_then(|_| parse_version(&line));
        let _ = tx.send(result);
    });
    // At most one probe per spawn, up to 200 checks. Never block on inherited stdout.
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if let Some(status) = child.try_wait()? {
            if status.success() && let Ok(Some(parsed)) = rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                return Ok(parsed);
            }
            return Err(io::Error::other("invalid Pion --version"));
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::other("Pion --version timed out"));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn probe(path: &Path) -> io::Result<String> {
    let (version, commands) = probe_version(path).map_err(|e| {
        if e.to_string() == "invalid Pion --version" {
            io::Error::other("invalid Pion --version or missing run capability")
        } else {
            e
        }
    })?;
    if commands.iter().any(|x| x == "run") {
        Ok(version)
    } else {
        Err(io::Error::other("invalid Pion --version or missing run capability"))
    }
}

fn probe_command(path: &Path, command: &str) -> io::Result<String> {
    let (version, commands) = probe_version(path)?;
    if commands.iter().any(|x| x == command) {
        Ok(version)
    } else {
        Err(io::Error::other(format!("Pion does not support `{command}`")))
    }
}

/// Which runtime executes a non-`run` CLI command (`enroll`, `status`, `id`, `channel`, `comma-client`,
/// `computer-use`).
#[derive(Debug, PartialEq, Eq)]
pub enum CliTarget {
    Node,
    Pion(PathBuf),
}

/// Selects Node or Pion for a non-`run` CLI command.
///
/// When Node is present and Pion is not requested, returns `CliTarget::Node` immediately without spawning
/// `comma-station-pion --version`.
pub fn cli_target(app: &Path, data: &Path, command: &str) -> Result<CliTarget, String> {
    if pion_only(app) {
        let path = pion(app);
        return match probe_command(&path, command) {
            Ok(_) => Ok(CliTarget::Pion(path)),
            Err(_) => Err(format!(
                "comma-station {command}: not available: this release has only the Pion station (no {}), which has no `{command}` command yet",
                crate::MAIN_IN_APP
            )),
        };
    }
    match requested(data) {
        Ok(false) => return Ok(CliTarget::Node),
        Err(e) => {
            if strict() {
                return Err(format!("comma-station {command}: {e}"));
            }
            log::warn(&format!("engine selection: {e}; falling back to Node"));
            return Ok(CliTarget::Node);
        }
        Ok(true) => {}
    }
    let path = pion(app);
    match probe_command(&path, command) {
        Ok(_) => Ok(CliTarget::Pion(path)),
        Err(e) => {
            if strict() {
                Err(format!("comma-station {command}: {e}"))
            } else {
                log::warn(&format!("engine selection: {e}; falling back to Node"));
                Ok(CliTarget::Node)
            }
        }
    }
}

impl Engines {
    /// Whether Pion is the release's only engine now: the release is so (`pion_only`), or it was at the last selection
    /// and Node's script has not come since. A Pion station that is away while the launcher runs (an update that moves
    /// it, a link to a file that is gone) does not make a Node to start: the release still has none.
    fn alone(&self, app: &Path) -> bool {
        pion_only(app) || (self.only && !crate::main_js(app).is_file())
    }

    /// What the launcher starts for the release, for what is said when it does not start.
    pub fn program(&self, app: &Path) -> PathBuf {
        if self.alone(app) { pion(app) } else { crate::node(app) }
    }

    fn select(&mut self, options: &Options) -> io::Result<Option<(PathBuf, String)>> {
        self.file = options.data.join("run/engine-circuit-breaker.json");
        let only = self.alone(&options.app);
        if only && !self.only {
            log::info("this release has no Node station (no station/main.js): Pion is its only engine, whatever engine is asked for");
        }
        self.only = only;
        if only {
            // The breaker is the switch to Node. With no Node it holds nothing back, and a record of it (from when
            // this release had Node) goes: before Pion is looked at, which may not be there.
            self.latch = None;
            if let Err(e) = std::fs::remove_file(&self.file) && e.kind() != io::ErrorKind::NotFound {
                log::warn(&format!("cannot clear engine circuit breaker: {e}"));
            }
        } else if !requested(&options.data)? {
            self.latch = None;
            self.crashes.clear();
            self.running.clear();
            if let Err(e) = std::fs::remove_file(&self.file) && e.kind() != io::ErrorKind::NotFound {
                log::warn(&format!("cannot clear engine circuit breaker: {e}"));
            }
            return Ok(None);
        }
        let path = pion(&options.app);
        let meta = path.metadata()?;
        let stamp = format!("{}:{}:{}", path.display(), meta.modified()?.duration_since(UNIX_EPOCH).map_err(io::Error::other)?.as_nanos(), meta.len());
        if !only && self.latch.is_none() && let Ok(bytes) = std::fs::read(&self.file) && let Ok(v) = serde_json::from_slice::<Value>(&bytes) {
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
            Err(e) if self.only => return Err(io::Error::new(e.kind(), format!("{e}; this release has no Node station to fall back to"))),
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
        if self.only {
            // No Node to switch to: the breaker stays shut and nothing is recorded. Pion goes on as any station that
            // ended does (lifecycle.rs: started again after the backoff, given up after START_FAILURES).
            self.crashes.clear();
            log::error(&format!("Pion {version} ended unexpectedly three times within 900 seconds; this release has no Node station to fall back to, so the launcher stays with Pion"));
            return false;
        }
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
    fn parse_version_extracts_all_advertised_commands() {
        let line = "comma-station-pion 0.2.0 roles:full commands:run,enroll,status,id,channel,comma-client,computer-use\n";
        let (ver, cmds) = parse_version(line).unwrap();
        assert_eq!(ver, "0.2.0");
        assert_eq!(cmds, ["run", "enroll", "status", "id", "channel", "comma-client", "computer-use"]);
        assert_eq!(version(line).as_deref(), Some("0.2.0"));

        // Valid format without `run`: parse_version succeeds, version() still requires `run`.
        let no_run = "comma-station-pion 0.2.0 roles:full commands:status,id";
        assert_eq!(parse_version(no_run), Some(("0.2.0".to_owned(), vec!["status".to_owned(), "id".to_owned()])));
        assert_eq!(version(no_run), None);

        // Malformed lines are rejected.
        for bad in [
            "",
            "comma-station-pion 0.2.0 roles:full",
            "comma-station-pion 0.2.0 roles:full commands:run\nextra",
            "comma-station-pion 0.2.0 roles: commands:run",
            "comma-station-pion 0.2.0 roles:full commands:run,",
            "comma-station-pion 0.2.0 roles:full commands:run,bad$cmd",
            "other-bin 0.2.0 roles:full commands:run",
        ] {
            assert_eq!(parse_version(bad), None, "expected None for {bad:?}");
            assert_eq!(version(bad), None, "expected None for {bad:?}");
        }
    }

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

    /// A release of this test's own, with its station directory and nothing in it.
    fn release(name: &str) -> PathBuf {
        let app = std::env::temp_dir().join(format!("launcher-engine-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&app);
        std::fs::create_dir_all(app.join("station")).unwrap();
        app
    }

    #[test]
    fn a_release_is_pion_only_when_it_has_pion_and_no_node_script() {
        let app = release("only");
        let engines = Engines::default();
        assert!(!pion_only(&app), "neither");
        assert_eq!(engines.program(&app), crate::node(&app));
        std::fs::write(pion_in(&app), "").unwrap();
        assert!(pion_only(&app), "Pion alone");
        assert_eq!(engines.program(&app), pion(&app));
        assert_ne!(engines.program(&app), crate::node(&app));
        std::fs::write(crate::main_js(&app), "").unwrap();
        assert!(!pion_only(&app), "both: Node is there as before");
        assert_eq!(engines.program(&app), crate::node(&app));
        std::fs::remove_file(pion_in(&app)).unwrap();
        assert!(!pion_only(&app), "Node alone");
        std::fs::remove_dir_all(&app).unwrap();
    }

    #[test]
    fn a_launcher_that_had_pion_alone_keeps_to_it_while_pion_is_away_until_the_node_script_is_there() {
        let app = release("away");
        // Neither is in the release. A launcher that never had Pion alone is as before; one that had has still no Node.
        let (new, had) = (Engines::default(), Engines { only: true, ..Default::default() });
        assert!(!pion_only(&app));
        assert!(!new.alone(&app));
        assert_eq!(new.program(&app), crate::node(&app));
        assert!(had.alone(&app));
        assert_eq!(had.program(&app), pion(&app));
        std::fs::write(crate::main_js(&app), "").unwrap();
        assert!(!had.alone(&app), "Node is in the release: as before");
        assert_eq!(had.program(&app), crate::node(&app));
        std::fs::remove_dir_all(&app).unwrap();
    }

    #[test]
    fn three_crashes_open_the_breaker_only_where_node_is_there_to_fall_back_to() {
        for only in [false, true] {
            let dir = release(if only { "stays" } else { "trips" });
            let file = dir.join("breaker.json");
            let mut engines = Engines { probe: Some(("pion".into(), "1".into())), file: file.clone(), only, ..Default::default() };
            let tripped: Vec<bool> = (1..=3)
                .map(|pid| {
                    engines.started(pid, Some("pion".into()));
                    engines.ended(pid, true, "test")
                })
                .collect();
            if only {
                assert_eq!(tripped, [false, false, false]);
                assert_eq!(engines.latch, None);
                assert!(!file.exists(), "nothing is recorded");
            } else {
                assert_eq!(tripped, [false, false, true]);
                assert_eq!(engines.latch.as_deref(), Some("pion"));
                let record: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
                assert_eq!(record["fallbackEngine"], "node");
                assert_eq!(record["crashes"].as_array().unwrap().len(), 3);
            }
            assert!(engines.crashes.is_empty());
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }
}
