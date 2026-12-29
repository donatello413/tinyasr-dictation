//! C boundary for the macOS app. No HTTP client or server code is linked.
#[path = "../../src/audio.rs"]
mod audio;
#[path = "../../src/segment.rs"]
mod segment;

use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::OnceLock;

static MODELS: OnceLock<audio::SpeechModels> = OnceLock::new();

struct Preview {
    segment: segment::Segment<'static>,
    lang: &'static str,
}

// None signals an error, whereas an empty string is a successful silence result.
// No unwinding crosses the ABI. The Swift caller discards a failed preview.
fn guarded<T: Default>(f: impl FnOnce() -> Option<T>) -> T {
    catch_unwind(AssertUnwindSafe(f)).ok().flatten().unwrap_or_default()
}

fn language(code: &CStr) -> Option<&'static str> {
    match code.to_bytes() {
        b"ru" => Some("ru"),
        b"en" => Some("en"),
        b"auto" => Some("auto"),
        _ => None,
    }
}

fn output(text: &str) -> Option<*mut c_char> {
    Some(CString::new(text).ok()?.into_raw())
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_load(directory: *const c_char) -> bool {
    guarded(|| {
        if MODELS.get().is_some() {
            return Some(true);
        }
        // SAFETY: Swift provides a non-null, NUL-terminated path for this call.
        let dir = Path::new(unsafe { CStr::from_ptr(directory) }.to_str().ok()?);
        let read = |name| std::fs::read(dir.join(name)).ok();
        let models = audio::from_bytes(
            &read("en-ru-uk.tzf")?,
            &read("silero_vad.onnx")?,
            &read("tinylid.bin")?,
        ).ok()?;
        let _ = MODELS.set(models);
        Some(true)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_transcribe(
    data: *const u8, len: usize, code: *const c_char,
) -> *mut c_char {
    guarded(|| {
        // SAFETY: Swift keeps the WAV bytes and language alive for this call.
        let wav = unsafe { std::slice::from_raw_parts(data, len) };
        let lang = language(unsafe { CStr::from_ptr(code) })?;
        let pcm = audio::pcm16(wav).ok()?;
        let (text, _) = MODELS.get()?.transcribe(pcm, lang).ok()?;
        output(&text)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_free_text(text: *mut c_char) {
    // SAFETY: only strings from output(), released exactly once by the bridge.
    drop(unsafe { CString::from_raw(text) });
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_preview_new(code: *const c_char) -> *mut Preview {
    guarded(|| {
        MODELS.get()?;
        let lang = language(unsafe { CStr::from_ptr(code) })?;
        Some(Box::into_raw(Box::new(Preview { segment: Default::default(), lang })))
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_preview_push(
    stream: *mut Preview, data: *const u8, len: usize,
) -> *mut c_char {
    guarded(|| {
        // SAFETY: the Swift engine serializes every call for this live handle.
        let preview = unsafe { stream.as_mut()? };
        let pcm = unsafe { std::slice::from_raw_parts(data, len) };
        preview.segment.push(MODELS.get()?, preview.lang, pcm).ok()?;
        output(preview.segment.draft())
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_preview_finish(stream: *mut Preview, bytes: usize) -> *mut c_char {
    guarded(|| {
        let preview = unsafe { stream.as_mut()? };
        let text = preview.segment.finish(MODELS.get()?, preview.lang, bytes).ok()?;
        output(&text)
    })
}

#[unsafe(no_mangle)]
unsafe extern "C" fn dictation_preview_free(stream: *mut Preview) {
    // SAFETY: the last Swift reference owns this box allocated by preview_new.
    drop(unsafe { Box::from_raw(stream) });
}
