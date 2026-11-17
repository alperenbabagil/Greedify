//! greedify-token <librespot system cache dir>
//!
//! Opens a Spotify session from the login librespot saved (credentials.json) and prints one line of JSON:
//! {"access_token": "...", "expires_in": 3600, "username": "..."}. The token is a login5 token for Spotify's
//! desktop client, which Spotify's internal APIs (spclient, Connect) accept. It never rewrites the saved login.
//! Exit codes: 2 usage, 3 no saved login, 4 Spotify refused or couldn't be reached.
use librespot_core::{cache::Cache, config::SessionConfig, session::Session};
use std::process::exit;
use std::time::Duration;

fn fail(code: i32, message: impl std::fmt::Display) -> ! {
    eprintln!("greedify-token: {message}");
    exit(code)
}

fn json_string(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

#[tokio::main]
async fn main() {
    let Some(dir) = std::env::args().nth(1) else { fail(2, "usage: greedify-token <librespot system cache dir>") };
    let cache = Cache::new(Some(&dir), None, None, None).unwrap_or_else(|e| fail(3, e));
    let Some(credentials) = cache.credentials() else { fail(3, "no saved login in that folder") };
    let session = Session::new(SessionConfig::default(), Some(cache));
    let work = async {
        session.connect(credentials, false).await?;
        session.login5().auth_token().await
    };
    let token = match tokio::time::timeout(Duration::from_secs(20), work).await {
        Ok(Ok(token)) => token,
        Ok(Err(e)) => fail(4, e),
        Err(_) => fail(4, "timed out"),
    };
    println!(
        "{{\"access_token\":{},\"expires_in\":{},\"username\":{}}}",
        json_string(&token.access_token),
        token.expires_in.as_secs(),
        json_string(&session.username())
    );
    session.shutdown();
}
