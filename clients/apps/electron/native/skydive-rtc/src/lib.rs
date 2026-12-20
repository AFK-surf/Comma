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
use rtc::interceptor::{Interceptor, Packet, Registry, Slot, StreamInfo, TaggedPacket};
use rtc::media::Sample;
use rtc::media_stream::MediaStreamTrack;
use rtc::peer_connection::configuration::RTCConfigurationBuilder;
use rtc::peer_connection::configuration::interceptor_registry::register_default_interceptors;
use rtc::peer_connection::configuration::media_engine::{
    MIME_TYPE_H264, MIME_TYPE_OPUS, MediaEngine,
};
use rtc::peer_connection::sdp::RTCSessionDescription;
use rtc::peer_connection::transport::RTCIceServer;
use rtc::rtcp::payload_feedbacks::{
    full_intra_request::FullIntraRequest, picture_loss_indication::PictureLossIndication,
    receiver_estimated_maximum_bitrate::ReceiverEstimatedMaximumBitrate,
};
use rtc::rtcp::receiver_report::ReceiverReport;
use rtc::rtcp::transport_feedbacks::transport_layer_cc::{
    PacketStatusChunk, SymbolTypeTcc, TransportLayerCc,
};
use rtc::rtp_transceiver::PayloadType;
use rtc::rtp_transceiver::rtp_sender::RTCPFeedback;
use rtc::rtp_transceiver::rtp_sender::{
    RTCRtpCodec, RTCRtpCodecParameters, RTCRtpCodingParameters, RTCRtpEncodingParameters,
    RtpCodecKind,
};
use std::collections::VecDeque;
use std::ffi::{CStr, CString, c_char};
use std::future::Future;
use std::pin::Pin;
use std::sync::Condvar;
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
mod native;
mod playout;
use playout::Playout;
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
    dc == DC_OPEN && !matches!(pc, PC_FAILED | PC_CLOSED) && !matches!(ice, ICE_FAILED | ICE_CLOSED)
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
                rtcp_feedback: [
                    ("nack", ""),
                    ("nack", "pli"),
                    ("ccm", "fir"),
                    ("goog-remb", ""),
                    ("transport-cc", ""),
                ]
                .into_iter()
                .map(|(typ, parameter)| RTCPFeedback {
                    typ: typ.into(),
                    parameter: parameter.into(),
                })
                .collect(),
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

fn make_h264_encoder(w: u32, h: u32, fps: f32, rate: u32) -> Result<Encoder> {
    anyhow::ensure!(
        w.div_ceil(16) * h.div_ceil(16) <= 3600,
        "Level 3.1 dimensions exceeded"
    );

    let cfg = EncoderConfig::new()
        .usage_type(UsageType::ScreenContentRealTime)
        .profile(Profile::Baseline)
        .level(Level::Level_3_1)
        .sps_pps_strategy(SpsPpsStrategy::ConstantId)
        .vui(VuiConfig::bt709())
        .skip_frames(true)
        .rate_control_mode(RateControlMode::Bitrate)
        // ScreenContentRealTime forces scene detection on. Match it to avoid ParamValidation warnings.
        .scene_change_detect(true)
        .background_detection(false)
        .adaptive_quantization(false)
        .max_frame_rate(FrameRate::from_hz(fps))
        .bitrate(BitRate::from_bps(rate))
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
        let encoder = Self { ptr };
        for (request, value) in [
            (unsafe_libopus::OPUS_SET_INBAND_FEC_REQUEST, 1),
            (unsafe_libopus::OPUS_SET_PACKET_LOSS_PERC_REQUEST, 10),
        ] {
            let rc = unsafe { unsafe_libopus::opus_encoder_ctl!(encoder.ptr, request, value) };
            if rc != 0 {
                bail!("opus_encoder_ctl {request} failed: {rc}");
            }
        }
        Ok(encoder)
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

    fn decode(&mut self, packet: &[u8], out: &mut [i16], fec: bool) -> Result<usize> {
        let n = unsafe {
            unsafe_libopus::opus_decode(
                self.ptr,
                if packet.is_empty() {
                    std::ptr::null()
                } else {
                    packet.as_ptr()
                },
                packet.len() as i32,
                out.as_mut_ptr(),
                out.len() as i32,
                fec as i32,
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
    rx_pcm: Arc<Mutex<Playout>>,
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
                while !stop.load(Ordering::Relaxed) {
                    let Some(ev) = track.poll().await else {
                        break;
                    };
                    let TrackRemoteEvent::OnRtpPacket(rtp) = ev else {
                        continue;
                    };
                    if let Ok(mut q) = rx_pcm.lock() {
                        q.receive(
                            rtp.header.sequence_number,
                            rtp.header.timestamp,
                            &rtp.payload,
                            Instant::now(),
                        );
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

#[derive(Default)]
struct Feedback {
    // Submission IDs can skip when a queued BGRA frame is replaced. Publish
    // the actual write count and the corresponding submission in one load.
    submitted: AtomicU32,
    written: AtomicU64,
    force: AtomicBool,
    target: AtomicU32,
    remb: AtomicU32,
    pli: AtomicU32,
    twcc: AtomicU32,
    rr_loss: AtomicU32,
    rr_jitter: AtomicU32,
    rr_delay: AtomicU32,
    #[cfg(test)]
    requested_idrs: AtomicU32,
}

// Default interceptors consume RTCP before TrackLocal::poll. Observe packets
// at the application end of the chain, preserving the normal NACK handling.
struct FeedbackReader {
    video_ssrc: u32,
    last_twcc: Option<Instant>,
    last_adjustment: Option<Instant>,
    feedback: Arc<Feedback>,
    read: VecDeque<TaggedPacket>,
    write: VecDeque<TaggedPacket>,
}
impl rtc::sansio::Protocol<TaggedPacket, TaggedPacket, ()> for FeedbackReader {
    type Rout = TaggedPacket;
    type Wout = TaggedPacket;
    type Eout = ();
    type Error = rtc::shared::error::Error;
    type Time = Instant;
    fn handle_read(&mut self, msg: TaggedPacket) -> Result<(), Self::Error> {
        if let Packet::Rtcp(packets) = &msg.message.packet {
            for p in packets {
                let v = p.as_any();
                if v.is::<PictureLossIndication>() || v.is::<FullIntraRequest>() {
                    self.feedback.pli.fetch_add(1, Ordering::Relaxed);
                    self.feedback.force.store(true, Ordering::Release);
                } else if let Some(remb) = v.downcast_ref::<ReceiverEstimatedMaximumBitrate>() {
                    if remb.bitrate.is_finite() {
                        let cap = (remb.bitrate as u32).clamp(400000, 3200000);
                        self.feedback.remb.store(cap, Ordering::Relaxed);
                        if self.feedback.twcc.load(Ordering::Relaxed) == 0
                            || self.feedback.target.load(Ordering::Acquire) == 0
                        {
                            self.feedback.target.store(cap, Ordering::Release);
                        } else {
                            self.feedback.target.fetch_min(cap, Ordering::Release);
                        }
                    }
                } else if let Some(cc) = v.downcast_ref::<TransportLayerCc>() {
                    let count = u32::from(cc.packet_status_count);
                    let mut remaining = count;
                    let mut lost = 0;
                    // The last status vector can have padding symbols.
                    for chunk in &cc.packet_chunks {
                        match chunk {
                            PacketStatusChunk::RunLengthChunk(run) => {
                                let n = remaining.min(u32::from(run.run_length));
                                if run.packet_status_symbol == SymbolTypeTcc::PacketNotReceived {
                                    lost += n;
                                }
                                remaining -= n;
                            }
                            PacketStatusChunk::StatusVectorChunk(vector) => {
                                for symbol in vector.symbol_list.iter().take(remaining as usize) {
                                    if *symbol == SymbolTypeTcc::PacketNotReceived {
                                        lost += 1;
                                    }
                                    remaining -= 1;
                                }
                            }
                        }
                        if remaining == 0 {
                            break;
                        }
                    }
                    if count > 0 && remaining == 0 {
                        self.last_twcc = Some(msg.now);
                        self.feedback.twcc.fetch_add(1, Ordering::Relaxed);
                        self.adjust(msg.now, lost * 100 / count);
                    }
                } else if let Some(rr) = v.downcast_ref::<ReceiverReport>() {
                    if let Some(r) = rr.reports.iter().find(|r| r.ssrc == self.video_ssrc) {
                        self.feedback
                            .rr_loss
                            .store(r.fraction_lost.into(), Ordering::Relaxed);
                        self.feedback.rr_jitter.store(r.jitter, Ordering::Relaxed);
                        self.feedback.rr_delay.store(r.delay, Ordering::Relaxed);
                        if self.last_twcc.is_none_or(|t| {
                            msg.now.saturating_duration_since(t) > Duration::from_secs(3)
                        }) {
                            self.adjust(msg.now, u32::from(r.fraction_lost) * 100 / 256);
                        }
                    }
                }
            }
        }
        self.read.push_back(msg);
        Ok(())
    }
    fn poll_read(&mut self) -> Option<TaggedPacket> {
        self.read.pop_front()
    }
    fn handle_write(&mut self, msg: TaggedPacket) -> Result<(), Self::Error> {
        self.write.push_back(msg);
        Ok(())
    }
    fn poll_write(&mut self) -> Option<TaggedPacket> {
        self.write.pop_front()
    }
    fn handle_timeout(&mut self, _: Instant) -> Result<(), Self::Error> {
        Ok(())
    }
    fn poll_timeout(&mut self) -> Option<Instant> {
        None
    }
}
impl Interceptor for FeedbackReader {
    fn bind_local_stream(&mut self, _: &StreamInfo) {}
    fn unbind_local_stream(&mut self, _: &StreamInfo) {}
    fn bind_remote_stream(&mut self, _: &StreamInfo) {}
    fn unbind_remote_stream(&mut self, _: &StreamInfo) {}
}

struct FrameJob {
    submission: u32,
    annex_b: Option<Vec<u8>>,
    bgra: Vec<u8>,
    sei: Vec<u8>,
    w: u32,
    h: u32,
}
#[derive(Default)]
struct SlotState {
    job: Mutex<Option<FrameJob>>,
    // Recycle the last encoded allocation without holding the job lock during the copy.
    spare: Mutex<Vec<u8>>,
    wake: Condvar,
    closed: AtomicBool,
}
struct VideoWorker {
    slot: Arc<SlotState>,
    thread: Option<std::thread::JoinHandle<()>>,
}
impl VideoWorker {
    fn start(mut encoder: VideoEncoder) -> Result<Self> {
        let slot = Arc::new(SlotState::default());
        let queue = slot.clone();
        let thread = std::thread::Builder::new()
            .name("skydive-video".into())
            .spawn(move || {
                loop {
                    let mut pending = queue.job.lock().unwrap();
                    while pending.is_none() && !queue.closed.load(Ordering::Acquire) {
                        pending = queue.wake.wait(pending).unwrap();
                    }
                    if queue.closed.load(Ordering::Acquire) {
                        break;
                    }
                    let mut frame = pending.take().unwrap();
                    drop(pending);
                    if encoder.send(&mut frame).is_err() {
                        encoder.feedback.force.store(true, Ordering::Release);
                    }
                    *queue.spare.lock().unwrap() = frame.bgra;
                }
            })?;
        Ok(Self {
            slot,
            thread: Some(thread),
        })
    }
}
impl Drop for VideoWorker {
    fn drop(&mut self) {
        {
            let _guard = self.slot.job.lock().unwrap();
            self.slot.closed.store(true, Ordering::Release);
            self.slot.wake.notify_one();
        }
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
fn with_stime(bits: &[u8], sei: &[u8]) -> Vec<u8> {
    let at = bits
        .windows(4)
        .position(|nal| nal[..3] == [0, 0, 1] && (1..=5).contains(&(nal[3] & 31)))
        .map(|i| if i > 0 && bits[i - 1] == 0 { i - 1 } else { i })
        .unwrap_or(bits.len());
    [&bits[..at], sei, &bits[at..]].concat()
}

impl FeedbackReader {
    // Throttle changes, not reports. The reader owns the clock for this stream.
    fn adjust(&mut self, now: Instant, loss_pct: u32) {
        let old = self.feedback.target.load(Ordering::Acquire);
        let rate = if old == 0 { 1500000 } else { old };
        let (next, cooldown) = match loss_pct {
            5.. => (rate * 4 / 5, Duration::from_millis(500)),
            0..=1 => (rate + 50000, Duration::from_secs(1)),
            _ => return,
        };
        if self
            .last_adjustment
            .is_some_and(|last| now.saturating_duration_since(last) < cooldown)
        {
            return;
        }
        let cap = self.feedback.remb.load(Ordering::Relaxed);
        let target = next.clamp(400000, if cap == 0 { 3200000 } else { cap });
        if target != old {
            self.feedback.target.store(target, Ordering::Release);
            self.last_adjustment = Some(now);
        }
    }
}

impl Feedback {
    // Only the encoder thread writes this value.
    fn record_write(
        &self,
        submission: u32,
        result: Result<Option<PayloadType>>,
    ) -> Result<Option<PayloadType>> {
        let Some(pt) = result? else {
            return Ok(None);
        };
        let count = (self.written.load(Ordering::Relaxed) as u32).wrapping_add(1);
        self.written.store(
            (u64::from(submission) << 32) | u64::from(count),
            Ordering::Release,
        );
        Ok(Some(pt))
    }
}

struct VideoEncoder {
    rt: tokio::runtime::Handle,
    track: Arc<TrackLocalStaticSample>,
    sender: Arc<dyn RtpSender>,
    vssrc: u32,
    feedback: Arc<Feedback>,
    vpt: Option<PayloadType>,
    encoder: Option<Encoder>,
    dims: (u32, u32),
    rate: u32,
    last_idr: Option<Instant>,
    last_video_push: Option<Instant>,
}
fn idr_due(elapsed: Duration, cadence: Duration) -> bool {
    elapsed
        >= Duration::from_secs(if cadence >= Duration::from_millis(1500) {
            6
        } else {
            2
        })
}
fn rate_changed(old: u32, new: u32) -> bool {
    old.abs_diff(new) * 4 >= old
}

impl VideoEncoder {
    fn send(&mut self, frame: &mut FrameJob) -> Result<()> {
        if let Some(bits) = frame.annex_b.take() {
            self.encoder = None;
            return self.write(frame.submission, bits, false, false, Instant::now());
        }
        let (vw, vh) = (frame.w, frame.h);
        let (bgra, sei) = (&frame.bgra, &frame.sei);
        let target = self.feedback.target.load(Ordering::Acquire);
        let rate = if target == 0 {
            ((vw as f32 * vh as f32 * 10f32.powf(0.6) * 0.85).round() as u32).clamp(500000, 3200000)
        } else {
            target
        };
        if self.encoder.is_none() || self.dims != (vw, vh) || rate_changed(self.rate, rate) {
            self.encoder = Some(make_h264_encoder(vw, vh, 10.0, rate)?);
            self.dims = (vw, vh);
            self.rate = rate;
            self.last_idr = None;
        }
        let enc = self.encoder.as_mut().unwrap();
        let now = Instant::now();
        let elapsed = self
            .last_idr
            .map_or(Duration::MAX, |last| now.duration_since(last));
        let requested = self.feedback.force.swap(false, Ordering::AcqRel);
        let force = requested
            || idr_due(
                elapsed,
                self.last_video_push
                    .map_or(Duration::ZERO, |t| now.duration_since(t)),
            );
        if force {
            enc.force_intra_frame();
        }
        let yuv = YUVBuffer::from_bgra8_source(BgraSliceU8::new(bgra, (vw as usize, vh as usize)));
        let bits = enc.encode(&yuv)?.to_vec();
        if bits.is_empty() {
            if requested {
                self.feedback.force.store(true, Ordering::Release);
            }
            return Ok(());
        }
        let out = with_stime(&bits, sei);
        self.write(frame.submission, out, force, requested, now)
    }

    fn write(
        &mut self,
        submission: u32,
        out: Vec<u8>,
        force: bool,
        _requested: bool,
        now: Instant,
    ) -> Result<()> {
        #[cfg(test)]
        let idr = out
            .windows(4)
            .any(|nal| nal[..3] == [0, 0, 1] && nal[3] & 31 == 5);
        let vt = self.track.clone();
        let vs = self.sender.clone();
        let vssrc = self.vssrc;
        let cached_pt = self.vpt;
        // Capture cadence varies from 10 fps to 0.5 fps. Advance the RTP clock
        // by the actual interval between frames submitted to the track.
        let duration = self
            .last_video_push
            .map(|last| video_sample_duration(now.duration_since(last)))
            .unwrap_or(Duration::from_millis(100));
        let result = self.rt.block_on(async move {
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
        });
        let pt = self.feedback.record_write(submission, result)?;
        if pt.is_some() {
            self.last_video_push = Some(now);
            if force {
                self.last_idr = Some(now);
            }
        } else {
            self.feedback.force.store(true, Ordering::Release);
        }
        self.vpt = pt;
        #[cfg(test)]
        if _requested && pt.is_some() && idr {
            self.feedback.requested_idrs.fetch_add(1, Ordering::Relaxed);
        }
        Ok(())
    }
}

const DC_BYTES: usize = 4 * 1024 * 1024;
struct Outbound {
    data: Vec<u8>,
    binary: bool,
    _budget: tokio::sync::OwnedSemaphorePermit,
}

pub struct RtcSession {
    worker: Option<VideoWorker>,
    feedback: Arc<Feedback>,
    rt: Runtime,
    mock_mode: bool,
    video_w: u32,
    video_h: u32,
    pc: Option<Arc<dyn PeerConnection>>,
    dc: Option<mpsc::Sender<Outbound>>,
    dc_budget: Arc<tokio::sync::Semaphore>,
    writer: Option<tokio::task::JoinHandle<()>>,
    dc_errors: Arc<AtomicU32>,
    audio_tx_err: u64,
    audio_skipped: u64,
    audio_track: Option<Arc<TrackLocalStaticSample>>,
    asender: Option<Arc<dyn RtpSender>>,
    vssrc: u32,
    assrc: u32,
    apt: Option<PayloadType>,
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
    rx_pcm: Arc<Mutex<Playout>>,
    voice_processed: bool,
    low_latency: bool,
    ice_servers: Vec<RTCIceServer>,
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
            worker: None,
            feedback: Arc::default(),
            rt,
            mock_mode,
            video_w: vw,
            video_h: vh,
            pc: None,
            dc: None,
            writer: None,
            dc_budget: Arc::new(tokio::sync::Semaphore::new(DC_BYTES)),
            dc_errors: Arc::default(),
            audio_tx_err: 0,
            audio_skipped: 0,
            audio_track: None,
            asender: None,
            vssrc: next_ssrc(),
            assrc: next_ssrc(),
            apt: None,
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
            rx_pcm: Arc::new(Mutex::new(Playout::default())),
            voice_processed: false,
            low_latency: false,
            ice_servers: vec![],
            mock_peer: None,
        })
    }

    fn create_offer(&mut self) -> Result<String> {
        let media = build_media_engine()?;
        let mut media_for_reg = media;
        let registry = register_default_interceptors(Registry::new(), &mut media_for_reg)?.with(
            Slot::from(14000),
            FeedbackReader {
                last_adjustment: None,
                video_ssrc: self.vssrc,
                last_twcc: None,
                feedback: self.feedback.clone(),
                read: VecDeque::new(),
                write: VecDeque::new(),
            },
        );
        let mut sb =
            SettingEngineBuilder::default().with_multicast_dns_mode(MulticastDnsMode::Disabled);
        if self.mock_mode {
            sb = sb.with_include_loopback_candidate(true);
        } else {
            use rtc::ice::network_type::NetworkType::*;
            sb = sb
                .with_network_types(vec![Udp4, Udp6, Tcp4, Tcp6])
                .with_ice_timeouts(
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
                .with_ice_servers(
                    vec![RTCIceServer {
                        urls: vec![
                            "stun:stun.cloudflare.com:3478".to_owned(),
                            "stun:global.stun.twilio.com:3478".to_owned(),
                            "stun:stun.l.google.com:19302".to_owned(),
                        ],
                        ..Default::default()
                    }]
                    .into_iter()
                    .chain(self.ice_servers.clone())
                    .collect(),
                )
                .build()
        };
        let udp_addrs = if self.mock_mode {
            vec!["127.0.0.1:0".to_owned()]
        } else {
            vec!["0.0.0.0:0".to_owned(), "[::]:0".to_owned()]
        };

        let (gather_tx, mut gather_rx) = mpsc::channel::<()>(1);
        let (srflx_tx, mut srflx_rx) = mpsc::channel::<()>(8);
        let relay = self
            .ice_servers
            .iter()
            .flat_map(|s| &s.urls)
            .any(|url| url.starts_with("turn:") || url.starts_with("turns:"));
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
                    .with_tcp_addrs(if mock_mode { vec![] } else { udp_addrs.clone() })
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
                        DataChannelEvent::OnClosing | DataChannelEvent::OnClose => break,
                        _ => {}
                    }
                }
                dc_state.store(DC_CLOSED, Ordering::Release);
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
                    let grace = if relay {
                        deadline
                    } else {
                        (tokio::time::Instant::now() + SRFLX_GRACE).min(deadline)
                    };
                    let _ = tokio::time::timeout_at(grace, gather_rx.recv()).await;
                }
            }
            let local_sdp = pc
                .local_description()
                .await
                .ok_or_else(|| anyhow::anyhow!("missing local SDP offer"))?
                .sdp;
            Ok::<_, anyhow::Error>((
                pc,
                dc,
                video_track,
                audio_track,
                vsender,
                asender,
                local_sdp,
            ))
        })?;

        self.pc = Some(pc);
        let (tx, mut rx) = mpsc::channel::<Outbound>(256);
        self.dc = Some(tx);
        let errors = self.dc_errors.clone();
        let state = self.dc_state.clone();
        self.writer = Some(self.rt.spawn(async move {
            while let Some(item) = rx.recv().await {
                let result = if item.binary {
                    dc.send(BytesMut::from(item.data.as_slice())).await
                } else {
                    dc.send_text(std::str::from_utf8(&item.data).expect("validated text"))
                        .await
                };
                if result.is_err() {
                    errors.fetch_add(1, Ordering::Relaxed);
                    state.store(DC_CLOSED, Ordering::Release);
                    break;
                }
            }
        }));
        self.worker = Some(VideoWorker::start(VideoEncoder {
            rt: self.rt.handle().clone(),
            track: vt,
            sender: vs,
            feedback: self.feedback.clone(),
            vssrc: self.vssrc,
            vpt: None,
            last_video_push: None,
            last_idr: None,
            encoder: None,
            dims: (0, 0),
            rate: 0,
        })?);
        self.audio_track = Some(at);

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
                                    let index = vp.fetch_add(1, Ordering::Relaxed);
                                    #[cfg(test)]
                                    if index == 0 {
                                        if let Some(media_ssrc) =
                                            track.ssrcs().await.first().copied()
                                        {
                                            track
                                                .write_rtcp(vec![Box::new(PictureLossIndication {
                                                    sender_ssrc: 0,
                                                    media_ssrc,
                                                })])
                                                .await
                                                .unwrap();
                                        }
                                    }
                                    #[cfg(not(test))]
                                    let _ = index;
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
        let w = if w == 0 { self.video_w } else { w };
        let h = if h == 0 { self.video_h } else { h };
        anyhow::ensure!(
            w > 0
                && h > 0
                && w % 2 == 0
                && h % 2 == 0
                && u64::from(w.div_ceil(16)) * u64::from(h.div_ceil(16)) <= 3600,
            "invalid video dimensions"
        );
        let n = w as usize * h as usize * 4;
        anyhow::ensure!(bgra.len() >= n && sei.len() <= 65536, "invalid frame");
        let worker = self
            .worker
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("video not ready"))?;
        let mut pixels = std::mem::take(&mut *worker.slot.spare.lock().unwrap());
        pixels.clear();
        pixels.extend_from_slice(&bgra[..n]);
        let job = FrameJob {
            submission: self
                .feedback
                .submitted
                .fetch_add(1, Ordering::Relaxed)
                .wrapping_add(1),
            annex_b: None,
            bgra: pixels,
            sei: sei.to_vec(),
            w,
            h,
        };
        let old = worker.slot.job.lock().unwrap().replace(job);
        worker.slot.wake.notify_one();
        drop(old);
        Ok(())
    }

    fn push_audio_pcm(&mut self, pcm: &[i16]) -> Result<bool> {
        let result = self.write_audio(pcm);
        match &result {
            Err(_) => self.audio_tx_err += 1,
            Ok(false) => self.audio_skipped += 1,
            _ => {}
        }
        result
    }
    fn write_audio(&mut self, pcm: &[i16]) -> Result<bool> {
        let pkt: Vec<u8> = if pcm.is_empty() {
            OPUS_SILENCE.to_vec()
        } else if let Some(enc) = self.opus_enc.as_mut() {
            let mut frame = [0i16; 960];
            let n = pcm.len().min(960);
            frame[..n].copy_from_slice(&pcm[..n]);
            if !self.voice_processed {
                if let Ok(mut q) = self.rx_pcm.lock() {
                    q.suppress(&mut frame, self.low_latency);
                }
            }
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
        Ok(pt.is_some())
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
        q.pull(out, Instant::now())
    }

    fn dc_send(&self, is_binary: bool, data: &[u8]) -> Result<()> {
        let result = (|| -> Result<()> {
            anyhow::ensure!(
                self.dc_state.load(Ordering::Acquire) == DC_OPEN && data.len() <= DC_BYTES,
                "data channel unavailable"
            );
            let Some(tx) = &self.dc else {
                bail!("no writer")
            };
            let slot = tx
                .try_reserve()
                .map_err(|_| anyhow::anyhow!("writer unavailable"))?;
            let budget = self
                .dc_budget
                .clone()
                .try_acquire_many_owned(data.len() as u32)?;
            if !is_binary {
                std::str::from_utf8(data)?;
            }
            slot.send(Outbound {
                data: data.to_vec(),
                binary: is_binary,
                _budget: budget,
            });
            Ok(())
        })();
        if result.is_err() {
            self.dc_errors.fetch_add(1, Ordering::Relaxed);
        }
        result
    }

    fn dc_poll(&mut self, timeout_ms: i32) -> Option<DcMsg> {
        if timeout_ms <= 0 {
            return self.dc_rx.try_recv().ok();
        }
        let dur = Duration::from_millis(timeout_ms as u64);
        self.rt.block_on(async {
            tokio::time::timeout(dur, self.dc_rx.recv())
                .await
                .ok()
                .flatten()
        })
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
            "pc={} ice={} dc={} host={} srflx={} remote_udp={} remote_tcp={} target_bps={} dc_queued={} pli={} twcc={} rr_loss={} video_written={} audio_tx_err={} dc_err={} audio_skipped={} rr_jitter={} rr_delay={}",
            pc_state_name(pc),
            ice_state_name(ice),
            dc_state_name(dc),
            self.local_host_count.load(Ordering::Relaxed),
            self.local_srflx_count.load(Ordering::Relaxed),
            self.remote_udp_count.load(Ordering::Relaxed),
            self.remote_tcp_count.load(Ordering::Relaxed),
            self.feedback.target.load(Ordering::Acquire),
            self.dc
                .as_ref()
                .map_or(0, |tx| tx.max_capacity() - tx.capacity()),
            self.feedback.pli.load(Ordering::Relaxed),
            self.feedback.twcc.load(Ordering::Relaxed),
            self.feedback.rr_loss.load(Ordering::Relaxed),
            self.feedback.written.load(Ordering::Acquire) as u32,
            self.audio_tx_err,
            self.dc_errors.load(Ordering::Relaxed),
            self.audio_skipped,
            self.feedback.rr_jitter.load(Ordering::Relaxed),
            self.feedback.rr_delay.load(Ordering::Relaxed),
        )
    }

    fn close(&mut self) {
        self.stop.store(true, Ordering::Release);
        drop(self.worker.take());
        // Stop can enqueue the final command replies just before closing.
        // Give the sole writer one tick to flush, even on a stalled link.
        drop(self.dc.take());
        let writer = self.writer.take();
        let pc = self.pc.take();
        let mock = self.mock_peer.take();
        self.rt.block_on(async move {
            if let Some(mut task) = writer {
                if tokio::time::timeout(Duration::from_millis(150), &mut task)
                    .await
                    .is_err()
                {
                    task.abort();
                }
            }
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
    match sess.push_audio_pcm(slice) {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(_) => -2,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_played(h: *mut RtcSession, pcm: *const i16, n: usize) {
    if !pcm.is_null()
        && (1..=960).contains(&n)
        && let Some(session) = unsafe { h.as_ref() }
        && let Ok(mut queue) = session.rx_pcm.lock()
    {
        queue.played(
            unsafe { std::slice::from_raw_parts(pcm, n) },
            Instant::now(),
        );
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn skydive_rtc_reset_echo(h: *mut RtcSession) {
    if let Some(session) = unsafe { h.as_ref() }
        && let Ok(mut queue) = session.rx_pcm.lock()
    {
        queue.reset_echo();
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
    fn dc_budget_and_fifo() {
        let mut s = RtcSession::create(true, 320, 192).unwrap();
        let (tx, mut rx) = mpsc::channel(256);
        s.dc = Some(tx);
        assert!(s.dc_send(true, &[1]).is_err());
        s.dc_state.store(DC_OPEN, Ordering::Release);
        for i in 0..=255 {
            s.dc_send(true, &[i]).unwrap();
        }
        assert!(s.dc_send(true, &[1]).is_err());
        for i in 0..=255 {
            assert_eq!(rx.try_recv().unwrap().data, [i]);
        }
        s.dc_send(true, &vec![0; DC_BYTES]).unwrap();
        assert!(s.dc_send(true, &[1]).is_err());
        drop(rx);
        assert!(s.dc_send(true, &[1]).is_err());
        assert_eq!(s.dc_errors.load(Ordering::Relaxed), 4);
    }

    #[test]
    fn twcc_reader_limits_bursts_and_forwards_every_report() {
        use rtc::rtcp::transport_feedbacks::transport_layer_cc::RunLengthChunk;
        use rtc::sansio::Protocol;
        let mut reader = FeedbackReader {
            last_adjustment: None,
            video_ssrc: 7,
            last_twcc: None,
            feedback: Arc::default(),
            read: Default::default(),
            write: Default::default(),
        };
        let start = Instant::now();
        use SymbolTypeTcc::{PacketNotReceived as lost, PacketReceivedSmallDelta as received};
        for (ms, status, expected) in [
            (0, lost, 1200000),
            (50, lost, 1200000),
            (499, lost, 1200000),
            (500, lost, 960000),
            (1499, received, 960000),
            (1500, received, 1010000),
            (1550, received, 1010000),
            (2500, received, 1060000),
        ] {
            let report = TransportLayerCc {
                packet_status_count: 10,
                packet_chunks: vec![PacketStatusChunk::RunLengthChunk(RunLengthChunk {
                    run_length: 10,
                    packet_status_symbol: status,
                    ..Default::default()
                })],
                ..Default::default()
            };
            reader
                .handle_read(TaggedPacket {
                    now: start + Duration::from_millis(ms),
                    transport: Default::default(),
                    message: rtc::interceptor::AttributedPacket::new(Packet::Rtcp(vec![Box::new(
                        report,
                    )])),
                })
                .unwrap();
            assert_eq!(reader.feedback.target.load(Ordering::Acquire), expected);
            assert!(reader.poll_read().is_some());
        }
        assert_eq!(reader.feedback.twcc.load(Ordering::Relaxed), 8);
        for (ms, ssrc, expected) in [
            (5500, 7, 1060000),
            (5501, 8, 1060000),
            (5502, 7, 848000),
            (6002, 7, 678400),
            (7600, 7, 728400),
        ] {
            if ms == 7600 {
                reader
                    .handle_read(TaggedPacket {
                        now: start + Duration::from_millis(7100),
                        transport: Default::default(),
                        message: rtc::interceptor::AttributedPacket::new(Packet::Rtcp(vec![
                            Box::new(TransportLayerCc {
                                packet_status_count: 1,
                                packet_chunks: vec![PacketStatusChunk::RunLengthChunk(
                                    RunLengthChunk {
                                        run_length: 1,
                                        packet_status_symbol: received,
                                        ..Default::default()
                                    },
                                )],
                                ..Default::default()
                            }),
                        ])),
                    })
                    .unwrap();
            }
            let mut rr = ReceiverReport::default();
            rr.reports.push(Default::default());
            rr.reports[0].ssrc = ssrc;
            rr.reports[0].fraction_lost = 100;
            reader
                .handle_read(TaggedPacket {
                    now: start + Duration::from_millis(ms),
                    transport: Default::default(),
                    message: rtc::interceptor::AttributedPacket::new(Packet::Rtcp(vec![Box::new(
                        rr,
                    )])),
                })
                .unwrap();
            assert_eq!(reader.feedback.target.load(Ordering::Acquire), expected);
        }
    }

    #[test]
    fn audio_without_a_track_is_a_failed_write() {
        let mut s = RtcSession::create(true, 320, 192).unwrap();
        assert!(s.push_audio_pcm(&[]).is_err());
        assert_eq!(s.audio_tx_err, 1);
        assert_eq!(s.audio_skipped, 0);
    }

    #[test]
    fn static_video_policy() {
        assert!(!idr_due(Duration::from_secs(4), Duration::from_secs(2)));
        assert!(idr_due(Duration::from_secs(6), Duration::from_secs(2)));
        assert!(idr_due(Duration::from_secs(2), Duration::from_millis(100)));
        assert!(!rate_changed(1000000, 1249999));
        assert!(rate_changed(1000000, 1250000));
    }

    #[test]
    fn only_successful_writes_advance_stats() {
        let feedback = Feedback::default();
        assert!(
            feedback
                .record_write(1, Err(anyhow::anyhow!("write failed")))
                .is_err()
        );
        assert_eq!(feedback.record_write(2, Ok(None)).unwrap(), None);
        assert_eq!(feedback.written.load(Ordering::Acquire), 0);
        assert_eq!(feedback.record_write(3, Ok(Some(96))).unwrap(), Some(96));
        assert_eq!(feedback.written.load(Ordering::Acquire), (3 << 32) | 1);
    }

    #[test]
    fn stime_between_parameter_sets_and_slice() {
        let input = [0, 0, 0, 1, 103, 0, 0, 1, 104, 0, 0, 0, 1, 101];
        let sei = [0, 0, 1, 6, 42];
        assert_eq!(
            with_stime(&input, &sei),
            [&input[..9], &sei, &input[9..]].concat()
        );
        assert_eq!(
            with_stime(&[0, 0, 1, 65], &sei),
            [0, 0, 1, 6, 42, 0, 0, 1, 65]
        );
    }

    #[test]
    fn opus_encoder_enables_inband_fec_for_ten_percent_loss() {
        let encoder = OpusEncoder::new().unwrap();
        for (request, expected) in [
            (unsafe_libopus::OPUS_GET_INBAND_FEC_REQUEST, 1),
            (unsafe_libopus::OPUS_GET_PACKET_LOSS_PERC_REQUEST, 10),
        ] {
            let mut value = 0i32;
            let rc = unsafe { unsafe_libopus::opus_encoder_ctl!(encoder.ptr, request, &mut value) };
            assert_eq!(rc, 0);
            assert_eq!(value, expected);
        }
    }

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
        session.rx_pcm.lock().unwrap().pcm.extend([1, 2, 3]);
        unsafe { skydive_rtc_clear_rx_audio(&mut session) };
        let mut pcm = [0; 3];
        assert_eq!(session.pull_audio_pcm(&mut pcm), 0);
        session.rx_pcm.lock().unwrap().pcm.push_back(4);
        assert_eq!(session.pull_audio_pcm(&mut pcm), 1);
        assert_eq!(pcm[0], 4);
    }

    #[test]
    fn offline_webrtc_loopback_h264_sei_opus_and_datachannel() {
        let h = skydive_rtc_new(1, 320, 192);
        assert!(!h.is_null());

        assert_eq!(unsafe { native::skydive_rtc_written_video_stats(h) }, 0);
        let offer_ptr = unsafe { skydive_rtc_create_offer(h) };
        assert!(!offer_ptr.is_null());
        let offer = unsafe { CStr::from_ptr(offer_ptr) }.to_str().unwrap();
        for fb in ["nack", "nack pli", "ccm fir", "goog-remb", "transport-cc"] {
            assert!(
                offer
                    .lines()
                    .any(|line| line.trim() == format!("a=rtcp-fb:102 {fb}")),
                "missing {fb}"
            );
        }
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
        assert!(diag.contains(" remote_tcp=0 "), "diag: {diag}");

        // Read initial session.created text message from mock answerer
        let mut is_bin = 0i32;
        let mut out_len = 0usize;
        let p = unsafe { skydive_rtc_dc_poll(h, &mut is_bin, &mut out_len, 3000) };
        assert!(!p.is_null());
        assert_eq!(is_bin, 0);
        let msg = unsafe { std::slice::from_raw_parts(p, out_len) };
        assert!(
            std::str::from_utf8(msg)
                .unwrap()
                .contains("session.created")
        );
        unsafe { skydive_rtc_free_bytes(p, out_len) };

        // Send an Annex-B access unit through the negotiated track before switching to BGRA.
        let annex = [0, 0, 0, 1, 0x65, 1, 2, 3];
        assert_eq!(
            unsafe { native::skydive_rtc_push_video_h264(h, annex.as_ptr(), annex.len()) },
            0
        );
        // Bidirectional DataChannel text + binary roundtrip
        let ping = b"{\"type\":\"ping\",\"n\":1}";
        assert_eq!(
            unsafe { skydive_rtc_dc_send(h, 0, ping.as_ptr(), ping.len()) },
            0
        );
        let bin_payload = [0x1Fu8, 0x8B, 0x08, 0x00, 0xDE, 0xAD, 0xBE, 0xEF];
        assert_eq!(
            unsafe { skydive_rtc_dc_send(h, 1, bin_payload.as_ptr(), bin_payload.len()) },
            0
        );
        let p2 = unsafe { skydive_rtc_dc_poll(h, &mut is_bin, &mut out_len, 3000) };
        assert!(!p2.is_null());
        assert_eq!(is_bin, 0);
        assert_eq!(unsafe { std::slice::from_raw_parts(p2, out_len) }, ping);
        unsafe { skydive_rtc_free_bytes(p2, out_len) };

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
            0, 0, 0, 1, 0x06, 0x05, 40, 0x76, 0x8b, 0xb5, 0x8b, 0x6d, 0x65, 0x47, 0x3f, 0xa6, 0x8d,
            0x53, 0x54, 0x49, 0x4d, 0x45, 0x03, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08,
            0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06,
            0x07, 0x08, 0x80,
        ];
        let pcm = vec![512i16; 960];
        for _ in 0..16 {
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

        assert_eq!(
            unsafe { &*h }
                .feedback
                .requested_idrs
                .load(Ordering::Relaxed),
            1
        );
        let stats = unsafe { native::skydive_rtc_written_video_stats(h) };
        let count = stats as u32;
        assert!(count > 0 && u64::from(count) <= stats >> 32);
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
            "pc=new ice=new dc=waiting host=0 srflx=0 remote_udp=0 remote_tcp=0 target_bps=0 dc_queued=0 pli=0 twcc=0 rr_loss=0 video_written=0 audio_tx_err=0 dc_err=0 audio_skipped=0 rr_jitter=0 rr_delay=0"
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
            diag_of(h).contains(" remote_udp=2 remote_tcp=1 "),
            "diag: {}",
            diag_of(h)
        );
        unsafe { skydive_rtc_close(h) };
    }

    #[test]
    fn remb_initializes_then_allows_gradual_recovery() {
        use rtc::sansio::Protocol;
        let mut reader = FeedbackReader {
            last_adjustment: None,
            video_ssrc: 7,
            last_twcc: None,
            feedback: Arc::default(),
            read: Default::default(),
            write: Default::default(),
        };
        reader.feedback.twcc.store(1, Ordering::Relaxed);
        let now = Instant::now();
        for bitrate in [600000., 900000.] {
            let report = ReceiverEstimatedMaximumBitrate {
                bitrate,
                ..Default::default()
            };
            reader
                .handle_read(TaggedPacket {
                    now,
                    transport: Default::default(),
                    message: rtc::interceptor::AttributedPacket::new(Packet::Rtcp(vec![Box::new(
                        report,
                    )])),
                })
                .unwrap();
            assert_eq!(reader.feedback.target.load(Ordering::Acquire), 600000);
        }
        reader.adjust(now, 0);
        assert_eq!(reader.feedback.target.load(Ordering::Acquire), 650000);
    }
}
