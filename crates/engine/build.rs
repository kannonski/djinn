use std::time::{SystemTime, UNIX_EPOCH};

/// Stamp every build with a unique id. The engine reports it in the state
/// stream and injects it into the served UI — when they disagree, the page
/// knows it's stale and reloads itself.
fn main() {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    println!("cargo:rustc-env=DJINN_BUILD={stamp}");
    // Re-stamp when the embedded UI changes.
    println!("cargo:rerun-if-changed=../../web/index.html");
    println!("cargo:rerun-if-changed=../../web/sw.js");
}
