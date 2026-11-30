//! LAN auto-discovery via mDNS. Advertises `_djinn._tcp.local.` and answers for
//! `djinn.local`, so the phone can find the host (or just browse to
//! `http://djinn.local:<port>`) without anyone typing an IP address.
//!
//! Best-effort: if mDNS can't start (locked-down network, permissions), we log
//! and carry on — discovery is a convenience, not a requirement.

use mdns_sd::{ServiceDaemon, ServiceInfo};
use tracing::{info, warn};

/// Register the service. Keep the returned daemon alive for as long as you want
/// to stay discoverable; call `shutdown()` on it for a clean exit.
pub fn advertise(port: u16) -> Option<ServiceDaemon> {
    let daemon = match ServiceDaemon::new() {
        Ok(d) => d,
        Err(e) => {
            warn!("mDNS unavailable: {e}");
            return None;
        }
    };

    let service = match ServiceInfo::new(
        "_djinn._tcp.local.",
        "djinn",
        "djinn.local.",
        "", // addresses auto-detected
        port,
        &[("v", env!("CARGO_PKG_VERSION"))][..],
    ) {
        Ok(s) => s.enable_addr_auto(),
        Err(e) => {
            warn!("bad mDNS service info: {e}");
            return None;
        }
    };

    match daemon.register(service) {
        Ok(()) => {
            info!("advertising djinn.local:{port} (_djinn._tcp)");
            Some(daemon)
        }
        Err(e) => {
            warn!("mDNS register failed: {e}");
            None
        }
    }
}
