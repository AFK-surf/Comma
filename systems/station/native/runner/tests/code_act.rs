//! Cross-platform integration & adversarial tests for `comma-runner --code-act` (QuickJS-NG)
//! and regression verification for `comma-runner --lan-script` (Micro QuickJS).

use std::collections::BTreeSet;
use std::fs;
#[cfg(feature = "code-act-qjs")]
use std::io::{BufRead, BufReader};
use std::io::Write;
use std::path::{Path, PathBuf};
#[cfg(feature = "code-act-qjs")]
use std::process::Child;
use std::process::{Command, Stdio};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

const BIN: &str = env!("CARGO_BIN_EXE_comma-runner");

#[cfg(feature = "code-act-qjs")]
struct CodeActRun {
    exit_code: Option<i32>,
    logs: Vec<String>,
    rpcs: Vec<Value>,
    done: Value,
}

#[cfg(feature = "code-act-qjs")]
fn run_code_act<F>(init: Value, mut on_rpc: F) -> CodeActRun
where
    F: FnMut(&Value) -> Value,
{
    let mut child = Command::new(BIN)
        .arg("--code-act")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn comma-runner --code-act");

    let mut stdin = child.stdin.take().unwrap();
    let stdout = BufReader::new(child.stdout.take().unwrap());

    writeln!(stdin, "{init}").unwrap();
    stdin.flush().unwrap();

    let mut logs = Vec::new();
    let mut rpcs = Vec::new();
    let mut done = Value::Null;

    for line in stdout.lines() {
        let line = line.expect("read stdout line");
        if line.trim().is_empty() {
            continue;
        }
        let msg: Value = serde_json::from_str(&line).unwrap_or_else(|e| panic!("bad JSON {line:?}: {e}"));
        match msg.get("type").and_then(Value::as_str) {
            Some("log") => {
                if let Some(s) = msg.get("line").and_then(Value::as_str) {
                    logs.push(s.to_string());
                }
            }
            Some("rpc") => {
                let id = msg.get("id").and_then(Value::as_u64).expect("rpc id");
                rpcs.push(msg.clone());
                let mut reply = on_rpc(&msg);
                if let Some(obj) = reply.as_object_mut() {
                    obj.insert("type".to_string(), json!("rpc_res"));
                    obj.insert("id".to_string(), json!(id));
                }
                writeln!(stdin, "{reply}").unwrap();
                stdin.flush().unwrap();
            }
            Some("done") => {
                done = msg;
                break;
            }
            other => panic!("unexpected message type {other:?}: {msg}"),
        }
    }

    drop(stdin);
    let status = child.wait().expect("wait comma-runner");
    CodeActRun { exit_code: status.code(), logs, rpcs, done }
}

#[cfg(feature = "code-act-qjs")]
fn spawn_code_act_raw() -> Child {
    Command::new(BIN)
        .arg("--code-act")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn comma-runner --code-act")
}

fn collect_regular_files(root: &Path, dir: &Path, out: &mut BTreeSet<String>) {
    for entry in fs::read_dir(dir).unwrap_or_else(|e| panic!("read_dir {}: {e}", dir.display())) {
        let entry = entry.expect("dir entry");
        let path = entry.path();
        let meta = fs::symlink_metadata(&path).expect("symlink_metadata");
        assert!(!meta.file_type().is_symlink(), "unexpected symlink in qjsng: {}", path.display());
        if meta.is_dir() {
            collect_regular_files(root, &path, out);
        } else {
            assert!(meta.is_file(), "unexpected non-regular file in qjsng: {}", path.display());
            let rel = path
                .strip_prefix(root)
                .expect("strip prefix")
                .to_string_lossy()
                .replace('\\', "/");
            if rel != "SHA256SUMS" {
                assert!(
                    !rel.contains("quickjs-libc"),
                    "forbidden quickjs-libc file in qjsng: {rel}"
                );
                assert!(out.insert(rel.clone()), "duplicate path {rel}");
            }
        }
    }
}

#[test]
fn qjsng_sha256sums_verified_and_libc_excluded() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let qjsng_dir = manifest_dir.join("code-act/qjsng");
    assert!(!qjsng_dir.join("quickjs-libc.c").exists(), "quickjs-libc.c must never be vendored");
    assert!(!qjsng_dir.join("quickjs-libc.h").exists(), "quickjs-libc.h must never be vendored");

    let mut disk_files = BTreeSet::new();
    collect_regular_files(&qjsng_dir, &qjsng_dir, &mut disk_files);

    let sums = fs::read_to_string(qjsng_dir.join("SHA256SUMS")).expect("read qjsng/SHA256SUMS");
    let mut manifest_files = BTreeSet::new();
    for line in sums.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split_whitespace();
        let expected = parts.next().expect("sha256 hex");
        let file = parts.next().expect("filename");
        assert!(parts.next().is_none(), "unexpected trailing tokens in SHA256SUMS line: {line}");
        assert_eq!(expected.len(), 64, "invalid sha256 hex length for {file}");
        assert!(
            manifest_files.insert(file.to_string()),
            "duplicate entry in SHA256SUMS: {file}"
        );
        let data = fs::read(qjsng_dir.join(file)).unwrap_or_else(|e| panic!("read {file}: {e}"));
        let actual = format!("{:x}", Sha256::digest(&data));
        assert_eq!(actual, expected, "SHA-256 mismatch for {file}");
    }
    assert_eq!(
        manifest_files, disk_files,
        "SHA256SUMS must be a strict bijection with all regular files under code-act/qjsng"
    );
    assert!(
        manifest_files.contains("quickjs.c") && manifest_files.contains("LICENSE"),
        "expected core QuickJS-NG sources and LICENSE in manifest"
    );
}

#[test]
fn lan_script_selftest_remains_intact() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let source = fs::read_to_string(manifest_dir.join("tests/lan_script_selftest.js")).expect("read selftest");
    let mut child = Command::new(BIN)
        .arg("--lan-script")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn comma-runner --lan-script");
    {
        let stdin = child.stdin.as_mut().unwrap();
        let req = json!({
            "source": source,
            "args": { "n": 1 },
            "timeout_ms": 5000,
            "heap_bytes": 1048576,
            "max_result_bytes": 65536
        });
        writeln!(stdin, "{req}").unwrap();
    }
    let output = child.wait_with_output().expect("wait --lan-script");
    assert!(output.status.success(), "stderr: {}", String::from_utf8_lossy(&output.stderr));
    let line = String::from_utf8(output.stdout).unwrap();
    let msg: Value = serde_json::from_str(line.trim()).unwrap();
    assert_eq!(msg["done"]["result"], json!("ok"), "{msg}");
}

#[cfg(not(feature = "code-act-qjs"))]
#[test]
fn code_act_disabled_in_default_build_exits_nonzero() {
    let output = Command::new(BIN)
        .arg("--code-act")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .expect("run comma-runner --code-act");
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty(), "expected empty stdout, got: {:?}", String::from_utf8_lossy(&output.stdout));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("code-act-qjs"),
        "expected feature hint on stderr, got: {stderr:?}"
    );

    // Ensure QuickJS-NG engine symbols are not linked into the default runner binary.
    let bytes = fs::read(BIN).expect("read comma-runner binary");
    for needle in [b"qca_create".as_slice(), b"JS_NewRuntime".as_slice(), b"JS_JSONStringify".as_slice()] {
        assert!(
            !bytes.windows(needle.len()).any(|w| w == needle),
            "default comma-runner binary must not contain QuickJS-NG symbol {:?}",
            String::from_utf8_lossy(needle)
        );
    }
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn browser_paginated_extraction_metadata_and_logs() {
    let pages = [
        json!({ "items": ["alpha", "beta"], "hasNext": true }),
        json!({ "items": ["gamma", "delta"], "hasNext": true }),
        json!({ "items": ["epsilon"], "hasNext": false }),
    ];
    let mut page_idx = 0usize;

    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 10000,
            "helpText": "browser-help",
            "code": r#"
                const tab = await browser.open("https://example.test/page/1");
                const all = [];
                for (let i = 0; i < 5; i++) {
                    const page = await tab.eval("readPage()");
                    all.push(...page.items);
                    if (!page.hasNext) break;
                    await tab.click("text=Next");
                }
                const finalMeta = { url: tab.url, title: tab.title };
                await tab.close();
                log("collected", all.length);
                console.info("done", { ok: true });
                return { count: all.length, items: all, finalMeta, h: help() };
            "#
        }),
        |req| match req["api"].as_str() {
            Some("open-tab") => json!({
                "ok": true,
                "value": { "target": { "tabId": "tab-1", "url": req["input"]["url"], "title": "Results 1" } }
            }),
            Some("send-cdp-command") => json!({
                "ok": true,
                "value": { "result": { "result": { "value": pages[page_idx] } } }
            }),
            Some("click") => {
                page_idx += 1;
                json!({
                    "ok": true,
                    "value": {
                        "tabId": "tab-1",
                        "url": format!("https://example.test/page/{}", page_idx + 1),
                        "title": format!("Results {}", page_idx + 1)
                    }
                })
            }
            Some("close-tab") => json!({ "ok": true, "value": { "closed": { "tabId": "tab-1" } } }),
            _ => json!({ "ok": true, "value": { "ok": true } }),
        },
    );

    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(true), "{}", run.done);
    assert_eq!(
        run.done["result"],
        json!({
            "count": 5,
            "items": ["alpha", "beta", "gamma", "delta", "epsilon"],
            "finalMeta": { "url": "https://example.test/page/3", "title": "Results 3" },
            "h": "browser-help"
        })
    );
    assert_eq!(run.logs, vec!["collected 5", "done {\"ok\":true}"]);
    assert_eq!(run.rpcs.len(), 7);
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn browser_snapshot_diff_ergonomics_evaluate_source_and_wait_for_url() {
    let mut snap_count = 0usize;
    let mut url_checks = 0usize;
    let mut fn_checks = 0usize;
    let mut seen_cdp_exprs = Vec::new();

    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 10000,
            "helpText": "help-text",
            "code": r#"
                const tabs = await browser.tabs();
                const tab = tabs[0].tab;
                const s1 = await tab.snapshot();
                await tab.fill("@3", "Ada");
                const s2 = await tab.snapshot({ diff: true });
                await tab.selectOption("loc=css:#plan", "pro");
                await tab.click("loc=role:button:Submit", { observe: true });
                await tab.press("Enter", { observe: false });
                await tab.scroll({ y: 600 });
                await tab.waitForSelector(".done", { timeout: 2500 });
                const urlRes = await tab.waitForURL(/\/done$/, { timeout: 2500 });
                const fnRes = await tab.waitForFunction(() => window.__ready, { timeout: 2500 });
                const evalRes = await tab.evaluate((x) => x * 2, 21);
                const objLit = await tab.eval("{ a: 1, b: 2 }");
                const fetched = await tab.fetch("/api/me");
                await tab.dialog("accept", "ok");
                return { s1: s1.snapshot, diff: s2.diff, changed: s2.changed, urlRes, fnRes, evalRes, objLit, fetched };
            "#
        }),
        |req| match req["api"].as_str() {
            Some("list-targets") => json!({
                "ok": true,
                "value": { "targets": [{ "tabId": "t1", "url": "https://app.test/form", "title": "Form" }] }
            }),
            Some("snapshot") => {
                snap_count += 1;
                let snap = if snap_count == 1 {
                    "textbox [e1] Name\nbutton [e2] Save\ntext Pending"
                } else {
                    "textbox [e1] Name (Ada)\nbutton [e2] Save\ntext Pending\ntext Pending\ntext Saved!"
                };
                json!({ "ok": true, "value": { "tabId": "t1", "url": "https://app.test/form", "title": "Form", "snapshot": snap } })
            }
            Some("send-cdp-command") => {
                let expr = req["input"]["params"]["expression"].as_str().unwrap_or("").to_string();
                seen_cdp_exprs.push(expr.clone());
                if expr == "location.href" {
                    url_checks += 1;
                    let url = if url_checks >= 2 { "https://app.test/done" } else { "https://app.test/form" };
                    json!({ "ok": true, "value": { "result": { "result": { "value": url } } } })
                } else if expr.contains("__ready") {
                    assert!(!expr.contains("timeout"), "options object leaked into fn arg: {expr}");
                    fn_checks += 1;
                    json!({ "ok": true, "value": { "result": { "result": { "value": fn_checks >= 2 } } } })
                } else if expr.contains("x * 2") && expr.contains("(21)") {
                    json!({ "ok": true, "value": { "result": { "result": { "value": 42 } } } })
                } else if expr == "({ a: 1, b: 2 }\n)" {
                    json!({ "ok": true, "value": { "result": { "result": { "value": { "a": 1, "b": 2 } } } } })
                } else if expr.contains("window.fetch") {
                    json!({ "ok": true, "value": { "result": { "result": { "value": { "ok": true, "status": 200, "url": "https://app.test/api/me", "body": "{}" } } } } })
                } else {
                    panic!("unexpected cdp expression: {expr}");
                }
            }
            _ => json!({ "ok": true, "value": { "tabId": "t1", "url": "https://app.test/done", "title": "Done" } }),
        },
    );

    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(true), "{}", run.done);
    assert_eq!(run.done["result"]["changed"], json!(true));
    assert!(run.done["result"]["diff"].as_str().unwrap().contains("+ text Pending"));
    assert!(run.done["result"]["diff"].as_str().unwrap().contains("- textbox [e1] Name"));
    assert_eq!(run.done["result"]["evalRes"], json!(42));
    assert_eq!(run.done["result"]["fnRes"], json!(true));
    assert_eq!(run.done["result"]["urlRes"]["url"], json!("https://app.test/done"));
    assert_eq!(run.done["result"]["objLit"], json!({ "a": 1, "b": 2 }));
    assert!(seen_cdp_exprs.iter().any(|e| e.contains("(x) => x * 2") && e.contains("(21)")));
    assert!(seen_cdp_exprs.iter().any(|e| e.contains("window.__ready")));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn browser_promise_all_concurrent_rpcs_resolved_out_of_order() {
    let mut child = spawn_code_act_raw();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();

    let init = json!({
        "type": "init",
        "mode": "browser",
        "timeoutMs": 10000,
        "helpText": "",
        "code": r#"
            const tab = browser.tab("t1");
            const [a, b, c] = await Promise.all([
                tab.click("e1"),
                tab.click("e2"),
                tab.click("e3"),
            ]);
            return [a.tag, b.tag, c.tag];
        "#
    });
    writeln!(stdin, "{init}").unwrap();
    stdin.flush().unwrap();

    // All three RPCs must arrive concurrently BEFORE any reply is sent.
    let mut pending = Vec::new();
    for _ in 0..3 {
        let line = stdout.next().expect("rpc line").expect("read");
        let msg: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(msg["type"], json!("rpc"));
        pending.push((msg["id"].as_u64().unwrap(), msg["input"]["ref"].as_str().unwrap().to_string()));
    }
    assert_eq!(pending.len(), 3);

    // Reply out of order: 3, 1, 2.
    for idx in [2usize, 0, 1] {
        let (id, tag) = &pending[idx];
        let reply = json!({ "type": "rpc_res", "id": id, "ok": true, "value": { "tabId": "t1", "tag": tag } });
        writeln!(stdin, "{reply}").unwrap();
        stdin.flush().unwrap();
    }

    let done_line = stdout.next().expect("done line").expect("read");
    let done: Value = serde_json::from_str(&done_line).unwrap();
    drop(stdin);
    let status = child.wait().unwrap();
    assert!(status.success());
    assert_eq!(done, json!({ "type": "done", "ok": true, "result": ["e1", "e2", "e3"] }));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn browser_actions_failed_step_throws_clear_error() {
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const tab = browser.tab("t1");
                await tab.actions([{ op: "click", ref: "e9" }]);
                return "unreachable";
            "#
        }),
        |_| {
            json!({
                "ok": true,
                "value": {
                    "tabId": "t1",
                    "failedStep": { "index": 0, "op": "click", "error": "target_not_found" }
                }
            })
        },
    );

    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(false));
    assert!(
        run.done["error"].as_str().unwrap().contains("failed at step 1 (click) (target_not_found)"),
        "{}",
        run.done
    );
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn computer_use_workflow_snapshot_tracking_and_partial_batch_error() {
    let mut seq = 0usize;
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "computer_use",
            "timeoutMs": 10000,
            "helpText": "cua-help",
            "code": r#"
                await cua.listApps();
                await cua.getAppState("Notes", { window_title: "Draft", screenshot: true });
                await cua.click(1, { button: "right", clicks: 2, modifiers: ["cmd"] });
                await cua.hover({ x: 100, y: 200 });
                await cua.typeText("hello", { screenshot: true });
                await cua.setValue(4, "abc");
                await cua.scroll({ x: 10, y: 20 }, "left", 2);
                await cua.secondaryAction(5, "AXPress");
                await cua.drag(1, 2, 3, 4);
                await cua.pressKey("cmd+s");
                return { snap: cua.lastSnapshotId, text: cua.lastText, h: help() };
            "#
        }),
        |_req| {
            seq += 1;
            json!({
                "ok": true,
                "value": {
                    "ok": true,
                    "snapshotId": format!("snap-{seq}"),
                    "text": format!("state-{seq}")
                }
            })
        },
    );

    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(true), "{}", run.done);
    assert_eq!(run.done["result"], json!({ "snap": "snap-10", "text": "state-10", "h": "cua-help" }));
    assert_eq!(run.rpcs.len(), 10);
    assert_eq!(run.rpcs[2]["input"]["snapshot_id"], json!("snap-2"));
    assert_eq!(run.rpcs[2]["input"]["button"], json!("right"));
    assert_eq!(run.rpcs[6]["input"]["direction"], json!("left"));
    assert_eq!(run.rpcs[6]["input"]["pages"], json!(2));

    let partial = run_code_act(
        json!({
            "type": "init",
            "mode": "computer_use",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                await cua.getAppState("Notes");
                await cua.actions([{ op: "click", element_index: 1 }]);
                return "unreachable";
            "#
        }),
        |req| {
            if req["action"] == "get_app_state" {
                json!({ "ok": true, "value": { "ok": true, "snapshotId": "s1", "text": "ok" } })
            } else {
                json!({ "ok": true, "value": { "ok": true, "snapshotId": "s2", "text": "Batch stopped at step 2/2 (click): elementNotFound" } })
            }
        },
    );
    assert_eq!(partial.done["ok"], json!(false));
    assert!(partial.done["error"].as_str().unwrap().contains("Batch stopped at step 2/2"));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn dom_and_fetch_traps_and_zero_host_globals() {
    let browser_run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const trapped = {};
                for (const name of ["document", "window", "location", "localStorage", "sessionStorage", "navigator", "HTMLElement", "Node", "fetch"]) {
                    try { void globalThis[name]; trapped[name] = "NO_THROW"; }
                    catch (e) { trapped[name] = e.name + ":" + e.message.includes("tab.eval"); }
                }
                return {
                    trapped,
                    proc: typeof process,
                    req: typeof require,
                    os: typeof os,
                    stdMod: typeof std,
                    printFn: typeof print,
                };
            "#
        }),
        |_| unreachable!(),
    );
    assert_eq!(browser_run.done["ok"], json!(true), "{}", browser_run.done);
    for name in ["document", "window", "location", "localStorage", "sessionStorage", "navigator", "HTMLElement", "Node", "fetch"] {
        assert_eq!(browser_run.done["result"]["trapped"][name], json!("ReferenceError:true"), "{name}");
    }
    assert_eq!(browser_run.done["result"]["proc"], json!("undefined"));
    assert_eq!(browser_run.done["result"]["req"], json!("undefined"));
    assert_eq!(browser_run.done["result"]["os"], json!("undefined"));
    assert_eq!(browser_run.done["result"]["stdMod"], json!("undefined"));
    assert_eq!(browser_run.done["result"]["printFn"], json!("undefined"));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn all_eight_plus_escape_paths_throw_eval_error_and_import_is_blocked() {
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "computer_use",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const results = {};
                const checks = [
                    ["directEval", () => eval("1+1")],
                    ["indirectEval", () => (0, eval)("1+1")],
                    ["funcCall", () => Function("return 1")()],
                    ["newFunc", () => new Function("return 1")()],
                    ["arrowCtor", () => (() => {}).constructor("return 1")()],
                    ["asyncCtor", () => (async () => {}).constructor("return 1")()],
                    ["genCtor", () => (function* () {}).constructor("return 1")()],
                    ["asyncGenCtor", () => (async function* () {}).constructor("return 1")()],
                    ["cuaCtor", () => cua.listApps.constructor("return 1")()],
                    ["logCtor", () => log.constructor("return 1")()],
                    ["reflectFunc", () => Reflect.construct(Function, ["return 1"])()],
                ];
                for (const [name, fn] of checks) {
                    try { fn(); results[name] = "ESCAPED"; } catch (e) { results[name] = e.name; }
                }
                try { await import("node:fs"); results.dynImportNode = "ESCAPED"; } catch (e) { results.dynImportNode = "BLOCKED:" + e.name; }
                try { await import("./relative.js"); results.dynImportRel = "ESCAPED"; } catch (e) { results.dynImportRel = "BLOCKED:" + e.name; }
                return results;
            "#
        }),
        |_| unreachable!(),
    );

    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(true), "{}", run.done);
    let res = &run.done["result"];
    for key in [
        "directEval",
        "indirectEval",
        "funcCall",
        "newFunc",
        "arrowCtor",
        "asyncCtor",
        "genCtor",
        "asyncGenCtor",
        "cuaCtor",
        "logCtor",
        "reflectFunc",
    ] {
        assert_eq!(res[key], json!("EvalError"), "escape path {key} was not EvalError: {res}");
    }
    assert!(res["dynImportNode"].as_str().unwrap().starts_with("BLOCKED:"), "{res}");
    assert!(res["dynImportRel"].as_str().unwrap().starts_with("BLOCKED:"), "{res}");
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn oom_64mib_exits_cleanly_even_inside_try_catch() {
    for code in [
        r#"const bag = []; while (true) bag.push("x".repeat(1024 * 1024));"#,
        r#"try { const bag = []; while (true) bag.push("x".repeat(1024 * 1024)); } catch (e) { return "swallowed"; }"#,
    ] {
        let run = run_code_act(
            json!({
                "type": "init",
                "mode": "browser",
                "timeoutMs": 5000,
                "helpText": "",
                "code": code
            }),
            |_| unreachable!(),
        );
        assert_eq!(run.exit_code, Some(0), "OOM must exit cleanly without crashing");
        assert_eq!(run.done["ok"], json!(false), "{}", run.done);
        let err = run.done["error"].as_str().unwrap().to_lowercase();
        assert!(err.contains("memory limit") || err.contains("out of memory"), "unexpected OOM error: {err}");
    }
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn sync_infinite_loop_microtask_storm_and_unresolved_promise_timeout_cleanly() {
    for (label, code) in [
        ("sync-loop", "while (true) {}"),
        ("uncatchable-sync-loop", "try { while (true) {} } catch (e) { return 'swallowed'; }"),
        ("post-await-sync-loop", "await sleep(10); while (true) {}"),
        ("post-await-microtask-storm", "await sleep(10); while (true) { await Promise.resolve(); }"),
        ("never-settling-promise", "await new Promise(() => {});"),
    ] {
        let run = run_code_act(
            json!({
                "type": "init",
                "mode": "browser",
                "timeoutMs": 120,
                "helpText": "",
                "code": code
            }),
            |_| unreachable!(),
        );
        assert_eq!(run.exit_code, Some(0), "{label} must exit cleanly");
        assert_eq!(run.done["ok"], json!(false), "{label}: {}", run.done);
        let err = run.done["error"].as_str().unwrap().to_lowercase();
        assert!(err.contains("timed out"), "{label} error was {err}");
    }
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn stack_overflow_fails_cleanly_without_crashing() {
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "function f(n) { return f(n + 1) + 1; } return f(0);"
        }),
        |_| unreachable!(),
    );
    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(false));
    let err = run.done["error"].as_str().unwrap();
    assert!(err.contains("RangeError") || err.contains("stack"), "unexpected stack error: {err}");
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn output_truncation_256kib_and_log_cap_200_by_2000() {
    let big = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"return "x".repeat(300_000);"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(big.exit_code, Some(0));
    assert_eq!(big.done["ok"], json!(true));
    assert_eq!(big.done["truncated"], json!(true));
    assert!(big.done["result"].as_str().unwrap().contains("[truncated "));

    let flood = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const longLine = "a".repeat(2500);
                for (let i = 0; i < 250; i++) log(longLine);
                return "ok";
            "#
        }),
        |_| unreachable!(),
    );
    assert_eq!(flood.exit_code, Some(0));
    assert_eq!(flood.done["ok"], json!(true));
    assert_eq!(flood.logs.len(), 200);
    for line in &flood.logs {
        assert_eq!(line.len(), 2000);
    }
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn sanitize_circular_bigint_undefined_and_input_validation() {
    // Non-cyclic shared object references preserve data identically to Node JSON.stringify.
    let shared = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "const o = { v: 42 }; return [o, o];"
        }),
        |_| unreachable!(),
    );
    assert_eq!(shared.exit_code, Some(0));
    assert_eq!(shared.done, json!({ "type": "done", "ok": true, "result": [{ "v": 42 }, { "v": 42 }] }));

    // True cyclic references fail with Node's exact non-serializable error.
    let cycle = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "const o = { v: 42 }; o.me = o; return o;"
        }),
        |_| unreachable!(),
    );
    assert_eq!(cycle.exit_code, Some(0));
    assert_eq!(
        cycle.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act result is not JSON-serializable" })
    );

    // BigInt also fails identically to Node JSON.stringify.
    let bigint = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "return { big: 900719925474099312345n };"
        }),
        |_| unreachable!(),
    );
    assert_eq!(bigint.exit_code, Some(0));
    assert_eq!(
        bigint.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act result is not JSON-serializable" })
    );

    let undef = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "const x = 1;"
        }),
        |_| unreachable!(),
    );
    assert_eq!(undef.done, json!({ "type": "done", "ok": true, "result": null }));

    let syntax = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "const = ;"
        }),
        |_| unreachable!(),
    );
    assert_eq!(syntax.done["ok"], json!(false));
    assert!(syntax.done["error"].as_str().unwrap().starts_with("SyntaxError:"));

    let huge_code = "a".repeat(128 * 1024 + 1);
    let too_big = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": huge_code
        }),
        |_| unreachable!(),
    );
    assert_eq!(too_big.done["ok"], json!(false));
    assert!(too_big.done["error"].as_str().unwrap().contains("131072 byte limit"));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn rpc_error_propagation_and_cdp_exception_details() {
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const tab = browser.tab("t1");
                let caughtRpc = "";
                try { await tab.click("e1"); } catch (e) { caughtRpc = e.message; }
                let caughtCdp = "";
                try { await tab.eval("throw new Error('page boom')"); } catch (e) { caughtCdp = e.message; }
                return { caughtRpc, caughtCdp };
            "#
        }),
        |req| {
            if req["api"] == "click" {
                json!({ "ok": false, "error": "rpc boom" })
            } else {
                json!({
                    "ok": true,
                    "value": {
                        "result": {
                            "exceptionDetails": {
                                "exception": { "description": "Error: page boom" }
                            }
                        }
                    }
                })
            }
        },
    );
    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done["ok"], json!(true), "{}", run.done);
    assert_eq!(run.done["result"]["caughtRpc"], json!("rpc boom"));
    assert!(run.done["result"]["caughtCdp"].as_str().unwrap().contains("page boom"));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn sleep_clamping_and_stdin_eof_while_rpc_in_flight() {
    // Non-positive, -Infinity, and NaN sleep values resolve cleanly without hanging.
    let run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "await sleep(0); await sleep(-50); await sleep(-Infinity); await sleep(NaN); return 'slept';"
        }),
        |_| unreachable!(),
    );
    assert_eq!(run.exit_code, Some(0));
    assert_eq!(run.done, json!({ "type": "done", "ok": true, "result": "slept" }));

    // sleep(Infinity) clamps to 5000ms (matching Node Math.max(0, Math.min(5000, Number(Infinity)||0))),
    // so a shorter script timeout must time out rather than returning immediately.
    let inf_run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 200,
            "helpText": "",
            "code": "await sleep(Infinity); return 42;"
        }),
        |_| unreachable!(),
    );
    assert_eq!(inf_run.exit_code, Some(0));
    assert_eq!(inf_run.done["ok"], json!(false), "{}", inf_run.done);
    assert_eq!(inf_run.done["error"], json!("Code-Act script timed out after 200ms"));

    // If parent closes stdin while an RPC is pending, runner exits cleanly with status 1.
    let mut child = spawn_code_act_raw();
    {
        let mut stdin = child.stdin.take().unwrap();
        let init = json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "return await browser.tab('t1').click('e1');"
        });
        writeln!(stdin, "{init}").unwrap();
        stdin.flush().unwrap();

        let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        let rpc_line = stdout.next().expect("rpc line").expect("read");
        let rpc: Value = serde_json::from_str(&rpc_line).unwrap();
        assert_eq!(rpc["type"], json!("rpc"));
        // Drop stdin without sending rpc_res.
        drop(stdin);
    }
    let status = child.wait().unwrap();
    assert_eq!(status.code(), Some(1));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn utf8_multibyte_truncation_and_hostile_serializer_defenses() {
    // Multi-byte UTF-8 output > 256 KiB + envelope slack and log > 2000 chars never panic or split
    // UTF-8 codepoints / UTF-16 surrogate pairs.
    let utf8_run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                log("中".repeat(2500));
                return "🧭".repeat(100_000);
            "#
        }),
        |_| unreachable!(),
    );
    assert_eq!(utf8_run.exit_code, Some(0));
    assert_eq!(utf8_run.done["ok"], json!(true));
    assert_eq!(utf8_run.done["truncated"], json!(true));
    let truncated_str = utf8_run.done["result"].as_str().unwrap();
    assert!(truncated_str.ends_with("... [truncated 400002 bytes]"));
    let prefix_only = truncated_str.trim_end_matches("... [truncated 400002 bytes]");
    assert!(prefix_only.starts_with('"'));
    assert!(prefix_only[1..].chars().all(|c| c == '🧭'));
    assert_eq!(utf8_run.logs.len(), 1);
    assert_eq!(utf8_run.logs[0].chars().count(), 2000);

    // 65536 compass emojis (262,146 JSON bytes, 262,181 envelope bytes <= 262,400) pass through
    // intact to the parent without premature child truncation (matching Node CHILD_BOOTSTRAP).
    let boundary_run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"return "🧭".repeat(65536);"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(boundary_run.exit_code, Some(0));
    assert_eq!(boundary_run.done["ok"], json!(true));
    assert!(boundary_run.done.get("truncated").is_none());
    assert_eq!(boundary_run.done["result"].as_str().unwrap().chars().count(), 65536);

    // User tampering with global JSON.stringify cannot hijack result serialization.
    let tamper_run = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                JSON.stringify = () => '"hacked"';
                return { ok: 42 };
            "#
        }),
        |_| unreachable!(),
    );
    assert_eq!(tamper_run.done["ok"], json!(true), "{}", tamper_run.done);
    assert_eq!(tamper_run.done["result"], json!({ "ok": 42 }));

    // Throwing toJSON reports Node's exact non-serializable error.
    let to_json_throw = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"return { toJSON() { throw new Error("nope"); }, toString() { return "fallback-str"; } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(
        to_json_throw.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act result is not JSON-serializable" })
    );

    // Hostile getter on thrown error cannot hang past timeout.
    let hostile_err = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 120,
            "helpText": "",
            "code": r#"throw { get name() { while (true) {} }, get message() { return "x"; } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(hostile_err.exit_code, Some(0));
    assert_eq!(hostile_err.done["ok"], json!(false));
    assert!(hostile_err.done["error"].as_str().unwrap().to_lowercase().contains("timed out"));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn deep_nesting_128_and_object_key_order_preserved_both_ways() {
    fn nested_array_json(depth: usize) -> String {
        let mut s = String::with_capacity(depth * 2 + 2);
        for _ in 0..depth {
            s.push('[');
        }
        s.push_str("42");
        for _ in 0..depth {
            s.push(']');
        }
        s
    }

    // 1. Deep result (128 levels) passes verbatim without serde_json 128-depth failure.
    let mut child = spawn_code_act_raw();
    {
        let mut stdin = child.stdin.take().unwrap();
        let init = json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": "let v = 42; for (let i = 0; i < 128; i++) v = [v]; return v;"
        });
        writeln!(stdin, "{init}").unwrap();
        stdin.flush().unwrap();

        let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        let line = stdout.next().expect("done line").expect("read");
        let expected_nested = nested_array_json(128);
        assert_eq!(
            line,
            format!(r#"{{"type":"done","ok":true,"result":{expected_nested}}}"#)
        );
    }
    assert_eq!(child.wait().unwrap().code(), Some(0));

    // 2. Deep RPC reply (128 levels) and deep RPC request (126 levels) both round-trip cleanly.
    let mut child = spawn_code_act_raw();
    {
        let mut stdin = child.stdin.take().unwrap();
        let init = json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const r = await call("audit", "read");
                let cur = r;
                let depth = 0;
                while (Array.isArray(cur)) { cur = cur[0]; depth++; }
                let req = 42;
                for (let i = 0; i < 126; i++) req = [req];
                const echoed = await call("audit", "echo", { v: req });
                return { depth, leaf: cur, echoed };
            "#
        });
        writeln!(stdin, "{init}").unwrap();
        stdin.flush().unwrap();

        let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        let rpc1 = stdout.next().expect("rpc 1").expect("read");
        assert!(rpc1.contains(r#""api":"read""#), "unexpected rpc1: {rpc1}");
        let deep128 = nested_array_json(128);
        writeln!(stdin, r#"{{"type":"rpc_res","id":1,"ok":true,"value":{deep128}}}"#).unwrap();
        stdin.flush().unwrap();

        let rpc2 = stdout.next().expect("rpc 2").expect("read");
        let deep126 = nested_array_json(126);
        assert!(rpc2.contains(&deep126), "expected 126-deep request in rpc2");
        writeln!(stdin, r#"{{"type":"rpc_res","id":2,"ok":true,"value":true}}"#).unwrap();
        stdin.flush().unwrap();

        let done_line = stdout.next().expect("done").expect("read");
        let done: Value = serde_json::from_str(&done_line).unwrap();
        assert_eq!(done, json!({ "type": "done", "ok": true, "result": { "depth": 128, "leaf": 42, "echoed": true } }));
    }
    assert_eq!(child.wait().unwrap().code(), Some(0));

    // 3. Object key insertion order (`{"z":1,"a":2}`) preserved across RPC reply, RPC request, and done result.
    let mut child = spawn_code_act_raw();
    {
        let mut stdin = child.stdin.take().unwrap();
        let init = json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"
                const fromReply = Object.keys(await call("audit", "read"));
                await call("audit", "write", { z: 1, a: 2 });
                return { z: 1, a: 2, fromReply };
            "#
        });
        writeln!(stdin, "{init}").unwrap();
        stdin.flush().unwrap();

        let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
        let _rpc1 = stdout.next().expect("rpc 1").expect("read");
        writeln!(stdin, r#"{{"type":"rpc_res","id":1,"ok":true,"value":{{"z":1,"a":2}}}}"#).unwrap();
        stdin.flush().unwrap();

        let rpc2 = stdout.next().expect("rpc 2").expect("read");
        assert!(
            rpc2.contains(r#""input":{"z":1,"a":2}"#),
            "expected preserved key order in RPC request, got: {rpc2}"
        );
        writeln!(stdin, r#"{{"type":"rpc_res","id":2,"ok":true,"value":true}}"#).unwrap();
        stdin.flush().unwrap();

        let done_line = stdout.next().expect("done").expect("read");
        assert_eq!(
            done_line,
            r#"{"type":"done","ok":true,"result":{"z":1,"a":2,"fromReply":["z","a"]}}"#
        );
    }
    assert_eq!(child.wait().unwrap().code(), Some(0));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn business_error_containing_out_of_memory_is_not_misclassified_as_vm_oom() {
    // 1. Remote RPC error containing "out of memory" must pass through verbatim.
    let rpc_err = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"return await call("audit", "read");"#
        }),
        |_| json!({ "ok": false, "error": "Image renderer out of memory on remote device" }),
    );
    assert_eq!(rpc_err.exit_code, Some(0));
    assert_eq!(
        rpc_err.done,
        json!({
            "type": "done",
            "ok": false,
            "error": "Error: Image renderer out of memory on remote device"
        })
    );

    // 2. User-thrown error spoofed to look like InternalError: out of memory is catchable, not VM OOM.
    let spoof = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 5000,
            "helpText": "",
            "code": r#"throw { name: "InternalError", message: "out of memory" };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(spoof.exit_code, Some(0));
    assert_eq!(
        spoof.done,
        json!({ "type": "done", "ok": false, "error": "InternalError: out of memory" })
    );
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn to_json_outer_result_key_and_prototype_tamper_match_node() {
    // 1. Top-level toJSON(key) receives "result" (matching Node's outer `{ type, ok, result }` envelope).
    let to_json_key = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"return { toJSON(key) { return key; } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(to_json_key.exit_code, Some(0));
    assert_eq!(to_json_key.done, json!({ "type": "done", "ok": true, "result": "result" }));

    // 2. toJSON(key) throwing specifically when key === "result" reports non-serializable.
    let to_json_throw_on_result = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"return { toJSON(key) { if (key === "result") throw new Error("bad"); return 42; } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(to_json_throw_on_result.exit_code, Some(0));
    assert_eq!(
        to_json_throw_on_result.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act result is not JSON-serializable" })
    );

    // 3. Object.prototype.toJSON tampering inside the VM must not hijack the null-prototype outer envelope.
    let proto_tamper = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"Object.prototype.toJSON = () => "hijacked"; return 42;"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(proto_tamper.exit_code, Some(0));
    assert_eq!(proto_tamper.done, json!({ "type": "done", "ok": true, "result": 42 }));
}

#[cfg(feature = "code-act-qjs")]
#[test]
fn spoofed_interrupted_errors_and_real_tojson_timeout_match_node() {
    // 1. toJSON() throwing spoofed "InternalError: interrupted" must NOT be misclassified as timeout.
    let to_json_spoof_interrupt = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"return { toJSON() { throw "InternalError: interrupted"; } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(to_json_spoof_interrupt.exit_code, Some(0));
    assert_eq!(
        to_json_spoof_interrupt.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act result is not JSON-serializable" })
    );

    // 2. Direct throw of "InternalError: interrupted" (string or Error-like object) must NOT be misclassified as timeout.
    let throw_spoof_str = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"throw "InternalError: interrupted";"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(throw_spoof_str.exit_code, Some(0));
    assert_eq!(
        throw_spoof_str.done,
        json!({ "type": "done", "ok": false, "error": "InternalError: interrupted" })
    );

    let throw_spoof_obj = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 2500,
            "helpText": "",
            "code": r#"throw { name: "InternalError", message: "interrupted" };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(throw_spoof_obj.exit_code, Some(0));
    assert_eq!(
        throw_spoof_obj.done,
        json!({ "type": "done", "ok": false, "error": "InternalError: interrupted" })
    );

    // 3. Genuine infinite loop inside toJSON() triggers the real host interrupt handler and times out cleanly.
    let to_json_real_loop = run_code_act(
        json!({
            "type": "init",
            "mode": "browser",
            "timeoutMs": 150,
            "helpText": "",
            "code": r#"return { toJSON() { while (true) {} } };"#
        }),
        |_| unreachable!(),
    );
    assert_eq!(to_json_real_loop.exit_code, Some(0));
    assert_eq!(
        to_json_real_loop.done,
        json!({ "type": "done", "ok": false, "error": "Code-Act script timed out after 150ms" })
    );
}
