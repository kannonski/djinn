//! Thin desktop binary: parse CLI, build the engine, own the audio stream on
//! the main thread (cpal streams aren't `Send`), advertise on the LAN, run the
//! control plane until Ctrl-C. All the real logic lives in the `djinn_engine`
//! library so a mobile shell can embed the same core.

use std::sync::Arc;

use clap::Parser;
use djinn_engine::{audio, control, discovery, EngineState};
use tracing::{error, info};

#[derive(Parser, Debug)]
#[command(
    name = "djinn-engine",
    version,
    about = "Headless cross-platform DJ audio engine"
)]
struct Args {
    /// Control-plane port (PWA + WebSocket).
    #[arg(long, default_value_t = 8080)]
    port: u16,

    /// Output device (case-insensitive substring; see --list-devices).
    #[arg(long)]
    device: Option<String>,

    /// Preferred output sample rate (falls back to the device default).
    #[arg(long, default_value_t = 44_100)]
    sample_rate: u32,

    /// List output devices and exit.
    #[arg(long)]
    list_devices: bool,

    /// Disable mDNS/Bonjour advertising.
    #[arg(long)]
    no_mdns: bool,
}

fn main() -> anyhow::Result<()> {
    let args = Args::parse();

    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "djinn_engine=info,warn".into()),
        )
        .compact()
        .init();

    if args.list_devices {
        println!("output devices (* = default):");
        for line in audio::list_devices()? {
            println!("{line}");
        }
        return Ok(());
    }

    let state = Arc::new(EngineState::new());

    // cpal streams aren't `Send`, so the main thread owns the stream and
    // rebuilds it on request; the control plane runs on its own thread and
    // talks to us over this channel.
    let (audio_tx, mut audio_rx) = tokio::sync::mpsc::unbounded_channel::<djinn_engine::AudioCmd>();

    let mut prefs = audio::AudioPrefs {
        device: args.device.clone(),
        sample_rate: args.sample_rate,
    };
    let mut stream = Some(audio::start(state.clone(), &prefs)?);

    // Best-effort LAN discovery; keep the daemon alive for the process.
    let mdns = if args.no_mdns {
        None
    } else {
        discovery::advertise(args.port)
    };

    // Control plane on a worker thread. When it exits (Ctrl-C), it drops the
    // only sender and our receive loop below unblocks.
    let server = {
        let state = state.clone();
        let port = args.port;
        std::thread::spawn(move || {
            let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
            rt.block_on(control::serve(state, port, audio_tx));
        })
    };

    // Own the stream; hot-swap the output device on request.
    while let Some(cmd) = audio_rx.blocking_recv() {
        match cmd {
            djinn_engine::AudioCmd::SwitchDevice(device) => {
                info!(?device, "switching output device");
                drop(stream.take()); // release the old device first
                prefs.device = device;
                match audio::start(state.clone(), &prefs) {
                    Ok(s) => stream = Some(s),
                    Err(e) => {
                        error!("device switch failed: {e}; falling back to default output");
                        prefs.device = None;
                        match audio::start(state.clone(), &prefs) {
                            Ok(s) => stream = Some(s),
                            Err(e) => error!("default output failed too: {e}"),
                        }
                    }
                }
            }
        }
    }

    // Graceful teardown: control plane already gone; unregister from the LAN,
    // then let the stream drop.
    server.join().ok();
    if let Some(daemon) = mdns {
        let _ = daemon.shutdown();
    }
    info!("bye");
    Ok(())
}
