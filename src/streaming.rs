//! A WebSocket transports incremental PCM16 (16 kHz, mono) for one dictation.
//! Each binary message gets one draft. "finish:N" finalizes exactly N bytes:
//! pause detection can choose a cut *behind* the last preview. The caller
//! retains and resends the suffix as the beginning of the next segment.
use std::io::{self, BufReader, Cursor, Read, Write};
use std::net::TcpStream;
use crate::segment::{Segment, FRAME};
use tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Message, accept_hdr_with_config};

use crate::{Server, http};

struct Connection {
    input: io::Chain<Cursor<Vec<u8>>, BufReader<TcpStream>>,
    output: TcpStream,
}
impl Read for Connection {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.input.read(buf)
    }
}
impl Write for Connection {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.output.write(buf)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.output.flush()
    }
}

fn validate(req: &Request) -> Result<&'static str, u16> {
    let host = req.uri().authority().map(|s| s.host()).unwrap_or("127.0.0.1");
    let headers = req.headers();
    let allowed = |h: &str| matches!(h, "localhost" | "127.0.0.1");
    let target = headers.get("host").and_then(|s| s.to_str().ok())
        .and_then(|s| s.parse::<tungstenite::http::uri::Authority>().ok());
    if headers.contains_key("origin") || !allowed(host)
        || !target.is_some_and(|h| allowed(h.host())) || headers.get_all("host").iter().count() != 1
    {
        return Err(403);
    }
    if req.uri().path() != "/api/v1/speech/stream" {
        return Err(404);
    }
    http::language(req.uri().query().unwrap_or("")).map_err(|_| 400)
}

fn finish_size(cmd: &str, available: usize) -> Option<usize> {
    let n = cmd.strip_prefix("finish:")?.parse::<usize>().ok()?;
    (n > 0 && n.is_multiple_of(2) && n <= available).then_some(n)
}

pub fn serve(reader: BufReader<TcpStream>, first: Vec<u8>, server: &Server) -> io::Result<()> {
    let output = reader.get_ref().try_clone()?;
    output.set_nodelay(true)?;
    let io = Connection { input: Cursor::new(first).chain(reader), output };
    let mut lang = "ru";
    // Limit preview memory separately. A stalled socket must not block HTTP uploads or health.
    let slot = server.stream.try_lock();
    let handshake = |req: &Request, response: Response| {
        match validate(req).and_then(|code| if slot.is_ok() { Ok(code) } else { Err(503) }) {
            Ok(code) => { lang = code; Ok(response) }
            Err(status) => {
                let mut error = ErrorResponse::new(None);
                *error.status_mut() = tungstenite::http::StatusCode::from_u16(status).unwrap();
                Err(error)
            }
        }
    };
    let config = WebSocketConfig::default().max_message_size(Some(FRAME)).max_frame_size(Some(FRAME));
    let Ok(mut ws) = accept_hdr_with_config(io, handshake, Some(config)) else { return Ok(()) };
    let mut segment = Segment::default();
    while let Ok(message) = ws.read() {
        let result = match message {
            Message::Binary(b) => segment.push(&server.models, lang, &b)
                .map(|()| ("partial", segment.draft().to_owned())),
            Message::Text(cmd) => finish_size(&cmd, segment.len())
                .ok_or("Invalid segment boundary")
                .and_then(|n| segment.finish(&server.models, lang, n))
                .map(|s| ("final", s)),
            Message::Ping(_) => { if ws.flush().is_err() { break; } continue; }
            Message::Pong(_) => continue,
            Message::Close(_) => { let _ = ws.flush(); break; }
            _ => break,
        };
        let (kind, text) = match result {
            Ok(pair) => pair,
            Err(reason) => {
                let _ = ws.send(Message::text(format!(r#"{{"error":{}}}"#, http::json_string(reason))));
                let _ = ws.close(None);
                break;
            }
        };
        let reply = format!(r#"{{"type":"{kind}","text":{}}}"#, http::json_string(&text));
        if ws.send(Message::text(reply)).is_err() { break; }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn valid_boundaries() {
        assert_eq!(finish_size("finish:320", 640), Some(320));
        for cmd in ["finish:0", "finish:3", "finish:642", "reset", "finish:four"] {
            assert_eq!(finish_size(cmd, 640), None);
        }
    }
    #[test]
    fn upgrade_scope() {
        let req = |path: &str| Request::builder().uri(path).header("Host", "127.0.0.1:8765").body(()).unwrap();
        let mut local = req("/api/v1/speech/stream?lang=auto");
        assert_eq!(validate(&local), Ok("auto"));
        local.headers_mut().insert("Origin", "https://example.org".parse().unwrap());
        assert_eq!(validate(&local), Err(403));
        assert_eq!(validate(&req("/api/v1/speech/stream?lang=de")), Err(400));
        assert_eq!(validate(&req("/api/v1/speech/streaming")), Err(404));
    }
}
