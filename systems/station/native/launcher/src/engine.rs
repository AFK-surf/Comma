//! Selection is per spawn. Keep each child's stamp until reap, including during handover.
//!
//! A release with the Pion station and without the Node one (no station/main.js) has one engine. Pion is started there
//! whatever engine is asked for, and nothing falls back to Node: not a Pion that does not start, not the breaker. A
//! launcher that found its release so keeps to it until Node's script is there, also while the Pion station is away.
//! Once a release Pion has served stably (in either a pion-only release or a dual-engine release running Pion), it is
//! snapshotted as last-known-good (`pion-last-good` with one rotated backup in `pion-last-good-prev`) so a later broken
//! or missing release binary in a pion-only release can fall back to `pion-prev`.
use crate::{data, lifecycle::{ExitAction, Options}, log};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, UNIX_EPOCH};

const LAST_GOOD_DIR: &str = "pion-last-good";
const LAST_GOOD_PREV_DIR: &str = "pion-last-good-prev";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EngineKind {
    Pion,
    PionPrev,
}

#[derive(Clone, Debug)]
pub struct Started {
    kind: EngineKind,
    path: PathBuf,
    version: String,
    stamp: String,
    sha256: String,
}

impl Started {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct BreakerRecord {
    pion_stamp: String,
    pion_sha256: String,
    pion_version: String,
    fallback_engine: String,
    fallback_pion_version: String,
    fallback_pion_stamp: String,
    fallback_pion_sha256: String,
}

impl BreakerRecord {
    fn parse(bytes: &[u8]) -> Option<Self> {
        let v: Value = serde_json::from_slice(bytes).ok()?;
        let fallback_engine = v["fallbackEngine"].as_str()?.to_owned();
        if !matches!(fallback_engine.as_str(), "node" | "pion-prev") {
            return None;
        }
        Some(Self {
            pion_stamp: v["pionStamp"].as_str().unwrap_or_default().to_owned(),
            pion_sha256: v["pionSha256"].as_str().unwrap_or_default().to_owned(),
            pion_version: v["pionVersion"].as_str().unwrap_or_default().to_owned(),
            fallback_engine,
            fallback_pion_version: v["fallbackPionVersion"].as_str().unwrap_or_default().to_owned(),
            fallback_pion_stamp: v["fallbackPionStamp"].as_str().unwrap_or_default().to_owned(),
            fallback_pion_sha256: v["fallbackPionSha256"].as_str().unwrap_or_default().to_owned(),
        })
    }

    fn holds(&self, version: &str, stamp: &str, sha256: &str) -> bool {
        if !self.pion_sha256.is_empty() && !sha256.is_empty() {
            return self.pion_sha256 == sha256;
        }
        let stamp_ok = self.pion_stamp.is_empty() || stamp.is_empty() || self.pion_stamp == stamp;
        let version_ok = self.pion_version.is_empty() || version.is_empty() || self.pion_version == version;
        (!self.pion_stamp.is_empty() || !self.pion_version.is_empty()) && stamp_ok && version_ok
    }
}

#[derive(Default)]
pub struct Engines {
    probes: HashMap<PathBuf, (String, String, String)>,
    #[cfg(test)]
    version_probe: Option<fn(&Path) -> io::Result<(String, Vec<String>)>>,
    running: HashMap<u32, Started>,
    crashes: Vec<(Instant, Value)>,
    crash_identity: String,
    latch: Option<String>,
    breaker: Option<BreakerRecord>,
    breaker_durable: bool,
    data: PathBuf,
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

/// COMMA_DESKTOP_CHANNEL selects the desktop build. The station updater has its own stable and beta channels.
fn default_pion_for_channel(windows: bool, channel: Option<&str>) -> bool {
    windows && channel.is_some_and(|s| s.trim().eq_ignore_ascii_case("staging"))
}

fn requested(data: &Path) -> io::Result<bool> {
    let config = data::var("CONFIG").map(PathBuf::from).unwrap_or_else(|| data.join("config.json"));
    requested_engine(
        std::env::var_os("COMMA_STATION_ENGINE"),
        &config,
        default_pion_for_channel(cfg!(windows), std::env::var("COMMA_DESKTOP_CHANNEL").ok().as_deref()),
    )
}

fn requested_engine(env: Option<std::ffi::OsString>, config: &Path, default_pion: bool) -> io::Result<bool> {
    let invalid = || io::Error::other("engine must be a string: node or pion");
    let raw = match env.filter(|s| !s.is_empty()) {
        Some(s) => s.into_string().map_err(|_| invalid())?,
        None => {
            let bytes = match std::fs::read(config) {
                Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(default_pion),
                r => r?,
            };
            let v: Value = serde_json::from_slice(&bytes).map_err(|_| invalid())?;
            match v.as_object().ok_or_else(invalid)?.get("engine") {
                None => return Ok(default_pion),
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

// Defender can scan a new executable for more than 10 seconds on its first start.
fn version_probe_timeout(windows: bool) -> Duration {
    Duration::from_secs(if windows { 30 } else { 10 })
}

fn probe_version(path: &Path) -> io::Result<(String, Vec<String>)> {
    probe_version_with_timeout(path, version_probe_timeout(cfg!(windows)))
}

fn probe_timeout_error(timeout: Duration) -> io::Error {
    io::Error::new(io::ErrorKind::TimedOut, format!("Pion --version timed out after {}s", timeout.as_secs()))
}

fn probe_output(
    rx: &std::sync::mpsc::Receiver<Option<(String, Vec<String>)>>,
    deadline: Instant,
    timeout: Duration,
) -> io::Result<(String, Vec<String>)> {
    use std::sync::mpsc::RecvTimeoutError;
    // After a successful exit, give the reader time to drain stdout even at the deadline.
    let wait = if timeout.is_zero() {
        Duration::ZERO
    } else {
        deadline.saturating_duration_since(Instant::now()).max(Duration::from_millis(50))
    };
    match rx.recv_timeout(wait) {
        Ok(Some(parsed)) => Ok(parsed),
        Ok(None) | Err(RecvTimeoutError::Disconnected) => Err(io::Error::other("invalid Pion --version")),
        Err(RecvTimeoutError::Timeout) => Err(probe_timeout_error(timeout)),
    }
}

fn probe_version_with_timeout(path: &Path, timeout: Duration) -> io::Result<(String, Vec<String>)> {
    // Only the probe deadline can authorize a saved slot. A system call can itself time out.
    let process_error = |e: io::Error| if e.kind() == io::ErrorKind::TimedOut { io::Error::other(e) } else { e };
    let mut child = Command::new(path).arg("--version").stdin(Stdio::null()).stderr(Stdio::null()).stdout(Stdio::piped())
        .spawn().map_err(process_error)?;
    let mut output = child.stdout.take().unwrap().take(4097);
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut line = String::new();
        let result = output.read_to_string(&mut line).ok().filter(|&n| n <= 4096).and_then(|_| parse_version(&line));
        let _ = tx.send(result);
    });
    // Never block on inherited stdout.
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(status) = child.try_wait().map_err(process_error)? {
            if status.success() {
                return probe_output(&rx, deadline, timeout);
            }
            return Err(io::Error::other("invalid Pion --version"));
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Err(probe_timeout_error(timeout));
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn run_version(result: io::Result<(String, Vec<String>)>) -> io::Result<String> {
    let (version, commands) = result.map_err(|e| {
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

fn file_stamp(path: &Path) -> io::Result<String> {
    let meta = path.metadata()?;
    Ok(format!(
        "{}:{}:{}",
        path.display(),
        meta.modified()?.duration_since(UNIX_EPOCH).map_err(io::Error::other)?.as_nanos(),
        meta.len()
    ))
}

fn probe_cache_stamp(path: &Path, stamp: &str) -> String {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(meta) = path.metadata() {
            return format!("{stamp}:{:o}", meta.permissions().mode());
        }
    }
    let _ = path;
    stamp.to_owned()
}

fn kept_binary(slot: &Path) -> PathBuf {
    pion_in(slot)
}

fn has_last_good(data: &Path) -> bool {
    if data.as_os_str().is_empty() {
        return false;
    }
    let run_dir = data.join("run");
    [LAST_GOOD_DIR, LAST_GOOD_PREV_DIR].iter().any(|dir| {
        let slot = run_dir.join(dir);
        slot.join("meta.json").is_file() && kept_binary(&slot).is_file()
    })
}

fn release_dir_of(program: &Path) -> Option<&Path> {
    program.parent()?.parent()
}

/// Minimal FIPS 180-4 streaming SHA-256 (zero external crate dependencies).
struct Sha256 {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

impl Sha256 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ];

    fn new() -> Self {
        Self {
            state: [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19],
            buf: [0; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([block[4 * i], block[4 * i + 1], block[4 * i + 2], block[4 * i + 3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = h.wrapping_add(s1).wrapping_add(ch).wrapping_add(Self::K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, delta) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *slot = slot.wrapping_add(delta);
        }
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_len = self.total_len.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                Self::compress(&mut self.state, &block);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let block: &[u8; 64] = data[..64].try_into().unwrap();
            Self::compress(&mut self.state, block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    fn finish(mut self) -> String {
        let bits = self.total_len.wrapping_mul(8);
        self.buf[self.buf_len] = 0x80;
        self.buf_len += 1;
        if self.buf_len > 56 {
            self.buf[self.buf_len..64].fill(0);
            let block = self.buf;
            Self::compress(&mut self.state, &block);
            self.buf_len = 0;
        }
        self.buf[self.buf_len..56].fill(0);
        self.buf[56..64].copy_from_slice(&bits.to_be_bytes());
        let block = self.buf;
        Self::compress(&mut self.state, &block);
        let mut hex = String::with_capacity(64);
        for word in self.state {
            use std::fmt::Write;
            let _ = write!(&mut hex, "{word:08x}");
        }
        hex
    }
}

fn sha256_bytes(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    h.finish()
}

fn sha256_file(path: &Path) -> io::Result<String> {
    let mut f = std::fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            return Ok(h.finish());
        }
        h.update(&buf[..n]);
    }
}

struct SlotMeta {
    version: String,
    stamp: String,
    bin_sha256: String,
    build_sha256: String,
    raw: String,
}

fn verify_slot(slot: &Path) -> Option<SlotMeta> {
    let raw = std::fs::read_to_string(slot.join("meta.json")).ok()?;
    let v: Value = serde_json::from_str(&raw).ok()?;
    let version = v["version"].as_str().filter(|s| !s.is_empty())?.to_owned();
    let stamp = v["stamp"].as_str().filter(|s| !s.is_empty())?.to_owned();
    let bin_sha256 = v["binSha256"].as_str().filter(|s| !s.is_empty())?.to_owned();
    let build_sha256 = v["buildSha256"].as_str()?.to_owned();
    let bin = kept_binary(slot);
    if sha256_file(&bin).ok()? != bin_sha256 {
        return None;
    }
    let build = slot.join("BUILD");
    if build_sha256.is_empty() {
        if build.exists() {
            return None;
        }
    } else if sha256_file(&build).ok()? != build_sha256 {
        return None;
    }
    Some(SlotMeta { version, stamp, bin_sha256, build_sha256, raw })
}

fn sync_slot_build(slot: &Path, build_contents: Option<&[u8]>) -> io::Result<()> {
    let build = slot.join("BUILD");
    match build_contents {
        Some(bytes) => {
            let tmp_build = build.with_file_name(format!("BUILD.tmp-{}", std::process::id()));
            if let Err(e) = std::fs::write(&tmp_build, bytes) {
                let _ = std::fs::remove_file(&tmp_build);
                return Err(e);
            }
            if let Err(e) = std::fs::rename(&tmp_build, &build) {
                let _ = std::fs::remove_file(&tmp_build);
                return Err(e);
            }
        }
        None => {
            if let Err(e) = std::fs::remove_file(&build) && e.kind() != io::ErrorKind::NotFound {
                return Err(e);
            }
        }
    }
    Ok(())
}

/// Atomically commits a last-known-good slot:
/// 1. Stream-copy `source` to `.tmp` while computing SHA-256 and verify it equals `expected_sha256`.
/// 2. Remove existing `slot/meta.json` first so any interruption leaves the slot uncommitted (never new bin + old meta).
/// 3. Rename `.tmp` -> target binary, sync `BUILD`, and finally write `meta.json` to commit.
fn save_slot(
    source: &Path,
    slot: &Path,
    expected_sha256: &str,
    build_contents: Option<&[u8]>,
    meta_text: &str,
) -> io::Result<()> {
    use std::io::Write;
    let target = kept_binary(slot);
    let station_dir = target.parent().ok_or_else(|| io::Error::other("invalid last-known-good slot"))?;
    std::fs::create_dir_all(station_dir)?;
    let tmp = target.with_file_name(format!(
        "{}.tmp-{}",
        target.file_name().and_then(|n| n.to_str()).unwrap_or("comma-station-pion"),
        std::process::id()
    ));
    let _ = std::fs::remove_file(&tmp);
    let copied_sha256 = (|| -> io::Result<String> {
        let mut src = std::fs::File::open(source)?;
        let mut dst = std::fs::File::create(&tmp)?;
        let mut hasher = Sha256::new();
        let mut buf = [0u8; 32 * 1024];
        loop {
            let n = src.read(&mut buf)?;
            if n == 0 {
                break;
            }
            dst.write_all(&buf[..n])?;
            hasher.update(&buf[..n]);
        }
        dst.flush()?;
        Ok(hasher.finish())
    })();
    let copied_sha256 = match copied_sha256 {
        Ok(h) => h,
        Err(e) => {
            let _ = std::fs::remove_file(&tmp);
            return Err(e);
        }
    };
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(source).map(|m| m.permissions().mode() | 0o700).unwrap_or(0o755);
        if let Err(e) = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(mode)) {
            let _ = std::fs::remove_file(&tmp);
            return Err(e);
        }
    }
    if copied_sha256 != expected_sha256 {
        let _ = std::fs::remove_file(&tmp);
        return Err(io::Error::other("source Pion binary changed while saving snapshot"));
    }
    let meta_path = slot.join("meta.json");
    if let Err(e) = std::fs::remove_file(&meta_path) && e.kind() != io::ErrorKind::NotFound {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, &target) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    sync_slot_build(slot, build_contents)?;
    data::write_whole(&meta_path, meta_text)
}

impl Engines {
    /// Whether Pion is the release's only engine now: the release is so (`pion_only`), or it has no Node script and
    /// either was pion-only at the last selection or already has a saved `pion-last-good` snapshot. A Pion station that
    /// is away while the launcher runs or on a cold start (an update that moves it, a link to a file that is gone) does
    /// not make a Node to start: the release still has none.
    fn alone(&self, app: &Path) -> bool {
        pion_only(app) || (!crate::main_js(app).is_file() && (self.only || has_last_good(&self.data)))
    }

    /// What the launcher starts for the release, for what is said when it does not start.
    pub fn program(&self, app: &Path) -> PathBuf {
        if self.alone(app) { pion(app) } else { crate::node(app) }
    }

    /// Drops any cached `--version` probe for `path` (e.g., when spawning it fails due to permissions or AV).
    pub fn invalidate_probe(&mut self, path: &Path) {
        self.probes.remove(path);
    }

    fn probe_cached(&mut self, path: &Path, stamp: &str, sha256: &str, reset_crashes: bool) -> io::Result<String> {
        // Cache only successful probes. A saved slot must retry after a timeout or other failure.
        let cache_stamp = probe_cache_stamp(path, stamp);
        if let Some((cached_stamp, cached_sha256, cached_version)) = self.probes.get(path)
            && *cached_stamp == cache_stamp
            && cached_sha256 == sha256
            && !cached_version.is_empty()
        {
            return Ok(cached_version.clone());
        }
        if reset_crashes {
            self.crashes.clear();
            self.crash_identity.clear();
        }
        #[cfg(test)]
        let probe_version = self.version_probe.unwrap_or(probe_version);
        let version = run_version(probe_version(path))?;
        self.probes.insert(path.to_path_buf(), (cache_stamp, sha256.to_owned(), version.clone()));
        Ok(version)
    }

    fn clear_breaker_file(&mut self) {
        self.latch = None;
        self.breaker = None;
        self.breaker_durable = false;
        if let Err(e) = std::fs::remove_file(&self.file) && e.kind() != io::ErrorKind::NotFound {
            log::warn(&format!("cannot clear engine circuit breaker: {e}"));
        }
    }

    fn load_pion_only_breaker(&mut self) -> Option<BreakerRecord> {
        // Keep an unpersisted in-memory breaker intact without letting missing or stale disk files overwrite it.
        if self.breaker.is_some() && !self.breaker_durable {
            return self.breaker.clone();
        }
        // Sync with disk so deleting a persisted run/engine-circuit-breaker.json unlocks immediately without restart.
        match std::fs::read(&self.file) {
            Ok(bytes) => match BreakerRecord::parse(&bytes) {
                Some(rec) if rec.fallback_engine == "pion-prev" => {
                    self.breaker = Some(rec.clone());
                    self.breaker_durable = true;
                    Some(rec)
                }
                _ => {
                    self.clear_breaker_file();
                    None
                }
            },
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                if self.breaker_durable {
                    self.breaker = None;
                    self.breaker_durable = false;
                    self.latch = None;
                }
                self.breaker.clone()
            }
            Err(_) => self.breaker.clone(),
        }
    }

    fn previous(&mut self, failed_sha256: &str, want_ver: &str, want_sha256: &str) -> Option<Started> {
        let run_dir = self.data.join("run");
        for dir in [LAST_GOOD_DIR, LAST_GOOD_PREV_DIR] {
            if let Some(found) = self.previous_in(&run_dir.join(dir), failed_sha256, want_ver, want_sha256) {
                return Some(found);
            }
        }
        None
    }

    fn previous_in(&mut self, slot: &Path, failed_sha256: &str, want_ver: &str, want_sha256: &str) -> Option<Started> {
        let bin = kept_binary(slot);
        let bin_stamp = file_stamp(&bin).ok()?;
        let bin_cache_stamp = probe_cache_stamp(&bin, &bin_stamp);
        let meta = verify_slot(slot)?;
        if !failed_sha256.is_empty() && meta.bin_sha256 == failed_sha256 {
            return None;
        }
        if !want_ver.is_empty() && meta.version != want_ver {
            return None;
        }
        if !want_sha256.is_empty() && meta.bin_sha256 != want_sha256 {
            return None;
        }
        let result = self.probe_cached(&bin, &bin_stamp, &meta.bin_sha256, false);
        let post_stamp = file_stamp(&bin).ok()?;
        if probe_cache_stamp(&bin, &post_stamp) != bin_cache_stamp {
            return None;
        }
        match result {
            Ok(version) if version == meta.version => {}
            Err(e) if e.kind() == io::ErrorKind::TimedOut => {
                log::warn(&format!("{e}, using verified pion-prev {}", meta.version));
            }
            _ => return None,
        }
        Some(Started { kind: EngineKind::PionPrev, path: bin, version: meta.version, stamp: meta.stamp, sha256: meta.bin_sha256 })
    }

    fn rebind_breaker_fallback(&mut self, rec: &BreakerRecord, prev: &Started) {
        let updated = BreakerRecord {
            pion_stamp: rec.pion_stamp.clone(),
            pion_sha256: rec.pion_sha256.clone(),
            pion_version: rec.pion_version.clone(),
            fallback_engine: "pion-prev".to_owned(),
            fallback_pion_version: prev.version.clone(),
            fallback_pion_stamp: prev.stamp.clone(),
            fallback_pion_sha256: prev.sha256.clone(),
        };
        let matching_disk = std::fs::read(&self.file)
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .filter(|v| {
                v["fallbackEngine"].as_str() == Some("pion-prev")
                    && ((!updated.pion_sha256.is_empty() && v["pionSha256"].as_str() == Some(updated.pion_sha256.as_str()))
                        || (updated.pion_sha256.is_empty()
                            && !updated.pion_stamp.is_empty()
                            && v["pionStamp"].as_str() == Some(updated.pion_stamp.as_str())))
            });
        let tripped_at = matching_disk
            .as_ref()
            .and_then(|v| v["trippedAtMs"].as_u64())
            .unwrap_or_else(data::now_ms);
        let reason = matching_disk
            .as_ref()
            .and_then(|v| v["reason"].as_str())
            .unwrap_or("three crashes within 900 seconds");
        let crashes = matching_disk
            .as_ref()
            .and_then(|v| v["crashes"].as_array())
            .cloned()
            .unwrap_or_default();
        let record = json!({
            "trippedAtMs": tripped_at,
            "pionStamp": updated.pion_stamp,
            "pionSha256": updated.pion_sha256,
            "pionVersion": updated.pion_version,
            "fallbackEngine": "pion-prev",
            "fallbackPionVersion": updated.fallback_pion_version,
            "fallbackPionStamp": updated.fallback_pion_stamp,
            "fallbackPionSha256": updated.fallback_pion_sha256,
            "reason": reason,
            "crashes": crashes,
        });
        self.breaker = Some(updated);
        self.breaker_durable = match data::write_whole(&self.file, &record.to_string()) {
            Ok(()) => true,
            Err(e) => {
                log::warn(&format!("cannot update engine circuit breaker fallback slot: {e}"));
                false
            }
        };
    }

    fn select_pion_only(&mut self, options: &Options) -> io::Result<Started> {
        let record = self.load_pion_only_breaker();
        let path = pion(&options.app);
        let is_strict = strict();
        let current_id = file_stamp(&path).and_then(|stamp| sha256_file(&path).map(|sha256| (stamp, sha256)));
        // Fast path: if the breaker is already latched to this exact content hash (or legacy stamp), do not re-probe it.
        if let (Some(rec), Ok((stamp, sha256))) = (&record, &current_id) {
            let exact_match = if !rec.pion_sha256.is_empty() {
                rec.pion_sha256 == *sha256
            } else {
                !rec.pion_stamp.is_empty() && rec.pion_stamp == *stamp
            };
            if exact_match {
                if is_strict {
                    return Err(io::Error::other("Pion circuit breaker open"));
                }
                match self.fallback_from_breaker(rec, sha256) {
                    Ok(prev) => return Ok(prev),
                    Err(e) => {
                        log::warn(&format!("{e}; clearing breaker to retry release Pion"));
                        self.clear_breaker_file();
                        self.crashes.clear();
                        self.crash_identity.clear();
                    }
                }
            }
        }

        let probed = current_id
            .and_then(|(stamp, sha256)| self.probe_cached(&path, &stamp, &sha256, true).map(|version| (stamp, sha256, version)));
        match probed {
            Ok((stamp, sha256, version)) => {
                if let Some(rec) = self.breaker.clone() {
                    if rec.holds(&version, &stamp, &sha256) {
                        if is_strict {
                            return Err(io::Error::other("Pion circuit breaker open"));
                        }
                        match self.fallback_from_breaker(&rec, &sha256) {
                            Ok(prev) => return Ok(prev),
                            Err(e) => {
                                log::warn(&format!("{e}; clearing breaker to retry release Pion"));
                                self.clear_breaker_file();
                                self.crashes.clear();
                                self.crash_identity.clear();
                            }
                        }
                    } else {
                        log::info(&format!("new Pion release {version} detected; clearing engine circuit breaker"));
                        self.clear_breaker_file();
                        self.crashes.clear();
                        self.crash_identity.clear();
                    }
                }
                Ok(Started { kind: EngineKind::Pion, path, version, stamp, sha256 })
            }
            Err(why) => {
                if is_strict {
                    return Err(why);
                }
                if let Some(rec) = self.breaker.clone()
                    && rec.fallback_engine == "pion-prev"
                {
                    if let Ok(prev) = self.fallback_from_breaker(&rec, "") {
                        return Ok(prev);
                    }
                    return Err(why);
                }
                // Transient --version failure, non-executable release binary, or missing file (not a 3-crash breaker):
                // pass empty failed_sha256 so an intact executable snapshot with identical bytes can still serve.
                if let Some(prev) = self.previous("", "", "") {
                    log::warn(&format!("release Pion unavailable ({why}); falling back to last-known-good Pion {} for this start", prev.version));
                    return Ok(prev);
                }
                Err(why)
            }
        }
    }

    fn fallback_from_breaker(&mut self, rec: &BreakerRecord, failed_sha256: &str) -> io::Result<Started> {
        let failed = if !rec.pion_sha256.is_empty() { rec.pion_sha256.as_str() } else { failed_sha256 };
        if let Some(prev) = self.previous(failed, &rec.fallback_pion_version, &rec.fallback_pion_sha256) {
            return Ok(prev);
        }
        // If the pinned fallback slot is missing/corrupt, degrade to any other intact verified backup slot.
        if (!rec.fallback_pion_version.is_empty() || !rec.fallback_pion_sha256.is_empty())
            && let Some(prev) = self.previous(failed, "", "")
        {
            log::warn(&format!(
                "pinned last-known-good Pion slot unavailable; degrading breaker fallback to verified backup Pion {}",
                prev.version
            ));
            self.rebind_breaker_fallback(rec, &prev);
            return Ok(prev);
        }
        Err(io::Error::other("Pion circuit breaker open; last-known-good Pion unavailable"))
    }

    fn select(&mut self, options: &Options) -> io::Result<Option<Started>> {
        self.data = options.data.clone();
        self.file = options.data.join("run/engine-circuit-breaker.json");
        let only = self.alone(&options.app);
        if only && !self.only {
            log::info("this release has no Node station (no station/main.js): Pion is its only engine, whatever engine is asked for");
        }
        self.only = only;
        if only {
            return self.select_pion_only(options).map(Some);
        }
        if !requested(&options.data)? {
            self.clear_breaker_file();
            self.crashes.clear();
            self.crash_identity.clear();
            self.running.clear();
            return Ok(None);
        }
        let path = pion(&options.app);
        let stamp = file_stamp(&path)?;
        let sha256 = sha256_file(&path)?;
        // Dual-engine contract: read persisted breaker only while in-memory latch is unset; once latched in memory,
        // deleting the breaker file externally does not unlock the running process.
        if self.latch.is_none()
            && let Ok(bytes) = std::fs::read(&self.file)
            && let Ok(v) = serde_json::from_slice::<Value>(&bytes)
        {
            self.latch = v["pionSha256"]
                .as_str()
                .filter(|s| !s.is_empty())
                .or_else(|| v["pionStamp"].as_str().filter(|s| !s.is_empty()))
                .map(str::to_owned);
        }
        if self.latch.as_deref() == Some(sha256.as_str()) || self.latch.as_deref() == Some(stamp.as_str()) {
            return Err(io::Error::other("Pion circuit breaker open"));
        }
        let version = self.probe_cached(&path, &stamp, &sha256, true)?;
        Ok(Some(Started { kind: EngineKind::Pion, path, version, stamp, sha256 }))
    }

    pub fn command(&mut self, options: &Options) -> io::Result<(Command, Option<Started>)> {
        match self.select(options) {
            Ok(Some(started)) => return Ok((Command::new(&started.path), Some(started))),
            Err(e) if self.only => return Err(io::Error::new(e.kind(), format!("{e}; this release has no Node station to fall back to"))),
            Err(e) if strict() => return Err(e),
            Err(e) => log::warn(&format!("engine selection: {e}; falling back to Node")),
            Ok(None) => {}
        }
        let mut cmd = Command::new(crate::node(&options.app));
        cmd.arg(crate::main_js(&options.app));
        Ok((cmd, None))
    }

    pub fn started(&mut self, pid: u32, started: Option<Started>) {
        if let Some(run) = started {
            self.running.insert(pid, run);
        }
    }

    pub fn is_pion(&self, pid: u32) -> bool {
        self.running.contains_key(&pid)
    }

    pub fn stable(&mut self, pid: u32) -> bool {
        let Some(run) = self.running.get(&pid).cloned() else { return true };
        self.save_good(&run)
    }

    fn save_good(&self, run: &Started) -> bool {
        if run.kind != EngineKind::Pion || run.sha256.is_empty() || run.stamp.is_empty() || self.data.as_os_str().is_empty() {
            return true;
        }
        let run_dir = self.data.join("run");
        let main_slot = run_dir.join(LAST_GOOD_DIR);
        let prev_slot = run_dir.join(LAST_GOOD_PREV_DIR);
        if run.path.starts_with(&main_slot) || run.path.starts_with(&prev_slot) {
            return true;
        }
        if sha256_file(&run.path).ok().as_deref() != Some(run.sha256.as_str()) {
            return false;
        }
        let wanted_build = release_dir_of(&run.path).and_then(|rel| std::fs::read(rel.join("BUILD")).ok());
        let wanted_build_sha256 = wanted_build.as_deref().map(sha256_bytes).unwrap_or_default();
        let meta_text = format!(
            "{}\n",
            json!({
                "version": run.version,
                "stamp": run.stamp,
                "binSha256": run.sha256,
                "buildSha256": wanted_build_sha256,
                "savedAtMs": data::now_ms(),
            })
        );
        // Verify main_slot before trusting or rotating it: never rotate a corrupt/uncommitted slot over an intact prev_slot.
        if let Some(old) = verify_slot(&main_slot) {
            if old.bin_sha256 == run.sha256 {
                if old.build_sha256 == wanted_build_sha256 && old.version == run.version && old.stamp == run.stamp {
                    return true;
                }
                // Same binary bytes: refresh main_slot in place without rotating prev_slot.
                // Only uncommit meta.json first when BUILD actually changes; otherwise atomically replace meta.json.
                let meta_path = main_slot.join("meta.json");
                if old.build_sha256 != wanted_build_sha256 {
                    if let Err(e) = std::fs::remove_file(&meta_path) && e.kind() != io::ErrorKind::NotFound {
                        log::warn(&format!("cannot uncommit last-known-good Pion metadata: {e}"));
                        return false;
                    }
                    if let Err(e) = sync_slot_build(&main_slot, wanted_build.as_deref()) {
                        log::warn(&format!("cannot sync last-known-good BUILD: {e}"));
                        return false;
                    }
                }
                if let Err(e) = data::write_whole(&meta_path, &meta_text) {
                    log::warn(&format!("cannot refresh last-known-good Pion metadata: {e}"));
                    return false;
                }
                return true;
            }
            let main_bin = kept_binary(&main_slot);
            let prior_build = if !old.build_sha256.is_empty() {
                match std::fs::read(main_slot.join("BUILD")) {
                    Ok(b) => Some(b),
                    Err(e) => {
                        log::warn(&format!("cannot read last-known-good BUILD for rotation: {e}"));
                        return false;
                    }
                }
            } else {
                None
            };
            if let Err(e) = save_slot(&main_bin, &prev_slot, &old.bin_sha256, prior_build.as_deref(), &old.raw) {
                log::warn(&format!("cannot rotate last-known-good Pion backup: {e}"));
                return false;
            }
        }
        if let Err(e) = save_slot(&run.path, &main_slot, &run.sha256, wanted_build.as_deref(), &meta_text) {
            log::warn(&format!("cannot save last-known-good Pion snapshot: {e}"));
            return false;
        }
        log::info(&format!("saved last-known-good Pion {} snapshot", run.version));
        true
    }

    pub fn ended(&mut self, pid: u32, unexpected: bool, how: &str) -> ExitAction {
        let Some(run) = self.running.remove(&pid) else { return ExitAction::Normal };
        if !unexpected {
            return ExitAction::Normal;
        }
        if !self.only {
            let expected_cache = probe_cache_stamp(&run.path, &run.stamp);
            let matches_probe = self
                .probes
                .get(&run.path)
                .is_some_and(|(stamp, sha, _)| (*stamp == expected_cache || *stamp == run.stamp) && *sha == run.sha256);
            if !matches_probe {
                return ExitAction::Normal;
            }
        }
        let identity = format!("{:?}:{}:{}", run.kind, run.version, run.sha256);
        if self.crash_identity != identity {
            self.crashes.clear();
            self.crash_identity = identity;
        }
        let now = Instant::now();
        let at = data::now_ms();
        self.crashes.retain(|(t, _)| now.duration_since(*t) <= Duration::from_secs(900));
        self.crashes.push((now, json!({"atMs":at,"pid":pid,"how":how})));
        if self.crashes.len() < 3 {
            return ExitAction::Normal;
        }
        if self.only {
            let crashes: Vec<Value> = self.crashes.drain(..).map(|(_, v)| v).collect();
            if strict() {
                log::error(&format!(
                    "Pion {} ended unexpectedly three times within 900 seconds; strict mode forbids falling back to pion-prev",
                    run.version
                ));
                return ExitAction::Normal;
            }
            if run.kind == EngineKind::Pion {
                if let Some(prev) = self.previous(&run.sha256, "", "") {
                    let record = json!({
                        "trippedAtMs": at,
                        "pionStamp": run.stamp,
                        "pionSha256": run.sha256,
                        "pionVersion": run.version,
                        "fallbackEngine": "pion-prev",
                        "fallbackPionVersion": prev.version,
                        "fallbackPionStamp": prev.stamp,
                        "fallbackPionSha256": prev.sha256,
                        "reason": "three crashes within 900 seconds",
                        "crashes": crashes,
                    });
                    self.breaker = Some(BreakerRecord {
                        pion_stamp: run.stamp,
                        pion_sha256: run.sha256,
                        pion_version: run.version.clone(),
                        fallback_engine: "pion-prev".to_owned(),
                        fallback_pion_version: prev.version.clone(),
                        fallback_pion_stamp: prev.stamp.clone(),
                        fallback_pion_sha256: prev.sha256.clone(),
                    });
                    self.breaker_durable = match data::write_whole(&self.file, &record.to_string()) {
                        Ok(()) => true,
                        Err(e) => {
                            log::warn(&format!("cannot persist engine circuit breaker: {e}"));
                            false
                        }
                    };
                    log::error(&format!(
                        "Pion {} ended unexpectedly three times within 900 seconds; falling back to last-known-good Pion {}",
                        run.version, prev.version
                    ));
                    return ExitAction::SwitchFallback;
                }
                // No last-known-good Pion (and no Node) to switch to: stay with Pion under lifecycle backoff.
                log::error(&format!(
                    "Pion {} ended unexpectedly three times within 900 seconds; this release has no Node station or last-known-good Pion to fall back to, so the launcher stays with Pion",
                    run.version
                ));
                return ExitAction::Normal;
            }
            // `pion-prev` itself crashed three times within 900 seconds: clear the breaker and retry the release Pion
            // under exponential backoff so transient outages self-heal instead of permanently locking out the station.
            self.clear_breaker_file();
            log::error(&format!(
                "last-known-good Pion {} ended unexpectedly three times within 900 seconds; clearing breaker to retry release Pion under backoff",
                run.version
            ));
            return ExitAction::RetryWithBackoff;
        }
        let record = json!({
            "trippedAtMs": at,
            "pionStamp": run.stamp,
            "pionSha256": run.sha256,
            "pionVersion": run.version,
            "fallbackEngine": "node",
            "reason": "three crashes within 900 seconds",
            "crashes": self.crashes.drain(..).map(|(_, v)| v).collect::<Vec<_>>(),
        });
        self.latch = Some(run.sha256);
        if let Err(e) = data::write_whole(&self.file, &record.to_string()) {
            log::warn(&format!("cannot persist engine circuit breaker: {e}"));
        }
        ExitAction::SwitchNow
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_windows_staging_desktop_channel_defaults_to_pion() {
        assert!(default_pion_for_channel(true, Some("staging")));
        assert!(default_pion_for_channel(true, Some(" Staging ")));
        for channel in [None, Some(""), Some("prod"), Some("stable"), Some("beta")] {
            assert!(!default_pion_for_channel(true, channel));
        }
        assert!(!default_pion_for_channel(false, Some("staging")));
    }

    #[test]
    fn requested_engine_prefers_env_then_config_then_channel() {
        let dir = release("requested");
        let config = dir.join("config.json");
        let staging = default_pion_for_channel(true, Some("staging"));
        let request = |env: Option<&str>| requested_engine(env.map(Into::into), &config, staging);
        assert!(request(None).unwrap());
        std::fs::write(&config, "{}").unwrap();
        assert!(request(Some("")).unwrap());
        std::fs::write(&config, r#"{"engine":"node"}"#).unwrap();
        assert!(!request(None).unwrap());
        assert!(request(Some(" PION ")).unwrap());
        std::fs::write(&config, r#"{"engine":"pion"}"#).unwrap();
        assert!(!request(Some("node")).unwrap());
        assert!(request(Some("unknown")).is_err());
        for invalid in ["{", "[]", r#"{"engine":123}"#, r#"{"engine":"unknown"}"#] {
            std::fs::write(&config, invalid).unwrap();
            assert!(request(None).is_err());
            assert!(!request(Some("node")).unwrap());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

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
    fn sha256_matches_nist_test_vectors() {
        assert_eq!(sha256_bytes(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(sha256_bytes(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert_eq!(
            sha256_bytes(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        );
        // Multi-chunk (>32 KiB streaming buffer) verification.
        let large = vec![b'a'; 70_000];
        let expected_70k = "66915c0872933db504e7578828dd85b7e74a4e0a061f9756793b89c4151bd4b5";
        assert_eq!(sha256_bytes(&large), expected_70k);
        let dir = release("sha256-file");
        let f = dir.join("sample");
        std::fs::write(&f, b"abc").unwrap();
        assert_eq!(sha256_file(&f).unwrap(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        let big = dir.join("large-70k");
        std::fs::write(&big, &large).unwrap();
        assert_eq!(sha256_file(&big).unwrap(), expected_70k);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn only_recent_abnormal_exits_of_this_binary_count() {
        let mut engines = Engines::default();
        let path = PathBuf::from("pion");
        engines.probes.insert(path.clone(), ("new".into(), "sha-new".into(), "1".into()));
        engines.crashes.push((Instant::now() - Duration::from_secs(901), Value::Null));
        for (pid, key, sha, abnormal) in [(1, "new", "sha-new", false), (2, "old", "sha-old", true), (3, "new", "sha-new", true)] {
            engines.started(pid, Some(Started { kind: EngineKind::Pion, path: path.clone(), version: "1".into(), stamp: key.into(), sha256: sha.into() }));
            engines.ended(pid, abnormal, "test");
        }
        assert_eq!(engines.crashes.len(), 1);
        assert_eq!(engines.crashes[0].1["pid"], 3);
        assert!(engines.running.is_empty());
    }

    fn seed_probe(engines: &mut Engines, path: &Path, version: &str) {
        let stamp = file_stamp(path).unwrap();
        let sha = sha256_file(path).unwrap();
        engines.probes.insert(path.to_path_buf(), (probe_cache_stamp(path, &stamp), sha, version.to_owned()));
    }

    /// A release of this test's own, with its station directory and nothing in it.
    fn release(name: &str) -> PathBuf {
        let app = std::env::temp_dir().join(format!("launcher-engine-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&app);
        std::fs::create_dir_all(app.join("station")).unwrap();
        app
    }

    #[test]
    fn only_windows_extends_the_version_probe_deadline() {
        assert_eq!(version_probe_timeout(true), Duration::from_secs(30));
        assert_eq!(version_probe_timeout(false), Duration::from_secs(10));
    }

    #[test]
    fn after_successful_exit_only_pending_output_is_a_timeout() {
        let (tx, rx) = std::sync::mpsc::channel();
        let read = || probe_output(&rx, Instant::now(), Duration::ZERO);
        assert_eq!(read().unwrap_err().kind(), io::ErrorKind::TimedOut);
        tx.send(None).unwrap();
        assert_eq!(read().unwrap_err().kind(), io::ErrorKind::Other);
        drop(tx);
        assert_eq!(read().unwrap_err().kind(), io::ErrorKind::Other);
    }

    #[cfg(unix)]
    #[test]
    fn probe_deadline_is_distinct_from_spawn_and_output_errors() {
        use std::os::unix::fs::PermissionsExt;
        let app = release("probe-deadline");
        let bin = pion_in(&app);
        assert_eq!(probe_version(&bin).unwrap_err().kind(), io::ErrorKind::NotFound);
        std::fs::write(&bin, "#!/bin/sh\nexec tail -f /dev/null\n").unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(probe_version_with_timeout(&bin, Duration::ZERO).unwrap_err().kind(), io::ErrorKind::TimedOut);
        std::fs::write(&bin, "#!/bin/sh\necho invalid\n").unwrap();
        assert_eq!(probe_version(&bin).unwrap_err().kind(), io::ErrorKind::Other);
        std::fs::remove_dir_all(app).unwrap();
    }

    fn saved_release(name: &str) -> (Engines, PathBuf) {
        let app = release(name);
        let path = pion_in(&app);
        std::fs::write(&path, "saved binary").unwrap();
        std::fs::write(app.join("BUILD"), "1").unwrap();
        let engines = Engines { data: app.clone(), ..Default::default() };
        assert!(engines.save_good(&Started {
            kind: EngineKind::Pion,
            version: "0.1.1".into(),
            stamp: file_stamp(&path).unwrap(),
            sha256: sha256_file(&path).unwrap(),
            path,
        }));
        (engines, app.join("run").join(LAST_GOOD_DIR))
    }

    #[test]
    fn previous_retries_after_timeout_and_ignores_negative_cache() {
        let (mut engines, slot) = saved_release("prev-timeout");
        let bin = kept_binary(&slot);
        engines.version_probe = Some(|_| Err(io::ErrorKind::TimedOut.into()));
        let saved = engines.previous("", "", "").unwrap();
        assert_eq!(saved.kind, EngineKind::PionPrev);
        assert_eq!(saved.path, bin);
        assert_eq!(saved.version, "0.1.1");
        assert_eq!(saved.sha256, sha256_bytes(b"saved binary"));
        assert!(engines.probes.is_empty());

        seed_probe(&mut engines, &bin, "");
        engines.version_probe = Some(|_| Ok(("0.1.1".into(), vec!["run".into()])));
        assert!(engines.previous("", "", "").is_some());
        engines.version_probe = Some(|_| panic!("reuse the successful probe"));
        assert!(engines.previous("", "", "").is_some());
        std::fs::remove_dir_all(engines.data).unwrap();
    }

    #[test]
    fn previous_rejects_probe_errors_missing_run_and_wrong_version() {
        let (mut engines, _) = saved_release("prev-rejected");
        engines.version_probe = Some(|_| Err(io::ErrorKind::PermissionDenied.into()));
        assert!(engines.previous("", "", "").is_none());
        engines.version_probe = Some(|_| Ok(("0.1.1".into(), vec!["status".into()])));
        assert!(engines.previous("", "", "").is_none());
        assert!(engines.probes.is_empty());
        engines.version_probe = Some(|_| Ok(("0.1.2".into(), vec!["run".into()])));
        assert!(engines.previous("", "", "").is_none());
        std::fs::remove_dir_all(engines.data).unwrap();
    }

    #[test]
    fn previous_requires_a_verified_slot_and_unchanged_binary_on_timeout() {
        let (mut engines, slot) = saved_release("prev-verified");
        let bin = kept_binary(&slot);
        engines.version_probe = Some(|_| panic!("reject before probing"));
        assert!(engines.previous(&sha256_file(&bin).unwrap(), "", "").is_none());
        assert!(engines.previous("", "0.1.2", "").is_none());
        assert!(engines.previous("", "", "wrong-hash").is_none());
        std::fs::write(slot.join("BUILD"), "2").unwrap();
        assert!(engines.previous("", "", "").is_none());
        std::fs::write(slot.join("BUILD"), "1").unwrap();
        let meta = slot.join("meta.json");
        let raw = std::fs::read(&meta).unwrap();
        std::fs::write(&meta, "{").unwrap();
        assert!(engines.previous("", "", "").is_none());
        std::fs::write(meta, raw).unwrap();
        std::fs::write(&bin, "tampered").unwrap();
        assert!(engines.previous("", "", "").is_none());

        std::fs::write(&bin, "saved binary").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            engines.version_probe = Some(|path| {
                std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
                Err(io::ErrorKind::TimedOut.into())
            });
            assert!(engines.previous("", "", "").is_none());
        }
        engines.version_probe = Some(|path| {
            std::fs::write(path, "changed").unwrap();
            Err(io::ErrorKind::TimedOut.into())
        });
        assert!(engines.previous("", "", "").is_none());
        assert_eq!(std::fs::read(&bin).unwrap(), b"changed");
        std::fs::write(&bin, "saved binary").unwrap();
        engines.version_probe = Some(|path| {
            std::fs::remove_file(path).unwrap();
            Err(io::ErrorKind::TimedOut.into())
        });
        assert!(engines.previous("", "", "").is_none());
        assert!(!bin.exists());
        std::fs::remove_dir_all(engines.data).unwrap();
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
            let path = PathBuf::from("pion");
            let mut engines = Engines { data: dir.clone(), file: file.clone(), only, ..Default::default() };
            engines.probes.insert(path.clone(), ("pion".into(), "sha-pion".into(), "1".into()));
            let actions: Vec<ExitAction> = (1..=3)
                .map(|pid| {
                    engines.started(pid, Some(Started { kind: EngineKind::Pion, path: path.clone(), version: "1".into(), stamp: "pion".into(), sha256: "sha-pion".into() }));
                    engines.ended(pid, true, "test")
                })
                .collect();
            if only {
                assert_eq!(actions, [ExitAction::Normal, ExitAction::Normal, ExitAction::Normal]);
                assert_eq!(engines.latch, None);
                assert_eq!(engines.breaker, None);
                assert!(!file.exists(), "nothing is recorded when no last-known-good Pion exists");
            } else {
                assert_eq!(actions, [ExitAction::Normal, ExitAction::Normal, ExitAction::SwitchNow]);
                assert_eq!(engines.latch.as_deref(), Some("sha-pion"));
                let record: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
                assert_eq!(record["fallbackEngine"], "node");
                assert_eq!(record["pionSha256"], "sha-pion");
                assert_eq!(record["crashes"].as_array().unwrap().len(), 3);
            }
            assert!(engines.crashes.is_empty());
            std::fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn save_good_rotates_and_preserves_prior_on_blocked_slot() {
        for scenario in ["late", "blocked-slot", "blocked-meta"] {
            let base = release(&format!("rotate-{scenario}"));
            let app = base.join("app");
            let data = base.join("data");
            let run = data.join("run");
            std::fs::create_dir_all(app.join("station")).unwrap();
            std::fs::create_dir_all(&run).unwrap();
            let path = pion_in(&app);
            let main = run.join(LAST_GOOD_DIR);
            let prev = run.join(LAST_GOOD_PREV_DIR);

            std::fs::write(app.join("BUILD"), "100\n").unwrap();
            std::fs::write(&path, "v1-binary").unwrap();
            let v1_stamp = file_stamp(&path).unwrap();
            let v1_sha = sha256_file(&path).unwrap();
            let v1 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.100".into(), stamp: v1_stamp.clone(), sha256: v1_sha.clone() };

            let mut engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only: true, ..Default::default() };
            assert!(engines.save_good(&v1));
            let raw_v1 = std::fs::read_to_string(main.join("meta.json")).unwrap();
            // Saving the same binary again is a no-op and does not populate prev.
            assert!(engines.save_good(&v1));
            assert!(!prev.join("meta.json").exists());

            // Install v2 with different bytes/hash.
            std::fs::write(app.join("BUILD"), "200\n").unwrap();
            std::fs::write(&path, "v2-binary-longer").unwrap();
            let v2_stamp = file_stamp(&path).unwrap();
            let v2_sha = sha256_file(&path).unwrap();
            assert_ne!(v1_sha, v2_sha);
            let v2 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.200".into(), stamp: v2_stamp.clone(), sha256: v2_sha.clone() };

            if scenario == "blocked-slot" {
                std::fs::write(&prev, "blocked").unwrap();
            } else if scenario == "blocked-meta" {
                std::fs::create_dir_all(prev.join("meta.json")).unwrap();
            }

            let saved_v2 = engines.save_good(&v2);
            let expected_slot = if scenario == "late" {
                assert!(saved_v2);
                assert_eq!(std::fs::read_to_string(prev.join("meta.json")).unwrap(), raw_v1);
                assert_eq!(std::fs::read_to_string(prev.join("BUILD")).unwrap(), "100\n");
                assert_eq!(std::fs::read_to_string(kept_binary(&main)).unwrap(), "v2-binary-longer");
                assert_eq!(std::fs::read_to_string(kept_binary(&prev)).unwrap(), "v1-binary");
                prev.clone()
            } else {
                assert!(!saved_v2);
                // Rotation failed: v1 in main must remain completely untouched.
                assert_eq!(std::fs::read_to_string(main.join("meta.json")).unwrap(), raw_v1);
                assert_eq!(std::fs::read_to_string(main.join("BUILD")).unwrap(), "100\n");
                assert_eq!(std::fs::read_to_string(kept_binary(&main)).unwrap(), "v1-binary");
                main.clone()
            };

            // Seed probe cache so we can test previous() & 3-crash trip without needing OS-specific executables.
            for slot in [&main, &prev] {
                if let Some(meta) = verify_slot(slot) {
                    let bin = kept_binary(slot);
                    seed_probe(&mut engines, &bin, &meta.version);
                }
            }
            let found = engines.previous(&v2_sha, "", "").expect("expected v1 fallback");
            assert_eq!(found.kind, EngineKind::PionPrev);
            assert_eq!(found.path, kept_binary(&expected_slot));
            assert_eq!(found.version, "0.1.100");
            assert_eq!(found.stamp, v1_stamp);
            assert_eq!(found.sha256, v1_sha);

            // Three crashes of v2 trip to pion-prev (v1) with SwitchFallback.
            for pid in 1..=3 {
                engines.started(pid, Some(v2.clone()));
                let action = engines.ended(pid, true, "exited with 1");
                assert_eq!(action, if pid == 3 { ExitAction::SwitchFallback } else { ExitAction::Normal });
            }
            let rec: Value = serde_json::from_slice(&std::fs::read(&engines.file).unwrap()).unwrap();
            assert_eq!(rec["fallbackEngine"], "pion-prev");
            assert_eq!(rec["pionVersion"], "0.1.200");
            assert_eq!(rec["pionStamp"], v2_stamp);
            assert_eq!(rec["pionSha256"], v2_sha);
            assert_eq!(rec["fallbackPionVersion"], "0.1.100");
            assert_eq!(rec["fallbackPionStamp"], v1_stamp);
            assert_eq!(rec["fallbackPionSha256"], v1_sha);

            // Three crashes of pion-prev (v1) clear the breaker and return RetryWithBackoff (never latch `none`).
            for pid in 10..=12 {
                engines.started(pid, Some(found.clone()));
                let action = engines.ended(pid, true, "exited with 1");
                assert_eq!(action, if pid == 12 { ExitAction::RetryWithBackoff } else { ExitAction::Normal });
            }
            assert!(!engines.file.exists(), "breaker must be cleared for half-open retry, never latched to none");
            assert_eq!(engines.breaker, None);

            std::fs::remove_dir_all(&base).unwrap();
        }
    }

    #[test]
    fn save_good_same_bytes_with_new_stamp_refreshes_meta_without_rotating_prev() {
        let base = release("same-bytes");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        let path = pion_in(&app);
        let main = run.join(LAST_GOOD_DIR);
        let prev = run.join(LAST_GOOD_PREV_DIR);

        let engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only: true, ..Default::default() };

        // Save v1, then v2 so prev holds v1 and main holds v2.
        std::fs::write(&path, "v1-binary").unwrap();
        let v1 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.1".into(), stamp: file_stamp(&path).unwrap(), sha256: sha256_file(&path).unwrap() };
        assert!(engines.save_good(&v1));

        std::fs::write(&path, "v2-binary-different").unwrap();
        let v2_stamp = file_stamp(&path).unwrap();
        let v2_sha = sha256_file(&path).unwrap();
        let v2 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.2".into(), stamp: v2_stamp.clone(), sha256: v2_sha };
        assert!(engines.save_good(&v2));
        assert_eq!(std::fs::read_to_string(kept_binary(&prev)).unwrap(), "v1-binary");

        // Re-save identical v2 bytes with a synthetic different stamp (simulating mtime change / reinstall of same binary):
        // main/meta.json updates to the new stamp, but prev_slot MUST still hold v1-binary!
        let mut meta: Value = serde_json::from_slice(&std::fs::read(main.join("meta.json")).unwrap()).unwrap();
        meta["stamp"] = Value::String("stale-old-stamp".into());
        std::fs::write(main.join("meta.json"), meta.to_string()).unwrap();

        assert!(engines.save_good(&v2));
        let refreshed: Value = serde_json::from_slice(&std::fs::read(main.join("meta.json")).unwrap()).unwrap();
        assert_eq!(refreshed["stamp"], v2_stamp);
        assert_eq!(std::fs::read_to_string(kept_binary(&prev)).unwrap(), "v1-binary", "prev_slot must not be overwritten by same-byte reinstall");

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn save_good_same_binary_with_changed_build_refreshes_main_in_place_without_overwriting_prev() {
        let base = release("same-bin-build-change");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        let path = pion_in(&app);
        let main = run.join(LAST_GOOD_DIR);
        let prev = run.join(LAST_GOOD_PREV_DIR);

        let mut engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only: true, ..Default::default() };

        // A -> main
        std::fs::write(app.join("BUILD"), "100\n").unwrap();
        std::fs::write(&path, "binary-A").unwrap();
        let a_sha = sha256_file(&path).unwrap();
        let a = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.100".into(), stamp: file_stamp(&path).unwrap(), sha256: a_sha.clone() };
        assert!(engines.save_good(&a));

        // B -> main (rotates A -> prev)
        std::fs::write(app.join("BUILD"), "200\n").unwrap();
        std::fs::write(&path, "binary-B-v2").unwrap();
        let b_sha = sha256_file(&path).unwrap();
        let b = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.200".into(), stamp: file_stamp(&path).unwrap(), sha256: b_sha.clone() };
        assert!(engines.save_good(&b));
        assert_eq!(verify_slot(&prev).unwrap().bin_sha256, a_sha);

        // Same binary B with updated BUILD (e.g. BUILD 200 -> 201): MUST refresh main in place and NOT rotate B over A!
        std::fs::write(app.join("BUILD"), "201\n").unwrap();
        let b_new_build = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.201".into(), stamp: file_stamp(&path).unwrap(), sha256: b_sha.clone() };
        assert!(engines.save_good(&b_new_build));
        assert_eq!(std::fs::read_to_string(main.join("BUILD")).unwrap(), "201\n");
        assert_eq!(verify_slot(&main).unwrap().build_sha256, sha256_bytes(b"201\n"));
        assert_eq!(verify_slot(&prev).unwrap().bin_sha256, a_sha, "prev_slot must still hold A");

        // Now B crashes 3 times -> must still fall back to A in prev_slot!
        let prev_bin = kept_binary(&prev);
        seed_probe(&mut engines, &prev_bin, "0.1.100");
        for pid in 1..=3 {
            engines.started(pid, Some(b_new_build.clone()));
            let action = engines.ended(pid, true, "exited with 1");
            assert_eq!(action, if pid == 3 { ExitAction::SwitchFallback } else { ExitAction::Normal });
        }
        let rec: Value = serde_json::from_slice(&std::fs::read(&engines.file).unwrap()).unwrap();
        assert_eq!(rec["fallbackEngine"], "pion-prev");
        assert_eq!(rec["fallbackPionSha256"], a_sha);

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn corrupt_or_uncommitted_main_slot_is_rejected_and_never_rotates_over_intact_prev() {
        let base = release("corrupt-main-slot");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        let path = pion_in(&app);
        let main = run.join(LAST_GOOD_DIR);
        let prev = run.join(LAST_GOOD_PREV_DIR);

        let mut engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only: true, ..Default::default() };

        // Save A -> main, then B -> main (so prev holds intact A, main holds B).
        std::fs::write(&path, "binary-A").unwrap();
        let a_sha = sha256_file(&path).unwrap();
        let a = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: file_stamp(&path).unwrap(), sha256: a_sha.clone() };
        assert!(engines.save_good(&a));

        std::fs::write(&path, "binary-B-v2").unwrap();
        let b_sha = sha256_file(&path).unwrap();
        let b = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: file_stamp(&path).unwrap(), sha256: b_sha };
        assert!(engines.save_good(&b));
        let prev_bin = kept_binary(&prev);
        let main_bin = kept_binary(&main);
        assert_eq!(std::fs::read_to_string(&prev_bin).unwrap(), "binary-A");

        // Corrupt main slot binary (simulates interrupted write / mismatched B binary + stale meta).
        std::fs::write(&main_bin, "corrupt-half-written").unwrap();
        seed_probe(&mut engines, &main_bin, "0.1.0");
        seed_probe(&mut engines, &prev_bin, "0.1.0");

        // previous() must reject corrupt main and select intact prev (A).
        let picked = engines.previous("", "", "").expect("must fall back to intact prev A");
        assert_eq!(picked.path, prev_bin);
        assert_eq!(picked.sha256, a_sha);

        // Legacy meta.json without binSha256 is also rejected cleanly without panicking.
        std::fs::write(main.join("meta.json"), r#"{"version":"0.1.0","stamp":"old","savedAtMs":1}"#).unwrap();
        assert!(verify_slot(&main).is_none());

        // Saving new release C must NOT rotate corrupt main over intact prev (A must remain intact in prev!).
        std::fs::write(&path, "binary-C-fresh").unwrap();
        let c_sha = sha256_file(&path).unwrap();
        let c = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: file_stamp(&path).unwrap(), sha256: c_sha.clone() };
        assert!(engines.save_good(&c));
        assert_eq!(std::fs::read_to_string(&prev_bin).unwrap(), "binary-A", "intact prev slot must not be overwritten by corrupt main");
        assert_eq!(verify_slot(&prev).unwrap().bin_sha256, a_sha);
        assert_eq!(verify_slot(&main).unwrap().bin_sha256, c_sha);

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn stale_breaker_pinned_to_missing_or_corrupt_main_degrades_to_intact_prev() {
        let base = release("degrade-to-prev");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        let path = pion_in(&app);
        let main = run.join(LAST_GOOD_DIR);
        let prev = run.join(LAST_GOOD_PREV_DIR);

        let mut engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only: true, ..Default::default() };

        // Save A -> prev, B -> main.
        std::fs::write(&path, "binary-A-good").unwrap();
        let a_sha = sha256_file(&path).unwrap();
        let a = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: file_stamp(&path).unwrap(), sha256: a_sha.clone() };
        assert!(engines.save_good(&a));

        std::fs::write(&path, "binary-B-good-2").unwrap();
        let b_sha = sha256_file(&path).unwrap();
        let b = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: file_stamp(&path).unwrap(), sha256: b_sha.clone() };
        assert!(engines.save_good(&b));

        // Now release is crashing C, and breaker was pinned to fallback B (in main).
        std::fs::write(&path, "binary-C-crashes!!").unwrap();
        let c_stamp = file_stamp(&path).unwrap();
        let c_sha = sha256_file(&path).unwrap();
        let breaker_rec = json!({
            "trippedAtMs": 1,
            "pionStamp": c_stamp,
            "pionSha256": c_sha,
            "pionVersion": "0.1.0",
            "fallbackEngine": "pion-prev",
            "fallbackPionVersion": "0.1.0",
            "fallbackPionStamp": b.stamp,
            "fallbackPionSha256": b_sha,
            "reason": "three crashes within 900 seconds",
            "crashes": [],
        });
        std::fs::write(&engines.file, breaker_rec.to_string()).unwrap();

        // Corrupt/delete main slot B while prev slot A remains intact.
        std::fs::write(kept_binary(&main), "corrupted-B").unwrap();
        let prev_bin = kept_binary(&prev);
        seed_probe(&mut engines, &prev_bin, "0.1.0");
        let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };

        // 1. With crashing C present: breaker must degrade from corrupt B to intact prev A and rebind breaker file.
        let selected = engines.select(&opts).expect("must degrade to intact prev A").unwrap();
        assert_eq!(selected.kind, EngineKind::PionPrev);
        assert_eq!(selected.path, prev_bin);
        assert_eq!(selected.sha256, a_sha);
        let rebound: Value = serde_json::from_slice(&std::fs::read(&engines.file).unwrap()).unwrap();
        assert_eq!(rebound["fallbackPionSha256"], a_sha);

        // 2. Also when release C is missing and breaker is still pinned to missing B: must degrade to intact prev A.
        std::fs::write(&engines.file, breaker_rec.to_string()).unwrap();
        std::fs::remove_file(&path).unwrap();
        let mut fresh = Engines::default();
        seed_probe(&mut fresh, &prev_bin, "0.1.0");
        let selected_missing = fresh.select(&opts).expect("must degrade to prev A when release is missing").unwrap();
        assert_eq!(selected_missing.kind, EngineKind::PionPrev);
        assert_eq!(selected_missing.path, prev_bin);
        assert_eq!(selected_missing.sha256, a_sha);

        // 3. Rebinding after an unpersisted breaker (stale unrelated `D -> node` left on disk):
        // rebind_breaker_fallback must write full `C -> A` with `fallbackEngine: "pion-prev"` and never read back `D`.
        std::fs::write(&path, "binary-C-crashes!!").unwrap();
        let stale_d = json!({
            "trippedAtMs": 999,
            "pionStamp": "d-stamp",
            "pionSha256": "d-sha",
            "pionVersion": "0.9.9",
            "fallbackEngine": "node",
            "reason": "old D",
            "crashes": [{"atMs": 999, "pid": 1, "how": "exited with 1"}],
        });
        std::fs::write(&engines.file, stale_d.to_string()).unwrap();
        engines.breaker = Some(BreakerRecord {
            pion_stamp: c_stamp.clone(),
            pion_sha256: c_sha.clone(),
            pion_version: "0.1.0".into(),
            fallback_engine: "pion-prev".into(),
            fallback_pion_version: "0.1.0".into(),
            fallback_pion_stamp: b.stamp.clone(),
            fallback_pion_sha256: b_sha.clone(),
        });
        engines.breaker_durable = false;

        let rebound_sel = engines.select(&opts).expect("unpersisted C->B must degrade to A and overwrite stale D").unwrap();
        assert_eq!(rebound_sel.kind, EngineKind::PionPrev);
        assert_eq!(rebound_sel.sha256, a_sha);
        assert!(engines.breaker_durable);
        let rewritten: Value = serde_json::from_slice(&std::fs::read(&engines.file).unwrap()).unwrap();
        assert_eq!(rewritten["fallbackEngine"], "pion-prev");
        assert_eq!(rewritten["pionSha256"], c_sha);
        assert_eq!(rewritten["pionStamp"], c_stamp);
        assert_eq!(rewritten["fallbackPionSha256"], a_sha);
        assert_ne!(rewritten["pionSha256"], "d-sha");
        // Subsequent select reads the rewritten C->A disk breaker cleanly (never D).
        let next_sel = engines.select(&opts).expect("subsequent select keeps C->A").unwrap();
        assert_eq!(next_sel.kind, EngineKind::PionPrev);
        assert_eq!(next_sel.sha256, a_sha);

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn equal_length_same_mtime_replacement_unlocks_breaker_and_chmod_minus_x_falls_back_to_same_hash_snapshot() {
        use std::os::unix::fs::PermissionsExt;
        let base = release("hash-unlock-and-chmod");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        let path = pion_in(&app);

        // 1. Probe A, save snapshot A on the SAME Engines instance, then remove execute bit (`chmod -x`) on release A.
        let script_a = "#!/bin/sh\necho comma-station-pion 0.1.0 roles:full commands:run\n# build=AAAA\n";
        std::fs::write(&path, script_a).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let a_sha = sha256_file(&path).unwrap();
        let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };
        let mut engines = Engines::default();
        let a = engines.select(&opts).expect("initial select A").unwrap();
        assert_eq!(a.kind, EngineKind::Pion);
        assert_eq!(a.sha256, a_sha);
        assert!(engines.save_good(&a));

        // Hot-restart on the SAME `engines` instance after `chmod -x` (mode is in file_stamp + invalidate_probe):
        // must NOT return stale cached probe for release A; must fall back to healthy executable snapshot A!
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let hot_selected = engines.select(&opts).expect("hot restart after chmod -x must fall back to snapshot A").unwrap();
        assert_eq!(hot_selected.kind, EngineKind::PionPrev);
        assert_eq!(hot_selected.sha256, a_sha);
        assert!(!run.join("engine-circuit-breaker.json").exists());

        // Also verify `invalidate_probe` clears cached probe explicitly (covers Windows ACL / AV spawn failures).
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let _ = engines.select(&opts).unwrap();
        assert!(engines.probes.contains_key(&path));
        engines.invalidate_probe(&path);
        assert!(!engines.probes.contains_key(&path));

        // 2. Replace with crashing build B (same hardcoded version 0.1.0, exact same byte length as C), trip breaker to A.
        let script_b = "#!/bin/sh\necho comma-station-pion 0.1.0 roles:full commands:run\n# build=BBBB\n";
        let script_c = "#!/bin/sh\necho comma-station-pion 0.1.0 roles:full commands:run\n# build=CCCC\n";
        assert_eq!(script_b.len(), script_c.len());
        std::fs::write(&path, script_b).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let b_stamp = file_stamp(&path).unwrap();
        let b_sha = sha256_file(&path).unwrap();
        let b_mtime = std::fs::metadata(&path).unwrap().modified().unwrap();
        let b = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.0".into(), stamp: b_stamp.clone(), sha256: b_sha.clone() };
        for pid in 1..=3 {
            engines.started(pid, Some(b.clone()));
            let action = engines.ended(pid, true, "exited with 1");
            assert_eq!(action, if pid == 3 { ExitAction::SwitchFallback } else { ExitAction::Normal });
        }
        assert_eq!(engines.select(&opts).unwrap().unwrap().kind, EngineKind::PionPrev);

        // Overwrite B with C preserving exact byte length, mode, AND exact mtime (so file_stamp is identical!):
        // content SHA-256 differs, so breaker MUST unlock immediately and select release C!
        std::fs::write(&path, script_c).unwrap();
        std::fs::File::options().write(true).open(&path).unwrap().set_modified(b_mtime).unwrap();
        assert_eq!(file_stamp(&path).unwrap(), b_stamp, "test requires identical stamp (path:mtime:len:mode)");
        let c_sha = sha256_file(&path).unwrap();
        assert_ne!(b_sha, c_sha);

        let unlocked = engines.select(&opts).expect("equal-length same-mtime new build C must unlock breaker").unwrap();
        assert_eq!(unlocked.kind, EngineKind::Pion);
        assert_eq!(unlocked.sha256, c_sha);
        assert!(!engines.file.exists(), "breaker file must be cleared when new content hash C is detected");

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn unwritable_breaker_preserves_in_memory_latch_for_dual_and_pion_only() {
        for only in [false, true] {
            let base = release(if only { "unwritable-pion-only" } else { "unwritable-dual" });
            let app = base.join("app");
            let data = base.join("data");
            let run = data.join("run");
            std::fs::create_dir_all(app.join("station")).unwrap();
            std::fs::create_dir_all(&run).unwrap();
            if !only {
                std::fs::write(crate::main_js(&app), "// node").unwrap();
                std::fs::write(data.join("config.json"), r#"{"engine":"pion"}"#).unwrap();
            }

            let path = pion_in(&app);
            std::fs::write(&path, "v1-good").unwrap();
            let v1_stamp = file_stamp(&path).unwrap();
            let v1_sha = sha256_file(&path).unwrap();
            let v1 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.1".into(), stamp: v1_stamp.clone(), sha256: v1_sha.clone() };

            // Save v1 to pion-last-good first (while run dir is still writable).
            let mut engines = Engines { data: data.clone(), file: run.join("engine-circuit-breaker.json"), only, ..Default::default() };
            if only {
                assert!(engines.save_good(&v1));
                let kept = kept_binary(&run.join(LAST_GOOD_DIR));
                seed_probe(&mut engines, &kept, "0.1.1");
            }

            // Upgrade release binary to v2 (distinct length).
            std::fs::write(&path, "v2-broken-longer").unwrap();
            let v2_stamp = file_stamp(&path).unwrap();
            let v2_sha = sha256_file(&path).unwrap();
            seed_probe(&mut engines, &path, "0.1.2");

            // Point `self.file` to an unwritable path so `ended()` fails to persist the breaker and keeps it only in memory.
            let missing_parent_file = run.join("missing-subdir/engine-circuit-breaker.json");
            engines.file = missing_parent_file.clone();
            let v2 = Started { kind: EngineKind::Pion, path: path.clone(), version: "0.1.2".into(), stamp: v2_stamp.clone(), sha256: v2_sha.clone() };
            for pid in 1..=3 {
                engines.started(pid, Some(v2.clone()));
                let action = engines.ended(pid, true, "exited with 1");
                let expected = if pid == 3 {
                    if only { ExitAction::SwitchFallback } else { ExitAction::SwitchNow }
                } else {
                    ExitAction::Normal
                };
                assert_eq!(action, expected);
            }
            assert!(!missing_parent_file.exists(), "write_whole failed so file does not exist on disk");
            let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };

            // 1. Real `select(&opts)` with no file at `run/engine-circuit-breaker.json` (NotFound):
            // unpersisted in-memory latch/breaker MUST NOT be cleared.
            if only {
                assert!(!engines.breaker_durable);
                assert!(engines.breaker.is_some());
                let selected = engines.select(&opts).expect("must keep falling back to pion-prev").unwrap();
                assert_eq!(selected.kind, EngineKind::PionPrev);
                assert_eq!(selected.version, "0.1.1");
            } else {
                assert_eq!(engines.latch.as_deref(), Some(v2_sha.as_str()));
                let err = engines.select(&opts).unwrap_err();
                assert_eq!(err.to_string(), "Pion circuit breaker open");
            }

            // 2. Real `select(&opts)` when a stale older breaker file exists on disk:
            // unpersisted in-memory latch/breaker MUST NOT be overwritten by the stale disk record.
            let stale_file = run.join("engine-circuit-breaker.json");
            std::fs::write(
                &stale_file,
                r#"{"trippedAtMs":1,"pionStamp":"stale-old-stamp","pionSha256":"stale-sha","pionVersion":"0.0.1","fallbackEngine":"node","reason":"old","crashes":[]}"#,
            )
            .unwrap();
            if only {
                let selected = engines.select(&opts).expect("stale disk file must not overwrite in-memory breaker").unwrap();
                assert_eq!(selected.kind, EngineKind::PionPrev);
                assert_eq!(selected.version, "0.1.1");
            } else {
                let err = engines.select(&opts).unwrap_err();
                assert_eq!(err.to_string(), "Pion circuit breaker open");
            }
            std::fs::remove_file(&stale_file).unwrap();

            // 3. Blocking the real `run/engine-circuit-breaker.json` path as a non-empty directory.
            std::fs::create_dir_all(&stale_file).unwrap();
            std::fs::write(stale_file.join("keep"), "x").unwrap();
            if only {
                let selected = engines.select(&opts).expect("pion-only must select pion-prev").unwrap();
                assert_eq!(selected.kind, EngineKind::PionPrev);
            } else {
                let err = engines.select(&opts).unwrap_err();
                assert_eq!(err.to_string(), "Pion circuit breaker open");
            }

            std::fs::remove_dir_all(&base).unwrap();
        }
    }

    #[test]
    fn missing_pion_prev_slot_auto_clears_breaker_and_retries_release_unless_strict() {
        let base = release("missing-prev-slot");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();

        let path = pion_in(&app);
        std::fs::write(&path, "v2-release-binary").unwrap();
        let v2_stamp = file_stamp(&path).unwrap();
        let v2_sha = sha256_file(&path).unwrap();

        let breaker_file = run.join("engine-circuit-breaker.json");
        let rec = json!({
            "trippedAtMs": 1,
            "pionStamp": v2_stamp,
            "pionSha256": v2_sha,
            "pionVersion": "0.1.2",
            "fallbackEngine": "pion-prev",
            "fallbackPionVersion": "0.1.1",
            "fallbackPionStamp": "v1-stamp",
            "fallbackPionSha256": "v1-sha",
            "reason": "three crashes within 900 seconds",
            "crashes": [],
        });
        std::fs::write(&breaker_file, rec.to_string()).unwrap();

        // No `pion-last-good` directory exists (e.g., deleted or quarantined).
        let mut engines = Engines { data: data.clone(), file: breaker_file.clone(), only: true, ..Default::default() };
        seed_probe(&mut engines, &path, "0.1.2");
        let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };

        // Non-strict: clears stale breaker and falls back to trying the release binary.
        let selected = engines.select(&opts).expect("must recover by retrying release Pion").unwrap();
        assert_eq!(selected.kind, EngineKind::Pion);
        assert_eq!(selected.version, "0.1.2");
        assert!(!breaker_file.exists(), "stale breaker must be removed when pion-prev slot is gone");
        assert!(engines.breaker.is_none());

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn cold_start_missing_release_pion_falls_back_to_last_good_when_node_is_absent() {
        for use_prev_only in [false, true] {
            let base = release(if use_prev_only { "cold-missing-prev" } else { "cold-missing-main" });
            let app = base.join("app");
            let data = base.join("data");
            let run = data.join("run");
            std::fs::create_dir_all(app.join("station")).unwrap();
            std::fs::create_dir_all(&run).unwrap();

            let slot = run.join(if use_prev_only { LAST_GOOD_PREV_DIR } else { LAST_GOOD_DIR });
            let kept = kept_binary(&slot);
            std::fs::create_dir_all(kept.parent().unwrap()).unwrap();
            std::fs::write(&kept, "v1-good-binary").unwrap();
            let v1_sha = sha256_file(&kept).unwrap();
            std::fs::write(
                slot.join("meta.json"),
                json!({"version": "0.1.1", "stamp": "v1-stamp", "binSha256": v1_sha, "buildSha256": "", "savedAtMs": 1}).to_string(),
            )
            .unwrap();

            // Fresh launcher (`only: false`), no `station/main.js`, no `station/comma-station-pion`, no breaker file.
            let mut engines = Engines::default();
            seed_probe(&mut engines, &kept, "0.1.1");
            let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };

            let selected = engines.select(&opts).expect("cold start must fall back to saved pion-last-good").unwrap();
            assert!(engines.only, "missing release binary with saved last-known-good must stay pion-only");
            assert_eq!(selected.kind, EngineKind::PionPrev);
            assert_eq!(selected.path, kept);
            assert_eq!(selected.version, "0.1.1");
            assert!(!run.join("engine-circuit-breaker.json").exists(), "cold-start missing binary must not persist a breaker");

            // Dual-engine release (`station/main.js` present) with saved last-known-good still stays dual-engine.
            std::fs::write(crate::main_js(&app), "// node").unwrap();
            let mut dual = Engines::default();
            seed_probe(&mut dual, &kept, "0.1.1");
            std::fs::write(data.join("config.json"), r#"{"engine":"node"}"#).unwrap();
            assert!(dual.select(&opts).unwrap().is_none());
            assert!(!dual.only);

            std::fs::remove_dir_all(&base).unwrap();
        }
    }

    #[test]
    fn dual_engine_stable_pion_saves_last_good_without_affecting_node_breaker() {
        let base = release("dual-save-lkg");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        std::fs::write(crate::main_js(&app), "// node").unwrap();
        std::fs::write(data.join("config.json"), r#"{"engine":"pion"}"#).unwrap();
        std::fs::write(app.join("BUILD"), "100\n").unwrap();

        let path = pion_in(&app);
        std::fs::write(&path, "v1-dual-good").unwrap();
        let v1_stamp = file_stamp(&path).unwrap();
        let v1_sha = sha256_file(&path).unwrap();

        let mut engines = Engines::default();
        seed_probe(&mut engines, &path, "0.1.100");
        let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };

        let selected = engines.select(&opts).unwrap().expect("dual-engine selects requested Pion");
        assert!(!engines.only);
        assert_eq!(selected.kind, EngineKind::Pion);
        engines.started(101, Some(selected));
        assert!(engines.stable(101), "dual-engine stable Pion must save pion-last-good");

        let main_slot = run.join(LAST_GOOD_DIR);
        let meta: Value = serde_json::from_slice(&std::fs::read(main_slot.join("meta.json")).unwrap()).unwrap();
        assert_eq!(meta["version"], "0.1.100");
        assert_eq!(meta["stamp"], v1_stamp);
        assert_eq!(meta["binSha256"], v1_sha);
        assert_eq!(meta["buildSha256"], sha256_bytes(b"100\n"));
        assert_eq!(std::fs::read_to_string(kept_binary(&main_slot)).unwrap(), "v1-dual-good");
        assert_eq!(std::fs::read_to_string(main_slot.join("BUILD")).unwrap(), "100\n");

        // Node pids (not tracked in `running`) remain a no-op in `stable()`.
        assert!(engines.stable(999));

        // 3 crashes of v2 in dual-engine mode still trip the breaker to Node, never pion-prev.
        std::fs::write(&path, "v2-dual-broken-longer").unwrap();
        seed_probe(&mut engines, &path, "0.1.200");
        let v2 = engines.select(&opts).unwrap().unwrap();
        for pid in 201..=203 {
            engines.started(pid, Some(v2.clone()));
            let action = engines.ended(pid, true, "exited with 1");
            assert_eq!(action, if pid == 203 { ExitAction::SwitchNow } else { ExitAction::Normal });
        }
        let rec: Value = serde_json::from_slice(&std::fs::read(&engines.file).unwrap()).unwrap();
        assert_eq!(rec["fallbackEngine"], "node");
        assert_eq!(engines.select(&opts).unwrap_err().to_string(), "Pion circuit breaker open");

        // Dual-engine contract: deleting engine-circuit-breaker.json externally does NOT unlock in-memory latch.
        std::fs::remove_file(&engines.file).unwrap();
        assert_eq!(engines.select(&opts).unwrap_err().to_string(), "Pion circuit breaker open");

        std::fs::remove_dir_all(&base).unwrap();
    }

    #[test]
    fn legacy_three_part_pion_stamp_breaker_is_honored_and_preserved_for_compat() {
        let base = release("legacy-3part-stamp");
        let app = base.join("app");
        let data = base.join("data");
        let run = data.join("run");
        std::fs::create_dir_all(app.join("station")).unwrap();
        std::fs::create_dir_all(&run).unwrap();
        std::fs::write(crate::main_js(&app), "// node").unwrap();
        std::fs::write(data.join("config.json"), r#"{"engine":"pion"}"#).unwrap();

        let path = pion_in(&app);
        std::fs::write(&path, "legacy-v1").unwrap();
        let meta = path.metadata().unwrap();
        let nanos = meta.modified().unwrap().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let legacy_3part_stamp = format!("{}:{}:{}", path.display(), nanos, meta.len());
        assert_eq!(file_stamp(&path).unwrap(), legacy_3part_stamp, "file_stamp must stay exact 3-part format");

        // 1. Legacy origin/main breaker file (3-part pionStamp, no pionSha256, fallbackEngine: "node"):
        // cold-starting new launcher in dual-engine mode must honor it immediately and keep Node.
        let breaker_file = run.join("engine-circuit-breaker.json");
        std::fs::write(
            &breaker_file,
            json!({
                "trippedAtMs": 1,
                "pionStamp": legacy_3part_stamp,
                "pionVersion": "0.1.0",
                "fallbackEngine": "node",
                "reason": "three crashes within 900 seconds",
                "crashes": [],
            })
            .to_string(),
        )
        .unwrap();
        let opts = Options { data: data.clone(), app: app.clone(), port: 0, named: false, with_parent: false, rest: vec![] };
        let mut cold = Engines::default();
        assert_eq!(cold.select(&opts).unwrap_err().to_string(), "Pion circuit breaker open");

        // 2. New breaker written by this launcher also preserves the exact 3-part pionStamp format for older launchers.
        std::fs::remove_file(&breaker_file).unwrap();
        let mut fresh = Engines::default();
        seed_probe(&mut fresh, &path, "0.1.0");
        let started = fresh.select(&opts).unwrap().unwrap();
        for pid in 1..=3 {
            fresh.started(pid, Some(started.clone()));
            let action = fresh.ended(pid, true, "exited with 1");
            assert_eq!(action, if pid == 3 { ExitAction::SwitchNow } else { ExitAction::Normal });
        }
        let written: Value = serde_json::from_slice(&std::fs::read(&breaker_file).unwrap()).unwrap();
        assert_eq!(written["pionStamp"], legacy_3part_stamp);
        assert_eq!(written["fallbackEngine"], "node");

        std::fs::remove_dir_all(&base).unwrap();
    }
}
