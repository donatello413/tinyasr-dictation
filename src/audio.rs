use std::io;
use tinyasr::{lid, Files, Models, Transcription, DEFAULT_BEAM};

const RATE: usize = 16_000;
const SHORT_SAMPLES: usize = 5 * RATE;
const INVALID: &str = "Invalid PCM WAV";
const FORMAT: &str = "Expected mono PCM16 WAV at 16000 Hz";

const LANGUAGES: [&str; 2] = ["ru", "en"];

pub struct SpeechModels {
    pub(crate) recognizer: Models,
    detector: lid::Model,
}

pub fn from_bytes(asr: &[u8], vad: &[u8], lid: &[u8]) -> io::Result<SpeechModels> {
    let mut recognizer = Models::load(Files { asr, vad }).map_err(io::Error::other)?;
    let mut detector = lid::Model::from_bytes(lid).map_err(io::Error::other)?;
    detector.set_vad(vad).map_err(io::Error::other)?;
    for lang in LANGUAGES {
        if !recognizer.langs().contains(&lang) || !detector.languages().iter().any(|l| l == lang) {
            return Err(io::Error::other(format!("Missing model language: {lang}")));
        }
    }
    recognizer.set_threads(2);
    detector.set_threads(2);
    Ok(SpeechModels { recognizer, detector })
}

pub(crate) fn samples(pcm: &[u8]) -> impl Iterator<Item = f32> + '_ {
    pcm.chunks_exact(2).map(|b| f32::from(i16::from_le_bytes([b[0], b[1]])) / 32768.0)
}

impl SpeechModels {
    pub fn detect(&self, audio: &[f32]) -> Option<String> {
        self.detector.detect(audio, &LANGUAGES).map(|(lang, _)| lang)
    }

    pub fn transcribe(&self, pcm: &[u8], requested: &str) -> Result<(String, String), String> {
        let lang = if requested == "auto" {
            // Decide independently for each WAV. Silence has no language.
            let mut audio: Vec<_> = samples(pcm).collect();
            let lang = self.detect(&audio).or_else(|| {
                // A short vowel can end before the detector's minimum speech
                // interval. Let its final blocks settle without changing the WAV.
                if audio.len() > SHORT_SAMPLES || audio.iter().all(|&s| s == 0.0) {
                    return None;
                }
                audio.extend_from_slice(CONTEXT);
                self.detect(&audio)
            });
            let Some(lang) = lang else {
                return Ok((String::new(), "und".to_owned()));
            };
            lang
        } else {
            requested.to_owned()
        };
        let text = transcribe(self, pcm, &lang)?;
        Ok((text, lang))
    }
}

fn check_format(fmt: &[u8]) -> Result<(), &'static str> {
    if fmt.len() < 16 {
        return Err(INVALID);
    }
    let field = |i| u16::from_le_bytes([fmt[i], fmt[i + 1]]);
    // WAVE_FORMAT_EXTENSIBLE can also wrap integer PCM (KSDATAFORMAT_SUBTYPE_PCM).
    const PCM_GUID: [u8; 16] = [1, 0, 0, 0, 0, 0, 16, 0, 128, 0, 0, 170, 0, 56, 155, 113];
    let pcm = field(0) == 1
        || (field(0) == 0xfffe && fmt.len() >= 40 && field(16) >= 22
            && field(18) == 16 && fmt[24..40] == PCM_GUID);
    if !pcm || field(2) != 1 || fmt[4..8] != (RATE as u32).to_le_bytes()
        || field(12) != 2 || field(14) != 16
    {
        return Err(FORMAT);
    }
    Ok(())
}

// Walk RIFF chunks instead of assuming a 44-byte header. macOS writes a FLLR chunk.
pub fn pcm16(wav: &[u8]) -> Result<&[u8], &'static str> {
    if wav.len() < 12 || &wav[..4] != b"RIFF" || &wav[8..12] != b"WAVE" {
        return Err(INVALID);
    }
    let chunk_size = |header: &[u8]| {
        u32::from_le_bytes(header[4..8].try_into().unwrap()) as usize
    };
    let mut rest = wav.get(12..8 + chunk_size(wav)).ok_or("Truncated WAV")?;
    let mut formatted = false;
    while rest.len() >= 8 {
        let (header, body) = rest.split_at(8);
        let len = chunk_size(header);
        let chunk = body.get(..len).ok_or("Truncated WAV")?;
        match &header[..4] {
            b"fmt " => {
                check_format(chunk)?;
                formatted = true;
            }
            b"data" if formatted => {
                if chunk.is_empty() || !chunk.len().is_multiple_of(2) {
                    return Err("Empty or truncated WAV");
                }
                return Ok(chunk);
            }
            b"data" => return Err(INVALID),
            _ => {}
        }
        rest = body.get(len + len % 2..).ok_or("Truncated WAV")?;
    }
    Err(INVALID)
}

// 320 ms (8 ASR frames / 10 VAD blocks) on each side.
const CONTEXT: &[f32] = &[0.0; RATE * 320 / 1000];

fn transcribe(models: &SpeechModels, pcm: &[u8], lang: &str) -> Result<String, String> {
    let text = decode(&models.recognizer, pcm, lang, &[])?;
    if !text.is_empty() {
        return Ok(text);
    }
    let Some(signal) = short_signal(pcm) else {
        return Ok(text);
    };
    let text = decode(&models.recognizer, signal, lang, CONTEXT)?;
    if !text.is_empty() {
        return Ok(text);
    }
    retry_word(models, signal, lang)
}

// Only used after both normal passes were empty. A short, isolated word
// can disappear from a full-context decode. Give the same decoder
// more context without using a vocabulary or guessing from a live draft.
fn retry_word(models: &SpeechModels, pcm: &[u8], lang: &str) -> Result<String, String> {
    let Some(word) = isolated_word(pcm) else {
        return Ok(String::new());
    };
    // Require speech in a single copy of the clip. Padding lets the VAD
    // finish its final block even when key-up coincides with the last sound.
    let mut padded = Vec::with_capacity(word.len() + 2 * CONTEXT.len());
    padded.extend_from_slice(CONTEXT);
    padded.extend_from_slice(&word);
    padded.extend_from_slice(CONTEXT);
    let ranges = models.detector.speech_ranges(&padded).ok_or("Missing voice detector")?;
    if ranges.len() != 1 {
        return Ok(String::new());
    }

    // Short gaps keep the copies in one utterance. Try a wider gap only
    // after a completely blank decode, never to override conflicting words.
    for gap_ms in [40, 120] {
        let mut file = Transcription::new(&models.recognizer, lang, DEFAULT_BEAM)?;
        file.push(CONTEXT);
        for _ in 0..3 {
            file.push(&word);
            file.push(&CONTEXT[..RATE * gap_ms / 1000]);
        }
        file.push(CONTEXT);
        file.finish();
        let words: Vec<_> = file.flatten().map(|w| w.text).collect();
        if !words.is_empty() {
            return Ok(confirmed_word(&words).unwrap_or_default());
        }
    }
    Ok(String::new())
}

fn isolated_word(pcm: &[u8]) -> Option<Vec<f32>> {
    let mut audio: Vec<_> = samples(pcm).collect();
    let peak = audio.iter().copied().map(f32::abs).fold(0.0, f32::max);
    // Estimate background from the quietest 10 ms. These bounds apply only
    // to the extra pass, so no original samples are lost to normal decoding.
    let floor = audio.chunks(RATE / 100)
        .map(|frame| frame.iter().copied().map(f32::abs).fold(0.0, f32::max))
        .fold(peak, f32::min);
    let threshold = (floor * 1.5).clamp(peak * 0.025, peak * 0.075);
    let audible = |s: &f32| s.abs() > threshold;
    let start = audio.iter().position(audible)?;
    let end = audio.iter().rposition(audible)? + 1;
    if !(RATE / 8..=RATE * 4 / 5).contains(&(end - start)) {
        return None;
    }
    let gain = (0.55 / peak).clamp(1.0, 32.0);
    audio.truncate(end);
    audio.drain(..start);
    for s in &mut audio {
        *s *= gain;
    }
    Some(audio)
}

// Keep the capitalization of the first word and the ending of the last.
// Reject partial matches, punctuation alone, groups of digits decoded as a
// single number, and any extra words. Never collapse real repeated speech.
fn confirmed_word(words: &[String]) -> Option<String> {
    let [first, middle, last] = words else { return None };
    let stem = |word: &str| word.trim_end_matches([',', '.', '!', '?', '…']).to_lowercase();
    let expected = stem(first);
    if expected.is_empty() || !expected.chars().all(char::is_alphanumeric)
        || stem(middle) != expected || stem(last) != expected
    {
        return None;
    }
    let first = first.trim_end_matches([',', '.', '!', '?', '…']);
    let suffix = &last[last.trim_end_matches(['.', '!', '?', '…']).len()..];
    Some(format!("{first}{suffix}"))
}

fn short_signal(pcm: &[u8]) -> Option<&[u8]> {
    // Only strip exact PCM silence. Preserve quiet consonants and internal pauses.
    if pcm.len() > SHORT_SAMPLES * 2 {
        return None;
    }
    let first = pcm.chunks_exact(2).position(|s| s != [0, 0])?;
    let last = pcm.chunks_exact(2).rposition(|s| s != [0, 0])?;
    Some(&pcm[first * 2..(last + 1) * 2])
}

fn decode(models: &Models, pcm: &[u8], lang: &str, context: &[f32]) -> Result<String, String> {
    let mut file = Transcription::new(models, lang, DEFAULT_BEAM)?;
    file.push(context);
    let mut chunk = Vec::with_capacity(RATE);
    for bytes in pcm.chunks(RATE * 2) {
        chunk.clear();
        chunk.extend(samples(bytes));
        file.push(&chunk);
    }
    file.push(context);
    // The request already contains the complete, size-limited WAV. Calling next()
    // before EOF lets TinyASR discard the lead-in when VAD hasn't fired yet.
    file.finish();

    let mut text = String::new();
    for word in file.flatten() {
        if !text.is_empty() && !word.join {
            text.push(' ');
        }
        text.push_str(&word.text);
    }
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    const WAV: &[u8] = b"RIFF\x30\0\0\0WAVEfmt \x10\0\0\0\x01\0\x01\0\x80\x3e\0\0\
        \0\x7d\0\0\x02\0\x10\0JUNK\x01\0\0\0x\0data\x02\0\0\0\xff\x7f";

    #[test]
    fn metadata_padding_and_truncation() {
        assert_eq!(pcm16(WAV).unwrap(), &[255, 127]);
        for end in 0..WAV.len() {
            assert!(pcm16(&WAV[..end]).is_err());
        }
        for offset in [4, 16, 40, 50] {
            let mut bad = WAV.to_vec();
            bad[offset..offset + 4].fill(255);
            assert!(pcm16(&bad).is_err());
        }
    }

    #[test]
    fn short_signal_preserves_whole_samples_and_internal_pauses() {
        let pcm = [0, 0, 0, 1, 0, 0, 1, 0, 0, 0];
        assert_eq!(short_signal(&pcm), Some(&pcm[2..8]));
        assert_eq!(short_signal(&[0, 0, 1, 0]), Some(&[1u8, 0][..]));
        assert_eq!(short_signal(&[0; 640]), None);
        assert_eq!(short_signal(&[]), None);
    }

    #[test]
    fn retry_is_limited_to_five_seconds() {
        let mut pcm = vec![1; RATE * 2 * 5];
        assert_eq!(short_signal(&pcm), Some(pcm.as_slice()));
        pcm.extend([0, 0]);
        assert_eq!(short_signal(&pcm), None);
    }

    #[test]
    fn isolated_word_is_bounded_and_preserves_low_levels() {
        let pcm = |v: i16, n| v.to_le_bytes().repeat(n);
        assert!(isolated_word(&pcm(0, RATE)).is_none());
        assert!(isolated_word(&pcm(100, RATE / 8 - 1)).is_none());
        assert!(isolated_word(&pcm(100, RATE * 4 / 5 + 1)).is_none());
        let background = pcm(4, RATE / 2);
        let quiet = [background.clone(), pcm(128, RATE / 4), background].concat();
        let boosted = isolated_word(&quiet).unwrap();
        assert_eq!(boosted.len(), RATE / 4);
        assert!(boosted.iter().all(|v| *v == 0.125));
        assert_eq!(isolated_word(&pcm(i16::MIN, RATE / 4)).unwrap()[0], -1.0);
    }

    #[test]
    fn isolated_word_requires_three_matching_words() {
        let result = |parts: &[&str]| {
            confirmed_word(&parts.iter().map(|s| s.to_string()).collect::<Vec<_>>())
        };
        assert_eq!(result(&["Три,", "три,", "три."]).as_deref(), Some("Три."));
        assert_eq!(result(&["Yes,", "yes,", "yes!"]).as_deref(), Some("Yes!"));
        assert_eq!(result(&["2,", "2,", "2."]).as_deref(), Some("2."));
        assert_eq!(result(&["333."]), None);
        assert_eq!(result(&["Да,", "да."]), None);
        assert_eq!(result(&["Да,", "да,", "нет."]), None);
        assert_eq!(result(&["Да,", "да,", "да,", "да."]), None);
        assert_eq!(result(&["...", "...", "..."]), None);
    }

    #[test]
    fn reject_wrong_audio_format() {
        for offset in [20, 22, 24, 32, 34, 50] {
            let mut bad = WAV.to_vec();
            bad[offset] = 0;
            assert!(pcm16(&bad).is_err());
        }
    }
}
