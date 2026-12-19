//! Minimal Rust WebRTC + OpenH264 + Opus media transport C-ABI for SkydiveHost.
//!
//! Strictly media-only: no HTTP, TLS, OAuth, OS capture/input, or business protocol.
//! All signaling, OAuth, protocol, SEI construction, and OS I/O live in Pion + thin C/ObjC.

use anyhow::{Result, bail};
use bytes::{Bytes, BytesMut};
use openh264::OpenH264API;
use openh264::encoder::{
    BitRate, Encoder, EncoderConfig, FrameRate, IntraFramePeriod, Level, Profile, RateControlMode,
    SpsPpsStrategy, UsageType, VuiConfig,
};
use openh264::formats::{BgraSliceU8, YUVBuffer};
use rtc::ice::mdns::MulticastDnsMode;
use rtc::interceptor::Registry;
use rtc::media::Sample;
use rtc::media_stream::MediaStreamTrack;
use rtc::peer_connection::configuration::RTCConfigurationBuilder;
use rtc::peer_connection::configuration::interceptor_registry::register_default_interceptors;
use rtc::peer_connection::configuration::media_engine::{
    MIME_TYPE_H264, MIME_TYPE_OPUS, MediaEngine,
};
use rtc::peer_connection::sdp::RTCSessionDescription;
use rtc::peer_connection::transport::RTCIceServer;
use rtc::rtp_transceiver::PayloadType;
use rtc::rtp_transceiver::rtp_sender::{
    RTCRtpCodec, RTCRtpCodecParameters, RTCRtpCodingParameters, RTCRtpEncodingParameters,
    RtpCodecKind,
};
use std::collections::VecDeque;
use std::ffi::{CStr, CString, c_char};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::runtime::Runtime;
use tokio::sync::mpsc;
use webrtc::data_channel::{DataChannel, DataChannelEvent, RTCDataChannelInit};
use webrtc::media_stream::track_local::TrackLocal;
use webrtc::media_stream::track_local::static_sample::TrackLocalStaticSample;
use webrtc::media_stream::track_remote::{TrackRemote, TrackRemoteEvent};
use webrtc::peer_connection::{
    PeerConnection, PeerConnectionBuilder, PeerConnectionEventHandler, RTCIceCandidateType,
    RTCIceConnectionState, RTCIceGatheringState, RTCPeerConnectionIceEvent, RTCPeerConnectionState,
    SettingEngineBuilder,
};
use webrtc::rtp_transceiver::RtpSender;

const OPUS_SILENCE: [u8; 3] = [0xF8, 0xFF, 0xFE];
const MAX_RX_PCM_SAMPLES: usize = 48_000;
/// Total budget for local ICE gathering before the offer is returned.
const GATHER_BUDGET: Duration = Duration::from_secs(5);
/// After the first server-reflexive candidate, wait at most this long for more of the same batch.
const SRFLX_GRACE: Duration = Duration::from_millis(350);

// PeerConnection state codes (`pc_state`).
const PC_NEW: u8 = 0;
const PC_CONNECTING: u8 = 1;
const PC_CONNECTED: u8 = 2;
const PC_DISCONNECTED: u8 = 3;
const PC_FAILED: u8 = 4;
const PC_CLOSED: u8 = 5;
// ICE connection state codes (`ice_state`).
const ICE_NEW: u8 = 0;
const ICE_CHECKING: u8 = 1;
const ICE_CONNECTED: u8 = 2;
const ICE_COMPLETED: u8 = 3;
const ICE_DISCONNECTED: u8 = 4;
const ICE_FAILED: u8 = 5;
const ICE_CLOSED: u8 = 6;
// DataChannel state codes (`dc_state`).
const DC_WAITING: u8 = 0;
const DC_OPEN: u8 = 1;
const DC_CLOSED: u8 = 2;

fn pc_state_code(state: RTCPeerConnectionState) -> u8 {
    match state {
        RTCPeerConnectionState::Connecting => PC_CONNECTING,
        RTCPeerConnectionState::Connected => PC_CONNECTED,
        RTCPeerConnectionState::Disconnected => PC_DISCONNECTED,
        RTCPeerConnectionState::Failed => PC_FAILED,
        RTCPeerConnectionState::Closed => PC_CLOSED,
        _ => PC_NEW,
    }
}

fn ice_state_code(state: RTCIceConnectionState) -> u8 {
    match state {
        RTCIceConnectionState::Checking => ICE_CHECKING,
        RTCIceConnectionState::Connected => ICE_CONNECTED,
        RTCIceConnectionState::Completed => ICE_COMPLETED,
        RTCIceConnectionState::Disconnected => ICE_DISCONNECTED,
        RTCIceConnectionState::Failed => ICE_FAILED,
        RTCIceConnectionState::Closed => ICE_CLOSED,
        _ => ICE_NEW,
    }
}

fn pc_state_name(code: u8) -> &'static str {
    match code {
        PC_CONNECTING => "connecting",
        PC_CONNECTED => "connected",
        PC_DISCONNECTED => "disconnected",
        PC_FAILED => "failed",
        PC_CLOSED => "closed",
        _ => "new",
    }
}

fn ice_state_name(code: u8) -> &'static str {
    match code {
        ICE_CHECKING => "checking",
        ICE_CONNECTED => "connected",
        ICE_COMPLETED => "completed",
        ICE_DISCONNECTED => "disconnected",
        ICE_FAILED => "failed",
        ICE_CLOSED => "closed",
        _ => "new",
    }
}

fn dc_state_name(code: u8) -> &'static str {
    match code {
        DC_OPEN => "open",
        DC_CLOSED => "closed",
        _ => "waiting",
    }
}

/// Counts the `a=candidate:` lines of an SDP by transport: `(udp, tcp)`.
fn count_remote_candidates(sdp: &str) -> (u32, u32) {
    let mut udp = 0;
    let mut tcp = 0;
    for line in sdp.lines() {
        let Some(rest) = line.trim().strip_prefix("a=candidate:") else {
            continue;
        };
        match rest.split_whitespace().nth(2) {
            Some(t) if t.eq_ignore_ascii_case("udp") => udp += 1,
            Some(t) if t.eq_ignore_ascii_case("tcp") => tcp += 1,
            _ => {}
        }
    }
    (udp, tcp)
}

/// An open DataChannel stays usable across transient ICE disconnects.
fn link_connected(pc: u8, ice: u8, dc: u8) -> bool {
    dc == DC_OPEN
        && !matches!(pc, PC_FAILED | PC_CLOSED)
        && !matches!(ice, ICE_FAILED | ICE_CLOSED)
}

fn link_failed(pc: u8, ice: u8, dc: u8) -> bool {
    matches!(pc, PC_FAILED | PC_CLOSED) || matches!(ice, ICE_FAILED | ICE_CLOSED) || dc == DC_CLOSED
}

static SSRC_SEQ: AtomicU32 = AtomicU32::new(1);

fn next_ssrc() -> u32 {
    let t = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0x1234_5678);
    let seq = SSRC_SEQ.fetch_add(1, Ordering::Relaxed);
    t.wrapping_mul(1_664_525)
        .wrapping_add(seq.wrapping_mul(1_013_904_223))
        | 1
}

fn codec_params(kind: RtpCodecKind) -> RTCRtpCodecParameters {
    match kind {
        RtpCodecKind::Video => RTCRtpCodecParameters {
            rtp_codec: RTCRtpCodec {
                mime_type: MIME_TYPE_H264.to_owned(),
                clock_rate: 90_000,
                channels: 0,
                sdp_fmtp_line:
                    "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f"
                        .to_owned(),
                rtcp_feedback: vec![],
            },
            payload_type: 102,
            ..Default::default()
        },
        _ => RTCRtpCodecParameters {
            rtp_codec: RTCRtpCodec {
                mime_type: MIME_TYPE_OPUS.to_owned(),
                clock_rate: 48_000,
                channels: 2,
                sdp_fmtp_line: "minptime=10;useinbandfec=1".to_owned(),
                rtcp_feedback: vec![],
            },
            payload_type: 111,
            ..Default::default()
        },
    }
}

fn build_media_engine() -> Result<MediaEngine> {
    let mut media = MediaEngine::default();
    media.register_codec(codec_params(RtpCodecKind::Video), RtpCodecKind::Video)?;
    media.register_codec(codec_params(RtpCodecKind::Audio), RtpCodecKind::Audio)?;
    Ok(media)
}

fn local_track(kind: RtpCodecKind, id: &str, ssrc: u32) -> Result<Arc<TrackLocalStaticSample>> {
    let c = codec_params(kind);
    Ok(Arc::new(TrackLocalStaticSample::new(
        Instant::now(),
        MediaStreamTrack::new(
            "skydive".to_owned(),
            id.to_owned(),
            id.to_owned(),
            kind,
            vec![RTCRtpEncodingParameters {
                rtp_coding_parameters: RTCRtpCodingParameters {
                    ssrc: Some(ssrc),
                    ..Default::default()
                },
                codec: c.rtp_codec.clone(),
                ..Default::default()
            }],
        ),
    )?))
}

async fn negotiated_pt(sender: &Arc<dyn RtpSender>) -> Option<PayloadType> {
    sender
        .get_parameters()
        .await
        .ok()?
        .rtp_parameters
        .codecs
        .first()
        .map(|c| c.payload_type)
}

fn make_h264_encoder(w: u32, h: u32, fps: f32) -> Result<Encoder> {
    anyhow::ensure!(
        w.div_ceil(16) * h.div_ceil(16) <= 3600,
        "Level 3.1 dimensions exceeded"
    );
    let rate = (w as f32 * h as f32 * fps.powf(0.6) * 0.85).round() as u32;
    let cfg = EncoderConfig::new()
        .usage_type(UsageType::CameraVideoRealTime)
        .profile(Profile::Baseline)
        .level(Level::Level_3_1)
        .sps_pps_strategy(SpsPpsStrategy::ConstantId)
        .vui(VuiConfig::bt601())
        .skip_frames(false)
        .rate_control_mode(RateControlMode::Quality)
        .scene_change_detect(false)
        .background_detection(false)
        .adaptive_quantization(false)
        .max_frame_rate(FrameRate::from_hz(fps))
        .bitrate(BitRate::from_bps(rate.clamp(500_000, 3_200_000)))
        .intra_frame_period(IntraFramePeriod::from_num_frames((fps * 2.0) as u32));
    Ok(Encoder::with_api_config(OpenH264API::from_source(), cfg)?)
}

struct OpusEncoder {
    ptr: *mut unsafe_libopus::OpusEncoder,
}

unsafe impl Send for OpusEncoder {}

impl OpusEncoder {
    fn new() -> Result<Self> {
        let mut err: i32 = 0;
        let ptr = unsafe {
            unsafe_libopus::opus_encoder_create(
                48_000,
                1,
                unsafe_libopus::OPUS_APPLICATION_VOIP as i32,
                &mut err,
            )
        };
        if ptr.is_null() || err != 0 {
            bail!("opus_encoder_create failed: {err}");
        }
        Ok(Self { ptr })
    }

    fn encode_frame(&mut self, pcm: &[i16], out: &mut [u8]) -> Result<usize> {
        let n = unsafe {
            unsafe_libopus::opus_encode(
                self.ptr,
                pcm.as_ptr(),
                pcm.len() as i32,
                out.as_mut_ptr(),
                out.len() as i32,
            )
        };
        if n < 0 {
            bail!("opus_encode failed: {n}");
        }
        Ok(n as usize)
    }
}

impl Drop for OpusEncoder {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { unsafe_libopus::opus_encoder_destroy(self.ptr) };
        }
    }
}

struct OpusDecoder {
    ptr: *mut unsafe_libopus::OpusDecoder,
}

unsafe impl Send for OpusDecoder {}

impl OpusDecoder {
    fn new() -> Result<Self> {
        let mut err: i32 = 0;
        let ptr = unsafe { unsafe_libopus::opus_decoder_create(48_000, 1, &mut err) };
        if ptr.is_null() || err != 0 {
            bail!("opus_decoder_create failed: {err}");
        }
        Ok(Self { ptr })
    }

    fn decode(&mut self, packet: &[u8], out: &mut [i16]) -> Result<usize> {
        let n = unsafe {
            unsafe_libopus::opus_decode(
                self.ptr,
                packet.as_ptr(),
                packet.len() as i32,
                out.as_mut_ptr(),
                out.len() as i32,
                0,
            )
        };
        if n < 0 {
            bail!("opus_decode failed: {n}");
        }
        Ok(n as usize)
    }
}

impl Drop for OpusDecoder {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { unsafe_libopus::opus_decoder_destroy(self.ptr) };
        }
    }
}

struct ClientHandler {
    gathered: mpsc::Sender<()>,
    srflx_ready: mpsc::Sender<()>,
    pc_state: Arc<AtomicU8>,
    ice_state: Arc<AtomicU8>,
    local_host_count: Arc<AtomicU32>,
    local_srflx_count: Arc<AtomicU32>,
    rx_pcm: Arc<Mutex<VecDeque<i16>>>,
    stop: Arc<AtomicBool>,
}

impl PeerConnectionEventHandler for ClientHandler {
    fn on_track<'life0, 'async_trait>(
        &'life0 self,
        track: Arc<dyn TrackRemote>,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        let rx_pcm = self.rx_pcm.clone();
        let stop = self.stop.clone();
        Box::pin(async move {
            if track.kind().await != RtpCodecKind::Audio {
                return;
            }
            tokio::spawn(async move {
                let Ok(mut dec) = OpusDecoder::new() else {
                    return;
                };
                let mut pcm_buf = vec![0i16; 2880];
                while !stop.load(Ordering::Relaxed) {
                    let Some(ev) = track.poll().await else {
                        break;
                    };
                    let TrackRemoteEvent::OnRtpPacket(rtp) = ev else {
                        continue;
                    };
                    if let Ok(samples) = dec.decode(&rtp.payload, &mut pcm_buf) {
                        if let Ok(mut q) = rx_pcm.lock() {
                            for &s in &pcm_buf[..samples] {
                                if q.len() >= MAX_RX_PCM_SAMPLES {
                                    q.pop_front();
                                }
                                q.push_back(s);
                            }
                        }
                    }
                }
            });
        })
    }

    fn on_ice_gathering_state_change<'life0, 'async_trait>(
        &'life0 self,
        state: RTCIceGatheringState,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        let tx = self.gathered.clone();
        Box::pin(async move {
            if state == RTCIceGatheringState::Complete {
                let _ = tx.try_send(());
            }
        })
    }

    fn on_connection_state_change<'life0, 'async_trait>(
        &'life0 self,
        state: RTCPeerConnectionState,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        self.pc_state.store(pc_state_code(state), Ordering::Release);
        Box::pin(async move {})
    }

    fn on_ice_connection_state_change<'life0, 'async_trait>(
        &'life0 self,
        state: RTCIceConnectionState,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        self.ice_state
            .store(ice_state_code(state), Ordering::Release);
        Box::pin(async move {})
    }

    fn on_ice_candidate<'life0, 'async_trait>(
        &'life0 self,
        event: RTCPeerConnectionIceEvent,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        match event.candidate.typ {
            RTCIceCandidateType::Host => {
                self.local_host_count.fetch_add(1, Ordering::Relaxed);
            }
            RTCIceCandidateType::Srflx => {
                self.local_srflx_count.fetch_add(1, Ordering::Relaxed);
                let _ = self.srflx_ready.try_send(());
            }
            _ => {}
        }
        Box::pin(async move {})
    }
}

struct MockAnswerHandler {
    gathered: mpsc::Sender<()>,
    tracks: mpsc::UnboundedSender<Arc<dyn TrackRemote>>,
}

impl PeerConnectionEventHandler for MockAnswerHandler {
    fn on_ice_gathering_state_change<'life0, 'async_trait>(
        &'life0 self,
        state: RTCIceGatheringState,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        let tx = self.gathered.clone();
        Box::pin(async move {
            if state == RTCIceGatheringState::Complete {
                let _ = tx.try_send(());
            }
        })
    }

    fn on_track<'life0, 'async_trait>(
        &'life0 self,
        track: Arc<dyn TrackRemote>,
    ) -> Pin<Box<dyn Future<Output = ()> + Send + 'async_trait>>
    where
        'life0: 'async_trait,
        Self: 'async_trait,
    {
        let tx = self.tracks.clone();
        Box::pin(async move {
            let _ = tx.send(track);
        })
    }
}

struct DcMsg {
    is_binary: bool,
    data: Vec<u8>,
}

struct MockPeer {
    pc: Arc<dyn PeerConnection>,
    #[allow(dead_code)]
    video_packets: Arc<AtomicU64>,
    #[allow(dead_code)]
    audio_packets: Arc<AtomicU64>,
    #[allow(dead_code)]
    dc_received: Arc<AtomicU64>,
}

pub struct RtcSession {
    rt: Runtime,
    mock_mode: bool,
    video_w: u32,
    video_h: u32,
    pc: Option<Arc<dyn PeerConnection>>,
    dc: Option<Arc<dyn DataChannel>>,
    video_track: Option<Arc<TrackLocalStaticSample>>,
    audio_track: Option<Arc<TrackLocalStaticSample>>,
    vsender: Option<Arc<dyn RtpSender>>,
    asender: Option<Arc<dyn RtpSender>>,
    vssrc: u32,
    assrc: u32,
    vpt: Option<PayloadType>,
    apt: Option<PayloadType>,
    h264_enc: Option<Encoder>,
    enc_dims: (u32, u32),
    last_idr: Instant,
    last_video_push: Option<Instant>,
    opus_enc: Option<OpusEncoder>,
    pc_state: Arc<AtomicU8>,
    ice_state: Arc<AtomicU8>,
    dc_state: Arc<AtomicU8>,
    local_host_count: Arc<AtomicU32>,
    local_srflx_count: Arc<AtomicU32>,
    remote_udp_count: AtomicU32,
    remote_tcp_count: AtomicU32,
    stop: Arc<AtomicBool>,
    dc_rx: mpsc::Receiver<DcMsg>,
    dc_tx: mpsc::Sender<DcMsg>,
    rx_pcm: Arc<Mutex<VecDeque<i16>>>,
    mock_peer: Option<MockPeer>,
}

fn video_sample_duration(elapsed: Duration) -> Duration {
    elapsed.clamp(Duration::from_millis(20), Duration::from_millis(2500))
}

impl RtcSession {
    fn create(mock_mode: bool, video_w: u32, video_h: u32) -> Result<Self> {
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?;
        let (dc_tx, dc_rx) = mpsc::channel(256);
        let vw = ((video_w / 16) * 16).clamp(320, 1280);
        let vh = ((video_h / 16) * 16).clamp(192, 720);
        Ok(Self {
            rt,
            mock_mode,
            video_w: vw,
            video_h: vh,
            pc: None,
            dc: None,
            video_track: None,
            audio_track: None,
            vsender: None,
            asender: None,
            vssrc: next_ssrc(),
            assrc: next_ssrc(),
            vpt: None,
            apt: None,
            h264_enc: None,
            enc_dims: (0, 0),
            last_video_push: None,
            last_idr: Instant::now() - Duration::from_secs(10),
            opus_enc: OpusEncoder::new().ok(),
            pc_state: Arc::new(AtomicU8::new(PC_NEW)),
            ice_state: Arc::new(AtomicU8::new(ICE_NEW)),
            dc_state: Arc::new(AtomicU8::new(DC_WAITING)),
            local_host_count: Arc::new(AtomicU32::new(0)),
            local_srflx_count: Arc::new(AtomicU32::new(0)),
            remote_udp_count: AtomicU32::new(0),
            remote_tcp_count: AtomicU32::new(0),
            stop: Arc::new(AtomicBool::new(false)),
            dc_rx,
            dc_tx,
            rx_pcm: Arc::new(Mutex::new(VecDeque::with_capacity(4800))),
            mock_peer: None,
        })
    }

    fn create_offer(&mut self) -> Result<String> {
        let media = build_media_engine()?;
        let mut media_for_reg = media;
        let registry = register_default_interceptors(Registry::new(), &mut media_for_reg)?;
        let mut sb = SettingEngineBuilder::default()
            .with_multicast_dns_mode(MulticastDnsMode::Disabled);
        if self.mock_mode {
            sb = sb.with_include_loopback_candidate(true);
        } else {
            sb = sb.with_ice_timeouts(
                Some(Duration::from_secs(10)),
                Some(Duration::from_secs(30)),
                Some(Duration::from_secs(2)),
            );
        }
        let settings = sb.build();
        let rtc_cfg = if self.mock_mode {
            RTCConfigurationBuilder::new().build()
        } else {
            RTCConfigurationBuilder::new()
                .with_ice_servers(vec![RTCIceServer {
                    urls: vec![
                        "stun:stun.cloudflare.com:3478".to_owned(),
                        "stun:global.stun.twilio.com:3478".to_owned(),
                        "stun:stun.l.google.com:19302".to_owned(),
                    ],
                    ..Default::default()
                }])
                .build()
        };
        let udp_addrs = if self.mock_mode {
            vec!["127.0.0.1:0".to_owned()]
        } else {
            vec!["0.0.0.0:0".to_owned()]
        };

        let (gather_tx, mut gather_rx) = mpsc::channel::<()>(1);
        let (srflx_tx, mut srflx_rx) = mpsc::channel::<()>(8);
        let mock_mode = self.mock_mode;
        let pc_state = self.pc_state.clone();
        let ice_state = self.ice_state.clone();
        let local_host_count = self.local_host_count.clone();
        let local_srflx_count = self.local_srflx_count.clone();
        let rx_pcm = self.rx_pcm.clone();
        let stop = self.stop.clone();
        let vssrc = self.vssrc;
        let assrc = self.assrc;
        let dc_tx = self.dc_tx.clone();
        let dc_state = self.dc_state.clone();

        let (pc, dc, vt, at, vs, asnd, sdp) = self.rt.block_on(async move {
            let pc: Arc<dyn PeerConnection> = Arc::new(
                PeerConnectionBuilder::new()
                    .with_configuration(rtc_cfg)
                    .with_media_engine(media_for_reg)
                    .with_interceptor_registry(registry)
                    .with_setting_engine(settings)
                    .with_handler(Arc::new(ClientHandler {
                        gathered: gather_tx,
                        srflx_ready: srflx_tx,
                        pc_state,
                        ice_state,
                        local_host_count,
                        local_srflx_count,
                        rx_pcm,
                        stop: stop.clone(),
                    }))
                    .with_runtime(Arc::new(webrtc::runtime::TokioRuntime))
                    .with_udp_addrs(udp_addrs)
                    .build()
                    .await?,
            );

            let dc: Arc<dyn DataChannel> = pc
                .create_data_channel(
                    "",
                    Some(RTCDataChannelInit {
                        ordered: true,
                        negotiated: Some(0),
                        ..Default::default()
                    }),
                )
                .await?;

            let dc_reader = dc.clone();
            let stop_dc = stop.clone();
            tokio::spawn(async move {
                while !stop_dc.load(Ordering::Relaxed) {
                    let Some(ev) = dc_reader.poll().await else {
                        break;
                    };
                    match ev {
                        DataChannelEvent::OnOpen => {
                            dc_state.store(DC_OPEN, Ordering::Release);
                        }
                        DataChannelEvent::OnMessage(msg) => {
                            let is_binary = !msg.is_string;
                            let _ = dc_tx
                                .send(DcMsg {
                                    is_binary,
                                    data: msg.data.to_vec(),
                                })
                                .await;
                        }
                        DataChannelEvent::OnClose => {
                            dc_state.store(DC_CLOSED, Ordering::Release);
                            break;
                        }
                        _ => {}
                    }
                }
            });

            let video_track = local_track(RtpCodecKind::Video, "screen", vssrc)?;
            let audio_track = local_track(RtpCodecKind::Audio, "mic", assrc)?;
            let vsender = pc
                .add_track(Arc::clone(&video_track) as Arc<dyn TrackLocal>)
                .await?;
            let asender = pc
                .add_track(Arc::clone(&audio_track) as Arc<dyn TrackLocal>)
                .await?;

            let offer = pc.create_offer(None).await?;
            pc.set_local_description(offer).await?;
            if mock_mode {
                let _ = tokio::time::timeout(GATHER_BUDGET, gather_rx.recv()).await;
            } else {
                // Return once the first server-reflexive batch is in: a virtual adapter or one
                // blocked STUN server must not hold the offer for the whole budget.
                let deadline = tokio::time::Instant::now() + GATHER_BUDGET;
                let first = tokio::time::timeout_at(deadline, async {
                    tokio::select! {
                        _ = gather_rx.recv() => false,
                        _ = srflx_rx.recv() => true,
                    }
                })
                .await;
                if let Ok(true) = first {
                    let grace = (tokio::time::Instant::now() + SRFLX_GRACE).min(deadline);
                    let _ = tokio::time::timeout_at(grace, gather_rx.recv()).await;
                }
            }
            let local_sdp = pc
                .local_description()
                .await
                .ok_or_else(|| anyhow::anyhow!("missing local SDP offer"))?
                .sdp;
            Ok::<_, anyhow::Error>((pc, dc, video_track, audio_track, vsender, asender, local_sdp))
        })?;

        self.pc = Some(pc);
        self.dc = Some(dc);
        self.video_track = Some(vt);
        self.audio_track = Some(at);
        self.vsender = Some(vs);
        self.asender = Some(asnd);
        Ok(sdp)
    }

    fn set_answer(&mut self, answer_sdp: &str) -> Result<()> {
        let Some(pc) = self.pc.clone() else {
            bail!("peer connection not created");
        };
        let (udp, tcp) = count_remote_candidates(answer_sdp);
        self.remote_udp_count.store(udp, Ordering::Relaxed);
        self.remote_tcp_count.store(tcp, Ordering::Relaxed);
        let sdp = answer_sdp.to_owned();
        self.rt.block_on(async move {
            pc.set_remote_description(RTCSessionDescription::answer(sdp)?)
                .await?;
            Ok::<_, anyhow::Error>(())
        })
    }

    fn start_mock_answer(&mut self, offer_sdp: &str) -> Result<String> {
        let sdp_in = offer_sdp.to_owned();
        let stop = self.stop.clone();
        let video_packets = Arc::new(AtomicU64::new(0));
        let audio_packets = Arc::new(AtomicU64::new(0));
        let dc_received = Arc::new(AtomicU64::new(0));
        let vp_bg = video_packets.clone();
        let ap_bg = audio_packets.clone();
        let dc_bg = dc_received.clone();

        let (peer_pc, answer_sdp) = self.rt.block_on(async move {
            let mut m = build_media_engine()?;
            let registry = register_default_interceptors(Registry::new(), &mut m)?;
            let settings = SettingEngineBuilder::default()
                .with_include_loopback_candidate(true)
                .with_multicast_dns_mode(MulticastDnsMode::Disabled)
                .build();
            let (gather_tx, mut gather_rx) = mpsc::channel::<()>(1);
            let (tracks_tx, mut tracks_rx) = mpsc::unbounded_channel::<Arc<dyn TrackRemote>>();

            let pc: Arc<dyn PeerConnection> = Arc::new(
                PeerConnectionBuilder::new()
                    .with_configuration(RTCConfigurationBuilder::new().build())
                    .with_media_engine(m)
                    .with_interceptor_registry(registry)
                    .with_setting_engine(settings)
                    .with_handler(Arc::new(MockAnswerHandler {
                        gathered: gather_tx,
                        tracks: tracks_tx,
                    }))
                    .with_runtime(Arc::new(webrtc::runtime::TokioRuntime))
                    .with_udp_addrs(vec!["127.0.0.1:0".to_owned()])
                    .build()
                    .await?,
            );

            // Attach a return audio track so the client can exercise `skydive_rtc_pull_audio_pcm`.
            let srv_assrc = next_ssrc();
            let srv_audio = local_track(RtpCodecKind::Audio, "server_voice", srv_assrc)?;
            let srv_asender = pc
                .add_track(Arc::clone(&srv_audio) as Arc<dyn TrackLocal>)
                .await?;

            let dc: Arc<dyn DataChannel> = pc
                .create_data_channel(
                    "",
                    Some(RTCDataChannelInit {
                        ordered: true,
                        negotiated: Some(0),
                        ..Default::default()
                    }),
                )
                .await?;

            let stop_tracks = stop.clone();
            tokio::spawn(async move {
                while !stop_tracks.load(Ordering::Relaxed) {
                    let Some(track) = tracks_rx.recv().await else {
                        break;
                    };
                    let vp = vp_bg.clone();
                    let ap = ap_bg.clone();
                    let st = stop_tracks.clone();
                    tokio::spawn(async move {
                        let is_video = track.kind().await == RtpCodecKind::Video;
                        while !st.load(Ordering::Relaxed) {
                            let Some(ev) = track.poll().await else {
                                break;
                            };
                            if let TrackRemoteEvent::OnRtpPacket(_) = ev {
                                if is_video {
                                    vp.fetch_add(1, Ordering::Relaxed);
                                } else {
                                    ap.fetch_add(1, Ordering::Relaxed);
                                }
                            }
                        }
                    });
                }
            });

            let stop_dc = stop.clone();
            let dc_task = dc.clone();
            let srv_audio_bg = srv_audio.clone();
            let srv_asender_bg = srv_asender.clone();
            tokio::spawn(async move {
                while !stop_dc.load(Ordering::Relaxed) {
                    let Some(ev) = dc_task.poll().await else {
                        break;
                    };
                    match ev {
                        DataChannelEvent::OnOpen => {
                            let _ = dc_task
                                .send_text("{\"type\":\"session.created\",\"mock\":true}")
                                .await;
                            // Send a short burst of Opus silence frames back to exercise playback pull.
                            if let Some(pt) = negotiated_pt(&srv_asender_bg).await {
                                for _ in 0..5 {
                                    let _ = srv_audio_bg
                                        .sample_writer(srv_assrc, pt)
                                        .write_sample(&Sample {
                                            data: Bytes::from_static(&OPUS_SILENCE),
                                            duration: Duration::from_millis(20),
                                            ..Sample::new(Instant::now())
                                        })
                                        .await;
                                }
                            }
                        }
                        DataChannelEvent::OnMessage(msg) => {
                            dc_bg.fetch_add(1, Ordering::Relaxed);
                            if msg.is_string {
                                if let Ok(s) = std::str::from_utf8(&msg.data) {
                                    let _ = dc_task.send_text(s).await;
                                }
                            } else {
                                let _ = dc_task.send(BytesMut::from(&msg.data[..])).await;
                            }
                        }
                        DataChannelEvent::OnClose => break,
                        _ => {}
                    }
                }
            });

            pc.set_remote_description(RTCSessionDescription::offer(sdp_in)?)
                .await?;
            let answer = pc.create_answer(None).await?;
            pc.set_local_description(answer).await?;
            let _ = tokio::time::timeout(Duration::from_secs(5), gather_rx.recv()).await;
            let ans_sdp = pc
                .local_description()
                .await
                .ok_or_else(|| anyhow::anyhow!("missing mock answer SDP"))?
                .sdp;
            Ok::<_, anyhow::Error>((pc, ans_sdp))
        })?;

        self.mock_peer = Some(MockPeer {
            pc: peer_pc,
            video_packets,
            audio_packets,
            dc_received,
        });
        Ok(answer_sdp)
    }

    fn push_video_bgra(&mut self, bgra: &[u8], w: u32, h: u32, sei: &[u8]) -> Result<()> {
        let vw = if w == 0 { self.video_w } else { w };
        let vh = if h == 0 { self.video_h } else { h };
        let expected_len = (vw as usize) * (vh as usize) * 4;
        if bgra.len() < expected_len {
            bail!("bgra buffer too small: {} < {}", bgra.len(), expected_len);
        }
        if self.h264_enc.is_none() || self.enc_dims != (vw, vh) {
            self.h264_enc = Some(make_h264_encoder(vw, vh, 10.0)?);
            self.enc_dims = (vw, vh);
            self.last_idr = Instant::now() - Duration::from_secs(10);
        }
        let enc = self.h264_enc.as_mut().unwrap();
        let now = Instant::now();
        if now.duration_since(self.last_idr) >= Duration::from_secs(2) {
            enc.force_intra_frame();
            self.last_idr = now;
        }
        let yuv = YUVBuffer::from_bgra8_source(BgraSliceU8::new(
            &bgra[..expected_len],
            (vw as usize, vh as usize),
        ));
        let bits = enc.encode(&yuv)?.to_vec();
        if bits.is_empty() {
            return Ok(());
        }
        let mut out = Vec::with_capacity(sei.len() + bits.len());
        if !sei.is_empty() {
            out.extend_from_slice(sei);
        }
        out.extend_from_slice(&bits);

        let Some(vt) = self.video_track.clone() else {
            bail!("video track not initialized");
        };
        let Some(vs) = self.vsender.clone() else {
            bail!("video sender not initialized");
        };
        let vssrc = self.vssrc;
        let cached_pt = self.vpt;
        // Capture cadence varies from 10 fps to 0.5 fps. Advance the RTP clock
        // by the actual interval between frames submitted to the track.
        let duration = self
            .last_video_push
            .map(|last| video_sample_duration(now.duration_since(last)))
            .unwrap_or(Duration::from_millis(100));
        let pt = self.rt.block_on(async move {
            let pt = match cached_pt {
                Some(p) => Some(p),
                None => negotiated_pt(&vs).await,
            };
            if let Some(p) = pt {
                vt.sample_writer(vssrc, p)
                    .write_sample(&Sample {
                        data: Bytes::from(out),
                        duration,
                        ..Sample::new(Instant::now())
                    })
                    .await?;
            }
            Ok::<_, anyhow::Error>(pt)
        })?;
        if pt.is_some() {
            self.last_video_push = Some(now);
        }
        self.vpt = pt;
        Ok(())
    }

    fn push_audio_pcm(&mut self, pcm: &[i16]) -> Result<()> {
        let pkt: Vec<u8> = if pcm.is_empty() {
            OPUS_SILENCE.to_vec()
        } else if let Some(enc) = self.opus_enc.as_mut() {
            let mut frame = [0i16; 960];
            let n = pcm.len().min(960);
            frame[..n].copy_from_slice(&pcm[..n]);
            let mut out = [0u8; 1500];
            let sz = enc.encode_frame(&frame, &mut out)?;
            out[..sz].to_vec()
        } else {
            OPUS_SILENCE.to_vec()
        };

        let Some(at) = self.audio_track.clone() else {
            bail!("audio track not initialized");
        };
        let Some(asnd) = self.asender.clone() else {
            bail!("audio sender not initialized");
        };
        let assrc = self.assrc;
        let cached_pt = self.apt;
        let pt = self.rt.block_on(async move {
            let pt = match cached_pt {
                Some(p) => Some(p),
                None => negotiated_pt(&asnd).await,
            };
            if let Some(p) = pt {
                at.sample_writer(assrc, p)
                    .write_sample(&Sample {
                        data: Bytes::from(pkt),
                        duration: Duration::from_millis(20),
                        ..Sample::new(Instant::now())
                    })
                    .await?;
            }
            Ok::<_, anyhow::Error>(pt)
        })?;
        self.apt = pt;
        Ok(())
    }

    fn clear_rx_audio(&self) {
        if let Ok(mut queue) = self.rx_pcm.lock() {
            queue.clear();
        }
    }

    fn pull_audio_pcm(&self, out: &mut [i16]) -> usize {
        let Ok(mut q) = self.rx_pcm.lock() else {
            return 0;
        };
        let n = out.len().min(q.len());
        for dst in out.iter_mut().take(n) {
            *dst = q.pop_front().unwrap_or(0);
        }
        n
    }

    fn dc_send(&self, is_binary: bool, data: &[u8]) -> Result<()> {
        let Some(dc) = self.dc.clone() else {
            bail!("data channel not initialized");
        };
        let payload = data.to_vec();
        self.rt.block_on(async move {
            if is_binary {
                dc.send(BytesMut::from(&payload[..])).await?;
            } else {
                let text = std::str::from_utf8(&payload)?;
                dc.send_text(text).await?;
            }
            Ok::<_, anyhow::Error>(())
        })
    }

    fn dc_poll(&mut self, timeout_ms: i32) -> Option<DcMsg> {
        if timeout_ms <= 0 {
            return self.dc_rx.try_recv().ok();
        }
        let dur = Duration::from_millis(timeout_ms as u64);
        self.rt
            .block_on(async { tokio::time::timeout(dur, self.dc_rx.recv()).await.ok().flatten() })
    }

    fn states(&self) -> (u8, u8, u8) {
        (
            self.pc_state.load(Ordering::Acquire),
            self.ice_state.load(Ordering::Acquire),
            self.dc_state.load(Ordering::Acquire),
        )
    }

    fn is_connected(&self) -> bool {
        let (pc, ice, dc) = self.states();
        link_connected(pc, ice, dc)
    }

    fn is_failed(&self) -> bool {
        let (pc, ice, dc) = self.states();
        link_failed(pc, ice, dc)
    }

    /// A short state line without addresses or credentials, for error reports.
    fn diag(&self) -> String {
        let (pc, ice, dc) = self.states();
        format!(
            "pc={} ice={} dc={} host={} srflx={} remote_udp={} remote_tcp={}",
            pc_state_name(pc),
            ice_state_name(ice),
            dc_state_name(dc),
            self.local_host_count.load(Ordering::Relaxed),
            self.local_srflx_count.load(Ordering::Relaxed),
            self.remote_udp_count.load(Ordering::Relaxed),
            self.remote_tcp_count.load(Ordering::Relaxed),
        )
    }

    fn close(&mut self) {
        self.stop.store(true, Ordering::Release);
        let pc = self.pc.take();
        let mock = self.mock_peer.take();
        self.rt.block_on(async move {
            if let Some(p) = pc {
                let _ = p.close().await;
            }
            if let Some(m) = mock {
                let _ = m.pc.close().await;
            }
        });
    }
}

// --- C-ABI exports ---

#[unsafe(no_mangle)]
pub extern "C" fn skydive_rtc_new(mock_mode: i32, video_w: u32, video_h: u32) -> *mut RtcSession {
    match RtcSession::create(mock_mode != 0, video_w, video_h) {
        Ok(sess) => Box::into_raw(Box::new(sess)),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_create_offer(h: *mut RtcSession) -> *mut c_char {
    if h.is_null() {
        return std::ptr::null_mut();
    }
    let sess = unsafe { &mut *h };
    match sess.create_offer() {
        Ok(sdp) => CString::new(sdp)
            .map(CString::into_raw)
            .unwrap_or(std::ptr::null_mut()),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_set_answer(
    h: *mut RtcSession,
    sdp_utf8: *const c_char,
) -> i32 {
    if h.is_null() || sdp_utf8.is_null() {
        return -1;
    }
    let sess = unsafe { &mut *h };
    let Ok(sdp) = unsafe { CStr::from_ptr(sdp_utf8) }.to_str() else {
        return -2;
    };
    if sess.set_answer(sdp).is_ok() { 0 } else { -3 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_mock_answer(
    h: *mut RtcSession,
    offer_sdp_utf8: *const c_char,
) -> *mut c_char {
    if h.is_null() || offer_sdp_utf8.is_null() {
        return std::ptr::null_mut();
    }
    let sess = unsafe { &mut *h };
    let Ok(offer) = unsafe { CStr::from_ptr(offer_sdp_utf8) }.to_str() else {
        return std::ptr::null_mut();
    };
    match sess.start_mock_answer(offer) {
        Ok(ans) => CString::new(ans)
            .map(CString::into_raw)
            .unwrap_or(std::ptr::null_mut()),
        Err(_) => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_push_video_bgra(
    h: *mut RtcSession,
    bgra: *const u8,
    len: usize,
    w: u32,
    h_px: u32,
    sei: *const u8,
    sei_len: usize,
) -> i32 {
    if h.is_null() || bgra.is_null() || len == 0 {
        return -1;
    }
    let sess = unsafe { &mut *h };
    let frame = unsafe { std::slice::from_raw_parts(bgra, len) };
    let sei_slice = if !sei.is_null() && sei_len > 0 {
        unsafe { std::slice::from_raw_parts(sei, sei_len) }
    } else {
        &[]
    };
    if sess.push_video_bgra(frame, w, h_px, sei_slice).is_ok() {
        0
    } else {
        -2
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_push_audio_pcm(
    h: *mut RtcSession,
    pcm_i16: *const i16,
    samples: usize,
) -> i32 {
    if h.is_null() {
        return -1;
    }
    let sess = unsafe { &mut *h };
    let slice = if !pcm_i16.is_null() && samples > 0 {
        unsafe { std::slice::from_raw_parts(pcm_i16, samples) }
    } else {
        &[]
    };
    if sess.push_audio_pcm(slice).is_ok() {
        0
    } else {
        -2
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_clear_rx_audio(h: *mut RtcSession) {
    if let Some(session) = unsafe { h.as_ref() } {
        session.clear_rx_audio();
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_pull_audio_pcm(
    h: *mut RtcSession,
    out_pcm: *mut i16,
    max_samples: usize,
) -> i32 {
    if h.is_null() || out_pcm.is_null() || max_samples == 0 {
        return 0;
    }
    let sess = unsafe { &*h };
    let out = unsafe { std::slice::from_raw_parts_mut(out_pcm, max_samples) };
    sess.pull_audio_pcm(out) as i32
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_dc_send(
    h: *mut RtcSession,
    is_binary: i32,
    data: *const u8,
    len: usize,
) -> i32 {
    if h.is_null() || (len > 0 && data.is_null()) {
        return -1;
    }
    let sess = unsafe { &*h };
    let slice = if len > 0 {
        unsafe { std::slice::from_raw_parts(data, len) }
    } else {
        &[]
    };
    if sess.dc_send(is_binary != 0, slice).is_ok() {
        0
    } else {
        -2
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_dc_poll(
    h: *mut RtcSession,
    out_is_binary: *mut i32,
    out_len: *mut usize,
    timeout_ms: i32,
) -> *mut u8 {
    if h.is_null() {
        return std::ptr::null_mut();
    }
    let sess = unsafe { &mut *h };
    let Some(msg) = sess.dc_poll(timeout_ms) else {
        if !out_len.is_null() {
            unsafe { *out_len = 0 };
        }
        return std::ptr::null_mut();
    };
    if !out_is_binary.is_null() {
        unsafe { *out_is_binary = if msg.is_binary { 1 } else { 0 } };
    }
    let len = msg.data.len();
    if !out_len.is_null() {
        unsafe { *out_len = len };
    }
    let mut boxed = msg.data.into_boxed_slice();
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    ptr
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_is_connected(h: *mut RtcSession) -> i32 {
    if h.is_null() {
        return 0;
    }
    let sess = unsafe { &*h };
    if sess.is_connected() { 1 } else { 0 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_is_failed(h: *mut RtcSession) -> i32 {
    if h.is_null() {
        return 0;
    }
    let sess = unsafe { &*h };
    if sess.is_failed() { 1 } else { 0 }
}

/// Returns the session's state line; free it with `skydive_rtc_free_str`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_diag(h: *mut RtcSession) -> *mut c_char {
    if h.is_null() {
        return std::ptr::null_mut();
    }
    let sess = unsafe { &*h };
    CString::new(sess.diag())
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_close(h: *mut RtcSession) {
    if h.is_null() {
        return;
    }
    let mut sess = unsafe { Box::from_raw(h) };
    sess.close();
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_free_str(p: *mut c_char) {
    if !p.is_null() {
        unsafe { drop(CString::from_raw(p)) };
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_free_bytes(p: *mut u8, len: usize) {
    if !p.is_null() && len > 0 {
        let slice = std::ptr::slice_from_raw_parts_mut(p, len);
        unsafe { drop(Box::from_raw(slice)) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn video_clock_tracks_active_and_idle_intervals() {
        for (ms, expected) in [(0, 20), (115, 115), (2000, 2000), (4000, 2500)] {
            assert_eq!(
                video_sample_duration(Duration::from_millis(ms)),
                Duration::from_millis(expected)
            );
        }
    }

    #[test]
    fn clear_discards_only_buffered_audio() {
        let mut session = RtcSession::create(true, 320, 192).unwrap();
        session.rx_pcm.lock().unwrap().extend([1, 2, 3]);
        unsafe { skydive_rtc_clear_rx_audio(&mut session) };
        let mut pcm = [0; 3];
        assert_eq!(session.pull_audio_pcm(&mut pcm), 0);
        session.rx_pcm.lock().unwrap().push_back(4);
        assert_eq!(session.pull_audio_pcm(&mut pcm), 1);
        assert_eq!(pcm[0], 4);
    }

    #[test]
    fn offline_webrtc_loopback_h264_sei_opus_and_datachannel() {
        let h = skydive_rtc_new(1, 320, 192);
        assert!(!h.is_null());

        let offer_ptr = unsafe { skydive_rtc_create_offer(h) };
        assert!(!offer_ptr.is_null());
        let ans_ptr = unsafe { skydive_rtc_mock_answer(h, offer_ptr) };
        assert!(!ans_ptr.is_null());
        assert_eq!(unsafe { skydive_rtc_set_answer(h, ans_ptr) }, 0);
        unsafe {
            skydive_rtc_free_str(offer_ptr);
            skydive_rtc_free_str(ans_ptr);
        }

        // Wait for PeerConnection + DataChannel open
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if unsafe { skydive_rtc_is_connected(h) } == 1 {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(
            unsafe { skydive_rtc_is_connected(h) },
            1,
            "WebRTC loopback did not connect"
        );
        assert_eq!(unsafe { skydive_rtc_is_failed(h) }, 0);
        let diag = diag_of(h);
        assert!(diag.contains(" dc=open "), "diag: {diag}");
        assert!(!diag.contains("host=0 "), "diag: {diag}");
        assert!(!diag.contains("remote_udp=0 "), "diag: {diag}");
        assert!(diag.ends_with(" remote_tcp=0"), "diag: {diag}");

        // Read initial session.created text message from mock answerer
        let mut is_bin = 0i32;
        let mut out_len = 0usize;
        let p = unsafe { skydive_rtc_dc_poll(h, &mut is_bin, &mut out_len, 3000) };
        assert!(!p.is_null());
        assert_eq!(is_bin, 0);
        let msg = unsafe { std::slice::from_raw_parts(p, out_len) };
        assert!(std::str::from_utf8(msg).unwrap().contains("session.created"));
        unsafe { skydive_rtc_free_bytes(p, out_len) };

        // Bidirectional DataChannel text + binary roundtrip
        let ping = b"{\"type\":\"ping\",\"n\":1}";
        assert_eq!(
            unsafe { skydive_rtc_dc_send(h, 0, ping.as_ptr(), ping.len()) },
            0
        );
        let p2 = unsafe { skydive_rtc_dc_poll(h, &mut is_bin, &mut out_len, 3000) };
        assert!(!p2.is_null());
        assert_eq!(is_bin, 0);
        assert_eq!(unsafe { std::slice::from_raw_parts(p2, out_len) }, ping);
        unsafe { skydive_rtc_free_bytes(p2, out_len) };

        let bin_payload = [0x1Fu8, 0x8B, 0x08, 0x00, 0xDE, 0xAD, 0xBE, 0xEF];
        assert_eq!(
            unsafe { skydive_rtc_dc_send(h, 1, bin_payload.as_ptr(), bin_payload.len()) },
            0
        );
        let p3 = unsafe { skydive_rtc_dc_poll(h, &mut is_bin, &mut out_len, 3000) };
        assert!(!p3.is_null());
        assert_eq!(is_bin, 1);
        assert_eq!(
            unsafe { std::slice::from_raw_parts(p3, out_len) },
            &bin_payload
        );
        unsafe { skydive_rtc_free_bytes(p3, out_len) };

        // Push OpenH264 video frames with STIME SEI NAL + Opus audio frames
        let bgra = vec![96u8; 320 * 192 * 4];
        let fake_stime_sei: [u8; 48] = [
            0, 0, 0, 1, 0x06, 0x05, 40,
            0x76, 0x8b, 0xb5, 0x8b, 0x6d, 0x65, 0x47, 0x3f,
            0xa6, 0x8d, 0x53, 0x54, 0x49, 0x4d, 0x45, 0x03,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x80,
        ];
        let pcm = vec![512i16; 960];
        for _ in 0..5 {
            assert_eq!(
                unsafe {
                    skydive_rtc_push_video_bgra(
                        h,
                        bgra.as_ptr(),
                        bgra.len(),
                        320,
                        192,
                        fake_stime_sei.as_ptr(),
                        fake_stime_sei.len(),
                    )
                },
                0
            );
            assert_eq!(
                unsafe { skydive_rtc_push_audio_pcm(h, pcm.as_ptr(), pcm.len()) },
                0
            );
            std::thread::sleep(Duration::from_millis(25));
        }

        // Wait briefly for RTP packets to arrive at mock answerer and return audio to decode
        let mut pulled_total = 0usize;
        let mut pull_buf = vec![0i16; 960];
        for _ in 0..40 {
            let n = unsafe { skydive_rtc_pull_audio_pcm(h, pull_buf.as_mut_ptr(), pull_buf.len()) };
            if n > 0 {
                pulled_total += n as usize;
            }
            let sess = unsafe { &*h };
            let mp = sess.mock_peer.as_ref().unwrap();
            if mp.video_packets.load(Ordering::Relaxed) > 0
                && mp.audio_packets.load(Ordering::Relaxed) > 0
                && pulled_total > 0
            {
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }

        let sess = unsafe { &*h };
        let mp = sess.mock_peer.as_ref().unwrap();
        let vp = mp.video_packets.load(Ordering::Relaxed);
        let ap = mp.audio_packets.load(Ordering::Relaxed);
        let dc_n = mp.dc_received.load(Ordering::Relaxed);
        eprintln!(
            "skydive_rtc loopback OK: video_rtp={vp}, audio_rtp={ap}, dc_rx={dc_n}, pulled_pcm={pulled_total}"
        );
        assert!(vp > 0, "expected video RTP packets on mock answerer");
        assert!(ap > 0, "expected audio RTP packets on mock answerer");
        assert!(dc_n >= 2, "expected DataChannel messages on mock answerer");
        assert!(pulled_total > 0, "expected decoded remote PCM samples");

        unsafe { skydive_rtc_close(h) };
    }

    fn diag_of(h: *mut RtcSession) -> String {
        let p = unsafe { skydive_rtc_diag(h) };
        assert!(!p.is_null());
        let s = unsafe { CStr::from_ptr(p) }.to_str().unwrap().to_owned();
        unsafe { skydive_rtc_free_str(p) };
        s
    }

    #[test]
    fn diag_reports_fresh_session_and_null_handle() {
        let h = skydive_rtc_new(1, 320, 192);
        assert!(!h.is_null());
        assert_eq!(
            diag_of(h),
            "pc=new ice=new dc=waiting host=0 srflx=0 remote_udp=0 remote_tcp=0"
        );
        assert_eq!(unsafe { skydive_rtc_is_failed(h) }, 0);
        assert_eq!(unsafe { skydive_rtc_is_connected(h) }, 0);
        assert!(unsafe { skydive_rtc_diag(std::ptr::null_mut()) }.is_null());
        assert_eq!(unsafe { skydive_rtc_is_failed(std::ptr::null_mut()) }, 0);
        unsafe { skydive_rtc_close(h) };
    }

    #[test]
    fn open_datachannel_counts_as_connected_until_link_fails() {
        let h = skydive_rtc_new(1, 320, 192);
        let sess = unsafe { &*h };
        // DataChannel open while the PeerConnection `Connected` event has not arrived yet.
        sess.pc_state.store(PC_CONNECTING, Ordering::Release);
        sess.ice_state.store(ICE_CONNECTED, Ordering::Release);
        sess.dc_state.store(DC_OPEN, Ordering::Release);
        assert_eq!(unsafe { skydive_rtc_is_connected(h) }, 1);
        assert_eq!(unsafe { skydive_rtc_is_failed(h) }, 0);

        sess.ice_state.store(ICE_FAILED, Ordering::Release);
        assert_eq!(unsafe { skydive_rtc_is_connected(h) }, 0);
        assert_eq!(unsafe { skydive_rtc_is_failed(h) }, 1);
        assert!(diag_of(h).starts_with("pc=connecting ice=failed dc=open "));

        for (pc, ice, dc, connected, failed) in [
            (PC_DISCONNECTED, ICE_DISCONNECTED, DC_OPEN, 1, 0),
            (PC_FAILED, ICE_CONNECTED, DC_OPEN, 0, 1),
            (PC_CLOSED, ICE_CONNECTED, DC_OPEN, 0, 1),
            (PC_CONNECTED, ICE_CLOSED, DC_OPEN, 0, 1),
            (PC_CONNECTED, ICE_CONNECTED, DC_CLOSED, 0, 1),
        ] {
            sess.pc_state.store(pc, Ordering::Release);
            sess.ice_state.store(ice, Ordering::Release);
            sess.dc_state.store(dc, Ordering::Release);
            assert_eq!(unsafe { skydive_rtc_is_connected(h) }, connected);
            assert_eq!(unsafe { skydive_rtc_is_failed(h) }, failed);
        }
        unsafe { skydive_rtc_close(h) };
    }

    #[test]
    fn set_answer_counts_remote_candidates_by_transport() {
        let sdp = "v=0\r\n\
            a=candidate:1 1 udp 2130706431 192.0.2.1 50000 typ host\r\n\
            a=candidate:2 1 UDP 1694498815 198.51.100.7 50001 typ srflx raddr 0.0.0.0 rport 0\r\n\
            a=candidate:3 1 TCP 1518280447 192.0.2.1 9 typ host tcptype passive\r\n\
            a=ice-ufrag:abcd\r\n";
        assert_eq!(count_remote_candidates(sdp), (2, 1));

        let h = skydive_rtc_new(1, 320, 192);
        let offer = unsafe { skydive_rtc_create_offer(h) };
        assert!(!offer.is_null());
        unsafe { skydive_rtc_free_str(offer) };
        let answer = CString::new(sdp).unwrap();
        // Not a valid answer: the counts are still recorded for the failure report.
        let _ = unsafe { skydive_rtc_set_answer(h, answer.as_ptr()) };
        assert!(
            diag_of(h).ends_with(" remote_udp=2 remote_tcp=1"),
            "diag: {}",
            diag_of(h)
        );
        unsafe { skydive_rtc_close(h) };
    }
}
