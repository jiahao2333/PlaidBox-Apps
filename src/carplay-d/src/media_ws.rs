//! Zero-copy Annex-B WebCodecs MediaSink & WebSocket broadcaster.
//!
//! `cars-airplay` `ScreenStream` delivers Annex-B (`00 00 00 01`) frames to `MediaSink::on_video_frame`,
//! while `on_video_config` provides the raw `avcC`/`hvcC` configuration box (or Annex-B SPS/PPS).
//! We extract Annex-B SPS/PPS from `avcC`/`hvcC` and ensure every IDR keyframe begins with SPS+PPS
//! so Chromium WebCodecs `VideoDecoder` (configured in Annex-B mode without `description`) decodes
//! cleanly on the very first keyframe and recovers instantly on reconnect or D-gear fallback.

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use bytes::{BufMut, Bytes, BytesMut};
use cars_airplay::{AudioCodecKind, AudioFormat, AudioStreamId, MediaSink, VideoCodec};
use parking_lot::{Mutex, RwLock};
use symphonia::core::codecs::audio::well_known::CODEC_ID_AAC;
use symphonia::core::codecs::audio::{AudioCodecParameters, AudioDecoder, AudioDecoderOptions};
use symphonia::core::packet::PacketRef;
use symphonia::core::units::{Duration, Timestamp};
use symphonia::default::codecs::AacDecoder;
use tokio::sync::broadcast;

pub const WS_TAG_CODEC_CONFIG: u8 = 0x01;
pub const WS_TAG_VIDEO_FRAME: u8 = 0x02;
pub const WS_TAG_AUDIO_FRAME: u8 = 0x03;

#[derive(Clone, Debug)]
pub struct CachedCodec {
    pub codec: VideoCodec,
    pub codec_string: String,
    pub annex_b_param_sets: Vec<u8>,
}

#[derive(Clone, Debug, serde::Serialize)]
pub struct VideoStatsSnapshot {
    pub stream_active: bool,
    pub codec: String,
    pub frames_total: u64,
    pub keyframes_total: u64,
    pub last_frame_bytes: usize,
    pub has_cached_idr: bool,
    pub audio_packets_total: u64,
    pub audio_desc: String,
}

struct AacStreamDecoder {
    sample_rate: u32,
    channels: u16,
    decoder: AacDecoder,
    floats: Vec<f32>,
}

impl AacStreamDecoder {
    fn new(sample_rate: u32, channels: u16) -> Result<Self, String> {
        let mut params = AudioCodecParameters::new();
        params
            .for_codec(CODEC_ID_AAC)
            .with_sample_rate(sample_rate)
            .with_extra_data(audio_specific_config(sample_rate, channels).into());
        let decoder = AacDecoder::try_new(&params, &AudioDecoderOptions::default())
            .map_err(|e| format!("open AAC decoder: {e}"))?;
        Ok(Self {
            sample_rate,
            channels,
            decoder,
            floats: Vec::new(),
        })
    }

    fn decode_to_be_pcm(&mut self, payload: &[u8]) -> Result<Vec<u8>, String> {
        if payload.is_empty() {
            return Ok(Vec::new());
        }
        let packet = PacketRef::new(0, Timestamp::from(0i64), Duration::from(0u64), payload);
        let decoded = self
            .decoder
            .decode_ref(&packet)
            .map_err(|e| format!("AAC decode: {e}"))?;
        decoded.copy_to_vec_interleaved(&mut self.floats);
        let mut out = Vec::with_capacity(self.floats.len() * 2);
        for &v in &self.floats {
            let s = ((v * 32768.0) as i32).clamp(-32768, 32767) as i16;
            out.extend_from_slice(&s.to_be_bytes());
        }
        Ok(out)
    }
}

fn aac_frequency_index(sample_rate: u32) -> u8 {
    match sample_rate {
        96_000 => 0,
        88_200 => 1,
        64_000 => 2,
        48_000 => 3,
        44_100 => 4,
        32_000 => 5,
        24_000 => 6,
        22_050 => 7,
        16_000 => 8,
        12_000 => 9,
        11_025 => 10,
        8_000 => 11,
        7_350 => 12,
        _ => 3,
    }
}

fn audio_specific_config(sample_rate: u32, channels: u16) -> [u8; 2] {
    let object_type: u16 = 2; // AAC-LC
    let freq_idx = u16::from(aac_frequency_index(sample_rate));
    let ch_cfg = channels.clamp(1, 7);
    ((object_type << 11) | (freq_idx << 7) | (ch_cfg << 3)).to_be_bytes()
}

pub struct WebCodecsMediaSink {
    codec_state: RwLock<CachedCodec>,
    cached_idr: Mutex<Option<Bytes>>,
    recovery_cb: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    aac_decoders: Mutex<HashMap<AudioStreamId, AacStreamDecoder>>,
    stream_active: AtomicBool,
    frames_total: AtomicU64,
    keyframes_total: AtomicU64,
    last_frame_bytes: AtomicU64,
    audio_packets_total: AtomicU64,
    audio_desc: RwLock<String>,
    tx: broadcast::Sender<Bytes>,
}

impl WebCodecsMediaSink {
    pub fn new() -> Arc<Self> {
        let (tx, _) = broadcast::channel(256);
        Arc::new(Self {
            codec_state: RwLock::new(CachedCodec {
                codec: VideoCodec::H264,
                codec_string: "avc1.64002a".to_owned(),
                annex_b_param_sets: Vec::new(),
            }),
            cached_idr: Mutex::new(None),
            recovery_cb: Mutex::new(None),
            aac_decoders: Mutex::new(HashMap::new()),
            stream_active: AtomicBool::new(false),
            frames_total: AtomicU64::new(0),
            keyframes_total: AtomicU64::new(0),
            last_frame_bytes: AtomicU64::new(0),
            audio_packets_total: AtomicU64::new(0),
            audio_desc: RwLock::new(String::new()),
            tx,
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<Bytes> {
        self.tx.subscribe()
    }

    pub fn codec_packet(&self) -> Bytes {
        let cs = self.codec_state.read();
        build_codec_packet(cs.codec, &cs.codec_string)
    }

    pub fn cached_idr_packet(&self) -> Option<Bytes> {
        self.cached_idr.lock().clone()
    }

    pub fn request_keyframe(&self) {
        if let Some(cb) = self.recovery_cb.lock().clone() {
            cb();
        }
    }

    /// Push a raw frame packet directly (used by LAN upstream relay bridge).
    pub fn push_relay_packet(&self, packet: Bytes) {
        if packet.first() == Some(&WS_TAG_VIDEO_FRAME) {
            self.stream_active.store(true, Ordering::Release);
            self.frames_total.fetch_add(1, Ordering::Relaxed);
            self.last_frame_bytes.store(packet.len() as u64, Ordering::Relaxed);
            let is_idr = packet.get(1).copied().unwrap_or(0) & 0x01 != 0;
            if is_idr {
                self.keyframes_total.fetch_add(1, Ordering::Relaxed);
                *self.cached_idr.lock() = Some(packet.clone());
            }
        }
        let _ = self.tx.send(packet);
    }

    pub fn clear_stream(&self) {
        self.stream_active.store(false, Ordering::Release);
        *self.cached_idr.lock() = None;
        self.aac_decoders.lock().clear();
        *self.audio_desc.write() = String::new();
    }

    pub fn stats(&self) -> VideoStatsSnapshot {
        let cs = self.codec_state.read();
        VideoStatsSnapshot {
            stream_active: self.stream_active.load(Ordering::Acquire),
            codec: cs.codec_string.clone(),
            frames_total: self.frames_total.load(Ordering::Relaxed),
            keyframes_total: self.keyframes_total.load(Ordering::Relaxed),
            last_frame_bytes: self.last_frame_bytes.load(Ordering::Relaxed) as usize,
            has_cached_idr: self.cached_idr.lock().is_some(),
            audio_packets_total: self.audio_packets_total.load(Ordering::Relaxed),
            audio_desc: self.audio_desc.read().clone(),
        }
    }
}

impl MediaSink for WebCodecsMediaSink {
    fn on_video_codec(&self, stream_type: i32, codec: VideoCodec) {
        if stream_type != 110 {
            return;
        }
        let mut cs = self.codec_state.write();
        cs.codec = codec;
        cs.codec_string = match codec {
            VideoCodec::H264 => "avc1.64002a".to_owned(),
            VideoCodec::H265 => "hvc1.1.6.L120.B0".to_owned(),
        };
        let pkt = build_codec_packet(cs.codec, &cs.codec_string);
        drop(cs);
        let _ = self.tx.send(pkt);
    }

    fn on_video_config(&self, stream_type: i32, codec_data: &[u8]) {
        if stream_type != 110 || codec_data.is_empty() {
            return;
        }
        let mut cs = self.codec_state.write();
        match cs.codec {
            VideoCodec::H264 => {
                if let Some((codec_str, param_sets)) = parse_avcc_to_annex_b(codec_data) {
                    cs.codec_string = codec_str;
                    cs.annex_b_param_sets = param_sets;
                } else if starts_with_annex_b(codec_data) {
                    cs.annex_b_param_sets = codec_data.to_vec();
                }
            }
            VideoCodec::H265 => {
                if let Some((codec_str, param_sets)) = parse_hvcc_to_annex_b(codec_data) {
                    cs.codec_string = codec_str;
                    cs.annex_b_param_sets = param_sets;
                } else if starts_with_annex_b(codec_data) {
                    cs.annex_b_param_sets = codec_data.to_vec();
                }
            }
        }
        let pkt = build_codec_packet(cs.codec, &cs.codec_string);
        drop(cs);
        let _ = self.tx.send(pkt);
    }

    fn on_video_frame(&self, stream_type: i32, annex_b: Vec<u8>, sender_nanos: u64, _arrival_nanos: u64) {
        if stream_type != 110 || annex_b.is_empty() {
            return;
        }
        let (codec, param_sets) = {
            let cs = self.codec_state.read();
            (cs.codec, cs.annex_b_param_sets.clone())
        };
        let is_hevc = codec == VideoCodec::H265;
        let (is_idr, has_sps) = inspect_annex_b(&annex_b, is_hevc);

        let pts_us = sender_nanos / 1_000;
        let flags: u8 = (if is_idr { 0x01 } else { 0 }) | (if is_hevc { 0x02 } else { 0 });

        let extra = if is_idr && !has_sps && !param_sets.is_empty() {
            param_sets.len()
        } else {
            0
        };
        let mut buf = BytesMut::with_capacity(10 + extra + annex_b.len());
        buf.put_u8(WS_TAG_VIDEO_FRAME);
        buf.put_u8(flags);
        buf.put_u64(pts_us);
        if extra > 0 {
            buf.extend_from_slice(&param_sets);
        }
        buf.extend_from_slice(&annex_b);
        let packet = buf.freeze();

        self.stream_active.store(true, Ordering::Release);
        self.frames_total.fetch_add(1, Ordering::Relaxed);
        self.last_frame_bytes.store(packet.len() as u64, Ordering::Relaxed);
        if is_idr {
            self.keyframes_total.fetch_add(1, Ordering::Relaxed);
            *self.cached_idr.lock() = Some(packet.clone());
        }
        let _ = self.tx.send(packet);
    }

    fn set_video_recovery_handler(&self, stream_type: i32, handler: Option<Arc<dyn Fn() + Send + Sync>>) {
        if stream_type != 110 {
            return;
        }
        *self.recovery_cb.lock() = handler;
    }

    fn on_screen_stream_active(&self, stream_type: i32, active: bool) {
        if stream_type != 110 {
            return;
        }
        self.stream_active.store(active, Ordering::Release);
        if !active {
            *self.cached_idr.lock() = None;
        }
    }

    fn on_audio_started(&self, id: &AudioStreamId, format: &AudioFormat, _first_sample: u32) {
        self.aac_decoders.lock().remove(id);
        let decoded_tag = if format.codec == AudioCodecKind::AacLc {
            "->PCM"
        } else {
            ""
        };
        *self.audio_desc.write() = format!(
            "{:?}{decoded_tag} {}Hz {}ch ({})",
            format.codec, format.sample_rate, format.channels, format.audio_type
        );
    }

    fn on_audio_rtp(&self, id: &AudioStreamId, format: &AudioFormat, rtp: &[u8], _sample: u32) {
        if rtp.len() <= 12 {
            return;
        }
        let csrc_count = usize::from(rtp[0] & 0x0f);
        let hdr_len = 12 + 4 * csrc_count;
        if rtp.len() <= hdr_len {
            return;
        }
        let payload = &rtp[hdr_len..];
        if payload.is_empty() {
            return;
        }
        if format.codec == AudioCodecKind::Opus && payload.len() < 4 {
            // Skip Opus DTX filler packets.
            return;
        }

        let channels: u8 = format.channels.clamp(1, 2) as u8;
        let stream_kind: u8 = if format.audio_type == "media" { 0 } else { 1 };

        if format.codec == AudioCodecKind::AacLc {
            let decoded_pcm = {
                let mut map = self.aac_decoders.lock();
                let need_init = match map.get(id) {
                    Some(d) => d.sample_rate != format.sample_rate || d.channels != format.channels,
                    None => true,
                };
                if need_init {
                    match AacStreamDecoder::new(format.sample_rate, format.channels) {
                        Ok(dec) => {
                            map.insert(id.clone(), dec);
                        }
                        Err(_) => {
                            map.remove(id);
                        }
                    }
                }
                match map.get_mut(id) {
                    Some(dec) => match dec.decode_to_be_pcm(payload) {
                        Ok(pcm) => Some(pcm),
                        Err(_) => {
                            map.remove(id);
                            None
                        }
                    },
                    None => None,
                }
            };
            if let Some(pcm) = decoded_pcm {
                if pcm.is_empty() {
                    return;
                }
                let mut buf = BytesMut::with_capacity(8 + pcm.len());
                buf.put_u8(WS_TAG_AUDIO_FRAME);
                buf.put_u8(0); // LPCM 16-bit big-endian (decoded in Rust from AAC-LC)
                buf.put_u8(channels);
                buf.put_u8(stream_kind);
                buf.put_u32(format.sample_rate);
                buf.extend_from_slice(&pcm);
                self.audio_packets_total.fetch_add(1, Ordering::Relaxed);
                let _ = self.tx.send(buf.freeze());
                return;
            }
        }

        let codec_id: u8 = match format.codec {
            AudioCodecKind::Lpcm => 0,
            AudioCodecKind::AacLc => 1,
            AudioCodecKind::Opus => 2,
        };
        let mut buf = BytesMut::with_capacity(8 + payload.len());
        buf.put_u8(WS_TAG_AUDIO_FRAME);
        buf.put_u8(codec_id);
        buf.put_u8(channels);
        buf.put_u8(stream_kind);
        buf.put_u32(format.sample_rate);
        buf.extend_from_slice(payload);
        self.audio_packets_total.fetch_add(1, Ordering::Relaxed);
        let _ = self.tx.send(buf.freeze());
    }

    fn on_audio_stopped(&self, id: &AudioStreamId) {
        self.aac_decoders.lock().remove(id);
    }
}

fn build_codec_packet(codec: VideoCodec, codec_str: &str) -> Bytes {
    let raw = codec_str.as_bytes();
    let mut b = BytesMut::with_capacity(3 + raw.len());
    b.put_u8(WS_TAG_CODEC_CONFIG);
    b.put_u8(if codec == VideoCodec::H265 { 1 } else { 0 });
    b.put_u8(raw.len().min(255) as u8);
    b.extend_from_slice(&raw[..raw.len().min(255)]);
    b.freeze()
}

fn starts_with_annex_b(data: &[u8]) -> bool {
    (data.len() >= 4 && data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 1)
        || (data.len() >= 3 && data[0] == 0 && data[1] == 0 && data[2] == 1)
}

/// Parses an ISO BMFF `avcC` decoder configuration record into `(codec_string, annex_b_sps_pps)`.
pub fn parse_avcc_to_annex_b(data: &[u8]) -> Option<(String, Vec<u8>)> {
    if data.len() < 7 || data[0] != 1 {
        return None;
    }
    let codec_str = format!("avc1.{:02x}{:02x}{:02x}", data[1], data[2], data[3]);
    let mut out = Vec::new();
    let num_sps = (data[5] & 0x1f) as usize;
    let mut pos = 6;
    for _ in 0..num_sps {
        if pos + 2 > data.len() {
            return None;
        }
        let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
        pos += 2;
        if pos + len > data.len() {
            return None;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&data[pos..pos + len]);
        pos += len;
    }
    if pos < data.len() {
        let num_pps = data[pos] as usize;
        pos += 1;
        for _ in 0..num_pps {
            if pos + 2 > data.len() {
                break;
            }
            let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            pos += 2;
            if pos + len > data.len() {
                break;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&data[pos..pos + len]);
            pos += len;
        }
    }
    Some((codec_str, out))
}

/// Parses an ISO BMFF `hvcC` configuration record into `(codec_string, annex_b_vps_sps_pps)`.
pub fn parse_hvcc_to_annex_b(data: &[u8]) -> Option<(String, Vec<u8>)> {
    if data.len() < 23 || data[0] != 1 {
        return None;
    }
    let profile_idc = data[1] & 0x1f;
    let level_idc = data[12];
    let codec_str = format!("hvc1.{profile_idc}.6.L{level_idc}.B0");
    let num_arrays = data[22] as usize;
    let mut pos = 23;
    let mut out = Vec::new();
    for _ in 0..num_arrays {
        if pos + 3 > data.len() {
            break;
        }
        let _nalu_type = data[pos] & 0x3f;
        let num_nalus = u16::from_be_bytes([data[pos + 1], data[pos + 2]]) as usize;
        pos += 3;
        for _ in 0..num_nalus {
            if pos + 2 > data.len() {
                break;
            }
            let len = u16::from_be_bytes([data[pos], data[pos + 1]]) as usize;
            pos += 2;
            if pos + len > data.len() {
                break;
            }
            out.extend_from_slice(&[0, 0, 0, 1]);
            out.extend_from_slice(&data[pos..pos + len]);
            pos += len;
        }
    }
    Some((codec_str, out))
}

/// Inspects an Annex-B buffer for IDR slice and SPS presence.
pub fn inspect_annex_b(data: &[u8], is_hevc: bool) -> (bool, bool) {
    let mut is_idr = false;
    let mut has_sps = false;
    let mut i = 0;
    while i + 3 < data.len() {
        let header_pos = if data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1 {
            Some(i + 3)
        } else if i + 4 < data.len() && data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1 {
            Some(i + 4)
        } else {
            None
        };
        if let Some(hp) = header_pos {
            if hp < data.len() {
                let b = data[hp];
                if is_hevc {
                    let ntype = (b >> 1) & 0x3f;
                    if (16..=21).contains(&ntype) {
                        is_idr = true;
                    } else if ntype == 33 {
                        has_sps = true;
                    }
                } else {
                    let ntype = b & 0x1f;
                    if ntype == 5 {
                        is_idr = true;
                    } else if ntype == 7 {
                        has_sps = true;
                    }
                }
            }
            i = hp;
        } else {
            i += 1;
        }
    }
    (is_idr, has_sps)
}

/// Offline self-test verifying pure-Rust `symphonia` AAC-LC access-unit decoding to 16-bit big-endian LPCM.
pub fn selftest_aac_decode() -> Result<(), String> {
    // Two authentic 44.1 kHz stereo ADTS frames (440 Hz sine wave; frame 0 is encoder priming, frame 1 carries tone).
    const ADTS_FRAMES: [&str; 2] = [
        "fff1508014bffcde02004c61766336332e32342e3130300042589fffffffe000055b311c2f0419af555c71f522ee4924968dcb492222033b3b3d3aafe1fb504848495cd2532348cec0c6c18181818181818d83030303220606366c181912206366c181819122446cd9b06448914b29b372cb2c008402b084215ad4054405484056a8420ad6b084215ad484056b08420ad4056a8420ad4056b084215ad4400007c1f2000007",
        "fff150800d1ffc2149eefffff456608e03658921afa9c69c6bfbbae1ae3561bfc49cbd618ccd2c5d5f9e0cd2aa07ce263fce7ea7f39fa9fcdea202230088f388bc07eecd9e11fd0df7789d04eb8ff094bfac678b9e89e2fa5084c413041ac107c00130000741d0e0",
    ];
    let mut dec = AacStreamDecoder::new(44_100, 2)?;
    let mut last_pcm = Vec::new();
    for (idx, frame_hex) in ADTS_FRAMES.iter().enumerate() {
        let adts = hex::decode(frame_hex).map_err(|e| format!("hex decode frame {idx}: {e}"))?;
        if adts.len() <= 7 {
            return Err(format!("ADTS frame {idx} too short"));
        }
        let pcm = dec.decode_to_be_pcm(&adts[7..])?;
        if pcm.len() != 1024 * 2 * 2 {
            return Err(format!(
                "frame {idx}: expected 4096 PCM bytes, got {}",
                pcm.len()
            ));
        }
        last_pcm = pcm;
    }
    let peak = last_pcm
        .chunks_exact(2)
        .map(|b| i16::from_be_bytes([b[0], b[1]]).unsigned_abs())
        .max()
        .unwrap_or(0);
    if peak < 100 {
        return Err(format!("decoded AAC frame 1 had near-zero peak amplitude ({peak})"));
    }
    Ok(())
}
