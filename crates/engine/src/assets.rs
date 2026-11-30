//! The PWA, embedded into the binary so the host is one self-contained artifact.
//! In debug builds rust-embed reads from disk (live edits); release embeds.

use axum::http::{header, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use rust_embed::RustEmbed;

#[derive(RustEmbed)]
#[folder = "../../web"]
struct WebAssets;

/// Serve an embedded asset, defaulting `/` to `index.html`.
pub async fn serve(uri: Uri) -> Response {
    let path = uri.path().trim_start_matches('/');
    let path = if path.is_empty() { "index.html" } else { path };

    match WebAssets::get(path) {
        Some(content) => {
            let mime = mime_guess::from_path(path).first_or_octet_stream();
            // Inject the engine's build stamp so the page can detect that it's
            // stale (see the build-mismatch check in index.html).
            if path == "index.html" {
                let html = String::from_utf8_lossy(&content.data)
                    .replace("__BUILD__", env!("DJINN_BUILD"));
                return (
                    [
                        (header::CONTENT_TYPE, mime.as_ref()),
                        (header::CACHE_CONTROL, "no-cache"),
                    ],
                    html,
                )
                    .into_response();
            }
            // Always revalidate the app shell — a stale UI against a live
            // engine is the worst failure mode ("the button doesn't work").
            // The WASM bundle is big and changes rarely; let it cache briefly.
            let cache = if path.starts_with("pkg/") {
                "public, max-age=3600, must-revalidate"
            } else {
                "no-cache"
            };
            (
                [
                    (header::CONTENT_TYPE, mime.as_ref()),
                    (header::CACHE_CONTROL, cache),
                ],
                content.data,
            )
                .into_response()
        }
        None => (StatusCode::NOT_FOUND, "not found").into_response(),
    }
}
