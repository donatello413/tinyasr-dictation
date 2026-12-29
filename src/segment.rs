//! Shared speech preview. The caller replays any PCM beyond the chosen pause boundary.
use crate::audio;
use tinyasr::{Event, Options, Session, Word};

pub const FRAME: usize = 32_000;
const SEGMENT: usize = 60 * FRAME;

fn append_words(text: &mut String, words: Vec<Word>) {
    for word in words {
        if !text.is_empty() && !word.join { text.push(' '); }
        text.push_str(&word.text);
    }
}

#[derive(Default)]
pub struct Segment<'a> {
    pcm: Vec<u8>,
    engine: Option<Session<'a>>,
    next_detection: usize,
    stable: String,
    draft: String,
}

impl<'a> Segment<'a> {
    pub fn push(&mut self, models: &'a audio::SpeechModels, lang: &str, data: &[u8]) -> Result<(), &'static str> {
        if data.is_empty() || !data.len().is_multiple_of(2) || self.pcm.len() + data.len() > SEGMENT {
            return Err("Invalid or oversized PCM16 segment");
        }
        self.pcm.extend_from_slice(data);
        let samples: Vec<f32> = if self.engine.is_none() {
            if lang == "auto" && self.pcm.len() < self.next_detection.max(FRAME / 2) {
                return Ok(());
            }
            let initial: Vec<_> = audio::samples(&self.pcm).collect();
            let detected;
            let code = if lang == "auto" {
                let Some(value) = models.detect(&initial) else {
                    self.next_detection = self.pcm.len() + FRAME / 2;
                    return Ok(());
                };
                detected = value;
                &detected
            } else { lang };
            self.engine = Some(Session::new(&models.recognizer, code, Options::default())
                .map_err(|_| "Streaming unavailable")?);
            initial
        } else {
            audio::samples(data).collect()
        };
        let engine = self.engine.as_mut().ok_or("Streaming unavailable")?;
        for event in engine.push(&samples) {
            match event {
                Event::Commit(words) => {
                    append_words(&mut self.stable, words);
                    self.draft.clone_from(&self.stable);
                }
                Event::Replace(words) => {
                    self.stable.clear();
                    append_words(&mut self.stable, words);
                    self.draft.clone_from(&self.stable);
                }
                Event::Partial { open, tail } => {
                    self.draft.clone_from(&self.stable);
                    append_words(&mut self.draft, open);
                    append_words(&mut self.draft, tail);
                }
                Event::Eou { .. } => {}
            }
        }
        Ok(())
    }

    pub fn len(&self) -> usize {
        self.pcm.len()
    }

    pub fn draft(&self) -> &str {
        &self.draft
    }

    pub fn finish(&mut self, models: &audio::SpeechModels, lang: &str, count: usize)
        -> Result<String, &'static str>
    {
        if count == 0 || !count.is_multiple_of(2) || count > self.len() {
            return Err("Invalid segment boundary");
        }
        let mut segment = std::mem::take(self);
        segment.engine = None;
        models.transcribe(&segment.pcm[..count], lang)
            .map(|(text, _)| text).map_err(|_| "Recognition failed")
    }
}
