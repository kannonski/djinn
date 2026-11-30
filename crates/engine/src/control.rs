//! Control plane — LAN only. Serves the embedded PWA plus:
//!   GET  /ws            WebSocket: deck-addressed commands in, 10 Hz state out
//!   POST /upload/:deck  multipart file → decode+analyze+load onto that deck
//!   GET  /track/:deck   full analysis (incl. waveform) of that deck's track
//!   GET  /api/status    one-shot state snapshot (same shape as the WS push)
//!
//! Soft real-time: a dropped connection or a slow upload never touches audio.

use std::sync::atomic::Ordering::Relaxed;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{DefaultBodyLimit, Multipart, Path as UrlPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tracing::{error, info, warn};

use crate::deck::{self, Track, EQ_HIGH, EQ_LOW, EQ_MID};
use crate::{AudioCmd, EngineState};

/// Shared handler context: engine state + the audio-thread command channel.
#[derive(Clone)]
struct Ctx {
    state: Arc<EngineState>,
    audio: tokio::sync::mpsc::UnboundedSender<AudioCmd>,
}

/// Track uploads can be big (a long WAV is ~1 GB); axum's 2 MB default would
/// reject any real music file.
const MAX_UPLOAD_BYTES: usize = 2 * 1024 * 1024 * 1024;

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum DeckId {
    A,
    B,
}

impl DeckId {
    fn idx(self) -> usize {
        match self {
            DeckId::A => 0,
            DeckId::B => 1,
        }
    }

    fn parse(s: &str) -> Option<Self> {
        match s {
            "a" | "A" => Some(DeckId::A),
            "b" | "B" => Some(DeckId::B),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum EqBand {
    Low,
    Mid,
    High,
}

impl EqBand {
    fn idx(self) -> usize {
        match self {
            EqBand::Low => EQ_LOW,
            EqBand::Mid => EQ_MID,
            EqBand::High => EQ_HIGH,
        }
    }
}

/// Commands the phone can send over the WebSocket.
#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum Command {
    Play {
        deck: DeckId,
    },
    Pause {
        deck: DeckId,
    },
    Gain {
        deck: DeckId,
        value: f32,
    },
    Trim {
        deck: DeckId,
        value: f32,
    },
    Pitch {
        deck: DeckId,
        value: f32,
    },
    Keylock {
        deck: DeckId,
        on: bool,
    },
    Seek {
        deck: DeckId,
        secs: f32,
    },
    Eq {
        deck: DeckId,
        band: EqBand,
        value: f32,
    },
    Xfade {
        value: f32,
    },
    Master {
        value: f32,
    },
    /// Load a file already on the host (dev/testing convenience).
    Load {
        deck: DeckId,
        path: String,
    },
}

#[derive(Serialize)]
struct DeckMsg {
    playing: bool,
    gain: f32,
    trim: f32,
    pitch: f32,
    keylock: bool,
    eq: [f32; 3],
    loaded: bool,
    name: String,
    position_secs: f32,
    duration_secs: f32,
    bpm: f32,
    key: String,
    camelot: String,
}

/// State pushed to every client at 10 Hz (and served at /api/status).
#[derive(Serialize)]
struct StateMsg {
    version: &'static str,
    build: &'static str,
    sample_rate: u32,
    device: String,
    xfade: f32,
    master: f32,
    levels: LevelsMsg,
    decks: DecksMsg,
}

#[derive(Serialize)]
struct LevelsMsg {
    a: f32,
    b: f32,
    master: f32,
}

#[derive(Serialize)]
struct DecksMsg {
    a: DeckMsg,
    b: DeckMsg,
}

pub async fn serve(
    state: Arc<EngineState>,
    port: u16,
    audio: tokio::sync::mpsc::UnboundedSender<AudioCmd>,
) {
    let app = Router::new()
        .route("/ws", get(ws_handler))
        .route("/upload/:deck", post(upload))
        .route("/track/:deck", get(track))
        .route("/api/status", get(status))
        .route("/api/devices", get(devices))
        .route("/api/device", post(set_device))
        .fallback(crate::assets::serve)
        .layer(DefaultBodyLimit::max(MAX_UPLOAD_BYTES))
        .with_state(Ctx { state, audio });

    let addr = format!("0.0.0.0:{port}");
    let listener = match tokio::net::TcpListener::bind(&addr).await {
        Ok(l) => l,
        Err(e) => {
            error!("cannot bind {addr}: {e}");
            return;
        }
    };
    info!("control plane: http://{addr}  ·  http://djinn.local:{port} (same Wi-Fi)");

    let shutdown = async {
        let _ = tokio::signal::ctrl_c().await;
        info!("shutdown signal received");
    };
    if let Err(e) = axum::serve(listener, app)
        .with_graceful_shutdown(shutdown)
        .await
    {
        error!("server error: {e}");
    }
}

fn engine_sr(state: &EngineState) -> u32 {
    match state.sample_rate.load(Relaxed) {
        0 => 44_100,
        sr => sr,
    }
}

async fn ws_handler(ws: WebSocketUpgrade, State(ctx): State<Ctx>) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle(socket, ctx.state))
}

async fn handle(socket: WebSocket, state: Arc<EngineState>) {
    let (mut tx, mut rx) = socket.split();
    let mut ticker = tokio::time::interval(Duration::from_millis(100));

    loop {
        tokio::select! {
            _ = ticker.tick() => {
                let msg = snapshot(&state);
                let json = match serde_json::to_string(&msg) {
                    Ok(j) => j,
                    Err(e) => { error!("state serialize: {e}"); break; }
                };
                if tx.send(Message::Text(json)).await.is_err() {
                    break; // client gone
                }
            }
            incoming = rx.next() => {
                match incoming {
                    Some(Ok(Message::Text(txt))) => {
                        match serde_json::from_str::<Command>(&txt) {
                            Ok(cmd) => apply(&state, cmd).await,
                            Err(e) => warn!("bad command {txt:?}: {e}"),
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    Some(Ok(_)) => {} // ignore ping/pong/binary
                }
            }
        }
    }
}

fn deck_msg(state: &EngineState, idx: usize) -> DeckMsg {
    let deck = &state.decks[idx];
    let track = deck.track();
    let (name, duration, bpm, key, camelot) = match track.as_deref() {
        Some(t) => (
            t.name.clone(),
            t.duration_secs(),
            t.analysis.bpm,
            format!("{} {}", t.analysis.key.tonic, t.analysis.key.mode),
            t.analysis.key.camelot.clone(),
        ),
        None => (String::new(), 0.0, 0.0, String::new(), String::new()),
    };
    DeckMsg {
        playing: deck.playing.load(Relaxed),
        gain: deck.gain(),
        trim: deck.trim(),
        pitch: deck.pitch(),
        keylock: deck.keylock.load(Relaxed),
        eq: deck.eq(),
        loaded: track.is_some(),
        name,
        position_secs: deck.position_secs(),
        duration_secs: duration,
        bpm,
        key,
        camelot,
    }
}

fn snapshot(state: &EngineState) -> StateMsg {
    StateMsg {
        version: env!("CARGO_PKG_VERSION"),
        build: env!("DJINN_BUILD"),
        sample_rate: state.sample_rate.load(Relaxed),
        device: state
            .device_name
            .lock()
            .map(|s| s.clone())
            .unwrap_or_default(),
        xfade: state.mixer.xfade(),
        master: state.mixer.master(),
        levels: LevelsMsg {
            a: state.meters.deck[0].take(),
            b: state.meters.deck[1].take(),
            master: state.meters.master.take(),
        },
        decks: DecksMsg {
            a: deck_msg(state, 0),
            b: deck_msg(state, 1),
        },
    }
}

async fn apply(state: &Arc<EngineState>, cmd: Command) {
    match cmd {
        Command::Play { deck } => state.decks[deck.idx()].playing.store(true, Relaxed),
        Command::Pause { deck } => state.decks[deck.idx()].playing.store(false, Relaxed),
        Command::Gain { deck, value } => state.decks[deck.idx()].set_gain(value),
        Command::Trim { deck, value } => state.decks[deck.idx()].set_trim(value),
        Command::Pitch { deck, value } => state.decks[deck.idx()].set_pitch(value),
        Command::Keylock { deck, on } => state.decks[deck.idx()].keylock.store(on, Relaxed),
        Command::Seek { deck, secs } => state.decks[deck.idx()].seek_secs(secs),
        Command::Eq { deck, band, value } => state.decks[deck.idx()].set_eq(band.idx(), value),
        Command::Xfade { value } => state.mixer.set_xfade(value),
        Command::Master { value } => state.mixer.set_master(value),
        Command::Load { deck, path } => {
            let sr = engine_sr(state);
            let name = std::path::Path::new(&path)
                .file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| "track".into());
            let st = state.clone();
            let idx = deck.idx();
            let built =
                tokio::task::spawn_blocking(move || deck::build_track(&path, name, sr)).await;
            match built {
                Ok(Ok(t)) => {
                    info!(deck = idx, name = %t.name, "loaded from path");
                    st.decks[idx].load(Arc::new(t));
                }
                Ok(Err(e)) => error!("load failed: {e}"),
                Err(e) => error!("load task panicked: {e}"),
            }
        }
    }
}

/// Accept a multipart upload (field `file`), decode+analyze it, load onto the
/// given deck, and return the analysis.
async fn upload(
    State(ctx): State<Ctx>,
    UrlPath(deck): UrlPath<String>,
    mut multipart: Multipart,
) -> Result<Json<serde_json::Value>, (StatusCode, String)> {
    let state = ctx.state;
    let deck =
        DeckId::parse(&deck).ok_or((StatusCode::BAD_REQUEST, "deck must be 'a' or 'b'".into()))?;
    let sr = engine_sr(&state);

    if let Some(field) = multipart
        .next_field()
        .await
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?
    {
        let name = field.file_name().unwrap_or("track").to_string();
        let bytes = field
            .bytes()
            .await
            .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;

        // symphonia decodes from a path; stage the upload in a temp file.
        let dir = std::env::temp_dir().join("djinn-uploads");
        tokio::fs::create_dir_all(&dir).await.map_err(internal)?;
        let path = dir.join(sanitize(&name));
        tokio::fs::write(&path, &bytes).await.map_err(internal)?;

        let track_name = name.clone();
        let built = tokio::task::spawn_blocking(move || deck::build_track(&path, track_name, sr))
            .await
            .map_err(internal)?
            .map_err(|e| (StatusCode::UNSUPPORTED_MEDIA_TYPE, e))?;

        info!(deck = deck.idx(), name = %built.name, dur = built.duration_secs(), "upload loaded");
        let body = track_summary(&built);
        state.decks[deck.idx()].load(Arc::new(built));
        return Ok(Json(body));
    }
    Err((StatusCode::BAD_REQUEST, "no file field".into()))
}

/// Full analysis (including waveform) of the given deck's loaded track.
async fn track(State(ctx): State<Ctx>, UrlPath(deck): UrlPath<String>) -> Response {
    let state = ctx.state;
    let Some(deck) = DeckId::parse(&deck) else {
        return (StatusCode::BAD_REQUEST, "deck must be 'a' or 'b'").into_response();
    };
    match state.decks[deck.idx()].track() {
        Some(t) => Json(json!({
            "name": t.name,
            "duration_secs": t.duration_secs(),
            "analysis": t.analysis,
        }))
        .into_response(),
        None => (StatusCode::NOT_FOUND, "no track loaded").into_response(),
    }
}

async fn status(State(ctx): State<Ctx>) -> Json<StateMsg> {
    Json(snapshot(&ctx.state))
}

/// Output devices available on the host + which one is open.
async fn devices(State(ctx): State<Ctx>) -> Json<serde_json::Value> {
    Json(json!({
        "devices": crate::audio::device_names().unwrap_or_default(),
        "current": ctx.state.device_name.lock().map(|s| s.clone()).unwrap_or_default(),
    }))
}

#[derive(Deserialize)]
struct DeviceReq {
    /// Substring match; None/empty = system default.
    device: Option<String>,
}

/// Ask the audio thread to reopen the output on another device.
async fn set_device(State(ctx): State<Ctx>, Json(req): Json<DeviceReq>) -> StatusCode {
    let wanted = req.device.filter(|d| !d.is_empty());
    info!(device = ?wanted, "device switch requested");
    match ctx.audio.send(AudioCmd::SwitchDevice(wanted)) {
        Ok(()) => StatusCode::ACCEPTED,
        Err(_) => StatusCode::SERVICE_UNAVAILABLE,
    }
}

fn track_summary(t: &Track) -> serde_json::Value {
    json!({
        "name": t.name,
        "duration_secs": t.duration_secs(),
        "bpm": t.analysis.bpm,
        "key": format!("{} {}", t.analysis.key.tonic, t.analysis.key.mode),
        "camelot": t.analysis.key.camelot,
        "analysis": t.analysis,
    })
}

fn sanitize(name: &str) -> String {
    name.chars()
        .map(|c| {
            if c.is_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect()
}

fn internal<E: std::fmt::Display>(e: E) -> (StatusCode, String) {
    (StatusCode::INTERNAL_SERVER_ERROR, e.to_string())
}
