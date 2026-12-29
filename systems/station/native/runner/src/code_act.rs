//! `comma-runner --code-act`: executes one isolated Code-Act JavaScript script inside an embedded
//! QuickJS-NG (`v0.19.0`, pure C11 without `quickjs-libc`) runtime over JSON-lines stdin/stdout.
//!
//! Wire protocol is 100% compatible with `systems/station/src/connector/code-act.ts`:
//! - Parent -> child: `{"type":"init","mode":"browser"|"computer_use","code":"...","timeoutMs":30000,"helpText":"..."}`
//! - Child -> parent: `{"type":"rpc","id":1,"kind":"browser"|"cua",...}`
//! - Parent -> child: `{"type":"rpc_res","id":1,"ok":true,"value":...}` or `{"type":"rpc_res","id":1,"ok":false,"error":"..."}`
//! - Child -> parent: `{"type":"log","line":"..."}`
//! - Child -> parent: `{"type":"done","ok":true,"result":...,"truncated"?:true}` or `{"type":"done","ok":false,"error":"..."}`

use std::cmp::Reverse;
use std::collections::BinaryHeap;
use std::ffi::{c_char, c_int, c_void};
use std::io::{self, BufRead, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

const VM_SETUP_SOURCE: &str = include_str!("../code-act/vm_setup.js");

const CODE_ACT_MEMORY_LIMIT_BYTES: usize = 64 * 1024 * 1024;
const CODE_ACT_STACK_LIMIT_BYTES: usize = 1024 * 1024;
const CODE_ACT_THREAD_STACK_BYTES: usize = 4 * 1024 * 1024;
const CODE_ACT_DEFAULT_TIMEOUT_MS: u64 = 30_000;
const CODE_ACT_MIN_TIMEOUT_MS: u64 = 10;
const CODE_ACT_MAX_TIMEOUT_MS: u64 = 110_000;
const CODE_ACT_MAX_CODE_BYTES: usize = 128 * 1024;
const CODE_ACT_MAX_OUTPUT_BYTES: usize = 256 * 1024;
const CODE_ACT_ENVELOPE_SLACK_BYTES: usize = 256;
const CODE_ACT_MAX_LOG_LINES: usize = 200;
const CODE_ACT_MAX_LOG_CHARS: usize = 2000;

#[repr(C)]
struct QcaEngine {
    _private: [u8; 0],
}

#[repr(C)]
struct QcaHost {
    rpc: unsafe extern "C" fn(*mut c_void, *const c_char, usize) -> u64,
    log: unsafe extern "C" fn(*mut c_void, *const c_char, usize),
    sleep: unsafe extern "C" fn(*mut c_void, u32) -> u64,
    interrupt: unsafe extern "C" fn(*mut c_void) -> c_int,
    opaque: *mut c_void,
}

unsafe extern "C" {
    fn qca_create(mem_limit: usize, stack_limit: usize, host: *const QcaHost) -> *mut QcaEngine;
    fn qca_destroy(eng: *mut QcaEngine);
    fn qca_setup(
        eng: *mut QcaEngine,
        setup_src: *const c_char,
        setup_len: usize,
        mode: *const c_char,
        mode_len: usize,
        help: *const c_char,
        help_len: usize,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
    ) -> c_int;
    fn qca_start_script(
        eng: *mut QcaEngine,
        wrapped_src: *const c_char,
        wrapped_len: usize,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_execute_pending_job(
        eng: *mut QcaEngine,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_top_promise_state(eng: *mut QcaEngine) -> c_int;
    fn qca_take_result(
        eng: *mut QcaEngine,
        json_out: *mut *mut c_char,
        json_len: *mut usize,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_take_rejection(
        eng: *mut QcaEngine,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_resolve_rpc(
        eng: *mut QcaEngine,
        id: u64,
        json: *const c_char,
        len: usize,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_resolve_timer(
        eng: *mut QcaEngine,
        id: u64,
        err_out: *mut *mut c_char,
        err_len: *mut usize,
        is_oom_out: *mut c_int,
        is_interrupted_out: *mut c_int,
    ) -> c_int;
    fn qca_free_buf(ptr: *mut c_char);
}

struct Engine {
    raw: *mut QcaEngine,
}

impl Drop for Engine {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { qca_destroy(self.raw) };
        }
    }
}

enum StdinEvent {
    Line(String),
    Eof,
}

struct HostState {
    next_rpc_id: u64,
    next_timer_id: u64,
    pending_rpcs: usize,
    logs_emitted: usize,
    timers: BinaryHeap<Reverse<(Instant, u64)>>,
    deadline: Instant,
    timeout_ms: u64,
    timed_out: AtomicBool,
    stdout_broken: bool,
}

impl HostState {
    fn new(timeout_ms: u64) -> Self {
        Self {
            next_rpc_id: 1,
            next_timer_id: 1,
            pending_rpcs: 0,
            logs_emitted: 0,
            timers: BinaryHeap::new(),
            deadline: Instant::now() + Duration::from_millis(timeout_ms),
            timeout_ms,
            timed_out: AtomicBool::new(false),
            stdout_broken: false,
        }
    }

    fn is_timed_out(&self) -> bool {
        self.timed_out.load(Ordering::Relaxed)
    }

    fn check_timeout(&self) -> bool {
        if self.timed_out.load(Ordering::Relaxed) || Instant::now() >= self.deadline {
            self.timed_out.store(true, Ordering::Relaxed);
            true
        } else {
            false
        }
    }
}

fn write_raw_line(line: &str) -> io::Result<()> {
    let mut out = io::stdout().lock();
    out.write_all(line.as_bytes())?;
    out.write_all(b"\n")?;
    out.flush()
}

fn write_json_line(value: &Value) -> io::Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, value)?;
    out.write_all(b"\n")?;
    out.flush()
}

/// Scans a JSON string literal starting at `bytes[start] == b'"'` and returns the index
/// immediately after its closing `'"'`.
fn scan_json_string(bytes: &[u8], start: usize) -> Option<usize> {
    if bytes.get(start) != Some(&b'"') {
        return None;
    }
    let mut i = start + 1;
    while i < bytes.len() {
        match bytes[i] {
            b'\\' => {
                i += 2;
                if i > bytes.len() {
                    return None;
                }
            }
            b'"' => return Some(i + 1),
            0x00..=0x1f => return None,
            _ => i += 1,
        }
    }
    None
}

fn skip_json_ws(bytes: &[u8], mut i: usize) -> usize {
    while i < bytes.len() && matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n') {
        i += 1;
    }
    i
}

/// Iteratively skips one JSON value starting at `start` (arbitrary nesting depth, O(1) stack)
/// and returns the index immediately after the value.
fn scan_json_value(bytes: &[u8], start: usize) -> Option<usize> {
    let first = *bytes.get(start)?;
    match first {
        b'"' => scan_json_string(bytes, start),
        b'{' | b'[' => {
            let mut i = start;
            let mut depth = 0usize;
            while i < bytes.len() {
                match bytes[i] {
                    b'"' => {
                        i = scan_json_string(bytes, i)?;
                    }
                    b'{' | b'[' => {
                        depth += 1;
                        i += 1;
                    }
                    b'}' | b']' => {
                        depth = depth.checked_sub(1)?;
                        i += 1;
                        if depth == 0 {
                            return Some(i);
                        }
                    }
                    _ => i += 1,
                }
            }
            None
        }
        _ => {
            let mut i = start;
            while i < bytes.len()
                && !matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n' | b',' | b'}' | b']')
            {
                i += 1;
            }
            if i > start { Some(i) } else { None }
        }
    }
}

/// Splits a top-level JSON object into `(raw_key_token, raw_value_slice)` pairs in original
/// insertion order without recursing into nested payloads (immune to serde_json's 128-depth
/// recursion limit and BTreeMap key sorting).
fn split_json_object_fields(input: &str) -> Option<Vec<(&str, &str)>> {
    let bytes = input.as_bytes();
    let mut i = skip_json_ws(bytes, 0);
    if bytes.get(i) != Some(&b'{') {
        return None;
    }
    i = skip_json_ws(bytes, i + 1);
    let mut fields = Vec::new();
    if bytes.get(i) == Some(&b'}') {
        i = skip_json_ws(bytes, i + 1);
        return if i == bytes.len() { Some(fields) } else { None };
    }
    loop {
        let key_start = i;
        let key_end = scan_json_string(bytes, key_start)?;
        i = skip_json_ws(bytes, key_end);
        if bytes.get(i) != Some(&b':') {
            return None;
        }
        i = skip_json_ws(bytes, i + 1);
        let val_start = i;
        let val_end = scan_json_value(bytes, val_start)?;
        fields.push((&input[key_start..key_end], &input[val_start..val_end]));
        i = skip_json_ws(bytes, val_end);
        match bytes.get(i) {
            Some(&b',') => {
                i = skip_json_ws(bytes, i + 1);
            }
            Some(&b'}') => {
                i = skip_json_ws(bytes, i + 1);
                return if i == bytes.len() { Some(fields) } else { None };
            }
            _ => return None,
        }
    }
}

fn decode_json_string(raw_token: &str) -> Option<String> {
    serde_json::from_str::<String>(raw_token).ok()
}

fn emit_done_error(error: &str) -> i32 {
    if write_json_line(&json!({ "type": "done", "ok": false, "error": error })).is_ok() {
        0
    } else {
        1
    }
}

fn emit_done_ok_envelope(envelope_json: &str) -> i32 {
    // Match Node CHILD_BOOTSTRAP finishChild(): only truncate in child when the full JSON-line
    // envelope exceeds CODE_ACT_MAX_OUTPUT_BYTES + 256 so boundary payloads (e.g. wide_text) flow
    // identically to the parent sanitizer, and never parse user payloads through serde_json::Value
    // (preserving arbitrary nesting depth and exact object key insertion order).
    const DONE_PREFIX: &str = r#"{"type":"done","ok":true,"result":"#;

    if envelope_json.len() > CODE_ACT_MAX_OUTPUT_BYTES + CODE_ACT_ENVELOPE_SLACK_BYTES {
        let raw_json = envelope_json
            .strip_prefix(DONE_PREFIX)
            .and_then(|s| s.strip_suffix('}'))
            .unwrap_or(envelope_json);
        let raw_bytes = raw_json.len();
        let max_prefix = CODE_ACT_MAX_OUTPUT_BYTES.saturating_sub(64);
        let prefix = truncate_utf8_prefix(raw_json, max_prefix);
        let truncated_value = format!("{prefix}... [truncated {raw_bytes} bytes]");
        let msg = json!({
            "type": "done",
            "ok": true,
            "truncated": true,
            "result": truncated_value,
        });
        return if write_json_line(&msg).is_ok() { 0 } else { 1 };
    }

    if write_raw_line(envelope_json).is_ok() { 0 } else { 1 }
}

fn truncate_utf8_prefix(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

fn take_c_string(ptr: *mut c_char, len: usize) -> String {
    if ptr.is_null() {
        return String::new();
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr as *const u8, len) };
    let text = String::from_utf8_lossy(bytes).into_owned();
    unsafe { qca_free_buf(ptr) };
    text
}

fn normalize_error(
    host: &HostState,
    raw_err: String,
    is_oom: bool,
    is_interrupted: bool,
) -> String {
    if host.is_timed_out() || is_interrupted {
        return format!("Code-Act script timed out after {}ms", host.timeout_ms);
    }
    if is_oom {
        return "Code-Act memory limit exceeded (out of memory)".to_string();
    }
    if raw_err.is_empty() {
        return "Code-Act script failed".to_string();
    }
    raw_err
}

unsafe extern "C" fn host_rpc(opaque: *mut c_void, req_ptr: *const c_char, req_len: usize) -> u64 {
    let host = unsafe { &mut *(opaque as *mut HostState) };
    let bytes = if req_len == 0 || req_ptr.is_null() {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(req_ptr as *const u8, req_len) }
    };
    let Ok(req_str) = std::str::from_utf8(bytes) else {
        return 0;
    };
    let Some(fields) = split_json_object_fields(req_str) else {
        return 0;
    };
    let id = host.next_rpc_id;
    host.next_rpc_id = host.next_rpc_id.saturating_add(1);

    let mut line = String::with_capacity(req_str.len() + 32);
    line.push_str(r#"{"type":"rpc","id":"#);
    line.push_str(&id.to_string());
    for (raw_key, raw_val) in fields {
        let Some(key_name) = decode_json_string(raw_key) else {
            return 0;
        };
        if key_name == "type" || key_name == "id" {
            continue;
        }
        line.push(',');
        line.push_str(raw_key);
        line.push(':');
        line.push_str(raw_val);
    }
    line.push('}');

    if write_raw_line(&line).is_err() {
        host.stdout_broken = true;
        return 0;
    }
    host.pending_rpcs += 1;
    id
}

unsafe extern "C" fn host_log(opaque: *mut c_void, line_ptr: *const c_char, line_len: usize) {
    let host = unsafe { &mut *(opaque as *mut HostState) };
    if host.logs_emitted >= CODE_ACT_MAX_LOG_LINES || host.stdout_broken {
        return;
    }
    let bytes = if line_len == 0 || line_ptr.is_null() {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(line_ptr as *const u8, line_len) }
    };
    let text = String::from_utf8_lossy(bytes);
    let clipped: String = text.chars().take(CODE_ACT_MAX_LOG_CHARS).collect();
    host.logs_emitted += 1;
    if write_json_line(&json!({ "type": "log", "line": clipped })).is_err() {
        host.stdout_broken = true;
    }
}

unsafe extern "C" fn host_sleep(opaque: *mut c_void, ms: u32) -> u64 {
    let host = unsafe { &mut *(opaque as *mut HostState) };
    let id = host.next_timer_id;
    host.next_timer_id = host.next_timer_id.saturating_add(1);
    let clamped = ms.min(5000) as u64;
    let fire_at = Instant::now() + Duration::from_millis(clamped);
    host.timers.push(Reverse((fire_at, id)));
    id
}

unsafe extern "C" fn host_interrupt(opaque: *mut c_void) -> c_int {
    let host = unsafe { &mut *(opaque as *mut HostState) };
    if host.check_timeout() { 1 } else { 0 }
}

fn clamp_timeout(value: Option<&Value>) -> u64 {
    let Some(v) = value else {
        return CODE_ACT_DEFAULT_TIMEOUT_MS;
    };
    if let Some(n) = v.as_u64() {
        return n.clamp(CODE_ACT_MIN_TIMEOUT_MS, CODE_ACT_MAX_TIMEOUT_MS);
    }
    if let Some(f) = v.as_f64()
        && f.is_finite()
    {
        if f <= CODE_ACT_MIN_TIMEOUT_MS as f64 {
            return CODE_ACT_MIN_TIMEOUT_MS;
        }
        if f >= CODE_ACT_MAX_TIMEOUT_MS as f64 {
            return CODE_ACT_MAX_TIMEOUT_MS;
        }
        return (f.floor() as u64).clamp(CODE_ACT_MIN_TIMEOUT_MS, CODE_ACT_MAX_TIMEOUT_MS);
    }
    CODE_ACT_DEFAULT_TIMEOUT_MS
}

fn handle_rpc_response(
    engine: &Engine,
    host: &mut HostState,
    line: &str,
) -> Result<bool, (String, bool, bool)> {
    let Some(fields) = split_json_object_fields(line) else {
        return Ok(false);
    };
    let mut msg_type: Option<String> = None;
    let mut rpc_id: Option<u64> = None;
    let mut ok = false;
    let mut value_raw: Option<&str> = None;
    let mut error_raw: Option<&str> = None;

    for (raw_key, raw_val) in fields {
        let Some(key) = decode_json_string(raw_key) else {
            return Ok(false);
        };
        match key.as_str() {
            "type" => msg_type = decode_json_string(raw_val),
            "id" => rpc_id = raw_val.parse::<u64>().ok(),
            "ok" => ok = raw_val == "true",
            "value" => value_raw = Some(raw_val),
            "error" => error_raw = Some(raw_val),
            _ => {}
        }
    }

    if msg_type.as_deref() != Some("rpc_res") {
        return Ok(false);
    }
    let Some(id) = rpc_id else {
        return Ok(false);
    };

    let payload = if ok {
        match value_raw {
            Some(v) => format!(r#"{{"ok":true,"value":{v}}}"#),
            None => r#"{"ok":true}"#.to_string(),
        }
    } else {
        match error_raw {
            Some(e) => format!(r#"{{"ok":false,"error":{e}}}"#),
            None => r#"{"ok":false}"#.to_string(),
        }
    };

    let mut err_ptr: *mut c_char = std::ptr::null_mut();
    let mut err_len: usize = 0;
    let mut is_oom: c_int = 0;
    let mut is_interrupted: c_int = 0;
    let rc = unsafe {
        qca_resolve_rpc(
            engine.raw,
            id,
            payload.as_ptr() as *const c_char,
            payload.len(),
            &mut err_ptr,
            &mut err_len,
            &mut is_oom,
            &mut is_interrupted,
        )
    };
    if rc < 0 {
        host.pending_rpcs = host.pending_rpcs.saturating_sub(1);
        return Err((take_c_string(err_ptr, err_len), is_oom != 0, is_interrupted != 0));
    }
    if rc > 0 {
        host.pending_rpcs = host.pending_rpcs.saturating_sub(1);
        return Ok(true);
    }
    Ok(false)
}

fn spawn_stdin_reader() -> Receiver<StdinEvent> {
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let stdin = io::stdin();
        let mut reader = io::BufReader::new(stdin.lock());
        let mut line = String::new();
        loop {
            line.clear();
            match reader.read_line(&mut line) {
                Ok(0) => {
                    let _ = tx.send(StdinEvent::Eof);
                    break;
                }
                Ok(_) => {
                    let trimmed = line.trim_end_matches(['\r', '\n']).to_string();
                    if tx.send(StdinEvent::Line(trimmed)).is_err() {
                        break;
                    }
                }
                Err(_) => {
                    let _ = tx.send(StdinEvent::Eof);
                    break;
                }
            }
        }
    });
    rx
}

fn run_session(rx: Receiver<StdinEvent>) -> i32 {
    let init_msg = loop {
        match rx.recv() {
            Ok(StdinEvent::Line(line)) => {
                if line.trim().is_empty() {
                    continue;
                }
                let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if msg.get("type").and_then(Value::as_str) == Some("init") {
                    break msg;
                }
            }
            Ok(StdinEvent::Eof) | Err(_) => return 2,
        }
    };

    let mode = match init_msg.get("mode").and_then(Value::as_str) {
        Some("browser") => "browser",
        Some("computer_use") => "computer_use",
        _ => return emit_done_error("Invalid Code-Act mode"),
    };
    let code = init_msg.get("code").and_then(Value::as_str).unwrap_or("");
    if code.trim().is_empty() {
        return emit_done_error("'code' must be a non-empty JavaScript string");
    }
    if code.len() > CODE_ACT_MAX_CODE_BYTES {
        return emit_done_error(&format!("'code' exceeds {CODE_ACT_MAX_CODE_BYTES} byte limit"));
    }
    let help_text = init_msg.get("helpText").and_then(Value::as_str).unwrap_or("");
    let timeout_ms = clamp_timeout(init_msg.get("timeoutMs"));

    let mut host = Box::new(HostState::new(timeout_ms));
    let c_host = QcaHost {
        rpc: host_rpc,
        log: host_log,
        sleep: host_sleep,
        interrupt: host_interrupt,
        opaque: (&mut *host as *mut HostState) as *mut c_void,
    };

    let raw = unsafe { qca_create(CODE_ACT_MEMORY_LIMIT_BYTES, CODE_ACT_STACK_LIMIT_BYTES, &c_host) };
    if raw.is_null() {
        return emit_done_error("Code-Act sandbox failed to initialize QuickJS-NG runtime");
    }
    let engine = Engine { raw };

    let mut err_ptr: *mut c_char = std::ptr::null_mut();
    let mut err_len: usize = 0;
    let setup_rc = unsafe {
        qca_setup(
            engine.raw,
            VM_SETUP_SOURCE.as_ptr() as *const c_char,
            VM_SETUP_SOURCE.len(),
            mode.as_ptr() as *const c_char,
            mode.len(),
            help_text.as_ptr() as *const c_char,
            help_text.len(),
            &mut err_ptr,
            &mut err_len,
        )
    };
    if setup_rc < 0 {
        let msg = take_c_string(err_ptr, err_len);
        return emit_done_error(&format!("Sandbox setup failed: {msg}"));
    }

    let wrapped = format!("(async () => {{ {code}\n}})()");
    let mut is_oom: c_int = 0;
    let mut is_interrupted: c_int = 0;
    let start_rc = unsafe {
        qca_start_script(
            engine.raw,
            wrapped.as_ptr() as *const c_char,
            wrapped.len(),
            &mut err_ptr,
            &mut err_len,
            &mut is_oom,
            &mut is_interrupted,
        )
    };
    if start_rc < 0 {
        let msg = normalize_error(
            &host,
            take_c_string(err_ptr, err_len),
            is_oom != 0,
            is_interrupted != 0,
        );
        return emit_done_error(&msg);
    }

    let mut stdin_eof = false;
    loop {
        if host.stdout_broken {
            return 1;
        }
        if host.check_timeout() {
            return emit_done_error(&format!("Code-Act script timed out after {timeout_ms}ms"));
        }

        // Drain all ready QuickJS microtasks while guarding against microtask storms.
        loop {
            if host.check_timeout() {
                return emit_done_error(&format!("Code-Act script timed out after {timeout_ms}ms"));
            }
            let mut job_err: *mut c_char = std::ptr::null_mut();
            let mut job_err_len: usize = 0;
            let mut job_oom: c_int = 0;
            let mut job_interrupted: c_int = 0;
            let step = unsafe {
                qca_execute_pending_job(
                    engine.raw,
                    &mut job_err,
                    &mut job_err_len,
                    &mut job_oom,
                    &mut job_interrupted,
                )
            };
            if step < 0 {
                let msg = normalize_error(
                    &host,
                    take_c_string(job_err, job_err_len),
                    job_oom != 0,
                    job_interrupted != 0,
                );
                return emit_done_error(&msg);
            }
            if step == 0 {
                break;
            }
        }

        // Inspect top-level async IIFE settlement.
        match unsafe { qca_top_promise_state(engine.raw) } {
            1 => {
                let mut json_ptr: *mut c_char = std::ptr::null_mut();
                let mut json_len: usize = 0;
                let mut res_err: *mut c_char = std::ptr::null_mut();
                let mut res_err_len: usize = 0;
                let mut res_oom: c_int = 0;
                let mut res_interrupted: c_int = 0;
                let rc = unsafe {
                    qca_take_result(
                        engine.raw,
                        &mut json_ptr,
                        &mut json_len,
                        &mut res_err,
                        &mut res_err_len,
                        &mut res_oom,
                        &mut res_interrupted,
                    )
                };
                if rc < 0 {
                    let msg = normalize_error(
                        &host,
                        take_c_string(res_err, res_err_len),
                        res_oom != 0,
                        res_interrupted != 0,
                    );
                    return emit_done_error(&msg);
                }
                let envelope_json = take_c_string(json_ptr, json_len);
                return emit_done_ok_envelope(&envelope_json);
            }
            2 => {
                let mut rej_err: *mut c_char = std::ptr::null_mut();
                let mut rej_err_len: usize = 0;
                let mut rej_oom: c_int = 0;
                let mut rej_interrupted: c_int = 0;
                unsafe {
                    qca_take_rejection(
                        engine.raw,
                        &mut rej_err,
                        &mut rej_err_len,
                        &mut rej_oom,
                        &mut rej_interrupted,
                    );
                }
                let msg = normalize_error(
                    &host,
                    take_c_string(rej_err, rej_err_len),
                    rej_oom != 0,
                    rej_interrupted != 0,
                );
                return emit_done_error(&msg);
            }
            0 => {}
            _ => return emit_done_error("Code-Act top-level promise lost"),
        }

        // Fire all expired sleep timers.
        let now = Instant::now();
        let mut woke = false;
        while let Some(&Reverse((fire_at, id))) = host.timers.peek() {
            if fire_at <= now {
                host.timers.pop();
                let mut t_err: *mut c_char = std::ptr::null_mut();
                let mut t_err_len: usize = 0;
                let mut t_oom: c_int = 0;
                let mut t_interrupted: c_int = 0;
                let rc = unsafe {
                    qca_resolve_timer(
                        engine.raw,
                        id,
                        &mut t_err,
                        &mut t_err_len,
                        &mut t_oom,
                        &mut t_interrupted,
                    )
                };
                if rc < 0 {
                    let msg = normalize_error(
                        &host,
                        take_c_string(t_err, t_err_len),
                        t_oom != 0,
                        t_interrupted != 0,
                    );
                    return emit_done_error(&msg);
                }
                woke = true;
            } else {
                break;
            }
        }
        if woke {
            continue;
        }

        // Drain any already-buffered RPC responses without blocking.
        while let Ok(ev) = rx.try_recv() {
            match ev {
                StdinEvent::Line(line) => match handle_rpc_response(&engine, &mut host, &line) {
                    Ok(true) => woke = true,
                    Ok(false) => {}
                    Err((err, oom, interrupted)) => {
                        let msg = normalize_error(&host, err, oom, interrupted);
                        return emit_done_error(&msg);
                    }
                },
                StdinEvent::Eof => {
                    stdin_eof = true;
                }
            }
        }
        if woke {
            continue;
        }

        if stdin_eof && host.pending_rpcs > 0 {
            return 1;
        }

        let next_wake = match host.timers.peek() {
            Some(&Reverse((fire_at, _))) => fire_at.min(host.deadline),
            None => host.deadline,
        };
        let wait_dur = next_wake.saturating_duration_since(Instant::now());
        if wait_dur.is_zero() {
            continue;
        }

        if stdin_eof {
            std::thread::sleep(wait_dur);
            continue;
        }

        match rx.recv_timeout(wait_dur) {
            Ok(StdinEvent::Line(line)) => match handle_rpc_response(&engine, &mut host, &line) {
                Ok(_) => {}
                Err((err, oom, interrupted)) => {
                    let msg = normalize_error(&host, err, oom, interrupted);
                    return emit_done_error(&msg);
                }
            },
            Ok(StdinEvent::Eof) => {
                stdin_eof = true;
                if host.pending_rpcs > 0 {
                    return 1;
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                stdin_eof = true;
                if host.pending_rpcs > 0 {
                    return 1;
                }
            }
        }
    }
}

/// Runs one Code-Act script over stdin/stdout; exits 0 when `done` is emitted.
pub fn serve() -> i32 {
    let rx = spawn_stdin_reader();
    // Run QuickJS-NG on a 4 MiB stack so JS_SetMaxStackSize(1 MiB) always triggers cleanly
    // even on Windows where the default main thread stack is 1 MiB.
    match std::thread::Builder::new()
        .name("code-act-qjs".to_string())
        .stack_size(CODE_ACT_THREAD_STACK_BYTES)
        .spawn(move || run_session(rx))
    {
        Ok(handle) => handle.join().unwrap_or(1),
        Err(_) => emit_done_error("Code-Act sandbox failed to spawn runtime thread"),
    }
}

#[cfg(test)]
mod tests {
    use super::{decode_json_string, split_json_object_fields};

    #[test]
    fn raw_json_splitter_handles_deep_nesting_and_preserves_key_order() {
        let mut deep = String::from("42");
        for _ in 0..256 {
            deep = format!("[{deep}]");
        }
        let line = format!(
            r#"{{"type":"rpc_res","id":7,"ok":true,"value":{{"z":1,"a":{deep},"s":"escaped \" }} {{"}}}}"#
        );
        let fields = split_json_object_fields(&line).expect("valid top-level object");
        let keys: Vec<String> = fields.iter().map(|(k, _)| decode_json_string(k).unwrap()).collect();
        assert_eq!(keys, vec!["type", "id", "ok", "value"]);
        let val = fields[3].1;
        assert!(val.starts_with(r#"{"z":1,"a":"#));
        assert!(val.contains(&deep));
    }

    #[test]
    fn raw_json_splitter_rejects_malformed_objects() {
        assert!(split_json_object_fields("[]").is_none());
        assert!(split_json_object_fields(r#"{"a":1"#).is_none());
        assert!(split_json_object_fields(r#"{"a":1} trailing"#).is_none());
        assert!(split_json_object_fields(r#"{"a":"unterminated}"#).is_none());
        assert_eq!(split_json_object_fields("{}"), Some(vec![]));
    }
}
