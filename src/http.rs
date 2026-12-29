use std::fmt::Write as _;
use std::io::{self, BufRead, Read, Write};

const MAX_BYTES: usize = 10 * 1024 * 1024;
pub const MAX_HEADERS: u64 = 16 * 1024;
pub const HEALTH: &str = r#"{"status":"ok","languages":["ru","en"]}"#;
pub type Error = (u16, &'static str);
const INVALID: Error = (400, "Invalid request");
const LANGUAGE: Error = (400, "Choose one language: auto, ru, en");
const LENGTH: Error = (411, "Content-Length required");

#[derive(Debug, PartialEq)]
pub enum Request {
    Health,
    Recording { lang: &'static str, size: usize, expect_continue: bool },
}

fn decode(value: &str) -> Result<Vec<u8>, Error> {
    let mut bytes = value.bytes();
    let hex = |c: Option<u8>| {
        c.and_then(|v| (v as char).to_digit(16)).map(|v| v as u8).ok_or(INVALID)
    };
    let mut out = Vec::with_capacity(value.len());
    while let Some(b) = bytes.next() {
        out.push(match b {
            b'%' => 16 * hex(bytes.next())? + hex(bytes.next())?,
            b'+' => b' ',
            _ => b,
        });
    }
    Ok(out)
}

pub fn language(query: &str) -> Result<&'static str, Error> {
    let mut lang = None;
    for field in query.split('&') {
        let (key, value) = field.split_once('=').unwrap_or((field, ""));
        if decode(key)? == b"lang" {
            if lang.is_some() {
                return Err(LANGUAGE);
            }
            lang = Some(match decode(value)?.as_slice() {
                b"auto" => "auto",
                b"ru" => "ru",
                b"en" => "en",
                _ => return Err(LANGUAGE),
            });
        }
    }
    Ok(lang.unwrap_or("ru"))
}

// Only the local HTTP/1.x contract. Never pipeline requests or accept chunked uploads.
pub fn read_request(reader: &mut impl BufRead) -> Result<Request, Error> {
    let mut input = reader.take(MAX_HEADERS);
    let mut line = String::new();
    let mut read_line = |line: &mut String| {
        line.clear();
        input.read_line(line).map_err(|_| INVALID)?;
        if input.limit() == 0 {
            return Err((431, "Headers too large"));
        }
        if !line.ends_with("\r\n") {
            return Err(INVALID);
        }
        line.truncate(line.len() - 2);
        Ok(())
    };
    read_line(&mut line)?;
    let mut parts = line.split(' ');
    let method = parts.next().ok_or(INVALID)?;
    let target = parts.next().ok_or(INVALID)?;
    if !matches!(parts.next(), Some("HTTP/1.0" | "HTTP/1.1")) || parts.next().is_some() {
        return Err(INVALID);
    }
    let (path, query) = target.split_once('?').unwrap_or((target, ""));
    let lang = match (method, path) {
        ("GET", "/health") if query.is_empty() => None,
        ("POST", "/api/v1/speech/transcribe") => Some(language(query)?),
        _ => return Err((404, "Not found")),
    };
    let mut length = None;
    let mut wav = false;
    let mut expect_continue = false;
    loop {
        read_line(&mut line)?;
        if line.is_empty() {
            break;
        }
        let (name, value) = line.split_once(':').ok_or(INVALID)?;
        if name.is_empty() || name.contains(char::is_whitespace) {
            return Err(INVALID);
        }
        let value = value.trim();
        if name.eq_ignore_ascii_case("Content-Length") {
            if length.is_some() {
                return Err(LENGTH);
            }
            length = Some(value.parse::<usize>().map_err(|_| (400, "Invalid Content-Length"))?);
        } else if name.eq_ignore_ascii_case("Transfer-Encoding") {
            return Err(LENGTH);
        } else if name.eq_ignore_ascii_case("Content-Type") {
            let mime = value.split(';').next().unwrap_or("").trim();
            wav = mime.eq_ignore_ascii_case("audio/wav") || mime.eq_ignore_ascii_case("audio/x-wav");
        } else if name.eq_ignore_ascii_case("Expect") {
            if !value.eq_ignore_ascii_case("100-continue") {
                return Err((417, "Unsupported expectation"));
            }
            expect_continue = true;
        }
    }
    let Some(lang) = lang else { return Ok(Request::Health) };
    if !wav {
        return Err((415, "Expected Content-Type: audio/wav"));
    }
    match length.ok_or(LENGTH)? {
        0 => Err((400, "Empty request")),
        size if size > MAX_BYTES => Err((413, "Maximum WAV size is 10 MiB")),
        size => Ok(Request::Recording { lang, size, expect_continue }),
    }
}

pub fn json_string(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\x00'..='\x1f' => write!(out, "\\u{:04x}", c as u32).unwrap(),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn respond(mut writer: impl Write, code: u16, json: &str) -> io::Result<()> {
    let reason = match code {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        411 => "Length Required",
        413 => "Content Too Large",
        415 => "Unsupported Media Type",
        417 => "Expectation Failed",
        431 => "Request Header Fields Too Large",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    };
    write!(writer, "HTTP/1.1 {code} {reason}\r\nContent-Type: application/json; charset=utf-8\r\n\
            Content-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{json}", json.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn post(query: &str, headers: &str) -> Result<Request, Error> {
        let req = format!("POST /api/v1/speech/transcribe{query} HTTP/1.1\r\n{headers}\r\n\r\n");
        read_request(&mut req.as_bytes())
    }

    #[test]
    fn recording_options() {
        let h = "content-length: 38\r\nContent-Type: AUDIO/x-wav; charset=binary\r\nExpect: 100-continue";
        assert_eq!(post("", h), Ok(Request::Recording { lang: "ru", size: 38, expect_continue: true }));
        assert_eq!(post("?lang=%65n", h), Ok(Request::Recording { lang: "en", size: 38, expect_continue: true }));
        assert_eq!(post("?lang=auto", h), Ok(Request::Recording { lang: "auto", size: 38, expect_continue: true }));
        for q in ["?lang=auto&lang=en", "?lang=uk", "?lang=", "?lang=en&lang=ru", "?lang=ru&%6Cang=ru"] {
            assert_eq!(post(q, h), Err(LANGUAGE));
        }
    }

    #[test]
    fn reject_uploads_before_reading_audio() {
        let h = "Content-Type: audio/wav";
        assert_eq!(post("", h), Err(LENGTH));
        assert_eq!(post("", "Content-Type: text/plain").unwrap_err().0, 415);
        assert_eq!(post("", &format!("{h}\r\nContent-Length: 10485761")).unwrap_err().0, 413);
        for extra in ["Transfer-Encoding: chunked", "Content-Length: 1"] {
            assert_eq!(post("", &format!("{h}\r\nContent-Length: 1\r\n{extra}")), Err(LENGTH));
        }
        assert_eq!(post("", &"x".repeat(20_000)).unwrap_err().0, 431);
    }

    #[test]
    fn json_escaping() {
        assert_eq!(json_string("Текст \"a\"\\\n\t\0"), r#""Текст \"a\"\\\u000a\u0009\u0000""#);
    }
}
