//! Comma's client relay (`CommaWeb.ClientRelaySocket`, `GET /v1/comma/station-relay?ticket=…`) on this machine, for the
//! end-to-end tests of a client that is carried through Salix (clients/pion/packages/comma_mesh/e2e,
//! clients/pion/packages/comma_net/mesh_e2e). It serves plain WebSockets on loopback and prints one line,
//! `{"url":"ws://127.0.0.1:<port>/v1/comma/station-relay"}`, then serves until its standard input closes.
//!
//! - A ticket opens one socket, once (`<id>.<secret>`): used again, or one whose id is `denied`, gets HTTP 401 before
//!   the upgrade, as a ticket that does not redeem does.
//! - On connect it sends `{"type":"challenge","challenge"}`; a `register` whose Ed25519 signature by `endpoint_id` over
//!   `comma-salix-relay-v1:<ticket id>:<challenge>` holds is answered `{"type":"registered"}`, any other closes it
//!   (4003).
//! - Then a binary frame (kind 1, the peer's endpoint id, the packet) goes to the socket that peer registered on, as kind
//!   1, the sender's id, the packet; a frame for a peer not registered is dropped. A text `ping` is answered `pong`.
//!
//! - A ticket whose id is `d<ms>-…` (`d40-1.secret`) makes its socket that much slower each way: a frame it sends and a
//!   frame sent to it arrive that many milliseconds later, as Salix's trip through the cloud is slower than a direct
//!   path. Other tickets add nothing, so on loopback Salix and a direct path tie.
//! - With `SALIX_RELAY_LOG=<file>` it appends `registered <ticket id>` and `closed <ticket id>` lines there as each
//!   socket registers and closes, so a test sees a socket really closed.
//!
//! Every endpoint registers the same way: the test's station is carried here as a client is, so one relay passes the
//! packets both ways (Salix's own station socket differs, not what it carries).
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine as _;
use futures_util::{SinkExt, StreamExt};
use iroh::PublicKey;
use serde_json::{Value, json};
use tokio::sync::mpsc;
use tokio::time::Instant;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::http;
use tokio_tungstenite::tungstenite::protocol::CloseFrame;
use tokio_tungstenite::tungstenite::protocol::frame::coding::CloseCode;

const FRAME: u8 = 1;

fn note(line: String) {
    if let Ok(path) = std::env::var("SALIX_RELAY_LOG") {
        use std::io::Write as _;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(f, "{line}");
        }
    }
}

#[derive(Default)]
struct Relay {
    used: HashSet<String>,
    /// Each registered socket: where its frames go, and how much slower it is each way.
    sockets: HashMap<[u8; 32], (mpsc::UnboundedSender<(Instant, Message)>, Duration)>,
}

type Shared = Arc<Mutex<Relay>>;

fn ticket_of(uri: &str) -> Option<String> {
    let query = uri.split_once('?')?.1;
    query.split('&').find_map(|kv| kv.strip_prefix("ticket=")).map(|t| t.replace("%2E", "."))
}

async fn serve(stream: tokio::net::TcpStream, relay: Shared, n: u64) {
    let mut ticket = String::new();
    let accepted = tokio_tungstenite::accept_hdr_async(stream, |req: &Request, res: Response| -> Result<Response, ErrorResponse> {
        let t = ticket_of(&req.uri().to_string()).unwrap_or_default();
        let fresh = !t.is_empty() && !t.starts_with("denied.") && relay.lock().unwrap().used.insert(t.clone());
        if !fresh {
            return Err(http::Response::builder().status(401).body(None).unwrap());
        }
        ticket = t;
        Ok(res)
    })
    .await;
    let Ok(socket) = accepted else { return };
    let (mut write, mut read) = socket.split();
    let challenge = format!("challenge-{n}");
    if write.send(Message::text(json!({ "type": "challenge", "challenge": challenge }).to_string())).await.is_err() {
        return;
    }
    // The register: its endpoint id, proven by its signature.
    let ticket_id = ticket.split('.').next().unwrap_or_default().to_owned();
    let slower = Duration::from_millis(
        ticket_id.strip_prefix('d').and_then(|rest| rest.split('-').next()).and_then(|ms| ms.parse().ok()).unwrap_or(0),
    );
    let me: [u8; 32] = loop {
        let Some(Ok(message)) = read.next().await else { return };
        let Message::Text(text) = message else { continue };
        let said: Value = serde_json::from_str(text.as_str()).unwrap_or_default();
        if said["type"] != "register" {
            continue;
        }
        let id = hex::decode(said["endpoint_id"].as_str().unwrap_or_default()).unwrap_or_default();
        let signature = base64::engine::general_purpose::STANDARD.decode(said["signature"].as_str().unwrap_or_default()).unwrap_or_default();
        let proven = <[u8; 32]>::try_from(id.as_slice()).ok().and_then(|id| {
            let key = PublicKey::from_bytes(&id).ok()?;
            let signature = iroh::Signature::from_bytes(&<[u8; 64]>::try_from(signature.as_slice()).ok()?);
            key.verify(format!("comma-salix-relay-v1:{ticket_id}:{challenge}").as_bytes(), &signature).ok()?;
            Some(id)
        });
        match proven {
            Some(id) => break id,
            None => {
                let _ = write.send(Message::Close(Some(CloseFrame { code: CloseCode::Library(4003), reason: "refused".into() }))).await;
                return;
            }
        }
    };
    let (to_me, mut mine) = mpsc::unbounded_channel::<(Instant, Message)>();
    relay.lock().unwrap().sockets.insert(me, (to_me.clone(), slower));
    if write.send(Message::text(json!({ "type": "registered" }).to_string())).await.is_err() {
        relay.lock().unwrap().sockets.remove(&me);
        return;
    }
    note(format!("registered {ticket_id}"));
    let writer = tokio::spawn(async move {
        while let Some((at, message)) = mine.recv().await {
            tokio::time::sleep_until(at).await;
            if write.send(message).await.is_err() {
                break;
            }
        }
    });
    while let Some(Ok(message)) = read.next().await {
        match message {
            Message::Binary(frame) if frame.len() >= 33 && frame[0] == FRAME => {
                let to: [u8; 32] = frame[1..33].try_into().unwrap();
                let peer = relay.lock().unwrap().sockets.get(&to).cloned();
                if let Some(peer) = peer {
                    let mut out = Vec::with_capacity(frame.len());
                    out.push(FRAME);
                    out.extend_from_slice(&me);
                    out.extend_from_slice(&frame[33..]);
                    let _ = peer.0.send((Instant::now() + slower + peer.1, Message::binary(out)));
                }
            }
            Message::Text(text) if text.as_str() == "ping" => {
                let _ = to_me.send((Instant::now(), Message::text("pong")));
            }
            Message::Close(_) => break,
            _ => {}
        }
    }
    {
        let mut relay = relay.lock().unwrap();
        if relay.sockets.get(&me).is_some_and(|s| s.0.same_channel(&to_me)) {
            relay.sockets.remove(&me);
        }
    }
    writer.abort();
    note(format!("closed {ticket_id}"));
}

fn main() {
    let runtime = tokio::runtime::Runtime::new().unwrap();
    let listener = runtime.block_on(tokio::net::TcpListener::bind("127.0.0.1:0")).unwrap();
    let port = listener.local_addr().unwrap().port();
    println!("{}", json!({ "url": format!("ws://127.0.0.1:{port}/v1/comma/station-relay") }));
    let relay: Shared = Arc::default();
    runtime.spawn(async move {
        let mut n = 0u64;
        while let Ok((stream, _)) = listener.accept().await {
            n += 1;
            // As Salix's own server has it: small frames are not held for the peer's delayed ACK.
            let _ = stream.set_nodelay(true);
            tokio::spawn(serve(stream, relay.clone(), n));
        }
    });
    let mut sink = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut sink);
}
