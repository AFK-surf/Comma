//! A station on this machine that speaks `comma/mesh/1` (clients/packages/mesh/README.md), for the end-to-end tests of
//! a client that reaches stations through this crate's C ABI (clients/pion/packages/comma_desktop/mesh_e2e). It binds
//! on loopback with no relay and prints one line, `{"id":<endpoint id>,"addr":"127.0.0.1:<port>"}`, then serves until
//! its standard input closes.
//!
//! - The control stream admits the credential `good` (`welcome`, and `renewed` for a `credential` frame of it), and
//!   `stale`, whose requests answer `credential_expired` until a `credential` frame of `good` renews it (`stale` again is
//!   refused: a renewal must bring a fresh credential). It
//!   answers `garbage` with a frame that is not JSON, and refuses any other (`refused` with `unauthorized`, then the
//!   connection is closed with code 1).
//! - A station's API, as much as a new Task and its chat need, kept in memory for the run: `GET /overview` (one
//!   profile), `POST /sessions` (a Task's chat, made once by its `idempotency-key`), `GET /threads/:id`,
//!   `GET /threads/:id/entries` (`?after=`, `?before=`, `?limit=`), and `POST /threads/:id/messages` (a person's message,
//!   once by its key, and the agent's answer `Echo: <text>` after it), and `GET /chats` (a row for each chat).
//! - `/events` answers an event stream: its head (with `comma-station-resumed: 1` when asked `?since=`), then two `chat`
//!   events (`ab.2`, `ab.3`), and stays open until the client gives it up.
//! - `/.mesh/ping` answers 204. `/fail` answers an `error` frame (`internal`). `/early` answers 413 before it reads the
//!   body, and stops reading it. `/wait/…` answers as any other path, 300 ms after it read the request; `/hold/<ms>` the same, `<ms>` after. `/big` answers 200 with 64 KiB of `a` in the frame's own packet and ends; `/drip` the same 64 KiB in 4 KiB writes
//!   20 ms apart, as a reader that paces itself meets it. Any other
//!   path answers 200 with a JSON body that says the method, the path, the headers and the request's body as text.
//! - With `MESH_STATION_SALIX=<url>` (a test's Comma client relay, examples/salix_relay.rs) it is reachable through
//!   Salix too: bound with the Salix transport, its packets carried on a socket there (ticket `station.<pid>`), as a
//!   client's are (src/carry.rs); the line it prints then waits until that socket registered. `MESH_STATION_KEY=<n>`
//!   binds it with another key (each of its 32 bytes `n`; 42 when not given). With `MESH_STATION_MDNS=1` (built with
//!   `--features lookup`) it advertises `comma-station` on the LAN by mDNS, as an enrolled station does.

#[path = "../src/carry.rs"]
#[allow(dead_code)]
mod carry;
#[path = "../../../../../systems/station/native/mesh/src/salix.rs"]
#[allow(dead_code)]
mod salix;

use iroh::endpoint::{Connection, RecvStream, SendStream, presets::Minimal};
use iroh::{Endpoint, RelayMode, SecretKey};
use serde_json::{Value, json};
use std::io::Read;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

/// The station's chats: thread → its entries; the writes kept by key (their answers).
#[derive(Default)]
struct Api {
    threads: HashMap<u64, Vec<Value>>,
    kept: HashMap<String, Value>,
}

type Shared = Arc<Mutex<Api>>;

fn header(req: &Value, name: &str) -> String {
    req["headers"].as_array().into_iter().flatten().find(|h| h[0].as_str() == Some(name)).and_then(|h| h[1].as_str()).unwrap_or_default().to_string()
}

fn query(path: &str, key: &str) -> Option<i64> {
    let q = path.split_once('?')?.1;
    q.split('&').find_map(|kv| kv.split_once('=').filter(|(k, _)| *k == key).and_then(|(_, v)| v.parse().ok()))
}

fn entry(n: u64, kind: &str, author: &str, text: &str) -> Value {
    json!({ "n": n, "kind": "message", "authorKind": kind, "author": author, "authorName": author, "text": text, "at": 1_700_000_000_000u64 + n })
}

/// The station's API: the answer (status, body) for a request it knows; None for any other path.
fn api(state: &Shared, method: &str, path: &str, req: &Value, body: &[u8]) -> Option<(u16, Value)> {
    let mut st = state.lock().unwrap();
    let key = header(req, "idempotency-key");
    if method != "GET" && !key.is_empty() {
        if let Some(kept) = st.kept.get(&key) {
            return Some((200, kept.clone()));
        }
    }
    let base = path.split('?').next().unwrap_or_default();
    let parts: Vec<&str> = base.trim_start_matches('/').split('/').collect();
    let answer = match (method, parts.as_slice()) {
        ("GET", ["overview"]) => json!({ "profiles": [{ "id": "default", "name": "Default", "runtimes": ["claude"], "model": "sonnet", "models": ["sonnet", "opus"] }] }),
        ("POST", ["sessions"]) => {
            let id = st.threads.len() as u64 + 1;
            st.threads.insert(id, Vec::new());
            json!({ "key": format!("sess_{id}"), "thread": { "id": id } })
        }
        ("GET", ["chats"]) => {
            let mut ids: Vec<&u64> = st.threads.keys().collect();
            ids.sort();
            Value::Array(ids.into_iter().map(|id| json!({ "id": format!("sess_{id}"), "session": format!("sess_{id}"), "thread": id, "title": null, "agents": [], "last": null, "unread": false, "lastActiveAt": 0 })).collect())
        }
        ("GET", ["threads", id]) => {
            let entries = st.threads.get(&id.parse().ok()?)?;
            json!({ "id": id.parse::<u64>().ok()?, "last": entries.len() })
        }
        ("GET", ["threads", id, "entries"]) => {
            let entries = st.threads.get(&id.parse().ok()?)?;
            let after = query(path, "after").unwrap_or(0);
            let before = query(path, "before").unwrap_or(i64::MAX);
            let limit = query(path, "limit").unwrap_or(500) as usize;
            let picked: Vec<Value> = entries.iter().filter(|e| e["n"].as_i64().is_some_and(|n| n > after && n < before)).cloned().collect();
            let from = picked.len().saturating_sub(limit);
            json!({ "last": entries.len(), "entries": picked[from..].to_vec() })
        }
        ("POST", ["threads", id, "messages"]) => {
            let said: Value = serde_json::from_slice(body).ok()?;
            let text = said["text"].as_str().unwrap_or_default().to_string();
            let entries = st.threads.get_mut(&id.parse().ok()?)?;
            let n = entries.len() as u64 + 1;
            entries.push(entry(n, "person", "lin@example.com", &text));
            entries.push(entry(n + 1, "agent", "claude", &format!("Echo: {text}")));
            json!({ "n": n })
        }
        _ => return None,
    };
    if method != "GET" && !key.is_empty() {
        st.kept.insert(key, answer.clone());
    }
    Some((200, answer))
}

const ALPN: &[u8] = b"comma/mesh/1";
const MAX_FRAME: usize = 64 * 1024;

async fn frame(recv: &mut RecvStream, buf: &mut Vec<u8>) -> Option<Value> {
    loop {
        if buf.len() >= 4 {
            let n = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
            if n > MAX_FRAME {
                return None;
            }
            if buf.len() >= 4 + n {
                let v = serde_json::from_slice(&buf[4..4 + n]).ok();
                buf.drain(..4 + n);
                return v;
            }
        }
        let mut chunk = vec![0u8; 64 * 1024];
        match recv.read(&mut chunk).await {
            Ok(Some(k)) => buf.extend_from_slice(&chunk[..k]),
            _ => return None,
        }
    }
}

async fn send_frame(send: &mut SendStream, v: &Value) -> bool {
    let body = serde_json::to_vec(v).unwrap_or_default();
    let mut out = (body.len() as u32).to_be_bytes().to_vec();
    out.extend_from_slice(&body);
    send.write_all(&out).await.is_ok()
}

/// Whether the connection was let in, and whether its credential has expired (until it is renewed).
async fn control(conn: Connection, expired: Arc<AtomicBool>) -> bool {
    let Ok((mut send, mut recv)) = conn.accept_bi().await else { return false };
    let mut buf = Vec::new();
    let Some(hello) = frame(&mut recv, &mut buf).await else { return false };
    let ok = hello["type"] == "hello" && hello["version"] == 1;
    if ok && hello["credential"] == "garbage" {
        let _ = send.write_all(b"\x00\x00\x00\x05hello").await;
        let _ = send.finish();
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        return false;
    }
    if !ok || (hello["credential"] != "good" && hello["credential"] != "stale") {
        send_frame(&mut send, &json!({ "type": "refused", "code": "unauthorized", "message": "The credential was refused." })).await;
        let _ = send.finish();
        // Let the refusal reach the client before the connection goes.
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        conn.close(1u32.into(), b"unauthorized");
        return false;
    }
    expired.store(hello["credential"] == "stale", Ordering::SeqCst);
    send_frame(&mut send, &json!({ "type": "welcome" })).await;
    tokio::spawn(async move {
        while let Some(f) = frame(&mut recv, &mut buf).await {
            let answer = if f["type"] == "credential" && f["credential"] == "good" {
                expired.store(false, Ordering::SeqCst);
                json!({ "type": "renewed" })
            } else {
                json!({ "type": "refused", "code": "unauthorized", "message": "The credential was refused." })
            };
            if !send_frame(&mut send, &answer).await {
                break;
            }
        }
    });
    true
}

async fn request(mut send: SendStream, mut recv: RecvStream, expired: Arc<AtomicBool>, state: Shared) {
    let mut buf = Vec::new();
    let Some(req) = frame(&mut recv, &mut buf).await else { return };
    let path = req["path"].as_str().unwrap_or_default().to_string();
    if expired.load(Ordering::SeqCst) && path != "/.mesh/ping" {
        send_frame(&mut send, &json!({ "type": "error", "code": "credential_expired", "message": "The credential expired." })).await;
        let _ = send.finish();
        let _ = recv.stop(1u32.into());
        let _ = send.stopped().await;
        return;
    }
    if path == "/early" {
        send_frame(&mut send, &json!({ "type": "response", "status": 413, "headers": [] })).await;
        let _ = send.write_all(b"too large").await;
        let _ = send.finish();
        let _ = recv.stop(1u32.into());
        let _ = send.stopped().await;
        return;
    }
    if path == "/events" || path.starts_with("/events?") {
        // An event stream: its head (resumed when asked from an event it gave), then two `chat` events a moment apart,
        // open until the client gives it up.
        let mut headers = vec![json!(["content-type", "text/event-stream"])];
        if path.contains("since=") {
            headers.push(json!(["comma-station-resumed", "1"]));
        }
        send_frame(&mut send, &json!({ "type": "response", "status": 200, "headers": headers })).await;
        for n in [2u64, 3] {
            let row = json!({ "id": format!("sess_{n}"), "session": format!("sess_{n}"), "thread": n });
            let _ = send.write_all(format!("id: ab.{n}\nevent: chat\ndata: {row}\n\n").as_bytes()).await;
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
        let _ = send.stopped().await;
        return;
    }
    if path == "/drip" {
        send_frame(&mut send, &json!({ "type": "response", "status": 200, "headers": [] })).await;
        for _ in 0..16 {
            if send.write_all(&[b'a'; 4096]).await.is_err() {
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let _ = send.finish();
        let _ = send.stopped().await;
        return;
    }
    if path == "/big" {
        let head = json!({ "type": "response", "status": 200, "headers": [] });
        let body = serde_json::to_vec(&head).unwrap_or_default();
        let mut out = (body.len() as u32).to_be_bytes().to_vec();
        out.extend_from_slice(&body);
        out.extend(std::iter::repeat_n(b'a', 64 * 1024));
        let _ = send.write_all(&out).await;
        let _ = send.finish();
        let _ = send.stopped().await;
        return;
    }
    let mut body = buf;
    let mut chunk = vec![0u8; 64 * 1024];
    while let Ok(Some(k)) = recv.read(&mut chunk).await {
        body.extend_from_slice(&chunk[..k]);
    }
    if let Some((status, answer)) = api(&state, req["method"].as_str().unwrap_or_default(), &path, &req, &body) {
        send_frame(&mut send, &json!({ "type": "response", "status": status, "headers": [["content-type", "application/json"]] })).await;
        let _ = send.write_all(&serde_json::to_vec(&answer).unwrap_or_default()).await;
        let _ = send.finish();
        let _ = send.stopped().await;
        return;
    }
    if path.starts_with("/wait/") {
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    }
    if let Some(ms) = path.strip_prefix("/hold/").and_then(|ms| ms.parse::<u64>().ok()) {
        tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
    }
    if path == "/.mesh/ping" {
        send_frame(&mut send, &json!({ "type": "response", "status": 204, "headers": [] })).await;
    } else if path == "/fail" {
        send_frame(&mut send, &json!({ "type": "error", "code": "internal", "message": "The handler failed." })).await;
    } else {
        send_frame(&mut send, &json!({ "type": "response", "status": 200, "headers": [["content-type", "application/json"]] })).await;
        let echo = json!({ "method": req["method"], "path": path, "headers": req["headers"], "body": String::from_utf8_lossy(&body) });
        let _ = send.write_all(&serde_json::to_vec(&echo).unwrap_or_default()).await;
    }
    let _ = send.finish();
    let _ = send.stopped().await;
}

fn main() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let salix_url = std::env::var("MESH_STATION_SALIX").unwrap_or_default();
    #[cfg(feature = "lookup")]
    let advertise_mdns = std::env::var("MESH_STATION_MDNS").as_deref() == Ok("1");
    // (a second station on the machine takes another key: `MESH_STATION_KEY`, one byte)
    let key = SecretKey::from_bytes(&[std::env::var("MESH_STATION_KEY").ok().and_then(|k| k.parse().ok()).unwrap_or(42u8); 32]);
    let (endpoint, _carried) = runtime.block_on(async {
        let mut builder = Endpoint::builder(Minimal).secret_key(key.clone()).alpns(vec![ALPN.to_vec()]).relay_mode(RelayMode::Disabled);
        #[cfg(feature = "lookup")]
        if advertise_mdns {
            builder = builder.address_lookup(iroh_mdns_address_lookup::MdnsAddressLookup::builder().service_name("comma-station"));
        }
        let mut relay = None;
        if !salix_url.is_empty() {
            let (transport, queues) = salix::transport(key.public());
            builder = builder.add_custom_transport(transport);
            relay = Some(queues);
        }
        let endpoint = builder.bind().await.unwrap();
        let carried = match relay {
            Some(queues) => {
                let carriers = carry::Carriers::start(queues, key.clone());
                Some(carriers.carry(&salix_url, &format!("station.{}", std::process::id())).await.expect("the station's socket through Salix registered"))
            }
            None => None,
        };
        (endpoint, carried)
    });
    let port = endpoint.bound_sockets().iter().find(|a| a.is_ipv4()).unwrap().port();
    println!("{}", json!({ "id": hex::encode(endpoint.id().as_bytes()), "addr": format!("127.0.0.1:{port}") }));
    let state: Shared = Arc::default();
    runtime.spawn(async move {
        while let Some(incoming) = endpoint.accept().await {
            let state = state.clone();
            tokio::spawn(async move {
                let Ok(conn) = incoming.await else { return };
                let expired = Arc::new(AtomicBool::new(false));
                if !control(conn.clone(), expired.clone()).await {
                    return;
                }
                while let Ok((send, recv)) = conn.accept_bi().await {
                    tokio::spawn(request(send, recv, expired.clone(), state.clone()));
                }
            });
        }
    });
    let mut sink = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut sink);
}
