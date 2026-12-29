mod audio;
mod http;
mod streaming;
mod segment;

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::Command;
use std::sync::{Mutex, TryLockError};
use std::thread;
use std::time::Duration;

use http::{Error, Request, HEALTH, json_string};
use audio::SpeechModels;

const PORT: u16 = 8080;
const BUSY: Error = (503, "Already processing a recording");
const INTERNAL: Error = (500, "Recognition failed");

struct Server {
    models: SpeechModels,
    upload: Mutex<()>,
    stream: Mutex<()>,
}

fn handle(reader: &mut BufReader<TcpStream>, first: &[u8], server: &Server) -> Result<String, Error> {
    let request = http::read_request(&mut first.chain(&mut *reader))?;
    let Request::Recording { lang, size, expect_continue } = request else {
        return if server.upload.is_poisoned() || server.stream.is_poisoned() { Err(INTERNAL) } else { Ok(HEALTH.to_owned()) };
    };
    let _upload = server.upload.try_lock().map_err(|err| match err {
        TryLockError::WouldBlock => BUSY,
        TryLockError::Poisoned(_) => INTERNAL,
    })?;
    if expect_continue {
        reader.get_mut().write_all(b"HTTP/1.1 100 Continue\r\n\r\n").map_err(|_| INTERNAL)?;
    }
    let mut body = vec![0; size];
    reader.read_exact(&mut body).map_err(|_| (400, "Incomplete request"))?;
    let pcm = audio::pcm16(&body).map_err(|message| (400, message))?;
    let (text, language) = server.models.transcribe(pcm, lang).map_err(|_| INTERNAL)?;
    Ok(format!(r#"{{"data":{{"text":{},"language":{}}}}}"#,
        json_string(&text), json_string(&language)))
}

fn serve(socket: TcpStream, server: &Server) -> io::Result<()> {
    socket.set_read_timeout(Some(Duration::from_secs(30)))?;
    socket.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut reader = BufReader::new(socket);
    // Route on a complete bounded line. Replay it to the protocol parser along
    // with any bytes already buffered (including a split HTTP upgrade request).
    let mut first = Vec::new();
    reader.by_ref().take(http::MAX_HEADERS).read_until(b'\n', &mut first)?;
    if first.starts_with(b"GET /api/v1/speech/stream") {
        return streaming::serve(reader, first, server);
    }
    match handle(&mut reader, &first, server) {
        Ok(json) => http::respond(reader.get_mut(), 200, &json),
        Err((code, message)) => {
            let json = format!(r#"{{"error":{}}}"#, json_string(message));
            http::respond(reader.get_mut(), code, &json)
        }
    }
}

fn healthcheck() -> io::Result<()> {
    let timeout = Duration::from_secs(3);
    let mut socket = TcpStream::connect_timeout(&([127, 0, 0, 1], PORT).into(), timeout)?;
    socket.set_read_timeout(Some(timeout))?;
    socket.write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")?;
    let mut response = String::new();
    socket.take(4096).read_to_string(&mut response)?;
    if response.starts_with("HTTP/1.1 200 ") && response.ends_with(HEALTH) {
        Ok(())
    } else {
        Err(io::Error::other("Service not ready"))
    }
}

fn unpack(path: &str) -> io::Result<Vec<u8>> {
    let output = Command::new("/usr/bin/gzip").args(["-dc", "--", path]).output()?;
    if !output.status.success() {
        return Err(io::Error::other(format!("Cannot decompress {path}")));
    }
    Ok(output.stdout)
}

fn main() -> io::Result<()> {
    if std::env::args().nth(1).as_deref() == Some("--healthcheck") {
        return healthcheck();
    }
    let models = audio::from_bytes(
        &unpack("/models/en-ru-uk.tzf.gz")?,
        &unpack("/models/silero_vad.onnx.gz")?,
        &unpack("/app/tinylid.bin.gz")?,
    )?;
    let server = Server { models, upload: Mutex::new(()), stream: Mutex::new(()) };
    let listener = TcpListener::bind(("0.0.0.0", PORT))?;
    println!("TinyASR API listening on port {PORT}");
    // Bounded workers keep /health responsive while one recording is being decoded.
    thread::scope(|scope| {
        for _ in 0..4 {
            scope.spawn(|| {
                for socket in listener.incoming() {
                    if let Err(err) = socket.and_then(|s| serve(s, &server)) {
                        eprintln!("HTTP connection error: {}", err.kind());
                    }
                }
            });
        }
    });
    Ok(())
}
